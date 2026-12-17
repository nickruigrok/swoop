import ApplicationServices
import CoreGraphics

/// Permission and session state, read with preflight calls only. None of
/// these calls shows a prompt or adds an entry to System Settings.
///
/// macOS attributes the permissions of a command-line tool to its
/// responsible process: the terminal (or IDE) that started the script.
struct PermissionState: Equatable, Sendable {
    var accessibility: Bool
    var inputMonitoring: Bool
    var screenRecording: Bool

    static func preflight() -> Self {
        Self(
            accessibility: AXIsProcessTrusted(),
            inputMonitoring: CGPreflightListenEventAccess(),
            screenRecording: CGPreflightScreenCaptureAccess()
        )
    }

    var summary: String {
        func state(_ granted: Bool) -> String { granted ? "granted" : "missing" }
        return "accessibility \(state(accessibility)), input monitoring \(state(inputMonitoring)), screen recording \(state(screenRecording))"
    }

    static func missing(_ permission: String) -> String {
        "\(permission) is not granted to the responsible process (the terminal running this). Nothing was requested; grant it in System Settings › Privacy & Security to run this check"
    }
}

/// Live checks need an unlocked console session with a window server.
enum ConsoleSession: Equatable, Sendable {
    case ready
    case noWindowServer
    case notOnConsole
    case locked

    static func current() -> Self {
        guard let info = CGSessionCopyCurrentDictionary() as? [String: Any] else { return .noWindowServer }
        guard (info[kCGSessionOnConsoleKey as String] as? Bool) == true else { return .notOnConsole }
        if (info["CGSSessionScreenIsLocked"] as? Bool) == true { return .locked }
        return .ready
    }

    var refusal: String? {
        switch self {
        case .ready: nil
        case .noWindowServer: "no window server session (SSH or headless CI)"
        case .notOnConsole: "this login session is not on the console"
        case .locked: "the screen is locked"
        }
    }
}
