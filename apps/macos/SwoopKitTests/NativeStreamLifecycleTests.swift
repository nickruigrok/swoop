import CoreVideo
import Foundation
import os
import Testing
@testable import SwoopKit

/// Suspends callers until opened. Opening is permanent.
final class Gate: @unchecked Sendable {
    private let state = OSAllocatedUnfairLock(initialState: (open: false, waiters: [CheckedContinuation<Void, Never>]()))

    func wait() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let resumeNow = state.withLock { state in
                if state.open { return true }
                state.waiters.append(continuation)
                return false
            }
            if resumeNow { continuation.resume() }
        }
    }

    func open() {
        let waiters = state.withLock { state in
            state.open = true
            defer { state.waiters = [] }
            return state.waiters
        }
        for waiter in waiters { waiter.resume() }
    }
}

/// A stand-in for a native stream whose start completes only when released.
final class DelayedNativeStream: @unchecked Sendable {
    struct StartFailed: Error {}

    let entered = Gate()
    let release = Gate()
    private let state = OSAllocatedUnfairLock(initialState: (running: false, stops: 0))
    private let failStart: Bool

    init(delayed: Bool = true, failStart: Bool = false) {
        self.failStart = failStart
        if !delayed { release.open() }
    }

    var running: Bool { state.withLock { $0.running } }
    var stops: Int { state.withLock { $0.stops } }

    func start() async throws {
        entered.open()
        await release.wait()
        if failStart { throw StartFailed() }
        state.withLock { $0.running = true }
    }

    func stop() async {
        state.withLock { $0.running = false; $0.stops += 1 }
    }
}

private func pixelBuffer() throws -> CVPixelBuffer {
    var buffer: CVPixelBuffer?
    #expect(CVPixelBufferCreate(nil, 64, 64, kCVPixelFormatType_32BGRA, nil, &buffer) == kCVReturnSuccess)
    return try #require(buffer)
}

@Suite("Native stream lifecycle (delayed native start)")
struct NativeStreamLifecycleTests {
    private func start(_ stream: DelayedNativeStream, on lifecycle: NativeStreamLifecycle<DelayedNativeStream>) async throws {
        try await lifecycle.start(stream, start: { try await $0.start() }, stop: { await $0.stop() })
    }

    @Test("Stop while the native start is suspended stops that stream when the start returns")
    func stopDuringStart() async throws {
        let lifecycle = NativeStreamLifecycle<DelayedNativeStream>()
        let stream = DelayedNativeStream()
        let starting = Task { try await start(stream, on: lifecycle) }
        await stream.entered.wait()

        // What WindowCaptureService.stopCapture does.
        if let detached = lifecycle.detach() { await detached.stop() }
        #expect(lifecycle.current == nil)
        stream.release.open()

        await #expect(throws: CancellationError.self) { try await starting.value }
        #expect(stream.running == false, "the stream that finished starting after Stop is stopped")
        #expect(lifecycle.current == nil)
    }

    @Test("A replaced start stops only its own stream and its error never reaches the replacement")
    func replacementDuringStart() async throws {
        let lifecycle = NativeStreamLifecycle<DelayedNativeStream>()
        let late = DelayedNativeStream()
        let lateStart = Task { try await start(late, on: lifecycle) }
        await late.entered.wait()

        let failing = DelayedNativeStream(failStart: true)
        let failingStart = Task { try await start(failing, on: lifecycle) }
        await failing.entered.wait()

        let replacement = DelayedNativeStream(delayed: false)
        try await start(replacement, on: lifecycle)
        #expect(lifecycle.current === replacement)

        failing.release.open()
        await #expect(throws: CancellationError.self, "a superseded failure is not reported as a failure") {
            try await failingStart.value
        }
        late.release.open()
        await #expect(throws: CancellationError.self) { try await lateStart.value }

        #expect(late.running == false)
        #expect(replacement.running, "the replacement keeps running")
        #expect(replacement.stops == 0)
        #expect(lifecycle.current === replacement)
    }

    @Test("A failed start of the current stream reports its error")
    func currentFailure() async throws {
        let lifecycle = NativeStreamLifecycle<DelayedNativeStream>()
        let stream = DelayedNativeStream(delayed: false, failStart: true)
        await #expect(throws: DelayedNativeStream.StartFailed.self) { try await start(stream, on: lifecycle) }
        #expect(lifecycle.current == nil)
    }

    @Test("Callbacks from a stopped or replaced stream cannot write pixel buffers")
    func callbackGating() async throws {
        let lifecycle = NativeStreamLifecycle<DelayedNativeStream>()
        let frames = LatestFrameStore()
        let old = DelayedNativeStream(delayed: false)
        try await start(old, on: lifecycle)
        let first = try pixelBuffer()
        #expect(lifecycle.ifCurrent(old) { frames.replacePending(sequence: 1, buffer: first) } != nil)
        #expect(frames.retainedCount == 1)

        // Stop: detach, then release (WindowCaptureService.stopCapture order).
        _ = lifecycle.detach()
        frames.releaseAll()
        let late = try pixelBuffer()
        #expect(lifecycle.ifCurrent(old) { frames.replacePending(sequence: 2, buffer: late) } == nil)
        #expect(frames.retainedCount == 0, "a late callback after Stop retains nothing")

        let replacement = DelayedNativeStream(delayed: false)
        try await start(replacement, on: lifecycle)
        #expect(lifecycle.ifCurrent(old) { frames.replacePending(sequence: 3, buffer: late) } == nil)
        #expect(lifecycle.detach(ifCurrent: old) == false, "an old stream's stop error does not end the replacement")
        #expect(lifecycle.current === replacement)
        let fresh = try pixelBuffer()
        #expect(lifecycle.ifCurrent(replacement) { frames.replacePending(sequence: 4, buffer: fresh) } != nil)
        guard case .claimed(let claimed) = frames.claim(sequence: 4) else {
            Issue.record("replacement frame missing")
            return
        }
        #expect(claimed === fresh)
    }
}
