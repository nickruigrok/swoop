import Foundation

/// A replaceable model transport. Adapters only move bytes: they return the raw
/// structured output text, and the shared ``ProposalValidator`` decides whether
/// it is a proposal. No adapter has access to desktop tools or input.
public protocol ProviderAdapter: Sendable {
    /// Transmits exactly `body` and returns the completed structured output text.
    func complete(body: Data) async throws(ProviderFailure) -> String
    /// Same as ``complete(body:)``, and reports what the transport measured
    /// for this transfer and the token usage the provider reported to
    /// `observer`, which belongs to this call alone. The default reports
    /// nothing: an adapter that cannot observe a value leaves it unset rather
    /// than estimating it.
    func complete(body: Data, observer: ProviderTransferObserver) async throws(ProviderFailure) -> String
    /// Models offered by this connection. A listing does not establish access.
    func listModels() async throws(ProviderFailure) -> [ModelInfo]
}

extension ProviderAdapter {
    public func complete(body: Data, observer: ProviderTransferObserver) async throws(ProviderFailure) -> String {
        try await complete(body: body)
    }
}

/// Parses both model list shapes served at `/v1/models`.
enum ModelCatalog {
    /// API-key listings include models that cannot produce proposals at all.
    static let excludedFamilies = ["embedding", "tts", "whisper", "dall-e", "moderation", "transcribe"]

    static func parse(_ data: Data) throws(ProviderFailure) -> [ModelInfo] {
        guard let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            throw .invalidResponse(.malformedJSON)
        }
        if let models = object["models"] as? [[String: Any]] {
            // ChatGPT plan listing: keep listed models in the server's order.
            return models.compactMap { entry in
                guard (entry["visibility"] as? String ?? "list") == "list",
                      let slug = entry["slug"] as? String, let id = ModelID(slug) else { return nil }
                let name = (entry["display_name"] as? String).flatMap { $0.isEmpty || $0.count > 80 ? nil : $0 }
                return ModelInfo(id: id, displayName: name)
            }
        }
        if let models = object["data"] as? [[String: Any]] {
            return models.compactMap { entry -> ModelInfo? in
                guard let raw = entry["id"] as? String, let id = ModelID(raw),
                      !excludedFamilies.contains(where: { raw.lowercased().contains($0) }) else { return nil }
                return ModelInfo(id: id)
            }
            .sorted { $0.id.rawValue < $1.id.rawValue }
        }
        throw .invalidResponse(.unexpectedShape)
    }
}
