import CoreGraphics

/// The only native primitives Swoop v1 can dispatch, all through Accessibility.
public enum NativePrimitive: Sendable, Equatable {
    case focus
    /// One small native increment. Never repeated to reach a distance.
    case scroll(AccessibilityScrollDirection)
    /// `AXShowMenu` on a known menu button.
    case openMenu
    /// The user's approved literal, inserted once at the verified selection.
    case insertText(String)

    public var requiredAction: AccessibilityActions {
        switch self {
        case .focus: .focus
        case .scroll: .scroll
        case .openMenu: .openMenu
        case .insertText: .insertText
        }
    }
}

/// One authorized dispatch, as the core's `Perform` decision describes it.
public struct NativeDispatchRequest: Sendable, Equatable {
    /// Execution generation the core authorized. Checked against the gate.
    public var generation: UInt64
    /// Each action ID is dispatched at most once per service.
    public var actionID: UInt64
    public var elementID: UInt64
    public var primitive: NativePrimitive
    public var geometry: AccessibilityGeometry
    /// The facts the core accepted when it authorized dispatch (read with
    /// the same content set). Fresh facts must still match them.
    public var authorized: AccessibilityFacts

    public init(generation: UInt64, actionID: UInt64, elementID: UInt64, primitive: NativePrimitive, geometry: AccessibilityGeometry, authorized: AccessibilityFacts) {
        self.generation = generation
        self.actionID = actionID
        self.elementID = elementID
        self.primitive = primitive
        self.geometry = geometry
        self.authorized = authorized
    }
}

/// Why a dispatch was definitely not performed. No effect happened.
public enum DispatchRefusal: Error, Sendable, Equatable {
    /// The generation was cancelled, superseded or the session ended.
    case cancelled
    /// Reliable input observation is not running: Act is unavailable.
    case inputObservationUnavailable
    /// The gate is not in the acting phase for this generation.
    case notArmed
    /// This action ID was already dispatched (or refused). Never replay.
    case duplicateAction
    case accessibility(AccessibilityFailure)
    /// Role, bounds, actions or state differ from the authorized facts.
    case targetChanged
    /// Focus moved, or is unknown (focus tracking unavailable).
    case focusChanged
    case blockedByDialog
    case secureField
    /// Some process holds secure keyboard entry. The event tap cannot see
    /// keystrokes then, so takeover is compromised and nothing is dispatched.
    case secureInputActive
    /// Every primitive needs the target application to be the active one.
    case applicationNotFocused
    /// Value or selection changed since authorization, or is unreadable.
    case textStateChanged
    case unsupportedAction
    case invalidLiteral
    /// The fresh evidence was not newer than the authorized facts.
    case staleAuthorization
    /// Accessibility rejected the call before it could have had any effect.
    case rejected(AXCallError)
}

public enum NativeDispatchOutcome: Sendable, Equatable {
    /// Handed to Accessibility. It may have taken effect even when `error` is
    /// set. Verify with fresh facts; never replay.
    case submitted(error: AXCallError?)
    case notPerformed(DispatchRefusal)
}

/// The result of one dispatch attempt. Contains no field contents beyond the
/// facts the core already requested.
public struct NativeDispatchReport: Sendable, Equatable {
    public var actionID: UInt64
    public var generation: UInt64
    public var outcome: NativeDispatchOutcome
    /// Facts read immediately before the effect, when they were read.
    public var preconditions: AccessibilityFacts?
    public var elapsedNanoseconds: UInt64
}

enum DispatchPreconditions {
    /// Compares fresh facts with the authorized ones. Returns the first
    /// reason to refuse, or nil when the target is still exactly the one approved.
    static func check(_ primitive: NativePrimitive, elementID: UInt64, authorized: AccessibilityFacts, fresh: AccessibilityFacts, boundsTolerance: CGFloat) -> DispatchRefusal? {
        guard authorized.elementID == elementID, fresh.elementID == elementID,
              fresh.geometryRevision == authorized.geometryRevision else { return .targetChanged }
        guard fresh.observationSequence > authorized.observationSequence else { return .staleAuthorization }
        if authorized.isSecure || fresh.isSecure { return .secureField }
        guard fresh.role == authorized.role, fresh.isEnabled, fresh.isVisible,
              fresh.actions.contains(primitive.requiredAction), authorized.actions.contains(primitive.requiredAction),
              AccessibilityClassifier.framesMatch(fresh.bounds, authorized.bounds, tolerance: boundsTolerance) else { return .targetChanged }
        if fresh.isBlocked { return .blockedByDialog }
        // Every primitive needs focus tracking that works and the target
        // application active, at authorization and now. Unknown focus never
        // matches unknown focus.
        guard authorized.focus != .unknown, fresh.focus != .unknown else { return .focusChanged }
        guard authorized.isApplicationFocused, fresh.isApplicationFocused else { return .applicationNotFocused }
        guard fresh.focus == authorized.focus else { return .focusChanged }

        switch primitive {
        case .focus:
            return nil
        case .scroll:
            return fresh.role == .scrollArea ? nil : .unsupportedAction
        case .openMenu:
            return fresh.role == .menuButton ? nil : .unsupportedAction
        case .insertText(let text):
            guard fresh.role.isEditable else { return .unsupportedAction }
            guard AccessibilityClassifier.literalProblem(text) == nil else { return .invalidLiteral }
            guard fresh.focus == .element(elementID) else { return .focusChanged }
            // The insertion point must be readable and unchanged, or the
            // preview the user approved no longer describes the effect.
            guard let value = fresh.value, let selection = fresh.selection,
                  value == authorized.value, selection == authorized.selection else { return .textStateChanged }
            return nil
        }
    }

    /// Accessibility errors that prove the call had no effect.
    static func provesNoEffect(_ error: AXCallError) -> Bool {
        switch error {
        case .apiDisabled, .attributeUnsupported, .actionUnsupported, .illegalArgument, .notImplemented: true
        case .invalidElement, .cannotComplete, .noValue, .failure: false
        }
    }
}

// MARK: - Redacted descriptions

extension NativePrimitive: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    /// Never includes the literal, only its size.
    public var description: String {
        switch self {
        case .focus: "focus"
        case .scroll(let direction): "scroll(\(direction))"
        case .openMenu: "openMenu"
        case .insertText(let text): "insertText(<\(text.utf8.count) bytes>)"
        }
    }

    public var debugDescription: String { description }
    public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .enum) }
}

extension NativeDispatchRequest: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    public var description: String {
        "NativeDispatchRequest(generation: \(generation), actionID: \(actionID), elementID: \(elementID), primitive: \(primitive), "
            + "revision: \(geometry.revision), authorized: \(authorized))"
    }

    public var debugDescription: String { description }
    public var customMirror: Mirror {
        Mirror(self, children: ["generation": generation, "actionID": actionID, "elementID": elementID, "primitive": primitive.description],
               displayStyle: .struct)
    }
}

extension NativeDispatchReport: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    public var description: String {
        "NativeDispatchReport(actionID: \(actionID), generation: \(generation), outcome: \(outcome), "
            + "preconditions: \(preconditions.map(\.description) ?? "nil"), elapsedNanoseconds: \(elapsedNanoseconds))"
    }

    public var debugDescription: String { description }
    public var customMirror: Mirror {
        Mirror(self, children: ["actionID": actionID, "generation": generation, "outcome": "\(outcome)"], displayStyle: .struct)
    }
}
