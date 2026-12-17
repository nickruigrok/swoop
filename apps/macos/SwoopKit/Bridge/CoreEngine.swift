import CoreGraphics
internal import CSwoopCore

/// Swift wrapper around one portable core engine instance.
///
/// Not thread-safe and deliberately not `Sendable`: exactly one serialized
/// owner (an actor) may use an instance. All times are session-relative
/// monotonic nanoseconds that never decrease.
public final class CoreEngine {
    private let handle: OpaquePointer

    /// The ABI version this app was compiled against.
    public static let expectedABIVersion = UInt32(SWOOP_ABI_VERSION)

    /// The ABI version of the linked core library.
    public static var linkedABIVersion: UInt32 { swoop_abi_version() }

    /// Size and alignment the core reports for a header struct tag.
    public static func layout(ofStructTag tag: Int32) -> (size: Int, alignment: Int) {
        (swoop_abi_struct_size(UInt32(tag)), swoop_abi_struct_align(UInt32(tag)))
    }

    /// - Parameters:
    ///   - releaseGrace: Reuse period after the last consumer releases capture. `nil` uses the core default (500 ms).
    ///   - motionSettle: Quiet period after which motion counts as settled. `nil` uses the default (100 ms).
    public init(releaseGrace: UInt64? = nil, motionSettle: UInt64? = nil) throws {
        guard Self.linkedABIVersion == Self.expectedABIVersion else { throw CoreError.abiMismatch }
        var config = SwoopEngineConfig()
        config.abi_version = Self.expectedABIVersion
        config.struct_size = UInt32(MemoryLayout<SwoopEngineConfig>.size)
        config.release_grace_ns = releaseGrace ?? 0
        config.motion_settle_ns = motionSettle ?? 0
        var created: OpaquePointer?
        try CoreError.check(swoop_engine_create(&config, &created))
        guard let created else { throw CoreError.nullPointer }
        handle = created
    }

    deinit {
        swoop_engine_destroy(handle)
    }

    public func setCapabilities(_ capabilities: CapabilitySnapshot, now: UInt64) throws -> CaptureUpdate {
        var raw = capabilities.raw
        var update = SwoopCaptureUpdate()
        try CoreError.check(swoop_engine_set_capabilities(handle, &raw, now, &update))
        return CaptureUpdate(update)
    }

    public func beginScope(sessionID: UInt64, targetID: UInt64, geometryRevision: UInt64, transform: WindowTransform, now: UInt64) throws -> CaptureUpdate {
        var scope = SwoopScope(session_id: sessionID, target_id: targetID, geometry_revision: geometryRevision, transform: transform.raw)
        var update = SwoopCaptureUpdate()
        try CoreError.check(swoop_engine_begin_scope(handle, &scope, now, &update))
        return CaptureUpdate(update)
    }

    public func updateGeometry(revision: UInt64, transform: WindowTransform, now: UInt64) throws {
        var raw = transform.raw
        try CoreError.check(swoop_engine_update_geometry(handle, revision, &raw, now))
    }

    public func endScope(reason: ScopeEndReason, now: UInt64) throws -> CaptureUpdate {
        var update = SwoopCaptureUpdate()
        try CoreError.check(swoop_engine_end_scope(handle, reason.rawValue, now, &update))
        return CaptureUpdate(update)
    }

    public func acquireCapture(_ consumer: ObservationConsumer, now: UInt64) throws -> CaptureUpdate {
        var update = SwoopCaptureUpdate()
        try CoreError.check(swoop_engine_acquire_capture(handle, consumer.rawValue, now, &update))
        return CaptureUpdate(update)
    }

    public func releaseCapture(_ consumer: ObservationConsumer, now: UInt64) throws -> CaptureUpdate {
        var update = SwoopCaptureUpdate()
        try CoreError.check(swoop_engine_release_capture(handle, consumer.rawValue, now, &update))
        return CaptureUpdate(update)
    }

    public func poll(now: UInt64) throws -> CaptureUpdate {
        var update = SwoopCaptureUpdate()
        try CoreError.check(swoop_engine_poll(handle, now, &update))
        return CaptureUpdate(update)
    }

    public func submit(_ frame: FrameMetadata) throws -> FrameDecision {
        var raw = SwoopFrame(
            sequence: frame.sequence,
            capture_time_ns: frame.captureTime,
            session_id: frame.sessionID,
            target_id: frame.targetID,
            geometry_revision: frame.geometryRevision,
            pixel_width: frame.pixelWidth,
            pixel_height: frame.pixelHeight,
            status: frame.status.rawValue,
            damage_kind: frame.damageKind.rawValue
        )
        var decision = SwoopFrameDecision()
        let damage = frame.damage.map(\.raw)
        let status = damage.withUnsafeBufferPointer { buffer in
            swoop_engine_submit_frame(handle, &raw, buffer.baseAddress, buffer.count, &decision)
        }
        try CoreError.check(status)
        return FrameDecision(decision)
    }

    public func takeObservation(_ consumer: ObservationConsumer, now: UInt64) throws -> Observation {
        var raw = SwoopObservation()
        let capacity = Int(SWOOP_MAX_REGIONS)
        var regions = [SwoopPixelRect](repeating: SwoopPixelRect(), count: capacity)
        let status = regions.withUnsafeMutableBufferPointer { buffer in
            swoop_engine_take_observation(handle, consumer.rawValue, now, &raw, buffer.baseAddress, buffer.count)
        }
        try CoreError.check(status)
        let count = min(Int(raw.region_count), capacity)
        return Observation(
            kind: ObservationKind(rawValue: raw.kind) ?? .nothingAvailable,
            fullReason: FullReason(rawValue: raw.full_reason) ?? .none,
            ticket: raw.ticket,
            frameSequence: raw.frame_sequence,
            frameTime: raw.frame_time_ns,
            retryAt: raw.retry_at_ns == UInt64.max ? nil : raw.retry_at_ns,
            regions: regions.prefix(count).map(PixelRect.init)
        )
    }

    public func acknowledge(_ consumer: ObservationConsumer, ticket: UInt64, outcome: ConsumeOutcome) throws -> AckResult {
        var result: UInt32 = 0
        try CoreError.check(swoop_engine_acknowledge(handle, consumer.rawValue, ticket, outcome.rawValue, &result))
        return AckResult(rawValue: result) ?? .ignored
    }

    public func stats() throws -> ObservationStats {
        var raw = SwoopObservationStats()
        try CoreError.check(swoop_engine_stats(handle, &raw))
        return ObservationStats(raw)
    }

    /// Maps a capture-pixel rectangle to window points using exactly `geometryRevision`.
    public func mapToWindow(_ rect: PixelRect, geometryRevision: UInt64) throws -> CGRect {
        var raw = rect.raw
        var mapped = SwoopPointRect()
        try CoreError.check(swoop_engine_map_pixel_rect(handle, geometryRevision, &raw, &mapped))
        return CGRect(x: mapped.x, y: mapped.y, width: mapped.width, height: mapped.height)
    }

    /// Capture size for a window: backing-scale pixels, long edge limited, never upscaled.
    public static func recommendedCaptureSize(windowSize: CGSize, scale: CGFloat, maxLongEdge: UInt32 = 1600) throws -> (width: UInt32, height: UInt32) {
        var width: UInt32 = 0
        var height: UInt32 = 0
        try CoreError.check(swoop_recommended_capture_size(Double(windowSize.width), Double(windowSize.height), Double(scale), maxLongEdge, &width, &height))
        return (width, height)
    }
}
