import Foundation
import os
import Testing
@testable import SwoopKit

// Regression tests for the credential lifecycle of provider accounts: durable
// cleanup markers, restarts during failed deletion and suspended revocation,
// marker ownership between overlapping operations, invalidation before new
// credentials are installed, token sources bound to their credential, and
// what the account snapshot exposes. Everything is synthetic: no network, no
// real keychain, no real listener.

private let lifecycleHostID = "urn:uuid:3f1c4b8e-0000-4000-8000-000000000003"
private let lifecycleKey = "sk-synthetic-ABCDEFGHIJKLMNOP0123456789"
private let lifecycleReplacement = "sk-synthetic-ZYXWVUTSRQPONMLK9876543210"

private func lifecycleAccounts(store: any SecretStore, preferences: InMemoryPreferences,
                               transport: ScriptedTransport,
                               now: @escaping @Sendable () -> Date = Date.init,
                               browser: @escaping BrowserOpener = { _ in false },
                               listener: @escaping CallbackListenerFactory = { () throws(ProviderFailure) in throw .cancelled },
                               jwks: any JSONWebKeySource = StaticKeys(available: []),
                               scripted: ScriptedProvider? = nil) -> ProviderAccounts {
    ProviderAccounts(preferences: preferences, secrets: store, transport: transport, clock: ManualProviderClock(), now: now,
                     browser: browser, callbackListener: listener, jwks: jwks, scripted: scripted)
}

/// Preferences that already hold the host ID used by ``storeSession``.
private func preferencesWithHostID() -> InMemoryPreferences {
    let preferences = InMemoryPreferences()
    var stored = ProviderPreferences()
    stored.planHostID = lifecycleHostID
    preferences.save(stored)
    return preferences
}

/// Stores a signed-in plan session directly, as a completed sign-in would.
private func storeSession(_ store: any SecretStore, connection: ConnectionID, expiresAt: Date,
                          idToken: String? = nil) throws {
    let registration = PlanRegistration(clientID: "oaiapp_synthetic_client", subject: "user-synthetic-1", email: nil,
                                        hostID: lifecycleHostID)
    try store.write(try JSONEncoder().encode(registration), for: .planRegistration(connection))
    let tokens = PlanTokenSet(accessToken: SecretToken("plan-access"), refreshToken: SecretToken("refresh-0"),
                              idToken: idToken.map(SecretToken.init), expiresAt: expiresAt,
                              scopes: Set(PlanConstants.scopes), savedAt: expiresAt)
    try store.write(try tokens.encoded(), for: .planTokens(connection))
}

private func failureOf<T>(_ operation: () async throws(ProviderFailure) -> T) async -> ProviderFailure? {
    do throws(ProviderFailure) {
        _ = try await operation()
        return nil
    } catch {
        return error
    }
}

private func fields(_ request: URLRequest) -> [String: String] { FakeAuthorizationServer.form(request.httpBody ?? Data()) }

private func items(of url: URL) -> [String: String] {
    Dictionary((URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []).map { ($0.name, $0.value ?? "") },
               uniquingKeysWith: { first, _ in first })
}

/// Runs `operation` to completion from synchronous code that sits on the
/// accounts actor (a keychain write), the way a concurrent caller would
/// interleave there. Bounded so a broken test fails instead of hanging.
private func runWhileBlocked(_ operation: @escaping @Sendable () async -> Void) -> Bool {
    let done = DispatchSemaphore(value: 0)
    Task.detached {
        await operation()
        done.signal()
    }
    return done.wait(timeout: .now() + 5) == .success
}

private let verifiedNow = ModelCapabilities(structuredProposals: .verified(on: Date(timeIntervalSince1970: 1_800_000_000)),
                                            imageInput: .unverified)

/// A transport that answers the authorization server and holds revocations at `gate`.
private func revocationGated(_ server: FakeAuthorizationServer, gate: ProviderTestGate) -> ScriptedTransport {
    let auth = server.transport
    return ScriptedTransport { request throws(ProviderFailure) in
        if request.url == PlanConstants.revocationURL { await gate.wait() }
        return try await auth.send(request)
    }
}

// MARK: - Durable cleanup

