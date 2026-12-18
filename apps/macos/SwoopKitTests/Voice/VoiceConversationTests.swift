import Testing
@testable import SwoopKit

/// Speaks nothing. Tests finish or stop each utterance.
@MainActor
final class FakeReadback: VoiceReadback {
    private(set) var spoken: [String] = []
    private(set) var stopCount = 0
    private var completion: (@MainActor () -> Void)?

    var isSpeaking: Bool { completion != nil }

    func speak(_ text: String, completion: @escaping @MainActor () -> Void) {
        spoken.append(text)
        self.completion = completion
    }

    func stop() {
        stopCount += 1
        finish()
    }

    func finish() {
        let completion = self.completion
        self.completion = nil
        completion?()
    }
}

/// A session's observed typing count. Tests advance it without any notice,
/// as when the session's typing notice is dropped or still queued.
@MainActor
final class FakeTypingSource: VoiceConversationTypingSource {
    var observedTypingCount: UInt64 = 0
    private(set) var explicitStarts = 0
    func type() { observedTypingCount &+= 1 }
    func typingCountForExplicitStart() -> UInt64 {
        explicitStarts += 1
        return observedTypingCount
    }
}

@MainActor
@Suite("Hands-free conversation")
struct VoiceConversationTests {
    let engine: FakeSpeechEngine
    let scheduler: ManualVoiceScheduler
    let pushToTalk: PushToTalkController
    let readback: FakeReadback
    let conversation: VoiceConversationController
    let log: OutcomeLog

    static let ready = VoiceConversationSession(canListen: true)
    static let busy = VoiceConversationSession(canListen: false)

    init() {
        engine = FakeSpeechEngine()
        scheduler = ManualVoiceScheduler()
        pushToTalk = PushToTalkController(engine: engine, scheduler: scheduler)
        readback = FakeReadback()
        conversation = VoiceConversationController(pushToTalk: pushToTalk, scheduler: scheduler, readback: readback)
        log = OutcomeLog(pushToTalk)
    }

    /// Waits for the fake engine to hand back the current turn's handle.
    func startedHandle() async -> FakeCaptureHandle {
        await pushToTalk.startTask?.value
        return engine.lastHandle!
    }

    /// Starts hands-free with a ready session and returns the first turn's handle.
    func startListening() async -> FakeCaptureHandle {
        conversation.update(Self.ready)
        #expect(conversation.start())
        #expect(conversation.phase == .listening)
        return await startedHandle()
    }

    /// Speaks `text` and lets the end-of-utterance pause pass.
    func speak(_ text: String, on handle: FakeCaptureHandle) {
        handle.emit(.partial(text))
        scheduler.advance(by: conversation.configuration.endOfUtteranceNanoseconds)
    }

    // MARK: Opt-in and readiness

    @Test func isOffUntilStartedAndOpensNothingBefore() {
        conversation.update(Self.ready)
        #expect(conversation.phase == .off)
        #expect(engine.startCount == 0)
        #expect(pushToTalk.phase == .idle)
    }

    @Test func waitsForTheSessionBeforeOpeningTheMicrophone() async {
        conversation.update(Self.busy)
        #expect(conversation.start())
        #expect(conversation.phase == .waiting)
        #expect(pushToTalk.phase == .idle)
        #expect(engine.startCount == 0)

        conversation.update(Self.ready)
        #expect(conversation.phase == .listening)
        #expect(pushToTalk.phase == .listening(.conversation))
        _ = await startedHandle()
        #expect(engine.startCount == 1)
        #expect(engine.authorizationRequests == 0, "hands-free never prompts")
    }

    @Test func refusesToStartWhenVoiceIsUnavailable() {
        engine.currentCapability = .denied(.microphone)
        conversation.update(Self.ready)
        #expect(!conversation.start())
        #expect(conversation.phase == .off)
        #expect(conversation.lastEnd == .unavailable(.denied(.microphone)))
        #expect(engine.startCount == 0)
        #expect(engine.authorizationRequests == 0)
    }

    // MARK: Turns

