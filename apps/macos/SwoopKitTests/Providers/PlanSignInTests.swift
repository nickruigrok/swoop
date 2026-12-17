import Foundation
import os
import Testing
@testable import SwoopKit

/// Stands in for the loopback listener. The test's browser stub answers the
/// authorize URL by delivering a callback here.
final class FakeCallbackListener: CallbackListening {
    let port: UInt16 = 1455
    private let state = OSAllocatedUnfairLock<(query: [String: String]?, closed: Bool)>(initialState: (nil, false))

    func deliver(_ query: [String: String]) { state.withLock { $0.query = query } }
    var isClosed: Bool { state.withLock { $0.closed } }

    func callback() async throws(ProviderFailure) -> [String: String] {
        for _ in 0..<2_000 {
            if let query = state.withLock({ $0.query }) { return query }
            if state.withLock({ $0.closed }) || Task.isCancelled { throw .cancelled }
            try? await Task.sleep(nanoseconds: 1_000_000)
        }
        throw .timedOut
    }

    func close() { state.withLock { $0.closed = true } }
}

/// Synthetic authorization server: answers token, revocation and JWKS requests.
final class FakeAuthorizationServer: @unchecked Sendable {
    struct Config {
        var subject = "user-synthetic-1"
        var clientID = "oaiapp_synthetic_client"
        var scope = PlanConstants.scopes.joined(separator: " ")
        var refreshError: String?
        var revokeStatuses: [Int] = [200]
    }

    let key: TestSigningKey
    private let lock = NSLock()
    private var config: Config
    private var nonce: String?
    private var issued = 0
    var refreshCount = 0
    var revokeCount = 0
    let now: Date

    init(config: Config = Config(), now: Date = Date(timeIntervalSince1970: 1_800_000_000)) throws {
        key = try TestSigningKey()
        self.config = config
        self.now = now
    }

    func update(_ change: (inout Config) -> Void) { lock.withLock { change(&config) } }
    func expectNonce(_ nonce: String) { lock.withLock { self.nonce = nonce } }

    lazy var transport: ScriptedTransport = ScriptedTransport { [unowned self] request throws(ProviderFailure) in
        self.handle(request)
    }

    private func handle(_ request: URLRequest) -> ProviderHTTPResponse {
        let fields = Self.form(request.httpBody ?? Data())
        return lock.withLock {
            switch request.url {
            case PlanConstants.tokenURL?:
                if fields["grant_type"] == "refresh_token" {
                    refreshCount += 1
                    if let error = config.refreshError { return HTTPFixtures.json(["error": error], status: 400) }
                }
                issued += 1
                let idToken = key.sign(claims: [
                    "iss": PlanConstants.issuer, "aud": [config.clientID], "sub": config.subject,
                    "email": "synthetic@example.invalid", "exp": now.timeIntervalSince1970 + 3_600,
                    "iat": now.timeIntervalSince1970, "nonce": nonce ?? "",
                ])
                return HTTPFixtures.json([
                    "access_token": "synthetic-access-\(issued)", "refresh_token": "synthetic-refresh-\(issued)",
                    "id_token": idToken, "token_type": "Bearer", "expires_in": 3_600, "scope": config.scope,
                ])
            case PlanConstants.revocationURL?:
                revokeCount += 1
                let status = config.revokeStatuses.isEmpty ? 200 : config.revokeStatuses.removeFirst()
                return HTTPFixtures.response(status: status, body: Data())
            case PlanConstants.jwksURL?:
                return HTTPFixtures.json(key.jwksJSON)
            default:
                return HTTPFixtures.response(status: 404, body: Data())
            }
        }
    }

    static func form(_ body: Data) -> [String: String] {
        var fields: [String: String] = [:]
        for pair in String(decoding: body, as: UTF8.self).split(separator: "&") {
            let parts = pair.split(separator: "=", maxSplits: 1).map { String($0).removingPercentEncoding ?? "" }
            fields[parts[0]] = parts.count > 1 ? parts[1] : ""
        }
        return fields
    }
}

