import os

/// What to do with one captured audio buffer.
public enum AudioAdmission: Sendable, Equatable {
    /// Forward the buffer to the recognizer.
    case accept
    /// The budget was just exceeded: drop the buffer and discard the command.
    case overflow
    /// Capture already ended or overflowed: drop the buffer silently.
    case closed
}

/// Bounds how much audio one recording may hand to the recognizer.
///
/// The total covers the recording limit plus one second of slack for tap
/// latency. A single buffer longer than one second means the audio thread
/// stalled or the format is wrong; that also counts as overflow. After an
/// overflow every later buffer is ``AudioAdmission/closed``, so the overflow
/// is reported once and nothing more is retained.
public struct AudioBudget: Sendable, Equatable {
    public let maxTotalFrames: UInt64
    public let maxFramesPerBuffer: UInt64
    public private(set) var admittedFrames: UInt64 = 0
    public private(set) var isClosed = false

    public init(maxTotalFrames: UInt64, maxFramesPerBuffer: UInt64) {
        self.maxTotalFrames = maxTotalFrames
        self.maxFramesPerBuffer = maxFramesPerBuffer
    }

    /// A budget for `limitNanoseconds` of audio at `sampleRate`, plus one second.
    public init(sampleRate: Double, limitNanoseconds: UInt64) {
        let rate = sampleRate.isFinite && sampleRate > 0 ? sampleRate : 0
        let seconds = Double(limitNanoseconds) / 1_000_000_000 + 1
        self.init(
            maxTotalFrames: UInt64((rate * seconds).rounded(.up)),
            maxFramesPerBuffer: UInt64(rate.rounded(.up))
        )
    }

    public mutating func admit(frames: UInt64) -> AudioAdmission {
        guard !isClosed else { return .closed }
        let (total, overflowed) = admittedFrames.addingReportingOverflow(frames)
        guard frames <= maxFramesPerBuffer, !overflowed, total <= maxTotalFrames else {
            isClosed = true
            return .overflow
        }
        admittedFrames = total
        return .accept
    }

    /// Ends admission without an overflow (Release, Cancel).
    public mutating func close() {
        isClosed = true
    }
}

/// Thread-safe budget shared across threads. ``VoiceAudioAdmission`` builds
/// the realtime tap's admission on the same rules without holding a lock
/// while audio is forwarded.
final class AudioTapGate: Sendable {
    private let budget: OSAllocatedUnfairLock<AudioBudget>

    init(_ budget: AudioBudget) {
        self.budget = OSAllocatedUnfairLock(initialState: budget)
    }

    func admit(frames: UInt64) -> AudioAdmission {
        budget.withLock { $0.admit(frames: frames) }
    }

    func close() {
        budget.withLock { $0.close() }
    }
}
