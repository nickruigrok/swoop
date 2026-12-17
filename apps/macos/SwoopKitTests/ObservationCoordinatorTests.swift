import CoreGraphics
import Foundation
import os
import Testing
@testable import SwoopKit

/// Records start and stop commands instead of capturing anything.
final class FakeCapture: CaptureStreamControlling, @unchecked Sendable {
    private let counts = OSAllocatedUnfairLock(initialState: (starts: 0, stops: 0, outputs: [(size: CGSize, scale: CGFloat)]()))
    var failStart = false

    var starts: Int { counts.withLock { $0.starts } }
    var stops: Int { counts.withLock { $0.stops } }
    /// Output reconfigurations requested, in order.
    var outputs: [(size: CGSize, scale: CGFloat)] { counts.withLock { $0.outputs } }

    func startCapture() async throws {
        if failStart { throw CoreError.unavailable }
        counts.withLock { $0.starts += 1 }
    }

    func stopCapture() async {
        counts.withLock { $0.stops += 1 }
    }

    func updateOutput(windowSize: CGSize, scale: CGFloat) async -> UInt64? {
        counts.withLock { $0.outputs.append((windowSize, scale)); return UInt64($0.outputs.count) }
    }
}

/// A capture whose start suspends until released; records whether a stream is left running.
final class GatedCapture: CaptureStreamControlling, @unchecked Sendable {
    let entered = Gate()
    let release = Gate()
    private let failStart: Bool
    private let state = OSAllocatedUnfairLock(initialState: (running: false, starts: 0, stops: 0))

    init(failStart: Bool = false) { self.failStart = failStart }

    var running: Bool { state.withLock { $0.running } }
    var starts: Int { state.withLock { $0.starts } }
    var stops: Int { state.withLock { $0.stops } }

    func startCapture() async throws {
        entered.open()
        await release.wait()
        if failStart { throw CoreError.unavailable }
        state.withLock { $0.running = true; $0.starts += 1 }
    }

    func stopCapture() async {
        state.withLock { $0.running = false; $0.stops += 1 }
    }
}

/// A manually advanced clock.
final class ManualClock: @unchecked Sendable {
    private let value = OSAllocatedUnfairLock(initialState: UInt64(0))
    var now: UInt64 { value.withLock { $0 } }
    func advance(to time: UInt64) { value.withLock { $0 = max($0, time) } }
}

private let ms: UInt64 = 1_000_000

private func capabilities(capture: CapabilityStatus) -> CapabilitySnapshot {
    var snapshot = CapabilitySnapshot()
    snapshot[.targetSelection] = .available
    snapshot[.visualCapture] = capture
    return snapshot
}

private let initialTransform = WindowTransform(
    imageWidth: 1600, imageHeight: 1000, content: PixelRect(x: 0, y: 0, width: 1600, height: 1000),
    windowSize: CGSize(width: 800, height: 500), windowOrigin: CGPoint(x: 10, y: 40)
)

private func sample(_ sequence: UInt64, at time: UInt64, width: UInt32 = 1600, damage: [PixelRect]? = [], status: FrameStatus = .complete) -> CapturedSample {
    CapturedSample(sequence: sequence, captureTime: time, status: status, pixelWidth: width, pixelHeight: 1000,
                   contentRect: PixelRect(x: 0, y: 0, width: width, height: 1000), dirtyRects: damage)
}