@Suite("Credential cleanup is recorded before anything is deleted or awaited")
struct DurableCredentialCleanupTests {
    @Test("A removal is recorded with its cleanup before revocation; a restart while deletion failed and revocation waits finishes it")
    func removalSurvivesRestartDuringRevocation() async throws {
        let server = try FakeAuthorizationServer()
        let gate = ProviderTestGate()
        let store = FailingSecretStore()
        let preferences = preferencesWithHostID()
        let accounts = lifecycleAccounts(store: store, preferences: preferences, transport: revocationGated(server, gate: gate))
        let plan = await accounts.addPlanConnection(label: "Plan")
        try storeSession(store, connection: plan.id, expiresAt: Date().addingTimeInterval(3_600))
        store.failDeletes([.planTokens, .planRegistration])

        let removal = Task { await accounts.remove(plan.id) }
        #expect(await eventually { gate.arrivals == 1 })
        // The app quits here: revocation is still waiting and both deletions failed.
        let stored = preferences.load()
        #expect(stored.connections.isEmpty)
        #expect(stored.pendingCredentialCleanup == [plan.id])

        let restarted = lifecycleAccounts(store: store, preferences: preferences, transport: .refusingAll())
        #expect(await restarted.snapshot.pendingCredentialCleanup == [plan.id])
        await restarted.restore()
        #expect(await restarted.snapshot.pendingCredentialCleanup == [plan.id])
        store.failDeletes([])
        #expect(await restarted.retryCredentialCleanup().isEmpty)
        #expect(store.base.accounts.isEmpty)
        #expect(preferences.load().pendingCredentialCleanup.isEmpty)

        gate.open()
        #expect(!gate.expired)
        #expect(await removal.value?.credentialsDeleted == false)
    }

    @Test("A sign-out is recorded before it awaits revocation; after a restart the leftover tokens are disabled before restore and give no ID token hint")
    func signOutSurvivesRestartDuringRevocation() async throws {
        let server = try FakeAuthorizationServer()
        let gate = ProviderTestGate()
        let store = FailingSecretStore()
        let preferences = preferencesWithHostID()
        let accounts = lifecycleAccounts(store: store, preferences: preferences, transport: revocationGated(server, gate: gate))
        let plan = await accounts.addPlanConnection(label: "Plan")
        try storeSession(store, connection: plan.id, expiresAt: Date().addingTimeInterval(3_600), idToken: "h.i.nt")
        store.failDeletes([.planTokens])

        let signOut = Task { await accounts.signOut(plan.id) }
        #expect(await eventually { gate.arrivals == 1 })
        #expect(preferences.load().pendingCredentialCleanup == [plan.id])

        // Restart while revocation waits. Before restore() runs, nothing is handed out.
        let opened = OSAllocatedUnfairLock<[URL]>(initialState: [])
        let transport = ScriptedTransport.refusingAll()
        let restarted = lifecycleAccounts(store: store, preferences: preferences, transport: transport,
                                          browser: { url in opened.withLock { $0.append(url) }; return false },
                                          listener: { () throws(ProviderFailure) -> any CallbackListening in
                                              FakeCallbackListener()
                                          })
        #expect(await failureOf { () throws(ProviderFailure) in try await restarted.listModels(plan.id) } == .credentialStorage)
        #expect(transport.requests.isEmpty)
        #expect(await restarted.planSummary(plan.id).isSignedIn == false)
        // A new sign-in reuses the registration but never offers the disabled ID token as a hint.
        #expect(await failureOf { () throws(ProviderFailure) in try await restarted.signIn(plan.id) } == .cancelled)
        let url = try #require(opened.withLock { $0.first })
        #expect(items(of: url)["client_id"] == "oaiapp_synthetic_client")
        #expect(items(of: url)["id_token_hint"] == nil)

        gate.open()
        #expect(!gate.expired)
        #expect(await signOut.value.credentialsDeleted == false)
        store.failDeletes([])
        #expect(await restarted.retryCredentialCleanup().isEmpty)
        #expect(await failureOf { () throws(ProviderFailure) in try await restarted.listModels(plan.id) } == .notSignedIn)
    }

