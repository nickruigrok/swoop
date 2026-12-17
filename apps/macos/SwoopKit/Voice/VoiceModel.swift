import Foundation

/// What started a push-to-talk recording. A recording is owned by the trigger
/// that started it: only that trigger's release finishes it.
public enum VoiceTrigger: Sendable, Equatable, Hashable {
    /// The panel's hold-to-talk button. Always offered while local speech works.
    case holdButton
    /// The user-configured talk shortcut (see ``TalkShortcutService``).
    case shortcut
    /// One turn of opt-in hands-free conversation (see
    /// ``VoiceConversationController``). Released by end-of-utterance
    /// detection instead of a physical key; never left "held" after its
    /// outcome, and preempted by a physical press of another trigger.
    case conversation
}

/// The permission a voice capability depends on.
public enum VoicePermission: Sendable, Equatable, Hashable {
    case microphone
    case speechRecognition
}

/// Why on-device recognition can never work with the current configuration.
public enum VoiceUnsupportedReason: Sendable, Equatable, Hashable {
    /// No recognizer exists for the configured locale.
    case localeUnsupported
    /// A recognizer exists but cannot run on this device; cloud recognition is never used.
    case onDeviceRecognitionUnsupported
}

/// Why voice is unavailable right now but may recover without user action in Swoop.
public enum VoiceTemporaryReason: Sendable, Equatable, Hashable {
    /// The recognizer reports itself unavailable (for example while assets download).
    case recognizerBusy
    /// No audio input device is present.
    case noInputDevice
    /// Capture is disabled in this process, such as under unit tests.
    case captureDisabled
}

/// Status of local voice input, using the plan's capability vocabulary.
/// Only ``available`` enables recording.
public enum VoiceCapability: Sendable, Equatable, Hashable {
    case available
    /// A permission has not been asked yet. Ask only from an explicit user action.
    case permissionRequired(VoicePermission)
    /// The user or a profile denied a permission. Swoop never asks again; the
    /// user can change it in System Settings.
    case denied(VoicePermission)
    case unsupported(VoiceUnsupportedReason)
    case temporarilyUnavailable(VoiceTemporaryReason)

    public var isAvailable: Bool { self == .available }
}

/// Why a recording ended without a transcript. Every failure discards the
/// incomplete command; typing remains available.
public enum VoiceFailure: Error, Sendable, Equatable, Hashable {
    /// Recording did not start because voice is not available.
    case unavailable(VoiceCapability)
    /// The audio engine or recognizer could not start.
    case startFailed
    /// The trigger was held past the recording limit (30 s by default).
    case recordingLimitReached
    /// More audio arrived than the bounded budget allows.
    case audioOverflow
    /// The input device disappeared or its configuration changed mid-recording.
    case audioInterrupted
    /// The recognizer finished without any words.
    case noSpeech
    /// The recognizer reported an error.
    case recognitionFailed
    /// No final result arrived within the finalization deadline after release.
    case finalizationTimedOut
}

/// Why a recording was cancelled on purpose.
public enum VoiceCancellation: Sendable, Equatable, Hashable {
    /// Escape or a Cancel control.
    case user
    /// Physical takeover, Stop, or loss of session scope.
    case interrupted
}

/// A finalized transcript, produced only after the owning trigger was released.
public struct FinalTranscript: Sendable, Equatable, Hashable {
    /// The recognizer's final text exactly as returned. The grammar decides
    /// what whitespace and case mean; nothing is truncated here.
    public let text: String
    public let trigger: VoiceTrigger
    /// Press to release.
    public let recordingNanoseconds: UInt64
    /// Release to final transcript (the plan's voice latency metric).
    public let releaseToFinalNanoseconds: UInt64

    public init(text: String, trigger: VoiceTrigger, recordingNanoseconds: UInt64, releaseToFinalNanoseconds: UInt64) {
        self.text = text
        self.trigger = trigger
        self.recordingNanoseconds = recordingNanoseconds
        self.releaseToFinalNanoseconds = releaseToFinalNanoseconds
    }
}

/// The single result of one press. Only ``transcript(_:)`` may be submitted
/// to the intent path. Partial text is never an outcome.
public enum VoiceOutcome: Sendable, Equatable, Hashable {
    case transcript(FinalTranscript)
    case cancelled(VoiceCancellation)
    case failed(VoiceFailure)
}

/// Where push-to-talk is in its lifecycle.
public enum PushToTalkPhase: Sendable, Equatable, Hashable {
    /// No microphone, recognizer or timer is active.
    case idle
    /// The trigger is held; audio is being captured and partials may update.
    case listening(VoiceTrigger)
    /// The trigger was released; waiting for the final transcript. The microphone is stopped.
    case finalizing(VoiceTrigger)

    public var isActive: Bool { self != .idle }

    /// True while audio input is open (for the microphone indicator).
    public var isCapturingAudio: Bool {
        if case .listening = self { return true }
        return false
    }
}

/// Tunables for push-to-talk. Defaults follow the plan.
public struct VoiceConfiguration: Sendable, Equatable {
    /// Recognition locale. v1 grammar is English.
    public var locale: Locale
    /// Hard cap on one recording. Exceeding it discards the command.
    public var recordingLimitNanoseconds: UInt64
    /// How long to wait for a final result after release.
    public var finalizationTimeoutNanoseconds: UInt64
    /// Optional phrases that bias recognition toward command words.
    /// Defaults to ``commandWords``.
    public var contextualStrings: [String]

    public init(
        locale: Locale = Locale(identifier: "en-US"),
        recordingLimitNanoseconds: UInt64 = 30_000_000_000,
        finalizationTimeoutNanoseconds: UInt64 = 5_000_000_000,
        contextualStrings: [String] = VoiceConfiguration.commandWords
    ) {
        self.locale = locale
        self.recordingLimitNanoseconds = recordingLimitNanoseconds
        self.finalizationTimeoutNanoseconds = finalizationTimeoutNanoseconds
        self.contextualStrings = contextualStrings
    }

    public static let `default` = VoiceConfiguration()

    /// Words of the v1 command grammar (`find … and type`, `type`, `click`,
    /// `show me the search field`, `focus search`, `scroll up/down`, `find the
    /// settings icon`). Only grammar words: biasing toward anything else
    /// makes misrecognition into a non-command more likely.
    public static let commandWords = ["scroll", "type", "find", "focus", "click", "search", "settings", "show"]
}
