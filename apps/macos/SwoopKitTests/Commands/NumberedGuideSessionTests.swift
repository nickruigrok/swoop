import CoreGraphics
import Foundation
import Testing
@testable import SwoopKit

/// Numbered Guide highlights through the session: from the Accessibility
/// tree through the production payload, coordinator and validator to the
/// portable core and back, then kept current or cleared. No image, network
/// or permission; input observation is a fake source.
@MainActor
@Suite("Numbered highlights: Guide session")
struct NumberedGuideSessionTests {
    private static let request = "compare the search field, Filters and the privacy policy"
    private static let addressLink = "example.invalid/help"
    private nonisolated static let note = "1 searches, 2 filters"

    /// The model's note as the panel shows it with the current highlight.
    private static func shownNote(_ h: CommandHarness) -> String? {
        h.session.status.displayedExplanation(with: h.session.highlight)
    }

    private static func selection(numbered: Bool = true) -> ModelSelection {
        let date = Date(timeIntervalSince1970: 0)
        return ModelSelection(connectionID: ScriptedRemote.connection.id, modelID: ModelID("scripted-proposals")!,
                              capabilities: ModelCapabilities(structuredProposals: .verified(on: date), imageInput: .unsupported,
                                                              numberedHighlights: numbered ? .verified(on: date) : .unsupported))
    }

    /// A numbered highlight of `labels` (nil names the unlabeled link), or a
    /// single highlight of the first when `single`.
    private nonisolated static func answer(_ labels: [String?], single: Bool = false) -> @Sendable (ProviderRequestDraft) -> String {
        { draft in
            let ids = labels.map { label in
                (label.map { DraftAnsweringAssistant.id(of: $0, in: draft) } ?? draft.elements.first { $0.role == "link" && $0.label == nil }?.id) ?? "e99"
            }
            let element = single ? "\"\(ids[0])\"" : "[" + ids.map { "\"\($0)\"" }.joined(separator: ",") + "]"
            return #"{"kind":"highlight","element_id":\#(element),"direction":null,"region":null,"text_ref":null,"message":"\#(note)"}"#
        }
    }

    private func harness(takeover: Bool = true, numbered: Bool = true, mode: CommandMode = .guide,
                         capabilities: CapabilitySnapshot = CommandHarness.capabilities,
                         answer: @escaping @Sendable (ProviderRequestDraft) -> String) async throws -> (CommandHarness, DraftAnsweringAssistant) {
        let assistant = DraftAnsweringAssistant(answer: answer)
        let h = try CommandHarness(takeover: takeover, assistant: assistant)
        _ = HighlightOnlyControls(in: h.scene)
        let f = AXFixtureScene.windowFrame
        _ = h.scene.backend.add("AXLink", in: h.scene.window, frame: CGRect(x: f.minX + 220, y: f.minY + 90, width: 120, height: 20),
                            title: Self.addressLink, settable: ["AXFocused"], actions: ["AXPress"])
        if mode == .act { await h.startActing() } else { await h.start(capabilities: capabilities) }
        await h.session.selectModel(ScriptedRemote.connection, Self.selection(numbered: numbered), signedIn: true)
        try await h.grantConsent()
        return (h, assistant)
    }

    @Test("A comparison numbers each control in the model's order, from one snapshot, and never acts")
    func numbered() async throws {
        let (h, assistant) = try await harness(answer: Self.answer(["Search", "Filters", "Privacy policy"]))
        h.session.submit(Self.request, modelFirst: true)
        await h.session.settle()

        let draft = try #require(assistant.drafts.first)
        #expect(draft.allowsNumberedHighlights)
        let highlight = try #require(h.session.highlight)
        #expect(highlight.label == "Search" && highlight.role == .searchField)
        #expect(highlight.numbered.map(\.label) == ["Filters", "Privacy policy"])
        #expect(highlight.numbered.map(\.role) == [.menuButton, .link])
        #expect(highlight.isModelProposed && !highlight.isVisualEstimate && highlight.canDraw)
        let window = CGRect(origin: .zero, size: AXFixtureScene.windowFrame.size)
        #expect(highlight.numbered.allSatisfy { window.intersects($0.bounds) && !$0.bounds.isEmpty })
        #expect(Set(highlight.numbered.map(\.elementID)).count == 2 && !highlight.numbered.contains { $0.elementID == highlight.elementID })
        #expect(h.session.status.modelExplanation == Self.note && Self.shownNote(h) == Self.note)
        #expect(h.session.approval == nil)
        #expect(h.accessibility.performs == 0)
        #expect(h.mutations.isEmpty)
    }

