import CoreGraphics
import Foundation
import Testing
@testable import SwoopKit

/// Text-only remote Guide over the synthetic window with check boxes, radio
/// buttons, links, tabs and switches: from the Accessibility tree through the
/// production payload, coordinator and proposal validator to the portable
/// core and back to a highlight. No image, input, network or permission.
@MainActor
@Suite("Highlight-only controls: text-only Guide end to end")
struct HighlightOnlyGuideTests {
    private static let request = "which option keeps me signed in"

    private func harness(mode: CommandMode = .guide, answer: @escaping @Sendable (ProviderRequestDraft) -> String)
        async throws -> (CommandHarness, DraftAnsweringAssistant, HighlightOnlyControls) {
        let assistant = DraftAnsweringAssistant(answer: answer)
        let h = try CommandHarness(assistant: assistant)
        let controls = HighlightOnlyControls(in: h.scene)
        if mode == .act { await h.startActing() } else { await h.start() }
        await h.session.selectModel(ScriptedRemote.connection, ScriptedRemote.selection(), signedIn: true)
        try await h.grantConsent()
        #expect(!h.session.remote.consentsToImages, "text only")
        return (h, assistant, controls)
    }

    private nonisolated static func answer(_ kind: String, label: String) -> @Sendable (ProviderRequestDraft) -> String {
        { draft in
            draft.priorOutcomes.isEmpty
                ? ScriptedRemote.proposal(kind, element: DraftAnsweringAssistant.id(of: label, in: draft), message: "This one")
                : ScriptedRemote.proposal("done")
        }
    }

    @Test("The model sees each control by role and label, offered only highlight, and Guide points at it", arguments: [
        ("Remember me", AccessibilityRole.checkBox), ("Daily", .radioButton), ("Privacy policy", .link), ("General", .tab),
        ("Wi-Fi", .toggleSwitch),
    ])
    func guideHighlights(label: String, role: AccessibilityRole) async throws {
        let (h, assistant, controls) = try await harness(answer: Self.answer("highlight", label: label))
        await h.submit(Self.request)

        let draft = try #require(assistant.drafts.first)
        #expect(draft.image == nil)
        let names: [String: String] = ["Remember me": "checkBox", "Daily": "radioButton", "Privacy policy": "link",
                                       "General": "tab", "Wi-Fi": "switch"]
        for (described, name) in names {
            let element = try #require(draft.elements.first { $0.label == described }, "\(described)")
            #expect(element.role == name)
            #expect(element.actions == [.highlight])
        }
        #expect(!draft.elements.contains { $0.label == HighlightOnlyControls.linkText })
        #expect(!draft.elements.contains { $0.label == "Password" }, "secure fields are still never described")

        let highlight = try #require(h.session.highlight)
        #expect(highlight.label == label)
        #expect(highlight.role == role)
        #expect(highlight.isModelProposed && !highlight.isVisualEstimate)
        #expect(highlight.canDraw)
        #expect(highlight.bounds.width == 60 && highlight.bounds.height == 24)
        #expect(h.session.status.reason == .located)
        #expect(h.session.status.modelExplanation == "This one")
        #expect(h.session.approval == nil)
        #expect(h.accessibility.performs == 0)
        #expect(h.mutations.isEmpty)
        #expect(controls.forbiddenReads(in: h.scene.backend).isEmpty)
    }

    @Test("A model asking to act on one is refused before the core, in Guide and in Act", arguments: [
        ("press", CommandMode.guide), ("focus", .guide), ("openMenu", .guide), ("press", .act), ("focus", .act), ("confirmField", .act),
    ])
    func actionsRefused(kind: String, mode: CommandMode) async throws {
        let (h, _, _) = try await harness(mode: mode, answer: Self.answer(kind, label: "Remember me"))
        #expect(h.session.status.mode == mode)
        await h.submit(Self.request)
        #expect(h.session.status.reason == .providerInvalidResponse)
        #expect(h.session.status.providerFailure == .invalidResponse(.actionNotOffered))
        #expect(h.session.highlight == nil)
        #expect(h.session.approval == nil)
        #expect(h.accessibility.performs == 0)
        #expect(h.mutations.isEmpty)
    }

    @Test("In Act a highlight is all a model can get: no approval, no dispatch")
    func actOnlyHighlights() async throws {
        let (h, _, _) = try await harness(mode: .act, answer: Self.answer("highlight", label: "Privacy policy"))
        await h.submit("open the privacy policy")
        #expect(h.session.highlight?.role == .link)
        #expect(h.session.highlight?.label == "Privacy policy")
        #expect(h.session.approval == nil)
        #expect(h.accessibility.performs == 0)
        #expect(h.mutations.isEmpty)
    }

    @Test("The bytes sent carry roles and labels, never a checked state, URL or link text")
    func bodyHasNoValues() async throws {
        let provider = ScriptedProvider(steps: [.respond(ScriptedRemote.proposal("unsupported"))])
        let h = try CommandHarness(assistant: ScriptedRemote.coordinator(provider))
        _ = HighlightOnlyControls(in: h.scene)
        await h.start()
        await h.session.selectModel(ScriptedRemote.connection, ScriptedRemote.selection(), signedIn: true)
        try await h.grantConsent()
        h.session.submit(Self.request)
        #expect(await eventually { h.session.status.state == .ready && h.session.status.reason == .modelUnsupported })

        let bodies = await provider.receivedBodies
        #expect(bodies.count == 1)
        let body = String(decoding: bodies[0], as: UTF8.self)
        // The elements travel as a JSON document inside the user content.
        let request = try #require(try JSONSerialization.jsonObject(with: bodies[0]) as? [String: Any])
        let input = try #require((request["input"] as? [[String: Any]])?.first?["content"] as? [[String: Any]])
        let text = try #require(input.compactMap { $0["text"] as? String }.first)
        let context = try #require(try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
        let described = try #require(context["elements"] as? [[String: Any]])
        var roles: [String: String] = [:]
        for element in described {
            guard let role = element["role"] as? String else { continue }
            if let label = element["label"] as? String { roles[label] = role }
            if ["checkBox", "radioButton", "link", "tab", "switch"].contains(role) {
                #expect(element["actions"] as? [String] == ["highlight"])
            }
        }
        #expect(roles["Remember me"] == "checkBox")
        #expect(roles["Daily"] == "radioButton")
        #expect(roles["Privacy policy"] == "link")
        #expect(roles["General"] == "tab")
        #expect(roles["Wi-Fi"] == "switch")
        for forbidden in ["example.invalid", "private-token", HighlightOnlyControls.linkText, "AXValue", "Password", "•••"] {
            #expect(!body.contains(forbidden), "\(forbidden)")
        }
        #expect(h.mutations.isEmpty)
    }
}
