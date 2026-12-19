import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation
import os
import Testing
@testable import SwoopKit

/// A deterministic host clock: every read is one tick later than the last,
/// so a frame stamped after a step's instant is strictly newer.
final class HostTicks: @unchecked Sendable {
    private let lock = OSAllocatedUnfairLock(initialState: UInt64(1_000))
    func next() -> UInt64 { lock.withLock { $0 += 1; return $0 } }
}

/// When a scripted frame was presented.
enum ScriptedPresentation: Sendable {
    /// Now, on the host clock.
    case now
    /// At a given host time (for example before a step began).
    case at(UInt64)
    /// No trustworthy presentation time.
    case untimed
}

/// Stands in for ``WindowCaptureService``: stores real pixel buffers in the
/// frame store with their presentation time, then reports their samples,
/// like the capture callback. A start delivers one complete frame (unless
/// `startShade` is nil), as ScreenCaptureKit does, and a stop releases every
/// buffer, as the contract requires. No screen is captured.
final class ScriptedWindowStream: CaptureStreamControlling, @unchecked Sendable {
    struct State {
        var frames: LatestFrameStore?
        var clock: SessionClock?
        var onSample: (@Sendable (CapturedSample) -> Void)?
        var failStart = false
        /// The next start ends in `CancellationError`, as a cooperative native start does.
        var cancelNextStart = false
        /// Holds the next start; once opened it ends in `CancellationError` if
        /// its task was cancelled meanwhile, as a cooperative native start does.
        var startHold: Pause?
        var startPresentation = ScriptedPresentation.now
        var startAttempts = 0
        var starts = 0
        var stops = 0
        var outputs: [CGSize] = []
        var sequence: UInt64 = 0
        var time: UInt64 = 0
        var width: UInt32 = 1_600
        var height: UInt32 = 1_000
        var outputGeneration: UInt64 = 0
        /// Holds each native stop until opened.
        var stopHold: Pause?
        /// Factory calls, native starts, and the beginning and end of native stops, in order.
        var events: [String] = []
    }

    let state = OSAllocatedUnfairLock(uncheckedState: State())
    let host = HostTicks()
    /// Pixel value of the frame a start delivers; nil delivers none.
    let startShade: UInt8?

    init(startShade: UInt8? = 40) { self.startShade = startShade }

    var starts: Int { state.withLockUnchecked { $0.starts } }
    var startAttempts: Int { state.withLockUnchecked { $0.startAttempts } }
    var stops: Int { state.withLockUnchecked { $0.stops } }
    var outputs: [CGSize] { state.withLockUnchecked { $0.outputs } }
    var events: [String] { state.withLockUnchecked { $0.events } }
    var stopHold: Pause? {
        get { state.withLockUnchecked { $0.stopHold } }
        set { state.withLockUnchecked { $0.stopHold = newValue } }
    }
    func record(_ event: String) { state.withLockUnchecked { $0.events.append(event) } }
    var failStart: Bool {
        get { state.withLockUnchecked { $0.failStart } }
        set { state.withLockUnchecked { $0.failStart = newValue } }
    }
    var cancelNextStart: Bool {
        get { state.withLockUnchecked { $0.cancelNextStart } }
        set { state.withLockUnchecked { $0.cancelNextStart = newValue } }
    }
    var startHold: Pause? {
        get { state.withLockUnchecked { $0.startHold } }
        set { state.withLockUnchecked { $0.startHold = newValue } }
    }
    var startPresentation: ScriptedPresentation {
        get { state.withLockUnchecked { $0.startPresentation } }
        set { state.withLockUnchecked { $0.startPresentation = newValue } }
    }
    /// A step is waiting: the store keeps new pixels.
    var isRetaining: Bool { state.withLockUnchecked { $0.frames }?.isRetaining ?? false }
    /// Frames whose pixels newer ones replaced before any consumer claimed them.
    var supersededFrames: UInt64 { state.withLockUnchecked { $0.frames }?.supersededCount ?? 0 }
    /// Pixel buffers the store holds.
    var retainedFrames: Int { state.withLockUnchecked { $0.frames }?.retainedCount ?? 0 }
    /// Whether a consumer claimed frame `sequence`'s pixels (and they are still held).
    func isClaimed(_ sequence: UInt64) -> Bool {
        state.withLockUnchecked { $0.frames }?.presentationTime(ofClaimed: sequence) != nil
    }

    func attach(clock: SessionClock, frames: LatestFrameStore, onSample: @escaping @Sendable (CapturedSample) -> Void) {
        state.withLockUnchecked { $0.clock = clock; $0.frames = frames; $0.onSample = onSample }
    }

    func startCapture() async throws {
        let (fail, cancel, hold) = state.withLockUnchecked { state in
            state.startAttempts += 1
            state.events.append("start")
            defer { state.cancelNextStart = false; state.startHold = nil }
            return (state.failStart, state.cancelNextStart, state.startHold)
        }
        await hold?.wait()
        if fail { throw CoreError.unavailable }
        if cancel || (hold != nil && Task.isCancelled) { throw CancellationError() }
        state.withLockUnchecked { $0.starts += 1 }
        if let startShade { emit(shade: startShade, presented: startPresentation) }
    }

    func stopCapture() async {
        let (frames, hold) = state.withLockUnchecked { state in
            state.stops += 1
            state.events.append("stop")
            return (state.frames, state.stopHold)
        }
        await hold?.wait()
        frames?.releaseAll()
        record("stopped")
    }

    func updateOutput(windowSize: CGSize, scale: CGFloat) async -> UInt64? {
        guard let size = try? CoreEngine.recommendedCaptureSize(windowSize: windowSize, scale: scale) else { return nil }
        return state.withLockUnchecked { state in
            state.outputs.append(windowSize)
            state.width = size.width
            state.height = size.height
            state.outputGeneration += 1
            return state.outputGeneration
        }
    }

    /// Stores new pixels of `shade` and, unless `report` is false, reports
    /// their sample. Returns the sample so a test can report it later.
    /// - Parameters:
    ///   - dirty: Changed areas; nil for the whole frame.
    ///   - unknownDamage: The sample carries no damage metadata.
    @discardableResult
    func emit(shade: UInt8, dirty: [PixelRect]? = nil, unknownDamage: Bool = false, status: FrameStatus = .complete,
              presented: ScriptedPresentation = .now, report: Bool = true) -> CapturedSample {
        let presentationTime: UInt64? = switch presented {
        case .now: host.next()
        case .at(let time): time
        case .untimed: nil
        }
        let (sample, frames) = state.withLockUnchecked { state -> (CapturedSample, LatestFrameStore?) in
            state.sequence += 1
            state.time = max(state.time + 1, state.clock?.now() ?? 0)
            let content = PixelRect(x: 0, y: 0, width: state.width, height: state.height)
            let sample = CapturedSample(sequence: state.sequence, captureTime: state.time, status: status, pixelWidth: state.width,
                                        pixelHeight: state.height, contentRect: content, dirtyRects: unknownDamage ? nil : dirty ?? [content],
                                        outputGeneration: state.outputGeneration)
            return (sample, state.frames)
        }
        if status == .complete, let frames, let buffer = Self.buffer(width: Int(sample.pixelWidth), height: Int(sample.pixelHeight), shade: shade) {
            frames.replacePending(sequence: sample.sequence, buffer: buffer, presentationTime: presentationTime)
        }
        if report { send(sample) }
        return sample
    }

    func send(_ sample: CapturedSample) {
        state.withLockUnchecked { $0.onSample }?(sample)
    }

    /// An opaque BGRA buffer whose every pixel is gray `shade`.
    static func buffer(width: Int, height: Int, shade: UInt8) -> CVPixelBuffer? {
        var created: CVPixelBuffer?
        guard CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA, nil, &created) == kCVReturnSuccess, let buffer = created,
              CVPixelBufferLockBaseAddress(buffer, []) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        guard let base = CVPixelBufferGetBaseAddress(buffer) else { return nil }
        var pattern: [UInt8] = [shade, shade, shade, 255]
        memset_pattern4(base, &pattern, CVPixelBufferGetBytesPerRow(buffer) * height)
        return buffer
    }
}

