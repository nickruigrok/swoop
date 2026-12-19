import Combine
import Foundation
import os
import Testing
@testable import SwoopKit

// MARK: Support (no Keychain, no network, no browser, no socket)

final class MemorySecrets: SecretStore {
    private let items = OSAllocatedUnfairLock<[String: Data]>(initialState: [:])
    private let refusing = OSAllocatedUnfairLock(initialState: (delete: false, write: false))
    var refusesDeletion: Bool {
        get { refusing.withLock { $0.delete } }
        set { refusing.withLock { $0.delete = newValue } }
    }
    var refusesWrites: Bool {
        get { refusing.withLock { $0.write } }
        set { refusing.withLock { $0.write = newValue } }
    }
    func read(_ key: SecretKey) throws(SecretStoreError) -> Data? { items.withLock { $0[key.account] } }
    func write(_ data: Data, for key: SecretKey) throws(SecretStoreError) {
        if refusesWrites { throw .keychain(-25_308) }
        items.withLock { $0[key.account] = data }
    }
    func delete(_ key: SecretKey) throws(SecretStoreError) {
        if refusesDeletion { throw .keychain(-25_308) }
        _ = items.withLock { $0.removeValue(forKey: key.account) }
    }
    var accounts: Set<String> { items.withLock { Set($0.keys) } }
    func value(_ key: SecretKey) -> Data? { items.withLock { $0[key.account] } }
}

final class MemoryPreferences: ProviderPreferencesStore {
    private let stored = OSAllocatedUnfairLock<Data?>(initialState: nil)
    func load() -> ProviderPreferences {
        stored.withLock { $0 }.flatMap { try? JSONDecoder().decode(ProviderPreferences.self, from: $0) } ?? ProviderPreferences()
    }
    func save(_ preferences: ProviderPreferences) { stored.withLock { $0 = try? JSONEncoder().encode(preferences) } }
    var raw: Data { stored.withLock { $0 } ?? Data() }
}

/// Fake HTTP. Nothing leaves the process: every request is recorded, a
/// request whose path ends with a gated suffix waits until the test opens the
/// gate, canned answers reply by path suffix, and everything else fails as
/// offline.
final class FakeTransport: ProviderHTTPTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var log: [URL] = []
    private var gated: Set<String> = []
    private var waiters: [String: [CheckedContinuation<Void, Never>]] = [:]
    private var canned: [String: (status: Int, body: Data)] = [:]

    var requests: Int { lock.withLock { log.count } }
    func requests(to suffix: String) -> Int { lock.withLock { log.filter { $0.path.hasSuffix(suffix) }.count } }
    func waiting(at suffix: String) -> Int { lock.withLock { waiters[suffix]?.count ?? 0 } }

    func gate(_ suffix: String) { lock.withLock { _ = gated.insert(suffix) } }
    func open(_ suffix: String) {
        let due = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
            gated.remove(suffix)
            return waiters.removeValue(forKey: suffix) ?? []
        }
        due.forEach { $0.resume() }
    }
    func answer(_ suffix: String, status: Int, body: String = "") {
        lock.withLock { canned[suffix] = (status, Data(body.utf8)) }
    }

    func send(_ request: URLRequest) async throws(ProviderFailure) -> ProviderHTTPResponse {
        guard let url = request.url else { throw .network(offline: true) }
        let gate = lock.withLock { () -> String? in
            log.append(url)
            return gated.first { url.path.hasSuffix($0) }
        }
        if let gate {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                let resumeNow = lock.withLock { () -> Bool in
                    guard gated.contains(gate) else { return true }
                    waiters[gate, default: []].append(continuation)
                    return false
                }
                if resumeNow { continuation.resume() }
            }
        }
        guard let reply = lock.withLock({ canned.first { url.path.hasSuffix($0.key) }?.value }) else {
            throw .network(offline: true)
        }
        let body = reply.body
        return ProviderHTTPResponse(status: reply.status, headers: ["content-type": "application/json"],
                                    body: AsyncThrowingStream { continuation in
                                        if !body.isEmpty { continuation.yield(body) }
                                        continuation.finish()
                                    })
    }
}

struct InertListener: CallbackListening {
    var port: UInt16 { 1455 }
    func callback() async throws(ProviderFailure) -> [String: String] { throw .cancelled }
    func close() {}
}

/// Waits for a browser callback that never comes, until the sign-in is cancelled.
struct WaitingListener: CallbackListening {
    var port: UInt16 { 1455 }
    func callback() async throws(ProviderFailure) -> [String: String] {
        while !Task.isCancelled { try? await Task.sleep(for: .milliseconds(5)) }
        throw .cancelled
    }
    func close() {}
}

final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    func increment() { lock.withLock { value += 1 } }
    var count: Int { lock.withLock { value } }
}

@MainActor
func eventually(_ condition: () async -> Bool) async -> Bool {
    for _ in 0..<2_000 {
        if await condition() { return true }
        try? await Task.sleep(nanoseconds: 1_000_000)
    }
    return await condition()
}

func proposalJSON(kind: String, element: String?, message: String) -> String {
    let object: [String: Any] = [
        "kind": kind, "element_id": element.map { $0 as Any } ?? NSNull(), "direction": NSNull(),
        "region": NSNull(), "text_ref": NSNull(), "message": message,
    ]
    return String(data: try! JSONSerialization.data(withJSONObject: object, options: .sortedKeys), encoding: .utf8)!
}

let focusSearch = proposalJSON(kind: "focus", element: "e1", message: "Focus the search field.")
let scriptedModel = ModelID("scripted-proposals")!
let otherModel = ModelID("scripted-other")!
let gptModel = ModelID("gpt-test")!
let gptOther = ModelID("gpt-other")!
let apiKey = "sk-test-0123456789abcdefghijklmnop"
let revokePath = "/oauth/revoke"

