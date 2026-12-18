import Foundation
import os
import Security
import Testing
@testable import SwoopKit

// Regression tests for consent binding, credential invalidation, tracked
// sign-in and refresh, keychain failures, strict deadlines, bounded transport
// bodies, completed-response validation and workspace isolation. Everything is
// synthetic: no network, no real keychain, no real listener.

/// Opens once. Waiters ignore cancellation on purpose, like a response that is
/// already on its way when the user cancels. Every wait is bounded: after
/// ``failsafe`` the gate opens by itself and records it in ``expired``, so a
/// broken test fails instead of hanging.
final class ProviderTestGate: Sendable {
    static let failsafe: Duration = .seconds(5)

    private struct State {
        var isOpen = false
        var expired = false
        var arrivals = 0
        var waiters: [CheckedContinuation<Void, Never>] = []
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    var arrivals: Int { state.withLock { $0.arrivals } }
    /// True if a waiter was released by the fail-safe rather than by ``open()``.
    var expired: Bool { state.withLock { $0.expired } }

    func wait() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let proceed = state.withLock { state -> Bool in
                state.arrivals += 1
                if state.isOpen { return true }
                state.waiters.append(continuation)
                return false
            }
            if proceed {
                continuation.resume()
            } else {
                Task.detached { [self] in
                    try? await Task.sleep(for: Self.failsafe)
                    release(expired: true)
                }
            }
        }
    }

    func open() { release(expired: false) }

    private func release(expired: Bool) {
        let waiters = state.withLock { state -> [CheckedContinuation<Void, Never>] in
            if expired, !state.waiters.isEmpty { state.expired = true }
            state.isOpen = true
            defer { state.waiters = [] }
            return state.waiters
        }
        for waiter in waiters { waiter.resume() }
    }
}

/// An in-memory store whose reads, writes or deletes fail on request, like a
/// locked or misbehaving keychain.
final class FailingSecretStore: SecretStore {
    enum Item: String, Sendable { case apiKey = "api-key", planTokens = "plan-tokens", planRegistration = "plan-registration" }

    private struct Failures {
        var reads: Set<Item> = []
        var writes: Set<Item> = []
        var deletes: Set<Item> = []
        var onWrite: (@Sendable (SecretKey) -> Void)?
    }

    let base = InMemorySecretStore()
    private let failures = OSAllocatedUnfairLock(initialState: Failures())
    static let interactionNotAllowed: OSStatus = -25308

    func failReads(_ items: Set<Item>) { failures.withLock { $0.reads = items } }
    func failWrites(_ items: Set<Item>) { failures.withLock { $0.writes = items } }
    func failDeletes(_ items: Set<Item>) { failures.withLock { $0.deletes = items } }
    func onWrite(_ hook: @escaping @Sendable (SecretKey) -> Void) { failures.withLock { $0.onWrite = hook } }

    private func item(_ key: SecretKey) -> Item? {
        [Item.apiKey, .planTokens, .planRegistration].first { key.account.hasSuffix(".\($0.rawValue)") }
    }

    func read(_ key: SecretKey) throws(SecretStoreError) -> Data? {
        if let item = item(key), failures.withLock({ $0.reads.contains(item) }) { throw .keychain(Self.interactionNotAllowed) }
        return try base.read(key)
    }

    func write(_ data: Data, for key: SecretKey) throws(SecretStoreError) {
        let (fails, hook) = failures.withLock { state in (item(key).map(state.writes.contains) ?? false, state.onWrite) }
        hook?(key)
        if fails { throw .keychain(Self.interactionNotAllowed) }
        try base.write(data, for: key)
    }

    func delete(_ key: SecretKey) throws(SecretStoreError) {
        if let item = item(key), failures.withLock({ $0.deletes.contains(item) }) { throw .keychain(Self.interactionNotAllowed) }
        try base.delete(key)
    }
}

private func queryItems(of url: URL) -> [String: String] {
    Dictionary((URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []).map { ($0.name, $0.value ?? "") },
               uniquingKeysWith: { first, _ in first })
}

private func formFields(_ request: URLRequest) -> [String: String] {
    FakeAuthorizationServer.form(request.httpBody ?? Data())
}

private let hostID = "urn:uuid:3f1c4b8e-0000-4000-8000-000000000002"
private let syntheticKey = "sk-synthetic-ABCDEFGHIJKLMNOP0123456789"
private let replacementKey = "sk-synthetic-ZYXWVUTSRQPONMLK9876543210"

private func makeAccounts(store: any SecretStore, preferences: InMemoryPreferences = InMemoryPreferences(),
                          transport: ScriptedTransport, clock: ManualProviderClock = ManualProviderClock(),
                          now: @escaping @Sendable () -> Date = Date.init,
                          browser: @escaping BrowserOpener = { _ in false },
                          listener: @escaping CallbackListenerFactory = { () throws(ProviderFailure) in throw .cancelled },
                          jwks: any JSONWebKeySource = StaticKeys(available: []),
                          scripted: ScriptedProvider? = nil) -> ProviderAccounts {
    ProviderAccounts(preferences: preferences, secrets: store, transport: transport, clock: clock, now: now,
                     browser: browser, callbackListener: listener, jwks: jwks, scripted: scripted)
}

/// Stores a signed-in plan session directly, as a completed sign-in would.
private func storePlanSession(_ store: any SecretStore, connection: ConnectionID, clientID: String = "oaiapp_synthetic_client",
                              expiresAt: Date, accessToken: String = "plan-access", refreshToken: String? = "refresh-0") throws {
    let registration = PlanRegistration(clientID: clientID, subject: "user-synthetic-1", email: nil, hostID: hostID)
    try store.write(try JSONEncoder().encode(registration), for: .planRegistration(connection))
    let tokens = PlanTokenSet(accessToken: SecretToken(accessToken), refreshToken: refreshToken.map(SecretToken.init),
                              idToken: nil, expiresAt: expiresAt, scopes: Set(PlanConstants.scopes), savedAt: expiresAt)
    try store.write(try tokens.encoded(), for: .planTokens(connection))
}

private func failure<T>(_ operation: () async throws(ProviderFailure) -> T) async -> ProviderFailure? {
    do throws(ProviderFailure) {
        _ = try await operation()
        return nil
    } catch {
        return error
    }
}

// MARK: - Coordinator: consent, capabilities and deadlines

@Suite("Coordinator binds work to the complete consent grant and strict deadlines")
struct CoordinatorConsentBindingTests {
    let target = "session-1/window-77"

    private func setUp(_ provider: ScriptedProvider, clock: ManualProviderClock = ManualProviderClock(),
                       resolver: ProviderCoordinator.AdapterResolver? = nil)
        -> (ProviderCoordinator, ProviderConnection, ModelSelection) {
        let connection = ProviderConnection(kind: .scripted, label: "Test")
        let selection = ModelSelection(connectionID: connection.id, modelID: ModelID("model-a")!, capabilities: ModelCapabilities(
            structuredProposals: .verified(on: Date(timeIntervalSince1970: 0)), imageInput: .verified(on: Date(timeIntervalSince1970: 0))))
        let coordinator = ProviderCoordinator(clock: clock, adapter: resolver ?? { _ in provider })
        return (coordinator, connection, selection)
    }

    @Test("Changing the consent terms drops the prepared payload and cancels the running request; the same terms keep them")
    func consentChangeRevokesWork() async throws {
        let clock = ManualProviderClock()
        let provider = ScriptedProvider(steps: [
            .respond(ProposalFixtures.focusSearch),
            .respondIgnoringCancellation(ProposalFixtures.focusSearch, after: .seconds(2)),
        ], clock: clock)
        let (coordinator, connection, selection) = setUp(provider, clock: clock)
        await coordinator.select(connection, selection)
        try await coordinator.grantConsent(targetToken: target, allowsImages: false)

        // Re-granting identical terms is not a change.
        let kept = try await coordinator.prepare(ProposalFixtures.draft(), targetToken: target)
        try await coordinator.grantConsent(targetToken: target, allowsImages: false)
        #expect(await coordinator.submit(kept).result.failure == nil)

        // Opting into images changes the terms: the text payload prepared before is dropped.
        let prepared = try await coordinator.prepare(ProposalFixtures.draft(), targetToken: target)
        try await coordinator.grantConsent(targetToken: target, allowsImages: true)
        #expect(await coordinator.state.pendingRequestID == nil)
        #expect(await coordinator.submit(prepared).result.failure == .superseded)

        // Moving consent to another target cancels a request that is already running.
        let running = try await coordinator.prepare(ProposalFixtures.draft(), targetToken: target)
        let submission = Task { await coordinator.submit(running) }
        // The coordinator marks the request in flight before the adapter receives it.
        // Wait for the scripted response delay so revocation tests a started send.
        let responseDeadline = clock.deadline(after: .seconds(2))
        try #require(await eventually { clock.hasSleeper(until: responseDeadline) })
        try await coordinator.grantConsent(targetToken: "session-1/window-78", allowsImages: true)
        #expect(await submission.value.result.failure == .superseded)
        clock.advance(by: .seconds(2))
        #expect(await coordinator.state.inFlightRequestID == nil)
        #expect(await provider.receivedBodies.count == 2)
    }

