import CoreGraphics

/// What the adapter learned about one node. Never includes a field value.
struct NodeDescription: Equatable {
    var role: AccessibilityRole
    var actions: AccessibilityActions
    var isEnabled: Bool
    var isVisible: Bool
    var isSecure: Bool
    var bounds: CGRect
    var label: String?
}

/// How a scroll area can be scrolled by one small native increment.
enum ScrollMechanism: Equatable {
    /// `AXIncrement`/`AXDecrement` on the vertical scroll bar.
    case stepActions
    /// The vertical scroll bar's `AXValue` is settable.
    case settableValue
}

/// Where a node sits relative to the scoped window.
enum Containment<Node> {
    /// Inside the window. `path` runs from the window's child down to the node.
    case inside(path: [Node])
    case outside
    case unknown
}

/// Which window of the target application holds keyboard focus.
enum WindowFocus: Equatable {
    case selected
    /// A sheet on the selected window, or a dialog, sheet or modal window focused.
    case dialog
    /// Another ordinary window of the application.
    case other
    case unknown
}

/// A wall-clock deadline for one query, shared by every bounded loop in it.
struct QueryDeadline {
    let deadline: UInt64
    let clock: @Sendable () -> UInt64

    init(budget: UInt64, clock: @escaping @Sendable () -> UInt64) {
        let sum = clock().addingReportingOverflow(budget)
        self.deadline = sum.overflow ? .max : sum.partialValue
        self.clock = clock
    }

    var isExpired: Bool { clock() >= deadline }
}

/// Bounded, typed reads on top of an ``AccessibilityBackend``. Runs on the
/// service's worker only. Benign absences (unsupported attribute, no value)
/// become defaults; every other error propagates so callers can fail closed.
struct AccessibilityReader<Backend: AccessibilityBackend> {
    typealias Node = Backend.Node

    let backend: Backend
    let limits: AccessibilityLimits

    // MARK: Typed attributes

    func optional(_ name: String, of node: Node) throws(AXCallError) -> AXAttributeValue<Node>? {
        switch backend.attribute(name, of: node) {
        case .success(let value): return value
        case .failure(.attributeUnsupported), .failure(.noValue): return nil
        case .failure(let error): throw error
        }
    }

    func string(_ name: String, of node: Node) throws(AXCallError) -> String? {
        if case .string(let value)? = try optional(name, of: node) { return value }
        return nil
    }

    func bool(_ name: String, of node: Node) throws(AXCallError) -> Bool? {
        switch try optional(name, of: node) {
        case .bool(let value)?: return value
        case .number(let value)?: return value != 0
        default: return nil
        }
    }

    func number(_ name: String, of node: Node) throws(AXCallError) -> Double? {
        if case .number(let value)? = try optional(name, of: node), value.isFinite { return value }
        return nil
    }

    func element(_ name: String, of node: Node) throws(AXCallError) -> Node? {
        if case .element(let value)? = try optional(name, of: node) { return value }
        return nil
    }

    func settable(_ name: String, of node: Node) throws(AXCallError) -> Bool {
        switch backend.isSettable(name, of: node) {
        case .success(let value): return value
        case .failure(.attributeUnsupported), .failure(.noValue): return false
        case .failure(let error): throw error
        }
    }

    func actionNames(of node: Node) throws(AXCallError) -> [String] {
        switch backend.actionNames(of: node) {
        case .success(let names): return names
        case .failure(.actionUnsupported), .failure(.attributeUnsupported), .failure(.noValue): return []
        case .failure(let error): throw error
        }
    }

    func children(_ name: String, of node: Node, limit: Int) throws(AXCallError) -> (nodes: [Node], total: Int) {
        try strictChildren(name, of: node, limit: limit) ?? ([], 0)
    }

    /// Like ``children(_:of:limit:)``, but an unsupported attribute or one
    /// with no value is nil instead of "no children", for callers that must
    /// have seen every child (dialog and window-focus checks) and fail closed.
    func strictChildren(_ name: String, of node: Node, limit: Int) throws(AXCallError) -> (nodes: [Node], total: Int)? {
        switch backend.elements(name, of: node, limit: limit) {
        case .success(let result): return result
        case .failure(.attributeUnsupported), .failure(.noValue): return nil
        case .failure(let error): throw error
        }
    }