    @Test func aPauseFinishesTheTurnAndOnlyTheFinalIsSubmitted() async {
        let handle = await startListening()
        handle.emit(.partial("scroll"))
        scheduler.advance(by: 1_000_000_000)
        handle.emit(.partial("scroll down"))
        scheduler.advance(by: 1_000_000_000)
        #expect(handle.finishCount == 0, "new words restart the pause")
        #expect(log.outcomes.isEmpty, "partial speech is never an outcome")

        scheduler.advance(by: 200_000_000)
        #expect(handle.finishCount == 1)
        #expect(conversation.phase == .finishing)
        #expect(pushToTalk.phase == .finalizing(.conversation))

        handle.emit(.final("Scroll down"))
        #expect(log.transcripts.map(\.text) == ["Scroll down"])
        #expect(log.transcripts.first?.trigger == .conversation)
        #expect(conversation.phase == .waiting)
        #expect(conversation.completedTurns == 1)
        #expect(handle.cancelCount == 1, "the microphone is closed after the turn")
    }

    @Test func repeatsTurnsOnlyAfterTheSessionIsReadyAgain() async {
        let first = await startListening()
        speak("scroll down", on: first)
        first.emit(.final("scroll down"))

        // The session takes the request.
        conversation.update(Self.busy)
        scheduler.advance(by: conversation.configuration.turnGapNanoseconds)
        #expect(conversation.phase == .waiting)
        #expect(engine.startCount == 1)

        conversation.update(Self.ready)
        #expect(conversation.phase == .listening)
        let second = await startedHandle()
        #expect(second !== first)
        #expect(engine.startCount == 2)

        speak("scroll up", on: second)
        second.emit(.final("scroll up"))
        #expect(log.transcripts.map(\.text) == ["scroll down", "scroll up"])
    }

    @Test func waitsForTheGapEvenWhenTheSessionIsAlreadyReady() async {
        let handle = await startListening()
        speak("type hello", on: handle)
        handle.emit(.final("type hello"))
        conversation.update(Self.ready)
        #expect(conversation.phase == .waiting)
        #expect(engine.startCount == 1)
        scheduler.advance(by: conversation.configuration.turnGapNanoseconds)
        #expect(conversation.phase == .listening)
    }

    @Test func aFinalFromTheRecognizerFinishesTheTurnAtOnce() async {
        let handle = await startListening()
        handle.emit(.partial("focus"))
        handle.emit(.final("focus search"))
        #expect(handle.audioClosed)
        #expect(log.transcripts.map(\.text) == ["focus search"])
        #expect(conversation.phase == .waiting)
    }

    @Test func doneFinishesTheTurnWithoutWaitingForThePause() async {
        let handle = await startListening()
        handle.emit(.partial("click"))
        conversation.finishTurn()
        #expect(handle.finishCount == 1)
        handle.emit(.final("click"))
        #expect(log.transcripts.map(\.text) == ["click"])
    }

    // MARK: No silent restarts

    @Test func silenceEndsHandsFreeAndItDoesNotRestart() async {
        let handle = await startListening()
        scheduler.advance(by: conversation.configuration.listenTimeoutNanoseconds)
        #expect(conversation.phase == .off)
        #expect(conversation.lastEnd == .noSpeech)
        #expect(handle.cancelCount == 1)
        #expect(pushToTalk.phase == .idle)
        #expect(log.outcomes == [.cancelled(.interrupted)])

        conversation.update(Self.ready)
        scheduler.advance(by: 60_000_000_000)
        #expect(engine.startCount == 1, "never reopens the microphone on its own")
        #expect(scheduler.pendingCount == 0)
    }

    @Test func aFailedTurnEndsHandsFree() async {
        let handle = await startListening()
        handle.emit(.partial("scroll"))
        handle.emit(.failed(.audioInterrupted))
        #expect(conversation.phase == .off)
        #expect(conversation.lastEnd == .failed(.audioInterrupted))
        conversation.update(Self.ready)
        #expect(engine.startCount == 1)
    }

