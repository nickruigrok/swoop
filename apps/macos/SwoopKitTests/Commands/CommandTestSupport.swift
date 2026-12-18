import CoreGraphics
import Foundation
import Testing
@testable import SwoopKit

/// Engine time under test control. `sleep(until:)` resumes only when the test
/// advances to the deadline, so every expiry is checked at its exact instant.
final class ManualCommandClock: CommandClock, @unchecked Sendable {
    private struct Sleeper {
        var deadline: UInt64
        var continuation: CheckedContinuation<Void, any Error>
    }

    private let lock = NSLock()
    private var current: UInt64
    private var sleepers: [Int: Sleeper] = [:]
    private var cancelled: Set<Int> = []
    private var lastID = 0

    init(start: UInt64 = 1_000) { current = start }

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

    /// Moves time forward to `time` and wakes every sleeper whose deadline is reached.
    func advance(to time: UInt64) {
        let due = lock.withLock { () -> [Sleeper] in
            precondition(time >= current, "time never moves backwards")
            current = time
            let ready = sleepers.filter { $0.value.deadline <= time }
            for key in ready.keys { sleepers.removeValue(forKey: key) }
            return Array(ready.values)
        }
        for sleeper in due { sleeper.continuation.resume() }
    }

    func advance(by nanoseconds: UInt64) { advance(to: now() + nanoseconds) }
}

/// Forwards to a real ``AccessibilityService`` (over the synthetic tree) and
/// lets a test run code, or suspend, right before a snapshot or a dispatch.
final class HookedAccessibility: CommandAccessibility, @unchecked Sendable {
    let base: AccessibilityService<FakeAXBackend>
    private let lock = NSLock()
    private var _beforeScope: (@Sendable () async -> Void)?
    private var _beforeSnapshot: (@Sendable () async -> Void)?
    private var _beforePerform: (@Sendable () async -> Void)?
    private var _afterPerform: (@Sendable () async -> Void)?
    private var _performs = 0

    init(_ base: AccessibilityService<FakeAXBackend>) { self.base = base }

    var beforeScope: (@Sendable () async -> Void)? {
        get { lock.withLock { _beforeScope } }
        set { lock.withLock { _beforeScope = newValue } }
    }

    var beforeSnapshot: (@Sendable () async -> Void)? {
        get { lock.withLock { _beforeSnapshot } }
        set { lock.withLock { _beforeSnapshot = newValue } }
    }

    var beforePerform: (@Sendable () async -> Void)? {
        get { lock.withLock { _beforePerform } }
        set { lock.withLock { _beforePerform = newValue } }
    }

    /// Runs after the service performed (or refused) the primitive, before the
    /// report reaches the session: holds a dispatch whose effect has happened.
    var afterPerform: (@Sendable () async -> Void)? {
        get { lock.withLock { _afterPerform } }
        set { lock.withLock { _afterPerform = newValue } }
    }

    /// Dispatch attempts that reached the service (performed or refused).
    var performs: Int { lock.withLock { _performs } }

    func capabilityReport(geometry: AccessibilityGeometry, takeover: InputObservationStatus) async -> AccessibilityCapabilityReport {
        await base.capabilityReport(geometry: geometry, takeover: takeover)
    }
    func beginScope(for descriptor: WindowDescriptor, geometryRevision: UInt64) async -> Result<AccessibilityScope, AccessibilityFailure> {
        await beforeScope?()
        return await base.beginScope(for: descriptor, geometryRevision: geometryRevision)
    }
    func updateGeometry(_ geometry: AccessibilityGeometry) async -> Result<AccessibilityScope, AccessibilityFailure> {
        await base.updateGeometry(geometry)
    }
    func endScope() async { await base.endScope() }

    func snapshot(generation: UInt64, geometry: AccessibilityGeometry) async -> Result<AccessibilitySnapshot, AccessibilityFailure> {
        if let hook = beforeSnapshot { await hook() }
        return await base.snapshot(generation: generation, geometry: geometry)
    }

    func facts(for elementID: UInt64, content: AccessibilityFactsContent, geometry: AccessibilityGeometry,
               purpose: AccessibilityFactsPurpose) async -> Result<AccessibilityFacts, AccessibilityFailure> {
        await base.facts(for: elementID, content: content, geometry: geometry, purpose: purpose)
    }