    @Test("A link caption withheld from the model stays withheld in the numbered list")
    func withheldLinkLabel() async throws {
        let (h, assistant) = try await harness(answer: Self.answer(["Filters", nil]))
        h.session.submit(Self.request, modelFirst: true)
        await h.session.settle()
        let draft = try #require(assistant.drafts.first)
        #expect(!draft.elements.contains { $0.label?.contains("example.invalid") == true })
        let highlight = try #require(h.session.highlight)
        #expect(highlight.numbered.count == 1)
        #expect(highlight.numbered[0].role == .link && highlight.numbered[0].label == nil)
    }

    @Test("A scroll in the window clears the numbered highlight for good")
    func scrollClears() async throws {
        let (h, _) = try await harness(answer: Self.answer(["Search", "Filters"]))
        h.session.submit(Self.request, modelFirst: true)
        await h.session.settle()
        #expect(h.session.highlight?.numbered.count == 1)
        h.physicalInput(.scroll)
        #expect(await eventually { h.session.highlight == nil })
        #expect(Self.shownNote(h) == nil)
        #expect(h.session.status.isActive)
        #expect(h.accessibility.performs == 0)
    }

    @Test("A scroll whose notice was coalesced away clears it at the next periodic check")
    func coalescedScrollNotice() async throws {
        let (h, _) = try await harness(answer: Self.answer(["Search", "Filters"]))
        // An idle scroll before the request takes the notice slot for this instant.
        h.physicalInput(.scroll)
        await h.session.settle()
        h.session.submit(Self.request, modelFirst: true)
        await h.session.settle()
        #expect(h.session.highlight?.numbered.count == 1)
        h.physicalInput(.scroll) // Same instant: no notice is sent.
        await h.session.settle()
        #expect(h.session.highlight?.numbered.count == 1)
        h.session.revalidateNumberedHighlight() // The app's window check.
        #expect(h.session.highlight == nil)
        #expect(Self.shownNote(h) == nil)
        #expect(h.accessibility.performs == 0)
    }

    @Test("A click with no notice, or Page Down or Space, clears it; pointer travel and the panel do not")
    func clicksAndKeys() async throws {
        let (clicked, _) = try await harness(answer: Self.answer(["Search", "Filters"]))
        clicked.session.submit(Self.request, modelFirst: true)
        await clicked.session.settle()
        clicked.physicalInput(.pointerMove)
        clicked.physicalInput(.pointerButton, process: AXFixtureScene.ownPID)
        clicked.physicalInput(.key, process: AXFixtureScene.ownPID)
        await clicked.session.settle()
        clicked.session.revalidateNumberedHighlight()
        #expect(clicked.session.highlight?.numbered.count == 1)
        // An idle click in the window sends no notice at all; the check catches it.
        clicked.physicalInput(.pointerButton)
        await clicked.session.settle()
        clicked.session.revalidateNumberedHighlight()
        #expect(clicked.session.highlight == nil)

        // A page key in the window: the typing notice clears it at once.
        let (typed, _) = try await harness(answer: Self.answer(["Search", "Filters"]))
        typed.session.submit(Self.request, modelFirst: true)
        await typed.session.settle()
        #expect(typed.session.highlight?.numbered.count == 1)
        typed.physicalInput(.key)
        #expect(await eventually { typed.session.highlight == nil })
        #expect(typed.session.status.isActive && typed.accessibility.performs == 0)
    }

