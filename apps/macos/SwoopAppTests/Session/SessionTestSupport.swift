import CoreGraphics
import Foundation
import os
@testable import SwoopKit

// Fakes for the session layer. Nothing here touches real Accessibility,
// screen capture, input observation, the microphone or the network.

/// Engine time under test control. `sleep(until:)` resumes only when the test
/// advances past the deadline (or the sleeper is cancelled).
final class SessionTestClock: CommandClock, @unchecked Sendable {
    private struct Sleeper {
        var deadline: UInt64
        var continuation: CheckedContinuation<Void, any Error>
    }

    private let lock = NSLock()
    private var current: UInt64 = 1_000
    private var sleepers: [Int: Sleeper] = [:]
    private var cancelled: Set<Int> = []
    private var lastID = 0

    func now() -> UInt64 { lock.withLock { current } }

    func sleep(until deadline: UInt64) async throws {
        let id = lock.withLock { () -> Int in
            lastID += 1
            return lastID
        }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                let immediate: (any Error)?? = lock.withLock {
                    if cancelled.remove(id) != nil { return .some(CancellationError()) }
                    if current >= deadline { return .some(nil) }
                    sleepers[id] = Sleeper(deadline: deadline, continuation: continuation)
                    return nil
                }
                switch immediate {
                case .some(.some(let error)): continuation.resume(throwing: error)
                case .some(.none): continuation.resume()
                case .none: break
                }
            }
        } onCancel: {
            let sleeper = lock.withLock { () -> Sleeper? in
                guard let sleeper = sleepers.removeValue(forKey: id) else {
                    cancelled.insert(id)
                    return nil
                }
                return sleeper
            }
            sleeper?.continuation.resume(throwing: CancellationError())
        }
    }

    /// Whether something sleeps until exactly `deadline`.
    func hasSleeper(until deadline: UInt64) -> Bool {
        lock.withLock { sleepers.values.contains { $0.deadline == deadline } }
    }

    func advance(by nanoseconds: UInt64) {
        let due = lock.withLock { () -> [Sleeper] in
            current += nanoseconds
            let ready = sleepers.filter { $0.value.deadline <= current }
            for key in ready.keys { sleepers.removeValue(forKey: key) }
            return Array(ready.values)
        }
        for sleeper in due { sleeper.continuation.resume() }
    }
}

/// A scripted input observer. Events reach the real ``TakeoverMonitor``.
final class FakeInputSource: InputEventSource, @unchecked Sendable {
    private let lock = NSLock()
    private var handlers: InputEventHandlers?
    private var _available: Bool

    init(available: Bool = true) { _available = available }

    var available: Bool {
        get { lock.withLock { _available } }
        set { lock.withLock { _available = newValue } }
    }

    func status() -> InputObservationStatus { available ? .available : .permissionRequired }

    func start(_ handlers: InputEventHandlers) -> Bool {
        guard available else { return false }
        lock.withLock { self.handlers = handlers }
        return true
    }

    func stop() { lock.withLock { handlers = nil } }

    /// A physical event delivered to `process`.
    func physical(_ kind: ObservedInputKind = .pointerButton, to process: pid_t) {
        let handlers = lock.withLock { self.handlers }
        handlers?.event(RawInputEvent(kind: kind, targetProcessID: process, sourceProcessID: 0, isFromHIDSystem: true,
                                      uptimeNanoseconds: DispatchTime.now().uptimeNanoseconds))
    }

    /// A physical key event, classified exactly as the event tap classifies
    /// `type` with `keyCode` and `flags` (see ``EventTapInputSource/keyFacts``).
    func key(_ type: CGEventType, keyCode: Int64, flags: CGEventFlags = [], filter: EventTapInputSource.KeyFilter? = nil,
             to process: pid_t) {
        let facts = EventTapInputSource.keyFacts(type, keyCode: keyCode, flags: flags, filter: filter)
        let handlers = lock.withLock { self.handlers }
        handlers?.event(RawInputEvent(kind: .key, isRelease: facts.isRelease, targetProcessID: process, sourceProcessID: 0,
                                      isFromHIDSystem: true, uptimeNanoseconds: DispatchTime.now().uptimeNanoseconds,
                                      matchesKeyFilter: facts.matchesKeyFilter, isModifierPress: facts.isModifierPress))
    }
}

