import Combine
import CoreGraphics
import Foundation
import Testing
@testable import SwoopKit

/// A command session like ``CommandHarness``'s, but with an injectable
/// ``CommandSequencer`` (two sessions of the app share one), input source and
/// Accessibility wrapper. Nothing touches real Accessibility, capture, input
/// or the network.
@MainActor
private final class Rig {
    let scene = AXFixtureScene()
    let clock: ManualCommandClock
    let input: FakeAXInputSource
    let accessibility: HookedAccessibility
    let monitor: TakeoverMonitor
    let session: CommandSession

    init(assistant: (any CommandRemoteAssistant)? = nil, imageSource: (any CommandImageSource)? = nil,
         sequencer: CommandSequencer? = nil, clock: ManualCommandClock = ManualCommandClock(),
         input: FakeAXInputSource = FakeAXInputSource(),
         wrap: (HookedAccessibility) -> any CommandAccessibility = { $0 }) throws {
        self.clock = clock
        self.input = input
        accessibility = HookedAccessibility(scene.service())
        monitor = TakeoverMonitor(source: input, gate: scene.gate, ownProcessID: AXFixtureScene.ownPID)
        session = try CommandSession(accessibility: wrap(accessibility), gate: scene.gate, takeover: monitor,
                                     assistant: assistant, imageSource: imageSource, clock: clock, sequencer: sequencer)
    }

    @discardableResult
    func start(images: Bool = false) async -> Bool {
        var capabilities = CommandHarness.capabilities
        if images { capabilities[.visualCapture] = .available }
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

    func select(images: Bool = false, connection: ProviderConnection = ScriptedRemote.connection) async {
        let selection = ModelSelection(connectionID: connection.id, modelID: ScriptedRemote.selection().modelID,
                                       capabilities: ScriptedRemote.selection(images: images).capabilities)
        await session.selectModel(connection, selection, signedIn: true)
    }

    func grant(images: Bool = false, reviewText: Bool = false) async throws {
        let offer = try #require(session.remote.consentOffer)
        try await session.grantConsent(offer, allowingImages: images, reviewingText: reviewText)
    }

    func physicalInput(_ kind: ObservedInputKind = .pointerButton) {
        input.send(RawInputEvent(kind: kind, targetProcessID: AXFixtureScene.pid, sourceProcessID: 0, isFromHIDSystem: true,
                                 uptimeNanoseconds: 1))
    }

    var mutations: [NativeMutation] { scene.backend.mutations.map(\.0) }
}

/// A window image source that stops after its (suspended) Accessibility
/// enumeration, then captures unless its task was cancelled meanwhile.
private final class SuspendedImageSource: CommandImageSource, @unchecked Sendable {
    let enumeration = Latch()
    let finished = Latch()
    private let lock = NSLock()
    private var _captures = 0
    private var _calls = 0

    var captures: Int { lock.withLock { _captures } }
    var calls: Int { lock.withLock { _calls } }

    func payloadImage(geometry: AccessibilityGeometry, generation: UInt64) async -> CommandPayloadImage? {
        lock.withLock { _calls += 1 }
        defer { finished.release() }
        await enumeration.wait()
        // The capture step: the acquirer checks cancellation immediately before it.
        guard !Task.isCancelled else { return nil }
        lock.withLock { _captures += 1 }
        guard let png = ModelVerification.solidPNG(red: 0, green: 1, blue: 0, size: 8) else { return nil }
        return CommandPayloadImage(image: ApprovedImage(data: png, format: .png, pixelWidth: 8, pixelHeight: 8),
                                   geometryRevision: geometry.revision)
    }
}

/// Fails the next Accessibility geometry updates with `failure` (the scope
/// keeps its old geometry), like Accessibility lagging the window server.
private final class LaggingGeometryAccessibility: CommandAccessibility, @unchecked Sendable {
    let base: HookedAccessibility
    private let lock = NSLock()
    private var failures: [AccessibilityFailure] = []
    private var _updates = 0

    init(_ base: HookedAccessibility) { self.base = base }

    func failNextUpdates(_ failures: [AccessibilityFailure]) { lock.withLock { self.failures = failures } }
    var updates: Int { lock.withLock { _updates } }

