import Foundation
import Combine

/// Push-to-talk state machine shared by the panel hold button and the talk shortcut.
///
/// - Press opens the microphone (never a permission prompt). Release stops
///   audio and waits for the final transcript. Exactly one ``VoiceOutcome``
///   is reported per press that started a recording, and one for a press
///   that was refused because voice is unavailable.
/// - The engine is started from a task queued by the press. That task checks
///   that the press still owns the recording and has not been released
///   before it asks the engine to start, so a press followed synchronously by
///   cancel or release never opens the microphone. A release before the
///   engine's start returned (queued, or still starting on a busy audio
///   worker) reports `.failed(.noSpeech)` at once and cancels the start, so
///   a pending device start never opens the microphone and a late handle is
///   closed without producing a transcript.
/// - The engine is given the time left before the recording limit
///   (`recordingLimitNanoseconds` in the configuration passed to
///   `startCapture`), so it can enforce the cap without the main actor.
/// - If the capability stops being available during a press (including
///   while finalizing), the recording is discarded as
///   `.failed(.unavailable(_))`; a late final is never submitted.
/// - ``partialTranscript`` is ephemeral display text. It is cleared on every
///   outcome and is never reported as an outcome.
/// - A final result is accepted only after the owning trigger is released.
///   A final that arrives while the trigger is still held is kept until release.
/// - Holding until the recording limit, audio overflow or loss, recognizer
///   errors and a missing final within the finalization deadline discard the
///   command. Deadlines are enforced by timers and also by comparing the
///   monotonic clock on every event, release and start completion, so a late
///   timer can never let a result through. Reaching a deadline exactly counts
///   as reaching it.
/// - Events from a recording that already ended are ignored, so a late final
///   can never reach a newer press.
/// - A hands-free ``VoiceTrigger/conversation`` turn is released by
///   ``VoiceConversationController`` rather than a key. A physical press of
///   another trigger takes the microphone from it: the turn is discarded as
///   `.cancelled(.interrupted)` and the press starts normally. The
///   conversation trigger is never remembered as held.
///
/// The controller is idle (no microphone, recognizer or timer) except between
/// a press and its outcome. Call ``cancel(_:)`` before discarding it.
@MainActor
public final class PushToTalkController: ObservableObject {
    /// Where the current press is. Drives the microphone indicator.
    @Published public private(set) var phase: PushToTalkPhase = .idle
    /// Latest partial text for display while listening or finalizing. Never submit it.
    @Published public private(set) var partialTranscript: String = ""
    /// Last capability seen, refreshed on every press and by ``refreshCapability()``.
    @Published public private(set) var capability: VoiceCapability
    /// True while ``enableVoice()`` is showing system prompts.
    @Published public private(set) var isRequestingAuthorization = false
    /// The most recent outcome, for status display.
    @Published public private(set) var lastOutcome: VoiceOutcome?

    /// Called once per outcome on the main actor. Submit only `.transcript`.
    public var onOutcome: (@MainActor (VoiceOutcome) -> Void)?

    public let configuration: VoiceConfiguration
    private let engine: any SpeechCaptureEngine
    private let scheduler: any VoiceScheduler
    private var recording: Recording?
    private var nextRecordingID: UInt64 = 0
    /// Triggers still physically held whose press already produced an outcome.
    /// Their repeated presses are ignored until they are released.
    ///
    /// Always updated **before** anything is published or reported, because
    /// a subscriber may synchronously unregister the trigger (and call
    /// ``abandon(_:)``) in response, and that must win.
    private var spentTriggers: Set<VoiceTrigger> = []
    /// The asynchronous start of the current recording (awaited by tests).
    private(set) var startTask: Task<Void, Never>?
    /// Called whenever a recording starts or ends, before anything is
    /// published or reported. ``bind(to:)`` uses it to register Escape only
    /// while the talk shortcut owns a recording.
    var recordingDidChange: (@MainActor () -> Void)?
    /// Hands-free conversation hooks (set by ``VoiceConversationController``).
    /// Called after the controller's own state is updated, only for
    /// recordings started by ``VoiceTrigger/conversation``.
    var conversationSpeech: (@MainActor (_ text: String, _ isFinal: Bool) -> Void)?
    /// Called after ``onOutcome`` for every outcome of a conversation turn,
    /// with the physical trigger that took the microphone, if one did.
    var conversationOutcome: (@MainActor (_ outcome: VoiceOutcome, _ preemptedBy: VoiceTrigger?) -> Void)?
    /// The physical trigger currently taking the microphone from a conversation turn.
    private var preemptingTrigger: VoiceTrigger?

