import Foundation
import os

/// One audio input session: device setup, tap, observers and teardown.
///
/// ``VoiceAudioWorker`` calls both methods on its serial queue, never on the
/// main actor, so slow CoreAudio work (device startup, Bluetooth profile
/// switches, `prepare`, `start`, `stop`) cannot freeze the UI, Escape or
/// hot-key dispatch.
protocol VoiceAudioInput: AnyObject, Sendable {
    /// Creates, prepares and starts audio input. May block.
    /// - Throws: ``VoiceFailure``. ``stop()`` is called after a throw.
    func start() throws(VoiceFailure)
    /// Stops audio and removes taps and observers. Idempotent; also safe when
    /// ``start()`` threw or never ran.
    func stop()
    /// Stops forwarding audio to the recognizer. Any thread, idempotent;
    /// never blocks on the device or on a forward in progress.
    func closeAdmission()
}

/// Cancellation shared between the main actor, task cancellation handlers
/// and the worker queue.
final class VoiceAudioTicket: Sendable {
    private let cancelled = OSAllocatedUnfairLock(initialState: false)

    func cancel() {
        cancelled.withLock { $0 = true }
    }

    var isCancelled: Bool {
        cancelled.withLock { $0 }
    }
}

/// A serial queue for all audio device work. Shared by every recording, so a
/// new recording's start always runs after the previous recording's stop.
final class VoiceAudioWorker: Sendable {
    enum StartOutcome: Sendable, Equatable {
        case started
        /// Cancelled before or during start. Audio was never started, or was
        /// stopped again on the worker before this was returned.
        case cancelled
        case failed(VoiceFailure)
    }

    static let shared = VoiceAudioWorker(label: "Swoop.voice.audio")

    private let queue: DispatchQueue

    init(label: String) {
        queue = DispatchQueue(label: label, qos: .userInitiated)
    }

    /// Starts `input` on the worker queue without blocking the caller.
    ///
    /// The ticket is checked before starting (a cancelled start never opens
    /// the microphone) and again after (a start that completes after
    /// cancellation is stopped on the worker before returning).
    func start(_ input: any VoiceAudioInput, ticket: VoiceAudioTicket) async -> StartOutcome {
        await withCheckedContinuation { continuation in
            queue.async {
                continuation.resume(returning: Self.runStart(input, ticket: ticket))
            }
        }
    }

    /// Enqueues `input.stop()`. Returns immediately; runs after any start in flight.
    func stop(_ input: any VoiceAudioInput) {
        queue.async { input.stop() }
    }

    /// Runs `work` on the worker queue.
    func run(_ work: @escaping @Sendable () -> Void) {
        queue.async(execute: work)
    }

    /// Waits until everything enqueued so far has run (tests).
    func drain() async {
        await withCheckedContinuation { continuation in
            queue.async { continuation.resume() }
        }
    }

    private static func runStart(_ input: any VoiceAudioInput, ticket: VoiceAudioTicket) -> StartOutcome {
        guard !ticket.isCancelled else { return .cancelled }
        do {
            try input.start()
        } catch {
            input.stop()
            return .failed(error)
        }
        if ticket.isCancelled {
            input.stop()
            return .cancelled
        }
        return .started
    }
}

/// Monotonic nanoseconds and one-shot timers that never run on the main actor,
/// so the recording limit holds while the main actor is stalled.
protocol VoiceAudioClock: Sendable {
    var now: UInt64 { get }
    /// Runs `action` off the main actor once ``now`` reaches `deadline`,
    /// unless cancelled first. A deadline already reached runs soon.
    func schedule(at deadline: UInt64, _ action: @escaping @Sendable () -> Void) -> any VoiceAudioTimer
}

protocol VoiceAudioTimer: Sendable {
    func cancel()
}

/// Production audio clock: `ContinuousClock` (counts through system sleep,
/// like ``TaskVoiceScheduler``) and detached sleeping tasks.
final class ContinuousVoiceAudioClock: VoiceAudioClock {
    private struct Timer: VoiceAudioTimer {
        let task: Task<Void, Never>
        func cancel() { task.cancel() }
    }