    func capabilityReport(geometry: AccessibilityGeometry, takeover: InputObservationStatus) async -> AccessibilityCapabilityReport {
        await base.capabilityReport(geometry: geometry, takeover: takeover)
    }
    func beginScope(for descriptor: WindowDescriptor, geometryRevision: UInt64) async -> Result<AccessibilityScope, AccessibilityFailure> {
        await base.beginScope(for: descriptor, geometryRevision: geometryRevision)
    }
    func updateGeometry(_ geometry: AccessibilityGeometry) async -> Result<AccessibilityScope, AccessibilityFailure> {
        let failure = lock.withLock { () -> AccessibilityFailure? in
            _updates += 1
            return failures.isEmpty ? nil : failures.removeFirst()
        }
        if let failure { return .failure(failure) }
        return await base.updateGeometry(geometry)
    }
    func endScope() async { await base.endScope() }
    func snapshot(generation: UInt64, geometry: AccessibilityGeometry) async -> Result<AccessibilitySnapshot, AccessibilityFailure> {
        await base.snapshot(generation: generation, geometry: geometry)
    }
    func facts(for elementID: UInt64, content: AccessibilityFactsContent, geometry: AccessibilityGeometry,
               purpose: AccessibilityFactsPurpose) async -> Result<AccessibilityFacts, AccessibilityFailure> {
        await base.facts(for: elementID, content: content, geometry: geometry, purpose: purpose)
    }
    func perform(_ request: NativeDispatchRequest) async -> NativeDispatchReport { await base.perform(request) }
}

/// Counts snapshots, to see whether a session started observing.
private final class SnapshotCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    func increment() { lock.withLock { value += 1 } }
    var count: Int { lock.withLock { value } }
}

@Suite("Command session sequencing")
@MainActor
struct CommandSessionSequencingTests {
    static let second = CommandHarness.second

    private func scripted() -> ScriptedProvider {
        ScriptedProvider(steps: [.respond(ScriptedRemote.proposal("done"))], repeatsLastStep: true)
    }

    // MARK: 1. Stable connection identity

    @Test("Renaming the connection keeps consent and the review choice, as the coordinator does")
    func renameKeepsConsent() async throws {
        let provider = scripted()
        let assistant = HookedAssistant(provider: provider)
        let r = try Rig(assistant: assistant)
        await r.start()
        await r.select()
        try await r.grant(reviewText: true)
        let generation = await assistant.coordinator.generation
        #expect(r.session.remote.consentsToText && r.session.remote.reviewsText)

        let renamed = ProviderConnection(id: ScriptedRemote.connection.id, kind: ScriptedRemote.connection.kind, label: "Renamed")
        await r.select(connection: renamed)
        await r.session.settle()
        #expect(r.session.remote.connection?.label == "Renamed")
        #expect(r.session.remote.consentsToText, "a label is display text only")
        #expect(r.session.remote.reviewsText)
        #expect(await assistant.coordinator.state.consent != nil)
        #expect(await assistant.coordinator.generation == generation)

        // The engine kept consent too: a request still goes out (to review).
        await r.submit("help me")
        #expect(r.session.approval?.kind == .payload, "held for the text review the user chose")
        #expect(assistant.calls("prepare").count == 1)
        #expect(r.session.status.providerFailure == nil)
    }

    @Test("A different connection ID with the same label is a new selection")
    func sameLabelOtherConnection() async throws {
        let assistant = HookedAssistant(provider: scripted())
        let r = try Rig(assistant: assistant)
        await r.start()
        await r.select()
        try await r.grant()
        let other = ProviderConnection(kind: ScriptedRemote.connection.kind, label: ScriptedRemote.connection.label)
        await r.select(connection: other)
        #expect(!r.session.remote.consentsToText)
        #expect(await assistant.coordinator.state.consent == nil)
    }

    // MARK: 2. Replaced sessions on one coordinator