    @Test("An image approval is bound to the consent grant, target and image opt-in it was made under")
    func approvalBindsConsent() async throws {
        let provider = ScriptedProvider(steps: [.respond(ProposalFixtures.focusSearch)])
        let (coordinator, connection, selection) = setUp(provider)
        await coordinator.select(connection, selection)
        try await coordinator.grantConsent(targetToken: target, allowsImages: true)
        let prepared = try await coordinator.prepare(ProposalFixtures.draft(image: ProposalFixtures.syntheticImage),
                                                     targetToken: target)
        #expect(prepared.consent.targetToken == target && prepared.consent.allowsImages)
        let approval = prepared.approve()
        #expect(approval.consent == prepared.consent)

        // Same request, same bytes, but a grant with equal terms made elsewhere is not this grant.
        let otherGrant = ConsentScope(selection: selection, targetToken: target, allowsImages: true)
        let forged = PreviewApproval(requestID: prepared.request.id, digest: prepared.digest, consent: otherGrant)
        #expect(await coordinator.submit(prepared, approval: forged).result.failure == .imageNotApproved)
        // Withdrawing the image opt-in invalidates the approved payload.
        try await coordinator.grantConsent(targetToken: target, allowsImages: false)
        #expect(await coordinator.submit(prepared, approval: approval).result.failure == .superseded)
        #expect(await provider.receivedBodies.isEmpty)
    }

    @Test("A changed target or withdrawn image consent stops a send during adapter resolution",
          arguments: [false, true])
    func imageConsentDuringResolution(changeTarget: Bool) async throws {
        let gate = ProviderTestGate()
        defer { gate.open() }
        let provider = ScriptedProvider(steps: [.respond(ProposalFixtures.focusSearch)])
        let (coordinator, connection, selection) = setUp(provider, resolver: { _ in
            await gate.wait()
            return provider
        })
        await coordinator.select(connection, selection)
        try await coordinator.grantConsent(targetToken: target, allowsImages: true)
        let image = try await coordinator.prepare(ProposalFixtures.draft(image: ProposalFixtures.syntheticImage),
                                                  targetToken: target)
        let approval = image.approve()
        let submission = Task { await coordinator.submit(image, approval: approval) }
        try #require(await eventually { gate.arrivals == 1 })
        try await coordinator.grantConsent(targetToken: changeTarget ? "session-1/window-78" : target,
                                           allowsImages: changeTarget)
        // The resolver ignores cancellation. The caller must still finish
        // without waiting for it to respond.
        #expect(await submission.value.result.failure == .superseded)
        gate.open()
        #expect(!gate.expired)
        #expect(await provider.receivedBodies.isEmpty)
    }

    @Test("Capabilities are checked again before transmit, also after the adapter resolver suspends")
    func capabilitiesRecheckedBeforeTransmit() async throws {
        let provider = ScriptedProvider(steps: [.respond(ProposalFixtures.focusSearch)], repeatsLastStep: true)
        let (coordinator, connection, selection) = setUp(provider)
        await coordinator.select(connection, selection)
        try await coordinator.grantConsent(targetToken: target, allowsImages: true)

        // Image support withdrawn after preparation: the image payload is never sent.
        let withImage = try await coordinator.prepare(ProposalFixtures.draft(image: ProposalFixtures.syntheticImage),
                                                      targetToken: target)
        var noImages = selection
        noImages.capabilities.imageInput = .unsupported
        await coordinator.select(connection, noImages)
        #expect(await coordinator.submit(withImage, approval: withImage.approve()).result.failure != nil)

        // Structured output withdrawn while the resolver is suspended.
        let gate = ProviderTestGate()
        let (gated, gatedConnection, gatedSelection) = setUp(provider, resolver: { _ in
            await gate.wait()
            return provider
        })
        await gated.select(gatedConnection, gatedSelection)
        try await gated.grantConsent(targetToken: target, allowsImages: false)
        let text = try await gated.prepare(ProposalFixtures.draft(), targetToken: target)
        let submission = Task { await gated.submit(text) }
        #expect(await eventually { gate.arrivals == 1 })
        var unverified = gatedSelection
        unverified.capabilities.structuredProposals = .unsupported
        await gated.select(gatedConnection, unverified)
        gate.open()
        #expect(!gate.expired)
        #expect(await submission.value.result.failure != nil)
        #expect(await provider.receivedBodies.isEmpty)
    }

    @Test("A prepared payload expires at its deadline, not only after it")
    func approvalExpiresAtDeadline() async throws {
        let clock = ManualProviderClock()
        let provider = ScriptedProvider(steps: [.respond(ProposalFixtures.focusSearch)])
        let (coordinator, connection, selection) = setUp(provider, clock: clock)
        await coordinator.select(connection, selection)
        try await coordinator.grantConsent(targetToken: target, allowsImages: false)
        let prepared = try await coordinator.prepare(ProposalFixtures.draft(), targetToken: target)
        clock.advance(by: .seconds(30))
        #expect(await coordinator.submit(prepared).result.failure == .superseded)
        #expect(await provider.receivedBodies.isEmpty)
    }

    @Test("An answer returned at the transfer deadline is a timeout, whichever task wins the race", arguments: 0..<8)
    func answerAtDeadlineTimesOut(_ run: Int) async throws {
        let clock = ManualProviderClock()
        let provider = ScriptedProvider(steps: [.respond(ProposalFixtures.focusSearch, after: ProviderRequestLimits.defaultDeadline)],
                                        clock: clock)
        let (coordinator, connection, selection) = setUp(provider, clock: clock)
        await coordinator.select(connection, selection)
        try await coordinator.grantConsent(targetToken: target, allowsImages: false)
        let submission = Task { await coordinator.submit(try! await coordinator.prepare(ProposalFixtures.draft(), targetToken: target)) }
        #expect(await eventually { clock.sleeperCount >= 2 })
        clock.advance(by: ProviderRequestLimits.defaultDeadline)
        #expect(await submission.value.result.failure == .timedOut)
    }

    @Test("The race rechecks the monotonic deadline when the adapter returns")
    func raceRechecksDeadline() async {
        /// Answers only once the clock has reached the deadline, before the timer task can run.
        struct LateAdapter: ProviderAdapter {
            let clock: ManualProviderClock
            func complete(body: Data) async throws(ProviderFailure) -> String {
                clock.advance(by: .seconds(5))
                return ProposalFixtures.focusSearch
            }
            func listModels() async throws(ProviderFailure) -> [ModelInfo] { [] }
        }
        let clock = ManualProviderClock()
        let deadline = clock.deadline(after: .seconds(5))
        let result = await ProviderCoordinator.race(adapter: LateAdapter(clock: clock), body: Data(), clock: clock,
                                                    deadline: deadline)
        #expect(result.failure == .timedOut)
    }
}

// MARK: - Accounts: credential changes and capability tests

@Suite("Credential changes invalidate first and discard late results")
struct CredentialInvalidationTests {
    private func gatedTransport(_ gate: ProviderTestGate, gatePath: String = "responses") -> ScriptedTransport {
        ScriptedTransport { request throws(ProviderFailure) in
            // The authorization server (revocation at sign-out) is never gated.
            if request.url?.host() == "auth.openai.com" { return HTTPFixtures.response(status: 200, body: Data()) }
            if request.url?.lastPathComponent == "models" {
                if gatePath == "models" { await gate.wait() }
                return HTTPFixtures.json(["data": [["id": "gpt-synthetic"]]])
            }
            if gatePath == "responses" { await gate.wait() }
            return HTTPFixtures.completed(text: ProposalFixtures.focusSearch)
        }
    }

