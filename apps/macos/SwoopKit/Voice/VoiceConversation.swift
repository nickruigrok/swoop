import Combine
import Foundation

/// Where hands-free conversation is. Drives the panel's hands-free control.
public enum VoiceConversationPhase: Sendable, Equatable, Hashable {
    /// Hands-free is off. Push to talk works as usual.
    case off
    /// The microphone is open for one turn, waiting for speech or for the
    /// end of the utterance.
    case listening
    /// The turn ended; the microphone is closed while the final transcript arrives.
    case finishing
    /// The microphone is closed while the session works on the request (or
    /// is not ready for another one yet).
    case waiting
    /// The microphone is closed until the approval is answered in the panel.
    /// Speech never approves anything.
    case awaitingApproval
    /// Reading the response aloud (opt-in). The microphone is closed.
    case speaking

    public var isOn: Bool { self != .off }
    /// True while this conversation has the microphone open.
    public var isCapturingAudio: Bool { self == .listening }
}

/// Why hands-free conversation ended. It never restarts on its own: the
/// user starts it again.
public enum VoiceConversationEnd: Sendable, Equatable, Hashable {
    /// The user stopped hands-free, or cancelled the spoken turn.
    case user
    /// The user started typing a request.
    case typed
    /// The user pressed the hold button or talk shortcut.
    case pushToTalk
    /// Nothing was heard within the listening timeout.
    case noSpeech
    /// The turn failed (recording limit, audio loss, recognizer error).
    case failed(VoiceFailure)
    /// Physical takeover, an engine cancel, or another interruption.
    case interrupted
    /// The session stopped or lost scope.
    case sessionEnded
    /// Voice stopped being available.
    case unavailable(VoiceCapability)
}

/// What the session tells the conversation after every change.
public struct VoiceConversationSession: Sendable, Equatable {
    /// The session can take a new spoken request now (active, ready, nothing
    /// pending, no consent card, no focus hand-back in progress).
    public var canListen: Bool
    /// An approval waits for a click in the panel.
    public var awaitingApproval: Bool
    /// The session's latest response, if it is safe to read aloud.
    public var response: VoiceConversationResponse?

    public init(canListen: Bool = false, awaitingApproval: Bool = false, response: VoiceConversationResponse? = nil) {
        self.canListen = canListen
        self.awaitingApproval = awaitingApproval
        self.response = response
    }

    /// Readiness from a command session's state. `blocked` covers app-side
    /// waits (consent card, focus hand-back, queued work).
    public init(status: CommandStatus, hasApproval: Bool, blocked: Bool, responseID: UInt64) {
        let awaitingApproval = hasApproval || status.state == .awaitingApproval
        self.canListen = status.isActive && status.state == .ready && !awaitingApproval && !blocked
        self.awaitingApproval = status.isActive && awaitingApproval
        self.response = VoiceConversationResponse(status: status, id: responseID)
    }
}

/// A response that may be read aloud. Only Swoop's own fixed status
/// sentences qualify: never provider or model text, never the request text.
public struct VoiceConversationResponse: Sendable, Equatable {
    /// Changes whenever the session presents a new outcome.
    public var id: UInt64
    public var text: String

    public init(id: UInt64, text: String) {
        self.id = id
        self.text = text
    }

    /// The status sentence if it is safe to speak, else nil.
    public init?(status: CommandStatus, id: UInt64) {
        guard status.state == .ready,
              status.reason != .none,
              status.providerFailure == nil,
              !status.reason.isProviderFailure,
              status.engineError == nil,
              status.payloadReviewEnd == nil,
              status.modelExplanation == nil
        else { return nil }
        let text = status.message.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, text.count <= Self.maximumCharacters else { return nil }
        self.init(id: id, text: text)
    }

    /// Long text is never read aloud; it stays in the panel.
    public static let maximumCharacters = 280
}

/// Speaks short local responses. Implementations must synthesize on this Mac
/// and call `completion` exactly once (finished or stopped).
@MainActor
public protocol VoiceReadback: AnyObject {
    func speak(_ text: String, completion: @escaping @MainActor () -> Void)
    /// Stops speaking now. A pending completion may still be called.
    func stop()
}

/// Typing the session observed outside Swoop's panel, read by hands-free
/// whenever it is about to open the microphone, read aloud or go on to the
/// next turn, so typing ends the conversation even when the session's notice
/// of it was dropped or has not arrived yet. Only a count: never which key.
@MainActor
public protocol VoiceConversationTypingSource: AnyObject {
    /// Non-exempt key presses observed so far. Changes only when another one is observed.
    var observedTypingCount: UInt64 { get }
    /// ``observedTypingCount`` for a conversation the user explicitly starts
    /// now. In the same step, a modifier still held from before the start
    /// stops being a pending press, so letting it go is not typing.
    func typingCountForExplicitStart() -> UInt64
}

