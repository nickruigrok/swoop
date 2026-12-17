import CSwoopCore
import Foundation
import Testing
@testable import SwoopKit

private let ms: UInt64 = 1_000_000

private func transform(width: UInt32 = 1600, height: UInt32 = 1000) -> WindowTransform {
    WindowTransform(
        imageWidth: width, imageHeight: height,
        content: PixelRect(x: 0, y: 0, width: width, height: height),
        windowSize: CGSize(width: Double(width) / 2, height: Double(height) / 2),
        windowOrigin: CGPoint(x: -1440, y: -200)
    )
}

private func captureCapabilities() -> CapabilitySnapshot {
    var capabilities = CapabilitySnapshot()
    capabilities[.targetSelection] = .available
    capabilities[.visualCapture] = .available
    return capabilities
}

private func frame(_ sequence: UInt64, at time: UInt64, kind: DamageKind = .known, damage: [PixelRect] = [], revision: UInt64 = 1, width: UInt32 = 1600) -> FrameMetadata {
    FrameMetadata(sequence: sequence, captureTime: time, sessionID: 1, targetID: 9, geometryRevision: revision,
                  pixelWidth: width, pixelHeight: 1000, status: .complete, damageKind: kind, damage: damage)
}

@Suite("C ABI bridge")
struct CoreBridgeTests {
    @Test("Swift, C and Rust agree on struct layout")
    func layoutsMatch() {
        func check<T>(_ type: T.Type, _ tag: Int32) {
            let layout = CoreEngine.layout(ofStructTag: tag)
            #expect(layout.size == MemoryLayout<T>.size, "\(T.self) size")
            #expect(layout.alignment == MemoryLayout<T>.alignment, "\(T.self) alignment")
        }
        check(SwoopPixelRect.self, SWOOP_STRUCT_PIXEL_RECT)
        check(SwoopPointRect.self, SWOOP_STRUCT_POINT_RECT)
        check(SwoopTransform.self, SWOOP_STRUCT_TRANSFORM)
        check(SwoopEngineConfig.self, SWOOP_STRUCT_ENGINE_CONFIG)
        check(SwoopCapabilities.self, SWOOP_STRUCT_CAPABILITIES)
        check(SwoopScope.self, SWOOP_STRUCT_SCOPE)
        check(SwoopFrame.self, SWOOP_STRUCT_FRAME)
        check(SwoopFrameDecision.self, SWOOP_STRUCT_FRAME_DECISION)
        check(SwoopObservation.self, SWOOP_STRUCT_OBSERVATION)
        check(SwoopCaptureUpdate.self, SWOOP_STRUCT_CAPTURE_UPDATE)
        check(SwoopObservationStats.self, SWOOP_STRUCT_STATS)
        #expect(CoreEngine.layout(ofStructTag: 999).size == 0)
        #expect(CoreEngine.linkedABIVersion == CoreEngine.expectedABIVersion)
    }

    @Test("Command layouts and version match the portable engine")
    func commandLayoutsMatch() {
        func check<T>(_ type: T.Type, _ tag: Int32) {
            #expect(swoop_commands_struct_size(UInt32(tag)) == MemoryLayout<T>.size)
            #expect(swoop_commands_struct_align(UInt32(tag)) == MemoryLayout<T>.alignment)
        }
        #expect(swoop_commands_abi_version() == UInt32(SWOOP_COMMANDS_ABI_VERSION))
        check(SwoopCommandsConfig.self, SWOOP_CMD_STRUCT_CONFIG)
        check(SwoopCommandRect.self, SWOOP_CMD_STRUCT_RECT)
        check(SwoopCommandDecision.self, SWOOP_CMD_STRUCT_DECISION)
        check(SwoopCommandElement.self, SWOOP_CMD_STRUCT_ELEMENT)
        check(SwoopCommandSnapshot.self, SWOOP_CMD_STRUCT_SNAPSHOT)
        check(SwoopCommandFacts.self, SWOOP_CMD_STRUCT_FACTS)
        check(SwoopCommandProposal.self, SWOOP_CMD_STRUCT_PROPOSAL)
        check(SwoopRemoteSelection.self, SWOOP_CMD_STRUCT_REMOTE_SELECTION)
        check(SwoopCommandImage.self, SWOOP_CMD_STRUCT_IMAGE)
    }

    @Test("Repeated create and destroy")
    func repeatedLifecycle() throws {
        for _ in 0..<2_000 {
            _ = try CoreEngine()
        }
    }

