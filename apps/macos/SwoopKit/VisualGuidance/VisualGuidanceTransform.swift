import CoreGraphics

/// Maps the encoded image back to the window it was taken from.
///
/// The image covers exactly `crop` (window-local points, top-left origin),
/// scaled to `imageWidth` × `imageHeight`. A provider's
/// ``NormalizedImageRect`` therefore maps linearly into `crop`, and from
/// there into global points through the window origin captured with it.
/// The transform is bound to one session, target, window number, owning
/// process, geometry revision, window frame and image digest. After any of
/// these changes it maps nothing.
public struct VisualGuidanceTransform: Sendable, Equatable {
    public let sessionID: UInt64
    public let targetID: UInt64
    public let windowNumber: CGWindowID
    /// Owner of the window at capture. A reused window number maps nothing.
    public let processID: pid_t
    public let geometryRevision: UInt64
    /// Window frame in Core Graphics global points at capture time.
    public let windowFrame: CGRect
    /// The part of the window the image shows, in window-local points.
    public let crop: CGRect
    public let imageWidth: Int
    public let imageHeight: Int
    /// Hex SHA-256 of the encoded image bytes the transform belongs to.
    public let imageDigest: String

    /// Whether `target` is still the window, owner, revision and geometry this image shows.
    public func isCurrent(for target: VisualTarget, tolerance: CGFloat = 1) -> Bool {
        target.sessionID == sessionID && target.targetID == targetID && target.windowNumber == windowNumber
            && target.processID == processID
            && target.geometryRevision == geometryRevision
            && AccessibilityClassifier.framesMatch(target.frame, windowFrame, tolerance: tolerance)
    }

    /// Window-local points for a region of this image.
    /// - Parameters:
    ///   - imageDigest: Digest of the image the proposal was made from. Must match.
    ///   - target: The session's current target. Must still match the capture.
    /// - Throws: `.geometryChanged` for a stale transform or another image, `.invalidRegion`
    ///   for a region that covers no part of the window.
    public func windowRect(for region: NormalizedImageRect, imageDigest: String, target: VisualTarget) throws(VisualGuidanceFailure) -> CGRect {
        guard imageDigest == self.imageDigest, isCurrent(for: target) else { throw .geometryChanged }
        let rect = CGRect(x: crop.minX + region.x * crop.width, y: crop.minY + region.y * crop.height,
                          width: region.width * crop.width, height: region.height * crop.height)
        let clipped = rect.intersection(CGRect(origin: .zero, size: windowFrame.size))
        guard !clipped.isNull, clipped.width > 0, clipped.height > 0 else { throw .invalidRegion }
        return clipped
    }

    /// Core Graphics global points for a region of this image (for an overlay).
    public func globalRect(for region: NormalizedImageRect, imageDigest: String, target: VisualTarget) throws(VisualGuidanceFailure) -> CGRect {
        ScreenCoordinates.globalRect(fromWindowLocal: try windowRect(for: region, imageDigest: imageDigest, target: target),
                                     windowOrigin: windowFrame.origin)
    }

    /// The normalized region of this image that shows a window-local rectangle,
    /// or nil if it lies outside the image. Useful to describe a known element.
    public func normalizedRect(forWindowRect rect: CGRect) -> NormalizedImageRect? {
        let visible = rect.intersection(crop)
        guard !visible.isNull, visible.width > 0, visible.height > 0 else { return nil }
        return NormalizedImageRect(x: (visible.minX - crop.minX) / crop.width, y: (visible.minY - crop.minY) / crop.height,
                                   width: visible.width / crop.width, height: visible.height / crop.height)
    }
}