    /// Global frame (Core Graphics points) of a node, or nil when unreadable.
    func frame(of node: Node) throws(AXCallError) -> CGRect? {
        guard case .point(let origin)? = try optional(AXName.position, of: node),
              case .size(let size)? = try optional(AXName.size, of: node) else { return nil }
        let rect = CGRect(origin: origin, size: size)
        guard [rect.minX, rect.minY, rect.width, rect.height].allSatisfy(\.isFinite) else { return nil }
        return rect
    }

    func processID(of node: Node) throws(AXCallError) -> pid_t {
        switch backend.processID(of: node) {
        case .success(let pid): return pid
        case .failure(let error): throw error
        }
    }

    // MARK: Elements

    /// Whether `child`, reported in `parent`'s children, really belongs
    /// there: same process as the scope and `AXParent` naming `parent`. Read
    /// before anything else about the child (role, labels, children).
    func belongs(_ child: Node, to parent: Node, processID: pid_t) throws(AXCallError) -> Bool {
        guard try self.processID(of: child) == processID else { return false }
        return try element(AXName.parent, of: child) == parent
    }

    /// Whether `node`, already proven to be a child of `window` (same
    /// process, `AXParent` naming the window), is one of the window's own
    /// standard title bar buttons: role `AXButton`, a title bar button
    /// subrole, and the window itself naming this very node under that
    /// attribute (the full screen and zoom attributes may name the same green
    /// button). The system owns such a button's subtree: on macOS 26 the full
    /// screen button reports a tiling group whose `AXParent` is not the
    /// button. The traversal describes the button but never reads its
    /// children. Anything short of this positive match is expanded as usual,
    /// with every ownership check.
    func isStandardTitleBarButton(_ node: Node, of window: Node) throws(AXCallError) -> Bool {
        guard node != window, try string(AXName.role, of: node) == TitleBarButton.role,
              let subrole = try string(AXName.subrole, of: node),
              let attributes = TitleBarButton.windowAttributes[subrole] else { return false }
        for attribute in attributes where try element(attribute, of: window) == node {
            return true
        }
        return false
    }

    /// Role and secure-field classification, re-read from the node.
    func classification(of node: Node) throws(AXCallError) -> (role: AccessibilityRole, secure: Bool) {
        AccessibilityClassifier.role(axRole: try string(AXName.role, of: node), subrole: try string(AXName.subrole, of: node))
    }

    /// Describes `node` if its role is one the policy uses, or always when
    /// `force` is set (the focused element). Returns nil for other roles
    /// after a single role read. For a scroll area, also returns the validated
    /// vertical scroll bar the description relied on.
    ///
    /// A highlight-only role (check box, radio button, link, tab, switch) is
    /// described from its role, state, frame and title or description alone:
    /// no settable or action query, so it carries no operation, and never its
    /// value (checked state), URL, placeholder or children's text.
    func describe(_ node: Node, windowFrame: CGRect, force: Bool, processID: pid_t) throws(AXCallError) -> (description: NodeDescription, scrollBar: Node?)? {
        let axRole = try string(AXName.role, of: node)
        let subrole = try string(AXName.subrole, of: node)
        var (role, secure) = AccessibilityClassifier.role(axRole: axRole, subrole: subrole)
        guard role != .other || secure || force else { return nil }

        var actions: AccessibilityActions = []
        var scrollBar: Node?
        if !role.isHighlightOnly, try settable(AXName.focused, of: node) { actions.insert(.focus) }
        if role.isEditable, !secure, try settable(AXName.selectedText, of: node) { actions.insert(.insertText) }
        var names: [String]?
        // Submitting is offered only where the field itself lists the
        // operation: never inferred from the role, never a key event.
        if role.isSingleLineField, !secure, try actionNames(of: node).contains(AXName.confirmAction) { actions.insert(.confirm) }
        if role == .menuButton {
            let read = try actionNames(of: node)
            names = read
            if read.contains(AXName.showMenuAction) {
                actions.insert(.openMenu)
            } else {
                role = .button
            }
        }
        // Press is offered only for a real `AXButton` exposing `AXPress`: a
        // pop-up or menu button that merely reads as a button never is.
        if role == .button, !secure, axRole == AXName.buttonRole {
            let pressNames: [String]
            if let names { pressNames = names } else { pressNames = try actionNames(of: node) }
            if pressNames.contains(AXName.pressAction) { actions.insert(.press) }
        }
        if role == .scrollArea, let bar = try verticalScrollBar(of: node, processID: processID) {
            scrollBar = bar
            if try scrollMechanism(of: bar) != nil { actions.insert(.scroll) }
        }

        let enabled = try bool(AXName.enabled, of: node) ?? (role == .other || role == .scrollArea)
        let hidden = try bool(AXName.hidden, of: node) ?? false
        var bounds = CGRect.zero
        var visible = false
        if let global = try frame(of: node),
           let local = AccessibilityClassifier.windowLocalBounds(position: global.origin, size: global.size, windowOrigin: windowFrame.origin) {
            bounds = local
            visible = AccessibilityClassifier.isVisible(bounds: local, windowSize: windowFrame.size, hidden: hidden)
        }

        let label: String?
        if secure {
            label = nil
        } else {
            let title = try string(AXName.title, of: node)
            let description = try string(AXName.description, of: node)
            let placeholder = role.isEditable ? try string(AXName.placeholder, of: node) : nil
            label = AccessibilityClassifier.label(from: [title, description, placeholder], maximumBytes: limits.maximumLabelBytes)
        }

        return (NodeDescription(role: role, actions: actions, isEnabled: enabled, isVisible: visible, isSecure: secure, bounds: bounds, label: label), scrollBar)
    }

