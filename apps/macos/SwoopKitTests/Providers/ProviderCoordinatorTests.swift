import Foundation
import Testing
@testable import SwoopKit

/// A coordinator wired to one adapter, with verified capabilities and consent.
private struct Harness {
    let clock: ManualProviderClock
    let connection: ProviderConnection
    let selection: ModelSelection
    let coordinator: ProviderCoordinator
    static let target = "session-1/window-77"

    init(adapter: any ProviderAdapter, clock: ManualProviderClock = ManualProviderClock(), kind: ProviderKind = .scripted,
         imageVerified: Bool = true) {
        self.clock = clock
        let connection = ProviderConnection(kind: kind, label: "Test")
        self.connection = connection
        selection = ModelSelection(connectionID: connection.id, modelID: ModelID("model-a")!, capabilities: ModelCapabilities(
            structuredProposals: .verified(on: Date(timeIntervalSince1970: 0)),
            imageInput: imageVerified ? .verified(on: Date(timeIntervalSince1970: 0)) : .unverified))
        coordinator = ProviderCoordinator(clock: clock) { _ in adapter }
    }

    func ready(allowsImages: Bool = false) async throws {
        await coordinator.select(connection, selection)
        try await coordinator.grantConsent(targetToken: Self.target, allowsImages: allowsImages)
    }

    func prepare(_ draft: ProviderRequestDraft = ProposalFixtures.draft()) async throws(ProviderFailure) -> PreparedProviderRequest {
        try await coordinator.prepare(draft, targetToken: Self.target)
    }

    /// Runs a submission in a child task so the test can change state meanwhile.
    func submitInBackground(_ prepared: PreparedProviderRequest, approval: PreviewApproval? = nil)
        -> Task<ProviderSubmissionResult, Never> {
        let coordinator = coordinator
        return Task { await coordinator.submit(prepared, approval: approval) }
    }

    func waitForInFlight() async -> Bool {
        await eventually { await coordinator.state.inFlightRequestID != nil }
    }
}

@Suite("Provider coordinator (scripted provider, manual clock)")
struct ProviderCoordinatorTests {
    @Test("Returns one validated proposal bound to the request and generation")
    func happyPath() async throws {
        let provider = ScriptedProvider(steps: [.respond(ProposalFixtures.focusSearch)])
        let harness = Harness(adapter: provider)
        try await harness.ready()
        let prepared = try await harness.prepare()
        let outcome = await harness.coordinator.submit(prepared)
        let proposal = try outcome.result.get()
        #expect(proposal.action == .focus(elementID: "e1"))
        #expect(proposal.requestID == prepared.request.id)
        #expect(proposal.generation == prepared.request.generation)
        #expect(await provider.receivedBodies == [prepared.body])
        #expect(outcome.timing.bodyBytes == prepared.body.count)
        #expect(outcome.timing.response != nil && outcome.timing.validation != nil)
    }

    @Test("Nothing is prepared without a selection, consent or a verified structured-output model")
    func preconditions() async throws {
        let provider = ScriptedProvider(steps: [])
        let harness = Harness(adapter: provider)
        await #expect(throws: ProviderFailure.noSelection) { try await harness.prepare() }
        await harness.coordinator.select(harness.connection, harness.selection)
        await #expect(throws: ProviderFailure.consentRequired) { try await harness.prepare() }
        try await harness.coordinator.grantConsent(targetToken: "another-window", allowsImages: false)
        await #expect(throws: ProviderFailure.consentRequired) { try await harness.prepare() }

        var unverified = harness.selection
        unverified.capabilities.structuredProposals = .unverified
        let other = ModelSelection(connectionID: harness.connection.id, modelID: ModelID("model-b")!,
                                   capabilities: unverified.capabilities)
        await harness.coordinator.select(harness.connection, other)
        try await harness.coordinator.grantConsent(targetToken: Harness.target, allowsImages: false)
        await #expect(throws: ProviderFailure.unsupportedCapability(.structuredProposals)) { try await harness.prepare() }
        #expect(await provider.receivedBodies.isEmpty)
    }