private func query(of url: URL) -> [String: String] {
    Dictionary(uniqueKeysWithValues: (URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? [])
        .map { ($0.name, $0.value ?? "") })
}

@Suite("ChatGPT plan authorization")
struct PlanAuthorizationTests {
    let attempt = AuthorizationAttempt(verifier: "dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk", state: "state-1", nonce: "nonce-1")
    let hostID = "urn:uuid:3f1c4b8e-0000-4000-8000-000000000001"

    @Test("PKCE S256 matches the RFC 7636 example and fresh values differ per attempt")
    func pkce() throws {
        #expect(attempt.challenge == "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM")
        let first = try AuthorizationAttempt.random(), second = try AuthorizationAttempt.random()
        #expect(first.verifier != second.verifier && first.state != second.state && first.nonce != second.nonce)
        #expect(first.verifier.count == 43 && !first.verifier.contains("="))
    }

    @Test("First registration requests plan usage with the documented parameters")
    func newRegistrationURL() {
        let url = PlanAuthorizationURL.make(registration: .new(agentName: "Swoop"), hostID: hostID,
                                            redirectURI: PlanConstants.redirectURI(port: 1455), attempt: attempt)
        #expect(url.absoluteString.hasPrefix("https://auth.openai.com/api/accounts/authorize?"))
        let items = query(of: url)
        #expect(items["client_id"] == "dynamic_agent_client")
        #expect(items["agent_name_hint"] == "Swoop")
        #expect(items["ext_agent_host_id"] == hostID)
        #expect(items["response_type"] == "code")
        #expect(items["redirect_uri"] == "http://127.0.0.1:1455/auth/callback")
        #expect(items["scope"] == "openid profile email offline_access resource.invoke chatgpt.tokens.use.direct")
        #expect(items["resource"] == "https://api.openai.com/v1")
        #expect(items["code_challenge_method"] == "S256")
        #expect(items["code_challenge"] == attempt.challenge)
        #expect(items["state"] == "state-1" && items["nonce"] == "nonce-1")
        #expect(items["id_token_hint"] == nil && items["code_verifier"] == nil)
        #expect(!url.absoluteString.contains("localhost"))
    }

    @Test("Reauthorization reuses the issued client and omits the name hint")
    func reauthorizationURL() {
        let url = PlanAuthorizationURL.make(registration: .existing(clientID: "oaiapp_x", idTokenHint: "a.b+/c"),
                                            hostID: hostID, redirectURI: PlanConstants.redirectURI(port: 50_123),
                                            attempt: attempt, loginHint: "user@example.invalid")
        let items = query(of: url)
        #expect(items["client_id"] == "oaiapp_x")
        #expect(items["agent_name_hint"] == nil)
        #expect(items["id_token_hint"] == "a.b+/c")
        #expect(items["login_hint"] == "user@example.invalid")
        #expect(items["redirect_uri"] == "http://127.0.0.1:50123/auth/callback")
        #expect(url.absoluteString.contains("login_hint=user%40example.invalid"))
    }

