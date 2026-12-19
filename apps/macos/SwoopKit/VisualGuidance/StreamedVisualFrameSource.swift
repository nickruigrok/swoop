import CoreGraphics
import CoreVideo
import Darwin
import Foundation
import os
@preconcurrency import ScreenCaptureKit

/// Bounds for serving window images from a stream.
public struct StreamedFrameLimits: Sendable, Equatable {
    /// How long the stream keeps capturing after a step ends. The core stops
    /// it once this passes without another step; the panel states it.
    public var idleGrace: Duration = .seconds(20)
    /// The longest one step waits for a frame presented after its checks
    /// (first frame, motion settling, a resize) before it takes one screenshot.
    public var frameWait: Duration = .milliseconds(750)
    /// Once the stream showed only pixels from before the step (a static
    /// window), how long the step waits for newer ones before its screenshot.
    public var staleFrameWait: Duration = .milliseconds(150)

    public init() {}
}

/// Counters for tests and diagnostics. Never contain content.
public struct StreamedFrameCounters: Sendable, Equatable {
    /// Streams started.
    public var streamStarts = 0
    /// Frames copied out of the stream and returned for a step.
    public var framesCopied = 0
    /// Frames never used: presented before the step's checks, without a
    /// trustworthy presentation time, or overtaken by a later sample.
    public var framesRejected = 0
    /// Steps that took a screenshot through the fallback source.
    public var screenshots = 0
}

/// The window a step asks the stream for: the acquirer's fresh identity with
/// the session's frame, and the display scale the output is configured for.
public struct StreamedCaptureRequest: Sendable, Equatable {
    public let identity: VisualWindowIdentity
    public let tolerance: CGFloat
    public let scale: CGFloat
}

/// Creates the selected window's stream for one opt-in. It must fail unless
/// the window matches `request` (number, process, bundle, frame within
/// tolerance, display scale), must configure the output for exactly the
/// request's size and scale, and must not start capturing. Injected so tests
/// never touch ScreenCaptureKit.
public typealias StreamedCaptureFactory = @Sendable (
    _ request: StreamedCaptureRequest,
    _ clock: SessionClock,
    _ frames: LatestFrameStore,
    _ onSample: @escaping @Sendable (CapturedSample) -> Void,
    _ onStop: @escaping @Sendable () -> Void
) async throws -> any CaptureStreamControlling

