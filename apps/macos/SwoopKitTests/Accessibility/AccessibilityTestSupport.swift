import CoreGraphics
import Foundation
@testable import SwoopKit

/// A synthetic Accessibility tree. Nodes are integers. No real Accessibility
/// call, permission request or input event is ever made.
final class FakeAXBackend: AccessibilityBackend, @unchecked Sendable {
    typealias Node = Int

    struct Spec {
        var attributes: [String: AXAttributeValue<Int>] = [:]
        var children: [Int] = []
        var settable: Set<String> = []
        var actions: [String] = []
        var processID: pid_t = 0
        /// Error returned for any read of this node.
        var readError: AXCallError?
        /// Error returned for reads of one attribute only.
        var attributeErrors: [String: AXCallError] = [:]
        /// Error returned for reads of the action list only.
        var actionsError: AXCallError?
        var applyError: AXCallError?
        /// Added to the reported total of array attributes, as when an app
        /// reports more items than it returns.
        var extraTotal = 0
    }

    private let lock = NSRecursiveLock()
    private var specs: [Int: Spec] = [:]
    private var nextNode = 1000
    private var _trusted = true
    private var _secureInput = false
    private var _focusedApplication: pid_t = 0
    private var _mutations: [(NativeMutation, Int)] = []
    private var _reads: [(String, Int)] = []
    private var _timeouts: [Float] = []
    private var _defaultTimeouts: [Float] = []
    private var _timeoutError: AXCallError?
    private var _defaultTimeoutError: AXCallError?
    private var _focusedApplicationError: AXCallError?
    /// Called on every backend call (after the call is recorded).
    var onCall: (@Sendable (String) -> Void)?

    // MARK: Building

    func withLock<T>(_ body: () throws -> T) rethrows -> T {
        lock.lock()
        defer { lock.unlock() }
        return try body()
    }

    func application(_ pid: pid_t) -> Int {
        withLock {
            let id = -Int(pid)
            if specs[id] == nil { specs[id] = Spec(attributes: ["AXRole": .string("AXApplication")], processID: pid) }
            return id
        }
    }

    @discardableResult
    func add(_ role: String, subrole: String? = nil, in parent: Int, frame: CGRect? = nil, title: String? = nil,
             description: String? = nil, placeholder: String? = nil, enabled: Bool? = true,
             settable: Set<String> = [], actions: [String] = [], extra: [String: AXAttributeValue<Int>] = [:]) -> Int {
        withLock {
            let id = nextNode
            nextNode += 1
            var spec = Spec()
            spec.attributes["AXRole"] = .string(role)
            if let subrole { spec.attributes["AXSubrole"] = .string(subrole) }
            if let frame {
                spec.attributes["AXPosition"] = .point(frame.origin)
                spec.attributes["AXSize"] = .size(frame.size)
            }
            if let title { spec.attributes["AXTitle"] = .string(title) }
            if let description { spec.attributes["AXDescription"] = .string(description) }
            if let placeholder { spec.attributes["AXPlaceholderValue"] = .string(placeholder) }
            if let enabled { spec.attributes["AXEnabled"] = .bool(enabled) }
            spec.attributes["AXParent"] = .element(parent)
            for (key, value) in extra { spec.attributes[key] = value }
            spec.settable = settable
            spec.actions = actions
            spec.processID = specs[parent]?.processID ?? 0
            specs[id] = spec
            if role == "AXWindow", specs[parent]?.attributes["AXRole"].flatMap(Self.string) == "AXApplication" {
                var windows = Self.nodes(specs[parent]?.attributes["AXWindows"])
                windows.append(id)
                specs[parent]?.attributes["AXWindows"] = .elements(windows)
            } else {
                specs[parent]?.children.append(id)
            }
            return id
        }
    }

    func update(_ node: Int, _ body: (inout Spec) -> Void) {
        withLock { if specs[node] != nil { body(&specs[node]!) } }
    }

    func remove(_ node: Int) { withLock { _ = specs.removeValue(forKey: node) } }

    func set(_ name: String, _ value: AXAttributeValue<Int>?, on node: Int) {
        update(node) { $0.attributes[name] = value }
    }

    func focus(_ node: Int?, application: Int) {
        set("AXFocusedUIElement", node.map { .element($0) }, on: application)
    }

