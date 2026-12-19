import SwiftUI
import SwoopKit

/// The Continue with ChatGPT button. Text-only (no logo asset is bundled);
/// check the label, colours and surrounding copy against OpenAI's current UI
/// guidelines before release.
struct ContinueWithChatGPTButton: View {
    let action: () -> Void
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        Button(action: action) {
            Text("Continue with ChatGPT")
                .font(.system(size: 13, weight: .medium))
                .lineLimit(1)
                .fixedSize()
                .padding(.horizontal, 14)
                .padding(.vertical, 5)
                .foregroundStyle(colorScheme == .dark ? Color.black : Color.white)
                .background(colorScheme == .dark ? Color.white : Color.black, in: Capsule())
                .opacity(isEnabled ? 1 : 0.45)
        }
        .buttonStyle(.plain)
        .help("Opens the official ChatGPT sign-in in your browser")
        .accessibilityHint("Opens your browser to sign in. Swoop asks to use your ChatGPT plan; you can decline.")
    }
}

/// Adds or replaces an OpenAI API key. The key lives only in this sheet's
/// state until it is saved to the Keychain, and is never shown again.
struct APIKeySheet: View {
    enum Mode: Equatable {
        case add
        case replace(String)
    }

    let mode: Mode
    let save: (_ label: String, _ key: String) async -> Result<Void, ConnectionError>
    @State private var label = "OpenAI API key"
    @State private var key = ""
    @State private var error: String?
    @State private var saving = false
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(title).font(.headline)
            Form {
                if mode == .add {
                    TextField("Name", text: $label)
                }
                SecureField("API key", text: $key)
                    .onSubmit(submit)
            }
            .formStyle(.columns)

            VStack(alignment: .leading, spacing: 6) {
                Label("Stored only in your Keychain on this Mac. Never synced, logged or shown again.", systemImage: "lock")
                Label("Requests with this key are billed to your OpenAI API account. \(ConnectionPresentation.reviewTerms)",
                      systemImage: "creditcard")
                Label("Never used as a fallback when a ChatGPT plan reaches its limit.", systemImage: "arrow.triangle.branch")
                Label("Saving sends nothing.", systemImage: "network.slash")
            }
            .font(.caption)
            .foregroundStyle(.secondary)

            if let error {
                Label(error, systemImage: "xmark.octagon").font(.callout).foregroundStyle(.red)
            }

            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { close() }
                    .keyboardShortcut(.cancelAction)
                Button(mode == .add ? "Save Key" : "Replace Key", action: submit)
                    .keyboardShortcut(.defaultAction)
                    .disabled(key.isEmpty || saving)
            }
        }
        .padding(20)
        .frame(width: 440)
    }

    private var title: String {
        switch mode {
        case .add: "Add an OpenAI API key"
        case .replace(let name): "Replace the key for \(name)"
        }
    }

    private func submit() {
        guard !key.isEmpty, !saving else { return }
        saving = true
        let label = label
        let key = key
        Task {
            let result = await save(label, key)
            saving = false
            switch result {
            case .success: close()
            case .failure(let failure): error = failure.message
            }
        }
    }

    private func close() {
        key = ""
        dismiss()
    }
}

/// Confirms a user-initiated capability test and states exactly what is sent
/// and who pays for it. The user picks the output mode to test; nothing
/// switches mode automatically.
struct ConnectionVerifySheet: View {
    let connection: ProviderConnection
    let model: ModelID
    let imageAlreadyVerified: Bool
    let numberedAlreadyVerified: Bool
    /// The mode stored for this connection and model; preselected.
    let storedMode: ProposalOutputMode
    let run: (_ includeImage: Bool, _ includeNumbered: Bool, _ outputMode: ProposalOutputMode) -> Void
    @State private var includeImage = false
    /// Opt-in: one more request, billed like the others.
    @State private var includeNumbered = false
    @State private var outputMode: ProposalOutputMode?
    @Environment(\.dismiss) private var dismiss

    private var requestCount: Int {
        ConnectionPresentation.verificationRequestCount(includeImage: includeImage, includeNumbered: includeNumbered)
    }
    private var isLocal: Bool { connection.kind == .scripted }
    /// The scripted provider answers native-schema requests only.
    private var offersModeChoice: Bool { !isLocal }
    private var mode: ProposalOutputMode { offersModeChoice ? (outputMode ?? storedMode) : .nativeSchema }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Test \(model.rawValue)?").font(.headline)
            Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 4) {
                row("Connection", connection.label)
                row("Sends to", ConnectionPresentation.destination(connection.endpoint))
                row("Billing", ConnectionPresentation.billing(connection.billingSource))
            }
            .font(.callout)

            if offersModeChoice {
                VStack(alignment: .leading, spacing: 4) {
                    Picker("Output format", selection: Binding { mode } set: { outputMode = $0 }) {
                        ForEach(ProposalOutputMode.allCases, id: \.self) { option in
                            Text(ConnectionPresentation.outputMode(option)).tag(option)
                        }
                    }
                    .pickerStyle(.radioGroup)
                    Text(ConnectionPresentation.outputModeDetail(mode))
                        .font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            VStack(alignment: .leading, spacing: 6) {
                Text("What is sent").font(.subheadline.weight(.semibold))
                Label("A sample request asking the model to find Search among two fictional controls.", systemImage: "doc.text")
                if includeNumbered {
                    Label("If it passes, another request asks for two of three fictional controls in order.", systemImage: "list.number")
                }
                if includeImage {
                    Label("If the first test passes, another request asks for the color of a generated 32×32 image.", systemImage: "photo")
                }
                Label("The test uses no content from your window or requests.", systemImage: "hand.raised")
            }
            .font(.callout)

            Toggle(isOn: $includeNumbered) {
                Text("Also test numbered highlights")
                Text(ConnectionPresentation.numberedTestDetail(alreadyVerified: numberedAlreadyVerified && mode == storedMode))
            }

            Toggle(isOn: $includeImage) {
                Text("Also test image input")
                Text(imageAlreadyVerified && mode == storedMode
                     ? "Already verified. Testing again uses one more request."
                     : "Needed before Swoop may attach any window image.")
            }

            VStack(alignment: .leading, spacing: 4) {
                Text(isLocal ? "Cost" : "Spending").font(.subheadline.weight(.semibold))
                Text(ConnectionPresentation.spendingTerms(for: connection.kind))
                    .fixedSize(horizontal: false, vertical: true)
                Text("Up to \(requestCount) request\(requestCount == 1 ? "" : "s"), sent once. Swoop saves the result for this connection and model. It never retries or switches formats automatically.")
                    .foregroundStyle(.secondary)
            }
            .font(.callout)

            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button(isLocal ? "Run Test" : "Send \(requestCount) Test Request\(requestCount == 1 ? "" : "s")") {
                    run(includeImage, includeNumbered, mode)
                    dismiss()
                }
            }
        }
        .padding(20)
        .frame(width: 460)
    }

    private func row(_ title: String, _ value: String) -> some View {
        GridRow {
            Text(title).foregroundStyle(.secondary)
            Text(value)
        }
    }
}