@Suite("Observation coordinator")
struct ObservationCoordinatorTests {
    @Test("Capture starts on first acquire and stops after the grace period")
    func releaseOnIdle() async throws {
        let clock = ManualClock()
        let capture = FakeCapture()
        let coordinator = try ObservationCoordinator(releaseGrace: 20 * ms, now: { clock.now })
        try await coordinator.setCapabilities(capabilities(capture: .available))
        try await coordinator.begin(sessionID: 5, targetID: 1, transform: initialTransform, capture: capture)
        #expect(capture.starts == 0, "selecting a target does not capture")
        try await coordinator.acquire(.model)
        #expect(capture.starts == 1)
        try await coordinator.acquire(.verifier)
        #expect(capture.starts == 1)
        try await coordinator.release(.model)
        try await coordinator.release(.verifier)
        #expect(capture.stops == 0)
        clock.advance(to: 20 * ms)
        // The coordinator's deadline task fires after the real grace delay.
        for _ in 0..<100 where capture.stops == 0 {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(capture.stops == 1)
        await coordinator.end(.userStop)
        #expect(capture.stops == 1, "nothing left to stop")
    }

    @Test("Ending the session stops immediately and ignores late results")
    func endIsImmediate() async throws {
        let clock = ManualClock()
        let capture = FakeCapture()
        let coordinator = try ObservationCoordinator(now: { clock.now })
        try await coordinator.setCapabilities(capabilities(capture: .available))
        try await coordinator.begin(sessionID: 5, targetID: 1, transform: initialTransform, capture: capture)
        try await coordinator.acquire(.verifier)
        try await coordinator.ingest(sample(1, at: 0))
        clock.advance(to: ms)
        let observation = try await coordinator.take(.verifier)
        #expect(observation.kind == .full)
        await coordinator.end(.userStop)
        #expect(capture.stops == 1)
        await #expect(throws: CoreError.invalidState) { try await coordinator.take(.verifier) }
        #expect(try await coordinator.ingest(sample(2, at: 2 * ms)) == nil, "late frames are dropped")

        // A new session on the same window must not accept the old ticket.
        try await coordinator.begin(sessionID: 6, targetID: 1, transform: initialTransform, capture: capture)
        try await coordinator.acquire(.verifier)
        #expect(try await coordinator.acknowledge(.verifier, ticket: observation.ticket, outcome: .processed) == .ignored)
    }

    @Test("A resized capture bumps the geometry revision and requires a fresh overview")
    func geometryFromSamples() async throws {
        let clock = ManualClock()
        let capture = FakeCapture()
        let coordinator = try ObservationCoordinator(now: { clock.now })
        try await coordinator.setCapabilities(capabilities(capture: .available))
        try await coordinator.begin(sessionID: 5, targetID: 1, transform: initialTransform, capture: capture)
        try await coordinator.acquire(.verifier)
        try await coordinator.ingest(sample(1, at: 0))
        let baseline = try await coordinator.take(.verifier)
        _ = try await coordinator.acknowledge(.verifier, ticket: baseline.ticket, outcome: .processed)

        try await coordinator.windowBoundsChanged(origin: CGPoint(x: 10, y: 40), size: CGSize(width: 600, height: 500))
        await coordinator.outputUpdated(generation: 1)
        var resized = sample(2, at: ms, width: 1200, damage: [PixelRect(x: 0, y: 0, width: 10, height: 10)])
        resized.outputGeneration = 1
        let decision = try await coordinator.ingest(resized)
        #expect(decision?.disposition == .accepted)
        let scope = try #require(await coordinator.scope)
        #expect(scope.geometryRevision == 3, "bounds change and new pixel size")
        #expect(scope.transform.imageWidth == 1200)
        let fresh = try await coordinator.take(.verifier)
        #expect(fresh.kind == .full && fresh.fullReason == .geometryChanged)
        await #expect(throws: CoreError.stale) {
            try await coordinator.mapToWindow(PixelRect(x: 0, y: 0, width: 10, height: 10), geometryRevision: 1)
        }
    }