    @Test("Input before the next answer's snapshot never numbers it from a stale read")
    func clickBeforeAnswer() async throws {
        let (h, _) = try await harness(answer: Self.answer(["Search", "Filters"]))
        h.session.submit(Self.request, modelFirst: true)
        await h.session.settle()
        #expect(h.session.highlight?.numbered.count == 1)
        // A click whose notice was lost, then a new answer: the old badges go
        // when the new snapshot is read; the new ones come from that snapshot.
        h.physicalInput(.pointerButton)
        await h.session.settle()
        h.session.submit(Self.request, modelFirst: true)
        await h.session.settle()
        #expect(h.session.highlight?.numbered.count == 1)
        h.session.revalidateNumberedHighlight()
        #expect(h.session.highlight?.numbered.count == 1)
    }

    @Test("A changed or unavailable model clears it even while numbered highlights stay verified")
    func modelChange() async throws {
        let (h, _) = try await harness(answer: Self.answer(["Search", "Filters"]))
        h.session.submit(Self.request, modelFirst: true)
        await h.session.settle()
        #expect(h.session.highlight?.numbered.isEmpty == false)
        await h.session.selectModel(ScriptedRemote.connection, Self.selection(), signedIn: false)
        #expect(h.session.highlight == nil)
        #expect(Self.shownNote(h) == nil)

        let (other, _) = try await harness(answer: Self.answer(["Search", "Filters"]))
        other.session.submit(Self.request, modelFirst: true)
        await other.session.settle()
        #expect(other.session.highlight?.numbered.isEmpty == false)
        let date = Date(timeIntervalSince1970: 0)
        let next = ModelSelection(connectionID: ScriptedRemote.connection.id, modelID: ModelID("other-model")!,
                                  capabilities: ModelCapabilities(structuredProposals: .verified(on: date), imageInput: .unsupported,
                                                                  numberedHighlights: .verified(on: date)))
        await other.session.selectModel(ScriptedRemote.connection, next, signedIn: true)
        #expect(other.session.highlight == nil)
        #expect(Self.shownNote(other) == nil)
    }

    @Test("Shown without the overlay, a numbered answer keeps a withheld link caption withheld")
    func textOnlyWithheldLabel() async throws {
        var capabilities = CommandHarness.capabilities
        capabilities[.overlayPositioning] = .unsupported
        let (h, _) = try await harness(capabilities: capabilities, answer: Self.answer([nil, "Filters"]))
        h.session.submit(Self.request, modelFirst: true)
        await h.session.settle()
        let highlight = try #require(h.session.highlight)
        // The whole list, for the panel's text; never drawn.
        #expect(highlight.textOnly && !highlight.canDraw)
        #expect(highlight.role == .link && highlight.label == nil)
        #expect(highlight.numbered.map(\.label) == ["Filters"] && highlight.numbered.map(\.role) == [.menuButton])
        #expect(Self.shownNote(h) == Self.note)
        #expect(h.accessibility.performs == 0)
    }

    @Test("Without the overlay, all four controls are listed in order, with the note, and input still clears them")
    func textOnlyFullList() async throws {
        var capabilities = CommandHarness.capabilities
        capabilities[.overlayPositioning] = .unsupported
        let (h, _) = try await harness(capabilities: capabilities, answer: Self.answer(["Search", nil, "Filters", "Privacy policy"]))
        h.session.submit(Self.request, modelFirst: true)
        await h.session.settle()
        let highlight = try #require(h.session.highlight)
        #expect(highlight.textOnly && !highlight.canDraw)
        #expect(highlight.label == "Search" && highlight.role == .searchField)
        #expect(highlight.numbered.map(\.label) == [nil, "Filters", "Privacy policy"])
        #expect(highlight.numbered.map(\.role) == [.link, .menuButton, .link])
        #expect(Self.shownNote(h) == Self.note)
        #expect(h.session.approval == nil && h.accessibility.performs == 0 && h.mutations.isEmpty)

        // Text that names the controls goes stale with them, exactly as the badges do.
        h.physicalInput(.scroll)
        #expect(await eventually { h.session.highlight == nil })
        #expect(Self.shownNote(h) == nil)
        #expect(h.session.status.isActive)
    }