private final class CallCounter: @unchecked Sendable {
    private let lock = OSAllocatedUnfairLock(initialState: 0)
    var value: Int { lock.withLock { $0 } }
    func increment() { lock.withLock { $0 += 1 } }
}

/// True exactly once.
private final class Once: @unchecked Sendable {
    private let lock = OSAllocatedUnfairLock(initialState: true)
    func take() -> Bool { lock.withLock { state in defer { state = false }; return state } }
}

/// A refusal a test can turn on at any moment.
private final class Refusal: @unchecked Sendable {
    private let lock = OSAllocatedUnfairLock<VisualGuidanceFailure?>(initialState: nil)
    func set(_ failure: VisualGuidanceFailure?) { lock.withLock { $0 = failure } }
    var check: VisualPreScreenshotCheck {
        { () throws(VisualGuidanceFailure) in
            if let failure = self.lock.withLock({ $0 }) { throw failure }
        }
    }
}

/// A refusal that holds for exactly one check, after a number of passing ones,
/// then clears: a transient Secure Event Input, permission or session change.
private final class TransientRefusal: @unchecked Sendable {
    private struct State {
        var failure: VisualGuidanceFailure?
        var passing = 0
        var fired = 0
    }

    private let lock = OSAllocatedUnfairLock(uncheckedState: State())

    /// Refuses the check after `passing` more checks passed.
    func arm(_ failure: VisualGuidanceFailure, after passing: Int) {
        lock.withLockUnchecked { $0.failure = failure; $0.passing = passing }
    }

    /// How many checks it refused.
    var fired: Int { lock.withLockUnchecked { $0.fired } }

    /// The refusal for one check now.
    func next() -> VisualGuidanceFailure? {
        lock.withLockUnchecked { state in
            guard let failure = state.failure else { return nil }
            if state.passing > 0 {
                state.passing -= 1
                return nil
            }
            state.failure = nil
            state.fired += 1
            return failure
        }
    }

    var check: VisualPreScreenshotCheck {
        { () throws(VisualGuidanceFailure) in
            if let failure = self.next() { throw failure }
        }
    }
}

/// What changes while the native start's check runs.
enum GateCheckRace: CaseIterable, Sendable {
    case noStarts, newStep, withdrawn, stopped, cancelled
}

/// Holds an async call until the test opens it.
final class Pause: @unchecked Sendable {
    private struct State {
        var entered = false
        var opened = false
        var waiters: [CheckedContinuation<Void, Never>] = []
        var arrivals: [CheckedContinuation<Void, Never>] = []
    }

    private let lock = OSAllocatedUnfairLock(uncheckedState: State())
    var entered: Bool { lock.withLockUnchecked { $0.entered } }

    func wait() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let (resume, arrivals) = lock.withLockUnchecked { state -> (Bool, [CheckedContinuation<Void, Never>]) in
                state.entered = true
                defer { state.arrivals = [] }
                if state.opened { return (true, state.arrivals) }
                state.waiters.append(continuation)
                return (false, state.arrivals)
            }
            for arrival in arrivals { arrival.resume() }
            if resume { continuation.resume() }
        }
    }

    /// Returns once something called ``wait()``. No polling.
    func untilEntered() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let resume = lock.withLockUnchecked { state -> Bool in
                if state.entered { return true }
                state.arrivals.append(continuation)
                return false
            }
            if resume { continuation.resume() }
        }
    }

    func open() {
        let waiters = lock.withLockUnchecked { state in
            state.opened = true
            defer { state.waiters = [] }
            return state.waiters
        }
        for waiter in waiters { waiter.resume() }
    }
}

private final class RequestLog: @unchecked Sendable {
    private let lock = OSAllocatedUnfairLock(initialState: [StreamedCaptureRequest]())
    var requests: [StreamedCaptureRequest] { lock.withLock { $0 } }
    func append(_ request: StreamedCaptureRequest) { lock.withLock { $0.append(request) } }
}

private final class ActivityLog: @unchecked Sendable {
    private let lock = OSAllocatedUnfairLock(initialState: [Bool]())
    var values: [Bool] { lock.withLock { $0 } }
    func append(_ value: Bool) { lock.withLock { $0.append(value) } }
}

private func limits(frameWait: Duration = .milliseconds(750), idleGrace: Duration = .seconds(20),
                    staleFrameWait: Duration = .milliseconds(150)) -> StreamedFrameLimits {
    var limits = StreamedFrameLimits()
    limits.frameWait = frameWait
    limits.idleGrace = idleGrace
    limits.staleFrameWait = staleFrameWait
    return limits
}

@Suite("Streamed window images for model goals")
struct StreamedVisualFrameSourceTests {
    let stream: ScriptedWindowStream
    let screenshots = ScriptedVisualSource()
    private let factoryCalls = CallCounter()
    private let requests = RequestLog()

    init() {
        self.init(startShade: 40)
    }

    init(startShade: UInt8?) {
        stream = ScriptedWindowStream(startShade: startShade)
    }

    private func source(limits: StreamedFrameLimits = StreamedFrameLimits(), factoryFails: Bool = false,
                        beforeFactoryReturns: @escaping @Sendable () async -> Void = {}) -> StreamedVisualFrameSource {
        let stream = stream, calls = factoryCalls, requests = requests
        return StreamedVisualFrameSource(fallback: screenshots, limits: limits, scale: { _ in 2 }, captureFactory: { request, clock, frames, onSample, _ in
            calls.increment()
            requests.append(request)
            stream.record("factory")
            await beforeFactoryReturns()
            if factoryFails { throw CoreError.unavailable }
            stream.attach(clock: clock, frames: frames, onSample: onSample)
            return stream
        }, hostNow: { stream.host.next() })
    }

    private func capture(_ source: StreamedVisualFrameSource, frame: CGRect = VisualFixture.frame, maxLongEdge: UInt32 = 1_600,
                         check: @escaping VisualPreScreenshotCheck = {}) async -> Result<CapturedWindowImage, VisualGuidanceFailure> {
        do throws(VisualGuidanceFailure) {
            return .success(try await source.capture(VisualFixture.identity(frame: frame), maxLongEdge: maxLongEdge, tolerance: 1,
                                                     beforeScreenshot: check))
        } catch {
            return .failure(error)
        }
    }

