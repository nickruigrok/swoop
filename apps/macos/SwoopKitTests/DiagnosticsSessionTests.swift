import CoreGraphics
import CoreVideo
import AppKit
import Foundation
import os
import Testing
@testable import SwoopKit

/// Lets a test act as the capture callback: store real pixel buffers in the
/// session's frame store, then report the sample.
final class PixelTap: @unchecked Sendable {
    private let state = OSAllocatedUnfairLock<(frames: LatestFrameStore?, handler: (@Sendable (CapturedSample) -> Void)?)>(initialState: (nil, nil))

    func set(frames: LatestFrameStore, handler: @escaping @Sendable (CapturedSample) -> Void) {
        state.withLock { $0 = (frames, handler) }
    }

    var frames: LatestFrameStore? { state.withLock { $0.frames } }

    /// Stores a synthetic BGRA buffer for `sequence` in the frame store.
    func storePixels(sequence: UInt64) throws {
        var buffer: CVPixelBuffer?
        #expect(CVPixelBufferCreate(nil, 1600, 1000, kCVPixelFormatType_32BGRA, nil, &buffer) == kCVReturnSuccess)
        try #require(frames).replacePending(sequence: sequence, buffer: try #require(buffer))
    }

    func send(_ sample: CapturedSample) { state.withLock { $0.handler }?(sample) }

    /// What the capture callback does: store the pixels, then report the sample.
    func sendWithPixels(_ sample: CapturedSample) throws {
        try storePixels(sequence: sample.sequence)
        send(sample)
    }
}

final class WindowBox: @unchecked Sendable {
    private let state: OSAllocatedUnfairLock<WindowDescriptor?>
    init(_ window: WindowDescriptor?) { state = OSAllocatedUnfairLock(initialState: window) }
    var window: WindowDescriptor? {
        get { state.withLock { $0 } }
        set { state.withLock { $0 = newValue } }
    }
}

@MainActor
@Suite("Diagnostics session (fake capture)")
struct DiagnosticsSessionTests {
    let target = WindowDescriptor(windowNumber: 77, processID: 123, applicationName: "Fixture", title: "Swoop Fixture",
                                  bounds: CGRect(x: 100, y: 100, width: 800, height: 500))

    private func waitUntil(_ condition: @MainActor () -> Bool) async {
        for _ in 0..<300 where !condition() {
            try? await Task.sleep(for: .milliseconds(10))
        }
    }

    @Test("Delivers observations, survives a slow consumer and releases everything on stop")
    func lifecycle() async throws {
        let capture = FakeCapture()
        let tap = PixelTap()
        let windows = WindowBox(target)
        let session = DiagnosticsSession(target: target, windowLookup: { _ in windows.window }, scaleLookup: { _ in 2 }) { _, frames, onSample, _ in
            tap.set(frames: frames, handler: onSample)
            return capture
        }
        await session.start(scale: 2, captureAvailable: true)
        #expect(session.phase == .running)
        #expect(capture.starts == 1)

        let full = PixelRect(x: 0, y: 0, width: 1600, height: 1000)
        try tap.sendWithPixels(CapturedSample(sequence: 1, captureTime: 1, status: .complete, pixelWidth: 1600, pixelHeight: 1000, contentRect: full, dirtyRects: [full]))
        await waitUntil { session.snapshot.stats.observationsDelivered >= 1 || session.snapshot.lastObservation.hasPrefix("Full") }
        #expect(session.snapshot.lastObservation.hasPrefix("Full frame #1"))

        // Slow consumer: three changes arrive while it processes; none are lost.
        session.consumerDelay = .milliseconds(300)
        try tap.sendWithPixels(CapturedSample(sequence: 2, captureTime: 2, status: .complete, pixelWidth: 1600, pixelHeight: 1000, contentRect: full, dirtyRects: [PixelRect(x: 0, y: 0, width: 10, height: 10)]))
        // Wait until the consumer is busy with frame 2 rather than assuming a delay suffices.
        await waitUntil { session.snapshot.lastObservation == "1 region(s) from frame #2" }
        #expect(session.snapshot.lastObservation == "1 region(s) from frame #2")
        for sequence in UInt64(3)...5 {
            let x = Int32(sequence) * 100
            try tap.sendWithPixels(CapturedSample(sequence: sequence, captureTime: sequence, status: .complete, pixelWidth: 1600, pixelHeight: 1000, contentRect: full, dirtyRects: [PixelRect(x: x, y: 500, width: 20, height: 20)]))
        }
        await waitUntil { session.highlightedRegions.count == 3 }
        #expect(session.highlightedRegions.count == 3, "the three changes made while busy arrive together")
        #expect(session.snapshot.lastObservation == "3 region(s) from frame #5")

        // The window moved: geometry follows without capture restarts.
        windows.window = WindowDescriptor(windowNumber: 77, processID: 123, applicationName: "Fixture", title: nil,
                                          bounds: CGRect(x: -500, y: 100, width: 800, height: 500))
        await waitUntil { session.windowFrame.minX == -500 }
        #expect(session.windowFrame.minX == -500)
        #expect(capture.starts == 1)

        await session.stop()
        #expect(session.phase == .ended(.userStop))
        #expect(capture.stops == 1)
        #expect(session.snapshot.retainedBuffers == 0)
        #expect(session.snapshot.captureRunning == false)
        #expect(session.highlightedRegions.isEmpty)
    }