/// One synthetic window: a search field, a scroll area and two Save buttons.
/// Native effects change its state and are recorded. `perform` checks the
/// real ``DispatchGate`` and requires the target application to be
/// frontmost, like the production service.
final class FakeWindowAccessibility: CommandAccessibility, @unchecked Sendable {
    static let search: UInt64 = 11
    static let results: UInt64 = 12
    static let saveA: UInt64 = 13
    static let saveB: UInt64 = 14

    let gate: DispatchGate
    let targetProcessID: pid_t
    private let lock = NSLock()
    private var _trusted = true
    private var _scopeFailure: AccessibilityFailure?
    private var _focus: AccessibilityFocus = .outsideScope(900)
    private var _value = ""
    private var _selection: UInt32 = 0
    private var _scroll = 0.0
    private var _frontmost: pid_t?
    private var _sequence: UInt64 = 0
    private var _revision: UInt64 = 0
    private var _performed: [NativePrimitive] = []
    private var _refusals: [DispatchRefusal] = []
    private var _snapshots = 0
    private var _beforePerform: (@Sendable () -> Void)?
    private var _afterPerform: (@Sendable () async -> Void)?
    private var _geometryFailures: [AccessibilityFailure] = []
    private var _liveBounds: CGRect?
    private var _scopedBounds: [CGRect] = []
    private var _confirmable = false
    private var _fieldLabel = "Search"
    func renameField(_ label: String) { lock.withLock { _fieldLabel = label } }

    init(gate: DispatchGate, targetProcessID: pid_t) {
        self.gate = gate
        self.targetProcessID = targetProcessID
    }

    // MARK: Test controls

    var trusted: Bool {
        get { lock.withLock { _trusted } }
        set { lock.withLock { _trusted = newValue } }
    }
    /// The search field lists `AXConfirm`, holding `contents`; a submission
    /// clears it, like a chat input.
    func makeConfirmable(contents: String) {
        lock.withLock {
            _confirmable = true
            _value = contents
            _selection = UInt32(contents.utf8.count)
        }
    }
    var scopeFailure: AccessibilityFailure? {
        get { lock.withLock { _scopeFailure } }
        set { lock.withLock { _scopeFailure = newValue } }
    }
    var focus: AccessibilityFocus {
        get { lock.withLock { _focus } }
        set { lock.withLock { _focus = newValue } }
    }
    var value: String { lock.withLock { _value } }
    /// The application the system considers active.
    var frontmost: pid_t? {
        get { lock.withLock { _frontmost } }
        set { lock.withLock { _frontmost = newValue } }
    }
    var performed: [NativePrimitive] { lock.withLock { _performed } }
    var refusals: [DispatchRefusal] { lock.withLock { _refusals } }
    var snapshots: Int { lock.withLock { _snapshots } }
    var beforePerform: (@Sendable () -> Void)? {
        get { lock.withLock { _beforePerform } }
        set { lock.withLock { _beforePerform = newValue } }
    }
    /// Runs after the native effect, before the report returns (holds a dispatch outstanding).
    var afterPerform: (@Sendable () async -> Void)? {
        get { lock.withLock { _afterPerform } }
        set { lock.withLock { _afterPerform = newValue } }
    }
    /// Failures the next `updateGeometry` calls return, in order (the scope
    /// then keeps its previous revision, like the service).
    var geometryFailures: [AccessibilityFailure] {
        get { lock.withLock { _geometryFailures } }
        set { lock.withLock { _geometryFailures = newValue } }
    }
    /// Where the window really is: `beginScope` refuses a selection at other bounds.
    var liveBounds: CGRect? {
        get { lock.withLock { _liveBounds } }
        set { lock.withLock { _liveBounds = newValue } }
    }
    /// The bounds of every scope that was begun.
    var scopedBounds: [CGRect] { lock.withLock { _scopedBounds } }