    @Test("The note of a numbered answer goes with its list, without a new status that could be read aloud")
    func noteFollowsList() async throws {
        let (h, _) = try await harness(answer: Self.answer(["Search", "Filters"]))
        h.session.submit(Self.request, modelFirst: true)
        await h.session.settle()
        #expect(h.session.highlight?.numbered.count == 1)
        #expect(Self.shownNote(h) == Self.note)
        let shown = h.session.status
        #expect(VoiceConversationResponse(status: shown, id: 1) == nil)

        h.physicalInput(.scroll)
        #expect(await eventually { h.session.highlight == nil })
        #expect(Self.shownNote(h) == nil)
        // Hidden, not cleared: the status is unchanged, so nothing new is published or spoken.
        #expect(h.session.status == shown)
        #expect(h.session.status.modelExplanation == Self.note)
        #expect(VoiceConversationResponse(status: h.session.status, id: 2) == nil)
    }

    @Test("A numbered answer's note is shown only with that answer's own list; any other note as before")
    func noteBinding() {
        var status = CommandStatus()
        status.state = .ready
        status.reason = .located
        status.modelExplanation = Self.note
        status.explainedNumberedList = 7
        var single = CommandHighlight(elementID: 1, bounds: CGRect(x: 10, y: 10, width: 40, height: 20), geometryRevision: 1,
                                      windowFrame: AXFixtureScene.windowFrame, textOnly: false, isModelProposed: true,
                                      isVisualEstimate: false, isTentative: false)
        var numbered = single
        numbered.numbered = [.init(elementID: 2, bounds: CGRect(x: 60, y: 10, width: 40, height: 20), label: "Filters", role: .menuButton)]
        numbered.numberedList = 7
        #expect(status.displayedExplanation(with: numbered) == Self.note)
        var textOnly = numbered
        textOnly.textOnly = true
        #expect(status.displayedExplanation(with: textOnly) == Self.note && !textOnly.canDraw)
        // Fell back to one highlight, hidden, or another answer's list: no note.
        #expect(status.displayedExplanation(with: single) == nil)
        #expect(status.displayedExplanation(with: nil) == nil)
        var other = numbered
        other.numberedList = 8
        #expect(status.displayedExplanation(with: other) == nil)
        // Never readable aloud either way.
        #expect(VoiceConversationResponse(status: status, id: 1) == nil)

        // An ordinary note does not depend on the highlight.
        status.explainedNumberedList = nil
        #expect(status.displayedExplanation(with: nil) == Self.note)
        single.numberedList = nil
        #expect(status.displayedExplanation(with: single) == Self.note)
        status.modelExplanation = ""
        #expect(status.displayedExplanation(with: single) == nil)
    }

    @Test("A newer answer's note is never hidden by an earlier list")
    func newerNote() async throws {
        let (h, _) = try await harness { draft in
            draft.instruction.hasPrefix("only")
                ? Self.answer(["Filters"], single: true)(draft)
                : Self.answer(["Search", "Filters"])(draft)
        }
        h.session.submit(Self.request, modelFirst: true)
        await h.session.settle()
        #expect(h.session.highlight?.numbered.count == 1 && Self.shownNote(h) == Self.note)
        h.session.submit("only the filters", modelFirst: true)
        await h.session.settle()
        #expect(h.session.highlight?.numbered.isEmpty == true && h.session.highlight?.label == "Filters")
        #expect(Self.shownNote(h) == Self.note)
        h.session.submit(Self.request, modelFirst: true)
        await h.session.settle()
        #expect(h.session.highlight?.numbered.count == 1 && Self.shownNote(h) == Self.note)
    }