/// A ``VisualFrameSource`` that, under the separate continuous capture
/// opt-in, answers overview captures from one stream of the selected window
/// instead of a new screenshot for every step.
///
/// Nothing streams until it is armed and a step asks for an image after the
/// acquirer's checks passed; arming captures nothing by itself, and the
/// native stream only ever starts inside a step whose checks pass at that
/// moment. A step returns only pixels presented after its own checks began,
/// judged by the sample's presentation time in host time (the same timebase
/// as the step's instant), never by when a callback ran. A static window, a
/// frame without a trustworthy time, or a sample that arrives while a frame
/// is being taken gets one fresh screenshot instead. Superseded and rejected
/// pixels are acknowledged as failed, so the core keeps their damage.
///
/// Every privacy check stays with ``VisualGuidanceAcquirer``: `beforeScreenshot`
/// runs before the stream starts, immediately before the native start, while
/// waiting and before a frame is returned; the acquirer re-reads
/// Accessibility and the window after this returns, and each image is still
/// shown for approval before it is sent. A refusal or cancellation stops the
/// stream and releases every buffer, and is never answered by a screenshot.
///
/// Memory: pixels are retained only while a step waits (at most two buffers),
/// never between steps, and no copy is kept. Disarming, a refusal, the system
/// stopping the stream, a capture failure, the idle grace or deallocation
/// stop it. A stream that cannot start is not retried until the next opt-in.
/// Detail captures and any step while disarmed use the fallback unchanged.
///
/// Between steps nothing checks the frames the stream still receives during
/// its idle grace: they are dropped on arrival, and the owner must disarm as
/// soon as its privacy state refuses (see `SessionController`).
///
/// Lifetime: a stopped stream counts as streaming and capturing until its
/// native stop returned, and a replacement stream is created only after
/// every earlier one stopped.
public actor StreamedVisualFrameSource: VisualFrameSource {
    private struct Run {
        let id: UInt64
        let armGeneration: UInt64
        let window: VisualWindowIdentity
        let coordinator: ObservationCoordinator
        let capture: GatedWindowCapture
        let frames: LatestFrameStore
        let samples: AsyncStream<CapturedSample>.Continuation
        /// The newest sample the capture delivered, set before it is queued.
        let delivered: OSAllocatedUnfairLock<UInt64>
        /// The newest sample the coordinator has decided.
        var ingested: UInt64 = 0
        var tasks: [Task<Void, Never>] = []
        /// Window size and display scale the output is configured for.
        var windowSize: CGSize
        var scale: CGFloat
    }

    private struct Arming {
        var armed = false
        var generation: UInt64 = 0
    }

    private enum Candidate {
        case fresh(CapturedWindowImage)
        /// Presented before the step's checks began.
        case stale
        /// No trustworthy presentation time.
        case untimed
        /// Gone, or not the window at the step's size.
        case unusable
    }

    /// How long the stream keeps capturing after a step, as the panel states it.
    public nonisolated let idleGrace: Duration

    private nonisolated let fallback: any VisualFrameSource
    private let limits: StreamedFrameLimits
    private let scaleLookup: @Sendable (CGRect) async -> CGFloat?
    private let captureFactory: StreamedCaptureFactory
    private let hostNow: @Sendable () -> UInt64
    private let clock = SessionClock()
    private nonisolated let arming = OSAllocatedUnfairLock(initialState: Arming())
    private nonisolated let activity = CaptureActivityState()
    private var run: Run?
    private var lastRunID: UInt64 = 0
    /// The opt-in during which a stream failed to start or can't be trusted.
    private var unsupportedGeneration: UInt64?
    /// One step at a time uses the stream; a concurrent one takes a screenshot.
    private var stepInFlight = false
    private var signalled = false
    private var waiter: (id: UInt64, continuation: CheckedContinuation<Void, Never>, timeout: Task<Void, Never>)?
    private var lastWaiter: UInt64 = 0
    public private(set) var counters = StreamedFrameCounters()

    /// Test seams: run right after the step's awaits that may let samples in.
    struct StepHooks: Sendable {
        var afterTake: (@Sendable () async -> Void)?
        var afterAcknowledge: (@Sendable () async -> Void)?
        var afterRelease: (@Sendable () async -> Void)?
        /// After the step's last check, before it asks the core to start.
        var beforeAcquire: (@Sendable () async -> Void)?
        /// A new stream waits for an earlier one's stop to return.
        var awaitingPriorStop: (@Sendable () async -> Void)?
        /// The step served no frame from its latest observation and is about
        /// to wait for the next one.
        var beforeWait: (@Sendable () async -> Void)?
    }

    private var hooks = StepHooks()
    /// Teardowns whose native stop has not returned yet, by run.
    private var stopping: [UInt64: Task<Void, Never>] = [:]

    func setHooks(_ hooks: StepHooks) { self.hooks = hooks }

    /// - Parameters:
    ///   - fallback: Window lookups, permission and Secure Event Input, and
    ///     the screenshot whenever the stream can't answer.
    ///   - scale: The backing scale of the display showing a window frame.
    ///   - captureFactory: Creates the window's stream. Called only for a step
    ///     whose pre-screenshot check passed, so it never prompts.
    ///   - hostNow: Host time in `mach_absolute_time` units, the timebase of
    ///     the frame store's presentation times.
    public init(fallback: any VisualFrameSource = ScreenCaptureKitVisualSource(), limits: StreamedFrameLimits = StreamedFrameLimits(),
                scale: @escaping @Sendable (CGRect) async -> CGFloat?, captureFactory: @escaping StreamedCaptureFactory,
                hostNow: @escaping @Sendable () -> UInt64 = { mach_absolute_time() }) {
        self.fallback = fallback
        self.limits = limits
        self.idleGrace = limits.idleGrace
        self.scaleLookup = scale
        self.captureFactory = captureFactory
        self.hostNow = hostNow
    }

    deinit {
        guard let run else { return }
        run.samples.finish()
        for task in run.tasks { task.cancel() }
        run.frames.releaseAll()
        let coordinator = run.coordinator, capture = run.capture
        Task {
            await coordinator.end(.userStop)
            await capture.stopCapture()
        }
    }

    /// Arms streaming for window images of model goals, or disarms it.
    /// Disarming stops the stream and releases every buffer.
    public nonisolated func setArmed(_ armed: Bool) {
        let changed = arming.withLock { state in
            guard state.armed != armed else { return false }
            state.armed = armed
            state.generation &+= 1
            return true
        }
        if changed, !armed { Task { await self.reconcile() } }
    }

    /// Disarms and returns once every stream stopped and every frame was
    /// released, including a stop that an earlier disarm began.
    public func stop() async {
        setArmed(false)
        await reconcile()
        await priorStops()
    }

    /// Whether streaming is armed now (continuous capture is on).
    public nonisolated var isArmed: Bool { armedGeneration != nil }

    /// Whether the native stream is capturing now (starting, serving a step
    /// or in its idle grace). Read from any thread.
    public nonisolated var isCapturing: Bool { activity.isActive }

    /// Called from any thread whenever ``isCapturing`` may have changed.
    public nonisolated func onCaptureActivity(_ handler: (@Sendable (Bool) -> Void)?) {
        activity.setHandler(handler)
    }

    /// A stream exists, or one was torn down and its native stop has not returned.
    public var isStreaming: Bool { run != nil || !stopping.isEmpty }

    /// Whether a capture activity handler is installed (for tests).
    nonisolated var hasCaptureActivityHandler: Bool { activity.hasHandler }

    /// Pixel buffers currently retained (0...2).
    public var retainedImages: Int { run?.frames.retainedCount ?? 0 }

    public nonisolated func identity(of windowNumber: CGWindowID) async -> VisualWindowIdentity? {
        await fallback.identity(of: windowNumber)
    }

    public nonisolated func isSecureEventInputEnabled() -> Bool { fallback.isSecureEventInputEnabled() }

    public nonisolated func hasScreenCapturePermission() -> Bool { fallback.hasScreenCapturePermission() }

    public func capture(_ identity: VisualWindowIdentity, maxLongEdge: UInt32, tolerance: CGFloat,
                        beforeScreenshot: @escaping VisualPreScreenshotCheck) async throws(VisualGuidanceFailure) -> CapturedWindowImage {
        // The stream is configured for overviews; detail captures need a sharper source.
        if maxLongEdge == WindowCaptureService.maximumLongEdge,
           let image = try await streamedFrame(identity, tolerance: tolerance, check: beforeScreenshot) {
            return image
        }
        // A cancelled step takes nothing, not even the screenshot.
        guard !Task.isCancelled else { throw .cancelled }
        counters.screenshots += 1
        return try await fallback.capture(identity, maxLongEdge: maxLongEdge, tolerance: tolerance, beforeScreenshot: beforeScreenshot)
    }

    // MARK: Private

    private nonisolated var armedGeneration: UInt64? {
        arming.withLock { $0.armed ? $0.generation : nil }
    }

    /// Runs the step's check. A refusal (cancellation included) stops the
    /// stream and releases its buffers before it is rethrown. Does not
    /// suspend when the check passes.
    private func verify(_ check: VisualPreScreenshotCheck) async throws(VisualGuidanceFailure) {
        if let refusal = Self.refusal(check) {
            if let run { await teardown(run.id) }
            throw refusal
        }
    }

    /// Why the step may not go on now, if it may not: cancellation or its check.
    fileprivate static func refusal(_ check: VisualPreScreenshotCheck) -> VisualGuidanceFailure? {
        guard !Task.isCancelled else { return .cancelled }
        return checkRefusal(check)
    }

    /// The check's own refusal, if it refuses now. Cancellation is left to
    /// whoever runs it: the gate judges its own task's.
    fileprivate static func checkRefusal(_ check: VisualPreScreenshotCheck) -> VisualGuidanceFailure? {
        do throws(VisualGuidanceFailure) {
            try check()
            return nil
        } catch {
            return error
        }
    }

    /// The step's own refusal that kept its stream from starting: this step's
    /// cancellation, or what its check refused at either gate check, even if
    /// the check passes again by now. A withdrawn opt-in, a stop or a native
    /// failure is none, and the step may still take its screenshot.
    private func startRefusal(of run: Run) -> VisualGuidanceFailure? {
        if Task.isCancelled { return .cancelled }
        return run.capture.startRefusal
    }

    /// A frame of the window at `identity`'s size presented after this step's
    /// checks began, or nil when the stream can't supply one in time.
    private func streamedFrame(_ identity: VisualWindowIdentity, tolerance: CGFloat,
                               check: @escaping VisualPreScreenshotCheck) async throws(VisualGuidanceFailure) -> CapturedWindowImage? {
        guard let generation = armedGeneration, unsupportedGeneration != generation else {
            await reconcile()
            return nil
        }
        guard !stepInFlight else { return nil }
        stepInFlight = true
        defer { stepInFlight = false }
        // Permission, Secure Event Input, cancellation and the session before anything starts.
        try await verify(check)
        // The acquirer's semantic, privacy and identity checks for this step
        // all finished before this instant: only pixels presented after it count.
        let notBefore = hostNow()
        guard var current = try await running(for: identity, tolerance: tolerance, generation: generation, check: check) else { return nil }
        // A desktop-independent window's pixels change with its size and
        // display scale, never with its position.
        let scale = await scaleLookup(identity.frame) ?? current.scale
        try await verify(check)
        guard run?.id == current.id else { return nil }
        guard current.window.windowNumber == identity.windowNumber, current.window.processID == identity.processID,
              current.window.bundleIdentifier == identity.bundleIdentifier else {
            await teardown(current.id)
            return nil
        }
        if !Self.sameSize(current.windowSize, identity.frame.size, tolerance: tolerance) || scale != current.scale {
            guard await reconfigure(current, frame: identity.frame, scale: scale) else {
                await teardown(current.id, reason: .captureLost)
                return nil
            }
            guard let updated = run, updated.id == current.id else { return nil }
            current = updated
        }
        let coordinator = current.coordinator
        // Samples already delivered belong to frames presented before this step.
        let startSequence = current.delivered.withLock { $0 }
        current.frames.setRetaining(true)
        // A new check clears any earlier step's recorded refusal.
        current.capture.allowStarts { Self.checkRefusal(check) }
        defer {
            current.capture.allowStarts(nil)
            current.frames.setRetaining(false)
        }
        // Immediately before the native start may be requested; the gate
        // checks again right before it begins, the opt-in included.
        try await verify(check)
        await hooks.beforeAcquire?()
        do {
            try await coordinator.acquire(.model)
        } catch {
            let refusal = startRefusal(of: current)
            await teardown(current.id, reason: .captureLost)
            if let refusal { throw refusal }
            return nil
        }
        // A native start that failed or was refused ended the scope inside `acquire`.
        guard await coordinator.scope != nil else {
            // Read before the teardown's awaits: the check may pass again by
            // then, and a refusal is never answered by a screenshot.
            let refusal = startRefusal(of: current)
            let refused = current.capture.refusedStart
            // Only a native failure means this opt-in can't stream: a refusal,
            // a stop or a cancellation leaves the next clean step its stream.
            if !refused, refusal == nil { unsupportedGeneration = current.armGeneration }
            await teardown(current.id, reason: .captureLost)
            if let refusal { throw refusal }
            if refused { try await verify(check) }
            return nil
        }
        let deadline = ContinuousClock.now + limits.frameWait
        var staleDeadline: ContinuousClock.Instant?
        var image: CapturedWindowImage?
        var accepted: UInt64 = 0
        var failure: VisualGuidanceFailure?
        steps: while let latestRun = run, latestRun.id == current.id {
            if let refusal = Self.refusal(check) {
                failure = refusal
                break
            }
            // A delivered sample the core hasn't decided yet may end the current frame.
            let delivered = latestRun.delivered.withLock { $0 }
            if delivered > latestRun.ingested {
                guard await waitForWork(until: staleDeadline.map { min($0, deadline) } ?? deadline) else { break }
                continue
            }
            guard let (observation, scope) = try? await coordinator.takeInScope(.model) else { break }
            await hooks.afterTake?()
            // A sample (a blank one included) delivered while the observation
            // was taken may supersede it: never pair its pixels with that.
            guard isCurrent(current.id, delivered: delivered) else {
                if observation.requiresProcessing {
                    counters.framesRejected += 1
                    _ = try? await coordinator.acknowledge(.model, ticket: observation.ticket, outcome: .failed)
                }
                continue
            }
            if observation.requiresProcessing {
                let candidate = observation.frameSequence <= startSequence
                    ? .stale
                    : frame(for: observation, transform: scope.transform, run: current, size: identity.frame.size,
                            tolerance: tolerance, notBefore: notBefore)
                var fresh: CapturedWindowImage? = if case .fresh(let copy) = candidate { copy } else { nil }
                if fresh != nil, !isCurrent(current.id, delivered: delivered) { fresh = nil }
                // A failed observation keeps its damage for the next frame.
                _ = try? await coordinator.acknowledge(.model, ticket: observation.ticket, outcome: fresh == nil ? .failed : .processed)
                if fresh != nil { await hooks.afterAcknowledge?() }
                switch candidate {
                case .fresh:
                    // Overtaken before or during the acknowledgement: never these pixels.
                    guard let fresh, isCurrent(current.id, delivered: delivered) else {
                        counters.framesRejected += 1
                        continue
                    }
                    image = fresh
                    accepted = delivered
                    break steps
                case .stale:
                    counters.framesRejected += 1
                    let now = ContinuousClock.now
                    staleDeadline = staleDeadline ?? now + limits.staleFrameWait
                case .untimed:
                    // This stream can't show when its pixels were taken:
                    // screenshots until the next opt-in.
                    counters.framesRejected += 1
                    unsupportedGeneration = current.armGeneration
                    await teardown(current.id)
                    break steps
                case .unusable:
                    break
                }
            } else if observation.kind == .detached {
                break
            }
            // Nothing yet, motion, or old pixels: wait for the next frame or deferral.
            await hooks.beforeWait?()
            guard await waitForWork(until: staleDeadline.map { min($0, deadline) } ?? deadline) else { break }
        }
        // A refusal or cancellation stops the stream at once and is never
        // answered by a screenshot, a restart the gate refused included.
        if let failure = failure ?? startRefusal(of: current) {
            await teardown(current.id)
            throw failure
        }
        guard run?.id == current.id else {
            try await verify(check)
            return nil
        }
        // The core stops the stream once the idle grace passes without another step.
        try? await coordinator.release(.model)
        await hooks.afterRelease?()
        guard let image else { return nil }
        // Torn down, or a later sample delivered, during the release: one screenshot instead.
        guard isCurrent(current.id, delivered: accepted) else {
            counters.framesRejected += 1
            try await verify(check)
            return nil
        }
        try await verify(check)
        counters.framesCopied += 1
        return image
    }

    /// The run is still `id` and nothing was delivered after `delivered`.
    private func isCurrent(_ id: UInt64, delivered: UInt64) -> Bool {
        guard let run, run.id == id else { return false }
        return run.delivered.withLock { $0 } == delivered
    }

    /// The pixels of exactly the observed frame if they were presented after
    /// `notBefore` (host time) and show the window at `size`.
    private func frame(for observation: Observation, transform: WindowTransform, run: Run, size: CGSize, tolerance: CGFloat,
                       notBefore: UInt64) -> Candidate {
        guard Self.sameSize(transform.windowSize, size, tolerance: tolerance) else { return .unusable }
        guard case .claimed(let buffer) = run.frames.claim(sequence: observation.frameSequence) else { return .unusable }
        defer { run.frames.endProcessing() }
        guard let presented = run.frames.presentationTime(ofClaimed: observation.frameSequence) else { return .untimed }
        guard presented > notBefore else { return .stale }
        let width = Int(transform.imageWidth), height = Int(transform.imageHeight)
        guard CVPixelBufferGetWidth(buffer) == width, CVPixelBufferGetHeight(buffer) == height,
              let copy = ScreenCaptureKitVisualSource.copyImage(from: buffer) else { return .unusable }
        return .fresh(CapturedWindowImage(image: copy, configuredWidth: width, configuredHeight: height, status: .complete,
                                          contentRect: transform.content))
    }

    /// The stream for this opt-in, created if needed. Nil when it can't be.
    /// Throws the step's refusal after any suspension; nothing has started then.
    private func running(for identity: VisualWindowIdentity, tolerance: CGFloat, generation: UInt64,
                         check: VisualPreScreenshotCheck) async throws(VisualGuidanceFailure) -> Run? {
        if let run {
            if run.armGeneration == generation { return run }
            await teardown(run.id)
            guard self.run == nil else { return nil }
        }
        // A replacement never starts while an earlier stream is still stopping.
        if !stopping.isEmpty {
            await hooks.awaitingPriorStop?()
            await priorStops()
            guard run == nil, armedGeneration == generation else { return nil }
        }
        lastRunID &+= 1
        let id = lastRunID
        guard let scale = await scaleLookup(identity.frame) else {
            unsupportedGeneration = generation
            return nil
        }
        try await verify(check)
        guard let size = try? CoreEngine.recommendedCaptureSize(windowSize: identity.frame.size, scale: scale, maxLongEdge: WindowCaptureService.maximumLongEdge),
              let coordinator = try? ObservationCoordinator(releaseGrace: Self.nanoseconds(limits.idleGrace), now: { [clock] in clock.now() })
        else {
            unsupportedGeneration = generation
            return nil
        }
        let frames = LatestFrameStore()
        frames.setRetaining(false)
        // A burst beyond the buffer drops the oldest samples; the core sees the
        // sequence gap and asks for a full observation of the newest frame.
        let (samples, continuation) = AsyncStream.makeStream(of: CapturedSample.self, bufferingPolicy: .bufferingNewest(64))
        let delivered = OSAllocatedUnfairLock(initialState: UInt64(0))
        let native: any CaptureStreamControlling
        let request = StreamedCaptureRequest(identity: identity, tolerance: tolerance, scale: scale)
        do {
            native = try await captureFactory(request, clock, frames, { sample in
                delivered.withLock { $0 = max($0, sample.sequence) }
                continuation.yield(sample)
            }, { [weak self] in
                Task { await self?.teardown(id, reason: .captureLost) }
            })
        } catch {
            continuation.finish()
            frames.releaseAll()
            // A refusal during the lookup is the step's, not the stream's.
            if let refusal = Self.refusal(check) { throw refusal }
            unsupportedGeneration = generation
            return nil
        }
        // The lookup suspended: the session, permission and Secure Event Input
        // may have changed, or the step was cancelled. Nothing has started.
        if let refusal = Self.refusal(check) {
            continuation.finish()
            frames.releaseAll()
            throw refusal
        }
        // Disarmed, or another step started a stream, while the window was looked up.
        guard run == nil, armedGeneration == generation, lastRunID == id else {
            continuation.finish()
            frames.releaseAll()
            return nil
        }
        // The gate refuses a native start once this opt-in is withdrawn, even
        // while the step's start is queued in the core.
        let capture = GatedWindowCapture(native, activity: activity) { [arming] in
            arming.withLock { $0.armed && $0.generation == generation }
        }
        var started = Run(id: id, armGeneration: generation, window: identity, coordinator: coordinator, capture: capture,
                          frames: frames, samples: continuation, delivered: delivered, windowSize: identity.frame.size, scale: scale)
        started.tasks = [
            Task { [weak self] in
                for await sample in samples {
                    do {
                        try await coordinator.ingest(sample)
                    } catch {
                        await self?.teardown(id, reason: .captureLost)
                        return
                    }
                    await self?.ingested(sample.sequence, run: id)
                }
            },
            Task { [weak self] in
                for await _ in coordinator.workSignals { await self?.signal(id) }
            },
            Task { [weak self] in
                for await event in coordinator.events { await self?.observed(event, run: id) }
            },
        ]
        run = started
        counters.streamStarts += 1
        var capabilities = CapabilitySnapshot()
        capabilities[.targetSelection] = .available
        capabilities[.visualCapture] = .available
        let transform = WindowTransform(imageWidth: size.width, imageHeight: size.height,
                                        content: PixelRect(x: 0, y: 0, width: size.width, height: size.height),
                                        windowSize: identity.frame.size, windowOrigin: identity.frame.origin)
        do {
            try await coordinator.setCapabilities(capabilities)
            try await coordinator.begin(sessionID: UInt64.random(in: 1...UInt64.max), targetID: UInt64(identity.windowNumber),
                                        transform: transform, capture: capture)
        } catch {
            unsupportedGeneration = generation
            await teardown(id)
            return nil
        }
        return run?.id == id ? run : nil
    }

    private func reconfigure(_ current: Run, frame: CGRect, scale: CGFloat) async -> Bool {
        do {
            try await current.coordinator.windowBoundsChanged(origin: frame.origin, size: frame.size, scaleChanged: scale != current.scale)
        } catch {
            return false
        }
        // Frames queued before the new output are withheld until it applies.
        guard let generation = await current.capture.updateOutput(windowSize: frame.size, scale: scale) else { return false }
        await current.coordinator.outputUpdated(generation: generation)
        guard var updated = run, updated.id == current.id else { return false }
        updated.windowSize = frame.size
        updated.scale = scale
        run = updated
        return true
    }

    private func observed(_ event: ObservationEvent, run id: UInt64) async {
        guard let current = run, current.id == id else { return }
        switch event {
        case .captureFailed:
            // The stream can't run for this window: screenshots until the next
            // opt-in. A start the gate refused or that was cancelled is no
            // native failure: the step's refusal, if any, is its own.
            if !current.capture.refusedStart { unsupportedGeneration = current.armGeneration }
            await teardown(id, reason: .captureLost)
        case .scopeEnded:
            await teardown(id, reason: .captureLost)
        default:
            break
        }
    }

    /// Stops a stream that belongs to an earlier opt-in or to none.
    private func reconcile() async {
        guard let current = run, current.armGeneration != armedGeneration else { return }
        await teardown(current.id)
    }

    private func teardown(_ id: UInt64, reason: ScopeEndReason = .userStop) async {
        guard let current = run, current.id == id else {
            // A scope event may already have started this run’s shutdown.
            await stopping[id]?.value
            return
        }
        run = nil
        resumeWaiter()
        current.samples.finish()
        for task in current.tasks { task.cancel() }
        current.capture.allowStarts(nil)
        current.frames.setRetaining(false)
        current.frames.releaseAll()
        let coordinator = current.coordinator, capture = current.capture
        // Inherits this actor: the entry is gone before the task's value is.
        let stop = Task {
            await coordinator.end(reason)
            // Joins the core's stop if one is running; covers a start still
            // in flight when the scope ended.
            await capture.stopCapture()
            stopping[id] = nil
        }
        stopping[id] = stop
        await stop.value
    }

    /// Returns once every stream torn down so far has stopped.
    private func priorStops() async {
        while let next = stopping.values.first { await next.value }
    }

    // MARK: Waiting for frames

    private func ingested(_ sequence: UInt64, run id: UInt64) {
        guard var current = run, current.id == id else { return }
        current.ingested = max(current.ingested, sequence)
        run = current
        if current.ingested >= current.delivered.withLock({ $0 }) { signal(id) }
    }

    private func signal(_ id: UInt64) {
        guard run?.id == id else { return }
        signalled = true
        resumeWaiter()
    }

    /// Waits for the coordinator's next work signal. False on timeout,
    /// cancellation or teardown.
    private func waitForWork(until deadline: ContinuousClock.Instant) async -> Bool {
        if signalled {
            signalled = false
            return true
        }
        let remaining = deadline - ContinuousClock.now
        guard remaining > .zero, !Task.isCancelled else { return false }
        // Steps are single flight; a waiter left behind is resumed, never stranded.
        resumeWaiter()
        lastWaiter &+= 1
        let id = lastWaiter
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                let timeout = Task { [weak self] in
                    try? await Task.sleep(for: remaining)
                    await self?.resumeWaiter(id)
                }
                waiter = (id, continuation, timeout)
            }
        } onCancel: {
            Task { await self.resumeWaiter(id) }
        }
        defer { signalled = false }
        return signalled && !Task.isCancelled
    }

    private func resumeWaiter(_ id: UInt64? = nil) {
        guard let pending = waiter, id == nil || pending.id == id else { return }
        waiter = nil
        pending.timeout.cancel()
        pending.continuation.resume()
    }

    private static func sameSize(_ a: CGSize, _ b: CGSize, tolerance: CGFloat) -> Bool {
        abs(a.width - b.width) <= tolerance && abs(a.height - b.height) <= tolerance
    }

    private static func nanoseconds(_ duration: Duration) -> UInt64 {
        let (seconds, attoseconds) = duration.components
        return UInt64(max(seconds, 0)) * 1_000_000_000 + UInt64(max(attoseconds, 0) / 1_000_000_000)
    }
}

