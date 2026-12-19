import CoreGraphics
import Foundation
import os
@testable import SwoopKit

/// Synthetic images and a scripted frame source. Nothing here captures the
/// screen, reads a window list or needs a permission.
enum SyntheticImages {
    struct RGB: Equatable { var r: UInt8, g: UInt8, b: UInt8 }

    static let red = RGB(r: 255, g: 0, b: 0)
    static let green = RGB(r: 0, g: 255, b: 0)
    static let blue = RGB(r: 0, g: 0, b: 255)
    static let yellow = RGB(r: 255, g: 255, b: 0)
    static let black = RGB(r: 0, g: 0, b: 0)

    /// Quadrants, top-left origin: red, green / blue, yellow. `border` pixels
    /// of black surround the content (a letterbox).
    static func quadrants(width: Int, height: Int, border: (x: Int, y: Int) = (0, 0)) -> CGImage {
        image(width: width, height: height) { x, y in
            let cx = x - border.x, cy = y - border.y
            let cw = width - 2 * border.x, ch = height - 2 * border.y
            guard cx >= 0, cy >= 0, cx < cw, cy < ch else { return black }
            switch (cx < cw / 2, cy < ch / 2) {
            case (true, true): return red
            case (false, true): return green
            case (true, false): return blue
            case (false, false): return yellow
            }
        }
    }

    /// Deterministic noise that compresses badly.
    static func noise(width: Int, height: Int) -> CGImage {
        var state: UInt64 = 0x9E37_79B9_7F4A_7C15
        return image(width: width, height: height) { _, _ in
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return RGB(r: UInt8(truncatingIfNeeded: state >> 24), g: UInt8(truncatingIfNeeded: state >> 32), b: UInt8(truncatingIfNeeded: state >> 40))
        }
    }

    static func image(width: Int, height: Int, color: (Int, Int) -> RGB) -> CGImage {
        var bytes = [UInt8](repeating: 255, count: width * height * 4)
        for y in 0..<height {
            for x in 0..<width {
                let c = color(x, y), i = (y * width + x) * 4
                bytes[i] = c.r; bytes[i + 1] = c.g; bytes[i + 2] = c.b
            }
        }
        let provider = CGDataProvider(data: Data(bytes) as CFData)!
        return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
                       space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
                       provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)!
    }

    /// The color at a pixel (top-left origin), rendered in sRGB.
    static func pixel(_ image: CGImage, x: Int, y: Int) -> RGB {
        var bytes = [UInt8](repeating: 0, count: 4)
        let context = CGContext(data: &bytes, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                                space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        // Place the wanted pixel at the context's single pixel (context y grows upward).
        context.draw(image, in: CGRect(x: -x, y: -(image.height - 1 - y), width: image.width, height: image.height))
        return RGB(r: bytes[0], g: bytes[1], b: bytes[2])
    }

    static func isClose(_ a: RGB, _ b: RGB, tolerance: Int = 24) -> Bool {
        abs(Int(a.r) - Int(b.r)) <= tolerance && abs(Int(a.g) - Int(b.g)) <= tolerance && abs(Int(a.b) - Int(b.b)) <= tolerance
    }
}

/// A window and the image a capture of it would produce.
enum VisualFixture {
    static let ownPID: pid_t = 42
    static let pid: pid_t = 700
    static let bundle = "dev.example.editor"
    /// A window on a display left of the primary one, at Retina scale.
    static let frame = CGRect(x: -1200, y: 80, width: 800, height: 500)

    static func target(revision: UInt64 = 3, frame: CGRect = frame) -> VisualTarget {
        VisualTarget(sessionID: 11, targetID: 5, windowNumber: 9001, processID: pid, frame: frame, geometryRevision: revision)
    }

    static func identity(frame: CGRect = frame, pid: pid_t = pid, bundle: String? = bundle, layer: Int = 0, onScreen: Bool = true) -> VisualWindowIdentity {
        VisualWindowIdentity(windowNumber: 9001, processID: pid, bundleIdentifier: bundle, frame: frame, layer: layer, isOnScreen: onScreen)
    }

    static func element(id: UInt64, bounds: CGRect, secure: Bool = false, visible: Bool = true) -> AccessibilityElement {
        AccessibilityElement(id: id, parentID: 0, role: .textField, actions: secure ? [.focus] : [.focus, .insertText], isEnabled: true,
                             isVisible: visible, isSecure: secure, bounds: bounds, label: secure ? nil : "Search")
    }

    static let generation: UInt64 = 1

    static func scope(id: UInt64 = 1, windowNumber: CGWindowID = 9001, pid: pid_t = pid, revision: UInt64 = 3,
                      frame: CGRect = frame) -> VisualSemanticScope {
        VisualSemanticScope(scopeID: id, windowNumber: windowNumber, processID: pid,
                            geometry: AccessibilityGeometry(revision: revision, frame: frame))
    }

    /// Evidence for the default target. `focus` defaults to outside the
    /// window, which is readable and never names an element.
    static func snapshot(revision: UInt64 = 3, elements: [AccessibilityElement] = [], focus: AccessibilityFocus = .outsideScope(99),
                         incompleteness: AccessibilityIncompleteness = [], sequence: UInt64 = 1, generation: UInt64 = generation,
                         scopeID: UInt64 = 1, scope: VisualSemanticScope = scope()) -> VisualSemanticEvidence {
        .snapshot(AccessibilitySnapshot(scopeID: scopeID, generation: generation, observationSequence: sequence, geometryRevision: revision,
                                        focus: focus, incompleteness: incompleteness, elements: elements), scope: scope)
    }

