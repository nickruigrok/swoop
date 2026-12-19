import Foundation
import os

/// The service behind provider settings and the panel's connection and model
/// picker. It manages connections, credentials, model lists, capability tests
/// and the persisted selection, and keeps ``coordinator`` in sync. It has no
/// UI and never acts on the desktop.
public actor ProviderAccounts {
    public struct Snapshot: Hashable, Sendable {
        public let connections: [ProviderConnection]
        public let selection: ModelSelection?
        /// Every recorded capability result, one per connection and model.
        public let verifiedModels: [ModelSelection]
        /// Connections whose stored credentials could not all be deleted yet.
        /// A listed connection that still exists hands out no credential; a
        /// listed one that was removed still has keychain items. Cleared by
        /// ``ProviderAccounts/retryCredentialCleanup()``, a successful
        /// sign-out or sign-in, and at launch.
        public let pendingCredentialCleanup: Set<ConnectionID>
        /// The part of ``pendingCredentialCleanup`` owned by a sign-out,
        /// removal or sign-in that is still running. Its marker is durable (a quit
        /// leaves it for the next launch) but it is not a failure yet, and a
        /// retry leaves it alone.
        public let credentialCleanupInProgress: Set<ConnectionID>

        public init(connections: [ProviderConnection], selection: ModelSelection?,
                    verifiedModels: [ModelSelection] = [], pendingCredentialCleanup: Set<ConnectionID> = [],
                    credentialCleanupInProgress: Set<ConnectionID> = []) {
            self.connections = connections
            self.selection = selection
            self.verifiedModels = verifiedModels
            self.pendingCredentialCleanup = pendingCredentialCleanup
            self.credentialCleanupInProgress = credentialCleanupInProgress
        }
    }

    public enum APIKeyProblem: Error, Hashable, Sendable {
        case format(APIKeyFormat.Problem)
        case storage
    }

    /// Owns generation, consent and in-flight requests for the session.
    public nonisolated let coordinator: ProviderCoordinator

    /// A running capability test. Cancelled when its connection's credential
    /// or account changes, and when the selection switches.
    private struct Verification {
        let connection: ConnectionID
        var task: Task<Result<String, ProviderFailure>, Never>?
        /// Asked by the adapter immediately before the request leaves.
        /// Sealed when the test is cancelled, so a late send is refused.
        var observer: ProviderTransferObserver?
    }

    private let preferencesStore: any ProviderPreferencesStore
    private let secrets: any SecretStore
    private let factory: ProviderAdapterFactory
    private let plan: PlanSessionManager
    private let signInFlow: PlanSignInFlow
    private let clock: any ProviderClock
    private let now: @Sendable () -> Date
    private let verificationDeadline: Duration
    private var preferences: ProviderPreferences
    private var modelListings: [UUID: (connection: ConnectionID, cancel: @Sendable () -> Void)] = [:]
    private var verifications: [UUID: Verification] = [:]
    /// Advanced whenever a connection's credential or account changes (key
    /// replacement, sign-in, sign-out, removal). Model lists and test results
    /// obtained under an older revision are discarded.
    private var credentialRevisions: [ConnectionID: UInt64] = [:]
    /// Binds token sources to the credential they were created for.
    private let gate: CredentialGate
    /// The latest operation that set or cleared each cleanup marker. An
    /// operation clears a marker only if no other one touched it since, so an
    /// older sign-out never clears a newer removal's marker.
    private var cleanupClaims: [ConnectionID: UInt64] = [:]
    private var nextCleanupClaim: UInt64 = 0
    // Only failed refreshes belong to a specific set of stored tokens.
    // Sign-out and removal own their markers independently of token rotation.
    private var failedRefreshGeneration: [ConnectionID: UInt64] = [:]
    /// Sign-outs, removals and sign-ins running per connection. A cleanup
    /// marker of such a connection is not a failure yet: the stored
    /// credentials belong to the operation until it finishes (a sign-out
    /// still reads the refresh token for revocation, a sign-in replaces the
    /// tokens). A retry skips them and only handles markers whose operation
    /// already failed.
    private var credentialOperations: [ConnectionID: Int] = [:]
    /// Sign-outs and removals started per connection. A sign-in that sees
    /// this change while it runs does not report success: its tokens were
    /// (or are being) deleted.
    private var accountEndings: [ConnectionID: UInt64] = [:]
    private let credentialChangeBroadcast: CredentialChangeBroadcast

    /// - Parameters:
    ///   - scripted: Adapter for `.scripted` connections (tests and offline demonstrations).
    ///   - agentName: Name shown by OpenAI at first plan registration.
    public init(preferences: any ProviderPreferencesStore = UserDefaultsProviderPreferences(),
                secrets: any SecretStore = KeychainSecretStore(),
                transport: any ProviderHTTPTransport = URLSessionProviderTransport(),
                clock: any ProviderClock = SystemProviderClock(),
                now: @escaping @Sendable () -> Date = Date.init,
                browser: @escaping BrowserOpener = SystemBrowser.open,
                callbackListener: @escaping CallbackListenerFactory = { try await LoopbackCallbackListener.start() },
                jwks: (any JSONWebKeySource)? = nil,
                scripted: ScriptedProvider? = nil,
                agentName: String = "Swoop",
                requestDeadline: Duration = ProviderRequestLimits.defaultDeadline,
                verificationDeadline: Duration = .seconds(30)) {
        preferencesStore = preferences
        let loaded = preferences.load()
        self.preferences = loaded
        self.secrets = secrets
        self.clock = clock
        self.now = now
        self.verificationDeadline = verificationDeadline
        // Reconstructed from the stored preferences: a cleanup left by an
        // earlier run blocks the connection before anything can ask for a
        // credential, not only once ``restore()`` runs.
        let gate = CredentialGate(blocked: loaded.pendingCredentialCleanup)
        self.gate = gate
        let reference = AccountsReference()
        let broadcast = CredentialChangeBroadcast()
        credentialChangeBroadcast = broadcast
        let plan = PlanSessionManager(store: secrets, transport: transport, clock: clock, now: now,
                                      disabled: loaded.pendingCredentialCleanup,
                                      credentialsStuck: { await reference.value?.recordStuckCredentials($0, generation: $1) },
                                      credentialsChanged: { broadcast.post($0) })
        self.plan = plan
        let factory = ProviderAdapterFactory(secrets: secrets, transport: transport, plan: plan, scripted: scripted,
                                             gate: gate)
        self.factory = factory
        signInFlow = PlanSignInFlow(
            manager: plan, tokenClient: PlanTokenClient(transport: transport),
            validator: IDTokenValidator(keys: jwks ?? RemoteJSONWebKeySource(transport: transport)),
            startListener: callbackListener, openBrowser: browser, clock: clock, now: now, agentName: agentName)
        coordinator = ProviderCoordinator(clock: clock, requestDeadline: requestDeadline) { factory.adapter(for: $0) }
        reference.value = self
    }

    /// Applies the stored selection to the coordinator and retries any
    /// keychain cleanup left from an earlier run. Call once at launch; it
    /// sends nothing.
    public func restore() async {
        for connection in preferences.pendingCredentialCleanup where self.connection(connection) != nil {
            await plan.disable(connection)
        }
        await retryCredentialCleanup()
        let selection = preferences.selection
        let connection = selection.flatMap { selection in preferences.connections.first { $0.id == selection.connectionID } }
        if connection == nil, preferences.selection != nil {
            preferences.selection = nil
            persist()
        }
        await coordinator.select(connection, connection == nil ? nil : selection)
    }

    /// Connections whose stored credentials or plan state changed without a
    /// user action on them: a request's token refresh found the sign-in
    /// expired or refused (tokens deleted, or a cleanup recorded when the
    /// keychain refused) or plan usage withdrawn. Read ``snapshot`` and
    /// ``planSummary(_:)`` again when one arrives. Each call returns a new
    /// stream; it ends when the caller stops iterating.
    public nonisolated func credentialChanges() -> AsyncStream<ConnectionID> {
        credentialChangeBroadcast.subscribe()
    }

    public var snapshot: Snapshot {
        Snapshot(connections: preferences.connections, selection: preferences.selection,
                 verifiedModels: preferences.verifiedModels, pendingCredentialCleanup: preferences.pendingCredentialCleanup,
                 credentialCleanupInProgress: preferences.pendingCredentialCleanup.filter { credentialOperations[$0] != nil })
    }

    // MARK: Connections

    /// Stores the key in the keychain and adds an API-billed connection.
    public func addAPIKeyConnection(label: String, apiKey: String) throws(APIKeyProblem) -> ProviderConnection {
        let connection = ProviderConnection(kind: .openAIAPIKey, label: Self.label(label, default: "OpenAI API key"))
        let token = try Self.normalizedKey(apiKey)
        do {
            try secrets.write(Data(token.value.utf8), for: .apiKey(connection.id))
        } catch {
            throw .storage
        }
        preferences.connections.append(connection)
        persist()
        return connection
    }

    /// Replaces a stored key. Before the new key is written, active work on
    /// the connection is cancelled, its consent ends, running capability tests
    /// stop and its verified capabilities are cleared: the new key may belong
    /// to another account or project, so every model must be tested again.
    public func replaceAPIKey(_ connection: ConnectionID, apiKey: String) async throws(APIKeyProblem) {
        guard self.connection(connection)?.kind == .openAIAPIKey else { throw .storage }
        let token = try Self.normalizedKey(apiKey)
        invalidateCredential(connection, resetCapabilities: true)
        await coordinator.invalidate(connection: connection, resetCapabilities: true)
        guard self.connection(connection) != nil else { throw .storage }
        // Anything started while the coordinator was being invalidated is
        // bound to the old key. Advanced with no suspension before the write,
        // so no source created earlier can return the new key.
        invalidateCredential(connection, resetCapabilities: true)
        let written: Bool
        do {
            try secrets.write(Data(token.value.utf8), for: .apiKey(connection))
            written = true
        } catch {
            written = false
        }
        // A capability result recorded or consent granted on the coordinator
        // during the first invalidation described the old key.
        await coordinator.invalidate(connection: connection, resetCapabilities: true)
        guard written else { throw .storage }
    }

    /// Adds a ChatGPT plan connection. Call ``signIn(_:)`` afterwards.
    public func addPlanConnection(label: String) -> ProviderConnection {
        add(ProviderConnection(kind: .chatGPTPlan, label: Self.label(label, default: "ChatGPT plan")))
    }

    /// Adds the local scripted provider (tests and offline demonstrations).
    public func addScriptedConnection(label: String = "Scripted (offline)") -> ProviderConnection {
        add(ProviderConnection(kind: .scripted, label: Self.label(label, default: "Scripted (offline)")))
    }

    /// Renames a connection. If the coordinator holds it, it gets the renamed
    /// connection through ``ProviderCoordinator/relabel(_:)``, which keeps
    /// consent and work, so consent and previews show the current name.
    public func rename(_ connection: ConnectionID, to label: String) async {
        guard let index = preferences.connections.firstIndex(where: { $0.id == connection }) else { return }
        preferences.connections[index].label = Self.label(label, default: preferences.connections[index].label)
        persist()
        guard let renamed = self.connection(connection) else { return }
        // Only relabels what the coordinator already holds: a stored but
        // inactive connection (remote providers off) is never made active.
        await coordinator.relabel(renamed)
    }

    /// Disconnects: stops active work, a sign-in in progress and capability
    /// tests, revokes plan sessions where possible, deletes every stored
    /// credential of the connection and clears its selection and verification
    /// results. The connection is removed even if the keychain refuses a
    /// deletion; that cleanup is then remembered and retried
    /// (``CredentialRemovalOutcome/credentialsDeleted`` is false).
    @discardableResult
    public func remove(_ connection: ConnectionID) async -> CredentialRemovalOutcome? {
        guard let removed = self.connection(connection) else { return nil }
        accountEndings[connection, default: 0] &+= 1
        // Owned by this removal until it returns: a retry must not delete
        // anything before the plan manager has read the token to revoke.
        beginCredentialOperation(connection)
        defer { endCredentialOperation(connection) }
        // The removal and its cleanup marker are stored together before
        // anything is deleted or awaited: if the app quits during revocation
        // or after a refused deletion, the next launch finishes the cleanup.
        preferences.connections.removeAll { $0.id == connection }
        if preferences.selection?.connectionID == connection { preferences.selection = nil }
        let claim = markCleanupPending(connection)
        invalidateCredential(connection, resetCapabilities: true)
        await coordinator.invalidate(connection: connection, resetCapabilities: true, deselect: true)

        var revocation: PlanRevocationOutcome?
        var deleted = true
        if removed.kind == .chatGPTPlan {
            let outcome = await plan.remove(connection)
            revocation = outcome.revocation
            deleted = outcome.credentialsDeleted
        }
        for key in SecretKey.all(for: connection) {
            do {
                try secrets.delete(key)
            } catch {
                deleted = false
            }
        }
        if deleted { clearCleanupPending(connection, claim: claim) }
        return CredentialRemovalOutcome(revocation: revocation, credentialsDeleted: deleted)
    }

    /// Retries keychain deletions that failed during sign-out or removal.
    /// Local only: nothing is sent. A marker whose sign-out or removal is
    /// still running is not a failure and is left to that operation.
    /// Returns the connections still waiting after a failure.
    @discardableResult
    public func retryCredentialCleanup() async -> Set<ConnectionID> {
        for connection in preferences.pendingCredentialCleanup where isRetryable(connection) {
            let claim = cleanupClaim(connection)
            let done: Bool
            if self.connection(connection) != nil {
                done = await plan.retryCleanup(connection, includingRegistration: false)
            } else {
                var allDeleted = await plan.retryCleanup(connection, includingRegistration: true)
                // The plan manager call suspended: only delete if this retry
                // still owns the marker.
                guard ownsCleanup(connection, claim: claim) else { continue }
                for key in SecretKey.all(for: connection) {
                    do {
                        try secrets.delete(key)
                    } catch {
                        allDeleted = false
                    }
                }
                done = allDeleted
            }
            // Another sign-out, removal or failure may have claimed the marker meanwhile.
            if done, ownsCleanup(connection, claim: claim) { clearCleanupPending(connection, claim: claim) }
        }
        return preferences.pendingCredentialCleanup.filter { credentialOperations[$0] == nil }
    }

    // MARK: ChatGPT plan

    /// Runs the official sign-in in the system browser. User-initiated only.
    /// A sign-out or removal of the connection while it runs cancels it and
    /// nothing is stored; one that starts after the tokens were stored makes
    /// it throw `.cancelled` instead of reporting a session that is gone.
    public func signIn(_ connection: ConnectionID) async throws(ProviderFailure) -> PlanAccountSummary {
        guard self.connection(connection)?.kind == .chatGPTPlan else { throw .noSelection }
        let endings = accountEndings[connection, default: 0]
        // The sign-in owns the stored tokens until it returns: a cleanup
        // retry must not delete the tokens it stores before it has cleared
        // the cleanup marker.
        beginCredentialOperation(connection)
        defer { endCredentialOperation(connection) }
        let hostID = planHostID()
        let claimAtStore = OSAllocatedUnfairLock<UInt64?>(initialState: nil)
        let summary = try await signInFlow.signIn(connection: connection, hostID: hostID) { sameAccount in
            let claim = await self.prepareForNewCredentials(connection, sameAccount: sameAccount)
            claimAtStore.withLock { $0 = claim }
        }
        guard self.connection(connection) != nil, accountEndings[connection, default: 0] == endings else { throw .cancelled }
        // New tokens replaced whatever a failed sign-out left behind, unless
        // another operation claimed the cleanup after this sign-in prepared.
        if let failed = failedRefreshGeneration[connection], failed != plan.generation(connection) {
            // The refresh reported a deletion failure between preparation and
            // storage. The new sign-in has already replaced those tokens.
            clearCleanupPending(connection, claim: cleanupClaim(connection))
        } else if let claim = claimAtStore.withLock({ $0 }) {
            clearCleanupPending(connection, claim: claim)
        }
        // Anything started between preparation and storing is stale too.
        invalidateCredential(connection, resetCapabilities: false)
        await coordinator.invalidate(connection: connection, resetCapabilities: false)
        // Signed out or removed while the coordinator was invalidated.
        guard self.connection(connection) != nil, accountEndings[connection, default: 0] == endings else { throw .cancelled }
        return summary
    }

    public func planSummary(_ connection: ConnectionID) async -> PlanAccountSummary {
        await plan.summary(for: connection)
    }

    /// Stops active work, a sign-in in progress and capability tests, then
    /// revokes and clears tokens. The registration stays. If the keychain
    /// refuses the deletion the connection stays disabled and the cleanup is
    /// retried (``CredentialRemovalOutcome/credentialsDeleted`` is false).
    public func signOut(_ connection: ConnectionID) async -> CredentialRemovalOutcome {
        accountEndings[connection, default: 0] &+= 1
        // Owned by this sign-out until it returns: a retry must not delete the
        // tokens before the plan manager has read the refresh token to revoke.
        beginCredentialOperation(connection)
        defer { endCredentialOperation(connection) }
        // Recorded before deleting or awaiting: a quit during revocation or a
        // refused deletion leaves the connection disabled at the next launch.
        let claim = self.connection(connection) != nil ? markCleanupPending(connection) : nil
        invalidateCredential(connection, resetCapabilities: false)
        await coordinator.invalidate(connection: connection, resetCapabilities: false)
        let outcome = await plan.signOut(connection)
        invalidateCredential(connection, resetCapabilities: false)
        // A removal's marker (connection gone) or a newer operation's is never cleared here.
        if let claim, outcome.credentialsDeleted, self.connection(connection) != nil {
            clearCleanupPending(connection, claim: claim)
        }
        return outcome
    }

    // MARK: Models

    /// Lists models with the connection's own credential. User-initiated:
    /// nothing is fetched at launch or in the background. A list that arrives
    /// after the credential changed is discarded (`.cancelled`).
    public func listModels(_ connection: ConnectionID) async throws(ProviderFailure) -> [ModelInfo] {
        guard let found = self.connection(connection), let adapter = factory.adapter(for: found) else {
            throw .noSelection
        }
        let revision = credentialRevisions[connection, default: 0]
        try Task.checkCancellation(or: .cancelled)
        let id = UUID()
        let deadline = clock.deadline(after: verificationDeadline)
        let listing = Task { [clock] in
            await ProviderCoordinator.race(clock: clock, deadline: deadline) { () throws(ProviderFailure) in
                try await adapter.listModels()
            }
        }
        modelListings[id] = (connection, { listing.cancel() })
        defer { modelListings[id] = nil }
        let result = await withTaskCancellationHandler { await listing.value } onCancel: { listing.cancel() }
        try Task.checkCancellation(or: .cancelled)
        guard credentialRevisions[connection, default: 0] == revision, self.connection(connection) != nil else {
            throw .cancelled
        }
        return try result.get()
    }

    /// Selects a model. Changing the pair cancels active work and running
    /// capability tests, starts a new generation and clears consent.
    @discardableResult
    public func select(_ connection: ConnectionID, model: ModelID) async -> ModelSelection? {
        guard let found = self.connection(connection) else { return nil }
        let selection = knownSelection(connection, model)
        if preferences.selection?.binds(selection) != true { cancelVerifications(for: nil) }
        preferences.selection = selection
        persist()
        await coordinator.select(found, selection)
        return selection
    }

    /// A delayed picker event must not clear a newer selection.
    @discardableResult
    public func clearSelection(ifMatching expected: ModelSelection? = nil) async -> Bool {
        if let expected, preferences.selection?.binds(expected) != true { return false }
        if preferences.selection != nil { cancelVerifications(for: nil) }
        preferences.selection = nil
        persist()
        await coordinator.select(nil, nil)
        return true
    }

    /// User-initiated capability test with synthetic content. Records the
    /// result for this connection and model. Throws `.cancelled` and records
    /// nothing if the selection switches or the connection's credential or
    /// account changes while it runs; in that case the (potentially billable)
    /// image step never starts.
    public func verify(_ connection: ConnectionID, model: ModelID, includeImage: Bool,
                       outputMode: ProposalOutputMode = .nativeSchema,
                       includeNumbered: Bool = false) async throws(ProviderFailure) -> ModelCapabilities {
        try await verifyReporting(connection, model: model, includeImage: includeImage, outputMode: outputMode,
                                  includeNumbered: includeNumbered).capabilities
    }

    /// Same as ``verify(_:model:includeImage:outputMode:includeNumbered:)``, and says how each
    /// step ended. Tests exactly `outputMode`, which the user chose: a failure
    /// never starts a test in another mode, and nothing is retried. A passed
    /// test stores `outputMode` for this pair; a failed one replaces the stored
    /// result unless it would discard a verified result of another mode.
    /// `includeNumbered` adds the numbered Guide highlight step after a
    /// passed proposal step; its failure only keeps Guide to single targets.
    public func verifyReporting(_ connection: ConnectionID, model: ModelID, includeImage: Bool,
                                outputMode: ProposalOutputMode,
                                includeNumbered: Bool = false) async throws(ProviderFailure) -> ModelVerificationReport {
        guard let found = self.connection(connection), let adapter = factory.adapter(for: found) else {
            throw .noSelection
        }
        let id = UUID()
        let revision = credentialRevisions[connection, default: 0]
        verifications[id] = Verification(connection: connection, task: nil)
        defer { verifications[id] = nil }
        let stored = knownSelection(connection, model).capabilities
        // Results of another mode say nothing about this one.
        var capabilities = stored.outputMode == outputMode ? stored : ModelCapabilities(outputMode: outputMode)
        let proposal: ModelVerificationOutcome
        var image: ModelVerificationOutcome?
        var numbered: ModelVerificationOutcome?
        do throws(ProviderFailure) {
            // Every kind, the scripted provider included, goes through its adapter
            // with the same synthetic requests, so the fake and real adapters agree.
            let (request, body) = try ModelVerification.proposalBody(model: model, outputMode: outputMode)
            proposal = try await check(adapter, body, verification: id) {
                ModelVerification.checkProposal($0, request: request)
            }
            capabilities.structuredProposals = proposal == .passed ? .verified(on: now()) : .unsupported
            // A delayed text answer must not start the image step for a changed account.
            try ensureCurrent(id, connection: connection, revision: revision)
            if proposal != .passed {
                // Images are only ever sent with a structured request; an
                // earlier image result says nothing about this answer.
                capabilities.imageInput = .unverified
                capabilities.numberedHighlights = .unverified
            } else if includeNumbered {
                let (request, body) = try ModelVerification.numberedBody(model: model, outputMode: outputMode)
                let outcome = try await check(adapter, body, verification: id) {
                    ModelVerification.checkNumbered($0, request: request)
                }
                capabilities.numberedHighlights = outcome == .passed ? .verified(on: now()) : .unsupported
                numbered = outcome
                try ensureCurrent(id, connection: connection, revision: revision)
            }
            if proposal == .passed, includeImage {
                let outcome = try await check(adapter, try ModelVerification.imageBody(model: model, outputMode: outputMode),
                                              verification: id, capability: .imageInput, ModelVerification.checkImage)
                capabilities.imageInput = outcome == .passed ? .verified(on: now()) : .unsupported
                image = outcome
            }
        } catch {
            if case .unsupportedCapability(.model) = error {
                // The model is not available to this credential: an earlier
                // `.verified` result for it, in any mode, must not survive.
                try ensureCurrent(id, connection: connection, revision: revision)
                await record(ModelSelection(connectionID: connection, modelID: model, capabilities: ModelCapabilities(
                    structuredProposals: .unsupported, imageInput: .unsupported, outputMode: outputMode)))
            }
            throw error
        }
        try ensureCurrent(id, connection: connection, revision: revision)
        let keepsOtherMode = proposal != .passed && stored.outputMode != outputMode && stored.structuredProposals.isVerified
        if !keepsOtherMode {
            await record(ModelSelection(connectionID: connection, modelID: model, capabilities: capabilities))
        }
        return ModelVerificationReport(capabilities: keepsOtherMode ? stored : capabilities, outputMode: outputMode,
                                       proposal: proposal, image: image, numbered: numbered)
    }

    // MARK: Private

    private func check(_ adapter: any ProviderAdapter, _ body: Data, verification id: UUID,
                       capability: ProviderCapability = .structuredProposals,
                       _ accept: @Sendable (String) -> Bool) async throws(ProviderFailure) -> ModelVerificationOutcome {
        guard verifications[id] != nil else { throw .cancelled }
        // A cancelled caller never starts a (potentially billable) request.
        try Task.checkCancellation(or: .cancelled)
        let clock = clock
        let deadline = clock.deadline(after: verificationDeadline)
        // The same send guard as a session request: the adapter asks the
        // observer after its credential lookup (which may refresh a plan
        // token), immediately before the bytes leave, and nothing is sent at
        // or after the deadline or once the test was cancelled.
        let observer = ProviderTransferObserver(clock: clock)
        observer.limitSend(approvalExpires: deadline, deadline: deadline)
        let task = Task {
            await ProviderCoordinator.race(adapter: adapter, body: body, observer: observer, clock: clock, deadline: deadline)
        }
        verifications[id]?.task = task
        verifications[id]?.observer = observer
        let result = await withTaskCancellationHandler { await task.value } onCancel: {
            observer.seal()
            task.cancel()
        }
        // Whatever the adapter still does after the race ended sends nothing.
        observer.seal()
        guard verifications[id] != nil else { throw .cancelled }
        switch result {
        case .success(let text):
            return accept(text) ? .passed : .invalidAnswer
        case .failure(.unsupportedCapability(let reported)) where reported == capability || reported == .other:
            return .formatUnsupported
        case .failure(.invalidResponse):
            return .invalidAnswer
        case .failure(.refusal):
            return .refused
        case .failure(let failure):
            throw failure
        }
    }

    private func ensureCurrent(_ id: UUID, connection: ConnectionID, revision: UInt64) throws(ProviderFailure) {
        guard verifications[id] != nil, credentialRevisions[connection, default: 0] == revision,
              self.connection(connection) != nil else { throw .cancelled }
    }

    /// Records durably that the stored credentials of `connection` must be
    /// deleted, and blocks its credential until they are. Persists before
    /// returning. Returns the claim to pass to ``clearCleanupPending(_:claim:)``.
    private func markCleanupPending(_ connection: ConnectionID) -> UInt64 {
        failedRefreshGeneration[connection] = nil
        nextCleanupClaim &+= 1
        cleanupClaims[connection] = nextCleanupClaim
        preferences.pendingCredentialCleanup.insert(connection)
        persist()
        gate.setBlocked(connection, true)
        return nextCleanupClaim
    }

    /// A sign-out, removal or sign-in of `connection` starts. Taken before
    /// its first suspension, here and in the plan manager.
    private func beginCredentialOperation(_ connection: ConnectionID) {
        credentialOperations[connection, default: 0] += 1
        plan.holdCleanup(connection)
    }

    private func endCredentialOperation(_ connection: ConnectionID) {
        plan.releaseCleanup(connection)
        let remaining = credentialOperations[connection, default: 0] - 1
        credentialOperations[connection] = remaining > 0 ? remaining : nil
    }

    /// A marker a retry may act on: no sign-out, removal or sign-in owns it now.
    private func isRetryable(_ connection: ConnectionID) -> Bool {
        preferences.pendingCredentialCleanup.contains(connection) && credentialOperations[connection] == nil
    }

    /// Whether a retry that read `claim` still owns the marker: nothing
    /// claimed it since and no sign-out, removal or sign-in started meanwhile.
    private func ownsCleanup(_ connection: ConnectionID, claim: UInt64) -> Bool {
        isRetryable(connection) && cleanupClaim(connection) == claim
    }

    /// Clears the marker if `claim` is still the latest operation on it.
    private func clearCleanupPending(_ connection: ConnectionID, claim: UInt64) {
        guard cleanupClaim(connection) == claim else { return }
        failedRefreshGeneration[connection] = nil
        nextCleanupClaim &+= 1
        cleanupClaims[connection] = nextCleanupClaim
        if preferences.pendingCredentialCleanup.remove(connection) != nil { persist() }
        gate.setBlocked(connection, false)
    }

    /// The latest claim on the marker of `connection`; 0 for a marker loaded at launch or none.
    private func cleanupClaim(_ connection: ConnectionID) -> UInt64 { cleanupClaims[connection, default: 0] }

    /// A refresh left plan tokens of session `generation` the keychain
    /// refuses to delete. Ignored when a sign-in stored new tokens since
    /// (the generation moved on): they replaced the stuck ones.
    func recordStuckCredentials(_ connection: ConnectionID, generation: UInt64) {
        guard self.connection(connection) != nil, plan.generation(connection) == generation else { return }
        _ = markCleanupPending(connection)
        failedRefreshGeneration[connection] = generation
    }

    /// Runs before a sign-in stores new credentials: ends consent, prepared
    /// and running work and capability tests bound to the previous ones. For
    /// a different (first) account, verified capabilities are forgotten.
    /// Returns the cleanup claim current when the credentials are stored.
    private func prepareForNewCredentials(_ connection: ConnectionID, sameAccount: Bool) async -> UInt64 {
        invalidateCredential(connection, resetCapabilities: !sameAccount)
        await coordinator.invalidate(connection: connection, resetCapabilities: !sameAccount)
        // Anything started while the coordinator was being invalidated is stale as well.
        invalidateCredential(connection, resetCapabilities: false)
        return cleanupClaim(connection)
    }

    /// The connection's credential or account changed: stop its capability
    /// tests, discard results obtained under the old credential and, for a
    /// new credential, forget what was verified with the old one.
    private func invalidateCredential(_ connection: ConnectionID, resetCapabilities: Bool) {
        credentialRevisions[connection, default: 0] &+= 1
        gate.advance(connection)
        for listing in modelListings.values where listing.connection == connection { listing.cancel() }
        cancelVerifications(for: connection)
        guard resetCapabilities else { return }
        preferences.verifiedModels.removeAll { $0.connectionID == connection }
        if preferences.selection?.connectionID == connection { preferences.selection?.capabilities = .unverified }
        persist()
    }

    /// Cancels capability tests of `connection`, or all of them for `nil`.
    private func cancelVerifications(for connection: ConnectionID?) {
        for (id, verification) in verifications where connection == nil || verification.connection == connection {
            verification.observer?.seal()
            verification.task?.cancel()
            verifications[id] = nil
        }
    }

    /// Stores a result. For the selected pair, the coordinator's capabilities
    /// are updated without starting a new generation.
    private func record(_ verified: ModelSelection) async {
        preferences.verifiedModels.removeAll { $0.binds(verified) }
        preferences.verifiedModels.append(verified)
        let isSelected = preferences.selection?.binds(verified) == true
        if isSelected { preferences.selection = verified }
        persist()
        if isSelected { await coordinator.select(connection(verified.connectionID), verified) }
    }

    private func knownSelection(_ connection: ConnectionID, _ model: ModelID) -> ModelSelection {
        let candidate = ModelSelection(connectionID: connection, modelID: model)
        return preferences.verifiedModels.first { $0.binds(candidate) } ?? candidate
    }

    private static func normalizedKey(_ apiKey: String) throws(APIKeyProblem) -> SecretToken {
        do {
            return try APIKeyFormat.normalized(apiKey)
        } catch {
            throw .format(error)
        }
    }

    private func add(_ connection: ProviderConnection) -> ProviderConnection {
        preferences.connections.append(connection)
        persist()
        return connection
    }

    private func connection(_ id: ConnectionID) -> ProviderConnection? {
        preferences.connections.first { $0.id == id }
    }

    private func planHostID() -> String {
        if let existing = preferences.planHostID, PlanHostIdentity.isValid(existing) { return existing }
        let created = PlanHostIdentity.generate()
        preferences.planHostID = created
        persist()
        return created
    }

    private func persist() { preferencesStore.save(preferences) }

    private static func label(_ text: String, default fallback: String) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !ProviderRequestDraft.hasControlCharacters(trimmed) else { return fallback }
        return String(trimmed.prefix(64))
    }
}

/// Fans credential changes out to every subscriber without the accounts
/// actor, so the plan session manager can post one without waiting.
private final class CredentialChangeBroadcast: Sendable {
    private let subscribers = OSAllocatedUnfairLock<[UUID: AsyncStream<ConnectionID>.Continuation]>(initialState: [:])

    func subscribe() -> AsyncStream<ConnectionID> {
        let (stream, continuation) = AsyncStream<ConnectionID>.makeStream(bufferingPolicy: .bufferingNewest(32))
        let id = UUID()
        subscribers.withLock { $0[id] = continuation }
        continuation.onTermination = { [weak self] _ in _ = self?.subscribers.withLock { $0.removeValue(forKey: id) } }
        return stream
    }

    func post(_ connection: ConnectionID) {
        for continuation in subscribers.withLock({ Array($0.values) }) { continuation.yield(connection) }
    }
}

/// Lets the plan session manager, created before the accounts service exists,
/// report back to it.
private final class AccountsReference: @unchecked Sendable {
    private let lock = NSLock()
    private weak var stored: ProviderAccounts?

    var value: ProviderAccounts? {
        get { lock.withLock { stored } }
        set { lock.withLock { stored = newValue } }
    }
}