extension StreamedVisualFrameSource {
    /// The production stream factory: the window must be in the shareable
    /// content with the step's number, process and bundle identifier and the
    /// session's frame within tolerance, as for a screenshot, and on a display
    /// with the requested scale. The output is configured for exactly the
    /// request, so frames of any other size never count as complete.
    public static func screenCaptureFactory() -> StreamedCaptureFactory {
        { request, clock, frames, onSample, onStop in
            let identity = request.identity
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            guard let window = content.windows.first(where: { $0.windowID == identity.windowNumber }),
                  let owner = window.owningApplication, owner.processID == identity.processID,
                  owner.bundleIdentifier == identity.bundleIdentifier,
                  AccessibilityClassifier.framesMatch(window.frame, identity.frame, tolerance: request.tolerance),
                  CGFloat(SCContentFilter(desktopIndependentWindow: window).pointPixelScale) == request.scale
            else { throw CoreError.unavailable }
            let service = WindowCaptureService(window: window, clock: clock, frames: frames, onSample: onSample, onStop: onStop)
            guard await service.updateOutput(windowSize: identity.frame.size, scale: request.scale) != nil else { throw CoreError.unavailable }
            return service
        }
    }
}

/// Whether any of the window's native streams is capturing, for the panel's
/// indicator. Each gate owns its token, so one stream's stop never hides another.
final class CaptureActivityState: Sendable {
    private struct State {
        var lastToken: UInt64 = 0
        var active: Set<UInt64> = []
        var handler: (@Sendable (Bool) -> Void)?
    }