    /// The scroll area's vertical scroll bar, only if it really is one: role
    /// `AXScrollBar` (never a slider or another control), the scope's process,
    /// `AXParent` naming the scroll area and, when reported, vertical
    /// orientation. Nil otherwise: such an area cannot be scrolled.
    func verticalScrollBar(of scrollArea: Node, processID: pid_t) throws(AXCallError) -> Node? {
        guard let bar = try element(AXName.verticalScrollBar, of: scrollArea), bar != scrollArea,
              try self.processID(of: bar) == processID,
              try string(AXName.role, of: bar) == AXName.scrollBarRole,
              try element(AXName.parent, of: bar) == scrollArea else { return nil }
        if let orientation = try string(AXName.orientation, of: bar), orientation != AXName.verticalOrientation { return nil }
        return bar
    }

    func scrollMechanism(of bar: Node) throws(AXCallError) -> ScrollMechanism? {
        let names = try actionNames(of: bar)
        if names.contains(AXName.incrementAction), names.contains(AXName.decrementAction) { return .stepActions }
        if try settable(AXName.value, of: bar) { return .settableValue }
        return nil
    }

    /// Finds whether `node` lies inside `window` by following parents,
    /// bounded by `maximumParentWalk` and `deadline`. Every node on the way
    /// must belong to `processID`; otherwise containment is unknown.
    /// Throws `cannotComplete` when the deadline passes.
    func containment(of node: Node, in window: Node, processID: pid_t, deadline: QueryDeadline) throws(AXCallError) -> Containment<Node> {
        var path: [Node] = []
        var seen = Set<Node>()
        var current = node
        for _ in 0..<limits.maximumParentWalk {
            if deadline.isExpired { throw .cannotComplete }
            if current == window { return .inside(path: path.reversed()) }
            guard seen.insert(current).inserted else { return .unknown }
            guard try self.processID(of: current) == processID else { return .unknown }
            path.append(current)
            if try string(AXName.role, of: current) == AXName.windowRole { return .outside }
            guard let parent = try element(AXName.parent, of: current) else { return .outside }
            current = parent
        }
        return .unknown
    }

    // MARK: Facts

    /// A sheet on the window, or another window of the app holding focus.
    /// Fails towards blocked: children it could not fully see (unsupported or
    /// missing `AXChildren`, truncated, or from another process or parent)
    /// count as a possible dialog.
    func isBlocked(window: Node, application: Node, processID: pid_t, deadline: QueryDeadline) throws(AXCallError) -> Bool {
        guard let children = try strictChildren(AXName.children, of: window, limit: limits.maximumChildrenPerNode) else { return true }
        if children.total > children.nodes.count { return true }
        for child in children.nodes {
            if deadline.isExpired { throw .cannotComplete }
            guard try belongs(child, to: window, processID: processID) else { return true }
            if try string(AXName.role, of: child) == AXName.sheetRole { return true }
        }
        if let focusedWindow = try element(AXName.focusedWindow, of: application), focusedWindow != window {
            return true
        }
        return false
    }

