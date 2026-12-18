import os

/// The native cancellation flag and execution generation the dispatcher
/// checks immediately before every effect.
///
/// It is independent of the Accessibility worker, the main actor and the
/// core's event queue: the input observer cancels it synchronously from its
/// own thread, and `AccessibilityService` reads it on the worker right before
/// the single native call. All state sits behind one unfair lock, which is
/// never held during an Accessibility call.
///
/// Dispatch is permitted only while all of these hold:
/// * the gate is armed in ``Phase/acting`` for exactly that generation,
/// * the generation has not been cancelled or superseded,
/// * reliable input observation is reported.
///
/// The gate is the source of truth for cancellation. ``TakeoverMonitor/signals``
/// is a bounded, lossy notification stream; a bridge that misses a signal
/// still sees the cancellation here (``cancellation(forGeneration:)``).
///
/// A focus hand-back (Swoop activating the target before a request that has
/// no armed generation yet) is watched the same way: see ``beginHandBack()``.
public final class DispatchGate: Sendable {
    public enum Phase: Sendable, Equatable {
        /// No task. Input is not acted on.
        case idle
        /// Awaiting approval. Dispatch is suspended. Input other than pointer
        /// travel cancels the generation, as the core's `input` rule does.
        case awaitingApproval
        /// Resolving, Executing or Verifying: any non-exempt input cancels at once.
        case acting
    }

    public enum CancellationReason: Sendable, Equatable {
        /// Physical (or unattributable) mouse, scroll or key input.
        case userInput
        /// Input observation stopped or became unreliable.
        case observationLost
        /// Stop, Escape, mode change or the core asked to cancel.
        case requested
        case sessionEnded
    }

    /// Timing of the input that cancelled a generation, for takeover latency.
    public struct Inhibition: Sendable, Equatable {
        /// When the event happened (the event's own timestamp, uptime
        /// nanoseconds), or the observation time when the source has none.
        public var eventUptimeNanoseconds: UInt64
        /// When the observer received it.
        public var observedUptimeNanoseconds: UInt64
        /// When the gate was inhibited, right after taking the lock.
        public var inhibitedUptimeNanoseconds: UInt64

        /// Event to inhibition. Zero if the clocks disagree.
        public var latencyNanoseconds: UInt64 {
            inhibitedUptimeNanoseconds >= eventUptimeNanoseconds ? inhibitedUptimeNanoseconds - eventUptimeNanoseconds : 0
        }
    }

    public struct State: Sendable, Equatable {
        public var generation: UInt64 = 0
        public var phase: Phase = .idle
        /// Set when the current generation was cancelled. Cleared only by
        /// arming or disarming a strictly newer generation.
        public var cancellation: CancellationReason?
        public var isInputObservationReliable = false
        public var isEnded = false
        /// Set when input cancelled the current generation.
        public var inhibition: Inhibition?
        /// The monitor whose observation currently backs reliability, if any.
        var reliabilityOwner: UInt64?
        /// The focus hand-back being watched, if any.
        var handBack: HandBackWatch?
        var lastHandBack: UInt64 = 0
        /// Tracks takeover across changes of generation, including idle gaps.
        var takeoverRevision: UInt64 = 0
        /// Counts non-exempt key presses observed in any phase, idle
        /// included. Only that a key went down: never which key. Hands-free
        /// compares it across a whole conversation, so typing ends it even
        /// when the ``TakeoverSignal/typing`` notice was dropped or arrives late.
        ///
        /// A Command, Shift, Option or Control press (and Fn's, while the
        /// talk shortcut is a function key) is held until the next key event:
        /// the registered talk shortcut's own key-down (an exempt press the
        /// key filter matched) consumes it, so pressing ⌃⌥ for ⌃⌥K or Fn for
        /// F5 is push to talk, not typing. Any other key-down, or any key
        /// release, counts it. Takeover never waits: a modifier press cancels
        /// acting work at once like every other key.
        public internal(set) var typingRevision: UInt64 = 0
        /// A modifier press not yet counted as typing or consumed by the talk
        /// shortcut. Forgotten when hands-free explicitly starts
        /// (``DispatchGate/typingRevisionForExplicitStart()``).
        var heldModifierPress = false

        mutating func recordTakeover() {
            takeoverRevision &+= 1
            handBack?.takenOver = true
        }

