import CoreGraphics
import Foundation
import ImageIO

/// An image ready for the preview and for ``ProviderRequestDraft/image``.
///
/// `image.data` are the exact bytes the provider payload embeds. Show the
/// preview from ``previewImage()`` (a decode of those bytes), never from the
/// captured pixels, so the user approves what is sent.
public struct PreparedVisualImage: Sendable, Equatable {
    public let image: ApprovedImage
    /// Hex SHA-256 of `image.data`. The provider preview shows its first 12 characters.
    public let digest: String
    public let transform: VisualGuidanceTransform
    public let purpose: VisualPurpose
    /// Risks the preview must state next to the image.
    public let residualRisks: VisualResidualRisks
    public let metrics: VisualPreparationMetrics

    /// Decodes the exact outgoing bytes for display.
    public func previewImage() -> CGImage? { VisualImagePreparer.decode(image.data) }
}

/// One-shot acquisition of one image of the selected window for visual guidance.
///
/// Order, each step fail-closed: generation, consent and capability; the
/// request's Accessibility evidence, bound to the target window, process,
/// scope, generation and geometry, complete, and free of secure fields near
/// the requested area; Secure Event Input; fresh window identity and
/// exclusion list; window enumeration, then generation, Secure Event Input
/// and Screen Recording again immediately before the one screenshot;
/// generation; a fresh Accessibility snapshot started after the capture,
/// newer than the first and checked the same way; identity, geometry and
/// Secure Event Input again; frame geometry; the whole-pixel crop; both
/// snapshots against that final crop; only then scale and encode within
/// byte limits; generation again.
/// Nothing is retained: the captured pixels are released when `acquire`
/// returns, and on any failure no image exists.
public struct VisualGuidanceAcquirer: Sendable {
    private let source: any VisualFrameSource
    private let policy: VisualPrivacyPolicy
    private let limits: VisualGuidanceLimits
    private let ownProcessID: pid_t
    private let now: @Sendable () -> UInt64

    public init(source: any VisualFrameSource = ScreenCaptureKitVisualSource(), policy: VisualPrivacyPolicy = VisualPrivacyPolicy(),
                limits: VisualGuidanceLimits = VisualGuidanceLimits(), ownProcessID: pid_t = ProcessInfo.processInfo.processIdentifier,
                now: @escaping @Sendable () -> UInt64 = { DispatchTime.now().uptimeNanoseconds }) {
        self.source = source
        self.policy = policy
        self.limits = limits
        self.ownProcessID = ownProcessID
        self.now = now
    }

