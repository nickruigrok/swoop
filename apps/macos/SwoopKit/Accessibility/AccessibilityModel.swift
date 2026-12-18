import CoreGraphics

// Value types exchanged between the native Accessibility adapter and its
// callers. They carry opaque scoped IDs and facts only: never an AXUIElement,
// a process-wide handle, a field value of a secure field or anything logged.
//
// Raw values of `AccessibilityRole`, `AccessibilityActions` and
// `AccessibilityScrollDirection` match the tags of the portable command core
// (`crates/swoop-core/src/commands`) so the bridge can copy them unchanged.

/// Element roles the command policy distinguishes.
public enum AccessibilityRole: UInt32, Sendable, Hashable, CaseIterable {
    case other = 1
    case button = 2
    /// A control whose exposed operation (`AXShowMenu`) opens a menu without side effects.
    case menuButton = 3
    case textField = 4
    case searchField = 5
    case textArea = 6
    case scrollArea = 7
    // Highlight only (core ABI 10): reported with no operations, so they can
    // be pointed at but never focused, pressed, toggled, followed or selected.
    case checkBox = 8
    case radioButton = 9
    case link = 10
    /// One tab of a tab group.
    case tab = 11
    /// An on/off switch (`switch` is a Swift keyword).
    case toggleSwitch = 12

    /// A control Guide may only point at. Never offered or given any operation.
    public var isHighlightOnly: Bool {
        switch self {
        case .checkBox, .radioButton, .link, .tab, .toggleSwitch: true
        case .other, .button, .menuButton, .textField, .searchField, .textArea, .scrollArea: false
        }
    }

    /// Accepts typed text.
    public var isEditable: Bool {
        self == .textField || self == .searchField || self == .textArea
    }

    /// A single-line field: the only roles ever submitted with `AXConfirm`.
    public var isSingleLineField: Bool {
        self == .textField || self == .searchField
    }
}

/// Native operations an element exposes through Accessibility.
public struct AccessibilityActions: OptionSet, Sendable, Hashable {
    public let rawValue: UInt32
    public init(rawValue: UInt32) { self.rawValue = rawValue }

    public static let focus = Self(rawValue: 1)
    public static let scroll = Self(rawValue: 2)
    public static let openMenu = Self(rawValue: 4)
    public static let insertText = Self(rawValue: 8)
    /// `AXPress` on a plain button (`AXButton`). Never a pointer event.
    public static let press = Self(rawValue: 16)
    /// A non-secure single-line field that explicitly lists `AXConfirm`.
    public static let confirm = Self(rawValue: 32)
}

/// A scroll direction. Raw values match the core's `Direction` tags.
public enum AccessibilityScrollDirection: UInt32, Sendable, Hashable {
    case up = 1
    case down = 2
}

/// One element of the selected window.
public struct AccessibilityElement: Sendable, Equatable {
    /// Opaque, non-zero and never reused within one service. Not an OS handle.
    public var id: UInt64
    /// Nearest reported ancestor, or 0.
    public var parentID: UInt64
    public var role: AccessibilityRole
    public var actions: AccessibilityActions
    public var isEnabled: Bool
    public var isVisible: Bool
    /// A secure text field. Its value is never read and it is never typed into.
    public var isSecure: Bool
    /// Window-local logical points, top-left origin of the selected window.
    public var bounds: CGRect
    /// Accessible title, description or placeholder. Never a field value.
    /// Nil when absent, too long or containing control or bidi characters.
    public var label: String?

    public init(id: UInt64, parentID: UInt64, role: AccessibilityRole, actions: AccessibilityActions, isEnabled: Bool, isVisible: Bool, isSecure: Bool, bounds: CGRect, label: String?) {
        self.id = id
        self.parentID = parentID
        self.role = role
        self.actions = actions
        self.isEnabled = isEnabled
        self.isVisible = isVisible
        self.isSecure = isSecure
        self.bounds = bounds
        self.label = label
    }
}

/// Why an enumeration did not cover the whole window. Empty means complete.
public struct AccessibilityIncompleteness: OptionSet, Sendable, Hashable {
    public let rawValue: UInt32
    public init(rawValue: UInt32) { self.rawValue = rawValue }