    @Test("Replacing an API key invalidates before writing, clears capabilities and consent")
    func replaceInvalidatesFirst() async throws {
        let store = FailingSecretStore()
        let preferences = InMemoryPreferences()
        let gate = ProviderTestGate()
        gate.open()
        #expect(!gate.expired)
        let accounts = makeAccounts(store: store, preferences: preferences, transport: gatedTransport(gate))
        let key = try await accounts.addAPIKeyConnection(label: "Key", apiKey: syntheticKey)
        let model = ModelID("gpt-synthetic")!
        _ = try await accounts.verify(key.id, model: model, includeImage: false)
        await accounts.select(key.id, model: model)
        try await accounts.coordinator.grantConsent(targetToken: "t", allowsImages: false)
        _ = try await accounts.coordinator.prepare(ProposalFixtures.draft(), targetToken: "t")
        let before = await accounts.coordinator.generation

        // When the new key is written, the old key's verification must already be gone.
        let seenAtWrite = OSAllocatedUnfairLock<String?>(initialState: nil)
        store.onWrite { key in
            if key.account.hasSuffix(".api-key") { seenAtWrite.withLock { $0 = preferences.json } }
        }
        try await accounts.replaceAPIKey(key.id, apiKey: replacementKey)
        let atWrite = try #require(seenAtWrite.withLock { $0 })
        let stored = try JSONDecoder().decode(ProviderPreferences.self, from: Data(atWrite.utf8))
        #expect(stored.verifiedModels.isEmpty)
        #expect(stored.selection?.capabilities == .unverified)

        let state = await accounts.coordinator.state
        #expect(state.generation > before && state.consent == nil && state.pendingRequestID == nil)
        #expect(state.selection?.capabilities == .unverified)
        #expect(await accounts.snapshot.selection?.capabilities == .unverified)
        #expect(await accounts.select(key.id, model: model)?.capabilities == .unverified)
        #expect(try store.read(.apiKey(key.id)) == Data(replacementKey.utf8))
    }

    @Test("A text answer that arrives after a key replacement records nothing and never starts the image step")
    func lateTextAfterReplacement() async throws {
        let gate = ProviderTestGate()
        let transport = gatedTransport(gate)
        let accounts = makeAccounts(store: InMemorySecretStore(), transport: transport)
        let key = try await accounts.addAPIKeyConnection(label: "Key", apiKey: syntheticKey)
        let model = ModelID("gpt-synthetic")!
        let verification = Task { await failure { () throws(ProviderFailure) in
            try await accounts.verify(key.id, model: model, includeImage: true)
        } }
        #expect(await eventually { gate.arrivals == 1 })
        try await accounts.replaceAPIKey(key.id, apiKey: replacementKey)
        #expect(await verification.value == .cancelled)
        gate.open()
        #expect(!gate.expired)
        try await Task.sleep(nanoseconds: 20_000_000)
        #expect(transport.requests.count == 1)
        #expect(transport.requests[0].value(forHTTPHeaderField: "Authorization") == "Bearer \(syntheticKey)")
        #expect(await accounts.select(key.id, model: model)?.capabilities == .unverified)
    }

    enum Interruption: String, CaseIterable, Sendable { case signOut, remove, switchSelection }

    @Test("Signing out, removing or switching the selection stops a running test before its image step",
          arguments: Interruption.allCases)
    func interruptionsStopVerification(_ interruption: Interruption) async throws {
        let gate = ProviderTestGate()
        let transport = gatedTransport(gate)
        let store = InMemorySecretStore()
        let accounts = makeAccounts(store: store, transport: transport)
        let plan = await accounts.addPlanConnection(label: "Plan")
        try storePlanSession(store, connection: plan.id, expiresAt: Date().addingTimeInterval(3_600))
        let model = ModelID("gpt-synthetic")!
        let verification = Task { await failure { () throws(ProviderFailure) in
            try await accounts.verify(plan.id, model: model, includeImage: true)
        } }
        #expect(await eventually { gate.arrivals == 1 })
        switch interruption {
        case .signOut: _ = await accounts.signOut(plan.id)
        case .remove: await accounts.remove(plan.id)
        case .switchSelection:
            let other = await accounts.addScriptedConnection()
            await accounts.select(other.id, model: ScriptedProvider.defaultModels[0].id)
        }
        #expect(await verification.value == .cancelled)
        gate.open()
        #expect(!gate.expired)
        try await Task.sleep(nanoseconds: 20_000_000)
        #expect(transport.requests.filter { $0.url?.lastPathComponent == "responses" }.count == 1)
        if interruption == .switchSelection {
            #expect(await accounts.select(plan.id, model: model)?.capabilities == .unverified)
        }
    }

    @Test("A model list that arrives after the credential changed is discarded")
    func lateModelList() async throws {
        let gate = ProviderTestGate()
        let accounts = makeAccounts(store: InMemorySecretStore(), transport: gatedTransport(gate, gatePath: "models"))
        let key = try await accounts.addAPIKeyConnection(label: "Key", apiKey: syntheticKey)
        let listing = Task { await failure { () throws(ProviderFailure) in try await accounts.listModels(key.id) } }
        #expect(await eventually { gate.arrivals == 1 })
        try await accounts.replaceAPIKey(key.id, apiKey: replacementKey)
        #expect(await listing.value == .cancelled)
        gate.open()
        #expect(!gate.expired)
    }

    @Test("Model discovery stops at its deadline even when the transport is stalled")
    func modelListDeadline() async throws {
        let gate = ProviderTestGate()
        let clock = ManualProviderClock()
        let accounts = makeAccounts(store: InMemorySecretStore(), transport: gatedTransport(gate, gatePath: "models"), clock: clock)
        let key = try await accounts.addAPIKeyConnection(label: "Key", apiKey: syntheticKey)
        let listing = Task { await failure { () throws(ProviderFailure) in try await accounts.listModels(key.id) } }
        #expect(await eventually { gate.arrivals == 1 })
        clock.advance(by: .seconds(30))
        #expect(await listing.value == .timedOut)
        gate.open()
        #expect(!gate.expired)
    }
}

// MARK: - Accounts: capability results

@Suite("Capability results never outlive what they describe")
struct CapabilityCorrectionTests {
    @Test("model_not_found during a test replaces an earlier verified result before the failure is reported")
    func modelNotFoundClearsVerification() async throws {
        let found = OSAllocatedUnfairLock(initialState: true)
        let transport = ScriptedTransport { _ throws(ProviderFailure) in
            found.withLock { $0 }
                ? HTTPFixtures.completed(text: ProposalFixtures.focusSearch)
                : HTTPFixtures.json(["error": ["code": "model_not_found", "message": "synthetic"]], status: 404)
        }
        let accounts = makeAccounts(store: InMemorySecretStore(), transport: transport)
        let key = try await accounts.addAPIKeyConnection(label: "Key", apiKey: syntheticKey)
        let model = ModelID("gpt-synthetic")!
        #expect(try await accounts.verify(key.id, model: model, includeImage: false).structuredProposals.isVerified)
        await accounts.select(key.id, model: model)
        #expect(await accounts.coordinator.state.selection?.capabilities.structuredProposals.isVerified == true)

        found.withLock { $0 = false }
        await #expect(throws: ProviderFailure.unsupportedCapability(.model)) {
            try await accounts.verify(key.id, model: model, includeImage: false)
        }
        let unavailable = ModelCapabilities(structuredProposals: .unsupported, imageInput: .unsupported)
        #expect(await accounts.snapshot.selection?.capabilities == unavailable)
        #expect(await accounts.coordinator.state.selection?.capabilities == unavailable)
        try await accounts.coordinator.grantConsent(targetToken: "t", allowsImages: false)
        await #expect(throws: ProviderFailure.unsupportedCapability(.structuredProposals)) {
            try await accounts.coordinator.prepare(ProposalFixtures.draft(), targetToken: "t")
        }
    }

    @Test("Scripted verification goes through the adapter and tests images only when asked")
    func scriptedVerificationUsesAdapter() async throws {
        let provider = ScriptedProvider(steps: [
            .respond(ProposalFixtures.focusSearch),
            .respond(ProposalFixtures.focusSearch), .respond(#"{"color":"green"}"#),
            .respond("not a proposal"),
        ])
        let accounts = makeAccounts(store: InMemorySecretStore(), transport: .refusingAll(), scripted: provider)
        let scripted = await accounts.addScriptedConnection()
        let model = ScriptedProvider.defaultModels[0].id

        let textOnly = try await accounts.verify(scripted.id, model: model, includeImage: false)
        #expect(textOnly.structuredProposals.isVerified && textOnly.imageInput == .unverified)
        #expect(await provider.receivedBodies.count == 1)

        let withImage = try await accounts.verify(scripted.id, model: model, includeImage: true)
        #expect(withImage.structuredProposals.isVerified && withImage.imageInput.isVerified)
        let bodies = await provider.receivedBodies
        #expect(bodies.count == 3)
        #expect(String(decoding: bodies[2], as: UTF8.self).contains("input_image"))

        // A failed check is recorded as unsupported, offline, like a real adapter's.
        let failed = try await accounts.verify(scripted.id, model: model, includeImage: true)
        #expect(failed == ModelCapabilities(structuredProposals: .unsupported, imageInput: .unverified))
        #expect(await provider.receivedBodies.count == 4)
    }
}