func draft() -> ProviderRequestDraft {
    ProviderRequestDraft(
        instruction: "show me the search field",
        elements: [ProposalElement(id: "e1", role: "searchField", label: "Search", actions: [.highlight, .focus])])
}

let verified = ModelCapabilities(structuredProposals: .verified(on: Date(timeIntervalSince1970: 1_800_000_000)),
                                 imageInput: .verified(on: Date(timeIntervalSince1970: 1_800_000_000)))

/// Preferences and credentials written by an earlier run, for restart tests.
struct StoredState {
    let secrets = MemorySecrets()
    let preferences = MemoryPreferences()

    /// An API key connection with a stored key, `models` recorded as verified
    /// and, optionally, the first of them selected.
    func addAPIKey(models: [ModelID], select: Bool) -> ConnectionID {
        let connection = ProviderConnection(kind: .openAIAPIKey, label: "Personal")
        try! secrets.write(Data(apiKey.utf8), for: .apiKey(connection.id))
        update { preferences in
            preferences.connections.append(connection)
            preferences.verifiedModels += models.map {
                ModelSelection(connectionID: connection.id, modelID: $0, capabilities: verified)
            }
            if select, let first = models.first {
                preferences.selection = ModelSelection(connectionID: connection.id, modelID: first, capabilities: verified)
            }
        }
        return connection.id
    }

    /// A signed-in ChatGPT plan connection with plan usage granted.
    func addSignedInPlan(select model: ModelID? = nil) -> ConnectionID {
        let connection = ProviderConnection(kind: .chatGPTPlan, label: "Plan")
        seedPlanTokens(connection.id, in: secrets)
        update { preferences in
            preferences.connections.append(connection)
            if let model {
                preferences.verifiedModels.append(ModelSelection(connectionID: connection.id, modelID: model, capabilities: verified))
                preferences.selection = ModelSelection(connectionID: connection.id, modelID: model, capabilities: verified)
            }
        }
        return connection.id
    }

    func update(_ change: (inout ProviderPreferences) -> Void) {
        var stored = preferences.load()
        change(&stored)
        preferences.save(stored)
    }
}

/// Stores a registration and an unexpired token set, as a finished sign-in would.
func seedPlanTokens(_ connection: ConnectionID, in secrets: MemorySecrets) {
    let registration = PlanRegistration(clientID: "client-1", subject: "subject-1", email: "person@example.com",
                                        hostID: "host-1")
    let tokens = PlanTokenSet(accessToken: SecretToken("access-token-value"), refreshToken: SecretToken("refresh-token-value"),
                              idToken: nil, expiresAt: Date().addingTimeInterval(3_600),
                              scopes: [PlanConstants.planUsageScope], savedAt: Date())
    try! secrets.write(try! JSONEncoder().encode(registration), for: .planRegistration(connection))
    try! secrets.write(try! tokens.encoded(), for: .planTokens(connection))
}

@MainActor
final class Harness {
    let secrets: MemorySecrets
    let preferences: MemoryPreferences
    let transport = FakeTransport()
    let browser = Counter()
    let scripted: ScriptedProvider
    let accounts: ProviderAccounts
    let connections: ConnectionsController
    var invalidations: [ConnectionInvalidation] = []
    private var subscription: AnyCancellable?