    @Test("A disabled session never supplies an ID token hint")
    func disabledSessionGivesNoHint() async throws {
        let store = InMemorySecretStore()
        let connection = ConnectionID()
        try storeSession(store, connection: connection, expiresAt: Date().addingTimeInterval(3_600), idToken: "h.i.nt")
        let enabled = PlanSessionManager(store: store, transport: ScriptedTransport.refusingAll())
        #expect(await enabled.idTokenHint(for: connection)?.value == "h.i.nt")
        await enabled.disable(connection)
        #expect(await enabled.idTokenHint(for: connection) == nil)
        let reconstructed = PlanSessionManager(store: store, transport: ScriptedTransport.refusingAll(), disabled: [connection])
        #expect(await reconstructed.idTokenHint(for: connection) == nil)
        await #expect(throws: ProviderFailure.credentialStorage) { try await reconstructed.accessToken(for: connection) }
    }

    @Test("A refresh whose tokens can be neither stored nor deleted records the cleanup; it survives a restart until it succeeds")
    func refreshFailureIsRecorded() async throws {
        let server = try FakeAuthorizationServer()
        let store = FailingSecretStore()
        let preferences = preferencesWithHostID()
        let late = server.now.addingTimeInterval(3_590)
        let accounts = lifecycleAccounts(store: store, preferences: preferences, transport: server.transport, now: { late })
        let plan = await accounts.addPlanConnection(label: "Plan")
        try storeSession(store, connection: plan.id, expiresAt: server.now.addingTimeInterval(3_600))
        store.failWrites([.planTokens])
        store.failDeletes([.planTokens])

        #expect(await failureOf { () throws(ProviderFailure) in try await accounts.listModels(plan.id) } == .credentialStorage)
        #expect(server.refreshCount == 1)
        #expect(preferences.load().pendingCredentialCleanup == [plan.id])
        #expect(await accounts.snapshot.pendingCredentialCleanup == [plan.id])

        let restarted = lifecycleAccounts(store: store, preferences: preferences, transport: server.transport, now: { late })
        await restarted.restore()
        #expect(await failureOf { () throws(ProviderFailure) in try await restarted.listModels(plan.id) } == .credentialStorage)
        #expect(server.refreshCount == 1)
        store.failDeletes([])
        #expect(await restarted.retryCredentialCleanup().isEmpty)
        #expect(await restarted.snapshot.pendingCredentialCleanup.isEmpty)
        #expect(await failureOf { () throws(ProviderFailure) in try await restarted.listModels(plan.id) } == .notSignedIn)
    }
}

// MARK: - Marker ownership

@Suite("Only the latest operation clears a cleanup marker")
struct CleanupMarkerOwnershipTests {
    @Test("An older sign-out that finishes after a newer removal cannot clear the removal's registration cleanup")
    func olderSignOutKeepsRemovalMarker() async throws {
        let server = try FakeAuthorizationServer()
        let gate = ProviderTestGate()
        let store = FailingSecretStore()
        let preferences = preferencesWithHostID()
        let accounts = lifecycleAccounts(store: store, preferences: preferences, transport: revocationGated(server, gate: gate))
        let plan = await accounts.addPlanConnection(label: "Plan")
        try storeSession(store, connection: plan.id, expiresAt: Date().addingTimeInterval(3_600))

        let signOut = Task { await accounts.signOut(plan.id) }
        #expect(await eventually { gate.arrivals == 1 })
        store.failDeletes([.planRegistration])
        let removal = await accounts.remove(plan.id)
        #expect(removal?.credentialsDeleted == false)
        #expect(preferences.load().pendingCredentialCleanup == [plan.id])

        gate.open()
        #expect(!gate.expired)
        #expect(await signOut.value.credentialsDeleted)
        #expect(preferences.load().pendingCredentialCleanup == [plan.id])
        #expect(await accounts.snapshot.pendingCredentialCleanup == [plan.id])
        #expect(try store.read(.planRegistration(plan.id)) != nil)

        store.failDeletes([])
        let restarted = lifecycleAccounts(store: store, preferences: preferences, transport: .refusingAll())
        await restarted.restore()
        #expect(store.base.accounts.isEmpty)
        #expect(preferences.load().pendingCredentialCleanup.isEmpty)
    }

