import AppKit
import Carbon.HIToolbox
import CoreGraphics
import CoreMedia
import CoreVideo
@preconcurrency import ScreenCaptureKit

/// One captured image of exactly the selected window, before preparation.
public struct CapturedWindowImage: @unchecked Sendable {
    // CGImage is immutable; it is only read after capture.
    public let image: CGImage
    /// Output size the capture was configured for.
    public let configuredWidth: Int
    public let configuredHeight: Int
    /// Frame status, nil when the capture carried no metadata.
    public let status: FrameStatus?
    /// Window content inside the image in pixels, nil when not reported.
    public let contentRect: PixelRect?

    public init(image: CGImage, configuredWidth: Int, configuredHeight: Int, status: FrameStatus?, contentRect: PixelRect?) {
        self.image = image
        self.configuredWidth = configuredWidth
        self.configuredHeight = configuredHeight
        self.status = status
        self.contentRect = contentRect
    }
}

/// Checks the acquirer runs immediately before the screenshot starts:
/// cancellation and generation, Secure Event Input and Screen Recording.
/// Throws to abort without capturing.
public typealias VisualPreScreenshotCheck = @Sendable () throws(VisualGuidanceFailure) -> Void

/// Native services the acquirer needs. Replaced by a synthetic source in tests,
/// so no test captures the screen or needs a permission.
public protocol VisualFrameSource: Sendable {
    /// Fresh window-server facts for the window, or nil if it no longer exists. Never prompts.
    func identity(of windowNumber: CGWindowID) async -> VisualWindowIdentity?
    /// Whether any process holds Secure Event Input.
    func isSecureEventInputEnabled() -> Bool
    /// Whether Screen Recording is granted, read without prompting.
    func hasScreenCapturePermission() -> Bool
    /// Captures one image of exactly `identity`'s window, at most `maxLongEdge`
    /// pixels on the long edge and never upscaled. Must never capture a display,
    /// another window, the cursor or audio, and must never prompt.
    /// `identity.frame` is the session's frame for the target; the window to
    /// capture must match it within `tolerance` points.
    ///
    /// Must call `beforeScreenshot` after every suspension that precedes the
    /// screenshot (window enumeration included) and immediately before
    /// starting it, with no suspension in between, and must not start the
    /// screenshot if it throws. A source may hold it until `capture` returns
    /// (a stream checks it again immediately before its native start).
    func capture(_ identity: VisualWindowIdentity, maxLongEdge: UInt32, tolerance: CGFloat,
                 beforeScreenshot: @escaping VisualPreScreenshotCheck) async throws(VisualGuidanceFailure) -> CapturedWindowImage
}

/// Reads frame status and content geometry from a screenshot's attachments.
enum VisualFrameMetadata {
    /// Attachments that describe where the window content lies in the image.
    static let geometryKeys: [SCStreamFrameInfo] = [.contentRect, .contentScale, .scaleFactor]

    /// - Returns: Status and content rectangle, both nil when the frame carried no metadata.
    /// - Throws: `.invalidFrame` for an unknown status, an unusable content
    ///   rectangle, content geometry without a status, or a content rectangle
    ///   without a usable scale factor. Inset or scaled content without a
    ///   status cannot be trusted to map and must not be mistaken for a
    ///   full-image frame; a content rectangle (in points) without its scale
    ///   would be read as pixels and select a fraction of a Retina image.
    static func read(_ attachments: [SCStreamFrameInfo: Any]?, pixelWidth: Int, pixelHeight: Int) throws(VisualGuidanceFailure) -> (status: FrameStatus?, contentRect: PixelRect?) {
        guard let attachments, !attachments.isEmpty else { return (nil, nil) }
        guard attachments[.status] != nil else {
            if geometryKeys.contains(where: { attachments[$0] != nil }) { throw .invalidFrame }
            return (nil, nil)
        }
        if let rawScale = attachments[.scaleFactor] {
            guard let scale = (rawScale as? NSNumber)?.doubleValue, scale.isFinite, scale > 0 else { throw .invalidFrame }
        } else if attachments[.contentRect] != nil {
            throw .invalidFrame
        }
        // A status that cannot be parsed is not treated as missing metadata.
        guard let metadata = CaptureMetadataParser.parse(attachments, pixelWidth: pixelWidth, pixelHeight: pixelHeight) else { throw .invalidFrame }
        // Reported but unusable content geometry is inconsistent, not absent.
        if attachments[.contentRect] != nil, metadata.contentRect == nil { throw .invalidFrame }
        return (metadata.status, metadata.contentRect)
    }
}

