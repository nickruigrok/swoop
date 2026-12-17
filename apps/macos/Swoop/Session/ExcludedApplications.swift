import Combine
import Foundation
import SwoopKit

/// The applications the user excluded in Settings, by bundle identifier only,
/// kept in local preferences (never synced, exported or sent). Default
/// exclusions (``VisualPrivacyPolicy/defaultExcludedBundleIdentifiers``) are
/// always applied and are not stored here.
@MainActor
final class ExcludedApplicationsStore: ObservableObject {
    static let defaultsKey = "privacy.userExcludedBundleIdentifiers"
    /// Far more than anyone excludes by hand; bounds what preferences can hold.
    static let maximumCount = 200

    enum AddResult: Equatable {
        case added
        case alreadyExcluded
        /// Always excluded by default; nothing stored.
        case excludedByDefault
        case invalid
        case limitReached
    }

    /// Sorted case-insensitively for display.
    @Published private(set) var bundleIdentifiers: [String]
    /// Sent synchronously after every change, with the new set.
    let changes = PassthroughSubject<Set<String>, Never>()
    private let defaults: UserDefaults

    init(defaults: UserDefaults) {
        self.defaults = defaults
        var loaded: [String] = []
        for raw in (defaults.array(forKey: Self.defaultsKey) as? [String] ?? []).prefix(Self.maximumCount) {
            guard let identifier = ExcludedApplicationIdentifier.normalized(raw),
                  !ExcludedApplicationIdentifier.contains(loaded, identifier) else { continue }
            loaded.append(identifier)
        }
        bundleIdentifiers = Self.sorted(loaded)
    }

    var identifiers: Set<String> { Set(bundleIdentifiers) }

    static func isExcludedByDefault(_ identifier: String) -> Bool {
        ExcludedApplicationIdentifier.contains(VisualPrivacyPolicy.defaultExcludedBundleIdentifiers, identifier)
    }

    @discardableResult
    func add(_ raw: String) -> AddResult {
        guard let identifier = ExcludedApplicationIdentifier.normalized(raw) else { return .invalid }
        if Self.isExcludedByDefault(identifier) { return .excludedByDefault }
        if ExcludedApplicationIdentifier.contains(bundleIdentifiers, identifier) { return .alreadyExcluded }
        guard bundleIdentifiers.count < Self.maximumCount else { return .limitReached }
        commit(bundleIdentifiers + [identifier])
        return .added
    }

    func remove(_ identifier: String) {
        let lowered = identifier.lowercased()
        let remaining = bundleIdentifiers.filter { $0.lowercased() != lowered }
        guard remaining.count != bundleIdentifiers.count else { return }
        commit(remaining)
    }

    private func commit(_ identifiers: [String]) {
        bundleIdentifiers = Self.sorted(identifiers)
        defaults.set(bundleIdentifiers, forKey: Self.defaultsKey)
        changes.send(Set(bundleIdentifiers))
    }

    private static func sorted(_ identifiers: [String]) -> [String] {
        identifiers.sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
    }
}
