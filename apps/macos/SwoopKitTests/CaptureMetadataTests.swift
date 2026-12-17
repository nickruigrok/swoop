import CoreVideo
import Foundation
import ScreenCaptureKit
import Testing
@testable import SwoopKit

@Suite("Capture metadata and frame retention")
struct CaptureMetadataTests {
    private func rectValue(_ rect: CGRect) -> NSValue { NSValue(rect: rect) }

    @Test("Parses status, content rectangle and dirty rectangles")
    func parseComplete() throws {
        let attachments: [SCStreamFrameInfo: Any] = [
            .status: NSNumber(value: SCFrameStatus.complete.rawValue),
            .displayTime: NSNumber(value: UInt64(123_456)),
            .scaleFactor: NSNumber(value: 2.0),
            .contentRect: CGRect(x: 0, y: 6, width: 800, height: 494).dictionaryRepresentation as NSDictionary,
            .dirtyRects: [
                CGRect(x: 10.2, y: 20.7, width: 30, height: 40).dictionaryRepresentation as NSDictionary,
                rectValue(CGRect(x: 0, y: 0, width: 5, height: 5)),
            ],
        ]
        let parsed = try #require(CaptureMetadataParser.parse(attachments, pixelWidth: 1600, pixelHeight: 1000))
        #expect(parsed.status == .complete)
        #expect(parsed.displayTime == 123_456)
        #expect(parsed.contentRect == PixelRect(x: 0, y: 12, width: 1600, height: 988))
        #expect(parsed.dirtyRects == [PixelRect(x: 10, y: 20, width: 31, height: 41), PixelRect(x: 0, y: 0, width: 5, height: 5)])
    }

    @Test("Missing or inconsistent metadata becomes unknown, never invented")
    func parseMissing() throws {
        let idle = try #require(CaptureMetadataParser.parse([.status: NSNumber(value: SCFrameStatus.idle.rawValue)], pixelWidth: 0, pixelHeight: 0))
        #expect(idle.status == .idle)
        #expect(idle.dirtyRects == nil)
        #expect(idle.contentRect == nil)

        let inconsistent: [SCStreamFrameInfo: Any] = [
            .status: NSNumber(value: SCFrameStatus.complete.rawValue),
            .scaleFactor: NSNumber(value: 2.0),
            .contentRect: CGRect(x: 0, y: 0, width: 2000, height: 500).dictionaryRepresentation as NSDictionary,
            .dirtyRects: ["not a rect"],
        ]
        let parsed = try #require(CaptureMetadataParser.parse(inconsistent, pixelWidth: 1600, pixelHeight: 1000))
        #expect(parsed.contentRect == nil, "content larger than the image is rejected")
        #expect(parsed.dirtyRects == nil, "malformed damage becomes unknown")

        #expect(CaptureMetadataParser.parse([:], pixelWidth: 1, pixelHeight: 1) == nil)
        #expect(CaptureMetadataParser.parse([.status: NSNumber(value: 99)], pixelWidth: 1, pixelHeight: 1) == nil)
    }

    @Test("At most one pending and one processing buffer are retained")
    func frameStore() throws {
        func buffer() throws -> CVPixelBuffer {
            var buffer: CVPixelBuffer?
            #expect(CVPixelBufferCreate(nil, 64, 64, kCVPixelFormatType_32BGRA, nil, &buffer) == kCVReturnSuccess)
            return try #require(buffer)
        }
        let store = LatestFrameStore()
        weak var first: CVPixelBuffer?
        do {
            let a = try buffer()
            first = a
            store.replacePending(sequence: 1, buffer: a)
        }
        store.replacePending(sequence: 2, buffer: try buffer())
        #expect(first == nil, "superseded buffer released immediately")
        #expect(store.retainedCount == 1)
        guard case .claimed = store.claim(sequence: 2) else { Issue.record("frame 2 not claimed"); return }
        store.replacePending(sequence: 3, buffer: try buffer())
        store.replacePending(sequence: 4, buffer: try buffer())
        #expect(store.retainedCount == 2)
        #expect(store.supersededCount == 2)
        store.endProcessing()
        #expect(store.retainedCount == 1)
        store.releaseAll()
        #expect(store.retainedCount == 0)
        guard case .missing = store.claim(sequence: 4) else { Issue.record("released frame claimed"); return }
    }

