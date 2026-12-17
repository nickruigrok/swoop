import Combine

/// Pointer, Space and VoiceOver input for the panel's hold-to-talk button,
/// turned into ``PushToTalkController`` presses for ``VoiceTrigger/holdButton``.
///
/// - Pointer and Space are physical holds: the first down presses, the last
///   up releases. Repeats (drag updates, key repeat) are ignored.
/// - Held flags follow the controller: if it forgot the hold (``PushToTalkController/abandon(_:)``
///   on app deactivation, ``PushToTalkController/resetTriggers()``), the
///   next down is a new press instead of being ignored as a repeat.
/// - Losing focus while Space is held abandons the press, because Space's
///   key-up will go to another view and the microphone must not stay open.
/// - VoiceOver start and stop are not physical holds. Start always starts
///   when nothing is recording, even after a cancel, failure or limit left
///   the trigger marked as held, because no release will ever follow it.
///
/// The SwiftUI view owns one instance and forwards events to it.
@MainActor
public final class HoldToTalkInput: ObservableObject {
    public let controller: PushToTalkController
    public private(set) var pointerHeld = false
    public private(set) var keyHeld = false

    public init(controller: PushToTalkController) {
        self.controller = controller
    }

    /// Mouse down or any drag update. Presses once per hold.
    public func pointerDown() {
        forgetStaleHold()
        guard !pointerHeld else { return }
        pointerHeld = true
        if !keyHeld { controller.press(.holdButton) }
    }

    /// Mouse up, anywhere.
    public func pointerUp() {
        guard pointerHeld else { return }
        pointerHeld = false
        if !keyHeld { controller.release(.holdButton) }
    }

    /// Space down while the button is focused (repeats are ignored).
    public func keyDown() {
        forgetStaleHold()
        guard !keyHeld else { return }
        keyHeld = true
        if !pointerHeld { controller.press(.holdButton) }
    }

    /// Space up while the button is focused.
    public func keyUp() {
        guard keyHeld else { return }
        keyHeld = false
        if !pointerHeld { controller.release(.holdButton) }
    }

    /// The button lost keyboard focus. A held Space's key-up will not arrive here.
    public func focusLost() {
        guard keyHeld else { return }
        keyHeld = false
        if !pointerHeld { controller.abandon(.holdButton) }
    }

    /// Mouse-up and key-up can no longer arrive: the app resigned active, or
    /// the button disappeared. Discards a held press.
    public func inputLost() {
        pointerHeld = false
        keyHeld = false
        controller.abandon(.holdButton)
    }

    /// VoiceOver "Start talking" (or the default action while not listening).
    public func accessibilityStart() {
        guard !controller.phase.isActive else { return }
        // Not a physical hold: forget a hold left by an earlier outcome.
        controller.abandon(.holdButton)
        if !controller.press(.holdButton) {
            // Refused (voice unavailable). No release will follow.
            controller.abandon(.holdButton)
        }
    }

    /// VoiceOver "Stop talking" (or the default action while listening).
    public func accessibilityStop() {
        controller.release(.holdButton)
    }

    /// VoiceOver default action.
    public func accessibilityToggle() {
        if controller.phase == .listening(.holdButton) {
            accessibilityStop()
        } else {
            accessibilityStart()
        }
    }

    /// Call when the controller's phase changes; drops flags it no longer backs.
    public func phaseChanged() {
        forgetStaleHold()
    }

    private func forgetStaleHold() {
        guard pointerHeld || keyHeld, !controller.isHolding(.holdButton) else { return }
        pointerHeld = false
        keyHeld = false
    }
}