    private let state = OSAllocatedUnfairLock<State>(uncheckedState: State())

    var isActive: Bool { state.withLockUnchecked { !$0.active.isEmpty } }

    var hasHandler: Bool { state.withLockUnchecked { $0.handler != nil } }

    func setHandler(_ handler: (@Sendable (Bool) -> Void)?) {
        state.withLockUnchecked { $0.handler = handler }
    }

    /// A new token for one gate.
    func register() -> UInt64 {
        state.withLockUnchecked { state in
            state.lastToken &+= 1
            return state.lastToken
        }
    }

    /// Marks the stream of `token` capturing or stopped; reports a change of the whole.
    func set(_ token: UInt64, active: Bool) {
        let changed = state.withLockUnchecked { state -> (Bool, (@Sendable (Bool) -> Void)?)? in
            let before = !state.active.isEmpty
            if active { state.active.insert(token) } else { state.active.remove(token) }
            let after = !state.active.isEmpty
            return before == after ? nil : (after, state.handler)
        }
        if let (active, handler) = changed { handler?(active) }
    }
}

/// The window's stream behind a gate: the native start happens only while a
/// step allows it, its check passes and the opt-in is still current, checked
/// again right before the native call. Each check runs outside the lock, and
/// whatever it may have changed (the allowed step, a stop, the opt-in,
/// cancellation) is checked again after it. Activity covers every moment from
/// the native start request until the last native stop returned. A stop during
/// a start stops natively at once, joins the start and stops again if the start
/// registered its stream only after the first stop, so nothing keeps running
/// untracked; a stop during a failed start returns once its activity ended.
/// Concurrent and repeated stops share one stop, and a start waits for a stop
/// or start in progress, until its activity has ended.
final class GatedWindowCapture: CaptureStreamControlling, @unchecked Sendable {
    /// The step's refusal now, or nil when it may go on.
    typealias StartCheck = @Sendable () -> VisualGuidanceFailure?