    @Test("A replaced session's late end of scope never erases its successor's consent")
    func replacedSessionEndScope() async throws {
        let provider = scripted()
        let coordinator = ScriptedRemote.coordinator(provider)
        let sequencer = CommandSequencer()
        let oldAssistant = HookedAssistant(coordinator: coordinator)
        let old = try Rig(assistant: oldAssistant, sequencer: sequencer)
        await old.start()
        await old.select()
        try await old.grant()

        // The old session's end of scope is slow to reach the coordinator.
        let slow = oldAssistant.pause(at: "endScope")
        old.session.shutdown()
        #expect(await eventually { slow.reached })

        // The replacement starts, selects and is granted consent meanwhile.
        let newAssistant = HookedAssistant(coordinator: coordinator)
        let new = try Rig(assistant: newAssistant, sequencer: sequencer)
        let setup = Task { () -> Bool in
            let started = await new.start()
            await new.select()
            try? await new.grant()
            return started
        }
        try await Task.sleep(for: .milliseconds(20))
        #expect(!new.session.remote.consentsToText, "its provider calls run after the old session's, in order")
        slow.release()
        #expect(await setup.value)
        await old.session.settle()
        await new.session.settle()
        let consent = try #require(await coordinator.state.consent)
        #expect(new.session.remote.consentsToText)

        // Anything the replaced session still does is skipped at the coordinator.
        await old.session.revokeConsent()
        await old.session.selectModel(nil, nil, signedIn: false)
        await old.session.settle()
        #expect(await coordinator.state.consent == consent)
        #expect(await coordinator.state.selection != nil)
        #expect(oldAssistant.calls("revoke", "select").count == 1, "only the select made before it was replaced")

        // The successor's request is prepared and sent under its own consent.
        await new.submit("help me")
        #expect(newAssistant.calls("prepare", "submit").count == 2)
        #expect(new.session.status.providerFailure == nil)
        #expect(await provider.receivedBodies.count == 1)
    }

    @Test("A replaced session's slow transfer and teardown finish before the successor's scope, never after")
    func replacedSessionSlowSubmit() async throws {
        let provider = scripted()
        let coordinator = ScriptedRemote.coordinator(provider)
        let sequencer = CommandSequencer()
        let oldAssistant = HookedAssistant(coordinator: coordinator)
        let old = try Rig(assistant: oldAssistant, sequencer: sequencer)
        await old.start()
        await old.select()
        try await old.grant()
        let slow = oldAssistant.pause(at: "submit")
        old.session.submit("help me")
        #expect(await eventually { slow.reached })
        old.session.shutdown()

        let newAssistant = HookedAssistant(coordinator: coordinator)
        let new = try Rig(assistant: newAssistant, sequencer: sequencer)
        let starting = Task { () -> Bool in
            let started = await new.start()
            await new.select()
            try? await new.grant()
            return started
        }
        try await Task.sleep(for: .milliseconds(20))
        slow.release()
        #expect(await starting.value)
        await old.session.settle()
        await new.session.settle()
        #expect(new.session.remote.consentsToText)
        #expect(await coordinator.state.consent != nil)

        await new.submit("help me")
        #expect(newAssistant.calls("submit").count == 1)
        #expect(new.session.status.providerFailure == nil)
    }

    // MARK: 3. Image capture withdrawn mid-acquisition

    @Test("Withdrawing consent cancels a capture suspended in its enumeration, before the screenshot")
    func revokeCancelsCapture() async throws {
        let source = SuspendedImageSource()
        let assistant = HookedAssistant(provider: scripted())
        let r = try Rig(assistant: assistant, imageSource: source)
        await r.start(images: true)
        await r.select(images: true)
        try await r.grant(images: true)
        r.session.submit("find the settings icon")
        #expect(await eventually { source.enumeration.reached })

        await r.session.revokeConsent()
        source.enumeration.release()
        await r.session.settle()
        #expect(source.calls == 1)
        #expect(source.captures == 0, "cancelled synchronously, before it could capture")
        #expect(assistant.calls("prepare", "submit").isEmpty)
        #expect(r.session.approval == nil)
        #expect(!r.session.remote.isBusy)
    }

