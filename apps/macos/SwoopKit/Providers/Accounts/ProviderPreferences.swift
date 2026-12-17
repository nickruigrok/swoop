import Foundation

/// Non-sensitive provider preferences: connection names and kinds, the chosen
/// model and verification results, and the opaque host ID. No credentials,
/// emails or account identifiers.
public struct ProviderPreferences: Codable, Hashable, Sendable {
    public var connections: [ProviderConnection] = []
    public var selection: ModelSelection?
    /// Capability results per connection and model, so re-selecting a model
    /// does not repeat its test.
    public var verifiedModels: [ModelSelection] = []
    /// `ext_agent_host_id` for ChatGPT plan sign-in, created once per host.
    public var planHostID: String?
    /// Connections whose keychain items could not all be deleted. A listed
    /// connection that still exists is disabled until its tokens are gone; for
    /// a removed one every item is deleted. Retried at launch.
    public var pendingCredentialCleanup: Set<ConnectionID> {
        get { Set(cleanup ?? []) }
        set { cleanup = newValue.isEmpty ? nil : newValue.sorted { $0.description < $1.description } }
    }
    /// Optional so preferences written before this field existed still decode.
    private var cleanup: [ConnectionID]?

    public init() {}
}

public protocol ProviderPreferencesStore: Sendable {
    func load() -> ProviderPreferences
    func save(_ preferences: ProviderPreferences)
}

/// Stores preferences as one JSON value in user defaults.
public final class UserDefaultsProviderPreferences: ProviderPreferencesStore, @unchecked Sendable {
    // UserDefaults is documented as thread-safe.
    private let defaults: UserDefaults
    private let key: String

    public init(defaults: UserDefaults = .standard, key: String = "providers.v1") {
        self.defaults = defaults
        self.key = key
    }

    public func load() -> ProviderPreferences {
        guard let data = defaults.data(forKey: key),
              let preferences = try? JSONDecoder().decode(ProviderPreferences.self, from: data) else {
            return ProviderPreferences()
        }
        return preferences
    }

    public func save(_ preferences: ProviderPreferences) {
        guard let data = try? JSONEncoder().encode(preferences) else { return }
        defaults.set(data, forKey: key)
    }
}
