import Foundation
@testable import SwoopKit

/// Suspends a fake engine start until opened. Main-actor only.
@MainActor
final class VoiceStartGate {
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var arrivalWaiters: [CheckedContinuation<Void, Never>] = []
    /// How many starts reached the gate.
    private(set) var arrivals = 0

    func wait() async {
        arrivals += 1
        let pending = arrivalWaiters
        arrivalWaiters = []
        for waiter in pending { waiter.resume() }
        if isOpen { return }
        await withCheckedContinuation { waiters.append($0) }
    }

    /// Returns once a start is suspended at the gate (the engine start is in flight).
    func waitForArrival() async {
        if arrivals > 0 { return }
        await withCheckedContinuation { arrivalWaiters.append($0) }
    }

    func open() {
        isOpen = true
        let pending = waiters
        waiters = []
        for waiter in pending { waiter.resume() }
    }
}

/// A recording that touches no audio hardware. Tests drive its events.
@MainActor
final class FakeCaptureHandle: SpeechCaptureHandle {
    private let events: @MainActor (SpeechCaptureEvent) -> Void
    private(set) var finishCount = 0
    private(set) var cancelCount = 0

    init(events: @escaping @MainActor (SpeechCaptureEvent) -> Void) {
        self.events = events
    }

    /// True once the controller has closed audio (finish or cancel).
    var audioClosed: Bool { finishCount > 0 || cancelCount > 0 }

    func finishAudio() { finishCount += 1 }
    func cancel() { cancelCount += 1 }

    /// Delivers an event even after cancel, to prove late events are ignored.
    func emit(_ event: SpeechCaptureEvent) { events(event) }
}

/// In-memory speech engine. Never prompts, never opens a microphone.
@MainActor
final class FakeSpeechEngine: SpeechCaptureEngine {
    var capabilityDidChange: (@MainActor () -> Void)?
    var currentCapability: VoiceCapability
    var capabilityAfterAuthorization: VoiceCapability = .available
    var startFailure: VoiceFailure?
    var startGate: VoiceStartGate?
    var authorizationGate: VoiceStartGate?
    private(set) var authorizationRequests = 0
    private(set) var startCount = 0
    private(set) var handles: [FakeCaptureHandle] = []
    /// The configuration of each `startCapture` call.
    private(set) var startConfigurations: [VoiceConfiguration] = []
    /// Each `setInUse` call.
    private(set) var inUseChanges: [Bool] = []

    init(capability: VoiceCapability = .available) {
        self.currentCapability = capability
    }

    var lastHandle: FakeCaptureHandle? { handles.last }

    func capability(for configuration: VoiceConfiguration) -> VoiceCapability {
        currentCapability
    }

    func setInUse(_ inUse: Bool) {
        inUseChanges.append(inUse)
    }

    func requestAuthorization(for configuration: VoiceConfiguration) async -> VoiceCapability {
        authorizationRequests += 1
        if let authorizationGate { await authorizationGate.wait() }
        currentCapability = capabilityAfterAuthorization
        return currentCapability
    }

    func startCapture(
        configuration: VoiceConfiguration,
        events: @escaping @MainActor (SpeechCaptureEvent) -> Void
    ) async throws(VoiceFailure) -> any SpeechCaptureHandle {
        startCount += 1
        startConfigurations.append(configuration)
        if let startGate { await startGate.wait() }
        if let startFailure { throw startFailure }
        let handle = FakeCaptureHandle(events: events)
        handles.append(handle)
        return handle
    }
}

/// Manual clock and timers.
@MainActor
final class ManualVoiceScheduler: VoiceScheduler {
    private final class Work: VoiceScheduledWork {
        let deadline: UInt64
        let action: @MainActor () -> Void
        var cancelled = false
        init(deadline: UInt64, action: @escaping @MainActor () -> Void) {
            self.deadline = deadline
            self.action = action
        }
        func cancel() { cancelled = true }
    }

    private(set) var now: UInt64 = 1_000
    private var work: [Work] = []

    var pendingCount: Int { work.filter { !$0.cancelled }.count }

