import AppKit
import Combine
import SwoopKit

/// The app's one push-to-talk controller and talk shortcut, lent to at most
/// one session at a time.
///
/// Creating it prompts for nothing and opens nothing. The talk shortcut is
/// registered only while a session owns voice and voice is available, and
/// the engine observes device changes only while a session owns voice, so an
/// idle Swoop holds no global key and no device observer. Detaching cancels
/// any recording, forgets held triggers, clears the last outcome (including a
/// retained transcript), stops device observation and unregisters the shortcut.
@MainActor
final class VoiceServices {
    let pushToTalk: PushToTalkController
    let shortcut: TalkShortcutService
    private weak var owner: SessionModel?
    private var cancellables: Set<AnyCancellable> = []

    static func live() -> VoiceServices {
        VoiceServices(
            pushToTalk: PushToTalkController(engine: SystemSpeechEngine()),
            shortcut: TalkShortcutService(registrar: CarbonHotKeyRegistrar.shared, store: UserDefaultsTalkShortcutStore())
        )
    }

    init(pushToTalk: PushToTalkController, shortcut: TalkShortcutService) {
        self.pushToTalk = pushToTalk
        self.shortcut = shortcut
        pushToTalk.bind(to: shortcut)
        pushToTalk.onOutcome = { [weak self] outcome in self?.owner?.receive(outcome) }
        // `$capability` publishes before the property changes, so use the value.
        pushToTalk.$capability
            .removeDuplicates()
            .sink { [weak self] capability in self?.updateRegistration(capability) }
            .store(in: &cancellables)
        // Mouse-up never arrives if Swoop deactivates mid-press. A hold that
        // was already released keeps finalizing.
        NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)
            .sink { [weak self] _ in MainActor.assumeIsolated { self?.pushToTalk.abandon(.holdButton) } }
            .store(in: &cancellables)
    }

    /// Gives voice to `session`, taking it from any previous owner.
    func attach(_ session: SessionModel) {
        if let owner, owner !== session { detach(owner) }
        owner = session
        updateRegistration(pushToTalk.beginSession())
    }

    /// Stop, session end, lock, sleep or loss of scope. Key-up and mouse-up
    /// may never arrive, so held triggers are forgotten. Nothing is submitted,
    /// and no earlier outcome is kept for the next session, even when idle.
    func detach(_ session: SessionModel) {
        guard owner === session else { return }
        owner = nil
        pushToTalk.endSession()
        shortcut.deactivate()
    }

    private func updateRegistration(_ capability: VoiceCapability) {
        if owner != nil, capability.isAvailable {
            shortcut.activate()
        } else {
            shortcut.deactivate()
        }
    }
}

/// User-facing voice text. Short, specific and never alarming.
enum VoiceText {
    static func capability(_ capability: VoiceCapability) -> String {
        switch capability {
        case .available:
            "Hold the talk button or shortcut and speak. Speech is recognized on this Mac and audio is never sent anywhere."
        case .permissionRequired:
            "Voice needs Microphone and Speech Recognition access. Swoop listens only while you hold the talk button or shortcut, and recognizes speech on this Mac."
        case .denied(.microphone):
            "Microphone access is off for Swoop. You can type your request, or turn access on in System Settings."
        case .denied(.speechRecognition):
            "Speech Recognition access is off for Swoop. You can type your request, or turn access on in System Settings."
        case .unsupported:
            "On-device speech isn't available for English on this Mac. Type your request."
        case .temporarilyUnavailable(.noInputDevice):
            "No microphone is connected. Type your request, or connect one."
        case .temporarilyUnavailable(.recognizerBusy):
            "Speech recognition isn't ready yet. Type your request, or try again shortly."
        case .temporarilyUnavailable(.captureDisabled):
            "Voice capture is disabled in this process."
        }
    }

    static func failure(_ failure: VoiceFailure) -> String {
        switch failure {
        case .unavailable(let current): capability(current)
        case .recordingLimitReached: "Recording stopped at 30 seconds. Try a shorter request or type it."
        case .noSpeech: "Didn't hear anything."
        case .audioOverflow, .audioInterrupted: "Audio was interrupted. Request discarded."
        case .recognitionFailed, .startFailed, .finalizationTimedOut: "Couldn't recognize speech. Type your request instead."
        }
    }

    static func cancelKeyUnavailable(_ combination: TalkShortcut) -> String {
        if combination.cancelCombinationIsReserved {
            return "\(combination.displayString) is reserved by macOS, so Escape can't cancel from other apps. Use Cancel here."
        }
        return "\(combination.displayString) is used by another app, so Escape can't cancel from other apps. Use Cancel here."
    }

    static func shortcutStatus(_ status: TalkShortcutStatus) -> String {
        switch status {
        case .unassigned:
            "No shortcut. The panel's hold-to-talk button always works."
        case .inactive(let shortcut):
            "Hold \(shortcut.displayString) to talk while a session is open and voice is ready."
        case .active(let shortcut):
            "Active. Hold \(shortcut.displayString) to talk. While holding, press Escape to cancel."
        case .unavailable(let shortcut, .alreadyTaken):
            "\(shortcut.displayString) is used by another app. Choose another; the hold button still works."
        case .unavailable(let shortcut, .failed):
            "\(shortcut.displayString) couldn't be turned on. Choose another; the hold button still works."
        }
    }
}
