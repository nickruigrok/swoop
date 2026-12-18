import CoreGraphics
import Foundation
import Testing
@testable import SwoopKit

/// The optional local preview of text-only payloads:
/// chosen on the consent prompt (on by default), honored for that consent,
/// shown with the exact prepared bytes, sent once through the one sender, and
/// dropped on Escape, expiry, a newer request, a model, consent or geometry
/// change. Image payloads always need approval. Production
/// ``ProviderCoordinator`` with a ``ScriptedProvider`` and the real command
/// core; manual clock; no permissions, capture, input or network.
@Suite("Command text review")
@MainActor
struct CommandTextReviewTests {
    private static let request = "where do I start"
    private static let highlight = ScriptedRemote.proposal("highlight", element: "e1", message: "Start here")

    private func harness(images: Bool = false, imageSource: (any CommandImageSource)? = nil) async throws
        -> (CommandHarness, HookedAssistant, ScriptedProvider) {
        let provider = ScriptedProvider(steps: [.respond(Self.highlight)], repeatsLastStep: true)
        let assistant = HookedAssistant(provider: provider)
        let h = try CommandHarness(assistant: assistant, imageSource: imageSource)
        var capabilities = CommandHarness.capabilities
        if images { capabilities[.visualCapture] = .available }
        await h.start(capabilities: capabilities)
        await h.session.selectModel(ScriptedRemote.connection, ScriptedRemote.selection(images: images), signedIn: true)
        return (h, assistant, provider)
    }

    /// Grants consent with the API's default review choice.
    private func grantDefault(_ h: CommandHarness, images: Bool = false) async throws {
        let offer = try #require(h.session.remote.consentOffer)
        try await h.session.grantConsent(offer, allowingImages: images)
    }

    /// Submits and returns the text review it stops at.
    private func reviewFor(_ h: CommandHarness, _ text: String = request) async throws -> CommandApproval {
        await h.submit(text)
        let approval = try #require(h.session.approval)
        #expect(approval.kind == .payload)
        #expect(approval.image == nil)
        #expect(approval.text == text)
        #expect(h.session.remotePhase == .awaitingSend(approval))
        return approval
    }

    private func expectNotSent(_ h: CommandHarness, _ assistant: HookedAssistant, _ provider: ScriptedProvider) async {
        #expect(assistant.calls("submit").isEmpty)
        #expect(await provider.receivedBodies.isEmpty)
        #expect(await assistant.coordinator.state.pendingRequestID == nil, "the prepared payload was discarded")
    }

    @Test("By default every text payload waits for Send; Send transmits exactly the previewed bytes once")
    func defaultReviewSendsExactBytesOnce() async throws {
        let (h, assistant, provider) = try await harness()
        try await grantDefault(h)
        #expect(h.session.remote.reviewsText, "review is on unless the user turns it off")

        let approval = try await reviewFor(h)
        let preview = try #require(approval.preview)
        #expect(preview.imageByteCount == nil)
        #expect(preview.payloadText.contains(Self.request))
        #expect(approval.id & (1 << 63) != 0, "a local review, never an engine approval ID")
        #expect(h.session.status.state == .resolving)
        #expect(h.scene.gate.state.phase == .awaitingApproval, "nothing can dispatch while the user reviews")
        #expect(assistant.calls("prepare").count == 1)
        #expect(assistant.calls("submit").isEmpty)
        #expect(await provider.receivedBodies.isEmpty)

        h.session.approve(approval)
        #expect(await eventually { h.session.status.state == .ready && h.session.highlight != nil })
        let bodies = await provider.receivedBodies
        #expect(bodies.count == 1)
        #expect(PreparedProviderRequest.digest(of: bodies[0]) == preview.digest, "the approved payload is the one transmitted")
        #expect(assistant.calls("submit") == ["submit:\(Self.request)"])

        // Single use: approving the same review again does nothing.
        h.session.approve(approval)
        await h.session.settle()
        #expect(await provider.receivedBodies.count == 1)
    }

    @Test("The choice holds for the whole consent: the next request is reviewed too")
    func reviewHoldsForConsentScope() async throws {
        let (h, assistant, provider) = try await harness()
        try await grantDefault(h)
        let first = try await reviewFor(h)
        h.session.approve(first)
        #expect(await eventually { h.session.status.state == .ready && h.session.highlight != nil })

        let second = try await reviewFor(h, "what else is here")
        #expect(second.id != first.id)
        h.session.reject(second)
        await h.session.settle()
        #expect(h.session.approval == nil)
        #expect(h.session.status.payloadReviewEnd == .rejected)
        #expect(h.session.status.message == CommandPayloadReviewEnd.rejected.message)
        #expect(await provider.receivedBodies.count == 1)
        #expect(assistant.calls("submit").count == 1)
        #expect(await assistant.coordinator.state.pendingRequestID == nil)
        #expect(h.session.status.state == .ready)
    }

