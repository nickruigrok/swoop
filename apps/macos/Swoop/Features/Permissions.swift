import AppKit
import ApplicationServices
import CoreGraphics
import SwoopKit

/// Permission checks that never prompt, plus the explicit requests the user
/// can trigger after Swoop explained why. No request is ever made at launch
/// or retried automatically; each request runs at most once per launch and
/// later clicks open the matching privacy pane instead.
@MainActor
enum Permissions {
    /// Screen Recording access, checked without prompting.
    static var screenRecordingGranted: Bool { CGPreflightScreenCaptureAccess() }

    /// Accessibility trust, checked without prompting. Needed for Guide and Act.
    static var accessibilityTrusted: Bool { AXIsProcessTrusted() }

    /// Input Monitoring, checked without prompting. Needed for takeover in Act.
    static var inputMonitoringGranted: Bool { CGPreflightListenEventAccess() }

    private(set) static var requestedAccessibility = false
    private(set) static var requestedInputMonitoring = false

    /// Shows the system Screen Recording request once. macOS may require the
    /// app to be reopened before access takes effect.
    @discardableResult
    static func requestScreenRecording() -> Bool {
        CGRequestScreenCaptureAccess()
    }

    /// Shows the system Accessibility request once per launch, then opens the pane.
    static func requestAccessibility() {
        guard !requestedAccessibility else { return openAccessibilitySettings() }
        requestedAccessibility = true
        let options = ["AXTrustedCheckOptionPrompt": true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(options)
    }

    /// Shows the system Input Monitoring request once per launch, then opens the pane.
    static func requestInputMonitoring() {
        guard !requestedInputMonitoring else { return openInputMonitoringSettings() }
        requestedInputMonitoring = true
        _ = CGRequestListenEventAccess()
    }

    static func openScreenRecordingSettings() {
        openPrivacyPane("Privacy_ScreenCapture")
    }

    static func openAccessibilitySettings() {
        openPrivacyPane("Privacy_Accessibility")
    }

    static func openInputMonitoringSettings() {
        openPrivacyPane("Privacy_ListenEvent")
    }

    /// Opens the pane where a denied voice permission can be turned back on.
    /// Swoop never prompts again after a denial.
    static func openVoiceSettings(_ permission: VoicePermission) {
        openPrivacyPane(permission == .microphone ? "Privacy_Microphone" : "Privacy_SpeechRecognition")
    }

    private static func openPrivacyPane(_ anchor: String) {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(anchor)") {
            NSWorkspace.shared.open(url)
        }
    }

    /// The panel's permission actions, each bound to an explicit click.
    static var sessionActions: SessionPermissionActions {
        SessionPermissionActions(
            requestAccessibility: { requestAccessibility() },
            requestInputMonitoring: { requestInputMonitoring() },
            openAccessibilitySettings: { openAccessibilitySettings() },
            openInputMonitoringSettings: { openInputMonitoringSettings() },
            openScreenRecordingSettings: { openScreenRecordingSettings() },
            requestedAccessibility: requestedAccessibility,
            requestedInputMonitoring: requestedInputMonitoring)
    }
}
