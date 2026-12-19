import SwiftUI
import SwoopKit

/// Standalone connection settings, for a window or a tab of its own.
struct ConnectionSettingsView: View {
    @ObservedObject var controller: ConnectionsController

    var body: some View {
        Form { ConnectionSettingsSections(controller: controller) }
            .formStyle(.grouped)
            .frame(minWidth: 480, minHeight: 420)
    }
}

/// The connection sections, to place inside an existing grouped `Form`.
/// Order follows the design: connection, then model, then sharing (sharing is
/// asked per session in the consent card, never preset here).
struct ConnectionSettingsSections: View {
    @ObservedObject var controller: ConnectionsController
    @State private var addingKey = false

    var body: some View {
        Section {
            RemoteHelpSummary(controller: controller)
            if controller.configuration.remoteProvidersEnabled {
                LabeledContent {
                    ContinueWithChatGPTButton { Task { await controller.addPlanConnectionAndSignIn() } }
                } label: {
                    Text("ChatGPT plan")
                    Text("Uses your plan's limits, if your account is eligible")
                }
                LabeledContent {
                    Button("Add Key…") { addingKey = true }
                } label: {
                    Text("OpenAI API key")
                    Text("Billed to your OpenAI API account")
                }
                Text("These are separate connections, even for the same email address. Swoop never switches between them on its own.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if controller.configuration.offersScriptedProvider {
                LabeledContent {
                    Button("Add") { Task { await controller.addScriptedConnection() } }
                } label: {
                    Text("Scripted provider")
                    Text("Fixed answers on this Mac, for demonstrations")
                }
            }
            if let notice = controller.notice { NoticeLine(notice: notice) }
            if controller.credentialCleanupPending {
                Button("Retry Keychain Cleanup") { Task { await controller.retryCredentialCleanup() } }
            }
        } header: {
            Text("Remote help")
        }
        .sheet(isPresented: $addingKey) {
            APIKeySheet(mode: .add) { label, key in
                await controller.addAPIKeyConnection(label: label, apiKey: key).map { _ in () }
            }
        }

        ForEach(controller.connections) { connection in
            ConnectionSection(controller: controller, connection: connection)
        }
    }
}

private struct RemoteHelpSummary: View {
    @ObservedObject var controller: ConnectionsController