    private enum StartState {
        /// The start task has not asked the engine yet. Ending now opens nothing.
        case queued
        /// `startCapture` is in flight. A late handle is closed when it arrives.
        case starting
        case started
    }

    private final class Recording {
        let id: UInt64
        let trigger: VoiceTrigger
        let startedAt: UInt64
        var startState = StartState.queued
        var startTask: Task<Void, Never>?
        var handle: (any SpeechCaptureHandle)?
        var releasedAt: UInt64?
        var heldFinal: String?
        var limitWork: (any VoiceScheduledWork)?
        var finalizeWork: (any VoiceScheduledWork)?

        init(id: UInt64, trigger: VoiceTrigger, startedAt: UInt64) {
            self.id = id
            self.trigger = trigger
            self.startedAt = startedAt
        }
    }

    public init(
        engine: any SpeechCaptureEngine,
        scheduler: any VoiceScheduler = TaskVoiceScheduler(),
        configuration: VoiceConfiguration = .default
    ) {
        self.engine = engine
        self.scheduler = scheduler
        self.configuration = configuration
        // Status queries never prompt.
        self.capability = engine.capability(for: configuration)
        engine.capabilityDidChange = { [weak self] in self?.refreshCapability() }
    }

    // MARK: Capability

    /// Re-reads the capability without prompting (for example when Settings
    /// appears, or the engine reports a change). If voice is no longer
    /// available, an active recording (listening or finalizing) is discarded
    /// as `.failed(.unavailable(_))` before the new capability is published.
    @discardableResult
    public func refreshCapability() -> VoiceCapability {
        let current = engine.capability(for: configuration)
        if !current.isAvailable, recording != nil {
            // Ended first, so the trigger is marked held before a capability
            // subscriber can react (and possibly unregister it).
            end(.failed(.unavailable(current)))
        }
        capability = current
        return capability
    }

    /// Asks for microphone and speech recognition access. Call only from an
    /// explicit user action such as "Enable voice", after explaining why.
    /// Prompts only for permissions never asked before; a denial is returned
    /// as is and never re-prompted. Concurrent calls do not stack prompts.
    @discardableResult
    public func enableVoice() async -> VoiceCapability {
        guard !isRequestingAuthorization else { return refreshCapability() }
        let current = engine.capability(for: configuration)
        guard case .permissionRequired = current else {
            capability = current
            return current
        }
        isRequestingAuthorization = true
        defer { isRequestingAuthorization = false }
        capability = await engine.requestAuthorization(for: configuration)
        return capability
    }

    // MARK: Triggers

    /// Starts listening for `trigger`. Returns false when ignored (another
    /// press owns the recording, a repeat of a held trigger) or refused
    /// (voice unavailable, reported as `.failed(.unavailable)`).
    @discardableResult
    public func press(_ trigger: VoiceTrigger) -> Bool {
        if let current = recording, current.trigger == .conversation, trigger != .conversation,
           !spentTriggers.contains(trigger) {
            // A physical press always wins over a hands-free turn.
            preemptingTrigger = trigger
            end(.cancelled(.interrupted))
            preemptingTrigger = nil
        }
        guard recording == nil, !spentTriggers.contains(trigger) else { return false }
        let current = engine.capability(for: configuration)
        guard current.isAvailable else {
            // Held before publishing: if a capability subscriber unregisters
            // this trigger synchronously, its `abandon` clears it again.
            if trigger != .conversation { spentTriggers.insert(trigger) }
            capability = current
            report(.failed(.unavailable(current)), trigger: trigger)
            return false
        }
        capability = current
        // Publishing may have re-entered the controller.
        guard recording == nil, !spentTriggers.contains(trigger) else { return false }

        nextRecordingID &+= 1
        let recording = Recording(id: nextRecordingID, trigger: trigger, startedAt: scheduler.now)
        self.recording = recording
        partialTranscript = ""
        phase = .listening(trigger)
        let id = recording.id
        recording.limitWork = scheduler.schedule(afterNanoseconds: configuration.recordingLimitNanoseconds) { [weak self] in
            self?.fail(id, .recordingLimitReached)
        }
        let task = Task { [weak self] in
            guard let self else { return }
            await self.start(recording)
        }
        recording.startTask = task
        startTask = task
        recordingDidChange?()
        return true
    }