    func schedule(afterNanoseconds nanoseconds: UInt64, _ action: @escaping @MainActor () -> Void) -> any VoiceScheduledWork {
        let item = Work(deadline: now + nanoseconds, action: action)
        work.append(item)
        return item
    }

    /// Advances time, firing due work in deadline order. A deadline reached exactly fires.
    func advance(by nanoseconds: UInt64) {
        let target = now + nanoseconds
        while let next = work.filter({ !$0.cancelled && $0.deadline <= target }).min(by: { $0.deadline < $1.deadline }) {
            now = next.deadline
            next.cancelled = true
            next.action()
        }
        now = target
        work.removeAll { $0.cancelled }
    }

    /// Advances the clock without firing anything: a late timer (busy main
    /// actor, suspended task).
    func advanceClockOnly(by nanoseconds: UInt64) {
        now += nanoseconds
    }

    /// Fires every timer already due, as a late timer eventually would.
    func fireDue() {
        advance(by: 0)
    }
}

/// Records every outcome a controller reports.
@MainActor
final class OutcomeLog {
    private(set) var outcomes: [VoiceOutcome] = []

    init(_ controller: PushToTalkController) {
        controller.onOutcome = { [weak self] in self?.outcomes.append($0) }
    }

    var transcripts: [FinalTranscript] {
        outcomes.compactMap { if case .transcript(let t) = $0 { t } else { nil } }
    }
}

/// Global shortcut registrar that registers nothing with the OS.
@MainActor
final class FakeHotKeyRegistrar: HotKeyRegistrar {
    final class Registration: HotKeyRegistration {
        let shortcut: TalkShortcut
        let handler: @MainActor (HotKeyEvent) -> Void
        private(set) var isRegistered = true

        init(shortcut: TalkShortcut, handler: @escaping @MainActor (HotKeyEvent) -> Void) {
            self.shortcut = shortcut
            self.handler = handler
        }

        func unregister() { isRegistered = false }

        /// Simulates the OS; delivers even after unregister to test stale events.
        func send(_ event: HotKeyEvent) { handler(event) }
    }

    /// Fails every registration.
    var failure: HotKeyRegistrationError?
    /// Fails only Escape registrations (the cancel key).
    var cancelKeyFailure: HotKeyRegistrationError?
    private(set) var attempts: [TalkShortcut] = []
    private(set) var registrations: [Registration] = []

    /// The live talk shortcut registration.
    var active: Registration? {
        registrations.last { $0.isRegistered && $0.shortcut.keyCode != TalkShortcut.Key.escape }
    }

    /// The live cancel key registration (Escape).
    var activeCancelKey: Registration? {
        registrations.last { $0.isRegistered && $0.shortcut.keyCode == TalkShortcut.Key.escape }
    }

    /// Every live registration, to prove nothing else is held.
    var liveShortcuts: [TalkShortcut] { registrations.filter(\.isRegistered).map(\.shortcut) }

    func register(
        _ shortcut: TalkShortcut,
        handler: @escaping @MainActor (HotKeyEvent) -> Void
    ) throws(HotKeyRegistrationError) -> any HotKeyRegistration {
        attempts.append(shortcut)
        if let failure { throw failure }
        if shortcut.keyCode == TalkShortcut.Key.escape, let cancelKeyFailure { throw cancelKeyFailure }
        let registration = Registration(shortcut: shortcut, handler: handler)
        registrations.append(registration)
        return registration
    }
}

@MainActor
final class MemoryTalkShortcutStore: TalkShortcutStore {
    var stored: TalkShortcut?
    private(set) var saves = 0

    init(_ stored: TalkShortcut? = nil) { self.stored = stored }

    func load() -> TalkShortcut? { stored }
    func save(_ shortcut: TalkShortcut?) {
        saves += 1
        stored = shortcut
    }
}

/// An audio input that touches no hardware. Called on the worker queue.
final class FakeAudioInput: VoiceAudioInput, @unchecked Sendable {
    enum Call: Equatable { case start, stop }

