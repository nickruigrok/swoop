import Foundation

/// How a connection authenticates and who pays for it. Each kind is chosen
/// explicitly by the user; one is never substituted for another.
public enum ProviderKind: String, Codable, Sendable, CaseIterable {
    /// Deterministic local provider for tests and offline demonstrations.
    case scripted
    /// OpenAI Responses API billed to the user's API key.
    case openAIAPIKey
    /// OpenAI Responses API billed to an eligible ChatGPT plan through the
    /// official Continue with ChatGPT open-source flow.
    case chatGPTPlan

    public var billingSource: BillingSource {
        switch self {
        case .scripted: .none
        case .openAIAPIKey: .openAIAPI
        case .chatGPTPlan: .chatGPTPlan
        }
    }

    /// The only service endpoint this kind may contact.
    public var endpoint: ServiceEndpoint {
        switch self {
        case .scripted: .local
        case .openAIAPIKey, .chatGPTPlan: .openAIV1
        }
    }
}

/// Kept separate even for the same email address: ChatGPT plan usage is never
/// OpenAI API billing.
public enum BillingSource: String, Codable, Sendable {
    case none
    case openAIAPI
    case chatGPTPlan
}

/// A fixed, compiled-in service endpoint. Credentials are never attached to a
/// user-configurable URL, so there is no case for one.
public enum ServiceEndpoint: String, Codable, Sendable {
    case local
    case openAIV1

    /// Base URL for remote endpoints. `nil` for local providers.
    public var baseURL: URL? {
        switch self {
        case .local: nil
        case .openAIV1: URL(string: "https://api.openai.com/v1")
        }
    }

    public var responsesURL: URL? { baseURL?.appending(path: "responses") }
    public var modelsURL: URL? { baseURL?.appending(path: "models") }
}

public struct ConnectionID: Hashable, Codable, Sendable, CustomStringConvertible {
    public let rawValue: UUID
    public init(_ rawValue: UUID = UUID()) { self.rawValue = rawValue }
    public var description: String { rawValue.uuidString.lowercased() }
}

/// One connection binds a provider, an authentication method and a fixed
/// endpoint. It holds no secrets and no account identifiers, so it can be
/// stored with the other non-sensitive preferences.
public struct ProviderConnection: Hashable, Codable, Sendable, Identifiable {
    public let id: ConnectionID
    public let kind: ProviderKind
    /// User-visible name, for example "Personal API key". Not an identifier.
    public var label: String

    public init(id: ConnectionID = ConnectionID(), kind: ProviderKind, label: String) {
        self.id = id
        self.kind = kind
        self.label = label
    }

    public var endpoint: ServiceEndpoint { kind.endpoint }
    public var billingSource: BillingSource { kind.billingSource }
}

/// An exact model identifier as reported by the provider's model list.
public struct ModelID: Hashable, Codable, Sendable, CustomStringConvertible {
    public let rawValue: String

    /// Accepts 1–128 characters of letters, digits and `.`, `-`, `_`, `:`.
    public init?(_ rawValue: String) {
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789.-_:")
        guard (1...128).contains(rawValue.count),
              rawValue.unicodeScalars.allSatisfy({ allowed.contains($0) }) else { return nil }
        self.rawValue = rawValue
    }

    public init(from decoder: Decoder) throws {
        let value = try decoder.singleValueContainer().decode(String.self)
        guard let id = ModelID(value) else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "Invalid model ID"))
        }
        self = id
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }

    public var description: String { rawValue }
}

/// A catalog entry alone does not establish access: every capability starts
/// unverified until a user-initiated synthetic test succeeds.
public enum CapabilityVerification: Hashable, Codable, Sendable {
    case unverified
    case verified(on: Date)
    case unsupported

    public var isVerified: Bool {
        if case .verified = self { return true }
        return false
    }
}

/// How a request asks the model for its proposal. Provider- and model-neutral:
/// the user picks one per connection and model in the model test, and only a
/// passed test of that exact mode lets requests use it. Every answer, in
/// either mode, goes through the same strict ``ProposalValidator``; nothing
/// ever switches mode automatically.
public enum ProposalOutputMode: String, Codable, Sendable, CaseIterable {
    /// The provider is asked to enforce Swoop's strict JSON schema (`text.format`).
    case nativeSchema
    /// The same schema is written into the instructions and no output format
    /// is requested, for models or routes without native structured output.
    case instructedJSON
}

public struct ModelCapabilities: Hashable, Codable, Sendable {
    /// Proposals with text input that pass the strict local validator, in
    /// `outputMode`. Required for any remote request.
    public var structuredProposals: CapabilityVerification
    /// Image input, tested in `outputMode`. Required before an approved image may be attached.
    public var imageInput: CapabilityVerification
    /// The output mode both results above were tested in. Requests use it.
    public var outputMode: ProposalOutputMode
    /// Numbered Guide highlights (an ordered list of element IDs), tested in
    /// `outputMode`. Without it Guide asks for a single target, as before.
    public var numberedHighlights: CapabilityVerification

    public init(structuredProposals: CapabilityVerification = .unverified,
                imageInput: CapabilityVerification = .unverified,
                outputMode: ProposalOutputMode = .nativeSchema,
                numberedHighlights: CapabilityVerification = .unverified) {
        self.structuredProposals = structuredProposals
        self.imageInput = imageInput
        self.outputMode = outputMode
        self.numberedHighlights = numberedHighlights
    }

    public static let unverified = ModelCapabilities()

    private enum CodingKeys: String, CodingKey { case structuredProposals, imageInput, outputMode, numberedHighlights }

    /// Results stored before output modes existed were native-schema tests.
    /// An output mode this build does not know verifies nothing. Numbered
    /// highlights stored before they existed, or unreadable, are unverified.
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        structuredProposals = try container.decode(CapabilityVerification.self, forKey: .structuredProposals)
        imageInput = try container.decode(CapabilityVerification.self, forKey: .imageInput)
        numberedHighlights = (try? container.decodeIfPresent(CapabilityVerification.self, forKey: .numberedHighlights)) ?? .unverified
        guard let raw = try container.decodeIfPresent(String.self, forKey: .outputMode) else {
            outputMode = .nativeSchema
            return
        }
        guard let mode = ProposalOutputMode(rawValue: raw) else {
            self = .unverified
            return
        }
        outputMode = mode
    }
}

/// Binds a connection to an exact model and the capabilities verified for
/// that pair. Changing either field is a selection change.
public struct ModelSelection: Hashable, Codable, Sendable {
    public let connectionID: ConnectionID
    public let modelID: ModelID
    public var capabilities: ModelCapabilities

    public init(connectionID: ConnectionID, modelID: ModelID, capabilities: ModelCapabilities = .unverified) {
        self.connectionID = connectionID
        self.modelID = modelID
        self.capabilities = capabilities
    }

    /// Same connection and model, ignoring verification results.
    public func binds(_ other: ModelSelection) -> Bool {
        connectionID == other.connectionID && modelID == other.modelID
    }
}

/// A model offered by a connection's catalog.
public struct ModelInfo: Hashable, Sendable, Identifiable {
    public let id: ModelID
    public let displayName: String

    public init(id: ModelID, displayName: String? = nil) {
        self.id = id
        self.displayName = displayName ?? id.rawValue
    }
}
