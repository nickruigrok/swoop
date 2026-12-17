import Combine
import CoreGraphics
import Foundation
@preconcurrency import ScreenCaptureKit

/// Creates the capture stream for a session. Injected so tests never touch
/// ScreenCaptureKit.
public typealias CaptureFactory = @Sendable (
    _ clock: SessionClock,
    _ frames: LatestFrameStore,
    _ onSample: @escaping @Sendable (CapturedSample) -> Void,
    _ onStop: @escaping @Sendable () -> Void
) async throws -> any CaptureStreamControlling

/// Reads window geometry. Injected so tests control movement and loss.
public typealias WindowLookup = @Sendable (_ windowNumber: CGWindowID) -> WindowDescriptor?

/// Reads the backing scale of the display showing a window frame (Core
/// Graphics global coordinates). Injected so tests control display moves.
public typealias ScaleLookup = @MainActor (_ globalBounds: CGRect) -> CGFloat?

/// Developer diagnostics for one selected window (milestone M1): shows changed
/// regions, the chosen observation, suppressed updates, frame age, retained
/// buffers and memory. A simulated model-policy consumer can be slowed down to
/// demonstrate that skipped frames lose no changes. No input is ever posted and
/// nothing leaves the process.
@MainActor
public final class DiagnosticsSession: ObservableObject {
    public enum Phase: Equatable, Sendable {
        case idle
        case starting
        case running
        case ended(ScopeEndReason)
        case failed(String)
    }

    public struct Snapshot: Equatable, Sendable {
        public var stats = ObservationStats()
        public var captureRunning = false
        public var holdingCapture = false
        public var geometryRevision: UInt64 = 0
        public var lastObservation = "None yet"
        public var lastObservationAgeMilliseconds: Double?
        /// Observations processed with their own pixels.
        public var processedObservations: UInt64 = 0
        public var lastDecision = "—"
        public var motion: MotionState = .still
        public var retainedBuffers = 0
        public var supersededFrames: UInt64 = 0
        /// Observations requeued because their own pixels were superseded or released.
        public var requeuedObservations: UInt64 = 0
        public var samplesDropped: UInt64 = 0
        public var footprintBytes: UInt64?
    }

    public let target: WindowDescriptor
    @Published public private(set) var phase: Phase = .idle
    @Published public private(set) var snapshot = Snapshot()
    /// Changed regions of the most recent observation, in window-local points.
    @Published public private(set) var highlightedRegions: [CGRect] = []
    /// Current window frame in Core Graphics global coordinates.
    @Published public private(set) var windowFrame: CGRect
    /// Artificial processing delay of the simulated consumer.
    @Published public var consumerDelay: Duration = .zero

    private let clock = SessionClock()
    private let frames = LatestFrameStore()
    private let captureFactory: CaptureFactory
    private let windowLookup: WindowLookup
    private let scaleLookup: ScaleLookup
    /// Display scale the capture output is configured for.
    private var outputScale: CGFloat = 2
    private let releaseGrace: UInt64?
    private var coordinator: ObservationCoordinator?
    private var capture: (any CaptureStreamControlling)?
    private var tasks: [Task<Void, Never>] = []
    private var sampleContinuation: AsyncStream<CapturedSample>.Continuation?
    private var lastSampleSequence: UInt64 = 0

    public init(target: WindowDescriptor, releaseGrace: UInt64? = nil, windowLookup: @escaping WindowLookup = WindowCatalog.lookup(windowNumber:),
                scaleLookup: @escaping ScaleLookup = ScreenCoordinates.backingScale(forGlobal:), captureFactory: @escaping CaptureFactory) {
        self.target = target
        self.windowFrame = target.bounds
        self.releaseGrace = releaseGrace
        self.windowLookup = windowLookup
        self.scaleLookup = scaleLookup
        self.captureFactory = captureFactory
    }

