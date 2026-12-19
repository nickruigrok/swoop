import Combine
import Foundation
import SwoopKit

/// Remote work bound to the previous connection or model was cancelled by a
/// connection change. Every session that receives this discards its remote
/// state, returns to Guide and needs new consent before the next request. The
/// previous prompt is never resent.
///
/// An invalidation is only sent while the connection it names is the active
/// one, so a slow action on connection A (a sign-out waiting for revocation, a
/// browser sign-in) can never end work that meanwhile runs on connection B.
struct ConnectionInvalidation: Hashable, Sendable {
    enum Reason: Hashable, Sendable {
        case selectionChanged, selectionCleared, connectionRemoved, signedOut, signedIn, credentialReplaced
        /// Replacing the key failed after the service had already stopped the
        /// connection's work and cleared its test results.
        case credentialReplaceFailed
        /// Signing in again failed after the service had already stopped the
        /// connection's work to store the new credentials.
        case signInFailed
        /// A model test stored a different output mode for the active model.
        case outputModeChanged
    }

    let reason: Reason
    /// The coordinator generation after the change. Anything from an older
    /// generation is already discarded by the coordinator.
    let generation: ProviderGeneration
    /// The connection whose scope ended: the active connection at the time
    /// (for a selection change, the previous one). Nil when nothing was active.
    var connectionID: ConnectionID?

    var message: String {
        let tail = "Pending remote work was cancelled and Swoop returned to Guide. Nothing will be resent."
        return switch reason {
        case .selectionChanged: "The connection or model changed. \(tail)"
        case .selectionCleared: "Remote help is off. \(tail)"
        case .connectionRemoved: "The active connection was removed. \(tail)"
        case .signedOut: "You signed out of the active connection. \(tail)"
        case .signedIn: "The active connection signed in again. \(tail)"
        case .credentialReplaced: "The active connection's key was replaced. \(tail)"
        case .credentialReplaceFailed: "The active connection's key could not be replaced. \(tail)"
        case .signInFailed: "Signing in to the active connection again did not finish. \(tail)"
        case .outputModeChanged: "The active model's output format changed after a test. \(tail)"
        }
    }
}

/// A short, user-facing problem from a connection action. Carries no
/// provider text and no credential.
struct ConnectionError: Error, Hashable, Sendable {
    let message: String
}

/// Main-actor model behind connection settings and the session picker. It
/// only forwards user actions to ``ProviderAccounts`` and mirrors the result;
/// credentials, sign-in, verification and invalidation live in the service.
/// Nothing here runs at launch except ``start()``, which sends nothing.
///
/// Remote requests themselves are not sent from here: `CommandSession` (driven
/// by `SessionController`) is the only sender. This class supplies the
/// selection and announces ``ConnectionInvalidation``s.
@MainActor
final class ConnectionsController: ObservableObject {
    struct Configuration: Hashable, Sendable {
        /// When remote providers are disabled, no
        /// API key or ChatGPT plan connection is ever made active, and no
        /// action that could contact OpenAI (adding or replacing a key,
        /// sign-in, sign-out, removing a plan connection, model list,
        /// capability test, selecting a remote model) can start from this UI.
        /// Stored connections and the stored choice are kept unchanged. The
        /// scripted provider still works.
        var remoteProvidersEnabled: Bool
        /// Shows "Add Scripted Provider" for offline demonstrations.
        var offersScriptedProvider: Bool

        static let localOnly = Configuration(remoteProvidersEnabled: false, offersScriptedProvider: false)
    }

    enum Activity: Hashable, Sendable {
        case signingIn, signingOut, loadingModels, verifying, removing

        var title: String {
            switch self {
            case .signingIn: "Waiting for the browser…"
            case .signingOut: "Signing out…"
            case .loadingModels: "Loading models…"
            case .verifying: "Testing the model…"
            case .removing: "Removing…"
            }
        }

        /// The connection's credential or existence is changing; choosing a
        /// model of it must wait.
        var isTransition: Bool {
            switch self {
            case .signingIn, .signingOut, .removing: true
            case .loadingModels, .verifying: false
            }
        }
    }