    init(steps: [ScriptedProvider.Step] = [], remote: Bool = true, stored: StoredState = StoredState(),
         browserOpens: Bool = false, listener: @escaping CallbackListenerFactory = { InertListener() }) {
        secrets = stored.secrets
        preferences = stored.preferences
        // The first two answers serve readyScripted()'s synthetic capability
        // test: a valid proposal, then the colour of the generated image.
        scripted = ScriptedProvider(steps: [.respond(focusSearch), .respond(#"{"color":"green"}"#)] + steps)
        let browser = browser
        accounts = ProviderAccounts(preferences: preferences, secrets: secrets, transport: transport,
                                    browser: { _ in browser.increment(); return browserOpens },
                                    callbackListener: listener, scripted: scripted)
        connections = ConnectionsController(
            accounts: accounts, configuration: .init(remoteProvidersEnabled: remote, offersScriptedProvider: true))
        subscription = connections.invalidations.sink { [weak self] invalidation in
            MainActor.assumeIsolated { self?.invalidations.append(invalidation) }
        }
    }

    /// A scripted connection with a verified model, active.
    @discardableResult
    func readyScripted() async -> ConnectionID {
        await connections.start()
        await connections.addScriptedConnection()
        let id = connections.connections.first { $0.kind == .scripted }!.id
        await connections.select(id, model: scriptedModel)
        await connections.verify(id, model: scriptedModel, includeImage: true)
        return id
    }

    var coordinator: ProviderCoordinator { accounts.coordinator }

    /// Consent, an exact payload and its submission, through the production
    /// coordinator as `CommandSession` drives it. Returns the running transfer.
    func startTransfer() async throws -> Task<ProviderSubmissionResult, Never> {
        try await coordinator.grantConsent(targetToken: "session-1/window-7", allowsImages: false)
        let prepared = try await coordinator.prepare(draft(), targetToken: "session-1/window-7")
        let coordinator = coordinator
        let transfer = Task { await coordinator.submit(prepared) }
        #expect(await eventually { await coordinator.state.inFlightRequestID != nil })
        return transfer
    }
}

// MARK: Local only

@MainActor
@Suite("Connections: remote providers off")
struct ConnectionLocalOnlyTests {
    @Test func aPersistedVerifiedAPIKeySelectionIsNeverRestoredOrReselected() async throws {
        let stored = StoredState()
        let id = stored.addAPIKey(models: [gptModel, gptOther], select: true)
        let before = stored.preferences.load()
        let harness = Harness(remote: false, stored: stored)

        await harness.connections.start()
        #expect(await harness.coordinator.state.connection == nil, "a stored remote selection is not applied")
        #expect(await harness.coordinator.state.selection == nil)
        #expect(harness.connections.activeSelection == nil)
        #expect(harness.connections.selection?.connectionID == id, "the stored choice is still mirrored")
        #expect(harness.connections.hasInactiveStoredSelection)
        #expect(harness.connections.selectableConnections.isEmpty)

        // Reselecting the same or another verified model is refused.
        await harness.connections.select(id, model: gptOther)
        await harness.connections.select(id, model: gptModel)
        guard case .failure = await harness.connections.select(id, modelText: "gpt-test") else {
            Issue.record("selected a remote model while remote providers are off"); return
        }
        #expect(await harness.coordinator.state.connection == nil)
        // Turning remote help off does not delete the stored choice.
        await harness.connections.clearSelection()
        #expect(harness.invalidations.isEmpty)
        #expect(harness.connections.notices[id]?.tone == .warning)

        // Replacing the key, loading models and testing are refused too.
        guard case .failure = await harness.connections.replaceAPIKey(id, apiKey: "sk-other-0123456789abcdefghijklmnop") else {
            Issue.record("replaced a key while remote providers are off"); return
        }
        #expect(harness.secrets.value(.apiKey(id)) == Data(apiKey.utf8))
        await harness.connections.loadModels(id)
        await harness.connections.verify(id, model: gptModel, includeImage: false)
        #expect(harness.connections.capabilities(id, model: gptOther).structuredProposals.isVerified,
                "stored results are shown, not destroyed")

        #expect(stored.preferences.load() == before, "user preferences are unchanged")
        #expect(harness.transport.requests == 0)
    }

    @Test func aPersistedPlanSelectionIsNotRestoredAndItsAccountActionsContactNothing() async throws {
        let stored = StoredState()
        let id = stored.addSignedInPlan(select: gptModel)
        let before = stored.preferences.load()
        let harness = Harness(remote: false, stored: stored)

        await harness.connections.start()
        #expect(await harness.coordinator.state.connection == nil)
        await harness.connections.select(id, model: gptModel)
        #expect(await harness.coordinator.state.connection == nil)

        await harness.connections.signOut(id)
        await harness.connections.remove(id)
        harness.connections.signIn(id)
        #expect(harness.connections.activities.isEmpty)
        #expect(harness.connections.connection(id) != nil, "removal would ask ChatGPT to revoke access")
        #expect(harness.secrets.value(.planTokens(id)) != nil, "tokens are not deleted without revocation")
        #expect(harness.connections.notices[id]?.message.contains("turned off") == true)
        #expect(harness.invalidations.isEmpty)
        #expect(stored.preferences.load() == before)
        #expect(harness.browser.count == 0)
        #expect(harness.transport.requests == 0)
    }

    @Test func removingALocalAPIKeyConnectionStillWorksOffline() async throws {
        let stored = StoredState()
        let id = stored.addAPIKey(models: [gptModel], select: true)
        let harness = Harness(remote: false, stored: stored)
        await harness.connections.start()
        await harness.connections.remove(id)
        #expect(harness.connections.connections.isEmpty)
        #expect(harness.secrets.accounts.isEmpty)
        #expect(harness.invalidations.isEmpty, "nothing was active")
        #expect(harness.transport.requests == 0)
    }

    @Test func remoteProvidersOffBlocksEveryNetworkAction() async throws {
        let harness = Harness(remote: false)
        await harness.connections.start()
        guard case .failure = await harness.connections.addAPIKeyConnection(label: "x", apiKey: apiKey) else {
            Issue.record("added a key while remote providers are off"); return
        }
        await harness.connections.addPlanConnectionAndSignIn()
        #expect(harness.connections.connections.isEmpty)
        #expect(harness.browser.count == 0)
        // The scripted provider still works offline.
        await harness.connections.addScriptedConnection()
        let id = harness.connections.connections[0].id
        await harness.connections.loadModels(id)
        #expect(harness.connections.catalogs[id]?.map(\.id) == [scriptedModel])
        await harness.connections.select(id, model: scriptedModel)
        #expect(harness.connections.activeSelection?.connectionID == id)
        #expect(harness.transport.requests == 0)
    }

    @Test func aPreviousRemoteSelectionIsRestoredWhenRemoteProvidersAreOn() async throws {
        // Positive control for the gate above, from the same stored state.
        let stored = StoredState()
        let id = stored.addAPIKey(models: [gptModel, gptOther], select: true)
        let harness = Harness(stored: stored)
        await harness.connections.start()
        #expect(await harness.coordinator.state.connection?.id == id)
        #expect(harness.connections.activeSelection?.modelID == gptModel)
        #expect(harness.connections.capabilities(id, model: gptOther).structuredProposals.isVerified,
                "results stored by an earlier run are shown for models that are not selected")
        #expect(harness.connections.knownModels(id) == [gptModel, gptOther])
        #expect(await harness.coordinator.state.consent == nil, "consent is never restored")
        #expect(harness.transport.requests == 0)
    }
}

// MARK: Invalidation scope

@MainActor
@Suite("Connections: invalidation scope")
struct ConnectionInvalidationTests {
    @Test func sessionChecksOnlyTheSelectedPlanWithoutSending() async throws {
        let stored = StoredState()
        let other = stored.addSignedInPlan()
        let selected = stored.addSignedInPlan(select: gptModel)
        let harness = Harness(stored: stored)
        let connections = harness.connections
        await connections.start()
        let connection = try #require(connections.activeConnection)
        #expect(!SessionController.isSignedIn(connection, planAccounts: connections.planAccounts))
        await connections.refreshSelectedPlan()
        #expect(connections.planAccounts[other] == nil)
        #expect(connections.planAccounts[selected]?.isSignedIn == true)
        #expect(SessionController.isSignedIn(connection, planAccounts: connections.planAccounts))
        #expect(harness.transport.requests == 0)
    }

