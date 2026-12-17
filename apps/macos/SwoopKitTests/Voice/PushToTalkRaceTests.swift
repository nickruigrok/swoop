import Combine
import Testing
@testable import SwoopKit

/// Startup ordering, deadlines enforced by the clock, and reentrant capability publishing.
@MainActor
@Suite("Push to talk races and deadlines")
struct PushToTalkRaceTests {
    let engine: FakeSpeechEngine
    let scheduler: ManualVoiceScheduler
    let controller: PushToTalkController
    let log: OutcomeLog

    static let limit: UInt64 = 30_000_000_000
    static let finalization: UInt64 = 5_000_000_000

    init() {
        engine = FakeSpeechEngine()
        scheduler = ManualVoiceScheduler()
        controller = PushToTalkController(engine: engine, scheduler: scheduler)
        log = OutcomeLog(controller)
    }

    @discardableResult
    func pressAndStart(_ trigger: VoiceTrigger = .holdButton) async -> FakeCaptureHandle {
        #expect(controller.press(trigger))
        await controller.startTask?.value
        return engine.lastHandle!
    }

    // MARK: 1. Synchronous press then cancel or release starts nothing

    @Test func pressThenCancelNeverStartsTheMicrophone() async {
        #expect(controller.press(.holdButton))
        controller.cancel()
        await controller.startTask?.value
        #expect(engine.startCount == 0, "the queued start saw the cancel and asked for nothing")
        #expect(log.outcomes == [.cancelled(.user)])
        #expect(controller.phase == .idle)
        #expect(scheduler.pendingCount == 0)
    }

    @Test func pressThenReleaseNeverStartsTheMicrophone() async {
        #expect(controller.press(.holdButton))
        controller.release(.holdButton)
        #expect(log.outcomes == [.failed(.noSpeech)], "a tap that never started reports at once")
        #expect(controller.phase == .idle)
        await controller.startTask?.value
        #expect(engine.startCount == 0)
        #expect(scheduler.pendingCount == 0, "no finalization timer for a start that never happened")
        #expect(controller.press(.holdButton), "released, so the next press works")
        await controller.startTask?.value
        #expect(engine.startCount == 1)
    }

    @Test(arguments: [VoiceTrigger.holdButton, .shortcut])
    func pressThenAbandonNeverStartsTheMicrophone(trigger: VoiceTrigger) async {
        #expect(controller.press(trigger))
        controller.abandon(trigger)
        await controller.startTask?.value
        #expect(engine.startCount == 0)
        #expect(log.outcomes == [.cancelled(.interrupted)])
        #expect(controller.press(trigger))
    }

    @Test func limitReachedBeforeTheQueuedStartRanStartsNothing() async {
        #expect(controller.press(.holdButton))
        scheduler.advance(by: Self.limit)
        await controller.startTask?.value
        #expect(engine.startCount == 0)
        #expect(log.outcomes == [.failed(.recordingLimitReached)])
    }

    @Test func clockPastTheLimitBeforeTheQueuedStartRanStartsNothing() async {
        #expect(controller.press(.holdButton))
        scheduler.advanceClockOnly(by: Self.limit)
        await controller.startTask?.value
        #expect(engine.startCount == 0)
        #expect(log.outcomes == [.failed(.recordingLimitReached)])
    }

    @Test func aNewPressAfterCancelStartsOnlyItsOwnRecording() async {
        #expect(controller.press(.holdButton))
        let first = controller.startTask
        controller.cancel()
        controller.release(.holdButton)
        #expect(controller.press(.holdButton))
        await first?.value
        await controller.startTask?.value
        #expect(engine.startCount == 1, "the cancelled press's queued start asked for nothing")
        #expect(controller.phase == .listening(.holdButton))
    }

