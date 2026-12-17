import Combine
import Foundation
import os
import Security
import Testing
@testable import SwoopKit

// Controller regressions for reproduced interleavings: a removal that must not
// deselect a newer selection, Settings state after a refused token refresh, a
// sign-in cancelled at once, a failed re-sign-in that already ended the scope,
// a rename while remote providers are off and a key replacement that finishes
// after a removal. No network, keychain, socket or browser.

/// A clock whose next ``now()`` after ``arm()`` blocks the calling thread
/// until ``release()`` (at most five seconds): an actor that reads it first is
/// held, so calls queued behind it run in a known order.
final class ControllerBlockingClock: ProviderClock {
    private struct State {
        var armed = false
        var blocking = false
    }

    private let base = SystemProviderClock()
    private let state = OSAllocatedUnfairLock(initialState: State())
    private let gate = DispatchSemaphore(value: 0)

    func arm() { state.withLock { $0.armed = true } }
    var isBlocking: Bool { state.withLock { $0.blocking } }
    func release() { gate.signal() }

    func now() -> UInt64 {
        let block = state.withLock { state -> Bool in
            guard state.armed else { return false }
            state.armed = false
            state.blocking = true
            return true
        }
        if block {
            _ = gate.wait(timeout: .now() + 5)
            state.withLock { $0.blocking = false }
        }
        return base.now()
    }

    func sleep(until deadline: UInt64) async throws { try await base.sleep(until: deadline) }
}

private let raceHost = "urn:uuid:3f1c4b8e-0000-4000-8000-00000000000a"
private let raceClient = "oaiapp_race_client"
private let raceSubject = "user-race-1"

/// Stores a plan registration bound to `raceHost` and tokens expiring at `expiresAt`.
private func seedRacePlan(_ connection: ConnectionID, in secrets: MemorySecrets, expiresAt: Date) {
    let registration = PlanRegistration(clientID: raceClient, subject: raceSubject, email: "person@example.com",
                                        hostID: raceHost)
    let tokens = PlanTokenSet(accessToken: SecretToken("access-token-value"), refreshToken: SecretToken("refresh-token-value"),
                              idToken: nil, expiresAt: expiresAt, scopes: Set(PlanConstants.scopes), savedAt: Date())
    try! secrets.write(try! JSONEncoder().encode(registration), for: .planRegistration(connection))
    try! secrets.write(try! tokens.encoded(), for: .planTokens(connection))
}

/// An RSA key generated in memory to sign synthetic ID tokens.
private struct RaceSigningKey: @unchecked Sendable {
    let privateKey: SecKey
    let jwk: RSAJSONWebKey

    init() throws {
        let attributes: [String: Any] = [kSecAttrKeyType as String: kSecAttrKeyTypeRSA, kSecAttrKeySizeInBits as String: 2048]
        var error: Unmanaged<CFError>?
        guard let key = SecKeyCreateRandomKey(attributes as CFDictionary, &error),
              let publicKey = SecKeyCopyPublicKey(key),
              let der = SecKeyCopyExternalRepresentation(publicKey, &error) as Data? else { throw CancellationError() }
        privateKey = key
        var bytes = [UInt8](der)[...]
        func length() -> Int {
            let first = bytes.removeFirst()
            if first < 0x80 { return Int(first) }
            var value = 0
            for _ in 0..<Int(first & 0x7F) { value = value << 8 | Int(bytes.removeFirst()) }
            return value
        }
        func integer() -> Data {
            _ = bytes.removeFirst()
            let count = length()
            defer { bytes = bytes.dropFirst(count) }
            return Data(bytes.prefix(count))
        }
        _ = bytes.removeFirst()
        _ = length()
        let modulus = integer()
        jwk = RSAJSONWebKey(keyID: "race-key", modulus: modulus, exponent: integer())
    }