    struct Notice: Hashable, Identifiable {
        enum Tone: Hashable { case info, warning, error }
        let id = UUID()
        let message: String
        let tone: Tone
    }

    @Published private(set) var connections: [ProviderConnection] = []
    /// The stored choice of connection and model, exactly as persisted. With
    /// remote providers off, a stored API key or plan choice is kept (never
    /// deleted) but is not active: use ``activeSelection`` for what remote
    /// help may use.
    @Published private(set) var selection: ModelSelection?
    /// Plan account state, read from the Keychain only when settings ask.
    @Published private(set) var planAccounts: [ConnectionID: PlanAccountSummary] = [:]
    /// Model lists loaded this session on request. Never fetched in the background.
    @Published private(set) var catalogs: [ConnectionID: [ModelInfo]] = [:]
    /// Capability results per connection and model, mirrored from the
    /// service's persisted cache, so they survive a relaunch and disappear
    /// when the service clears them (key replacement, `model_not_found`).
    @Published private(set) var verifiedCapabilities: [ConnectionID: [ModelID: ModelCapabilities]] = [:]
    @Published private(set) var activities: [ConnectionID: Activity] = [:]
    @Published private(set) var notices: [ConnectionID: Notice] = [:]
    /// A notice not tied to one connection, for example after a removal.
    @Published var notice: Notice?
    /// Connections (existing or removed) whose keychain items could not all be
    /// deleted. Persisted by the service, so this survives a relaunch; an
    /// existing listed connection stays disabled until the cleanup succeeds.
    /// A cleanup that a running sign-out, removal or sign-in still owns is
    /// not a failure yet and is listed in ``cleanupInProgress`` instead.
    @Published private(set) var pendingCleanup: Set<ConnectionID> = []
    /// Cleanups owned by a sign-out, removal or sign-in that is still running.
    @Published private(set) var cleanupInProgress: Set<ConnectionID> = []
    @Published private(set) var isStarted = false

    let accounts: ProviderAccounts
    let configuration: Configuration
    /// Sent on the main actor after the coordinator's scope has already ended.
    let invalidations = PassthroughSubject<ConnectionInvalidation, Never>()
    /// Opens connection settings; set by the app controller.
    var onOpenSettings: (() -> Void)?

    private var signInTasks: [ConnectionID: Task<Void, Never>] = [:]
    /// Plan connections created by "Continue with ChatGPT" whose first sign-in
    /// has not succeeded yet; removed again if it fails.
    private var provisional: Set<ConnectionID> = []
    /// Follows credential changes the service reports from normal use (a
    /// refused or expired plan sign-in found by a request). Cancelled with
    /// the controller.
    private let credentialWatch = CredentialWatch()

    init(accounts: ProviderAccounts, configuration: Configuration) {
        self.accounts = accounts
        self.configuration = configuration
    }

    // MARK: State

    /// Applies the stored selection to the coordinator and mirrors it. Sends
    /// nothing; the service may retry keychain deletions left from an earlier
    /// run. With remote providers off, a stored API key or plan selection is
    /// not applied (the stored preference is kept). Call once at launch.
    func start() async {
        guard !isStarted else { return }
        watchCredentialChanges()
        await accounts.restore()
        await refresh()
        isStarted = true
    }

    func refresh() async {
        let snapshot = await accounts.snapshot
        await enforceRemoteGate()
        connections = snapshot.connections
        selection = snapshot.selection
        verifiedCapabilities = Self.capabilityCache(snapshot.verifiedModels, selection: snapshot.selection)
        cleanupInProgress = snapshot.credentialCleanupInProgress
        pendingCleanup = snapshot.pendingCredentialCleanup.subtracting(snapshot.credentialCleanupInProgress)
        let live = Set(snapshot.connections.map(\.id))
        planAccounts = planAccounts.filter { live.contains($0.key) }
        catalogs = catalogs.filter { live.contains($0.key) }
        notices = notices.filter { live.contains($0.key) }
    }