    /// Ends the press for `trigger`. Ignored unless that trigger owns the
    /// current recording or is still held after its outcome.
    public func release(_ trigger: VoiceTrigger) {
        if spentTriggers.remove(trigger) != nil { return }
        guard let recording, recording.trigger == trigger, recording.releasedAt == nil else { return }
        let now = scheduler.now
        recording.releasedAt = now
        recording.limitWork?.cancel()
        recording.limitWork = nil
        recordingDidChange?()
        // The limit timer may be late: a release at or after the limit is still over it.
        if Self.elapsed(from: recording.startedAt, to: now) >= configuration.recordingLimitNanoseconds {
            end(.failed(.recordingLimitReached))
            return
        }
        if let text = recording.heldFinal {
            complete(recording, text: text)
            return
        }
        if recording.startState != .started {
            // Released before audio was running: nothing was heard. Ending
            // cancels the start task, so a queued start asks for nothing, a
            // device start waiting on the audio worker never runs, and a
            // handle that still arrives is closed by `start` unheard.
            end(.failed(.noSpeech))
            return
        }
        phase = .finalizing(trigger)
        recording.handle?.finishAudio()
        let id = recording.id
        recording.finalizeWork = scheduler.schedule(afterNanoseconds: configuration.finalizationTimeoutNanoseconds) { [weak self] in
            self?.fail(id, .finalizationTimedOut)
        }
    }

    /// Discards the current recording (Escape, Stop, takeover, loss of scope).
    /// Reports `.cancelled` only if a recording was active.
    public func cancel(_ reason: VoiceCancellation = .user) {
        guard recording != nil else { return }
        end(.cancelled(reason))
    }

    /// Discards the current recording only if `trigger` started it. Used for
    /// Escape during a held talk shortcut, so it never cancels a hold-button press.
    public func cancel(_ reason: VoiceCancellation = .user, ownedBy trigger: VoiceTrigger) {
        guard recording?.trigger == trigger else { return }
        end(.cancelled(reason))
    }

    /// The trigger can no longer report its release (shortcut unregistered,
    /// hold button removed, app deactivated). Discards its recording as
    /// `.cancelled(.interrupted)` without finalizing if it is still held, and
    /// forgets that it is held. A recording already released keeps
    /// finalizing. Other triggers are unaffected.
    public func abandon(_ trigger: VoiceTrigger) {
        spentTriggers.remove(trigger)
        guard ownsUnreleasedRecording(trigger) else { return }
        end(.cancelled(.interrupted))
        spentTriggers.remove(trigger)
    }

    /// Forgets which triggers are still held. Call when key-up or mouse-up
    /// can no longer arrive: app deactivation, screen lock, panel close.
    public func resetTriggers() {
        spentTriggers.removeAll()
    }

    /// A session takes voice: lets the engine watch for device changes, and
    /// re-reads the capability without prompting.
    @discardableResult
    public func beginSession() -> VoiceCapability {
        engine.setInUse(true)
        return refreshCapability()
    }

    /// The session that owned voice is detaching (Stop, session end, lock,
    /// loss of scope). Discards any recording as `.cancelled(.interrupted)`,
    /// forgets held triggers, clears ``lastOutcome`` and
    /// ``partialTranscript`` even when idle (so a retained transcript never
    /// reaches the next session), and tells the engine voice is not in use.
    public func endSession() {
        cancel(.interrupted)
        resetTriggers()
        partialTranscript = ""
        lastOutcome = nil
        engine.setInUse(false)
    }

    /// True while `trigger` is considered physically held: it owns a recording
    /// that was not released, or its press already produced an outcome and
    /// its release has not arrived. False after ``abandon(_:)`` or ``resetTriggers()``.
    public func isHolding(_ trigger: VoiceTrigger) -> Bool {
        if ownsUnreleasedRecording(trigger) { return true }
        return spentTriggers.contains(trigger)
    }

    /// True while `trigger` started the current recording and has not released it.
    func ownsUnreleasedRecording(_ trigger: VoiceTrigger) -> Bool {
        guard let recording else { return false }
        return recording.trigger == trigger && recording.releasedAt == nil
    }

    // MARK: Engine