    @Test("Missing dirty rectangles and dropped samples force a conservative refresh")
    func conservativeRefresh() async throws {
        let clock = ManualClock()
        let coordinator = try ObservationCoordinator(now: { clock.now })
        try await coordinator.setCapabilities(capabilities(capture: .available))
        try await coordinator.begin(sessionID: 5, targetID: 1, transform: initialTransform, capture: FakeCapture())
        try await coordinator.acquire(.verifier)
        try await coordinator.ingest(sample(1, at: 0))
        let baseline = try await coordinator.take(.verifier)
        _ = try await coordinator.acknowledge(.verifier, ticket: baseline.ticket, outcome: .processed)

        let unknown = try await coordinator.ingest(sample(2, at: ms, damage: nil))
        #expect(unknown?.flags.contains(.unknownDamage) == true)
        let first = try await coordinator.take(.verifier)
        #expect(first.kind == .full && first.fullReason == .unknownDamage)
        _ = try await coordinator.acknowledge(.verifier, ticket: first.ticket, outcome: .processed)

        let gap = try await coordinator.ingest(sample(9, at: 2 * ms, damage: [PixelRect(x: 0, y: 0, width: 4, height: 4)]))
        #expect(gap?.disposition == .discontinuity)
        let second = try await coordinator.take(.verifier)
        #expect(second.kind == .full && second.fullReason == .discontinuity)
    }

    @Test("Without Screen Recording no capture is attempted")
    func capabilityGate() async throws {
        let capture = FakeCapture()
        let coordinator = try ObservationCoordinator(now: { 0 })
        try await coordinator.setCapabilities(capabilities(capture: .permissionRequired))
        try await coordinator.begin(sessionID: 5, targetID: 1, transform: initialTransform, capture: capture)
        await #expect(throws: CoreError.unavailable) { try await coordinator.acquire(.verifier) }
        #expect(capture.starts == 0)
    }

    @Test("Revoking capture while streaming ends the scope")
    func revocation() async throws {
        let capture = FakeCapture()
        let coordinator = try ObservationCoordinator(now: { 0 })
        try await coordinator.setCapabilities(capabilities(capture: .available))
        try await coordinator.begin(sessionID: 5, targetID: 1, transform: initialTransform, capture: capture)
        try await coordinator.acquire(.model)
        try await coordinator.setCapabilities(capabilities(capture: .denied))
        #expect(capture.stops == 1)
        #expect(await coordinator.scope == nil)
    }

    @Test("A failed stream start ends the scope")
    func failedStart() async throws {
        let capture = FakeCapture()
        capture.failStart = true
        let coordinator = try ObservationCoordinator(now: { 0 })
        try await coordinator.setCapabilities(capabilities(capture: .available))
        try await coordinator.begin(sessionID: 5, targetID: 1, transform: initialTransform, capture: capture)
        try await coordinator.acquire(.model)
        #expect(await coordinator.scope == nil)
    }

    @Test("Stop while the native start is suspended leaves no stream running")
    func stopDuringSuspendedStart() async throws {
        let capture = GatedCapture()
        let coordinator = try ObservationCoordinator(now: { 0 })
        try await coordinator.setCapabilities(capabilities(capture: .available))
        try await coordinator.begin(sessionID: 5, targetID: 1, transform: initialTransform, capture: capture)
        let acquiring = Task { try await coordinator.acquire(.model) }
        await capture.entered.wait()
        await coordinator.end(.userStop)
        capture.release.open()
        try await acquiring.value
        #expect(capture.starts == 1)
        #expect(capture.running == false, "the stream that finished starting after Stop was stopped")
        #expect(await coordinator.scope == nil)
    }

    @Test("A superseded start's late success or failure never affects the replacement")
    func supersededStart() async throws {
        for failing in [false, true] {
            let first = GatedCapture(failStart: failing)
            let coordinator = try ObservationCoordinator(now: { 0 })
            try await coordinator.setCapabilities(capabilities(capture: .available))
            try await coordinator.begin(sessionID: 5, targetID: 1, transform: initialTransform, capture: first)
            let acquiring = Task { try await coordinator.acquire(.model) }
            await first.entered.wait()

            let second = FakeCapture()
            try await coordinator.begin(sessionID: 6, targetID: 1, transform: initialTransform, capture: second)
            try await coordinator.acquire(.model)
            #expect(second.starts == 1)

            first.release.open()
            try await acquiring.value
            #expect(first.running == false)
            #expect(await coordinator.scope?.sessionID == 6, "failing: \(failing)")
            #expect(second.stops == 0, "the replacement keeps capturing (failing: \(failing))")
            await coordinator.end(.userStop)
        }
    }

