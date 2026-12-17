import Testing
@testable import SwoopKit

@MainActor
@Suite("Push to talk")
struct PushToTalkControllerTests {
    let engine: FakeSpeechEngine
    let scheduler: ManualVoiceScheduler
    let controller: PushToTalkController
    let log: OutcomeLog

    init() {
        engine = FakeSpeechEngine()
        scheduler = ManualVoiceScheduler()
        controller = PushToTalkController(engine: engine, scheduler: scheduler)
        log = OutcomeLog(controller)
    }

    /// Presses and waits for the fake engine to hand back its handle.
    @discardableResult
    func pressAndStart(_ trigger: VoiceTrigger = .holdButton) async -> FakeCaptureHandle {
        #expect(controller.press(trigger))
        await controller.startTask?.value
        return engine.lastHandle!
    }

    @Test func holdShowsPartialsAndSubmitsOnlyTheFinalAfterRelease() async {
        let handle = await pressAndStart()
        #expect(controller.phase == .listening(.holdButton))
        #expect(controller.phase.isCapturingAudio)

        handle.emit(.partial("scroll"))
        #expect(controller.partialTranscript == "scroll")
        handle.emit(.partial("scroll down"))
        #expect(controller.partialTranscript == "scroll down")
        #expect(log.outcomes.isEmpty)

        scheduler.advance(by: 2_000_000_000)
        controller.release(.holdButton)
        #expect(controller.phase == .finalizing(.holdButton))
        #expect(!controller.phase.isCapturingAudio)
        #expect(handle.finishCount == 1)
        #expect(log.outcomes.isEmpty)

        scheduler.advance(by: 300_000_000)
        handle.emit(.final("Scroll down"))

        #expect(log.outcomes == [.transcript(FinalTranscript(
            text: "Scroll down",
            trigger: .holdButton,
            recordingNanoseconds: 2_000_000_000,
            releaseToFinalNanoseconds: 300_000_000
        ))])
        #expect(controller.phase == .idle)
        #expect(controller.partialTranscript.isEmpty)
        #expect(handle.cancelCount == 1, "every exit closes audio")
        #expect(scheduler.pendingCount == 0, "no timers left while idle")
        #expect(engine.authorizationRequests == 0)
    }

    @Test func transcriptKeepsLiteralTextUntouched() async {
        let handle = await pressAndStart()
        controller.release(.holdButton)
        handle.emit(.final("  find search and type Invoice  42 "))
        #expect(log.transcripts.map(\.text) == ["  find search and type Invoice  42 "])
    }

    @Test func finalBeforeReleaseIsHeldUntilRelease() async {
        let handle = await pressAndStart()
        handle.emit(.final("scroll up"))
        #expect(log.outcomes.isEmpty, "never act while the trigger is held")
        #expect(controller.phase == .listening(.holdButton))
        handle.emit(.partial("scroll up and"))
        #expect(controller.partialTranscript == "scroll up", "partials after a final are ignored")

        controller.release(.holdButton)
        #expect(log.transcripts.map(\.text) == ["scroll up"])
        #expect(handle.finishCount == 0)
        #expect(handle.cancelCount == 1)
    }

    @Test func cancelDiscardsPartialSpeech() async {
        let handle = await pressAndStart()
        handle.emit(.partial("type delete everything"))
        controller.cancel()
        #expect(log.outcomes == [.cancelled(.user)])
        #expect(controller.partialTranscript.isEmpty)
        #expect(controller.phase == .idle)
        #expect(handle.cancelCount == 1)

        handle.emit(.final("type delete everything"))
        controller.release(.holdButton)
        #expect(log.outcomes == [.cancelled(.user)], "late final and release do nothing")
    }

    @Test func cancelWhileFinalizingDiscardsTheResult() async {
        let handle = await pressAndStart()
        controller.release(.holdButton)
        controller.cancel(.interrupted)
        handle.emit(.final("scroll down"))
        #expect(log.outcomes == [.cancelled(.interrupted)])
    }

    @Test func cancelWhenIdleReportsNothing() {
        controller.cancel()
        #expect(log.outcomes.isEmpty)
    }

    @Test func recordingStopsAtThirtySeconds() async {
        let handle = await pressAndStart()
        scheduler.advance(by: 29_999_999_999)
        #expect(controller.phase == .listening(.holdButton))
        scheduler.advance(by: 1)
        #expect(log.outcomes == [.failed(.recordingLimitReached)])
        #expect(controller.phase == .idle)
        #expect(handle.cancelCount == 1)
        #expect(handle.finishCount == 0, "the incomplete command is not finalized")
    }

    @Test func heldTriggerCannotRestartAfterItsOutcome() async {
        await pressAndStart()
        scheduler.advance(by: 30_000_000_000)
        #expect(!controller.press(.holdButton), "a repeat while still held is ignored")
        #expect(engine.startCount == 1)
        controller.release(.holdButton)
        #expect(log.outcomes == [.failed(.recordingLimitReached)])
        #expect(controller.press(.holdButton), "after release a new press works")
    }

    @Test func resetTriggersForgetsHeldState() async {
        await pressAndStart()
        controller.cancel()
        controller.resetTriggers()
        #expect(controller.press(.holdButton))
    }

    @Test func releaseCancelsTheRecordingLimit() async {
        let handle = await pressAndStart()
        controller.release(.holdButton)
        scheduler.advance(by: 1_000_000_000)
        handle.emit(.final("scroll down"))
        scheduler.advance(by: 60_000_000_000)
        #expect(log.outcomes.count == 1)
        #expect(log.transcripts.count == 1)
    }

    @Test func missingFinalTimesOut() async {
        let handle = await pressAndStart()
        handle.emit(.partial("scroll"))
        controller.release(.holdButton)
        scheduler.advance(by: 4_999_999_999)
        #expect(log.outcomes.isEmpty)
        scheduler.advance(by: 1)
        #expect(log.outcomes == [.failed(.finalizationTimedOut)])
        #expect(handle.cancelCount == 1)
        handle.emit(.final("scroll"))
        #expect(log.outcomes.count == 1)
    }

    @Test(arguments: ["", "   ", "\n"])
    func emptyFinalIsNoSpeech(text: String) async {
        let handle = await pressAndStart()
        controller.release(.holdButton)
        handle.emit(.final(text))
        #expect(log.outcomes == [.failed(.noSpeech)])
    }

    @Test(arguments: [VoiceFailure.audioOverflow, .audioInterrupted, .recognitionFailed, .noSpeech])
    func engineFailureDiscardsTheCommand(failure: VoiceFailure) async {
        let handle = await pressAndStart()
        handle.emit(.partial("type hello"))
        handle.emit(.failed(failure))
        #expect(log.outcomes == [.failed(failure)])
        #expect(controller.partialTranscript.isEmpty)
        #expect(handle.cancelCount == 1)
        controller.release(.holdButton)
        #expect(log.outcomes.count == 1)
    }

    @Test func eventsFromAnOldRecordingNeverReachANewOne() async {
        let first = await pressAndStart()
        controller.cancel()
        controller.release(.holdButton)
        let second = await pressAndStart()
        #expect(first !== second)

        first.emit(.partial("old"))
        first.emit(.final("old"))
        first.emit(.failed(.recognitionFailed))
        #expect(controller.partialTranscript.isEmpty)
        #expect(controller.phase == .listening(.holdButton))

        controller.release(.holdButton)
        second.emit(.final("new"))
        #expect(log.outcomes.count == 2)
        #expect(log.outcomes.first == .cancelled(.user))
        #expect(log.transcripts.map(\.text) == ["new"])
    }

    @Test func recordingBelongsToTheTriggerThatStartedIt() async {
        let handle = await pressAndStart(.holdButton)
        #expect(!controller.press(.shortcut))
        controller.release(.shortcut)
        #expect(controller.phase == .listening(.holdButton))
        #expect(handle.finishCount == 0)
        controller.release(.holdButton)
        handle.emit(.final("scroll down"))
        #expect(log.transcripts.map(\.trigger) == [.holdButton])
        #expect(engine.startCount == 1)
    }

    @Test func repeatedPressOfTheSameTriggerIsIgnored() async {
        await pressAndStart(.shortcut)
        #expect(!controller.press(.shortcut))
        #expect(engine.startCount == 1)
    }

    @Test func releaseWhileStartingDiscardsAndNeverTranscribesTheLateHandle() async {
        let gate = VoiceStartGate()
        engine.startGate = gate
        #expect(controller.press(.holdButton))
        await gate.waitForArrival()
        controller.release(.holdButton)
        #expect(log.outcomes == [.failed(.noSpeech)], "nothing was heard before release")
        #expect(controller.phase == .idle, "never shown as finalizing with the device still starting")
        #expect(scheduler.pendingCount == 0)
        gate.open()
        await controller.startTask?.value
        let handle = engine.lastHandle!
        #expect(handle.finishCount == 0, "post-release audio is never finalized")
        #expect(handle.cancelCount == 1, "the late handle is closed")
        handle.emit(.partial("scroll"))
        handle.emit(.final("scroll down"))
        #expect(log.transcripts.isEmpty)
        #expect(controller.partialTranscript.isEmpty)
        #expect(log.outcomes.count == 1)
        #expect(controller.press(.holdButton), "the trigger is free")
    }

    @Test func cancelWhileStartingClosesTheLateHandle() async {
        let gate = VoiceStartGate()
        engine.startGate = gate
        #expect(controller.press(.holdButton))
        await gate.waitForArrival()
        controller.cancel()
        #expect(log.outcomes == [.cancelled(.user)])
        gate.open()
        await controller.startTask?.value
        let handle = engine.lastHandle!
        #expect(handle.cancelCount == 1)
        handle.emit(.final("scroll down"))
        #expect(log.outcomes.count == 1)
    }

    @Test func startFailureIsReported() async {
        engine.startFailure = .startFailed
        #expect(controller.press(.holdButton))
        await controller.startTask?.value
        #expect(log.outcomes == [.failed(.startFailed)])
        #expect(controller.phase == .idle)
        #expect(scheduler.pendingCount == 0)
    }

    @Test func revokedAtStartUpdatesCapability() async {
        engine.startFailure = .unavailable(.denied(.microphone))
        controller.press(.holdButton)
        await controller.startTask?.value
        #expect(controller.capability == .denied(.microphone))
        #expect(log.outcomes == [.failed(.unavailable(.denied(.microphone)))])
    }

    @Test(arguments: [
        VoiceCapability.permissionRequired(.microphone),
        .permissionRequired(.speechRecognition),
        .denied(.microphone),
        .unsupported(.onDeviceRecognitionUnsupported),
        .temporarilyUnavailable(.recognizerBusy),
    ])
    func unavailableVoiceNeverPromptsOrRecords(capability: VoiceCapability) {
        engine.currentCapability = capability
        #expect(!controller.press(.holdButton))
        #expect(log.outcomes == [.failed(.unavailable(capability))])
        #expect(controller.phase == .idle)
        #expect(engine.startCount == 0)
        #expect(engine.authorizationRequests == 0)
        #expect(!controller.press(.holdButton), "one report per physical press")
        controller.release(.holdButton)
        #expect(!controller.press(.holdButton))
        #expect(log.outcomes.count == 2)
    }

    @Test func enableVoiceAsksOnlyWhenNeverAsked() async {
        engine.currentCapability = .permissionRequired(.microphone)
        engine.capabilityAfterAuthorization = .available
        #expect(controller.refreshCapability() == .permissionRequired(.microphone))
        #expect(await controller.enableVoice() == .available)
        #expect(engine.authorizationRequests == 1)
        #expect(await controller.enableVoice() == .available)
        #expect(engine.authorizationRequests == 1)
    }

    @Test func enableVoiceNeverRepromptsAfterDenial() async {
        engine.currentCapability = .denied(.speechRecognition)
        #expect(await controller.enableVoice() == .denied(.speechRecognition))
        #expect(engine.authorizationRequests == 0)
    }

    @Test func concurrentEnableVoiceShowsOnePrompt() async {
        engine.currentCapability = .permissionRequired(.microphone)
        let gate = VoiceStartGate()
        engine.authorizationGate = gate
        let first = Task { await controller.enableVoice() }
        await Task.yield()
        #expect(controller.isRequestingAuthorization)
        #expect(await controller.enableVoice() == .permissionRequired(.microphone))
        gate.open()
        #expect(await first.value == .available)
        #expect(engine.authorizationRequests == 1)
        #expect(!controller.isRequestingAuthorization)
    }

    @Test func abandonDiscardsOnlyThatTriggersRecording() async {
        await pressAndStart(.holdButton)
        controller.abandon(.shortcut)
        #expect(controller.phase == .listening(.holdButton))
        controller.abandon(.holdButton)
        #expect(log.outcomes == [.cancelled(.interrupted)])
        #expect(controller.press(.holdButton), "an abandoned trigger is not considered held")
    }

    // MARK: Capability loss, session end and abandon after release

    @Test func capabilityLossWhileFinalizingDiscardsTheRecording() async {
        let handle = await pressAndStart()
        controller.release(.holdButton)
        #expect(controller.phase == .finalizing(.holdButton))
        engine.currentCapability = .temporarilyUnavailable(.noInputDevice)
        engine.capabilityDidChange?()
        #expect(log.outcomes == [.failed(.unavailable(.temporarilyUnavailable(.noInputDevice)))])
        #expect(controller.phase == .idle)
        #expect(controller.capability == .temporarilyUnavailable(.noInputDevice))
        #expect(handle.cancelCount == 1, "recognition stopped")
        #expect(scheduler.pendingCount == 0)
        handle.emit(.final("scroll down"))
        #expect(log.transcripts.isEmpty, "no late submission")
    }

    @Test(arguments: [VoiceCapability.denied(.microphone), .denied(.speechRecognition), .temporarilyUnavailable(.recognizerBusy)])
    func capabilityLossWhileListeningDiscardsTheRecording(capability: VoiceCapability) async {
        let handle = await pressAndStart()
        handle.emit(.final("scroll up"))
        engine.currentCapability = capability
        #expect(controller.refreshCapability() == capability)
        #expect(log.outcomes == [.failed(.unavailable(capability))])
        controller.release(.holdButton)
        #expect(log.outcomes.count == 1, "the held final is never submitted")
        #expect(engine.authorizationRequests == 0)
    }

    @Test func capabilityLossWhileStartingDiscardsAndClosesTheLateHandle() async {
        let gate = VoiceStartGate()
        engine.startGate = gate
        #expect(controller.press(.holdButton))
        await gate.waitForArrival()
        engine.currentCapability = .denied(.microphone)
        controller.refreshCapability()
        #expect(log.outcomes == [.failed(.unavailable(.denied(.microphone)))])
        gate.open()
        await controller.startTask?.value
        #expect(engine.lastHandle!.cancelCount == 1)
    }

    @Test func availableRefreshKeepsTheRecording() async {
        let handle = await pressAndStart()
        controller.release(.holdButton)
        controller.refreshCapability()
        #expect(controller.phase == .finalizing(.holdButton))
        handle.emit(.final("scroll down"))
        #expect(log.transcripts.map(\.text) == ["scroll down"])
    }

    @Test func endSessionClearsTheRetainedTranscriptWhenIdle() async {
        let handle = await pressAndStart()
        controller.release(.holdButton)
        handle.emit(.final("type my password"))
        #expect(controller.phase == .idle)
        #expect(controller.lastOutcome != nil)
        controller.endSession()
        #expect(controller.lastOutcome == nil, "no transcript is kept for the next session")
        #expect(log.outcomes.count == 1, "nothing new is reported while idle")
        #expect(engine.inUseChanges == [false])
    }

    @Test func endSessionDuringARecordingCancelsAndClearsEverything() async {
        let handle = await pressAndStart(.shortcut)
        handle.emit(.partial("type secret"))
        controller.endSession()
        #expect(log.outcomes == [.cancelled(.interrupted)])
        #expect(controller.lastOutcome == nil)
        #expect(controller.partialTranscript.isEmpty)
        #expect(handle.cancelCount == 1)
        #expect(!controller.isHolding(.shortcut), "held triggers are forgotten")
        #expect(controller.press(.shortcut))
    }

    @Test func beginSessionMarksVoiceInUseAndRefreshes() {
        engine.currentCapability = .temporarilyUnavailable(.noInputDevice)
        #expect(controller.beginSession() == .temporarilyUnavailable(.noInputDevice))
        #expect(engine.inUseChanges == [true])
        #expect(engine.authorizationRequests == 0)
    }

    @Test func abandonAfterReleaseKeepsFinalizing() async {
        let handle = await pressAndStart()
        controller.release(.holdButton)
        controller.abandon(.holdButton)
        #expect(controller.phase == .finalizing(.holdButton))
        #expect(log.outcomes.isEmpty)
        handle.emit(.final("scroll down"))
        #expect(log.transcripts.map(\.text) == ["scroll down"])
    }
}