    /// More elements remained after the element cap.
    public static let elementCap = Self(rawValue: 1)
    /// Children remained below the depth cap.
    public static let depthCap = Self(rawValue: 2)
    /// A node had more children than one bounded read returns.
    public static let childrenTruncated = Self(rawValue: 4)
    /// The query ran out of its time budget.
    public static let timeBudget = Self(rawValue: 8)
    /// A subtree could not be read (timeout, destroyed element, app busy).
    public static let unreadableSubtree = Self(rawValue: 16)
    /// The calling task was cancelled.
    public static let cancelled = Self(rawValue: 32)
    /// A reported child belongs to another process or does not name its
    /// parent as `AXParent`. It was neither described nor expanded.
    public static let unrelatedBranch = Self(rawValue: 64)
}

/// A bounded semantic query of the selected window.
public struct AccessibilitySnapshot: Sendable, Equatable {
    public var scopeID: UInt64
    public var generation: UInt64
    /// Monotonic per service; facts read later always have a larger sequence.
    public var observationSequence: UInt64
    public var geometryRevision: UInt64
    public var focus: AccessibilityFocus
    public var incompleteness: AccessibilityIncompleteness
    public var elements: [AccessibilityElement]

    /// The enumeration covered the whole window. Only then may a match be called unique.
    public var isComplete: Bool { incompleteness.isEmpty }
}

/// Where keyboard focus is, as far as Accessibility can tell.
public enum AccessibilityFocus: Sendable, Equatable {
    /// An element of the selected window.
    case element(UInt64)
    /// Focus is in another window or application, or no control is focused
    /// while the selected window is the application's focused window. The ID
    /// is a per-scope placeholder (one for each of the two meanings) that
    /// never names an element, so it never matches a target.
    case outsideScope(UInt64)
    /// Not readable, unsupported by the application, or no focused control
    /// while another window is focused.
    case unknown

    /// Value for the core's `focused_element_id`.
    public var coreElementID: UInt64? {
        switch self {
        case .element(let id), .outsideScope(let id): id
        case .unknown: nil
        }
    }
}

/// Whether the selected window is ready to be acted on after the app handed
/// the target application back (activated it). See
/// ``AccessibilityService/handBackStatus(geometry:)``.
public enum AccessibilityHandBack: Sendable, Equatable {
    /// The target application is active, its focused window is the selected
    /// window, no sheet covers it and the focused element is readable.
    case ready
    /// Another application is active, or the active application is unknown.
    case applicationInactive
    /// A sheet covers the selected window, or the application's focused
    /// window is a dialog, a sheet or modal.
    case dialogFocused
    /// Another ordinary window of the target application is focused.
    case otherWindowFocused
    /// The focused window or element cannot be read or placed, or the window
    /// has children that cannot be inspected. Never treated as ready.
    case focusUnknown
}

/// Scroll state of a scroll area's vertical scroller: 0 at the top, 1 at the bottom.
public struct AccessibilityScrollFacts: Sendable, Equatable {
    public var position: Double
    public var atStart: Bool
    public var atEnd: Bool

    public init(position: Double, atStart: Bool, atEnd: Bool) {
        self.position = position
        self.atStart = atStart
        self.atEnd = atEnd
    }
}

/// A selection in UTF-8 bytes of the field value, as the core expects.
public struct AccessibilityTextSelection: Sendable, Equatable {
    public var start: UInt32
    public var length: UInt32

    public init(start: UInt32, length: UInt32) {
        self.start = start
        self.length = length
    }
}

/// Optional facts. Field contents are read only when the operation needs them.
public struct AccessibilityFactsContent: OptionSet, Sendable, Hashable {
    public let rawValue: UInt32
    public init(rawValue: UInt32) { self.rawValue = rawValue }

    public static let value = Self(rawValue: 1)
    public static let selection = Self(rawValue: 2)
    public static let scroll = Self(rawValue: 4)
    public static let menuState = Self(rawValue: 8)

    /// What verifying `primitive` needs.
    public static func needed(for primitive: NativePrimitive) -> Self {
        switch primitive {
        case .focus: []
        case .scroll: .scroll
        case .openMenu: .menuState
        case .insertText: [.value, .selection]
        case .press: []
        case .confirmField: .value
        }
    }
}