    /// Test seams.
    struct Hooks: Sendable {
        /// A native start failed and released its stream; its activity has not ended yet.
        var startSettling: (@Sendable () async -> Void)?
    }

    /// How one native start ended.
    private struct Started: Sendable {
        /// The native start ran and succeeded: a stream may be running.
        var running: Bool
        /// The native start's error, or `CancellationError` for a refusal.
        var error: (any Error)?
        /// The stop that began before the start ended; it stops whatever the start left.
        var joined: Task<Void, Never>?
    }

    private struct State {
        var check: StartCheck?
        /// Identifies each installed step check. Teardown must preserve an in-flight refusal.
        var checkGeneration: UInt64 = 0
        var refused = false
        /// What the allowed step's check refused for the last start, kept
        /// until another step's check is allowed.
        var refusal: VisualGuidanceFailure?
        /// A native start was requested and no stop since.
        var live = false
        /// The native start in progress, until its activity is settled.
        var starting: Task<Started, Never>?
        /// The native stop in progress, until its activity ended.
        var stopping: Task<Void, Never>?
        var hooks = Hooks()
    }

    private let base: any CaptureStreamControlling
    private let activity: CaptureActivityState
    private let token: UInt64
    private let isCurrent: @Sendable () -> Bool
    private let state = OSAllocatedUnfairLock<State>(uncheckedState: State())

