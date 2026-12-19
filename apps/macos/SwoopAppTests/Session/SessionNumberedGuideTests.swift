import CoreGraphics
import Foundation
import Testing
@testable import SwoopKit

// Numbered Guide highlights in the app: the model test's numbered step, the
// request, the visible highlight the overlay draws and the panel text, then
// clearing it. The scripted provider answers; nothing leaves the process.

@MainActor
@Suite("Session controller: numbered Guide highlights")
struct SessionNumberedGuideTests {
    /// The list form of `element_id` as the request body sends it (sorted keys).
    private static let listForm = #""element_id":{"anyOf":[{"type":"string"},{"type":"null"},{"items":{"type":"string"},"type":"array"}]}"#
    private static let compare = #"{"direction":null,"element_id":["e1","e2"],"kind":"highlight","message":"1 searches, 2 shows results","region":null,"text_ref":null}"#

    private func shown(_ remote: SessionRemoteFixture) async throws -> SessionHarness {
        await remote.ready()
        let h = SessionHarness(connections: remote.connections)
        #expect(await h.start())
        await h.submit("Where do I search, and where do the results appear?")
        let prompt = try #require(h.controller.consentPrompt)
        await h.controller.allowRemoteAndSend(prompt, allowingImages: false, reviewingText: false)
        await h.settle()
        return h
    }

    @Test("A verified model numbers two controls; the overlay and panel show the same order; nothing is performed")
    func numbered() async throws {
        let remote = SessionRemoteFixture(steps: [.respond(Self.compare)], numbered: true)
        let h = try await shown(remote)
        #expect(remote.connections.capabilities(remote.connections.selection!.connectionID, model: SessionRemoteFixture.model)
            .numberedHighlights.isVerified)
        let bodies = await remote.bodies
        #expect(bodies.count == 1)
        #expect(String(decoding: bodies[0], as: UTF8.self).contains(Self.listForm))
        let visible = try #require(h.controller.visibleHighlight)
        #expect(visible.label == "Search")
        #expect(visible.numbered.map(\.label) == ["Results"])
        #expect(visible.numbered.first?.bounds == CGRect(x: 10, y: 40, width: 400, height: 300))
        #expect(CommandStatusView.describe(visible).hasPrefix("Highlighted in order: 1. “Search” search field; 2. “Results” scroll area"))
        // The panel's note (CommandStatusView) goes with the list.
        #expect(h.command.status.displayedExplanation(with: h.command.highlight) == "1 searches, 2 shows results")
        #expect(h.accessibility.performed.isEmpty)

        h.input.physical(.scroll, to: SessionHarness.targetPID)
        #expect(await eventually { h.controller.visibleHighlight == nil && h.command.highlight == nil })
        #expect(h.command.status.displayedExplanation(with: h.command.highlight) == nil)
        #expect(h.command.status.modelExplanation != nil) // Kept, so it is never read aloud.
        #expect(h.accessibility.performed.isEmpty)
    }

    @Test("Losing input observation hides it at the next window check")
    func observationLost() async throws {
        let h = try await shown(SessionRemoteFixture(steps: [.respond(Self.compare)], numbered: true))
        #expect(h.controller.visibleHighlight?.numbered.isEmpty == false)
        h.takeover?.stop()
        await h.controller.refreshTarget()
        #expect(h.controller.visibleHighlight == nil)
        #expect(h.command.highlight == nil)
    }

    @Test("Without the numbered test the request asks for one target and a list is rejected")
    func unverified() async throws {
        let remote = SessionRemoteFixture(steps: [.respond(Self.compare)])
        let h = try await shown(remote)
        let bodies = await remote.bodies
        #expect(bodies.count == 1)
        #expect(!String(decoding: bodies[0], as: UTF8.self).contains(Self.listForm))
        #expect(h.controller.visibleHighlight == nil)
        #expect(h.command.status.providerFailure == .invalidResponse(.invalidValue))
        #expect(h.accessibility.performed.isEmpty)
    }
}
