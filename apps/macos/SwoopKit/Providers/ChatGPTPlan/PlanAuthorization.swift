import CryptoKit
import Foundation
import Security

/// Fresh per-attempt secrets: PKCE verifier, state and nonce.
struct AuthorizationAttempt: Sendable {
    let verifier: String
    let state: String
    let nonce: String

    var challenge: String { Self.base64URL(Data(SHA256.hash(data: Data(verifier.utf8)))) }

    static func random() throws(ProviderFailure) -> AuthorizationAttempt {
        AuthorizationAttempt(verifier: try randomString(bytes: 32), state: try randomString(bytes: 24),
                             nonce: try randomString(bytes: 24))
    }

    static func randomString(bytes count: Int) throws(ProviderFailure) -> String {
        var bytes = [UInt8](repeating: 0, count: count)
        guard SecRandomCopyBytes(kSecRandomDefault, count, &bytes) == errSecSuccess else {
            throw .invalidRequest(.payload)
        }
        return base64URL(Data(bytes))
    }

    static func base64URL(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}

/// Builds the authorize URL for a first registration or a returning account.
/// The URL can contain an ID token hint, so it is never logged.
enum PlanAuthorizationURL {
    enum Registration {
        /// First sign-in for this account on this host.
        case new(agentName: String)
        /// Returning account: issued client ID and, unless signed out, the last ID token.
        case existing(clientID: String, idTokenHint: String?)
    }

    static func make(registration: Registration, hostID: String, redirectURI: String,
                     attempt: AuthorizationAttempt, loginHint: String? = nil) -> URL {
        var items: [URLQueryItem] = []
        switch registration {
        case .new(let agentName):
            items.append(URLQueryItem(name: "client_id", value: PlanConstants.registrationClientID))
            items.append(URLQueryItem(name: "agent_name_hint", value: agentName))
        case .existing(let clientID, let idTokenHint):
            items.append(URLQueryItem(name: "client_id", value: clientID))
            if let idTokenHint { items.append(URLQueryItem(name: "id_token_hint", value: idTokenHint)) }
        }
        items += [
            URLQueryItem(name: "ext_agent_host_id", value: hostID),
            URLQueryItem(name: "response_type", value: "code"),
            URLQueryItem(name: "redirect_uri", value: redirectURI),
            URLQueryItem(name: "scope", value: PlanConstants.scopes.joined(separator: " ")),
            URLQueryItem(name: "resource", value: PlanConstants.resource),
            URLQueryItem(name: "state", value: attempt.state),
            URLQueryItem(name: "nonce", value: attempt.nonce),
            URLQueryItem(name: "code_challenge_method", value: "S256"),
            URLQueryItem(name: "code_challenge", value: attempt.challenge),
        ]
        if let loginHint { items.append(URLQueryItem(name: "login_hint", value: loginHint)) }
        var components = URLComponents(url: PlanConstants.authorizeURL, resolvingAgainstBaseURL: false)!
        // Encode every reserved character, including `+`, `/`, `:` and `@`.
        components.percentEncodedQueryItems = items.map {
            URLQueryItem(name: $0.name, value: $0.value.map(FormEncoding.encode))
        }
        return components.url!
    }
}

/// The validated result of the loopback callback.
struct PlanCallback: Hashable, Sendable {
    let code: String
    let clientID: String
    let grantedScopes: Set<String>?

    enum Problem: Error, Hashable, Sendable {
        case stateMismatch, accessDenied, missingCode, missingClientID, clientMismatch, issuerMismatch, errorResponse
        /// The chosen workspace does not allow this app.
        case workspaceDenied
    }

    /// The exact code OpenAI uses when a workspace's admin has not allowed
    /// sign-in to external apps. Matched exactly, in `error` or `error_code`;
    /// any description that comes with it is ignored.
    static let workspaceDeniedCode = "3p_login_workspace_scope_denied"

    /// Applies the documented callback rules. `expectedClientID` is `nil` for a new registration.
    /// An error is recognised only after the state matched this attempt.
    static func validate(query: [String: String], attempt: AuthorizationAttempt,
                         expectedClientID: String?) throws(Problem) -> PlanCallback {
        guard let state = query["state"], constantTimeEqual(state, attempt.state) else { throw .stateMismatch }
        if let issuer = query["iss"], issuer != PlanConstants.issuer { throw .issuerMismatch }
        if query["error"] == workspaceDeniedCode || query["error_code"] == workspaceDeniedCode { throw .workspaceDenied }
        if let error = query["error"] { throw error == "access_denied" ? .accessDenied : .errorResponse }
        guard let code = query["code"], !code.isEmpty else { throw .missingCode }
        let clientID: String
        switch (query["client_id"], expectedClientID) {
        case (let returned?, let expected?):
            guard returned == expected else { throw .clientMismatch }
            clientID = expected
        case (nil, let expected?):
            clientID = expected
        case (let returned?, nil):
            guard returned != PlanConstants.registrationClientID, !returned.isEmpty else { throw .missingClientID }
            clientID = returned
        case (nil, nil):
            throw .missingClientID
        }
        let scopes = query["scope"].map { Set($0.split(separator: " ").map(String.init)) }
        return PlanCallback(code: code, clientID: clientID, grantedScopes: scopes)
    }

    static func constantTimeEqual(_ lhs: String, _ rhs: String) -> Bool {
        let left = Array(lhs.utf8), right = Array(rhs.utf8)
        guard left.count == right.count else { return false }
        return zip(left, right).reduce(UInt8(0)) { $0 | ($1.0 ^ $1.1) } == 0
    }
}

/// `application/x-www-form-urlencoded` and query value encoding.
enum FormEncoding {
    private static let unreserved = CharacterSet(charactersIn:
        "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~")

    static func encode(_ value: String) -> String {
        value.addingPercentEncoding(withAllowedCharacters: unreserved) ?? ""
    }

    static func body(_ fields: [(String, String)]) -> Data {
        Data(fields.map { "\(encode($0.0))=\(encode($0.1))" }.joined(separator: "&").utf8)
    }
}