    /// Where the application's keyboard focus window is relative to the
    /// selected window. A sheet on the selected window counts as a dialog
    /// whatever is focused; children that cannot be inspected (unsupported or
    /// missing `AXChildren` included) make it unknown. The focused window's
    /// dialog and modal state is checked before it can count as the selected
    /// window: a selected window that is itself a dialog or modal is `.dialog`.
    func windowFocus(window: Node, application: Node, processID: pid_t, deadline: QueryDeadline) throws(AXCallError) -> WindowFocus {
        guard let children = try strictChildren(AXName.children, of: window, limit: limits.maximumChildrenPerNode) else { return .unknown }
        if children.total > children.nodes.count { return .unknown }
        for child in children.nodes {
            if deadline.isExpired { throw .cannotComplete }
            guard try belongs(child, to: window, processID: processID) else { return .unknown }
            if try string(AXName.role, of: child) == AXName.sheetRole { return .dialog }
        }
        guard let focused = try element(AXName.focusedWindow, of: application) else { return .unknown }
        guard try self.processID(of: focused) == processID else { return .unknown }
        let role = try string(AXName.role, of: focused)
        let subrole = try string(AXName.subrole, of: focused)
        if role == AXName.sheetRole || subrole == AXName.dialogSubrole || subrole == AXName.systemDialogSubrole { return .dialog }
        if try bool(AXName.modal, of: focused) == true { return .dialog }
        guard role == AXName.windowRole else { return .unknown }
        return focused == window ? .selected : .other
    }

    /// The field value when readable and within the byte limit. Never called for secure fields.
    func value(of node: Node) throws(AXCallError) -> String? {
        if let characters = try number(AXName.numberOfCharacters, of: node), characters > Double(limits.maximumValueBytes) {
            return nil
        }
        guard let value = try string(AXName.value, of: node), value.utf8.count <= limits.maximumValueBytes else { return nil }
        return value
    }

    func selection(of node: Node, value: String) throws(AXCallError) -> AccessibilityTextSelection? {
        guard case .range(let location, let length)? = try optional(AXName.selectedTextRange, of: node) else { return nil }
        return AccessibilityClassifier.utf8Selection(in: value, location: location, length: length)
    }

    /// Scroll state read from an already validated vertical scroll bar.
    func scrollFacts(ofBar bar: Node) throws(AXCallError) -> AccessibilityScrollFacts? {
        guard let position = try number(AXName.value, of: bar) else { return nil }
        let clamped = min(max(position, 0), 1)
        return AccessibilityScrollFacts(position: clamped, atStart: clamped <= limits.scrollEdgeEpsilon, atEnd: clamped >= 1 - limits.scrollEdgeEpsilon)
    }

    func menuOpen(of node: Node) throws(AXCallError) -> Bool? {
        if let expanded = try bool(AXName.expanded, of: node) { return expanded }
        let children = try children(AXName.children, of: node, limit: 16)
        for child in children.nodes where try string(AXName.role, of: child) == AXName.menuRole {
            return true
        }
        // Children it could not see might hold the menu: unknown, not closed.
        return children.total <= children.nodes.count ? false : nil
    }
}

/// The standard window buttons (`kAX…ButtonSubrole` and the window's
/// `kAX…ButtonAttribute`, which share their names).
private enum TitleBarButton {
    static let role = "AXButton"
    static let close = "AXCloseButton"
    static let minimize = "AXMinimizeButton"
    static let zoom = "AXZoomButton"
    static let fullScreen = "AXFullScreenButton"

    /// For each title bar subrole, the window attributes that may name the button.
    static let windowAttributes: [String: [String]] = [
        close: [close],
        minimize: [minimize],
        zoom: [zoom, fullScreen],
        fullScreen: [fullScreen, zoom],
    ]
}
