import AppKit
import os
import SwoopKit

/// Which key events are not a takeover. Nothing else is
/// exempt: every other key press cancels, including one typed while the talk
/// shortcut is still held after its recording failed or was cancelled.
///
/// * Key releases (`keyUp`, and a modifier being let go): a release never
///   starts an interaction. Its press either came before Swoop armed (the
///   Return that submitted a typed request, the talk shortcut's modifiers
///   lifted after a spoken one) or already cancelled.
/// * The registered talk shortcut's own key-down (its press and
///   auto-repeat), while it is registered: the talk shortcut lifecycle never
///   interrupts. ``matches(_:modifiers:)`` is the event tap's key filter.
/// * Letting go of Fn, only while the registered shortcut is a function key
///   (typed with Fn held on many keyboards): the event tap then reports it as
///   a release. Fn going down is never exempt. Fn is otherwise an ordinary key.
///
/// `matches` and `isExempt` run on the input observer's thread; the shortcut
/// is set on the main actor. Nothing but the registered shortcut is kept.
final class TalkShortcutExemption: Sendable {
    private let shortcut = OSAllocatedUnfairLock<TalkShortcut?>(initialState: nil)

    init() {}

    /// The registered shortcut, or nil while none is registered.
    func setShortcut(_ value: TalkShortcut?) { shortcut.withLock { $0 = value } }

    /// The event tap's key filter: the registered combination exactly, or
    /// Fn (going down or let go) while the registered shortcut is a function key.
    @Sendable func matches(_ keyCode: UInt16, modifiers: TalkShortcut.Modifiers) -> Bool {
        shortcut.withLock { shortcut in
            guard let shortcut else { return false }
            if keyCode == EventTapInputSource.fnKeyCode { return shortcut.isFunctionKey }
            return shortcut.keyCode == keyCode && shortcut.modifiers == modifiers
        }
    }

    /// Pointer input always counts.
    @Sendable func isExempt(_ input: ObservedInput) -> Bool {
        input.kind == .key && (input.isRelease || input.matchesKeyFilter && shortcut.withLock { $0 != nil })
    }
}

/// Gives keyboard focus back to the selected window's application before an
/// approved step runs. Swoop's panel borrowed focus
/// for the click; insertion requires the target application to be frontmost.
enum FocusHandBack {
    /// Activates `processID` and waits up to `timeout` for it to become
    /// frontmost. Returns false if it is gone or did not come forward.
    @MainActor
    static func activate(_ processID: pid_t, timeout: Duration = .seconds(1)) async -> Bool {
        guard let application = NSRunningApplication(processIdentifier: processID), !application.isTerminated else { return false }
        if NSWorkspace.shared.frontmostApplication?.processIdentifier == processID { return true }
        NSApp.yieldActivation(to: application)
        application.activate()
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if NSWorkspace.shared.frontmostApplication?.processIdentifier == processID { return true }
            try? await Task.sleep(for: .milliseconds(15))
        }
        return NSWorkspace.shared.frontmostApplication?.processIdentifier == processID
    }
}
