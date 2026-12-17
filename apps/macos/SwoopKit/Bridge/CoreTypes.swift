import CoreGraphics
internal import CSwoopCore

/// Errors reported by the portable core. Any error means "stop the affected work".
public enum CoreError: Error, Equatable, Sendable {
    case nullPointer
    case abiMismatch
    case invalidArgument
    case invalidState
    case stale
    case capacity
    case unavailable
    case poisoned
    case panic
    case unknown(Int32)

    init(status: Int32) {
        switch status {
        case -1: self = .nullPointer
        case -2: self = .abiMismatch
        case -3: self = .invalidArgument
        case -4: self = .invalidState
        case -5: self = .stale
        case -6: self = .capacity
        case -7: self = .unavailable
        case -8: self = .poisoned
        case -9: self = .panic
        default: self = .unknown(status)
        }
    }

    static func check(_ status: Int32) throws {
        if status != 0 { throw CoreError(status: status) }
    }
}

/// Integer rectangle in capture pixels, top-left origin.
public struct PixelRect: Hashable, Sendable, CustomStringConvertible {
    public var x: Int32
    public var y: Int32
    public var width: UInt32
    public var height: UInt32

    public init(x: Int32, y: Int32, width: UInt32, height: UInt32) {
        self.x = x
        self.y = y
        self.width = width
        self.height = height
    }

    /// Converts a floating-point rectangle by expanding it to whole pixels.
    /// Returns nil for non-finite or out-of-range values instead of trapping.
    public init?(covering rect: CGRect) {
        let rect = rect.standardized
        guard rect.minX.isFinite, rect.minY.isFinite, rect.maxX.isFinite, rect.maxY.isFinite else { return nil }
        let minX = rect.minX.rounded(.down), minY = rect.minY.rounded(.down)
        let maxX = rect.maxX.rounded(.up), maxY = rect.maxY.rounded(.up)
        let limit = CGFloat(Int32.max / 2)
        guard abs(minX) < limit, abs(minY) < limit, maxX - minX < limit, maxY - minY < limit else { return nil }
        self.init(x: Int32(minX), y: Int32(minY), width: UInt32(maxX - minX), height: UInt32(maxY - minY))
    }

    public var cgRect: CGRect {
        CGRect(x: CGFloat(x), y: CGFloat(y), width: CGFloat(width), height: CGFloat(height))
    }

    public var area: UInt64 { UInt64(width) * UInt64(height) }

    /// Largest pixel dimension the core accepts (`MAX_DIMENSION`).
    public static let maximumDimension: UInt32 = 1 << 16
    /// Largest absolute pixel coordinate the core accepts (`MAX_COORDINATE`).
    public static let maximumCoordinate: Int32 = 1 << 24
    /// Damage rectangles in one frame above which the core uses the whole
    /// content instead of individual rectangles (`MAX_PRECISE_DAMAGE_RECTS`).
    public static let maximumPreciseDamage = 64
    /// Hard limit on damage rectangles in one submission (`SWOOP_MAX_DAMAGE_INPUT`).
    public static let maximumDamageInput = Int(SWOOP_MAX_DAMAGE_INPUT)

    /// Whether the core accepts this rectangle; out-of-range values are an error there.
    public var isWithinCoreLimits: Bool {
        width <= Self.maximumDimension && height <= Self.maximumDimension
            && x.magnitude <= Self.maximumCoordinate.magnitude && y.magnitude <= Self.maximumCoordinate.magnitude
    }

    public var description: String { "\(x),\(y),\(width)x\(height)" }

    var raw: SwoopPixelRect { SwoopPixelRect(x: x, y: y, width: width, height: height) }

    init(_ raw: SwoopPixelRect) {
        self.init(x: raw.x, y: raw.y, width: raw.width, height: raw.height)
    }
}

/// Mapping between one delivered image and the selected window for a geometry revision.
public struct WindowTransform: Equatable, Sendable {
    public var imageWidth: UInt32
    public var imageHeight: UInt32
    /// Where the window content lies inside the image, in image pixels.
    public var content: PixelRect
    /// Window size in logical points.
    public var windowSize: CGSize
    /// Window origin in global logical points, top-left origin. May be negative.
    public var windowOrigin: CGPoint

