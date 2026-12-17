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
public final class LatestFrameStore: @unchecked Sendable {
    private struct State {
        var pending: (sequence: UInt64, buffer: CVPixelBuffer)?
        /// The claimed frame. Kept after processing ends while it is the newest frame.
        var processing: (sequence: UInt64, buffer: CVPixelBuffer)?
        /// Whether a consumer is still working on `processing`.
        var processingActive = false
        var superseded: UInt64 = 0
    }

    private let lock = OSAllocatedUnfairLock(uncheckedState: State())

    public init() {}

    /// Called from the capture callback for every complete frame.
    public func replacePending(sequence: UInt64, buffer: CVPixelBuffer) {
        let previous: (CVPixelBuffer?, CVPixelBuffer?) = lock.withLockUnchecked { state in
            let old = state.pending?.buffer
            if old != nil { state.superseded += 1 }
            state.pending = (sequence, buffer)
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

    /// Ends processing. The buffer stays reusable while no newer frame is
    /// pending; otherwise it is released.
    public func endProcessing() {
        let released: CVPixelBuffer? = lock.withLockUnchecked { state in
            state.processingActive = false
            guard state.pending != nil else { return nil }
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

    /// Number of pixel buffers currently retained by the app (0...2).
    public var retainedCount: Int {
        lock.withLockUnchecked { ($0.pending == nil ? 0 : 1) + ($0.processing == nil ? 0 : 1) }
    }

    /// Frames replaced before any consumer used them.
    public var supersededCount: UInt64 {
        lock.withLockUnchecked { $0.superseded }
    }
}