    @Test("Opting out keeps the direct path: text is sent without a preview")
    func optOutSendsDirectly() async throws {
        let (h, _, provider) = try await harness()
        let offer = try #require(h.session.remote.consentOffer)
        try await h.session.grantConsent(offer, allowingImages: false, reviewingText: false)
        #expect(!h.session.remote.reviewsText)
        h.session.submit(Self.request)
        #expect(await eventually { h.session.status.state == .ready && h.session.highlight != nil })
        #expect(h.session.approval == nil)
        #expect(await provider.receivedBodies.count == 1)
    }

    @Test("Escape declines the review: nothing is sent and the coordinator drops the payload")
    func escapeDeclines() async throws {
        let (h, assistant, provider) = try await harness()
        try await grantDefault(h)
        let approval = try await reviewFor(h)
        h.session.escape()
        await h.session.settle()
        #expect(h.session.approval == nil)
        #expect(h.session.status.payloadReviewEnd == .rejected)
        #expect(h.session.status.providerFailure == .cancelled)
        h.session.approve(approval)
        await h.session.settle()
        await expectNotSent(h, assistant, provider)
        #expect(h.session.remote.consentsToText, "declining one request keeps consent")
    }

    @Test("A review expires at its deadline exactly; a late Send does nothing")
    func expiry() async throws {
        let (h, assistant, provider) = try await harness()
        try await grantDefault(h)
        let approval = try await reviewFor(h)
        let deadline = try #require(approval.expiresAt)
        #expect(deadline > h.clock.now())
        #expect(deadline <= h.clock.now() + 30 * CommandHarness.second)

        await h.advance(to: deadline - 1)
        #expect(h.session.approval == approval, "still open just before the deadline")
        await h.advance(to: deadline)
        #expect(h.session.approval == nil)
        #expect(h.session.status.payloadReviewEnd == .expired)
        #expect(h.session.status.message == CommandPayloadReviewEnd.expired.message)
        h.session.approve(approval)
        await h.session.settle()
        await expectNotSent(h, assistant, provider)
    }

    @Test("A model switch during review drops it; the stale approval cannot send")
    func selectionChangeDrops() async throws {
        let (h, assistant, provider) = try await harness()
        try await grantDefault(h)
        let approval = try await reviewFor(h)
        let modelB = ModelSelection(connectionID: ScriptedRemote.connection.id, modelID: ModelID("other-model")!,
                                    capabilities: ScriptedRemote.selection().capabilities)
        await h.session.selectModel(ScriptedRemote.connection, modelB, signedIn: true)
        await h.session.settle()
        #expect(h.session.approval == nil)
        #expect(!h.session.remote.consentsToText)
        #expect(!h.session.remote.reviewsText, "the choice ends with the consent")
        h.session.approve(approval)
        await h.session.settle()
        await expectNotSent(h, assistant, provider)
    }

    @Test("Withdrawing consent during review drops it")
    func revokeDrops() async throws {
        let (h, assistant, provider) = try await harness()
        try await grantDefault(h)
        let approval = try await reviewFor(h)
        await h.session.revokeConsent()
        await h.session.settle()
        #expect(h.session.approval == nil)
        #expect(!h.session.remote.reviewsText)
        h.session.approve(approval)
        await h.session.settle()
        await expectNotSent(h, assistant, provider)
    }

    @Test("A window change during review drops it; nothing is sent")
    func geometryChangeDrops() async throws {
        let (h, assistant, provider) = try await harness()
        try await grantDefault(h)
        let approval = try await reviewFor(h)
        let moved = AccessibilityGeometry(revision: h.scene.geometry.revision + 1, frame: AXFixtureScene.windowFrame)
        await h.session.updateGeometry(moved)
        await h.session.settle()
        #expect(h.session.approval == nil)
        #expect(h.session.status.reason == .targetChanged)
        h.session.approve(approval)
        await h.session.settle()
        await expectNotSent(h, assistant, provider)
    }