// MARK: - Plan: tracked sign-in and refresh

@Suite("Outstanding sign-ins and refreshes are tracked per connection")
struct PlanSessionTrackingTests {
    @Test("Sign-out, removal or a newer attempt cancels a sign-in in progress and closes its listener",
          arguments: ["signOut", "remove", "newAttempt"])
    func cancelSignIn(_ interruption: String) async throws {
        let listeners = OSAllocatedUnfairLock<[FakeCallbackListener]>(initialState: [])
        let store = InMemorySecretStore()
        let accounts = makeAccounts(store: store, transport: .refusingAll(), browser: { _ in true },
                                    listener: { () throws(ProviderFailure) -> any CallbackListening in
                                        let listener = FakeCallbackListener()
                                        listeners.withLock { $0.append(listener) }
                                        return listener
                                    })
        let plan = await accounts.addPlanConnection(label: "Plan")
        let signIn = Task { await failure { () throws(ProviderFailure) in try await accounts.signIn(plan.id) } }
        #expect(await eventually { listeners.withLock { $0.count } == 1 })
        var second: Task<ProviderFailure?, Never>?
        switch interruption {
        case "signOut": _ = await accounts.signOut(plan.id)
        case "remove": await accounts.remove(plan.id)
        default:
            second = Task { await failure { () throws(ProviderFailure) in try await accounts.signIn(plan.id) } }
            #expect(await eventually { listeners.withLock { $0.count } == 2 })
        }
        #expect(await signIn.value == .cancelled)
        #expect(await eventually { listeners.withLock { $0[0].isClosed } })
        if let second {
            #expect(!listeners.withLock { $0[1].isClosed })
            _ = await accounts.signOut(plan.id)
            #expect(await second.value == .cancelled)
        }
        #expect(store.accounts.isEmpty)
    }

    @Test("A sign-in whose token exchange finishes after sign-out stores nothing")
    func staleSignInNotStored() async throws {
        let server = try FakeAuthorizationServer()
        let auth = server.transport
        let gate = ProviderTestGate()
        let transport = ScriptedTransport { request throws(ProviderFailure) in
            if formFields(request)["grant_type"] == "authorization_code" { await gate.wait() }
            return try await auth.send(request)
        }
        let store = InMemorySecretStore()
        let clock = ManualProviderClock()
        let now = server.now
        let manager = PlanSessionManager(store: store, transport: transport, clock: clock, now: { now })
        let listener = FakeCallbackListener()
        let flow = PlanSignInFlow(
            manager: manager, tokenClient: PlanTokenClient(transport: transport),
            validator: IDTokenValidator(keys: StaticKeys(available: [server.key.jwk])),
            startListener: { listener }, openBrowser: { url in
                let items = queryItems(of: url)
                server.expectNonce(items["nonce"] ?? "")
                listener.deliver(["state": items["state"] ?? "", "code": "code-1", "client_id": "oaiapp_synthetic_client"])
                return true
            }, clock: clock, now: { now }, agentName: "Swoop")
        let connection = ConnectionID()
        let signIn = Task { await failure { () throws(ProviderFailure) in try await flow.signIn(connection: connection, hostID: hostID) } }
        #expect(await eventually { gate.arrivals == 1 })
        _ = await manager.signOut(connection)
        gate.open()
        #expect(!gate.expired)
        #expect(await signIn.value == .cancelled)
        #expect(store.accounts.isEmpty)
        #expect(await manager.summary(for: connection).isSignedIn == false)

        // The store itself refuses a ticket from before a sign-out.
        let result = await manager.trackSignIn(connection) { ticket in
            _ = await manager.signOut(connection)
            let tokens = PlanTokenSet(accessToken: SecretToken("a"), refreshToken: nil, idToken: nil,
                                      expiresAt: now.addingTimeInterval(3_600), scopes: [], savedAt: now)
            do throws(ProviderFailure) {
                try await manager.storeSignIn(PlanRegistration(clientID: "c", subject: "s", email: nil, hostID: hostID),
                                              tokens: tokens, for: connection, ticket: ticket)
                return .success(await manager.summary(for: connection))
            } catch {
                return .failure(error)
            }
        }
        #expect(result.failure == .cancelled)
        #expect(store.accounts.isEmpty)
    }

    private func refreshingManager(_ server: FakeAuthorizationServer, gate: ProviderTestGate, store: any SecretStore)
        throws -> (PlanSessionManager, ScriptedTransport, ConnectionID) {
        let auth = server.transport
        let transport = ScriptedTransport { request throws(ProviderFailure) in
            if formFields(request)["grant_type"] == "refresh_token" { await gate.wait() }
            return try await auth.send(request)
        }
        let late = server.now.addingTimeInterval(3_590)
        let manager = PlanSessionManager(store: store, transport: transport, clock: ManualProviderClock(), now: { late })
        let connection = ConnectionID()
        try storePlanSession(store, connection: connection, expiresAt: server.now.addingTimeInterval(3_600))
        return (manager, transport, connection)
    }

    @Test("A refresh that completes after sign-out cannot restore tokens")
    func refreshAfterSignOut() async throws {
        let server = try FakeAuthorizationServer()
        let gate = ProviderTestGate()
        let store = InMemorySecretStore()
        let (manager, transport, connection) = try refreshingManager(server, gate: gate, store: store)
        let token = Task { await failure { () throws(ProviderFailure) in try await manager.accessToken(for: connection) } }
        #expect(await eventually { gate.arrivals == 1 })
        #expect(await manager.signOut(connection).revocation == .confirmed)
        gate.open()
        #expect(!gate.expired)
        #expect(await token.value == .notSignedIn)
        #expect(try store.read(.planTokens(connection)) == nil)
        // Sign-out cancelled the refresh before its answer was read, so the
        // stored refresh token is the one revoked.
        let revoked = transport.requests.filter { $0.url == PlanConstants.revocationURL }.map { formFields($0)["token"] }
        #expect(revoked == ["refresh-0"])
    }

    @Test("A refresh that completes after a new sign-in does not overwrite the new tokens; its rotated token is revoked and its caller gets nothing")
    func refreshAfterNewSignIn() async throws {
        let server = try FakeAuthorizationServer()
        let gate = ProviderTestGate()
        let store = InMemorySecretStore()
        let (manager, transport, connection) = try refreshingManager(server, gate: gate, store: store)
        let token = Task { try await manager.accessToken(for: connection) }
        #expect(await eventually { gate.arrivals == 1 })
        let fresh = PlanTokenSet(accessToken: SecretToken("signed-in-again"), refreshToken: SecretToken("refresh-new"),
                                 idToken: nil, expiresAt: server.now.addingTimeInterval(7_200),
                                 scopes: Set(PlanConstants.scopes), savedAt: server.now)
        try await manager.storeSignIn(PlanRegistration(clientID: "oaiapp_synthetic_client", subject: "user-synthetic-1",
                                                       email: nil, hostID: hostID), tokens: fresh, for: connection)
        gate.open()
        #expect(!gate.expired)
        // The caller asked before the sign-in: it never receives the new session's token.
        await #expect(throws: ProviderFailure.cancelled) { try await token.value }
        #expect(try await manager.accessToken(for: connection).value == "signed-in-again")
        let data = try #require(try store.read(.planTokens(connection)))
        let stored = try #require(PlanTokenSet.decode(data))
        #expect(stored.refreshToken?.value == "refresh-new")
        let revoked = transport.requests.filter { $0.url == PlanConstants.revocationURL }.map { formFields($0)["token"] }
        #expect(revoked == ["synthetic-refresh-1"])
    }
}

// MARK: - Keychain failures

