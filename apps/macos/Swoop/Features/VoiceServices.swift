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
///
/// Hands-free conversation is off for every new session and turns on only
/// from the panel's explicit Start Hands-Free action. Detaching stops it.
@MainActor
final class VoiceServices {
    let pushToTalk: PushToTalkController
    let shortcut: TalkShortcutService
    let conversation: VoiceConversationController
    private weak var owner: SessionModel?
    private var cancellables: Set<AnyCancellable> = []

    static func live() -> VoiceServices {
        let pushToTalk = PushToTalkController(engine: SystemSpeechEngine())
        return VoiceServices(
            pushToTalk: pushToTalk,
            shortcut: TalkShortcutService(registrar: CarbonHotKeyRegistrar.shared, store: UserDefaultsTalkShortcutStore()),
            conversation: VoiceConversationController(pushToTalk: pushToTalk, readback: SystemSpeechReadback())
        )
    }

    init(pushToTalk: PushToTalkController, shortcut: TalkShortcutService, conversation: VoiceConversationController? = nil) {
        self.pushToTalk = pushToTalk
        self.shortcut = shortcut
        self.conversation = conversation ?? VoiceConversationController(pushToTalk: pushToTalk)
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
        conversation.reset()
        updateRegistration(pushToTalk.beginSession())
    }

    /// Stop, session end, lock, sleep or loss of scope. Key-up and mouse-up
    /// may never arrive, so held triggers are forgotten. Nothing is submitted,
    /// and no earlier outcome is kept for the next session, even when idle.
    func detach(_ session: SessionModel) {
        guard owner === session else { return }
        owner = nil
        // Closes the microphone and stops reading aloud before push to talk detaches.
        conversation.reset()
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
            "Voice needs Microphone and Speech Recognition access. Swoop listens only while you hold the talk button or shortcut, or while you have hands-free on, and recognizes speech on this Mac."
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

    static func conversationPhase(_ phase: VoiceConversationPhase) -> String {
        switch phase {
        case .off: "Hands-free is off."
        case .listening: "Listening, even in other apps. Pause to finish your request."
        case .finishing: "Finishing…"
        case .waiting: "Working on it. The microphone is off."
        case .awaitingApproval: "Waiting for your approval. Approve or reject here; speech can't approve. The microphone is off."
        case .speaking: "Reading the response aloud. The microphone is off."
        }
    }

    /// Shown with the hands-free control while typing outside Swoop's panel
    /// can't be observed (Input Monitoring off or not running).
    static let handsFreeTypingUnwatched =
        "Without Input Monitoring, Swoop can't tell when you type in other apps, so hands-free keeps listening there. Choose Stop Hands-Free when you're done."

    /// Why hands-free ended, or nil when there is nothing worth saying.
    static func conversationEnd(_ end: VoiceConversationEnd) -> String? {
        switch end {
        case .user, .sessionEnded: nil
        case .typed: "Hands-free stopped because you typed. A spoken request it hadn't handed over yet was discarded."
        case .pushToTalk: "Hands-free stopped because you used push to talk."
        case .noSpeech: "Hands-free stopped because nothing was heard."
        case .failed(let failure): "Hands-free stopped. \(VoiceText.failure(failure))"
        case .interrupted: "Hands-free stopped because the request was interrupted."
        case .unavailable(let capability): "Hands-free stopped. \(VoiceText.capability(capability))"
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