    // MARK: CommandAccessibility

    func capabilityReport(geometry: AccessibilityGeometry, takeover: InputObservationStatus) async -> AccessibilityCapabilityReport {
        lock.withLock {
            AccessibilityCapabilityReport(trusted: _trusted, scopeResolved: _trusted && _scopeFailure == nil && geometry.revision == _revision,
                                          focusTracking: true, takeover: takeover)
        }
    }

    func beginScope(for descriptor: WindowDescriptor, geometryRevision: UInt64) async -> Result<AccessibilityScope, AccessibilityFailure> {
        lock.withLock {
            if !_trusted { return .failure(.notTrusted) }
            if let failure = _scopeFailure { return .failure(failure) }
            if let live = _liveBounds, live != descriptor.bounds { return .failure(.geometryChanged) }
            _scopedBounds.append(descriptor.bounds)
            _revision = geometryRevision
            return .success(AccessibilityScope(id: 1, windowNumber: descriptor.windowNumber, processID: descriptor.processID,
                                               geometry: AccessibilityGeometry(revision: geometryRevision, frame: descriptor.bounds)))
        }
    }

    func updateGeometry(_ geometry: AccessibilityGeometry) async -> Result<AccessibilityScope, AccessibilityFailure> {
        lock.withLock {
            if !_geometryFailures.isEmpty { return .failure(_geometryFailures.removeFirst()) }
            _revision = geometry.revision
            return .success(AccessibilityScope(id: 1, windowNumber: 7, processID: targetProcessID, geometry: geometry))
        }
    }

    func endScope() async {}

    func snapshot(generation: UInt64, geometry: AccessibilityGeometry) async -> Result<AccessibilitySnapshot, AccessibilityFailure> {
        lock.withLock {
            guard _trusted else { return .failure(.notTrusted) }
            guard geometry.revision == _revision else { return .failure(.geometryChanged) }
            _snapshots += 1
            _sequence += 1
            return .success(AccessibilitySnapshot(scopeID: 1, generation: generation, observationSequence: _sequence,
                                                  geometryRevision: geometry.revision, focus: _focus, incompleteness: [],
                                                  elements: currentElements))
        }
    }

    func facts(for elementID: UInt64, content: AccessibilityFactsContent, geometry: AccessibilityGeometry,
               purpose: AccessibilityFactsPurpose) async -> Result<AccessibilityFacts, AccessibilityFailure> {
        lock.withLock {
            guard geometry.revision == _revision else { return .failure(.geometryChanged) }
            guard let element = currentElements.first(where: { $0.id == elementID }) else { return .failure(.unknownElement) }
            _sequence += 1
            let editable = element.role.isEditable
            return .success(AccessibilityFacts(
                elementID: elementID, observationSequence: _sequence, geometryRevision: geometry.revision, focus: _focus,
                role: element.role, actions: element.actions, isEnabled: true, isVisible: true, isSecure: false,
                isBlocked: false, isApplicationFocused: _frontmost == targetProcessID, bounds: element.bounds,
                value: content.contains(.value) && editable ? _value : nil,
                selection: content.contains(.selection) && editable ? AccessibilityTextSelection(start: _selection, length: 0) : nil,
                scroll: content.contains(.scroll) && element.role == .scrollArea
                    ? AccessibilityScrollFacts(position: _scroll, atStart: _scroll <= 0, atEnd: _scroll >= 1) : nil,
                menuOpen: content.contains(.menuState) ? false : nil,
                label: element.label))
        }
    }

