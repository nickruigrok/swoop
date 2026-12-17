import CoreGraphics
import CoreVideo
import ImageIO
import Foundation
import Testing
@testable import SwoopKit

@Suite("Visual guidance image preparation")
struct VisualImagePreparerTests {
    let window = CGSize(width: 800, height: 500)
    let content = PixelRect(x: 0, y: 0, width: 1600, height: 1000)

    @Test("A requested region is padded, grown to the minimum context and kept inside the window")
    func requestedCrop() throws {
        let limits = VisualGuidanceLimits()
        #expect(try VisualImagePreparer.requestedCrop(region: nil, windowSize: window, limits: limits) == CGRect(origin: .zero, size: window))
        #expect(try VisualImagePreparer.requestedCrop(region: CGRect(x: 100, y: 100, width: 10, height: 10), windowSize: window, limits: limits)
            == CGRect(x: 25, y: 45, width: 160, height: 120))
        // At the bottom-right corner the crop shifts inward instead of shrinking.
        #expect(try VisualImagePreparer.requestedCrop(region: CGRect(x: 790, y: 490, width: 5, height: 5), windowSize: window, limits: limits)
            == CGRect(x: 640, y: 380, width: 160, height: 120))
        // Large regions are clipped to the window.
        #expect(try VisualImagePreparer.requestedCrop(region: CGRect(x: -50, y: -50, width: 2000, height: 2000), windowSize: window, limits: limits)
            == CGRect(origin: .zero, size: window))
        #expect(throws: VisualGuidanceFailure.invalidRegion) {
            try VisualImagePreparer.requestedCrop(region: CGRect(x: 900, y: 10, width: 10, height: 10), windowSize: window, limits: limits)
        }
        #expect(throws: VisualGuidanceFailure.invalidRegion) {
            try VisualImagePreparer.requestedCrop(region: CGRect(x: CGFloat.nan, y: 10, width: 10, height: 10), windowSize: window, limits: limits)
        }
        #expect(throws: VisualGuidanceFailure.invalidRegion) {
            try VisualImagePreparer.requestedCrop(region: CGRect(x: 10, y: 10, width: CGFloat.infinity, height: 10), windowSize: window, limits: limits)
        }
    }

    /// Pixel crop, then encode, as the acquirer does after its privacy check.
    private func prepare(image: CGImage, content: PixelRect, windowSize: CGSize, crop: CGRect, purpose: VisualPurpose,
                         limits: VisualGuidanceLimits, isCurrent: () -> Bool) throws(VisualGuidanceFailure) -> VisualImagePreparer.Output {
        let (pixels, window) = try VisualImagePreparer.pixelCrop(for: crop, content: content, windowSize: windowSize)
        return try VisualImagePreparer.prepare(image: image, pixels: pixels, crop: window, purpose: purpose, limits: limits, isCurrent: isCurrent)
    }

    @Test("A degenerate window size is refused before any crop exists")
    func degenerateWindow() {
        for size in [CGSize.zero, CGSize(width: 800, height: 0), CGSize(width: CGFloat.nan, height: 500), CGSize(width: CGFloat.infinity, height: 500),
                     CGSize(width: -800, height: 500)] {
            #expect(throws: VisualGuidanceFailure.ineligibleWindow, "\(size)") {
                try VisualImagePreparer.requestedCrop(region: nil, windowSize: size, limits: VisualGuidanceLimits())
            }
        }
    }

    @Test("An empty or invalid JPEG quality list refuses instead of trapping")
    func emptyQualities() {
        let image = SyntheticImages.quadrants(width: 1600, height: 1000)
        for qualities in [[], [Double.nan, 0, 1.5]] as [[Double]] {
            var limits = VisualGuidanceLimits()
            limits.jpegQualities = qualities
            #expect(throws: VisualGuidanceFailure.encodingFailed, "\(qualities)") {
                try prepare(image: image, content: content, windowSize: window, crop: CGRect(origin: .zero, size: window),
                            purpose: .overview, limits: limits, isCurrent: { true })
            }
        }
    }

    @Test("Window points map to whole source pixels, and the crop reports exactly what those pixels show")
    func pixelCrop() throws {
        let fractional = try VisualImagePreparer.pixelCrop(for: CGRect(x: 10.25, y: 20, width: 100, height: 50), content: content, windowSize: window)
        #expect(fractional.pixels == PixelRect(x: 20, y: 40, width: 201, height: 100), "expanded outward to whole pixels")
        #expect(fractional.window == CGRect(x: 10, y: 20, width: 100.5, height: 50))

        // Letterboxed content: offsets come from the content rectangle.
        let boxed = PixelRect(x: 10, y: 20, width: 1600, height: 1000)
        let letterboxed = try VisualImagePreparer.pixelCrop(for: CGRect(x: 0, y: 0, width: 400, height: 250), content: boxed, windowSize: window)
        #expect(letterboxed.pixels == PixelRect(x: 10, y: 20, width: 800, height: 500))
        #expect(letterboxed.window == CGRect(x: 0, y: 0, width: 400, height: 250))

        // Downscaled capture (1 pixel = 1.25 points).
        let small = PixelRect(x: 0, y: 0, width: 640, height: 400)
        let downscaled = try VisualImagePreparer.pixelCrop(for: CGRect(x: 0, y: 0, width: 800, height: 500), content: small, windowSize: window)
        #expect(downscaled.pixels == small)
        #expect(downscaled.window == CGRect(origin: .zero, size: window))
    }

    @Test("Output never exceeds the long edge and never upscales")
    func outputSize() {
        #expect(VisualImagePreparer.outputSize(width: 3200, height: 2000, longEdge: 1600) == (1600, 1000))
        #expect(VisualImagePreparer.outputSize(width: 1000, height: 3000, longEdge: 1024) == (341, 1024))
        #expect(VisualImagePreparer.outputSize(width: 300, height: 200, longEdge: 1600) == (300, 200))
        #expect(VisualImagePreparer.outputSize(width: 5000, height: 1, longEdge: 1024) == (1024, 1))
    }

    @Test("A detail crop is lossless PNG of exactly the requested quadrant, upright")
    func detailCrop() throws {
        let image = SyntheticImages.quadrants(width: 1600, height: 1000)
        let output = try prepare(image: image, content: content, windowSize: window,
                                                     crop: CGRect(x: 300, y: 200, width: 200, height: 100), purpose: .detail,
                                                     limits: VisualGuidanceLimits(), isCurrent: { true })
        #expect(output.format == .png)
        #expect(output.width == 400 && output.height == 200, "source resolution kept, no upscale")
        #expect(output.crop == CGRect(x: 300, y: 200, width: 200, height: 100))
        let decoded = try #require(VisualImagePreparer.decode(output.data))
        #expect(SyntheticImages.pixel(decoded, x: 5, y: 5) == SyntheticImages.red)
        #expect(SyntheticImages.pixel(decoded, x: 394, y: 5) == SyntheticImages.green)
        #expect(SyntheticImages.pixel(decoded, x: 5, y: 194) == SyntheticImages.blue)
        #expect(SyntheticImages.pixel(decoded, x: 394, y: 194) == SyntheticImages.yellow)
    }

    @Test("An overview is JPEG, scaled to the long edge, with no source metadata")
    func overview() throws {
        var limits = VisualGuidanceLimits()
        limits.overviewOutputLongEdge = 400
        let image = SyntheticImages.quadrants(width: 1600, height: 1000)
        let output = try prepare(image: image, content: content, windowSize: window, crop: CGRect(origin: .zero, size: window),
                                                     purpose: .overview, limits: limits, isCurrent: { true })
        #expect(output.format == .jpeg)
        #expect(output.width == 400 && output.height == 250)
        #expect(output.attempts == 1)
        let decoded = try #require(VisualImagePreparer.decode(output.data))
        #expect(SyntheticImages.isClose(SyntheticImages.pixel(decoded, x: 100, y: 60), SyntheticImages.red))
        #expect(SyntheticImages.isClose(SyntheticImages.pixel(decoded, x: 300, y: 190), SyntheticImages.yellow))
        let source = try #require(CGImageSourceCreateWithData(output.data as CFData, nil))
        let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] ?? [:]
        // ImageIO writes only color space and dimensions; nothing from the capture.
        let exif = properties[kCGImagePropertyExifDictionary] as? [CFString: Any] ?? [:]
        #expect(Set(exif.keys.map { $0 as String }).isSubset(of: ["ColorSpace", "PixelXDimension", "PixelYDimension"]))
        #expect(properties[kCGImagePropertyGPSDictionary] == nil)
        #expect(properties[kCGImagePropertyTIFFDictionary] == nil)
        #expect(properties[kCGImagePropertyIPTCDictionary] == nil)
    }

    @Test("Too many bytes falls back to JPEG, then smaller, within the attempt budget")
    func byteBudget() throws {
        let image = SyntheticImages.noise(width: 600, height: 400)
        let noiseContent = PixelRect(x: 0, y: 0, width: 600, height: 400)
        let size = CGSize(width: 300, height: 200)
        var limits = VisualGuidanceLimits()
        limits.maximumBytes = 120_000
        let output = try prepare(image: image, content: noiseContent, windowSize: size, crop: CGRect(origin: .zero, size: size),
                                                     purpose: .detail, limits: limits, isCurrent: { true })
        #expect(output.format == .jpeg)
        #expect(output.data.count <= 120_000)
        #expect(output.attempts > 1)
        try VisualImagePreparer.verify(output.data, format: output.format, width: output.width, height: output.height)

        limits.maximumBytes = 500
        limits.maximumEncodeAttempts = 3
        #expect(throws: VisualGuidanceFailure.imageTooLarge) {
            try prepare(image: image, content: noiseContent, windowSize: size, crop: CGRect(origin: .zero, size: size),
                                            purpose: .detail, limits: limits, isCurrent: { true })
        }
    }

    @Test("A cancelled generation stops before encoding")
    func cancelled() {
        let image = SyntheticImages.quadrants(width: 1600, height: 1000)
        #expect(throws: VisualGuidanceFailure.cancelled) {
            try prepare(image: image, content: content, windowSize: window, crop: CGRect(origin: .zero, size: window),
                                            purpose: .overview, limits: VisualGuidanceLimits(), isCurrent: { false })
        }
    }

    @Test("Frame geometry: complete frames with the window's aspect only")
    func frameGeometry() throws {
        let image = SyntheticImages.quadrants(width: 1600, height: 1040, border: (0, 20))
        func frame(status: FrameStatus? = .complete, content: PixelRect?, configured: (Int, Int) = (1600, 1040)) -> CapturedWindowImage {
            CapturedWindowImage(image: image, configuredWidth: configured.0, configuredHeight: configured.1, status: status, contentRect: content)
        }
        let boxed = PixelRect(x: 0, y: 20, width: 1600, height: 1000)
        let reported = try VisualFrameGeometry.content(of: frame(content: boxed), windowSize: window)
        #expect(reported.rect == boxed && !reported.fromConfiguration)

        #expect(throws: VisualGuidanceFailure.invalidFrame) { try VisualFrameGeometry.content(of: frame(status: .idle, content: boxed), windowSize: window) }
        #expect(throws: VisualGuidanceFailure.invalidFrame) { try VisualFrameGeometry.content(of: frame(content: boxed, configured: (1600, 1000)), windowSize: window) }
        #expect(throws: VisualGuidanceFailure.invalidFrame, "points read as pixels: a quarter of a Retina image with the right aspect") {
            try VisualFrameGeometry.content(of: frame(content: PixelRect(x: 0, y: 0, width: 800, height: 500)), windowSize: window)
        }
        #expect(throws: VisualGuidanceFailure.invalidFrame, "letterboxed on both axes") {
            let doubleBoxed = SyntheticImages.quadrants(width: 1620, height: 1040, border: (10, 20))
            _ = try VisualFrameGeometry.content(of: CapturedWindowImage(image: doubleBoxed, configuredWidth: 1620, configuredHeight: 1040, status: .complete,
                                                                    contentRect: PixelRect(x: 10, y: 20, width: 1600, height: 1000)), windowSize: window)
        }
        #expect(throws: VisualGuidanceFailure.invalidFrame, "letterboxed image without metadata cannot be mapped") {
            try VisualFrameGeometry.content(of: frame(status: nil, content: nil), windowSize: window)
        }
        #expect(throws: VisualGuidanceFailure.invalidFrame, "content outside the image") {
            try VisualFrameGeometry.content(of: frame(content: PixelRect(x: 40, y: 20, width: 1600, height: 1000)), windowSize: window)
        }
        #expect(throws: VisualGuidanceFailure.invalidFrame, "content with another aspect ratio") {
            try VisualFrameGeometry.content(of: frame(content: PixelRect(x: 0, y: 20, width: 1600, height: 900)), windowSize: window)
        }

        let plain = SyntheticImages.quadrants(width: 1600, height: 1000)
        let derived = try VisualFrameGeometry.content(
            of: CapturedWindowImage(image: plain, configuredWidth: 1600, configuredHeight: 1000, status: nil, contentRect: nil), windowSize: window)
        #expect(derived.rect == content && derived.fromConfiguration)
    }

    @Test("A BGRA capture buffer is copied into an upright image")
    func copiesPixelBuffer() throws {
        var created: CVPixelBuffer?
        let attributes = [kCVPixelBufferCGImageCompatibilityKey: true] as CFDictionary
        #expect(CVPixelBufferCreate(nil, 4, 2, kCVPixelFormatType_32BGRA, attributes, &created) == kCVReturnSuccess)
        let buffer = try #require(created)
        CVPixelBufferLockBaseAddress(buffer, [])
        let base = try #require(CVPixelBufferGetBaseAddress(buffer)).assumingMemoryBound(to: UInt8.self)
        let bytesPerRow = CVPixelBufferGetBytesPerRow(buffer)
        for y in 0..<2 {
            for x in 0..<4 {
                // Top row blue, bottom row red (BGRA order, opaque).
                let p = base + y * bytesPerRow + x * 4
                p[0] = y == 0 ? 255 : 0; p[1] = 0; p[2] = y == 0 ? 0 : 255; p[3] = 255
            }
        }
        CVPixelBufferUnlockBaseAddress(buffer, [])
        let image = try #require(ScreenCaptureKitVisualSource.copyImage(from: buffer))
        #expect(image.width == 4 && image.height == 2)
        #expect(SyntheticImages.pixel(image, x: 1, y: 0) == SyntheticImages.blue)
        #expect(SyntheticImages.pixel(image, x: 2, y: 1) == SyntheticImages.red)

        var other: CVPixelBuffer?
        CVPixelBufferCreate(nil, 4, 2, kCVPixelFormatType_32ARGB, nil, &other)
        #expect(ScreenCaptureKitVisualSource.copyImage(from: try #require(other)) == nil, "only the capture's BGRA format is accepted")
    }
}
