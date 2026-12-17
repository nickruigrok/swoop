import Foundation
import os

/// Creates the adapter for a connection. Each connection gets exactly the
/// credential source of its own kind; there is no fallback between kinds.
/// Every token source is bound to the connection's credential epoch at
/// creation (see ``CredentialGate``).
struct ProviderAdapterFactory: Sendable {
    let secrets: any SecretStore
    let transport: any ProviderHTTPTransport
    let plan: PlanSessionManager
    let scripted: ScriptedProvider?
    let gate: CredentialGate

    func adapter(for connection: ProviderConnection) -> (any ProviderAdapter)? {
        switch connection.kind {
        case .scripted:
            scripted
        case .openAIAPIKey:
            OpenAIResponsesAdapter(transport: transport, tokens: gate.bind(
                APIKeyTokenSource(store: secrets, connection: connection.id), to: connection.id))
        case .chatGPTPlan:
            OpenAIResponsesAdapter(transport: transport, tokens: gate.bind(plan.tokenSource(for: connection.id),
                                                                           to: connection.id))
        }
    }
}

/// Credential epochs per connection, readable from any thread. The accounts
/// service advances a connection's epoch before it changes or removes the
/// stored credential, and blocks connections whose cleanup is pending. A
/// token source created under an earlier epoch never hands out a credential:
/// the epoch is checked after the credential is read, so a credential written
/// after the advance is never returned to a request that started before it.
final class CredentialGate: Sendable {
    private struct State {
        var epochs: [ConnectionID: UInt64] = [:]
        var blocked: Set<ConnectionID>
    }

    private let state: OSAllocatedUnfairLock<State>

    /// - Parameter blocked: Connections that hand out nothing from the start.
    init(blocked: Set<ConnectionID> = []) {
        state = OSAllocatedUnfairLock(initialState: State(blocked: blocked))
    }

    func epoch(_ connection: ConnectionID) -> UInt64 { state.withLock { $0.epochs[connection, default: 0] } }

    func advance(_ connection: ConnectionID) { state.withLock { $0.epochs[connection, default: 0] &+= 1 } }

    /// Blocks or unblocks `connection`. Either way existing sources stop.
    func setBlocked(_ connection: ConnectionID, _ blocked: Bool) {
        state.withLock { state in
            state.epochs[connection, default: 0] &+= 1
            if blocked { state.blocked.insert(connection) } else { state.blocked.remove(connection) }
        }
    }

    func isBlocked(_ connection: ConnectionID) -> Bool { state.withLock { $0.blocked.contains(connection) } }

    func bind(_ source: any BearerTokenSource, to connection: ConnectionID) -> GatedTokenSource {
        GatedTokenSource(base: source, gate: self, connection: connection, epoch: epoch(connection))
    }

    func check(_ connection: ConnectionID, epoch: UInt64) throws(ProviderFailure) {
        let (current, blocked) = state.withLock { ($0.epochs[connection, default: 0], $0.blocked.contains(connection)) }
        guard !blocked else { throw .credentialStorage }
        guard current == epoch else { throw .cancelled }
    }
}

/// A token source that supplies nothing once its connection's credential
/// epoch has moved on or its cleanup is pending.
struct GatedTokenSource: BearerTokenSource {
    let base: any BearerTokenSource
    let gate: CredentialGate
    let connection: ConnectionID
    let epoch: UInt64

    func bearerToken() async throws(ProviderFailure) -> SecretToken {
        try gate.check(connection, epoch: epoch)
        let token = try await base.bearerToken()
        // The credential may have been replaced while it was read.
        try gate.check(connection, epoch: epoch)
        return token
    }
}