    func perform(_ request: NativeDispatchRequest) async -> NativeDispatchReport {
        beforePerform?()
        let result = lock.withLock {
            func report(_ outcome: NativeDispatchOutcome) -> NativeDispatchReport {
                NativeDispatchReport(actionID: request.actionID, generation: request.generation, outcome: outcome,
                                     preconditions: nil, elapsedNanoseconds: 0)
            }
            if let refusal = gate.refusal(forGeneration: request.generation) {
                _refusals.append(refusal)
                return report(.notPerformed(refusal))
            }
            guard _frontmost == targetProcessID else {
                _refusals.append(.applicationNotFocused)
                return report(.notPerformed(.applicationNotFocused))
            }
            switch request.primitive {
            case .focus:
                _focus = .element(request.elementID)
            case .insertText(let text):
                var bytes = Array(_value.utf8)
                bytes.insert(contentsOf: Array(text.utf8), at: Int(_selection))
                _value = String(decoding: bytes, as: UTF8.self)
                _selection += UInt32(text.utf8.count)
            case .scroll(let direction):
                _scroll = min(1, max(0, _scroll + (direction == .down ? 0.1 : -0.1)))
            case .openMenu, .press:
                break
            case .confirmField:
                _value = ""
                _selection = 0
            }
            _performed.append(request.primitive)
            return report(.submitted(error: nil))
        }
        await afterPerform?()
        return result
    }

    /// Call with the lock held.
    private var currentElements: [AccessibilityElement] {
        guard _confirmable else { return Self.elements }
        return Self.elements.map { element in
            var element = element
            if element.id == Self.search {
                element.actions.insert(.confirm)
                element.label = _fieldLabel
            }
            return element
        }
    }

    static let elements: [AccessibilityElement] = [
        AccessibilityElement(id: search, parentID: 0, role: .searchField, actions: [.focus, .insertText], isEnabled: true,
                             isVisible: true, isSecure: false, bounds: CGRect(x: 10, y: 5, width: 200, height: 24), label: "Search"),
        AccessibilityElement(id: results, parentID: 0, role: .scrollArea, actions: [.scroll], isEnabled: true,
                             isVisible: true, isSecure: false, bounds: CGRect(x: 10, y: 40, width: 400, height: 300), label: "Results"),
        AccessibilityElement(id: saveA, parentID: 0, role: .button, actions: [], isEnabled: true,
                             isVisible: true, isSecure: false, bounds: CGRect(x: 420, y: 5, width: 60, height: 24), label: "Save"),
        AccessibilityElement(id: saveB, parentID: 0, role: .button, actions: [], isEnabled: true,
                             isVisible: true, isSecure: false, bounds: CGRect(x: 490, y: 5, width: 60, height: 24), label: "Save"),
    ]
}

/// A session controller over the fake window, with every native hook recorded.
@MainActor
final class SessionHarness {
    nonisolated static let ownPID: pid_t = 4_242
    nonisolated static let targetPID: pid_t = 777
    nonisolated static let window = WindowDescriptor(windowNumber: 7, processID: targetPID, applicationName: "Fixture",
                                         title: "Synthetic", bounds: CGRect(x: 100, y: 100, width: 800, height: 600))

    let gate = DispatchGate()
    let accessibility: FakeWindowAccessibility
    let input: FakeInputSource
    let takeover: TakeoverMonitor?
    let clock = SessionTestClock()
    let controller: SessionController
    var window: WindowDescriptor? = SessionHarness.window
    var focusReturns = true
    var focusRequests: [pid_t] = []
    var inputs = SessionCapabilityInputs(screenRecordingGranted: false, imageSourceAvailable: false,
                                         voice: .available, shortcut: .unassigned)
    var trusted = true
    var inputMonitoring = true
    var ended: [(ScopeEndReason, String)] = []
    /// Whether each end said the last action may have taken effect.
    var endedUncertain: [Bool] = []
    var cancelledAudio = 0
    /// When set, every focus hand-back waits until the test resolves it.
    var deferredFocus: DeferredFocus?
    /// What the selected window reports after each activation, in order
    /// (the last one repeats); empty is always ready.
    var handBacks: [Result<AccessibilityHandBack, AccessibilityFailure>] = []
    var handBackChecks = 0

    var command: CommandSession { controller.command! }