    var body: some View {
        if let selection = controller.activeSelection, let connection = controller.activeConnection {
            LabeledContent("Active") {
                VStack(alignment: .trailing, spacing: 2) {
                    Text("\(connection.label) · \(controller.displayName(connection.id, model: selection.modelID))")
                    Text(ConnectionPresentation.billing(connection.billingSource))
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            Button("Turn Off Remote Help") { Task { await controller.clearSelection() } }
                .help("Clears the active connection. Local commands keep working.")
        } else {
            LabeledContent("Active", value: "Off · local commands only")
            if controller.hasInactiveStoredSelection, let selection = controller.selection,
               let connection = controller.selectedConnection {
                Text("Your saved choice, \(connection.label) · \(selection.modelID.rawValue), is kept but not used in this build.")
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Text(controller.configuration.remoteProvidersEnabled
                 ? ConnectionPresentation.reviewTerms
                 : "Remote providers are turned off in this build. Local commands keep working.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }
}

extension ConnectionsController {
    func modelPickerSelection(for id: ConnectionID) -> Binding<ModelID?> {
        Binding(
            get: { self.isActive(id) ? self.activeSelection?.modelID : nil },
            set: { model in
                if let model {
                    Task { await self.select(id, model: model) }
                } else if let selected = self.activeSelection, selected.connectionID == id {
                    Task { await self.clearSelection(ifMatching: selected) }
                }
            }
        )
    }
}

/// One connection: credential, model, capabilities and removal.
private struct ConnectionSection: View {
    @ObservedObject var controller: ConnectionsController
    let connection: ProviderConnection
    @State private var label = ""
    @State private var manualModel = ""
    @State private var manualError: String?
    @State private var replacingKey = false
    @State private var confirmingRemoval = false
    @State private var testingModel: ModelTest?
    @Environment(\.openURL) private var openURL

    private var id: ConnectionID { connection.id }
    private var activity: ConnectionsController.Activity? { controller.activities[id] }
    private var isActive: Bool { controller.isActive(id) }
    private var networkAllowed: Bool { controller.allowsNetwork(connection) }
    /// Sign-in, sign-out or removal is under way: no model may be chosen.
    private var inTransition: Bool { activity?.isTransition == true }
    /// Signing out or removing a plan connection contacts ChatGPT (revocation).
    private var accountActionsAllowed: Bool { connection.kind != .chatGPTPlan || networkAllowed }

    var body: some View {
        Section {
            LabeledContent("Billing", value: ConnectionPresentation.billing(connection.billingSource))
            LabeledContent("Sends to", value: ConnectionPresentation.destination(connection.endpoint))
            TextField("Name", text: $label)
                .onSubmit { Task { await controller.rename(id, to: label) } }
                .onAppear { label = connection.label }
                .onChange(of: connection.label) { _, value in label = value }

            if !networkAllowed {
                Text("Remote providers are turned off in this build. This connection is kept but not used, and Swoop does not contact OpenAI for it.")
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if controller.pendingCleanup.contains(id) {
                Label("Some stored credentials could not be deleted. This connection stays disabled until the Keychain cleanup succeeds.",
                      systemImage: "exclamationmark.triangle")
                    .font(.callout).foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
            credentialRows
            modelRows
            if isActive, let selection = controller.activeSelection { capabilityRows(selection.modelID) }

            if let activity {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(activity.title).foregroundStyle(.secondary)
                    Spacer()
                    if activity == .signingIn {
                        Button("Cancel Sign-In") { controller.cancelSignIn(id) }
                    }
                }
                .accessibilityElement(children: .combine)
            }
            if let notice = controller.notices[id] { NoticeLine(notice: notice) }

            HStack {
                Spacer()
                Button("Remove Connection…", role: .destructive) { confirmingRemoval = true }
                    .disabled(activity == .removing || !accountActionsAllowed)
            }
        } header: {
            HStack(spacing: 6) {
                Image(systemName: ConnectionPresentation.systemImage(connection.kind))
                Text(connection.label)
                Text(ConnectionPresentation.kindTitle(connection.kind)).foregroundStyle(.secondary)
                if isActive {
                    Text("Active")
                        .font(.caption2.weight(.semibold))
                        .padding(.horizontal, 6).padding(.vertical, 1)
                        .background(Color.accentColor.opacity(0.18), in: Capsule())
                }
            }
            .accessibilityElement(children: .combine)
        }
        .sheet(isPresented: $replacingKey) {
            APIKeySheet(mode: .replace(connection.label)) { _, key in await controller.replaceAPIKey(id, apiKey: key) }
        }
        .sheet(item: $testingModel) { test in
            let model = test.model
            let capabilities = controller.capabilities(id, model: model)
            ConnectionVerifySheet(connection: connection, model: model,
                                  imageAlreadyVerified: capabilities.imageInput.isVerified,
                                  numberedAlreadyVerified: capabilities.numberedHighlights.isVerified,
                                  storedMode: capabilities.outputMode) { includeImage, includeNumbered, outputMode in
                Task {
                    await controller.verify(id, model: model, includeImage: includeImage, outputMode: outputMode,
                                            includeNumbered: includeNumbered)
                }
            }
        }
        .confirmationDialog("Remove \(connection.label)?", isPresented: $confirmingRemoval) {
            Button("Remove", role: .destructive) { Task { await controller.remove(id) } }
        } message: {
            Text(connection.kind == .chatGPTPlan
                 ? "Swoop signs out, asks ChatGPT to revoke its access and deletes the sign-in from your Keychain. Active remote work stops."
                 : "Swoop deletes this connection's stored credentials from your Keychain. Active remote work stops.")
        }
    }

    // MARK: Credential

    @ViewBuilder private var credentialRows: some View {
        switch connection.kind {
        case .scripted:
            LabeledContent("Credential", value: "None needed")
        case .openAIAPIKey:
            LabeledContent("API key") {
                HStack(spacing: 8) {
                    Text("Stored in your Keychain").foregroundStyle(.secondary)
                    Button("Replace…") { replacingKey = true }.disabled(activity != nil || !networkAllowed)
                }
            }
        case .chatGPTPlan:
            planRows
        }
    }

    @ViewBuilder private var planRows: some View {
        let account = controller.planAccounts[id]
        LabeledContent("Account") {
            if let account, account.isSignedIn {
                Text(account.email ?? "Signed in")
            } else {
                Text("Not signed in").foregroundStyle(.secondary)
            }
        }
        if let account, account.isSignedIn {
            LabeledContent("Plan usage") {
                Label(account.planUsageEnabled ? "Granted to Swoop" : "Not granted",
                      systemImage: account.planUsageEnabled ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                    .foregroundStyle(account.planUsageEnabled ? Color.green : Color.orange)
            }
        }
        HStack(spacing: 10) {
            if let account, account.isSignedIn {
                if !account.planUsageEnabled {
                    Button("Sign In Again") { controller.signIn(id) }.disabled(activity != nil || !networkAllowed)
                }
                Button("Sign Out") { Task { await controller.signOut(id) } }.disabled(activity != nil || !networkAllowed)
            } else if activity != .signingIn {
                ContinueWithChatGPTButton { controller.signIn(id) }.disabled(activity != nil || !networkAllowed)
            }
            Spacer()
            Button("Usage and Connected Apps") { openURL(PlanConstants.usageSettingsURL) }
                .buttonStyle(.link)
                .help("Opens ChatGPT settings in your browser")
        }
        if activity == .signingIn {
            Text("Finish in your browser. Swoop asks for permission to use your plan; you can decline. The local sign-in listener closes after five minutes.")
                .font(.caption).foregroundStyle(.secondary)
            Text(ConnectionsController.signInHelp)
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    // MARK: Model

    @ViewBuilder private var modelRows: some View {
        let models = controller.knownModels(id)
        LabeledContent("Model") {
            HStack(spacing: 8) {
                Picker("Model", selection: controller.modelPickerSelection(for: id)) {
                    Text(isActive ? "None" : "Not active").tag(ModelID?.none)
                    ForEach(models, id: \.self) { model in
                        Text(modelLabel(model)).tag(ModelID?.some(model))
                    }
                }
                .labelsHidden()
                .frame(maxWidth: 240)
                .disabled(models.isEmpty || activity != nil || !networkAllowed)
                Button(controller.catalogs[id] == nil ? "Load Models" : "Reload") {
                    Task { await controller.loadModels(id) }
                }
                .disabled(activity != nil || !networkAllowed)
                .help("Fetches this connection's model list. Sends no window content.")
            }
        }
        HStack(spacing: 8) {
            TextField("Or enter an exact model ID", text: $manualModel)
                .onSubmit(useManualModel)
                .disabled(inTransition || !networkAllowed)
            Button("Test…") {
                if let candidate = ModelID(manualModel.trimmingCharacters(in: .whitespacesAndNewlines)) {
                    manualError = nil
                    testingModel = ModelTest(model: candidate)
                } else {
                    manualError = "Enter a valid model ID."
                }
            }
            .disabled(manualModel.trimmingCharacters(in: .whitespaces).isEmpty || activity != nil || !networkAllowed)
            Button("Use", action: useManualModel)
                .disabled(manualModel.trimmingCharacters(in: .whitespaces).isEmpty || activity != nil || !networkAllowed)
        }
        let alternatives = models.filter { !isActive || $0 != controller.activeSelection?.modelID }
        if !alternatives.isEmpty {
            Menu("Test without switching…") {
                ForEach(alternatives, id: \.self) { model in
                    Button(modelLabel(model)) { testingModel = ModelTest(model: model) }
                }
            }
            .fixedSize()
            .disabled(activity != nil || !networkAllowed)
        }
        if let manualError {
            Text(manualError).font(.caption).foregroundStyle(.red)
        } else {
            Text("A listed model is not proof of access. Choosing a model makes this connection active; any pending remote work is cancelled and Swoop returns to Guide.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    private func modelLabel(_ model: ModelID) -> String {
        ConnectionPresentation.modelLabel(controller.displayName(id, model: model), controller.capabilities(id, model: model))
    }

    private func useManualModel() {
        // Return in a text field bypasses the disabled button.
        guard !inTransition, networkAllowed else { return }
        let text = manualModel
        Task {
            switch await controller.select(id, modelText: text) {
            case .success:
                manualModel = ""
                manualError = nil
            case .failure(let error):
                manualError = error.message
            }
        }
    }

    // MARK: Capabilities

    @ViewBuilder private func capabilityRows(_ model: ModelID) -> some View {
        let capabilities = controller.capabilities(id, model: model)
        LabeledContent("Structured proposals") { CapabilityLabel(verification: capabilities.structuredProposals) }
        LabeledContent("Image input") { CapabilityLabel(verification: capabilities.imageInput) }
        LabeledContent("Numbered highlights") { CapabilityLabel(verification: capabilities.numberedHighlights) }
        if capabilities.structuredProposals.isVerified {
            LabeledContent("Output format", value: ConnectionPresentation.outputMode(capabilities.outputMode))
        }
        HStack {
            Text(capabilities.structuredProposals.isVerified
                 ? "Re-test after changing plans or if requests start failing."
                 : "Remote requests stay off until this model passes a proposal test. Guide keeps working on this Mac.")
                .font(.caption).foregroundStyle(.secondary)
            Spacer()
            Button("Test Model…") { testingModel = ModelTest(model: model) }
                .disabled(activity != nil || !networkAllowed)
        }
    }
}

private struct CapabilityLabel: View {
    let verification: CapabilityVerification

    var body: some View {
        Label(ConnectionPresentation.capability(verification),
              systemImage: ConnectionPresentation.capabilitySymbol(verification))
            .foregroundStyle(color)
    }

    private var color: Color {
        switch verification {
        case .verified: .green
        case .unsupported: .orange
        case .unverified: .secondary
        }
    }
}

struct NoticeLine: View {
    let notice: ConnectionsController.Notice

    var body: some View {
        Label(notice.message, systemImage: symbol)
            .font(.callout)
            .foregroundStyle(color)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityAddTraits(.updatesFrequently)
    }

    private var symbol: String {
        switch notice.tone {
        case .info: "info.circle"
        case .warning: "exclamationmark.triangle"
        case .error: "xmark.octagon"
        }
    }

    private var color: Color {
        switch notice.tone {
        case .info: .secondary
        case .warning: .orange
        case .error: .red
        }
    }
}

/// Identifies the model a test sheet is open for.
private struct ModelTest: Identifiable {
    let model: ModelID
    var id: String { model.rawValue }
}