    func sign(_ claims: [String: Any]) -> String {
        func encode(_ object: Any) -> String {
            AuthorizationAttempt.base64URL(try! JSONSerialization.data(withJSONObject: object))
        }
        let input = "\(encode(["alg": "RS256", "kid": jwk.keyID, "typ": "JWT"])).\(encode(claims))"
        let signature = SecKeyCreateSignature(privateKey, .rsaSignatureMessagePKCS1v15SHA256, Data(input.utf8) as CFData,
                                              nil)! as Data
        return "\(input).\(AuthorizationAttempt.base64URL(signature))"
    }
}

private struct RaceKeys: JSONWebKeySource {
    let available: [RSAJSONWebKey]
    func keys(refresh: Bool) async throws(ProviderFailure) -> [RSAJSONWebKey] { available }
}

/// Delivers the browser's callback once the authorize URL is opened.
private final class RaceListener: CallbackListening, @unchecked Sendable {
    let port: UInt16 = 1455
    private let query = OSAllocatedUnfairLock<[String: String]?>(initialState: nil)

    func deliver(_ value: [String: String]) { query.withLock { $0 = value } }

    func callback() async throws(ProviderFailure) -> [String: String] {
        for _ in 0..<2_000 {
            if let value = query.withLock({ $0 }) { return value }
            if Task.isCancelled { throw .cancelled }
            try? await Task.sleep(nanoseconds: 1_000_000)
        }
        throw .timedOut
    }

    func close() {}
}

@MainActor
@Suite("Connections: reproduced races")
struct ConnectionRaceTests {
    @Test func retryDuringSignOutReportsPendingCleanup() async throws {
        let clock = ControllerBlockingClock()
        let accounts = ProviderAccounts(preferences: MemoryPreferences(), secrets: MemorySecrets(), transport: FakeTransport(),
                                        clock: clock, browser: { _ in false }, callbackListener: { InertListener() })
        let controller = ConnectionsController(
            accounts: accounts, configuration: .init(remoteProvidersEnabled: true, offersScriptedProvider: false))
        await controller.start()
        let plan = await accounts.addPlanConnection(label: "Plan")
        let coordinator = accounts.coordinator
        clock.arm()
        defer { clock.release() }
        let holder = Task.detached { _ = try? await coordinator.prepare(draft(), targetToken: "test") }
        #expect(await eventually { clock.isBlocking })
        let signOut = Task.detached { await accounts.signOut(plan.id) }
        #expect(await eventually { await accounts.snapshot.credentialCleanupInProgress.contains(plan.id) })
        await controller.retryCredentialCleanup()
        // Owned by the running sign-out: not a failure, so no Keychain warning or retry button.
        #expect(controller.pendingCleanup.isEmpty)
        #expect(controller.cleanupInProgress == [plan.id])
        #expect(!controller.credentialCleanupPending)
        #expect(controller.notice?.message == "Cleanup is waiting for an account change to finish.")
        clock.release()
        await holder.value
        _ = await signOut.value
    }

    @Test func removingAWhileBIsSelectedNeverDeselectsB() async throws {
        let clock = ControllerBlockingClock()
        let secrets = MemorySecrets()
        let accounts = ProviderAccounts(preferences: MemoryPreferences(), secrets: secrets, transport: FakeTransport(),
                                        clock: clock, browser: { _ in false }, callbackListener: { InertListener() },
                                        scripted: ScriptedProvider(steps: []))
        let controller = ConnectionsController(
            accounts: accounts, configuration: .init(remoteProvidersEnabled: true, offersScriptedProvider: true))
        await controller.start()
        await controller.addScriptedConnection()
        await controller.addScriptedConnection()
        let a = controller.connections[0].id, b = controller.connections[1].id
        await controller.select(a, model: scriptedModel)

        // Hold the coordinator, then queue: the removal's check of A, then B's selection.
        clock.arm()
        let coordinator = accounts.coordinator
        let holder = Task.detached(priority: .medium) { _ = try? await coordinator.prepare(draft(), targetToken: "t") }
        #expect(await eventually { clock.isBlocking })
        let removal = Task(priority: .medium) { await controller.remove(a) }
        #expect(await eventually { controller.activities[a] == .removing })
        let selectB = Task.detached(priority: .medium) { await accounts.select(b, model: scriptedModel) }
        #expect(await eventually { await accounts.snapshot.selection?.connectionID == b })
        clock.release()
        await holder.value
        await removal.value
        _ = await selectB.value

        #expect(await coordinator.state.selection?.connectionID == b, "removing A deselected B")
        #expect(await coordinator.state.connection?.id == b)
        #expect(await accounts.snapshot.selection?.connectionID == b)
        await controller.refresh()
        #expect(controller.selection?.connectionID == b)
        #expect(controller.connection(a) == nil)
    }