    @Test func signingOutOfTheActivePlanAnnouncesAtOnceAndOnlyOnce() async throws {
        let stored = StoredState()
        let plan = stored.addSignedInPlan(select: gptModel)
        let harness = Harness(stored: stored)
        harness.transport.gate(revokePath)
        harness.transport.answer(revokePath, status: 200)
        await harness.connections.start()
        try await harness.coordinator.grantConsent(targetToken: "session-1/window-7", allowsImages: false)

        let signOut = Task { await harness.connections.signOut(plan) }
        #expect(await eventually { harness.transport.waiting(at: revokePath) == 1 })
        // Revocation is still running: sessions already know.
        #expect(harness.invalidations.map(\.reason) == [.signedOut])
        #expect(harness.invalidations.first?.connectionID == plan)
        #expect(await harness.coordinator.state.consent == nil)
        #expect(harness.connections.activities[plan] == .signingOut)

        harness.transport.open(revokePath)
        await signOut.value
        #expect(harness.invalidations.map(\.reason) == [.signedOut], "no second announcement after revocation")
        #expect(harness.secrets.value(.planTokens(plan)) == nil)
        #expect(harness.connections.notices[plan]?.message.contains("confirmed") == true)
        #expect(harness.connections.activities[plan] == nil)
    }

    @Test func aDelayedRevocationOfOneAccountNeverEndsAnotherAccountsTransfer() async throws {
        let stored = StoredState()
        let plan = stored.addSignedInPlan()
        let harness = Harness(steps: [.respond(focusSearch, after: .milliseconds(150))], stored: stored)
        harness.transport.gate(revokePath)
        harness.transport.answer(revokePath, status: 200)
        let scripted = await harness.readyScripted()
        await harness.connections.select(plan, model: gptModel)
        harness.invalidations.removeAll()

        // A: sign-out waits for ChatGPT to confirm revocation.
        let signOut = Task { await harness.connections.signOut(plan) }
        #expect(await eventually { harness.transport.waiting(at: revokePath) == 1 })
        #expect(harness.invalidations.map(\.reason) == [.signedOut])

        // B: the user switches to the scripted connection and starts a transfer.
        await harness.connections.select(scripted, model: scriptedModel)
        #expect(harness.invalidations.map(\.reason) == [.signedOut, .selectionChanged])
        let transfer = try await harness.startTransfer()

        // A's revocation finishes while B's transfer runs.
        harness.transport.open(revokePath)
        await signOut.value
        #expect(harness.invalidations.map(\.reason) == [.signedOut, .selectionChanged], "A's late result says nothing to B")
        let result = await transfer.value
        guard case .success(let proposal) = result.result else { Issue.record("B's transfer ended: \(result.result)"); return }
        #expect(proposal.action == .focus(elementID: "e1"))
        #expect(await harness.coordinator.state.connection?.id == scripted)
        #expect(harness.connections.activeSelection?.connectionID == scripted)
    }

    @Test func removingAnInactivePlanDuringAnotherTransferAnnouncesNothing() async throws {
        let stored = StoredState()
        let plan = stored.addSignedInPlan()
        let harness = Harness(steps: [.respond(focusSearch, after: .milliseconds(100))], stored: stored)
        harness.transport.gate(revokePath)
        harness.transport.answer(revokePath, status: 200)
        await harness.readyScripted()
        harness.invalidations.removeAll()
        let transfer = try await harness.startTransfer()

        let removal = Task { await harness.connections.remove(plan) }
        #expect(await eventually { harness.transport.waiting(at: revokePath) == 1 })
        harness.transport.open(revokePath)
        await removal.value
        #expect(harness.invalidations.isEmpty)
        guard case .success = await transfer.value.result else { Issue.record("the active transfer ended"); return }
        #expect(harness.connections.connection(plan) == nil)
    }

    @Test func removingTheActivePlanAnnouncesBeforeRevocationAndClearsTheSelection() async throws {
        let stored = StoredState()
        let plan = stored.addSignedInPlan(select: gptModel)
        let harness = Harness(stored: stored)
        harness.transport.gate(revokePath)
        harness.transport.answer(revokePath, status: 200)
        await harness.connections.start()

        let removal = Task { await harness.connections.remove(plan) }
        #expect(await eventually { harness.transport.waiting(at: revokePath) == 1 })
        #expect(harness.invalidations.map(\.reason) == [.connectionRemoved])
        #expect(harness.connections.selection == nil)
        #expect(await harness.coordinator.state.connection == nil)
        harness.transport.open(revokePath)
        await removal.value
        #expect(harness.invalidations.count == 1)
        #expect(harness.connections.connections.isEmpty)
        #expect(harness.secrets.accounts.isEmpty)
    }

    @Test func aSelectionChangeEndsTheRunningTransferWithOneAnnouncement() async throws {
        // Replaces the retired per-session controller test: the coordinator
        // drops the late answer and sessions hear about it once.
        let harness = Harness(steps: [.respondIgnoringCancellation(focusSearch, after: .milliseconds(150))])
        let id = await harness.readyScripted()
        harness.invalidations.removeAll()
        let transfer = try await harness.startTransfer()

        await harness.connections.select(id, model: otherModel)
        let result = await transfer.value
        switch result.result {
        case .failure(.cancelled), .failure(.superseded): break
        default: Issue.record("the late answer was delivered: \(result.result)")
        }
        #expect(harness.invalidations.map(\.reason) == [.selectionChanged])
        #expect(harness.invalidations.first?.connectionID == id)
        #expect(await harness.coordinator.state.consent == nil)
        #expect(await harness.scripted.receivedBodies.count == 3, "two capability tests and one transfer; nothing resent")
    }