    @Test("A new request replaces the review: only the new payload can be sent, once")
    func newRequestReplaces() async throws {
        let (h, assistant, provider) = try await harness()
        try await grantDefault(h)
        let old = try await reviewFor(h)
        let new = try await reviewFor(h, "something else entirely")
        #expect(new.id != old.id)
        h.session.approve(old)
        await h.session.settle()
        #expect(await provider.receivedBodies.isEmpty)
        #expect(h.session.approval == new)
        h.session.approve(new)
        #expect(await eventually { h.session.status.state == .ready && h.session.highlight != nil })
        #expect(assistant.calls("submit") == ["submit:something else entirely"])
        #expect(await provider.receivedBodies.count == 1)
    }

    @Test("Stop during review sends nothing")
    func stopDrops() async throws {
        let (h, assistant, provider) = try await harness()
        try await grantDefault(h)
        let approval = try await reviewFor(h)
        h.session.stop()
        await h.session.settle()
        #expect(h.session.approval == nil)
        #expect(!h.session.remote.reviewsText)
        h.session.approve(approval)
        await h.session.settle()
        #expect(assistant.calls("submit").isEmpty)
        #expect(await provider.receivedBodies.isEmpty)
    }

    @Test("Pointer travel keeps the review open; a click in the target ends it with nothing sent")
    func takeoverDuringReview() async throws {
        let (h, assistant, provider) = try await harness()
        try await grantDefault(h)
        let approval = try await reviewFor(h)
        let before = h.decisions.count
        // Takeover events arrive in order: a pointer move into the target,
        // then a click on Swoop's own panel (exempt, but forwarded as a marker).
        h.physicalInput(.pointerMove)
        h.physicalInput(.pointerButton, process: AXFixtureScene.ownPID)
        #expect(await eventually { h.decisions.count > before })
        await h.session.settle()
        #expect(!h.decisions[before...].contains { $0.reason == .interrupted }, "pointer travel never interrupts a review")
        #expect(h.session.approval == approval)

        h.physicalInput(.pointerButton)
        #expect(await eventually { h.session.approval == nil })
        await h.session.settle()
        #expect(h.session.status.state == .interrupted)
        h.session.approve(approval)
        await h.session.settle()
        await expectNotSent(h, assistant, provider)
    }

    // The takeover signals are read on the main actor after the test's own
    // synchronous turn: Send below runs before the session hears of the move.

    @Test("Pointer travel to Send during a review does not interrupt the sent request when its signal is read late")
    func lateReviewPointerTravelAfterSend() async throws {
        let (h, assistant, provider) = try await harness()
        try await grantDefault(h)
        let approval = try await reviewFor(h)

        h.physicalInput(.pointerMove)
        #expect(h.scene.gate.state.cancellation == nil)
        h.session.approve(approval)
        #expect(await eventually { h.session.status.state == .ready && h.session.highlight != nil })
        await h.session.settle()
        #expect(!h.decisions.contains { $0.reason == .interrupted })
        #expect(await provider.receivedBodies.count == 1)
        #expect(assistant.calls("submit") == ["submit:\(Self.request)"])
    }

    @Test("Pointer travel to Approve on an image payload does not interrupt the sent request when its signal is read late")
    func lateImagePointerTravelAfterApprove() async throws {
        let (h, _, provider) = try await harness(images: true, imageSource: SolidImageSource())
        let offer = try #require(h.session.remote.consentOffer)
        try await h.session.grantConsent(offer, allowingImages: true, reviewingText: false)
        await h.submit("find the settings icon")
        let approval = try #require(h.session.approval)
        #expect(approval.image != nil)
        #expect(h.scene.gate.state.phase == .awaitingApproval)

        h.physicalInput(.pointerMove)
        #expect(h.scene.gate.state.cancellation == nil)
        h.session.approve(approval)
        #expect(await eventually { h.session.status.state == .ready && h.session.highlight != nil })
        await h.session.settle()
        #expect(!h.decisions.contains { $0.reason == .interrupted })
        #expect(await provider.receivedBodies.count == 1)
    }