    @Test("Losing image support for the same model cancels a capture in progress")
    func imageSupportLostCancelsCapture() async throws {
        let source = SuspendedImageSource()
        let assistant = HookedAssistant(provider: scripted())
        let r = try Rig(assistant: assistant, imageSource: source)
        await r.start(images: true)
        await r.select(images: true)
        try await r.grant(images: true)
        r.session.submit("find the settings icon")
        #expect(await eventually { source.enumeration.reached })

        // The same pair, re-verified without image input. The capture is
        // cancelled by the selection itself, before its provider call.
        let atCoordinator = assistant.pause(at: "select")
        let selecting = Task { await r.select(images: false) }
        #expect(await eventually { atCoordinator.reached })
        source.enumeration.release()
        await source.finished.wait()
        atCoordinator.release()
        await selecting.value
        await r.session.settle()
        #expect(source.captures == 0)
        #expect(assistant.calls("prepare", "submit").isEmpty)
        #expect(r.session.remote.consentsToText)
        #expect(!r.session.remote.consentsToImages)
    }

    @Test("Stopping during scope creation closes the late scope before any replacement starts")
    func stopDuringScopeCreation() async throws {
        let h = try CommandHarness()
        let held = Latch()
        h.accessibility.beforeScope = { await held.wait() }
        let starting = Task { await h.start() }
        #expect(await eventually { held.reached })
        h.session.stop()
        held.release()
        #expect(await starting.value == false)
        #expect(await h.accessibility.base.scope == nil)
        #expect(await h.start())
        #expect(await h.accessibility.base.scope != nil)
        h.session.shutdown()
    }

    // MARK: 4. One dispatch barrier across sessions

    @Test("A new session's work waits for a replaced session's outstanding dispatch")
    func barrierAcrossSessions() async throws {
        let sequencer = CommandSequencer()
        let old = try Rig(sequencer: sequencer)
        await old.startActing()
        let held = Latch()
        old.accessibility.afterPerform = { await held.wait() }
        old.session.submit("focus search")
        #expect(await eventually { held.reached })
        old.session.shutdown()

        let new = try Rig(sequencer: sequencer)
        let snapshots = SnapshotCounter()
        new.accessibility.beforeSnapshot = { snapshots.increment() }
        await new.start()
        new.session.submit("show me the search field")
        try await Task.sleep(for: .milliseconds(20))
        #expect(new.session.hasQueuedAction)
        #expect(snapshots.count == 0, "nothing observed while the old effect is outstanding")
        #expect(new.session.status.reason != .located)

        held.release()
        await old.session.settle()
        await new.session.settle()
        #expect(new.session.status.reason == .located)
        #expect(snapshots.count > 0)
        #expect(old.mutations == [.setFocused])
    }

    @Test("Sessions with their own sequencers stay independent")
    func isolatedSequencers() async throws {
        let old = try Rig()
        await old.startActing()
        let held = Latch()
        old.accessibility.afterPerform = { await held.wait() }
        old.session.submit("focus search")
        #expect(await eventually { held.reached })

        let other = try Rig()
        await other.start()
        await other.submit("show me the search field")
        #expect(other.session.status.reason == .located)
        held.release()
        await old.session.settle()
    }

    // MARK: 5. Queued requests are dropped by whatever the user does next

    /// Act, with a focus dispatched and held after the native call, and
    /// `queue` called while it is outstanding.
    private func heldDispatch(_ queue: (Rig) -> Void) async throws -> (Rig, Latch) {
        let r = try Rig()
        await r.startActing()
        let held = Latch()
        r.accessibility.afterPerform = { await held.wait() }
        r.session.submit("focus search")
        #expect(await eventually { held.reached })
        queue(r)
        #expect(r.session.hasQueuedAction)
        return (r, held)
    }

    private func finish(_ r: Rig, _ held: Latch) async {
        held.release()
        await r.session.settle()
        r.accessibility.afterPerform = nil
    }

    @Test("Escape drops a request waiting for the outstanding dispatch")
    func escapeDropsQueued() async throws {
        let (r, held) = try await heldDispatch { $0.session.submit("scroll down") }
        r.session.escape()
        #expect(!r.session.hasQueuedAction)
        await finish(r, held)
        #expect(r.mutations == [.setFocused], "the cancelled scroll never ran")
        #expect(r.session.status.reason != .verified)
    }

