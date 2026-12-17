import SwiftUI
import SwoopKit

/// Settings: capability status (checked without prompting) and the current
/// defaults. Features that are not built yet are shown as unavailable.
struct SettingsView: View {
    @State private var screenRecording = Permissions.screenRecordingGranted
    @State private var accessibility = Permissions.accessibilityTrusted

    var body: some View {
        Form {
            Section("Behavior") {
                LabeledContent("Default mode", value: "Guide")
                LabeledContent("Act mode", value: "Not available yet")
                LabeledContent("Remote assistance", value: "Off · not available in this build")
                LabeledContent("Talk shortcut", value: "Unassigned · voice not available yet")
            }
            Section("Permissions") {
                LabeledContent("Screen Recording", value: screenRecording ? "Allowed" : "Not allowed · requested only when you start visual diagnostics")
                LabeledContent("Accessibility", value: accessibility ? "Allowed" : "Not allowed · needed from the Guide milestone")
                LabeledContent("Microphone", value: "Not used")
                Button("Refresh") {
                    screenRecording = Permissions.screenRecordingGranted
                    accessibility = Permissions.accessibilityTrusted
                }
            }
            Section("Privacy") {
                Text("Swoop has no account, analytics, update checks or launch at login. Nothing is sent over the network in this build.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Section("About") {
                LabeledContent("Version", value: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "—")
                LabeledContent("Core ABI", value: "\(CoreEngine.linkedABIVersion)")
            }
        }
        .formStyle(.grouped)
        .frame(minWidth: 480, minHeight: 400)
    }
}
