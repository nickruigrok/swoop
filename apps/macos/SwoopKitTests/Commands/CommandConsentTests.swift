import Foundation
import Testing
@testable import SwoopKit

/// Consent offers and the single remote path, through the production
/// ``ProviderCoordinator`` with a ``ScriptedProvider`` (synthetic model, no
/// network) and the real command core over the C ABI. Every stale grant is
/// raced against the change that makes it stale at each await of the grant:
/// before its turn on the remote queue, inside the coordinator, and between
/// the coordinator and the engine.
/// Lets the scripted provider receive the body and answer, then holds the
/// answer until `held` opens, like a response still on its way back.
private struct AnswerHeldAdapter: ProviderAdapter {
    let provider: ScriptedProvider
    let held: ProviderTestGate

    func complete(body: Data) async throws(ProviderFailure) -> String {
        let text = try await provider.complete(body: body)
        await held.wait()
        return text
    }

    func listModels() async throws(ProviderFailure) -> [ModelInfo] { try await provider.listModels() }
}

@Suite("Command consent and remote path")
@MainActor
struct CommandConsentTests {
    private static let modelB = ModelSelection(connectionID: ScriptedRemote.connection.id, modelID: ModelID("other-model")!,
                                               capabilities: ScriptedRemote.selection().capabilities)

    private func harness(_ steps: [ScriptedProvider.Step] = [.respond(ScriptedRemote.proposal("done"))],
                         repeats: Bool = true) throws -> (CommandHarness, HookedAssistant, ScriptedProvider) {
        let provider = ScriptedProvider(steps: steps, repeatsLastStep: repeats)
        let assistant = HookedAssistant(provider: provider)
        return (try CommandHarness(assistant: assistant), assistant, provider)
    }

    private func selectA(_ h: CommandHarness) async {
        await h.session.selectModel(ScriptedRemote.connection, ScriptedRemote.selection(), signedIn: true)
    }

    /// Nothing is consented anywhere: coordinator, engine or panel state, and
    /// an unrecognized request stays local.
    private func expectNoConsent(_ h: CommandHarness, _ assistant: HookedAssistant, _ provider: ScriptedProvider) async {
        #expect(await assistant.coordinator.state.consent == nil)
        #expect(!h.session.remote.consentsToText)
        await h.submit("help me")
        #expect(h.session.status.reason == .unrecognized)
        #expect(assistant.calls("prepare", "submit").isEmpty)
        #expect(await provider.receivedBodies.isEmpty)
    }

    @Test("Changing output format on the same model drops the preview and requires new consent")
    func outputFormatChange() async throws {
        let (h, assistant, provider) = try harness()
        await h.start()
        await selectA(h)
        let offer = try #require(h.session.remote.consentOffer)
        try await h.session.grantConsent(offer, allowingImages: false)
        await h.submit("help me")
        let old = try #require(h.session.approval)
        var selection = ScriptedRemote.selection()
        selection.capabilities.outputMode = .instructedJSON
        await h.session.selectModel(ScriptedRemote.connection, selection, signedIn: true)
        await h.session.settle()
        #expect(h.session.approval == nil)
        #expect(!h.session.remote.consentsToText)
        #expect(await assistant.coordinator.state.consent == nil)
        h.session.approve(old)
        await h.submit("help me")
        #expect(h.session.status.reason == .unrecognized)
        #expect(await provider.receivedBodies.isEmpty)
    }