    @Test("Callback rules: state first, no exchange after denial, issued client required and never replaced")
    func callbackRules() throws {
        func check(_ query: [String: String], expected: String? = nil) -> Result<PlanCallback, PlanCallback.Problem> {
            Result { () throws(PlanCallback.Problem) in
                try PlanCallback.validate(query: query, attempt: attempt, expectedClientID: expected)
            }
        }
        #expect(check(["state": "other", "code": "c", "client_id": "oaiapp_1"]).failure == .stateMismatch)
        #expect(check(["state": "state-1", "error": "access_denied"]).failure == .accessDenied)
        #expect(check(["error": "access_denied"]).failure == .stateMismatch)
        #expect(check(["state": "state-1", "code": "c"]).failure == .missingClientID)
        #expect(check(["state": "state-1", "code": "c", "client_id": "dynamic_agent_client"]).failure == .missingClientID)
        #expect(check(["state": "state-1", "code": "c", "client_id": "oaiapp_2"], expected: "oaiapp_1").failure == .clientMismatch)
        #expect(check(["state": "state-1", "code": "c", "iss": "https://evil.invalid", "client_id": "oaiapp_1"]).failure
            == .issuerMismatch)
        let returning = try check(["state": "state-1", "code": "c"], expected: "oaiapp_1").get()
        #expect(returning.clientID == "oaiapp_1")
        let fresh = try check(["state": "state-1", "code": "c", "client_id": "oaiapp_1", "scope": "openid email"]).get()
        #expect(fresh.clientID == "oaiapp_1" && fresh.grantedScopes == ["openid", "email"])
    }

    @Test("A workspace restriction is typed only from a callback whose state matches, in error or error_code")
    func workspaceDeniedCallback() {
        func check(_ query: [String: String]) -> PlanCallback.Problem? {
            do throws(PlanCallback.Problem) {
                _ = try PlanCallback.validate(query: query, attempt: attempt, expectedClientID: nil)
                return nil
            } catch {
                return error
            }
        }
        let code = "3p_login_workspace_scope_denied"
        #expect(PlanCallback.workspaceDeniedCode == code)
        #expect(check(["state": "state-1", "error": code, "error_description": "Workspace says no"]) == .workspaceDenied)
        #expect(check(["state": "state-1", "error": "access_denied", "error_code": code]) == .workspaceDenied)
        #expect(check(["state": "state-1", "error_code": code, "code": "c", "client_id": "oaiapp_1"]) == .workspaceDenied)
        // Exact match only; anything else stays a generic error or a denial.
        #expect(check(["state": "state-1", "error": "\(code)_x"]) == .errorResponse)
        #expect(check(["state": "state-1", "error": "access_denied", "error_code": "other"]) == .accessDenied)
        // Never before the state and issuer were checked.
        #expect(check(["state": "forged", "error": code]) == .stateMismatch)
        #expect(check(["error_code": code]) == .stateMismatch)
        #expect(check(["state": "state-1", "iss": "https://evil.invalid", "error": code]) == .issuerMismatch)
    }

    @Test("Loopback request parsing accepts only a complete request line")
    func loopbackParsing() {
        let request = LoopbackHTTP.parse(Data("GET /auth/callback?code=a%2Bb&state=s HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n".utf8))
        #expect(request == LoopbackHTTP.Request(method: "GET", path: "/auth/callback", query: ["code": "a+b", "state": "s"]))
        #expect(LoopbackHTTP.parse(Data("GET /auth/callback HTTP/1.1\r\n".utf8)) == nil)
        let form = Data("GET /auth/callback?state=a+b%2Bc HTTP/1.1\r\n\r\n".utf8)
        #expect(LoopbackHTTP.parse(form)?.query["state"] == "a b+c")
        #expect(LoopbackHTTP.parse(form + Data(count: LoopbackCallbackListener.maximumRequestBytes)) == nil)
        #expect(LoopbackHTTP.parse(Data("garbage\r\n\r\n".utf8)) == nil)
        #expect(String(decoding: LoopbackHTTP.completionResponse, as: UTF8.self).hasPrefix("HTTP/1.1 200 OK\r\n"))
    }

    @Test("Token requests send the documented form fields and no secret")
    func tokenRequests() async throws {
        let server = try FakeAuthorizationServer()
        let client = PlanTokenClient(transport: server.transport)
        _ = try await client.exchange(code: "code-1", clientID: "oaiapp_1", verifier: "verifier-1",
                                      redirectURI: "http://127.0.0.1:1455/auth/callback")
        _ = try await client.refresh(refreshToken: SecretToken("refresh-1"), clientID: "oaiapp_1")
        try await client.revoke(refreshToken: SecretToken("refresh-2"), clientID: "oaiapp_1")
        let forms = server.transport.requests.map { FakeAuthorizationServer.form($0.httpBody ?? Data()) }
        #expect(forms[0] == ["grant_type": "authorization_code", "client_id": "oaiapp_1", "code": "code-1",
                             "code_verifier": "verifier-1", "redirect_uri": "http://127.0.0.1:1455/auth/callback",
                             "resource": "https://api.openai.com/v1"])
        #expect(forms[1] == ["grant_type": "refresh_token", "client_id": "oaiapp_1", "refresh_token": "refresh-1",
                             "resource": "https://api.openai.com/v1"])
        #expect(forms[2] == ["token": "refresh-2", "token_type_hint": "refresh_token", "client_id": "oaiapp_1"])
        #expect(server.transport.requests.allSatisfy { $0.httpMethod == "POST" && $0.value(forHTTPHeaderField: "Authorization") == nil })
        #expect(forms.allSatisfy { $0["client_secret"] == nil })

        #expect(PlanTokenClient.failure(status: 400, body: Data(#"{"error":"refresh_token_reused"}"#.utf8)) == .unusableGrant)
        #expect(PlanTokenClient.failure(status: 401, body: Data(#"{"error":"invalid_client"}"#.utf8)) == .invalidClient)
        #expect(PlanTokenClient.failure(status: 503, body: Data()) == .transient(.serviceUnavailable))
        #expect(PlanTokenClient.failure(status: 400, body: Data()) == .transient(.invalidResponse(.httpStatus)))
    }

    @Test("ID token validation checks signature, issuer, audience, expiry and nonce")
    func idTokenValidation() async throws {
        let key = try TestSigningKey()
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let validator = IDTokenValidator(keys: StaticKeys(available: [key.jwk]))
        let claims: [String: Any] = ["iss": PlanConstants.issuer, "aud": "oaiapp_1", "sub": "user-1",
                                     "email": "synthetic@example.invalid", "exp": now.timeIntervalSince1970 + 600,
                                     "nonce": "nonce-1"]
        func validate(_ token: String, nonce: String = "nonce-1") async -> Result<IDTokenClaims, IDTokenValidator.Problem> {
            do throws(IDTokenValidator.Problem) {
                return .success(try await validator.validate(SecretToken(token), clientID: "oaiapp_1", nonce: nonce, now: now))
            } catch {
                return .failure(error)
            }
        }
        func changed(_ key: String, _ value: Any) -> [String: Any] {
            var copy = claims
            copy[key] = value
            return copy
        }
        #expect(await validate(key.sign(claims: claims)) == .success(IDTokenClaims(subject: "user-1", email: "synthetic@example.invalid")))
        #expect(await validate(key.sign(claims: claims), nonce: "other").failure == .nonce)
        #expect(await validate(key.sign(claims: changed("iss", "https://evil.invalid"))).failure == .issuer)
        #expect(await validate(key.sign(claims: changed("aud", ["oaiapp_2"]))).failure == .audience)
        #expect(await validate(key.sign(claims: changed("exp", now.timeIntervalSince1970 - 600))).failure == .expired)
        #expect(await validate(key.sign(claims: claims, header: ["alg": "none"])).failure == .unsupportedAlgorithm)
        #expect(await validate(key.sign(claims: claims, header: ["alg": "RS256", "kid": "unknown"])).failure == .unknownKey)
        let other = try TestSigningKey()
        #expect(await validate(other.sign(claims: claims)).failure == .badSignature)
        let token = key.sign(claims: claims)
        let tampered = token.split(separator: ".").enumerated().map { index, part in
            index == 1 ? AuthorizationAttempt.base64URL(try! JSONSerialization.data(withJSONObject: changed("sub", "user-2"))) : String(part)
        }.joined(separator: ".")
        #expect(await validate(tampered).failure == .badSignature)
    }
}