    @Test func theRecordingLimitStillApplies() async {
        let handle = await startListening()
        // Keeps talking without a pause.
        for _ in 0..<40 {
            handle.emit(.partial("and more"))
            scheduler.advance(by: 1_000_000_000)
        }
        #expect(conversation.phase == .off)
        #expect(conversation.lastEnd == .failed(.recordingLimitReached))
        #expect(log.transcripts.isEmpty)
    }

    @Test func cancelEndsHandsFree() async {
        let handle = await startListening()
        handle.emit(.partial("type secret"))
        pushToTalk.cancel(.user)
        #expect(conversation.phase == .off)
        #expect(conversation.lastEnd == .user)
        #expect(log.outcomes == [.cancelled(.user)])
        #expect(log.transcripts.isEmpty)
    }

    @Test func losingVoiceEndsHandsFree() async {
        _ = await startListening()
        engine.currentCapability = .temporarilyUnavailable(.noInputDevice)
        pushToTalk.refreshCapability()
        #expect(conversation.phase == .off)
        #expect(conversation.lastEnd == .unavailable(.temporarilyUnavailable(.noInputDevice)))
    }

    // MARK: Approvals

    @Test func theMicrophoneStaysOffWhileAnApprovalWaits() async {
        let handle = await startListening()
        speak("click send", on: handle)
        handle.emit(.final("click send"))
        conversation.update(VoiceConversationSession(canListen: false, awaitingApproval: true))
        scheduler.advance(by: 10_000_000_000)
        #expect(conversation.phase == .awaitingApproval)
        #expect(pushToTalk.phase == .idle)
        #expect(engine.startCount == 1, "speech can never answer an approval")

        conversation.update(Self.busy)
        #expect(conversation.phase == .waiting)
        conversation.update(Self.ready)
        #expect(conversation.phase == .listening)
    }

    @Test func readinessFromCommandStatus() {
        var status = CommandStatus()
        status.state = .ready
        #expect(VoiceConversationSession(status: status, hasApproval: false, blocked: false, responseID: 1).canListen)
        #expect(!VoiceConversationSession(status: status, hasApproval: false, blocked: true, responseID: 1).canListen)
        let approval = VoiceConversationSession(status: status, hasApproval: true, blocked: false, responseID: 1)
        #expect(!approval.canListen)
        #expect(approval.awaitingApproval)
        status.state = .awaitingApproval
        #expect(VoiceConversationSession(status: status, hasApproval: false, blocked: false, responseID: 1).awaitingApproval)
        for state in [CommandState.listening, .resolving, .executing, .verifying, .interrupted, .inactive] {
            status.state = state
            #expect(!VoiceConversationSession(status: status, hasApproval: false, blocked: false, responseID: 1).canListen)
        }
    }

    // MARK: Takeover

    @Test func pushToTalkTakesTheMicrophoneFromATurn() async {
        let handle = await startListening()
        handle.emit(.partial("scroll"))
        #expect(pushToTalk.press(.holdButton))
        #expect(handle.cancelCount == 1)
        #expect(conversation.phase == .off)
        #expect(conversation.lastEnd == .pushToTalk)
        #expect(pushToTalk.phase == .listening(.holdButton))
        #expect(log.outcomes == [.cancelled(.interrupted)])

        // The hold press works as usual.
        await pushToTalk.startTask?.value
        let hold = engine.lastHandle!
        hold.emit(.partial("scroll up"))
        pushToTalk.release(.holdButton)
        hold.emit(.final("scroll up"))
        #expect(log.transcripts.map(\.text) == ["scroll up"])
        #expect(log.transcripts.first?.trigger == .holdButton)

        // Hands-free can be started again: its trigger is never left held.
        #expect(conversation.start())
        #expect(conversation.phase == .listening)
    }

    @Test func pushToTalkBetweenTurnsEndsHandsFree() async {
        let handle = await startListening()
        speak("scroll down", on: handle)
        handle.emit(.final("scroll down"))
        #expect(conversation.phase == .waiting)
        #expect(pushToTalk.press(.shortcut))
        #expect(conversation.phase == .off)
        #expect(conversation.lastEnd == .pushToTalk)
        scheduler.advance(by: conversation.configuration.turnGapNanoseconds)
        conversation.update(Self.ready)
        #expect(pushToTalk.phase == .listening(.shortcut))
    }