    @Test("Restoring account access or proposal verification requires a fresh grant and text review", arguments: [true, false])
    func restoredAccessRequiresConsent(accountLost: Bool) async throws {
        let (h, assistant, provider) = try harness()
        await h.start()
        await selectA(h)
        let offer = try #require(h.session.remote.consentOffer)
        try await h.session.grantConsent(offer, allowingImages: false)
        await h.submit("help me")
        h.session.reject(try #require(h.session.approval))
        await h.session.settle()
        var selection = ScriptedRemote.selection()
        if !accountLost { selection.capabilities.structuredProposals = .unsupported }
        await h.session.selectModel(ScriptedRemote.connection, selection, signedIn: !accountLost)
        #expect(await assistant.coordinator.state.consent == nil)
        await selectA(h)
        #expect(!h.session.remote.consentsToText)
        await h.submit("help me")
        #expect(h.session.status.reason == .unrecognized)
        #expect(await provider.receivedBodies.isEmpty)
        let fresh = try #require(h.session.remote.consentOffer)
        try await h.session.grantConsent(fresh, allowingImages: false)
        await h.submit("help me")
        #expect(h.session.approval != nil)
        #expect(await provider.receivedBodies.isEmpty)
    }

    // MARK: Offers

    @Test("The offer is published for an active, available selection and is stable across re-reports")
    func offerLifecycle() async throws {
        let (h, assistant, _) = try harness()
        await selectA(h)
        #expect(h.session.remote.consentOffer == nil, "no session yet")
        await h.start()
        let offer = try #require(h.session.remote.consentOffer)
        #expect(offer.selection.binds(ScriptedRemote.selection()))
        #expect(offer.providerGeneration == (await assistant.coordinator.generation))
        // Reporting the same pair again keeps a prompt on screen valid.
        await selectA(h)
        #expect(h.session.remote.consentOffer == offer)
        // Signed out: no offer. Signed in again: a new offer, never the old one.
        await h.session.selectModel(ScriptedRemote.connection, ScriptedRemote.selection(), signedIn: false)
        #expect(h.session.remote.consentOffer == nil)
        await selectA(h)
        let again = try #require(h.session.remote.consentOffer)
        #expect(again.id != offer.id)
        await #expect(throws: ProviderFailure.superseded) { try await h.session.grantConsent(offer, allowingImages: false, reviewingText: false) }
        h.session.stop()
        #expect(h.session.remote.consentOffer == nil)
    }

    @Test("A prompt shown for model A cannot grant after switching to B")
    func switchAToB() async throws {
        let (h, assistant, provider) = try harness()
        await h.start()
        await selectA(h)
        let offerA = try #require(h.session.remote.consentOffer)
        await h.session.selectModel(ScriptedRemote.connection, Self.modelB, signedIn: true)
        #expect(h.session.remote.consentOffer?.selection.binds(Self.modelB) == true)
        await #expect(throws: ProviderFailure.superseded) { try await h.session.grantConsent(offerA, allowingImages: false, reviewingText: false) }
        #expect(assistant.calls("grant").isEmpty, "refused before the coordinator")
        await expectNoConsent(h, assistant, provider)
    }

    @Test("A prompt shown for A cannot grant after A to B to A; the new prompt can")
    func switchAToBToA() async throws {
        let (h, assistant, provider) = try harness([.respond(ScriptedRemote.proposal("highlight", element: "e1"))])
        await h.start()
        await selectA(h)
        let stale = try #require(h.session.remote.consentOffer)
        await h.session.selectModel(ScriptedRemote.connection, Self.modelB, signedIn: true)
        await selectA(h)
        let fresh = try #require(h.session.remote.consentOffer)
        #expect(fresh.selection.binds(stale.selection))
        #expect(fresh.id != stale.id)
        #expect(fresh.providerGeneration > stale.providerGeneration)
        await #expect(throws: ProviderFailure.superseded) { try await h.session.grantConsent(stale, allowingImages: false, reviewingText: false) }
        #expect(await assistant.coordinator.state.consent == nil)
        #expect(!h.session.remote.consentsToText)

        try await h.session.grantConsent(fresh, allowingImages: false, reviewingText: false)
        #expect(h.session.remote.consentsToText)
        h.session.submit("where do I start")
        #expect(await eventually { h.session.status.state == .ready && h.session.highlight != nil })
        #expect(await provider.receivedBodies.count == 1)
    }

    @Test("A model switch queued behind the grant's turn on the remote queue wins")
    func switchWhileGrantQueued() async throws {
        let (h, assistant, provider) = try harness()
        await h.start()
        await selectA(h)
        let offer = try #require(h.session.remote.consentOffer)
        // Hold the queue in a same-pair re-report (it keeps the offer valid).
        let held = assistant.pause(at: "select")
        let resync = Task { await selectA(h) }
        #expect(await eventually { held.reached })
        let grant = Task { try await h.session.grantConsent(offer, allowingImages: false, reviewingText: false) }
        await Task.yield()
        // A to B to A while the grant waits its turn.
        let toB = Task { await h.session.selectModel(ScriptedRemote.connection, Self.modelB, signedIn: true) }
        await Task.yield()
        let backToA = Task { await selectA(h) }
        held.release()
        await resync.value
        await #expect(throws: ProviderFailure.superseded) { try await grant.value }
        await toB.value
        await backToA.value
        await h.session.settle()
        #expect(assistant.calls("grant").isEmpty)
        #expect(h.session.remote.consentOffer?.id != offer.id)
        await expectNoConsent(h, assistant, provider)
    }

    @Test("A switch is published before it suspends, and no offer appears until every queued selection landed, even one back to the shown pair")
    func switchPendingUntilEverySelectionLanded() async throws {
        let (h, assistant, _) = try harness()
        await h.start()
        await selectA(h)
        let offer = try #require(h.session.remote.consentOffer)
        try await h.session.grantConsent(offer, allowingImages: false, reviewingText: false)
        #expect(!h.session.remote.isChangingSelection)

        let toBHeld = assistant.pause(at: "select")
        let toB = Task { await h.session.selectModel(ScriptedRemote.connection, Self.modelB, signedIn: true) }
        #expect(await eventually { toBHeld.reached })
        #expect(h.session.remote.isChangingSelection)
        #expect(h.session.remote.consentOffer == nil)
        #expect(h.session.remote.consentsToText, "the old pair's consent is recorded until the switch lands")

        // Back to A while B is queued: `remote` still shows A, so on its own
        // this would look like a same-pair re-report.
        let backHeld = assistant.pause(at: "select")
        let backToA = Task { await selectA(h) }
        await Task.yield()
        toBHeld.release()
        await toB.value
        #expect(await eventually { backHeld.reached })
        #expect(h.session.remote.selection == Self.modelB)
        #expect(!h.session.remote.consentsToText)
        #expect(h.session.remote.isChangingSelection, "the switch back is still queued")
        #expect(h.session.remote.consentOffer == nil, "never offered for B while the switch back is queued")

        backHeld.release()
        await backToA.value
        await h.session.settle()
        #expect(!h.session.remote.isChangingSelection)
        #expect(h.session.remote.selection?.binds(ScriptedRemote.selection()) == true)
        let next = try #require(h.session.remote.consentOffer)
        #expect(next.id != offer.id)
        #expect(!h.session.remote.consentsToText)
    }

    @Test("A same-pair re-report never shows a switch and keeps the offer")
    func samePairIsNotASwitch() async throws {
        let (h, assistant, _) = try harness()
        await h.start()
        await selectA(h)
        let offer = try #require(h.session.remote.consentOffer)
        let held = assistant.pause(at: "select")
        let resync = Task { await selectA(h) }
        #expect(await eventually { held.reached })
        #expect(!h.session.remote.isChangingSelection)
        #expect(h.session.remote.consentOffer == offer)
        held.release()
        await resync.value
        #expect(!h.session.remote.isChangingSelection)
        #expect(h.session.remote.consentOffer == offer)
    }

    @Test("An account change inside the coordinator during the grant is caught atomically")
    func accountChangeDuringGrant() async throws {
        let (h, assistant, provider) = try harness()
        await h.start()
        await selectA(h)
        let offer = try #require(h.session.remote.consentOffer)
        let held = assistant.pause(at: "grant")
        let grant = Task { try await h.session.grantConsent(offer, allowingImages: false, reviewingText: false) }
        #expect(await eventually { held.reached })
        // The credential changed: the connections service ends the scope
        // directly in the coordinator (not through the session).
        await assistant.coordinator.invalidate(connection: ScriptedRemote.connection.id, resetCapabilities: false)
        held.release()
        await #expect(throws: ProviderFailure.superseded) { try await grant.value }
        await h.session.settle()
        // The session learned the new generation: the next prompt can bind to it.
        let next = try #require(h.session.remote.consentOffer)
        #expect(next.id != offer.id)
        #expect(next.providerGeneration == (await assistant.coordinator.generation))
        #expect(await assistant.coordinator.state.consent == nil)
        #expect(!h.session.remote.consentsToText)
        try await h.session.grantConsent(next, allowingImages: false, reviewingText: false)
        #expect(await assistant.coordinator.state.consent != nil)
        _ = provider
    }

    @Test("Stop and a new session between the coordinator's grant and the engine withdraw it")
    func sessionChangeAfterCoordinatorGrant() async throws {
        let (h, assistant, provider) = try harness()
        await h.start()
        await selectA(h)
        let offer = try #require(h.session.remote.consentOffer)
        let held = assistant.pause(at: "granted")
        let grant = Task { try await h.session.grantConsent(offer, allowingImages: false, reviewingText: false) }
        #expect(await eventually { held.reached })
        #expect(await assistant.coordinator.state.consent != nil, "the coordinator recorded it")
        h.session.stop()
        let restarted = Task { await h.session.start(target: h.scene.descriptor, geometry: h.scene.geometry, capabilities: CommandHarness.capabilities) }
        held.release()
        await #expect(throws: ProviderFailure.superseded) { try await grant.value }
        #expect(await restarted.value)
        await h.session.settle()
        // Withdrawn before the new session's own calls ran.
        let order = assistant.calls("granted", "revoke", "endScope")
        #expect(Array(order.suffix(4)) == ["granted", "revoke", "endScope", "endScope"])
        let next = try #require(h.session.remote.consentOffer)
        #expect(next.id != offer.id)
        await expectNoConsent(h, assistant, provider)
    }

    // MARK: Cancellation

    @Test("A grant cancelled before its turn grants nothing; the same prompt can grant again")
    func cancelledBeforeTurn() async throws {
        let (h, assistant, _) = try harness()
        await h.start()
        await selectA(h)
        let offer = try #require(h.session.remote.consentOffer)
        let held = assistant.pause(at: "select")
        let resync = Task { await selectA(h) }
        #expect(await eventually { held.reached })
        let grant = Task { try await h.session.grantConsent(offer, allowingImages: false, reviewingText: false) }
        await Task.yield()
        grant.cancel()
        held.release()
        await resync.value
        await #expect(throws: ProviderFailure.cancelled) { try await grant.value }
        #expect(assistant.calls("grant").isEmpty)
        #expect(await assistant.coordinator.state.consent == nil)
        #expect(h.session.remote.consentOffer == offer, "nothing changed, the prompt is still good")
        try await h.session.grantConsent(offer, allowingImages: false, reviewingText: false)
        #expect(h.session.remote.consentsToText)
        #expect(await assistant.coordinator.state.consent != nil)
    }

    @Test("A grant cancelled after the coordinator recorded it is withdrawn; a new prompt can grant")
    func cancelledAfterCoordinator() async throws {
        let (h, assistant, _) = try harness()
        await h.start()
        await selectA(h)
        let offer = try #require(h.session.remote.consentOffer)
        let held = assistant.pause(at: "granted")
        let grant = Task { try await h.session.grantConsent(offer, allowingImages: false, reviewingText: false) }
        #expect(await eventually { held.reached })
        grant.cancel()
        held.release()
        await #expect(throws: ProviderFailure.cancelled) { try await grant.value }
        #expect(await assistant.coordinator.state.consent == nil)
        #expect(!h.session.remote.consentsToText)
        let next = try #require(h.session.remote.consentOffer)
        #expect(next.id != offer.id)
        await #expect(throws: ProviderFailure.superseded) { try await h.session.grantConsent(offer, allowingImages: false, reviewingText: false) }
        try await h.session.grantConsent(next, allowingImages: false, reviewingText: false)
        #expect(h.session.remote.consentsToText)
    }

    @Test("After Escape cancels a transfer, prompts from before are stale and consent can be given again")
    func consentAgainAfterEscape() async throws {
        let (h, assistant, provider) = try harness([.hang, .respond(ScriptedRemote.proposal("highlight", element: "e1"))], repeats: true)
        await h.start()
        await selectA(h)
        let first = try #require(h.session.remote.consentOffer)
        try await h.session.grantConsent(first, allowingImages: false, reviewingText: false)
        h.session.submit("help me")
        // The panel enters .sending before the provider consumes its first scripted step.
        try #require(await eventually { await provider.receivedBodies.count == 1 })
        #expect(h.session.remotePhase == .sending)
        h.session.escape()
        await h.session.settle()
        #expect(h.session.remote.consentsToText, "Escape keeps consent")
        let afterEscape = try #require(h.session.remote.consentOffer)
        #expect(afterEscape.providerGeneration > first.providerGeneration)

        await h.session.revokeConsent()
        #expect(await assistant.coordinator.state.consent == nil)
        await #expect(throws: ProviderFailure.superseded) { try await h.session.grantConsent(first, allowingImages: false, reviewingText: false) }
        await #expect(throws: ProviderFailure.superseded) { try await h.session.grantConsent(afterEscape, allowingImages: false, reviewingText: false) }
        let current = try #require(h.session.remote.consentOffer)
        try await h.session.grantConsent(current, allowingImages: false, reviewingText: false)
        h.session.submit("where do I start")
        #expect(await eventually { h.session.status.state == .ready && h.session.highlight != nil })
        let bodies = await provider.receivedBodies
        try #require(bodies.count == 2)
        #expect(String(decoding: bodies[1], as: UTF8.self).contains("where do I start"))
    }

    // MARK: The single remote path

    @Test("A new request cancels the running transfer first; each request is sent once; old payloads never leak")
    func cancelBeforeNewWork() async throws {
        let (h, assistant, provider) = try harness([.hang, .respond(ScriptedRemote.proposal("highlight", element: "e1", message: "Here"))],
                                                   repeats: true)
        await h.start()
        await selectA(h)
        try await h.grantConsent()
        h.session.submit("help me")
        // The panel enters .sending before the provider consumes its first scripted step.
        try #require(await eventually { await provider.receivedBodies.count == 1 })
        #expect(h.session.remotePhase == .sending)
        h.session.submit("where do I start")
        #expect(await eventually { h.session.status.state == .ready && h.session.highlight != nil })
        await h.session.settle()

        #expect(assistant.calls("prepare", "submit", "cancel") == [
            "prepare:help me", "submit:help me", "cancel", "prepare:where do I start", "submit:where do I start",
        ])
        let bodies = await provider.receivedBodies.map { String(decoding: $0, as: UTF8.self) }
        try #require(bodies.count == 2)
        #expect(bodies[1].contains("where do I start"))
        #expect(!bodies[1].contains("help me"))
        let state = await assistant.coordinator.state
        #expect(state.pendingRequestID == nil)
        #expect(state.inFlightRequestID == nil)
        #expect(h.session.status.modelExplanation == "Here")
        #expect(h.mutations.isEmpty)
    }

    @Test("A payload prepared after Escape is discarded in the coordinator and never sent")
    func stalePrepareDiscarded() async throws {
        let (h, assistant, provider) = try harness([.respond(ScriptedRemote.proposal("highlight", element: "e1"))])
        await h.start()
        await selectA(h)
        try await h.grantConsent()
        let held = assistant.pause(at: "prepare")
        h.session.submit("help me")
        #expect(await eventually { held.reached })
        h.session.escape()
        held.release()
        await h.session.settle()
        let state = await assistant.coordinator.state
        #expect(state.pendingRequestID == nil, "the stale payload does not linger")
        #expect(state.inFlightRequestID == nil)
        #expect(assistant.calls("submit").isEmpty)
        #expect(await provider.receivedBodies.isEmpty)
        #expect(h.session.approval == nil)
        #expect(!h.session.remote.isBusy)

        await h.submit("where do I start")
        #expect(await eventually { h.session.highlight != nil })
        let bodies = await provider.receivedBodies.map { String(decoding: $0, as: UTF8.self) }
        #expect(bodies.count == 1)
        #expect(bodies[0].contains("where do I start"))
    }

    /// Takes the request over with a key press while none of the takeover's
    /// signals reach the session. The monitor's stream keeps the newest 64
    /// signals and hands the first one straight to a waiting reader: a panel
    /// click takes that slot, the key's `.cancelled` and input are buffered
    /// behind it, and 70 more keys (each a typing notice, since the cancelled
    /// gate is idle) push both out. Only the gate knows.
    private func takeOverWithDroppedSignals(_ h: CommandHarness) {
        #expect(h.scene.gate.state.phase == .acting)
        #expect(h.scene.gate.state.cancellation == nil)
        h.physicalInput(process: AXFixtureScene.ownPID)
        h.physicalInput(.key)
        #expect(h.scene.gate.state.cancellation == .userInput)
        for _ in 0..<70 { h.physicalInput(.key) }
    }

    /// The task was interrupted with nothing sent or shown, the coordinator
    /// holds nothing, and consent (with its review choice) still stands: the
    /// next request is sent, once, as usual.
    private func expectTakenOverThenUsable(_ h: CommandHarness, _ assistant: HookedAssistant, _ provider: ScriptedProvider,
                                           sent: Int, reviewText: Bool) async throws {
        #expect(await eventually { h.session.status.state == .interrupted })
        #expect(h.session.approval == nil)
        #expect(h.session.highlight == nil)
        #expect(h.session.status.modelExplanation == nil)
        #expect(await provider.receivedBodies.count == sent)
        #expect(await eventually { !h.session.remote.isBusy })
        let state = await assistant.coordinator.state
        #expect(state.pendingRequestID == nil, "nothing prepared for the taken-over task lingers")
        #expect(state.inFlightRequestID == nil)
        #expect(h.session.remote.consentsToText, "a takeover never withdraws consent")
        #expect(h.session.remote.reviewsText == reviewText)

        await h.submit("where do I start")
        if reviewText {
            h.session.approve(try #require(h.session.approval))
            await h.session.settle()
        }
        #expect(await eventually { h.session.highlight != nil })
        let bodies = await provider.receivedBodies.map { String(decoding: $0, as: UTF8.self) }
        #expect(bodies.count == sent + 1)
        #expect(bodies.last?.contains("where do I start") == true)
    }

    @Test("A takeover while a text payload is prepared sends nothing, even when typing overflows its signals",
          arguments: [false, true])
    func takeoverDuringPreparationWithDroppedSignals(reviewText: Bool) async throws {
        let (h, assistant, provider) = try harness([.respond(ScriptedRemote.proposal("highlight", element: "e1"))])
        await h.start()
        await selectA(h)
        try await h.grantConsent(reviewText: reviewText)
        let held = assistant.pause(at: "prepare")
        h.session.submit("help me")
        #expect(await eventually { held.reached })
        takeOverWithDroppedSignals(h)
        held.release()
        await h.session.settle()
        #expect(assistant.calls("submit").isEmpty, "no provider send after the takeover")
        try await expectTakenOverThenUsable(h, assistant, provider, sent: 0, reviewText: reviewText)
    }

    @Test("Takeover before a reviewed send runs discards the queued payload even if signals overflow")
    func takeoverBeforeQueuedSend() async throws {
        let (h, assistant, provider) = try harness([.respond(ScriptedRemote.proposal("highlight", element: "e1"))])
        await h.start()
        await selectA(h)
        try await h.grantConsent(reviewText: true)
        await h.submit("help me")
        // Stay on the main actor until takeover so the queued send cannot run first.
        h.session.approve(try #require(h.session.approval))
        takeOverWithDroppedSignals(h)
        await h.session.settle()
        #expect(assistant.calls("submit").isEmpty)
        try await expectTakenOverThenUsable(h, assistant, provider, sent: 0, reviewText: true)
    }

    @Test("A takeover while the provider adapter is resolved sends nothing, even when typing overflows its signals",
          arguments: [false, true])
    func takeoverDuringResolutionWithDroppedSignals(reviewText: Bool) async throws {
        // The resolver (credential lookup, account checks) is held after the
        // coordinator took the request: every check before it has passed.
        let held = ProviderTestGate()
        defer { held.open() }
        let provider = ScriptedProvider(steps: [.respond(ScriptedRemote.proposal("highlight", element: "e1"))], repeatsLastStep: true)
        let assistant = HookedAssistant(coordinator: ProviderCoordinator(adapter: { _ in
            await held.wait()
            return provider
        }))
        let h = try CommandHarness(assistant: assistant)
        await h.start()
        await selectA(h)
        try await h.grantConsent(reviewText: reviewText)
        // Not settled: the held send is still running.
        h.session.submit("help me")
        if reviewText {
            #expect(await eventually { h.session.approval != nil })
            h.session.approve(try #require(h.session.approval))
        }
        #expect(await eventually { held.arrivals == 1 })
        #expect(assistant.calls("submit").count == 1)
        takeOverWithDroppedSignals(h)
        held.open()
        await h.session.settle()
        #expect(!held.expired)
        try await expectTakenOverThenUsable(h, assistant, provider, sent: 0, reviewText: reviewText)
    }

    @Test("A response that arrives after a takeover is never accepted, even when typing overflowed its signals",
          arguments: [ScriptedRemote.proposal("highlight", element: "e1", message: "Here"),
                      ScriptedRemote.proposal("clarify", message: "Which one?"),
                      ScriptedRemote.proposal("done", message: "Done")])
    func lateResponseAfterTakeoverWithDroppedSignals(answer: String) async throws {
        let provider = ScriptedProvider(steps: [.respond(answer), .respond(ScriptedRemote.proposal("highlight", element: "e1"))])
        // Held after the provider received the bytes, past every send check:
        // the answer comes back for work the user already took over.
        let held = ProviderTestGate()
        defer { held.open() }
        let adapter = AnswerHeldAdapter(provider: provider, held: held)
        let assistant = HookedAssistant(coordinator: ProviderCoordinator(adapter: { _ in adapter }))
        let h = try CommandHarness(assistant: assistant)
        await h.start()
        await selectA(h)
        try await h.grantConsent()
        h.session.submit("help me")
        #expect(await eventually { held.arrivals == 1 })
        #expect(await provider.receivedBodies.count == 1)
        takeOverWithDroppedSignals(h)
        held.open()
        await h.session.settle()
        #expect(!held.expired)
        #expect(await eventually { assistant.calls("submit").count == 1 })
        let decisions = h.decisions.count
        try await expectTakenOverThenUsable(h, assistant, provider, sent: 1, reviewText: false)
        #expect(!h.decisions[..<decisions].contains { [.modelClarify, .modelDone, .located, .guideOnly].contains($0.reason) && !$0.isStale },
                "the late answer was never taken up")
    }

    @Test("The active path: synthetic model, one submit, Guide only, nothing left behind")
    func activePath() async throws {
        let (h, assistant, provider) = try harness([.respond(ScriptedRemote.proposal("highlight", element: "e1", message: "Start here"))])
        await h.start()
        await selectA(h)
        let offer = try #require(h.session.remote.consentOffer)
        #expect(!offer.imagesAvailable)
        try await h.session.grantConsent(offer, allowingImages: true, reviewingText: false)
        #expect(h.session.remote.consentsToText)
        #expect(!h.session.remote.consentsToImages, "the image opt-in needs a verified image model")
        // The grant started a new generation: the prompt read before it is stale.
        let grants = assistant.calls("grant").count
        await #expect(throws: ProviderFailure.superseded) {
            try await h.session.grantConsent(offer, allowingImages: false, reviewingText: false)
        }
        // Granting the same terms again on the current prompt changes nothing and needs no provider call.
        let current = try #require(h.session.remote.consentOffer)
        #expect(current != offer)
        try await h.session.grantConsent(current, allowingImages: false, reviewingText: false)
        #expect(assistant.calls("grant").count == grants)

        h.session.submit("where do I start")
        #expect(await eventually { h.session.status.state == .ready && h.session.highlight != nil })
        await h.session.settle()
        #expect(h.session.highlight?.isModelProposed == true)
        #expect(h.session.status.modelExplanation == "Start here")
        #expect(assistant.calls("submit") == ["submit:where do I start"])
        #expect(await provider.receivedBodies.count == 1)
        #expect(h.session.remotePhase == .idle)
        #expect(!h.session.remote.isBusy)
        let state = await assistant.coordinator.state
        #expect(state.pendingRequestID == nil)
        #expect(state.inFlightRequestID == nil)
        #expect(h.mutations.isEmpty)
        let timing = try #require(h.session.remote.lastTiming)
        #expect((timing.bodyBytes ?? 0) > 0)
    }

    // MARK: Measurements

    @Test("Timing is kept for the current answer (proposal or failure) and cleared on every change")
    func measurementsFollowTheCurrentAnswer() async throws {
        let (h, _, _) = try harness([.respond(ScriptedRemote.proposal("highlight", element: "e1")),
                                     .fail(.rateLimited),
                                     .respond(ScriptedRemote.proposal("highlight", element: "e1"))])
        await h.start()
        await selectA(h)
        try await h.grantConsent()
        h.session.submit("where do I start")
        #expect(await eventually { h.session.remote.lastTiming != nil })
        // A failure is measured too.
        h.session.submit("help me")
        #expect(h.session.remote.lastTiming == nil, "a new request clears it")
        #expect(await eventually { h.session.status.providerFailure == .rateLimited })
        #expect(h.session.remote.lastTiming != nil)
        // Withdrawal, a model change and Stop each clear it.
        await h.session.revokeConsent()
        #expect(h.session.remote.lastTiming == nil)
        try await h.grantConsent()
        h.session.submit("where do I start")
        #expect(await eventually { h.session.remote.lastTiming != nil })
        await h.session.selectModel(ScriptedRemote.connection, Self.modelB, signedIn: true)
        #expect(h.session.remote.lastTiming == nil)
        #expect(h.session.remote.lastUsage == nil)
    }

    @Test("A late answer never sets or restores timing")
    func lateAnswerNotMeasured() async throws {
        let (h, _, _) = try harness([.respond(ScriptedRemote.proposal("highlight", element: "e1")),
                                     .respondIgnoringCancellation(ScriptedRemote.proposal("highlight", element: "e1"), after: .milliseconds(150))],
                                    repeats: false)
        await h.start()
        await selectA(h)
        try await h.grantConsent()
        h.session.submit("where do I start")
        #expect(await eventually { h.session.remote.lastTiming != nil })
        h.session.submit("help me")
        #expect(h.session.remote.lastTiming == nil)
        #expect(await eventually { h.session.remotePhase == .sending })
        h.session.escape()
        try await Task.sleep(for: .milliseconds(400))
        await h.session.settle()
        #expect(h.session.remote.lastTiming == nil)
        #expect(h.session.remote.lastUsage == nil)
        #expect(h.session.highlight == nil)

        h.session.stop()
        #expect(h.session.remote.lastTiming == nil)
    }
}