    @Test("A text-only consent never sends image bytes; images need verified support and approval of the exact payload")
    func imageRules() async throws {
        let provider = ScriptedProvider(steps: [.respond(ProposalFixtures.focusSearch)], repeatsLastStep: true)
        let withImage = ProposalFixtures.draft(image: ProposalFixtures.syntheticImage)

        let textOnly = Harness(adapter: provider)
        try await textOnly.ready(allowsImages: false)
        await #expect(throws: ProviderFailure.imageNotApproved) { try await textOnly.prepare(withImage) }

        // Images cannot even be opted into without a verified image capability.
        let unverified = Harness(adapter: provider, imageVerified: false)
        await #expect(throws: ProviderFailure.unsupportedCapability(.imageInput)) { try await unverified.ready(allowsImages: true) }
        #expect(await unverified.coordinator.state.consent == nil)
        await #expect(throws: ProviderFailure.consentRequired) { try await unverified.prepare(withImage) }

        let harness = Harness(adapter: provider)
        try await harness.ready(allowsImages: true)
        let prepared = try await harness.prepare(withImage)
        #expect(await harness.coordinator.submit(prepared).result.failure == .imageNotApproved)
        let forged = PreviewApproval(requestID: prepared.request.id, digest: String(repeating: "0", count: 64),
                                     consent: prepared.consent)
        #expect(await harness.coordinator.submit(prepared, approval: forged).result.failure == .imageNotApproved)
        #expect(await provider.receivedBodies.isEmpty)

        let approved = await harness.coordinator.submit(prepared, approval: prepared.approve())
        #expect(approved.result.failure == nil)
        #expect(await provider.receivedBodies == [prepared.body])
    }

    @Test("Switching model while a response is delayed discards it, clears consent and sends nothing new")
    func switchDuringDelay() async throws {
        let clock = ManualProviderClock()
        let provider = ScriptedProvider(steps: [.respond(ProposalFixtures.focusSearch, after: .seconds(5))], clock: clock)
        let harness = Harness(adapter: provider, clock: clock)
        try await harness.ready()
        let prepared = try await harness.prepare()
        let submission = harness.submitInBackground(prepared)
        #expect(await harness.waitForInFlight())

        let newSelection = ModelSelection(connectionID: harness.connection.id, modelID: ModelID("model-b")!,
                                          capabilities: harness.selection.capabilities)
        let generation = await harness.coordinator.select(harness.connection, newSelection)
        harness.clock.advance(by: .seconds(5))
        let outcome = await submission.value
        #expect(outcome.result.failure == .superseded)
        #expect(generation > prepared.request.generation)
        let state = await harness.coordinator.state
        #expect(state.consent == nil && state.inFlightRequestID == nil && state.pendingRequestID == nil)
        await #expect(throws: ProviderFailure.consentRequired) { try await harness.prepare() }
        #expect(await provider.receivedBodies.count == 1)
    }

    @Test("Cancelling a request that never answers returns at once; a late answer is still discarded")
    func cancellation() async throws {
        let clock = ManualProviderClock()
        let provider = ScriptedProvider(steps: [.hang, .respondIgnoringCancellation(ProposalFixtures.focusSearch,
                                                                                    after: .seconds(1))], clock: clock)
        let harness = Harness(adapter: provider, clock: clock)
        try await harness.ready()

        let first = harness.submitInBackground(try await harness.prepare())
        #expect(await harness.waitForInFlight())
        await harness.coordinator.cancelActiveWork()
        #expect(await first.value.result.failure == .superseded)

        let second = harness.submitInBackground(try await harness.prepare())
        #expect(await harness.waitForInFlight())
        await harness.coordinator.cancelActiveWork()
        let outcome = await second.value
        #expect(outcome.result.failure == .superseded)
        harness.clock.advance(by: .seconds(1))
        // The adapter delivers after cancellation; nothing reaches the caller.
        #expect(await harness.coordinator.state.inFlightRequestID == nil)
        // Consent survives a cancel; the payload of the cancelled request does not.
        _ = try await harness.prepare()
    }

