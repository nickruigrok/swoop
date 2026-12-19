import CoreGraphics

/// What the panel shows. Derived from engine decisions only; contains no
/// field values. `modelExplanation` is untrusted model text for display.
public struct CommandStatus: Sendable, Equatable {
    public var state: CommandState = .inactive
    public var mode: CommandMode = .guide
    public var generation: UInt64 = 0
    /// The last presented outcome (stale results never replace it).
    public var reason: CommandReason = .none
    public var effect: CommandEffect = .none
    public var intent: CommandIntent = .none
    /// The capability an Explain or a loss is about.
    public var capability: Capability?
    /// Interrupted with nothing possibly performed: Resume is offered.
    public var canResume = false
    /// A submitted primitive may have taken effect without verification.
    public var effectUncertain = false
    public var verifiedSteps = 0
    /// Display-only text from the last model proposal. Present it with
    /// ``displayedExplanation(with:)``. Kept while the note is hidden, so
    /// hiding it never makes the status readable aloud
    /// (``VoiceConversationResponse``) or publishes a new one.
    public var modelExplanation: String?
    /// The numbered list `modelExplanation` describes, when it answered with
    /// one (see ``CommandHighlight/numberedList``).
    public internal(set) var explainedNumberedList: UInt64?
    /// Why Accessibility work stopped, when that ended or interrupted a task.
    public var accessibilityFailure: AccessibilityFailure?
    /// Why the last remote request failed, with its full local message.
    public var providerFailure: ProviderFailure?
    /// The engine reported an error for adapter data or was used out of order.
    public var engineError: CommandEngineError?
    /// How the last text payload review ended without sending, if it did.
    public var payloadReviewEnd: CommandPayloadReviewEnd?

    public init() {}

    public var isActive: Bool { state != .inactive }
    public var isBusy: Bool { state.isActing || state == .awaitingApproval }

    /// A short, plain sentence for the panel and VoiceOver.
    public var message: String {
        // Set only by the decision that ended a review (cleared by the next
        // one), which the engine may report as its own expiry at the same instant.
        if let payloadReviewEnd { return payloadReviewEnd.message }
        if let providerFailure, reason.isProviderFailure { return providerFailure.userMessage }
        if reason == .incompleteEnumeration, effect == .highlight {
            return "I found a visible match. There may be others in the part of the window I couldn’t check."
        }
        return reason.message(capability: capability)
    }

    /// The model's note to show with `highlight`. A note written for a
    /// numbered answer names controls 2, 3, …, so it is shown only while that
    /// answer's own numbered list is: never with a single highlight it fell
    /// back to, nor after the list was hidden or replaced.
    public func displayedExplanation(with highlight: CommandHighlight?) -> String? {
        guard let modelExplanation, !modelExplanation.isEmpty else { return nil }
        guard let list = explainedNumberedList else { return modelExplanation }
        guard let highlight, !highlight.numbered.isEmpty, highlight.numberedList == list else { return nil }
        return modelExplanation
    }
}

/// A target to outline. Bounds are window-local points (top-left origin of
/// the selected window) for `geometryRevision`; convert with the window frame
/// of that revision. Never shown when the revision is no longer current.
public struct CommandHighlight: Sendable, Equatable {
    public var elementID: UInt64
    public var bounds: CGRect
    public var geometryRevision: UInt64
    /// The selected window frame (global, top-left origin) for `geometryRevision`.
    public var windowFrame: CGRect
    /// Overlay positioning is unavailable: describe the target in text instead.
    public var textOnly: Bool
    public var isModelProposed: Bool
    /// Located from a model rectangle in an approved image (approximate).
    public var isVisualEstimate: Bool
    /// The field is visible, but other matches may exist in unreadable branches.
    public var isTentative: Bool

    public var canDraw: Bool {
        !textOnly && !bounds.isEmpty && CGRect(origin: .zero, size: windowFrame.size).intersects(bounds)
    }

    /// The element's label, when it has one.
    public var label: String?
    public var role: AccessibilityRole?
    /// For a scroll request: the direction to scroll (Guide shows it; Act performed it).
    public var direction: AccessibilityScrollDirection?