    @Test("A claim only ever returns the requested frame's own pixels")
    func frameClaim() throws {
        func buffer() throws -> CVPixelBuffer {
            var buffer: CVPixelBuffer?
            #expect(CVPixelBufferCreate(nil, 32, 32, kCVPixelFormatType_32BGRA, nil, &buffer) == kCVReturnSuccess)
            return try #require(buffer)
        }
        let store = LatestFrameStore()
        let five = try buffer()
        store.replacePending(sequence: 5, buffer: five)
        guard case .superseded(by: 5) = store.claim(sequence: 4) else { Issue.record("older frame must be superseded"); return }
        guard case .missing = store.claim(sequence: 6) else { Issue.record("newer frame is not retained"); return }
        #expect(store.retainedCount == 1, "a failed claim leaves the pending frame in place")
        guard case .claimed(let claimed) = store.claim(sequence: 5) else { Issue.record("frame 5 not claimed"); return }
        #expect(claimed === five)
        store.endProcessing()
        #expect(store.retainedCount == 1, "the newest frame stays reusable")
        guard case .missing = store.claim(sequence: 6) else { Issue.record("another frame's pixels returned"); return }
        store.releaseAll()
        #expect(store.retainedCount == 0)
        guard case .missing = store.claim(sequence: 5) else { Issue.record("released frame claimed"); return }
    }

    @Test("The newest frame's pixels are reusable across claims, never beyond two buffers, until a newer frame or stop")
    func frameReuse() throws {
        func buffer() throws -> CVPixelBuffer {
            var buffer: CVPixelBuffer?
            #expect(CVPixelBufferCreate(nil, 32, 32, kCVPixelFormatType_32BGRA, nil, &buffer) == kCVReturnSuccess)
            return try #require(buffer)
        }
        let store = LatestFrameStore()
        weak var weakOne: CVPixelBuffer?
        do {
            let one = try buffer()
            weakOne = one
            store.replacePending(sequence: 1, buffer: one)
        }
        guard case .claimed = store.claim(sequence: 1) else { Issue.record("frame 1 not claimed"); return }
        store.endProcessing()
        // A static window: the consumer reattaches and gets frame 1 again.
        if case .claimed(let again) = store.claim(sequence: 1) {
            #expect(again === weakOne)
        } else {
            Issue.record("frame 1 not reusable")
        }
        #expect(store.retainedCount == 1)

        // A newer frame arrives while frame 1 is processed: two buffers at most.
        store.replacePending(sequence: 2, buffer: try buffer())
        #expect(store.retainedCount == 2)
        guard case .claimed = store.claim(sequence: 1) else { Issue.record("the processing frame stays claimable"); return }
        store.endProcessing()
        #expect(store.retainedCount == 1, "finished pixels of an older frame are released")
        #expect(weakOne == nil)
        guard case .superseded(by: 2) = store.claim(sequence: 1) else { Issue.record("stale pixels must not be reused"); return }

        // Finished, then a newer frame: the finished buffer goes immediately.
        guard case .claimed = store.claim(sequence: 2) else { Issue.record("frame 2 not claimed"); return }
        store.endProcessing()
        store.replacePending(sequence: 3, buffer: try buffer())
        #expect(store.retainedCount == 1)
        #expect(store.supersededCount == 0, "used frames are not counted as superseded")
        store.releaseAll()
        #expect(store.retainedCount == 0)
    }

