import Foundation
import Testing
@testable import SwoopKit

@Suite("Finished message items must agree with the completed answer")
struct FinishedOutputItemTests {
    private let text = ProposalFixtures.focusSearch

    private func read(_ events: [[String: Any]]) async -> Result<String, ProviderFailure> {
        do throws(ProviderFailure) {
            return .success(try await ResponsesStreamReader.proposalText(from: HTTPFixtures.sse(events)))
        } catch {
            return .failure(error)
        }
    }

    private var completed: [String: Any] { HTTPFixtures.completedEvents(text: text).last! }

    private func done(_ item: [String: Any]) -> [String: Any] { ["type": "response.output_item.done", "item": item] }

    private func message(role: Any? = "assistant", status: Any? = "completed", content: Any? = nil) -> [String: Any] {
        var item: [String: Any] = ["type": "message", "id": "msg_synthetic"]
        if let role { item["role"] = role }
        if let status { item["status"] = status }
        item["content"] = content ?? [["type": "output_text", "text": text]]
        return item
    }

    @Test("A valid finished item with the completed text is accepted; an added item may still be empty")
    func validItems() async {
        #expect(await read([done(message()), completed]) == .success(text))
        #expect(await read([done(message(status: nil)), completed]) == .success(text))
        let added: [String: Any] = ["type": "response.output_item.added",
                                    "item": message(status: "in_progress", content: [] as [Any])]
        #expect(await read([added, done(message()), completed]) == .success(text))
        #expect(await read([done(["type": "reasoning", "summary": [] as [Any]]), done(message()), completed]) == .success(text))
    }

    @Test("Role, status and content of a finished item are validated even when the completed response is valid")
    func malformedItems() async {
        var noRole = message()
        noRole.removeValue(forKey: "role")
        #expect(await read([done(noRole), completed]).failure == .invalidResponse(.missingField))
        #expect(await read([done(message(role: "user")), completed]).failure == .invalidResponse(.unexpectedShape))
        #expect(await read([done(message(role: 1)), completed]).failure == .invalidResponse(.unexpectedShape))
        #expect(await read([done(message(status: "in_progress")), completed]).failure == .invalidResponse(.incomplete))
        #expect(await read([done(message(status: "incomplete")), completed]).failure == .invalidResponse(.incomplete))
        #expect(await read([done(message(status: NSNull())), completed]).failure == .invalidResponse(.unexpectedShape))
        var noContent = message()
        noContent.removeValue(forKey: "content")
        #expect(await read([done(noContent), completed]).failure == .invalidResponse(.missingField))
        #expect(await read([done(message(content: [] as [Any])), completed]).failure == .invalidResponse(.unexpectedShape))
        #expect(await read([done(message(content: "text")), completed]).failure == .invalidResponse(.unexpectedShape))
        #expect(await read([done(message(content: ["part"])), completed]).failure == .invalidResponse(.unexpectedShape))
        #expect(await read([done(message(content: [["type": "output_text"]])), completed]).failure
            == .invalidResponse(.unexpectedShape))
        #expect(await read([done(message(content: [["type": "output_image", "url": "x"]])), completed]).failure
            == .invalidResponse(.unexpectedShape))
    }

    @Test("A refusal, a different text or more than one text in finished items is rejected")
    func contradictingItems() async {
        #expect(await read([done(message(content: [["type": "refusal", "refusal": "no"]])), completed]).failure == .refusal)
        #expect(await read([done(message(content: [["type": "output_text", "text": text], ["type": "refusal", "refusal": "no"]])),
                            completed]).failure == .refusal)
        let other = ProposalFixtures.json(kind: "highlight", element: "e2")
        #expect(await read([done(message(content: [["type": "output_text", "text": other]])), completed]).failure
            == .invalidResponse(.unexpectedShape))
        #expect(await read([done(message(content: [["type": "output_text", "text": text], ["type": "output_text", "text": text]])),
                            completed]).failure == .invalidResponse(.multipleOutputs))
        #expect(await read([done(message()), done(message()), completed]).failure == .invalidResponse(.multipleOutputs))
        // A repeated finished-text event is a second output even when identical.
        #expect(await read([["type": "response.output_text.done", "text": text],
                            ["type": "response.output_text.done", "text": text], completed]).failure
            == .invalidResponse(.multipleOutputs))
        #expect(await read([["type": "response.output_text.done", "text": text], done(message()), completed]) == .success(text))
        // The finished item and the finished text event must also agree with each other.
        #expect(await read([["type": "response.output_text.done", "text": text],
                            done(message(content: [["type": "output_text", "text": other]])), completed]).failure
            == .invalidResponse(.unexpectedShape))
    }
}

@Suite("Consent can be granted atomically against an observed selection and generation")
struct AtomicConsentTests {
    private static let target = "session-1/window-3"

