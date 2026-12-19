import CoreGraphics
import Foundation
import os
import SwoopKit

// Block remote observation of password
// managers, authentication dialogs, secure input or user-excluded
// applications; never retrieve secure field values. The default exclusions
// are ``VisualPrivacyPolicy/defaultExcludedBundleIdentifiers``; the user adds
// more in Settings. These wrappers apply the rules to every remote path (text
// metadata, consent and images) and to local field reads and typing. Local
// Guide keeps working: highlights use labels and bounds that never leave the Mac.

/// Why remote observation (or, for an excluded target, a field read or typing) is refused.
enum SessionPrivacyRefusal: Equatable, Sendable {
    /// The target's bundle identifier is unknown, so exclusions cannot be checked.
    case unidentifiedApplication
    /// A default (password manager, system authentication) or user exclusion.
    case excludedApplication
    /// A process holds Secure Event Input: a password is being typed somewhere.
    case secureInput
    /// The window shows a secure (password) field, for example a sign-in sheet.
    case secureField
    /// No Accessibility evidence of this window has been checked yet.
    case unchecked

    var message: String {
        switch self {
        case .unidentifiedApplication:
            "Swoop couldn't identify this app, so remote help is off for it. Local guidance still works."
        case .excludedApplication:
            "This app is excluded, so Swoop never sends anything about it and never reads or types into its fields. Local guidance still works."
        case .secureInput:
            "A password is being entered, so nothing was sent. Local guidance still works."
        case .secureField:
            "This window shows a password field, so nothing was sent. Local guidance still works."
        case .unchecked:
            "Swoop couldn't check this window for password fields, so nothing was sent."
        }
    }

    /// Refusals tied to the target's identity: they also block local field reads and typing.
    var blocksTarget: Bool { self == .unidentifiedApplication || self == .excludedApplication }
}

/// Bundle identifier validation for user exclusions. Only identifiers are
/// stored; app names and paths are never persisted.
enum ExcludedApplicationIdentifier {
    static let maximumLength = 255

    /// The trimmed identifier, or nil if it is not a plausible bundle identifier.
    static func normalized(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.utf8.count <= maximumLength, !trimmed.hasPrefix("."), !trimmed.hasSuffix("."),
              trimmed.unicodeScalars.allSatisfy({ $0.isASCII && (CharacterSet.alphanumerics.contains($0) || "-._".unicodeScalars.contains($0)) })
        else { return nil }
        return trimmed
    }

    /// Case-insensitive membership, as ``VisualPrivacyPolicy`` compares.
    static func contains(_ identifiers: some Sequence<String>, _ identifier: String) -> Bool {
        let lowered = identifier.lowercased()
        return identifiers.contains { $0.lowercased() == lowered }
    }
}

/// The privacy state of one session, shared by its wrappers across threads.
/// The target's bundle identifier is resolved once, when the session is
/// created, from its process; an unknown identifier refuses all remote work.
final class SessionPrivacyGuard: Sendable {
    private struct State {
        var policy: VisualPrivacyPolicy
        /// The latest Accessibility evidence of the scope was checked.
        var observed = false
        /// That evidence listed a secure field, or a focused element is secure.
        var secureFieldSeen = false
    }

    let targetBundleIdentifier: String?
    private let secureInputActive: @Sendable () -> Bool
    private let state: OSAllocatedUnfairLock<State>
    private let refusalHandler = OSAllocatedUnfairLock<(@Sendable (SessionPrivacyRefusal) -> Void)?>(initialState: nil)

    /// - Parameters:
    ///   - targetBundleIdentifier: The target process's bundle identifier, nil when unknown.
    ///   - userExclusions: Bundle identifiers the user excluded in Settings.
    ///   - secureInputActive: `IsSecureEventInputEnabled`, injected for tests.
    init(targetBundleIdentifier: String?, userExclusions: Set<String>, secureInputActive: @escaping @Sendable () -> Bool) {
        let identifier = targetBundleIdentifier.flatMap(ExcludedApplicationIdentifier.normalized)
        self.targetBundleIdentifier = identifier
        self.secureInputActive = secureInputActive
        state = OSAllocatedUnfairLock(initialState: State(policy: VisualPrivacyPolicy(userExcludedBundleIdentifiers: userExclusions)))
    }

    /// Default plus user exclusions, as now.
    var policy: VisualPrivacyPolicy { state.withLock { $0.policy } }

    /// Called (on any thread) when a remote step is refused, so the panel can explain.
    func onRefusal(_ handler: (@Sendable (SessionPrivacyRefusal) -> Void)?) {
        refusalHandler.withLock { $0 = handler }
    }

    /// Unidentified or excluded target, under the current exclusions.
    var targetRefusal: SessionPrivacyRefusal? {
        state.withLock { Self.identityRefusal(targetBundleIdentifier, policy: $0.policy) }
    }

