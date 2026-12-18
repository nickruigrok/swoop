import CoreGraphics

// Swift mirrors of the command ABI tags in `crates/swoop-core/include/swoop_commands.h`.
// Raw values are the ABI values; `CommandEngine` rejects any value it does not
// know (a core newer than this app), so an unknown decision never acts.

/// Session state after a decision (`SWOOP_CMD_STATE_*`).
public enum CommandState: UInt32, Sendable, Hashable {
    case inactive = 0
    case ready = 1
    case listening = 2
    case resolving = 3
    case awaitingApproval = 4
    case executing = 5
    case verifying = 6
    case interrupted = 7

    /// States in which any physical input outside the panel interrupts at once.
    public var isActing: Bool { self == .resolving || self == .executing || self == .verifying }
}

/// Session mode (`SWOOP_CMD_MODE_*`). Guide is the default for every session.
public enum CommandMode: UInt32, Sendable, Hashable {
    case guide = 1
    case act = 2
}

/// What the adapter must do next (`SWOOP_CMD_EFFECT_*`). At most one per decision.
public enum CommandEffect: UInt32, Sendable, Hashable {
    case none = 0
    case queryElements = 1
    case highlight = 2
    case clarify = 3
    case explain = 4
    case readFacts = 5
    case requestApproval = 6
    case prepareDispatch = 7
    case perform = 8
    case verify = 9
    case preparePayload = 10
    case transmit = 11
    case complete = 12
    case interrupted = 13
    case ended = 14
}

/// Intent the session is working on (`SWOOP_CMD_INTENT_*`).
public enum CommandIntent: UInt32, Sendable, Hashable {
    case none = 0
    case showSearchField = 1
    case focusSearch = 2
    case scroll = 3
    case type = 4
    case click = 5
    case findSettings = 6
    case findSearchAndType = 7
    /// A request outside the local grammar.
    case open = 8
}

/// Native primitives (`SWOOP_CMD_ACTION_*`). There is no click, key, shortcut
/// or coordinate primitive: `press` is a button's own `AXPress`.
public enum CommandAction: UInt32, Sendable, Hashable {
    case focus = 1
    case scroll = 2
    case openMenu = 3
    case insertText = 4
    /// A model-proposed, approved press of one labeled button (ABI 9). Never
    /// verified: the engine ends the task uncertain once it is submitted.
    case press = 5
    /// `AXConfirm` on the focused, non-secure field (ABI v9).
    case confirmField = 6

    /// The facts verifying this primitive needs (and the dispatcher re-reads).
    var factsContent: AccessibilityFactsContent {
        switch self {
        case .focus: []
        case .scroll: .scroll
        case .openMenu: .menuState
        case .insertText: [.value, .selection]
        case .press: []
        case .confirmField: .value
        }
    }
}

/// Why a decision was made (`SWOOP_CMD_REASON_*`).
public enum CommandReason: UInt32, Sendable, Hashable {
    case none = 0
    case located = 1
    case guideOnly = 2
    case actionUnsupported = 3
    case ambiguous = 4
    case notFound = 5
    case incompleteEnumeration = 6
    case targetUnavailable = 7
    case secureField = 8
    case noFocusedField = 9
    case emptyRequest = 10
    case unrecognized = 11
    case literalEmpty = 12
    case literalControlCharacter = 13
    case literalLineBreak = 14
    case literalTooLong = 15
    case requestTooLong = 16
    case invalidLabel = 17
    case controlCharacter = 18
    case missingCapability = 19
    case actUnavailable = 20
    case approvalRequired = 21
    case approvalRejected = 22
    case approvalExpired = 23
    case verified = 24
    case unverified = 25
    case boundary = 26
    case verificationFailed = 27
    case targetChanged = 28
    case focusChanged = 29
    case blockedByDialog = 30
    case budgetExhausted = 31
    case executionTimeout = 32
    case interrupted = 33
    case resumeNotAllowed = 34
    case idleExpired = 35
    case stopped = 36
    case targetLost = 37
    case captureRevoked = 38
    case capabilityLost = 39
    case staleResultIgnored = 40
    case nativeFailed = 41
    case proposalRejected = 42
    case proposalRepeated = 43
    case remoteUnavailable = 44
    case modelClarify = 45
    case modelDone = 46
    case modelUnsupported = 47
    case payloadChanged = 48
    case providerChanged = 49
    case modeChanged = 50
    case listeningCancelled = 51
    case voiceFailed = 52
    case stepVerified = 53
    case visualGuidance = 54
    case resumed = 55
    case sessionStarted = 56
    case consentChanged = 57
    case listeningStarted = 58
    /// Insertion needs a readable value and selection (ABI v2).
    case valueUnreadable = 59
    // 60 + SWOOP_CMD_PROVIDER_*
    case providerCancelled = 60
    case providerAuthorizationExpired = 61
    case providerPermissionDenied = 62
    case providerQuota = 63
    case providerUnsupportedCapability = 64
    case providerInvalidResponse = 65
    case providerRefusal = 66
    case providerTimeout = 67
    case providerNetwork = 68
    case providerRateLimited = 69
    case providerOffline = 70
    case providerMissingCredentials = 71
}