    @Test func typingStopsTheTurnAndDiscardsIt() async {
        let handle = await startListening()
        handle.emit(.partial("type hello"))
        conversation.stop(.typed)
        #expect(conversation.phase == .off)
        #expect(conversation.lastEnd == .typed)
        #expect(handle.cancelCount == 1)
        #expect(log.outcomes == [.cancelled(.interrupted)])
        handle.emit(.final("type hello"))
        #expect(log.transcripts.isEmpty, "a late final is never submitted")
    }

    @Test func resetForgetsEverythingForTheNextSession() async {
        _ = await startListening()
        conversation.readsResponsesAloud = true
        conversation.reset()
        #expect(!conversation.readsResponsesAloud)
        #expect(conversation.phase == .off)
        #expect(conversation.lastEnd == nil)
        #expect(pushToTalk.phase == .idle)
        #expect(scheduler.pendingCount == 0)
        #expect(conversation.start())
        #expect(conversation.phase == .waiting)
        #expect(pushToTalk.phase == .idle)
    }

    // MARK: Readback

    func finishTurn(_ text: String) async {
        let handle = await startedHandle()
        speak(text, on: handle)
        handle.emit(.final(text))
    }

    @Test func readsAShortResponseOnlyWhenOptedIn() async {
        conversation.readsResponsesAloud = true
        conversation.update(VoiceConversationSession(canListen: true, response: .init(id: 1, text: "Old")))
        #expect(conversation.start())
        await finishTurn("scroll down")
        conversation.update(VoiceConversationSession(canListen: false))
        conversation.update(VoiceConversationSession(canListen: true, response: .init(id: 2, text: "Scrolled down.")))
        scheduler.advance(by: conversation.configuration.turnGapNanoseconds)

        #expect(readback.spoken == ["Scrolled down."])
        #expect(conversation.phase == .speaking)
        #expect(pushToTalk.phase == .idle, "never listens while speaking")
        #expect(engine.startCount == 1)

        readback.finish()
        #expect(conversation.phase == .waiting)
        #expect(pushToTalk.phase == .idle)
        scheduler.advance(by: conversation.configuration.turnGapNanoseconds)
        #expect(conversation.phase == .listening)
        #expect(pushToTalk.phase == .listening(.conversation))
        _ = await startedHandle()
        #expect(engine.startCount == 2)
    }

    @Test func neverReadsAnEarlierResponse() async {
        conversation.readsResponsesAloud = true
        let earlier = VoiceConversationSession(canListen: true, response: .init(id: 7, text: "Earlier."))
        conversation.update(earlier)
        #expect(conversation.start())
        // The session discarded the request without a new response.
        let handle = await startedHandle()
        conversation.update(VoiceConversationSession(canListen: false, response: nil))
        speak("scroll", on: handle)
        handle.emit(.final("scroll"))
        conversation.update(earlier)
        scheduler.advance(by: conversation.configuration.turnGapNanoseconds)
        #expect(readback.spoken.isEmpty)
        #expect(conversation.phase == .listening)
    }

    @Test func doesNotReadWhenNotOptedIn() async {
        conversation.update(Self.ready)
        #expect(conversation.start())
        await finishTurn("scroll down")
        conversation.update(VoiceConversationSession(canListen: true, response: .init(id: 2, text: "Scrolled down.")))
        scheduler.advance(by: conversation.configuration.turnGapNanoseconds)
        #expect(readback.spoken.isEmpty)
        #expect(conversation.phase == .listening)
    }

