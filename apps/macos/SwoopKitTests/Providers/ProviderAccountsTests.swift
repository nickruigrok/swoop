import Foundation
import Security
import Testing
@testable import SwoopKit

@Suite("Provider accounts, credentials and privacy")
struct ProviderAccountsTests {
    let syntheticKey = "sk-synthetic-ABCDEFGHIJKLMNOP0123456789"

    private func accounts(transport: ScriptedTransport = .refusingAll(), scripted: ScriptedProvider? = nil)
        -> (ProviderAccounts, InMemoryPreferences, InMemorySecretStore) {
        let preferences = InMemoryPreferences()
        let secrets = InMemorySecretStore()
        let accounts = ProviderAccounts(preferences: preferences, secrets: secrets, transport: transport,
                                        clock: ManualProviderClock(), browser: { _ in false },
                                        callbackListener: { () throws(ProviderFailure) in throw .cancelled }, jwks: StaticKeys(available: []),
                                        scripted: scripted)
        return (accounts, preferences, secrets)
    }

    @Test("API keys go to the secret store only; preferences hold no secret")
    func apiKeyStorage() async throws {
        let (accounts, preferences, secrets) = accounts()
        let connection = try await accounts.addAPIKeyConnection(label: "  Work key ", apiKey: "  \(syntheticKey)\n")
        #expect(connection.label == "Work key" && connection.billingSource == .openAIAPI)
        #expect(try secrets.read(.apiKey(connection.id)) == Data(syntheticKey.utf8))
        #expect(!preferences.json.contains(syntheticKey))
        #expect(preferences.json.contains("Work key"))
        await #expect(throws: ProviderAccounts.APIKeyProblem.format(.empty)) {
            try await accounts.addAPIKeyConnection(label: "x", apiKey: "   ")
        }
        await #expect(throws: ProviderAccounts.APIKeyProblem.format(.invalidCharacters)) {
            try await accounts.addAPIKeyConnection(label: "x", apiKey: "sk-has a space-0000000000000")
        }
        #expect(await accounts.snapshot.connections.count == 1)
    }

    @Test("Requests use the fixed endpoint and the connection's own key; a missing key sends nothing")
    func apiKeyRequests() async throws {
        let transport = ScriptedTransport { request throws(ProviderFailure) in
            request.url?.lastPathComponent == "models"
                ? HTTPFixtures.json(["data": [["id": "gpt-synthetic"]]])
                : HTTPFixtures.completed(text: ProposalFixtures.focusSearch)
        }
        let (accounts, _, secrets) = accounts(transport: transport)
        let connection = try await accounts.addAPIKeyConnection(label: "Key", apiKey: syntheticKey)
        #expect(try await accounts.listModels(connection.id).map(\.id.rawValue) == ["gpt-synthetic"])
        let capabilities = try await accounts.verify(connection.id, model: ModelID("gpt-synthetic")!, includeImage: false)
        #expect(capabilities.structuredProposals.isVerified && capabilities.imageInput == .unverified)
        #expect(transport.requests.count == 2)
        for request in transport.requests {
            #expect(request.url?.host() == "api.openai.com")
            #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer \(syntheticKey)")
        }
        let body = try #require(transport.requests.last?.httpBody)
        #expect(!String(decoding: body, as: UTF8.self).contains(syntheticKey))

        try secrets.delete(.apiKey(connection.id))
        await #expect(throws: ProviderFailure.notSignedIn) { try await accounts.listModels(connection.id) }
        #expect(transport.requests.count == 2)
    }

    @Test("A plan limit never produces API-key requests")
    func noFallbackBetweenBillingSources() async throws {
        let apiTransportHits = ScriptedTransport { _ throws(ProviderFailure) in
            HTTPFixtures.json(["error": ["code": "subscription_sharing_usage_limit_exceeded"]], status: 429)
        }
        let (accounts, _, secrets) = accounts(transport: apiTransportHits)
        let key = try await accounts.addAPIKeyConnection(label: "Key", apiKey: syntheticKey)
        let plan = await accounts.addPlanConnection(label: "Plan")
        let tokens = PlanTokenSet(accessToken: SecretToken("plan-access"), refreshToken: nil, idToken: nil,
                                  expiresAt: Date().addingTimeInterval(3_600), scopes: Set(PlanConstants.scopes),
                                  savedAt: Date())
        try secrets.write(try tokens.encoded(), for: .planTokens(plan.id))
        let model = ModelID("gpt-synthetic")!
        await accounts.select(plan.id, model: model)
        // Verification of the plan model hits the plan limit and stops there.
        await #expect(throws: ProviderFailure.quotaExceeded) {
            try await accounts.verify(plan.id, model: model, includeImage: false)
        }
        let authorizations = apiTransportHits.requests.compactMap { $0.value(forHTTPHeaderField: "Authorization") }
        #expect(authorizations == ["Bearer plan-access"])
        #expect(!authorizations.contains("Bearer \(syntheticKey)"))
        #expect(await accounts.snapshot.selection?.connectionID == plan.id)
        _ = key
    }

    @Test("Selecting a model starts a new generation; removing a connection clears credentials, selection and consent")
    func selectionAndRemoval() async throws {
        // The scripted provider answers the synthetic proposal and image checks like a real adapter.
        let provider = ScriptedProvider(steps: [.respond(ProposalFixtures.focusSearch), .respond(#"{"color":"green"}"#),
                                                .respond(ProposalFixtures.focusSearch)], repeatsLastStep: true)
        let (accounts, preferences, secrets) = accounts(scripted: provider)
        let scripted = await accounts.addScriptedConnection()
        let model = ScriptedProvider.defaultModels[0].id
        let verified = try await accounts.verify(scripted.id, model: model, includeImage: true)
        #expect(verified.structuredProposals.isVerified && verified.imageInput.isVerified)

        let before = await accounts.coordinator.generation
        let selection = try #require(await accounts.select(scripted.id, model: model))
        #expect(selection.capabilities == verified)
        #expect(await accounts.coordinator.generation > before)
        try await accounts.coordinator.grantConsent(targetToken: "t", allowsImages: false)
        let prepared = try await accounts.coordinator.prepare(ProposalFixtures.draft(), targetToken: "t")
        #expect(try await accounts.coordinator.submit(prepared).result.get().action == .focus(elementID: "e1"))

        let key = try await accounts.addAPIKeyConnection(label: "Key", apiKey: syntheticKey)
        await accounts.remove(key.id)
        #expect(secrets.accounts.isEmpty)
        await accounts.remove(scripted.id)
        let state = await accounts.coordinator.state
        #expect(state.selection == nil && state.consent == nil)
        #expect(await accounts.snapshot == ProviderAccounts.Snapshot(connections: [], selection: nil))

        // Survives a restart: a new service reading the same preferences restores nothing.
        let restarted = ProviderAccounts(preferences: preferences, secrets: secrets, transport: ScriptedTransport.refusingAll(),
                                         clock: ManualProviderClock(), browser: { _ in false },
                                         callbackListener: { () throws(ProviderFailure) in throw .cancelled }, jwks: StaticKeys(available: []))
        await restarted.restore()
        #expect(await restarted.snapshot.connections.isEmpty)
        #expect(await restarted.coordinator.state.selection == nil)
    }

    @Test("Restoring a stored selection sends nothing and needs fresh consent")
    func restore() async throws {
        let transport = ScriptedTransport.refusingAll()
        let (accounts, preferences, secrets) = accounts(transport: transport)
        let key = try await accounts.addAPIKeyConnection(label: "Key", apiKey: syntheticKey)
        await accounts.select(key.id, model: ModelID("gpt-synthetic")!)
        let restarted = ProviderAccounts(preferences: preferences, secrets: secrets, transport: transport,
                                         clock: ManualProviderClock(), browser: { _ in false },
                                         callbackListener: { () throws(ProviderFailure) in throw .cancelled }, jwks: StaticKeys(available: []))
        await restarted.restore()
        let state = await restarted.coordinator.state
        #expect(state.selection?.modelID.rawValue == "gpt-synthetic" && state.consent == nil)
        #expect(transport.requests.isEmpty)
    }

    @Test("Plan sign-in only starts on request and reports a browser that could not open")
    func planSignInNeedsUser() async throws {
        let (accounts, preferences, _) = accounts()
        let plan = await accounts.addPlanConnection(label: "")
        #expect(plan.label == "ChatGPT plan" && plan.billingSource == .chatGPTPlan)
        await #expect(throws: ProviderFailure.cancelled) { try await accounts.signIn(plan.id) }
        // The host ID is created once and holds no identifiers.
        let hostID = try #require(preferences.load().planHostID)
        #expect(PlanHostIdentity.isValid(hostID))
        #expect(await accounts.planSummary(plan.id) == PlanAccountSummary(email: nil, isSignedIn: false, planUsageEnabled: false))
    }

    @Test("Secrets never appear in descriptions, mirrors or failures")
    func redaction() throws {
        let token = SecretToken(syntheticKey)
        for text in [String(describing: token), String(reflecting: token), "\(token)", String(describing: Mirror(reflecting: token).children.map(\.value))] {
            #expect(!text.contains("synthetic"))
        }
        let set = PlanTokenSet(accessToken: token, refreshToken: token, idToken: token, expiresAt: Date(), scopes: [], savedAt: Date())
        #expect(!String(describing: set).contains("synthetic") && !String(reflecting: set).contains("synthetic"))
        let failures: [ProviderFailure] = [.authorizationRejected, .quotaExceeded, .invalidResponse(.toolCall), .network(offline: false)]
        for failure in failures {
            #expect(!failure.userMessage.isEmpty)
            #expect(!String(describing: failure).contains("synthetic"))
        }
    }

    @Test("Keychain queries stay in the selected store and never synchronize", arguments: [true, false])
    func keychainAttributes(protected: Bool) {
        let store = KeychainSecretStore(service: "dev.ruigrok.swoop.tests.providers", useDataProtectionKeychain: protected)
        let key = SecretKey.apiKey(ConnectionID())
        let query = store.baseQuery(key)
        #expect(query[kSecAttrSynchronizable as String] as? Bool == false)
        #expect(query[kSecValueData as String] == nil)
        #expect(query[kSecAttrService as String] as? String == "dev.ruigrok.swoop.tests.providers")
        let attributes = store.addAttributes(Data(syntheticKey.utf8), key: key)
        if protected {
            #expect(query[kSecUseDataProtectionKeychain as String] as? Bool == true)
            #expect(attributes[kSecAttrAccessible as String] as? String == kSecAttrAccessibleWhenUnlockedThisDeviceOnly as String)
        } else {
            #expect(query[kSecUseDataProtectionKeychain as String] == nil)
            #expect(attributes[kSecAttrAccessible as String] == nil)
        }
        #expect(attributes[kSecValueData as String] as? Data == Data(syntheticKey.utf8))
        #expect(!key.account.contains("@"))
    }
}