    @Test("A takeover before an approved image payload's queued send discards it, even when typing overflows its signals")
    func takeoverBeforeQueuedImageSend() async throws {
        let (h, assistant, provider) = try await harness(images: true, imageSource: SolidImageSource())
        let offer = try #require(h.session.remote.consentOffer)
        try await h.session.grantConsent(offer, allowingImages: true, reviewingText: false)
        await h.submit("find the settings icon")
        let approval = try #require(h.session.approval)
        #expect(approval.image != nil)
        #expect(await assistant.coordinator.state.pendingRequestID != nil)
        // Stay on the main actor until takeover so the queued send cannot run first.
        h.session.approve(approval)
        #expect(h.scene.gate.state.phase == .acting)
        // A panel click takes the stream's first slot; the key's `.cancelled`
        // and input are pushed out by 70 typing notices. Only the gate knows.
        h.physicalInput(process: AXFixtureScene.ownPID)
        h.physicalInput(.key)
        #expect(h.scene.gate.state.cancellation == .userInput)
        for _ in 0..<70 { h.physicalInput(.key) }
        await h.session.settle()
        #expect(await eventually { h.session.status.state == .interrupted })
        await expectNotSent(h, assistant, provider)
        #expect(await assistant.coordinator.state.inFlightRequestID == nil)
        #expect(h.session.approval == nil)
        #expect(h.session.highlight == nil)
        #expect(await eventually { !h.session.remote.isBusy })
        #expect(h.session.remote.consentsToImages, "a takeover never withdraws consent")

        // The next image request is approved and sent once, as usual.
        await h.submit("find the settings icon")
        let next = try #require(h.session.approval)
        #expect(next.image != nil)
        h.session.approve(next)
        #expect(await eventually { h.session.status.state == .ready && h.session.highlight != nil })
        await h.session.settle()
        #expect(await provider.receivedBodies.count == 1)
        #expect(assistant.calls("submit").count == 1)
    }

    @Test("Image payloads always need approval, even with text review off")
    func imagesAlwaysApproved() async throws {
        let source = SolidImageSource()
        let (h, assistant, provider) = try await harness(images: true, imageSource: source)
        let offer = try #require(h.session.remote.consentOffer)
        try await h.session.grantConsent(offer, allowingImages: true, reviewingText: false)
        #expect(h.session.remote.consentsToImages)
        #expect(!h.session.remote.reviewsText)

        // The fixture has no settings control: visual help with one image.
        await h.submit("find the settings icon")
        let approval = try #require(h.session.approval)
        #expect(approval.kind == .payload)
        #expect(approval.image != nil)
        #expect(approval.id & (1 << 63) == 0, "the engine's own payload approval")
        #expect(assistant.calls("submit").isEmpty)
        #expect(await provider.receivedBodies.isEmpty)
        h.session.reject(approval)
        await h.session.settle()
        #expect(await provider.receivedBodies.isEmpty)
    }

    @Test("Model goals ask for a fresh window image per request only with image consent, and each image waits for approval")
    func goalImagesFollowImageConsent() async throws {
        let source = SolidImageSource()
        let (h, assistant, provider) = try await harness(images: true, imageSource: source)
        let offer = try #require(h.session.remote.consentOffer)
        try await h.session.grantConsent(offer, allowingImages: false, reviewingText: false)

        // Text-only consent: a goal over a complete window never captures.
        h.session.submit("where is the gear", modelFirst: true)
        await h.session.settle()
        #expect(source.requests == 0)
        #expect(h.session.approval == nil)
        #expect(await provider.receivedBodies.count == 1)

        // The explicit opt-in: every goal asks for its own new image.
        let upgrade = try #require(h.session.remote.consentOffer)
        try await h.session.grantConsent(upgrade, allowingImages: true, reviewingText: false)
        #expect(h.session.remote.consentsToImages)
        for attempt in 1...2 {
            h.session.submit("where is the gear", modelFirst: true)
            await h.session.settle()
            let approval = try #require(h.session.approval)
            #expect(approval.kind == .payload)
            #expect(approval.image != nil)
            #expect(source.requests == attempt)
            h.session.reject(approval)
            await h.session.settle()
        }
        // The same text without model interpretation stays text-only.
        await h.submit("where is the gear")
        #expect(source.requests == 2)
        #expect(assistant.calls("submit").count == 2, "only the two text-only sends")
        #expect(await provider.receivedBodies.count == 2)
    }

    @Test("The model is told a region is for unlabeled areas and is only ever shown")
    func regionInstructions() {
        #expect(ProposalSchema.instructions.contains("unlabeled icon or area"))
        #expect(ProposalSchema.instructions.contains("never clicked"))
    }
}

/// One solid PNG covering the whole window at the requested geometry.
/// Counts the images it was asked for.
private final class SolidImageSource: CommandImageSource, @unchecked Sendable {
    private let lock = NSLock()
    private var _requests = 0
    var requests: Int { lock.withLock { _requests } }

    func payloadImage(geometry: AccessibilityGeometry, generation: UInt64) async -> CommandPayloadImage? {
        lock.withLock { _requests += 1 }
        guard let png = ModelVerification.solidPNG(red: 0, green: 1, blue: 0, size: 8) else { return nil }
        return CommandPayloadImage(image: ApprovedImage(data: png, format: .png, pixelWidth: 8, pixelHeight: 8),
                                   geometryRevision: geometry.revision)
    }
}