    /// Reads plan account summaries (email, sign-in, plan usage) from the
    /// Keychain. Call when settings appear, not at launch.
    func refreshPlanAccounts() async {
        for connection in connections where connection.kind == .chatGPTPlan {
            planAccounts[connection.id] = await accounts.planSummary(connection.id)
        }
    }

    /// Only read the selected account when entering a session. No token refresh.
    func refreshSelectedPlan() async {
        guard let connection = activeConnection, connection.kind == .chatGPTPlan else { return }
        let summary = await accounts.planSummary(connection.id)
        guard activeConnection?.id == connection.id, activities[connection.id]?.isTransition != true else { return }
        planAccounts[connection.id] = summary
    }

    func connection(_ id: ConnectionID) -> ProviderConnection? { connections.first { $0.id == id } }

    /// The connection of the stored selection, whether or not it is active.
    var selectedConnection: ProviderConnection? { selection.flatMap { connection($0.connectionID) } }

    /// The selection remote help may use: the stored selection, unless this
    /// build may not contact its service.
    var activeSelection: ModelSelection? {
        guard let selectedConnection, allowsNetwork(selectedConnection) else { return nil }
        return selection
    }

    var activeConnection: ProviderConnection? { activeSelection.flatMap { connection($0.connectionID) } }

    /// A stored choice this build keeps but does not use (remote providers off).
    var hasInactiveStoredSelection: Bool { selection != nil && activeSelection == nil }

    /// Whether this connection holds the stored selection (active or not).
    func isSelected(_ id: ConnectionID) -> Bool { selection?.connectionID == id }

    /// Whether this connection holds the active selection.
    func isActive(_ id: ConnectionID) -> Bool { activeSelection?.connectionID == id }

    /// Whether actions that contact the connection's service may start.
    func allowsNetwork(_ connection: ProviderConnection) -> Bool {
        connection.kind == .scripted || configuration.remoteProvidersEnabled
    }

    /// Connections the picker may offer.
    var selectableConnections: [ProviderConnection] { connections.filter(allowsNetwork) }

    var credentialCleanupPending: Bool { !pendingCleanup.isEmpty }

    /// Models the picker can offer without fetching: the stored model, the
    /// loaded catalog and models with a stored test result.
    func knownModels(_ id: ConnectionID) -> [ModelID] {
        var ordered: [ModelID] = []
        func add(_ model: ModelID) { if !ordered.contains(model) { ordered.append(model) } }
        if let selection, selection.connectionID == id { add(selection.modelID) }
        catalogs[id]?.forEach { add($0.id) }
        verifiedCapabilities[id]?.keys.sorted { $0.rawValue < $1.rawValue }.forEach(add)
        return ordered
    }

    func capabilities(_ id: ConnectionID, model: ModelID) -> ModelCapabilities {
        verifiedCapabilities[id]?[model] ?? .unverified
    }

    func displayName(_ id: ConnectionID, model: ModelID) -> String {
        catalogs[id]?.first { $0.id == model }?.displayName ?? model.rawValue
    }

    // MARK: API keys

    /// Validates the key's shape and stores it in the Keychain. Sends nothing.
    func addAPIKeyConnection(label: String, apiKey: String) async -> Result<ConnectionID, ConnectionError> {
        guard configuration.remoteProvidersEnabled else { return .failure(Self.disabled) }
        do throws(ProviderAccounts.APIKeyProblem) {
            let connection = try await accounts.addAPIKeyConnection(label: label, apiKey: apiKey)
            await refresh()
            notices[connection.id] = Notice(
                message: "Key saved in your Keychain. Swoop will not show it again. Load models to choose one.", tone: .info)
            return .success(connection.id)
        } catch {
            return .failure(ConnectionError(message: ConnectionPresentation.apiKeyProblem(error)))
        }
    }