@Suite("Keychain failures disable the connection and keep cleanup for retry")
struct KeychainFailureTests {
    @Test("A rotated token the keychain cannot store disables the connection until sign-out, which revokes it")
    func rotationNotPersisted() async throws {
        let server = try FakeAuthorizationServer()
        let store = FailingSecretStore()
        let connection = ConnectionID()
        try storePlanSession(store, connection: connection, expiresAt: server.now.addingTimeInterval(3_600))
        let late = server.now.addingTimeInterval(3_590)
        let manager = PlanSessionManager(store: store, transport: server.transport, clock: ManualProviderClock(), now: { late })
        store.failWrites([.planTokens])
        await #expect(throws: ProviderFailure.credentialStorage) { try await manager.accessToken(for: connection) }
        await #expect(throws: ProviderFailure.credentialStorage) { try await manager.accessToken(for: connection) }
        #expect(server.refreshCount == 1)
        #expect(await manager.isDisabled(connection))
        #expect(await manager.summary(for: connection).isSignedIn == false)

        let outcome = await manager.signOut(connection)
        #expect(outcome.credentialsDeleted && outcome.revocation == .confirmed)
        let revoked = server.transport.requests.filter { $0.url == PlanConstants.revocationURL }.map { formFields($0)["token"] }
        #expect(revoked == ["synthetic-refresh-1"])
        #expect(await manager.isDisabled(connection) == false)
        await #expect(throws: ProviderFailure.notSignedIn) { try await manager.accessToken(for: connection) }
    }

    @Test("A sign-out the keychain cannot complete keeps the connection disabled across restart until cleanup succeeds")
    func signOutDeletionFails() async throws {
        let server = try FakeAuthorizationServer()
        let store = FailingSecretStore()
        let preferences = InMemoryPreferences()
        let accounts = makeAccounts(store: store, preferences: preferences, transport: server.transport)
        let plan = await accounts.addPlanConnection(label: "Plan")
        try storePlanSession(store, connection: plan.id, expiresAt: Date().addingTimeInterval(3_600))
        store.failDeletes([.planTokens])

        let outcome = await accounts.signOut(plan.id)
        #expect(outcome == CredentialRemovalOutcome(revocation: .confirmed, credentialsDeleted: false))
        #expect(try store.read(.planTokens(plan.id)) != nil)
        #expect(preferences.load().pendingCredentialCleanup == [plan.id])
        #expect(await accounts.planSummary(plan.id).isSignedIn == false)
        await #expect(throws: ProviderFailure.credentialStorage) { try await accounts.listModels(plan.id) }
        #expect(!server.transport.requests.contains { $0.url?.lastPathComponent == "models" })

        // Still failing at the next launch: the leftover token stays unusable.
        let restarted = makeAccounts(store: store, preferences: preferences, transport: server.transport)
        await restarted.restore()
        await #expect(throws: ProviderFailure.credentialStorage) { try await restarted.listModels(plan.id) }

        // The keychain recovers: cleanup completes and the connection is simply signed out.
        store.failDeletes([])
        #expect(await restarted.retryCredentialCleanup().isEmpty)
        #expect(try store.read(.planTokens(plan.id)) == nil)
        #expect(preferences.load().pendingCredentialCleanup.isEmpty)
        await #expect(throws: ProviderFailure.notSignedIn) { try await restarted.listModels(plan.id) }
    }

    @Test("Removing a connection whose key cannot be deleted remembers the cleanup and finishes it at launch")
    func removalDeletionFails() async throws {
        let store = FailingSecretStore()
        let preferences = InMemoryPreferences()
        let accounts = makeAccounts(store: store, preferences: preferences, transport: .refusingAll())
        let key = try await accounts.addAPIKeyConnection(label: "Key", apiKey: syntheticKey)
        await accounts.select(key.id, model: ModelID("gpt-synthetic")!)
        store.failDeletes([.apiKey])
        let outcome = await accounts.remove(key.id)
        #expect(outcome == CredentialRemovalOutcome(revocation: nil, credentialsDeleted: false))
        #expect(await accounts.snapshot == ProviderAccounts.Snapshot(connections: [], selection: nil,
                                                                     pendingCredentialCleanup: [key.id]))
        #expect(await accounts.coordinator.state.selection == nil)
        #expect(preferences.load().pendingCredentialCleanup == [key.id])

        store.failDeletes([])
        let restarted = makeAccounts(store: store, preferences: preferences, transport: .refusingAll())
        await restarted.restore()
        #expect(store.base.accounts.isEmpty)
        #expect(preferences.load().pendingCredentialCleanup.isEmpty)
    }

    @Test("A keychain that refuses to store a sign-in reports a typed failure")
    func signInNotPersisted() async throws {
        let manager = PlanSessionManager(store: {
            let store = FailingSecretStore()
            store.failWrites([.planTokens])
            return store
        }(), transport: ScriptedTransport.refusingAll())
        let tokens = PlanTokenSet(accessToken: SecretToken("a"), refreshToken: nil, idToken: nil,
                                  expiresAt: Date().addingTimeInterval(3_600), scopes: [], savedAt: Date())
        await #expect(throws: ProviderFailure.credentialStorage) {
            try await manager.storeSignIn(PlanRegistration(clientID: "c", subject: "s", email: nil, hostID: hostID),
                                          tokens: tokens, for: ConnectionID())
        }
    }
}

// MARK: - Transport bounds

/// Serves an endless event stream from memory. Records when URLSession stops it.
final class EndlessStreamProtocol: URLProtocol, @unchecked Sendable {
    struct Behaviour: Sendable {
        var line = Data(("data: " + String(repeating: "x", count: 1_000) + "\n").utf8)
        var failsafeBytes = 32 * 1_024 * 1_024
    }

    private static let shared = OSAllocatedUnfairLock(initialState: (behaviour: Behaviour(), stops: 0, sent: 0))
    private let stopped = OSAllocatedUnfairLock(initialState: false)

    static func reset(_ behaviour: Behaviour) { shared.withLock { $0 = (behaviour, 0, 0) } }
    static var stops: Int { shared.withLock { $0.stops } }
    static var sent: Int { shared.withLock { $0.sent } }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let behaviour = Self.shared.withLock { $0.behaviour }
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1",
                                       headerFields: ["Content-Type": "text/event-stream"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        let thread = Thread { [self] in
            var sent = 0
            while !stopped.withLock({ $0 }), sent < behaviour.failsafeBytes {
                client?.urlProtocol(self, didLoad: behaviour.line)
                sent += behaviour.line.count
                let total = sent
                Self.shared.withLock { $0.sent = total }
                usleep(100)
            }
            if !stopped.withLock({ $0 }) { client?.urlProtocolDidFinishLoading(self) }
        }
        thread.start()
    }

    override func stopLoading() {
        stopped.withLock { $0 = true }
        Self.shared.withLock { $0.stops += 1 }
    }
}

@Suite("Transport bodies are bounded where they are produced", .serialized)
struct TransportBoundTests {
    @Test("An endless URLSession body fails with tooLarge and the network task is cancelled")
    func endlessBodyIsCut() async throws {
        EndlessStreamProtocol.reset(.init())
        let limits = URLSessionProviderTransport.Limits(bodyBytes: 64 * 1_024)
        let transport = URLSessionProviderTransport(timeout: 30, limits: limits, protocolClasses: [EndlessStreamProtocol.self])
        let response = try await transport.send(URLRequest(url: URL(string: "https://api.openai.com/v1/responses")!))
        // The consumer imposes no limit of its own: the producer must stop.
        await #expect(throws: ProviderFailure.invalidResponse(.tooLarge)) { try await response.collect(limit: .max) }
        #expect(await eventually { EndlessStreamProtocol.stops >= 1 })
        #expect(EndlessStreamProtocol.sent < 8 * 1_024 * 1_024)
    }

    @Test("A body split into too many chunks fails with tooLarge")
    func tooManyChunks() async throws {
        EndlessStreamProtocol.reset(.init(line: Data(repeating: UInt8(ascii: "\n"), count: 256), failsafeBytes: 4 * 1_024 * 1_024))
        let limits = URLSessionProviderTransport.Limits(chunks: 64)
        let transport = URLSessionProviderTransport(timeout: 30, limits: limits, protocolClasses: [EndlessStreamProtocol.self])
        let response = try await transport.send(URLRequest(url: URL(string: "https://api.openai.com/v1/responses")!))
        await #expect(throws: ProviderFailure.invalidResponse(.tooLarge)) { try await response.collect(limit: .max) }
        #expect(await eventually { EndlessStreamProtocol.stops >= 1 })
    }