    private let origin = ContinuousClock.now

    var now: UInt64 { TaskVoiceScheduler.nanoseconds(origin.duration(to: .now)) }

    func schedule(at deadline: UInt64, _ action: @escaping @Sendable () -> Void) -> any VoiceAudioTimer {
        let instant = origin.advanced(by: .nanoseconds(Int64(clamping: deadline)))
        // Detached: never inherits the main actor.
        let task = Task.detached(priority: .userInitiated) {
            try? await Task.sleep(until: instant, clock: .continuous)
            guard !Task.isCancelled else { return }
            action()
        }
        return Timer(task: task)
    }
}

/// The recording limit of one audio input, enforced without the main actor.
///
/// When the deadline is reached (exactly counts), whichever comes first of
/// the timer and the first buffer arriving at or after it runs the shutdown
/// armed by ``VoiceAudioCapture`` (cancel a pending device start, close
/// admission, queue the device stop on the worker) and then `onExpired`,
/// once. A stalled main actor delays only the report, never the shutdown.
/// ``disarm()`` (release, cancel, final) prevents both.
final class VoiceAudioDeadline: Sendable {
    private struct State {
        var shutdown: (@Sendable () -> Void)?
        var timer: (any VoiceAudioTimer)?
        var finished = false
    }

    let clock: any VoiceAudioClock
    /// On ``clock``.
    let deadline: UInt64
    private let onExpired: @Sendable () -> Void
    private let state = OSAllocatedUnfairLock(initialState: State())

    /// - Parameter onExpired: Runs once, off the main actor, after the shutdown.
    init(clock: any VoiceAudioClock, limitNanoseconds: UInt64, onExpired: @escaping @Sendable () -> Void) {
        self.clock = clock
        let (deadline, overflow) = clock.now.addingReportingOverflow(limitNanoseconds)
        self.deadline = overflow ? .max : deadline
        self.onExpired = onExpired
    }

    /// True once the clock has reached the deadline, whether or not it expired yet.
    var hasPassed: Bool { clock.now >= deadline }

    /// Arms the timer with the work that stops audio. Once only; ignored after ``disarm()``.
    func arm(shutdown: @escaping @Sendable () -> Void) {
        let armed = state.withLock { state -> Bool in
            guard !state.finished, state.shutdown == nil else { return false }
            state.shutdown = shutdown
            return true
        }
        guard armed else { return }
        let timer = clock.schedule(at: deadline) { [self] in expire() }
        let keep = state.withLock { state -> Bool in
            guard !state.finished else { return false }
            state.timer = timer
            return true
        }
        if !keep { timer.cancel() }
    }

    /// Expires now if the deadline has passed (a late timer). Any thread.
    func expireIfPassed() {
        if hasPassed { expire() }
    }

    /// Nothing runs afterwards. Idempotent.
    func disarm() {
        let timer = state.withLock { state -> (any VoiceAudioTimer)? in
            state.finished = true
            state.shutdown = nil
            defer { state.timer = nil }
            return state.timer
        }
        timer?.cancel()
    }

    private func expire() {
        let (shutdown, timer) = state.withLock { state -> ((@Sendable () -> Void)?, (any VoiceAudioTimer)?) in
            // Not armed yet (nothing to stop) or already finished.
            guard !state.finished, let shutdown = state.shutdown else { return (nil, nil) }
            state.finished = true
            state.shutdown = nil
            defer { state.timer = nil }
            return (shutdown, state.timer)
        }
        guard let shutdown else { return }
        timer?.cancel()
        shutdown()
        onExpired()
    }
}

/// Admission of captured audio for one input: the budget, the deadline and
/// closing, shared by the realtime tap, the worker and the main actor.
///
/// No lock is held while a buffer is forwarded, so closing never waits for
/// the recognizer and the main actor never blocks on the audio thread.
/// ``close(then:)`` runs its action only after the last forward in
/// progress has returned, so it can end the request with nothing after it.
final class VoiceAudioAdmission: Sendable {
    private struct State {
        var budget: AudioBudget?
        var closed = false
        var forwarding = 0
        var afterForwards: [@Sendable () -> Void] = []
    }

