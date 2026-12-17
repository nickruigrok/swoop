
/// Events a capture engine reports for one recording. Engines deliver them on
/// the main actor, in order.
public enum SpeechCaptureEvent: Sendable, Equatable {
    /// Ephemeral best guess so far. For display only; never submitted.
    case partial(String)
    /// The recognizer's final result. Only accepted after the trigger is released.
    case final(String)
    /// The recording cannot complete. The engine has already stopped audio.
    case failed(VoiceFailure)
}

/// A running recording. Both calls are idempotent; after either, the engine
/// must stop the microphone promptly.
@MainActor
public protocol SpeechCaptureHandle: AnyObject {
    /// Stops audio input and asks the recognizer for its final result.
    func finishAudio()
    /// Stops audio input and recognition and discards everything. No further
    /// events are delivered.
    func cancel()
}

/// Local speech capture: microphone plus on-device recognition.
///
/// Implementations must never fall back to network recognition, must never
/// show a permission prompt except from ``requestAuthorization(for:)``, and
/// must not touch audio hardware until ``startCapture(configuration:events:)``.
@MainActor
public protocol SpeechCaptureEngine: AnyObject {
    /// Called on the main actor when the capability may have changed without
    /// a user action (for example an input device was connected). The
    /// controller sets it and re-reads ``capability(for:)``.
    var capabilityDidChange: (@MainActor () -> Void)? { get set }

    /// Current capability, computed without prompting and without blocking
    /// on audio hardware.
    func capability(for configuration: VoiceConfiguration) -> VoiceCapability

    /// Whether a session uses voice. While false the engine holds no device
    /// observers and starts no background work of its own. The controller
    /// calls it from ``PushToTalkController/beginSession()`` and
    /// ``PushToTalkController/endSession()``. Defaults to doing nothing.
    func setInUse(_ inUse: Bool)

    /// Shows the system prompts for any permission that has not been asked
    /// yet, one at a time, and returns the resulting capability. Call only
    /// from an explicit user action. Never re-prompts after a denial.
    func requestAuthorization(for configuration: VoiceConfiguration) async -> VoiceCapability

    /// Opens the microphone and starts on-device recognition. If the calling
    /// task is cancelled, the engine must leave the microphone closed (now,
    /// or as soon as a device start in progress completes).
    ///
    /// `configuration.recordingLimitNanoseconds` is the time left for this
    /// press, measured from this call. At that deadline the engine must stop
    /// accepting audio and begin stopping the device without waiting for the
    /// main actor, then deliver `.failed(.recordingLimitReached)` (or throw
    /// it, if still starting).
    /// - Throws: ``VoiceFailure``.
    func startCapture(
        configuration: VoiceConfiguration,
        events: @escaping @MainActor (SpeechCaptureEvent) -> Void
    ) async throws(VoiceFailure) -> any SpeechCaptureHandle
}

extension SpeechCaptureEngine {
    public func setInUse(_ inUse: Bool) {}
}

/// Work scheduled by a ``VoiceScheduler``.
@MainActor
public protocol VoiceScheduledWork: AnyObject {
    func cancel()
}

/// A monotonic clock and one-shot timers, injected so tests control time.
///
/// Timers may fire late (a busy main actor, a suspended task). The controller
/// therefore also compares ``now`` against each deadline whenever anything
/// happens, so a late timer can never let a result through after its deadline.
@MainActor
public protocol VoiceScheduler: AnyObject {
    /// Monotonic nanoseconds on the same clock the timers use.
    var now: UInt64 { get }
    /// Runs `action` on the main actor after `nanoseconds`, unless cancelled.
    func schedule(afterNanoseconds nanoseconds: UInt64, _ action: @escaping @MainActor () -> Void) -> any VoiceScheduledWork
}

/// Production scheduler: continuous clock and cancellable sleeping tasks (no polling).
///
/// Both ``now`` and the timers use `ContinuousClock`, which keeps counting
/// through system sleep, so a held trigger cannot outlive the limit across a
/// sleep and the deadline checks agree with the timers.
@MainActor
public final class TaskVoiceScheduler: VoiceScheduler {
    private final class Work: VoiceScheduledWork {
        var task: Task<Void, Never>?
        func cancel() {
            task?.cancel()
            task = nil
        }
    }

    private let clock = ContinuousClock()
    private let origin: ContinuousClock.Instant

    public init() {
        origin = clock.now
    }

    public var now: UInt64 { Self.nanoseconds(origin.duration(to: clock.now)) }

    public func schedule(afterNanoseconds nanoseconds: UInt64, _ action: @escaping @MainActor () -> Void) -> any VoiceScheduledWork {
        let work = Work()
        let deadline = clock.now.advanced(by: .nanoseconds(Int64(clamping: nanoseconds)))
        work.task = Task { @MainActor in
            try? await Task.sleep(until: deadline, clock: .continuous)
            guard !Task.isCancelled else { return }
            action()
        }
        return work
    }

    /// Whole nanoseconds in `duration`, clamped to `0...UInt64.max`.
    nonisolated static func nanoseconds(_ duration: Duration) -> UInt64 {
        // Both components share the duration's sign.
        let (seconds, attoseconds) = duration.components
        guard seconds >= 0, attoseconds >= 0 else { return 0 }
        let (whole, overflow) = UInt64(seconds).multipliedReportingOverflow(by: 1_000_000_000)
        guard !overflow else { return .max }
        let (sum, carry) = whole.addingReportingOverflow(UInt64(attoseconds / 1_000_000_000))
        return carry ? .max : sum
    }
}