    @Test("The producer stops and cancels when limits are exceeded or the consumer goes away")
    func producerLimits() async throws {
        func endless() -> (AsyncStream<UInt8>, OSAllocatedUnfairLock<Int>) {
            let produced = OSAllocatedUnfairLock(initialState: 0)
            let stream = AsyncStream<UInt8> {
                produced.withLock { $0 += 1 }
                return produced.withLock { $0 } % 10 == 0 ? UInt8(ascii: "\n") : UInt8(ascii: "x")
            }
            return (stream, produced)
        }
        let cancels = OSAllocatedUnfairLock(initialState: 0)

        // Byte limit: a consumer that only waits for the end still gets a failure.
        let (bytes, produced) = endless()
        let body = URLSessionProviderTransport.boundedBody(bytes, limits: .init(bodyBytes: 1_000)) {
            cancels.withLock { $0 += 1 }
        }
        let response = ProviderHTTPResponse(status: 200, headers: [:], body: body)
        await #expect(throws: ProviderFailure.invalidResponse(.tooLarge)) { try await response.collect(limit: .max) }
        #expect(cancels.withLock { $0 } >= 1)
        #expect(produced.withLock { $0 } <= 1_001)

        // Buffer limit: a consumer that never reads cannot make the producer grow without bound.
        let stalledCancels = OSAllocatedUnfairLock(initialState: 0)
        let (unread, producedUnread) = endless()
        let stalled = URLSessionProviderTransport.boundedBody(unread, limits: .init(bufferedChunks: 8)) {
            stalledCancels.withLock { $0 += 1 }
        }
        #expect(await eventually { stalledCancels.withLock { $0 } >= 1 })
        let settled = producedUnread.withLock { $0 }
        try await Task.sleep(nanoseconds: 20_000_000)
        #expect(producedUnread.withLock { $0 } == settled)
        #expect(settled <= 100)
        var iterator = stalled.makeAsyncIterator()
        var failure: Error?
        do {
            while try await iterator.next() != nil {}
        } catch {
            failure = error
        }
        #expect(failure as? ProviderFailure == .invalidResponse(.tooLarge))

        // Consumer goes away: the reader is cancelled.
        let (abandonedBytes, _) = endless()
        var abandoned: AsyncThrowingStream<Data, Error>? = URLSessionProviderTransport.boundedBody(abandonedBytes,
                                                                                                    limits: .init()) {
            cancels.withLock { $0 += 1 }
        }
        let before = cancels.withLock { $0 }
        _ = abandoned
        abandoned = nil
        #expect(await eventually { cancels.withLock { $0 } > before })
    }
}

// MARK: - Completed response validation

@Suite("Completed Responses must be complete, from the assistant and consistent")
struct CompletedResponseValidationTests {
    private let text = ProposalFixtures.focusSearch

    private func read(_ response: ProviderHTTPResponse) async -> Result<String, ProviderFailure> {
        do throws(ProviderFailure) {
            return .success(try await ResponsesStreamReader.proposalText(from: response))
        } catch {
            return .failure(error)
        }
    }

    private func message(role: Any? = "assistant", status: Any? = nil, content: Any? = nil) -> [String: Any] {
        var item: [String: Any] = ["type": "message"]
        if let role { item["role"] = role }
        if let status { item["status"] = status }
        item["content"] = content ?? [["type": "output_text", "text": text]]
        return item
    }

    private func completed(status: Any? = "completed", extra: [String: Any] = [:], output: [[String: Any]]) -> [String: Any] {
        var response: [String: Any] = ["output": output]
        if let status { response["status"] = status }
        response.merge(extra) { $1 }
        return ["type": "response.completed", "response": response]
    }

    @Test("The response status, error and incomplete details must say it completed")
    func responseStatus() async {
        let good = message()
        #expect(await read(HTTPFixtures.sse([completed(output: [good])])) == .success(text))
        #expect(await read(HTTPFixtures.sse([completed(status: nil, output: [good])])).failure == .invalidResponse(.missingField))
        #expect(await read(HTTPFixtures.sse([completed(status: 1, output: [good])])).failure == .invalidResponse(.unexpectedShape))
        for status in ["incomplete", "in_progress", "failed", "cancelled"] {
            #expect(await read(HTTPFixtures.sse([completed(status: status, output: [good])])).failure
                == .invalidResponse(.incomplete))
        }
        #expect(await read(HTTPFixtures.sse([completed(extra: ["error": ["code": "server_error"]], output: [good])])).failure
            == .invalidResponse(.incomplete))
        #expect(await read(HTTPFixtures.sse([completed(extra: ["incomplete_details": ["reason": "max_output_tokens"]],
                                                       output: [good])])).failure == .invalidResponse(.incomplete))
        #expect(await read(HTTPFixtures.sse([completed(extra: ["error": NSNull(), "incomplete_details": NSNull()],
                                                       output: [good])])) == .success(text))
    }

    @Test("Messages must come from the assistant, have completed and carry well-formed content")
    func messageShape() async {
        func failure(_ item: [String: Any]) async -> ProviderFailure? {
            await read(HTTPFixtures.sse([completed(output: [item])])).failure
        }
        #expect(await failure(message(role: nil)) == .invalidResponse(.missingField))
        #expect(await failure(message(role: "user")) == .invalidResponse(.unexpectedShape))
        #expect(await failure(message(role: 7)) == .invalidResponse(.unexpectedShape))
        #expect(await failure(message(status: "incomplete")) == .invalidResponse(.incomplete))
        #expect(await failure(message(status: "completed")) == nil)
        var missingContent = message()
        missingContent.removeValue(forKey: "content")
        #expect(await failure(missingContent) == .invalidResponse(.missingField))
        #expect(await failure(message(content: [] as [Any])) == .invalidResponse(.unexpectedShape))
        #expect(await failure(message(content: "text")) == .invalidResponse(.unexpectedShape))
        #expect(await failure(message(content: ["not an object"])) == .invalidResponse(.unexpectedShape))
        #expect(await failure(["role": "assistant", "content": [["type": "output_text", "text": text]]])
            == .invalidResponse(.unexpectedShape))
    }

    @Test("Events that contradict the completed answer are refused")
    func contradictingEvents() async {
        let good = completed(output: [message()])
        #expect(await read(HTTPFixtures.sse([["type": "response.refusal.delta", "delta": "I can't"], good])).failure == .refusal)
        #expect(await read(HTTPFixtures.sse([["type": "response.output_text.done", "text": "{}"], good])).failure
            == .invalidResponse(.unexpectedShape))
        #expect(await read(HTTPFixtures.sse([["type": "response.output_text.done", "text": text], good])) == .success(text))
        #expect(await read(HTTPFixtures.sse([["type": "response.output_item.added",
                                              "item": ["type": "function_call", "name": "click"]], good])).failure
            == .invalidResponse(.toolCall))
        #expect(await read(HTTPFixtures.sse([["type": "response.function_call_arguments.delta", "delta": "{"], good])).failure
            == .invalidResponse(.toolCall))
        #expect(await read(HTTPFixtures.sse([["type": "response.output_item.added", "item": "message"], good])).failure
            == .invalidResponse(.unexpectedShape))

        // The SSE event name and the payload type must agree; the type must be a string.
        let payload = String(data: try! JSONSerialization.data(withJSONObject: good), encoding: .utf8)!
        let renamed = "event: response.output_text.delta\ndata: \(payload)\n\n"
        #expect(await read(HTTPFixtures.response(contentType: "text/event-stream", body: Data(renamed.utf8))).failure
            == .invalidResponse(.unexpectedShape))
        #expect(await read(HTTPFixtures.response(contentType: "text/event-stream",
                                                 body: Data("data: {\"type\": 5}\n\n".utf8))).failure
            == .invalidResponse(.malformedJSON))
        let unnamed = "data: \(payload)\n\n"
        #expect(await read(HTTPFixtures.response(contentType: "text/event-stream", body: Data(unnamed.utf8))) == .success(text))
    }
}

// MARK: - Workspace isolation