    /// - Parameter isCurrent: Whether the opt-in this stream belongs to still holds.
    init(_ base: any CaptureStreamControlling, activity: CaptureActivityState, isCurrent: @escaping @Sendable () -> Bool = { true }) {
        self.base = base
        self.activity = activity
        self.isCurrent = isCurrent
        token = activity.register()
    }

    func setHooks(_ hooks: Hooks) {
        state.withLockUnchecked { $0.hooks = hooks }
    }

    /// The step's check while it may start the stream; nil refuses every start.
    /// A new check forgets the refusal recorded for an earlier one; nil keeps
    /// it, so the step that was refused can still read it after a teardown.
    func allowStarts(_ check: StartCheck?) {
        state.withLockUnchecked { state in
            state.check = check
            if check != nil {
                state.checkGeneration &+= 1
                state.refusal = nil
            }
        }
    }

    /// The last start was refused by the gate, stopped while starting or
    /// cancelled, rather than failing natively.
    var refusedStart: Bool { state.withLockUnchecked { $0.refused } }

    /// What the allowed step's check refused at either gate check for the last
    /// start, even if it passes by now. Nil for an allowed start and for a
    /// refusal that was no check's: no step allowed, a stop, a withdrawn opt-in,
    /// cancellation.
    var startRefusal: VisualGuidanceFailure? { state.withLockUnchecked { $0.refusal } }

