import ApplicationServices
import Foundation
import Carbon.HIToolbox

/// An `AXUIElement` handle. It never leaves the Accessibility worker: callers
/// see scoped IDs only. Equality and hashing use `CFEqual`/`CFHash`, which
/// identify the same UI element across separate queries.
public struct SystemAXNode: Hashable, @unchecked Sendable {
    // AXUIElement is an immutable CF reference. It is only messaged on the
    // service's serial worker, never concurrently.
    let element: AXUIElement

    public static func == (lhs: Self, rhs: Self) -> Bool { CFEqual(lhs.element, rhs.element) }
    public func hash(into hasher: inout Hasher) { hasher.combine(CFHash(element)) }
}

/// Production backend: public HIServices Accessibility calls only. It never
/// prompts for trust, posts events or reads the pasteboard.
public struct SystemAccessibilityBackend: AccessibilityBackend {
    public typealias Node = SystemAXNode

    public init() {}

    public func isProcessTrusted() -> Bool { AXIsProcessTrusted() }

    public func applicationElement(for processID: pid_t) -> SystemAXNode {
        SystemAXNode(element: AXUIElementCreateApplication(processID))
    }

    public func setDefaultMessagingTimeout(seconds: Float) -> Result<Void, AXCallError> {
        let status = AXUIElementSetMessagingTimeout(AXUIElementCreateSystemWide(), seconds)
        return status == .success ? .success(()) : .failure(Self.map(status))
    }

    public func setMessagingTimeout(seconds: Float, for application: SystemAXNode) -> Result<Void, AXCallError> {
        let status = AXUIElementSetMessagingTimeout(application.element, seconds)
        return status == .success ? .success(()) : .failure(Self.map(status))
    }

    public func processID(of node: SystemAXNode) -> Result<pid_t, AXCallError> {
        var pid: pid_t = 0
        let status = AXUIElementGetPid(node.element, &pid)
        return status == .success ? .success(pid) : .failure(Self.map(status))
    }

    public func attribute(_ name: String, of node: SystemAXNode) -> Result<AXAttributeValue<SystemAXNode>, AXCallError> {
        var value: CFTypeRef?
        let status = AXUIElementCopyAttributeValue(node.element, name as CFString, &value)
        guard status == .success else { return .failure(Self.map(status)) }
        guard let value else { return .failure(.noValue) }
        return .success(Self.decode(value))
    }

    public func elements(_ name: String, of node: SystemAXNode, limit: Int) -> Result<(nodes: [SystemAXNode], total: Int), AXCallError> {
        var count: CFIndex = 0
        let countStatus = AXUIElementGetAttributeValueCount(node.element, name as CFString, &count)
        guard countStatus == .success else { return .failure(Self.map(countStatus)) }
        guard count > 0, limit > 0 else { return .success(([], max(count, 0))) }
        var values: CFArray?
        let status = AXUIElementCopyAttributeValues(node.element, name as CFString, 0, min(count, limit), &values)
        guard status == .success else { return .failure(Self.map(status)) }
        let nodes = (values as? [AnyObject] ?? []).compactMap { item -> SystemAXNode? in
            guard CFGetTypeID(item) == AXUIElementGetTypeID() else { return nil }
            return SystemAXNode(element: item as! AXUIElement)
        }
        return .success((nodes, count))
    }

    public func isSettable(_ name: String, of node: SystemAXNode) -> Result<Bool, AXCallError> {
        var settable: DarwinBoolean = false
        let status = AXUIElementIsAttributeSettable(node.element, name as CFString, &settable)
        return status == .success ? .success(settable.boolValue) : .failure(Self.map(status))
    }

    public func actionNames(of node: SystemAXNode) -> Result<[String], AXCallError> {
        var names: CFArray?
        let status = AXUIElementCopyActionNames(node.element, &names)
        guard status == .success else { return .failure(Self.map(status)) }
        return .success(names as? [String] ?? [])
    }

    public func focusedApplicationProcessID() -> Result<pid_t, AXCallError> {
        let systemWide = SystemAXNode(element: AXUIElementCreateSystemWide())
        switch attribute(kAXFocusedApplicationAttribute as String, of: systemWide) {
        case .success(.element(let application)): return processID(of: application)
        case .success: return .failure(.noValue)
        case .failure(let error): return .failure(error)
        }
    }

