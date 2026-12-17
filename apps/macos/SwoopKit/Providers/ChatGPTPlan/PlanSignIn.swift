import AppKit
import Foundation

/// Opens a URL in the user's default browser. Returns false if it could not.
public typealias BrowserOpener = @Sendable (URL) async -> Bool

public enum SystemBrowser {
    /// Opens nothing for a task that was cancelled before it reached the main actor.
    public static let open: BrowserOpener = { url in
        await MainActor.run { Task.isCancelled ? false : NSWorkspace.shared.open(url) }
    }
}

/// The official Continue with ChatGPT sign-in for plan usage: loopback
/// listener, system browser, PKCE, code exchange, ID-token validation and an
/// explicit check that plan usage was granted. Started only by the user.
struct PlanSignInFlow: Sendable {
    let manager: PlanSessionManager
    let tokenClient: PlanTokenClient
    let validator: IDTokenValidator
    let startListener: CallbackListenerFactory
    let openBrowser: BrowserOpener
    let clock: any ProviderClock
    let now: @Sendable () -> Date
    /// Display name shown at registration; the same for every installation.
    let agentName: String
    var timeout: Duration = .seconds(300)

    /// Runs one attempt as a task tracked by the session manager: a newer
    /// attempt, sign-out or removal of the connection cancels it (closing the
    /// listener), and a cancelled attempt never stores anything.
    ///
    /// - Parameter beforeStoring: Runs once the account is validated and
    ///   immediately before the credentials are stored, so the caller can end
    ///   consent, capability tests and work bound to the previous credentials
    ///   first. Its argument says whether the account is the one already
    ///   registered on the connection.
    func signIn(connection: ConnectionID, hostID: String,
                beforeStoring: @escaping @Sendable (_ sameAccount: Bool) async -> Void = { _ in })
        async throws(ProviderFailure) -> PlanAccountSummary {
        let flow = self
        try Task.checkCancellation(or: .cancelled)
        let result = await manager.trackSignIn(connection) { ticket in
            do throws(ProviderFailure) {
                return .success(try await flow.perform(connection: connection, hostID: hostID, ticket: ticket,
                                                       beforeStoring: beforeStoring))
            } catch {
                return .failure(error)
            }
        }
        return try result.get()
    }

    private func perform(connection: ConnectionID, hostID: String, ticket: PlanSessionManager.SignInTicket,
                         beforeStoring: @Sendable (Bool) async -> Void) async throws(ProviderFailure) -> PlanAccountSummary {
        guard PlanHostIdentity.isValid(hostID) else { throw .invalidRequest(.payload) }
        try Task.checkCancellation(or: .cancelled)
        let existing = try await manager.registration(for: connection)
        if let existing, existing.hostID != hostID { throw .authorizationRejected }
        // A new registration takes nothing from stored state: no hint, no
        // client ID, no email. Only a returning registration reads its ID token.
        let hint = existing == nil ? nil : await manager.idTokenHint(for: connection)

        let listener = try await startListener()
        defer { listener.close() }
        let redirectURI = PlanConstants.redirectURI(port: listener.port)
        let attempt = try AuthorizationAttempt.random()
        let registration: PlanAuthorizationURL.Registration = existing.map {
            .existing(clientID: $0.clientID, idTokenHint: hint?.value)
        } ?? .new(agentName: agentName)
        let url = PlanAuthorizationURL.make(registration: registration, hostID: hostID, redirectURI: redirectURI,
                                            attempt: attempt, loginHint: existing?.email)
        // A sign-in cancelled at once (or while the listener started) never opens the browser.
        try Task.checkCancellation(or: .cancelled)
        guard await openBrowser(url) else { throw .cancelled }
        try Task.checkCancellation(or: .cancelled)

        let query = try await waitForCallback(listener)
        listener.close()
        try Task.checkCancellation(or: .cancelled)
        let callback: PlanCallback
        do {
            callback = try PlanCallback.validate(query: query, attempt: attempt, expectedClientID: existing?.clientID)
        } catch {
            // Never retried: a denied workspace needs the user to choose
            // another one (or an admin to change a setting) first.
            switch error {
            case .accessDenied: throw .cancelled
            case .workspaceDenied: throw .workspaceDenied
            default: throw .invalidResponse(.invalidValue)
            }
        }

        // Not cancelled with the attempt: once the code is sent, the issued
        // tokens are read to the end so a discarded refresh token can be revoked.
        let tokenClient = tokenClient
        let exchange = Task { () -> Result<PlanTokenResponse, PlanTokenFailure> in
            do throws(PlanTokenFailure) {
                return .success(try await tokenClient.exchange(code: callback.code, clientID: callback.clientID,
                                                               verifier: attempt.verifier, redirectURI: redirectURI))
            } catch {
                return .failure(error)
            }
        }
        let tokens: PlanTokenResponse
        switch await exchange.value {
        case .success(let response):
            tokens = response
        case .failure(let error):
            switch error {
            case .unusableGrant: throw .authorizationExpired
            case .invalidClient: throw .authorizationRejected
            case .transient(let failure): throw failure
            case .malformedResponse: throw .invalidResponse(.unexpectedShape)
            }
        }
        do throws(ProviderFailure) {
            return try await complete(connection: connection, hostID: hostID, ticket: ticket, existing: existing,
                                      attempt: attempt, callback: callback, tokens: tokens, beforeStoring: beforeStoring)
        } catch {
            // Issued but never stored: nothing would revoke it at sign-out.
            await manager.revokeDiscarded(tokens.refreshToken, clientID: callback.clientID)
            throw error
        }
    }

