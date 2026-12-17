import Combine
import CoreGraphics
import Foundation
import os
import Testing
@testable import SwoopKit

// Secure field or excluded target: no field value read,
// typed effect or remote payload. Everything is synthetic: the fake window,
// the scripted provider and an injected Secure Event Input flag.

private let openRequest = "where do I change the theme"
private let highlightSearch = sessionProposal("highlight", element: "e1", message: "This one.")
private let fixtureBundle = "dev.example.Fixture"

@MainActor
@Suite("Session privacy: exclusions, secure input and secure fields")
struct SessionPrivacyTests {
    // MARK: Guard

    @Test("Default and user exclusions match case-insensitively; an unknown app fails closed")
    func targetRefusals() {
        let none: @Sendable () -> Bool = { false }
        #expect(SessionPrivacyGuard(targetBundleIdentifier: "COM.1PASSWORD.1password", userExclusions: [], secureInputActive: none)
            .targetRefusal == .excludedApplication)
        #expect(SessionPrivacyGuard(targetBundleIdentifier: "com.apple.SecurityAgent", userExclusions: [], secureInputActive: none)
            .targetRefusal == .excludedApplication)
        #expect(SessionPrivacyGuard(targetBundleIdentifier: nil, userExclusions: [], secureInputActive: none)
            .targetRefusal == .unidentifiedApplication)
        #expect(SessionPrivacyGuard(targetBundleIdentifier: " ", userExclusions: [], secureInputActive: none)
            .targetRefusal == .unidentifiedApplication)
        let privacy = SessionPrivacyGuard(targetBundleIdentifier: fixtureBundle, userExclusions: [], secureInputActive: none)
        #expect(privacy.targetRefusal == nil)
        #expect(privacy.updateUserExclusions(["DEV.EXAMPLE.FIXTURE"]) == .excludedApplication)
        #expect(privacy.policy.excludedBundleIdentifiers.isSuperset(of: VisualPrivacyPolicy.defaultExcludedBundleIdentifiers))
        #expect(privacy.updateUserExclusions([]) == nil)
    }

    @Test("Remote observation needs checked evidence, no Secure Event Input and no secure field")
    func remoteRefusals() {
        let secureInput = OSAllocatedUnfairLock(initialState: false)
        let privacy = SessionPrivacyGuard(targetBundleIdentifier: fixtureBundle, userExclusions: [],
                                          secureInputActive: { secureInput.withLock { $0 } })
        #expect(privacy.remoteRefusal == .unchecked)
        privacy.observe(Self.snapshot(secure: false))
        #expect(privacy.remoteRefusal == nil)
        var incomplete = Self.snapshot(secure: false)
        incomplete.incompleteness = [.unrelatedBranch]
        privacy.observe(incomplete)
        #expect(privacy.remoteRefusal == .unchecked)
        privacy.observe(Self.snapshot(secure: false))
        secureInput.withLock { $0 = true }
        #expect(privacy.remoteRefusal == .secureInput)
        secureInput.withLock { $0 = false }
        privacy.observe(Self.snapshot(secure: true))
        #expect(privacy.remoteRefusal == .secureField)
        privacy.resetObservations()
        #expect(privacy.remoteRefusal == .unchecked)
    }

    // MARK: Payload

    @Test("A secure field is described by role only, with nothing but a highlight offered")
    func secureElementRedacted() {
        let secure = AccessibilityElement(id: 5, parentID: 0, role: .textField, actions: [.focus, .insertText], isEnabled: true,
                                          isVisible: true, isSecure: true, bounds: CGRect(x: 0, y: 0, width: 10, height: 10), label: "Password")
        let search = FakeWindowAccessibility.elements[0]
        let payload = CommandRemotePayload(request: openRequest, candidates: [5, search.id],
                                           elements: [5: secure, search.id: search], image: nil)
        let described = payload.draft.elements
        #expect(described[0].label == nil)
        #expect(described[0].actions == [.highlight])
        #expect(described[1].label == "Search")
        #expect(described[1].actions.contains(.insertUserText))
    }

    // MARK: Store

    @Test("Excluded apps store bundle identifiers only, deduplicated, and report changes synchronously")
    func store() throws {
        let suite = "dev.ruigrok.swoop.tests.privacy.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = ExcludedApplicationsStore(defaults: defaults)
        var received: [Set<String>] = []
        let subscription = store.changes.sink { received.append($0) }
        defer { subscription.cancel() }

        #expect(store.add(" dev.example.Vault ") == .added)
        #expect(received == [["dev.example.Vault"]], "delivered before add returns")
        #expect(store.add("DEV.EXAMPLE.VAULT") == .alreadyExcluded)
        #expect(store.add("com.1password.1password") == .excludedByDefault)
        #expect(store.add("not a bundle/id") == .invalid)
        #expect(store.add("") == .invalid)
        #expect(defaults.array(forKey: ExcludedApplicationsStore.defaultsKey) as? [String] == ["dev.example.Vault"])
        #expect(ExcludedApplicationsStore(defaults: defaults).bundleIdentifiers == ["dev.example.Vault"])

        store.remove("dev.example.vault")
        #expect(store.bundleIdentifiers.isEmpty)
        #expect(received.last == [])
        #expect(defaults.array(forKey: ExcludedApplicationsStore.defaultsKey) as? [String] == [])
    }

    // MARK: Session

    @Test("Excluded target: no consent card and nothing sent, while local Guide still highlights")
    func excludedTargetStaysLocal() async {
        let remote = SessionRemoteFixture(steps: [.respond(highlightSearch)])
        await remote.ready()
        let h = PrivacyHarness(bundle: "com.bitwarden.desktop", connections: remote.connections)
        #expect(await h.start())
        #expect(!h.command.remote.isAvailable)
        #expect(h.controller.privacyNotice == SessionPrivacyRefusal.excludedApplication.message)

        await h.submit(openRequest)
        #expect(h.controller.consentPrompt == nil)
        await h.submit("show me the search field")
        #expect(h.command.highlight?.label == "Search")
        #expect(await remote.bodies.isEmpty)
        #expect(h.recorder.performed.isEmpty)
    }

    @Test("Unidentified target fails closed: no remote help")
    func unidentifiedTargetStaysLocal() async {
        let remote = SessionRemoteFixture(steps: [.respond(highlightSearch)])
        await remote.ready()
        let h = PrivacyHarness(bundle: nil, connections: remote.connections)
        #expect(await h.start())
        #expect(!h.command.remote.isAvailable)
        await h.submit(openRequest)
        #expect(h.controller.consentPrompt == nil)
        #expect(await remote.bodies.isEmpty)
    }

    @Test("Excluded target in Act: no field value is read and nothing is typed")
    func excludedTargetNeverTyped() async {
        let h = PrivacyHarness(bundle: fixtureBundle, exclusions: [fixtureBundle])
        h.fake.focus = .element(FakeWindowAccessibility.search)
        #expect(await h.start())
        await h.act()
        #expect(h.command.status.mode == .act)
        await h.submit("type hello")
        if let approval = h.command.approval {
            await h.controller.approve(approval)
            await h.settle()
        }
        #expect(h.recorder.textReads == 0, "value and selection are never requested")
        #expect(h.recorder.performed.allSatisfy { if case .insertText = $0 { false } else { true } })
        #expect(h.fake.value.isEmpty)
    }

    @Test("Excluding the target during a session ends it synchronously, with nothing more sent")
    func exclusionEndsSession() async throws {
        let remote = SessionRemoteFixture(steps: [.respond(highlightSearch), .respond(highlightSearch)])
        await remote.ready()
        let h = PrivacyHarness(bundle: fixtureBundle, connections: remote.connections)
        #expect(await h.start())
        await h.submit(openRequest)
        await h.controller.allowRemoteAndSend(try #require(h.controller.consentPrompt), allowingImages: false, reviewingText: false)
        await h.settle()
        #expect(await remote.bodies.count == 1)

        h.controller.exclusionsChanged(["dev.example.other"])
        #expect(h.ended.isEmpty, "an unrelated exclusion leaves the session alone")
        h.controller.exclusionsChanged([fixtureBundle.uppercased()])
        // No suspension since the change: everything below already holds.
        #expect(h.ended.map(\.0) == [.permissionRevoked])
        #expect(h.controller.endReason == .permissionRevoked)
        #expect(h.gate.state.isEnded)
        #expect(h.controller.privacyNotice == SessionPrivacyRefusal.excludedApplication.message)

        await h.submit("what else is here")
        await h.settle()
        #expect(await remote.bodies.count == 1)
    }

    @Test("Secure input starting during review discards the prepared request without sending")
    func secureInputDuringPreview() async throws {
        let remote = SessionRemoteFixture(steps: [.respond(highlightSearch)])
        await remote.ready()
        let h = PrivacyHarness(bundle: fixtureBundle, connections: remote.connections)
        #expect(await h.start())
        await h.submit(openRequest)
        await h.controller.allowRemoteAndSend(try #require(h.controller.consentPrompt), allowingImages: false, reviewingText: true)
        await h.settle()
        let approval = try #require(h.command.approval)
        #expect(await remote.accounts.coordinator.state.pendingRequestID != nil)

        h.secureInput.withLock { $0 = true }
        await h.controller.approve(approval)
        await h.settle()
        #expect(await remote.bodies.isEmpty)
        #expect(await remote.accounts.coordinator.state.pendingRequestID == nil)
        #expect(h.command.status.providerFailure == .blockedForPrivacy)
    }

    @Test("Secure Event Input or a secure field in the window withholds the text payload")
    func secureInputAndSecureFieldWithheld() async throws {
        let remote = SessionRemoteFixture(steps: [.respond(highlightSearch), .respond(highlightSearch), .respond(highlightSearch)])
        await remote.ready()
        let h = PrivacyHarness(bundle: fixtureBundle, connections: remote.connections)
        #expect(await h.start())
        await h.submit(openRequest)
        await h.controller.allowRemoteAndSend(try #require(h.controller.consentPrompt), allowingImages: false, reviewingText: false)
        await h.settle()
        #expect(await remote.bodies.count == 1)

        h.secureInput.withLock { $0 = true }
        await h.submit("what else is here")
        #expect(await remote.bodies.count == 1)
        #expect(h.controller.notice == SessionPrivacyRefusal.secureInput.message)
        #expect(h.command.status.providerFailure == .blockedForPrivacy)

        h.secureInput.withLock { $0 = false }
        h.recorder.addsSecureField = true
        await h.submit("what else is here")
        #expect(await remote.bodies.count == 1)
        #expect(h.controller.notice == SessionPrivacyRefusal.secureField.message)
        #expect(h.recorder.performed.isEmpty)
    }

    static func snapshot(secure: Bool) -> AccessibilitySnapshot {
        var elements = FakeWindowAccessibility.elements
        if secure { elements.append(PrivacyRecordingAccessibility.secureField) }
        return AccessibilitySnapshot(scopeID: 1, generation: 1, observationSequence: 1, geometryRevision: 1,
                                     focus: .outsideScope(900), incompleteness: [], elements: elements)
    }
}

/// Records value and selection reads and can add a secure field to every snapshot.
final class PrivacyRecordingAccessibility: CommandAccessibility, @unchecked Sendable {
    static let secureField = AccessibilityElement(id: 99, parentID: 0, role: .textField, actions: [.focus, .insertText], isEnabled: true,
                                                  isVisible: true, isSecure: true, bounds: CGRect(x: 10, y: 400, width: 200, height: 24),
                                                  label: "Password")
    let base: FakeWindowAccessibility
    private let lock = NSLock()
    private var _textReads = 0
    private var _addsSecureField = false

    init(_ base: FakeWindowAccessibility) { self.base = base }

    var textReads: Int { lock.withLock { _textReads } }
    var performed: [NativePrimitive] { base.performed }
    var addsSecureField: Bool {
        get { lock.withLock { _addsSecureField } }
        set { lock.withLock { _addsSecureField = newValue } }
    }

    func capabilityReport(geometry: AccessibilityGeometry, takeover: InputObservationStatus) async -> AccessibilityCapabilityReport {
        await base.capabilityReport(geometry: geometry, takeover: takeover)
    }
    func beginScope(for descriptor: WindowDescriptor, geometryRevision: UInt64) async -> Result<AccessibilityScope, AccessibilityFailure> {
        await base.beginScope(for: descriptor, geometryRevision: geometryRevision)
    }
    func updateGeometry(_ geometry: AccessibilityGeometry) async -> Result<AccessibilityScope, AccessibilityFailure> {
        await base.updateGeometry(geometry)
    }
    func endScope() async { await base.endScope() }
    func snapshot(generation: UInt64, geometry: AccessibilityGeometry) async -> Result<AccessibilitySnapshot, AccessibilityFailure> {
        let result = await base.snapshot(generation: generation, geometry: geometry)
        guard addsSecureField, case .success(var snapshot) = result else { return result }
        snapshot.elements.append(Self.secureField)
        return .success(snapshot)
    }
    func facts(for elementID: UInt64, content: AccessibilityFactsContent, geometry: AccessibilityGeometry,
               purpose: AccessibilityFactsPurpose) async -> Result<AccessibilityFacts, AccessibilityFailure> {
        if !content.isDisjoint(with: [.value, .selection]) { lock.withLock { _textReads += 1 } }
        return await base.facts(for: elementID, content: content, geometry: geometry, purpose: purpose)
    }
    func perform(_ request: NativeDispatchRequest) async -> NativeDispatchReport { await base.perform(request) }
}

/// ``SessionHarness`` with a privacy guard: the production wrappers over the fake window.
@MainActor
final class PrivacyHarness {
    let gate = DispatchGate()
    let fake: FakeWindowAccessibility
    let recorder: PrivacyRecordingAccessibility
    let input = FakeInputSource(available: true)
    let secureInput = OSAllocatedUnfairLock(initialState: false)
    let controller: SessionController
    var ended: [(ScopeEndReason, String)] = []

    var command: CommandSession { controller.command! }

    init(bundle: String?, exclusions: Set<String> = [], connections: ConnectionsController? = nil) {
        fake = FakeWindowAccessibility(gate: gate, targetProcessID: SessionHarness.targetPID)
        recorder = PrivacyRecordingAccessibility(fake)
        let secureInput = secureInput
        let privacy = SessionPrivacyGuard(targetBundleIdentifier: bundle, userExclusions: exclusions,
                                          secureInputActive: { secureInput.withLock { $0 } })
        let takeover = TakeoverMonitor(source: input, gate: gate, ownProcessID: SessionHarness.ownPID)
        let fake = fake
        controller = SessionController(target: SessionHarness.window, connections: connections, dependencies: .init(
            accessibility: ScopeRecordingAccessibility(recorder), gate: gate, takeover: takeover,
            assistant: connections?.accounts.coordinator, imageSource: nil, clock: SessionTestClock(),
            lookupWindow: { _ in SessionHarness.window },
            returnFocus: { pid in
                fake.frontmost = pid
                return true
            },
            isTrusted: { true }, inputMonitoringGranted: { true },
            capabilityInputs: { SessionCapabilityInputs(voice: .available) },
            pollInterval: nil, privacy: privacy))
        controller.onEnded = { [weak self] reason, message, _ in self?.ended.append((reason, message)) }
    }

    func start() async -> Bool {
        let started = await controller.start()
        await settle()
        return started
    }

    func settle() async {
        for _ in 0..<3 {
            await controller.settleRemote()
            await command.settle()
        }
    }

    func submit(_ text: String) async {
        await controller.submit(text)
        await settle()
    }

    func act() async {
        controller.setMode(.act)
        await settle()
    }
}