    public func isSecureEventInputEnabled() -> Bool { IsSecureEventInputEnabled() }

    public func apply(_ mutation: NativeMutation, to node: SystemAXNode) -> Result<Void, AXCallError> {
        let status: AXError
        switch mutation {
        case .setFocused:
            status = AXUIElementSetAttributeValue(node.element, AXName.focused as CFString, kCFBooleanTrue)
        case .replaceSelectedText(let text):
            status = AXUIElementSetAttributeValue(node.element, AXName.selectedText as CFString, text as CFString)
        case .setScrollBarValue(let value):
            guard value.isFinite, (0...1).contains(value) else { return .failure(.illegalArgument) }
            status = AXUIElementSetAttributeValue(node.element, AXName.value as CFString, value as CFNumber)
        case .showMenu:
            status = AXUIElementPerformAction(node.element, AXName.showMenuAction as CFString)
        case .press:
            status = AXUIElementPerformAction(node.element, AXName.pressAction as CFString)
        case .increment:
            status = AXUIElementPerformAction(node.element, AXName.incrementAction as CFString)
        case .decrement:
            status = AXUIElementPerformAction(node.element, AXName.decrementAction as CFString)
        case .confirm:
            status = AXUIElementPerformAction(node.element, AXName.confirmAction as CFString)
        }
        return status == .success ? .success(()) : .failure(Self.map(status))
    }

    static func map(_ status: AXError) -> AXCallError {
        switch status {
        case .apiDisabled: .apiDisabled
        case .invalidUIElement, .invalidUIElementObserver: .invalidElement
        case .cannotComplete: .cannotComplete
        case .attributeUnsupported, .parameterizedAttributeUnsupported: .attributeUnsupported
        case .actionUnsupported: .actionUnsupported
        case .noValue: .noValue
        case .notImplemented: .notImplemented
        case .illegalArgument: .illegalArgument
        default: .failure(status.rawValue)
        }
    }

    static func decode(_ value: CFTypeRef) -> AXAttributeValue<SystemAXNode> {
        let type = CFGetTypeID(value)
        if type == CFStringGetTypeID() { return .string(value as! String) }
        if type == CFBooleanGetTypeID() { return .bool(CFBooleanGetValue((value as! CFBoolean))) }
        if type == CFNumberGetTypeID() { return .number((value as! NSNumber).doubleValue) }
        if type == AXUIElementGetTypeID() { return .element(SystemAXNode(element: value as! AXUIElement)) }
        if type == AXValueGetTypeID() {
            let axValue = value as! AXValue
            switch AXValueGetType(axValue) {
            case .cgPoint:
                var point = CGPoint.zero
                return AXValueGetValue(axValue, .cgPoint, &point) ? .point(point) : .unsupportedType
            case .cgSize:
                var size = CGSize.zero
                return AXValueGetValue(axValue, .cgSize, &size) ? .size(size) : .unsupportedType
            case .cfRange:
                var range = CFRange()
                return AXValueGetValue(axValue, .cfRange, &range) ? .range(location: range.location, length: range.length) : .unsupportedType
            default:
                return .unsupportedType
            }
        }
        if type == CFArrayGetTypeID() {
            let items = value as! [AnyObject]
            var nodes: [SystemAXNode] = []
            nodes.reserveCapacity(items.count)
            for item in items {
                guard CFGetTypeID(item) == AXUIElementGetTypeID() else { return .unsupportedType }
                nodes.append(SystemAXNode(element: item as! AXUIElement))
            }
            return .elements(nodes)
        }
        return .unsupportedType
    }
}

/// Identifies one running instance of a process: its start time, so a new
/// process that reuses the PID is never mistaken for the scoped application.
public enum ProcessInstanceIdentity {
    /// Start time in microseconds since 1970, or nil when the process does not exist.
    public static func launchIdentity(of processID: pid_t) -> UInt64? {
        guard processID > 0 else { return nil }
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, processID]
        guard sysctl(&mib, u_int(mib.count), &info, &size, nil, 0) == 0, size >= MemoryLayout<kinfo_proc>.stride,
              info.kp_proc.p_pid == processID else { return nil }
        let start = info.kp_proc.p_un.__p_starttime
        guard start.tv_sec > 0 else { return nil }
        return UInt64(start.tv_sec) &* 1_000_000 &+ UInt64(max(start.tv_usec, 0))
    }
}
