import CoreGraphics
import Foundation

/// The selected window as the session knows it when visual help is requested.
/// Every field must still hold when the image is captured and when it is used.
public struct VisualTarget: Sendable, Equatable {
    public var sessionID: UInt64
    public var targetID: UInt64
    public var windowNumber: CGWindowID
    public var processID: pid_t
    /// Window frame in Core Graphics global points (top-left origin, may be
    /// negative) for `geometryRevision`.
    public var frame: CGRect
    public var geometryRevision: UInt64

    public init(sessionID: UInt64, targetID: UInt64, windowNumber: CGWindowID, processID: pid_t, frame: CGRect, geometryRevision: UInt64) {
        self.sessionID = sessionID
        self.targetID = targetID
        self.windowNumber = windowNumber
        self.processID = processID
        self.frame = frame
        self.geometryRevision = geometryRevision
    }
}

/// What the image is for. It decides source resolution, output size and encoding.
public enum VisualPurpose: Sendable, Equatable {
    /// The whole window (or a large region) for orientation. JPEG, 1,600 px long edge.
    case overview
    /// A small region with text. Sharper source, lossless PNG, 1,024 px long edge.
    case detail
}

/// The Accessibility scope a snapshot was read from: the window, owner and
/// geometry the service enumerated. Keep the `AccessibilityScope` returned by
/// `beginScope` or `updateGeometry` and pass it with every snapshot.
public struct VisualSemanticScope: Sendable, Equatable {
    public var scopeID: UInt64
    public var windowNumber: CGWindowID
    public var processID: pid_t
    /// Geometry revision and frame (global points) the scope enumerates against.
    public var geometry: AccessibilityGeometry

    public init(scopeID: UInt64, windowNumber: CGWindowID, processID: pid_t, geometry: AccessibilityGeometry) {
        self.scopeID = scopeID
        self.windowNumber = windowNumber
        self.processID = processID
        self.geometry = geometry
    }

    public init(_ scope: AccessibilityScope) {
        self.init(scopeID: scope.id, windowNumber: scope.windowNumber, processID: scope.processID, geometry: scope.geometry)
    }
}

/// Facts from the Accessibility snapshot of the same window, scope, session
/// generation and geometry revision, used to withhold images that would show
/// secure fields. Evidence that differs in any of these is refused, never
/// treated as approximately right.
public enum VisualSemanticEvidence: Sendable, Equatable {
    case snapshot(AccessibilitySnapshot, scope: VisualSemanticScope)
    /// Accessibility is not available. The image is withheld.
    case unavailable
}

/// Starts a new bounded Accessibility enumeration of the scoped window when
/// called and returns it (for example `accessibility.snapshot(generation:geometry:)`
/// paired with the current scope). The acquirer calls it once, after the
/// capture finished, so a password sheet or secure field that appeared while
/// the pixels were taken withholds them. Must never return a cached snapshot:
/// one that is not newer than the request's is refused.
public typealias VisualSemanticRevalidation = @Sendable () async -> VisualSemanticEvidence

public struct VisualAcquisitionRequest: Sendable, Equatable {
    public var target: VisualTarget
    /// The session generation the request and its Accessibility evidence belong to.
    /// Snapshots of another generation are refused.
    public var generation: UInt64
    public var purpose: VisualPurpose
    /// Region of interest in window-local points (top-left origin). Nil for the
    /// whole window. Padded for context and clamped to the window.
    public var region: CGRect?
    /// Evidence read before the request. Checked before anything is captured.
    public var semantics: VisualSemanticEvidence
    /// The session's consent grant allows images (`ConsentScope.allowsImages`).
    public var imagesAllowed: Bool
    /// The `visualCapture` row of the capability snapshot.
    public var captureCapability: CapabilityStatus

    public init(target: VisualTarget, generation: UInt64, purpose: VisualPurpose, region: CGRect? = nil, semantics: VisualSemanticEvidence,
                imagesAllowed: Bool, captureCapability: CapabilityStatus) {
        self.target = target
        self.generation = generation
        self.purpose = purpose
        self.region = region
        self.semantics = semantics
        self.imagesAllowed = imagesAllowed
        self.captureCapability = captureCapability
    }
}

/// Disclosure risks the preview must state. Accessibility metadata cannot
/// prove that arbitrary pixels are safe, so `pixelsNotProvenSafe` is always set.
public struct VisualResidualRisks: OptionSet, Sendable, Hashable {
    public let rawValue: UInt32
    public init(rawValue: UInt32) { self.rawValue = rawValue }

    /// Pixels may show content Accessibility does not describe.
    public static let pixelsNotProvenSafe = Self(rawValue: 1)
    /// Window geometry came from the capture configuration because the frame had no content rectangle.
    public static let geometryFromConfiguration = Self(rawValue: 4)
}