    @Test func lateHandleAfterCancelIsClosedAndSilent() async {
        let gate = VoiceStartGate()
        engine.startGate = gate
        #expect(controller.press(.shortcut))
        let first = controller.startTask
        await gate.waitForArrival()
        controller.cancel()
        controller.release(.shortcut)
        #expect(controller.press(.shortcut))
        gate.open()
        await first?.value
        await controller.startTask?.value
        #expect(engine.handles.count == 2)
        let closed = engine.handles.filter { $0.cancelCount == 1 }
        #expect(closed.count == 1, "only the delayed handle is closed")
        #expect(engine.handles.filter { $0.cancelCount == 0 }.count == 1)
        closed.first?.emit(.final("old"))
        #expect(controller.phase == .listening(.shortcut))
        #expect(log.outcomes == [.cancelled(.user)])
    }

    // MARK: 3. Deadlines are enforced by the clock, even when timers are late

    @Test func releaseAtTheLimitWithALateTimerDiscards() async {
        let handle = await pressAndStart()
        scheduler.advanceClockOnly(by: Self.limit)
        controller.release(.holdButton)
        #expect(log.outcomes == [.failed(.recordingLimitReached)])
        #expect(handle.finishCount == 0, "never finalized")
        #expect(handle.cancelCount == 1)
        scheduler.fireDue()
        handle.emit(.final("scroll down"))
        #expect(log.outcomes.count == 1)
        #expect(controller.press(.holdButton), "the release was consumed, so the trigger is free")
    }

    @Test func releaseJustBeforeTheLimitWithALateTimerFinalizes() async {
        let handle = await pressAndStart()
        scheduler.advanceClockOnly(by: Self.limit - 1)
        controller.release(.holdButton)
        #expect(controller.phase == .finalizing(.holdButton))
        handle.emit(.final("scroll down"))
        #expect(log.transcripts.map(\.recordingNanoseconds) == [Self.limit - 1])
    }

    @Test func eventPastTheLimitWithALateTimerDiscards() async {
        let handle = await pressAndStart()
        scheduler.advanceClockOnly(by: Self.limit)
        handle.emit(.partial("scroll"))
        #expect(log.outcomes == [.failed(.recordingLimitReached)])
        #expect(controller.partialTranscript.isEmpty)
        controller.release(.holdButton)
        #expect(log.outcomes.count == 1)
    }

    @Test func heldFinalIsDiscardedWhenReleasedPastTheLimit() async {
        let handle = await pressAndStart()
        scheduler.advance(by: 10_000_000_000)
        handle.emit(.final("scroll up"))
        scheduler.advanceClockOnly(by: Self.limit)
        controller.release(.holdButton)
        #expect(log.outcomes == [.failed(.recordingLimitReached)])
        #expect(log.transcripts.isEmpty)
    }

    @Test func finalAtTheFinalizationDeadlineWithALateTimerIsDiscarded() async {
        let handle = await pressAndStart()
        controller.release(.holdButton)
        scheduler.advanceClockOnly(by: Self.finalization)
        handle.emit(.final("scroll down"))
        #expect(log.outcomes == [.failed(.finalizationTimedOut)])
        #expect(log.transcripts.isEmpty, "no result after the deadline")
        scheduler.fireDue()
        #expect(log.outcomes.count == 1)
    }

    @Test func finalJustBeforeTheFinalizationDeadlineIsAccepted() async {
        let handle = await pressAndStart()
        controller.release(.holdButton)
        scheduler.advanceClockOnly(by: Self.finalization - 1)
        handle.emit(.final("scroll down"))
        #expect(log.transcripts.map(\.releaseToFinalNanoseconds) == [Self.finalization - 1])
        scheduler.fireDue()
        #expect(log.outcomes.count == 1)
    }

    @Test func startCompletingPastTheLimitIsClosedWithoutFinalizing() async {
        let gate = VoiceStartGate()
        engine.startGate = gate
        #expect(controller.press(.holdButton))
        await gate.waitForArrival()
        scheduler.advanceClockOnly(by: Self.limit)
        gate.open()
        await controller.startTask?.value
        let handle = engine.lastHandle!
        #expect(log.outcomes == [.failed(.recordingLimitReached)])
        #expect(handle.finishCount == 0)
        #expect(handle.cancelCount == 1)
    }