/// Timing for hands-free turns.
public struct VoiceConversationConfiguration: Sendable, Equatable {
    /// A turn with no speech at all ends hands-free after this long.
    public var listenTimeoutNanoseconds: UInt64
    /// Silence after the last recognized words that ends the utterance.
    public var endOfUtteranceNanoseconds: UInt64
    /// Pause after a transcript before the next turn may open the microphone.
    public var turnGapNanoseconds: UInt64
    /// A readback that never reports completion is stopped after this long.
    public var readbackTimeoutNanoseconds: UInt64

    public init(
        listenTimeoutNanoseconds: UInt64 = 8_000_000_000,
        endOfUtteranceNanoseconds: UInt64 = 1_200_000_000,
        turnGapNanoseconds: UInt64 = 400_000_000,
        readbackTimeoutNanoseconds: UInt64 = 20_000_000_000
    ) {
        self.listenTimeoutNanoseconds = listenTimeoutNanoseconds
        self.endOfUtteranceNanoseconds = endOfUtteranceNanoseconds
        self.turnGapNanoseconds = turnGapNanoseconds
        self.readbackTimeoutNanoseconds = readbackTimeoutNanoseconds
    }

    public static let `default` = VoiceConversationConfiguration()
}

/// Opt-in hands-free conversation on top of ``PushToTalkController``.
///
/// - Off until the user starts it; every session starts with it off.
/// - Each turn is an ordinary push-to-talk recording owned by
///   ``VoiceTrigger/conversation``, so it gets the same recording limit,
///   finalization deadline, microphone indicator and single outcome, and its
///   transcript takes the same request path as a held press. Partial text is
///   only used to detect the end of the utterance; it is never submitted.
/// - The microphone opens only while the session can take a request. It
///   stays closed while the request runs, while an approval waits for a
///   click (speech never approves) and while a response is read aloud.
/// - Anything unexpected ends hands-free with a reason and it never restarts
///   by itself: no speech within the listening timeout, any failure, Cancel,
///   typing, a push-to-talk press (which takes the microphone at once), a
///   takeover, loss of voice, or the end of the session.
/// - Typing counts from the explicit start until hands-free ends: while a
///   turn listens, while its request runs, while an approval waits, while a
///   response is read aloud and in the pause between turns. The
///   ``typingSource`` count is compared with its value at the start before
///   every turn opens the microphone, before and after reading aloud and on
///   every session update.
@MainActor
public final class VoiceConversationController: ObservableObject {
    @Published public private(set) var phase: VoiceConversationPhase = .off
    /// Why the last conversation ended, for the panel. Cleared on start and by ``reset()``.
    @Published public private(set) var lastEnd: VoiceConversationEnd?
    /// Transcripts handed to the session since hands-free last started.
    @Published public private(set) var completedTurns = 0
    /// Opt-in: read short, local status responses aloud between turns.
    @Published public var readsResponsesAloud = false {
        didSet {
            guard !readsResponsesAloud, phase == .speaking else { return }
            readback?.stop()
            finishReadback(readbackToken)
        }
    }

    /// The session whose observed typing ends this conversation, bound by
    /// that session before it starts hands-free. Without one, only an
    /// explicit ``stop(_:)`` with ``VoiceConversationEnd/typed`` ends it for typing.
    public weak var typingSource: (any VoiceConversationTypingSource)? {
        didSet {
            guard typingSource !== oldValue else { return }
            // A new source counts from now; nothing it saw before applies.
            typingBaseline = phase.isOn ? typingSource.map(Self.baseline) : nil
        }
    }

    public let pushToTalk: PushToTalkController
    public let configuration: VoiceConversationConfiguration
    private let scheduler: any VoiceScheduler
    private let readback: (any VoiceReadback)?
    private var session = VoiceConversationSession()
    private var heardSpeech = false
    private var gapElapsed = true
    /// A transcript was handed over; its response may be read once.
    private var awaitingResponse = false
    /// The response shown when the turn opened the microphone: never read.
    private var responseBaseline: UInt64?
    private var readbackToken: UInt64 = 0
    /// ``typingSource``'s count when hands-free started. Kept after it ends,
    /// so a late transcript from its last turn can still be checked.
    private var typingBaseline: (source: ObjectIdentifier, count: UInt64)?
    private var listenWork: (any VoiceScheduledWork)?
    private var utteranceWork: (any VoiceScheduledWork)?
    private var gapWork: (any VoiceScheduledWork)?
    private var readbackWork: (any VoiceScheduledWork)?
    private var cancellables: Set<AnyCancellable> = []

