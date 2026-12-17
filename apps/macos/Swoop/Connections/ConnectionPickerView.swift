import SwiftUI
import SwoopKit

/// Compact connection and model picker for the session panel. Choosing an
/// entry is an explicit switch: pending remote work is cancelled, consent is
/// cleared and sessions return to Guide (through
/// ``ConnectionsController/invalidations``). Nothing is fetched from here.
/// Only connections this build may contact are offered; a stored choice that
/// is not active (remote providers off) shows as "Local only".
struct ConnectionPickerView: View {
    @ObservedObject var controller: ConnectionsController

    private enum Choice: Hashable {
        case local
        case model(ConnectionID, ModelID)
    }

    var body: some View {
        // Keep observing while the saved connections are still loading.
        if !controller.selectableConnections.isEmpty {
            picker
        } else if controller.configuration.remoteProvidersEnabled, let openSettings = controller.onOpenSettings {
            Button("Connect a model for natural language", systemImage: "plus.circle", action: openSettings)
                .buttonStyle(.link)
                .font(.callout)
        }
    }

    private var picker: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Image(systemName: statusSymbol)
                    .foregroundStyle(statusColor)
                    .accessibilityHidden(true)
                Picker("Remote help", selection: choice) {
                    Text("Local only").tag(Choice.local)
                    ForEach(controller.selectableConnections) { connection in
                        let models = controller.knownModels(connection.id)
                        if !models.isEmpty {
                            Section("\(connection.label) · \(ConnectionPresentation.shortBilling(connection.billingSource))") {
                                ForEach(models, id: \.self) { model in
                                    Text(entryTitle(connection.id, model)).tag(Choice.model(connection.id, model))
                                }
                            }
                        }
                    }
                }
                .pickerStyle(.menu)
                .fixedSize()
                .help("Connection and model for remote help. Changing it cancels pending remote work.")

                Button {
                    controller.onOpenSettings?()
                } label: {
                    Image(systemName: "gearshape")
                }
                .buttonStyle(.borderless)
                .help("Connection settings")
                .accessibilityLabel("Connection settings")
            }
            if let caption {
                Text(caption).font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var choice: Binding<Choice> {
        Binding {
            guard let selection = controller.activeSelection else { return .local }
            return .model(selection.connectionID, selection.modelID)
        } set: { choice in
            Task {
                switch choice {
                case .local: await controller.clearSelection()
                case .model(let connection, let model):
                    await controller.select(connection, model: model)
                    await controller.refreshSelectedPlan()
                }
            }
        }
    }

    private func entryTitle(_ connection: ConnectionID, _ model: ModelID) -> String {
        ConnectionPresentation.modelLabel(controller.displayName(connection, model: model),
                                          controller.capabilities(connection, model: model))
    }

    private var hasAccess: Bool {
        guard let connection = controller.activeConnection, connection.kind == .chatGPTPlan else { return true }
        let account = controller.planAccounts[connection.id]
        return account?.isSignedIn == true && account?.planUsageEnabled == true
    }

    private var isReady: Bool {
        hasAccess && controller.activeSelection?.capabilities.structuredProposals.isVerified == true
    }

    private var statusSymbol: String {
        guard controller.activeSelection != nil else { return "desktopcomputer" }
        return isReady ? "cloud" : "exclamationmark.triangle"
    }

    private var statusColor: Color {
        guard controller.activeSelection != nil else { return .secondary }
        return isReady ? .accentColor : .orange
    }

    private var caption: String? {
        guard let selection = controller.activeSelection, let connection = controller.activeConnection else {
            return controller.connections.isEmpty ? nil : "Remote help is off. Guide works on this Mac and nothing leaves it."
        }
        if !hasAccess {
            return "Check ChatGPT sign-in and plan access in Settings. Local commands are still available."
        }
        if case .unsupported = selection.capabilities.structuredProposals {
            return "This model did not pass the proposal test, so remote help is off. Guide keeps working on this Mac. Choose another model or test another output format in settings."
        }
        if !selection.capabilities.structuredProposals.isVerified {
            return "Not tested, so remote help is off. Guide keeps working on this Mac. Run the model test in settings first."
        }
        var caption = "\(connection.label) · \(ConnectionPresentation.billing(connection.billingSource))"
        if selection.capabilities.outputMode != .nativeSchema {
            caption += " · \(ConnectionPresentation.outputMode(selection.capabilities.outputMode))"
        }
        return caption
    }
}
