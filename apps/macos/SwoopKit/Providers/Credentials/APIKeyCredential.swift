import Foundation

/// Validates the shape of a pasted OpenAI API key without contacting anyone.
public enum APIKeyFormat {
    public enum Problem: Error, Hashable, Sendable {
        case empty, tooLong, invalidCharacters
    }

    /// Trims surrounding whitespace and accepts 20–512 printable ASCII
    /// characters without spaces. The key is not otherwise interpreted.
    public static func normalized(_ input: String) throws(Problem) -> SecretToken {
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw .empty }
        guard trimmed.utf8.count <= 512 else { throw .tooLong }
        guard trimmed.utf8.count >= 20,
              trimmed.unicodeScalars.allSatisfy({ $0.isASCII && $0.value > 0x20 && $0.value < 0x7F }) else {
            throw .invalidCharacters
        }
        return SecretToken(trimmed)
    }
}

/// Reads the API key for one connection from secure storage at send time.
public struct APIKeyTokenSource: BearerTokenSource {
    let store: any SecretStore
    let connection: ConnectionID

    public init(store: any SecretStore, connection: ConnectionID) {
        self.store = store
        self.connection = connection
    }

    public func bearerToken() async throws(ProviderFailure) -> SecretToken {
        let data: Data?
        do {
            data = try store.read(.apiKey(connection))
        } catch {
            throw .notSignedIn
        }
        guard let data, let value = String(data: data, encoding: .utf8), !value.isEmpty else { throw .notSignedIn }
        return SecretToken(value)
    }
}
