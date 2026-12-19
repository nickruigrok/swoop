import CoreGraphics
import CoreVideo
import Foundation
import os
import Testing
@testable import SwoopKit

// Window images for model goals under continuous capture, end to end:
// the production SessionController, CommandSession and core, the real
// SessionImageSource, VisualGuidanceAcquirer and StreamedVisualFrameSource
// with its ObservationCoordinator and LatestFrameStore, over a synthetic
// window stream and the scripted provider. No screen capture,
// Accessibility, permission, input or network.

private let goal = "where is the gear for the theme"
private let gearArea = #"{"direction":null,"element_id":null,"kind":"highlight","message":"The gear icon.","region":{"height":0.05,"width":0.05,"x":0.9,"y":0.02},"text_ref":null}"#

/// The selected window's stream, scripted: a start delivers one complete
/// frame of the window at 2x (as ScreenCaptureKit does), `change()` delivers
/// another, and a stop releases every buffer. Frames carry presentation
/// times from a deterministic host clock the source reads too.
final class SyntheticWindowStream: CaptureStreamControlling, @unchecked Sendable {
    private struct State {
        var clock: SessionClock?
        var frames: LatestFrameStore?
        var onSample: (@Sendable (CapturedSample) -> Void)?
        var unsupported = false
        var starts = 0
        var stops = 0
        var sequence: UInt64 = 0
        var time: UInt64 = 0
        var host: UInt64 = 1_000
    }

    private let state = OSAllocatedUnfairLock(uncheckedState: State())

    /// The host clock, one tick per read.
    func hostNow() -> UInt64 { state.withLockUnchecked { $0.host += 1; return $0.host } }

    var starts: Int { state.withLockUnchecked { $0.starts } }
    var stops: Int { state.withLockUnchecked { $0.stops } }
    /// The window can't be streamed (for example it is not in the shareable content).
    var unsupported: Bool {
        get { state.withLockUnchecked { $0.unsupported } }
        set { state.withLockUnchecked { $0.unsupported = newValue } }
    }

    func attach(clock: SessionClock, frames: LatestFrameStore, onSample: @escaping @Sendable (CapturedSample) -> Void) throws {
        try state.withLockUnchecked { state in
            if state.unsupported { throw CoreError.unavailable }
            state.clock = clock
            state.frames = frames
            state.onSample = onSample
        }
    }

    func startCapture() async throws {
        state.withLockUnchecked { $0.starts += 1 }
        change()
    }

    func stopCapture() async {
        state.withLockUnchecked { $0.stops += 1; return $0.frames }?.releaseAll()
    }

    /// New pixels of the whole window, stored and then reported.
    /// - Parameter unknownDamage: The sample carries no damage metadata, so
    ///   the core treats it as a full candidate at once rather than as motion
    ///   it defers until the window settles.
    func change(unknownDamage: Bool = false) {
        let size = try! CoreEngine.recommendedCaptureSize(windowSize: SessionHarness.window.bounds.size, scale: 2)
        let (sample, frames, onSample) = state.withLockUnchecked { state in
            state.sequence += 1
            state.time = max(state.time + 1, state.clock?.now() ?? 0)
            let content = PixelRect(x: 0, y: 0, width: size.width, height: size.height)
            return (CapturedSample(sequence: state.sequence, captureTime: state.time, status: .complete, pixelWidth: size.width,
                                   pixelHeight: size.height, contentRect: content, dirtyRects: unknownDamage ? nil : [content]),
                    state.frames, state.onSample)
        }
        var buffer: CVPixelBuffer?
        guard CVPixelBufferCreate(nil, Int(size.width), Int(size.height), kCVPixelFormatType_32BGRA, nil, &buffer) == kCVReturnSuccess,
              let buffer else { return }
        frames?.replacePending(sequence: sample.sequence, buffer: buffer, presentationTime: hostNow())
        onSample?(sample)
    }
}

@MainActor
@Suite("Session controller: streamed window images for model goals")
struct SessionGoalImageStreamTests {
    private func imageGoal(_ h: VisualHarness) async throws -> CommandApproval {
        await h.start()
        h.controller.setModelFirst(true)
        await h.submit(goal)
        let prompt = try #require(h.controller.consentPrompt)
        #expect(h.windowStream.starts == 0, "nothing streams before consent")
        await h.controller.allowRemoteAndSend(prompt, allowingImages: true, reviewingText: false)
        await h.settle()
        #expect(h.controller.goalImagesEnabled)
        return try #require(h.command.approval)
    }