@Suite("Workspaces of one account stay isolated")
struct WorkspaceIsolationTests {
    @Test("Same subject, distinct registrations: tokens, verification, consent, approvals and sign-out never cross")
    func sameSubjectDistinctRegistrations() async throws {
        let server = try FakeAuthorizationServer()
        let auth = server.transport
        let transport = ScriptedTransport { request throws(ProviderFailure) in
            if request.url?.host() == "auth.openai.com" { return try await auth.send(request) }
            if request.url?.lastPathComponent == "models" { return HTTPFixtures.json(["data": [["id": "gpt-synthetic"]]]) }
            return HTTPFixtures.completed(text: ProposalFixtures.focusSearch)
        }
        let listener = OSAllocatedUnfairLock<FakeCallbackListener?>(initialState: nil)
        let nextClient = OSAllocatedUnfairLock(initialState: "oaiapp_workspace_a")
        let store = InMemorySecretStore()
        let accounts = makeAccounts(
            store: store, transport: transport, now: { server.now },
            browser: { url in
                let items = queryItems(of: url)
                let client = nextClient.withLock { $0 }
                server.expectNonce(items["nonce"] ?? "")
                server.update { $0.clientID = client }
                listener.withLock { $0 }?.deliver(["state": items["state"] ?? "", "code": "code", "client_id": client])
                return true
            },
            listener: { () throws(ProviderFailure) -> any CallbackListening in
                let created = FakeCallbackListener()
                listener.withLock { $0 = created }
                return created
            },
            jwks: StaticKeys(available: [server.key.jwk]))

        let a = await accounts.addPlanConnection(label: "Workspace A")
        _ = try await accounts.signIn(a.id)
        nextClient.withLock { $0 = "oaiapp_workspace_b" }
        let b = await accounts.addPlanConnection(label: "Workspace B")
        _ = try await accounts.signIn(b.id)

        func registration(_ id: ConnectionID) throws -> PlanRegistration {
            try JSONDecoder().decode(PlanRegistration.self, from: try #require(try store.read(.planRegistration(id))))
        }
        #expect(try registration(a.id).subject == registration(b.id).subject)
        #expect(try registration(a.id).clientID == "oaiapp_workspace_a")
        #expect(try registration(b.id).clientID == "oaiapp_workspace_b")

        // Each connection uses only its own token.
        let model = ModelID("gpt-synthetic")!
        _ = try await accounts.verify(a.id, model: model, includeImage: false)
        _ = try await accounts.listModels(b.id)
        let inference = transport.requests.filter { $0.url?.host() == "api.openai.com" }
        #expect(inference.map { $0.value(forHTTPHeaderField: "Authorization") }
            == ["Bearer synthetic-access-1", "Bearer synthetic-access-2"])

        // A's verification is not B's.
        #expect(await accounts.select(b.id, model: model)?.capabilities == .unverified)

        // Consent and an approved payload of A never carry over to B.
        await accounts.select(a.id, model: model)
        try await accounts.coordinator.grantConsent(targetToken: "t", allowsImages: false)
        let preparedForA = try await accounts.coordinator.prepare(ProposalFixtures.draft(), targetToken: "t")
        _ = try await accounts.verify(b.id, model: model, includeImage: false)
        await accounts.select(b.id, model: model)
        #expect(await accounts.coordinator.state.consent == nil)
        try await accounts.coordinator.grantConsent(targetToken: "t", allowsImages: false)
        let sent = transport.requests.count
        #expect(await accounts.coordinator.submit(preparedForA, approval: preparedForA.approve()).result.failure == .superseded)
        #expect(transport.requests.count == sent)

        // Signing out of A leaves B signed in and usable.
        _ = await accounts.signOut(a.id)
        #expect(await accounts.planSummary(a.id).isSignedIn == false)
        #expect(await accounts.planSummary(b.id).isSignedIn)
        await #expect(throws: ProviderFailure.notSignedIn) { try await accounts.listModels(a.id) }
        _ = try await accounts.listModels(b.id)
        #expect(transport.requests.last?.value(forHTTPHeaderField: "Authorization") == "Bearer synthetic-access-2")

        // A cannot be signed in again into B's registration.
        await #expect(throws: ProviderFailure.invalidResponse(.invalidValue)) { try await accounts.signIn(a.id) }
        #expect(await accounts.planSummary(a.id).isSignedIn == false)
        #expect(try registration(a.id).clientID == "oaiapp_workspace_a")
    }
}

// MARK: - Capability test send guard

/// An in-memory store that runs a hook on every read, like a keychain lookup
/// that takes a while.
private final class ReadHookSecretStore: SecretStore {
    let base = InMemorySecretStore()
    private let hook = OSAllocatedUnfairLock<(@Sendable (SecretKey) -> Void)?>(initialState: nil)

    func onRead(_ action: @escaping @Sendable (SecretKey) -> Void) { hook.withLock { $0 = action } }

    func read(_ key: SecretKey) throws(SecretStoreError) -> Data? {
        hook.withLock { $0 }?(key)
        return try base.read(key)
    }

    func write(_ data: Data, for key: SecretKey) throws(SecretStoreError) { try base.write(data, for: key) }
    func delete(_ key: SecretKey) throws(SecretStoreError) { try base.delete(key) }
}

@Suite("A capability test is admitted to the network like a session request")
struct VerificationSendGuardTests {
    @Test("A credential lookup that runs past the test deadline sends nothing")
    func lookupPastDeadlineSendsNothing() async throws {
        let clock = ManualProviderClock()
        let transport = ScriptedTransport { _ throws(ProviderFailure) in HTTPFixtures.completed(text: ProposalFixtures.focusSearch) }
        let store = ReadHookSecretStore()
        let accounts = makeAccounts(store: store, transport: transport, clock: clock)
        let key = try await accounts.addAPIKeyConnection(label: "Key", apiKey: syntheticKey)
        let id = key.id
        // The lookup itself takes the whole verification deadline (30 s by default).
        store.onRead { read in if read == .apiKey(id) { clock.advance(by: .seconds(30)) } }

        let outcome = await failure { () throws(ProviderFailure) in
            try await accounts.verify(id, model: ModelID("gpt-synthetic")!, includeImage: false)
        }
        #expect(outcome == .timedOut)
        #expect(transport.requests.isEmpty, "the test request left after its deadline")
        #expect(await accounts.snapshot.verifiedModels.isEmpty)
    }
}

// MARK: - The caller's send admission (dispatch gate)

/// A bearer token that is handed out only once `gate` opens, like a slow
/// keychain read or a plan token refresh.
private struct HeldTokens: BearerTokenSource {
    let gate: ProviderTestGate
    func bearerToken() async throws(ProviderFailure) -> SecretToken {
        await gate.wait()
        return SecretToken("sk-synthetic-held")
    }
}