    @Test("A sign-out whose deletion failed and that resumes after a newer sign-in leaves the new session usable across restart")
    func signInDuringSuspendedSignOut() async throws {
        let server = try FakeAuthorizationServer()
        let gate = ProviderTestGate()
        let store = FailingSecretStore()
        let preferences = preferencesWithHostID()
        let now = server.now
        let listener = OSAllocatedUnfairLock<FakeCallbackListener?>(initialState: nil)
        let accounts = lifecycleAccounts(
            store: store, preferences: preferences, transport: revocationGated(server, gate: gate), now: { now },
            browser: { url in
                let query = items(of: url)
                server.expectNonce(query["nonce"] ?? "")
                listener.withLock { $0 }?.deliver(["state": query["state"] ?? "", "code": "code-1",
                                                   "client_id": "oaiapp_synthetic_client"])
                return true
            },
            listener: { () throws(ProviderFailure) -> any CallbackListening in
                let created = FakeCallbackListener()
                listener.withLock { $0 = created }
                return created
            },
            jwks: StaticKeys(available: [server.key.jwk]))
        let plan = await accounts.addPlanConnection(label: "Plan")
        try storeSession(store, connection: plan.id, expiresAt: now.addingTimeInterval(3_600))
        store.failDeletes([.planTokens])

        let signOut = Task { await accounts.signOut(plan.id) }
        #expect(await eventually { gate.arrivals == 1 })
        store.failDeletes([])
        let summary = try await accounts.signIn(plan.id)
        #expect(summary.isSignedIn)
        #expect(preferences.load().pendingCredentialCleanup.isEmpty)

        gate.open()
        #expect(!gate.expired)
        #expect(await signOut.value.credentialsDeleted == false)
        #expect(preferences.load().pendingCredentialCleanup.isEmpty)
        #expect(await accounts.snapshot.pendingCredentialCleanup.isEmpty)

        let restarted = lifecycleAccounts(store: store, preferences: preferences, transport: .refusingAll(), now: { now })
        await restarted.restore()
        #expect(await restarted.planSummary(plan.id).isSignedIn)
        #expect(try store.read(.planTokens(plan.id)) != nil)
    }
}

// MARK: - New credentials

@Suite("Work bound to earlier credentials never sees new ones")
struct NewCredentialIsolationTests {
    @Test("A sign-in ends consent and forgets capabilities of a new account before its tokens are stored")
    func signInInvalidatesBeforeStoring() async throws {
        let server = try FakeAuthorizationServer()
        let store = FailingSecretStore()
        let preferences = InMemoryPreferences()
        let connection = ProviderConnection(kind: .chatGPTPlan, label: "Plan")
        let model = ModelID("gpt-synthetic")!
        let verified = ModelSelection(connectionID: connection.id, modelID: model, capabilities: verifiedNow)
        var seeded = ProviderPreferences()
        seeded.connections = [connection]
        seeded.selection = verified
        seeded.verifiedModels = [verified]
        seeded.planHostID = lifecycleHostID
        preferences.save(seeded)

        let now = server.now
        let listener = FakeCallbackListener()
        let accounts = lifecycleAccounts(
            store: store, preferences: preferences, transport: server.transport, now: { now },
            browser: { url in
                let query = items(of: url)
                server.expectNonce(query["nonce"] ?? "")
                listener.deliver(["state": query["state"] ?? "", "code": "code-1", "client_id": "oaiapp_synthetic_client"])
                return true
            },
            listener: { listener }, jwks: StaticKeys(available: [server.key.jwk]))
        await accounts.restore()
        try await accounts.coordinator.grantConsent(targetToken: "t", allowsImages: false)
        let before = await accounts.coordinator.generation

        struct AtWrite: Sendable {
            var state: ProviderCoordinator.State?
            var preferences: ProviderPreferences?
        }
        let atWrite = OSAllocatedUnfairLock(initialState: AtWrite())
        let coordinator = accounts.coordinator
        store.onWrite { key in
            guard key == .planTokens(connection.id) else { return }
            atWrite.withLock { $0.preferences = preferences.load() }
            _ = runWhileBlocked {
                let state = await coordinator.state
                atWrite.withLock { $0.state = state }
            }
        }
        #expect(try await accounts.signIn(connection.id).isSignedIn)

        let seen = atWrite.withLock { $0 }
        let state = try #require(seen.state)
        #expect(state.consent == nil && state.generation > before)
        #expect(state.selection?.capabilities == .unverified)
        let stored = try #require(seen.preferences)
        #expect(stored.verifiedModels.isEmpty)
        #expect(stored.selection?.capabilities == .unverified)
        #expect(await accounts.snapshot.verifiedModels.isEmpty)
    }