    /// Replaces the stored key. The service stops the connection's work,
    /// clears its consent and forgets every model test made with the old key;
    /// the model list loaded with the old key is dropped here. If the
    /// connection is active, sessions are told.
    func replaceAPIKey(_ id: ConnectionID, apiKey: String) async -> Result<Void, ConnectionError> {
        guard configuration.remoteProvidersEnabled else { return .failure(Self.disabled) }
        guard connection(id) != nil else { return .failure(ConnectionError(message: "This connection no longer exists.")) }
        guard activities[id] == nil else { return .failure(Self.busy) }
        let before = await accounts.coordinator.state.generation
        var failure: ConnectionError?
        do throws(ProviderAccounts.APIKeyProblem) {
            try await accounts.replaceAPIKey(id, apiKey: apiKey)
        } catch {
            let problem = ConnectionError(message: ConnectionPresentation.apiKeyProblem(error))
            // A malformed key is rejected before anything changes.
            if case .format = error { return .failure(problem) }
            failure = problem
        }
        // On success, and on a keychain failure after the service already
        // invalidated the connection, the old results are gone: mirror that.
        catalogs[id] = nil
        await refresh()
        // Removed meanwhile: the removal reports the outcome; no notice for a gone connection.
        let exists = connection(id) != nil
        if let failure {
            if exists {
                notices[id] = Notice(message: failure.message + " Test the model again before using it.", tone: .error)
            }
            await announceIfActive(id, reason: .credentialReplaceFailed, changedSince: before)
            return .failure(failure)
        }
        if exists {
            notices[id] = Notice(
                message: "Key replaced. The old key was overwritten in your Keychain. Load models and test the model again.",
                tone: .info)
        }
        await announceIfActive(id, reason: .credentialReplaced, changedSince: before)
        return .success(())
    }

    // MARK: ChatGPT plan

    /// "Continue with ChatGPT" from the add buttons: creates a plan connection
    /// and starts the official sign-in in the browser. If the first sign-in
    /// does not succeed, the new connection is removed again.
    func addPlanConnectionAndSignIn(label: String = "ChatGPT plan") async {
        guard configuration.remoteProvidersEnabled else {
            notice = Notice(message: Self.disabled.message, tone: .warning)
            return
        }
        let connection = await accounts.addPlanConnection(label: label)
        provisional.insert(connection.id)
        await refresh()
        signIn(connection.id)
    }

    /// Starts the official sign-in in the system browser. User-initiated only.
    /// Waits up to five minutes for the browser; ``cancelSignIn(_:)`` stops it.
    func signIn(_ id: ConnectionID) {
        guard let connection = connection(id), connection.kind == .chatGPTPlan, activities[id] == nil else { return }
        guard allowsNetwork(connection) else {
            notices[id] = Notice(message: Self.disabled.message, tone: .warning)
            return
        }
        activities[id] = .signingIn
        notices[id] = nil
        signInTasks[id] = Task { [weak self, accounts] in
            // A failure after the service ended the scope to store new
            // credentials is announced against this generation.
            let before = await accounts.coordinator.state.generation
            let result: Result<PlanAccountSummary, ProviderFailure>
            do throws(ProviderFailure) {
                result = .success(try await accounts.signIn(id))
            } catch {
                result = .failure(error)
            }
            await self?.finishSignIn(id, result: result, before: before)
        }
    }

    func cancelSignIn(_ id: ConnectionID) {
        signInTasks[id]?.cancel()
    }