    @Test func stopAndSkipInterruptReading() async {
        conversation.readsResponsesAloud = true
        conversation.update(Self.ready)
        #expect(conversation.start())
        await finishTurn("scroll down")
        conversation.update(VoiceConversationSession(canListen: true, response: .init(id: 2, text: "Scrolled down.")))
        scheduler.advance(by: conversation.configuration.turnGapNanoseconds)
        #expect(conversation.phase == .speaking)
        conversation.skipReadback()
        #expect(readback.stopCount == 1)
        #expect(conversation.phase == .waiting)
        #expect(pushToTalk.phase == .idle)
        scheduler.advance(by: conversation.configuration.turnGapNanoseconds)
        #expect(conversation.phase == .listening)

        await finishTurn("scroll up")
        conversation.update(VoiceConversationSession(canListen: true, response: .init(id: 3, text: "Scrolled up.")))
        scheduler.advance(by: conversation.configuration.turnGapNanoseconds)
        #expect(conversation.phase == .speaking)
        conversation.stop(.typed)
        #expect(readback.stopCount == 2)
        #expect(conversation.phase == .off)
        #expect(engine.startCount == 2)
    }

    @Test func aReadbackThatNeverFinishesTimesOut() async {
        conversation.readsResponsesAloud = true
        conversation.update(Self.ready)
        #expect(conversation.start())
        await finishTurn("scroll down")
        conversation.update(VoiceConversationSession(canListen: true, response: .init(id: 2, text: "Scrolled down.")))
        scheduler.advance(by: conversation.configuration.turnGapNanoseconds)
        #expect(conversation.phase == .speaking)
        scheduler.advance(by: conversation.configuration.readbackTimeoutNanoseconds)
        #expect(readback.stopCount == 1)
        #expect(conversation.phase == .waiting)
        #expect(pushToTalk.phase == .idle)
        scheduler.advance(by: conversation.configuration.turnGapNanoseconds)
        #expect(conversation.phase == .listening)
    }

    // MARK: Typing across the whole conversation (no notice needed)

    /// Starts reading "Scrolled down." after one turn, with `source` bound.
    func speakingAfterOneTurn(_ source: FakeTypingSource) async {
        conversation.typingSource = source
        conversation.readsResponsesAloud = true
        conversation.update(Self.ready)
        #expect(conversation.start())
        await finishTurn("scroll down")
        conversation.update(VoiceConversationSession(canListen: true, response: .init(id: 2, text: "Scrolled down.")))
        scheduler.advance(by: conversation.configuration.turnGapNanoseconds)
        #expect(conversation.phase == .speaking)
    }

    @Test func typingBeforeTheStartDoesNotCount() async {
        let source = FakeTypingSource()
        conversation.typingSource = source
        source.type()
        conversation.update(Self.ready)
        #expect(source.explicitStarts == 0, "binding a source is not an explicit start")
        #expect(conversation.start())
        #expect(source.explicitStarts == 1)
        #expect(conversation.phase == .listening)
        #expect(!conversation.typedSinceStart)
        #expect(conversation.typingCountAtStart(of: source) == 1)
    }

    @Test func typingWhileWaitingKeepsTheMicrophoneClosed() async {
        let source = FakeTypingSource()
        conversation.typingSource = source
        conversation.update(Self.busy)
        #expect(conversation.start())
        source.type()
        conversation.update(Self.ready)
        #expect(conversation.phase == .off)
        #expect(conversation.lastEnd == .typed)
        #expect(engine.startCount == 0)
        #expect(pushToTalk.phase == .idle)
    }

    @Test func typingBetweenTurnsKeepsTheMicrophoneClosedWithoutAnyUpdate() async {
        let source = FakeTypingSource()
        conversation.typingSource = source
        let handle = await startListening()
        speak("scroll down", on: handle)
        handle.emit(.final("scroll down"))
        #expect(conversation.phase == .waiting)
        source.type()
        // Only the gap timer runs: no session update arrives.
        scheduler.advance(by: conversation.configuration.turnGapNanoseconds)
        #expect(conversation.phase == .off)
        #expect(conversation.lastEnd == .typed)
        #expect(engine.startCount == 1, "the microphone never reopened")
        #expect(log.transcripts.map(\.text) == ["scroll down"], "the handed-over request stands")
        scheduler.advance(by: 60_000_000_000)
        conversation.update(Self.ready)
        #expect(engine.startCount == 1, "never restarts on its own")
    }

