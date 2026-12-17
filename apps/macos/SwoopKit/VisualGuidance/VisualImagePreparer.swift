import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Crops, scales and encodes a captured window image with native CoreGraphics
/// and ImageIO only. The source is decoded once and drawn once per attempt
/// into a fresh opaque sRGB bitmap, so the output carries no source metadata.
/// Encoded bytes are decoded again to confirm their size and signature.
enum VisualImagePreparer {
    struct Output {
        let data: Data
        let format: ApprovedImage.Format
        let width: Int
        let height: Int
        /// The window-local points the image shows exactly.
        let crop: CGRect
        let attempts: Int
    }

    /// The region to show, in window-local points: padded, grown to the
    /// minimum context size and clamped to the window. Nil region means the window.
    /// - Throws: `.ineligibleWindow` for a window size that is not finite and
    ///   positive (nothing could be checked against it), `.invalidRegion` for a bad region.
    static func requestedCrop(region: CGRect?, windowSize: CGSize, limits: VisualGuidanceLimits) throws(VisualGuidanceFailure) -> CGRect {
        guard isUsable(windowSize) else { throw .ineligibleWindow }
        let window = CGRect(origin: .zero, size: windowSize)
        guard let region else { return window }
        let rect = region.standardized
        guard [rect.minX, rect.minY, rect.maxX, rect.maxY].allSatisfy(\.isFinite) else { throw .invalidRegion }
        let visible = rect.intersection(window)
        guard !visible.isNull, visible.width > 0 || visible.height > 0 else { throw .invalidRegion }
        var padded = visible.insetBy(dx: -limits.regionPadding, dy: -limits.regionPadding)
        let grow = CGSize(width: max(0, limits.minimumRegionSize.width - padded.width) / 2,
                          height: max(0, limits.minimumRegionSize.height - padded.height) / 2)
        padded = padded.insetBy(dx: -grow.width, dy: -grow.height)
        // Shift back inside the window before clipping, so context is kept at edges.
        padded.origin.x = min(max(padded.minX, 0), max(0, window.width - padded.width))
        padded.origin.y = min(max(padded.minY, 0), max(0, window.height - padded.height))
        return padded.intersection(window)
    }

    static func isUsable(_ size: CGSize) -> Bool {
        size.width.isFinite && size.height.isFinite && size.width >= 1 && size.height >= 1
    }

    /// The whole-pixel source rectangle covering `crop`, and the window-local
    /// rectangle those pixels show exactly.
    static func pixelCrop(for crop: CGRect, content: PixelRect, windowSize: CGSize) throws(VisualGuidanceFailure) -> (pixels: PixelRect, window: CGRect) {
        let sx = CGFloat(content.width) / windowSize.width, sy = CGFloat(content.height) / windowSize.height
        let mapped = CGRect(x: CGFloat(content.x) + crop.minX * sx, y: CGFloat(content.y) + crop.minY * sy,
                            width: crop.width * sx, height: crop.height * sy)
        // Absorb floating-point noise before expanding outward to whole pixels.
        let snapped = CGRect(x: (mapped.minX * 1_000).rounded() / 1_000, y: (mapped.minY * 1_000).rounded() / 1_000,
                             width: (mapped.width * 1_000).rounded() / 1_000, height: (mapped.height * 1_000).rounded() / 1_000)
        guard let covering = PixelRect(covering: snapped) else { throw .invalidRegion }
        let clipped = covering.cgRect.intersection(content.cgRect)
        guard !clipped.isNull, clipped.width >= 1, clipped.height >= 1, let pixels = PixelRect(covering: clipped) else { throw .invalidRegion }
        let window = CGRect(x: (CGFloat(pixels.x) - CGFloat(content.x)) / sx, y: (CGFloat(pixels.y) - CGFloat(content.y)) / sy,
                            width: CGFloat(pixels.width) / sx, height: CGFloat(pixels.height) / sy)
        return (pixels, window)
    }