    /// Runs `work` while `tick` keeps running whenever a step waits for
    /// pixels (the store retains them), as a live stream would deliver.
    private func whileStepWaits<T: Sendable>(_ tick: @escaping @Sendable () -> Void, _ work: @escaping @Sendable () async -> T) async -> T {
        let task = Task { await work() }
        let stream = stream
        let ticker = Task {
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(20))
                if !Task.isCancelled, stream.isRetaining { tick() }
            }
        }
        let value = await task.value
        ticker.cancel()
        return value
    }

    private func shade(of image: CapturedWindowImage) -> UInt8 {
        SyntheticImages.pixel(image.image, x: 10, y: 10).r
    }

    /// The fallback's screenshot (quadrants), not a stream frame (one gray shade).
    private func isScreenshot(_ image: CapturedWindowImage) -> Bool {
        SyntheticImages.isClose(SyntheticImages.pixel(image.image, x: 10, y: 10), SyntheticImages.red)
    }

    private func eventually(_ condition: () async -> Bool) async -> Bool {
        for _ in 0..<300 {
            if await condition() { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return await condition()
    }

    // MARK: Default and basics

    @Test("Disarmed, every capture is one screenshot and nothing streams")
    func disarmedTakesScreenshots() async throws {
        let source = source()
        let image = try await capture(source).get()
        #expect(image.configuredWidth == 1_600)
        #expect(screenshots.captureCount == 1)
        #expect(factoryCalls.value == 0)
        #expect(await source.isStreaming == false)
        #expect(source.isCapturing == false)
        #expect(await source.counters == StreamedFrameCounters(screenshots: 1))
    }

    @Test("Armed, the first step starts one stream for exactly the identified window and serves its first frame; nothing is kept after the step")
    func firstStepUsesStream() async throws {
        let source = source()
        source.setArmed(true)
        #expect(factoryCalls.value == 0, "arming captures nothing by itself")
        #expect(await source.isStreaming == false)

        let first = try await capture(source).get()
        #expect(shade(of: first) == 40)
        #expect(first.status == .complete)
        #expect(first.configuredWidth == 1_600 && first.configuredHeight == 1_000)
        #expect(first.contentRect == PixelRect(x: 0, y: 0, width: 1_600, height: 1_000))
        #expect(screenshots.captureCalls == 0)
        #expect(requests.requests == [StreamedCaptureRequest(identity: VisualFixture.identity(), tolerance: 1, scale: 2)],
                "the factory matches number, process, bundle, frame and scale")
        #expect(await source.counters == StreamedFrameCounters(streamStarts: 1, framesCopied: 1))
        #expect(await source.retainedImages == 0, "no buffer or copy is kept between steps")
        #expect(source.isCapturing, "the stream runs for its idle time")
    }

    @Test("A static window gets one fresh screenshot, never the frame an earlier step saw")
    func staticWindowTakesScreenshot() async throws {
        let source = source()
        source.setArmed(true)
        _ = try await capture(source).get()

        let second = try await capture(source).get()
        #expect(isScreenshot(second))
        #expect(screenshots.captureCount == 1)
        #expect(stream.starts == 1)
        let counters = await source.counters
        #expect(counters.framesCopied == 1 && counters.screenshots == 1)
        #expect(await source.retainedImages == 0)
    }

    // MARK: Presentation times

    @Test("Pixels presented before the step's checks are never served, even when they arrive during the step")
    func olderPixelsAreRejected() async throws {
        let source = source(limits: limits(frameWait: .milliseconds(300)))
        source.setArmed(true)
        _ = try await capture(source).get()

        // Shown (say, a password sheet) before this step's checks began, delivered late.
        let before = stream.host.next()
        let stream = stream
        let image = try await whileStepWaits({ stream.emit(shade: 250, presented: .at(before)) }) { await self.capture(source) }.get()
        #expect(isScreenshot(image))
        #expect(screenshots.captureCount == 1)
        #expect(await source.counters.framesRejected >= 1)
    }

    @Test("Through the acquirer, a frame from before the step's semantic check is never prepared; one screenshot is")
    func acquirerNeverPreparesPreBaselinePixels() async throws {
        let source = source(limits: limits(frameWait: .milliseconds(300)))
        source.setArmed(true)
        let revalidation = ScriptedRevalidation(source: screenshots)
        let acquirer = VisualGuidanceAcquirer(source: source, ownProcessID: VisualFixture.ownPID, now: { 0 })
        _ = try await acquirer.acquire(VisualFixture.request(), revalidate: revalidation.closure, isCurrent: { true })

        // Transient content presented before this step's baseline snapshot was checked.
        let before = stream.host.next()
        let stream = stream
        let prepared = await whileStepWaits({ stream.emit(shade: 250, presented: .at(before)) }) {
            try? await acquirer.acquire(VisualFixture.request(), revalidate: revalidation.closure, isCurrent: { true })
        }
        let preview = try #require(prepared?.previewImage())
        #expect(SyntheticImages.isClose(SyntheticImages.pixel(preview, x: 20, y: 20), SyntheticImages.red),
                "the screenshot taken after the checks, not the earlier pixels")
        #expect(screenshots.captureCount == 1)
        #expect(await source.counters.framesRejected >= 1)
    }

    @Test("A frame without a trustworthy presentation time falls back at once, stops the stream and isn't streamed again until the next opt-in")
    func untimedFramesFallBack() async throws {
        let source = source()
        stream.startPresentation = .untimed
        source.setArmed(true)
        let first = try await capture(source).get()
        #expect(isScreenshot(first))
        #expect(await source.isStreaming == false)
        #expect(source.isCapturing == false)
        _ = try await capture(source).get()
        #expect(factoryCalls.value == 1)
        #expect(screenshots.captureCount == 2)

        stream.startPresentation = .now
        source.setArmed(false)
        source.setArmed(true)
        let image = try await capture(source).get()
        #expect(shade(of: image) == 40)
        #expect(factoryCalls.value == 2)
    }

    @Test("A change during the step is served from the newest frame; frames skipped in between lose no change")
    func changeUsesNewestFrame() async throws {
        // Give the scripted update the full frame wait even if the previous frame is stale.
        let source = source(limits: limits(frameWait: .seconds(5), staleFrameWait: .seconds(5)))
        source.setArmed(true)
        _ = try await capture(source).get()

        // Two changes during the step; only the second is reported: the core
        // sees the gap and asks for the newest frame in full.
        let stream = stream, once = Once()
        let image = try await whileStepWaits({
            guard once.take() else { return }
            stream.emit(shade: 80, dirty: [PixelRect(x: 0, y: 0, width: 40, height: 20)], report: false)
            stream.emit(shade: 120, dirty: [PixelRect(x: 800, y: 500, width: 40, height: 20)])
        }) { await self.capture(source) }.get()
        #expect(shade(of: image) == 120)
        #expect(await source.counters.framesCopied == 2)
        #expect(screenshots.captureCalls == 0)
    }

    @Test("Pixels superseded before they are claimed are never paired with another frame's sample")
    func supersededPixelsWaitForTheirFrame() async throws {
        // Give the scripted update the full frame wait even if the previous frame is stale.
        let source = source(limits: limits(frameWait: .seconds(5), staleFrameWait: .seconds(5)))
        source.setArmed(true)
        _ = try await capture(source).get()

        // The core learns of frame 2, but the store already holds frame 3's
        // pixels. Frame 3's sample is sent exactly once, only after the step
        // gave up on frame 2. Unknown damage is a full candidate at once, not
        // motion that defers it for a time, so the step decides frame 2 itself.
        struct Store: Sendable { var superseded: UInt64, retained: Int, claimedSecond: Bool, claimedThird: Bool }
        let stream = stream
        let waits = OSAllocatedUnfairLock(initialState: 0)
        let third = OSAllocatedUnfairLock<CapturedSample?>(initialState: nil)
        let beforeThird = OSAllocatedUnfairLock<Store?>(initialState: nil)
        await source.setHooks(.init(beforeWait: {
            switch waits.withLock({ $0 += 1; return $0 }) {
            case 1:
                // The step is waiting for pixels newer than its start.
                let second = stream.emit(shade: 80, unknownDamage: true, report: false)
                third.withLock { $0 = stream.emit(shade: 160, unknownDamage: true, report: false) }
                stream.send(second)
            case 2:
                // Frame 2's observation was decided without serving anything.
                beforeThird.withLock {
                    $0 = Store(superseded: stream.supersededFrames, retained: stream.retainedFrames,
                               claimedSecond: stream.isClaimed(2), claimedThird: stream.isClaimed(3))
                }
                if let sample = third.withLock({ $0 }) { stream.send(sample) }
            default:
                break
            }
        }))
        let image = try await capture(source).get()
        #expect(shade(of: image) == 160)
        #expect(await source.counters.framesCopied == 2, "frame 2 was never copied")
        #expect(screenshots.captureCalls == 0)
        #expect(waits.withLock { $0 } == 2, "one wait before frame 2's sample, one before frame 3's")
        let store = try #require(beforeThird.withLock { $0 }, "frame 3's sample followed frame 2's decision")
        #expect(store.superseded == 1, "frame 3's pixels replaced frame 2's before any claim")
        #expect(store.retained == 1 && !store.claimedThird, "frame 3's pixels waited, unclaimed, for their own sample")
        #expect(!store.claimedSecond)
    }

    @Test("A discontinuity withholds older pixels until a new complete frame arrives")
    func discontinuityWithholdsOldFrame() async throws {
        let source = source(limits: limits(frameWait: .milliseconds(200)))
        source.setArmed(true)
        _ = try await capture(source).get()

        let stream = stream
        let fallback = try await whileStepWaits({ stream.emit(shade: 0, status: .blank) }) { await self.capture(source) }.get()
        #expect(isScreenshot(fallback), "no current frame in time: one screenshot")
        #expect(screenshots.captureCount == 1)

        let image = try await whileStepWaits({ stream.emit(shade: 200, unknownDamage: true) }) { await self.capture(source) }.get()
        #expect(shade(of: image) == 200)
        #expect(screenshots.captureCount == 1)
    }

    // MARK: Samples arriving while a frame is taken

    @Test("A sample delivered while the frame is taken, acknowledged or released withholds that frame",
          arguments: ["take", "acknowledge", "release"])
    func lateSampleWithholdsFrame(_ stage: String) async throws {
        let source = source(limits: limits(frameWait: .milliseconds(200)))
        let stream = stream, once = Once()
        let blank: @Sendable () async -> Void = { if once.take() { stream.emit(shade: 0, status: .blank) } }
        var hooks = StreamedVisualFrameSource.StepHooks()
        switch stage {
        case "take": hooks.afterTake = blank
        case "acknowledge": hooks.afterAcknowledge = blank
        default: hooks.afterRelease = blank
        }
        await source.setHooks(hooks)
        source.setArmed(true)

        let image = try await capture(source).get()
        #expect(isScreenshot(image), "never the frame a later sample may have superseded")
        #expect(screenshots.captureCount == 1)
        let counters = await source.counters
        #expect(counters.framesCopied == 0)
        #expect(counters.framesRejected >= 1)
    }

    // MARK: Concurrency, cancellation and refusals

    @Test("Two steps at once never strand a waiter: one waits on the stream, the other takes a screenshot", .timeLimit(.minutes(1)))
    func concurrentStepsComplete() async throws {
        let quiet = StreamedVisualFrameSourceTests(startShade: nil)
        let source = quiet.source(limits: limits(frameWait: .milliseconds(200)))
        source.setArmed(true)
        async let first = quiet.capture(source)
        async let second = quiet.capture(source)
        let results = await [first, second]
        #expect(results.allSatisfy { (try? $0.get()).map(quiet.isScreenshot) == true })
        #expect(quiet.screenshots.captureCount == 2)
        #expect(await source.counters.screenshots == 2)
    }

    @Test("Cancelled while the window is looked up for the stream: nothing starts and nothing is captured")
    func cancelledDuringLookup() async throws {
        let pause = Pause()
        let source = source(beforeFactoryReturns: { await pause.wait() })
        source.setArmed(true)
        let task = Task { await capture(source) }
        #expect(await eventually { pause.entered })
        task.cancel()
        pause.open()
        let result = await task.value
        #expect(throws: VisualGuidanceFailure.cancelled) { try result.get() }
        #expect(stream.startAttempts == 0)
        #expect(screenshots.captureCalls == 0, "no screenshot answers a cancellation")
        #expect(await source.isStreaming == false)
        #expect(source.isCapturing == false)
    }

    @Test("Refused while the window is looked up for the stream: nothing starts and the refusal is returned")
    func refusedDuringLookup() async throws {
        let pause = Pause(), refusal = Refusal()
        let source = source(beforeFactoryReturns: { await pause.wait() })
        source.setArmed(true)
        let check = refusal.check
        let task = Task { await capture(source, check: check) }
        #expect(await eventually { pause.entered })
        refusal.set(.secureInputActive)
        pause.open()
        let result = await task.value
        #expect(throws: VisualGuidanceFailure.secureInputActive) { try result.get() }
        #expect(stream.startAttempts == 0)
        #expect(screenshots.captureCalls == 0)
        #expect(await source.isStreaming == false)
    }

    @Test("A refusal or cancellation while waiting stops the stream and releases every buffer; no screenshot answers it")
    func refusalWhileWaitingStops() async throws {
        let refusal = Refusal()
        let source = source(limits: limits(frameWait: .seconds(5), staleFrameWait: .seconds(5)))
        source.setArmed(true)
        let check = refusal.check
        _ = try await capture(source, check: check).get()
        #expect(source.isCapturing)

        let stream = stream
        let refused = await whileStepWaits({
            refusal.set(.permissionRequired)
            stream.emit(shade: 90, status: .blank)
        }) { await self.capture(source, check: check) }
        #expect(throws: VisualGuidanceFailure.permissionRequired) { try refused.get() }
        #expect(await source.isStreaming == false)
        #expect(await source.retainedImages == 0)
        #expect(source.isCapturing == false)
        #expect(screenshots.captureCalls == 0)

        refusal.set(nil)
        _ = try await capture(source, check: check).get()
        #expect(await source.isStreaming)
        let task = Task { await capture(source, check: check) }
        try await Task.sleep(for: .milliseconds(100))
        task.cancel()
        let cancelled = await task.value
        #expect(throws: VisualGuidanceFailure.cancelled) { try cancelled.get() }
        #expect(await source.isStreaming == false)
        #expect(source.isCapturing == false)
        #expect(screenshots.captureCalls == 0)
    }

    @Test("A start check that refuses and passes again before the step checks once more still fails the step: no screenshot, nothing kept, and the next clean step streams",
          .timeLimit(.minutes(1)),
          arguments: zip([0, 1, 0, 1], [VisualGuidanceFailure.secureInputActive, .permissionRequired, .cancelled, .secureInputActive]))
    func transientStartRefusal(_ passingGateChecks: Int, _ failure: VisualGuidanceFailure) async throws {
        let refusal = TransientRefusal()
        let source = source()
        // After the step's own last check, the next one is the gate's before
        // the start request (0 passing) or the one before the native call (1).
        await source.setHooks(.init(beforeAcquire: { refusal.arm(failure, after: passingGateChecks) }))
        source.setArmed(true)
        let check = refusal.check

        let refused = await capture(source, check: check)
        #expect(throws: failure) { try refused.get() }
        #expect(refusal.fired == 1, "refused exactly once, passing ever since")
        #expect(screenshots.captureCalls == 0, "no screenshot answers the refusal")
        #expect(stream.startAttempts == 0, "no native start")
        #expect(await source.isStreaming == false)
        #expect(await source.retainedImages == 0)
        #expect(source.isCapturing == false)
        #expect(await source.counters.screenshots == 0)

        // A refusal is no unsupported stream: the next clean step streams.
        await source.setHooks(.init())
        let image = try await capture(source, check: check).get()
        #expect(shade(of: image) == 40)
        #expect(stream.startAttempts == 1 && stream.starts == 1)
        #expect(factoryCalls.value == 2, "a new stream for the same opt-in")
        #expect(screenshots.captureCalls == 0)
        await source.stop()
    }

    @Test("A native start that ends in cancellation, cooperatively or because the step was cancelled, is no unsupported stream: the next clean step streams",
          .timeLimit(.minutes(1)), arguments: [false, true])
    func cancelledNativeStartKeepsStream(_ stepCancelled: Bool) async throws {
        let source = source()
        source.setArmed(true)
        if stepCancelled {
            let hold = Pause()
            stream.startHold = hold
            let task = Task { await capture(source) }
            await hold.untilEntered()
            task.cancel()
            hold.open()
            let result = await task.value
            #expect(throws: VisualGuidanceFailure.cancelled) { try result.get() }
            #expect(screenshots.captureCalls == 0, "no screenshot answers a cancellation")
        } else {
            stream.cancelNextStart = true
            let image = try await capture(source).get()
            #expect(isScreenshot(image), "nothing refused the step: one screenshot, as for a stream that didn't start")
            #expect(screenshots.captureCalls == 1)
        }
        #expect(stream.startAttempts == 1 && stream.starts == 0)
        #expect(await source.isStreaming == false)
        #expect(await source.retainedImages == 0)
        #expect(source.isCapturing == false)

        let image = try await capture(source).get()
        #expect(shade(of: image) == 40, "streamed: the opt-in was not marked unsupported")
        #expect(stream.startAttempts == 2 && stream.starts == 1)
        #expect(factoryCalls.value == 2)
        await source.stop()
    }

    @Test("The native start runs only inside a step whose check passes at that moment; the activity covers the stream's lifetime")
    func gateChecksBeforeNativeStart() async throws {
        let native = ScriptedWindowStream()
        let activity = CaptureActivityState()
        let log = ActivityLog()
        activity.setHandler { log.append($0) }
        let gate = GatedWindowCapture(native, activity: activity)

        await #expect(throws: CancellationError.self) { try await gate.startCapture() }
        #expect(gate.refusedStart)
        gate.allowStarts { .secureInputActive }
        await #expect(throws: CancellationError.self) { try await gate.startCapture() }
        #expect(native.startAttempts == 0, "no native start without a passing check")
        #expect(!activity.isActive)

        gate.allowStarts { nil }
        try await gate.startCapture()
        #expect(native.starts == 1)
        #expect(!gate.refusedStart)
        #expect(activity.isActive)
        await gate.stopCapture()
        #expect(!activity.isActive)
        #expect(log.values == [true, false])

        native.failStart = true
        await #expect(throws: CoreError.self) { try await gate.startCapture() }
        #expect(!activity.isActive, "a failed start leaves nothing running")
        #expect(!gate.refusedStart)
    }

    @Test("The gate refuses a native start once its opt-in is withdrawn, even with a passing check")
    func gateRefusesWithdrawnOptIn() async throws {
        let native = ScriptedWindowStream()
        let current = OSAllocatedUnfairLock(initialState: true)
        let activity = CaptureActivityState()
        let gate = GatedWindowCapture(native, activity: activity) { current.withLock { $0 } }
        gate.allowStarts { nil }
        current.withLock { $0 = false }
        await #expect(throws: CancellationError.self) { try await gate.startCapture() }
        #expect(gate.refusedStart)
        #expect(native.startAttempts == 0)
        #expect(!activity.isActive)
    }

    @Test("Disarming inside either start check preserves that step’s privacy refusal", arguments: [0, 1])
    func refusalDuringDisarm(_ passingChecks: Int) async {
        let native = ScriptedWindowStream(startShade: nil)
        let gate = GatedWindowCapture(native, activity: CaptureActivityState()) { true }
        let refusal = TransientRefusal()
        refusal.arm(.secureInputActive, after: passingChecks)
        gate.allowStarts { [weak gate] in
            let failure = refusal.next()
            if failure != nil { gate?.allowStarts(nil) }
            return failure
        }
        await #expect(throws: CancellationError.self) { try await gate.startCapture() }
        await gate.stopCapture()
        #expect(gate.startRefusal == .secureInputActive)
        #expect(native.startAttempts == 0)
        gate.allowStarts { nil }
        #expect(gate.startRefusal == nil)
    }

    @Test("A start the step's check refuses at either gate check records that refusal, kept through the teardown once the check passes; an opt-out records none",
          arguments: [0, 1])
    func gateRecordsStepRefusal(_ passingChecks: Int) async throws {
        let native = ScriptedWindowStream(startShade: nil)
        let activity = CaptureActivityState()
        let current = OSAllocatedUnfairLock(initialState: true)
        let gate = GatedWindowCapture(native, activity: activity) { current.withLock { $0 } }
        let refusal = TransientRefusal()
        refusal.arm(.secureInputActive, after: passingChecks)
        gate.allowStarts { refusal.next() }
        await #expect(throws: CancellationError.self) { try await gate.startCapture() }
        #expect(refusal.fired == 1)
        #expect(gate.refusedStart)
        #expect(gate.startRefusal == .secureInputActive)
        #expect(native.startAttempts == 0)
        #expect(!activity.isActive)
        gate.allowStarts(nil)
        await gate.stopCapture()
        #expect(gate.startRefusal == .secureInputActive, "the teardown keeps the step's refusal")

        gate.allowStarts { refusal.next() }
        #expect(gate.startRefusal == nil, "the next step starts without one")
        try await gate.startCapture()
        #expect(native.starts == 1)
        #expect(gate.startRefusal == nil && !gate.refusedStart)
        await gate.stopCapture()

        // An opt-out is no refusal of the step's: it may still take its screenshot.
        current.withLock { $0 = false }
        await #expect(throws: CancellationError.self) { try await gate.startCapture() }
        #expect(gate.refusedStart)
        #expect(gate.startRefusal == nil)
        #expect(native.startAttempts == 1)
    }

    @Test("Whatever changes while the native start's check runs (no step allowed, a new step, a stop, an opt-out, a cancellation) prevents the native call",
          .timeLimit(.minutes(1)), arguments: GateCheckRace.allCases)
    func gateRevalidatesAfterCheck(_ race: GateCheckRace) async throws {
        let native = ScriptedWindowStream(startShade: nil)
        let activity = CaptureActivityState()
        let log = ActivityLog()
        activity.setHandler { log.append($0) }
        let current = OSAllocatedUnfairLock(initialState: true)
        let gate = GatedWindowCapture(native, activity: activity) { current.withLock { $0 } }
        let checks = CallCounter()
        let stop = OSAllocatedUnfairLock<Task<Void, Never>?>(uncheckedState: nil)
        gate.allowStarts { [weak gate] in
            checks.increment()
            // The second check of a start is the native start's own.
            guard checks.value == 2, let gate else { return nil }
            switch race {
            case .noStarts: gate.allowStarts(nil)
            case .newStep: gate.allowStarts { nil }
            case .withdrawn: current.withLock { $0 = false }
            case .stopped: stop.withLockUnchecked { $0 = gate.beginStop() }
            case .cancelled: withUnsafeCurrentTask { $0?.cancel() }
            }
            return nil
        }
        await #expect(throws: CancellationError.self) { try await gate.startCapture() }
        if let stopping = stop.withLockUnchecked({ $0 }) { await stopping.value }
        #expect(checks.value == 2)
        #expect(native.startAttempts == 0, "no native call after a check that changed anything")
        #expect(gate.refusedStart)
        #expect(gate.startRefusal == nil, "no check refused: the step may take its screenshot")
        #expect(!activity.isActive)
        #expect(log.values.isEmpty, "never shown as capturing")
        #expect(native.stops == (race == .stopped ? 1 : 0))

        // The next clean start runs.
        current.withLock { $0 = true }
        gate.allowStarts { nil }
        try await gate.startCapture()
        #expect(native.starts == 1)
        #expect(activity.isActive)
        await gate.stopCapture()
        #expect(!activity.isActive)
    }

    @Test("A stop while a failed native start still owns its activity returns only once that activity ended, and stops nothing natively",
          .timeLimit(.minutes(1)))
    func stopJoinsFailedStart() async throws {
        let native = ScriptedWindowStream(startShade: nil)
        native.failStart = true
        let activity = CaptureActivityState()
        let log = ActivityLog()
        activity.setHandler { log.append($0) }
        let gate = GatedWindowCapture(native, activity: activity)
        let hold = Pause()
        gate.setHooks(.init(startSettling: { await hold.wait() }))
        gate.allowStarts { nil }
        let start = Task { try await gate.startCapture() }
        await hold.untilEntered()
        #expect(activity.isActive, "the failed start has not ended its activity yet")

        let stop = gate.beginStop()
        #expect(stop != nil, "the stop joins the failed start instead of returning at once")
        hold.open()
        await stop?.value
        #expect(!activity.isActive)
        await #expect(throws: CoreError.self) { try await start.value }
        #expect(native.stops == 0, "nothing ran: no native stop")
        #expect(log.values == [true, false])
        #expect(!gate.refusedStart, "a native failure stays one")

        native.failStart = false
        gate.setHooks(.init())
        try await gate.startCapture()
        #expect(activity.isActive && native.starts == 1)
        await gate.stopCapture()
        #expect(!activity.isActive)
        #expect(log.values == [true, false, true, false])
    }

    @Test("A native start that ends in cancellation is a refused start, not a native failure", .timeLimit(.minutes(1)))
    func gateCancelledStartIsNoFailure() async throws {
        let native = ScriptedWindowStream(startShade: nil)
        let activity = CaptureActivityState()
        let gate = GatedWindowCapture(native, activity: activity)
        gate.allowStarts { nil }
        native.cancelNextStart = true
        await #expect(throws: CancellationError.self) { try await gate.startCapture() }
        #expect(gate.refusedStart)
        #expect(gate.startRefusal == nil)
        #expect(!activity.isActive)

        // Cancelled while the native start runs.
        let hold = Pause()
        native.startHold = hold
        let start = Task { try await gate.startCapture() }
        await hold.untilEntered()
        start.cancel()
        hold.open()
        await #expect(throws: CancellationError.self) { try await start.value }
        #expect(gate.refusedStart)
        #expect(!activity.isActive)
        #expect(native.startAttempts == 2 && native.starts == 0)

        native.failStart = true
        await #expect(throws: CoreError.self) { try await gate.startCapture() }
        #expect(!gate.refusedStart, "a genuine native failure stays one")
    }

    @Test("Overlapping stops of two streams, in either order: activity stays on until the last native stop returned and repeated stops stop nothing twice",
          .timeLimit(.minutes(1)), arguments: [true, false])
    func overlappingStops(_ oldStopsFirst: Bool) async throws {
        let activity = CaptureActivityState()
        let log = ActivityLog()
        activity.setHandler { log.append($0) }
        let old = ScriptedWindowStream(startShade: nil), replacement = ScriptedWindowStream(startShade: nil)
        let first = GatedWindowCapture(old, activity: activity), second = GatedWindowCapture(replacement, activity: activity)
        first.allowStarts { nil }
        second.allowStarts { nil }

        try await first.startCapture()
        let hold = Pause()
        old.stopHold = hold
        // The core's stop and the teardown's: one native stop, both wait for it.
        let coreStop = Task { await first.stopCapture() }
        await hold.untilEntered()
        let teardownStop = Task { await first.stopCapture() }
        try await second.startCapture()
        #expect(activity.isActive)

        if oldStopsFirst {
            hold.open()
            await coreStop.value
            await teardownStop.value
            #expect(activity.isActive, "the replacement still captures")
            await first.stopCapture()
            #expect(activity.isActive, "a later stop of the old stream never hides the replacement")
            await second.stopCapture()
        } else {
            await second.stopCapture()
            #expect(activity.isActive, "the old stream's native stop has not returned")
            hold.open()
            await coreStop.value
            await teardownStop.value
        }
        #expect(!activity.isActive)
        #expect(log.values == [true, false])
        #expect(old.stops == 1 && replacement.stops == 1, "no duplicate native stops")
        await first.stopCapture()
        await second.stopCapture()
        #expect(old.stops == 1 && replacement.stops == 1)
    }

    @Test("A start waits for the same stream's stop in progress", .timeLimit(.minutes(1)))
    func startWaitsForStop() async throws {
        let native = ScriptedWindowStream(startShade: nil)
        let activity = CaptureActivityState()
        let gate = GatedWindowCapture(native, activity: activity)
        gate.allowStarts { nil }
        try await gate.startCapture()
        let hold = Pause()
        native.stopHold = hold
        let stop = Task { await gate.stopCapture() }
        await hold.untilEntered()
        let start = Task { try await gate.startCapture() }
        hold.open()
        await stop.value
        try await start.value
        #expect(native.events == ["start", "stop", "stopped", "start"])
        #expect(activity.isActive)
        await gate.stopCapture()
        #expect(!activity.isActive)
    }

    @Test("A stop while the native start is suspended before its stream registered joins it: the stream stops, the activity ends after it, and a rearm runs one stream",
          .timeLimit(.minutes(1)), arguments: [false, true])
    func stopJoinsUnregisteredStart(_ startFails: Bool) async throws {
        let native = LateRegisteringStream()
        let activity = CaptureActivityState()
        let log = ActivityLog()
        activity.setHandler { log.append($0) }
        let current = OSAllocatedUnfairLock(initialState: true)
        let gate = GatedWindowCapture(native, activity: activity) { current.withLock { $0 } }
        gate.allowStarts { nil }
        let hold = Pause(), stopEntered = Pause()
        stopEntered.open()
        native.startHold = hold
        native.stopSignal = stopEntered
        native.failNextStart = startFails

        let start = Task { try await gate.startCapture() }
        await hold.untilEntered()
        #expect(activity.isActive, "the activity covers the start request")
        // The opt-out: the gate refuses later starts, and its stop finds nothing registered yet.
        current.withLock { $0 = false }
        gate.allowStarts(nil)
        let stop = Task { await gate.stopCapture() }
        await stopEntered.untilEntered()
        #expect(native.stops == 1 && native.started == 0)
        #expect(activity.isActive, "the stop waits for the start in flight")

        hold.open()
        await stop.value
        await #expect(throws: CancellationError.self) { try await start.value }
        #expect(native.running == 0, "nothing keeps running untracked")
        #expect(native.started == (startFails ? 0 : 1))
        #expect(native.stops == (startFails ? 1 : 2), "a stream registered after the first stop is stopped exactly once more")
        #expect(!activity.isActive)
        #expect(log.values == [true, false])
        #expect(gate.refusedStart, "a start stopped while starting is no native failure")
        await gate.stopCapture()
        #expect(native.stops == (startFails ? 1 : 2), "a later stop stops nothing more")

        // Refused while opted out; a rearm starts exactly one stream.
        await #expect(throws: CancellationError.self) { try await gate.startCapture() }
        #expect(native.attempts == 1)
        current.withLock { $0 = true }
        gate.allowStarts { nil }
        try await gate.startCapture()
        #expect(native.running == 1 && native.attempts == 2)
        #expect(activity.isActive)
        await gate.stopCapture()
        #expect(native.running == 0)
        #expect(!activity.isActive)
        #expect(log.values == [true, false, true, false])
    }

    @Test("A restart of the same stream proceeds only once the earlier stop or failed start removed its activity, so it stays shown",
          .timeLimit(.minutes(1)), arguments: [false, true])
    func restartWaitsForActivityRemoval(_ afterFailedStart: Bool) async throws {
        let native = LateRegisteringStream()
        let activity = CaptureActivityState()
        let log = ActivityLog()
        activity.setHandler { log.append($0) }
        let gate = GatedWindowCapture(native, activity: activity)
        // Every check runs once the earlier activity is gone and before this start's own.
        let seen = OSAllocatedUnfairLock(initialState: [Bool]())
        gate.allowStarts { seen.withLock { $0.append(activity.isActive) }; return nil }
        let hold = Pause()

        let restart: Task<Void, any Error>
        if afterFailedStart {
            native.startHold = hold
            native.failNextStart = true
            let first = Task { try await gate.startCapture() }
            await hold.untilEntered()
            restart = Task { try await gate.startCapture() }
            // Scheduling only: the restart queues behind the start in flight.
            try await Task.sleep(for: .milliseconds(50))
            #expect(native.attempts == 1, "no native start alongside another")
            hold.open()
            await #expect(throws: CoreError.self) { try await first.value }
        } else {
            try await gate.startCapture()
            native.stopHold = hold
            let stop = Task { await gate.stopCapture() }
            await hold.untilEntered()
            restart = Task { try await gate.startCapture() }
            try await Task.sleep(for: .milliseconds(50))
            #expect(native.attempts == 1, "no native start alongside a stop")
            hold.open()
            await stop.value
        }
        try await restart.value
        #expect(native.running == 1)
        #expect(activity.isActive, "the earlier stream's activity never hides the restart")
        #expect(log.values == [true, false, true])
        #expect(seen.withLock { $0 }.allSatisfy { !$0 })
        await gate.stopCapture()
        #expect(native.running == 0)
        #expect(!activity.isActive)
    }

    // MARK: Geometry and lifetime

    @Test("A resize reconfigures the output and never serves a frame of the old size; a move alone reconfigures nothing")
    func resizeWaitsForNewOutput() async throws {
        // Give the scripted update the full frame wait even if the previous frame is stale.
        let source = source(limits: limits(frameWait: .seconds(5), staleFrameWait: .seconds(5)))
        source.setArmed(true)
        _ = try await capture(source).get()

        let resized = CGRect(origin: VisualFixture.frame.origin, size: CGSize(width: 900, height: 500))
        let stream = stream
        let image = try await whileStepWaits({ stream.emit(shade: 90, unknownDamage: true) }) {
            await self.capture(source, frame: resized)
        }.get()
        #expect(stream.outputs == [resized.size])
        let expected = try CoreEngine.recommendedCaptureSize(windowSize: resized.size, scale: 2)
        #expect(image.configuredWidth == Int(expected.width) && image.configuredHeight == Int(expected.height))
        #expect(image.contentRect == PixelRect(x: 0, y: 0, width: expected.width, height: expected.height))
        #expect(shade(of: image) == 90)

        let moved = resized.offsetBy(dx: 300, dy: 40)
        let again = try await whileStepWaits({ stream.emit(shade: 95, unknownDamage: true) }) {
            await self.capture(source, frame: moved)
        }.get()
        #expect(shade(of: again) == 95)
        #expect(stream.outputs.count == 1)
        #expect(screenshots.captureCalls == 0)
    }

    @Test("Stop releases the stream and every buffer at once; later steps take screenshots", .timeLimit(.minutes(1)))
    func stopReleasesEverything() async throws {
        let source = source()
        let log = ActivityLog()
        source.onCaptureActivity { log.append($0) }
        source.setArmed(true)
        _ = try await capture(source).get()
        #expect(await source.isStreaming)
        #expect(source.isCapturing)

        await source.stop()
        #expect(await source.isStreaming == false)
        #expect(source.isCapturing == false)
        #expect(log.values.last == false)
        #expect(await source.retainedImages == 0)
        #expect(stream.stops >= 1)
        _ = try await capture(source).get()
        #expect(screenshots.captureCount == 1)
        #expect(stream.starts == 1)

        // Disarming without waiting stops the stream too. Until its native
        // stop returned it still counts as streaming and capturing.
        source.setArmed(true)
        _ = try await capture(source).get()
        #expect(await source.isStreaming)
        let hold = Pause()
        stream.stopHold = hold
        source.setArmed(false)
        await hold.untilEntered()
        #expect(await source.isStreaming, "stopping, not stopped")
        #expect(source.isCapturing)
        #expect(log.values.last == true)
        let stopped = Task { await source.stop() }
        hold.open()
        await stopped.value
        #expect(await source.isStreaming == false)
        #expect(source.isCapturing == false)
        #expect(log.values.last == false)
        #expect(stream.events.suffix(2) == ["stop", "stopped"], "one native stop for the disarm, the stop() joined it")
        #expect(await source.retainedImages == 0)
    }

    @Test("A replacement stream is created only after the earlier one's native stop returned; the indicator stays on until then",
          .timeLimit(.minutes(1)))
    func replacementWaitsForPriorStop() async throws {
        // The replacement step reports when it waits for the earlier stop or,
        // if it did not wait, when it creates its stream.
        let progress = OSAllocatedUnfairLock<Pause?>(uncheckedState: nil)
        let reached: @Sendable () async -> Void = { await progress.withLockUnchecked { $0 }?.wait() }
        let source = source(beforeFactoryReturns: reached)
        let log = ActivityLog()
        source.onCaptureActivity { log.append($0) }
        await source.setHooks(.init(awaitingPriorStop: reached))
        source.setArmed(true)
        _ = try await capture(source).get()
        #expect(stream.events == ["factory", "start"])

        // Hold run 1's teardown in its native stop, then opt in again and start a step.
        let hold = Pause()
        stream.stopHold = hold
        source.setArmed(false)
        await hold.untilEntered()
        let waiting = Pause()
        waiting.open()
        progress.withLockUnchecked { $0 = waiting }
        source.setArmed(true)
        let step = Task { await capture(source) }
        await waiting.untilEntered()
        #expect(factoryCalls.value == 1, "no replacement while the earlier stream is stopping")
        #expect(stream.startAttempts == 1)
        #expect(source.isCapturing, "run 1 has not stopped yet")
        #expect(await source.isStreaming)

        hold.open()
        let image = try await step.value.get()
        #expect(shade(of: image) == 40, "the replacement's own first frame")
        #expect(stream.events == ["factory", "start", "stop", "stopped", "factory", "start"],
                "one native stop for run 1 (the core's and the teardown's were joined), then the replacement")
        #expect(source.isCapturing)
        #expect(log.values == [true, false, true], "off exactly while nothing captured")

        stream.stopHold = nil
        await source.stop()
        #expect(source.isCapturing == false)
        #expect(log.values == [true, false, true, false])
        #expect(stream.stops == 2)
    }

    @Test("Turning continuous capture off while a step's start is queued in the core: the gate refuses the native start")
    func disarmDuringQueuedAcquisition() async throws {
        let source = source()
        await source.setHooks(.init(beforeAcquire: { source.setArmed(false) }))
        source.setArmed(true)
        let image = try await capture(source).get()
        #expect(isScreenshot(image), "disarmed: one screenshot, as without the opt-in")
        #expect(stream.startAttempts == 0, "no native start after the opt-in was withdrawn")
        await source.stop()
        #expect(source.isCapturing == false)
        #expect(await source.isStreaming == false)
    }

    @Test("The core stops an idle stream after exactly its grace; the next step restarts it")
    func idleGraceStopsStream() async throws {
        let source = source(limits: limits(idleGrace: .milliseconds(150)))
        #expect(source.idleGrace == .milliseconds(150))
        source.setArmed(true)
        _ = try await capture(source).get()
        let released = ContinuousClock.now
        #expect(source.isCapturing)
        #expect(await eventually { stream.stops == 1 })
        #expect(ContinuousClock.now - released >= .milliseconds(140), "not before the stated idle time")
        #expect(await eventually { source.isCapturing == false })
        #expect(await source.retainedImages == 0)

        let image = try await capture(source).get()
        #expect(shade(of: image) == 40)
        #expect(stream.starts == 2)
        #expect(await source.counters.streamStarts == 1, "the same scope restarts its stream")
        #expect(await source.counters.framesCopied == 2)
        #expect(screenshots.captureCalls == 0)
    }

    @Test("Releasing the source stops its stream")
    func deallocationStopsStream() async throws {
        var source: StreamedVisualFrameSource? = source()
        source?.setArmed(true)
        _ = try await capture(source!).get()
        #expect(stream.starts == 1)
        source = nil
        #expect(await eventually { stream.stops >= 1 })
    }

    @Test("A stream that can't be created or started falls back, and isn't retried until the next opt-in")
    func unsupportedStreamFallsBack() async throws {
        let failing = source(factoryFails: true)
        failing.setArmed(true)
        _ = try await capture(failing).get()
        _ = try await capture(failing).get()
        #expect(factoryCalls.value == 1)
        #expect(screenshots.captureCount == 2)
        failing.setArmed(false)
        failing.setArmed(true)
        _ = try await capture(failing).get()
        #expect(factoryCalls.value == 2)

        let refusing = StreamedVisualFrameSourceTests()
        refusing.stream.failStart = true
        let source = refusing.source()
        source.setArmed(true)
        _ = try await refusing.capture(source).get()
        _ = try await refusing.capture(source).get()
        #expect(refusing.stream.startAttempts == 1)
        #expect(refusing.screenshots.captureCount == 2)
        #expect(await source.isStreaming == false)
    }

    @Test("Detail captures and refused pre-screenshot checks never touch the stream")
    func refusalsAndDetail() async throws {
        let source = source()
        source.setArmed(true)
        _ = try await capture(source, maxLongEdge: 2_560).get()
        #expect(screenshots.state.withLockUnchecked { $0.captures } == [2_560])
        #expect(factoryCalls.value == 0)

        let refused = await capture(source) { () throws(VisualGuidanceFailure) in throw .secureInputActive }
        #expect(throws: VisualGuidanceFailure.secureInputActive) { try refused.get() }
        #expect(factoryCalls.value == 0)
        #expect(screenshots.captureCount == 1)
    }

    @Test("Through the acquirer, a streamed frame passes the same checks before and after and is prepared like a screenshot")
    func acquirerUsesStream() async throws {
        let source = source()
        source.setArmed(true)
        let revalidation = ScriptedRevalidation(source: screenshots)
        let acquirer = VisualGuidanceAcquirer(source: source, ownProcessID: VisualFixture.ownPID, now: { 0 })
        let prepared = try await acquirer.acquire(VisualFixture.request(), revalidate: revalidation.closure, isCurrent: { true })
        #expect(revalidation.calls == [0], "one fresh Accessibility read after the frame, no screenshot")
        #expect(prepared.image.pixelWidth == 1_600 && prepared.image.pixelHeight == 1_000)
        #expect(prepared.residualRisks == [.pixelsNotProvenSafe])
        let preview = try #require(prepared.previewImage())
        #expect(SyntheticImages.isClose(SyntheticImages.pixel(preview, x: 20, y: 20), SyntheticImages.RGB(r: 40, g: 40, b: 40), tolerance: 4))
        #expect(screenshots.state.withLockUnchecked { $0.identityCalls } == 2, "the window is looked up before and after")

        // A window that moved after the frame is refused by the acquirer, as for a screenshot.
        screenshots.state.withLockUnchecked {
            $0.identityCalls = 0
            $0.identities = [VisualFixture.identity(), VisualFixture.identity(frame: VisualFixture.frame.offsetBy(dx: 20, dy: 0))]
        }
        await #expect(throws: VisualGuidanceFailure.geometryChanged) {
            try await acquirer.acquire(VisualFixture.request(), revalidate: revalidation.closure, isCurrent: { true })
        }

        // Not current: nothing streams or is taken.
        let idle = StreamedVisualFrameSourceTests()
        let stopped = idle.source()
        stopped.setArmed(true)
        let cancelled = VisualGuidanceAcquirer(source: stopped, ownProcessID: VisualFixture.ownPID, now: { 0 })
        await #expect(throws: VisualGuidanceFailure.cancelled) {
            try await cancelled.acquire(VisualFixture.request(), revalidate: { VisualFixture.fresh() }, isCurrent: { false })
        }
        #expect(idle.factoryCalls.value == 0)
    }
}