    func perform(_ request: NativeDispatchRequest) async -> NativeDispatchReport {
        lock.withLock { _performs += 1 }
        if let hook = beforePerform { await hook() }
        let report = await base.perform(request)
        if let hook = afterPerform { await hook() }
        return report
    }
}

/// A one-shot latch a hook can wait on until the test opens it.
final class Latch: @unchecked Sendable {
    private let lock = NSLock()
    private var open = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var _reached = false

    /// Whether some task is (or was) waiting.
    var reached: Bool { lock.withLock { _reached } }

    func wait(sourceLocation: SourceLocation = #_sourceLocation) async {
        // A missing release should fail the originating test, not strand the runner.
        let watchdog = Task {
            try await Task.sleep(for: .seconds(10))
            if resumeWaiters() { Issue.record("Timed out waiting for a test latch", sourceLocation: sourceLocation) }
        }
        defer { watchdog.cancel() }
        await withCheckedContinuation { continuation in
            let resumeNow = lock.withLock { () -> Bool in
                _reached = true
                if open { return true }
                waiters.append(continuation)
                return false
            }
            if resumeNow { continuation.resume() }
        }
    }

    func release() { _ = resumeWaiters() }

    private func resumeWaiters() -> Bool {
        let waiting = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
            open = true
            defer { waiters.removeAll() }
            return waiters
        }
        for waiter in waiting { waiter.resume() }
        return !waiting.isEmpty
    }
}

/// The fixture window, a command session over it and the fakes around it.
/// Nothing touches real Accessibility, capture, input or the network.
@MainActor
final class CommandHarness {
    static let second: UInt64 = 1_000_000_000
    static let millisecond: UInt64 = 1_000_000

    let scene: AXFixtureScene
    let clock: ManualCommandClock
    let input: FakeAXInputSource
    let accessibility: HookedAccessibility
    let monitor: TakeoverMonitor?
    let session: CommandSession
    var decisions: [CommandDecision] = []

    /// - Parameters:
    ///   - takeover: Provide reliable input observation (required for Act).
    ///   - assistant: Remote help, or nil for local only.
    ///   - imageSource: Window images for payloads, or nil for text only.
    init(takeover: Bool = true, assistant: (any CommandRemoteAssistant)? = nil,
         imageSource: (any CommandImageSource)? = nil) throws {
        let scene = AXFixtureScene()
        let clock = ManualCommandClock()
        let input = FakeAXInputSource()
        let accessibility = HookedAccessibility(scene.service())
        let monitor = takeover ? TakeoverMonitor(source: input, gate: scene.gate, ownProcessID: AXFixtureScene.ownPID) : nil
        self.scene = scene
        self.clock = clock
        self.input = input
        self.accessibility = accessibility
        self.monitor = monitor
        session = try CommandSession(accessibility: accessibility, gate: scene.gate, takeover: monitor,
                                     assistant: assistant, imageSource: imageSource, clock: clock)
        session.onDecision = { [weak self] in self?.decisions.append($0) }
    }

    static var capabilities: CapabilitySnapshot {
        var capabilities = CapabilitySnapshot()
        capabilities[.targetSelection] = .available
        capabilities[.overlayPositioning] = .available
        capabilities[.localTranscription] = .available
        capabilities[.credentialStorage] = .available
        return capabilities
    }

    /// Starts a session on the fixture window.
    @discardableResult
    func start(capabilities: CapabilitySnapshot = CommandHarness.capabilities) async -> Bool {
        let started = await session.start(target: scene.descriptor, geometry: scene.geometry, capabilities: capabilities)
        await session.settle()
        return started
    }

    func startActing() async {
        await start()
        session.setMode(.act)
        await session.settle()
    }

    func submit(_ text: String) async {
        session.submit(text)
        await session.settle()
    }

    func advance(by nanoseconds: UInt64) async {
        clock.advance(by: nanoseconds)
        await session.settle()
    }

    func advance(to time: UInt64) async {
        clock.advance(to: time)
        await session.settle()
    }

    /// A physical event delivered to the target application.
    func physicalInput(_ kind: ObservedInputKind = .pointerButton, process: pid_t = AXFixtureScene.pid) {
        input.send(RawInputEvent(kind: kind, targetProcessID: process, sourceProcessID: 0, isFromHIDSystem: true, uptimeNanoseconds: 1))
    }

    /// Mutations applied to the synthetic tree (native effects).
    var mutations: [NativeMutation] { scene.backend.mutations.map(\.0) }