    private func setup() async -> (ProviderCoordinator, ProviderConnection, ModelSelection) {
        let connection = ProviderConnection(kind: .scripted, label: "Test")
        let verified = CapabilityVerification.verified(on: Date(timeIntervalSince1970: 0))
        let selection = ModelSelection(connectionID: connection.id, modelID: ModelID("model-a")!,
                                       capabilities: ModelCapabilities(structuredProposals: verified, imageInput: verified))
        let provider = ScriptedProvider(steps: [])
        let coordinator = ProviderCoordinator(clock: ManualProviderClock()) { _ in provider }
        await coordinator.select(connection, selection)
        return (coordinator, connection, selection)
    }

    @Test("A current pair and generation grant exactly like the existing call")
    func grantsWhenCurrent() async throws {
        let (coordinator, _, selection) = await setup()
        let generation = await coordinator.generation
        // Capabilities are not part of the pair.
        var observed = selection
        observed.capabilities = .unverified
        try await coordinator.grantConsent(targetToken: Self.target, allowsImages: false, expectedSelection: observed,
                                           expectedGeneration: generation)
        let consent = try #require(await coordinator.state.consent)
        #expect(consent.targetToken == Self.target && !consent.allowsImages)
        // Even the first grant starts a generation: offers read before it are stale.
        let granted = await coordinator.generation
        #expect(granted > generation)

        // Same terms again change nothing; the earlier API still works alongside.
        try await coordinator.grantConsent(targetToken: Self.target, allowsImages: false, expectedSelection: selection,
                                           expectedGeneration: granted)
        #expect(await coordinator.state.consent == consent)
        #expect(await coordinator.generation == granted)
        try await coordinator.grantConsent(targetToken: Self.target, allowsImages: true)
        #expect(await coordinator.state.consent?.allowsImages == true)
    }

    @Test("A stale generation or another pair throws superseded and changes nothing")
    func staleIsRejectedBeforeMutation() async throws {
        let (coordinator, connection, selection) = await setup()
        try await coordinator.grantConsent(targetToken: Self.target, allowsImages: false)
        let prepared = try await coordinator.prepare(ProposalFixtures.draft(), targetToken: Self.target)
        let before = await coordinator.state
        let stale = ProviderGeneration(before.generation.value &- 1)

        await #expect(throws: ProviderFailure.superseded) {
            try await coordinator.grantConsent(targetToken: "session-1/window-4", allowsImages: true,
                                               expectedSelection: selection, expectedGeneration: stale)
        }
        let otherModel = ModelSelection(connectionID: connection.id, modelID: ModelID("model-b")!,
                                        capabilities: selection.capabilities)
        await #expect(throws: ProviderFailure.superseded) {
            try await coordinator.grantConsent(targetToken: "session-1/window-4", allowsImages: true,
                                               expectedSelection: otherModel, expectedGeneration: before.generation)
        }
        let otherConnection = ModelSelection(connectionID: ConnectionID(), modelID: selection.modelID,
                                             capabilities: selection.capabilities)
        await #expect(throws: ProviderFailure.superseded) {
            try await coordinator.grantConsent(targetToken: "session-1/window-4", allowsImages: true,
                                               expectedSelection: otherConnection, expectedGeneration: before.generation)
        }
        // Consent, the prepared payload and the generation are untouched.
        #expect(await coordinator.state == before)
        #expect(await coordinator.state.pendingRequestID == prepared.request.id)

        // After a switch, the selection and generation read before it are stale.
        await coordinator.select(connection, otherModel)
        await #expect(throws: ProviderFailure.superseded) {
            try await coordinator.grantConsent(targetToken: Self.target, allowsImages: false,
                                               expectedSelection: selection, expectedGeneration: before.generation)
        }
        #expect(await coordinator.state.consent == nil)

        // Without a selection nothing is granted either.
        await coordinator.select(nil, nil)
        let cleared = await coordinator.generation
        await #expect(throws: ProviderFailure.superseded) {
            try await coordinator.grantConsent(targetToken: Self.target, allowsImages: false,
                                               expectedSelection: selection, expectedGeneration: cleared)
        }
        #expect(await coordinator.state.consent == nil)
    }
}

@Suite("Re-selecting the same pair and cancelled callers")
struct SelectionAndCancellationTests {
    private static let target = "session-1/window-5"
    private static let verified = ModelCapabilities(structuredProposals: .verified(on: Date(timeIntervalSince1970: 0)),
                                                    imageInput: .verified(on: Date(timeIntervalSince1970: 0)))