@Suite("Stream frame presentation times")
struct StreamPresentationTimeTests {
    private func hostTime(_ units: UInt64) -> CMTime { CMClockMakeHostTimeFromSystemUnits(units) }

    @Test("Only a numeric host time no later than delivery, near the display time when there is one, is trusted")
    func trustedPresentationTime() {
        let now = mach_absolute_time()
        let earlier = now - SessionClock.machUnits(nanoseconds: 5_000_000)
        let presented = WindowCaptureService.trustedPresentationTime(hostTime(earlier), displayTime: earlier, receivedAt: now)
        #expect(presented.map { abs(Int64(bitPattern: $0 &- earlier)) <= 1 } == true)
        #expect(WindowCaptureService.trustedPresentationTime(hostTime(earlier), displayTime: nil, receivedAt: now) != nil)
        #expect(WindowCaptureService.trustedPresentationTime(.invalid, displayTime: earlier, receivedAt: now) == nil)
        #expect(WindowCaptureService.trustedPresentationTime(.indefinite, displayTime: nil, receivedAt: now) == nil)
        #expect(WindowCaptureService.trustedPresentationTime(.zero, displayTime: nil, receivedAt: now) == nil)
        let later = now + SessionClock.machUnits(nanoseconds: 50_000_000)
        #expect(WindowCaptureService.trustedPresentationTime(hostTime(later), displayTime: nil, receivedAt: now) == nil,
                "a time after delivery is not this host clock")
        let far = earlier - SessionClock.machUnits(nanoseconds: 3_000_000_000)
        #expect(WindowCaptureService.trustedPresentationTime(hostTime(far), displayTime: earlier, receivedAt: now) == nil,
                "a time far from the display time is another timebase")
    }

    @Test("The store keeps each frame's time with its pixels and keeps no pixels while retention is off")
    func storeTimesAndRetention() throws {
        let store = LatestFrameStore()
        let buffer = try #require(ScriptedWindowStream.buffer(width: 4, height: 4, shade: 1))
        store.replacePending(sequence: 1, buffer: buffer, presentationTime: 77)
        guard case .claimed = store.claim(sequence: 1) else { Issue.record("frame 1 not claimed"); return }
        #expect(store.presentationTime(ofClaimed: 1) == 77)
        #expect(store.presentationTime(ofClaimed: 2) == nil)
        store.endProcessing()

        store.setRetaining(false)
        #expect(store.retainedCount == 0, "turning retention off releases idle pixels")
        store.replacePending(sequence: 2, buffer: buffer, presentationTime: 78)
        #expect(store.retainedCount == 0)
        guard case .missing = store.claim(sequence: 2) else { Issue.record("unretained pixels claimed"); return }

        store.setRetaining(true)
        store.replacePending(sequence: 3, buffer: buffer)
        guard case .claimed = store.claim(sequence: 3) else { Issue.record("frame 3 not claimed"); return }
        #expect(store.presentationTime(ofClaimed: 3) == nil, "no time given, none trusted")
    }
}