    /// A model's Guide comparison or walkthrough: the controls numbered 2, 3,
    /// … after this one, in order, from the same snapshot and frame. Display
    /// only; with `textOnly`, listed in the panel and never drawn. Empty for
    /// every other highlight; cleared, with the whole highlight, by a scroll
    /// in the window.
    public internal(set) var numbered: [NumberedTarget] = []
    /// Identifies the answer `numbered` came from (nil when it is empty).
    public internal(set) var numberedList: UInt64?

    public struct NumberedTarget: Sendable, Equatable {
        public let elementID: UInt64
        /// Window-local points, like ``CommandHighlight/bounds``.
        public let bounds: CGRect
        /// The label as the model saw it: nil when it has none or it is withheld.
        public let label: String?
        public let role: AccessibilityRole
    }

    /// Global Core Graphics rectangle (top-left origin) for the overlay.
    public var globalBounds: CGRect { bounds.offsetBy(dx: windowFrame.minX, dy: windowFrame.minY) }
}

/// Why a text payload under review was not sent.
public enum CommandPayloadReviewEnd: Sendable, Equatable {
    /// Cancel or Escape.
    case rejected
    /// Not approved in time.
    case expired
    /// The session, consent, selection, provider or payload changed before Send.
    case changed

    public var message: String {
        switch self {
        case .rejected: "Not sent. Nothing left this Mac."
        case .expired: "The review expired. Nothing was sent."
        case .changed: "The request changed before you approved it. Nothing was sent."
        }
    }
}

/// One matching control offered in a clarification.
public struct CommandCandidate: Sendable, Equatable, Identifiable {
    public var id: UInt64
    public var label: String?
    public var role: AccessibilityRole
    public var bounds: CGRect
    public var geometryRevision: UInt64
}

/// A pending single-use approval. Approve or reject it by passing it back;
/// an approval that is no longer current is ignored.
public struct CommandApproval: Sendable, Equatable, Identifiable {
    public enum Kind: Sendable, Equatable {
        /// A native primitive on a target.
        case action(CommandAction, direction: AccessibilityScrollDirection?)
        /// An outgoing payload: always for one with an image, and for a
        /// text-only one when the user chose to review text
        /// (``CommandRemoteState/reviewsText``). See `preview`; `image` is
        /// nil for text.
        case payload
    }

    public var id: UInt64
    public var kind: Kind
    public var elementID: UInt64
    public var bounds: CGRect?
    public var geometryRevision: UInt64
    /// For insertion: exactly the text that will be inserted. For submitting
    /// a field: exactly the field contents that will be submitted. For a
    /// payload: the instruction that will be sent. In memory only; never log it.
    public var text: String?
    /// The exact outbound payload for a payload approval.
    public var preview: RequestPreview?
    /// The image in that payload, for display next to the preview.
    public var image: ApprovedImage?
    public var isModelProposed: Bool
    /// Engine time at which the approval expires (a deadline reached exactly is expired).
    public var expiresAt: UInt64?
    /// The target's approved label and role from the planned snapshot, for an
    /// action approval. A press names exactly this control.
    public var label: String? = nil
    public var role: AccessibilityRole? = nil
}

/// Remote help as the panel presents it, derived from the session.
public enum CommandRemotePhase: Sendable, Equatable {
    case idle
    /// Building the payload (and capturing an image, if one was requested).
    case preparing
    /// A payload (with an image, or text the user chose to review) waits for
    /// Send (``CommandSession/approve(_:)``) or Cancel.
    case awaitingSend(CommandApproval)
    /// The one request is in flight.
    case sending
    /// The last request failed; local commands keep working.
    case failed(ProviderFailure)
}

extension CommandReason {
    var isProviderFailure: Bool { rawValue >= 60 && rawValue <= 71 }