    var trusted: Bool { get { withLock { _trusted } } set { withLock { _trusted = newValue } } }
    var secureInput: Bool { get { withLock { _secureInput } } set { withLock { _secureInput = newValue } } }
    var focusedApplication: pid_t { get { withLock { _focusedApplication } } set { withLock { _focusedApplication = newValue } } }
    var mutations: [(NativeMutation, Int)] { withLock { _mutations } }
    var reads: [(String, Int)] { withLock { _reads } }
    var timeouts: [Float] { withLock { _timeouts } }
    var defaultTimeouts: [Float] { withLock { _defaultTimeouts } }
    /// Returned when setting the application handle's messaging timeout.
    var timeoutError: AXCallError? { get { withLock { _timeoutError } } set { withLock { _timeoutError = newValue } } }
    /// Returned when setting the process-default messaging timeout.
    var defaultTimeoutError: AXCallError? { get { withLock { _defaultTimeoutError } } set { withLock { _defaultTimeoutError = newValue } } }
    var focusedApplicationError: AXCallError? { get { withLock { _focusedApplicationError } } set { withLock { _focusedApplicationError = newValue } } }
    func clearReads() { withLock { _reads.removeAll() } }

    // MARK: AccessibilityBackend

    private func record(_ name: String, _ node: Int) {
        withLock { _reads.append((name, node)) }
        onCall?(name)
    }

    func isProcessTrusted() -> Bool { trusted }

    func applicationElement(for processID: pid_t) -> Int { application(processID) }

    func setDefaultMessagingTimeout(seconds: Float) -> Result<Void, AXCallError> {
        withLock {
            _defaultTimeouts.append(seconds)
            return _defaultTimeoutError.map { .failure($0) } ?? .success(())
        }
    }

    func setMessagingTimeout(seconds: Float, for application: Int) -> Result<Void, AXCallError> {
        withLock {
            _timeouts.append(seconds)
            return _timeoutError.map { .failure($0) } ?? .success(())
        }
    }

    func processID(of node: Int) -> Result<pid_t, AXCallError> {
        record("pid", node)
        return withLock {
            guard let spec = specs[node] else { return .failure(.invalidElement) }
            return .success(spec.processID)
        }
    }

    func attribute(_ name: String, of node: Int) -> Result<AXAttributeValue<Int>, AXCallError> {
        record(name, node)
        return withLock {
            guard trustedUnlocked else { return .failure(.apiDisabled) }
            guard let spec = specs[node] else { return .failure(.invalidElement) }
            if let error = spec.readError ?? spec.attributeErrors[name] { return .failure(error) }
            if name == "AXChildren" { return .success(.elements(spec.children)) }
            guard let value = spec.attributes[name] else { return .failure(.noValue) }
            return .success(value)
        }
    }

    func elements(_ name: String, of node: Int, limit: Int) -> Result<(nodes: [Int], total: Int), AXCallError> {
        record(name, node)
        return withLock {
            guard trustedUnlocked else { return .failure(.apiDisabled) }
            guard let spec = specs[node] else { return .failure(.invalidElement) }
            if let error = spec.readError { return .failure(error) }
            let all = name == "AXChildren" ? spec.children : Self.nodes(spec.attributes[name])
            return .success((Array(all.prefix(max(limit, 0))), all.count + spec.extraTotal))
        }
    }

    func isSettable(_ name: String, of node: Int) -> Result<Bool, AXCallError> {
        record("settable:" + name, node)
        return withLock {
            guard let spec = specs[node] else { return .failure(.invalidElement) }
            if let error = spec.readError { return .failure(error) }
            return .success(spec.settable.contains(name))
        }
    }

    func actionNames(of node: Int) -> Result<[String], AXCallError> {
        record("actions", node)
        return withLock {
            guard let spec = specs[node] else { return .failure(.invalidElement) }
            if let error = spec.readError ?? spec.actionsError { return .failure(error) }
            return .success(spec.actions)
        }
    }

    func focusedApplicationProcessID() -> Result<pid_t, AXCallError> {
        record("focusedApplication", 0)
        return withLock { _focusedApplicationError.map { .failure($0) } ?? .success(_focusedApplication) }
    }

    func isSecureEventInputEnabled() -> Bool { secureInput }