    @Test("Releasing the capture stops the stream after the grace period; holding again resumes observations")
    func releaseAndResume() async throws {
        let capture = FakeCapture()
        let tap = PixelTap()
        let windows = WindowBox(target)
        let session = DiagnosticsSession(target: target, releaseGrace: 20_000_000, windowLookup: { _ in windows.window }, scaleLookup: { _ in 2 }) { _, frames, onSample, _ in
            tap.set(frames: frames, handler: onSample)
            return capture
        }
        await session.start(scale: 2, captureAvailable: true)
        await session.setHoldingCapture(false)
        await waitUntil { capture.stops == 1 }
        #expect(capture.stops == 1, "stream released after the grace period")

        await session.setHoldingCapture(true)
        #expect(capture.starts == 2)
        let full = PixelRect(x: 0, y: 0, width: 1600, height: 1000)
        try tap.sendWithPixels(CapturedSample(sequence: 1, captureTime: 1, status: .complete, pixelWidth: 1600, pixelHeight: 1000, contentRect: full, dirtyRects: []))
        await waitUntil { session.snapshot.lastObservation.hasPrefix("Full") }
        #expect(session.snapshot.lastObservation.hasPrefix("Full frame #1"), "a fresh baseline after restarting")
        await session.stop()
    }

    @Test("Losing the target window ends the session")
    func targetLost() async throws {
        let capture = FakeCapture()
        let windows = WindowBox(target)
        let session = DiagnosticsSession(target: target, windowLookup: { _ in windows.window }, scaleLookup: { _ in 2 }) { _, _, _, _ in capture }
        await session.start(scale: 2, captureAvailable: true)
        windows.window = nil
        // The phase changes before teardown stops the capture.
        await waitUntil { session.phase != .running && capture.stops == 1 }
        #expect(session.phase == .ended(.targetLost))
        #expect(capture.stops == 1)
    }

    @Test("Without capture permission the session fails without capturing")
    func noPermission() async throws {
        let capture = FakeCapture()
        let session = DiagnosticsSession(target: target, windowLookup: { _ in nil }) { _, _, _, _ in capture }
        await session.start(scale: 2, captureAvailable: false)
        if case .failed = session.phase {} else { Issue.record("expected failure, got \(session.phase)") }
        #expect(capture.starts == 0)
    }

    @Test("Stop during window resolution prevents capture starting later")
    func stopDuringLookup() async {
        let capture = FakeCapture()
        let (entered, signal) = AsyncStream.makeStream(of: Void.self)
        let (resume, unlock) = AsyncStream.makeStream(of: Void.self)
        let session = DiagnosticsSession(target: target) { _, _, _, _ in
            signal.finish()
            for await _ in resume {}
            return capture
        }
        let start = Task { await session.start(scale: 2, captureAvailable: true) }
        for await _ in entered {}
        await session.stop()
        unlock.finish()
        await start.value
        #expect(session.phase == .ended(.userStop))
        #expect(capture.starts == 0)
    }

    @Test("A window number reused by another process ends capture")
    func processChanged() async {
        let capture = FakeCapture()
        let windows = WindowBox(target)
        let session = DiagnosticsSession(target: target, windowLookup: { _ in windows.window }, scaleLookup: { _ in 2 }) { _, _, _, _ in capture }
        await session.start(scale: 2, captureAvailable: true)
        windows.window = WindowDescriptor(windowNumber: target.windowNumber, processID: 456,
                                          applicationName: "Other", title: nil, bounds: target.bounds)
        await waitUntil { capture.stops == 1 }
        #expect(session.phase == .ended(.targetLost))
        #expect(capture.stops == 1)
    }

