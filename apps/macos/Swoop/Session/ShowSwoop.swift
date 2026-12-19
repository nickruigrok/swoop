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
