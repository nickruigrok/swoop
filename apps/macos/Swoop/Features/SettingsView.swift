import AppKit
import SwiftUI
import SwoopKit
import UniformTypeIdentifiers

/// Settings: capability status (checked without prompting), explicit
/// permission requests, voice, and optional remote help connections.
/// Nothing here prompts or contacts a provider until the user clicks.
struct SettingsView: View {
    let voice: VoiceServices
    @ObservedObject var showSwoopShortcut: TalkShortcutService
    let connections: ConnectionsController
    let exclusions: ExcludedApplicationsStore
    @State private var screenRecording = Permissions.screenRecordingGranted
    @State private var accessibility = Permissions.accessibilityTrusted
    @State private var inputMonitoring = Permissions.inputMonitoringGranted
    @State private var requests = 0

    var body: some View {
        Form {
            Section("Behavior") {
                LabeledContent("Show Swoop") {
                    ShortcutRecorder(service: showSwoopShortcut, other: voice.shortcut)
                }
                Text(ShowSwoopText.status(showSwoopShortcut.status))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                if case .unavailable = showSwoopShortcut.status {
                    Button("Try Again") { showSwoopShortcut.activate() }
                }
                LabeledContent("Default mode", value: "Guide, for every new session")
                LabeledContent("Act mode") {
                    Text(accessibility && inputMonitoring
                         ? "Available per session. Typing always asks first."
                         : "Needs Accessibility and Input Monitoring")
                }
            }
            VoiceSettingsSection(pushToTalk: voice.pushToTalk, shortcut: voice.shortcut, showSwoopShortcut: showSwoopShortcut)
            ConnectionSettingsSections(controller: connections)
            Section("Permissions") {
                permissionRow("Accessibility", granted: accessibility,
                              purpose: "Reads the selected window's controls and performs the steps you approve.",
                              requested: Permissions.requestedAccessibility,
                              request: Permissions.requestAccessibility, open: Permissions.openAccessibilitySettings)
                permissionRow("Input Monitoring", granted: inputMonitoring,
                              purpose: "Lets Act stop the moment you move the mouse or type. Swoop never records keys or positions.",
                              requested: Permissions.requestedInputMonitoring,
                              request: Permissions.requestInputMonitoring, open: Permissions.openInputMonitoringSettings)
                LabeledContent("Screen Recording") {
                    Text(screenRecording ? "Allowed" : "Not allowed · asked only when you start visual diagnostics or allow a window image for visual help.")
                }
                Button("Refresh") { refresh() }
                Text("macOS may ask you to quit and reopen Swoop after changing Input Monitoring or Screen Recording.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .id(requests)
            Section("Privacy") {
                Text("Swoop has no account, analytics, update checks or launch at login. Remote help is optional and off until you add a connection, test a model and choose it. Each session asks before the first request is sent, and every window image is shown for approval first. Audio never leaves this Mac.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            ExcludedAppsSection(store: exclusions)
            Section("About") {
                HStack {
                    if let license = Bundle.main.url(forResource: "LICENSE", withExtension: nil) {
                        Button("GNU AGPL v3.0 only") { NSWorkspace.shared.open(license) }
                            .buttonStyle(.link)
                    }
                    Spacer()
                    if let source = URL(string: "https://github.com/nickruigrok/swoop") {
                        Link("Source Code", destination: source)
                    }
                }
                Text("Swoop is free software distributed without warranty.")
                    .font(.caption).foregroundStyle(.secondary)
                LabeledContent("Version", value: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "—")
                LabeledContent("Core ABI", value: "\(CoreEngine.linkedABIVersion)")
                LabeledContent("Commands ABI", value: "\(CommandEngine.linkedABIVersion)")
            }
        }
        .formStyle(.grouped)
        .frame(minWidth: 520, minHeight: 480)
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in refresh() }
    }

    private func refresh() {
        screenRecording = Permissions.screenRecordingGranted
        accessibility = Permissions.accessibilityTrusted
        inputMonitoring = Permissions.inputMonitoringGranted
    }

    @ViewBuilder
    private func permissionRow(_ title: String, granted: Bool, purpose: String, requested: Bool,
                               request: @escaping () -> Void, open: @escaping () -> Void) -> some View {
        LabeledContent {
            if granted {
                Text("Allowed")
            } else if requested {
                Button("Open Settings") { open() }
            } else {
                Button("Allow…") {
                    request()
                    requests += 1
                }
            }
        } label: {
            Text(title)
            Text(purpose)
        }
    }
}

/// Voice status and the talk shortcut. Reads status only; the system asks for
/// access only after the user clicks Enable Voice.
private struct VoiceSettingsSection: View {
    @ObservedObject var pushToTalk: PushToTalkController
    @ObservedObject var shortcut: TalkShortcutService
    let showSwoopShortcut: TalkShortcutService

    var body: some View {
        Section("Voice") {
            LabeledContent("Status", value: statusText)
            VoiceCapabilityView(pushToTalk: pushToTalk)
            LabeledContent("Talk shortcut") {
                ShortcutRecorder(service: shortcut, other: showSwoopShortcut)
            }
            Text(VoiceText.shortcutStatus(shortcut.status))
                .font(.caption)
                .foregroundStyle(.secondary)
            if case .unavailable(let current, _) = shortcut.status {
                Button("Try Again") { try? shortcut.setShortcut(current) }
            }
        }
        .onAppear { pushToTalk.refreshCapability() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            pushToTalk.refreshCapability()
        }
    }

    private var statusText: String {
        switch pushToTalk.capability {
        case .available: "Ready · on this Mac only"
        case .permissionRequired: "Needs access"
        case .denied: "Access off"
        case .unsupported: "Not available on this Mac"
        case .temporarilyUnavailable: "Unavailable right now"
        }
    }
}

/// Apps Swoop never describes or shows to a remote provider, never reads
/// field contents from and never types into. Local Guide still works for them.
/// Only bundle identifiers are stored, in local preferences.
private struct ExcludedAppsSection: View {
    @ObservedObject var store: ExcludedApplicationsStore
    @State private var message: String?

    var body: some View {
        Section("Excluded apps") {
            Text("Swoop never sends anything about these apps to a remote provider, never reads their field contents and never types into them. Password managers, system sign-in windows and password fields are always excluded. Local Guide still works.")
                .font(.caption)
                .foregroundStyle(.secondary)
            if store.bundleIdentifiers.isEmpty {
                Text("No apps excluded.")
                    .foregroundStyle(.secondary)
            }
            ForEach(store.bundleIdentifiers, id: \.self) { identifier in
                LabeledContent {
                    Button("Remove") {
                        store.remove(identifier)
                        message = nil
                    }
                    .accessibilityLabel("Remove \(Self.name(identifier)) from excluded apps")
                } label: {
                    Text(Self.name(identifier))
                    Text(identifier)
                }
            }
            Button("Add App…") { choose() }
                .accessibilityHint("Choose an app Swoop should never describe, read or type into")
            if let message {
                Text(message)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    /// The macOS app picker. Only the chosen app's bundle identifier is kept.
    private func choose() {
        let panel = NSOpenPanel()
        panel.title = "Exclude an App"
        panel.prompt = "Exclude"
        panel.allowedContentTypes = [.application]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.directoryURL = URL(fileURLWithPath: "/Applications", isDirectory: true)
        guard panel.runModal() == .OK, let url = panel.url else { return }
        guard let identifier = Bundle(url: url)?.bundleIdentifier else {
            message = "That app has no bundle identifier, so it can't be excluded."
            return
        }
        message = switch store.add(identifier) {
        case .added: nil
        case .alreadyExcluded: "\(Self.name(identifier)) is already excluded."
        case .excludedByDefault: "\(Self.name(identifier)) is always excluded."
        case .invalid: "That app's bundle identifier isn't valid, so it can't be excluded."
        case .limitReached: "Remove an app before adding another."
        }
    }

    /// The installed app's name, looked up locally for display only.
    private static func name(_ identifier: String) -> String {
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: identifier) else { return identifier }
        return FileManager.default.displayName(atPath: url.path)
    }
}