/// Bounds for one acquisition. Tests may use lower limits than the provider allows.
public struct VisualGuidanceLimits: Sendable, Equatable {
    /// Long edge of the captured source image, per purpose.
    public var overviewCaptureLongEdge: UInt32 = 1_600
    public var detailCaptureLongEdge: UInt32 = 2_560
    /// Long edge of the encoded image, per purpose. Never upscaled.
    public var overviewOutputLongEdge: Int = 1_600
    public var detailOutputLongEdge: Int = 1_024
    /// Context added around a region of interest, in points.
    public var regionPadding: CGFloat = 24
    /// Smallest crop in points, so a crop keeps enough context to disambiguate controls.
    public var minimumRegionSize = CGSize(width: 160, height: 120)
    public var jpegQualities: [Double] = [0.8, 0.6]
    /// Each further attempt scales the output by this factor.
    public var downscaleStep: Double = 0.75
    /// Encoding attempts in total, across formats, qualities and sizes.
    public var maximumEncodeAttempts = 5
    /// Never more than `ProviderRequestLimits.imageBytes`.
    public var maximumBytes = ProviderRequestLimits.imageBytes
    /// Agreement required between the window server, capture and session, in points.
    public var geometryTolerance: CGFloat = 1

    public init() {}

    func captureLongEdge(for purpose: VisualPurpose) -> UInt32 {
        purpose == .overview ? overviewCaptureLongEdge : detailCaptureLongEdge
    }

    func outputLongEdge(for purpose: VisualPurpose) -> Int {
        min(purpose == .overview ? overviewOutputLongEdge : detailOutputLongEdge, ProviderRequestLimits.imageDimension)
    }
}

/// Why no image was produced. Carries no pixels, titles or labels, so it is
/// safe to show and count. Every case means nothing was sent or kept.
public enum VisualGuidanceFailure: Error, Sendable, Equatable {
    /// Consent does not include images.
    case imagesNotAllowed
    /// Visual capture is not available (status from the capability snapshot).
    case captureUnavailable(CapabilityStatus)
    /// Screen Recording is not granted. Nothing was prompted.
    case permissionRequired
    /// Stopped, taken over, superseded or task cancelled. Late pixels were discarded.
    case cancelled
    /// The window no longer exists.
    case targetGone
    /// The window number now belongs to another process or app.
    case targetChanged
    /// The window moved, resized or got a new geometry revision.
    case geometryChanged
    case ownProcess
    /// Not an ordinary, visible application window.
    case ineligibleWindow
    /// Password managers, authentication dialogs and user-excluded apps.
    case excludedApplication
    /// The owning application could not be identified, so exclusions cannot be checked.
    case unidentifiedApplication
    /// A process holds Secure Event Input (a password is being typed).
    case secureInputActive
    /// A secure field is visible in, or focused near, the requested area.
    case secureContentVisible
    /// No Accessibility snapshot to check for secure fields.
    case semanticsUnavailable
    /// The snapshot was cut short (caps, time budget, unreadable subtree,
    /// cancellation) or keyboard focus could not be resolved, so a secure
    /// field may be unlisted.
    case semanticsIncomplete
    /// The snapshot belongs to another scope, window, process, generation or
    /// geometry, or the post-capture snapshot is not newer than the first.
    case semanticsStale
    /// The region is not finite or lies outside the window.
    case invalidRegion
    /// The captured frame was incomplete or its geometry inconsistent.
    case invalidFrame
    case captureFailed
    case encodingFailed
    /// No encoding fit the byte limit within the attempt budget.
    case imageTooLarge

    public var userMessage: String {
        switch self {
        case .imagesNotAllowed: "Image sharing is off for this session."
        case .captureUnavailable, .permissionRequired: "Screen Recording is needed for visual help. Nothing was captured."
        case .cancelled: "Stopped. No image was kept."
        case .targetGone, .targetChanged, .ownProcess, .ineligibleWindow: "The selected window is no longer available. Select it again."
        case .geometryChanged, .semanticsStale: "The window changed. Try again."
        case .excludedApplication, .unidentifiedApplication: "Swoop never shares images of this app."
        case .secureInputActive, .secureContentVisible: "A password or other secure field is visible, so no image was taken. Local guidance still works."
        case .semanticsUnavailable, .semanticsIncomplete: "Swoop cannot check this window for secure fields, so no image was taken."
        case .invalidRegion: "That area is outside the window."
        case .invalidFrame, .captureFailed: "The window could not be captured reliably. Try again."
        case .encodingFailed, .imageTooLarge: "The image could not be prepared within the size limit."
        }
    }
}

/// Timings in nanoseconds of the injected clock and sizes. Counters only.
public struct VisualPreparationMetrics: Sendable, Equatable {
    public var capture: UInt64 = 0
    public var preparation: UInt64 = 0
    public var sourcePixelWidth = 0
    public var sourcePixelHeight = 0
    public var encodeAttempts = 0
    public var encodedBytes = 0
}