    private func finishSignIn(_ id: ConnectionID, result: Result<PlanAccountSummary, ProviderFailure>,
                              before: ProviderGeneration) async {
        signInTasks[id] = nil
        // A removal that started meanwhile owns the activity now.
        if activities[id] == .signingIn { activities[id] = nil }
        let wasProvisional = provisional.remove(id) != nil
        switch result {
        case .success(let summary):
            await refresh()
            guard connection(id) != nil else { return }
            planAccounts[id] = summary
            if summary.planUsageEnabled {
                let who = summary.email.map { " as \($0)" } ?? ""
                notices[id] = Notice(message: "Signed in\(who). Plan usage is enabled. Load models to choose one.", tone: .info)
            } else {
                notices[id] = Notice(
                    message: "Signed in, but plan usage was not granted to Swoop. Sign in again and allow plan usage, or choose another connection yourself.",
                    tone: .warning)
            }
            // The service ended the scope only if this connection is active
            // now; whatever was active when the browser opened does not matter.
            await announceIfActive(id, reason: .signedIn)
        case .failure(let failure):
            let message = switch failure {
            case .cancelled: "Sign-in was cancelled. Nothing changed."
            case .timedOut: "No answer from the browser within five minutes. Sign-in stopped and the local listener closed."
            default: failure.userMessage
            }
            if wasProvisional {
                // The first sign-in stored no tokens. The removal deletes the
                // empty connection and reports a refused keychain deletion.
                let outcome = await performRemoval(id)
                var tone: Notice.Tone = failure == .cancelled ? .info : .error
                var text = message
                if let outcome, !outcome.credentialsDeleted {
                    text += " Your Keychain refused to delete some items; Swoop retries the cleanup."
                    tone = .warning
                }
                notice = Notice(message: text, tone: tone)
            } else {
                await refresh()
                // Removed while signing in: the removal reports the outcome.
                guard connection(id) != nil else { return }
                planAccounts[id] = await accounts.planSummary(id)
                notices[id] = Notice(message: message, tone: failure == .cancelled ? .info : .error)
                // The service may have ended the active scope before storing
                // the credentials that then failed: sessions must know.
                await announceIfActive(id, reason: .signInFailed, changedSince: before)
            }
        }
    }

    /// Stops work, revokes the refresh token where possible and deletes the
    /// tokens. The registration stays for a later sign-in. If the connection
    /// is active, sessions are told at once, before the revocation round trip.
    func signOut(_ id: ConnectionID) async {
        guard let connection = connection(id), connection.kind == .chatGPTPlan, activities[id] == nil else { return }
        guard allowsNetwork(connection) else {
            notices[id] = Notice(message: Self.revocationDisabled.message, tone: .warning)
            return
        }
        activities[id] = .signingOut
        notices[id] = nil
        await endScopeIfActive(id, reason: .signedOut, deselect: false)
        let outcome = await accounts.signOut(id)
        if activities[id] == .signingOut { activities[id] = nil }
        await refresh()
        guard self.connection(id) != nil else { return }
        planAccounts[id] = await accounts.planSummary(id)
        notices[id] = Self.notice(for: outcome, prefix: "Signed out.")
    }

    // MARK: Connections

    func addScriptedConnection() async {
        guard configuration.offersScriptedProvider else { return }
        let connection = await accounts.addScriptedConnection()
        await refresh()
        notices[connection.id] = Notice(message: "Runs on this Mac with fixed answers. Nothing is sent.", tone: .info)
    }

    func rename(_ id: ConnectionID, to label: String) async {
        await accounts.rename(id, to: label)
        await refresh()
    }

    /// Disconnects: stops work, revokes plan sessions where possible, deletes
    /// every stored credential and clears the selection if it was active.
    /// With remote providers off, a plan connection is not removed, because
    /// removing it asks ChatGPT to revoke Swoop's access.
    func remove(_ id: ConnectionID) async {
        guard let connection = connection(id), activities[id] != .removing else { return }
        if connection.kind == .chatGPTPlan, !allowsNetwork(connection) {
            notices[id] = Notice(message: Self.revocationDisabled.message, tone: .warning)
            return
        }
        provisional.remove(id)
        guard let outcome = await performRemoval(id) else { return }
        notice = Self.notice(for: outcome, prefix: "Removed \(connection.label).")
    }

    /// Retries keychain deletions that failed during sign-out or removal.
    /// Local only; the service also retries at launch and on the next sign-out.
    func retryCredentialCleanup() async {
        let remaining = await accounts.retryCredentialCleanup()
        await refresh()
        if pendingCleanup.isEmpty, cleanupInProgress.isEmpty {
            notice = Notice(message: "No credentials are waiting for Keychain cleanup.", tone: .info)
        } else if remaining.isDisjoint(with: pendingCleanup) {
            notice = Notice(message: "Cleanup is waiting for an account change to finish.", tone: .info)
        } else {
            notice = Notice(message: "Your Keychain still refused to delete some items. The affected connections stay disabled.",
                            tone: .warning)
        }
    }

