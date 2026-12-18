import CoreGraphics
import Foundation

// The services a `CommandSession` drives. Each has one production
// implementation in SwoopKit; tests substitute fakes with no permissions,
// capture, native input or network.

/// Scoped Accessibility for the selected window: evidence and the single
/// native dispatch. ``AccessibilityService`` is the production conformance.
public protocol CommandAccessibility: Sendable {
    /// The Accessibility and takeover capability rows, measured now. Never prompts.
    func capabilityReport(geometry: AccessibilityGeometry, takeover: InputObservationStatus) async -> AccessibilityCapabilityReport
    func beginScope(for descriptor: WindowDescriptor, geometryRevision: UInt64) async -> Result<AccessibilityScope, AccessibilityFailure>
    func updateGeometry(_ geometry: AccessibilityGeometry) async -> Result<AccessibilityScope, AccessibilityFailure>
    func endScope() async
    func snapshot(generation: UInt64, geometry: AccessibilityGeometry) async -> Result<AccessibilitySnapshot, AccessibilityFailure>
    func facts(for elementID: UInt64, content: AccessibilityFactsContent, geometry: AccessibilityGeometry,
               purpose: AccessibilityFactsPurpose) async -> Result<AccessibilityFacts, AccessibilityFailure>
    /// Performs one authorized primitive after a final ``DispatchGate`` check, or refuses without effect.
    func perform(_ request: NativeDispatchRequest) async -> NativeDispatchReport
}

extension AccessibilityService: CommandAccessibility {}

/// Monotonic engine time in nanoseconds. Never decreases.
public protocol CommandClock: Sendable {
    func now() -> UInt64
    /// Returns at or after `deadline` (engine time), or throws when cancelled.
    func sleep(until deadline: UInt64) async throws
}

/// The production clock: continuous time (it keeps counting while the Mac
/// sleeps, so idle and approval expiry are honored after wake), measured from
/// the clock's creation.
public struct SystemCommandClock: CommandClock {
    private let origin: ContinuousClock.Instant

    public init() { origin = ContinuousClock.now }

    public func now() -> UInt64 {
        let elapsed = ContinuousClock.now - origin
        let (seconds, attoseconds) = elapsed.components
        guard seconds >= 0 else { return 0 }
        return UInt64(seconds) &* 1_000_000_000 &+ UInt64(attoseconds / 1_000_000_000)
    }

    public func sleep(until deadline: UInt64) async throws {
        let target = origin + .nanoseconds(Int64(clamping: deadline))
        try await Task.sleep(until: target, clock: .continuous)
    }
}

/// The remote-assistance transport the session uses for `PREPARE_PAYLOAD`
/// and `TRANSMIT`. ``ProviderCoordinator`` is the production conformance; it
/// adds its own consent, generation and payload-digest checks. The command
/// engine remains the only policy: a proposal returned here is validated and
/// gated by the core before anything happens.
///
/// The session calls it from one serial queue, so its own calls never
/// overtake each other; other callers (credential invalidation) may still
/// change the generation at any time, which is why consent is granted only
/// through the atomic, generation-checked variant.
public protocol CommandRemoteAssistant: Sendable {
    /// The current generation. Any selection, scope or consent change and any
    /// cancellation advances it.
    var generation: ProviderGeneration { get async }
    @discardableResult
    func select(_ connection: ProviderConnection?, _ selection: ModelSelection?) async -> ProviderGeneration
    /// Grants consent only if the selection still binds `expectedSelection`
    /// and the generation is still `expectedGeneration`; otherwise throws
    /// `.superseded` and changes nothing.
    func grantConsent(targetToken: String, allowsImages: Bool, expectedSelection: ModelSelection,
                      expectedGeneration: ProviderGeneration) async throws(ProviderFailure)
    func revokeConsent() async
    @discardableResult
    func cancelActiveWork() async -> ProviderGeneration
    @discardableResult
    func endScope() async -> ProviderGeneration
    func prepare(_ draft: ProviderRequestDraft, targetToken: String) async throws(ProviderFailure) -> PreparedProviderRequest
    func discardPrepared(_ prepared: PreparedProviderRequest) async
    /// Sends `prepared` once. `admission` is asked synchronously at every
    /// send boundary up to the HTTP stack (see
    /// ``ProviderCoordinator/submit(_:approval:admission:)``); a wrapper must
    /// pass it on unchanged.
    func submit(_ prepared: PreparedProviderRequest, approval: PreviewApproval?,
                admission: ProviderSendAdmission?) async -> ProviderSubmissionResult
}

extension ProviderCoordinator: CommandRemoteAssistant {}

/// One window image approved for a payload, with the geometry it was captured at.
public struct CommandPayloadImage: Sendable, Equatable {
    public var image: ApprovedImage
    public var geometryRevision: UInt64

    public init(image: ApprovedImage, geometryRevision: UInt64) {
        self.image = image
        self.geometryRevision = geometryRevision
    }
}

/// Supplies at most one scoped window image when the engine sets
/// `INCLUDE_IMAGE`. Wired by the image pipeline; without one, payloads are
/// text-only and visual guidance is explained as unavailable.
public protocol CommandImageSource: Sendable {
    /// Captures the selected window only, at `geometry`, for the
    /// `PREPARE_PAYLOAD` decision of engine generation `generation`. Nil when
    /// no image can be produced safely (sensitive content, capture
    /// unavailable) or that generation is no longer current. Implementations
    /// bind every check to `generation` and never read a newer one, so work
    /// that was superseded before it ran can never capture for the new request.
    func payloadImage(geometry: AccessibilityGeometry, generation: UInt64) async -> CommandPayloadImage?
}