/// Validation of a captured frame's geometry against the window it claims to show.
enum VisualFrameGeometry {
    /// The window's content rectangle inside the image.
    /// - Returns: the rectangle, and whether it was derived from the capture
    ///   configuration because the frame reported none.
    static func content(of frame: CapturedWindowImage, windowSize: CGSize) throws(VisualGuidanceFailure) -> (rect: PixelRect, fromConfiguration: Bool) {
        let width = frame.image.width, height = frame.image.height
        guard width > 0, height > 0, width == frame.configuredWidth, height == frame.configuredHeight,
              width <= Int(PixelRect.maximumDimension), height <= Int(PixelRect.maximumDimension) else { throw .invalidFrame }
        if let status = frame.status, status != .complete { throw .invalidFrame }
        guard windowSize.width.isFinite, windowSize.height.isFinite, windowSize.width > 0, windowSize.height > 0 else {
            throw .invalidFrame
        }
        let rect = frame.contentRect ?? PixelRect(x: 0, y: 0, width: UInt32(width), height: UInt32(height))
        guard rect.width > 0, rect.height > 0, rect.x >= 0, rect.y >= 0,
              Int(rect.x) + Int(rect.width) <= width, Int(rect.y) + Int(rect.height) <= height else { throw .invalidFrame }
        // The content must have the window's aspect ratio within a pixel of
        // rounding; anything else (letterboxing without metadata, a resize in
        // flight) cannot be mapped back exactly.
        let expectedHeight = CGFloat(rect.width) * windowSize.height / windowSize.width
        guard abs(expectedHeight - CGFloat(rect.height)) <= 1.5 else { throw .invalidFrame }
        // The capture is configured at the window's aspect ratio, so its content
        // fills the image along at least one axis (scaled to fit letterboxes
        // only the other). Content smaller on both axes means misread
        // metadata, for example a rectangle in points read as pixels.
        guard Int(rect.width) >= width - 2 || Int(rect.height) >= height - 2 else { throw .invalidFrame }
        return (rect, frame.contentRect == nil)
    }
}

/// Production source: window-server lookups and one ScreenCaptureKit screenshot.
///
/// Uses a `desktopIndependentWindow` filter (never a display), no cursor, no
/// shadow, sRGB output. Screen Recording is read with
/// `CGPreflightScreenCaptureAccess` (through the acquirer's pre-screenshot
/// check) and missing permission fails instead of prompting; asking for the
/// permission is the UI's job.
public struct ScreenCaptureKitVisualSource: VisualFrameSource {
    public init() {}

    public func identity(of windowNumber: CGWindowID) async -> VisualWindowIdentity? {
        guard let window = WindowCatalog.lookup(windowNumber: windowNumber) else { return nil }
        let bundle = NSRunningApplication(processIdentifier: window.processID)?.bundleIdentifier
        return VisualWindowIdentity(windowNumber: window.windowNumber, processID: window.processID, bundleIdentifier: bundle,
                                    frame: window.bounds, layer: window.layer, isOnScreen: window.isOnScreen)
    }

    public func isSecureEventInputEnabled() -> Bool { IsSecureEventInputEnabled() }

    public func hasScreenCapturePermission() -> Bool { CGPreflightScreenCaptureAccess() }