    /// Starts capture of the selected window. Call only after the user
    /// explicitly asked for visual diagnostics and Screen Recording access exists.
    public func start(scale: CGFloat, captureAvailable: Bool) async {
        guard phase == .idle else { return }
        guard captureAvailable else {
            phase = .failed("Screen Recording permission required")
            return
        }
        phase = .starting
        outputScale = scale
        do {
            let coordinator = try ObservationCoordinator(releaseGrace: releaseGrace, now: { [clock] in clock.now() })
            self.coordinator = coordinator
            observe(coordinator)

            let (samples, continuation) = AsyncStream.makeStream(of: CapturedSample.self, bufferingPolicy: .bufferingNewest(64))
            sampleContinuation = continuation
            tasks.append(Task { [weak self] in
                for await sample in samples {
                    do {
                        try await coordinator.ingest(sample)
                    } catch {
                        await self?.stop(reason: .captureLost)
                        return
                    }
                }
            })

            let capture = try await captureFactory(clock, frames, { sample in continuation.yield(sample) }, { [weak self] in
                Task { @MainActor in await self?.stop(reason: .captureLost) }
            })

            guard phase == .starting else { return }
            self.capture = capture
            var capabilities = CapabilitySnapshot()
            capabilities[.targetSelection] = .available
            capabilities[.visualCapture] = .available
            capabilities[.overlayPositioning] = .available
            try await coordinator.setCapabilities(capabilities)

            let size = (try? CoreEngine.recommendedCaptureSize(windowSize: target.bounds.size, scale: scale)) ?? (width: 1, height: 1)
            let transform = WindowTransform(
                imageWidth: size.width, imageHeight: size.height,
                content: PixelRect(x: 0, y: 0, width: size.width, height: size.height),
                windowSize: target.bounds.size, windowOrigin: target.bounds.origin
            )
            guard phase == .starting else { return }
            try await coordinator.begin(sessionID: UInt64.random(in: 1...UInt64.max), targetID: 1, transform: transform, capture: capture)
            guard phase == .starting else { return }
            try await coordinator.acquire(.model)
            guard phase == .starting else { return }
            snapshot.holdingCapture = true
            phase = .running
            startConsumer(coordinator)
            startWindowTracking(coordinator)
        } catch {
            guard phase == .starting || phase == .running else { return }
            phase = .failed(Self.describe(error))
            await teardown(reason: nil)
        }
    }

    /// Holds or releases the simulated consumer's claim on the capture stream.
    /// After the last release the stream stops once the 500 ms grace period passes.
    public func setHoldingCapture(_ hold: Bool) async {
        guard let coordinator, phase == .running else { return }
        do {
            if hold { try await coordinator.acquire(.model) } else { try await coordinator.release(.model) }
            guard phase == .running else { return }
            snapshot.holdingCapture = hold
        } catch {
            guard phase == .starting || phase == .running else { return }
            phase = .failed(Self.describe(error))
            await teardown(reason: .captureLost)
        }
    }

    /// Ends the session: stops capture immediately and releases every buffer.
    public func stop(reason: ScopeEndReason = .userStop) async {
        switch phase {
        case .ended, .failed, .idle: return
        default: break
        }
        phase = .ended(reason)
        await teardown(reason: reason)
    }

    private func teardown(reason: ScopeEndReason?) async {
        for task in tasks { task.cancel() }
        tasks.removeAll()
        sampleContinuation?.finish()
        sampleContinuation = nil
        if let coordinator {
            await coordinator.end(reason ?? .captureLost)
            snapshot.stats = (try? await coordinator.stats()) ?? snapshot.stats
        }
        coordinator = nil
        capture = nil
        frames.releaseAll()
        highlightedRegions = []
        snapshot.captureRunning = false
        snapshot.holdingCapture = false
        snapshot.retainedBuffers = frames.retainedCount
        snapshot.footprintBytes = ProcessMetrics.physicalFootprint()
    }

    private func observe(_ coordinator: ObservationCoordinator) {
        tasks.append(Task { [weak self] in
            for await event in coordinator.events {
                guard let self else { return }
                switch event {
                case .captureStarted: self.snapshot.captureRunning = true
                case .captureStopped: self.snapshot.captureRunning = false
                case .captureFailed(let message):
                    self.phase = .failed("Capture failed (\(message))")
                    await self.teardown(reason: .captureLost)
                    return
                case .geometryChanged(let revision, _): self.snapshot.geometryRevision = revision
                case .scopeEnded: self.snapshot.captureRunning = false
                case .frame(let sequence, let decision):
                    if sequence > self.lastSampleSequence + 1, self.lastSampleSequence != 0 {
                        self.snapshot.samplesDropped += sequence - self.lastSampleSequence - 1
                    }
                    self.lastSampleSequence = max(self.lastSampleSequence, sequence)
                    self.snapshot.motion = decision.motion
                    self.snapshot.lastDecision = Self.describe(decision)
                }
                self.snapshot.retainedBuffers = self.frames.retainedCount
                self.snapshot.supersededFrames = self.frames.supersededCount
            }
        })
    }