    @Test func selectingAndClearingAnnounceInvalidation() async throws {
        let harness = Harness()
        await harness.connections.start()
        let id = try await harness.connections.addAPIKeyConnection(label: "Personal", apiKey: apiKey).get()
        let model = try await harness.connections.select(id, modelText: " gpt-test ").get()
        #expect(model.rawValue == "gpt-test")
        #expect(harness.connections.selection?.modelID == model)
        await harness.connections.select(id, model: model)
        await harness.connections.clearSelection()
        #expect(harness.invalidations.map(\.reason) == [.selectionChanged, .selectionCleared])
        #expect(harness.invalidations.last?.connectionID == id)
        #expect(harness.connections.selection == nil)
        guard case .failure = await harness.connections.select(id, modelText: "bad id/with slash") else {
            Issue.record("accepted an invalid model ID"); return
        }
        #expect(harness.transport.requests == 0)
    }
}

// MARK: Capability cache and cleanup

@MainActor
@Suite("Connections: stored results")
struct ConnectionStoredResultTests {
    @Test func replacingTheKeyClearsEveryResultOfTheConnection() async throws {
        let stored = StoredState()
        let id = stored.addAPIKey(models: [gptModel, gptOther], select: true)
        let harness = Harness(stored: stored)
        await harness.connections.start()
        #expect(harness.connections.capabilities(id, model: gptOther).structuredProposals.isVerified)

        let result = await harness.connections.replaceAPIKey(id, apiKey: "sk-new-0123456789abcdefghijklmnop")
        #expect((try? result.get()) != nil)
        #expect(harness.connections.capabilities(id, model: gptModel) == .unverified)
        #expect(harness.connections.capabilities(id, model: gptOther) == .unverified)
        #expect(harness.connections.selection?.capabilities == .unverified)
        #expect(harness.connections.catalogs[id] == nil)
        #expect(harness.invalidations.map(\.reason) == [.credentialReplaced])
        #expect(harness.invalidations.first?.connectionID == id)
        #expect(harness.transport.requests == 0)
    }

    @Test func aKeychainFailureDuringReplacementStillShowsTheClearedResults() async throws {
        let stored = StoredState()
        let id = stored.addAPIKey(models: [gptModel, gptOther], select: true)
        let harness = Harness(stored: stored)
        await harness.connections.start()
        harness.secrets.refusesWrites = true

        guard case .failure = await harness.connections.replaceAPIKey(id, apiKey: "sk-new-0123456789abcdefghijklmnop") else {
            Issue.record("the refused write was reported as success"); return
        }
        #expect(harness.connections.capabilities(id, model: gptOther) == .unverified)
        #expect(harness.connections.selection?.capabilities == .unverified)
        #expect(harness.connections.notices[id]?.tone == .error)
        #expect(harness.invalidations.map(\.reason) == [.credentialReplaceFailed])
    }

    @Test func aMalformedReplacementKeyChangesNothing() async throws {
        let stored = StoredState()
        let id = stored.addAPIKey(models: [gptModel], select: true)
        let harness = Harness(stored: stored)
        await harness.connections.start()
        guard case .failure = await harness.connections.replaceAPIKey(id, apiKey: "short") else {
            Issue.record("accepted a malformed key"); return
        }
        #expect(harness.connections.capabilities(id, model: gptModel).structuredProposals.isVerified)
        #expect(harness.invalidations.isEmpty)
    }