    // MARK: Models

    /// Fetches the model list with this connection's own credential.
    func loadModels(_ id: ConnectionID) async {
        guard let connection = connection(id), activities[id] == nil else { return }
        guard allowsNetwork(connection) else {
            notices[id] = Notice(message: Self.disabled.message, tone: .warning)
            return
        }
        activities[id] = .loadingModels
        notices[id] = nil
        let result: Result<[ModelInfo], ProviderFailure>
        do throws(ProviderFailure) {
            result = .success(try await accounts.listModels(id))
        } catch {
            result = .failure(error)
        }
        // A removal that started meanwhile owns the activity and the notices.
        guard activities[id] == .loadingModels else { return }
        activities[id] = nil
        // Listing may have changed stored state: a refused plan token refresh
        // (`invalid_grant`) whose deletion the Keychain refused marks a
        // cleanup and signs the account out.
        await refreshAfterCredentialUse(id)
        guard activities[id] == nil, self.connection(id) != nil else { return }
        switch result {
        case .success(let models):
            catalogs[id] = models
            if models.isEmpty {
                notices[id] = Notice(message: "No models were listed. You can enter a model ID yourself.", tone: .warning)
            }
        case .failure(.cancelled):
            notices[id] = Notice(message: "The list was discarded because the connection's credential changed.", tone: .info)
        case .failure(let failure):
            notices[id] = Notice(message: failure.userMessage, tone: .error)
        }
    }

    /// Makes this connection and model the active pair. A change cancels
    /// pending remote work, clears consent and returns sessions to Guide.
    /// Refused for a connection this build may not contact, and while the
    /// connection signs in, signs out or is being removed.
    func select(_ id: ConnectionID, model: ModelID) async {
        guard let connection = connection(id) else { return }
        guard allowsNetwork(connection) else {
            notices[id] = Notice(message: Self.disabled.message, tone: .warning)
            return
        }
        if let activity = activities[id], activity.isTransition {
            notices[id] = Notice(message: Self.busy.message, tone: .warning)
            return
        }
        let previous = activeSelection
        guard let selected = await accounts.select(id, model: model) else { return }
        await refresh()
        if previous?.binds(selected) != true { await announce(.selectionChanged, connection: previous?.connectionID) }
    }

    /// Validates a typed model ID and selects it.
    func select(_ id: ConnectionID, modelText: String) async -> Result<ModelID, ConnectionError> {
        guard let model = ModelID(modelText.trimmingCharacters(in: .whitespacesAndNewlines)) else {
            return .failure(ConnectionError(
                message: "Use the exact model ID: up to 128 letters, digits, dots, dashes, underscores or colons."))
        }
        guard let connection = connection(id), allowsNetwork(connection) else { return .failure(Self.disabled) }
        if let activity = activities[id], activity.isTransition { return .failure(Self.busy) }
        await select(id, model: model)
        return .success(model)
    }

    /// Turns remote help off. Local commands keep working. A stored choice
    /// that is not active (remote providers off) is kept as it is.
    func clearSelection(ifMatching expected: ModelSelection? = nil) async {
        guard let previous = activeSelection else { return }
        if let expected, !previous.binds(expected) { return }
        guard await accounts.clearSelection(ifMatching: previous) else { return }
        await refresh()
        await announce(.selectionCleared, connection: previous.connectionID)
    }