    private func startConsumer(_ coordinator: ObservationCoordinator) {
        tasks.append(Task { [weak self, frames, clock] in
            var signals = coordinator.workSignals.makeAsyncIterator()
            while !Task.isCancelled {
                guard let (observation, revision) = try? await coordinator.takeScoped(.model) else { return }
                guard observation.requiresProcessing else {
                    // Unchanged, deferred, busy, nothing yet or released: wait for
                    // the next frame or deferral expiry. Never poll.
                    guard await signals.next() != nil else { return }
                    continue
                }
                // Process exactly the pixels this ticket describes. If they were
                // superseded or released, requeue the changes and wait for the
                // next frame rather than retrying the same one.
                guard case .claimed = frames.claim(sequence: observation.frameSequence) else {
                    _ = try? await coordinator.acknowledge(.model, ticket: observation.ticket, outcome: .failed)
                    self?.snapshot.requeuedObservations += 1
                    guard await signals.next() != nil else { return }
                    continue
                }
                var regions: [CGRect] = []
                for region in observation.regions {
                    if let rect = try? await coordinator.mapToWindow(region, geometryRevision: revision) {
                        regions.append(rect)
                    }
                }
                let age = Double(CaptureTimeline.age(now: clock.now(), frameTime: observation.frameTime)) / 1_000_000
                guard let self else { return }
                self.highlightedRegions = regions
                self.snapshot.lastObservation = Self.describe(observation)
                self.snapshot.lastObservationAgeMilliseconds = age
                self.snapshot.processedObservations += 1
                self.snapshot.retainedBuffers = frames.retainedCount
                let delay = self.consumerDelay
                if delay > .zero { try? await Task.sleep(for: delay) }
                frames.endProcessing()
                _ = try? await coordinator.acknowledge(.model, ticket: observation.ticket, outcome: .processed)
            }
        })
    }

    private func startWindowTracking(_ coordinator: ObservationCoordinator) {
        let number = target.windowNumber
        let lookup = windowLookup
        tasks.append(Task { [weak self] in
            // Diagnostics-only bounds check while a session is active. Stops with the session.
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(250))
                guard let self, !Task.isCancelled else { return }
                guard let window = lookup(number), window.processID == self.target.processID else {
                    await self.stop(reason: .targetLost)
                    return
                }
                let scale = self.scaleLookup(window.bounds) ?? self.outputScale
                let resized = window.bounds.size != self.windowFrame.size
                let rescaled = scale != self.outputScale
                if window.bounds != self.windowFrame || rescaled {
                    self.windowFrame = window.bounds
                    self.outputScale = scale
                    if resized || rescaled {
                        // A new output size (also after moving to a display with
                        // another scale): old queued samples must not be mapped
                        // through the new window size.
                        do {
                            try await coordinator.windowBoundsChanged(origin: window.bounds.origin, size: window.bounds.size, scaleChanged: rescaled)
                        } catch {
                            await self.stop(reason: .captureLost)
                            return
                        }
                        guard let generation = await self.capture?.updateOutput(windowSize: window.bounds.size, scale: scale) else {
                            await self.stop(reason: .captureLost)
                            return
                        }
                        await coordinator.outputUpdated(generation: generation)
                    } else {
                        try? await coordinator.windowBoundsChanged(origin: window.bounds.origin, size: window.bounds.size)
                    }
                }
                if let stats = try? await coordinator.stats() { self.snapshot.stats = stats }
                self.snapshot.retainedBuffers = self.frames.retainedCount
                self.snapshot.footprintBytes = ProcessMetrics.physicalFootprint()
            }
        })
    }

    static func describe(_ observation: Observation) -> String {
        switch observation.kind {
        case .full: "Full frame #\(observation.frameSequence) (\(describe(observation.fullReason)))"
        case .regions: "\(observation.regions.count) region(s) from frame #\(observation.frameSequence)"
        default: "\(observation.kind)"
        }
    }

    static func describe(_ reason: FullReason) -> String {
        switch reason {
        case .none: "none"
        case .baseline: "new baseline"
        case .manyChanges: "many changes"
        case .unknownDamage: "unknown damage"
        case .discontinuity: "discontinuity"
        case .geometryChanged: "geometry changed"
        }
    }

    static func describe(_ decision: FrameDecision) -> String {
        "\(decision.disposition), \(decision.changedRegions) region(s), \(decision.changedArea) px"
    }

    static func describe(_ error: any Error) -> String {
        if let error = error as? CoreError { return "Core error: \(error)" }
        return (error as NSError).localizedDescription
    }
}

extension DiagnosticsSession {
    /// Production capture: looks up the selected window in ScreenCaptureKit.
    /// This is the call that may show the Screen Recording prompt, so it runs
    /// only after the user starts visual diagnostics.
    public static func screenCaptureFactory(target: WindowDescriptor) -> CaptureFactory {
        { clock, frames, onSample, onStop in
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            guard let window = content.windows.first(where: { $0.windowID == target.windowNumber && $0.owningApplication?.processID == target.processID }) else {
                throw CoreError.unavailable
            }
            return WindowCaptureService(window: window, clock: clock, frames: frames, onSample: onSample, onStop: onStop)
        }
    }
}
