import Darwin
import Dispatch

/// Session-relative monotonic time in nanoseconds, matching the core's clock.
public struct SessionClock: Sendable {
    /// Uptime (in nanoseconds) at which the session started.
    public let origin: UInt64

    public init(origin: UInt64 = DispatchTime.now().uptimeNanoseconds) {
        self.origin = origin
    }

    public func now() -> UInt64 {
        Self.relative(DispatchTime.now().uptimeNanoseconds, origin: origin)
    }

    /// Converts a `mach_absolute_time` value (as reported by ScreenCaptureKit
    /// display times) to session-relative nanoseconds. Times before the
    /// session start clamp to zero.
    public func relative(machAbsoluteTime: UInt64) -> UInt64 {
        Self.relative(Self.nanoseconds(machAbsoluteTime: machAbsoluteTime), origin: origin)
    }

    static func relative(_ uptime: UInt64, origin: UInt64) -> UInt64 {
        uptime >= origin ? uptime - origin : 0
    }

    private static let timebase: mach_timebase_info_data_t = {
        var info = mach_timebase_info_data_t()
        mach_timebase_info(&info)
        return info
    }()

    /// `mach_absolute_time` units in `nanoseconds` (rounded down).
    static func machUnits(nanoseconds: UInt64) -> UInt64 {
        let info = timebase
        guard info.numer != 0 else { return nanoseconds }
        let (high, low) = nanoseconds.multipliedFullWidth(by: UInt64(info.denom))
        let (quotient, _) = UInt64(info.numer).dividingFullWidth((high, low))
        return quotient
    }

    static func nanoseconds(machAbsoluteTime: UInt64) -> UInt64 {
        let info = timebase
        guard info.denom != 0 else { return machAbsoluteTime }
        let (high, low) = machAbsoluteTime.multipliedFullWidth(by: UInt64(info.numer))
        let (quotient, _) = UInt64(info.denom).dividingFullWidth((high, low))
        return quotient
    }
}

/// Keeps capture timestamps monotonic for one session.
///
/// ScreenCaptureKit reports a display time for most samples. When it is
/// missing the adapter falls back to the current time, which can be later
/// than the display time of the next sample; reported as is, that newer
/// sample would look older and be rejected as stale. Times therefore never
/// move backwards: an earlier candidate is raised to the latest time issued.
public struct CaptureTimeline: Sendable {
    public private(set) var latest: UInt64?

    public init() {}

    /// Returns `candidate`, or the latest issued time if `candidate` is earlier.
    public mutating func next(_ candidate: UInt64) -> UInt64 {
        let time = max(candidate, latest ?? 0)
        latest = time
        return time
    }

    /// Age of a frame captured at `frameTime`, saturating at zero when the frame
    /// time is not before `now` (clock inversion or a raised timestamp).
    public static func age(now: UInt64, frameTime: UInt64) -> UInt64 {
        now >= frameTime ? now - frameTime : 0
    }
}