    @Test("A mode change drops a request waiting for the outstanding dispatch")
    func modeChangeDropsQueued() async throws {
        let (r, held) = try await heldDispatch { $0.session.submit("scroll down") }
        r.session.setMode(.guide)
        await finish(r, held)
        #expect(r.mutations == [.setFocused])
        #expect(r.session.status.mode == .guide)
    }

    @Test("Only the newest request runs once the dispatch is reported")
    func newerRequestWins() async throws {
        let (r, held) = try await heldDispatch { $0.session.submit("scroll down") }
        r.session.submit("show me the search field")
        await finish(r, held)
        #expect(r.mutations == [.setFocused])
        #expect(r.session.status.reason == .located)
        #expect(!r.session.status.effectUncertain, "the new request starts after the late report, so it clears it")
    }

    @Test("Releasing or cancelling push to talk before listening could begin leaves nothing listening")
    func voiceReleaseDropsQueued() async throws {
        let (r, held) = try await heldDispatch { $0.session.beginListening() }
        r.session.releaseListening()
        await finish(r, held)
        #expect(r.session.status.state != .listening)

        let (c, cHeld) = try await heldDispatch { $0.session.beginListening() }
        c.session.cancelListening()
        await finish(c, cHeld)
        #expect(c.session.status.state != .listening)
    }

    @Test("A physical takeover while a request waits drops it")
    func takeoverDropsQueued() async throws {
        let (r, held) = try await heldDispatch { $0.session.submit("scroll down") }
        r.physicalInput()
        #expect(await eventually { !r.session.hasQueuedAction })
        await finish(r, held)
        #expect(r.mutations == [.setFocused])
    }

    @Test("Physical input while a waiting command starts prevents its dispatch")
    func takeoverAsQueueDrains() async throws {
        let (r, held) = try await heldDispatch { $0.session.submit("scroll down") }
        var injected = false
        r.session.onDecision = { decision in
            if decision.effect == .queryElements, !injected {
                injected = true
                r.physicalInput()
            }
        }
        await finish(r, held)
        r.session.onDecision = nil
        #expect(injected)
        #expect(r.mutations == [.setFocused])
    }

    @Test("Stop drops a queued request")
    func stopDropsQueued() async throws {
        let r = try Rig()
        await r.startActing()
        let held = Latch()
        r.accessibility.beforePerform = { await held.wait() }
        r.session.submit("focus search")
        #expect(await eventually { held.reached })
        r.session.escape()
        r.session.submit("scroll down")
        #expect(r.session.hasQueuedAction)
        r.session.stop()
        #expect(!r.session.hasQueuedAction)
        held.release()
        await r.session.settle()
        #expect(r.mutations.isEmpty)
        #expect(!r.session.status.isActive)
    }

    // MARK: 6. Takeover start never blocks the main actor; Stop wins

    @Test("Starting takeover observation runs off the main actor, and a Stop meanwhile wins")
    func takeoverStartOffMain() async throws {
        let input = FakeAXInputSource()
        let entered = Latch()
        let proceed = DispatchSemaphore(value: 0)
        input.onStart = { _ in
            Task { entered.release() }
            // Like the event tap waiting (up to a second) for its thread.
            _ = proceed.wait(timeout: .now() + .seconds(5))
        }
        let r = try Rig(input: input)
        let begin = ContinuousClock.now
        let starting = Task { await r.start() }
        // The main actor is free while the source blocks.
        await entered.wait()
        #expect(ContinuousClock.now - begin < .seconds(2))
        r.session.stop()
        #expect(ContinuousClock.now - begin < .seconds(2), "Stop does not wait for the start either")
        proceed.signal()
        #expect(await starting.value == false)
        await r.session.settle()
        #expect(!r.monitor.isReliable, "the stop ran after the start")
        #expect(input.stopCount >= 1)
        #expect(r.session.target == nil)
    }

    // MARK: Status is published whole