    public init(imageWidth: UInt32, imageHeight: UInt32, content: PixelRect, windowSize: CGSize, windowOrigin: CGPoint) {
        self.imageWidth = imageWidth
        self.imageHeight = imageHeight
        self.content = content
        self.windowSize = windowSize
        self.windowOrigin = windowOrigin
    }

    var raw: SwoopTransform {
        SwoopTransform(
            image_width: imageWidth,
            image_height: imageHeight,
            content: content.raw,
            window_width: Double(windowSize.width),
            window_height: Double(windowSize.height),
            window_origin_x: Double(windowOrigin.x),
            window_origin_y: Double(windowOrigin.y)
        )
    }
}

public enum CaptureCommand: UInt32, Sendable {
    case none = 0
    case start = 1
    case stop = 2
    /// The grace period expired before the acquire: stop the old stream and
    /// release its buffers, then start a fresh one.
    case restart = 3
}

public struct CaptureUpdate: Equatable, Sendable {
    public var command: CaptureCommand
    /// Session-relative nanoseconds at which `poll` must be called, if any.
    public var nextDeadline: UInt64?

    init(_ raw: SwoopCaptureUpdate) {
        // An unknown command must never leave a stream running.
        command = CaptureCommand(rawValue: raw.command) ?? .stop
        nextDeadline = raw.next_deadline_ns == UInt64.max ? nil : raw.next_deadline_ns
    }

    public init(command: CaptureCommand, nextDeadline: UInt64?) {
        self.command = command
        self.nextDeadline = nextDeadline
    }
}

public enum FrameStatus: UInt32, Sendable {
    case complete = 1
    case idle = 2
    case blank = 3
    case suspended = 4
    case started = 5
    case stopped = 6
}

public enum DamageKind: UInt32, Sendable {
    /// The rectangles are the complete set of changes (possibly none).
    case known = 1
    /// Change metadata is missing or inconsistent.
    case unknown = 2
    /// Everything changed.
    case full = 3
}

/// Metadata for one captured sample. Pixels never cross into the core.
public struct FrameMetadata: Equatable, Sendable {
    public var sequence: UInt64
    public var captureTime: UInt64
    public var sessionID: UInt64
    public var targetID: UInt64
    public var geometryRevision: UInt64
    public var pixelWidth: UInt32
    public var pixelHeight: UInt32
    public var status: FrameStatus
    public var damageKind: DamageKind
    public var damage: [PixelRect]

    public init(
        sequence: UInt64, captureTime: UInt64, sessionID: UInt64, targetID: UInt64, geometryRevision: UInt64,
        pixelWidth: UInt32, pixelHeight: UInt32, status: FrameStatus, damageKind: DamageKind, damage: [PixelRect]
    ) {
        self.sequence = sequence
        self.captureTime = captureTime
        self.sessionID = sessionID
        self.targetID = targetID
        self.geometryRevision = geometryRevision
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
        self.status = status
        self.damageKind = damageKind
        self.damage = damage
    }
}

public enum FrameDisposition: UInt32, Sendable {
    case accepted = 1
    case unchanged = 2
    case idle = 3
    case discontinuity = 4
    case stale = 5
}

public enum MotionState: UInt32, Sendable {
    case still = 0
    case moving = 1
}

public struct FrameDecision: Equatable, Sendable {
    public struct Flags: OptionSet, Sendable {
        public let rawValue: UInt32
        public init(rawValue: UInt32) { self.rawValue = rawValue }
        public static let fullRefreshRequired = Flags(rawValue: 1 << 0)
        public static let unknownDamage = Flags(rawValue: 1 << 1)
        public static let sequenceGap = Flags(rawValue: 1 << 2)
        public static let conservativeFull = Flags(rawValue: 1 << 3)
        public static let geometryMismatch = Flags(rawValue: 1 << 4)
    }

    public var disposition: FrameDisposition
    public var motion: MotionState
    public var changedRegions: UInt32
    public var changedArea: UInt64
    public var flags: Flags

    init(_ raw: SwoopFrameDecision) {
        disposition = FrameDisposition(rawValue: raw.disposition) ?? .stale
        motion = MotionState(rawValue: raw.motion) ?? .still
        changedRegions = raw.changed_regions
        changedArea = raw.changed_area_px
        flags = Flags(rawValue: raw.flags)
    }
}