/// Stands in for ``WindowCaptureService``'s lifecycle: a start registers its
/// stream with a ``NativeStreamLifecycle`` only after a suspension the test
/// controls, and a stop detaches only a registered stream. Counts the streams
/// still running. No screen is captured.
final class LateRegisteringStream: CaptureStreamControlling, @unchecked Sendable {
    final class Native {}

    private struct State {
        var running: Set<ObjectIdentifier> = []
        var attempts = 0
        var started = 0
        var stops = 0
        var failNextStart = false
        /// Holds the next start before its stream registers.
        var startHold: Pause?
        /// Holds each stop after it detached the stream.
        var stopHold: Pause?
        /// Entered by each stop after it detached the stream.
        var stopSignal: Pause?
    }

    private let state = OSAllocatedUnfairLock(uncheckedState: State())
    private let streams = NativeStreamLifecycle<Native>()

    var running: Int { state.withLockUnchecked { $0.running.count } }
    var attempts: Int { state.withLockUnchecked { $0.attempts } }
    var started: Int { state.withLockUnchecked { $0.started } }
    var stops: Int { state.withLockUnchecked { $0.stops } }
    var failNextStart: Bool {
        get { state.withLockUnchecked { $0.failNextStart } }
        set { state.withLockUnchecked { $0.failNextStart = newValue } }
    }
    var startHold: Pause? {
        get { state.withLockUnchecked { $0.startHold } }
        set { state.withLockUnchecked { $0.startHold = newValue } }
    }
    var stopHold: Pause? {
        get { state.withLockUnchecked { $0.stopHold } }
        set { state.withLockUnchecked { $0.stopHold = newValue } }
    }
    var stopSignal: Pause? {
        get { state.withLockUnchecked { $0.stopSignal } }
        set { state.withLockUnchecked { $0.stopSignal = newValue } }
    }

    func startCapture() async throws {
        let (hold, fail) = state.withLockUnchecked { state in
            state.attempts += 1
            defer { state.startHold = nil; state.failNextStart = false }
            return (state.startHold, state.failNextStart)
        }
        // Building the native stream before it registers.
        await hold?.wait()
        try await streams.start(Native(), start: { stream in
            if fail { throw CoreError.unavailable }
            self.state.withLockUnchecked { state in
                state.started += 1
                state.running.insert(ObjectIdentifier(stream))
            }
        }, stop: { stream in
            _ = self.state.withLockUnchecked { $0.running.remove(ObjectIdentifier(stream)) }
        })
    }

    func stopCapture() async {
        let stream = streams.detach()
        let (hold, signal) = state.withLockUnchecked { state in
            state.stops += 1
            return (state.stopHold, state.stopSignal)
        }
        await signal?.wait()
        await hold?.wait()
        if let stream { _ = state.withLockUnchecked { $0.running.remove(ObjectIdentifier(stream)) } }
    }
}