    private let state = OSAllocatedUnfairLock(initialState: State())
    private let deadline: VoiceAudioDeadline?

    init(deadline: VoiceAudioDeadline?) {
        self.deadline = deadline
    }

    /// Opens admission with `budget` (worker, while starting). False if it
    /// was already closed, so the start should not continue.
    func open(_ budget: AudioBudget) -> Bool {
        state.withLock { state in
            guard !state.closed else { return false }
            state.budget = budget
            return true
        }
    }

    /// Admits a buffer of `frames` and, if accepted, runs `forward` without
    /// holding the lock. A buffer at or after the deadline is refused
    /// (``AudioAdmission/closed``) and expires the deadline, even if its
    /// timer is late. Before ``open(_:)`` and after ``close()``, `.closed`.
    func admit(frames: UInt64, forward: () -> Void) -> AudioAdmission {
        let pastDeadline = deadline?.hasPassed ?? false
        let admission = state.withLock { state -> AudioAdmission in
            guard !state.closed, var budget = state.budget else { return .closed }
            if pastDeadline { budget.close() }
            let admission = budget.admit(frames: frames)
            state.budget = budget
            if admission == .accept { state.forwarding += 1 }
            return admission
        }
        guard admission == .accept else {
            if pastDeadline { deadline?.expireIfPassed() }
            return admission
        }
        forward()
        let pending = state.withLock { state -> [@Sendable () -> Void] in
            state.forwarding -= 1
            guard state.forwarding == 0, !state.afterForwards.isEmpty else { return [] }
            defer { state.afterForwards = [] }
            return state.afterForwards
        }
        for action in pending { action() }
        return .accept
    }

    /// Stops admission. Never blocks on a forward in progress. Idempotent.
    func close() {
        state.withLock { $0.closed = true }
    }

    /// Closes, then runs `action` once no forward is in progress: right away
    /// on the caller, or on the thread finishing the last forward.
    func close(then action: @escaping @Sendable () -> Void) {
        let runNow = state.withLock { state -> Bool in
            state.closed = true
            guard state.forwarding > 0 else { return true }
            state.afterForwards.append(action)
            return false
        }
        if runNow { action() }
    }
}

/// Main-actor lifecycle of one audio input on a ``VoiceAudioWorker``.
///
/// ``start()`` suspends while the worker starts audio; ``stop()`` never
/// blocks. Stopping or cancelling the starting task at any point leaves the
/// device stopped: a queued start never runs, and a start that is already
/// running is stopped on the worker as soon as it completes. With a
/// ``VoiceAudioDeadline``, the limit is enforced from ``start()`` on without
/// the main actor.
@MainActor
final class VoiceAudioCapture {
    enum State: Equatable {
        case idle
        case starting
        case running
        case stopped
    }

    private(set) var state = State.idle
    private let input: any VoiceAudioInput
    private let worker: VoiceAudioWorker
    private let ticket = VoiceAudioTicket()
    private let deadline: VoiceAudioDeadline?

    init(input: any VoiceAudioInput, worker: VoiceAudioWorker, deadline: VoiceAudioDeadline? = nil) {
        self.input = input
        self.worker = worker
        self.deadline = deadline
    }

    /// Starts audio once.
    /// - Throws: the input's failure, or ``VoiceFailure/startFailed`` if
    ///   stopped or cancelled while starting (the caller no longer wants it).
    func start() async throws(VoiceFailure) {
        precondition(state == .idle, "an audio capture starts once")
        state = .starting
        let ticket = self.ticket
        let input = self.input
        let worker = self.worker
        // Armed before the worker is asked, so a worker blocked by another
        // device still sees the deadline cancel this start.
        deadline?.arm {
            ticket.cancel()
            input.closeAdmission()
            worker.stop(input)
        }
        let outcome = await withTaskCancellationHandler {
            await worker.start(input, ticket: ticket)
        } onCancel: {
            ticket.cancel()
        }
        switch outcome {
        case .started:
            guard state == .starting, !Task.isCancelled else {
                // Stopped or cancelled while the worker was starting: close
                // the late session (idempotent if `stop()` already did).
                stop()
                throw .startFailed
            }
            state = .running
        case .cancelled:
            state = .stopped
            deadline?.disarm()
            throw .startFailed
        case .failed(let failure):
            state = .stopped
            deadline?.disarm()
            throw failure
        }
    }

