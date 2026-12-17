import Foundation
import SwoopKit

/// How the app assembles its connection layer. Debug builds offer the scripted
/// provider and back it with ``ScriptedProvider/offlineDemo(clock:)``, which
/// answers on this Mac, keeps no request and holds no credential. Release
/// builds compose no scripted adapter at all: a scripted connection restored
/// from stored preferences has nothing to answer with, so it can list no
/// models, pass no capability test and deliver no proposal.
enum ConnectionsComposition {
    /// Whether this build may compose the scripted provider at all.
    static var buildAllowsScriptedProvider: Bool {
        #if DEBUG
        true
        #else
        false
        #endif
    }

    /// Creating the controller reads the stored preferences and sends nothing.
    /// The stores and transport are parameters only so tests can stay offline.
    @MainActor
    static func makeController(offersScriptedProvider: Bool,
                               preferences: any ProviderPreferencesStore = UserDefaultsProviderPreferences(),
                               secrets: any SecretStore = KeychainSecretStore(),
                               transport: any ProviderHTTPTransport = URLSessionProviderTransport()) -> ConnectionsController {
        let scripted = offersScriptedProvider && buildAllowsScriptedProvider
        let accounts = ProviderAccounts(preferences: preferences, secrets: secrets, transport: transport,
                                        scripted: scripted ? ScriptedProvider.offlineDemo() : nil, requestDeadline: .seconds(30))
        return ConnectionsController(accounts: accounts, configuration: .init(
            remoteProvidersEnabled: true, offersScriptedProvider: scripted))
    }
}