/// Answers every request with an empty event stream and counts the requests
/// URLSession actually started. In process: nothing reaches the network.
final class AdmissionCountingProtocol: URLProtocol, @unchecked Sendable {
    private static let started = OSAllocatedUnfairLock(initialState: 0)
    static var requests: Int { started.withLock { $0 } }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        Self.started.withLock { $0 += 1 }
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1",
                                       headerFields: ["Content-Type": "text/event-stream"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

/// A takeover is seen at every send boundary through the dispatch gate itself,
/// with no signal or cancellation reaching the coordinator: before and after
/// adapter resolution, before the adapter gets the body, after its credential
/// lookup and in the transport right before URLSession gets the request.
@Suite("A send is admitted only while the caller's dispatch gate allows it", .serialized)
struct CallerAdmissionTests {
    let target = "session-1/window-77"

    private func setUp(clock: any ProviderClock = SystemProviderClock(), _ resolver: @escaping ProviderCoordinator.AdapterResolver)
        -> (ProviderCoordinator, ProviderConnection, ModelSelection) {
        let connection = ProviderConnection(kind: .scripted, label: "Test")
        let selection = ModelSelection(connectionID: connection.id, modelID: ModelID("model-a")!, capabilities: ModelCapabilities(
            structuredProposals: .verified(on: Date(timeIntervalSince1970: 0)), imageInput: .verified(on: Date(timeIntervalSince1970: 0))))
        return (ProviderCoordinator(clock: clock, adapter: resolver), connection, selection)
    }

    /// A gate acting for `generation`, as a session arms it for a request.
    private func actingGate(_ generation: UInt64) -> DispatchGate {
        let gate = DispatchGate()
        gate.setInputObservationReliable(true)
        gate.arm(generation: generation, phase: .acting)
        return gate
    }

    private func admission(_ gate: DispatchGate, _ generation: UInt64) -> ProviderSendAdmission {
        { gate.permitsRemoteSend(forGeneration: generation) ? nil : .cancelled }
    }

    /// The input observer's takeover (it cancels the gate on its own thread),
    /// applied to the gate alone: no signal reaches anyone. With
    /// `supersede`, a newer generation is armed afterwards, so the cancelled
    /// generation is no longer the gate's current one.
    private func takeOver(_ gate: DispatchGate, supersede: Bool) {
        #expect(gate.cancel(.userInput) != nil)
        if supersede {
            gate.arm(generation: gate.state.generation + 1, phase: .awaitingApproval)
            #expect(gate.cancellation(forGeneration: 1) == nil, "a superseded generation reads as not cancelled")
        }
    }

    @Test("A takeover during adapter resolution sends nothing, drops exactly that payload and keeps consent",
          arguments: [false, true], [false, true])
    func takeoverDuringResolution(image: Bool, supersede: Bool) async throws {
        let held = ProviderTestGate()
        defer { held.open() }
        let provider = ScriptedProvider(steps: [.respond(ProposalFixtures.focusSearch)], repeatsLastStep: true)
        let (coordinator, connection, selection) = setUp { _ in
            await held.wait()
            return provider
        }
        await coordinator.select(connection, selection)
        try await coordinator.grantConsent(targetToken: target, allowsImages: true)
        let gate = actingGate(1)
        let prepared = try await coordinator.prepare(ProposalFixtures.draft(image: image ? ProposalFixtures.syntheticImage : nil),
                                                     targetToken: target)
        #expect(prepared.containsImage == image)
        let generation = await coordinator.generation
        let approval = image ? prepared.approve() : nil, admitted = admission(gate, 1)
        let submission = Task { await coordinator.submit(prepared, approval: approval, admission: admitted) }
        try #require(await eventually { held.arrivals == 1 })
        takeOver(gate, supersede: supersede)
        held.open()
        #expect(await submission.value.result.failure == .cancelled)
        #expect(!held.expired)
        #expect(await provider.receivedBodies.isEmpty, "nothing left after the takeover")
        let state = await coordinator.state
        #expect(state.pendingRequestID == nil, "the taken-over payload does not linger")
        #expect(state.inFlightRequestID == nil)
        #expect(state.consent != nil, "a takeover never withdraws consent")
        #expect(state.generation == generation, "no newer work is cancelled")

        // The next request, under the gate's next generation, is sent once.
        let nextGeneration = gate.state.generation + 1
        gate.arm(generation: nextGeneration, phase: .acting)
        let next = try await coordinator.prepare(ProposalFixtures.draft(image: image ? ProposalFixtures.syntheticImage : nil),
                                                 targetToken: target)
        let result = await coordinator.submit(next, approval: image ? next.approve() : nil,
                                              admission: admission(gate, nextGeneration))
        #expect(result.result.failure == nil)
        #expect(await provider.receivedBodies.count == 1)
    }

    @Test("Takeover discards the payload even when adapter lookup times out or returns no adapter",
          arguments: [false, true])
    func takeoverDuringFailedLookup(timeout: Bool) async throws {
        let clock = ManualProviderClock()
        let held = ProviderTestGate()
        defer { held.open() }
        let (coordinator, connection, selection) = setUp(clock: clock) { _ in
            await held.wait()
            return nil
        }
        await coordinator.select(connection, selection)
        try await coordinator.grantConsent(targetToken: target, allowsImages: true)
        let prepared = try await coordinator.prepare(ProposalFixtures.draft(image: ProposalFixtures.syntheticImage),
                                                     targetToken: target)
        let gate = actingGate(1)
        let admitted = admission(gate, 1)
        let submission = Task { await coordinator.submit(prepared, approval: prepared.approve(), admission: admitted) }
        try #require(await eventually { held.arrivals == 1 })
        takeOver(gate, supersede: false)
        if timeout { clock.advance(by: ProviderRequestLimits.defaultDeadline) }
        held.open()
        #expect(await submission.value.result.failure == .cancelled)
        let state = await coordinator.state
        #expect(state.pendingRequestID == nil)
        #expect(state.inFlightRequestID == nil)
        #expect(state.consent != nil)
    }

    @Test("A refusal before resolution drops only that payload; a newer prepared payload is kept and sent")
    func refusalKeepsNewerPayload() async throws {
        let provider = ScriptedProvider(steps: [.respond(ProposalFixtures.focusSearch)], repeatsLastStep: true)
        let (coordinator, connection, selection) = setUp { _ in provider }
        await coordinator.select(connection, selection)
        try await coordinator.grantConsent(targetToken: target, allowsImages: false)
        let gate = actingGate(1)
        let stale = try await coordinator.prepare(ProposalFixtures.draft(), targetToken: target)
        takeOver(gate, supersede: true)
        let newer = try await coordinator.prepare(ProposalFixtures.draft(), targetToken: target)
        #expect(await coordinator.submit(stale, admission: admission(gate, 1)).result.failure != nil)
        #expect(await coordinator.state.pendingRequestID == newer.request.id, "the newer payload is untouched")
        #expect(await coordinator.submit(newer, admission: admission(gate, gate.state.generation)).result.failure == nil)
        #expect(await provider.receivedBodies.count == 1)
    }

    @Test("A takeover during the credential lookup sends nothing, even through a transport that reports nothing",
          arguments: [false, true])
    func takeoverDuringCredentialLookup(supersede: Bool) async throws {
        let held = ProviderTestGate()
        defer { held.open() }
        let transport = ScriptedTransport { _ throws(ProviderFailure) in HTTPFixtures.completed(text: ProposalFixtures.focusSearch) }
        let adapter = OpenAIResponsesAdapter(transport: transport, tokens: HeldTokens(gate: held))
        let (coordinator, connection, selection) = setUp { _ in adapter }
        await coordinator.select(connection, selection)
        try await coordinator.grantConsent(targetToken: target, allowsImages: false)
        let gate = actingGate(1)
        let prepared = try await coordinator.prepare(ProposalFixtures.draft(), targetToken: target)
        let admitted = admission(gate, 1)
        let submission = Task { await coordinator.submit(prepared, admission: admitted) }
        try #require(await eventually { held.arrivals == 1 })
        #expect(await coordinator.state.pendingRequestID == nil, "the transfer had started: the payload is consumed")
        takeOver(gate, supersede: supersede)
        held.open()
        #expect(await submission.value.result.failure == .cancelled)
        #expect(!held.expired)
        #expect(transport.requests.isEmpty, "the request left after the takeover")
        #expect(await coordinator.state.inFlightRequestID == nil)

        // Without a takeover the same path sends.
        let nextGeneration = gate.state.generation + 1
        gate.arm(generation: nextGeneration, phase: .acting)
        let next = try await coordinator.prepare(ProposalFixtures.draft(), targetToken: target)
        #expect(await coordinator.submit(next, admission: admission(gate, nextGeneration)).result.failure == nil)
        #expect(transport.requests.count == 1)
    }

    @Test("Every adapter is admitted before it gets the body, also one that never asks the observer")
    func raceAdmitsEveryAdapter() async {
        let provider = ScriptedProvider(steps: [.respond(ProposalFixtures.focusSearch)])
        let clock = ManualProviderClock()
        let gate = actingGate(1)
        takeOver(gate, supersede: false)
        let observer = ProviderTransferObserver(clock: clock)
        let deadline = clock.deadline(after: .seconds(30))
        observer.limitSend(approvalExpires: deadline, deadline: deadline, admission: admission(gate, 1))
        let result = await ProviderCoordinator.race(adapter: provider, body: Data("{}".utf8), observer: observer,
                                                    clock: clock, deadline: deadline)
        #expect(result.failure == .cancelled)
        #expect(await provider.receivedBodies.isEmpty)
    }

    @Test("URLSession is not handed a request the observer's admission refuses at the transport itself")
    func transportAdmitsBeforeURLSession() async throws {
        let transport = URLSessionProviderTransport(timeout: 5, limits: .init(), protocolClasses: [AdmissionCountingProtocol.self])
        var request = URLRequest(url: URL(string: "https://api.openai.com/v1/responses")!)
        request.httpMethod = "POST"
        request.httpBody = Data("{}".utf8)
        let before = AdmissionCountingProtocol.requests

        // Allowed when the adapter asked, refused by the time the transport runs.
        let gate = actingGate(1)
        let refused = ProviderTransferObserver(clock: ManualProviderClock())
        refused.limitSend(approvalExpires: .max, deadline: .max, admission: admission(gate, 1))
        try refused.admitSend()
        takeOver(gate, supersede: false)
        await #expect(throws: ProviderFailure.cancelled) { try await transport.send(request, observer: refused) }
        #expect(refused.marks.requestStarted == nil)
        #expect(AdmissionCountingProtocol.requests == before, "URLSession started the refused request")

        // An allowed request does reach the (in-process) protocol.
        let allowed = ProviderTransferObserver(clock: ManualProviderClock())
        allowed.limitSend(approvalExpires: .max, deadline: .max, admission: admission(actingGate(1), 1))
        let response = try await transport.send(request, observer: allowed)
        #expect(response.status == 200)
        #expect(allowed.marks.requestStarted != nil)
        #expect(AdmissionCountingProtocol.requests == before + 1)
    }
}