    @Test func releaseWhileStartingNeverFinalizesALateStart() async {
        let gate = VoiceStartGate()
        engine.startGate = gate
        #expect(controller.press(.holdButton))
        await gate.waitForArrival()
        controller.release(.holdButton)
        scheduler.advanceClockOnly(by: Self.finalization)
        gate.open()
        await controller.startTask?.value
        #expect(log.outcomes == [.failed(.noSpeech)])
        #expect(engine.lastHandle!.cancelCount == 1)
        #expect(engine.lastHandle!.finishCount == 0)
    }

    @Test func engineIsGivenTheTimeLeftBeforeTheLimit() async {
        #expect(controller.press(.holdButton))
        scheduler.advanceClockOnly(by: 10_000_000_000)
        await controller.startTask?.value
        #expect(engine.startConfigurations.map(\.recordingLimitNanoseconds) == [Self.limit - 10_000_000_000])
        #expect(engine.startConfigurations.first?.contextualStrings == VoiceConfiguration.commandWords)
    }

    @Test func staleUnavailableStartFailureLeavesANewerRecordingAlone() async {
        let registrar = FakeHotKeyRegistrar()
        let shortcut = TalkShortcut(keyCode: TalkShortcut.Key.f13, modifiers: [])
        let service = TalkShortcutService(registrar: registrar, store: MemoryTalkShortcutStore(shortcut))
        let subscription = wire(service)
        defer { subscription.cancel() }

        let gate = VoiceStartGate()
        engine.startGate = gate
        registrar.active!.send(.pressed)
        let first = controller.startTask
        await gate.waitForArrival()
        controller.cancel()
        registrar.active!.send(.released)

        engine.startGate = nil
        registrar.active!.send(.pressed)
        await controller.startTask?.value
        #expect(controller.phase == .listening(.shortcut))

        // The first, abandoned start now fails as if the device vanished.
        engine.startFailure = .unavailable(.temporarilyUnavailable(.noInputDevice))
        gate.open()
        await first?.value
        #expect(controller.capability == .available, "a stale failure publishes no capability")
        #expect(service.status == .active(shortcut), "and so does not unregister the shortcut")
        #expect(controller.phase == .listening(.shortcut), "the newer recording continues")
        #expect(log.outcomes == [.cancelled(.user)])
    }

    // MARK: 5. Through the real audio worker

    @Test func releaseWhileTheWorkerIsBlockedNeverOpensTheMicrophone() async throws {
        let worker = VoiceAudioWorker(label: "SwoopTests.voice.blocked")
        let engine = WorkerBackedSpeechEngine(worker: worker)
        let controller = PushToTalkController(engine: engine, scheduler: scheduler)
        let log = OutcomeLog(controller)
        // Another device start (slow Bluetooth) keeps the worker busy.
        let busy = FakeAudioInput(blocks: true)
        let busyCapture = VoiceAudioCapture(input: busy, worker: worker)
        let busyStart = Task { try await busyCapture.start() }
        await busy.waitUntilStarting()

        #expect(controller.press(.shortcut))
        while engine.inputs.isEmpty { await Task.yield() }
        controller.release(.shortcut)
        #expect(log.outcomes == [.failed(.noSpeech)])
        #expect(controller.phase == .idle)

        busy.finishStarting()
        try await busyStart.value
        await controller.startTask?.value
        await worker.drain()
        let input = engine.inputs[0]
        #expect(input.startCount == 0, "the pending device start never ran")
        #expect(!input.isRunning)
        #expect(engine.handles.isEmpty, "no recording, so no recognizer and no transcript")
        #expect(engine.startFailures == [.startFailed])
        #expect(log.outcomes.count == 1)
        busyCapture.stop()
        await worker.drain()
    }

    @Test func limitStopsAudioWhileTheMainActorIsStalled() async throws {
        let worker = VoiceAudioWorker(label: "SwoopTests.voice.stalled")
        let engine = WorkerBackedSpeechEngine(worker: worker)
        let controller = PushToTalkController(engine: engine, scheduler: scheduler)
        _ = OutcomeLog(controller)
        #expect(controller.press(.holdButton))
        await controller.startTask?.value
        let input = engine.inputs[0]
        #expect(input.isRunning)
        #expect(input.deliver(frames: 480) == .accept)

        let clock = engine.clock
        let stops = Counter()
        let limit = Self.limit
        whileMainActorStalled {
            clock.advance(by: limit)
            if input.waitForStop(seconds: 5) { stops.increment() }
        }
        // The main actor has not run since: the controller still thinks it is listening.
        #expect(controller.phase == .listening(.holdButton))
        #expect(stops.count == 1, "the device stop ran on the worker during the stall")
        #expect(!input.isRunning)
        #expect(input.deliver(frames: 480) == .closed, "admission closed at the deadline")
        #expect(input.forwardedFrames == 480)
        #expect(engine.expirations.count == 1)
    }