    /// Sends the fixed synthetic capability requests in the output mode the
    /// user chose. Call only after the user confirmed the spending terms in
    /// ``ConnectionVerifySheet``.
    func verify(_ id: ConnectionID, model: ModelID, includeImage: Bool,
                outputMode: ProposalOutputMode = .nativeSchema, includeNumbered: Bool = false) async {
        guard let connection = connection(id), activities[id] == nil else { return }
        guard allowsNetwork(connection) else {
            notices[id] = Notice(message: Self.disabled.message, tone: .warning)
            return
        }
        activities[id] = .verifying
        notices[id] = nil
        let before = await accounts.coordinator.state
        let result: Result<ModelVerificationReport, ProviderFailure>
        do throws(ProviderFailure) {
            result = .success(try await accounts.verifyReporting(id, model: model, includeImage: includeImage,
                                                                 outputMode: outputMode, includeNumbered: includeNumbered))
        } catch {
            result = .failure(error)
        }
        // A changed output mode of the active model ended its scope in the service.
        if let previous = before.selection, previous.connectionID == id, previous.modelID == model,
           let current = await accounts.coordinator.state.selection, current.binds(previous),
           current.capabilities.outputMode != previous.capabilities.outputMode {
            await announceIfActive(id, reason: .outputModeChanged, changedSince: before.generation)
        }
        // A removal that started meanwhile owns the activity and the notices.
        guard activities[id] == .verifying else { return }
        activities[id] = nil
        // The service may have recorded a result even when the test failed
        // (`model_not_found` replaces an earlier verified result), and a
        // refused token refresh may have signed the account out.
        await refreshAfterCredentialUse(id)
        guard activities[id] == nil, self.connection(id) != nil else { return }
        switch result {
        case .success(let report):
            notices[id] = Notice(message: ConnectionPresentation.verificationSummary(report, testedImage: includeImage),
                                 tone: [report.proposal, report.image ?? .passed, report.numbered ?? .passed].allSatisfy { $0 == .passed }
                                    ? .info : .warning)
        case .failure(.cancelled):
            notices[id] = Notice(
                message: "The test stopped because the selection, credential or account changed. Nothing was recorded.", tone: .info)
        case .failure(.unsupportedCapability(.model)):
            notices[id] = Notice(
                message: "This model is not available to this connection. Any earlier result was replaced: it is now marked not supported. Guide keeps working on this Mac.",
                tone: .warning)
        case .failure(let failure):
            notices[id] = Notice(message: ConnectionPresentation.verificationFailure(failure), tone: .error)
        }
    }

    // MARK: Private

    /// Starts following the service's credential changes, once.
    private func watchCredentialChanges() {
        guard credentialWatch.task == nil else { return }
        let changes = accounts.credentialChanges()
        credentialWatch.task = Task { [weak self] in
            for await id in changes {
                guard let self else { return }
                await self.credentialsChanged(id)
            }
        }
    }

    /// A request's token refresh changed what is stored for `id` (tokens
    /// deleted, a cleanup recorded, plan usage withdrawn): Settings must not
    /// keep showing the account as signed in. Only state is mirrored; a
    /// notice an action wrote for the connection is left as it is.
    private func credentialsChanged(_ id: ConnectionID) async {
        await refreshAfterCredentialUse(id)
    }

    /// Mirrors the service after a request made with the connection's own
    /// credential: the snapshot (cleanup markers, results) and, for a plan,
    /// its account summary.
    private func refreshAfterCredentialUse(_ id: ConnectionID) async {
        await refresh()
        guard connection(id)?.kind == .chatGPTPlan else { return }
        planAccounts[id] = await accounts.planSummary(id)
    }

    /// Removes a connection: ends an active scope first (sessions are told
    /// before any revocation round trip), then lets the service disconnect.
    private func performRemoval(_ id: ConnectionID) async -> CredentialRemovalOutcome? {
        signInTasks[id]?.cancel()
        activities[id] = .removing
        notices[id] = nil
        await endScopeIfActive(id, reason: .connectionRemoved, deselect: true)
        let outcome = await accounts.remove(id)
        if activities[id] == .removing { activities[id] = nil }
        await refresh()
        return outcome
    }

    /// With remote providers off, the coordinator never holds a connection
    /// this build may not contact (for example one restored from preferences
    /// written by a build with remote providers on). Preferences are untouched.
    private func enforceRemoteGate() async {
        guard !configuration.remoteProvidersEnabled else { return }
        let coordinator = accounts.coordinator
        guard let active = await coordinator.state.connection, !allowsNetwork(active) else { return }
        // Conditional in one call: a connection selected since the read is kept.
        await coordinator.endScope(ifActive: active.id, deselect: true)
    }