    /// Applies the mutation to the synthetic tree, like a cooperative app would.
    func apply(_ mutation: NativeMutation, to node: Int) -> Result<Void, AXCallError> {
        onCall?("apply")
        return withLock {
            _mutations.append((mutation, node))
            guard var spec = specs[node] else { return .failure(.invalidElement) }
            if let error = spec.applyError { return .failure(error) }
            switch mutation {
            case .setFocused:
                if let app = specs.first(where: { $0.key < 0 && $0.value.processID == spec.processID })?.key {
                    specs[app]?.attributes["AXFocusedUIElement"] = .element(node)
                }
            case .replaceSelectedText(let text):
                let value = Self.string(spec.attributes["AXValue"]) ?? ""
                var location = value.utf16.count, length = 0
                if case .range(let l, let n)? = spec.attributes["AXSelectedTextRange"] { location = l; length = n }
                let utf16 = Array(value.utf16)
                let updated = String(decoding: utf16[..<location] + Array(text.utf16) + utf16[(location + length)...], as: UTF16.self)
                spec.attributes["AXValue"] = .string(updated)
                spec.attributes["AXNumberOfCharacters"] = .number(Double(updated.utf16.count))
                spec.attributes["AXSelectedTextRange"] = .range(location: location + text.utf16.count, length: 0)
            case .setScrollBarValue(let value):
                spec.attributes["AXValue"] = .number(value)
            case .increment, .decrement:
                if case .number(let value)? = spec.attributes["AXValue"] {
                    spec.attributes["AXValue"] = .number(min(max(value + (mutation == .increment ? 0.1 : -0.1), 0), 1))
                }
            case .showMenu:
                spec.attributes["AXExpanded"] = .bool(true)
            case .press:
                break
            case .confirm:
                // Like a chat input: the submission clears the field.
                spec.attributes["AXValue"] = .string("")
                spec.attributes["AXNumberOfCharacters"] = .number(0)
                spec.attributes["AXSelectedTextRange"] = .range(location: 0, length: 0)
            }
            specs[node] = spec
            return .success(())
        }
    }

    private var trustedUnlocked: Bool { _trusted }

    static func string(_ value: AXAttributeValue<Int>?) -> String? {
        if case .string(let s)? = value { return s }
        return nil
    }

    static func nodes(_ value: AXAttributeValue<Int>?) -> [Int] {
        if case .elements(let n)? = value { return n }
        return []
    }
}

/// A thread-safe call counter for backend hooks.
final class AXCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var counts: [String: Int] = [:]

    /// Increments and returns the count for `name`.
    func next(_ name: String) -> Int { lock.withLock { counts[name, default: 0] += 1; return counts[name]! } }
}

/// A monotonic test clock.
final class AXTestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var value: UInt64 = 1_000

    var now: UInt64 { lock.withLock { value } }
    func advance(_ nanoseconds: UInt64) { lock.withLock { value += nanoseconds } }
}

/// Mutable process start identities for the identity closure.
final class AXTestProcessTable: @unchecked Sendable {
    private let lock = NSLock()
    private var identities: [pid_t: UInt64] = [:]

    func set(_ pid: pid_t, _ identity: UInt64?) { lock.withLock { identities[pid] = identity } }
    func identity(_ pid: pid_t) -> UInt64? { lock.withLock { identities[pid] } }
}

/// Mutable window-server metadata for the lookup closure.
final class AXTestWindowServer: @unchecked Sendable {
    private let lock = NSLock()
    private var windows: [CGWindowID: WindowDescriptor] = [:]

    func put(_ window: WindowDescriptor) { lock.withLock { windows[window.windowNumber] = window } }
    func remove(_ number: CGWindowID) { lock.withLock { _ = windows.removeValue(forKey: number) } }
    func lookup(_ number: CGWindowID) -> WindowDescriptor? { lock.withLock { windows[number] } }
}

/// A fixture window like the Swoop fixture app: a search field, two
/// identically labeled buttons, a Filters menu, a secure field and a list.
struct AXFixtureScene {
    static let pid: pid_t = 4242
    static let ownPID: pid_t = 1
    static let windowFrame = CGRect(x: -800, y: 100, width: 600, height: 400)

    let backend = FakeAXBackend()
    let clock = AXTestClock()
    let server = AXTestWindowServer()
    let processes = AXTestProcessTable()
    let gate = DispatchGate()
    let app: Int
    let window: Int
    let toolbar: Int
    let search: Int
    let saveA: Int
    let saveB: Int
    let filters: Int
    let password: Int
    let scrollArea: Int
    let scrollBar: Int
    let descriptor: WindowDescriptor