    @Test func aTranscriptAfterTypingEndsHandsFree() async {
        let source = FakeTypingSource()
        conversation.typingSource = source
        let handle = await startListening()
        speak("scroll down", on: handle)
        source.type()
        handle.emit(.final("scroll down"))
        #expect(conversation.phase == .off)
        #expect(conversation.lastEnd == .typed)
        #expect(conversation.completedTurns == 0)
        #expect(conversation.typedSinceStart, "the session can still discard the late transcript")
        scheduler.advance(by: conversation.configuration.turnGapNanoseconds)
        conversation.update(Self.ready)
        #expect(engine.startCount == 1)
    }

    @Test func typingWhileReadingAloudStopsAtTheNextUpdate() async {
        let source = FakeTypingSource()
        await speakingAfterOneTurn(source)
        source.type()
        conversation.update(VoiceConversationSession(canListen: true, response: .init(id: 2, text: "Scrolled down.")))
        #expect(conversation.phase == .off)
        #expect(conversation.lastEnd == .typed)
        #expect(readback.stopCount == 1, "reading stopped")
        scheduler.advance(by: 60_000_000_000)
        #expect(engine.startCount == 1)
    }

    @Test func typingWhileReadingAloudNeverReopensTheMicrophoneAfterwards() async {
        let source = FakeTypingSource()
        await speakingAfterOneTurn(source)
        source.type()
        readback.finish()
        #expect(conversation.phase == .off)
        #expect(conversation.lastEnd == .typed)
        scheduler.advance(by: conversation.configuration.turnGapNanoseconds)
        conversation.update(Self.ready)
        #expect(engine.startCount == 1)
        #expect(pushToTalk.phase == .idle)
    }

    @Test func anExplicitRestartCountsFromItsOwnStart() async {
        let source = FakeTypingSource()
        conversation.typingSource = source
        _ = await startListening()
        source.type()
        conversation.update(Self.ready)
        #expect(conversation.lastEnd == .typed)
        #expect(engine.startCount == 1)

        #expect(conversation.start(), "the user starts hands-free again")
        #expect(source.explicitStarts == 2, "each explicit start samples its own baseline")
        #expect(conversation.phase == .listening)
        #expect(conversation.lastEnd == nil)
        #expect(!conversation.typedSinceStart)
        let handle = await startedHandle()
        #expect(engine.startCount == 2)
        speak("scroll up", on: handle)
        handle.emit(.final("scroll up"))
        scheduler.advance(by: conversation.configuration.turnGapNanoseconds)
        #expect(conversation.phase == .listening)
        _ = await startedHandle()
        #expect(engine.startCount == 3)
    }

    @Test func pushToTalkStillTakesOverWhileTypingIsWatched() async {
        let source = FakeTypingSource()
        conversation.typingSource = source
        _ = await startListening()
        #expect(pushToTalk.press(.shortcut))
        #expect(conversation.lastEnd == .pushToTalk)
        source.type()
        conversation.update(Self.ready)
        #expect(conversation.lastEnd == .pushToTalk, "typing after hands-free ended changes nothing")
        #expect(pushToTalk.phase == .listening(.shortcut))
    }

    @Test func resetUnbindsTheTypingSource() async {
        let source = FakeTypingSource()
        conversation.typingSource = source
        _ = await startListening()
        conversation.reset()
        #expect(conversation.typingSource == nil)
        #expect(conversation.typingCountAtStart(of: source) == nil)
    }

    @Test func onlySwoopsOwnShortSentencesAreSafeToRead() {
        var status = CommandStatus()
        status.state = .ready
        status.reason = .located
        #expect(VoiceConversationResponse(status: status, id: 1)?.text == status.message)

        var provider = status
        provider.reason = .providerCancelled
        #expect(VoiceConversationResponse(status: provider, id: 1) == nil)

        var model = status
        model.modelExplanation = "Anything a model wrote"
        #expect(VoiceConversationResponse(status: model, id: 1) == nil)

        var working = status
        working.state = .executing
        #expect(VoiceConversationResponse(status: working, id: 1) == nil)

        var nothing = status
        nothing.reason = .none
        #expect(VoiceConversationResponse(status: nothing, id: 1) == nil)
    }
}
