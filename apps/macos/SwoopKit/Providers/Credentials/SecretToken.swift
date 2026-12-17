import Foundation

/// A bearer secret. Its descriptions are redacted so it cannot reach a log or
/// an interpolated string by accident; only ``authorizationHeaderValue``
/// exposes the value, for the request it is attached to.
public struct SecretToken: Sendable, Hashable, CustomStringConvertible, CustomDebugStringConvertible,
    CustomReflectable {
    let value: String

    init(_ value: String) { self.value = value }

    public var description: String { "<redacted>" }
    public var debugDescription: String { "<redacted>" }
    public var customMirror: Mirror { Mirror(self, children: []) }

    var authorizationHeaderValue: String { "Bearer \(value)" }
}

/// Supplies the credential for one connection at send time.
public protocol BearerTokenSource: Sendable {
    func bearerToken() async throws(ProviderFailure) -> SecretToken
}
