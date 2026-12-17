import CoreGraphics
import Foundation
import ScreenCaptureKit
import Testing
@testable import SwoopKit

/// Synthetic screenshot attachments. Nothing here captures.
@Suite("Visual guidance frame metadata")
struct VisualFrameMetadataTests {
    private let complete = NSNumber(value: SCFrameStatus.complete.rawValue)
    private func rect(_ rect: CGRect) -> NSDictionary { rect.dictionaryRepresentation as NSDictionary }

    private func read(_ attachments: [SCStreamFrameInfo: Any]?) throws(VisualGuidanceFailure) -> (status: FrameStatus?, contentRect: PixelRect?) {
        try VisualFrameMetadata.read(attachments, pixelWidth: 1600, pixelHeight: 1040)
    }

    @Test("A frame without metadata derives geometry from the configuration")
    func noMetadata() throws {
        for attachments in [nil, [:]] as [[SCStreamFrameInfo: Any]?] {
            let metadata = try read(attachments)
            #expect(metadata.status == nil && metadata.contentRect == nil)
        }
        // Timing alone says nothing about where content lies.
        let timed = try read([.displayTime: NSNumber(value: UInt64(5))])
        #expect(timed.status == nil && timed.contentRect == nil)
    }

    @Test("Inset or scaled content geometry without a status is refused, never mapped as the full image")
    func statusLessGeometry() {
        let cases: [(String, [SCStreamFrameInfo: Any])] = [
            ("inset content rectangle", [.contentRect: rect(CGRect(x: 5, y: 10, width: 800, height: 500)), .scaleFactor: NSNumber(value: 2.0)]),
            ("content rectangle alone", [.contentRect: rect(CGRect(x: 5, y: 10, width: 800, height: 500))]),
            ("scale factor alone", [.scaleFactor: NSNumber(value: 2.0)]),
            ("content scale alone", [.contentScale: NSNumber(value: 0.5)]),
        ]
        for (name, attachments) in cases {
            #expect(throws: VisualGuidanceFailure.invalidFrame, "\(name)") { try read(attachments) }
        }
    }

    @Test("With a status, an inset content rectangle maps in pixels; an unusable one or an unknown status is refused")
    func withStatus() throws {
        let inset = try read([.status: complete, .scaleFactor: NSNumber(value: 2.0),
                              .contentRect: rect(CGRect(x: 0, y: 10, width: 800, height: 500))])
        #expect(inset.status == .complete)
        #expect(inset.contentRect == PixelRect(x: 0, y: 20, width: 1600, height: 1000))

        let bare = try read([.status: complete])
        #expect(bare.status == .complete && bare.contentRect == nil)

        #expect(throws: VisualGuidanceFailure.invalidFrame, "content larger than the image") {
            try read([.status: complete, .scaleFactor: NSNumber(value: 2.0), .contentRect: rect(CGRect(x: 0, y: 0, width: 2000, height: 500))])
        }
        #expect(throws: VisualGuidanceFailure.invalidFrame, "unparseable content rectangle") {
            try read([.status: complete, .scaleFactor: NSNumber(value: 2.0), .contentRect: "not a rect"])
        }
        #expect(throws: VisualGuidanceFailure.invalidFrame, "unknown status") { try read([.status: NSNumber(value: 99)]) }
    }

    @Test("A content rectangle in points without a usable scale factor is refused, never read as pixels")
    func missingScale() {
        let points = rect(CGRect(x: 0, y: 0, width: 800, height: 500))
        let cases: [(String, [SCStreamFrameInfo: Any])] = [
            ("no scale factor", [.status: complete, .contentRect: points]),
            ("zero scale factor", [.status: complete, .contentRect: points, .scaleFactor: NSNumber(value: 0.0)]),
            ("negative scale factor", [.status: complete, .contentRect: points, .scaleFactor: NSNumber(value: -2.0)]),
            ("NaN scale factor", [.status: complete, .contentRect: points, .scaleFactor: NSNumber(value: Double.nan)]),
            ("scale factor of the wrong type", [.status: complete, .contentRect: points, .scaleFactor: "2"]),
        ]
        for (name, attachments) in cases {
            #expect(throws: VisualGuidanceFailure.invalidFrame, "\(name)") { try read(attachments) }
        }
    }

    @Test("A capture error after Screen Recording was revoked reports the permission")
    func captureErrorAfterRevocation() {
        #expect(ScreenCaptureKitVisualSource.captureErrorFailure(permissionGranted: false) == .permissionRequired)
        #expect(ScreenCaptureKitVisualSource.captureErrorFailure(permissionGranted: true) == .captureFailed)
    }

    @Test("An inset frame read with its status maps the crop through the content rectangle")
    func insetMapsExactly() throws {
        let metadata = try read([.status: complete, .scaleFactor: NSNumber(value: 2.0),
                                 .contentRect: rect(CGRect(x: 0, y: 10, width: 800, height: 500))])
        let frame = CapturedWindowImage(image: SyntheticImages.quadrants(width: 1600, height: 1040, border: (0, 20)),
                                        configuredWidth: 1600, configuredHeight: 1040, status: metadata.status, contentRect: metadata.contentRect)
        let content = try VisualFrameGeometry.content(of: frame, windowSize: VisualFixture.frame.size)
        #expect(content.rect == PixelRect(x: 0, y: 20, width: 1600, height: 1000) && !content.fromConfiguration)

        // The same pixels without metadata fail the aspect check instead of being mapped with the border.
        let unmarked = CapturedWindowImage(image: frame.image, configuredWidth: 1600, configuredHeight: 1040, status: nil, contentRect: nil)
        #expect(throws: VisualGuidanceFailure.invalidFrame) { try VisualFrameGeometry.content(of: unmarked, windowSize: VisualFixture.frame.size) }
    }
}