    func startCapture() async throws {
        // Never alongside a native start or stop of this stream, nor before
        // the activity they own has settled.
        while true {
            let pending = state.withLockUnchecked { ($0.stopping, $0.starting) }
            if let stopping = pending.0 {
                await stopping.value
            } else if let starting = pending.1 {
                _ = await starting.value
            } else {
                break
            }
        }
        let (check, generation) = state.withLockUnchecked { ($0.check, $0.checkGeneration) }
        // The callbacks run outside the lock; what they may have changed is
        // checked again below, and nothing suspends until the request.
        let refusal = Task.isCancelled ? nil : check?()
        let admitted = check != nil && refusal == nil && isCurrent() && !Task.isCancelled
        let native = state.withLockUnchecked { state -> Task<Started, Never>? in
            // Refused, stopped, replaced or started elsewhere while the check ran.
            guard admitted, state.check != nil, state.checkGeneration == generation, state.stopping == nil, state.starting == nil else {
                state.refused = true
                if let refusal, state.checkGeneration == generation { state.refusal = refusal }
                return nil
            }
            state.refused = false
            state.refusal = nil
            state.live = true
            // Registered before the lock is released, so any stop from now on joins it.
            let task = Task { await self.nativeStart() }
            state.starting = task
            return task
        }
        guard let native else { throw CancellationError() }
        let started = await withTaskCancellationHandler { await native.value } onCancel: { native.cancel() }
        if let joined = started.joined {
            // The stream this call started is stopped before it returns.
            await joined.value
            throw CancellationError()
        }
        if let error = started.error { throw error }
    }

