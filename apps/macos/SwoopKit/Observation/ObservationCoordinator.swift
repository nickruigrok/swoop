import CoreGraphics

/// Starts and stops the platform capture stream on the core's command.
public protocol CaptureStreamControlling: AnyObject, Sendable {
    /// Starts the stream. If `stopCapture()` is called while this is suspended,
    /// the stream this call started must be stopped before it returns
    /// (conforming types throw `CancellationError` in that case).
    func startCapture() async throws
    /// Stops the stream and releases every retained buffer. Idempotent.
    func stopCapture() async
    /// The selected window changed size or moved to a display with another
    /// scale; the stream reconfigures its output. Returns the output generation
    /// that samples rendered with the new configuration carry, or nil if the
    /// output was not reconfigured.
    func updateOutput(windowSize: CGSize, scale: CGFloat) async -> UInt64?
}

extension CaptureStreamControlling {
    public func updateOutput(windowSize: CGSize, scale: CGFloat) async -> UInt64? { nil }
}

/// One captured sample as the capture adapter reports it, before scoping.
public struct CapturedSample: Equatable, Sendable {
    /// Assigned in the capture callback: +1 per delivered sample, so the core
    /// can detect samples dropped between the callback and the coordinator.
    public var sequence: UInt64
    /// Session-relative nanoseconds.
    public var captureTime: UInt64
    public var status: FrameStatus
    public var pixelWidth: UInt32
    public var pixelHeight: UInt32
    /// Window content inside the image in pixels; nil when metadata is missing.
    /// A complete sample without it has unknown geometry and is never mapped.
    public var contentRect: PixelRect?
    /// Changed areas in pixels; nil when metadata is missing (unknown damage).
    public var dirtyRects: [PixelRect]?
    /// Output configuration the capture had applied when this sample arrived
    /// (see ``CaptureStreamControlling/updateOutput(windowSize:scale:)``).
    public var outputGeneration: UInt64

    public init(sequence: UInt64, captureTime: UInt64, status: FrameStatus, pixelWidth: UInt32, pixelHeight: UInt32, contentRect: PixelRect?, dirtyRects: [PixelRect]?, outputGeneration: UInt64 = 0) {
        self.sequence = sequence
        self.captureTime = captureTime
        self.status = status
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
        self.contentRect = contentRect
        self.dirtyRects = dirtyRects
        self.outputGeneration = outputGeneration
    }
}

/// Events for diagnostics. They carry counters and geometry only, never content.
public enum ObservationEvent: Sendable {
    case captureStarted
    case captureStopped
    case captureFailed(String)
    case geometryChanged(revision: UInt64, transform: WindowTransform)
    case frame(sequence: UInt64, decision: FrameDecision)
    case scopeEnded(ScopeEndReason)
}

