import CoreGraphics
import Foundation
import Testing
@testable import SwoopKit

// Window images for model goals end to end: the production SessionController,
// CommandSession and core, the real SessionImageSource and
// VisualGuidanceAcquirer over the synthetic window and frames of
// SessionVisualFallbackTests, the privacy wrappers and the scripted provider.
// No screen capture, Accessibility, permission, input or network.

private let goal = "where is the gear for the theme"
/// The unlabeled gear, located by the model in the image (normalized).
private let gearArea = #"{"direction":null,"element_id":null,"kind":"highlight","message":"The gear icon.","region":{"height":0.05,"width":0.05,"x":0.9,"y":0.02},"text_ref":null}"#
private let done = sessionProposal("done", message: "Done.")

@MainActor
@Suite("Session controller: window images for model goals")
struct SessionGoalImageTests {
    /// Model interpretation on, then the first goal's consent card.
    private func modelFirstCard(_ h: VisualHarness) async throws -> SessionController.ConsentPrompt {
        await h.start()
        h.controller.setModelFirst(true)
        #expect(h.controller.modelFirst)
        await h.submit(goal)
        let prompt = try #require(h.controller.consentPrompt)
        #expect(prompt.modelFirst)
        #expect(prompt.purpose == .text)
        #expect(h.frames.captures == 0, "nothing is captured before consent")
        #expect(await h.remote.bodies.isEmpty)
        return prompt
    }

    @Test("With the opt-in every goal step captures a fresh image, approved before it is sent, and an unlabeled area is outlined in Guide")
    func goalImagesPerStep() async throws {
        let h = VisualHarness(steps: [.respond(gearArea), .respond(gearArea)])
        let prompt = try await modelFirstCard(h)

        await h.controller.allowRemoteAndSend(prompt, allowingImages: true, reviewingText: false)
        await h.settle()
        #expect(h.command.remote.consentsToImages)
        #expect(h.controller.goalImagesEnabled)
        // A complete snapshot, yet the goal asks for an image: shown exactly, not sent.
        let first = try #require(h.command.approval)
        #expect(first.kind == .payload)
        #expect(first.image != nil)
        #expect(h.frames.captures == 1)
        #expect(await h.remote.bodies.isEmpty, "nothing is sent before the image is approved")

        await h.controller.approve(first)
        await h.settle()
        let bodies = await h.remote.bodies
        #expect(bodies.count == 1)
        #expect(String(decoding: try #require(bodies.first), as: UTF8.self).contains("input_image"))

        // Guidance only: an outline over an area no control describes.
        #expect(h.command.status.mode == .guide)
        let highlight = try #require(h.command.highlight)
        #expect(highlight.isVisualEstimate)
        #expect(highlight.isModelProposed)
        #expect(highlight.elementID == 0)
        #expect(highlight.canDraw)
        let window = SessionHarness.window.bounds
        #expect(highlight.bounds.minX >= window.width * 0.9 - 1 && highlight.bounds.maxX <= window.width + 1)
        #expect(h.controller.visibleHighlight == highlight, "the overlay can place it")
        #expect(CommandStatusView.describe(highlight).hasPrefix("Highlighted: an area of the window"))
        #expect(h.command.approval == nil)

        // The next goal re-plans from a new capture and a new approval; nothing is reused.
        await h.submit(goal)
        #expect(h.controller.consentPrompt == nil)
        let second = try #require(h.command.approval)
        #expect(second.image != nil)
        #expect(second.id != first.id)
        #expect(h.frames.captures == 2)
        h.controller.reject(second)
        await h.settle()
        #expect(await h.remote.bodies.count == 1, "a rejected image is never sent")
        #expect(h.remote.transport.requests == 0)
    }

    @Test("Text-only consent never captures; turning images on is explicit, needs Screen Recording, and turning them off stops capture")
    func explicitOptInAndOut() async throws {
        let h = VisualHarness(steps: [.respond(done), .respond(done)], screenRecording: false)
        let prompt = try await modelFirstCard(h)

        await h.controller.allowRemoteAndSend(prompt, allowingImages: false, reviewingText: true)
        await h.settle()
        #expect(!h.command.remote.consentsToImages)
        #expect(!h.controller.goalImagesEnabled)
        let review = try #require(h.command.approval)
        #expect(review.image == nil)
        #expect(h.frames.captures == 0)
        h.controller.reject(review)
        await h.settle()
        #expect(h.controller.canChangeGoalImages)

        // Screen Recording is off: nothing is granted, captured or sent.
        await h.controller.setGoalImages(true)
        #expect(!h.command.remote.consentsToImages)
        #expect(h.controller.notice == PayloadImageWithholding.screenRecordingRequired.goalImagesMessage)

        h.inputs.screenRecordingGranted = true
        h.frames.permission = true
        await h.controller.setGoalImages(true)
        await h.settle()
        #expect(h.command.remote.consentsToImages)
        #expect(h.controller.goalImagesEnabled)
        #expect(h.command.remote.reviewsText, "the text review choice is kept")
        #expect(h.frames.captures == 0, "turning images on captures nothing by itself")

        await h.submit(goal)
        let withImage = try #require(h.command.approval)
        #expect(withImage.image != nil)
        #expect(h.frames.captures == 1)
        h.controller.reject(withImage)
        await h.settle()

        await h.controller.setGoalImages(false)
        await h.settle()
        #expect(!h.command.remote.consentsToImages)
        #expect(h.command.remote.consentsToText)
        await h.submit(goal)
        let textOnly = try #require(h.command.approval)
        #expect(textOnly.image == nil)
        #expect(h.frames.captures == 1)
        await h.controller.approve(textOnly)
        await h.settle()
        let bodies = await h.remote.bodies
        #expect(bodies.count == 1)
        #expect(!String(decoding: try #require(bodies.first), as: UTF8.self).contains("input_image"))
    }