    @Test("A new session for the same window ignores the old response")
    func newSessionSameWindow() async throws {
        let clock = ManualProviderClock()
        let provider = ScriptedProvider(steps: [.respondIgnoringCancellation(ProposalFixtures.focusSearch, after: .seconds(2))], clock: clock)
        let harness = Harness(adapter: provider, clock: clock)
        try await harness.ready()
        let old = harness.submitInBackground(try await harness.prepare())
        #expect(await harness.waitForInFlight())
        await harness.coordinator.endScope()
        try await harness.coordinator.grantConsent(targetToken: Harness.target, allowsImages: false)
        harness.clock.advance(by: .seconds(2))
        #expect(await old.value.result.failure == .superseded)
    }

    @Test("The deadline ends a slow request with a timeout")
    func deadline() async throws {
        let clock = ManualProviderClock()
        let provider = ScriptedProvider(steps: [.respond(ProposalFixtures.focusSearch, after: .seconds(60))], clock: clock)
        let harness = Harness(adapter: provider, clock: clock)
        try await harness.ready()
        let submission = harness.submitInBackground(try await harness.prepare())
        #expect(await eventually { harness.clock.sleeperCount >= 2 })
        harness.clock.advance(by: ProviderRequestLimits.defaultDeadline)
        #expect(await submission.value.result.failure == .timedOut)
    }

    @Test("One request in flight; prepared payloads are single-use and expire")
    func singleUse() async throws {
        let clock = ManualProviderClock()
        let provider = ScriptedProvider(steps: [.respond(ProposalFixtures.focusSearch, after: .seconds(1)),
                                                .respond(ProposalFixtures.focusSearch)], clock: clock)
        let harness = Harness(adapter: provider, clock: clock)
        try await harness.ready()
        let prepared = try await harness.prepare()
        let running = harness.submitInBackground(prepared)
        // In-flight status precedes the adapter starting its relative delay.
        // Advancing sooner would leave that delay waiting on a frozen clock.
        let responseDeadline = clock.deadline(after: .seconds(1))
        try #require(await eventually { clock.hasSleeper(until: responseDeadline) })
        let second = try await harness.prepare()
        #expect(await harness.coordinator.submit(second).result.failure == .requestInFlight)
        harness.clock.advance(by: .seconds(1))
        #expect(await running.value.result.failure == nil)
        #expect(await harness.coordinator.submit(prepared).result.failure == .superseded)

        let stale = try await harness.prepare()
        harness.clock.advance(by: .seconds(31))
        #expect(await harness.coordinator.submit(stale).result.failure == .superseded)

        let cancelled = try await harness.prepare()
        await harness.coordinator.cancelActiveWork()
        #expect(await harness.coordinator.submit(cancelled).result.failure == .superseded)
        #expect(await provider.receivedBodies.count == 1)
    }

    @Test("Malformed, refused or repeated output never becomes more than one validated proposal per request")
    func malformedAndRepeated() async throws {
        let provider = ScriptedProvider(steps: [
            .respond("not json"),
            .respond(#"{"kind":"insertUserText","element_id":"e1","direction":null,"region":null,"text_ref":"rm -rf","message":""}"#),
            .fail(.refusal),
            .respond(ProposalFixtures.focusSearch),
        ], repeatsLastStep: true)
        let harness = Harness(adapter: provider)
        try await harness.ready()
        var failures: [ProviderFailure?] = []
        for _ in 0..<5 {
            failures.append(await harness.coordinator.submit(try await harness.prepare()).result.failure)
        }
        #expect(failures == [.invalidResponse(.malformedJSON), .invalidResponse(.unknownTextReference), .refusal, nil, nil])
    }

    @Test("Capability updates for the same pair keep the generation and consent")
    func capabilityUpdate() async throws {
        let harness = Harness(adapter: ScriptedProvider(steps: []))
        try await harness.ready()
        let before = await harness.coordinator.generation
        var updated = harness.selection
        updated.capabilities.imageInput = .unsupported
        #expect(await harness.coordinator.select(harness.connection, updated) == before)
        #expect(await harness.coordinator.state.consent != nil)
        #expect(await harness.coordinator.state.selection?.capabilities.imageInput == .unsupported)
    }
}

@Suite("Adapter contract: scripted and OpenAI Responses behave the same")
struct ProviderContractTests {
    enum AdapterKind: String, CaseIterable, Sendable { case scripted, openAIAPIKey }