    init(takeover: Bool = true, connections: ConnectionsController? = nil, exemption: TalkShortcutExemption? = nil,
         assistant: (any CommandRemoteAssistant)? = nil, sequencer: CommandSequencer? = nil,
         handBackTimeout: Duration = .milliseconds(60)) {
        accessibility = FakeWindowAccessibility(gate: gate, targetProcessID: Self.targetPID)
        input = FakeInputSource(available: takeover)
        self.takeover = TakeoverMonitor(source: input, gate: gate, ownProcessID: Self.ownPID,
                                        exemption: exemption.map { exemption in { @Sendable input in exemption.isExempt(input) } })
        let box = HarnessBox()
        let accessibility = accessibility
        controller = SessionController(target: Self.window, connections: connections, dependencies: .init(
            accessibility: ScopeRecordingAccessibility(accessibility), gate: gate, takeover: self.takeover,
            assistant: assistant ?? connections?.accounts.coordinator, imageSource: nil, clock: clock,
            lookupWindow: { _ in box.harness?.window },
            returnFocus: { pid in
                guard let self = box.harness else { return false }
                self.focusRequests.append(pid)
                let returned = if let deferred = self.deferredFocus { await deferred.wait() } else { self.focusReturns }
                if returned { accessibility.frontmost = pid }
                return returned
            },
            isTrusted: { box.harness?.trusted ?? false },
            inputMonitoringGranted: { box.harness?.inputMonitoring ?? false },
            capabilityInputs: { box.harness?.inputs ?? SessionCapabilityInputs() },
            pollInterval: nil,
            handBackStatus: { _ in box.harness?.nextHandBack() ?? .success(.ready) },
            handBackTimeout: handBackTimeout, sequencer: sequencer))
        box.harness = self
        controller.onEnded = { [weak self] reason, message, uncertain in
            self?.ended.append((reason, message))
            self?.endedUncertain.append(uncertain)
        }
        controller.onCancelAudio = { [weak self] in self?.cancelledAudio += 1 }
    }

    @discardableResult
    func start() async -> Bool {
        let started = await controller.start()
        await settle()
        return started
    }

    func settle() async {
        for _ in 0..<3 {
            await controller.settleRemote()
            await command.settle()
        }
    }

    func submit(_ text: String) async {
        await controller.submit(text)
        await settle()
    }

    func act() async {
        controller.setMode(.act)
        await settle()
    }

    func nextHandBack() -> Result<AccessibilityHandBack, AccessibilityFailure> {
        handBackChecks += 1
        guard let next = handBacks.first else { return .success(.ready) }
        if handBacks.count > 1 { handBacks.removeFirst() }
        return next
    }
}

/// Focus hand-backs that wait until the test resolves them, oldest first.
@MainActor
final class DeferredFocus {
    private var waiting: [CheckedContinuation<Bool, Never>] = []

    var pending: Int { waiting.count }

    func wait() async -> Bool {
        await withCheckedContinuation { waiting.append($0) }
    }

    /// Resolves the oldest waiting hand-back: `returned` says whether the
    /// target application came to the front.
    func resolveNext(_ returned: Bool) {
        guard !waiting.isEmpty else { return }
        waiting.removeFirst().resume(returning: returned)
    }

    /// Resolves the most recent waiting hand-back.
    func resolveNewest(_ returned: Bool) {
        guard !waiting.isEmpty else { return }
        waiting.removeLast().resume(returning: returned)
    }

    /// Waits until `count` hand-backs are waiting.
    func waitForPending(_ count: Int) async -> Bool {
        await eventuallyTrue { self.pending >= count }
    }
}

/// One held point in a test: `wait()` suspends until `release()`.
final class SessionLatch: @unchecked Sendable {
    private let lock = NSLock()
    private var released = false
    private var reached = false
    private var waiting: [CheckedContinuation<Void, Never>] = []

    var isReached: Bool { lock.withLock { reached } }