    public init(
        pushToTalk: PushToTalkController,
        scheduler: any VoiceScheduler = TaskVoiceScheduler(),
        readback: (any VoiceReadback)? = nil,
        configuration: VoiceConversationConfiguration = .default
    ) {
        self.pushToTalk = pushToTalk
        self.scheduler = scheduler
        self.readback = readback
        self.configuration = configuration
        pushToTalk.conversationSpeech = { [weak self] text, isFinal in self?.heard(text, isFinal: isFinal) }
        pushToTalk.conversationOutcome = { [weak self] outcome, preemptedBy in
            self?.turnEnded(outcome, preemptedBy: preemptedBy)
        }
        // `$phase` publishes the new value before it lands.
        pushToTalk.$phase
            .sink { [weak self] phase in
                MainActor.assumeIsolated { self?.pushToTalkPhaseChanged(phase) }
            }
            .store(in: &cancellables)
    }

    /// Whether responses can be read aloud at all.
    public var canReadBack: Bool { readback != nil }

    /// `source`'s typing count when this conversation last started, if it
    /// was bound then. A turn's transcript is discarded if the count changed.
    public func typingCountAtStart(of source: any VoiceConversationTypingSource) -> UInt64? {
        guard let typingBaseline, typingBaseline.source == ObjectIdentifier(source) else { return nil }
        return typingBaseline.count
    }

    /// Whether ``typingSource`` observed typing since this conversation last started.
    public var typedSinceStart: Bool {
        guard let typingSource, let start = typingCountAtStart(of: typingSource) else { return false }
        return typingSource.observedTypingCount != start
    }

    private static func baseline(_ source: any VoiceConversationTypingSource) -> (source: ObjectIdentifier, count: UInt64) {
        (ObjectIdentifier(source), source.observedTypingCount)
    }

    /// Ends hands-free if typing was observed since it started. True when it did.
    private func stopIfTyped() -> Bool {
        guard phase.isOn, typedSinceStart else { return false }
        stop(.typed)
        return true
    }

    // MARK: User actions

    /// Starts hands-free from an explicit user action. Refused while voice
    /// is unavailable or a press is active. Never prompts for permissions.
    @discardableResult
    public func start() -> Bool {
        guard phase == .off, !pushToTalk.phase.isActive else { return false }
        let capability = pushToTalk.refreshCapability()
        guard capability.isAvailable else {
            lastEnd = .unavailable(capability)
            return false
        }
        lastEnd = nil
        completedTurns = 0
        awaitingResponse = false
        responseBaseline = nil
        gapElapsed = true
        // Only typing after this explicit start ends this conversation,
        // including letting go of a modifier pressed before it.
        typingBaseline = typingSource.map { (ObjectIdentifier($0), $0.typingCountForExplicitStart()) }
        phase = .waiting
        advance()
        return true
    }

    /// Ends hands-free: closes the microphone, discards the turn and stops reading aloud.
    public func stop(_ reason: VoiceConversationEnd = .user) {
        guard phase.isOn else { return }
        // Off first, so the discarded turn's outcome is ignored here.
        phase = .off
        lastEnd = reason
        cancelTimers()
        awaitingResponse = false
        readbackToken &+= 1
        readback?.stop()
        pushToTalk.cancel(.interrupted, ownedBy: .conversation)
    }

    /// Ends the current utterance now (a "Done" control) instead of waiting for silence.
    public func finishTurn() {
        guard phase == .listening else { return }
        releaseTurn()
    }

    /// Stops reading aloud and goes on to the next turn.
    public func skipReadback() {
        guard phase == .speaking else { return }
        readback?.stop()
        finishReadback(readbackToken)
    }

    /// Session end or hand-over: stops and forgets the last reason and the session.
    public func reset() {
        stop(.sessionEnded)
        typingSource = nil
        typingBaseline = nil
        session = VoiceConversationSession()
        readsResponsesAloud = false
        lastEnd = nil
        completedTurns = 0
    }

    /// The session's readiness changed. Opens the next turn when it can.
    public func update(_ session: VoiceConversationSession) {
        self.session = session
        // Typing whose notice never came still ends hands-free, also while reading aloud.
        if stopIfTyped() { return }
        advance()
    }

    // MARK: Turns