    /// Nodes the mutations were applied to.
    var mutatedNodes: [Int] { scene.backend.mutations.map(\.1) }

    struct NoConsentOffer: Error {}

    /// Grants consent the way the panel does: with the offer published now.
    /// Text goes out directly unless `reviewText` (the panel's default is to
    /// review; tests of the direct path opt out explicitly, as a user would).
    func grantConsent(images: Bool = false, reviewText: Bool = false) async throws {
        guard let offer = session.remote.consentOffer else { throw NoConsentOffer() }
        try await session.grantConsent(offer, allowingImages: images, reviewingText: reviewText)
    }
}

/// Polls `condition` (for paths driven by real time or the lossy takeover stream).
@MainActor
func eventually(timeout: Duration = .seconds(3), _ condition: @MainActor () -> Bool) async -> Bool {
    let end = ContinuousClock.now + timeout
    while ContinuousClock.now < end {
        if condition() { return true }
        try? await Task.sleep(for: .milliseconds(2))
    }
    return condition()
}

/// A scripted-provider connection and verified model selection.
enum ScriptedRemote {
    static let connection = ProviderConnection(kind: .scripted, label: "Scripted")
    static func selection(images: Bool = false) -> ModelSelection {
        ModelSelection(connectionID: connection.id, modelID: ModelID("scripted-proposals")!,
                       capabilities: ModelCapabilities(structuredProposals: .verified(on: Date(timeIntervalSince1970: 0)),
                                                       imageInput: images ? .verified(on: Date(timeIntervalSince1970: 0)) : .unsupported))
    }

    static func coordinator(_ provider: ScriptedProvider) -> ProviderCoordinator {
        ProviderCoordinator(adapter: { _ in provider })
    }

    /// One strict proposal as the schema requires (unused fields null).
    static func proposal(_ kind: String, element: String? = nil, direction: String? = nil, text: String? = nil,
                         message: String = "") -> String {
        func value(_ string: String?) -> String { string.map { "\"\($0)\"" } ?? "null" }
        return #"{"kind":"\#(kind)","element_id":\#(value(element)),"direction":\#(value(direction)),"region":null,"text_ref":\#(value(text)),"message":"\#(message)"}"#
    }
}

/// Remote help over a real ``ProviderCoordinator`` (selection, consent,
/// payload preparation and digests are production code) whose answer is
/// computed from the exact draft that would be sent, then validated by the
/// production ``ProposalValidator``. Never touches the network.
final class DraftAnsweringAssistant: CommandRemoteAssistant, @unchecked Sendable {
    let coordinator = ProviderCoordinator(adapter: { _ in nil })
    private let lock = NSLock()
    private let answer: @Sendable (ProviderRequestDraft) -> String
    private var _drafts: [ProviderRequestDraft] = []
    private var _approvals: [PreviewApproval?] = []

    private let afterImageWithdrawal: Latch?

    init(afterImageWithdrawal: Latch? = nil, answer: @escaping @Sendable (ProviderRequestDraft) -> String) {
        self.afterImageWithdrawal = afterImageWithdrawal
        self.answer = answer
    }

    /// Drafts actually submitted, in order.
    var drafts: [ProviderRequestDraft] { lock.withLock { _drafts } }
    var approvals: [PreviewApproval?] { lock.withLock { _approvals } }

    var generation: ProviderGeneration { get async { await coordinator.generation } }
    func select(_ connection: ProviderConnection?, _ selection: ModelSelection?) async -> ProviderGeneration {
        await coordinator.select(connection, selection)
    }
    func grantConsent(targetToken: String, allowsImages: Bool, expectedSelection: ModelSelection,
                      expectedGeneration: ProviderGeneration) async throws(ProviderFailure) {
        try await coordinator.grantConsent(targetToken: targetToken, allowsImages: allowsImages,
                                           expectedSelection: expectedSelection, expectedGeneration: expectedGeneration)
        if !allowsImages { await afterImageWithdrawal?.wait() }
    }
    func revokeConsent() async { await coordinator.revokeConsent() }
    func cancelActiveWork() async -> ProviderGeneration { await coordinator.cancelActiveWork() }
    func endScope() async -> ProviderGeneration { await coordinator.endScope() }
    func prepare(_ draft: ProviderRequestDraft, targetToken: String) async throws(ProviderFailure) -> PreparedProviderRequest {
        try await coordinator.prepare(draft, targetToken: targetToken)
    }