    /// A short explanation. Never contains user text or field contents.
    public func message(capability: Capability? = nil) -> String {
        switch self {
        case .none, .sessionStarted, .resumed, .staleResultIgnored: ""
        case .located: "Here it is."
        case .guideOnly: "Guide mode: here is where to act. Switch to Act to let Swoop do it."
        case .actionUnsupported: "Swoop can't do that with this control. It is highlighted so you can do it yourself."
        case .ambiguous: "Several controls match. Swoop hasn’t selected one."
        case .notFound: "Couldn't find that in this window."
        case .incompleteEnumeration: "Couldn't read the whole window, so Swoop can't be sure which control you mean."
        case .targetUnavailable: "That control is hidden, disabled or protected."
        case .secureField: "Swoop never reads or types into password fields."
        case .noFocusedField: "Click into a text field first, then ask again."
        case .emptyRequest: "Type or say a request."
        case .unrecognized: "Swoop doesn't understand that request. Try “show me the search field” or “scroll down”."
        case .literalEmpty: "There's nothing to type."
        case .literalControlCharacter, .controlCharacter: "The request contains characters Swoop won't type."
        case .literalLineBreak: "Swoop types one line at a time."
        case .literalTooLong, .requestTooLong: "That request is too long."
        case .invalidLabel: "That control name can't be used."
        case .missingCapability, .actUnavailable, .capabilityLost: capability.map(Self.capabilityMessage) ?? "A required permission is missing."
        case .approvalRequired: "Review and approve to continue."
        case .approvalRejected: "Cancelled. Nothing was done."
        case .approvalExpired: "The approval expired. Nothing was done."
        case .verified: "Done."
        case .unverified: "Couldn't verify the result. Check the window."
        case .boundary: "Already at the edge."
        case .verificationFailed: "The window didn't change as expected. Check it before continuing."
        case .targetChanged: "The window changed. Ask again."
        case .focusChanged: "Focus moved, so Swoop stopped."
        case .blockedByDialog: "A dialog is in the way."
        case .budgetExhausted: "Swoop reached the task limit. Check the window before continuing."
        case .executionTimeout: "Swoop stopped: this task took too long."
        case .interrupted: "You took over. Swoop stopped."
        case .resumeNotAllowed: "Something may already have happened. Make a new request instead of resuming."
        case .idleExpired: "The session ended after a period of inactivity."
        case .stopped: "Stopped."
        case .targetLost: "The selected window is no longer available."
        case .captureRevoked: "Screen capture stopped, so the session ended."
        case .nativeFailed: "The action could not be performed. Nothing was done."
        case .proposalRejected: "The assistant's suggestion was not allowed. Nothing was done."
        case .proposalRepeated: "The assistant repeated itself without progress, so Swoop stopped."
        case .remoteUnavailable: "Remote help is unavailable."
        case .modelClarify: "The assistant needs more detail."
        case .modelDone: "The assistant says the task is done."
        case .modelUnsupported: "The assistant can't do that here."
        case .payloadChanged: "The request changed after review. Nothing was sent."
        case .providerChanged: "The connection or model changed. Remote work was cancelled."
        case .modeChanged: ""
        case .listeningCancelled: "Voice request cancelled."
        case .voiceFailed: "Couldn't hear a complete request. Try again or type it."
        case .stepVerified: "Step done."
        case .visualGuidance: "Approximate location from the window image."
        case .consentChanged: ""
        case .listeningStarted: "Listening…"
        case .valueUnreadable: "Swoop couldn't read or safely preview the field contents. Nothing was typed or submitted."
        case .providerCancelled: "Cancelled."
        case .providerAuthorizationExpired: "The sign-in expired. Sign in again to continue."
        case .providerPermissionDenied: "Remote help is not permitted for this request."
        case .providerQuota: "The usage limit for this connection was reached."
        case .providerUnsupportedCapability: "This model can't handle that request."
        case .providerInvalidResponse: "The assistant's answer was not valid. Nothing was done."
        case .providerRefusal: "The assistant declined this request."
        case .providerTimeout: "The assistant did not answer in time. Nothing was done."
        case .providerNetwork: "The network request failed."
        case .providerRateLimited: "The provider is limiting requests. Try again later."
        case .providerOffline: "You appear to be offline."
        case .providerMissingCredentials: "This connection has no stored credential."
        }
    }

    static func capabilityMessage(_ capability: Capability) -> String {
        switch capability {
        case .targetSelection: "Choose a window first."
        case .semanticAccess: "Swoop needs Accessibility access to read this window."
        case .visualCapture: "Visual help needs screen recording for this window."
        case .overlayPositioning: "Swoop can't place a highlight on this window."
        case .focusTracking, .targetVerification, .nativeEffects: "Act needs Accessibility access to this window."
        case .takeoverDetection: "Act needs Input Monitoring so you can always take over."
        case .localTranscription: "On-device speech recognition is unavailable. Type instead."
        case .talkShortcut: "The talk shortcut is unavailable."
        case .credentialStorage: "Remote help needs access to the keychain."
        }
    }
}