    /// Validates the exchanged tokens and stores them.
    private func complete(connection: ConnectionID, hostID: String, ticket: PlanSessionManager.SignInTicket,
                          existing: PlanRegistration?, attempt: AuthorizationAttempt, callback: PlanCallback,
                          tokens: PlanTokenResponse, beforeStoring: @Sendable (Bool) async -> Void)
        async throws(ProviderFailure) -> PlanAccountSummary {
        guard let idToken = tokens.idToken else { throw .invalidResponse(.missingField) }
        let claims: IDTokenClaims
        do {
            claims = try await validator.validate(idToken, clientID: callback.clientID, nonce: attempt.nonce, now: now())
        } catch {
            if case .keysUnavailable(let failure) = error { throw failure }
            throw .invalidResponse(.invalidValue)
        }
        if let existing, existing.subject != claims.subject { throw .authorizationRejected }
        try Task.checkCancellation(or: .cancelled)

        let scopes = tokens.scopes ?? callback.grantedScopes ?? []
        let stored = PlanTokenSet(accessToken: tokens.accessToken, refreshToken: tokens.refreshToken, idToken: idToken,
                                  expiresAt: now().addingTimeInterval(tokens.expiresIn), scopes: scopes, savedAt: now())
        let record = PlanRegistration(clientID: callback.clientID, subject: claims.subject,
                                      email: claims.email ?? existing?.email, hostID: hostID)
        await beforeStoring(existing != nil)
        try Task.checkCancellation(or: .cancelled)
        // Rejected if this attempt was cancelled or superseded, or the
        // connection was signed out or removed while it ran.
        try await manager.storeSignIn(record, tokens: stored, for: connection, ticket: ticket)
        return await manager.summary(for: connection)
    }

    private func waitForCallback(_ listener: any CallbackListening) async throws(ProviderFailure) -> [String: String] {
        let clock = clock
        let deadline = clock.deadline(after: timeout)
        let outcome = await withTaskGroup(of: Result<[String: String], ProviderFailure>?.self) { group in
            group.addTask {
                do throws(ProviderFailure) { return .success(try await listener.callback()) } catch { return .failure(error) }
            }
            group.addTask {
                do {
                    try await clock.sleep(until: deadline)
                    return .failure(.timedOut)
                } catch {
                    // Cancelled: by the group after the callback arrived, or
                    // because the attempt itself was cancelled. Either way end
                    // the wait even if the listener ignores cancellation.
                    return .failure(.cancelled)
                }
            }
            var first: Result<[String: String], ProviderFailure> = .failure(.cancelled)
            for await result in group {
                guard let result else { continue }
                first = result
                break
            }
            group.cancelAll()
            listener.close()
            return first
        }
        return try outcome.get()
    }
}
