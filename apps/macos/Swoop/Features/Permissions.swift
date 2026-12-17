import AppKit
import ApplicationServices
import CoreGraphics

/// Permission checks that never prompt, plus the single explicit request the
/// user can trigger for visual diagnostics. No request is ever made at launch
/// or retried automatically.
enum Permissions {
    /// Screen Recording access, checked without prompting.
    static var screenRecordingGranted: Bool { CGPreflightScreenCaptureAccess() }

    /// Accessibility trust, checked without prompting. Needed from milestone M2.
    static var accessibilityTrusted: Bool { AXIsProcessTrusted() }

    /// Shows the system Screen Recording request once. macOS may require the
    /// app to be reopened before access takes effect.
    @discardableResult
    static func requestScreenRecording() -> Bool {
        CGRequestScreenCaptureAccess()
    }

    static func openScreenRecordingSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
            NSWorkspace.shared.open(url)
        }
    }
}