    @Test func testingAnotherModelKeepsTheCurrentSelectionAndConsent() async throws {
        let stored = StoredState()
        let id = stored.addAPIKey(models: [gptModel], select: true)
        let harness = Harness(stored: stored)
        harness.transport.answer("/responses", status: 404, body: #"{"error":{"code":"model_not_found"}}"#)
        await harness.connections.start()
        try await harness.coordinator.grantConsent(targetToken: "session-1/window-7", allowsImages: false)
        let before = await harness.coordinator.state
        await harness.connections.verify(id, model: gptOther, includeImage: false)
        let after = await harness.coordinator.state
        #expect(harness.connections.capabilities(id, model: gptOther).structuredProposals == .unsupported)
        #expect(harness.connections.activeSelection?.modelID == gptModel)
        #expect(after.generation == before.generation)
        #expect(after.consent == before.consent)
        #expect(harness.invalidations.isEmpty)
    }

    @Test func aModelNotFoundRetestReplacesTheEarlierVerifiedResult() async throws {
        let stored = StoredState()
        let id = stored.addAPIKey(models: [gptModel, gptOther], select: true)
        let harness = Harness(stored: stored)
        harness.transport.answer("/responses", status: 404,
                                 body: #"{"error":{"code":"model_not_found","message":"The model does not exist."}}"#)
        await harness.connections.start()

        await harness.connections.verify(id, model: gptModel, includeImage: false)
        #expect(harness.transport.requests(to: "/responses") == 1)
        #expect(harness.connections.capabilities(id, model: gptModel).structuredProposals == .unsupported)
        #expect(harness.connections.activeSelection?.capabilities.structuredProposals == .unsupported)
        #expect(harness.connections.capabilities(id, model: gptOther).structuredProposals.isVerified, "other models keep theirs")
        let notice = try #require(harness.connections.notices[id])
        #expect(notice.tone == .warning)
        #expect(notice.message.contains("not supported"))
        #expect(!notice.message.contains("No result was recorded"))
        #expect(ConnectionPresentation.modelLabel("gpt-test", harness.connections.capabilities(id, model: gptModel))
                == "gpt-test · not supported")
    }

    @Test func aCleanupLeftByAnEarlierRunIsShownAfterRestart() async throws {
        let stored = StoredState()
        let first = Harness(stored: stored)
        await first.connections.start()
        let id = try await first.connections.addAPIKeyConnection(label: "Personal", apiKey: apiKey).get()
        stored.secrets.refusesDeletion = true
        await first.connections.remove(id)
        #expect(first.connections.credentialCleanupPending)

        // Relaunch: a new service and controller over the same stored state.
        let second = Harness(stored: stored)
        await second.connections.start()
        #expect(second.connections.pendingCleanup == [id])
        #expect(second.connections.credentialCleanupPending)

        stored.secrets.refusesDeletion = false
        await second.connections.retryCredentialCleanup()
        #expect(!second.connections.credentialCleanupPending)
        #expect(stored.secrets.accounts.isEmpty)
        #expect(second.transport.requests == 0)
    }

    @Test func aRefusedPlanSignOutCleanupMarksTheConnectionAfterRestart() async throws {
        let stored = StoredState()
        let plan = stored.addSignedInPlan()
        let first = Harness(stored: stored)
        first.transport.answer(revokePath, status: 200)
        await first.connections.start()
        stored.secrets.refusesDeletion = true
        await first.connections.signOut(plan)
        #expect(first.connections.pendingCleanup.contains(plan))

        let second = Harness(stored: stored)
        await second.connections.start()
        #expect(second.connections.pendingCleanup.contains(plan))
        #expect(second.connections.connection(plan) != nil)
    }
}

// MARK: Activities

@MainActor
@Suite("Connections: activities")
struct ConnectionActivityTests {
    @Test func aCancelledModelListDoesNotClobberARemovalInProgress() async throws {
        let stored = StoredState()
        let plan = stored.addSignedInPlan()
        let harness = Harness(stored: stored)
        harness.transport.gate("/models")
        harness.transport.gate(revokePath)
        harness.transport.answer(revokePath, status: 200)
        await harness.connections.start()

        let listing = Task { await harness.connections.loadModels(plan) }
        #expect(await eventually { harness.transport.waiting(at: "/models") == 1 })
        let removal = Task { await harness.connections.remove(plan) }
        #expect(await eventually { harness.transport.waiting(at: revokePath) == 1 })
        #expect(harness.connections.activities[plan] == .removing)

        harness.transport.open("/models")
        await listing.value
        #expect(harness.connections.activities[plan] == .removing, "the list result must not end the removal")
        #expect(harness.connections.notices[plan] == nil)
        #expect(harness.connections.catalogs[plan] == nil)

        harness.transport.open(revokePath)
        await removal.value
        #expect(harness.connections.activities.isEmpty)
        #expect(harness.connections.notices.isEmpty)
        #expect(harness.connections.connections.isEmpty)
    }

    @Test func noModelCanBeChosenWhileTheFirstSignInRuns() async throws {
        let harness = Harness(browserOpens: true, listener: { WaitingListener() })
        await harness.connections.start()
        await harness.connections.addPlanConnectionAndSignIn()
        let id = try #require(harness.connections.connections.first?.id)
        #expect(await eventually { harness.browser.count == 1 })
        #expect(harness.connections.activities[id] == .signingIn)

        guard case .failure = await harness.connections.select(id, modelText: "gpt-test") else {
            Issue.record("a model was chosen during sign-in"); return
        }
        await harness.connections.select(id, model: gptModel)
        #expect(harness.connections.selection == nil)
        #expect(await harness.coordinator.state.connection == nil)

        harness.connections.cancelSignIn(id)
        #expect(await eventually { harness.connections.connections.isEmpty && harness.connections.activities.isEmpty })
        #expect(harness.connections.notice?.message == "Sign-in was cancelled. Nothing changed.")
        #expect(harness.invalidations.isEmpty)
        #expect(harness.transport.requests == 0)
    }

    @Test func aFailedFirstPlanSignInLeavesNothingBehind() async {
        let harness = Harness()
        await harness.connections.start()
        await harness.connections.addPlanConnectionAndSignIn()
        #expect(await eventually { harness.connections.activities.isEmpty && harness.connections.connections.isEmpty })
        #expect(harness.browser.count == 1)
        #expect(harness.connections.notice?.message == "Sign-in was cancelled. Nothing changed.")
        #expect(harness.secrets.accounts.isEmpty)
        #expect(harness.transport.requests == 0)
    }
}

// MARK: Connections

@MainActor
@Suite("Connections controller")
struct ConnectionsControllerTests {
    @Test func apiKeyIsStoredOnlyInTheSecretStore() async throws {
        let harness = Harness()
        await harness.connections.start()
        let result = await harness.connections.addAPIKeyConnection(label: "Personal", apiKey: "  \(apiKey)\n")
        let id = try result.get()
        #expect(harness.secrets.accounts == ["\(id).api-key"])
        #expect(!String(decoding: harness.preferences.raw, as: UTF8.self).contains(apiKey))
        #expect(harness.connections.connections.first?.billingSource == .openAIAPI)
        #expect(harness.transport.requests == 0, "Saving a key sends nothing")
    }

    @Test func malformedKeysAreRejectedWithAMessage() async {
        let harness = Harness()
        let result = await harness.connections.addAPIKeyConnection(label: "x", apiKey: "short key")
        guard case .failure(let error) = result else { Issue.record("accepted"); return }
        #expect(error.message.contains("does not look like an API key"))
        #expect(harness.secrets.accounts.isEmpty)
    }