    @Test("The decision that ends a session is published at once, with its own reason and uncertainty")
    func endIsPublishedWhole() async throws {
        let r = try Rig()
        await r.startActing()
        await r.submit("show me the search field")
        #expect(r.session.status.reason == .located)
        var ended: [CommandStatus] = []
        let observer = r.session.$status.sink { status in
            guard status.state == .inactive else { return }
            ended.append(status)
            // Like the app: end the session (once) as soon as it is inactive.
            if ended.count == 1 { MainActor.assumeIsolated { r.session.stop() } }
        }
        defer { observer.cancel() }
        while r.session.status.isActive, let deadline = r.session.scheduledDeadline {
            try #require(deadline > r.clock.now(), "The idle deadline must advance")
            r.clock.advance(to: deadline)
            await r.session.settle()
        }
        let first = try #require(ended.first)
        #expect(first.reason == .idleExpired, "never the previous decision's reason")
        #expect(first.message != "Here it is.")
        #expect(r.session.status.reason == .idleExpired)
    }

    @Test("Ending while a dispatch is outstanding publishes the uncertainty with the end")
    func endWithOutstandingDispatchIsUncertain() async throws {
        let r = try Rig()
        await r.startActing()
        let held = Latch()
        r.accessibility.afterPerform = { await held.wait() }
        r.session.submit("focus search")
        #expect(await eventually { held.reached })
        var firstInactive: CommandStatus?
        let observer = r.session.$status.sink { status in
            guard status.state == .inactive, firstInactive == nil else { return }
            firstInactive = status
            MainActor.assumeIsolated { r.session.stop() }
        }
        defer { observer.cancel() }
        r.session.targetLost()
        let first = try #require(firstInactive)
        #expect(first.effectUncertain, "ENDED carries UNCERTAIN_EFFECT and the observer sees it")
        #expect(first.reason != .located)
        held.release()
        await r.session.settle()
        #expect(r.session.status.effectUncertain)
    }

    // MARK: Takeover seen by the gate before Send

    @Test("Send after a takeover the gate saw (signal not delivered) performs nothing")
    func approveAfterGateTakeover() async throws {
        let r = try Rig()
        await r.startActing()
        r.scene.backend.focus(r.scene.search, application: r.scene.app)
        await r.submit("type hello")
        let approval = try #require(r.session.approval)
        // The observer cancelled the gate on its own thread; the signal is lost.
        r.scene.gate.cancel(.userInput)
        r.session.approve(approval)
        await r.session.settle()
        #expect(r.mutations.isEmpty)
        #expect(r.session.approval == nil)
        #expect(r.session.status.state != .awaitingApproval)
    }

    @Test("Send on an image payload after a takeover the gate saw sends nothing")
    func approvePayloadAfterGateTakeover() async throws {
        let provider = scripted()
        let assistant = HookedAssistant(provider: provider)
        let r = try Rig(assistant: assistant, imageSource: ReadyImageSource())
        await r.start(images: true)
        await r.select(images: true)
        try await r.grant(images: true)
        await r.submit("find the settings icon")
        let approval = try #require(r.session.approval)
        #expect(approval.kind == .payload)
        r.scene.gate.cancel(.userInput)
        r.session.approve(approval)
        await r.session.settle()
        #expect(assistant.calls("submit").isEmpty)
        #expect(await provider.receivedBodies.isEmpty)
        #expect(r.session.approval == nil)
    }

    @Test("Withdrawing images disarms the dispatch gate before the provider returns")
    func imageOptOutDisarmsDispatch() async throws {
        let paused = Latch()
        let assistant = DraftAnsweringAssistant(afterImageWithdrawal: paused) { draft in
            ScriptedRemote.proposal("press", element: DraftAnsweringAssistant.id(of: "Save", in: draft))
        }
        let r = try Rig(assistant: assistant, imageSource: ReadyImageSource())
        await r.start(images: true)
        r.session.setMode(.act)
        await r.select(images: true)
        try await r.grant(images: true)
        r.session.submit("Press Save", modelFirst: true)
        await r.session.settle()
        let preview = try #require(r.session.approval)
        #expect(preview.image != nil)
        r.session.approve(preview)
        await r.session.settle()
        let action = try #require(r.session.approval)
        let held = Latch()
        r.accessibility.beforePerform = { await held.wait() }
        r.session.approve(action)
        defer { held.release() }
        try #require(await eventually { held.reached })
        defer { paused.release() }
        let downgrade = Task { try await r.grant(images: false) }
        try #require(await eventually { paused.reached })
        #expect(!r.session.remote.consentsToImages)
        held.release()
        try #require(await eventually { r.session.status.state != .executing })
        paused.release()
        try await downgrade.value
        await r.session.settle()
        #expect(r.scene.backend.mutations.isEmpty)
    }