        /// Advances ``typingRevision`` for `input`; true when it did.
        mutating func recordTyping(_ input: ObservedInput, isExempt: Bool) -> Bool {
            guard input.kind == .key else { return false }
            if input.isRelease {
                // A modifier let go without the shortcut's key: it was typing.
                guard heldModifierPress else { return false }
            } else if isExempt {
                // The talk shortcut's own press consumes the modifiers held for it.
                if input.matchesKeyFilter { heldModifierPress = false }
                return false
            } else if input.isModifierPress {
                heldModifierPress = true
                return false
            }
            heldModifierPress = false
            typingRevision &+= 1
            return true
        }
    }

    struct HandBackWatch: Sendable, Equatable {
        var id: UInt64
        var takenOver = false
    }

    private let lock = OSAllocatedUnfairLock(initialState: State())

    public init() {}

    public var state: State { lock.withLock { $0 } }

    /// ``State/typingRevision`` for a hands-free conversation the user
    /// explicitly starts now, sampled in the same step that forgets a held
    /// modifier press: a key that went down before the start is not typing
    /// when it is let go during the conversation. Keys pressed from now on
    /// count as usual. Never touches takeover or cancellation.
    public func typingRevisionForExplicitStart() -> UInt64 {
        lock.withLock { state in
            state.heldModifierPress = false
            return state.typingRevision
        }
    }

    /// Arms the gate for `generation`. Returns false, leaving the gate
    /// unchanged, for an older generation, for a cancelled generation (a
    /// cancelled generation never acts again) or after ``end()``.
    @discardableResult
    public func arm(generation: UInt64, phase: Phase) -> Bool {
        lock.withLock { state in
            guard !state.isEnded, generation >= state.generation else { return false }
            if generation == state.generation, state.cancellation != nil { return false }
            if generation > state.generation {
                state.cancellation = nil
                state.inhibition = nil
            }
            state.generation = generation
            state.phase = phase
            return true
        }
    }

    /// Returns to idle without cancelling (task finished in Ready).
    ///
    /// A strictly newer `generation` supersedes the current one: the gate
    /// moves to that generation, idle, so every authorization of an older
    /// generation is refused from now on and can never be re-armed. An older
    /// generation is ignored.
    public func disarm(generation: UInt64) {
        lock.withLock { state in
            guard !state.isEnded, generation >= state.generation else { return }
            if generation > state.generation {
                state.generation = generation
                state.cancellation = nil
                state.inhibition = nil
            }
            state.phase = .idle
        }
    }

    /// Cancels the current generation. Returns the cancelled generation the
    /// first time, nil if it was already cancelled.
    @discardableResult
    public func cancel(_ reason: CancellationReason) -> UInt64? {
        lock.withLock { state in
            guard state.cancellation == nil else { return nil }
            state.cancellation = reason
            state.phase = .idle
            return state.generation
        }
    }

    /// Why `generation` can no longer act, if the gate cancelled it. Nil when
    /// it was not cancelled (it may still be idle or superseded). Use it to
    /// reconcile with the core when a ``TakeoverSignal`` may have been dropped.
    public func cancellation(forGeneration generation: UInt64) -> CancellationReason? {
        lock.withLock { state in
            if state.isEnded { return state.cancellation ?? .sessionEnded }
            return state.generation == generation ? state.cancellation : nil
        }
    }

    /// Records whether input observation is reliable. Losing it cancels any
    /// generation that is not idle and blocks dispatch until restored.
    /// Overrides any monitor's ownership of the flag.
    @discardableResult
    public func setInputObservationReliable(_ reliable: Bool) -> UInt64? {
        lock.withLock { state in
            state.reliabilityOwner = nil
            return Self.apply(reliable, to: &state)
        }
    }

    /// The monitor path: only the monitor that made observation reliable can
    /// withdraw it, so tearing down a replaced monitor never affects its successor.
    func setInputObservationReliable(_ reliable: Bool, owner: UInt64) -> UInt64? {
        lock.withLock { state in
            if reliable {
                state.reliabilityOwner = owner
            } else {
                guard state.reliabilityOwner == nil || state.reliabilityOwner == owner else { return nil }
                state.reliabilityOwner = nil
            }
            return Self.apply(reliable, to: &state)
        }
    }

    private static func apply(_ reliable: Bool, to state: inout State) -> UInt64? {
        state.isInputObservationReliable = reliable
        if !reliable { state.recordTakeover() }
        guard !reliable, state.phase != .idle, state.cancellation == nil else { return nil }
        state.cancellation = .observationLost
        state.phase = .idle
        return state.generation
    }