/// Consumers that keep their own acknowledged baseline.
public enum ObservationConsumer: UInt32, Sendable, CaseIterable {
    /// Local verification; never deferred by motion.
    case verifier = 0
    /// Model-style consumer; intermediate updates are suppressed during motion.
    case model = 1
}

public enum ObservationKind: UInt32, Sendable {
    case nothingAvailable = 0
    case unchanged = 1
    case regions = 2
    case full = 3
    case busy = 4
    case deferred = 5
    case detached = 6
}

public enum FullReason: UInt32, Sendable {
    case none = 0
    case baseline = 1
    case manyChanges = 2
    case unknownDamage = 3
    case discontinuity = 4
    case geometryChanged = 5
}

public struct Observation: Equatable, Sendable {
    public var kind: ObservationKind
    public var fullReason: FullReason
    /// Non-zero for `.regions` and `.full`; pass it back to acknowledge.
    public var ticket: UInt64
    public var frameSequence: UInt64
    public var frameTime: UInt64
    public var retryAt: UInt64?
    public var regions: [PixelRect]

    /// True when the consumer must process pixels and acknowledge.
    public var requiresProcessing: Bool { kind == .regions || kind == .full }
}

public enum ConsumeOutcome: UInt32, Sendable {
    case processed = 1
    case failed = 2
}

public enum AckResult: UInt32, Sendable {
    case accepted = 1
    case requeued = 2
    case ignored = 3
}

public struct ObservationStats: Equatable, Sendable {
    public var framesComplete: UInt64 = 0
    public var framesIdle: UInt64 = 0
    public var framesStale: UInt64 = 0
    public var discontinuities: UInt64 = 0
    public var observationsDelivered: UInt64 = 0
    public var observationsUnchanged: UInt64 = 0
    public var observationsDeferred: UInt64 = 0
    public var acknowledgementsIgnored: UInt64 = 0

    public init() {}

    init(_ raw: SwoopObservationStats) {
        framesComplete = raw.frames_complete
        framesIdle = raw.frames_idle
        framesStale = raw.frames_stale
        discontinuities = raw.discontinuities
        observationsDelivered = raw.observations_delivered
        observationsUnchanged = raw.observations_unchanged
        observationsDeferred = raw.observations_deferred
        acknowledgementsIgnored = raw.acknowledgements_ignored
    }
}

public enum CapabilityStatus: UInt8, Sendable {
    case available = 0
    case permissionRequired = 1
    case denied = 2
    case unsupported = 3
    case temporarilyUnavailable = 4
}

/// Capability slots shared with the core. Raw values are ABI slot indices.
public enum Capability: Int, Sendable, CaseIterable {
    case targetSelection = 0
    case semanticAccess = 1
    case visualCapture = 2
    case overlayPositioning = 3
    case focusTracking = 4
    case targetVerification = 5
    case takeoverDetection = 6
    case nativeEffects = 7
    case localTranscription = 8
    case talkShortcut = 9
    case credentialStorage = 10
}

/// A capability snapshot. Everything is `.unsupported` until reported.
public struct CapabilitySnapshot: Equatable, Sendable {
    private var statuses: [Capability: CapabilityStatus] = [:]

    public init() {}

    public subscript(capability: Capability) -> CapabilityStatus {
        get { statuses[capability] ?? .unsupported }
        set { statuses[capability] = newValue }
    }

    var raw: SwoopCapabilities {
        var raw = SwoopCapabilities()
        withUnsafeMutableBytes(of: &raw.status) { bytes in
            for index in bytes.indices { bytes[index] = CapabilityStatus.unsupported.rawValue }
            for capability in Capability.allCases { bytes[capability.rawValue] = self[capability].rawValue }
        }
        return raw
    }
}

public enum ScopeEndReason: UInt32, Sendable {
    case userStop = 1
    case targetLost = 2
    case captureLost = 3
    case permissionRevoked = 4
    /// The screen locked or the user's login session became inactive.
    case screenLocked = 5
    case quit = 6
    case targetChanged = 7
    case systemSleep = 8
}