    public func capture(_ identity: VisualWindowIdentity, maxLongEdge: UInt32, tolerance: CGFloat,
                        beforeScreenshot: @escaping VisualPreScreenshotCheck) async throws(VisualGuidanceFailure) -> CapturedWindowImage {
        try beforeScreenshot()
        let content: SCShareableContent
        do {
            content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        } catch {
            throw Self.captureErrorFailure(permissionGranted: hasScreenCapturePermission())
        }
        guard let window = content.windows.first(where: { $0.windowID == identity.windowNumber }) else { throw .targetGone }
        guard let owner = window.owningApplication, owner.processID == identity.processID,
              owner.bundleIdentifier == identity.bundleIdentifier else { throw .targetChanged }
        guard AccessibilityClassifier.framesMatch(window.frame, identity.frame, tolerance: tolerance) else { throw .geometryChanged }

        let filter = SCContentFilter(desktopIndependentWindow: window)
        let scale = CGFloat(filter.pointPixelScale)
        let size: (width: UInt32, height: UInt32)
        do {
            size = try CoreEngine.recommendedCaptureSize(windowSize: window.frame.size, scale: scale, maxLongEdge: maxLongEdge)
        } catch {
            throw .invalidFrame
        }
        // Same cursor, audio, shadow, pixel format and color space rules as the stream.
        let configuration = WindowCaptureService.configuration(windowSize: window.frame.size, scale: scale)
        configuration.width = Int(size.width)
        configuration.height = Int(size.height)
        configuration.scalesToFit = max(window.frame.width, window.frame.height) * scale > CGFloat(maxLongEdge)

        // Enumeration suspended: the session, Secure Event Input and the
        // permission may have changed. Nothing suspends between this check
        // and the start of the screenshot.
        try beforeScreenshot()
        let sample: CMSampleBuffer
        do {
            sample = try await SCScreenshotManager.captureSampleBuffer(contentFilter: filter, configuration: configuration)
        } catch {
            throw Self.captureErrorFailure(permissionGranted: hasScreenCapturePermission())
        }
        guard sample.isValid, let buffer = sample.imageBuffer else { throw .invalidFrame }
        let width = CVPixelBufferGetWidth(buffer), height = CVPixelBufferGetHeight(buffer)

        let attachments = (CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]])?.first
        let (status, contentRect) = try VisualFrameMetadata.read(attachments, pixelWidth: width, pixelHeight: height)
        guard let image = Self.copyImage(from: buffer) else { throw .invalidFrame }
        return CapturedWindowImage(image: image, configuredWidth: configuration.width, configuredHeight: configuration.height,
                                   status: status, contentRect: contentRect)
    }

    /// A ScreenCaptureKit error after Screen Recording was revoked reports the
    /// missing permission, not a generic failure.
    static func captureErrorFailure(permissionGranted: Bool) -> VisualGuidanceFailure {
        permissionGranted ? .captureFailed : .permissionRequired
    }

    /// Copies a BGRA buffer into an immutable image so the capture surface is
    /// released as soon as this returns.
    static func copyImage(from buffer: CVPixelBuffer) -> CGImage? {
        guard CVPixelBufferGetPixelFormatType(buffer) == kCVPixelFormatType_32BGRA,
              CVPixelBufferLockBaseAddress(buffer, .readOnly) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        let width = CVPixelBufferGetWidth(buffer), height = CVPixelBufferGetHeight(buffer)
        let bytesPerRow = CVPixelBufferGetBytesPerRow(buffer)
        guard width > 0, height > 0, bytesPerRow >= width * 4, let base = CVPixelBufferGetBaseAddress(buffer),
              let space = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        let data = Data(bytes: base, count: bytesPerRow * height)
        guard let provider = CGDataProvider(data: data as CFData) else { return nil }
        let info = CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
        return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: bytesPerRow, space: space,
                       bitmapInfo: info, provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
    }
}
