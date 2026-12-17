import CoreGraphics
import Foundation
@preconcurrency import ScreenCaptureKit

/// Metadata read from one ScreenCaptureKit sample's attachments.
public struct ParsedCaptureMetadata: Equatable, Sendable {
    public var status: FrameStatus
    /// `mach_absolute_time` at which the window server displayed the frame.
    public var displayTime: UInt64?
    /// Window content inside the image, in pixels. Nil if missing or invalid.
    public var contentRect: PixelRect?
    /// Changed areas in pixels. Nil if the attachment is missing (unknown damage).
    public var dirtyRects: [PixelRect]?
    /// Pixels per point of the source display.
    public var scaleFactor: CGFloat?
}

/// Parses ScreenCaptureKit frame attachments. Pure, so it is tested with
/// synthetic dictionaries and never needs a live capture.
public enum CaptureMetadataParser {
    public static func status(fromRaw raw: Int) -> FrameStatus? {
        switch SCFrameStatus(rawValue: raw) {
        case .complete: .complete
        case .idle: .idle
        case .blank: .blank
        case .suspended: .suspended
        case .started: .started
        case .stopped: .stopped
        default: nil
        }
    }

    /// - Parameters:
    ///   - attachments: The first element of the sample's attachments array.
    ///   - pixelWidth: Width of the delivered image buffer.
    ///   - pixelHeight: Height of the delivered image buffer.
    /// - Returns: nil when the status is missing or unknown (the sample is ignored).
    public static func parse(_ attachments: [SCStreamFrameInfo: Any], pixelWidth: Int, pixelHeight: Int) -> ParsedCaptureMetadata? {
        guard let rawStatus = (attachments[.status] as? NSNumber)?.intValue ?? attachments[.status] as? Int,
              let status = status(fromRaw: rawStatus)
        else { return nil }

        let displayTime = (attachments[.displayTime] as? NSNumber)?.uint64Value
        let scaleFactor = (attachments[.scaleFactor] as? NSNumber).map { CGFloat($0.doubleValue) }

        var contentRect: PixelRect?
        if let rectValue = attachments[.contentRect], let rect = cgRect(from: rectValue) {
            // The content rectangle is reported in points of the output surface.
            let scale = (scaleFactor ?? 1) > 0 ? (scaleFactor ?? 1) : 1
            let pixels = CGRect(x: rect.minX * scale, y: rect.minY * scale, width: rect.width * scale, height: rect.height * scale)
            // Round to the nearest pixel, then clamp into the image.
            let image = CGRect(x: 0, y: 0, width: pixelWidth, height: pixelHeight)
            let rounded = CGRect(x: pixels.minX.rounded(), y: pixels.minY.rounded(), width: pixels.width.rounded(), height: pixels.height.rounded())
            let clamped = rounded.intersection(image)
            // More than one pixel of disagreement means inconsistent metadata.
            if !clamped.isNull, abs(clamped.width - rounded.width) <= 1, abs(clamped.height - rounded.height) <= 1 {
                contentRect = PixelRect(covering: clamped)
            }
        }

        var dirtyRects: [PixelRect]?
        if let values = attachments[.dirtyRects] as? [Any] {
            if values.count > PixelRect.maximumPreciseDamage {
                // The core treats this many rectangles as whole-content damage
                // anyway, so skip converting them: the whole image is changed.
                // Clamped so an out-of-range image size is not reported as damage.
                let width = UInt32(clamping: pixelWidth), height = UInt32(clamping: pixelHeight)
                let image = PixelRect(x: 0, y: 0, width: width, height: height)
                dirtyRects = image.isWithinCoreLimits && width > 0 && height > 0 ? [image] : nil
            } else {
                var rects: [PixelRect] = []
                rects.reserveCapacity(values.count)
                var valid = true
                for value in values {
                    // Non-finite or out-of-range values make the damage unknown.
                    guard let rect = cgRect(from: value), let pixelRect = PixelRect(covering: rect), pixelRect.isWithinCoreLimits else {
                        valid = false
                        break
                    }
                    rects.append(pixelRect)
                }
                dirtyRects = valid ? rects : nil
            }
        }

        return ParsedCaptureMetadata(status: status, displayTime: displayTime, contentRect: contentRect, dirtyRects: dirtyRects, scaleFactor: scaleFactor)
    }

    /// Accepts both CGRect encodings ScreenCaptureKit uses: an NSValue or a
    /// CGRect dictionary representation.
    static func cgRect(from value: Any) -> CGRect? {
        if let value = value as? NSValue, String(cString: value.objCType).hasPrefix("{CGRect") {
            return value.rectValue
        }
        if let dictionary = value as? NSDictionary {
            return CGRect(dictionaryRepresentation: dictionary as CFDictionary)
        }
        return nil
    }
}