    private let lock = NSLock()
    private var _calls: [Call] = []
    private var _running = false
    private var _ranOnMainThread = false
    private var _arrived = false
    private var arrivalWaiters: [CheckedContinuation<Void, Never>] = []
    private let blocks: Bool
    private let release = DispatchSemaphore(value: 0)
    private let failure: VoiceFailure?
    /// The same admission the real input uses, so buffers obey the budget,
    /// closing and the deadline.
    let admission: VoiceAudioAdmission
    private var _forwarded: UInt64 = 0

    /// - Parameters:
    ///   - blocks: `start()` blocks the worker until ``finishStarting()``,
    ///     like a slow device (Bluetooth profile switch).
    ///   - deadline: The recording limit, as the real input gets it.
    init(blocks: Bool = false, failure: VoiceFailure? = nil, deadline: VoiceAudioDeadline? = nil) {
        self.blocks = blocks
        self.failure = failure
        self.admission = VoiceAudioAdmission(deadline: deadline)
    }

    /// Frames forwarded to the (pretend) recognizer.
    var forwardedFrames: UInt64 { lock.withLock { _forwarded } }

    /// A buffer from the (pretend) audio thread.
    @discardableResult
    func deliver(frames: UInt64) -> AudioAdmission {
        admission.admit(frames: frames) { lock.withLock { _forwarded += frames } }
    }

    func closeAdmission() {
        admission.close()
    }

    /// Polls on the calling (non-main) thread until `stop()` ran, or the timeout.
    func waitForStop(seconds: Int) -> Bool {
        let giveUp = Date().addingTimeInterval(TimeInterval(seconds))
        while Date() < giveUp {
            if calls.contains(.stop) { return true }
            usleep(200)
        }
        return calls.contains(.stop)
    }

    var calls: [Call] { lock.withLock { _calls } }
    var isRunning: Bool { lock.withLock { _running } }
    var ranOnMainThread: Bool { lock.withLock { _ranOnMainThread } }
    var startCount: Int { calls.filter { $0 == .start }.count }

    func start() throws(VoiceFailure) {
        let waiters = lock.withLock {
            _calls.append(.start)
            _ranOnMainThread = _ranOnMainThread || Thread.isMainThread
            _arrived = true
            let waiters = arrivalWaiters
            arrivalWaiters = []
            return waiters
        }
        for waiter in waiters { waiter.resume() }
        // Like the real input: admission opens before the device starts.
        let opened = admission.open(AudioBudget(maxTotalFrames: 1_000_000, maxFramesPerBuffer: 10_000))
        if blocks { release.wait() }
        if let failure { throw failure }
        guard opened else { throw .startFailed }
        lock.withLock { _running = true }
    }

    func stop() {
        admission.close()
        lock.withLock {
            _calls.append(.stop)
            _ranOnMainThread = _ranOnMainThread || Thread.isMainThread
            _running = false
        }
    }

    /// Returns once `start()` is running on the worker.
    func waitUntilStarting() async {
        await withCheckedContinuation { continuation in
            let arrived = lock.withLock {
                if _arrived { return true }
                arrivalWaiters.append(continuation)
                return false
            }
            if arrived { continuation.resume() }
        }
    }

    /// Lets a blocked `start()` return.
    func finishStarting() {
        release.signal()
    }
}

/// Manual audio clock. Timers fire synchronously on the thread that
/// advances the clock, so tests can fire them while the main actor is stalled.
final class ManualAudioClock: VoiceAudioClock, @unchecked Sendable {
    private final class Timer: VoiceAudioTimer, @unchecked Sendable {
        let deadline: UInt64
        let action: @Sendable () -> Void
        private let lock = NSLock()
        private var _cancelled = false
        init(deadline: UInt64, action: @escaping @Sendable () -> Void) {
            self.deadline = deadline
            self.action = action
        }
        var isCancelled: Bool { lock.withLock { _cancelled } }
        func cancel() { lock.withLock { _cancelled = true } }
    }