    @Test("Each ticket is processed with its own pixels; superseded or missing pixels requeue without spinning")
    func pixelsMatchTicket() async throws {
        let capture = FakeCapture()
        let tap = PixelTap()
        let windows = WindowBox(target)
        let session = DiagnosticsSession(target: target, windowLookup: { _ in windows.window }, scaleLookup: { _ in 2 }) { _, frames, onSample, _ in
            tap.set(frames: frames, handler: onSample)
            return capture
        }
        await session.start(scale: 2, captureAvailable: true)
        let full = PixelRect(x: 0, y: 0, width: 1600, height: 1000)
        func sample(_ sequence: UInt64, _ dirty: [PixelRect]) -> CapturedSample {
            CapturedSample(sequence: sequence, captureTime: sequence, status: .complete, pixelWidth: 1600, pixelHeight: 1000, contentRect: full, dirtyRects: dirty)
        }

        try tap.storePixels(sequence: 1)
        tap.send(sample(1, [full]))
        await waitUntil { session.snapshot.lastObservation.hasPrefix("Full frame #1") }
        #expect(session.snapshot.lastObservation.hasPrefix("Full frame #1"))

        // Frame 2's pixels never reached the store: its observation is requeued once, then the consumer waits.
        tap.send(sample(2, [PixelRect(x: 0, y: 0, width: 10, height: 10)]))
        await waitUntil { session.snapshot.requeuedObservations >= 1 }
        try await Task.sleep(for: .milliseconds(150))
        #expect(session.snapshot.requeuedObservations == 1, "no retry loop while no new frame arrives")
        #expect(session.snapshot.lastObservation.hasPrefix("Full frame #1"))

        // Frame 4's pixels replaced frame 3's before the consumer claimed them: requeue again.
        try tap.storePixels(sequence: 4)
        tap.send(sample(3, [PixelRect(x: 300, y: 500, width: 20, height: 20)]))
        await waitUntil { session.snapshot.requeuedObservations >= 2 }
        try await Task.sleep(for: .milliseconds(50))
        #expect(session.snapshot.requeuedObservations == 2)

        // Frame 4 arrives and carries every requeued change with matching pixels.
        tap.send(sample(4, [PixelRect(x: 600, y: 500, width: 20, height: 20)]))
        await waitUntil { session.snapshot.lastObservation == "3 region(s) from frame #4" }
        #expect(session.snapshot.lastObservation == "3 region(s) from frame #4")
        #expect(session.highlightedRegions.count == 3)
        #expect(session.snapshot.requeuedObservations == 2)
        await session.stop()
        #expect(tap.frames?.retainedCount == 0)
    }

    @Test("Screen lock ends the session, stops capture and releases buffers without resuming")
    func lockEndsSession() async throws {
        let capture = FakeCapture()
        let tap = PixelTap()
        let windows = WindowBox(target)
        let session = DiagnosticsSession(target: target, windowLookup: { _ in windows.window }, scaleLookup: { _ in 2 }) { _, frames, onSample, _ in
            tap.set(frames: frames, handler: onSample)
            return capture
        }
        let center = NotificationCenter()
        let termination = SessionTermination(workspaceCenter: center, distributedCenter: center) { reason in
            Task { await session.stop(reason: reason) }
        }
        await session.start(scale: 2, captureAvailable: true)
        try tap.storePixels(sequence: 7)
        #expect(tap.frames?.retainedCount == 1)

        center.post(name: SessionTermination.screenLockedNotification, object: nil)
        await waitUntil { capture.stops == 1 && session.snapshot.retainedBuffers == 0 }
        #expect(session.phase == .ended(.screenLocked))
        #expect(capture.stops == 1)
        #expect(tap.frames?.retainedCount == 0)

        center.post(name: NSWorkspace.didWakeNotification, object: nil)
        center.post(name: NSWorkspace.willSleepNotification, object: nil)
        try await Task.sleep(for: .milliseconds(50))
        #expect(termination.reason == .screenLocked)
        #expect(capture.starts == 1, "nothing resumes automatically")
        #expect(session.phase == .ended(.screenLocked))
    }