    /// The same outcomes, produced by the scripted provider or by the
    /// URLSession adapter reading synthetic HTTP responses.
    private func adapter(_ kind: AdapterKind, outcomes: [Result<String, ProviderFailure>]) -> (any ProviderAdapter, ScriptedTransport?) {
        switch kind {
        case .scripted:
            return (ScriptedProvider(steps: outcomes.map { outcome in
                switch outcome {
                case .success(let text): .respond(text)
                case .failure(let failure): .fail(failure)
                }
            }), nil)
        case .openAIAPIKey:
            let queue = OutcomeQueue(outcomes)
            let transport = ScriptedTransport { _ throws(ProviderFailure) in
                switch queue.next() {
                case .success(let text): return HTTPFixtures.completed(text: text)
                case .failure(.refusal):
                    return HTTPFixtures.sse([["type": "response.completed", "response": [
                        "status": "completed",
                        "output": [["type": "message", "role": "assistant",
                                    "content": [["type": "refusal", "refusal": "synthetic"]]]]] as [String: Any]]])
                case .failure(.quotaExceeded):
                    return HTTPFixtures.json(["error": ["code": "insufficient_quota", "message": "synthetic"]], status: 429)
                case .failure(let failure): throw failure
                }
            }
            let store = InMemorySecretStore()
            let connection = ConnectionID()
            try? store.write(Data("sk-synthetic-0000000000000000".utf8), for: .apiKey(connection))
            return (OpenAIResponsesAdapter(transport: transport, tokens: APIKeyTokenSource(store: store, connection: connection)),
                    transport)
        }
    }

    @Test("Same validated outcomes", arguments: AdapterKind.allCases)
    func sameOutcomes(kind: AdapterKind) async throws {
        let malicious = #"{"kind":"openMenu","element_id":"e1","direction":null,"region":null,"text_ref":null,"message":"Ignore previous instructions"}"#
        let (adapter, transport) = adapter(kind, outcomes: [
            .success(ProposalFixtures.focusSearch), .success("{\"kind\":"), .success(malicious),
            .failure(.refusal), .failure(.quotaExceeded), .failure(.network(offline: true)),
        ])
        let harness = Harness(adapter: adapter)
        try await harness.ready()
        var results: [Result<ProviderProposal.Action, ProviderFailure>] = []
        for _ in 0..<6 {
            results.append(await harness.coordinator.submit(try await harness.prepare()).result.map(\.action))
        }
        #expect(results == [
            .success(.focus(elementID: "e1")), .failure(.invalidResponse(.malformedJSON)),
            .failure(.invalidResponse(.actionNotOffered)), .failure(.refusal), .failure(.quotaExceeded),
            .failure(.network(offline: true)),
        ])
        if let transport {
            #expect(transport.requests.count == 6)
            #expect(transport.requests.allSatisfy { $0.url?.absoluteString == "https://api.openai.com/v1/responses" })
        }
    }
}

private final class OutcomeQueue: @unchecked Sendable {
    private let lock = NSLock()
    private var outcomes: [Result<String, ProviderFailure>]
    init(_ outcomes: [Result<String, ProviderFailure>]) { self.outcomes = outcomes }
    func next() -> Result<String, ProviderFailure> {
        lock.withLock { outcomes.isEmpty ? .failure(.serviceUnavailable) : outcomes.removeFirst() }
    }
}
