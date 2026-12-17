import CoreGraphics
import SwoopKit

/// A move of the session to another window that the user started from the
/// session panel. Nothing moves until the user confirms a window: the current
/// session keeps its window until then, and Cancel leaves it untouched.
///
/// Confirming ends the current session (its work, approvals, consent and
/// scope) and starts a separate session on the new window in Guide. The
/// unsent request goes along only when the user turns that on, as editable
/// text that is never sent on its own.
struct TargetHandoff: Equatable {
    /// The window the current session works with.
    let currentWindow: CGWindowID
    let currentName: String
    /// Off until the user turns it on.
    var carriesDraft = false
    /// The request to carry, editable before confirming. Starts as the
    /// session's unsent request.
    var draft: String
    let hasDraft: Bool

    init(current: WindowDescriptor, draft: String) {
        currentWindow = current.windowNumber
        currentName = current.displayName
        self.draft = draft
        hasDraft = !draft.allSatisfy(\.isWhitespace)
    }

    /// The session already works with this window.
    func isCurrent(_ window: WindowDescriptor) -> Bool {
        window.windowNumber == currentWindow
    }

    /// Only another window can be chosen.
    func canSelect(_ window: WindowDescriptor) -> Bool {
        !isCurrent(window)
    }

    /// The text the new session starts with: only when the user chose to
    /// bring it and it is not blank.
    var carriedDraft: String {
        carriesDraft && hasDraft && !draft.allSatisfy(\.isWhitespace) ? draft : ""
    }

    /// What the new session shows about the previous window: that the user
    /// took over, that the last action may have taken effect, and why the
    /// previous session ended. Nil when there is nothing to say.
    ///
    /// - Parameters:
    ///   - status: the previous session's last status, read before it ended.
    ///   - endNotice: the message the previous session ended with, if any.
    static func notice(previous name: String, status: CommandStatus?, endNotice: String?) -> String? {
        var parts: [String] = []
        if let endNotice, !endNotice.allSatisfy(\.isWhitespace) {
            parts.append(endNotice)
        }
        if let status, status.state == .interrupted, status.reason == .interrupted {
            let takeover = status.message
            if !parts.contains(where: { $0.contains(takeover) }) { parts.insert(takeover, at: 0) }
        }
        if status?.effectUncertain == true,
           !parts.contains(where: { $0.contains(CommandStatus.uncertainActionNotice) }) {
            parts.append(CommandStatus.uncertainActionNotice)
        }
        guard !parts.isEmpty else { return nil }
        return "Previous window (\(name)): " + parts.joined(separator: " ")
    }
}