    private let lock = NSLock()
    private var _now: UInt64 = 5_000
    private var timers: [Timer] = []

    var now: UInt64 { lock.withLock { _now } }

    var pendingCount: Int { lock.withLock { timers.filter { !$0.isCancelled }.count } }

    func schedule(at deadline: UInt64, _ action: @escaping @Sendable () -> Void) -> any VoiceAudioTimer {
        let timer = Timer(deadline: deadline, action: action)
        lock.withLock { timers.append(timer) }
        return timer
    }

    /// Advances time and fires due timers on the calling thread. Exactly
    /// reaching a deadline fires it.
    func advance(by nanoseconds: UInt64) {
        let due = lock.withLock { () -> [Timer] in
            _now += nanoseconds
            let now = _now
            let due = timers.filter { !$0.isCancelled && $0.deadline <= now }
            timers.removeAll { $0.isCancelled || $0.deadline <= now }
            return due
        }
        for timer in due where !timer.isCancelled { timer.action() }
    }

    /// Advances time without firing anything: a late timer.
    func advanceClockOnly(by nanoseconds: UInt64) {
        lock.withLock { _now += nanoseconds }
    }
}

/// Thread-safe counter.
final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var _count = 0
    var count: Int { lock.withLock { _count } }
    func increment() { lock.withLock { _count += 1 } }
}

/// Runs `work` on a new thread while the main thread busy-waits for it: a
/// stalled main actor. Nothing queued for the main actor runs meanwhile.
/// Polls rather than waiting on a semaphore, so no QoS inversion is reported.
@MainActor
func whileMainActorStalled(_ work: @escaping @Sendable () -> Void) {
    let done = Counter()
    Thread.detachNewThread {
        work()
        done.increment()
    }
    let giveUp = Date().addingTimeInterval(10)
    while done.count == 0, Date() < giveUp { usleep(200) }
}

/// A speech engine whose starts go through a real ``VoiceAudioCapture`` on a
/// real ``VoiceAudioWorker``, with fake inputs and a manual audio clock.
/// Touches no hardware.
@MainActor
final class WorkerBackedSpeechEngine: SpeechCaptureEngine {
    /// Ends the capture like the real engine: closing stops audio.
    final class Handle: SpeechCaptureHandle {
        let capture: VoiceAudioCapture
        private let events: @MainActor (SpeechCaptureEvent) -> Void
        init(capture: VoiceAudioCapture, events: @escaping @MainActor (SpeechCaptureEvent) -> Void) {
            self.capture = capture
            self.events = events
        }
        func finishAudio() { capture.stop() }
        func cancel() { capture.stop() }
        func emit(_ event: SpeechCaptureEvent) { events(event) }
    }

    var capabilityDidChange: (@MainActor () -> Void)?
    let worker: VoiceAudioWorker
    let clock = ManualAudioClock()
    let expirations = Counter()
    private(set) var inputs: [FakeAudioInput] = []
    private(set) var handles: [Handle] = []
    private(set) var startFailures: [VoiceFailure] = []

    init(worker: VoiceAudioWorker) {
        self.worker = worker
    }

    func capability(for configuration: VoiceConfiguration) -> VoiceCapability { .available }
    func requestAuthorization(for configuration: VoiceConfiguration) async -> VoiceCapability { .available }

    func startCapture(
        configuration: VoiceConfiguration,
        events: @escaping @MainActor (SpeechCaptureEvent) -> Void
    ) async throws(VoiceFailure) -> any SpeechCaptureHandle {
        let expirations = self.expirations
        let deadline = VoiceAudioDeadline(
            clock: clock,
            limitNanoseconds: configuration.recordingLimitNanoseconds,
            onExpired: { expirations.increment() }
        )
        let input = FakeAudioInput(deadline: deadline)
        inputs.append(input)
        let capture = VoiceAudioCapture(input: input, worker: worker, deadline: deadline)
        do {
            try await capture.start()
        } catch {
            startFailures.append(error)
            throw error
        }
        let handle = Handle(capture: capture, events: events)
        handles.append(handle)
        return handle
    }
}