    @Test("A sign-out that starts after the tokens were stored makes the sign-in fail, not report a session that is gone")
    func signOutAfterStoreIsNotSuccess() async throws {
        let server = try FakeAuthorizationServer()
        let store = FailingSecretStore()
        let preferences = preferencesWithHostID()
        let now = server.now
        let listener = FakeCallbackListener()
        let accounts = lifecycleAccounts(
            store: store, preferences: preferences, transport: server.transport, now: { now },
            browser: { url in
                let query = items(of: url)
                server.expectNonce(query["nonce"] ?? "")
                listener.deliver(["state": query["state"] ?? "", "code": "code-1", "client_id": "oaiapp_synthetic_client"])
                return true
            },
            listener: { listener }, jwks: StaticKeys(available: [server.key.jwk]))
        let plan = await accounts.addPlanConnection(label: "Plan")
        let id = plan.id

        // While the new tokens are being written, a sign-out starts.
        let signOut = OSAllocatedUnfairLock<Task<CredentialRemovalOutcome, Never>?>(initialState: nil)
        store.onWrite { key in
            guard key == .planTokens(id), signOut.withLock({ $0 }) == nil else { return }
            signOut.withLock { $0 = Task.detached { await accounts.signOut(id) } }
            _ = runWhileBlocked {
                _ = await eventually { await accounts.snapshot.credentialCleanupInProgress.contains(id) }
            }
        }
        let result = await failureOf { () throws(ProviderFailure) in try await accounts.signIn(id) }
        #expect(result == .cancelled)
        let outcome = try #require(signOut.withLock { $0 })
        #expect(await outcome.value.credentialsDeleted)
        #expect(await accounts.planSummary(id).isSignedIn == false)
        #expect(try store.read(.planTokens(id)) == nil)
    }

    @Test("A token source created before a sign-in gets nothing after it, even while waiting for a refresh")
    func planSourceBoundToSession() async throws {
        let server = try FakeAuthorizationServer()
        let gate = ProviderTestGate()
        let auth = server.transport
        let transport = ScriptedTransport { request throws(ProviderFailure) in
            if fields(request)["grant_type"] == "refresh_token" { await gate.wait() }
            return try await auth.send(request)
        }
        let store = InMemorySecretStore()
        let connection = ConnectionID()
        try storeSession(store, connection: connection, expiresAt: server.now.addingTimeInterval(3_600))
        let late = server.now.addingTimeInterval(3_590)
        let manager = PlanSessionManager(store: store, transport: transport, clock: ManualProviderClock(), now: { late })

        let idle = manager.tokenSource(for: connection)
        let waiting = Task { await failureOf { () throws(ProviderFailure) in
            try await manager.tokenSource(for: connection).bearerToken()
        } }
        #expect(await eventually { gate.arrivals == 1 })
        let fresh = PlanTokenSet(accessToken: SecretToken("signed-in-again"), refreshToken: SecretToken("refresh-new"),
                                 idToken: nil, expiresAt: server.now.addingTimeInterval(7_200),
                                 scopes: Set(PlanConstants.scopes), savedAt: server.now)
        try await manager.storeSignIn(PlanRegistration(clientID: "oaiapp_synthetic_client", subject: "user-synthetic-1",
                                                       email: nil, hostID: lifecycleHostID), tokens: fresh, for: connection)
        gate.open()
        #expect(!gate.expired)
        #expect(await waiting.value == .cancelled)
        #expect(await failureOf { () throws(ProviderFailure) in try await idle.bearerToken() } == .cancelled)
        #expect(try await manager.tokenSource(for: connection).bearerToken().value == "signed-in-again")
    }

    /// Reads the key only after `gate` opens, like a slow keychain.
    private struct SlowKeySource: BearerTokenSource {
        let base: APIKeyTokenSource
        let gate: ProviderTestGate