    /// Ends the coordinator's scope now if `id` is the active connection, and
    /// tells sessions. Used before slow account actions (revocation can take
    /// seconds) so no remote work keeps running on credentials that are going
    /// away. Does nothing for an inactive connection.
    /// The check and the change are one coordinator call, so a connection
    /// selected in between is never ended or deselected.
    private func endScopeIfActive(_ id: ConnectionID, reason: ConnectionInvalidation.Reason, deselect: Bool) async {
        guard let generation = await accounts.coordinator.endScope(ifActive: id, deselect: deselect) else { return }
        if deselect, selection?.connectionID == id { selection = nil }
        invalidations.send(ConnectionInvalidation(reason: reason, generation: generation, connectionID: id))
    }

    /// Announces a change the service already made, but only while `id` is
    /// still the coordinator's active connection: a late result for one
    /// connection never ends another connection's work. With `changedSince`,
    /// also only if the service actually ended the scope after that generation.
    private func announceIfActive(_ id: ConnectionID, reason: ConnectionInvalidation.Reason,
                                  changedSince before: ProviderGeneration? = nil) async {
        let state = await accounts.coordinator.state
        guard state.connection?.id == id else { return }
        if let before, state.generation == before { return }
        invalidations.send(ConnectionInvalidation(reason: reason, generation: state.generation, connectionID: id))
    }

    private func announce(_ reason: ConnectionInvalidation.Reason, connection: ConnectionID?) async {
        let generation = await accounts.coordinator.state.generation
        invalidations.send(ConnectionInvalidation(reason: reason, generation: generation, connectionID: connection))
    }

    private static func capabilityCache(_ verified: [ModelSelection],
                                        selection: ModelSelection?) -> [ConnectionID: [ModelID: ModelCapabilities]] {
        var cache: [ConnectionID: [ModelID: ModelCapabilities]] = [:]
        for entry in verified { cache[entry.connectionID, default: [:]][entry.modelID] = entry.capabilities }
        if let selection { cache[selection.connectionID, default: [:]][selection.modelID] = selection.capabilities }
        return cache
    }

    private static func notice(for outcome: CredentialRemovalOutcome, prefix: String) -> Notice {
        var parts = [prefix]
        if let revocation = outcome.revocation, revocation != .nothingToRevoke {
            parts.append(ConnectionPresentation.revocation(revocation))
        }
        parts.append(outcome.credentialsDeleted
                     ? "Its stored credentials were deleted."
                     : "Your Keychain refused to delete some stored credentials. The connection stays disabled and Swoop retries the cleanup.")
        let warning = !outcome.credentialsDeleted || outcome.revocation == .unconfirmed
        return Notice(message: parts.joined(separator: " "), tone: warning ? .warning : .info)
    }

    private static let disabled = ConnectionError(
        message: "Remote providers are turned off in this build. Local commands keep working.")

    private static let revocationDisabled = ConnectionError(
        message: "Remote providers are turned off in this build. Signing out or removing a ChatGPT connection asks ChatGPT to revoke Swoop's access, so it is not available here. The connection stays unused.")

    private static let busy = ConnectionError(message: "Wait until the current action on this connection finishes.")

    /// Shown while a ChatGPT sign-in waits for the browser. Covers the
    /// workspace restriction OpenAI shows only in the browser (Swoop never
    /// receives it) and separates signing in from the plan usage permission.
    nonisolated static let signInHelp = """
        If the browser says your workspace does not allow this app, choose Cancel Sign-In. Then add a new ChatGPT \
        connection and pick the right workspace, or ask the workspace admin to allow External access. \
        Signing in only links your account; plan usage is a separate permission you can decline.
        """
}

/// Owns the controller's credential-change task and cancels it when the
/// controller goes away.
private final class CredentialWatch: @unchecked Sendable {
    var task: Task<Void, Never>?
    deinit { task?.cancel() }
}
