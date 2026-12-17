import Testing
@testable import SwoopKit

@MainActor
@Suite("Hold to talk input")
struct HoldToTalkInputTests {
    let engine = FakeSpeechEngine()
    let scheduler = ManualVoiceScheduler()
    let controller: PushToTalkController
    let log: OutcomeLog
    let input: HoldToTalkInput

    init() {
        controller = PushToTalkController(engine: engine, scheduler: scheduler)
        log = OutcomeLog(controller)
        input = HoldToTalkInput(controller: controller)
    }

    @Test func dragUpdatesPressOnceAndReleaseFinalizes() async {
        input.pointerDown()
        input.pointerDown()
        input.pointerDown()
        await controller.startTask?.value
        #expect(engine.startCount == 1)
        input.pointerUp()
        #expect(controller.phase == .finalizing(.holdButton))
        engine.lastHandle!.emit(.final("scroll down"))
        #expect(log.transcripts.map(\.text) == ["scroll down"])
    }

    @Test(arguments: [true, false])
    func deactivationNeverSwallowsTheNextHold(pointer: Bool) async {
        pointer ? input.pointerDown() : input.keyDown()
        await controller.startTask?.value
        // What `VoiceServices` does on app deactivation; mouse-up / key-up never arrive.
        controller.abandon(.holdButton)
        #expect(log.outcomes == [.cancelled(.interrupted)])

        pointer ? input.pointerDown() : input.keyDown()
        #expect(controller.phase == .listening(.holdButton), "the stale held flag did not swallow this press")
    }

    @Test func deactivationAfterReleaseKeepsFinalizing() async {
        input.pointerDown()
        await controller.startTask?.value
        input.pointerUp()
        #expect(controller.phase == .finalizing(.holdButton))
        // App deactivation or the button disappearing, after the hold already ended.
        input.inputLost()
        controller.abandon(.holdButton)
        #expect(log.outcomes.isEmpty, "a released hold is not discarded")
        #expect(engine.lastHandle!.cancelCount == 0)
        engine.lastHandle!.emit(.final("scroll down"))
        #expect(log.transcripts.map(\.text) == ["scroll down"])
    }

    @Test func appResigningResetsBothFlags() async {
        input.pointerDown()
        input.keyDown()
        input.inputLost()
        #expect(!input.pointerHeld && !input.keyHeld)
        #expect(log.outcomes == [.cancelled(.interrupted)])
        input.keyDown()
        #expect(controller.phase == .listening(.holdButton))
    }

    @Test func focusLossWhileSpaceIsHeldClosesTheMicrophone() async {
        input.keyDown()
        await controller.startTask?.value
        let handle = engine.lastHandle!
        input.focusLost()
        #expect(log.outcomes == [.cancelled(.interrupted)], "discarded, never submitted")
        #expect(handle.cancelCount == 1)
        #expect(scheduler.pendingCount == 0, "no 30 s timer left running")
        input.keyUp()
        #expect(log.outcomes.count == 1)
        input.keyDown()
        #expect(controller.phase == .listening(.holdButton))
    }

    @Test func focusLossWithThePointerStillHeldKeepsTheRecording() async {
        input.pointerDown()
        await controller.startTask?.value
        input.keyDown()
        input.focusLost()
        #expect(controller.phase == .listening(.holdButton))
        input.pointerUp()
        #expect(controller.phase == .finalizing(.holdButton))
    }

    @Test func pointerAndSpaceTogetherReleaseOnTheLastUp() async {
        input.pointerDown()
        input.keyDown()
        await controller.startTask?.value
        #expect(engine.startCount == 1)
        input.keyUp()
        #expect(controller.phase == .listening(.holdButton))
        input.pointerUp()
        #expect(controller.phase == .finalizing(.holdButton))
    }

    @Test func limitWhileHeldThenReleaseFreesTheButton() async {
        input.pointerDown()
        await controller.startTask?.value
        scheduler.advance(by: 30_000_000_000)
        input.phaseChanged()
        input.pointerDown()
        #expect(engine.startCount == 1, "still physically held: ignored")
        input.pointerUp()
        input.pointerDown()
        #expect(controller.phase == .listening(.holdButton))
    }

    // MARK: VoiceOver

    @Test(arguments: ["cancel", "limit", "failure"])
    func voiceOverStartWorksOnTheFirstActivationAfterAnOutcome(ending: String) async {
        input.accessibilityStart()
        await controller.startTask?.value
        switch ending {
        case "cancel": controller.cancel(.user)
        case "limit": scheduler.advance(by: 30_000_000_000)
        default: engine.lastHandle!.emit(.failed(.recognitionFailed))
        }
        #expect(controller.phase == .idle)
        input.accessibilityStart()
        #expect(controller.phase == .listening(.holdButton), "one activation starts talking")
    }

    @Test func voiceOverStartWhileUnavailableReportsOnceAndDoesNotStick() {
        engine.currentCapability = .temporarilyUnavailable(.recognizerBusy)
        input.accessibilityStart()
        #expect(log.outcomes == [.failed(.unavailable(.temporarilyUnavailable(.recognizerBusy)))])
        engine.currentCapability = .available
        input.accessibilityStart()
        #expect(controller.phase == .listening(.holdButton))
    }

    @Test func voiceOverToggleStartsAndStops() async {
        input.accessibilityToggle()
        await controller.startTask?.value
        #expect(controller.phase == .listening(.holdButton))
        input.accessibilityToggle()
        #expect(controller.phase == .finalizing(.holdButton))
        input.accessibilityStart()
        #expect(controller.phase == .finalizing(.holdButton), "start never disturbs a press in progress")
    }

    @Test func voiceOverStartNeverTakesOverTheShortcut() async {
        #expect(controller.press(.shortcut))
        input.accessibilityStart()
        #expect(controller.phase == .listening(.shortcut))
        #expect(log.outcomes.isEmpty)
    }
}
