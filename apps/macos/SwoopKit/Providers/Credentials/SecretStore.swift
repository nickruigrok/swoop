import Foundation
import Security

/// Names one secret item. `account` never contains a secret or an email.
public struct SecretKey: Hashable, Sendable {
    public let account: String

    public init(account: String) { self.account = account }

    static func apiKey(_ connection: ConnectionID) -> SecretKey { SecretKey(account: "\(connection).api-key") }
    static func planRegistration(_ connection: ConnectionID) -> SecretKey { SecretKey(account: "\(connection).plan-registration") }
    static func planTokens(_ connection: ConnectionID) -> SecretKey { SecretKey(account: "\(connection).plan-tokens") }

    static func all(for connection: ConnectionID) -> [SecretKey] {
        [apiKey(connection), planRegistration(connection), planTokens(connection)]
    }
}

public enum SecretStoreError: Error, Hashable, Sendable {
    /// The keychain returned this status. Never includes item contents.
    case keychain(OSStatus)
}

/// Secure storage for credentials. Production uses ``KeychainSecretStore``.
public protocol SecretStore: Sendable {
    func read(_ key: SecretKey) throws(SecretStoreError) -> Data?
    func write(_ data: Data, for key: SecretKey) throws(SecretStoreError)
    /// Succeeds when the item does not exist.
    func delete(_ key: SecretKey) throws(SecretStoreError)
}

/// Non-synchronizing generic passwords. Signed builds with an application
/// identifier use device-only storage accessible while unlocked.
public struct KeychainSecretStore: SecretStore {
    public let service: String
    /// The data-protection keychain needs a signed app with an application
    /// identifier; ad-hoc local builds use the login keychain instead.
    public let useDataProtectionKeychain: Bool

    public init(service: String = (Bundle.main.bundleIdentifier ?? "dev.ruigrok.swoop") + ".providers",
                useDataProtectionKeychain: Bool? = nil) {
        self.service = service
        self.useDataProtectionKeychain = useDataProtectionKeychain ?? Self.hasApplicationIdentifier
    }

    // Decide once per store. A failed operation must never redirect credentials
    // to another keychain.
    private static var hasApplicationIdentifier: Bool {
        guard let task = SecTaskCreateFromSelf(nil),
              let bundleID = Bundle.main.bundleIdentifier,
              let identifier = SecTaskCopyValueForEntitlement(
                  task, "com.apple.application-identifier" as CFString, nil
              ) as? String else { return false }
        return identifier.hasSuffix("." + bundleID)
    }

    func baseQuery(_ key: SecretKey) -> [String: Any] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key.account,
            kSecAttrSynchronizable as String: false,
        ]
        if useDataProtectionKeychain { query[kSecUseDataProtectionKeychain as String] = true }
        return query
    }

    func addAttributes(_ data: Data, key: SecretKey) -> [String: Any] {
        var attributes = baseQuery(key)
        attributes[kSecValueData as String] = data
        if useDataProtectionKeychain {
            attributes[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        }
        attributes[kSecAttrLabel as String] = "Swoop provider credential"
        return attributes
    }

    public func read(_ key: SecretKey) throws(SecretStoreError) -> Data? {
        var query = baseQuery(key)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        switch status {
        case errSecSuccess: return result as? Data
        case errSecItemNotFound: return nil
        default: throw .keychain(status)
        }
    }

    public func write(_ data: Data, for key: SecretKey) throws(SecretStoreError) {
        let status = SecItemAdd(addAttributes(data, key: key) as CFDictionary, nil)
        if status == errSecDuplicateItem {
            let update: [String: Any] = [kSecValueData as String: data]
            let updated = SecItemUpdate(baseQuery(key) as CFDictionary, update as CFDictionary)
            guard updated == errSecSuccess else { throw .keychain(updated) }
        } else if status != errSecSuccess {
            throw .keychain(status)
        }
    }

    public func delete(_ key: SecretKey) throws(SecretStoreError) {
        let status = SecItemDelete(baseQuery(key) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw .keychain(status) }
    }
}