    /// The post-capture snapshot a well-behaved revalidation returns: a new read of the same scope.
    static func fresh(elements: [AccessibilityElement] = [], focus: AccessibilityFocus = .outsideScope(99)) -> VisualSemanticEvidence {
        snapshot(elements: elements, focus: focus, sequence: 2)
    }

    static func request(purpose: VisualPurpose = .overview, region: CGRect? = nil, target: VisualTarget = target(),
                        generation: UInt64 = generation, semantics: VisualSemanticEvidence = snapshot(), imagesAllowed: Bool = true,
                        capability: CapabilityStatus = .available) -> VisualAcquisitionRequest {
        VisualAcquisitionRequest(target: target, generation: generation, purpose: purpose, region: region, semantics: semantics,
                                 imagesAllowed: imagesAllowed, captureCapability: capability)
    }

    /// What a 2x capture of `frame` limited to `maxLongEdge` returns.
    static func frameImage(maxLongEdge: UInt32) -> CapturedWindowImage {
        let size = try! CoreEngine.recommendedCaptureSize(windowSize: frame.size, scale: 2, maxLongEdge: maxLongEdge)
        let image = SyntheticImages.quadrants(width: Int(size.width), height: Int(size.height))
        return CapturedWindowImage(image: image, configuredWidth: Int(size.width), configuredHeight: Int(size.height),
                                   status: .complete, contentRect: PixelRect(x: 0, y: 0, width: size.width, height: size.height))
    }
}

/// Scripted ``VisualFrameSource``. Identities are returned in order (the last
/// one repeats). A capture models the production order: window enumeration
/// (`onEnumerate` runs there), the pre-screenshot check, then the screenshot
/// (`onCapture` runs inside it, before it returns).
final class ScriptedVisualSource: VisualFrameSource, @unchecked Sendable {
    struct State {
        var identities: [VisualWindowIdentity?] = [VisualFixture.identity()]
        var identityCalls = 0
        var secureInput = false
        var secureInputAfterCapture: Bool?
        var permission = true
        /// Calls to `capture`, whether or not a screenshot started.
        var captureCalls = 0
        /// Screenshots started, by long edge.
        var captures: [UInt32] = []
        /// What each `capture` call was asked to match.
        var requestedFrames: [CGRect] = []
        var tolerances: [CGFloat] = []
        var result: Result<CapturedWindowImage, VisualGuidanceFailure>?
    }

    let state = OSAllocatedUnfairLock(uncheckedState: State())
    let onEnumerate: @Sendable () async -> Void
    let onCapture: @Sendable () async -> Void

    init(onEnumerate: @escaping @Sendable () async -> Void = {}, onCapture: @escaping @Sendable () async -> Void = {}) {
        self.onEnumerate = onEnumerate
        self.onCapture = onCapture
    }

    /// Screenshots started.
    var captureCount: Int { state.withLockUnchecked { $0.captures.count } }
    var captureCalls: Int { state.withLockUnchecked { $0.captureCalls } }

    func identity(of windowNumber: CGWindowID) async -> VisualWindowIdentity? {
        state.withLockUnchecked { state in
            defer { state.identityCalls += 1 }
            guard let last = state.identities.last else { return nil }
            let identity = state.identityCalls < state.identities.count ? state.identities[state.identityCalls] : last
            return identity?.windowNumber == windowNumber ? identity : nil
        }
    }

    func isSecureEventInputEnabled() -> Bool {
        state.withLockUnchecked { state in
            if !state.captures.isEmpty, let after = state.secureInputAfterCapture { return after }
            return state.secureInput
        }
    }

    func hasScreenCapturePermission() -> Bool { state.withLockUnchecked { $0.permission } }

    func capture(_ identity: VisualWindowIdentity, maxLongEdge: UInt32, tolerance: CGFloat,
                 beforeScreenshot: @escaping VisualPreScreenshotCheck) async throws(VisualGuidanceFailure) -> CapturedWindowImage {
        state.withLockUnchecked {
            $0.captureCalls += 1
            $0.requestedFrames.append(identity.frame)
            $0.tolerances.append(tolerance)
        }
        try beforeScreenshot()
        await onEnumerate()
        try beforeScreenshot()
        state.withLockUnchecked { $0.captures.append(maxLongEdge) }
        await onCapture()
        let result = state.withLockUnchecked { $0.result } ?? .success(VisualFixture.frameImage(maxLongEdge: maxLongEdge))
        return try result.get()
    }
}

/// Counts revalidations and records how many screenshots had started when each ran.
final class ScriptedRevalidation: @unchecked Sendable {
    private let lock = OSAllocatedUnfairLock(initialState: [Int]())
    private let source: ScriptedVisualSource
    private let evidence: @Sendable () -> VisualSemanticEvidence

    init(source: ScriptedVisualSource, evidence: @escaping @Sendable () -> VisualSemanticEvidence = { VisualFixture.fresh() }) {
        self.source = source
        self.evidence = evidence
    }

    /// Screenshots started at each call.
    var calls: [Int] { lock.withLock { $0 } }

    var closure: VisualSemanticRevalidation {
        { [self] in
            let started = source.captureCount
            lock.withLock { $0.append(started) }
            return evidence()
        }
    }
}

/// A flag a test flips to end the "generation".
final class CurrentFlag: @unchecked Sendable {
    private let lock = OSAllocatedUnfairLock(initialState: true)
    var value: Bool { lock.withLock { $0 } }
    func invalidate() { lock.withLock { $0 = false } }
}
