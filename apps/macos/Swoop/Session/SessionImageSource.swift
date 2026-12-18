import CoreGraphics
import Foundation
import os
import SwoopKit

/// Supplies the one scoped window image a payload may carry, through the
/// visual guidance pipeline (``VisualGuidanceAcquirer``): fresh Accessibility
/// evidence for the secure-field check, the window's identity before and after
/// one ScreenCaptureKit capture of that window only, then crop, scale and
/// encode. Any doubt withholds the image and the request stays text-only.
///
/// ``CommandSession`` calls it only when the engine sets `INCLUDE_IMAGE`,
/// which requires image consent for this session, and the engine then asks
/// the user to approve the exact payload before anything is sent.
final class SessionImageSource: CommandImageSource, Sendable {
    private let acquirer: @Sendable () -> VisualGuidanceAcquirer
    private let accessibility: ScopeRecordingAccessibility
    private let gate: DispatchGate
    private let target: WindowDescriptor
    private let captureAllowed: @Sendable () -> Bool
    private let ledger: PayloadImageLedger
    private let sessionID: UInt64

    /// - Parameters:
    ///   - acquirer: Makes the acquirer for one capture, under the privacy
    ///     policy as it is then: an exclusion added or removed in Settings
    ///     applies to the next image.
    ///   - accessibility: The session's Accessibility, which records the
    ///     current scope so evidence is bound to it.
    ///   - captureAllowed: Screen Recording, read without prompting.
    ///   - ledger: Drives the panel's capture indicator.
    ///   - sessionID: Unique per app session; binds the image's transform.
    init(acquirer: @escaping @Sendable () -> VisualGuidanceAcquirer, accessibility: ScopeRecordingAccessibility, gate: DispatchGate,
         target: WindowDescriptor, sessionID: UInt64, ledger: PayloadImageLedger, captureAllowed: @escaping @Sendable () -> Bool) {
        self.sessionID = sessionID
        self.acquirer = acquirer
        self.accessibility = accessibility
        self.gate = gate
        self.target = target
        self.ledger = ledger
        self.captureAllowed = captureAllowed
    }

    func payloadImage(geometry: AccessibilityGeometry, generation: UInt64) async -> CommandPayloadImage? {
        let gate = gate
        let accessibility = accessibility
        // Every check is bound to the generation the engine decided in, never
        // to whatever the gate holds after the hop here: a request that was
        // superseded, stopped or taken over before this ran captures nothing.
        @Sendable func isCurrent() -> Bool {
            let state = gate.state
            return state.generation == generation && state.cancellation == nil && !state.isEnded
        }
        guard isCurrent() else { return nil }
        /// A new bounded enumeration of the scoped window, bound to the scope
        /// the session holds now. No scope or no snapshot withholds the image;
        /// an incomplete, stale or secure one is refused by the acquirer.
        @Sendable func evidence() async -> VisualSemanticEvidence {
            guard let scope = accessibility.currentScope, scope.geometry.revision == geometry.revision,
                  scope.windowNumber == target.windowNumber, scope.processID == target.processID,
                  case .success(let snapshot) = await accessibility.snapshot(generation: generation, geometry: geometry)
            else { return .unavailable }
            return .snapshot(snapshot, scope: VisualSemanticScope(scope))
        }
        let target = target
        let semantics = await evidence()
        guard isCurrent() else { return nil }
        let request = VisualAcquisitionRequest(
            target: VisualTarget(sessionID: sessionID, targetID: UInt64(target.windowNumber), windowNumber: target.windowNumber,
                                 processID: target.processID, frame: geometry.frame, geometryRevision: geometry.revision),
            generation: generation, purpose: .overview, semantics: semantics, imagesAllowed: true,
            captureCapability: captureAllowed() ? .available : .permissionRequired)
        ledger.setCapturing(true)
        defer { ledger.setCapturing(false) }
        do throws(VisualGuidanceFailure) {
            let prepared = try await acquirer().acquire(request, revalidate: evidence, isCurrent: isCurrent)
            // The session maps model rectangles assuming the image shows the
            // whole window at this geometry. Anything else is withheld.
            guard Self.showsWholeWindow(prepared.transform, geometry: geometry) else {
                ledger.withhold(.windowChanged, generation: generation)
                return nil
            }
            guard isCurrent() else { return nil }
            return CommandPayloadImage(image: prepared.image, geometryRevision: geometry.revision)
        } catch {
            if let reason = PayloadImageWithholding(error) { ledger.withhold(reason, generation: generation) }
            return nil
        }
    }
}