    /// Why nothing may be observed remotely right now, or nil. Checks the
    /// target, Secure Event Input and the latest Accessibility evidence.
    var remoteRefusal: SessionPrivacyRefusal? {
        let current = state.withLock { $0 }
        if let refusal = Self.identityRefusal(targetBundleIdentifier, policy: current.policy) { return refusal }
        if secureInputActive() { return .secureInput }
        // Even a partial scan can establish that a password field is present.
        if current.secureFieldSeen { return .secureField }
        return current.observed ? nil : .unchecked
    }

    /// Replaces the user exclusions atomically: every later check sees them.
    /// Returns the target refusal under the new exclusions.
    @discardableResult
    func updateUserExclusions(_ identifiers: Set<String>) -> SessionPrivacyRefusal? {
        state.withLock { state in
            state.policy = VisualPrivacyPolicy(userExcludedBundleIdentifiers: identifiers, secureFieldMargin: state.policy.secureFieldMargin)
            return Self.identityRefusal(targetBundleIdentifier, policy: state.policy)
        }
    }

    /// Records the newest snapshot of the scoped window.
    func observe(_ snapshot: AccessibilitySnapshot) {
        let secure = snapshot.elements.contains(where: \.isSecure)
        state.withLock {
            $0.observed = snapshot.isComplete
            $0.secureFieldSeen = secure
        }
    }

    /// A focused secure element seen in facts also counts, until the next snapshot.
    func observe(_ facts: AccessibilityFacts) {
        guard facts.isSecure, case .element(let focused) = facts.focus, focused == facts.elementID else { return }
        state.withLock { $0.secureFieldSeen = true }
    }

    /// A new or ended scope: earlier evidence no longer applies.
    func resetObservations() {
        state.withLock {
            $0.observed = false
            $0.secureFieldSeen = false
        }
    }

    /// Reports `refusal` and returns it.
    @discardableResult
    func report(_ refusal: SessionPrivacyRefusal) -> SessionPrivacyRefusal {
        refusalHandler.withLock { $0 }?(refusal)
        return refusal
    }

    static func identityRefusal(_ identifier: String?, policy: VisualPrivacyPolicy) -> SessionPrivacyRefusal? {
        guard let identifier else { return .unidentifiedApplication }
        return ExcludedApplicationIdentifier.contains(policy.excludedBundleIdentifiers, identifier) ? .excludedApplication : nil
    }
}

// MARK: Remote help

/// Wraps the remote assistant so nothing about an excluded, unidentified or
/// password-showing target is consented to, prepared or sent. Checked again
/// immediately before the bytes are handed over. Adds no other policy.
final class SessionPrivacyAssistant: CommandRemoteAssistant {
    private let base: any CommandRemoteAssistant
    private let privacy: SessionPrivacyGuard

    init(_ base: any CommandRemoteAssistant, privacy: SessionPrivacyGuard) {
        self.base = base
        self.privacy = privacy
    }

    var generation: ProviderGeneration { get async { await base.generation } }

    @discardableResult
    func select(_ connection: ProviderConnection?, _ selection: ModelSelection?) async -> ProviderGeneration {
        await base.select(connection, selection)
    }

    func grantConsent(targetToken: String, allowsImages: Bool, expectedSelection: ModelSelection,
                      expectedGeneration: ProviderGeneration) async throws(ProviderFailure) {
        if let refusal = privacy.targetRefusal {
            privacy.report(refusal)
            throw .blockedForPrivacy
        }
        try await base.grantConsent(targetToken: targetToken, allowsImages: allowsImages, expectedSelection: expectedSelection,
                                    expectedGeneration: expectedGeneration)
    }

    func revokeConsent() async { await base.revokeConsent() }

    @discardableResult
    func cancelActiveWork() async -> ProviderGeneration { await base.cancelActiveWork() }

    @discardableResult
    func endScope() async -> ProviderGeneration { await base.endScope() }

    func prepare(_ draft: ProviderRequestDraft, targetToken: String) async throws(ProviderFailure) -> PreparedProviderRequest {
        if let refusal = privacy.remoteRefusal {
            privacy.report(refusal)
            throw .blockedForPrivacy
        }
        return try await base.prepare(draft, targetToken: targetToken)
    }

    func discardPrepared(_ prepared: PreparedProviderRequest) async {
        await base.discardPrepared(prepared)
    }

    func submit(_ prepared: PreparedProviderRequest, approval: PreviewApproval?,
                admission: ProviderSendAdmission?) async -> ProviderSubmissionResult {
        if let refusal = privacy.remoteRefusal {
            privacy.report(refusal)
            await discardPrepared(prepared)
            return ProviderSubmissionResult(requestID: prepared.request.id, generation: prepared.request.generation,
                                            result: .failure(.blockedForPrivacy), timing: ProviderTiming())
        }
        return await base.submit(prepared, approval: approval, admission: admission)
    }
}

