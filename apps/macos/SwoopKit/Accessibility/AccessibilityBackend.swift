import CoreGraphics
import Darwin

/// Accessibility errors without content. Mirrors the `AXError` cases the adapter distinguishes.
public enum AXCallError: Error, Sendable, Equatable {
    /// Accessibility is not enabled for this process.
    case apiDisabled
    /// The element no longer exists.
    case invalidElement
    /// The application did not answer (messaging timeout) or is busy.
    case cannotComplete
    case attributeUnsupported
    case actionUnsupported
    case noValue
    case notImplemented
    case illegalArgument
    case failure(Int32)
}

/// A decoded attribute value. Unknown types are reported as `.unsupportedType`, never coerced.
public enum AXAttributeValue<Node: Sendable>: Sendable {
    case string(String)
    case bool(Bool)
    case number(Double)
    case point(CGPoint)
    case size(CGSize)
    /// A `CFRange`: UTF-16 units for text ranges.
    case range(location: Int, length: Int)
    case element(Node)
    case elements([Node])
    case unsupportedType
}

extension AXAttributeValue: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    /// Never includes the string itself: values may be field contents.
    public var description: String {
        switch self {
        case .string(let value): "string(\(value.utf8.count) bytes)"
        case .bool(let value): "bool(\(value))"
        case .number(let value): "number(\(value))"
        case .point(let value): "point(\(value.x), \(value.y))"
        case .size(let value): "size(\(value.width), \(value.height))"
        case .range(let location, let length): "range(\(location), \(length))"
        case .element: "element"
        case .elements(let nodes): "elements(\(nodes.count))"
        case .unsupportedType: "unsupportedType"
        }
    }

    public var debugDescription: String { description }
    public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .enum) }
}

/// The only mutations the adapter can ask Accessibility to perform. There is
/// deliberately no key, mouse, coordinate, clipboard or arbitrary attribute
/// or action primitive.
public enum NativeMutation: Sendable, Equatable {
    /// Set `AXFocused` to true.
    case setFocused
    /// Set `AXSelectedText`: replaces the current selection (or inserts at the caret).
    case replaceSelectedText(String)
    /// Set a scroll bar's `AXValue` (0...1).
    case setScrollBarValue(Double)
    /// Perform `AXShowMenu`.
    case showMenu
    /// Perform `AXPress` on a plain button, once.
    case press
    /// Perform `AXIncrement` on a scroll bar (one line down).
    case increment
    /// Perform `AXDecrement` on a scroll bar (one line up).
    case decrement
    /// Perform `AXConfirm` on a field that lists it (submits the field).
    case confirm
}

extension NativeMutation: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    /// Never includes the inserted text, only its size.
    public var description: String {
        switch self {
        case .setFocused: "setFocused"
        case .replaceSelectedText(let text): "replaceSelectedText(\(text.utf8.count) bytes)"
        case .setScrollBarValue(let value): "setScrollBarValue(\(value))"
        case .showMenu: "showMenu"
        case .press: "press"
        case .increment: "increment"
        case .decrement: "decrement"
        case .confirm: "confirm"
        }
    }

    public var debugDescription: String { description }
    public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .enum) }
}

/// Raw Accessibility calls. Every method may block until the messaging
/// timeout; `AccessibilityService` calls them only on its serial worker.
///
/// The production implementation is ``SystemAccessibilityBackend``. Tests use
/// a synthetic tree.
public protocol AccessibilityBackend: Sendable {
    associatedtype Node: Hashable & Sendable

    /// Reads trust without prompting.
    func isProcessTrusted() -> Bool
    func applicationElement(for processID: pid_t) -> Node
    /// Sets the process-wide default messaging timeout (the system-wide
    /// element). It bounds every handle that has no timeout of its own,
    /// including the element handles returned by later reads, which do not
    /// inherit a timeout set on the application element.
    func setDefaultMessagingTimeout(seconds: Float) -> Result<Void, AXCallError>
    /// Sets the messaging timeout of the `application` handle itself.
    func setMessagingTimeout(seconds: Float, for application: Node) -> Result<Void, AXCallError>
    func processID(of node: Node) -> Result<pid_t, AXCallError>
    func attribute(_ name: String, of node: Node) -> Result<AXAttributeValue<Node>, AXCallError>
    /// At most `limit` elements of an array attribute, and the attribute's total count.
    func elements(_ name: String, of node: Node, limit: Int) -> Result<(nodes: [Node], total: Int), AXCallError>
    func isSettable(_ name: String, of node: Node) -> Result<Bool, AXCallError>
    func actionNames(of node: Node) -> Result<[String], AXCallError>
    /// Process ID of the application that has keyboard focus.
    func focusedApplicationProcessID() -> Result<pid_t, AXCallError>
    /// Whether any process holds secure keyboard entry (a password prompt).
    func isSecureEventInputEnabled() -> Bool
    func apply(_ mutation: NativeMutation, to node: Node) -> Result<Void, AXCallError>
}

/// Attribute, role and action names the adapter reads. Strings match the HIServices constants.
enum AXName {
    static let role = "AXRole"
    static let subrole = "AXSubrole"
    static let title = "AXTitle"
    static let description = "AXDescription"
    static let placeholder = "AXPlaceholderValue"
    static let enabled = "AXEnabled"
    static let focused = "AXFocused"
    static let hidden = "AXHidden"
    static let position = "AXPosition"
    static let size = "AXSize"
    static let children = "AXChildren"
    static let windows = "AXWindows"
    static let parent = "AXParent"
    static let focusedUIElement = "AXFocusedUIElement"
    static let focusedWindow = "AXFocusedWindow"
    static let value = "AXValue"
    static let numberOfCharacters = "AXNumberOfCharacters"
    static let selectedText = "AXSelectedText"
    static let selectedTextRange = "AXSelectedTextRange"
    static let verticalScrollBar = "AXVerticalScrollBar"
    static let expanded = "AXExpanded"
    static let minimized = "AXMinimized"
    static let orientation = "AXOrientation"
    static let modal = "AXModal"

    static let windowRole = "AXWindow"
    static let buttonRole = "AXButton"
    static let sheetRole = "AXSheet"
    static let menuRole = "AXMenu"
    static let scrollBarRole = "AXScrollBar"
    static let checkBoxRole = "AXCheckBox"
    static let radioButtonRole = "AXRadioButton"
    static let linkRole = "AXLink"
    static let tabRole = "AXTab"
    static let switchRole = "AXSwitch"
    /// A tab of a tab group reports `AXRadioButton` with this subrole.
    static let tabButtonSubrole = "AXTabButton"
    /// An on/off switch reports `AXCheckBox` with this subrole.
    static let switchSubrole = "AXSwitch"
    static let verticalOrientation = "AXVerticalOrientation"
    static let secureTextFieldSubrole = "AXSecureTextField"
    static let searchFieldSubrole = "AXSearchField"
    static let dialogSubrole = "AXDialog"
    static let systemDialogSubrole = "AXSystemDialog"

    static let showMenuAction = "AXShowMenu"
    static let pressAction = "AXPress"
    static let incrementAction = "AXIncrement"
    static let decrementAction = "AXDecrement"
    static let confirmAction = "AXConfirm"
}