/// The serialized owner of one core engine on macOS.
///
/// All engine calls happen on this actor. The coordinator applies the core's
/// capture commands, keeps geometry revisions in step with the captured
/// window and schedules deadline polls without busy-waiting.
///
/// The actor is reentrant across native capture calls, so every start is
/// tagged with a generation: a start that resumes after a stop, scope end or
/// replacement neither reports success nor ends the scope with its error, and
/// it stops the stream it started.
public actor ObservationCoordinator {
    public struct Scope: Equatable, Sendable {
        public let sessionID: UInt64
        public let targetID: UInt64
        public var geometryRevision: UInt64
        public var transform: WindowTransform
    }

    private let engine: CoreEngine
    private let now: @Sendable () -> UInt64
    private var capture: (any CaptureStreamControlling)?
    /// Bumped by every native start and stop.
    private var captureGeneration: UInt64 = 0
    /// The capture whose start is the newest one not followed by a stop.
    private var startedCapture: (any CaptureStreamControlling)?
    private var geometryTrust = GeometryTrust.unconfirmed
    private var minimumOutputGeneration: UInt64 = 0
    private var deadlineTask: Task<Void, Never>?
    private var wakeTask: Task<Void, Never>?
    private let eventContinuation: AsyncStream<ObservationEvent>.Continuation
    private let signalContinuation: AsyncStream<Void>.Continuation

    public private(set) var scope: Scope?

    /// Whether the scope's transform describes where the window sits in the image.
    private enum GeometryTrust: Equatable {
        /// Only the caller's initial transform; no sample has confirmed it yet.
        case unconfirmed
        /// The newest complete sample reported its content rectangle.
        case known
        /// A complete sample arrived without a usable content rectangle.
        /// Recovery commits a new revision, so consumers start from a fresh baseline.
        case lost
        /// Dimensions alone cannot distinguish frames at the same resolution cap.
        case awaitingOutput

        /// A usable sample must commit a new revision even if it matches the transform.
        var needsCommit: Bool {
            switch self {
            case .lost, .awaitingOutput: true
            case .unconfirmed, .known: false
            }
        }
    }

    /// Diagnostics events in order.
    public nonisolated let events: AsyncStream<ObservationEvent>
    /// Yields when new observation work may be available (a frame arrived or a
    /// deferral expired). Coalesced: at most one pending signal.
    public nonisolated let workSignals: AsyncStream<Void>

    public init(releaseGrace: UInt64? = nil, now: @escaping @Sendable () -> UInt64) throws {
        engine = try CoreEngine(releaseGrace: releaseGrace)
        self.now = now
        (events, eventContinuation) = AsyncStream.makeStream(of: ObservationEvent.self, bufferingPolicy: .bufferingNewest(256))
        (workSignals, signalContinuation) = AsyncStream.makeStream(of: Void.self, bufferingPolicy: .bufferingNewest(1))
    }

    deinit {
        deadlineTask?.cancel()
        wakeTask?.cancel()
        eventContinuation.finish()
        signalContinuation.finish()
    }

    public func setCapabilities(_ capabilities: CapabilitySnapshot) async throws {
        let update = try engine.setCapabilities(capabilities, now: now())
        // The core ends the scope when target selection is lost (even while
        // the stream is idle) or when capture is lost while streaming.
        let targetLost = capabilities[.targetSelection] != .available
        let scopeEnded = scope != nil && (targetLost || update.command == .stop)
        if scopeEnded { scope = nil }
        await apply(update)
        if scopeEnded {
            capture = nil
            wakeTask?.cancel()
            eventContinuation.yield(.scopeEnded(targetLost ? .targetLost : .captureLost))
        }
    }

    /// Starts observing a newly selected window. Ends any previous scope.
    public func begin(sessionID: UInt64, targetID: UInt64, transform: WindowTransform, capture: any CaptureStreamControlling) async throws {
        let update = try engine.beginScope(sessionID: sessionID, targetID: targetID, geometryRevision: 1, transform: transform, now: now())
        await apply(update)
        self.capture = capture
        geometryTrust = .unconfirmed
        minimumOutputGeneration = 0
        scope = Scope(sessionID: sessionID, targetID: targetID, geometryRevision: 1, transform: transform)
        eventContinuation.yield(.geometryChanged(revision: 1, transform: transform))
    }

    /// Ends the scope immediately: stops capture and invalidates outstanding work.
    public func end(_ reason: ScopeEndReason) async {
        guard scope != nil else { return }
        let update = (try? engine.endScope(reason: reason, now: now())) ?? CaptureUpdate(command: .stop, nextDeadline: nil)
        scope = nil
        await apply(update)
        capture = nil
        wakeTask?.cancel()
        eventContinuation.yield(.scopeEnded(reason))
    }

    /// A consumer that reattaches within the grace period needs a fresh full
    /// observation of the newest frame, which a static window never follows
    /// with another frame, so acquiring raises a work signal.
    public func acquire(_ consumer: ObservationConsumer) async throws {
        await apply(try engine.acquireCapture(consumer, now: now()))
        signalContinuation.yield()
    }

    public func release(_ consumer: ObservationConsumer) async throws {
        await apply(try engine.releaseCapture(consumer, now: now()))
    }

    /// Records a new window position or size reported by the window list.
    ///
    /// A resize or scale change requires a reconfiguration, including changes
    /// that leave the capped dimensions unchanged. Wait for outputUpdated.
    public func windowBoundsChanged(origin: CGPoint, size: CGSize, scaleChanged: Bool = false) throws {
        guard var scope else { return }
        let resized = scope.transform.windowSize != size
        guard resized || scaleChanged || scope.transform.windowOrigin != origin else { return }
        scope.transform.windowOrigin = origin
        scope.transform.windowSize = size
        try commitGeometry(scope.transform)
        if resized || scaleChanged {
            geometryTrust = .awaitingOutput
        }
    }

    /// The capture applied its new output configuration: samples carrying
    /// `generation` or later were rendered with it.
    public func outputUpdated(generation: UInt64) {
        guard geometryTrust == .awaitingOutput, generation > minimumOutputGeneration else { return }
        minimumOutputGeneration = generation
        geometryTrust = .lost
    }

    /// Scopes and submits one captured sample. Geometry changes visible in the
    /// sample (new pixel size or content rectangle) bump the revision first.
    ///
    /// A complete sample without a usable content rectangle is never applied
    /// through a guessed transform: it is submitted as a blank sample (a
    /// discontinuity) and mapping is withheld until a sample reports its
    /// content rectangle again, which starts a new revision and a fresh baseline.
    @discardableResult
    public func ingest(_ sample: CapturedSample) throws -> FrameDecision? {
        guard let current = scope else { return nil }
        var status = sample.status
        // Zero or out-of-range sizes are never usable pixels; the core would
        // reject sizes above its limit, so they are reported as zero.
        let validSize = sample.pixelWidth > 0 && sample.pixelHeight > 0
            && sample.pixelWidth <= PixelRect.maximumDimension && sample.pixelHeight <= PixelRect.maximumDimension
        let pixelWidth = sample.pixelWidth <= PixelRect.maximumDimension ? sample.pixelWidth : 0
        let pixelHeight = sample.pixelHeight <= PixelRect.maximumDimension ? sample.pixelHeight : 0
        if sample.status == .complete,
           geometryTrust == .awaitingOutput || sample.outputGeneration < minimumOutputGeneration {
            // Queued from the output before the resize: never applied through
            // the new window size. A discontinuity until the new output arrives.
            status = .blank
        } else if sample.status == .complete, !validSize {
            if geometryTrust == .known { geometryTrust = .lost }
            status = .blank
        } else if sample.status == .complete {
            let image = PixelRect(x: 0, y: 0, width: sample.pixelWidth, height: sample.pixelHeight)
            if let content = sample.contentRect, content.width > 0, content.height > 0, Self.contains(image, content) {
                if geometryTrust.needsCommit
                    || sample.pixelWidth != current.transform.imageWidth
                    || sample.pixelHeight != current.transform.imageHeight
                    || content != current.transform.content {
                    var transform = current.transform
                    transform.imageWidth = sample.pixelWidth
                    transform.imageHeight = sample.pixelHeight
                    transform.content = content
                    try commitGeometry(transform)
                }
                geometryTrust = .known
            } else {
                if geometryTrust == .known { geometryTrust = .lost }
                status = .blank
            }
        }
        guard let scope else { return nil }
        // Damage the core would reject (too many or out-of-range rectangles) is unknown.
        let damageKind: DamageKind
        if let rects = sample.dirtyRects, rects.count <= PixelRect.maximumDamageInput, rects.allSatisfy(\.isWithinCoreLimits) {
            damageKind = .known
        } else {
            damageKind = .unknown
        }
        let frame = FrameMetadata(
            sequence: sample.sequence,
            captureTime: sample.captureTime,
            sessionID: scope.sessionID,
            targetID: scope.targetID,
            geometryRevision: scope.geometryRevision,
            pixelWidth: pixelWidth,
            pixelHeight: pixelHeight,
            status: status,
            damageKind: damageKind,
            damage: damageKind == .known && status == .complete ? (sample.dirtyRects ?? []) : []
        )
        let decision = try engine.submit(frame)
        eventContinuation.yield(.frame(sequence: sample.sequence, decision: decision))
        if decision.disposition != .stale && decision.disposition != .idle {
            signalContinuation.yield()
        }
        return decision
    }

    public func take(_ consumer: ObservationConsumer) throws -> Observation {
        let observation = try engine.takeObservation(consumer, now: now())
        if observation.kind == .deferred, let retryAt = observation.retryAt {
            scheduleWake(at: retryAt)
        }
        return observation
    }

    /// Takes an observation together with the geometry revision it belongs to,
    /// so regions can be mapped through exactly that transform.
    public func takeScoped(_ consumer: ObservationConsumer) throws -> (observation: Observation, geometryRevision: UInt64) {
        let observation = try take(consumer)
        guard let scope else { throw CoreError.invalidState }
        return (observation, scope.geometryRevision)
    }

    /// Takes an observation together with the scope it belongs to. Every
    /// geometry change resets the core's newest frame, so the transform
    /// describes the observed frame's pixels.
    public func takeInScope(_ consumer: ObservationConsumer) throws -> (observation: Observation, scope: Scope) {
        let observation = try take(consumer)
        guard let scope else { throw CoreError.invalidState }
        return (observation, scope)
    }

    /// Requeued work does not raise a work signal: the consumer that failed
    /// already knows, and waiting for the next frame or deferral keeps a
    /// consumer whose pixels are gone from spinning on the same frame.
    public func acknowledge(_ consumer: ObservationConsumer, ticket: UInt64, outcome: ConsumeOutcome) throws -> AckResult {
        try engine.acknowledge(consumer, ticket: ticket, outcome: outcome)
    }

    public func stats() throws -> ObservationStats {
        try engine.stats()
    }

    /// Maps capture pixels to window points through exactly `geometryRevision`.
    /// Throws ``CoreError/unavailable`` while no sample has reported where the
    /// window sits in the image.
    public func mapToWindow(_ rect: PixelRect, geometryRevision: UInt64) throws -> CGRect {
        guard geometryTrust == .known else { throw CoreError.unavailable }
        return try engine.mapToWindow(rect, geometryRevision: geometryRevision)
    }

    // MARK: - Private

    private func commitGeometry(_ transform: WindowTransform) throws {
        guard var scope else { return }
        let revision = scope.geometryRevision + 1
        try engine.updateGeometry(revision: revision, transform: transform, now: now())
        scope.geometryRevision = revision
        scope.transform = transform
        self.scope = scope
        eventContinuation.yield(.geometryChanged(revision: revision, transform: transform))
    }

    private func apply(_ update: CaptureUpdate) async {
        // Schedule before any native call suspends, so a resumed older update
        // never replaces a deadline set by a newer one.
        scheduleDeadline(update.nextDeadline)
        switch update.command {
        case .start:
            await startCapture()
        case .restart:
            await stopCapture()
            await startCapture()
        case .stop:
            await stopCapture()
        case .none:
            break
        }
    }

    private func startCapture() async {
        guard let target = capture else { return }
        captureGeneration &+= 1
        let generation = captureGeneration
        startedCapture = target
        do {
            try await target.startCapture()
        } catch {
            // A superseded start's error belongs to a stream nobody wants any more.
            guard generation == captureGeneration else { return }
            startedCapture = nil
            eventContinuation.yield(.captureFailed(String(describing: type(of: error))))
            await end(.captureLost)
            return
        }
        guard generation == captureGeneration else {
            // Stopped, ended or replaced while starting. Unless the same capture
            // was started again (it tracks its own streams), stop what this call started.
            if startedCapture !== target { await target.stopCapture() }
            return
        }
        eventContinuation.yield(.captureStarted)
    }

    private func stopCapture() async {
        captureGeneration &+= 1
        startedCapture = nil
        await capture?.stopCapture()
        eventContinuation.yield(.captureStopped)
    }

    private func scheduleDeadline(_ deadline: UInt64?) {
        deadlineTask?.cancel()
        deadlineTask = nil
        guard let deadline else { return }
        let currentTime = now()
        let delay = deadline > currentTime ? deadline - currentTime : 0
        deadlineTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: delay)
            guard !Task.isCancelled else { return }
            await self?.pollDeadlines()
        }
    }

    private func pollDeadlines() async {
        guard let update = try? engine.poll(now: now()) else { return }
        await apply(update)
    }

    private func scheduleWake(at time: UInt64) {
        wakeTask?.cancel()
        let currentTime = now()
        let delay = time > currentTime ? time - currentTime : 0
        wakeTask = Task { [weak self, signalContinuation] in
            try? await Task.sleep(nanoseconds: delay)
            guard !Task.isCancelled, self != nil else { return }
            signalContinuation.yield()
        }
    }

    private static func contains(_ outer: PixelRect, _ inner: PixelRect) -> Bool {
        Int64(inner.x) >= Int64(outer.x) && Int64(inner.y) >= Int64(outer.y)
            && Int64(inner.x) + Int64(inner.width) <= Int64(outer.x) + Int64(outer.width)
            && Int64(inner.y) + Int64(inner.height) <= Int64(outer.y) + Int64(outer.height)
    }
}