        func bearerToken() async throws(ProviderFailure) -> SecretToken {
            await gate.wait()
            return try await base.bearerToken()
        }
    }

    @Test("A key read that finishes after the credential epoch advanced is never handed out")
    func gatedSourceRejectsLateRead() async throws {
        let store = InMemorySecretStore()
        let connection = ConnectionID()
        try store.write(Data(lifecycleKey.utf8), for: .apiKey(connection))
        let credentialGate = CredentialGate()
        let slow = ProviderTestGate()
        let source = credentialGate.bind(SlowKeySource(base: APIKeyTokenSource(store: store, connection: connection), gate: slow),
                                         to: connection)
        let read = Task { await failureOf { () throws(ProviderFailure) in try await source.bearerToken() } }
        #expect(await eventually { slow.arrivals == 1 })
        credentialGate.advance(connection)
        try store.write(Data(lifecycleReplacement.utf8), for: .apiKey(connection))
        slow.open()
        #expect(!slow.expired)
        #expect(await read.value == .cancelled)

        let current = credentialGate.bind(APIKeyTokenSource(store: store, connection: connection), to: connection)
        #expect(try await current.bearerToken().value == lifecycleReplacement)
        credentialGate.setBlocked(connection, true)
        let blocked = credentialGate.bind(APIKeyTokenSource(store: store, connection: connection), to: connection)
        #expect(await failureOf { () throws(ProviderFailure) in try await blocked.bearerToken() } == .credentialStorage)
    }

    @Test("Consent and a verified result that reach the coordinator while a key is replaced do not survive the replacement")
    func replaceKeyClearsInterleavedCoordinatorState() async throws {
        let store = FailingSecretStore()
        let accounts = lifecycleAccounts(store: store, preferences: InMemoryPreferences(), transport: .refusingAll())
        let key = try await accounts.addAPIKeyConnection(label: "Key", apiKey: lifecycleKey)
        let model = ModelID("gpt-synthetic")!
        await accounts.select(key.id, model: model)
        let coordinator = accounts.coordinator
        let connection = try #require(await coordinator.state.connection)

        let interleaved = OSAllocatedUnfairLock(initialState: false)
        store.onWrite { written in
            guard written == .apiKey(key.id) else { return }
            // A test under the old key recorded its result and the user granted consent meanwhile.
            let finished = runWhileBlocked {
                await coordinator.select(connection, ModelSelection(connectionID: key.id, modelID: model, capabilities: verifiedNow))
                try? await coordinator.grantConsent(targetToken: "t", allowsImages: false)
            }
            interleaved.withLock { $0 = finished }
        }
        try await accounts.replaceAPIKey(key.id, apiKey: lifecycleReplacement)
        #expect(interleaved.withLock { $0 })

        let state = await coordinator.state
        #expect(state.consent == nil)
        #expect(state.selection?.capabilities == .unverified)
        await #expect(throws: ProviderFailure.consentRequired) {
            try await coordinator.prepare(ProposalFixtures.draft(), targetToken: "t")
        }
    }

    @Test("Exchanged tokens that are discarded before they are stored are revoked")
    func discardedSignInIsRevoked() async throws {
        let server = try FakeAuthorizationServer()
        let auth = server.transport
        let gate = ProviderTestGate()
        let transport = ScriptedTransport { request throws(ProviderFailure) in
            if fields(request)["grant_type"] == "authorization_code" { await gate.wait() }
            return try await auth.send(request)
        }
        let store = InMemorySecretStore()
        let now = server.now
        let clock = ManualProviderClock()
        let manager = PlanSessionManager(store: store, transport: transport, clock: clock, now: { now })
        let listener = FakeCallbackListener()
        let flow = PlanSignInFlow(
            manager: manager, tokenClient: PlanTokenClient(transport: transport),
            validator: IDTokenValidator(keys: StaticKeys(available: [server.key.jwk])),
            startListener: { listener }, openBrowser: { url in
                let query = items(of: url)
                server.expectNonce(query["nonce"] ?? "")
                listener.deliver(["state": query["state"] ?? "", "code": "code-1", "client_id": "oaiapp_synthetic_client"])
                return true
            }, clock: clock, now: { now }, agentName: "Swoop")
        let connection = ConnectionID()
        let signIn = Task { await failureOf { () throws(ProviderFailure) in
            try await flow.signIn(connection: connection, hostID: lifecycleHostID)
        } }
        #expect(await eventually { gate.arrivals == 1 })
        #expect(await manager.signOut(connection).revocation == .nothingToRevoke)
        gate.open()
        #expect(!gate.expired)
        #expect(await signIn.value == .cancelled)
        #expect(store.accounts.isEmpty)
        let revoked = transport.requests.filter { $0.url == PlanConstants.revocationURL }.map { fields($0)["token"] }
        #expect(revoked == ["synthetic-refresh-1"])
    }

    @Test("A verification whose caller is already cancelled sends nothing")
    func preCancelledVerificationSendsNothing() async throws {
        let transport = ScriptedTransport { _ throws(ProviderFailure) in HTTPFixtures.completed(text: ProposalFixtures.focusSearch) }
        let accounts = lifecycleAccounts(store: InMemorySecretStore(), preferences: InMemoryPreferences(), transport: transport)
        let key = try await accounts.addAPIKeyConnection(label: "Key", apiKey: lifecycleKey)
        let started = ProviderTestGate()
        let verification = Task {
            await started.wait()
            return await failureOf { () throws(ProviderFailure) in
                try await accounts.verify(key.id, model: ModelID("gpt-synthetic")!, includeImage: true)
            }
        }
        #expect(await eventually { started.arrivals == 1 })
        verification.cancel()
        started.open()
        #expect(await verification.value == .cancelled)
        #expect(transport.requests.isEmpty)
    }
}