    @Test("A release while the start is suspended keeps its grace deadline")
    func deadlineSurvivesSuspendedStart() async throws {
        let clock = ManualClock()
        let capture = GatedCapture()
        let coordinator = try ObservationCoordinator(releaseGrace: 20 * ms, now: { clock.now })
        try await coordinator.setCapabilities(capabilities(capture: .available))
        try await coordinator.begin(sessionID: 5, targetID: 1, transform: initialTransform, capture: capture)
        let acquiring = Task { try await coordinator.acquire(.model) }
        await capture.entered.wait()
        try await coordinator.release(.model)
        clock.advance(to: 20 * ms)
        capture.release.open()
        try await acquiring.value
        for _ in 0..<100 where capture.running || capture.stops == 0 {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(capture.stops >= 1)
        #expect(capture.running == false, "the stream stops after the grace period")
    }

    @Test("Acquiring after the grace period expired restarts instead of reusing the stream")
    func restartAfterExpiredGrace() async throws {
        let clock = ManualClock()
        let capture = FakeCapture()
        // The real deadline timer sleeps 10 s, so only the acquire can observe expiry.
        let coordinator = try ObservationCoordinator(releaseGrace: 10_000 * ms, now: { clock.now })
        try await coordinator.setCapabilities(capabilities(capture: .available))
        try await coordinator.begin(sessionID: 5, targetID: 1, transform: initialTransform, capture: capture)
        try await coordinator.acquire(.model)
        try await coordinator.ingest(sample(1, at: 0))
        try await coordinator.release(.model)
        clock.advance(to: 10_000 * ms)
        try await coordinator.acquire(.verifier)
        #expect(capture.stops == 1, "the expired stream is stopped and its buffers released")
        #expect(capture.starts == 2, "then a fresh stream starts")
        #expect(try await coordinator.take(.verifier).kind == .nothingAvailable, "no pixels from the old stream")
        await coordinator.end(.userStop)
        #expect(capture.stops == 2)
    }

    @Test("Missing content geometry withholds mapping and recovers with a fresh baseline")
    func unknownGeometry() async throws {
        let clock = ManualClock()
        let coordinator = try ObservationCoordinator(now: { clock.now })
        try await coordinator.setCapabilities(capabilities(capture: .available))
        try await coordinator.begin(sessionID: 5, targetID: 1, transform: initialTransform, capture: FakeCapture())
        try await coordinator.acquire(.verifier)
        let changed = PixelRect(x: 0, y: 0, width: 10, height: 10)

        // The initial transform is not trusted until a sample confirms it.
        var unconfirmed = sample(1, at: 0)
        unconfirmed.contentRect = nil
        #expect(try await coordinator.ingest(unconfirmed)?.disposition == .discontinuity)
        #expect(try await coordinator.take(.verifier).kind == .nothingAvailable)
        await #expect(throws: CoreError.unavailable) { try await coordinator.mapToWindow(changed, geometryRevision: 1) }

        try await coordinator.ingest(sample(2, at: ms))
        #expect(await coordinator.scope?.geometryRevision == 1, "a confirming sample does not bump the revision")
        let baseline = try await coordinator.take(.verifier)
        #expect(baseline.kind == .full)
        _ = try await coordinator.acknowledge(.verifier, ticket: baseline.ticket, outcome: .processed)
        #expect(try await coordinator.mapToWindow(changed, geometryRevision: 1) == CGRect(x: 0, y: 0, width: 5, height: 5))

        var unknown = sample(3, at: 2 * ms, damage: [changed])
        unknown.contentRect = nil
        let decision = try await coordinator.ingest(unknown)
        #expect(decision?.disposition == .discontinuity, "pixels without geometry are never applied")
        #expect(try await coordinator.take(.verifier).kind == .nothingAvailable)
        await #expect(throws: CoreError.unavailable) { try await coordinator.mapToWindow(changed, geometryRevision: 1) }

        // Same content rectangle as before: still a new revision and a fresh baseline.
        try await coordinator.ingest(sample(4, at: 3 * ms))
        #expect(await coordinator.scope?.geometryRevision == 2)
        let fresh = try await coordinator.take(.verifier)
        #expect(fresh.kind == .full && fresh.fullReason == .geometryChanged)
        #expect(try await coordinator.mapToWindow(changed, geometryRevision: 2) == CGRect(x: 0, y: 0, width: 5, height: 5))
    }

    @Test("After a resize, samples queued from the old output are never mapped through the new window size")
    func resizeWaitsForNewOutput() async throws {
        let clock = ManualClock()
        let coordinator = try ObservationCoordinator(now: { clock.now })
        try await coordinator.setCapabilities(capabilities(capture: .available))
        try await coordinator.begin(sessionID: 5, targetID: 1, transform: initialTransform, capture: FakeCapture())
        try await coordinator.acquire(.verifier)
        try await coordinator.ingest(sample(1, at: 0))
        let baseline = try await coordinator.take(.verifier)
        _ = try await coordinator.acknowledge(.verifier, ticket: baseline.ticket, outcome: .processed)
        let changed = PixelRect(x: 0, y: 0, width: 600, height: 1000)

        // 800 × 500 pt at 2x becomes 600 × 500 pt: the new output is 1200 × 1000 px.
        try await coordinator.windowBoundsChanged(origin: CGPoint(x: 10, y: 40), size: CGSize(width: 600, height: 500))
        let revision = try #require(await coordinator.scope).geometryRevision
        #expect(revision == 2)
        await #expect(throws: CoreError.unavailable) { try await coordinator.mapToWindow(changed, geometryRevision: revision) }

        // Still queued from the old 1600 px output: a discontinuity, never applied.
        let old = try await coordinator.ingest(sample(2, at: ms, damage: [changed]))
        #expect(old?.disposition == .discontinuity)
        #expect(await coordinator.scope?.transform.imageWidth == 1600, "old dimensions are not adopted")
        #expect(try await coordinator.take(.verifier).kind == .nothingAvailable)
        await #expect(throws: CoreError.unavailable) { try await coordinator.mapToWindow(changed, geometryRevision: revision) }

        // The new output arrives: a fresh revision maps pixels through the new size.
        await coordinator.outputUpdated(generation: 1)
        var updated = sample(3, at: 2 * ms, width: 1200)
        updated.outputGeneration = 1
        try await coordinator.ingest(updated)
        let scope = try #require(await coordinator.scope)
        #expect(scope.geometryRevision == 3)
        #expect(scope.transform.imageWidth == 1200 && scope.transform.windowSize == CGSize(width: 600, height: 500))
        let fresh = try await coordinator.take(.verifier)
        #expect(fresh.kind == .full && fresh.frameSequence == 3)
        #expect(try await coordinator.mapToWindow(changed, geometryRevision: 3) == CGRect(x: 0, y: 0, width: 300, height: 500))
    }

    @Test("An unchanged capped output must still cross the resize boundary")
    func cappedResize() async throws {
        let clock = ManualClock()
        let coordinator = try ObservationCoordinator(now: { clock.now })
        try await coordinator.setCapabilities(capabilities(capture: .available))
        try await coordinator.begin(sessionID: 5, targetID: 1, transform: initialTransform, capture: FakeCapture())
        try await coordinator.acquire(.verifier)
        try await coordinator.ingest(sample(1, at: 0))
        try await coordinator.windowBoundsChanged(origin: .zero, size: CGSize(width: 1200, height: 750))
        #expect(try await coordinator.ingest(sample(2, at: ms))?.disposition == .discontinuity)
        await coordinator.outputUpdated(generation: 1)
        #expect(try await coordinator.ingest(sample(3, at: 2 * ms))?.disposition == .discontinuity)
        #expect(try await coordinator.take(.verifier).kind == .nothingAvailable)
        var current = sample(4, at: 3 * ms)
        current.outputGeneration = 1
        try await coordinator.ingest(current)
        let baseline = try await coordinator.take(.verifier)
        #expect(baseline.frameSequence == 4)
        _ = try await coordinator.acknowledge(.verifier, ticket: baseline.ticket, outcome: .processed)
        #expect(try await coordinator.ingest(sample(5, at: 4 * ms))?.disposition == .discontinuity)
        var recovered = sample(6, at: 5 * ms)
        recovered.outputGeneration = 1
        try await coordinator.ingest(recovered)
        let refresh = try await coordinator.take(.verifier)
        #expect(refresh.kind == .full && refresh.frameSequence == 6)
    }

    @Test("Late callback delivery cannot relabel a pre-resize sample")
    func queuedCallback() {
        // A resize starts at 40, completes at 50, then queued callbacks arrive.
        let state = CaptureOutputState(generation: 2, appliedAt: 50, width: 1200, height: 1000)
        #expect(state.generation(for: nil, width: 1200, height: 1000) == nil)
        #expect(state.generation(for: 49, width: 1200, height: 1000) == nil)
        #expect(state.generation(for: 50, width: 1200, height: 1000) == nil)
        #expect(state.generation(for: 51, width: 1600, height: 1000) == nil)
        #expect(state.generation(for: 51, width: 1200, height: 900) == nil)
        #expect(state.generation(for: 51, width: 1200, height: 1000) == 2)
    }

    @Test("A display scale change awaits the new output; the reconfigured generation is accepted")
    func scaleChangeAwaitsOutput() async throws {
        let clock = ManualClock()
        let coordinator = try ObservationCoordinator(now: { clock.now })
        try await coordinator.setCapabilities(capabilities(capture: .available))
        try await coordinator.begin(sessionID: 5, targetID: 1, transform: initialTransform, capture: FakeCapture())
        try await coordinator.acquire(.verifier)
        try await coordinator.ingest(sample(1, at: 0))

        // Same window size, moved to a 1x display: 800 × 500 px expected.
        try await coordinator.windowBoundsChanged(origin: CGPoint(x: -900, y: 40), size: CGSize(width: 800, height: 500), scaleChanged: true)
        #expect(await coordinator.scope?.geometryRevision == 2)
        #expect(try await coordinator.ingest(sample(2, at: ms))?.disposition == .discontinuity, "old 2x output")

        // The system delivered another size than predicted, but from the reconfigured output.
        await coordinator.outputUpdated(generation: 4)
        var stale = CapturedSample(sequence: 3, captureTime: 2 * ms, status: .complete, pixelWidth: 802, pixelHeight: 502,
                                   contentRect: PixelRect(x: 1, y: 1, width: 800, height: 500), dirtyRects: [], outputGeneration: 3)
        #expect(try await coordinator.ingest(stale)?.disposition == .discontinuity, "older generation")
        stale.sequence = 4
        stale.outputGeneration = 4
        try await coordinator.ingest(stale)
        let scope = try #require(await coordinator.scope)
        #expect(scope.geometryRevision == 3 && scope.transform.imageWidth == 802)
        #expect(try await coordinator.take(.verifier).kind == .full)
        #expect(try await coordinator.mapToWindow(PixelRect(x: 1, y: 1, width: 400, height: 250), geometryRevision: 3) == CGRect(x: 0, y: 0, width: 400, height: 250))
    }

    @Test("Invalid, zero-sized or oversized complete samples and out-of-range damage never end the scope")
    func invalidSamples() async throws {
        let clock = ManualClock()
        let coordinator = try ObservationCoordinator(now: { clock.now })
        try await coordinator.setCapabilities(capabilities(capture: .available))
        try await coordinator.begin(sessionID: 5, targetID: 1, transform: initialTransform, capture: FakeCapture())
        try await coordinator.acquire(.verifier)
        try await coordinator.ingest(sample(1, at: 0))

        let zero = CapturedSample(sequence: 2, captureTime: ms, status: .complete, pixelWidth: 0, pixelHeight: 0,
                                  contentRect: PixelRect(x: 0, y: 0, width: 0, height: 0), dirtyRects: [])
        #expect(try await coordinator.ingest(zero)?.disposition == .discontinuity)
        let huge = CapturedSample(sequence: 3, captureTime: ms, status: .complete, pixelWidth: 70_000, pixelHeight: 70_000,
                                  contentRect: PixelRect(x: 0, y: 0, width: 70_000, height: 70_000), dirtyRects: [])
        #expect(try await coordinator.ingest(huge)?.disposition == .discontinuity)
        let idleHuge = CapturedSample(sequence: 4, captureTime: ms, status: .idle, pixelWidth: .max, pixelHeight: .max, contentRect: nil, dirtyRects: nil)
        _ = try await coordinator.ingest(idleHuge)

        let outOfRange = sample(5, at: 2 * ms, damage: [PixelRect(x: .max, y: 0, width: 10, height: 10)])
        #expect(try await coordinator.ingest(outOfRange)?.flags.contains(.unknownDamage) == true)
        let tooMany = sample(6, at: 3 * ms, damage: Array(repeating: PixelRect(x: 0, y: 0, width: 1, height: 1), count: 5000))
        #expect(try await coordinator.ingest(tooMany)?.flags.contains(.unknownDamage) == true)

        #expect(await coordinator.scope != nil)
        let observation = try await coordinator.take(.verifier)
        #expect(observation.kind == .full && observation.frameSequence == 6)
        #expect(try await coordinator.mapToWindow(PixelRect(x: 0, y: 0, width: 10, height: 10), geometryRevision: 2) == CGRect(x: 0, y: 0, width: 5, height: 5))
    }

    @Test("Losing target selection ends the scope even while the stream is idle")
    func targetSelectionLossWhileIdle() async throws {
        let capture = FakeCapture()
        let coordinator = try ObservationCoordinator(now: { 0 })
        try await coordinator.setCapabilities(capabilities(capture: .available))
        try await coordinator.begin(sessionID: 5, targetID: 1, transform: initialTransform, capture: capture)
        var lost = capabilities(capture: .available)
        lost[.targetSelection] = .denied
        try await coordinator.setCapabilities(lost)
        #expect(await coordinator.scope == nil)
        #expect(capture.starts == 0 && capture.stops == 0, "nothing was streaming")
        var reason: ScopeEndReason?
        for await event in coordinator.events {
            if case .scopeEnded(let ended) = event { reason = ended; break }
        }
        #expect(reason == .targetLost)
        await #expect(throws: CoreError.invalidState) { try await coordinator.acquire(.model) }
        #expect(capture.starts == 0)
    }

    @Test("Acquiring raises a work signal so a reattached consumer sees a static window")
    func acquireSignalsWork() async throws {
        let coordinator = try ObservationCoordinator(releaseGrace: 10_000 * ms, now: { 0 })
        try await coordinator.setCapabilities(capabilities(capture: .available))
        try await coordinator.begin(sessionID: 5, targetID: 1, transform: initialTransform, capture: FakeCapture())
        let received = OSAllocatedUnfairLock(initialState: 0)
        let listener = Task { for await _ in coordinator.workSignals { received.withLock { $0 += 1 } } }
        defer { listener.cancel() }
        func waitForSignals(_ count: Int) async throws {
            for _ in 0..<200 where received.withLock({ $0 }) < count {
                try await Task.sleep(for: .milliseconds(5))
            }
        }
        try await coordinator.acquire(.verifier)
        try await coordinator.ingest(sample(1, at: 0))
        try await waitForSignals(1)
        let first = try await coordinator.take(.verifier)
        _ = try await coordinator.acknowledge(.verifier, ticket: first.ticket, outcome: .processed)
        try await coordinator.release(.verifier)
        // Let any coalesced signal from before the release drain.
        try await Task.sleep(for: .milliseconds(20))
        let before = received.withLock { $0 }

        // Within the grace period, no new frame: only the acquire signals.
        try await coordinator.acquire(.verifier)
        try await waitForSignals(before + 1)
        #expect(received.withLock { $0 } == before + 1)
        let again = try await coordinator.take(.verifier)
        #expect(again.kind == .full && again.frameSequence == 1, "the newest frame again, as a fresh baseline")
    }
}