    /// Output dimensions: at most `longEdge` on the long side, never upscaled.
    static func outputSize(width: Int, height: Int, longEdge: Int) -> (width: Int, height: Int) {
        let longest = max(width, height)
        guard longest > longEdge, longEdge > 0 else { return (width, height) }
        let factor = Double(longEdge) / Double(longest)
        return (max(1, Int((Double(width) * factor).rounded())), max(1, Int((Double(height) * factor).rounded())))
    }

    /// Encodes the source pixels `pixels`, which show exactly `crop`, both from
    /// ``pixelCrop(for:content:windowSize:)``. Callers check `crop` for privacy
    /// first: nothing is drawn or encoded before this is called.
    /// - Parameter isCurrent: Checked before every attempt. Returning false cancels.
    static func prepare(image: CGImage, pixels: PixelRect, crop: CGRect, purpose: VisualPurpose,
                        limits: VisualGuidanceLimits, isCurrent: () -> Bool) throws(VisualGuidanceFailure) -> Output {
        guard Int(pixels.x) + Int(pixels.width) <= image.width, Int(pixels.y) + Int(pixels.height) <= image.height,
              let source = image.cropping(to: pixels.cgRect) else { throw .invalidFrame }
        let maximumBytes = min(limits.maximumBytes, ProviderRequestLimits.imageBytes)

        // Attempts: the purpose's format first, then JPEG at falling quality, then smaller.
        var plans: [(format: ApprovedImage.Format, quality: Double?)] = []
        if purpose == .detail { plans.append((.png, nil)) }
        plans += limits.jpegQualities.filter { $0.isFinite && $0 > 0 && $0 <= 1 }.map { (.jpeg, $0) }
        // A misconfigured budget refuses instead of trapping.
        guard !plans.isEmpty else { throw .encodingFailed }
        var size = outputSize(width: Int(pixels.width), height: Int(pixels.height), longEdge: limits.outputLongEdge(for: purpose))
        var attempts = 0
        var planIndex = 0
        while attempts < limits.maximumEncodeAttempts {
            guard isCurrent(), !Task.isCancelled else { throw .cancelled }
            attempts += 1
            let plan = plans[min(planIndex, plans.count - 1)]
            guard let bitmap = draw(source, width: size.width, height: size.height),
                  let data = encode(bitmap, format: plan.format, quality: plan.quality) else { throw .encodingFailed }
            if data.count <= maximumBytes {
                try verify(data, format: plan.format, width: size.width, height: size.height)
                return Output(data: data, format: plan.format, width: size.width, height: size.height, crop: crop, attempts: attempts)
            }
            if planIndex < plans.count - 1 {
                planIndex += 1
            } else {
                size = (max(1, Int(Double(size.width) * limits.downscaleStep)), max(1, Int(Double(size.height) * limits.downscaleStep)))
            }
        }
        throw .imageTooLarge
    }

    /// Draws into a fresh opaque sRGB bitmap. Transparent window corners become white.
    static func draw(_ image: CGImage, width: Int, height: Int) -> CGImage? {
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        let bounds = CGRect(x: 0, y: 0, width: width, height: height)
        context.setFillColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1))
        context.fill(bounds)
        context.interpolationQuality = .high
        context.draw(image, in: bounds)
        return context.makeImage()
    }

    static func encode(_ image: CGImage, format: ApprovedImage.Format, quality: Double?) -> Data? {
        let type = format == .png ? UTType.png : UTType.jpeg
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, type.identifier as CFString, 1, nil) else { return nil }
        var properties: [CFString: Any] = [:]
        if let quality { properties[kCGImageDestinationLossyCompressionQuality] = quality }
        CGImageDestinationAddImage(destination, image, properties as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return data as Data
    }

    /// The bytes decode to exactly the expected size and carry the format's signature.
    static func verify(_ data: Data, format: ApprovedImage.Format, width: Int, height: Int) throws(VisualGuidanceFailure) {
        guard format.matchesSignature(of: data), let decoded = decode(data),
              decoded.width == width, decoded.height == height else { throw .encodingFailed }
    }

    static func decode(_ data: Data) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              CGImageSourceGetCount(source) == 1 else { return nil }
        return CGImageSourceCreateImageAtIndex(source, 0, nil)
    }
}
