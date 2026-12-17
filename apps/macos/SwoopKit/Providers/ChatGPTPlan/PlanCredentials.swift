import Foundation

/// The registration of one ChatGPT account on this host. Kept across sign-out
/// so a later sign-in reuses the issued client ID, which is bound to the
/// workspace chosen at registration. Stored in the keychain because it holds
/// account identifiers.
struct PlanRegistration: Codable, Hashable, Sendable {
    let clientID: String
    let subject: String
    let email: String?
    let hostID: String
}

/// Credentials of one signed-in registration. Never logged or described.
struct PlanTokenSet: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    var accessToken: SecretToken
    var refreshToken: SecretToken?
    var idToken: SecretToken?
    var expiresAt: Date
    var scopes: Set<String>
    var savedAt: Date

    var planUsageGranted: Bool { scopes.contains(PlanConstants.planUsageScope) }
    var description: String { "PlanTokenSet(<redacted>)" }
    var debugDescription: String { description }

    private struct Stored: Codable {
        let accessToken: String
        let refreshToken: String?
        let idToken: String?
        let expiresAt: Date
        let scopes: [String]
        let savedAt: Date
    }

    func encoded() throws(ProviderFailure) -> Data {
        let stored = Stored(accessToken: accessToken.value, refreshToken: refreshToken?.value, idToken: idToken?.value,
                            expiresAt: expiresAt, scopes: scopes.sorted(), savedAt: savedAt)
        guard let data = try? JSONEncoder().encode(stored) else { throw .invalidRequest(.payload) }
        return data
    }

    static func decode(_ data: Data) -> PlanTokenSet? {
        guard let stored = try? JSONDecoder().decode(Stored.self, from: data), !stored.accessToken.isEmpty else { return nil }
        return PlanTokenSet(accessToken: SecretToken(stored.accessToken), refreshToken: stored.refreshToken.map(SecretToken.init),
                            idToken: stored.idToken.map(SecretToken.init), expiresAt: stored.expiresAt,
                            scopes: Set(stored.scopes), savedAt: stored.savedAt)
    }
}

/// What the settings UI may show about a plan connection.
public struct PlanAccountSummary: Hashable, Sendable {
    /// From the validated ID token. Shown locally only.
    public let email: String?
    public let isSignedIn: Bool
    /// False when the account signed in without granting plan usage.
    public let planUsageEnabled: Bool
}

/// Result of signing out.
public enum PlanRevocationOutcome: Hashable, Sendable {
    /// The authorization server confirmed revocation.
    case confirmed
    /// Local tokens were cleared but revocation could not be confirmed. The
    /// user can disconnect Swoop in ChatGPT settings.
    case unconfirmed
    case nothingToRevoke
}

/// Result of signing out of, or removing, a connection.
public struct CredentialRemovalOutcome: Hashable, Sendable {
    /// For ChatGPT plan connections, whether the authorization server
    /// confirmed revocation. `nil` for other kinds.
    public let revocation: PlanRevocationOutcome?
    /// False if the keychain refused to delete a stored item. The connection
    /// stays disabled (it hands out no credential), the cleanup is remembered
    /// and retried by ``ProviderAccounts/retryCredentialCleanup()``, by the
    /// next sign-out and at the next launch.
    public let credentialsDeleted: Bool

    public init(revocation: PlanRevocationOutcome?, credentialsDeleted: Bool) {
        self.revocation = revocation
        self.credentialsDeleted = credentialsDeleted
    }
}

/// The per-host identifier sent as `ext_agent_host_id`. Opaque: a random UUID,
/// never an email or user ID, and not a credential.
public enum PlanHostIdentity {
    public static func generate() -> String { "urn:uuid:\(UUID().uuidString.lowercased())" }

    public static func isValid(_ value: String) -> Bool {
        guard value.hasPrefix("urn:uuid:") else { return false }
        return UUID(uuidString: String(value.dropFirst("urn:uuid:".count))) != nil
    }
}