    @Test func aRefusedRefreshWhoseDeletionFailsIsShownAfterLoadingModels() async throws {
        let stored = StoredState()
        let plan = ProviderConnection(kind: .chatGPTPlan, label: "Plan")
        seedRacePlan(plan.id, in: stored.secrets, expiresAt: Date().addingTimeInterval(30))
        stored.update { $0.connections.append(plan) }
        let harness = Harness(stored: stored)
        harness.transport.answer("/oauth/token", status: 400, body: #"{"error":"invalid_grant"}"#)
        await harness.connections.start()
        await harness.connections.refreshPlanAccounts()
        #expect(harness.connections.planAccounts[plan.id]?.isSignedIn == true)
        #expect(!harness.connections.credentialCleanupPending)

        stored.secrets.refusesDeletion = true
        await harness.connections.loadModels(plan.id)
        #expect(harness.transport.requests(to: "/oauth/token") == 1)
        #expect(harness.transport.requests(to: "/models") == 0)
        #expect(harness.connections.pendingCleanup == [plan.id], "the recorded cleanup is not shown")
        #expect(harness.connections.planAccounts[plan.id]?.isSignedIn == false, "the account still shows as signed in")
        #expect(harness.connections.notices[plan.id]?.tone == .error)
        #expect(harness.connections.activities.isEmpty)
    }

    /// A plan session refused during normal use (a session request, not a
    /// Settings action) must show up in Settings at once: no stale "signed
    /// in", and a refused deletion appears as a pending cleanup.
    @Test(arguments: [false, true])
    func aRefusedRefreshDuringARequestUpdatesSettings(refusesDeletion: Bool) async throws {
        let stored = StoredState()
        let plan = ProviderConnection(kind: .chatGPTPlan, label: "Plan")
        seedRacePlan(plan.id, in: stored.secrets, expiresAt: Date().addingTimeInterval(30))
        stored.update { preferences in
            preferences.connections.append(plan)
            let selection = ModelSelection(connectionID: plan.id, modelID: gptModel, capabilities: verified)
            preferences.verifiedModels.append(selection)
            preferences.selection = selection
        }
        let harness = Harness(stored: stored)
        harness.transport.answer("/oauth/token", status: 400, body: #"{"error":"invalid_grant"}"#)
        await harness.connections.start()
        await harness.connections.refreshPlanAccounts()
        #expect(harness.connections.planAccounts[plan.id]?.isSignedIn == true)
        stored.secrets.refusesDeletion = refusesDeletion

        // The session's request, through the coordinator only.
        try await harness.coordinator.grantConsent(targetToken: "session-1/window-7", allowsImages: false)
        let prepared = try await harness.coordinator.prepare(draft(), targetToken: "session-1/window-7")
        let outcome = await harness.coordinator.submit(prepared)
        guard case .failure(.authorizationExpired) = outcome.result else {
            Issue.record("expected the request to fail with an expired sign-in"); return
        }
        #expect(harness.transport.requests(to: "/responses") == 0)

        #expect(await eventually { harness.connections.planAccounts[plan.id]?.isSignedIn == false },
                "Settings still shows the account as signed in")
        if refusesDeletion {
            #expect(await eventually { harness.connections.pendingCleanup == [plan.id] }, "the recorded cleanup is not shown")
            #expect(harness.connections.credentialCleanupPending)
        } else {
            #expect(harness.connections.pendingCleanup.isEmpty)
        }
    }

    @Test func aSignInCancelledAtOnceNeverOpensTheBrowser() async throws {
        // A registration this host can reauthorize, so only cancellation stops the browser.
        let stored = StoredState()
        let connection = ProviderConnection(kind: .chatGPTPlan, label: "Plan")
        let plan = connection.id
        seedRacePlan(plan, in: stored.secrets, expiresAt: Date().addingTimeInterval(3_600))
        stored.update { preferences in
            preferences.connections.append(connection)
            preferences.planHostID = raceHost
        }
        let harness = Harness(stored: stored, browserOpens: true, listener: { WaitingListener() })
        await harness.connections.start()

        harness.connections.signIn(plan)
        harness.connections.cancelSignIn(plan)
        // The cancellation notice follows an asynchronous account refresh.
        try #require(await eventually {
            harness.connections.activities.isEmpty && harness.connections.notices[plan] != nil
        })
        #expect(harness.browser.count == 0)
        #expect(harness.connections.notices[plan]?.message == "Sign-in was cancelled. Nothing changed.")
        #expect(harness.secrets.value(.planTokens(plan)) != nil)
        #expect(harness.transport.requests == 0)
    }

    @Test func aFailedReSignInThatAlreadyEndedTheScopeIsAnnounced() async throws {
        let key = try RaceSigningKey()
        let secrets = MemorySecrets()
        let preferences = MemoryPreferences()
        let plan = ProviderConnection(kind: .chatGPTPlan, label: "Plan")
        seedRacePlan(plan.id, in: secrets, expiresAt: Date().addingTimeInterval(3_600))
        var seeded = ProviderPreferences()
        seeded.connections = [plan]
        seeded.selection = ModelSelection(connectionID: plan.id, modelID: gptModel, capabilities: verified)
        seeded.verifiedModels = [ModelSelection(connectionID: plan.id, modelID: gptModel, capabilities: verified)]
        seeded.planHostID = raceHost
        preferences.save(seeded)

        let nonce = OSAllocatedUnfairLock(initialState: "")
        let revocations = Counter()
        let transport = ScriptedRaceTransport { request in
            switch request.url {
            case PlanConstants.tokenURL?:
                let now = Date().timeIntervalSince1970
                let idToken = key.sign(["iss": PlanConstants.issuer, "aud": [raceClient], "sub": raceSubject,
                                        "email": "person@example.com", "exp": now + 3_600, "iat": now,
                                        "nonce": nonce.withLock { $0 }])
                return (200, try! JSONSerialization.data(withJSONObject: [
                    "access_token": "new-access", "refresh_token": "new-refresh", "id_token": idToken,
                    "token_type": "Bearer", "expires_in": 3_600, "scope": PlanConstants.scopes.joined(separator: " "),
                ]))
            case PlanConstants.revocationURL?:
                revocations.increment()
                return (200, Data())
            default:
                return nil
            }
        }
        let listener = RaceListener()
        let accounts = ProviderAccounts(
            preferences: preferences, secrets: secrets, transport: transport,
            browser: { url in
                let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
                let query = Dictionary(items.map { ($0.name, $0.value ?? "") }, uniquingKeysWith: { first, _ in first })
                nonce.withLock { $0 = query["nonce"] ?? "" }
                listener.deliver(["state": query["state"] ?? "", "code": "code-1", "client_id": raceClient])
                return true
            },
            callbackListener: { listener }, jwks: RaceKeys(available: [key.jwk]))
        let controller = ConnectionsController(
            accounts: accounts, configuration: .init(remoteProvidersEnabled: true, offersScriptedProvider: false))
        let recorded = OSAllocatedUnfairLock<[ConnectionInvalidation]>(initialState: [])
        let subscription = controller.invalidations.sink { invalidation in recorded.withLock { $0.append(invalidation) } }
        defer { subscription.cancel() }
        await controller.start()
        try await accounts.coordinator.grantConsent(targetToken: "session-1/window-7", allowsImages: false)
        let before = await accounts.coordinator.state.generation

        // The new tokens cannot be stored.
        secrets.refusesWrites = true
        controller.signIn(plan.id)
        #expect(await eventually {
            controller.activities.isEmpty && controller.notices[plan.id] != nil && !recorded.withLock { $0.isEmpty }
        })
        let invalidations = recorded.withLock { $0 }
        let state = await accounts.coordinator.state
        #expect(state.consent == nil && state.generation > before, "the scope ended to store the new credentials")
        #expect(state.connection?.id == plan.id)
        #expect(controller.notices[plan.id]?.tone == .error)
        #expect(invalidations.map(\.reason) == [.signInFailed], "sessions were not told")
        #expect(invalidations.first?.connectionID == plan.id)
        #expect(invalidations.first?.generation == state.generation)
        #expect(revocations.count == 1, "the unstored refresh token is revoked")
    }

    @Test func renamingAStoredRemoteConnectionWhileRemoteIsOffSelectsNothing() async throws {
        let stored = StoredState()
        let id = stored.addAPIKey(models: [gptModel], select: true)
        let harness = Harness(remote: false, stored: stored)
        await harness.connections.start()
        let before = await harness.coordinator.state
        #expect(before.connection == nil)

        await harness.accounts.rename(id, to: "Renamed")
        let after = await harness.coordinator.state
        #expect(after.connection == nil, "the gated connection was made active")
        #expect(after.generation == before.generation)
        await harness.connections.rename(id, to: "Again")
        #expect(await harness.coordinator.state.connection == nil)
        #expect(await harness.coordinator.state.generation == before.generation)
        #expect(harness.connections.connection(id)?.label == "Again")
        #expect(harness.transport.requests == 0)
    }

    @Test func aKeyReplacementThatFinishesAfterARemovalLeavesNoNotice() async throws {
        let clock = ControllerBlockingClock()
        let secrets = MemorySecrets()
        let accounts = ProviderAccounts(preferences: MemoryPreferences(), secrets: secrets, transport: FakeTransport(),
                                        clock: clock, browser: { _ in false }, callbackListener: { InertListener() })
        let controller = ConnectionsController(
            accounts: accounts, configuration: .init(remoteProvidersEnabled: true, offersScriptedProvider: false))
        await controller.start()
        let id = try await controller.addAPIKeyConnection(label: "Key", apiKey: apiKey).get()

        // The replacement waits on the coordinator while the service removes the connection.
        clock.arm()
        let coordinator = accounts.coordinator
        let holder = Task.detached { _ = try? await coordinator.prepare(draft(), targetToken: "t") }
        #expect(await eventually { clock.isBlocking })
        let replacement = Task { await controller.replaceAPIKey(id, apiKey: "sk-other-0123456789abcdefghijklmnop") }
        let removal = Task.detached { await accounts.remove(id) }
        #expect(await eventually { await accounts.snapshot.connections.isEmpty })
        clock.release()
        await holder.value
        guard case .failure = await replacement.value else { Issue.record("replaced a removed connection's key"); return }
        _ = await removal.value
        #expect(controller.notices[id] == nil, "a notice was left for a removed connection")
        #expect(controller.connection(id) == nil)
        #expect(secrets.accounts.isEmpty)
    }
}

/// Answers by URL from a handler; anything else fails as offline. Never touches the network.
private final class ScriptedRaceTransport: ProviderHTTPTransport, @unchecked Sendable {
    private let handler: @Sendable (URLRequest) -> (Int, Data)?

    init(_ handler: @escaping @Sendable (URLRequest) -> (Int, Data)?) { self.handler = handler }

    func send(_ request: URLRequest) async throws(ProviderFailure) -> ProviderHTTPResponse {
        guard let (status, body) = handler(request) else { throw .network(offline: true) }
        return ProviderHTTPResponse(status: status, headers: ["content-type": "application/json"],
                                    body: AsyncThrowingStream { continuation in
                                        if !body.isEmpty { continuation.yield(body) }
                                        continuation.finish()
                                    })
    }
}
