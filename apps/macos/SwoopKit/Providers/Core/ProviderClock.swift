import Dispatch

/// Monotonic time for deadlines. Injected so tests control time.
public protocol ProviderClock: Sendable {
    /// Monotonic nanoseconds.
    func now() -> UInt64
    /// Returns at or after `deadline`, or throws `CancellationError`.
    func sleep(until deadline: UInt64) async throws
}

extension ProviderClock {
    public func deadline(after duration: Duration) -> UInt64 {
        let (seconds, attoseconds) = duration.components
        let nanoseconds = UInt64(max(0, seconds)) &* 1_000_000_000 &+ UInt64(max(0, attoseconds) / 1_000_000_000)
        let (sum, overflow) = now().addingReportingOverflow(nanoseconds)
        return overflow ? .max : sum
    }
}

/// The system's monotonic uptime clock.
public struct SystemProviderClock: ProviderClock {
    public init() {}

    public func now() -> UInt64 { DispatchTime.now().uptimeNanoseconds }

    /// `Task.sleep` measures a different clock than uptime (it keeps running
    /// while the Mac sleeps), so it can return before the uptime deadline.
    /// Sleep again until the monotonic deadline has really passed.
    public func sleep(until deadline: UInt64) async throws {
        while true {
            let current = now()
            guard deadline > current else { return }
            try await Task.sleep(nanoseconds: deadline - current)
        }
    }
}