    func wait() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let resume = lock.withLock { () -> Bool in
                reached = true
                if !released { waiting.append(continuation) }
                return released
            }
            if resume { continuation.resume() }
        }
    }

    func release() {
        let waiting = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
            released = true
            defer { self.waiting = [] }
            return self.waiting
        }
        for continuation in waiting { continuation.resume() }
    }
}

/// Forwards to a real assistant. Consent operations can be held so a provider
/// generation change stays in flight while the test acts.
final class GatedAssistant: CommandRemoteAssistant, @unchecked Sendable {
    private let base: any CommandRemoteAssistant
    private let lock = NSLock()
    private var holding = false
    private var holdingGrants = false
    private var holdingSelections = false
    private var held: [CheckedContinuation<Void, Never>] = []

    init(_ base: any CommandRemoteAssistant) { self.base = base }

    var isWaiting: Bool { lock.withLock { !held.isEmpty } }
    func holdGrants() { lock.withLock { holdingGrants = true } }
    func holdRevocations() { lock.withLock { holding = true } }
    /// Holds every later model selection on the remote queue until ``release()``.
    func holdSelections() { lock.withLock { holdingSelections = true } }

    func release() {
        let waiting = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
            holding = false
            holdingGrants = false
            holdingSelections = false
            defer { held = [] }
            return held
        }
        for continuation in waiting { continuation.resume() }
    }

    var generation: ProviderGeneration { get async { await base.generation } }
    func select(_ connection: ProviderConnection?, _ selection: ModelSelection?) async -> ProviderGeneration {
        await waitIfHeld(selecting: true)
        return await base.select(connection, selection)
    }
    func grantConsent(targetToken: String, allowsImages: Bool, expectedSelection: ModelSelection,
                      expectedGeneration: ProviderGeneration) async throws(ProviderFailure) {
        await waitIfHeld(granting: true)
        try await base.grantConsent(targetToken: targetToken, allowsImages: allowsImages, expectedSelection: expectedSelection,
                                    expectedGeneration: expectedGeneration)
    }
    private func waitIfHeld(granting: Bool = false, selecting: Bool = false) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let wait = lock.withLock { () -> Bool in
                let shouldWait = selecting ? holdingSelections : granting ? holdingGrants : holding
                if shouldWait { held.append(continuation) }
                return shouldWait
            }
            if !wait { continuation.resume() }
        }
    }
    func revokeConsent() async {
        await waitIfHeld(granting: false)
        await base.revokeConsent()
    }
    func cancelActiveWork() async -> ProviderGeneration { await base.cancelActiveWork() }
    func endScope() async -> ProviderGeneration { await base.endScope() }
    func prepare(_ draft: ProviderRequestDraft, targetToken: String) async throws(ProviderFailure) -> PreparedProviderRequest {
        try await base.prepare(draft, targetToken: targetToken)
    }
    func discardPrepared(_ prepared: PreparedProviderRequest) async { await base.discardPrepared(prepared) }
    func submit(_ prepared: PreparedProviderRequest, approval: PreviewApproval?,
                admission: ProviderSendAdmission?) async -> ProviderSubmissionResult {
        await base.submit(prepared, approval: approval, admission: admission)
    }
}

@MainActor
private final class HarnessBox {
    weak var harness: SessionHarness?
}

// MARK: Remote help without network, Keychain, browser or socket

final class SessionMemorySecrets: SecretStore, @unchecked Sendable {
    private let lock = NSLock()
    private var items: [String: Data] = [:]
    func read(_ key: SecretKey) throws(SecretStoreError) -> Data? { lock.withLock { items[key.account] } }
    func write(_ data: Data, for key: SecretKey) throws(SecretStoreError) { lock.withLock { items[key.account] = data } }
    func delete(_ key: SecretKey) throws(SecretStoreError) { _ = lock.withLock { items.removeValue(forKey: key.account) } }
}