@Suite("ChatGPT plan sign-in and session")
struct PlanSessionTests {
    let hostID = "urn:uuid:3f1c4b8e-0000-4000-8000-000000000001"
    let connection = ConnectionID()

    private func flow(_ server: FakeAuthorizationServer, store: InMemorySecretStore, listener: FakeCallbackListener,
                      opened: OSAllocatedUnfairLock<[URL]>, respond: @escaping @Sendable ([String: String]) -> [String: String])
        -> (PlanSignInFlow, PlanSessionManager) {
        let clock = ManualProviderClock()
        let now = server.now
        let manager = PlanSessionManager(store: store, transport: server.transport, clock: clock, now: { now })
        let flow = PlanSignInFlow(
            manager: manager, tokenClient: PlanTokenClient(transport: server.transport),
            validator: IDTokenValidator(keys: RemoteJSONWebKeySource(transport: server.transport)),
            startListener: { listener }, openBrowser: { url in
                opened.withLock { $0.append(url) }
                let items = query(of: url)
                server.expectNonce(items["nonce"] ?? "")
                listener.deliver(respond(items))
                return true
            }, clock: clock, now: { now }, agentName: "Swoop")
        return (flow, manager)
    }

    @Test("Signs in, validates the ID token, stores credentials in the secret store and closes the listener")
    func signIn() async throws {
        let server = try FakeAuthorizationServer()
        let store = InMemorySecretStore()
        let listener = FakeCallbackListener()
        let opened = OSAllocatedUnfairLock<[URL]>(initialState: [])
        let (flow, manager) = flow(server, store: store, listener: listener, opened: opened) { items in
            ["state": items["state"]!, "code": "code-1", "client_id": "oaiapp_synthetic_client"]
        }
        let summary = try await flow.signIn(connection: connection, hostID: hostID)
        #expect(summary == PlanAccountSummary(email: "synthetic@example.invalid", isSignedIn: true, planUsageEnabled: true))
        #expect(listener.isClosed)
        #expect(store.accounts == ["\(connection).plan-registration", "\(connection).plan-tokens"])
        #expect(try await manager.accessToken(for: connection).value == "synthetic-access-1")
        #expect(try await manager.registration(for: connection)?.clientID == "oaiapp_synthetic_client")
        #expect(opened.withLock { $0.count } == 1)

        // Returning sign-in reuses the client and sends the retained ID token as a hint.
        _ = try await flow.signIn(connection: connection, hostID: hostID)
        let second = query(of: opened.withLock { $0[1] })
        #expect(second["client_id"] == "oaiapp_synthetic_client" && second["agent_name_hint"] == nil)
        #expect(second["id_token_hint"]?.split(separator: ".").count == 3)
    }