    /// Stops audio. Idempotent and non-blocking.
    func stop() {
        deadline?.disarm()
        switch state {
        case .idle:
            state = .stopped
        case .starting, .running:
            state = .stopped
            ticket.cancel()
            input.closeAdmission()
            worker.stop(input)
        case .stopped:
            break
        }
    }
}

/// Whether an audio input device exists, probed on the worker queue.
///
/// Capability checks read the last known answer without touching devices on
/// the main actor. Each ``refresh()`` probes again (coalesced) and calls
/// `onChange` on the main actor when the effective answer changes (before
/// the first probe a device is assumed present, so a first `true` is no change).
final class InputDevicePresence: Sendable {
    private struct State {
        var known: Bool?
        var probing = false
        var again = false
    }

    private let state = OSAllocatedUnfairLock(initialState: State())
    private let worker: VoiceAudioWorker
    private let probe: @Sendable () -> Bool
    private let onChange: @Sendable () -> Void

    /// - Parameters:
    ///   - probe: Runs on the worker queue.
    ///   - onChange: Runs on the main queue after the answer changes.
    init(worker: VoiceAudioWorker, probe: @escaping @Sendable () -> Bool, onChange: @escaping @Sendable () -> Void) {
        self.worker = worker
        self.probe = probe
        self.onChange = onChange
    }

    /// The last probed answer, or nil before the first probe completes.
    var lastKnown: Bool? {
        state.withLock { $0.known }
    }

    /// Probes again on the worker. Never blocks; at most one probe is queued.
    func refresh() {
        let shouldStart = state.withLock { state -> Bool in
            if state.probing {
                state.again = true
                return false
            }
            state.probing = true
            return true
        }
        guard shouldStart else { return }
        worker.run { [self] in runProbes() }
    }

    private func runProbes() {
        var changed = false
        while true {
            let present = probe()
            let (didChange, more) = state.withLock { state -> (Bool, Bool) in
                let didChange = (state.known ?? true) != present
                state.known = present
                if state.again {
                    state.again = false
                    return (didChange, true)
                }
                state.probing = false
                return (didChange, false)
            }
            changed = changed || didChange
            if !more { break }
        }
        if changed {
            let onChange = self.onChange
            DispatchQueue.main.async { onChange() }
        }
    }
}

/// Device connect and disconnect observers, held only while voice is in use.
///
/// Registers nothing until ``start()`` and removes everything on ``stop()``
/// and `deinit`, so an inactive Swoop observes no devices.
@MainActor
final class DeviceChangeObserver {
    private let center: NotificationCenter
    private let names: [Notification.Name]
    private let onChange: @Sendable () -> Void
    // Main actor only; `nonisolated(unsafe)` so `deinit` can remove them.
    private nonisolated(unsafe) var observers: [any NSObjectProtocol] = []

    /// - Parameter onChange: Runs on the posting thread.
    init(center: NotificationCenter, names: [Notification.Name], onChange: @escaping @Sendable () -> Void) {
        self.center = center
        self.names = names
        self.onChange = onChange
    }

    deinit {
        for observer in observers { center.removeObserver(observer) }
    }

    var isObserving: Bool { !observers.isEmpty }

    /// Idempotent.
    func start() {
        guard observers.isEmpty else { return }
        let onChange = self.onChange
        observers = names.map { name in
            center.addObserver(forName: name, object: nil, queue: nil) { _ in onChange() }
        }
    }

    /// Idempotent.
    func stop() {
        for observer in observers { center.removeObserver(observer) }
        observers = []
    }
}