    @Test("Missing capture permission keeps the image consent card open without a text send")
    func imageConsentNeedsPermission() async throws {
        let h = VisualHarness(steps: [.respond(done)], screenRecording: false)
        let prompt = try await modelFirstCard(h)
        await h.controller.allowRemoteAndSend(prompt, allowingImages: true, reviewingText: false)
        await h.settle()
        #expect(h.controller.consentPrompt == prompt)
        #expect(!h.command.remote.consentsToText)
        #expect(!h.command.remote.consentsToImages)
        #expect(await h.remote.bodies.isEmpty)
    }

    @Test("Losing Screen Recording blocks both the waiting image and subsequent automatic text sends")
    func lostPermissionStopsImageGoals() async throws {
        let h = VisualHarness(steps: [.respond(done)])
        let prompt = try await modelFirstCard(h)
        await h.controller.allowRemoteAndSend(prompt, allowingImages: true, reviewingText: false)
        await h.settle()
        let approval = try #require(h.command.approval)
        #expect(approval.image != nil)
        h.inputs.screenRecordingGranted = false
        h.frames.permission = false
        h.controller.refreshCapabilities()
        await h.settle()
        #expect(h.command.approval == nil)
        await h.controller.approve(approval)
        await h.submit(goal)
        #expect(h.frames.captures == 1)
        #expect(await h.remote.bodies.isEmpty)
    }

    @Test("A step whose image is withheld for privacy says so and captures nothing")
    func withheldStepIsExplained() async throws {
        let h = VisualHarness(steps: [.respond(done)])
        let prompt = try await modelFirstCard(h)
        // The engine's query (snapshot 1 after Allow) is clean; the image's evidence shows a password field.
        h.window.fault = (from: h.window.snapshots + 2, .secureField)
        await h.controller.allowRemoteAndSend(prompt, allowingImages: true, reviewingText: true)
        await h.settle()
        #expect(h.frames.captures == 0)
        #expect(h.controller.imageWithheld?.reason == .privacy(.secureField))
        #expect(h.controller.notice == PayloadImageWithholding.privacy(.secureField).goalStepMessage)
        #expect(h.command.approval == nil)
        #expect(await h.remote.bodies.isEmpty)
    }

    @Test("Stop while an image waits for approval sends nothing and keeps nothing")
    func escapeDuringImageApproval() async throws {
        let h = VisualHarness(steps: [.respond(gearArea)])
        let prompt = try await modelFirstCard(h)
        await h.controller.allowRemoteAndSend(prompt, allowingImages: true, reviewingText: false)
        await h.settle()
        #expect(h.command.approval?.image != nil)
        #expect(h.controller.escape())
        await h.settle()
        #expect(h.command.approval == nil)
        #expect(h.command.highlight == nil)
        #expect(await h.remote.bodies.isEmpty)
        #expect(h.frames.captures == 1)

        // Turning images off while the next image waits for approval drops it.
        await h.submit(goal)
        #expect(h.command.approval?.image != nil)
        #expect(h.controller.canChangeGoalImages, "turning images off is always possible")
        await h.controller.setGoalImages(false)
        await h.settle()
        #expect(!h.command.remote.consentsToImages)
        #expect(h.command.approval == nil)
        #expect(await h.remote.bodies.isEmpty)
        #expect(h.frames.captures == 2)
    }

    @Test("The opt-in is only offered with model interpretation, consent and an image model")
    func optInAvailability() async throws {
        let h = VisualHarness()
        await h.start()
        #expect(!h.controller.canChangeGoalImages, "no consent yet")
        await h.controller.setGoalImages(true)
        #expect(!h.command.remote.consentsToImages)
        #expect(h.frames.captures == 0)
    }

    @Test("A visual estimate without an element is described as an area; labeled targets keep their names")
    func describeAreas() {
        let frame = CGRect(x: 0, y: 0, width: 800, height: 600)
        var area = CommandHighlight(elementID: 0, bounds: CGRect(x: 10, y: 10, width: 20, height: 20), geometryRevision: 1,
                                    windowFrame: frame, textOnly: false, isModelProposed: true, isVisualEstimate: true,
                                    isTentative: false, label: nil, role: nil, direction: nil)
        #expect(CommandStatusView.describe(area)
            == "Highlighted: an area of the window · approximate, from the window image · suggested by the assistant")
        area.elementID = 3
        area.label = "Search"
        area.role = .searchField
        #expect(CommandStatusView.describe(area).hasPrefix("Highlighted: “Search” search field"))
    }
}