final class SessionMemoryPreferences: ProviderPreferencesStore, @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Data?
    func load() -> ProviderPreferences {
        lock.withLock { stored }.flatMap { try? JSONDecoder().decode(ProviderPreferences.self, from: $0) } ?? ProviderPreferences()
    }
    func save(_ preferences: ProviderPreferences) { lock.withLock { stored = try? JSONEncoder().encode(preferences) } }
}

/// Counts attempts and fails each as offline. Nothing leaves the process.
final class SessionOfflineTransport: ProviderHTTPTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    var requests: Int { lock.withLock { count } }
    func send(_ request: URLRequest) async throws(ProviderFailure) -> ProviderHTTPResponse {
        lock.withLock { count += 1 }
        throw .network(offline: true)
    }
}

struct SessionInertListener: CallbackListening {
    var port: UInt16 { 1455 }
    func callback() async throws(ProviderFailure) -> [String: String] { throw .cancelled }
    func close() {}
}

/// One strict proposal as the schema requires (unused fields null).
func sessionProposal(_ kind: String, element: String? = nil, textReference: String? = nil, message: String = "") -> String {
    let object: [String: Any] = [
        "kind": kind, "element_id": element.map { $0 as Any } ?? NSNull(), "direction": NSNull(),
        "region": NSNull(), "text_ref": textReference.map { $0 as Any } ?? NSNull(), "message": message,
    ]
    return String(data: try! JSONSerialization.data(withJSONObject: object, options: .sortedKeys), encoding: .utf8)!
}

/// The app's connection layer over the scripted provider: production
/// ProviderAccounts, ProviderCoordinator and ConnectionsController.
@MainActor
final class SessionRemoteFixture {
    static let model = ModelID("scripted-proposals")!
    static let untestedModel = ModelID("scripted-other")!

    let transport = SessionOfflineTransport()
    let scripted: ScriptedProvider
    let accounts: ProviderAccounts
    let connections: ConnectionsController
    /// Set when built over an earlier run's state: `ready()` then reads its
    /// selected plan account instead of adding a scripted connection.
    let stored: StoredState?
    private var baseline = 0

    /// Whether `ready()` also runs (and passes) the numbered highlight test.
    let numbered: Bool

    init(steps: [ScriptedProvider.Step] = [], remoteProvidersEnabled: Bool = true, stored: StoredState? = nil,
         numbered: Bool = false) {
        self.stored = stored
        self.numbered = numbered
        // The first answers serve the capability test in `ready()`.
        let ordered = #"{"direction":null,"element_id":["e1","e2"],"kind":"highlight","message":"","region":null,"text_ref":null}"#
        scripted = ScriptedProvider(steps: [.respond(sessionProposal("focus", element: "e1"))]
                                    + (numbered ? [.respond(ordered)] : []) + [.respond(#"{"color":"green"}"#)] + steps)
        let preferences: any ProviderPreferencesStore = stored?.preferences ?? SessionMemoryPreferences()
        let secrets: any SecretStore = stored?.secrets ?? SessionMemorySecrets()
        accounts = ProviderAccounts(preferences: preferences, secrets: secrets, transport: transport,
                                    browser: { _ in false }, callbackListener: { SessionInertListener() }, scripted: scripted)
        connections = ConnectionsController(accounts: accounts, configuration: .init(
            remoteProvidersEnabled: remoteProvidersEnabled, offersScriptedProvider: true))
    }

    /// A scripted connection with a verified model, selected.
    @discardableResult
    func ready() async -> ConnectionID {
        await connections.start()
        if stored != nil {
            // As when entering a session: only the selected plan account is read.
            await connections.refreshSelectedPlan()
            return connections.selection!.connectionID
        }
        await connections.addScriptedConnection()
        let id = connections.connections[0].id
        await connections.select(id, model: Self.model)
        await connections.verify(id, model: Self.model, includeImage: true, includeNumbered: numbered)
        baseline = await scripted.receivedBodies.count
        return id
    }

    /// Bodies the provider received after `ready()`.
    var bodies: [Data] { get async { Array(await scripted.receivedBodies.dropFirst(baseline)) } }
}