    private func advance() {
        switch phase {
        case .waiting, .awaitingApproval: break
        case .off, .listening, .finishing, .speaking: return
        }
        guard gapElapsed else { return }
        if stopIfTyped() { return }
        if session.awaitingApproval {
            phase = .awaitingApproval
            return
        }
        guard session.canListen else {
            phase = .waiting
            return
        }
        if awaitingResponse {
            awaitingResponse = false
            if readsResponsesAloud, let readback, let response = session.response, response.id != responseBaseline {
                speak(response, with: readback)
                return
            }
        }
        beginTurn()
    }

    private func beginTurn() {
        // Never open the microphone after typing, even if its notice is late.
        if stopIfTyped() { return }
        heardSpeech = false
        responseBaseline = session.response?.id
        phase = .listening
        guard pushToTalk.press(.conversation) else {
            // A refusal for unavailable voice already ended hands-free.
            if phase.isOn {
                stop(pushToTalk.phase.isActive ? .pushToTalk : .unavailable(pushToTalk.capability))
            }
            return
        }
        listenWork = scheduler.schedule(afterNanoseconds: configuration.listenTimeoutNanoseconds) { [weak self] in
            guard let self, self.phase == .listening, !self.heardSpeech else { return }
            self.stop(.noSpeech)
        }
    }

    private func heard(_ text: String, isFinal: Bool) {
        guard phase == .listening else { return }
        let hasWords = !text.allSatisfy(\.isWhitespace)
        if hasWords {
            heardSpeech = true
            listenWork?.cancel()
            listenWork = nil
        }
        if isFinal {
            // The recognizer decided the utterance is complete.
            releaseTurn()
            return
        }
        guard hasWords else { return }
        utteranceWork?.cancel()
        utteranceWork = scheduler.schedule(afterNanoseconds: configuration.endOfUtteranceNanoseconds) { [weak self] in
            guard let self, self.phase == .listening else { return }
            self.releaseTurn()
        }
    }

    private func releaseTurn() {
        listenWork?.cancel()
        listenWork = nil
        utteranceWork?.cancel()
        utteranceWork = nil
        phase = .finishing
        // May report the outcome synchronously (a held final).
        pushToTalk.release(.conversation)
    }

    private func turnEnded(_ outcome: VoiceOutcome, preemptedBy: VoiceTrigger?) {
        guard phase.isOn else { return }
        listenWork?.cancel()
        listenWork = nil
        utteranceWork?.cancel()
        utteranceWork = nil
        if preemptedBy != nil { return stop(.pushToTalk) }
        switch outcome {
        case .transcript:
            // Typed over: the session discards this transcript too.
            if stopIfTyped() { return }
            completedTurns += 1
            awaitingResponse = true
            waitForNextTurn()
        case .failed(.noSpeech): stop(.noSpeech)
        case .failed(.unavailable(let capability)): stop(.unavailable(capability))
        case .failed(let failure): stop(.failed(failure))
        case .cancelled(.user): stop(.user)
        case .cancelled(.interrupted): stop(.interrupted)
        }
    }

    private func pushToTalkPhaseChanged(_ newPhase: PushToTalkPhase) {
        guard phase.isOn else { return }
        switch newPhase {
        case .listening(let trigger) where trigger != .conversation:
            // The hold button or shortcut took over: never talk over it.
            stop(.pushToTalk)
        default:
            break
        }
    }

    // MARK: Readback

    private func speak(_ response: VoiceConversationResponse, with readback: any VoiceReadback) {
        phase = .speaking
        readbackToken &+= 1
        let token = readbackToken
        readbackWork = scheduler.schedule(afterNanoseconds: configuration.readbackTimeoutNanoseconds) { [weak self] in
            guard let self, self.readbackToken == token, self.phase == .speaking else { return }
            self.readback?.stop()
            self.finishReadback(token)
        }
        readback.speak(response.text) { [weak self] in self?.finishReadback(token) }
    }

    private func finishReadback(_ token: UInt64) {
        guard token == readbackToken, phase == .speaking else { return }
        readbackToken &+= 1
        readbackWork?.cancel()
        readbackWork = nil
        if stopIfTyped() { return }
        waitForNextTurn()
    }

    /// Keep the microphone closed while the last audio drains from the speakers.
    private func waitForNextTurn() {
        phase = .waiting
        gapElapsed = false
        gapWork = scheduler.schedule(afterNanoseconds: configuration.turnGapNanoseconds) { [weak self] in
            guard let self else { return }
            self.gapElapsed = true
            self.gapWork = nil
            self.advance()
        }
    }

    private func cancelTimers() {
        for work in [listenWork, utteranceWork, gapWork, readbackWork] { work?.cancel() }
        listenWork = nil
        utteranceWork = nil
        gapWork = nil
        readbackWork = nil
        gapElapsed = true
    }
}