    @Test func removingTheActiveConnectionDeletesCredentialsAndAnnounces() async throws {
        let harness = Harness()
        await harness.connections.start()
        let id = try await harness.connections.addAPIKeyConnection(label: "Personal", apiKey: apiKey).get()
        await harness.connections.select(id, model: gptModel)
        await harness.connections.remove(id)
        #expect(harness.connections.connections.isEmpty)
        #expect(harness.connections.selection == nil)
        #expect(harness.secrets.accounts.isEmpty)
        #expect(harness.invalidations.last?.reason == .connectionRemoved)
        #expect(harness.invalidations.last?.connectionID == id)
        #expect(harness.transport.requests == 0)
    }

    @Test func aRefusedKeychainDeletionIsReportedAndRetried() async throws {
        let harness = Harness()
        await harness.connections.start()
        let id = try await harness.connections.addAPIKeyConnection(label: "Personal", apiKey: apiKey).get()
        harness.secrets.refusesDeletion = true
        await harness.connections.remove(id)
        #expect(harness.connections.connections.isEmpty)
        #expect(harness.connections.credentialCleanupPending)
        #expect(harness.connections.notice?.tone == .warning)
        harness.secrets.refusesDeletion = false
        await harness.connections.retryCredentialCleanup()
        #expect(!harness.connections.credentialCleanupPending)
        #expect(harness.secrets.accounts.isEmpty)
        #expect(harness.transport.requests == 0)
    }

    @Test func aCapabilityTestThatCannotFinishRecordsNothingAndDoesNotRetry() async throws {
        let harness = Harness()
        await harness.connections.start()
        let id = try await harness.connections.addAPIKeyConnection(label: "Personal", apiKey: apiKey).get()
        await harness.connections.select(id, model: gptModel)
        await harness.connections.verify(id, model: gptModel, includeImage: true)
        #expect(harness.transport.requests == 1)
        #expect(harness.connections.selection?.capabilities == .unverified)
        #expect(harness.connections.notices[id]?.tone == .error)
        #expect(harness.connections.activities[id] == nil)
    }

    @Test func knownModelsCombineSelectionCatalogAndTests() async {
        let harness = Harness()
        let id = await harness.readyScripted()
        await harness.connections.loadModels(id)
        #expect(harness.connections.knownModels(id) == [scriptedModel])
        #expect(harness.connections.capabilities(id, model: scriptedModel).structuredProposals.isVerified)
        #expect(harness.connections.capabilities(id, model: otherModel) == .unverified)
    }
}

// MARK: Presentation

@Suite("Connection presentation")
struct ConnectionPresentationTests {
    @Test func spendingTermsNameTheBillingSource() {
        #expect(ConnectionPresentation.spendingTerms(for: .openAIAPIKey).contains("billed to your OpenAI API account"))
        #expect(ConnectionPresentation.spendingTerms(for: .chatGPTPlan).contains("never switches"))
        #expect(ConnectionPresentation.verificationRequestCount(includeImage: true) == 2)
        #expect(ConnectionPresentation.verificationRequestCount(includeImage: false, includeNumbered: true) == 2)
        #expect(ConnectionPresentation.verificationRequestCount(includeImage: true, includeNumbered: true) == 3)
    }

    @Test func numberedTestDetailNeverClaimsSkippingDropsAVerifiedResult() {
        #expect(ConnectionPresentation.numberedTestDetail(alreadyVerified: true) == "Already verified. Testing again uses one more request.")
        let untested = ConnectionPresentation.numberedTestDetail(alreadyVerified: false)
        #expect(untested.contains("Until this test passes") && !untested.contains("Otherwise"))
    }

    @Test func modelLabelsMarkUntestedAndUnsupportedModels() {
        #expect(ConnectionPresentation.modelLabel("m", verified) == "m")
        #expect(ConnectionPresentation.modelLabel("m", .unverified) == "m · not tested")
        #expect(ConnectionPresentation.modelLabel("m", ModelCapabilities(structuredProposals: .unsupported, imageInput: .unsupported))
                == "m · not supported")
    }

    @Test func signInHelpCoversTheWorkspaceRestrictionWithoutProviderText() {
        let help = ConnectionsController.signInHelp
        #expect(help.contains("Cancel Sign-In"))
        #expect(help.contains("new ChatGPT connection") && help.contains("right workspace"))
        #expect(help.contains("External access"))
        #expect(help.contains("plan usage is a separate permission"))
        #expect(!help.contains("3p_login") && !help.contains("\n"))
        #expect(ProviderFailure.workspaceDenied.userMessage.contains("Nothing was stored"))
    }

    @Test func everyInvalidationExplainsThatNothingIsResent() {
        let reasons: [ConnectionInvalidation.Reason] = [.selectionChanged, .selectionCleared, .connectionRemoved, .signedOut,
                                                        .signedIn, .credentialReplaced, .credentialReplaceFailed]
        for reason in reasons {
            let message = ConnectionInvalidation(reason: reason, generation: ProviderGeneration(1)).message
            #expect(message.contains("Nothing will be resent"))
        }
    }
}

// MARK: Output modes

@MainActor
@Suite("Output mode in connection settings")
struct ConnectionOutputModeTests {
    @Test func switchingTheActiveModelToJSONByInstructionsAnnouncesAndNeedsNewConsent() async throws {
        let harness = Harness(steps: [.respond(focusSearch)])
        let id = await harness.readyScripted()
        try await harness.coordinator.grantConsent(targetToken: "session-1/window-7", allowsImages: false)
        harness.invalidations.removeAll()

        await harness.connections.verify(id, model: scriptedModel, includeImage: false, outputMode: .instructedJSON)
        #expect(harness.invalidations.map(\.reason) == [.outputModeChanged])
        #expect(await harness.coordinator.state.consent == nil)
        let capabilities = harness.connections.capabilities(id, model: scriptedModel)
        #expect(capabilities.outputMode == .instructedJSON && capabilities.structuredProposals.isVerified)
        #expect(capabilities.imageInput == .unverified, "an image result of another mode does not carry over")
        #expect(ConnectionPresentation.modelLabel("m", capabilities) == "m · JSON by instructions")
        #expect(harness.connections.notices[id]?.tone == .info)
        #expect(harness.connections.notices[id]?.message.contains("JSON by instructions") == true)
    }