    @Test("Invalid input is rejected with typed errors")
    func invalidInput() throws {
        let engine = try CoreEngine()
        #expect(throws: CoreError.invalidState) { try engine.acquireCapture(.verifier, now: 0) }
        var bad = transform()
        bad.windowSize = CGSize(width: Double.nan, height: 10)
        #expect(throws: CoreError.invalidArgument) {
            try engine.beginScope(sessionID: 1, targetID: 9, geometryRevision: 1, transform: bad, now: 0)
        }
        _ = try engine.beginScope(sessionID: 1, targetID: 9, geometryRevision: 1, transform: transform(), now: 10)
        #expect(throws: CoreError.unavailable) { try engine.acquireCapture(.verifier, now: 11) }
        #expect(throws: CoreError.invalidArgument) { try engine.poll(now: 5) }
        #expect(throws: CoreError.invalidArgument) {
            try CoreEngine.recommendedCaptureSize(windowSize: .zero, scale: 2)
        }
    }

    @Test("Slow consumer receives all changes bound to the newest frame")
    func slowConsumer() throws {
        let engine = try CoreEngine()
        _ = try engine.setCapabilities(captureCapabilities(), now: 0)
        _ = try engine.beginScope(sessionID: 1, targetID: 9, geometryRevision: 1, transform: transform(), now: 0)
        #expect(try engine.acquireCapture(.verifier, now: 0).command == .start)
        _ = try engine.submit(frame(1, at: 0, kind: .full))
        let baseline = try engine.takeObservation(.verifier, now: ms)
        #expect(baseline.kind == .full && baseline.fullReason == .baseline)
        #expect(try engine.acknowledge(.verifier, ticket: baseline.ticket, outcome: .processed) == .accepted)

        let search = PixelRect(x: 100, y: 80, width: 400, height: 60)
        let menu = PixelRect(x: 900, y: 140, width: 300, height: 400)
        let item = PixelRect(x: 900, y: 260, width: 300, height: 40)
        _ = try engine.submit(frame(2, at: 16 * ms, damage: [search]))
        _ = try engine.submit(frame(3, at: 33 * ms, damage: [menu]))
        _ = try engine.submit(frame(4, at: 50 * ms, damage: [item]))
        let observation = try engine.takeObservation(.verifier, now: 60 * ms)
        #expect(observation.kind == .regions)
        #expect(observation.frameSequence == 4)
        #expect(observation.regions.contains(search))
        #expect(observation.regions.contains { $0.x == 900 && $0.y == 140 && $0.height >= 400 })

        let later = PixelRect(x: 40, y: 900, width: 200, height: 40)
        _ = try engine.submit(frame(5, at: 70 * ms, damage: [later]))
        #expect(try engine.acknowledge(.verifier, ticket: observation.ticket, outcome: .processed) == .accepted)
        #expect(try engine.acknowledge(.verifier, ticket: observation.ticket, outcome: .processed) == .ignored)
        let next = try engine.takeObservation(.verifier, now: 80 * ms)
        #expect(next.regions == [later])

        #expect(try engine.mapToWindow(search, geometryRevision: 1) == CGRect(x: 50, y: 40, width: 200, height: 30))
        #expect(throws: CoreError.stale) { try engine.mapToWindow(search, geometryRevision: 2) }
        let stats = try engine.stats()
        #expect(stats.observationsDelivered == 3)
        #expect(stats.acknowledgementsIgnored == 1)
    }

    @Test("Release on idle stops after the grace period; end stops immediately")
    func releaseOnIdle() throws {
        let engine = try CoreEngine(releaseGrace: 100 * ms)
        _ = try engine.setCapabilities(captureCapabilities(), now: 0)
        _ = try engine.beginScope(sessionID: 1, targetID: 9, geometryRevision: 1, transform: transform(), now: 0)
        _ = try engine.acquireCapture(.model, now: 0)
        let release = try engine.releaseCapture(.model, now: 10 * ms)
        #expect(release == CaptureUpdate(command: .none, nextDeadline: 110 * ms))
        #expect(try engine.poll(now: 109 * ms).command == .none)
        #expect(try engine.poll(now: 110 * ms).command == .stop)
        _ = try engine.acquireCapture(.model, now: 200 * ms)
        #expect(try engine.endScope(reason: .userStop, now: 201 * ms).command == .stop)
    }

    @Test("Capture size limits the long edge and never upscales")
    func captureSize() throws {
        #expect(try CoreEngine.recommendedCaptureSize(windowSize: CGSize(width: 1440, height: 900), scale: 2) == (1600, 1000))
        #expect(try CoreEngine.recommendedCaptureSize(windowSize: CGSize(width: 400, height: 300), scale: 2) == (800, 600))
    }
}