    @Test("Without the plan-usage scope the account stays signed in but no inference is allowed")
    func missingPlanScope() async throws {
        let server = try FakeAuthorizationServer(config: .init(scope: "openid profile email offline_access"))
        let store = InMemorySecretStore()
        let (flow, manager) = flow(server, store: store, listener: FakeCallbackListener(),
                                   opened: .init(initialState: [])) { items in
            ["state": items["state"]!, "code": "code-1", "client_id": "oaiapp_synthetic_client"]
        }
        let summary = try await flow.signIn(connection: connection, hostID: hostID)
        #expect(summary.isSignedIn && !summary.planUsageEnabled)
        await #expect(throws: ProviderFailure.notEligible) { try await manager.accessToken(for: connection) }
    }

    @Test("Denied consent, a forged state or a different account never stores credentials")
    func rejectedCallbacks() async throws {
        let server = try FakeAuthorizationServer()
        let store = InMemorySecretStore()
        let (denied, _) = flow(server, store: store, listener: FakeCallbackListener(), opened: .init(initialState: [])) {
            ["state": $0["state"]!, "error": "access_denied"]
        }
        await #expect(throws: ProviderFailure.cancelled) { try await denied.signIn(connection: connection, hostID: hostID) }
        let (forged, _) = flow(server, store: store, listener: FakeCallbackListener(), opened: .init(initialState: [])) { _ in
            ["state": "forged", "code": "code-1", "client_id": "oaiapp_synthetic_client"]
        }
        await #expect(throws: ProviderFailure.invalidResponse(.invalidValue)) {
            try await forged.signIn(connection: connection, hostID: hostID)
        }
        #expect(store.accounts.isEmpty)
        #expect(server.transport.requests.isEmpty)

