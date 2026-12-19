import CoreVideo
import os

/// Holds at most one pending and one processing pixel buffer.
///
/// The capture callback replaces the pending buffer with the newest complete
/// frame (releasing the superseded one immediately). A consumer moves the
/// pending buffer into processing while it works. When it is done, the buffer
/// stays retained as the newest frame's pixels until a newer frame arrives, so
/// a consumer that reattaches to a static window (which produces no new
/// complete frames) can claim the same frame again. Damage is tracked by the
/// core, so dropping intermediate pixels loses nothing.
///
/// Each frame can carry the host time it was presented at (see
/// ``presentationTime(ofClaimed:)``), so a consumer can tell whether its
/// pixels are newer than a given instant. A consumer that never reuses older
/// pixels turns retention off between uses (``setRetaining(_:)``).
public final class LatestFrameStore: @unchecked Sendable {
    private struct Frame {
        let sequence: UInt64
        let buffer: CVPixelBuffer
        /// `mach_absolute_time` units, nil when the capture had no trustworthy one.
        let presentationTime: UInt64?
    }

    private struct State {
        var pending: Frame?
        /// The claimed frame. Kept after processing ends while it is the newest frame.
        var processing: Frame?
        /// Whether a consumer is still working on `processing`.
        var processingActive = false
        var superseded: UInt64 = 0
        var retaining = true
    }

    private let lock = OSAllocatedUnfairLock(uncheckedState: State())

    public init() {}

    /// Called from the capture callback for every complete frame.
    /// - Parameter presentationTime: When the frame was presented, in
    ///   `mach_absolute_time` units; nil when the capture can't vouch for it.
    ///   While retention is off the buffer is released at once.
    public func replacePending(sequence: UInt64, buffer: CVPixelBuffer, presentationTime: UInt64? = nil) {
        let previous: (CVPixelBuffer?, CVPixelBuffer?) = lock.withLockUnchecked { state in
            let old = state.pending?.buffer
            if old != nil { state.superseded += 1 }
            state.pending = state.retaining ? Frame(sequence: sequence, buffer: buffer, presentationTime: presentationTime) : nil
            // Finished pixels of an older frame are no longer reusable.
            var idle: CVPixelBuffer?
            if !state.processingActive {
                idle = state.processing?.buffer
                state.processing = nil
            }
            return (old, idle)
        }
        _ = previous // released here, outside the lock
    }

    public enum Claim {
        /// The buffer of exactly the requested frame, now held as processing.
        case claimed(CVPixelBuffer)
        /// A newer frame replaced the requested one before it was claimed.
        case superseded(by: UInt64)
        /// The requested frame's pixels are not retained (released or never stored).
        case missing
    }

    /// Atomically moves the pending buffer into processing if it belongs to
    /// frame `sequence`, so an observation is only ever processed with its own
    /// pixels. A previous processing buffer is released. Any other pending
    /// buffer is left in place for the observation it belongs to.
    ///
    /// The processing (or finished) buffer of frame `sequence` can be claimed
    /// again, for example after a consumer reattached while the window was static.
    public func claim(sequence: UInt64) -> Claim {
        let (claim, released): (Claim, CVPixelBuffer?) = lock.withLockUnchecked { state in
            if let pending = state.pending, pending.sequence == sequence {
                let old = state.processing?.buffer
                state.processing = pending
                state.processingActive = true
                state.pending = nil
                return (.claimed(pending.buffer), old)
            }
            if let processing = state.processing, processing.sequence == sequence {
                state.processingActive = true
                return (.claimed(processing.buffer), nil)
            }
            if let pending = state.pending, pending.sequence > sequence {
                return (.superseded(by: pending.sequence), nil)
            }
            return (.missing, nil)
        }
        _ = released // released here, outside the lock
        return claim
    }

    /// The presentation time of frame `sequence` while it is claimed (or
    /// finished and still retained), nil when it has none or isn't held.
    public func presentationTime(ofClaimed sequence: UInt64) -> UInt64? {
        lock.withLockUnchecked { state in
            guard let processing = state.processing, processing.sequence == sequence else { return nil }
            return processing.presentationTime
        }
    }

    /// Turns retention of new frames on or off. Off, every buffer not being
    /// processed is released now, and new frames are released as they arrive
    /// (their samples still reach the core, which tracks their damage).
    public func setRetaining(_ retaining: Bool) {
        let released: (Frame?, Frame?) = lock.withLockUnchecked { state in
            state.retaining = retaining
            guard !retaining else { return (nil, nil) }
            let pending = state.pending
            state.pending = nil
            var idle: Frame?
            if !state.processingActive {
                idle = state.processing
                state.processing = nil
            }
            return (pending, idle)
        }
        _ = released
    }

    /// Ends processing. The buffer stays reusable while no newer frame is
    /// pending and retention is on; otherwise it is released.
    public func endProcessing() {
        let released: CVPixelBuffer? = lock.withLockUnchecked { state in
            state.processingActive = false
            guard state.pending != nil || !state.retaining else { return nil }
            let old = state.processing?.buffer
            state.processing = nil
            return old
        }
        _ = released
    }

    /// Releases every retained buffer (session end, stop or cancellation).
    public func releaseAll() {
        let released = lock.withLockUnchecked { state in
            let old = (state.pending, state.processing)
            state.pending = nil
            state.processing = nil
            state.processingActive = false
            return old
        }
        _ = released
    }

    /// Whether new frames are retained (see ``setRetaining(_:)``).
    public var isRetaining: Bool {
        lock.withLockUnchecked { $0.retaining }
    }

    /// Number of pixel buffers currently retained by the app (0...2).
    public var retainedCount: Int {
        lock.withLockUnchecked { ($0.pending == nil ? 0 : 1) + ($0.processing == nil ? 0 : 1) }
    }

    /// Frames replaced before any consumer used them.
    public var supersededCount: UInt64 {
        lock.withLockUnchecked { $0.superseded }
    }
}