/// Withholds every payload image the privacy guard refuses, before and after
/// the capture, and says why on `ledger`. ``VisualGuidanceAcquirer`` still
/// applies its own checks.
final class SessionPrivacyImageSource: CommandImageSource {
    private let base: any CommandImageSource
    private let privacy: SessionPrivacyGuard
    private let ledger: PayloadImageLedger?

    init(_ base: any CommandImageSource, privacy: SessionPrivacyGuard, ledger: PayloadImageLedger? = nil) {
        self.base = base
        self.privacy = privacy
        self.ledger = ledger
    }

    func payloadImage(geometry: AccessibilityGeometry, generation: UInt64) async -> CommandPayloadImage? {
        if let refusal = privacy.remoteRefusal {
            withhold(refusal, generation: generation)
            return nil
        }
        let image = await base.payloadImage(geometry: geometry, generation: generation)
        if let refusal = privacy.remoteRefusal {
            withhold(refusal, generation: generation)
            return nil
        }
        return image
    }

    private func withhold(_ refusal: SessionPrivacyRefusal, generation: UInt64) {
        privacy.report(refusal)
        ledger?.withhold(.privacy(refusal), generation: generation)
    }
}

// MARK: Local Accessibility

/// Records what the scoped window shows for the remote checks and, for an
/// excluded or unidentified target, never reads field values or selections
/// and never types: such fields are reported as secure, so the engine refuses
/// insertion exactly as it does for a password field. Focus, scrolling, menus
/// and highlights are unaffected.
final class SessionPrivacyAccessibility: CommandAccessibility {
    private let base: any CommandAccessibility
    private let privacy: SessionPrivacyGuard

    init(_ base: any CommandAccessibility, privacy: SessionPrivacyGuard) {
        self.base = base
        self.privacy = privacy
    }

    func capabilityReport(geometry: AccessibilityGeometry, takeover: InputObservationStatus) async -> AccessibilityCapabilityReport {
        await base.capabilityReport(geometry: geometry, takeover: takeover)
    }

    func beginScope(for descriptor: WindowDescriptor, geometryRevision: UInt64) async -> Result<AccessibilityScope, AccessibilityFailure> {
        privacy.resetObservations()
        return await base.beginScope(for: descriptor, geometryRevision: geometryRevision)
    }

    func updateGeometry(_ geometry: AccessibilityGeometry) async -> Result<AccessibilityScope, AccessibilityFailure> {
        privacy.resetObservations()
        return await base.updateGeometry(geometry)
    }

    func endScope() async {
        privacy.resetObservations()
        await base.endScope()
    }

    func snapshot(generation: UInt64, geometry: AccessibilityGeometry) async -> Result<AccessibilitySnapshot, AccessibilityFailure> {
        privacy.resetObservations()
        let result = await base.snapshot(generation: generation, geometry: geometry)
        if case .success(let snapshot) = result { privacy.observe(snapshot) }
        return result
    }

    static let textContent: AccessibilityFactsContent = [.value, .selection]

    func facts(for elementID: UInt64, content: AccessibilityFactsContent, geometry: AccessibilityGeometry,
               purpose: AccessibilityFactsPurpose) async -> Result<AccessibilityFacts, AccessibilityFailure> {
        let blocked = privacy.targetRefusal?.blocksTarget == true && !content.isDisjoint(with: Self.textContent)
        let result = await base.facts(for: elementID, content: blocked ? content.subtracting(Self.textContent) : content, geometry: geometry, purpose: purpose)
        guard case .success(var facts) = result else { return result }
        if blocked {
            facts.isSecure = true
            facts.value = nil
            facts.selection = nil
        }
        privacy.observe(facts)
        return .success(facts)
    }

    func perform(_ request: NativeDispatchRequest) async -> NativeDispatchReport {
        let touchesText: Bool
        switch request.primitive {
        case .insertText, .confirmField: touchesText = true
        case .focus, .scroll, .openMenu, .press: touchesText = false
        }
        guard touchesText, privacy.targetRefusal?.blocksTarget == true else {
            return await base.perform(request)
        }
        // A submission is refused exactly like an insertion, before the
        // service reads the field's value.
        // Defense in depth (the engine already refused, the facts were secure):
        // an empty literal is refused by the service before it reads anything,
        // and secure authorized facts are refused by its preconditions.
        var refused = request
        refused.primitive = .insertText("")
        refused.authorized.isSecure = true
        refused.authorized.value = nil
        refused.authorized.selection = nil
        return await base.perform(refused)
    }
}
