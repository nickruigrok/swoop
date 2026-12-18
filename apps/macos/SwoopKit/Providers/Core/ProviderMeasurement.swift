import Foundation
import os

/// Token counts exactly as the provider reported them in its response. Not
/// billed tokens and not a price: nothing here is estimated, derived or
/// completed from other fields. A count the provider did not report, or
/// reported in an unexpected shape, is `nil`.
public struct ProviderTokenUsage: Hashable, Sendable {
    public var inputTokens: Int?
    public var outputTokens: Int?
    public var totalTokens: Int?
    /// Part of `inputTokens` the provider reported as served from its cache.
    public var cachedInputTokens: Int?
    /// Part of `outputTokens` the provider reported as reasoning.
    public var reasoningOutputTokens: Int?

    public init(inputTokens: Int? = nil, outputTokens: Int? = nil, totalTokens: Int? = nil,
                cachedInputTokens: Int? = nil, reasoningOutputTokens: Int? = nil) {
        self.inputTokens = inputTokens
        self.outputTokens = outputTokens
        self.totalTokens = totalTokens
        self.cachedInputTokens = cachedInputTokens
        self.reasoningOutputTokens = reasoningOutputTokens
    }

    /// Reads a Responses API `usage` object. Returns `nil` unless at least one
    /// count is a non-negative JSON integer.
    init?(responsesUsage value: Any?) {
        guard let object = value as? [String: Any] else { return nil }
        let input = object["input_tokens_details"] as? [String: Any]
        let output = object["output_tokens_details"] as? [String: Any]
        self.init(inputTokens: Self.count(object["input_tokens"]), outputTokens: Self.count(object["output_tokens"]),
                  totalTokens: Self.count(object["total_tokens"]), cachedInputTokens: Self.count(input?["cached_tokens"]),
                  reasoningOutputTokens: Self.count(output?["reasoning_tokens"]))
        guard self != ProviderTokenUsage() else { return nil }
    }

    /// A non-negative integer; booleans, fractions and strings are not counts.
    static func count(_ value: Any?) -> Int? {
        guard let number = value as? NSNumber, CFGetTypeID(number) == CFNumberGetTypeID(),
              !CFNumberIsFloatType(number) else { return nil }
        let count = number.int64Value
        guard count >= 0, NSNumber(value: count) == number else { return nil }
        return Int(exactly: count)
    }
}

/// A synchronous check of the caller's own state at the send boundary: nil
/// while the request may still leave, otherwise why it must not. It is asked
/// with no lock held and must not block or suspend. A session uses it to ask
/// its ``DispatchGate`` whether the task that prepared the payload was taken
/// over (or superseded) meanwhile, without waiting for any notification.
public typealias ProviderSendAdmission = @Sendable () -> ProviderFailure?

/// What one transfer reported, as monotonic nanoseconds of the observer's
/// clock. Only events the transport or provider actually reported; a field
/// is `nil` when the transport cannot observe it.
public struct ProviderTransferMarks: Hashable, Sendable {
    /// The transport handed the request to the HTTP stack.
    public var requestStarted: UInt64?
    /// The HTTP stack reported the last request body byte written.
    public var bodySent: UInt64?
    /// Request body bytes the HTTP stack reported as written (the largest value reported).
    public var sentBodyBytes: Int64?
    /// Response status and headers were available to the transport.
    public var responseStarted: UInt64?
    /// Token counts the provider reported in its response.
    public var usage: ProviderTokenUsage?

    public init() {}
}

/// Collects measurements for exactly one transfer. Create one per request:
/// marks are never shared between requests, so concurrent or late transfers
/// cannot change each other's numbers. Once ``seal()`` is called later
/// reports are ignored. Holds counters and timestamps only, never content.
public final class ProviderTransferObserver: Sendable {
    private struct State {
        var marks = ProviderTransferMarks()
        var sealed = false
        /// Monotonic instants after which the request must not be sent.
        var approvalExpires: UInt64?
        var deadline: UInt64?
        /// The caller's own check, asked last.
        var admission: ProviderSendAdmission?
    }

    private let clock: any ProviderClock
    private let state = OSAllocatedUnfairLock(initialState: State())

    public init(clock: any ProviderClock = SystemProviderClock()) {
        self.clock = clock
    }

    /// The marks so far.
    public var marks: ProviderTransferMarks { state.withLock { $0.marks } }

    /// Freezes the marks and returns them. Later reports change nothing.
    @discardableResult
    public func seal() -> ProviderTransferMarks {
        state.withLock { state in
            state.sealed = true
            return state.marks
        }
    }

    /// Limits when the transfer may still start: not at or after
    /// `approvalExpires` (the prepared payload's approval window) and not at
    /// or after `deadline` (the request deadline), and not once `admission`
    /// refuses. Set by the coordinator.
    func limitSend(approvalExpires: UInt64, deadline: UInt64, admission: ProviderSendAdmission? = nil) {
        state.withLock { state in
            state.approvalExpires = approvalExpires
            state.deadline = deadline
            state.admission = admission
        }
    }

    /// Called immediately before the request leaves, after any credential
    /// lookup: by the coordinator before it hands the body to the adapter, by
    /// an adapter after its credential lookup and by the transport right
    /// before the HTTP stack gets the request. Throws `.cancelled` once the
    /// transfer was sealed (its result is no longer awaited), `.timedOut` at
    /// or after the deadline, `.superseded` at or after the approval's expiry
    /// and the admission's own failure when it refuses (checked synchronously
    /// on every call, so a takeover is seen even if nobody was told).
    public func admitSend() throws(ProviderFailure) {
        let now = clock.now()
        let (sealed, expires, deadline, admission) = state.withLock {
            ($0.sealed, $0.approvalExpires, $0.deadline, $0.admission)
        }
        if sealed { throw .cancelled }
        if let deadline, now >= deadline { throw .timedOut }
        if let expires, now >= expires { throw .superseded }
        if let refusal = admission?() { throw refusal }
    }

    public func markRequestStarted() {
        let now = clock.now()
        record { if $0.requestStarted == nil { $0.requestStarted = now } }
    }

    /// Upload progress as reported by the HTTP stack. The body counts as sent
    /// once `totalBytes` reaches the expected length (`expectedBytes`, or the
    /// known body length if the stack reports none).
    public func markBodySent(totalBytes: Int64, expectedBytes: Int64, knownBodyBytes: Int64? = nil) {
        guard totalBytes >= 0 else { return }
        let now = clock.now()
        let target = expectedBytes > 0 ? expectedBytes : (knownBodyBytes ?? 0)
        record { marks in
            marks.sentBodyBytes = max(marks.sentBodyBytes ?? 0, totalBytes)
            if target > 0, totalBytes >= target, marks.bodySent == nil { marks.bodySent = now }
        }
    }

    public func markResponseStarted() {
        let now = clock.now()
        record { if $0.responseStarted == nil { $0.responseStarted = now } }
    }

    /// The first usage reported for this transfer is kept.
    public func report(usage: ProviderTokenUsage) {
        record { if $0.usage == nil { $0.usage = usage } }
    }

    private func record(_ change: @Sendable (inout ProviderTransferMarks) -> Void) {
        state.withLock { state in
            guard !state.sealed else { return }
            change(&state.marks)
        }
    }
}