    @Test("More than 64 dirty rectangles become whole-image damage without converting each; out-of-range values are unknown")
    func boundedDamage() throws {
        let complete = NSNumber(value: SCFrameStatus.complete.rawValue)
        let many = (0..<5000).map { CGRect(x: $0, y: 0, width: 1, height: 1).dictionaryRepresentation as NSDictionary }
        let bounded = try #require(CaptureMetadataParser.parse([.status: complete, .dirtyRects: many], pixelWidth: 1600, pixelHeight: 1000))
        #expect(bounded.dirtyRects == [PixelRect(x: 0, y: 0, width: 1600, height: 1000)])
        let manyInvalid = Array(repeating: "not a rect" as Any, count: 65)
        #expect(try #require(CaptureMetadataParser.parse([.status: complete, .dirtyRects: manyInvalid], pixelWidth: 0, pixelHeight: 0)).dirtyRects == nil,
                "no image to cover")

        for invalid in [CGRect(x: 1e9, y: 0, width: 10, height: 10), CGRect(x: 0, y: 0, width: 100_000, height: 10),
                        CGRect(x: CGFloat.nan, y: 0, width: 10, height: 10), CGRect(x: 0, y: 0, width: CGFloat.infinity, height: 10)] {
            let parsed = try #require(CaptureMetadataParser.parse([.status: complete, .dirtyRects: [rectValue(invalid)]], pixelWidth: 1600, pixelHeight: 1000))
            #expect(parsed.dirtyRects == nil, "\(invalid) is unknown damage")
        }
        let nanScale = try #require(CaptureMetadataParser.parse([.status: complete, .scaleFactor: NSNumber(value: Double.infinity),
                                                                 .contentRect: rectValue(CGRect(x: 0, y: 0, width: 10, height: 10))], pixelWidth: 0, pixelHeight: 0))
        #expect(nanScale.contentRect == nil)
    }

    @Test("Capture times stay monotonic across display-time fallbacks; ages saturate at zero")
    func monotonicTimes() {
        var timeline = CaptureTimeline()
        #expect(timeline.next(100) == 100, "display time")
        #expect(timeline.next(500) == 500, "fallback to now: display time missing")
        #expect(timeline.next(200) == 500, "an older display time never moves backwards")
        #expect(timeline.next(700) == 700)
        #expect(CaptureTimeline.age(now: 1_000, frameTime: 400) == 600)
        #expect(CaptureTimeline.age(now: 400, frameTime: 1_000) == 0, "clock inversion saturates")
    }

    @Test("Stream configuration excludes shadows and never upscales")
    func streamConfiguration() {
        let native = WindowCaptureService.configuration(windowSize: CGSize(width: 800, height: 500), scale: 2)
        #expect(native.width == 1600 && native.height == 1000)
        #expect(native.ignoreShadowsSingleWindow)
        #expect(native.scalesToFit == false, "native size: no scaling at all")
        #expect(native.showsCursor == false && native.capturesAudio == false)

        let large = WindowCaptureService.configuration(windowSize: CGSize(width: 1440, height: 900), scale: 2)
        #expect(large.width == 1600 && large.height == 1000)
        #expect(large.scalesToFit, "only an oversized window is scaled, and only down")

        let small = WindowCaptureService.configuration(windowSize: CGSize(width: 300, height: 200), scale: 1)
        #expect(small.width == 300 && small.height == 200 && small.scalesToFit == false)
    }

    @Test("Session clock converts mach time and clamps before the session")
    func clock() {
        let clock = SessionClock(origin: 1_000)
        #expect(SessionClock.relative(500, origin: 1_000) == 0)
        #expect(SessionClock.relative(1_500, origin: 1_000) == 500)
        let machNow = mach_absolute_time()
        let live = SessionClock()
        #expect(live.relative(machAbsoluteTime: machNow) < 1_000_000_000)
        #expect(clock.now() > 0)
    }
}