        let (good, _) = flow(server, store: store, listener: FakeCallbackListener(), opened: .init(initialState: [])) {
            ["state": $0["state"]!, "code": "code-1", "client_id": "oaiapp_synthetic_client"]
        }
        _ = try await good.signIn(connection: connection, hostID: hostID)
        let tokensBefore = try store.read(.planTokens(connection))
        server.update { $0.subject = "someone-else" }
        await #expect(throws: ProviderFailure.authorizationRejected) { try await good.signIn(connection: connection, hostID: hostID) }
        #expect(try store.read(.planTokens(connection)) == tokensBefore)
    }

    @Test("A workspace restriction ends the sign-in typed: nothing stored or exchanged, no retry, no provider text")
    func workspaceDeniedSignIn() async throws {
        let code = PlanCallback.workspaceDeniedCode
        let replies: [[String: String]] = [
            ["error": code, "error_description": "Raw provider text"],
            ["error": "access_denied", "error_code": code, "error_description": "Raw provider text"],
        ]
        for reply in replies {
            let server = try FakeAuthorizationServer()
            let store = InMemorySecretStore()
            let listener = FakeCallbackListener()
            let opened = OSAllocatedUnfairLock<[URL]>(initialState: [])
            let (flow, manager) = flow(server, store: store, listener: listener, opened: opened) { items in
                reply.merging(["state": items["state"]!]) { $1 }
            }
            let failure: ProviderFailure?
            do throws(ProviderFailure) {
                _ = try await flow.signIn(connection: connection, hostID: hostID)
                failure = nil
            } catch {
                failure = error
            }
            #expect(failure == .workspaceDenied)
            #expect(opened.withLock { $0.count } == 1, "the browser is never opened again on its own")
            #expect(server.transport.requests.isEmpty, "no code exchange")
            #expect(store.accounts.isEmpty)
            #expect(listener.isClosed)
            #expect(await manager.hasSignInInProgress(connection) == false)
        }
        let message = ProviderFailure.workspaceDenied.userMessage
        #expect(!message.contains("Raw provider text") && !message.contains(code))
        #expect(message.contains("new ChatGPT connection") && message.contains("External access"))
    }

    @Test("A new registration never takes a hint, email or client from stored state")
    func newRegistrationIsIndependent() async throws {
        let server = try FakeAuthorizationServer()
        let store = InMemorySecretStore()
        // Another connection of this host has a saved registration and session.
        let other = ConnectionID()
        let saved = PlanRegistration(clientID: "oaiapp_saved_client", subject: "user-synthetic-1",
                                     email: "saved@example.invalid", hostID: hostID)
        try store.write(try JSONEncoder().encode(saved), for: .planRegistration(other))
        // This connection kept tokens with an ID token but has no registration.
        let leftover = PlanTokenSet(accessToken: SecretToken("left-access"), refreshToken: SecretToken("left-refresh"),
                                    idToken: SecretToken("left.id.token"), expiresAt: server.now.addingTimeInterval(3_600),
                                    scopes: Set(PlanConstants.scopes), savedAt: server.now)
        try store.write(try leftover.encoded(), for: .planTokens(connection))
        try store.write(try leftover.encoded(), for: .planTokens(other))
        let opened = OSAllocatedUnfairLock<[URL]>(initialState: [])
        let (flow, manager) = flow(server, store: store, listener: FakeCallbackListener(), opened: opened) { items in
            ["state": items["state"]!, "code": "code-1", "client_id": "oaiapp_synthetic_client"]
        }
        _ = try await flow.signIn(connection: connection, hostID: hostID)
        let items = query(of: try #require(opened.withLock { $0.first }))
        #expect(items["client_id"] == PlanConstants.registrationClientID)
        #expect(items["agent_name_hint"] == "Swoop")
        #expect(items["id_token_hint"] == nil && items["login_hint"] == nil)
        #expect(!opened.withLock { $0[0].absoluteString }.contains("oaiapp_saved_client"))
        #expect(try await manager.registration(for: connection)?.clientID == "oaiapp_synthetic_client")
        #expect(try await manager.registration(for: other) == saved)
    }

    @Test("Sign-in times out and closes the listener when no callback arrives")
    func signInTimeout() async throws {
        let server = try FakeAuthorizationServer()
        let clock = ManualProviderClock()
        let listener = FakeCallbackListener()
        let manager = PlanSessionManager(store: InMemorySecretStore(), transport: server.transport, clock: clock)
        let flow = PlanSignInFlow(manager: manager, tokenClient: PlanTokenClient(transport: server.transport),
                                  validator: IDTokenValidator(keys: StaticKeys(available: [])),
                                  startListener: { listener }, openBrowser: { _ in true }, clock: clock,
                                  now: Date.init, agentName: "Swoop")
        let connection = connection, hostID = hostID
        let task = Task { () -> ProviderFailure? in
            do throws(ProviderFailure) {
                _ = try await flow.signIn(connection: connection, hostID: hostID)
                return nil
            } catch {
                return error
            }
        }
        #expect(await eventually { clock.sleeperCount == 1 })
        clock.advance(by: .seconds(300))
        #expect(await task.value == .timedOut)
        #expect(listener.isClosed)
    }

    private func signedIn(_ server: FakeAuthorizationServer, clock: ManualProviderClock = ManualProviderClock(),
                          now: @escaping @Sendable () -> Date) async throws -> (PlanSessionManager, InMemorySecretStore) {
        let store = InMemorySecretStore()
        let manager = PlanSessionManager(store: store, transport: server.transport, clock: clock, now: now)
        let tokens = PlanTokenSet(accessToken: SecretToken("access-0"), refreshToken: SecretToken("refresh-0"),
                                  idToken: nil, expiresAt: server.now.addingTimeInterval(3_600),
                                  scopes: Set(PlanConstants.scopes), savedAt: server.now)
        try await manager.storeSignIn(PlanRegistration(clientID: "oaiapp_synthetic_client", subject: "user-synthetic-1",
                                                       email: nil, hostID: hostID), tokens: tokens, for: connection)
        return (manager, store)
    }

    @Test("Refreshes near expiry once for concurrent callers and stores the rotated token")
    func refresh() async throws {
        let server = try FakeAuthorizationServer()
        let time = OSAllocatedUnfairLock(initialState: server.now)
        let (manager, store) = try await signedIn(server) { time.withLock { $0 } }
        #expect(try await manager.accessToken(for: connection).value == "access-0")
        #expect(server.refreshCount == 0)

        time.withLock { $0 = $0.addingTimeInterval(3_590) }
        let connection = connection
        async let first = manager.accessToken(for: connection)
        async let second = manager.accessToken(for: connection)
        let tokens = try await [first, second]
        #expect(tokens.map(\.value) == ["synthetic-access-1", "synthetic-access-1"])
        #expect(server.refreshCount == 1)
        let data = try #require(try store.read(.planTokens(connection)))
        let stored = try #require(PlanTokenSet.decode(data))
        #expect(stored.refreshToken?.value == "synthetic-refresh-1")
        let form = FakeAuthorizationServer.form(server.transport.requests.last?.httpBody ?? Data())
        #expect(form["refresh_token"] == "refresh-0" && form["scope"] == nil)
    }

    @Test("A terminal refresh error clears tokens; a transient one keeps them")
    func refreshErrors() async throws {
        let server = try FakeAuthorizationServer(config: .init(refreshError: "refresh_token_expired"))
        let late = server.now.addingTimeInterval(3_590)
        let (manager, store) = try await signedIn(server) { late }
        await #expect(throws: ProviderFailure.authorizationExpired) { try await manager.accessToken(for: connection) }
        #expect(try store.read(.planTokens(connection)) == nil)
        #expect(try store.read(.planRegistration(connection)) != nil)

        let flaky = try FakeAuthorizationServer()
        let offline = ScriptedTransport.refusingAll()
        let store2 = InMemorySecretStore()
        let manager2 = PlanSessionManager(store: store2, transport: offline, clock: ManualProviderClock(), now: { late })
        try await manager2.storeSignIn(PlanRegistration(clientID: "c", subject: "s", email: nil, hostID: hostID),
                                       tokens: PlanTokenSet(accessToken: SecretToken("a"), refreshToken: SecretToken("r"),
                                                            idToken: nil, expiresAt: flaky.now.addingTimeInterval(3_600),
                                                            scopes: Set(PlanConstants.scopes), savedAt: flaky.now),
                                       for: connection)
        await #expect(throws: ProviderFailure.network(offline: true)) { try await manager2.accessToken(for: connection) }
        #expect(try store2.read(.planTokens(connection)) != nil)
    }

    @Test("Sign-out revokes once, clears tokens and preserves the registration")
    func signOut() async throws {
        let server = try FakeAuthorizationServer()
        let now = server.now
        let (manager, store) = try await signedIn(server) { now }
        let outcome = await manager.signOut(connection)
        #expect(outcome == CredentialRemovalOutcome(revocation: .confirmed, credentialsDeleted: true))
        #expect(try store.read(.planTokens(connection)) == nil)
        #expect(try store.read(.planRegistration(connection)) != nil)

        let repeated = await manager.signOut(connection)
        #expect(repeated.revocation == .nothingToRevoke)
        #expect(server.revokeCount == 1)
        do {
            _ = try await manager.accessToken(for: connection)
            Issue.record("A signed-out connection returned an access token")
        } catch {
            #expect(error == ProviderFailure.notSignedIn)
        }
    }

    @Test("Sign-out retries server errors with backoff and clears tokens after the last attempt")
    func signOutRetriesServerErrors() async throws {
        let server = try FakeAuthorizationServer(config: .init(revokeStatuses: [503, 503, 503]))
        let now = server.now
        let clock = ManualProviderClock()
        let (manager, store) = try await signedIn(server, clock: clock) { now }
        let request = Task { [connection] in await manager.signOut(connection) }
        defer { request.cancel() }
        for delay in [Duration.milliseconds(500), .seconds(1)] {
            let waiting = await eventually { clock.sleeperCount == 1 }
            try #require(waiting)
            clock.advance(by: delay)
        }
        let outcome = await request.value
        #expect(outcome == CredentialRemovalOutcome(revocation: .unconfirmed, credentialsDeleted: true))
        #expect(server.revokeCount == 3)
        #expect(try store.read(.planTokens(connection)) == nil)
    }

    @Test("Revocation stops on a permanent response or cancellation during backoff")
    func boundedRevocation() async throws {
        let rejected = try FakeAuthorizationServer(config: .init(revokeStatuses: [400, 200]))
        let (manager, _) = try await signedIn(rejected) { rejected.now }
        #expect(await manager.signOut(connection).revocation == .unconfirmed)
        #expect(rejected.revokeCount == 1)

        let busy = try FakeAuthorizationServer(config: .init(revokeStatuses: [429, 200]))
        let clock = ManualProviderClock()
        let (retrying, _) = try await signedIn(busy, clock: clock) { busy.now }
        let connection = connection
        let request = Task { await retrying.signOut(connection) }
        #expect(await eventually { clock.sleeperCount == 1 })
        request.cancel()
        clock.advance(by: .seconds(1))
        #expect(await request.value.revocation == .unconfirmed)
        #expect(busy.revokeCount == 1)
    }

    @Test("Host IDs are opaque UUID URNs")
    func hostIdentity() {
        let id = PlanHostIdentity.generate()
        #expect(PlanHostIdentity.isValid(id))
        #expect(!PlanHostIdentity.isValid("user@example.invalid"))
        #expect(PlanHostIdentity.generate() != id)
    }
}
