import Foundation
import Testing
@testable import SwoopKit

/// The serialized audio worker and capture lifecycle, with inputs that touch no hardware.
@MainActor
@Suite("Voice audio worker")
struct VoiceAudioWorkerTests {
    let worker = VoiceAudioWorker(label: "SwoopTests.voice.audio")

    @Test func slowDeviceStartRunsOffTheMainActor() async throws {
        let input = FakeAudioInput(blocks: true)
        let capture = VoiceAudioCapture(input: input, worker: worker)
        let start = Task { try await capture.start() }
        await input.waitUntilStarting()
        // The device start is blocked on the worker, and the main actor still runs.
        #expect(capture.state == .starting)
        input.finishStarting()
        try await start.value
        #expect(capture.state == .running)
        #expect(input.isRunning)
        #expect(!input.ranOnMainThread)

        capture.stop()
        await worker.drain()
        #expect(!input.isRunning)
        #expect(input.calls == [.start, .stop])
        #expect(!input.ranOnMainThread)
    }

    @Test func stopWhileStartingDoesNotBlockAndClosesTheLateSession() async {
        let input = FakeAudioInput(blocks: true)
        let capture = VoiceAudioCapture(input: input, worker: worker)
        let start = Task { try await capture.start() }
        await input.waitUntilStarting()
        capture.stop()
        #expect(capture.state == .stopped)
        #expect(input.calls == [.start], "stop is queued behind the start, not run concurrently")
        input.finishStarting()
        #expect(await failure(of: start) == .startFailed)
        await worker.drain()
        #expect(!input.isRunning, "the late start was stopped")
        #expect(input.startCount == 1)
        #expect(input.calls.last == .stop)
    }

    @Test func taskCancellationWhileStartingClosesTheLateSession() async {
        let input = FakeAudioInput(blocks: true)
        let capture = VoiceAudioCapture(input: input, worker: worker)
        let start = Task { try await capture.start() }
        await input.waitUntilStarting()
        start.cancel()
        input.finishStarting()
        #expect(await failure(of: start) == .startFailed)
        await worker.drain()
        #expect(!input.isRunning)
        #expect(capture.state == .stopped)
    }

    @Test func queuedStartCancelledBeforeItRunsNeverStarts() async throws {
        // A slow first recording keeps the worker busy.
        let busy = FakeAudioInput(blocks: true)
        let first = VoiceAudioCapture(input: busy, worker: worker)
        let firstStart = Task { try await first.start() }
        await busy.waitUntilStarting()

        let queued = FakeAudioInput()
        let second = VoiceAudioCapture(input: queued, worker: worker)
        let secondStart = Task { try await second.start() }
        while second.state != .starting { await Task.yield() }
        second.stop()
        busy.finishStarting()
        try await firstStart.value
        #expect(await failure(of: secondStart) == .startFailed)
        await worker.drain()
        #expect(queued.startCount == 0, "the microphone was never asked to open")
        first.stop()
        await worker.drain()
    }

    @Test func recordingsAreSerialized() async throws {
        let firstInput = FakeAudioInput()
        let first = VoiceAudioCapture(input: firstInput, worker: worker)
        try await first.start()
        first.stop()
        let secondInput = FakeAudioInput()
        let second = VoiceAudioCapture(input: secondInput, worker: worker)
        try await second.start()
        // The worker ran the first stop before the second start.
        #expect(firstInput.calls == [.start, .stop])
        #expect(secondInput.isRunning)
        second.stop()
        await worker.drain()
    }