    /// - Parameters:
    ///   - revalidate: Reads a new Accessibility snapshot of the scoped window
    ///     for `request.generation` and the target's geometry. Called once,
    ///     only after the capture returned. See ``VisualSemanticRevalidation``.
    ///   - isCurrent: The session's generation check (for example the dispatch
    ///     gate or provider generation). Checked between steps and immediately
    ///     before the screenshot starts; false cancels. Task cancellation also cancels.
    /// Runs off the caller's actor, so encoding never blocks the main thread.
    #if compiler(>=6.2)
    @concurrent
    #endif
    public func acquire(_ request: VisualAcquisitionRequest, revalidate: VisualSemanticRevalidation,
                        isCurrent: @escaping @Sendable () -> Bool) async throws(VisualGuidanceFailure) -> PreparedVisualImage {
        let target = request.target
        let tolerance = limits.geometryTolerance
        let source = source
        @Sendable func checkCurrent() throws(VisualGuidanceFailure) {
            guard isCurrent(), !Task.isCancelled else { throw .cancelled }
        }

        try checkCurrent()
        guard request.imagesAllowed else { throw .imagesNotAllowed }
        guard request.captureCapability == .available else { throw .captureUnavailable(request.captureCapability) }
        guard target.processID != ownProcessID else { throw .ownProcess }
        // A degenerate frame would make every secure-field check vacuous.
        let frameValues = [target.frame.origin.x, target.frame.origin.y]
        guard frameValues.allSatisfy(\.isFinite), VisualImagePreparer.isUsable(target.frame.size) else { throw .ineligibleWindow }
        let requestedCrop = try VisualImagePreparer.requestedCrop(region: request.region, windowSize: target.frame.size, limits: limits)
        let baseline = try policy.check(semantics: request.semantics, target: target, generation: request.generation,
                                        crop: requestedCrop, tolerance: tolerance)
        guard !source.isSecureEventInputEnabled() else { throw .secureInputActive }

        let before = await source.identity(of: target.windowNumber)
        try checkCurrent()
        try policy.check(identity: before, target: target, ownProcessID: ownProcessID, tolerance: tolerance)
        guard let identity = before else { throw .targetGone }

        let captureStart = now()
        // The source matches the window against the session's frame, not the
        // window server's, so drift never adds up beyond one tolerance.
        var expected = identity
        expected.frame = target.frame
        let frame = try await source.capture(expected, maxLongEdge: limits.captureLongEdge(for: request.purpose),
                                             tolerance: tolerance) { () throws(VisualGuidanceFailure) in
            try checkCurrent()
            guard !source.isSecureEventInputEnabled() else { throw .secureInputActive }
            guard source.hasScreenCapturePermission() else { throw .permissionRequired }
        }
        let captureEnd = now()
        try checkCurrent()

        // Secure content may have appeared while the pixels were taken (a
        // password sheet, a field turned secure) without any geometry change.
        let fresh = await revalidate()
        try checkCurrent()
        let revalidated = try policy.checkRevalidated(fresh, baseline: baseline, target: target, generation: request.generation,
                                                      crop: requestedCrop, tolerance: tolerance)

        // The window must not have changed while it was captured and re-read.
        let after = await source.identity(of: target.windowNumber)
        try checkCurrent()
        try policy.check(identity: after, target: target, ownProcessID: ownProcessID, tolerance: tolerance)
        guard after?.bundleIdentifier == identity.bundleIdentifier else { throw .targetChanged }
        guard !source.isSecureEventInputEnabled() else { throw .secureInputActive }

        let preparationStart = now()
        var risks: VisualResidualRisks = [.pixelsNotProvenSafe]
        let content = try VisualFrameGeometry.content(of: frame, windowSize: target.frame.size)
        if content.fromConfiguration { risks.insert(.geometryFromConfiguration) }
        let (pixels, crop) = try VisualImagePreparer.pixelCrop(for: requestedCrop, content: content.rect, windowSize: target.frame.size)
        // Whole-pixel snapping can widen the crop slightly: check the final one
        // before any pixel is drawn or encoded.
        try policy.checkSecureFields(baseline, crop: crop)
        try policy.checkSecureFields(revalidated, crop: crop)
        let output = try VisualImagePreparer.prepare(image: frame.image, pixels: pixels, crop: crop, purpose: request.purpose,
                                                     limits: limits, isCurrent: isCurrent)
        let preparationEnd = now()
        try checkCurrent()

        let digest = PreparedProviderRequest.digest(of: output.data)
        let transform = VisualGuidanceTransform(
            sessionID: target.sessionID, targetID: target.targetID, windowNumber: target.windowNumber, processID: target.processID,
            geometryRevision: target.geometryRevision, windowFrame: target.frame, crop: output.crop,
            imageWidth: output.width, imageHeight: output.height, imageDigest: digest)
        var metrics = VisualPreparationMetrics()
        metrics.capture = captureEnd >= captureStart ? captureEnd - captureStart : 0
        metrics.preparation = preparationEnd >= preparationStart ? preparationEnd - preparationStart : 0
        metrics.sourcePixelWidth = frame.image.width
        metrics.sourcePixelHeight = frame.image.height
        metrics.encodeAttempts = output.attempts
        metrics.encodedBytes = output.data.count
        return PreparedVisualImage(
            image: ApprovedImage(data: output.data, format: output.format, pixelWidth: output.width, pixelHeight: output.height),
            digest: digest, transform: transform, purpose: request.purpose, residualRisks: risks, metrics: metrics)
    }
}
