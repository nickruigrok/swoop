import os

/// Tracks which native capture stream is current.
///
/// Native start is asynchronous, so Stop or a replacement start can land
/// while a start is suspended. Every start and stop bumps a generation; a
/// start that returns after its generation was superseded stops the stream it
/// started and throws `CancellationError`, so nothing keeps running and an
/// old start's error never reaches a replacement. Callbacks run their side
/// effects through ``ifCurrent(_:_:)`` so an old stream cannot write buffers
/// after Stop released them.
final class NativeStreamLifecycle<Stream: AnyObject>: @unchecked Sendable {
    private struct State {
        var current: Stream?
        var generation: UInt64 = 0
    }

    private let lock = OSAllocatedUnfairLock(uncheckedState: State())

    /// Makes `stream` current and starts it. A previously current stream is stopped first.
    /// - Throws: `CancellationError` if Stop or another start superseded this
    ///   start while it was suspended (the stream is stopped before returning),
    ///   otherwise the error `start` threw.
    func start(
        _ stream: Stream,
        start: (Stream) async throws -> Void,
        stop: (Stream) async -> Void
    ) async throws {
        let (generation, previous) = lock.withLockUnchecked { state in
            state.generation &+= 1
            let previous = state.current
            state.current = stream
            return (state.generation, previous)
        }
        if let previous { await stop(previous) }
        do {
            try await start(stream)
        } catch {
            let superseded = lock.withLockUnchecked { state in
                guard state.generation == generation else { return true }
                state.current = nil
                return false
            }
            if superseded {
                await stop(stream)
                throw CancellationError()
            }
            throw error
        }
        if lock.withLockUnchecked({ $0.generation != generation }) {
            // Stopped or replaced while starting: stop exactly the stream this call started.
            await stop(stream)
            throw CancellationError()
        }
    }

    /// Detaches the current stream and returns it so the caller can stop it.
    /// A start still in progress will stop its own stream when it returns.
    func detach() -> Stream? {
        lock.withLockUnchecked { state in
            state.generation &+= 1
            let current = state.current
            state.current = nil
            return current
        }
    }

    /// Detaches `stream` only if it is current (for example when the system stopped it).
    func detach(ifCurrent stream: Stream) -> Bool {
        lock.withLockUnchecked { state in
            guard state.current === stream else { return false }
            state.generation &+= 1
            state.current = nil
            return true
        }
    }

    var current: Stream? {
        lock.withLockUnchecked { $0.current }
    }

    /// Runs `body` only while `stream` is current, atomically with respect to
    /// start and stop. Returns nil for any other stream.
    func ifCurrent<T>(_ stream: Stream, _ body: () -> T) -> T? {
        lock.withLockUnchecked { state in
            guard state.current === stream else { return nil }
            return body()
        }
    }
}