/// Why no window image was taken (or it was discarded) for a payload, in
/// words the panel shows instead of a generic capture message. A request
/// that was superseded or stopped is not one: nothing is reported for it.
enum PayloadImageWithholding: Equatable, Sendable {
    /// Screen Recording is not granted.
    case screenRecordingRequired
    /// No complete, current Accessibility snapshot of this window, so password
    /// fields can't be ruled out.
    case accessibilityEvidence
    /// Exclusions, secure input or a visible password field.
    case privacy(SessionPrivacyRefusal)
    /// The window moved, changed or closed while it was looked at.
    case windowChanged
    /// Capture or encoding failed, or the window can't be captured.
    case unavailable

    /// Nil when the request was cancelled or superseded.
    init?(_ failure: VisualGuidanceFailure) {
        switch failure {
        case .cancelled: return nil
        case .permissionRequired: self = .screenRecordingRequired
        case .captureUnavailable(let status):
            self = status == .permissionRequired || status == .denied ? .screenRecordingRequired : .unavailable
        case .semanticsUnavailable, .semanticsIncomplete, .semanticsStale: self = .accessibilityEvidence
        case .secureContentVisible: self = .privacy(.secureField)
        case .secureInputActive: self = .privacy(.secureInput)
        case .excludedApplication: self = .privacy(.excludedApplication)
        case .unidentifiedApplication: self = .privacy(.unidentifiedApplication)
        case .targetGone, .targetChanged, .geometryChanged, .invalidFrame: self = .windowChanged
        default: self = .unavailable
        }
    }

    var message: String {
        switch self {
        case .screenRecordingRequired:
            "Screen Recording is off for Swoop, so no image of this window was taken and nothing was sent. Allow Screen Recording, then ask again."
        case .accessibilityEvidence:
            "Swoop couldn't read this whole window with Accessibility, so it can't rule out password fields. No image was taken and nothing was sent."
        case .privacy(let refusal):
            refusal == .unchecked
                ? "Swoop couldn't check this window for password fields, so no image was taken and nothing was sent."
                : refusal.message
        case .windowChanged:
            "The window changed while Swoop looked at it, so no image was kept and nothing was sent. Ask again."
        case .unavailable:
            "Swoop couldn't capture this window, so no image was taken and nothing was sent."
        }
    }

    /// For a model step that asked for an image under the window images
    /// opt-in: no payload is sent if the image is unavailable.
    var goalStepMessage: String {
        let reason = switch self {
        case .screenRecordingRequired: "Screen Recording is off for Swoop"
        case .accessibilityEvidence: "Swoop couldn't read this whole window to rule out password fields"
        case .privacy(.secureField): "this window shows a password field"
        case .privacy(.secureInput): "a password is being entered"
        case .privacy(.excludedApplication): "this app is excluded"
        case .privacy(.unidentifiedApplication): "Swoop couldn't identify this app"
        case .privacy(.unchecked): "Swoop couldn't check this window for password fields"
        case .windowChanged: "the window changed while Swoop looked at it"
        case .unavailable: "Swoop couldn't capture this window"
        }
        return "Nothing was sent for this step because \(reason)."
    }

    /// Turning on window images for model goals was refused.
    var goalImagesMessage: String {
        switch self {
        case .screenRecordingRequired:
            "Window images need Screen Recording for Swoop. Allow it, then turn images on again. Nothing was captured or sent."
        default:
            goalStepMessage
        }
    }
}

extension SessionImageSource {
    /// The image covers the entire window (within a point) at exactly this
    /// geometry revision and frame.
    static func showsWholeWindow(_ transform: VisualGuidanceTransform, geometry: AccessibilityGeometry, tolerance: CGFloat = 1) -> Bool {
        let window = CGRect(origin: .zero, size: geometry.frame.size)
        func close(_ a: CGFloat, _ b: CGFloat) -> Bool { abs(a - b) <= tolerance }
        return transform.geometryRevision == geometry.revision
            && close(transform.windowFrame.minX, geometry.frame.minX) && close(transform.windowFrame.minY, geometry.frame.minY)
            && close(transform.windowFrame.width, geometry.frame.width) && close(transform.windowFrame.height, geometry.frame.height)
            && close(transform.crop.minX, window.minX) && close(transform.crop.minY, window.minY)
            && close(transform.crop.width, window.width) && close(transform.crop.height, window.height)
    }
}

