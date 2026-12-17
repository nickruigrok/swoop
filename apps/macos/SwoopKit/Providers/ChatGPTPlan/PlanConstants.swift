import Foundation

/// Fixed values of OpenAI's "Sign in with ChatGPT" plan-usage flow for
/// open-source, locally hosted apps, as documented at
/// https://developers.openai.com/siwc/token-sharing-open-source (checked
/// 17 December 2026). The flow uses dynamic registration: no client secret or
/// partner key exists, and none is needed.
public enum PlanConstants {
    public static let issuer = "https://auth.openai.com"
    public static let authorizeURL = URL(string: "https://auth.openai.com/api/accounts/authorize")!
    public static let tokenURL = URL(string: "https://auth.openai.com/api/accounts/oauth/token")!
    public static let revocationURL = URL(string: "https://auth.openai.com/api/accounts/oauth/revoke")!
    public static let jwksURL = URL(string: "https://auth.openai.com/.well-known/jwks.json")!

    /// Entry point for a first registration only. Never stored, never used for token exchange.
    public static let registrationClientID = "dynamic_agent_client"
    /// The resource whose tokens may be used against the Responses API.
    public static let resource = "https://api.openai.com/v1"
    /// Identity scopes plus the scopes that request ChatGPT plan usage.
    public static let scopes = ["openid", "profile", "email", "offline_access", "resource.invoke", "chatgpt.tokens.use.direct"]
    /// Without this granted scope, inference on the plan path must not start.
    public static let planUsageScope = "chatgpt.tokens.use.direct"

    /// Loopback callback. Only the port may differ between attempts; the host
    /// is the literal address, never `localhost`.
    public static let callbackHost = "127.0.0.1"
    public static let callbackPath = "/auth/callback"
    public static let preferredCallbackPort: UInt16 = 1455

    public static func redirectURI(port: UInt16) -> String { "http://\(callbackHost):\(port)\(callbackPath)" }

    /// Where users manage plan usage limits.
    public static let usageSettingsURL = URL(string: "https://chatgpt.com/settings/usage")!

    /// Refresh this long before access-token expiry (access tokens last one hour).
    public static let refreshMargin: TimeInterval = 120
}