    @Test("A single highlight is unchanged: same list form allowed, no numbering, and a scroll leaves it")
    func singleUnchanged() async throws {
        let (h, _) = try await harness(answer: Self.answer(["Filters"], single: true))
        h.session.submit(Self.request, modelFirst: true)
        await h.session.settle()
        let highlight = try #require(h.session.highlight)
        #expect(highlight.numbered.isEmpty && highlight.label == "Filters")
        #expect(Self.shownNote(h) == Self.note)
        h.physicalInput(.scroll)
        #expect(!(await eventually(timeout: .milliseconds(200)) { h.session.highlight == nil }))
        h.physicalInput(.pointerButton)
        h.physicalInput(.key)
        await h.session.settle()
        h.session.revalidateNumberedHighlight()
        #expect(h.session.highlight?.label == "Filters")
        #expect(Self.shownNote(h) == Self.note)
    }

    @Test("Lost input observation or a lost capability hides it; a capability refresh re-checks it")
    func lossOfValidity() async throws {
        let (h, _) = try await harness(answer: Self.answer(["Search", "Filters"]))
        h.session.submit(Self.request, modelFirst: true)
        await h.session.settle()
        #expect(h.session.highlight?.numbered.isEmpty == false)
        h.input.loseReliability()
        h.session.updateCapabilities(CommandHarness.capabilities)
        #expect(h.session.highlight == nil)
        #expect(Self.shownNote(h) == nil)

        let (other, _) = try await harness(answer: Self.answer(["Search", "Filters"]))
        other.session.submit(Self.request, modelFirst: true)
        await other.session.settle()
        #expect(other.session.highlight?.numbered.isEmpty == false)
        await other.session.selectModel(ScriptedRemote.connection, Self.selection(numbered: false), signedIn: true)
        #expect(other.session.highlight == nil)
    }

    @Test("A window move, Stop and shutdown clear it")
    func lifecycle() async throws {
        let (moved, _) = try await harness(answer: Self.answer(["Search", "Filters"]))
        moved.session.submit(Self.request, modelFirst: true)
        await moved.session.settle()
        #expect(moved.session.highlight?.numbered.isEmpty == false)
        await moved.session.updateGeometry(AccessibilityGeometry(revision: 2, frame: AXFixtureScene.windowFrame.offsetBy(dx: 10, dy: 0)))
        #expect(moved.session.highlight == nil)
        #expect(Self.shownNote(moved) == nil)

        let (stopped, _) = try await harness(answer: Self.answer(["Search", "Filters"]))
        stopped.session.submit(Self.request, modelFirst: true)
        await stopped.session.settle()
        #expect(stopped.session.highlight?.numbered.isEmpty == false)
        stopped.session.stop()
        #expect(stopped.session.highlight == nil)
        #expect(Self.shownNote(stopped) == nil)

        let (shut, _) = try await harness(answer: Self.answer(["Search", "Filters"]))
        shut.session.submit(Self.request, modelFirst: true)
        await shut.session.settle()
        #expect(shut.session.highlight?.numbered.isEmpty == false)
        shut.session.shutdown()
        #expect(shut.session.highlight == nil)
    }

    @Test("Not offered without a verified model, without input observation or in Act; a list is then rejected")
    func notOffered() async throws {
        for (takeover, numbered, mode) in [(true, false, CommandMode.guide), (false, true, .guide), (true, true, .act)] {
            let (h, assistant) = try await harness(takeover: takeover, numbered: numbered, mode: mode,
                                                   answer: Self.answer(["Search", "Filters"]))
            h.session.submit(Self.request, modelFirst: true)
            await h.session.settle()
            let draft = try #require(assistant.drafts.first)
            #expect(!draft.allowsNumberedHighlights)
            #expect(h.session.highlight == nil)
            #expect(h.session.status.providerFailure == .invalidResponse(.invalidValue))
            #expect(h.accessibility.performs == 0)
        }
    }
}
