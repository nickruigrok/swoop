import CoreGraphics
import Foundation
import os
import Testing
@testable import SwoopKit

// Visual help for "find the settings icon" end to end: the production
// SessionController, CommandSession and core, the real SessionImageSource
// and VisualGuidanceAcquirer over a synthetic window and frame source, the
// privacy wrappers, and the app's connection layer over the scripted
// provider. No screen capture, Accessibility, permission, input or network.

private let findSettings = "find the settings icon"
private let openRequest = "where do I change the theme"
/// The gear icon, as a model would locate it in the image (normalized).
private let gearRegion = #"{"direction":null,"element_id":null,"kind":"highlight","message":"The gear icon.","region":{"height":0.05,"width":0.05,"x":0.9,"y":0.02},"text_ref":null}"#
private let highlightSearch = sessionProposal("highlight", element: "e1", message: "This one.")

@MainActor
@Suite("Session controller: visual help for the settings icon")
struct SessionVisualFallbackTests {
    @Test("No labeled Settings control: the card asks for one image; each image is captured fresh and approved before it is sent")
    func settingsFallbackWithConsent() async throws {
        let h = VisualHarness(steps: [.respond(gearRegion), .respond(highlightSearch)])
        await h.start()

        await h.submit(findSettings)
        #expect(h.command.status.reason == .notFound)
        let prompt = try #require(h.controller.consentPrompt)
        #expect(prompt.purpose == .visualFallback)
        #expect(prompt.request == findSettings)
        #expect(prompt.imagesAvailable)
        #expect(h.controller.visualCapture == .available)
        #expect(h.frames.captures == 0, "nothing is captured before consent")
        #expect(await h.remote.bodies.isEmpty)

        await h.controller.allowRemoteAndSend(prompt, allowingImages: true, reviewingText: true)
        await h.settle()
        #expect(h.command.remote.consentsToImages)
        let first = try #require(h.command.approval)
        #expect(first.kind == .payload)
        #expect(first.image != nil, "the exact image is shown for approval")
        #expect(h.frames.captures == 1)
        #expect(await h.remote.bodies.isEmpty, "nothing is sent before the image is approved")

        await h.controller.approve(first)
        await h.settle()
        let bodies = await h.remote.bodies
        #expect(bodies.count == 1)
        let body = String(decoding: try #require(bodies.first), as: UTF8.self)
        #expect(body.contains("input_image"))
        #expect(body.contains(findSettings))
        let highlight = try #require(h.command.highlight)
        #expect(highlight.isVisualEstimate)
        #expect(highlight.isModelProposed)
        #expect(h.controller.imageWithheld == nil)

        // The same request again: no new card, but a new capture and a new review.
        await h.submit(findSettings)
        #expect(h.controller.consentPrompt == nil)
        let second = try #require(h.command.approval)
        #expect(second.kind == .payload)
        #expect(second.image != nil)
        #expect(second.id != first.id)
        #expect(h.frames.captures == 2)
        h.controller.reject(second)
        await h.settle()
        #expect(await h.remote.bodies.count == 1, "a rejected image is never sent")

        // Ordinary text requests stay text-only, even with images allowed.
        await h.submit(openRequest)
        let review = try #require(h.command.approval)
        #expect(review.kind == .payload)
        #expect(review.image == nil)
        #expect(h.frames.captures == 2)
        await h.controller.approve(review)
        await h.settle()
        let all = await h.remote.bodies
        #expect(all.count == 2)
        #expect(!String(decoding: all[1], as: UTF8.self).contains("input_image"))
        #expect(h.remote.transport.requests == 0)
    }

    @Test("A visual card whose offer is being re-issued is shown once it is")
    func visualCardWaitsForOffer() async throws {
        let h = VisualHarness()
        await h.start()
        h.gated.holdRevocations()
        let revoking = Task { await h.command.revokeConsent() }
        #expect(await eventuallyTrue { h.command.remote.consentOffer == nil })
        await h.controller.submit(findSettings)
        #expect(await eventuallyTrue { h.command.status.reason == .notFound })
        #expect(h.controller.consentPrompt == nil, "no offer to bind yet")
        h.gated.release()
        await revoking.value
        await h.settle()
        let prompt = try #require(h.controller.consentPrompt)
        #expect(prompt.purpose == .visualFallback)
        #expect(prompt.request == findSettings)
        #expect(h.frames.captures == 0)
        #expect(await h.remote.bodies.isEmpty)
    }

    @Test("Removing the target from the exclusions lets the next image through")
    func exclusionRemoved() async throws {
        let h = VisualHarness(steps: [.respond(gearRegion)], exclusions: [SyntheticFrames.bundle])
        await h.remote.ready()
        #expect(await h.controller.start())
        await h.settle()
        #expect(!h.command.remote.isAvailable, "excluded: local only")
        h.controller.exclusionsChanged([])
        await h.settle()
        #expect(h.command.remote.isAvailable)
        h.controller.setModelFirst(false)
        await h.submit(findSettings)
        let prompt = try #require(h.controller.consentPrompt)
        await h.controller.allowRemoteAndSend(prompt, allowingImages: true, reviewingText: false)
        await h.settle()
        let approval = try #require(h.command.approval)
        #expect(approval.image != nil, "captured under the exclusions as they are now")
        #expect(h.frames.captures == 1)
        #expect(h.controller.imageWithheld == nil)
    }

    @Test("Without Screen Recording the card explains it and grants nothing until access is there")
    func settingsFallbackWithoutScreenRecording() async throws {
        let h = VisualHarness(steps: [.respond(gearRegion)], screenRecording: false)
        await h.start()

        await h.submit(findSettings)
        let prompt = try #require(h.controller.consentPrompt)
        #expect(prompt.purpose == .visualFallback)
        #expect(h.controller.visualCapture == .permissionRequired)

        await h.controller.allowRemoteAndSend(prompt, allowingImages: true, reviewingText: false)
        await h.settle()
        #expect(h.controller.consentPrompt == prompt, "the card stays, with its Screen Recording guidance")
        #expect(h.controller.notice == PayloadImageWithholding.screenRecordingRequired.message)
        #expect(!h.command.remote.consentsToText)
        #expect(!h.command.remote.consentsToImages)
        #expect(h.frames.captures == 0)
        #expect(h.frames.identityCalls == 0)
        #expect(await h.remote.bodies.isEmpty)

        // Allowing images without the image itself grants nothing either.
        await h.controller.allowRemoteAndSend(prompt, allowingImages: false, reviewingText: false)
        #expect(h.controller.consentPrompt == prompt)
        #expect(!h.command.remote.consentsToText)

        // Access granted in System Settings, then Allow: one image, still approved first.
        h.inputs.screenRecordingGranted = true
        h.frames.permission = true
        await h.controller.allowRemoteAndSend(prompt, allowingImages: true, reviewingText: false)
        await h.settle()
        #expect(h.controller.consentPrompt == nil)
        let approval = try #require(h.command.approval)
        #expect(approval.image != nil)
        #expect(h.frames.captures == 1)
        #expect(await h.remote.bodies.isEmpty)
    }

    @Test("Keep Local on the visual card records nothing and captures nothing")
    func keepLocal() async throws {
        let h = VisualHarness()
        await h.start()
        await h.submit(findSettings)
        #expect(h.controller.consentPrompt?.purpose == .visualFallback)
        h.controller.declineConsent()
        await h.settle()
        #expect(h.controller.consentPrompt == nil)
        #expect(!h.command.remote.consentsToText)
        #expect(h.frames.captures == 0)
        #expect(await h.remote.bodies.isEmpty)
    }

    @Test("A request superseded before its capture captures nothing and sends nothing")
    func supersededBeforeCapture() async throws {
        let h = VisualHarness(steps: [.respond(gearRegion)])
        await h.start()
        await h.submit(findSettings)
        let prompt = try #require(h.controller.consentPrompt)
        // Snapshot 1 after Allow is the engine's query; 2 is the image's evidence.
        // The user presses Escape while that evidence is being read.
        h.window.hook(atSnapshot: h.window.snapshots + 2) { _ = h.controller.escape() }
        await h.controller.allowRemoteAndSend(prompt, allowingImages: true, reviewingText: false)
        await h.settle()
        #expect(h.window.hookRan)
        #expect(h.command.remote.consentsToImages)
        #expect(h.frames.identityCalls == 0, "the window was not even enumerated")
        #expect(h.frames.captures == 0)
        #expect(h.command.approval == nil)
        #expect(h.controller.imageWithheld == nil, "a superseded request is not explained as withheld")
        #expect(await h.remote.bodies.isEmpty)
    }

    @Test("The image source binds to the generation it was asked for, never one sampled later")
    func imageSourceUsesOriginatingGeneration() async throws {
        let h = VisualHarness()
        let geometry = AccessibilityGeometry(revision: 1, frame: SessionHarness.window.bounds)
        _ = await h.scope.beginScope(for: SessionHarness.window, geometryRevision: 1)
        _ = h.gate.arm(generation: 5, phase: .acting)

        // Decided in generation 4; the gate moved on before the source ran.
        #expect(await h.imageSource.payloadImage(geometry: geometry, generation: 4) == nil)
        #expect(h.window.snapshots == 0, "no evidence is read for a superseded request")
        #expect(h.frames.captures == 0)

        // The current generation captures (the same source, so the refusal above is the generation's).
        let image = try #require(await h.imageSource.payloadImage(geometry: geometry, generation: 5))
        #expect(image.geometryRevision == 1)
        #expect(h.frames.captures == 1)
        #expect(h.window.lastSnapshotGeneration == 5)
    }

    @Test("Absent, partial or secure evidence at capture time withholds the image and says why",
          arguments: [EvidenceFault.incomplete, .unreadable, .secureField])
    func evidenceFailsClosed(_ fault: EvidenceFault) async throws {
        let h = VisualHarness(steps: [.respond(gearRegion)])
        await h.start()
        await h.submit(findSettings)
        let prompt = try #require(h.controller.consentPrompt)
        // The engine's query (snapshot 1 after Allow) is complete; the image's evidence is not.
        h.window.fault = (from: h.window.snapshots + 2, fault)
        // Text review on: a withheld image must not turn into a text-only review.
        await h.controller.allowRemoteAndSend(prompt, allowingImages: true, reviewingText: true)
        await h.settle()

        #expect(h.command.remote.consentsToImages)
        #expect(h.frames.captures == 0)
        #expect(h.command.approval == nil)
        #expect(h.command.status.reason == .missingCapability)
        #expect(h.command.status.capability == .visualCapture)
        let withheld = try #require(h.controller.imageWithheld)
        #expect(withheld.reason == fault.expected)
        #expect(withheld.generation == h.command.status.generation)
        #expect(await h.remote.bodies.isEmpty)
        #expect(await h.remote.scripted.receivedBodies.count == 2, "only the two verification requests before the test")
    }

    @Test("Only a complete enumeration without a Settings control is eligible")
    func otherOutcomesNotEligible() async throws {
        // Incomplete enumeration: uniqueness can't be claimed, so no visual offer.
        let incomplete = VisualHarness()
        incomplete.window.fault = (from: 1, .incomplete)
        await incomplete.start()
        await incomplete.submit(findSettings)
        #expect(incomplete.command.status.reason == .incompleteEnumeration)
        #expect(incomplete.controller.consentPrompt == nil)

        // A password field in the window: explained, never offered.
        let secure = VisualHarness()
        secure.window.fault = (from: 1, .secureField)
        await secure.start()
        await secure.submit(findSettings)
        #expect(secure.command.status.reason == .notFound)
        #expect(secure.controller.consentPrompt == nil)
        #expect(secure.controller.notice == SessionPrivacyRefusal.secureField.message)

        // Other missing targets and other commands stay local.
        let other = VisualHarness()
        await other.start()
        await other.submit("click Preferences")
        #expect(other.command.status.reason == .notFound)
        #expect(other.controller.consentPrompt == nil)
        #expect(other.controller.notice == nil)

        // Several or hidden Settings controls are explained locally.
        let ambiguous = VisualHarness(extra: [VisualHarness.settings(id: 41), VisualHarness.settings(id: 42)])
        await ambiguous.start()
        await ambiguous.submit(findSettings)
        #expect(ambiguous.command.status.reason == .ambiguous)
        #expect(ambiguous.controller.consentPrompt == nil)
        let hidden = VisualHarness(extra: [VisualHarness.settings(id: 41, visible: false)])
        await hidden.start()
        await hidden.submit(findSettings)
        #expect(hidden.command.status.reason == .targetUnavailable)
        #expect(hidden.controller.consentPrompt == nil)

        // An unknown request still gets the ordinary text card.
        await other.submit(openRequest)
        #expect(other.controller.consentPrompt?.purpose == .text)

        for h in [incomplete, secure, other, ambiguous, hidden] {
            #expect(h.frames.captures == 0)
            #expect(await h.remote.bodies.isEmpty)
        }
    }

    @Test("Remote-only text the provider would refuse is explained before consent; local commands are unaffected")
    func unsupportedRemoteText() async throws {
        let h = VisualHarness(steps: [.respond(highlightSearch)])
        await h.start()

        await h.submit("where do I\tchange the theme")
        #expect(h.command.status.reason == .unrecognized)
        #expect(h.controller.consentPrompt == nil)
        #expect(h.controller.notice == CommandRemoteInstructionProblem.controlCharacters.message)

        await h.submit("where is " + String(repeating: "a", count: 5_000))
        #expect(h.controller.consentPrompt == nil)
        #expect(h.controller.notice == CommandRemoteInstructionProblem.tooLong.message)

        await h.submit("show me the search field")
        #expect(h.command.highlight?.elementID == FakeSettingsWindow.search)
        #expect(h.controller.notice == nil)

        // With consent already given, the same text is explained and never sent.
        await h.submit(openRequest)
        await h.controller.allowRemoteAndSend(try #require(h.controller.consentPrompt), allowingImages: false, reviewingText: false)
        await h.settle()
        #expect(await h.remote.bodies.count == 1)
        await h.submit("where do I\tchange the theme")
        #expect(h.controller.notice == CommandRemoteInstructionProblem.controlCharacters.message)
        guard case .invalidRequest(.instruction)? = h.command.status.providerFailure else {
            Issue.record("expected the provider layer to refuse the instruction, got \(String(describing: h.command.status.providerFailure))")
            return
        }
        #expect(await h.remote.bodies.count == 1)
        #expect(h.remote.transport.requests == 0)
    }

    @Test("Unusable quoted text never crowds out later quotes")
    func quotedTextLimit() {
        let request = #"type "  " " " "a" "b" "c" "d" somewhere"#
        let payload = CommandRemotePayload(request: request, candidates: [], elements: [:], image: nil)
        #expect(payload.draft.userTexts.map(\.text) == ["a", "b", "c", "d"])
        #expect(payload.textRanges.count == 4)
    }
}

// MARK: Fakes

enum EvidenceFault: Sendable, CustomTestStringConvertible {
    /// The enumeration was cut short.
    case incomplete
    /// The window could not be read at all.
    case unreadable
    /// A password field is visible in the window.
    case secureField

    var expected: PayloadImageWithholding {
        switch self {
        case .incomplete, .unreadable: .accessibilityEvidence
        case .secureField: .privacy(.secureField)
        }
    }

    var testDescription: String {
        switch self {
        case .incomplete: "incomplete"
        case .unreadable: "unreadable"
        case .secureField: "secure field"
        }
    }
}

/// A window with a search field and an unlabeled gear button: "find the
/// settings icon" finds nothing by label. Snapshots can be made faulty from a
/// given call on, and a hook can run on the main actor inside one call.
final class FakeSettingsWindow: CommandAccessibility, @unchecked Sendable {
    static let search: UInt64 = 21
    static let gear: UInt64 = 22
    static let password: UInt64 = 23

    let targetProcessID: pid_t
    let extra: [AccessibilityElement]
    private let lock = NSLock()
    private var _snapshots = 0
    private var _lastGeneration: UInt64?
    private var _fault: (from: Int, EvidenceFault)?
    private var _hook: (at: Int, run: @MainActor () async -> Void)?
    private var _hookRan = false
    private var _revision: UInt64 = 0

    init(targetProcessID: pid_t, extra: [AccessibilityElement]) {
        self.targetProcessID = targetProcessID
        self.extra = extra
    }

    var snapshots: Int { lock.withLock { _snapshots } }
    var lastSnapshotGeneration: UInt64? { lock.withLock { _lastGeneration } }
    var hookRan: Bool { lock.withLock { _hookRan } }
    /// From the given (1-based) snapshot call on, every snapshot has `fault`.
    var fault: (from: Int, EvidenceFault)? {
        get { lock.withLock { _fault } }
        set { lock.withLock { _fault = newValue } }
    }

    /// Runs `run` during the given (1-based) snapshot call, which waits for it:
    /// the engine's query stays pending meanwhile.
    func hook(atSnapshot index: Int, _ run: @escaping @MainActor () async -> Void) {
        lock.withLock { _hook = (index, run) }
    }

    func capabilityReport(geometry: AccessibilityGeometry, takeover: InputObservationStatus) async -> AccessibilityCapabilityReport {
        AccessibilityCapabilityReport(trusted: true, scopeResolved: true, focusTracking: true, takeover: takeover)
    }

    func beginScope(for descriptor: WindowDescriptor, geometryRevision: UInt64) async -> Result<AccessibilityScope, AccessibilityFailure> {
        lock.withLock { _revision = geometryRevision }
        return .success(AccessibilityScope(id: 1, windowNumber: descriptor.windowNumber, processID: descriptor.processID,
                                           geometry: AccessibilityGeometry(revision: geometryRevision, frame: descriptor.bounds)))
    }

    func updateGeometry(_ geometry: AccessibilityGeometry) async -> Result<AccessibilityScope, AccessibilityFailure> {
        lock.withLock { _revision = geometry.revision }
        return .success(AccessibilityScope(id: 1, windowNumber: SessionHarness.window.windowNumber, processID: targetProcessID,
                                           geometry: geometry))
    }

    func endScope() async {}

    func snapshot(generation: UInt64, geometry: AccessibilityGeometry) async -> Result<AccessibilitySnapshot, AccessibilityFailure> {
        let (index, fault, hook) = lock.withLock { () -> (Int, EvidenceFault?, (@MainActor () async -> Void)?) in
            _snapshots += 1
            _lastGeneration = generation
            let fault = _fault.flatMap { _snapshots >= $0.from ? $0.1 : nil }
            var hook: (@MainActor () async -> Void)?
            if let pending = _hook, pending.at == _snapshots {
                hook = pending.run
                _hook = nil
                _hookRan = true
            }
            return (_snapshots, fault, hook)
        }
        if let hook { await hook() }
        guard geometry.revision == lock.withLock({ _revision }) else { return .failure(.geometryChanged) }
        var elements = Self.elements + extra
        var incompleteness: AccessibilityIncompleteness = []
        switch fault {
        case .incomplete?: incompleteness = .unreadableSubtree
        case .unreadable?: return .failure(.scopeLost)
        case .secureField?:
            elements.append(AccessibilityElement(id: Self.password, parentID: 0, role: .textField, actions: [.focus], isEnabled: true,
                                                 isVisible: true, isSecure: true, bounds: CGRect(x: 300, y: 200, width: 200, height: 24),
                                                 label: nil))
        case nil: break
        }
        return .success(AccessibilitySnapshot(scopeID: 1, generation: generation, observationSequence: UInt64(index),
                                              geometryRevision: geometry.revision, focus: .outsideScope(900),
                                              incompleteness: incompleteness, elements: elements))
    }

    func facts(for elementID: UInt64, content: AccessibilityFactsContent, geometry: AccessibilityGeometry,
               purpose: AccessibilityFactsPurpose) async -> Result<AccessibilityFacts, AccessibilityFailure> {
        .failure(.unknownElement)
    }

    func perform(_ request: NativeDispatchRequest) async -> NativeDispatchReport {
        NativeDispatchReport(actionID: request.actionID, generation: request.generation, outcome: .notPerformed(.applicationNotFocused),
                             preconditions: nil, elapsedNanoseconds: 0)
    }

    static let elements: [AccessibilityElement] = [
        AccessibilityElement(id: search, parentID: 0, role: .searchField, actions: [.focus, .insertText], isEnabled: true,
                             isVisible: true, isSecure: false, bounds: CGRect(x: 10, y: 5, width: 200, height: 24), label: "Search"),
        // The settings icon: a button with no label at all.
        AccessibilityElement(id: gear, parentID: 0, role: .button, actions: [], isEnabled: true,
                             isVisible: true, isSecure: false, bounds: CGRect(x: 760, y: 5, width: 24, height: 24), label: nil),
    ]
}

/// The window server and ScreenCaptureKit, scripted: one identity for the
/// selected window and a synthetic, complete frame of it at 2x.
final class SyntheticFrames: VisualFrameSource, @unchecked Sendable {
    static let bundle = "dev.example.fixture"
    private let lock = NSLock()
    private var _permission: Bool
    private var _captures = 0
    private var _identityCalls = 0

    init(permission: Bool) { _permission = permission }

    var permission: Bool {
        get { lock.withLock { _permission } }
        set { lock.withLock { _permission = newValue } }
    }
    var captures: Int { lock.withLock { _captures } }
    var identityCalls: Int { lock.withLock { _identityCalls } }

    func identity(of windowNumber: CGWindowID) async -> VisualWindowIdentity? {
        lock.withLock { _identityCalls += 1 }
        let window = SessionHarness.window
        guard windowNumber == window.windowNumber else { return nil }
        return VisualWindowIdentity(windowNumber: window.windowNumber, processID: window.processID, bundleIdentifier: Self.bundle,
                                    frame: window.bounds, layer: 0, isOnScreen: true)
    }

    func isSecureEventInputEnabled() -> Bool { false }

    func hasScreenCapturePermission() -> Bool { permission }

    func capture(_ identity: VisualWindowIdentity, maxLongEdge: UInt32, tolerance: CGFloat,
                 beforeScreenshot: @escaping VisualPreScreenshotCheck) async throws(VisualGuidanceFailure) -> CapturedWindowImage {
        try beforeScreenshot()
        guard let size = try? CoreEngine.recommendedCaptureSize(windowSize: identity.frame.size, scale: 2, maxLongEdge: maxLongEdge)
        else { throw .invalidFrame }
        lock.withLock { _captures += 1 }
        let width = Int(size.width), height = Int(size.height)
        let bytes = [UInt8](repeating: 128, count: width * height * 4)
        guard let provider = CGDataProvider(data: Data(bytes) as CFData),
              let image = CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
                                  provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
        else { throw .captureFailed }
        return CapturedWindowImage(image: image, configuredWidth: width, configuredHeight: height, status: .complete,
                                   contentRect: PixelRect(x: 0, y: 0, width: size.width, height: size.height))
    }
}

/// A session controller wired like production for visual help: privacy
/// guard, real image source and ledger, connection layer, scripted provider,
/// and optionally the window stream for model goals in front of the frames.
@MainActor
final class VisualHarness {
    let privacy: SessionPrivacyGuard
    let gate = DispatchGate()
    let window: FakeSettingsWindow
    let scope: ScopeRecordingAccessibility
    let frames: SyntheticFrames
    let windowStream = SyntheticWindowStream()
    /// Set with `streaming`: what production uses for model goal images
    /// under continuous capture.
    let goalStream: StreamedVisualFrameSource?
    let ledger = PayloadImageLedger()
    let imageSource: SessionImageSource
    let remote: SessionRemoteFixture
    let gated: GatedAssistant
    let clock = SessionTestClock()
    let controller: SessionController
    var inputs: SessionCapabilityInputs
    /// What `IsSecureEventInputEnabled` reports to the privacy guard.
    let secureInput = OSAllocatedUnfairLock(initialState: false)
    /// When set, every window lookup waits until it is released.
    var lookupHold: SessionLatch?
    /// Window lookups that have not returned yet.
    private(set) var lookupsInFlight = 0

    var command: CommandSession { controller.command! }

    init(steps: [ScriptedProvider.Step] = [], screenRecording: Bool = true, extra: [AccessibilityElement] = [],
         exclusions: Set<String> = [], streaming: Bool = false, stored: StoredState? = nil) {
        window = FakeSettingsWindow(targetProcessID: SessionHarness.targetPID, extra: extra)
        scope = ScopeRecordingAccessibility(window)
        frames = SyntheticFrames(permission: screenRecording)
        inputs = SessionCapabilityInputs(screenRecordingGranted: screenRecording, imageSourceAvailable: true,
                                         voice: .available, shortcut: .unassigned)
        remote = SessionRemoteFixture(steps: steps, stored: stored)
        let secureInput = secureInput
        let privacy = SessionPrivacyGuard(targetBundleIdentifier: SyntheticFrames.bundle, userExclusions: exclusions,
                                          secureInputActive: { secureInput.withLock { $0 } })
        self.privacy = privacy
        let frames = frames
        let windowStream = windowStream
        let goalStream = streaming ? StreamedVisualFrameSource(fallback: frames, scale: { _ in 2 }, captureFactory: { _, clock, store, onSample, _ in
            try windowStream.attach(clock: clock, frames: store, onSample: onSample)
            return windowStream
        }, hostNow: { windowStream.hostNow() }) : nil
        self.goalStream = goalStream
        let source: any VisualFrameSource = goalStream ?? frames
        gated = GatedAssistant(remote.connections.accounts.coordinator)
        imageSource = SessionImageSource(
            acquirer: { VisualGuidanceAcquirer(source: source, policy: privacy.policy, ownProcessID: SessionHarness.ownPID) },
            accessibility: scope, gate: gate, target: SessionHarness.window, sessionID: 1, ledger: ledger,
            captureAllowed: { frames.permission })
        let box = VisualHarnessBox()
        controller = SessionController(target: SessionHarness.window, connections: remote.connections, dependencies: .init(
            accessibility: scope, gate: gate, takeover: nil, assistant: gated,
            imageSource: imageSource, imageLedger: ledger, goalImageStream: goalStream, clock: clock,
            lookupWindow: { _ in
                await box.harness?.lookUp()
                return SessionHarness.window
            },
            returnFocus: { _ in true },
            isTrusted: { true },
            inputMonitoringGranted: { false },
            capabilityInputs: { box.harness?.inputs ?? SessionCapabilityInputs() },
            pollInterval: nil, privacyCheckInterval: .nanoseconds(Int64(Self.privacyInterval)), privacy: privacy))
        box.harness = self
    }

    private func lookUp() async {
        guard let hold = lookupHold else { return }
        lookupsInFlight += 1
        await hold.wait()
        lookupsInFlight -= 1
    }

    /// The privacy watch's interval on the test clock.
    nonisolated static let privacyInterval: UInt64 = 250_000_000

    /// The privacy watch is waiting for its next tick.
    var privacyWatchWaiting: Bool { clock.hasSleeper(until: clock.now() + Self.privacyInterval) }

    /// Waits until the privacy watch sleeps, lets one tick pass and waits
    /// until its check ran: it sleeps again, or continuous capture stopped.
    func privacyTick() async -> Bool {
        guard await eventuallyTrue({ self.privacyWatchWaiting }) else { return false }
        clock.advance(by: Self.privacyInterval)
        return await eventuallyTrue { self.privacyWatchWaiting || !self.controller.continuousCapture }
    }

    func start() async {
        await remote.ready()
        #expect(await controller.start())
        await settle()
        controller.setModelFirst(false)
        #expect(command.remote.isAvailable)
    }

    func settle() async {
        for _ in 0..<4 {
            await controller.settleRemote()
            await command.settle()
            await Task.yield()
        }
    }

    func submit(_ text: String) async {
        await controller.submit(text)
        await settle()
    }

    static func settings(id: UInt64, visible: Bool = true) -> AccessibilityElement {
        AccessibilityElement(id: id, parentID: 0, role: .button, actions: [], isEnabled: true, isVisible: visible, isSecure: false,
                             bounds: CGRect(x: 600 + CGFloat(id), y: 5, width: 24, height: 24), label: "Settings")
    }
}

@MainActor
private final class VisualHarnessBox {
    weak var harness: VisualHarness?
}