    func stopCapture() async {
        await beginStop()?.value
    }

    /// Begins this stream's stop, or joins the stop in progress or a failed
    /// start that still owns its activity. Never suspends; the task returns
    /// once nothing this gate started keeps running or shows as capturing.
    func beginStop() -> Task<Void, Never>? {
        state.withLockUnchecked { state -> Task<Void, Never>? in
            if let stopping = state.stopping { return stopping }
            guard state.live else {
                // A start that failed has nothing to stop natively, but returning
                // before its activity ended would report a stop that hasn't
                // settled. It never waits for a stop, so joining it can't deadlock.
                guard let starting = state.starting else { return nil }
                return Task { _ = await starting.value }
            }
            state.live = false
            let starting = state.starting
            let stop = Task { [base] in
                // Stops a stream already registered; a start suspended in it
                // stops its own stream and fails.
                await base.stopCapture()
                // A start not yet registered found nothing to stop: once it
                // returns, stop exactly what it left running.
                if let starting, await starting.value.running {
                    await base.stopCapture()
                }
                self.stopped()
            }
            state.stopping = stop
            return stop
        }
    }

    func updateOutput(windowSize: CGSize, scale: CGFloat) async -> UInt64? {
        await base.updateOutput(windowSize: windowSize, scale: scale)
    }

    /// The native start, joined by any stop that begins before it settled.
    private func nativeStart() async -> Started {
        // The request hopped here: a stop, a withdrawn opt-in, a refusal or a
        // cancellation since the check prevents the native call.
        let (check, generation, stoppingBefore) = state.withLockUnchecked { ($0.check, $0.checkGeneration, $0.stopping != nil) }
        let refusal = stoppingBefore || Task.isCancelled ? nil : check?()
        // The check is a callback: no step allowed, a new step, a stop, an
        // opt-out or a cancellation while it ran also prevents the native call.
        let admitted = check != nil && !stoppingBefore && refusal == nil && isCurrent() && !Task.isCancelled
        let allowed = admitted && state.withLockUnchecked { state in
            state.check != nil && state.checkGeneration == generation && state.stopping == nil
        }
        var error: (any Error)? = CancellationError()
        if allowed {
            // Before the native call and before any stop's activity ends: a
            // stop joins this task, so its removal always comes later.
            activity.set(token, active: true)
            do {
                try await base.startCapture()
                error = nil
            } catch let failure {
                error = failure
            }
        }
        // A start cancelled while it ran, ending cooperatively or in any error,
        // is no native failure: the stream may still work for the next step.
        let cancelled = allowed && error != nil && (error is CancellationError || Task.isCancelled)
        let (joined, idle, hooks) = state.withLockUnchecked { state -> (Task<Void, Never>?, Bool, Hooks) in
            if !allowed || cancelled {
                state.refused = true
                if let refusal, state.checkGeneration == generation { state.refusal = refusal }
            }
            if let stopping = state.stopping {
                state.refused = true
                return (stopping, false, state.hooks)
            }
            guard error != nil else { return (nil, false, state.hooks) }
            // Nothing runs: a stop from now on has nothing to stop natively,
            // and joins this task until its activity ended.
            state.live = false
            return (nil, allowed, state.hooks)
        }
        // A failed start ends its own activity, before a restart can begin.
        if idle {
            await hooks.startSettling?()
            activity.set(token, active: false)
        }
        state.withLockUnchecked { $0.starting = nil }
        return Started(running: allowed && error == nil, error: error, joined: joined)
    }

    private func stopped() {
        // The activity ends before a waiting restart may begin: they share the token.
        activity.set(token, active: false)
        state.withLockUnchecked { $0.stopping = nil }
    }
}