    /// Starts watching a focus hand-back, before the target is activated for a
    /// request, Resume or spoken request that has no armed generation yet.
    /// Until ``endHandBack(_:)``, any non-exempt input other than pointer
    /// travel (the awaiting-approval rule), losing reliable observation or
    /// ``end()`` takes it over. It never depends on ``TakeoverMonitor/signals``.
    /// A newer watch replaces this one, which then counts as taken over.
    ///
    /// Returns nil, watching nothing, when input observation is not reliable
    /// now or the session ended: the hand-back must not start.
    public func beginHandBack() -> UInt64? {
        lock.withLock { state in
            guard !state.isEnded, state.isInputObservationReliable else { return nil }
            state.lastHandBack &+= 1
            state.handBack = HandBackWatch(id: state.lastHandBack)
            return state.lastHandBack
        }
    }

    /// Whether hand-back `id` is still watched and nothing took it over.
    public func handBackIsClear(_ id: UInt64) -> Bool {
        lock.withLock { $0.handBack == HandBackWatch(id: id) }
    }

    /// Stops watching hand-back `id`. Returns whether it stayed clear.
    @discardableResult
    public func endHandBack(_ id: UInt64) -> Bool {
        lock.withLock { state in
            guard state.handBack?.id == id else { return false }
            defer { state.handBack = nil }
            return state.handBack?.takenOver == false
        }
    }

    /// Ends the session: cancels and refuses every later arm.
    public func end() {
        lock.withLock { state in
            state.recordTakeover()
            state.isEnded = true
            if state.cancellation == nil { state.cancellation = .sessionEnded }
            state.phase = .idle
        }
    }

    /// The check at the native dispatch boundary: nil when `generation` may
    /// dispatch now, otherwise why not.
    public func refusal(forGeneration generation: UInt64) -> DispatchRefusal? {
        lock.withLock { state in
            if state.isEnded || state.generation != generation || state.cancellation != nil { return .cancelled }
            if !state.isInputObservationReliable { return .inputObservationUnavailable }
            if state.phase != .acting { return .notArmed }
            return nil
        }
    }

    /// The check at the provider send boundary: whether work of `generation`
    /// may still leave Swoop. True only while `generation` is the gate's
    /// current generation, it was not cancelled and the session did not end.
    /// Unlike ``refusal(forGeneration:)`` it ignores the phase (a send follows
    /// an approval or a text review) and does not need reliable observation
    /// (losing it cancels the generation anyway). Unlike
    /// ``cancellation(forGeneration:)`` a generation that was cancelled and
    /// then superseded by a newer one stays refused. Never blocks.
    public func permitsRemoteSend(forGeneration generation: UInt64) -> Bool {
        lock.withLock { state in
            !state.isEnded && state.generation == generation && state.cancellation == nil
        }
    }

    /// The observer's decision, as one atomic step: while acting, any
    /// non-exempt input cancels; while awaiting approval, any non-exempt input
    /// except pointer travel cancels (the core's `input` rule). Returns the
    /// phase the input arrived in and the generation it cancelled, if any,
    /// from the same lock acquisition, with the generation the input arrived
    /// in (whether or not it cancelled it). A watched focus hand-back follows
    /// the awaiting-approval rule, whatever the phase. A non-exempt key press
    /// also advances ``State/typingRevision``, whatever the phase (`typed`).
    func handleInput(_ input: ObservedInput, isExempt: Bool, now: @Sendable () -> UInt64)
        -> (phase: Phase, generation: UInt64, cancelled: UInt64?, typed: Bool) {
        lock.withLock { state in
            let phase = state.phase, generation = state.generation
            if !isExempt, input.kind != .pointerMove { state.recordTakeover() }
            let typed = state.recordTyping(input, isExempt: isExempt)
            guard state.cancellation == nil, !isExempt else { return (phase, generation, nil, typed) }
            switch phase {
            case .idle: return (phase, generation, nil, typed)
            case .awaitingApproval: if input.kind == .pointerMove { return (phase, generation, nil, typed) }
            case .acting: break
            }
            state.cancellation = .userInput
            state.phase = .idle
            state.inhibition = Inhibition(eventUptimeNanoseconds: input.eventUptimeNanoseconds ?? input.uptimeNanoseconds,
                                          observedUptimeNanoseconds: input.uptimeNanoseconds,
                                          inhibitedUptimeNanoseconds: now())
            return (phase, generation, generation, typed)
        }
    }
}
