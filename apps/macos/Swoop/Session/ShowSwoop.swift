import Darwin
import SwoopKit

/// What the optional Show Swoop shortcut brings forward.
enum ShowSwoopRoute: Equatable {
    /// The open window picker, unchanged, including a switch in progress.
    case picker
    /// The open session's panel.
    case session
    /// Nothing is open: list windows to choose one, as Start does.
    case chooseWindow

    init(pickerVisible: Bool, sessionOpen: Bool) {
        self = pickerVisible ? .picker : sessionOpen ? .session : .chooseWindow
    }
}

/// Where the Show Swoop shortcut was pressed, read when it fires, before
/// Swoop activates. The window server delivers the shortcut to Swoop, so
/// input observation exempts it as if it were typed in the panel.
enum ShowSwoopOrigin: Equatable {
    /// One of Swoop's own windows was active: exempt, like any key in the panel.
    case swoop
    /// Another app was active: an ordinary key press there, for takeover and hands-free.
    case otherApplication

    /// Exempt only while Swoop is both active and frontmost. Anything else,
    /// including an unknown frontmost app, counts as another app's key press.
    init(swoopIsActive: Bool, frontmostProcess: pid_t?, ownProcess: pid_t) {
        self = swoopIsActive && frontmostProcess == ownProcess ? .swoop : .otherApplication
    }
}

/// User-facing Show Swoop shortcut text.
enum ShowSwoopText {
    static func status(_ status: TalkShortcutStatus) -> String {
        switch status {
        case .unassigned:
            "Off. Choose a shortcut to bring back the open session or choose a window from any app."
        case .inactive:
            "Off while you choose a shortcut."
        case .active(let shortcut):
            "Press \(shortcut.displayString) in any app to bring back the open session or choose a window. It never turns on the microphone."
        case .unavailable(let shortcut, .alreadyTaken):
            "\(shortcut.displayString) is used by another app. Choose another shortcut or try again."
        case .unavailable(let shortcut, .failed):
            "\(shortcut.displayString) couldn't be turned on. Choose another shortcut or try again."
        }
    }
}