// MARK: - Snapshot and rename

@Suite("The account snapshot shows what settings needs")
struct AccountSnapshotTests {
    @Test("The snapshot lists every verified model and pending cleanup; the old initializer still works")
    func snapshotExposesResultsAndCleanup() async throws {
        let provider = ScriptedProvider(steps: [.respond(ProposalFixtures.focusSearch)], repeatsLastStep: true)
        let store = FailingSecretStore()
        let accounts = lifecycleAccounts(store: store, preferences: InMemoryPreferences(), transport: .refusingAll(),
                                         scripted: provider)
        let scripted = await accounts.addScriptedConnection()
        let model = ScriptedProvider.defaultModels[0].id
        _ = try await accounts.verify(scripted.id, model: model, includeImage: false)
        let snapshot = await accounts.snapshot
        #expect(snapshot.verifiedModels.map(\.modelID) == [model])
        #expect(snapshot.verifiedModels.first?.capabilities.structuredProposals.isVerified == true)
        #expect(snapshot.selection == nil)

        let key = try await accounts.addAPIKeyConnection(label: "Key", apiKey: lifecycleKey)
        store.failDeletes([.apiKey])
        await accounts.remove(key.id)
        #expect(await accounts.snapshot.pendingCredentialCleanup == [key.id])

        let legacy = ProviderAccounts.Snapshot(connections: [], selection: nil)
        #expect(legacy.verifiedModels.isEmpty && legacy.pendingCredentialCleanup.isEmpty)
    }

    @Test("Renaming the selected connection updates the coordinator's connection")
    func renameReachesCoordinator() async throws {
        let accounts = lifecycleAccounts(store: InMemorySecretStore(), preferences: InMemoryPreferences(), transport: .refusingAll())
        let key = try await accounts.addAPIKeyConnection(label: "Key", apiKey: lifecycleKey)
        let other = try await accounts.addAPIKeyConnection(label: "Other", apiKey: lifecycleReplacement)
        let model = ModelID("gpt-synthetic")!
        await accounts.select(key.id, model: model)
        await accounts.rename(key.id, to: "Renamed")
        let state = await accounts.coordinator.state
        #expect(state.connection?.label == "Renamed")
        #expect(state.selection?.modelID == model)
        // Renaming another connection leaves the coordinator alone.
        let generation = state.generation
        await accounts.rename(other.id, to: "Other renamed")
        #expect(await accounts.coordinator.state.connection?.label == "Renamed")
        #expect(await accounts.coordinator.generation == generation)
    }
}