    /// Window images on, then continuous capture on, with no step pending.
    private func continuous(_ h: VisualHarness) async throws {
        let first = try await imageGoal(h)
        h.controller.reject(first)
        await h.settle()
        h.controller.setContinuousCapture(true)
        #expect(h.controller.continuousCapture)
    }

    private func eventually(_ condition: () async -> Bool) async -> Bool {
        for _ in 0..<300 {
            if await condition() { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return await condition()
    }

    @Test("By default window images take one screenshot per step and nothing streams; continuous capture is a separate opt-in")
    func screenshotsByDefault() async throws {
        let h = VisualHarness(streaming: true)
        let stream = try #require(h.goalStream)
        let first = try await imageGoal(h)
        #expect(first.image != nil)
        #expect(h.frames.captures == 1)
        #expect(!h.controller.continuousCapture)
        #expect(h.controller.canChangeContinuousCapture)
        h.controller.reject(first)
        await h.settle()
        await h.submit(goal)
        #expect(try #require(h.command.approval).image != nil)
        #expect(h.frames.captures == 2)
        #expect(h.windowStream.starts == 0)
        #expect(await stream.isStreaming == false)
        #expect(!h.controller.continuousCaptureActive)
    }

    @Test("Continuous capture states its idle time, serves only frames taken during each step, keeps every image under review, shows while the stream runs and stops at once when turned off")
    func continuousCaptureStreams() async throws {
        let h = VisualHarness(steps: [.respond(gearArea)], streaming: true)
        let stream = try #require(h.goalStream)
        try await continuous(h)
        #expect(h.controller.continuousCaptureIdle == .seconds(20))
        #expect(h.controller.notice?.contains("20 seconds") == true)
        #expect(h.windowStream.starts == 0, "turning it on captures nothing by itself")
        #expect(!h.controller.continuousCaptureActive)

        await h.submit(goal)
        let streamed = try #require(h.command.approval)
        #expect(streamed.kind == .payload)
        #expect(streamed.image != nil)
        #expect(h.frames.captures == 1, "from the stream, not a screenshot")
        #expect(h.windowStream.starts == 1)
        #expect(await eventually { h.controller.continuousCaptureActive })
        #expect(await h.remote.bodies.isEmpty, "nothing is sent before the image is approved")
        await h.controller.approve(streamed)
        await h.settle()
        let bodies = await h.remote.bodies
        #expect(bodies.count == 1)
        #expect(String(decoding: try #require(bodies.first), as: UTF8.self).contains("input_image"))

        // The window did not change: a fresh screenshot, never the earlier frame.
        await h.submit(goal)
        let still = try #require(h.command.approval)
        #expect(still.image != nil)
        #expect(still.id != streamed.id)
        #expect(h.frames.captures == 2)
        h.controller.reject(still)
        await h.settle()

        // Deliver one fresh frame after retention starts and before acquisition.
        // Omit damage metadata so motion settling cannot race the stale-frame timeout.
        let window = h.windowStream
        let changes = OSAllocatedUnfairLock(initialState: 0)
        await stream.setHooks(.init(beforeAcquire: {
            guard changes.withLock({ $0 += 1; return $0 }) == 1 else { return }
            window.change(unknownDamage: true)
        }))
        await h.submit(goal)
        await stream.setHooks(.init())
        #expect(changes.withLock { $0 } == 1, "one step, one change")
        let changed = try #require(h.command.approval)
        #expect(changed.image != nil)
        #expect(h.frames.captures == 2)
        #expect(await stream.counters.framesCopied == 2)
        #expect(h.windowStream.starts == 1, "one stream for the whole task")
        h.controller.reject(changed)
        await h.settle()
        #expect(await h.remote.bodies.count == 1, "rejected images are never sent")

        // Off: the stream stops at once and nothing is kept; window images stay on.
        h.controller.setContinuousCapture(false)
        #expect(await eventually { await stream.isStreaming == false })
        #expect(await eventually { !h.controller.continuousCaptureActive })
        #expect(await stream.retainedImages == 0)
        #expect(h.windowStream.stops >= 1)
        #expect(h.controller.goalImagesEnabled)
        #expect(h.remote.transport.requests == 0)
    }

    @Test("Turning window images off or losing Screen Recording turns continuous capture off, and it stays off")
    func scopeChangesResetContinuousCapture() async throws {
        let h = VisualHarness(streaming: true)
        let stream = try #require(h.goalStream)
        try await continuous(h)
        await h.submit(goal)
        h.controller.reject(try #require(h.command.approval))
        await h.settle()
        #expect(await stream.isStreaming)

        await h.controller.setGoalImages(false)
        await h.settle()
        #expect(!h.controller.continuousCapture)
        #expect(await eventually { await stream.isStreaming == false })
        await h.controller.setGoalImages(true)
        await h.settle()
        #expect(h.controller.goalImagesEnabled)
        #expect(!h.controller.continuousCapture, "a new opt-in is needed")

        h.controller.setContinuousCapture(true)
        #expect(h.controller.continuousCapture)
        h.inputs.screenRecordingGranted = false
        h.frames.permission = false
        h.controller.refreshCapabilities()
        await h.settle()
        #expect(!h.controller.continuousCapture)
        #expect(h.controller.notice?.contains("Screen Recording") == true)
        h.controller.setContinuousCapture(true)
        #expect(!h.controller.continuousCapture, "not without Screen Recording")
    }

    @Test("Refreshing Accessibility preserves an existing capture choice but cannot authorize a new one")
    func observationRefreshPreservesOptIn() async throws {
        let h = VisualHarness(streaming: true)
        let stream = try #require(h.goalStream)
        try await continuous(h)
        let offer = try #require(h.command.remote.consentOffer)
        h.privacy.resetObservations()
        #expect(h.privacy.remoteRefusal == .unchecked)
        // Publish a remote change while the new window observation is pending.
        try await h.command.grantConsent(offer, allowingImages: true, reviewingText: !h.command.remote.reviewsText)
        #expect(h.controller.continuousCapture)
        #expect(stream.isArmed)
        #expect(!stream.isCapturing)
        h.controller.setContinuousCapture(false)
        h.controller.setContinuousCapture(true)
        #expect(!h.controller.continuousCapture)
        #expect(!stream.isArmed)
    }

    @Test("A model switch held on the remote queue during the idle time turns continuous capture off at once, can't be turned on meanwhile and never restarts by itself")
    func heldModelSwitchStopsCapture() async throws {
        let h = VisualHarness(streaming: true)
        let stream = try #require(h.goalStream)
        try await continuous(h)
        await h.submit(goal)
        h.controller.reject(try #require(h.command.approval))
        await h.settle()
        #expect(await stream.isStreaming)
        #expect(stream.isCapturing, "in its idle time")
        let id = h.remote.connections.connections[0].id

        h.gated.holdSelections()
        await h.remote.connections.select(id, model: SessionRemoteFixture.untestedModel)
        #expect(await eventually { h.gated.isWaiting }, "the new selection waits on the remote queue")
        // The old pair's consent is still recorded until the selection lands;
        // only the withdrawn offer says a switch is under way.
        #expect(h.command.remote.consentsToImages)
        #expect(h.command.remote.consentOffer == nil)
        #expect(!h.controller.continuousCapture)
        #expect(!stream.isArmed)
        #expect(await eventually { await stream.isStreaming == false })
        #expect(await eventually { !h.controller.continuousCaptureActive })
        #expect(await stream.retainedImages == 0)
        #expect(!h.controller.canChangeContinuousCapture)
        h.controller.setContinuousCapture(true)
        #expect(!h.controller.continuousCapture, "not while the switch is applied")
        #expect(!stream.isArmed)

        h.gated.release()
        await h.settle()
        #expect(!h.controller.continuousCapture)
        #expect(!stream.isArmed)

        // Back on the first model with images allowed again: still off until
        // turned on again, and nothing streamed meanwhile.
        await h.remote.connections.select(id, model: SessionRemoteFixture.model)
        await h.settle()
        let offer = try #require(h.command.remote.consentOffer)
        try await h.command.grantConsent(offer, allowingImages: true, reviewingText: false)
        await h.settle()
        #expect(h.controller.goalImagesEnabled)
        #expect(!h.controller.continuousCapture, "a new opt-in is needed")
        #expect(!stream.isArmed)
        #expect(h.windowStream.starts == 1)
        #expect(await stream.isStreaming == false)
        #expect(h.controller.canChangeContinuousCapture)
    }

    @Test("Re-reporting the same model, even held on the remote queue, keeps continuous capture and its stream running")
    func sameModelRefreshKeepsCapture() async throws {
        let h = VisualHarness(streaming: true)
        let stream = try #require(h.goalStream)
        try await continuous(h)
        await h.submit(goal)
        h.controller.reject(try #require(h.command.approval))
        await h.settle()
        #expect(stream.isCapturing, "in its idle time")
        let offer = try #require(h.command.remote.consentOffer)

        // As when account details are re-read: the same pair is reported again.
        h.gated.holdSelections()
        let refresh = Task { await h.controller.syncRemote() }
        #expect(await eventually { h.gated.isWaiting })
        #expect(h.command.remote.consentOffer == offer)
        #expect(h.controller.continuousCapture)
        #expect(stream.isArmed)
        #expect(await stream.isStreaming)
        h.gated.release()
        await refresh.value
        await h.settle()
        #expect(h.command.remote.consentOffer == offer)
        #expect(h.controller.continuousCapture)
        #expect(stream.isArmed)
        #expect(await stream.isStreaming)
        #expect(h.windowStream.starts == 1)
    }

    /// Continuous capture on and its stream in the idle time after a step,
    /// then a same-model refresh (account details re-read, delivered through
    /// `$planAccounts`) held on the remote queue, so every later selection or
    /// invalidation update waits behind it.
    private func idleBehindHeldRefresh(_ h: VisualHarness) async throws -> StreamedVisualFrameSource {
        let stream = try #require(h.goalStream)
        try await continuous(h)
        await h.submit(goal)
        h.controller.reject(try #require(h.command.approval))
        await h.settle()
        #expect(stream.isCapturing, "in its idle time")
        let offer = try #require(h.command.remote.consentOffer)
        h.gated.holdSelections()
        await h.remote.connections.refresh()
        #expect(await eventually { h.gated.isWaiting }, "the refresh holds the remote queue")
        #expect(h.command.remote.consentOffer == offer)
        #expect(!h.command.remote.isChangingSelection)
        #expect(h.controller.continuousCapture, "the same pair keeps it")
        #expect(stream.isArmed)
        return stream
    }

    @Test("A model switch published behind a held same-model refresh stops continuous capture at once; switching back while it waits (A to B to A) can't turn it on until every queued update landed")
    func switchBehindHeldRefreshStopsCapture() async throws {
        let h = VisualHarness(streaming: true)
        let stream = try await idleBehindHeldRefresh(h)
        let id = h.remote.connections.connections[0].id

        await h.remote.connections.select(id, model: SessionRemoteFixture.untestedModel)
        // The session hasn't started applying the switch: the old pair's offer
        // and consent still stand, yet nothing streams under them.
        #expect(h.command.remote.consentOffer != nil)
        #expect(!h.command.remote.isChangingSelection)
        #expect(!h.controller.continuousCapture)
        #expect(!stream.isArmed)
        #expect(await eventually { await stream.isStreaming == false })
        #expect(await eventually { !h.controller.continuousCaptureActive })
        #expect(await stream.retainedImages == 0)
        #expect(!h.controller.canChangeContinuousCapture)

        await h.remote.connections.select(id, model: SessionRemoteFixture.model)
        #expect(h.remote.connections.selection?.modelID == SessionRemoteFixture.model)
        #expect(!h.controller.canChangeContinuousCapture, "both switches are still queued")
        h.controller.setContinuousCapture(true)
        #expect(!h.controller.continuousCapture)
        #expect(!stream.isArmed)

        h.gated.release()
        await h.settle()
        #expect(!h.controller.continuousCapture)
        #expect(!stream.isArmed)
        #expect(h.windowStream.starts == 1)
        #expect(await stream.isStreaming == false)
    }

    @Test("Losing the plan account, published through $planAccounts behind a held same-plan refresh, stops continuous capture and its idle stream at once")
    func planLossBehindHeldRefreshStopsCapture() async throws {
        // A signed-in plan from an earlier run, read from memory: no Keychain,
        // browser or network.
        let stored = StoredState()
        let plan = stored.addSignedInPlan(select: gptModel)
        let h = VisualHarness(streaming: true, stored: stored)
        let stream = try #require(h.goalStream)
        let connections = h.remote.connections
        try await continuous(h)
        #expect(h.command.remote.connection?.kind == .chatGPTPlan)
        await h.submit(goal)
        h.controller.reject(try #require(h.command.approval))
        await h.settle()
        #expect(stream.isCapturing, "in its idle time")
        let offer = try #require(h.command.remote.consentOffer)

        // The same plan account re-read while signed in: its update holds the
        // remote queue, so every later update waits behind it.
        h.gated.holdSelections()
        await connections.refreshSelectedPlan()
        #expect(await eventually { h.gated.isWaiting }, "the refresh holds the remote queue")
        #expect(h.command.remote.consentOffer == offer)
        #expect(h.controller.continuousCapture, "the same signed-in plan keeps it")
        #expect(stream.isArmed)

        // The account's tokens disappear and the next read finds it signed
        // out. Neither the selection nor any invalidation changes.
        try stored.secrets.delete(.planTokens(plan))
        await connections.refreshSelectedPlan()
        #expect(connections.planAccounts[plan]?.isSignedIn == false)
        #expect(connections.selection?.connectionID == plan)
        #expect(h.gated.isWaiting, "the loss is still queued behind the refresh")
        #expect(h.command.remote.consentOffer == offer, "not applied yet")
        #expect(!h.controller.continuousCapture)
        #expect(!stream.isArmed)
        #expect(await eventually { await stream.isStreaming == false })
        #expect(await eventually { !h.controller.continuousCaptureActive })
        #expect(await stream.retainedImages == 0)
        #expect(!h.controller.canChangeContinuousCapture)

        h.gated.release()
        await h.settle()
        #expect(!h.command.remote.isAvailable)
        #expect(!h.controller.continuousCapture)
        #expect(!stream.isArmed)
        #expect(h.windowStream.starts == 1)
        #expect(h.remote.transport.requests == 0)
    }

    @Test("Losing image support for the same model, published behind a held refresh, stops continuous capture at once")
    func imageLossBehindHeldRefreshStopsCapture() async throws {
        // The proposal check of the re-test fails: the selection keeps its
        // pair but loses verified proposals and images. No invalidation.
        let h = VisualHarness(steps: [.respond("not a proposal")], streaming: true)
        let stream = try await idleBehindHeldRefresh(h)
        let id = h.remote.connections.connections[0].id

        await h.remote.connections.verify(id, model: SessionRemoteFixture.model, includeImage: false)
        let selection = try #require(h.remote.connections.selection)
        #expect(selection.modelID == SessionRemoteFixture.model)
        #expect(!selection.capabilities.imageInput.isVerified)
        #expect(h.command.remote.consentOffer != nil, "not applied yet")
        #expect(!h.controller.continuousCapture)
        #expect(!stream.isArmed)
        #expect(!h.controller.canChangeContinuousCapture)
        #expect(await eventually { await stream.isStreaming == false })

        h.gated.release()
        await h.settle()
        #expect(!h.controller.continuousCapture)
        #expect(!stream.isArmed)
        #expect(h.windowStream.starts == 1)
    }

    @Test("Signing out, removing or replacing the key of the active connection with the selection unchanged stops continuous capture when announced, even behind a held refresh",
          arguments: [ConnectionInvalidation.Reason.signedOut, .connectionRemoved, .credentialReplaced])
    func invalidationBehindHeldRefreshStopsCapture(reason: ConnectionInvalidation.Reason) async throws {
        let h = VisualHarness(streaming: true)
        let stream = try await idleBehindHeldRefresh(h)
        let id = h.remote.connections.connections[0].id
        let selection = h.remote.connections.selection

        let generation = await h.remote.accounts.coordinator.state.generation
        h.remote.connections.invalidations.send(ConnectionInvalidation(reason: reason, generation: generation, connectionID: id))
        #expect(h.remote.connections.selection == selection)
        #expect(h.command.remote.consentsToImages, "consent is revoked only once the queue reaches it")
        #expect(!h.controller.continuousCapture)
        #expect(!stream.isArmed)
        #expect(!h.controller.canChangeContinuousCapture)
        h.controller.setContinuousCapture(true)
        #expect(!h.controller.continuousCapture)
        #expect(await eventually { await stream.isStreaming == false })

        h.gated.release()
        await h.settle()
        #expect(!h.controller.continuousCapture)
        #expect(!stream.isArmed)
        #expect(h.windowStream.starts == 1)
    }

    @Test("With continuous capture off, it can't be turned on while queued remote updates wait, however many are stacked, and can once they landed")
    func offStaysOffWhileUpdatesQueued() async throws {
        let h = VisualHarness(streaming: true)
        let stream = try #require(h.goalStream)
        let first = try await imageGoal(h)
        h.controller.reject(first)
        await h.settle()
        #expect(h.controller.canChangeContinuousCapture)

        h.gated.holdSelections()
        await h.remote.connections.refresh()
        #expect(await eventually { h.gated.isWaiting })
        await h.remote.connections.refresh()
        #expect(!h.controller.canChangeContinuousCapture)
        h.controller.setContinuousCapture(true)
        #expect(!h.controller.continuousCapture)
        #expect(!stream.isArmed)

        h.gated.release()
        await h.settle()
        #expect(h.controller.canChangeContinuousCapture, "same-model refreshes need no new consent")
        h.controller.setContinuousCapture(true)
        #expect(h.controller.continuousCapture)
        #expect(stream.isArmed)
    }

    @Test("A plan account is usable only when present, signed in and granting plan usage; other connections always are")
    func planAvailability() {
        let plan = ProviderConnection(kind: .chatGPTPlan, label: "Plan")
        let scripted = ProviderConnection(kind: .scripted, label: "Scripted")
        let summary = { (signedIn: Bool, usage: Bool) in
            [plan.id: PlanAccountSummary(email: nil, isSignedIn: signedIn, planUsageEnabled: usage)]
        }
        #expect(SessionController.isSignedIn(plan, planAccounts: summary(true, true)))
        #expect(!SessionController.isSignedIn(plan, planAccounts: [:]))
        #expect(!SessionController.isSignedIn(plan, planAccounts: summary(false, true)))
        #expect(!SessionController.isSignedIn(plan, planAccounts: summary(true, false)))
        #expect(SessionController.isSignedIn(scripted, planAccounts: [:]))
    }

    @Test("A secure field in a partial scan stops continuous capture")
    func secureFieldInPartialScanStopsCapture() async throws {
        let h = VisualHarness(streaming: true)
        let stream = try #require(h.goalStream)
        try await continuous(h)
        await h.submit(goal)
        h.controller.reject(try #require(h.command.approval))
        await h.settle()
        #expect(stream.isCapturing)
        h.privacy.observe(AccessibilitySnapshot(scopeID: 1, generation: 1, observationSequence: 1, geometryRevision: 1,
                                                focus: .outsideScope(900), incompleteness: [.unrelatedBranch],
                                                elements: [PrivacyRecordingAccessibility.secureField]))
        #expect(h.privacy.remoteRefusal == .secureField)
        #expect(await h.privacyTick())
        #expect(!h.controller.continuousCapture)
        #expect(!stream.isArmed)
        #expect(await eventually { !stream.isCapturing })
    }

    @Test("A privacy refusal turns continuous capture off and stops the stream")
    func privacyRefusalStopsStream() async throws {
        let h = VisualHarness(streaming: true)
        let stream = try #require(h.goalStream)
        try await continuous(h)
        await h.submit(goal)
        h.controller.reject(try #require(h.command.approval))
        await h.settle()
        #expect(await stream.isStreaming)

        // The engine's query is clean; the image's evidence shows a password field.
        h.window.fault = (from: h.window.snapshots + 2, .secureField)
        await h.submit(goal)
        #expect(h.controller.imageWithheld?.reason == .privacy(.secureField))
        #expect(!h.controller.continuousCapture)
        #expect(await eventually { await stream.isStreaming == false })
        #expect(await eventually { !h.controller.continuousCaptureActive })
        #expect(await stream.retainedImages == 0)
    }

    @Test("Missing Accessibility evidence for a streamed step turns continuous capture off and stops the running stream",
          arguments: [(EvidenceFault.incomplete, 2), (.unreadable, 2), (.incomplete, 3), (.unreadable, 3)])
    func missingEvidenceStopsStream(fault: EvidenceFault, offset: Int) async throws {
        let h = VisualHarness(streaming: true)
        let stream = try #require(h.goalStream)
        try await continuous(h)
        await h.submit(goal)
        h.controller.reject(try #require(h.command.approval))
        await h.settle()
        #expect(await stream.isStreaming)
        #expect(stream.isCapturing, "in its idle time")

        // The engine's query is fine; the image's evidence (before the
        // capture at 2, its revalidation at 3) can't rule out password fields.
        h.window.fault = (from: h.window.snapshots + offset, fault)
        await h.submit(goal)
        #expect(h.command.approval?.image == nil)
        #expect(h.controller.imageWithheld?.reason == .accessibilityEvidence)
        #expect(h.controller.notice == PayloadImageWithholding.accessibilityEvidence.goalStepMessage)
        #expect(!h.controller.continuousCapture)
        #expect(!stream.isArmed)
        #expect(await eventually { await stream.isStreaming == false })
        #expect(await eventually { !h.controller.continuousCaptureActive })
        #expect(await stream.retainedImages == 0)
        #expect(!h.privacyWatchWaiting)
        #expect(await h.remote.bodies.count == 0)
    }

    @Test("An Accessibility read in progress is not a refusal: the privacy watch and window tracking keep continuous capture on")
    func uncheckedDuringRefreshKeepsOptIn() async throws {
        let h = VisualHarness(streaming: true)
        let stream = try #require(h.goalStream)
        try await continuous(h)
        await h.submit(goal)
        h.controller.reject(try #require(h.command.approval))
        await h.settle()
        #expect(await stream.isStreaming)

        // As during every Accessibility read: no checked evidence yet.
        h.privacy.resetObservations()
        #expect(h.privacy.remoteRefusal == .unchecked)
        #expect(await h.privacyTick())
        await h.controller.refreshTarget()
        #expect(await h.privacyTick())
        #expect(h.controller.continuousCapture)
        #expect(stream.isArmed)
        #expect(await stream.isStreaming)

        // The next step reads the window itself and uses the same stream.
        await h.submit(goal)
        #expect(try #require(h.command.approval).image != nil)
        #expect(h.controller.imageWithheld == nil)
        #expect(h.controller.continuousCapture)
        #expect(h.windowStream.starts == 1)
    }

    @Test("Ending the session turns continuous capture off, stops the stream, releases every buffer and then removes the activity handler")
    func shutdownStopsStream() async throws {
        let h = VisualHarness(streaming: true)
        let stream = try #require(h.goalStream)
        try await continuous(h)
        await h.submit(goal)
        #expect(await stream.isStreaming)
        #expect(stream.hasCaptureActivityHandler)
        h.controller.shutdown()
        #expect(!h.controller.continuousCapture)
        #expect(!stream.isArmed)
        await h.controller.goalStreamShutdown?.value
        #expect(await stream.isStreaming == false)
        #expect(!stream.isCapturing)
        #expect(!h.controller.continuousCaptureActive)
        #expect(!stream.hasCaptureActivityHandler)
        #expect(await stream.retainedImages == 0)
        #expect(h.windowStream.stops == 1)
    }

    @Test("The production activity handler holds neither the stream nor the controller: both are released with the session")
    func activityHandlerDoesNotRetain() async throws {
        weak var released: StreamedVisualFrameSource?
        weak var controller: SessionController?
        do {
            let h = VisualHarness(streaming: true)
            released = h.goalStream
            controller = h.controller
            #expect(try #require(h.goalStream).hasCaptureActivityHandler)
        }
        #expect(controller == nil)
        #expect(released == nil, "the handler the controller installed would otherwise keep the stream alive")
    }

    @Test("Secure input while the stream idles between steps turns continuous capture off at the next privacy check")
    func secureInputDuringIdleDisarms() async throws {
        let h = VisualHarness(streaming: true)
        let stream = try #require(h.goalStream)
        try await continuous(h)
        await h.submit(goal)
        h.controller.reject(try #require(h.command.approval))
        await h.settle()
        #expect(stream.isCapturing, "in its idle time")
        #expect(stream.isArmed)

        // No step runs; only the privacy watch sees it.
        h.secureInput.withLock { $0 = true }
        #expect(await h.privacyTick())
        #expect(!h.controller.continuousCapture)
        #expect(!stream.isArmed, "disarmed at detection, not at the next step")
        #expect(h.controller.notice?.contains("A password is being entered") == true)
        await stream.stop()
        #expect(!stream.isCapturing)
        #expect(await stream.retainedImages == 0)
        h.controller.setContinuousCapture(true)
        #expect(!h.controller.continuousCapture, "not while a password is being entered")
    }

    @Test("A window lookup that never returns can't hold back the privacy check: secure input still turns continuous capture off at the next tick")
    func heldLookupDoesNotDelayPrivacyCheck() async throws {
        let h = VisualHarness(streaming: true)
        let stream = try #require(h.goalStream)
        try await continuous(h)
        await h.submit(goal)
        h.controller.reject(try #require(h.command.approval))
        await h.settle()
        #expect(stream.isArmed)

        // Window tracking is stuck inside its lookup.
        let held = SessionLatch()
        h.lookupHold = held
        let refresh = Task { await h.controller.refreshTarget() }
        #expect(await eventuallyTrue { held.isReached })

        h.secureInput.withLock { $0 = true }
        #expect(await h.privacyTick())
        #expect(h.lookupsInFlight == 1, "decided while the lookup is still held")
        #expect(!h.controller.continuousCapture)
        #expect(!stream.isArmed)
        #expect(h.controller.notice?.contains("A password is being entered") == true)
        #expect(!h.privacyWatchWaiting, "the watch ends with continuous capture")

        held.release()
        await refresh.value
        #expect(h.lookupsInFlight == 0)
        #expect(h.command.status.isActive, "window tracking carries on")
        #expect(!h.controller.continuousCapture)
        h.controller.setContinuousCapture(true)
        #expect(!h.controller.continuousCapture, "not while a password is being entered")
        await stream.stop()
        #expect(await stream.retainedImages == 0)
    }

    @Test("The privacy watch runs only while continuous capture is on: not for window images alone, and not once it is off or the session ends")
    func privacyWatchFollowsOptIn() async throws {
        let h = VisualHarness(streaming: true)
        let first = try await imageGoal(h)
        h.controller.reject(first)
        await h.settle()
        #expect(h.controller.goalImagesEnabled)
        #expect(!h.privacyWatchWaiting, "window images alone add no polling")

        h.controller.setContinuousCapture(true)
        #expect(await h.privacyTick())
        #expect(await h.privacyTick())
        #expect(h.controller.continuousCapture, "nothing refused: still on")

        h.controller.setContinuousCapture(false)
        #expect(!h.privacyWatchWaiting, "cancelled at once")
        h.clock.advance(by: VisualHarness.privacyInterval)
        await h.settle()
        #expect(!h.privacyWatchWaiting)

        h.controller.setContinuousCapture(true)
        #expect(await eventuallyTrue { h.privacyWatchWaiting }, "a new opt-in starts one watch")
        h.controller.shutdown()
        #expect(!h.privacyWatchWaiting, "cancelled with the session")
        await h.controller.goalStreamShutdown?.value
    }

    @Test("The privacy watch holds no session: a released controller is freed and its watch ends at the next tick")
    func privacyWatchDoesNotRetain() async throws {
        weak var controller: SessionController?
        let clock: SessionTestClock
        do {
            let h = VisualHarness(streaming: true)
            clock = h.clock
            try await continuous(h)
            #expect(await eventuallyTrue { h.privacyWatchWaiting })
            controller = h.controller
        }
        #expect(controller == nil)
        #expect(clock.hasSleeper(until: clock.now() + VisualHarness.privacyInterval))
        clock.advance(by: VisualHarness.privacyInterval)
        #expect(await eventuallyTrue { !clock.hasSleeper(until: clock.now() + VisualHarness.privacyInterval) })
    }

    @Test("Only window images for model goals can stream: visual help for the settings icon takes one screenshot")
    func visualFallbackTakesScreenshot() async throws {
        let h = VisualHarness(steps: [.respond(gearArea)], streaming: true)
        let stream = try #require(h.goalStream)
        await h.start()
        await h.submit("find the settings icon")
        let prompt = try #require(h.controller.consentPrompt)
        #expect(prompt.purpose == .visualFallback)
        await h.controller.allowRemoteAndSend(prompt, allowingImages: true, reviewingText: false)
        await h.settle()
        #expect(try #require(h.command.approval).image != nil)
        #expect(!h.controller.goalImagesEnabled)
        #expect(!h.controller.canChangeContinuousCapture)
        h.controller.setContinuousCapture(true)
        #expect(!h.controller.continuousCapture)
        #expect(h.frames.captures == 1)
        #expect(h.windowStream.starts == 0)
        #expect(await stream.isStreaming == false)
    }

    @Test("A window that can't be streamed still gets its screenshot for every step")
    func unsupportedStreamTakesScreenshots() async throws {
        let h = VisualHarness(streaming: true)
        let stream = try #require(h.goalStream)
        h.windowStream.unsupported = true
        try await continuous(h)
        #expect(h.frames.captures == 1)
        await h.submit(goal)
        #expect(try #require(h.command.approval).image != nil)
        #expect(h.frames.captures == 2)
        h.controller.reject(try #require(h.command.approval))
        await h.settle()
        await h.submit(goal)
        #expect(try #require(h.command.approval).image != nil)
        #expect(h.frames.captures == 3)
        #expect(h.windowStream.starts == 0)
        #expect(await stream.counters.screenshots == 3, "the step before the opt-in too")
    }
}
