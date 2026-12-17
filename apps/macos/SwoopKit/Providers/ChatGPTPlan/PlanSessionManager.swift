import Foundation
import os

/// Owns stored ChatGPT plan credentials: supplies access tokens, refreshes
/// them (one refresh at a time per connection, because refresh tokens rotate),
/// tracks the browser sign-in of each connection and signs out with
/// revocation. Never switches to another billing path.
///
/// Every outstanding operation is tracked per connection. Sign-out and
/// removal cancel a running sign-in and refresh, and their late results are
/// rejected, so neither can undo a sign-out or a removal.
///
/// Every token source is bound to the session generation current when it was
/// created. Sign-out and removal advance the generation before they change
/// the stored credentials; a sign-in advances it in the same actor step as
/// its successful write (a failed write changes nothing). A request that
/// started earlier never receives a token installed later.
public actor PlanSessionManager {
    /// Identifies one tracked sign-in attempt and the session epoch it started in.
    struct SignInTicket: Sendable {
        let id: UUID
        let epoch: UInt64
    }

    private enum RefreshResult: Sendable {
        case token(SecretToken)
        case failure(ProviderFailure)
        /// Signed out, removed or signed in again while the refresh ran. Its result was not stored.
        case superseded
    }

    private struct Refresh {
        let id: UUID
        let task: Task<RefreshResult, Never>
    }

    private struct SignIn {
        let id: UUID
        let task: Task<Result<PlanAccountSummary, ProviderFailure>, Never>
    }

    private struct Revocation {
        let refreshToken: SecretToken
        let clientID: String
    }

    private let store: any SecretStore
    private let tokenClient: PlanTokenClient
    private let clock: any ProviderClock
    private let now: @Sendable () -> Date
    private var refreshes: [ConnectionID: Refresh] = [:]
    private var signIns: [ConnectionID: SignIn] = [:]
    /// Advanced by sign-out and removal. A sign-in that started in an earlier
    /// epoch never stores anything.
    private var epochs: [ConnectionID: UInt64] = [:]
    /// Advanced by every change to the stored tokens. A refresh stores its
    /// rotated tokens only if nothing changed while it ran.
    private var tokenRevisions: [ConnectionID: UInt64] = [:]
    /// Connections whose stored credentials could not be updated or deleted.
    /// No token is handed out until a sign-out, sign-in or cleanup succeeds.
    private var disabled: Set<ConnectionID> = []
    /// Rotated refresh tokens the keychain could not store. They are revoked
    /// at the next sign-out or removal.
    private var unstoredRefreshTokens: [ConnectionID: [Revocation]] = [:]
    /// Session generation per connection. Readable without the actor so a
    /// token source can bind to it when it is created.
    private let generations = OSAllocatedUnfairLock<[ConnectionID: UInt64]>(initialState: [:])
    /// Sign-outs and removals the accounts service has started and not yet
    /// finished, per connection. Readable without the actor: they are taken
    /// before the service's first suspension, so a cleanup retry queued
    /// meanwhile never deletes tokens a sign-out still has to read for
    /// revocation.
    private let cleanupHolds = OSAllocatedUnfairLock<[ConnectionID: Int]>(initialState: [:])
    /// Told when stored credentials could not be deleted, so the cleanup can
    /// be recorded durably before the failure is reported.
    /// The second argument is the session generation the stuck tokens
    /// belong to: a sign-in that stored new tokens meanwhile advanced it.
    private let credentialsStuck: (@Sendable (ConnectionID, UInt64) async -> Void)?
    /// Told after a refresh changed what ``summary(for:)`` reports without a
    /// user action: the tokens were discarded (expired or refused grant,
    /// keychain failure) or plan usage is no longer granted. Called after
    /// ``credentialsStuck`` (if any) has returned, so a cleanup marker is
    /// already recorded. Never blocks the actor.
    private let credentialsChanged: (@Sendable (ConnectionID) -> Void)?

    /// - Parameters:
    ///   - disabled: Connections that must hand out no token from the start,
    ///     such as those with a cleanup recorded by an earlier run.
    ///   - credentialsStuck: Called (and awaited) when a refresh leaves
    ///     tokens the keychain refuses to delete.
    ///   - credentialsChanged: Called when a refresh discarded the tokens or
    ///     lost plan usage, so a settings view can show it.
    public init(store: any SecretStore, transport: any ProviderHTTPTransport, clock: any ProviderClock = SystemProviderClock(),
                now: @escaping @Sendable () -> Date = Date.init, disabled: Set<ConnectionID> = [],
                credentialsStuck: (@Sendable (ConnectionID, UInt64) async -> Void)? = nil,
                credentialsChanged: (@Sendable (ConnectionID) -> Void)? = nil) {
        self.store = store
        tokenClient = PlanTokenClient(transport: transport)
        self.clock = clock
        self.now = now
        self.disabled = disabled
        self.credentialsStuck = credentialsStuck
        self.credentialsChanged = credentialsChanged
    }

    /// Token source for one connection, for ``OpenAIResponsesAdapter``. It is
    /// bound to the current session: after a sign-in, sign-out or removal it
    /// supplies nothing (`.cancelled`), so create one per request.
    public nonisolated func tokenSource(for connection: ConnectionID) -> some BearerTokenSource {
        PlanTokenSource(manager: self, connection: connection, generation: generation(connection))
    }

    nonisolated func generation(_ connection: ConnectionID) -> UInt64 {
        generations.withLock { $0[connection, default: 0] }
    }

    private func advanceGeneration(_ connection: ConnectionID) {
        generations.withLock { $0[connection, default: 0] &+= 1 }
    }

    public func summary(for connection: ConnectionID) -> PlanAccountSummary {
        let registration = (try? readRegistration(connection)) ?? nil
        let tokens = disabled.contains(connection) ? nil : (try? readTokens(connection)) ?? nil
        return PlanAccountSummary(email: registration?.email, isSignedIn: tokens != nil,
                                  planUsageEnabled: tokens?.planUsageGranted ?? false)
    }

    /// Whether stored credentials could not be updated or deleted.
    public func isDisabled(_ connection: ConnectionID) -> Bool { disabled.contains(connection) }

    // MARK: Tokens

    /// A token of the session current at the call. Throws `.cancelled` if a
    /// sign-in, sign-out or removal happens while it waits for a refresh.
    public func accessToken(for connection: ConnectionID) async throws(ProviderFailure) -> SecretToken {
        try await accessToken(for: connection, generation: generation(connection))
    }

    /// A token of session `generation` only. A newer session's credentials
    /// are never returned to a caller bound to an older one.
    func accessToken(for connection: ConnectionID, generation bound: UInt64) async throws(ProviderFailure) -> SecretToken {
        // A refresh superseded by a rotation of the same session may be followed by one more read.
        for _ in 0..<2 {
            guard generation(connection) == bound else { throw staleFailure(connection) }
            guard !disabled.contains(connection) else { throw .credentialStorage }
            let result: RefreshResult
            if let running = refreshes[connection] {
                result = await running.task.value
                // Whichever waiter wakes first detaches the finished refresh.
                if refreshes[connection]?.id == running.id { refreshes[connection] = nil }
            } else {
                guard let tokens = try readTokens(connection) else { throw .notSignedIn }
                guard tokens.planUsageGranted else { throw .notEligible }
                if tokens.expiresAt.timeIntervalSince(now()) > PlanConstants.refreshMargin { return tokens.accessToken }
                let id = UUID()
                let task = Task { await self.refresh(connection) }
                refreshes[connection] = Refresh(id: id, task: task)
                result = await task.value
                if refreshes[connection]?.id == id { refreshes[connection] = nil }
            }
            // The session may have changed while the refresh ran.
            guard generation(connection) == bound else { throw staleFailure(connection) }
            switch result {
            case .token(let token):
                guard !disabled.contains(connection) else { throw .credentialStorage }
                return token
            case .failure(let failure): throw failure
            case .superseded: continue
            }
        }
        throw .cancelled
    }

    /// Why a caller bound to an ended session gets nothing: signed out or
    /// disabled as for a new caller, otherwise `.cancelled` (a newer session
    /// exists whose credentials it must not receive).
    private func staleFailure(_ connection: ConnectionID) -> ProviderFailure {
        if disabled.contains(connection) { return .credentialStorage }
        let stored = (try? readTokens(connection)) ?? nil
        return stored == nil ? .notSignedIn : .cancelled
    }

    private func refresh(_ connection: ConnectionID) async -> RefreshResult {
        let epoch = epochs[connection, default: 0]
        let revision = tokenRevisions[connection, default: 0]
        let tokens: PlanTokenSet?
        let registration: PlanRegistration?
        do {
            tokens = try readTokens(connection)
            registration = try readRegistration(connection)
        } catch {
            return .failure(error)
        }
        guard let tokens, let registration else { return .failure(.notSignedIn) }
        guard let refreshToken = tokens.refreshToken else {
            // Without offline access the session ends with the access token.
            if tokens.expiresAt > now() { return .token(tokens.accessToken) }
            await discardTokens(connection)
            return .failure(.authorizationExpired)
        }
        do throws(PlanTokenFailure) {
            let response = try await tokenClient.refresh(refreshToken: refreshToken, clientID: registration.clientID)
            guard isCurrent(connection, epoch: epoch, revision: revision) else {
                // Signed out, removed or signed in again meanwhile: storing this
                // would undo that. Revoke the rotated token instead of keeping it.
                // The sign-out cancelled this task; the cleanup must still run.
                if let rotated = response.refreshToken {
                    let revocation = Revocation(refreshToken: rotated, clientID: registration.clientID)
                    _ = await Task { await self.revoke([revocation], attempts: 1) }.value
                }
                return .superseded
            }
            var updated = tokens
            updated.accessToken = response.accessToken
            updated.refreshToken = response.refreshToken ?? tokens.refreshToken
            updated.idToken = response.idToken ?? tokens.idToken
            updated.expiresAt = now().addingTimeInterval(response.expiresIn)
            updated.scopes = response.scopes ?? tokens.scopes
            updated.savedAt = now()
            do {
                try store.write(try updated.encoded(), for: .planTokens(connection))
            } catch {
                // The server has rotated the refresh token but the keychain still
                // holds the old one. Disable the connection rather than use
                // credentials that cannot be kept, and remember the new token so
                // the next sign-out or removal revokes it.
                disabled.insert(connection)
                if let rotated = response.refreshToken {
                    unstoredRefreshTokens[connection, default: []].append(
                        Revocation(refreshToken: rotated, clientID: registration.clientID))
                }
                await discardTokens(connection)
                return .failure(.credentialStorage)
            }
            tokenRevisions[connection, default: 0] &+= 1
            guard updated.planUsageGranted else {
                credentialsChanged?(connection)
                return .failure(.notEligible)
            }
            return .token(updated.accessToken)
        } catch {
            guard isCurrent(connection, epoch: epoch, revision: revision) else { return .superseded }
            switch error {
            case .unusableGrant:
                await discardTokens(connection)
                return .failure(.authorizationExpired)
            case .invalidClient: return .failure(.authorizationRejected)
            // Token endpoint failures say nothing about the model's output.
            case .malformedResponse, .transient(.invalidResponse): return .failure(.invalidRefreshResponse)
            case .transient(let failure): return .failure(failure)
            }
        }
    }

    private func isCurrent(_ connection: ConnectionID, epoch: UInt64, revision: UInt64) -> Bool {
        epochs[connection, default: 0] == epoch && tokenRevisions[connection, default: 0] == revision
    }

    // MARK: Sign-in

    /// Runs one sign-in attempt for `connection` as a tracked task. A newer
    /// attempt, sign-out or removal cancels it, which closes its listener, and
    /// its result is never stored.
    func trackSignIn(_ connection: ConnectionID,
                     _ operation: @escaping @Sendable (SignInTicket) async -> Result<PlanAccountSummary, ProviderFailure>)
        async -> Result<PlanAccountSummary, ProviderFailure> {
        // Cancelled before it was tracked: nothing starts (no listener, no browser).
        if Task.isCancelled { return .failure(.cancelled) }
        signIns[connection]?.task.cancel()
        let ticket = SignInTicket(id: UUID(), epoch: epochs[connection, default: 0])
        let task = Task { await operation(ticket) }
        signIns[connection] = SignIn(id: ticket.id, task: task)
        let result = await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
        if signIns[connection]?.id == ticket.id { signIns[connection] = nil }
        return result
    }

    /// Whether a sign-in attempt is outstanding for `connection`.
    func hasSignInInProgress(_ connection: ConnectionID) -> Bool { signIns[connection] != nil }

    func registration(for connection: ConnectionID) throws(ProviderFailure) -> PlanRegistration? {
        try readRegistration(connection)
    }

    /// The retained ID token, for `id_token_hint` on reauthorization. Never
    /// from a disabled connection: its stored credentials are awaiting cleanup.
    func idTokenHint(for connection: ConnectionID) -> SecretToken? {
        guard !disabled.contains(connection) else { return nil }
        return ((try? readTokens(connection)) ?? nil)?.idToken
    }

    /// Stores a completed sign-in. With a `ticket`, only if that attempt is
    /// still the current one and no sign-out or removal happened since it began.
    /// A cancelled caller stores nothing.
    func storeSignIn(_ registration: PlanRegistration, tokens: PlanTokenSet, for connection: ConnectionID,
                     ticket: SignInTicket? = nil) throws(ProviderFailure) {
        if let ticket {
            guard signIns[connection]?.id == ticket.id, epochs[connection, default: 0] == ticket.epoch else {
                throw .cancelled
            }
        }
        if let existing = try readRegistration(connection) {
            // Never overwrite another account's registration.
            guard existing.subject == registration.subject, existing.clientID == registration.clientID else {
                throw .authorizationRejected
            }
        }
        guard let data = try? JSONEncoder().encode(registration) else { throw .invalidRequest(.payload) }
        let encoded = try tokens.encoded()
        // Checked here, on the actor, with no suspension until the write: a
        // sign-in cancelled after its last check in the flow stores nothing.
        try Task.checkCancellation(or: .cancelled)
        do {
            try store.write(data, for: .planRegistration(connection))
            try store.write(encoded, for: .planTokens(connection))
        } catch {
            // Nothing changes: the previous tokens are still the stored ones,
            // in the same session. A refresh of them stays tracked (a later
            // caller waits for it instead of sending the same refresh token a
            // second time), and a stuck-credential report it makes still
            // matches the generation.
            throw .credentialStorage
        }
        // Token sources bound to the previous session stop now. The write and
        // this advance happen in one step on the actor, with no suspension,
        // so no request bound to the previous session can receive the new tokens.
        advanceGeneration(connection)
        // Only now that the new tokens are stored is a refresh of the previous
        // session stale. Detach it so it does not hold up (or answer) callers
        // of the new one. It is not cancelled, so it still reads its response
        // to the end and revokes the rotated token it can no longer store;
        // its own callers get nothing. No suspension since the write, so no
        // caller can have started a refresh of the new tokens in between.
        refreshes[connection] = nil
        // Any running refresh started from the previous tokens is now stale.
        tokenRevisions[connection, default: 0] &+= 1
        disabled.remove(connection)
    }

    // MARK: Sign-out

    /// Cancels any sign-in and refresh, deletes the tokens, then attempts
    /// revocation (bounded retries on network and server errors) whatever the
    /// local outcome. The registration and host ID stay for a later sign-in.
    /// If the keychain refuses the deletion, the connection stays disabled and
    /// ``retryCleanup(_:includingRegistration:)`` or another sign-out retries it.
    public func signOut(_ connection: ConnectionID) async -> CredentialRemovalOutcome {
        await endAndDelete(connection, includingRegistration: false)
    }

    /// Signs out and also forgets the registration. Everything local is
    /// deleted before revocation is awaited.
    public func remove(_ connection: ConnectionID) async -> CredentialRemovalOutcome {
        await endAndDelete(connection, includingRegistration: true)
    }

    private func endAndDelete(_ connection: ConnectionID, includingRegistration: Bool) async -> CredentialRemovalOutcome {
        endSession(connection)
        var unknown = false
        let stored: PlanTokenSet?
        do {
            stored = try readTokens(connection)
        } catch {
            stored = nil
            unknown = true
        }
        let registration = (try? readRegistration(connection)) ?? nil
        var deleted = deleteTokens(connection)
        if includingRegistration {
            do {
                try store.delete(.planRegistration(connection))
            } catch {
                deleted = false
            }
        }
        if deleted { disabled.remove(connection) } else { disabled.insert(connection) }

        // Local state is final here; only revocation remains, which may suspend.
        var pending = unstoredRefreshTokens.removeValue(forKey: connection) ?? []
        if let refreshToken = stored?.refreshToken, let registration {
            pending.insert(Revocation(refreshToken: refreshToken, clientID: registration.clientID), at: 0)
        }
        let revocation: PlanRevocationOutcome
        if pending.isEmpty {
            revocation = stored == nil && !unknown ? .nothingToRevoke : .unconfirmed
        } else {
            let unconfirmed = await revoke(pending, attempts: 3)
            revocation = unconfirmed.isEmpty ? .confirmed : .unconfirmed
        }
        return CredentialRemovalOutcome(revocation: revocation, credentialsDeleted: deleted)
    }

    /// Marks a sign-out or removal of `connection` as running until
    /// ``releaseCleanup(_:)``. While held, ``retryCleanup(_:includingRegistration:)``
    /// changes nothing.
    public nonisolated func holdCleanup(_ connection: ConnectionID) {
        cleanupHolds.withLock { $0[connection, default: 0] += 1 }
    }

    public nonisolated func releaseCleanup(_ connection: ConnectionID) {
        cleanupHolds.withLock { holds in
            let remaining = holds[connection, default: 0] - 1
            holds[connection] = remaining > 0 ? remaining : nil
        }
    }

    nonisolated func isCleanupHeld(_ connection: ConnectionID) -> Bool {
        cleanupHolds.withLock { $0[connection] != nil }
    }

    /// Retries deleting what a sign-out or removal could not. Local only: no
    /// network. Returns true when nothing is left to delete.
    ///
    /// Changes nothing and returns false while a sign-out or removal of the
    /// connection is running (it owns the stored tokens until it has read
    /// them for revocation) or a sign-in is in progress (it replaces them).
    @discardableResult
    public func retryCleanup(_ connection: ConnectionID, includingRegistration: Bool) -> Bool {
        guard !isCleanupHeld(connection), signIns[connection] == nil else { return false }
        // A successful sign-in replaces the disabled tokens and may finish
        // before an old cleanup marker is cleared. Never delete its replacement.
        if !includingRegistration && !disabled.contains(connection) { return true }
        endSession(connection)
        var deleted = deleteTokens(connection)
        if includingRegistration {
            do {
                try store.delete(.planRegistration(connection))
            } catch {
                disabled.insert(connection)
                deleted = false
            }
        }
        if deleted { disabled.remove(connection) }
        return deleted
    }

    /// Best-effort revocation of a refresh token that was issued but never
    /// stored (a sign-in cancelled or rejected after the code exchange). Runs
    /// even if the caller was cancelled. One attempt; the result is not reported.
    func revokeDiscarded(_ refreshToken: SecretToken?, clientID: String) async {
        guard let refreshToken else { return }
        let revocation = Revocation(refreshToken: refreshToken, clientID: clientID)
        _ = await Task { await self.revoke([revocation], attempts: 1) }.value
    }

    /// Hands out no token for `connection` until a cleanup, sign-out or sign-in succeeds.
    public func disable(_ connection: ConnectionID) { disabled.insert(connection) }

    /// Revokes each token, retrying network and server errors. Returns those not confirmed.
    private func revoke(_ revocations: [Revocation], attempts: Int) async -> [Revocation] {
        var unconfirmed: [Revocation] = []
        for revocation in revocations {
            var confirmed = false
            retry: for attempt in 0..<attempts {
                guard !Task.isCancelled else { break }
                do throws(PlanTokenFailure) {
                    try await tokenClient.revoke(refreshToken: revocation.refreshToken, clientID: revocation.clientID)
                    confirmed = true
                    break
                } catch {
                    guard case .transient(let failure) = error, attempt < attempts - 1 else { break }
                    switch failure {
                    case .network, .timedOut, .serviceUnavailable:
                        do {
                            try await clock.sleep(until: clock.deadline(after: .milliseconds(500 << attempt)))
                        } catch { break retry }
                    default:
                        break retry
                    }
                }
            }
            if !confirmed { unconfirmed.append(revocation) }
        }
        return unconfirmed
    }

    /// Ends every outstanding operation of `connection` and starts a new epoch.
    private func endSession(_ connection: ConnectionID) {
        advanceGeneration(connection)
        epochs[connection, default: 0] &+= 1
        tokenRevisions[connection, default: 0] &+= 1
        signIns.removeValue(forKey: connection)?.task.cancel()
        refreshes.removeValue(forKey: connection)?.task.cancel()
    }

    // MARK: Storage

    private func readRegistration(_ connection: ConnectionID) throws(ProviderFailure) -> PlanRegistration? {
        let data: Data?
        do {
            data = try store.read(.planRegistration(connection))
        } catch {
            throw .credentialStorage
        }
        return data.flatMap { try? JSONDecoder().decode(PlanRegistration.self, from: $0) }
    }

    private func readTokens(_ connection: ConnectionID) throws(ProviderFailure) -> PlanTokenSet? {
        let data: Data?
        do {
            data = try store.read(.planTokens(connection))
        } catch {
            throw .credentialStorage
        }
        return data.flatMap(PlanTokenSet.decode)
    }

    /// Deletes the tokens. On failure the connection is disabled so the
    /// remaining item is never used. Returns whether the item is gone.
    @discardableResult
    private func deleteTokens(_ connection: ConnectionID) -> Bool {
        tokenRevisions[connection, default: 0] &+= 1
        do {
            try store.delete(.planTokens(connection))
            return true
        } catch {
            disabled.insert(connection)
            return false
        }
    }

    /// Tokens that can no longer be used. A failed deletion disables the
    /// connection and is reported before the caller sees the failure.
    private func discardTokens(_ connection: ConnectionID) async {
        if !deleteTokens(connection) {
            await credentialsStuck?(connection, generation(connection))
        }
        credentialsChanged?(connection)
    }
}

struct PlanTokenSource: BearerTokenSource {
    let manager: PlanSessionManager
    let connection: ConnectionID
    /// The session this source was created in.
    let generation: UInt64

    func bearerToken() async throws(ProviderFailure) -> SecretToken {
        try await manager.accessToken(for: connection, generation: generation)
    }
}