/// Provider failure codes for `swoop_commands_provider_failed` (`SWOOP_CMD_PROVIDER_*`).
public enum CommandProviderFailure: UInt32, Sendable, Hashable {
    case cancelled = 0
    case authorizationExpired = 1
    case permissionDenied = 2
    case quota = 3
    case unsupportedCapability = 4
    case invalidResponse = 5
    case refusal = 6
    case timeout = 7
    case network = 8
    case rateLimited = 9
    case offline = 10
    case missingCredentials = 11
}

/// Work to cancel or release before performing a decision's effect.
public struct CommandCleanup: OptionSet, Sendable, Hashable {
    public let rawValue: UInt32
    public init(rawValue: UInt32) { self.rawValue = rawValue }

    public static let hideHighlight = Self(rawValue: 1)
    public static let cancelProvider = Self(rawValue: 2)
    public static let cancelAudio = Self(rawValue: 4)
    public static let releaseCapture = Self(rawValue: 8)
    public static let discardPayload = Self(rawValue: 16)
    public static let discardApproval = Self(rawValue: 32)

    static let known: Self = [.hideHighlight, .cancelProvider, .cancelAudio, .releaseCapture, .discardPayload, .discardApproval]
}

/// Decision flags (`SWOOP_CMD_FLAG_*`).
public struct CommandDecisionFlags: OptionSet, Sendable, Hashable {
    public let rawValue: UInt32
    public init(rawValue: UInt32) { self.rawValue = rawValue }

    /// The payload carries the one approved image.
    public static let includeImage = Self(rawValue: 1)
    /// Bounds are pixels of the payload image for `geometryRevision`.
    public static let imagePixels = Self(rawValue: 2)
    /// Give text guidance instead of a highlight.
    public static let noOverlay = Self(rawValue: 4)
    /// The approval is for an outgoing payload.
    public static let approvalPayload = Self(rawValue: 8)
    public static let modelProposed = Self(rawValue: 16)
    public static let resumable = Self(rawValue: 32)
    public static let uncertainEffect = Self(rawValue: 64)
    static let hasBounds = Self(rawValue: 128)
    public static let stepVerified = Self(rawValue: 256)

    public static let partialElements = Self(rawValue: 512)
    static let known = Self(rawValue: 1023)
}

/// One engine decision, decoded and range-checked.
public struct CommandDecision: Sendable, Equatable {
    public var sessionID: UInt64
    public var generation: UInt64
    public var requestID: UInt64
    public var actionID: UInt64
    public var approvalID: UInt64
    public var elementID: UInt64
    public var geometryRevision: UInt64
    /// Engine time to poll at, or nil when nothing is scheduled.
    public var deadline: UInt64?
    /// Window-local points (or image pixels with `.imagePixels`).
    public var bounds: CGRect?
    public var effect: CommandEffect
    public var reason: CommandReason
    public var state: CommandState
    public var mode: CommandMode
    public var intent: CommandIntent
    public var action: CommandAction?
    public var direction: AccessibilityScrollDirection?
    public var cleanup: CommandCleanup
    public var flags: CommandDecisionFlags
    public var candidateCount: Int
    public var textLength: Int
    /// The capability a refusal is about.
    public var capability: Capability?

    /// Whether the engine ignored an out-of-date result.
    public var isStale: Bool { effect == .none && reason == .staleResultIgnored }
}

/// Errors from the command ABI. On any error the affected work must stop.
public enum CommandEngineError: Error, Sendable, Equatable {
    case nullPointer
    case abiMismatch
    case invalidArgument
    case invalidState
    case stale
    case capacity
    /// The handle panicked earlier; only destroy is valid.
    case poisoned
    case panic
    /// The core returned a tag this build does not know.
    case unknownValue(field: String, value: UInt32)
    case unknown(Int32)

    init(status: Int32) {
        switch status {
        case -1: self = .nullPointer
        case -2: self = .abiMismatch
        case -3: self = .invalidArgument
        case -4: self = .invalidState
        case -5: self = .stale
        case -6: self = .capacity
        case -8: self = .poisoned
        case -9: self = .panic
        default: self = .unknown(status)
        }
    }

    /// The engine handle can no longer be used.
    public var isFatal: Bool {
        switch self {
        case .poisoned, .panic, .abiMismatch: true
        default: false
        }
    }
}