/// A fresh re-read of one element and its window: evidence, never a verdict.
public struct AccessibilityFacts: Sendable, Equatable {
    public var elementID: UInt64
    public var observationSequence: UInt64
    public var geometryRevision: UInt64
    public var focus: AccessibilityFocus
    public var role: AccessibilityRole
    public var actions: AccessibilityActions
    public var isEnabled: Bool
    public var isVisible: Bool
    public var isSecure: Bool
    /// A sheet or another window of the application obstructs the target.
    public var isBlocked: Bool
    /// The target application is the focused (active) application.
    public var isApplicationFocused: Bool
    /// Window-local logical points.
    public var bounds: CGRect
    /// Only when requested, readable, non-secure and at most `maximumValueBytes`.
    public var value: String?
    /// Only alongside `value`.
    public var selection: AccessibilityTextSelection?
    public var scroll: AccessibilityScrollFacts?
    public var menuOpen: Bool?
    /// The element's approved accessible label, read with every facts read
    /// (never for a secure field). A press re-checks it against the label
    /// the user approved; it is not a field value.
    public var label: String? = nil
}

/// The selected window's geometry as the caller currently believes it.
public struct AccessibilityGeometry: Sendable, Equatable {
    /// Observation geometry revision the caller associates with `frame`.
    public var revision: UInt64
    /// Window frame in Core Graphics global points (top-left origin).
    public var frame: CGRect

    public init(revision: UInt64, frame: CGRect) {
        self.revision = revision
        self.frame = frame
    }
}

/// The window Accessibility work is confined to.
public struct AccessibilityScope: Sendable, Equatable {
    public var id: UInt64
    public var windowNumber: CGWindowID
    public var processID: pid_t
    public var geometry: AccessibilityGeometry
}

/// Why Accessibility work stopped. Carries no content.
public enum AccessibilityFailure: Error, Sendable, Equatable {
    /// Swoop is not trusted for Accessibility. Nothing was prompted.
    case notTrusted
    case noScope
    /// The selected window no longer exists.
    case windowGone
    /// The window number now belongs to another process.
    case ownerChanged
    /// The selection is a Swoop window.
    case ownProcess
    /// No Accessibility window of the owner matches the selected window.
    case windowNotFound
    /// Several Accessibility windows match. The target cannot be isolated.
    case ambiguousWindow
    /// The scoped window was destroyed or replaced.
    case scopeLost
    /// The window moved or resized. Re-resolve with a new geometry revision.
    case geometryChanged
    /// The ID was never issued in this scope or was evicted.
    case unknownElement
    /// The element no longer exists.
    case staleElement
    /// A required attribute could not be read.
    case unreadable
    /// The application did not answer within the messaging timeout.
    case timedOut
    case cancelled
}

// MARK: - Redacted descriptions
//
// Labels, field values and selections never appear in `description`,
// `debugDescription`, `dump` or test failure output: only their sizes.

private func redacted(_ text: String?) -> String {
    text.map { "<\($0.utf8.count) bytes>" } ?? "nil"
}

extension AccessibilityElement: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    public var description: String {
        "AccessibilityElement(id: \(id), parentID: \(parentID), role: \(role), actions: \(actions.rawValue), enabled: \(isEnabled), "
            + "visible: \(isVisible), secure: \(isSecure), bounds: \(bounds), label: \(redacted(label)))"
    }

    public var debugDescription: String { description }
    public var customMirror: Mirror {
        Mirror(self, children: ["id": id, "role": role, "label": redacted(label)], displayStyle: .struct)
    }
}

extension AccessibilitySnapshot: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    public var description: String {
        "AccessibilitySnapshot(scopeID: \(scopeID), generation: \(generation), sequence: \(observationSequence), "
            + "revision: \(geometryRevision), focus: \(focus), incompleteness: \(incompleteness.rawValue), elements: \(elements))"
    }

    public var debugDescription: String { description }
    public var customMirror: Mirror {
        Mirror(self, children: ["scopeID": scopeID, "generation": generation, "elements": elements.count], displayStyle: .struct)
    }
}

extension AccessibilityFacts: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    public var description: String {
        "AccessibilityFacts(elementID: \(elementID), sequence: \(observationSequence), revision: \(geometryRevision), focus: \(focus), "
            + "role: \(role), actions: \(actions.rawValue), enabled: \(isEnabled), visible: \(isVisible), secure: \(isSecure), "
            + "blocked: \(isBlocked), applicationFocused: \(isApplicationFocused), bounds: \(bounds), value: \(redacted(value)), "
            + "selection: \(selection == nil ? "nil" : "<redacted>"), scroll: \(scroll.map { "\($0.position)" } ?? "nil"), "
            + "menuOpen: \(menuOpen.map { "\($0)" } ?? "nil"), label: \(redacted(label)))"
    }

    public var debugDescription: String { description }
    public var customMirror: Mirror {
        Mirror(self, children: ["elementID": elementID, "observationSequence": observationSequence, "role": role,
                                "value": redacted(value)], displayStyle: .struct)
    }
}