    func discardPrepared(_ prepared: PreparedProviderRequest) async {
        await coordinator.discardPrepared(prepared)
    }

    func submit(_ prepared: PreparedProviderRequest, approval: PreviewApproval?,
                admission: ProviderSendAdmission?) async -> ProviderSubmissionResult {
        let draft = prepared.request.draft
        lock.withLock {
            _drafts.append(draft)
            _approvals.append(approval)
        }
        let text = answer(draft)
        let request = prepared.request
        let result = Result { () throws(ProviderFailure) -> ProviderProposal in try ProposalValidator.validate(text, for: request) }
        return ProviderSubmissionResult(requestID: request.id, generation: request.generation, result: result, timing: ProviderTiming())
    }

    /// The provider ID of the element labeled `label` in `draft`.
    static func id(of label: String, in draft: ProviderRequestDraft) -> String? {
        draft.elements.first { $0.label == label }?.id
    }
}

/// Remote help over a production ``ProviderCoordinator`` (with any adapter,
/// typically a ``ScriptedProvider``) that records every call in order and lets
/// a test suspend a call at a named point: `select`, `grant` (before the
/// coordinator), `granted` (after the coordinator recorded the grant),
/// `revoke`, `cancel`, `endScope`, `prepare`, `submit`. Hooks fire once.
final class HookedAssistant: CommandRemoteAssistant, @unchecked Sendable {
    let coordinator: ProviderCoordinator
    private let lock = NSLock()
    private var _log: [String] = []
    private var hooks: [String: @Sendable () async -> Void] = [:]

    init(coordinator: ProviderCoordinator) { self.coordinator = coordinator }

    convenience init(provider: ScriptedProvider) {
        self.init(coordinator: ProviderCoordinator(adapter: { _ in provider }))
    }

    /// Calls in order; `prepare` and `submit` carry the instruction.
    var log: [String] { lock.withLock { _log } }

    func hook(_ point: String, _ body: @escaping @Sendable () async -> Void) {
        lock.withLock { hooks[point] = body }
    }

    /// Suspends at `point` until the returned latch is released.
    func pause(at point: String) -> Latch {
        let latch = Latch()
        hook(point) { await latch.wait() }
        return latch
    }

    private func enter(_ point: String, _ detail: String? = nil) async {
        let hook = lock.withLock { () -> (@Sendable () async -> Void)? in
            _log.append(detail.map { "\(point):\($0)" } ?? point)
            return hooks.removeValue(forKey: point)
        }
        if let hook { await hook() }
    }

    var generation: ProviderGeneration { get async { await coordinator.generation } }

    func select(_ connection: ProviderConnection?, _ selection: ModelSelection?) async -> ProviderGeneration {
        await enter("select")
        return await coordinator.select(connection, selection)
    }

    func grantConsent(targetToken: String, allowsImages: Bool, expectedSelection: ModelSelection,
                      expectedGeneration: ProviderGeneration) async throws(ProviderFailure) {
        await enter("grant")
        try await coordinator.grantConsent(targetToken: targetToken, allowsImages: allowsImages,
                                           expectedSelection: expectedSelection, expectedGeneration: expectedGeneration)
        await enter("granted")
    }

    func revokeConsent() async {
        await enter("revoke")
        await coordinator.revokeConsent()
    }

    func cancelActiveWork() async -> ProviderGeneration {
        await enter("cancel")
        return await coordinator.cancelActiveWork()
    }

    func endScope() async -> ProviderGeneration {
        await enter("endScope")
        return await coordinator.endScope()
    }

    func prepare(_ draft: ProviderRequestDraft, targetToken: String) async throws(ProviderFailure) -> PreparedProviderRequest {
        await enter("prepare", draft.instruction)
        return try await coordinator.prepare(draft, targetToken: targetToken)
    }

    func discardPrepared(_ prepared: PreparedProviderRequest) async {
        await coordinator.discardPrepared(prepared)
    }

    func submit(_ prepared: PreparedProviderRequest, approval: PreviewApproval?,
                admission: ProviderSendAdmission?) async -> ProviderSubmissionResult {
        await enter("submit", prepared.request.draft.instruction)
        return await coordinator.submit(prepared, approval: approval, admission: admission)
    }

    /// Entries of the log that start with one of `points`.
    func calls(_ points: String...) -> [String] {
        log.filter { entry in points.contains { entry == $0 || entry.hasPrefix($0 + ":") } }
    }
}