    @Test("Reattaching within the grace period to a static window processes the newest frame's pixels again")
    func staticReacquire() async throws {
        let capture = FakeCapture()
        let tap = PixelTap()
        let windows = WindowBox(target)
        let session = DiagnosticsSession(target: target, releaseGrace: 10_000_000_000, windowLookup: { _ in windows.window }, scaleLookup: { _ in 2 }) { _, frames, onSample, _ in
            tap.set(frames: frames, handler: onSample)
            return capture
        }
        await session.start(scale: 2, captureAvailable: true)
        let full = PixelRect(x: 0, y: 0, width: 1600, height: 1000)
        try tap.sendWithPixels(CapturedSample(sequence: 1, captureTime: 1, status: .complete, pixelWidth: 1600, pixelHeight: 1000, contentRect: full, dirtyRects: [full]))
        await waitUntil { session.snapshot.processedObservations == 1 }
        #expect(session.snapshot.processedObservations == 1)

        await session.setHoldingCapture(false)
        await session.setHoldingCapture(true)
        // No new frame arrives: the acquire's work signal and the retained pixels suffice.
        await waitUntil { session.snapshot.processedObservations == 2 }
        #expect(session.snapshot.processedObservations == 2)
        #expect(session.snapshot.lastObservation.hasPrefix("Full frame #1"))
        #expect(session.snapshot.requeuedObservations == 0)
        #expect(capture.starts == 1 && capture.stops == 0, "the stream was reused")
        #expect((tap.frames?.retainedCount ?? 0) <= 2)
        try await Task.sleep(for: .milliseconds(50))
        #expect(session.snapshot.processedObservations == 2, "no busy loop on the same frame")

        await session.stop()
        #expect(tap.frames?.retainedCount == 0)
    }

    @Test("Moving to a display with another scale reconfigures the output and ignores old-output samples")
    func scaleChange() async throws {
        let capture = FakeCapture()
        let tap = PixelTap()
        let windows = WindowBox(target)
        let scale = WindowBox(nil)
        let session = DiagnosticsSession(target: target, windowLookup: { _ in windows.window },
                                         scaleLookup: { _ in scale.window == nil ? 2 : 1 }) { _, frames, onSample, _ in
            tap.set(frames: frames, handler: onSample)
            return capture
        }
        await session.start(scale: 2, captureAvailable: true)
        let full = PixelRect(x: 0, y: 0, width: 1600, height: 1000)
        try tap.sendWithPixels(CapturedSample(sequence: 1, captureTime: 1, status: .complete, pixelWidth: 1600, pixelHeight: 1000, contentRect: full, dirtyRects: [full]))
        await waitUntil { session.snapshot.processedObservations == 1 }

        // Same window size and position, now on a 1x display.
        scale.window = target
        await waitUntil { capture.outputs.count == 1 }
        #expect(capture.outputs.first?.size == target.bounds.size && capture.outputs.first?.scale == 1)

        // A sample still queued from the 2x output is never mapped.
        try tap.sendWithPixels(CapturedSample(sequence: 2, captureTime: 2, status: .complete, pixelWidth: 1600, pixelHeight: 1000, contentRect: full, dirtyRects: [PixelRect(x: 0, y: 0, width: 10, height: 10)]))
        try await Task.sleep(for: .milliseconds(50))
        #expect(session.snapshot.processedObservations == 1)

        let small = PixelRect(x: 0, y: 0, width: 800, height: 500)
        try tap.sendWithPixels(CapturedSample(sequence: 3, captureTime: 3, status: .complete, pixelWidth: 800, pixelHeight: 500, contentRect: small, dirtyRects: [small], outputGeneration: 1))
        await waitUntil { session.snapshot.processedObservations == 2 }
        #expect(session.snapshot.lastObservation.hasPrefix("Full frame #3"))
        #expect(session.highlightedRegions == [CGRect(x: 0, y: 0, width: 800, height: 500)])
        #expect(capture.outputs.count == 1, "one reconfiguration per change")
        await session.stop()
    }

    @Test("Invalid complete samples do not end diagnostics")
    func invalidSamplesKeepRunning() async throws {
        let capture = FakeCapture()
        let tap = PixelTap()
        let windows = WindowBox(target)
        let session = DiagnosticsSession(target: target, windowLookup: { _ in windows.window }, scaleLookup: { _ in 2 }) { _, frames, onSample, _ in
            tap.set(frames: frames, handler: onSample)
            return capture
        }
        await session.start(scale: 2, captureAvailable: true)
        tap.send(CapturedSample(sequence: 1, captureTime: 1, status: .complete, pixelWidth: 0, pixelHeight: 0, contentRect: nil, dirtyRects: nil))
        tap.send(CapturedSample(sequence: 2, captureTime: 2, status: .complete, pixelWidth: 100_000, pixelHeight: 100_000,
                                contentRect: PixelRect(x: 0, y: 0, width: 100_000, height: 100_000), dirtyRects: [PixelRect(x: .min, y: 0, width: .max, height: 1)]))
        let full = PixelRect(x: 0, y: 0, width: 1600, height: 1000)
        try tap.sendWithPixels(CapturedSample(sequence: 3, captureTime: 3, status: .complete, pixelWidth: 1600, pixelHeight: 1000, contentRect: full, dirtyRects: [full]))
        await waitUntil { session.snapshot.processedObservations == 1 }
        #expect(session.phase == .running)
        #expect(session.snapshot.lastObservation.hasPrefix("Full frame #3"))
        await session.stop()
    }
}