    @Test func productionClockConversionClamps() {
        #expect(TaskVoiceScheduler.nanoseconds(.seconds(30)) == Self.limit)
        #expect(TaskVoiceScheduler.nanoseconds(.nanoseconds(1)) == 1)
        #expect(TaskVoiceScheduler.nanoseconds(.milliseconds(-1)) == 0)
        #expect(TaskVoiceScheduler.nanoseconds(.seconds(Int64.max)) == .max)
        let scheduler = TaskVoiceScheduler()
        let first = scheduler.now
        #expect(scheduler.now >= first, "monotonic")
    }

    // MARK: 4. A capability subscriber that synchronously unregisters a held trigger

    /// The same policy as the app's `VoiceServices`: register only while voice is available.
    func wire(_ service: TalkShortcutService) -> AnyCancellable {
        controller.bind(to: service)
        return controller.$capability
            .removeDuplicates()
            .sink { capability in capability.isAvailable ? service.activate() : service.deactivate() }
    }

    @Test func unavailablePressThatUnregistersTheShortcutRecovers() {
        let registrar = FakeHotKeyRegistrar()
        let shortcut = TalkShortcut(keyCode: TalkShortcut.Key.f13, modifiers: [])
        let service = TalkShortcutService(registrar: registrar, store: MemoryTalkShortcutStore(shortcut))
        let subscription = wire(service)
        defer { subscription.cancel() }
        #expect(service.status == .active(shortcut))

        // Voice became unavailable after the shortcut was registered.
        engine.currentCapability = .temporarilyUnavailable(.noInputDevice)
        registrar.active!.send(.pressed)
        #expect(log.outcomes == [.failed(.unavailable(.temporarilyUnavailable(.noInputDevice)))])
        #expect(service.status == .inactive(shortcut), "the publisher unregistered it during the press")
        #expect(!controller.isHolding(.shortcut), "its release can never arrive, so it is not held")

        engine.currentCapability = .available
        controller.refreshCapability()
        #expect(service.status == .active(shortcut))
        registrar.active!.send(.pressed)
        #expect(controller.phase == .listening(.shortcut), "the re-registered shortcut works")
        #expect(log.outcomes.count == 1)
    }

    @Test func startRevokedThatUnregistersTheShortcutReportsTheFailureAndRecovers() async {
        let registrar = FakeHotKeyRegistrar()
        let shortcut = TalkShortcut(keyCode: TalkShortcut.Key.f13, modifiers: [])
        let service = TalkShortcutService(registrar: registrar, store: MemoryTalkShortcutStore(shortcut))
        let subscription = wire(service)
        defer { subscription.cancel() }

        engine.startFailure = .unavailable(.denied(.microphone))
        registrar.active!.send(.pressed)
        engine.currentCapability = .denied(.microphone)
        await controller.startTask?.value
        #expect(log.outcomes == [.failed(.unavailable(.denied(.microphone)))], "not reported as an interruption")
        #expect(service.status == .inactive(shortcut))
        #expect(!controller.isHolding(.shortcut))

        engine.startFailure = nil
        engine.currentCapability = .available
        controller.refreshCapability()
        registrar.active!.send(.pressed)
        #expect(controller.phase == .listening(.shortcut))
    }

    @Test func engineCapabilityChangeRefreshesWithoutAPress() {
        engine.currentCapability = .temporarilyUnavailable(.noInputDevice)
        engine.capabilityDidChange?()
        #expect(controller.capability == .temporarilyUnavailable(.noInputDevice))
        #expect(engine.authorizationRequests == 0)
    }
}