    @Test func failedStartIsCleanedUp() async {
        let input = FakeAudioInput(failure: .unavailable(.temporarilyUnavailable(.noInputDevice)))
        let capture = VoiceAudioCapture(input: input, worker: worker)
        await #expect(throws: VoiceFailure.unavailable(.temporarilyUnavailable(.noInputDevice))) {
            try await capture.start()
        }
        #expect(input.calls == [.start, .stop])
        #expect(capture.state == .stopped)
    }

    @Test func stopIsIdempotent() async throws {
        let input = FakeAudioInput()
        let capture = VoiceAudioCapture(input: input, worker: worker)
        try await capture.start()
        capture.stop()
        capture.stop()
        await worker.drain()
        #expect(input.calls == [.start, .stop])
    }

    @Test func admissionForwardsNothingAfterClose() {
        let admission = VoiceAudioAdmission(deadline: nil)
        var forwarded = 0
        #expect(admission.admit(frames: 10) { forwarded += 1 } == .closed, "closed until opened")
        #expect(admission.open(AudioBudget(maxTotalFrames: 100, maxFramesPerBuffer: 10)))
        #expect(admission.admit(frames: 10) { forwarded += 1 } == .accept)
        admission.close()
        #expect(admission.admit(frames: 10) { forwarded += 1 } == .closed)
        #expect(forwarded == 1)
        #expect(!admission.open(AudioBudget(maxTotalFrames: 100, maxFramesPerBuffer: 10)), "a closed admission never reopens")
    }

    @Test func admissionHoldsNoLockWhileForwardingAndEndsAfterTheLastForward() {
        let admission = VoiceAudioAdmission(deadline: nil)
        #expect(admission.open(AudioBudget(maxTotalFrames: 100, maxFramesPerBuffer: 10)))
        let log = EventLog()
        // Closing from inside a forward would deadlock if the lock were held.
        let result = admission.admit(frames: 10) {
            admission.close { log.append("endAudio") }
            log.append("append")
        }
        #expect(result == .accept)
        #expect(log.events == ["append", "endAudio"], "the request is ended only after the append in progress")
        admission.close { log.append("again") }
        #expect(log.events == ["append", "endAudio", "again"], "with nothing in progress it runs at once")
    }

    @Test func admissionOverflowIsReportedOnce() {
        let admission = VoiceAudioAdmission(deadline: nil)
        #expect(admission.open(AudioBudget(maxTotalFrames: 20, maxFramesPerBuffer: 10)))
        #expect(admission.admit(frames: 10) {} == .accept)
        #expect(admission.admit(frames: 10) {} == .accept)
        #expect(admission.admit(frames: 10) {} == .overflow)
        #expect(admission.admit(frames: 10) {} == .closed)
    }

    // MARK: Recording limit off the main actor

    static let limit: UInt64 = 30_000_000_000

    func makeDeadline(_ clock: ManualAudioClock, _ expired: Counter) -> VoiceAudioDeadline {
        VoiceAudioDeadline(clock: clock, limitNanoseconds: Self.limit, onExpired: { expired.increment() })
    }

    @Test func limitClosesAdmissionAndStopsTheDeviceWhileTheMainActorIsStalled() async throws {
        let clock = ManualAudioClock()
        let expired = Counter()
        let deadline = makeDeadline(clock, expired)
        let input = FakeAudioInput(deadline: deadline)
        let capture = VoiceAudioCapture(input: input, worker: worker, deadline: deadline)
        try await capture.start()
        clock.advance(by: Self.limit - 1)
        #expect(input.deliver(frames: 100) == .accept, "one nanosecond before the limit")
        #expect(expired.count == 0)

        let stops = Counter()
        whileMainActorStalled {
            clock.advance(by: 1)
            if input.waitForStop(seconds: 5) { stops.increment() }
        }
        #expect(stops.count == 1, "the worker stopped the device without the main actor")
        #expect(!input.isRunning)
        #expect(expired.count == 1, "reported once, off the main actor")
        #expect(input.deliver(frames: 100) == .closed)
        #expect(input.forwardedFrames == 100)
        #expect(!input.ranOnMainThread)

        capture.stop()
        await worker.drain()
        #expect(expired.count == 1)
        #expect(input.startCount == 1)
    }

    @Test func bufferAtTheDeadlineIsRefusedEvenIfTheTimerIsLate() async throws {
        let clock = ManualAudioClock()
        let expired = Counter()
        let deadline = makeDeadline(clock, expired)
        let input = FakeAudioInput(deadline: deadline)
        let capture = VoiceAudioCapture(input: input, worker: worker, deadline: deadline)
        try await capture.start()
        clock.advanceClockOnly(by: Self.limit)
        #expect(clock.pendingCount == 1, "the timer has not fired")
        #expect(input.deliver(frames: 100) == .closed, "reaching the deadline exactly closes admission")
        #expect(input.forwardedFrames == 0)
        #expect(expired.count == 1, "the late buffer expired the deadline")
        await worker.drain()
        #expect(!input.isRunning, "and queued the device stop")
        clock.advance(by: 0)
        #expect(expired.count == 1, "the late timer does nothing more")
        capture.stop()
        await worker.drain()
    }

    @Test func deadlineWhileTheWorkerIsBlockedCancelsThePendingStart() async throws {
        let busy = FakeAudioInput(blocks: true)
        let first = VoiceAudioCapture(input: busy, worker: worker)
        let firstStart = Task { try await first.start() }
        await busy.waitUntilStarting()

        let clock = ManualAudioClock()
        let expired = Counter()
        let deadline = makeDeadline(clock, expired)
        let queued = FakeAudioInput(deadline: deadline)
        let second = VoiceAudioCapture(input: queued, worker: worker, deadline: deadline)
        let secondStart = Task { try await second.start() }
        while second.state != .starting { await Task.yield() }
        clock.advance(by: Self.limit)
        #expect(expired.count == 1, "the deadline does not wait for the worker")

        busy.finishStarting()
        try await firstStart.value
        #expect(await failure(of: secondStart) == .startFailed)
        await worker.drain()
        #expect(queued.startCount == 0, "the microphone was never opened")
        #expect(!queued.isRunning)
        first.stop()
        await worker.drain()
    }

    @Test func stopDisarmsTheDeadline() async throws {
        let clock = ManualAudioClock()
        let expired = Counter()
        let deadline = makeDeadline(clock, expired)
        let input = FakeAudioInput(deadline: deadline)
        let capture = VoiceAudioCapture(input: input, worker: worker, deadline: deadline)
        try await capture.start()
        capture.stop()
        #expect(clock.pendingCount == 0, "the timer was cancelled")
        clock.advance(by: Self.limit)
        #expect(input.deliver(frames: 100) == .closed)
        #expect(expired.count == 0, "a released recording never reports the limit")
        await worker.drain()
    }

    @Test func failedStartDisarmsTheDeadline() async {
        let clock = ManualAudioClock()
        let expired = Counter()
        let deadline = makeDeadline(clock, expired)
        let input = FakeAudioInput(failure: .startFailed, deadline: deadline)
        let capture = VoiceAudioCapture(input: input, worker: worker, deadline: deadline)
        await #expect(throws: VoiceFailure.startFailed) { try await capture.start() }
        clock.advance(by: Self.limit)
        #expect(expired.count == 0)
    }

    @Test func deviceObserversExistOnlyWhileStarted() async {
        let center = NotificationCenter()
        let name = Notification.Name("SwoopTests.deviceChanged")
        let changes = Counter()
        let observer = DeviceChangeObserver(center: center, names: [name], onChange: { changes.increment() })
        center.post(name: name, object: nil)
        #expect(changes.count == 0, "nothing observed before start")
        #expect(!observer.isObserving)
        observer.start()
        observer.start()
        center.post(name: name, object: nil)
        #expect(changes.count == 1, "one observer, however often started")
        observer.stop()
        center.post(name: name, object: nil)
        #expect(changes.count == 1, "nothing observed after stop")
        #expect(!observer.isObserving)
    }

    @Test func devicePresenceIsProbedOnTheWorkerAndReportsChanges() async {
        let probes = ProbeLog()
        let changed = ChangeCounter()
        let presence = InputDevicePresence(worker: worker, probe: { probes.next() }, onChange: { changed.increment() })
        #expect(presence.lastKnown == nil, "nothing is probed on the caller")
        presence.refresh()
        await worker.drain()
        #expect(presence.lastKnown == true)
        #expect(!probes.ranOnMainThread)
        await waitForMainQueue()
        #expect(changed.count == 0, "a device was already assumed present, so no change")

        presence.refresh()
        await worker.drain()
        await waitForMainQueue()
        #expect(changed.count == 0, "same answer, no change reported")

        probes.answer = false
        presence.refresh()
        await worker.drain()
        await waitForMainQueue()
        #expect(presence.lastKnown == false)
        #expect(changed.count == 1)
    }

    @Test func firstProbeWithoutADeviceReportsAChange() async {
        let probes = ProbeLog()
        probes.answer = false
        let changed = ChangeCounter()
        let presence = InputDevicePresence(worker: worker, probe: { probes.next() }, onChange: { changed.increment() })
        presence.refresh()
        await worker.drain()
        await waitForMainQueue()
        #expect(presence.lastKnown == false)
        #expect(changed.count == 1)
    }

    @Test func contextualStringsAreGrammarWordsOnly() {
        let words = VoiceConfiguration.default.contextualStrings
        #expect(words == VoiceConfiguration.commandWords)
        #expect(!words.contains("open"))
        for word in ["click", "search", "settings", "scroll", "type", "find", "focus"] {
            #expect(words.contains(word))
        }
    }

    private func waitForMainQueue() async {
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
    }
}

private final class ProbeLog: @unchecked Sendable {
    private let lock = NSLock()
    private var _answer = true
    private var _ranOnMainThread = false

    var answer: Bool {
        get { lock.withLock { _answer } }
        set { lock.withLock { _answer = newValue } }
    }

    var ranOnMainThread: Bool { lock.withLock { _ranOnMainThread } }

    func next() -> Bool {
        lock.withLock {
            _ranOnMainThread = _ranOnMainThread || Thread.isMainThread
            return _answer
        }
    }
}

private final class ChangeCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var _count = 0
    var count: Int { lock.withLock { _count } }
    func increment() { lock.withLock { _count += 1 } }
}

@MainActor
private func failure(of task: Task<Void, any Error>) async -> VoiceFailure? {
    if case .failure(let error) = await task.result { return error as? VoiceFailure }
    return nil
}

private final class EventLog: @unchecked Sendable {
    private let lock = NSLock()
    private var _events: [String] = []
    var events: [String] { lock.withLock { _events } }
    func append(_ event: String) { lock.withLock { _events.append(event) } }
}