    @Test func aFailedTestOfAnotherModeKeepsTheVerifiedModeAndConsent() async throws {
        let harness = Harness(steps: [.respond("```json\n\(focusSearch)\n```")])
        let id = await harness.readyScripted()
        try await harness.coordinator.grantConsent(targetToken: "session-1/window-7", allowsImages: false)
        harness.invalidations.removeAll()

        await harness.connections.verify(id, model: scriptedModel, includeImage: true, outputMode: .instructedJSON)
        #expect(harness.invalidations.isEmpty)
        #expect(await harness.coordinator.state.consent != nil)
        #expect(harness.connections.capabilities(id, model: scriptedModel) == harness.connections.activeSelection?.capabilities)
        #expect(harness.connections.capabilities(id, model: scriptedModel).outputMode == .nativeSchema)
        #expect(harness.connections.capabilities(id, model: scriptedModel).imageInput.isVerified)
        let message = try #require(harness.connections.notices[id]?.message)
        #expect(message.contains("not with a valid proposal") && message.contains("is kept"))
        #expect(message.contains("skipped"))
    }

    @Test func aRejectedNativeFormatIsNamedAndOffersTheOtherModeWithoutTryingIt() async throws {
        let stored = StoredState()
        let id = stored.addAPIKey(models: [gptModel], select: true)
        stored.update { $0.verifiedModels = []; $0.selection?.capabilities = .unverified }
        let harness = Harness(stored: stored)
        harness.transport.answer("/responses", status: 400,
                                 body: #"{"error":{"type":"invalid_request_error","param":"text.format"}}"#)
        await harness.connections.start()

        await harness.connections.verify(id, model: gptModel, includeImage: true)
        #expect(harness.transport.requests(to: "/responses") == 1)
        let message = try #require(harness.connections.notices[id]?.message)
        #expect(message.contains("does not accept native structured output"))
        #expect(message.contains("JSON by instructions"))
        #expect(!message.contains("text.format"), "no provider text")
        #expect(harness.connections.capabilities(id, model: gptModel).structuredProposals == .unsupported)
    }

    @Test func accountAccessFailuresAreNotModelResults() async throws {
        let stored = StoredState()
        let id = stored.addAPIKey(models: [gptModel], select: true)
        let harness = Harness(stored: stored)
        harness.transport.answer("/responses", status: 401, body: #"{"error":{"code":"invalid_api_key"}}"#)
        await harness.connections.start()

        await harness.connections.verify(id, model: gptModel, includeImage: false, outputMode: .instructedJSON)
        let notice = try #require(harness.connections.notices[id])
        #expect(notice.message.hasPrefix("Account access:"))
        #expect(notice.tone == .error)
        #expect(harness.connections.capabilities(id, model: gptModel) == verified, "nothing recorded")
        #expect(harness.invalidations.isEmpty)
    }

    @Test func presentationKeepsCategoriesApartAndClaimsNoUnconfirmedDeletion() {
        func summary(_ proposal: ModelVerificationOutcome, mode: ProposalOutputMode = .instructedJSON) -> String {
            ConnectionPresentation.verificationSummary(
                ModelVerificationReport(capabilities: ModelCapabilities(structuredProposals: .unsupported, outputMode: mode),
                                        outputMode: mode, proposal: proposal, image: nil), testedImage: false)
        }
        #expect(summary(.invalidAnswer).contains("not with a valid proposal"))
        #expect(summary(.refused).contains("declined"))
        #expect(summary(.formatUnsupported, mode: .nativeSchema).contains("JSON by instructions"))
        #expect(summary(.formatUnsupported).contains("did not accept the request format"))
        #expect(Set([.invalidAnswer, .refused, .formatUnsupported].map { summary($0) }).count == 3)
        #expect(summary(.refused).contains("Guide keeps working on this Mac"))
        func numbered(_ outcome: ModelVerificationOutcome?) -> String {
            ConnectionPresentation.verificationSummary(
                ModelVerificationReport(capabilities: ModelCapabilities(structuredProposals: verified.structuredProposals),
                                        outputMode: .nativeSchema, proposal: .passed, image: nil, numbered: outcome), testedImage: false)
        }
        #expect(numbered(.passed).contains("Numbered Guide highlights: verified."))
        #expect(numbered(.invalidAnswer).contains("one control at a time"))
        #expect(numbered(.formatUnsupported).contains("one control at a time"))
        #expect(!numbered(nil).contains("Numbered"))
        #expect(ConnectionPresentation.verificationFailure(.notEligible).hasPrefix("Account access:"))
        #expect(ConnectionPresentation.verificationFailure(.quotaExceeded).hasPrefix("Usage limit:"))
        #expect(ConnectionPresentation.verificationFailure(.network(offline: true)).hasPrefix("The test could not finish:"))
        #expect(!ConnectionPresentation.revocation(.unconfirmed).contains("deleted"))
        #expect(ConnectionInvalidation(reason: .outputModeChanged, generation: ProviderGeneration(1)).message
            .contains("Nothing will be resent"))
    }
}