    // MARK: Transient geometry failures

    @Test("A transient geometry failure is retried; work after it uses the new geometry", arguments: [
        AccessibilityFailure.geometryChanged, .windowNotFound,
    ])
    func transientGeometryFailure(_ failure: AccessibilityFailure) async throws {
        var lagging: LaggingGeometryAccessibility?
        let r = try Rig(wrap: { base in
            let wrapper = LaggingGeometryAccessibility(base)
            lagging = wrapper
            return wrapper
        })
        let accessibility = try #require(lagging)
        await r.start()
        accessibility.failNextUpdates([failure])
        let moved = AccessibilityGeometry(revision: 2, frame: AXFixtureScene.windowFrame)
        await r.session.updateGeometry(moved)
        #expect(await r.accessibility.base.scope?.geometry.revision == 1, "the scope kept the old geometry")
        #expect(r.session.scheduledGeometryRetry != nil)

        // The next request re-scopes first instead of failing for good.
        await r.submit("show me the search field")
        #expect(r.session.status.reason == .located)
        #expect(await r.accessibility.base.scope?.geometry.revision == 2)
        #expect(r.session.scheduledGeometryRetry == nil)
    }

    @Test("The scheduled retry re-scopes without any request")
    func scheduledGeometryRetry() async throws {
        var lagging: LaggingGeometryAccessibility?
        let r = try Rig(wrap: { base in
            let wrapper = LaggingGeometryAccessibility(base)
            lagging = wrapper
            return wrapper
        })
        let accessibility = try #require(lagging)
        await r.startActing()
        accessibility.failNextUpdates([.geometryChanged, .geometryChanged])
        await r.session.updateGeometry(AccessibilityGeometry(revision: 2, frame: AXFixtureScene.windowFrame))
        let first = try #require(r.session.scheduledGeometryRetry)
        r.clock.advance(to: first)
        await r.session.settle()
        #expect(await r.accessibility.base.scope?.geometry.revision == 1, "still lagging")
        let second = try #require(r.session.scheduledGeometryRetry)
        #expect(second > first)
        r.clock.advance(to: second)
        await r.session.settle()
        #expect(await r.accessibility.base.scope?.geometry.revision == 2)
        #expect(r.session.scheduledGeometryRetry == nil)
        #expect(accessibility.updates == 3)
        // Act is available again (losing the scope had fallen back to Guide).
        r.session.setMode(.act)
        await r.session.settle()
        #expect(r.session.status.mode == .act)
        await r.submit("scroll down")
        #expect(r.session.status.reason == .verified)
    }

    // MARK: A cancelled preparation never clears a newer one's progress

    @Test("An outdated preparation ending does not clear the busy state of the newer one")
    func outdatedPreparationKeepsBusy() async throws {
        let provider = scripted()
        let assistant = HookedAssistant(provider: provider)
        let r = try Rig(assistant: assistant)
        await r.start()
        await r.select()
        try await r.grant()
        let first = assistant.pause(at: "prepare")
        r.session.submit("help me")
        #expect(await eventually { first.reached })
        let second = assistant.pause(at: "prepare")
        r.session.submit("where do I start")
        first.release()
        #expect(await eventually { second.reached })
        // Let the outdated preparation finish on the main actor.
        try await Task.sleep(for: .milliseconds(20))
        #expect(r.session.remote.isBusy, "the newer request is still being prepared")
        second.release()
        await r.session.settle()
        #expect(assistant.calls("submit").count == 1)
    }
}

/// One solid PNG covering the whole window at the requested geometry.
private struct ReadyImageSource: CommandImageSource {
    func payloadImage(geometry: AccessibilityGeometry, generation: UInt64) async -> CommandPayloadImage? {
        guard let png = ModelVerification.solidPNG(red: 0, green: 1, blue: 0, size: 8) else { return nil }
        return CommandPayloadImage(image: ApprovedImage(data: png, format: .png, pixelWidth: 8, pixelHeight: 8),
                                   geometryRevision: geometry.revision)
    }
}