/// Forwards to the session's Accessibility service and remembers what the
/// command session last learned from it: the scope it enumerates (from
/// `beginScope` and `updateGeometry`), so visual evidence is bound to that
/// exact scope, and the measured capability report, so the panel offers Act
/// from the same rows the engine received. Adds no policy.
final class ScopeRecordingAccessibility: CommandAccessibility, Sendable {
    private let base: any CommandAccessibility
    private let scope = OSAllocatedUnfairLock<AccessibilityScope?>(initialState: nil)
    private let report = OSAllocatedUnfairLock<AccessibilityCapabilityReport?>(initialState: nil)

    init(_ base: any CommandAccessibility) { self.base = base }

    /// The scope of the latest successful `beginScope` or `updateGeometry`.
    var currentScope: AccessibilityScope? { scope.withLock { $0 } }

    /// The latest report measured for the session (nil before the first).
    var latestReport: AccessibilityCapabilityReport? { report.withLock { $0 } }

    func capabilityReport(geometry: AccessibilityGeometry, takeover: InputObservationStatus) async -> AccessibilityCapabilityReport {
        let measured = await base.capabilityReport(geometry: geometry, takeover: takeover)
        report.withLock { $0 = measured }
        return measured
    }

    func beginScope(for descriptor: WindowDescriptor, geometryRevision: UInt64) async -> Result<AccessibilityScope, AccessibilityFailure> {
        let result = await base.beginScope(for: descriptor, geometryRevision: geometryRevision)
        scope.withLock { $0 = try? result.get() }
        return result
    }

    /// A failure that leaves the window in place (it moved again, AX lags the
    /// window server, a slow answer) keeps the last accepted scope; the
    /// session offers the frame again. Only a lost target or trust clears it.
    func updateGeometry(_ geometry: AccessibilityGeometry) async -> Result<AccessibilityScope, AccessibilityFailure> {
        let result = await base.updateGeometry(geometry)
        switch result {
        case .success(let accepted): scope.withLock { $0 = accepted }
        case .failure(let failure) where Self.endsScope(failure): scope.withLock { $0 = nil }
        case .failure: break
        }
        return result
    }

    static func endsScope(_ failure: AccessibilityFailure) -> Bool {
        switch failure {
        case .notTrusted, .noScope, .windowGone, .ownerChanged, .ownProcess, .scopeLost: true
        default: false
        }
    }

    func endScope() async {
        scope.withLock { $0 = nil }
        report.withLock { $0 = nil }
        await base.endScope()
    }

    func snapshot(generation: UInt64, geometry: AccessibilityGeometry) async -> Result<AccessibilitySnapshot, AccessibilityFailure> {
        await base.snapshot(generation: generation, geometry: geometry)
    }

    func facts(for elementID: UInt64, content: AccessibilityFactsContent, geometry: AccessibilityGeometry,
               purpose: AccessibilityFactsPurpose) async -> Result<AccessibilityFacts, AccessibilityFailure> {
        await base.facts(for: elementID, content: content, geometry: geometry, purpose: purpose)
    }

    func perform(_ request: NativeDispatchRequest) async -> NativeDispatchReport {
        await base.perform(request)
    }
}

/// Whether a one-shot window capture is running, shared between the image
/// source (any thread) and the panel's capture indicator (main actor), and
/// why the last image was withheld, for the session's explanation.
final class PayloadImageLedger: Sendable {
    /// One withheld image: why, and the engine generation it was requested in.
    struct Withheld: Equatable, Sendable {
        let reason: PayloadImageWithholding
        let generation: UInt64
    }

    private let capturing = OSAllocatedUnfairLock(initialState: false)
    /// Called on the main actor with the new state when a capture starts or stops.
    private let onChange: @MainActor @Sendable (Bool) -> Void
    private let withheldHandler = OSAllocatedUnfairLock<(@MainActor @Sendable (Withheld) -> Void)?>(initialState: nil)

    init(onChange: @escaping @MainActor @Sendable (Bool) -> Void = { _ in }) { self.onChange = onChange }

    var isCapturing: Bool { capturing.withLock { $0 } }

    func setCapturing(_ value: Bool) {
        capturing.withLock { $0 = value }
        let onChange = onChange
        Task { @MainActor in onChange(value) }
    }

    /// Receives every withheld image on the main actor (the session controller).
    func onWithheld(_ handler: (@MainActor @Sendable (Withheld) -> Void)?) {
        withheldHandler.withLock { $0 = handler }
    }

    /// Reports that no image is supplied for the payload of `generation`.
    func withhold(_ reason: PayloadImageWithholding, generation: UInt64) {
        guard let handler = withheldHandler.withLock({ $0 }) else { return }
        let withheld = Withheld(reason: reason, generation: generation)
        Task { @MainActor in handler(withheld) }
    }
}