    @Test("A new label for the same connection and model updates the coordinator and keeps consent and work")
    func relabelKeepsConsent() async throws {
        let connection = ProviderConnection(kind: .scripted, label: "Old")
        let selection = ModelSelection(connectionID: connection.id, modelID: ModelID("model-a")!, capabilities: Self.verified)
        let provider = ScriptedProvider(steps: [.respond(ProposalFixtures.focusSearch)])
        let coordinator = ProviderCoordinator(clock: ManualProviderClock()) { _ in provider }
        await coordinator.select(connection, selection)
        try await coordinator.grantConsent(targetToken: Self.target, allowsImages: false)
        let prepared = try await coordinator.prepare(ProposalFixtures.draft(), targetToken: Self.target)
        let before = await coordinator.state

        var renamed = connection
        renamed.label = "Renamed"
        await coordinator.select(renamed, selection)
        let after = await coordinator.state
        #expect(after.connection?.label == "Renamed")
        #expect(after.generation == before.generation && after.consent == before.consent)
        #expect(after.pendingRequestID == prepared.request.id)
        #expect(try await coordinator.submit(prepared).result.get().action == .focus(elementID: "e1"))

        // Another kind under the same ID is a different connection: the scope ends.
        await coordinator.select(ProviderConnection(id: connection.id, kind: .openAIAPIKey, label: "Renamed"), selection)
        #expect(await coordinator.state.consent == nil)
        #expect(await coordinator.generation > after.generation)
    }

    @Test("Renaming the selected connection, then re-selecting or verifying it, keeps consent and the generation")
    func renameThroughAccounts() async throws {
        let provider = ScriptedProvider(steps: [.respond(ProposalFixtures.focusSearch)], repeatsLastStep: true)
        let accounts = ProviderAccounts(preferences: InMemoryPreferences(), secrets: InMemorySecretStore(),
                                        transport: ScriptedTransport.refusingAll(), clock: ManualProviderClock(),
                                        browser: { _ in false },
                                        callbackListener: { () throws(ProviderFailure) in throw .cancelled },
                                        jwks: StaticKeys(available: []), scripted: provider)
        let scripted = await accounts.addScriptedConnection(label: "Before")
        let model = ScriptedProvider.defaultModels[0].id
        _ = try await accounts.verify(scripted.id, model: model, includeImage: false)
        try #require(await accounts.select(scripted.id, model: model) != nil)
        try await accounts.coordinator.grantConsent(targetToken: Self.target, allowsImages: false)
        let before = await accounts.coordinator.state

        await accounts.rename(scripted.id, to: "Renamed")
        _ = await accounts.select(scripted.id, model: model)
        var state = await accounts.coordinator.state
        #expect(state.connection?.label == "Renamed")
        #expect(state.consent == before.consent && state.generation == before.generation)

        _ = try await accounts.verify(scripted.id, model: model, includeImage: false)
        state = await accounts.coordinator.state
        #expect(state.connection?.label == "Renamed")
        #expect(state.consent == before.consent && state.generation == before.generation)
    }

    @Test("A submit cancelled while the adapter resolver is suspended never calls the adapter")
    func cancelledDuringResolver() async throws {
        let connection = ProviderConnection(kind: .scripted, label: "Test")
        let selection = ModelSelection(connectionID: connection.id, modelID: ModelID("model-a")!, capabilities: Self.verified)
        let provider = ScriptedProvider(steps: [.respond(ProposalFixtures.focusSearch)])
        let gate = ProviderTestGate()
        let coordinator = ProviderCoordinator(clock: ManualProviderClock()) { _ in
            await gate.wait()
            return provider
        }
        await coordinator.select(connection, selection)
        try await coordinator.grantConsent(targetToken: Self.target, allowsImages: false)
        let prepared = try await coordinator.prepare(ProposalFixtures.draft(), targetToken: Self.target)
        let submission = Task { await coordinator.submit(prepared) }
        #expect(await eventually { gate.arrivals == 1 })
        submission.cancel()
        gate.open()
        #expect(!gate.expired)
        let outcome = await submission.value
        #expect(outcome.result.failure == .cancelled)
        #expect(await provider.receivedBodies.isEmpty)
        #expect(await coordinator.state.inFlightRequestID == nil)

        // A task cancelled before it calls submit sends nothing either.
        let early = Task {
            await gate.wait()
            return await coordinator.submit(prepared)
        }
        early.cancel()
        #expect(await early.value.result.failure == .cancelled)
        #expect(await provider.receivedBodies.isEmpty)
    }

    @Test("A capability test from a cancelled caller sends nothing")
    func cancelledVerification() async throws {
        let provider = ScriptedProvider(steps: [.respond(ProposalFixtures.focusSearch)], repeatsLastStep: true)
        let accounts = ProviderAccounts(preferences: InMemoryPreferences(), secrets: InMemorySecretStore(),
                                        transport: ScriptedTransport.refusingAll(), clock: ManualProviderClock(),
                                        browser: { _ in false },
                                        callbackListener: { () throws(ProviderFailure) in throw .cancelled },
                                        jwks: StaticKeys(available: []), scripted: provider)
        let scripted = await accounts.addScriptedConnection()
        let gate = ProviderTestGate()
        gate.open()
        let test = Task { () async -> ProviderFailure? in
            await gate.wait()
            do throws(ProviderFailure) {
                _ = try await accounts.verify(scripted.id, model: ScriptedProvider.defaultModels[0].id, includeImage: true)
                return nil
            } catch {
                return error
            }
        }
        test.cancel()
        #expect(await test.value == .cancelled)
        #expect(await provider.receivedBodies.isEmpty)
    }
}