    private func start(_ recording: Recording) async {
        // Queued by `press`; the press may have been cancelled, released or
        // superseded before this ran. Then the engine is never asked to start.
        guard !Task.isCancelled, self.recording === recording, recording.releasedAt == nil,
              recording.startState == .queued else { return }
        if enforceDeadlines(recording) { return }
        recording.startState = .starting
        let id = recording.id
        // The engine enforces the cap itself, off the main actor, from the
        // time left for this press.
        var startConfiguration = configuration
        startConfiguration.recordingLimitNanoseconds = configuration.recordingLimitNanoseconds
            - Self.elapsed(from: recording.startedAt, to: scheduler.now)
        let handle: any SpeechCaptureHandle
        do {
            handle = try await engine.startCapture(configuration: startConfiguration) { [weak self] event in
                self?.handle(event, recordingID: id)
            }
        } catch {
            // A start this recording no longer waits for (cancelled, released,
            // superseded) reports nothing and changes no capability.
            guard self.recording === recording else { return }
            // A start that failed because a deadline passed reports that deadline.
            if enforceDeadlines(recording) { return }
            // End first, so the trigger is marked held before a capability
            // subscriber can react (and possibly unregister it).
            fail(id, error)
            if case .unavailable(let current) = error { capability = current }
            return
        }
        guard self.recording === recording else {
            // Cancelled, failed or superseded while starting.
            handle.cancel()
            return
        }
        recording.handle = handle
        recording.startState = .started
        // A late timer may have let the start finish past the limit. (A
        // release while starting already ended the recording.)
        _ = enforceDeadlines(recording)
    }

    private func handle(_ event: SpeechCaptureEvent, recordingID: UInt64) {
        guard let recording, recording.id == recordingID else { return }
        if enforceDeadlines(recording) { return }
        switch event {
        case .partial(let text):
            guard recording.heldFinal == nil else { return }
            partialTranscript = text
            if recording.trigger == .conversation, self.recording === recording { conversationSpeech?(text, false) }
        case .final(let text):
            if recording.releasedAt == nil {
                recording.heldFinal = text
                partialTranscript = text
                if recording.trigger == .conversation, self.recording === recording { conversationSpeech?(text, true) }
            } else {
                complete(recording, text: text)
            }
        case .failed(let failure):
            end(.failed(failure))
        }
    }

    /// Ends `recording` if the clock shows a deadline was reached, whether or
    /// not its timer has fired yet. Returns true if it ended.
    private func enforceDeadlines(_ recording: Recording) -> Bool {
        let now = scheduler.now
        if let releasedAt = recording.releasedAt {
            guard Self.elapsed(from: releasedAt, to: now) >= configuration.finalizationTimeoutNanoseconds else { return false }
            end(.failed(.finalizationTimedOut))
        } else {
            guard Self.elapsed(from: recording.startedAt, to: now) >= configuration.recordingLimitNanoseconds else { return false }
            end(.failed(.recordingLimitReached))
        }
        return true
    }

    private func complete(_ recording: Recording, text: String) {
        guard let releasedAt = recording.releasedAt else { return }
        let now = scheduler.now
        let releaseToFinal = Self.elapsed(from: releasedAt, to: now)
        guard releaseToFinal < configuration.finalizationTimeoutNanoseconds else {
            end(.failed(.finalizationTimedOut))
            return
        }
        if text.allSatisfy(\.isWhitespace) {
            end(.failed(.noSpeech))
            return
        }
        let transcript = FinalTranscript(
            text: text,
            trigger: recording.trigger,
            recordingNanoseconds: Self.elapsed(from: recording.startedAt, to: releasedAt),
            releaseToFinalNanoseconds: releaseToFinal
        )
        end(.transcript(transcript))
    }

    private func fail(_ recordingID: UInt64, _ failure: VoiceFailure) {
        guard let recording, recording.id == recordingID else { return }
        end(.failed(failure))
    }

    /// The single exit from an active recording. Stops audio, the queued
    /// start and timers, and clears partial text.
    private func end(_ outcome: VoiceOutcome) {
        guard let recording else { return }
        self.recording = nil
        // Mark the trigger held before publishing or reporting anything.
        // A conversation turn has no physical trigger to release.
        if recording.releasedAt == nil, recording.trigger != .conversation {
            spentTriggers.insert(recording.trigger)
        }
        recordingDidChange?()
        recording.limitWork?.cancel()
        recording.limitWork = nil
        recording.finalizeWork?.cancel()
        recording.finalizeWork = nil
        if recording.startState != .started {
            // A queued start returns without starting; an in-flight engine
            // start is asked to stop and its late handle is closed by `start`.
            recording.startTask?.cancel()
        }
        recording.startTask = nil
        // Idempotent; guarantees the microphone is closed on every path.
        recording.handle?.cancel()
        recording.handle = nil
        phase = .idle
        partialTranscript = ""
        report(outcome, trigger: recording.trigger)
    }

    private nonisolated static func elapsed(from start: UInt64, to end: UInt64) -> UInt64 {
        end >= start ? end - start : 0
    }

    private func report(_ outcome: VoiceOutcome, trigger: VoiceTrigger) {
        lastOutcome = outcome
        let preemptedBy = preemptingTrigger
        onOutcome?(outcome)
        if trigger == .conversation { conversationOutcome?(outcome, preemptedBy) }
    }
}