    init(title: String? = "Fixture") {
        let f = Self.windowFrame
        app = backend.application(Self.pid)
        window = backend.add("AXWindow", in: app, frame: f, title: title ?? "Fixture")
        toolbar = backend.add("AXGroup", in: window, frame: CGRect(x: f.minX, y: f.minY, width: f.width, height: 40))
        search = backend.add("AXTextField", subrole: "AXSearchField", in: toolbar, frame: CGRect(x: f.minX + 10, y: f.minY + 5, width: 200, height: 24),
                             placeholder: "Search", settable: ["AXFocused", "AXSelectedText", "AXValue"],
                             extra: ["AXValue": .string(""), "AXNumberOfCharacters": .number(0), "AXSelectedTextRange": .range(location: 0, length: 0)])
        saveA = backend.add("AXButton", in: toolbar, frame: CGRect(x: f.minX + 220, y: f.minY + 5, width: 60, height: 24), title: "Save", settable: ["AXFocused"], actions: ["AXPress"])
        saveB = backend.add("AXButton", in: toolbar, frame: CGRect(x: f.minX + 290, y: f.minY + 5, width: 60, height: 24), title: "Save", settable: ["AXFocused"], actions: ["AXPress"])
        filters = backend.add("AXPopUpButton", in: toolbar, frame: CGRect(x: f.minX + 360, y: f.minY + 5, width: 80, height: 24), description: "Filters",
                              settable: ["AXFocused"], actions: ["AXPress", "AXShowMenu"], extra: ["AXExpanded": .bool(false)])
        password = backend.add("AXTextField", subrole: "AXSecureTextField", in: window, frame: CGRect(x: f.minX + 10, y: f.minY + 50, width: 200, height: 24),
                               placeholder: "Password", settable: ["AXFocused", "AXSelectedText", "AXValue"],
                               extra: ["AXValue": .string("•••")])
        scrollArea = backend.add("AXScrollArea", in: window, frame: CGRect(x: f.minX + 10, y: f.minY + 90, width: 580, height: 300), enabled: nil)
        scrollBar = backend.add("AXScrollBar", in: scrollArea, frame: CGRect(x: f.minX + 575, y: f.minY + 90, width: 15, height: 300),
                                actions: ["AXIncrement", "AXDecrement"], extra: ["AXValue": .number(0)])
        backend.set("AXVerticalScrollBar", .element(scrollBar), on: scrollArea)
        backend.focusedApplication = Self.pid
        backend.set("AXFocusedWindow", .element(window), on: app)
        // Something in the window has focus, as in a real active app.
        backend.focus(saveB, application: app)
        processes.set(Self.pid, 1)
        descriptor = WindowDescriptor(windowNumber: 77, processID: Self.pid, applicationName: "Fixture", title: title, bounds: f)
        server.put(descriptor)
    }

    var geometry: AccessibilityGeometry { AccessibilityGeometry(revision: 1, frame: Self.windowFrame) }

    func service(limits: AccessibilityLimits = .default) -> AccessibilityService<FakeAXBackend> {
        let server = server, clock = clock, processes = processes
        return AccessibilityService(backend: backend, gate: gate, limits: limits, ownProcessID: Self.ownPID,
                                    windowLookup: { server.lookup($0) }, processIdentity: { processes.identity($0) },
                                    clock: { clock.now })
    }

    /// A service with a resolved scope.
    func scopedService(limits: AccessibilityLimits = .default) async throws -> AccessibilityService<FakeAXBackend> {
        let service = service(limits: limits)
        _ = try await service.beginScope(for: descriptor, geometryRevision: 1).get()
        return service
    }

    /// Arms the gate for acting with reliable observation.
    func armActing(generation: UInt64 = 1) {
        gate.setInputObservationReliable(true)
        gate.arm(generation: generation, phase: .acting)
    }
}

extension AccessibilitySnapshot {
    func element(labeled label: String) -> [AccessibilityElement] { elements.filter { $0.label == label } }
}

/// A scripted input source. Never touches the system.
final class FakeAXInputSource: InputEventSource, @unchecked Sendable {
    private let lock = NSLock()
    private var handlers: InputEventHandlers?
    private var _status: InputObservationStatus
    private var _startResult: Bool
    private var _startCount = 0
    private var _stopCount = 0
    /// Runs inside `start`, after the handlers are installed and before it returns.
    var onStart: (@Sendable (InputEventHandlers) -> Void)?

    var startCount: Int { lock.withLock { _startCount } }
    var stopCount: Int { lock.withLock { _stopCount } }

    init(status: InputObservationStatus = .available, startResult: Bool = true) {
        _status = status
        _startResult = startResult
    }

    func status() -> InputObservationStatus { lock.withLock { _status } }

    func start(_ handlers: InputEventHandlers) -> Bool {
        let started = lock.withLock {
            _startCount += 1
            guard _startResult else { return false }
            self.handlers = handlers
            return true
        }
        if started { onStart?(handlers) }
        return started
    }

    func stop() { lock.withLock { _stopCount += 1; handlers = nil } }

    /// Delivers through handlers captured earlier, as a late callback from a stopped tap would.
    func send(_ event: RawInputEvent, via handlers: InputEventHandlers) { handlers.event(event) }

    func send(_ event: RawInputEvent) { lock.withLock { handlers }?.event(event) }
    func loseReliability() { lock.withLock { handlers }?.reliabilityLost() }
}
