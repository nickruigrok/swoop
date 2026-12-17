import Foundation

/// Token set returned by the token endpoint.
struct PlanTokenResponse: Sendable {
    let accessToken: SecretToken
    let refreshToken: SecretToken?
    let idToken: SecretToken?
    let expiresIn: TimeInterval
    let scopes: Set<String>?
}

enum PlanTokenFailure: Error, Hashable, Sendable {
    /// The code or refresh token can no longer be used; a new sign-in is required.
    case unusableGrant
    /// The client registration is not accepted.
    case invalidClient
    /// Network, timeout or server failure. Credentials stay.
    case transient(ProviderFailure)
    case malformedResponse
}

/// Form-encoded calls to the authorization server: code exchange, refresh and
/// revocation. No client secret is sent because none exists for this flow.
struct PlanTokenClient: Sendable {
    let transport: any ProviderHTTPTransport

    static let terminalRefreshErrors: Set<String> = [
        "invalid_grant", "invalid_refresh_token", "token_expired", "refresh_token_expired",
        "refresh_token_invalidated", "refresh_token_reused",
    ]

    func exchange(code: String, clientID: String, verifier: String,
                  redirectURI: String) async throws(PlanTokenFailure) -> PlanTokenResponse {
        try await tokenRequest([
            ("grant_type", "authorization_code"),
            ("client_id", clientID),
            ("code", code),
            ("code_verifier", verifier),
            ("redirect_uri", redirectURI),
            ("resource", PlanConstants.resource),
        ])
    }

    /// Omits `scope` so the existing grant is kept.
    func refresh(refreshToken: SecretToken, clientID: String) async throws(PlanTokenFailure) -> PlanTokenResponse {
        try await tokenRequest([
            ("grant_type", "refresh_token"),
            ("client_id", clientID),
            ("refresh_token", refreshToken.value),
            ("resource", PlanConstants.resource),
        ])
    }

    /// An empty 200 confirms revocation, also for an already invalid token.
    func revoke(refreshToken: SecretToken, clientID: String) async throws(PlanTokenFailure) {
        let response = try await post(PlanConstants.revocationURL, [
            ("token", refreshToken.value),
            ("token_type_hint", "refresh_token"),
            ("client_id", clientID),
        ])
        _ = try? await response.collect(limit: 64 * 1_024)
        guard response.status == 200 else { throw Self.failure(status: response.status, body: Data()) }
    }

    private func tokenRequest(_ fields: [(String, String)]) async throws(PlanTokenFailure) -> PlanTokenResponse {
        let response = try await post(PlanConstants.tokenURL, fields)
        let body: Data
        do {
            body = try await response.collect(limit: 256 * 1_024)
        } catch {
            throw .transient(error)
        }
        guard response.status == 200 else { throw Self.failure(status: response.status, body: body) }
        return try Self.parse(body)
    }

    private func post(_ url: URL, _ fields: [(String, String)]) async throws(PlanTokenFailure) -> ProviderHTTPResponse {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalAndRemoteCacheData)
        request.httpMethod = "POST"
        request.httpShouldHandleCookies = false
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.httpBody = FormEncoding.body(fields)
        do {
            return try await transport.send(request)
        } catch {
            throw .transient(error)
        }
    }

    static func parse(_ body: Data) throws(PlanTokenFailure) -> PlanTokenResponse {
        guard let object = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any],
              let access = object["access_token"] as? String, !access.isEmpty,
              (object["token_type"] as? String)?.lowercased() ?? "bearer" == "bearer" else {
            throw .malformedResponse
        }
        let expiresIn = (object["expires_in"] as? NSNumber)?.doubleValue ?? 3_600
        guard expiresIn.isFinite, expiresIn > 0 else { throw .malformedResponse }
        func secret(_ key: String) -> SecretToken? {
            (object[key] as? String).flatMap { $0.isEmpty ? nil : SecretToken($0) }
        }
        return PlanTokenResponse(
            accessToken: SecretToken(access),
            refreshToken: secret("refresh_token"),
            idToken: secret("id_token"),
            expiresIn: expiresIn,
            scopes: (object["scope"] as? String).map { Set($0.split(separator: " ").map(String.init)) })
    }

    static func failure(status: Int, body: Data) -> PlanTokenFailure {
        let object = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any]
        let code = object?["error"] as? String ?? (object?["error"] as? [String: Any])?["code"] as? String
        if let code {
            if code == "invalid_client" { return .invalidClient }
            if terminalRefreshErrors.contains(code) { return .unusableGrant }
        }
        // Without a documented terminal code, keep the credentials: only a
        // confirmed unusable grant may erase them.
        switch status {
        case 500...599, 408, 429: return .transient(.serviceUnavailable)
        default: return .transient(.invalidResponse(.httpStatus))
        }
    }
}
