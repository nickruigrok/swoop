import CoreGraphics
import Foundation
import Testing
@testable import SwoopKit

// Remote help through the session: ConnectionsController supplies the
// selection, CommandSession is the only sender, the production
// ProviderCoordinator with the scripted provider answers. Nothing leaves the
// process; `OfflineTransport` would count any network attempt.

private let highlightSearch = sessionProposal("highlight", element: "e1", message: "This one.")
private let openRequest = "where do I change the theme"

@MainActor
@Suite("Session controller: remote help")
struct SessionRemoteTests {
    @Test("Model interpretation uses the same consent and review for familiar commands and free-form goals",
          arguments: ["show me the search field", "I want to narrow these results. Where can I enter a query?"])
    func modelInterpretation(request: String) async throws {
        let remote = SessionRemoteFixture(steps: [.respond(highlightSearch)])
        await remote.ready()
        let h = SessionHarness(connections: remote.connections)
        #expect(await h.start())
        #expect(h.controller.modelFirst)
        await h.submit(request)
        let prompt = try #require(h.controller.consentPrompt)
        #expect(prompt.modelFirst)
        #expect(prompt.request == request)
        #expect(await remote.bodies.isEmpty)
        h.controller.setModelFirst(false)
        #expect(h.controller.modelFirst)
        await h.controller.allowRemoteAndSend(prompt, allowingImages: false)
        await h.settle()
        let review = try #require(h.command.approval)
        #expect(review.preview?.payloadText.contains(request) == true)
        #expect(await remote.bodies.isEmpty)
        await h.controller.approve(review)
        await h.settle()
        #expect(await remote.bodies.count == 1)
        #expect(h.command.highlight?.isModelProposed == true)
        #expect(h.accessibility.performed.isEmpty)
        #expect(remote.transport.requests == 0)
    }

    @Test("A free-form goal observes the window again after every approved action", arguments: [false, true])
    func multiStepGoal(quoted: Bool) async throws {
        let goal = quoted
            ? #"I need to look up "Lake Michigan" here. Leave the query ready for me."#
            : "Please look up Lake Michigan here and leave the query ready for me."
        let reference = quoted ? "t1" : "literal:Lake Michigan"
        let remote = SessionRemoteFixture(steps: [
            .respond(sessionProposal("focus", element: "e1")),
            .respond(sessionProposal("insertUserText", element: "e1", textReference: reference)),
            .respond(sessionProposal("done"))
        ])
        await remote.ready()
        let h = SessionHarness(connections: remote.connections)
        #expect(await h.start())
        await h.act()
        h.controller.setModelFirst(true)
        await h.submit(goal)
        let prompt = try #require(h.controller.consentPrompt)
        await h.controller.allowRemoteAndSend(prompt, allowingImages: false, reviewingText: false)
        await h.settle()
        let focus = try #require(h.command.approval)
        #expect(focus.kind == .action(.focus, direction: nil))
        #expect(h.accessibility.performed.isEmpty)
        let beforeFocus = h.accessibility.snapshots
        await h.controller.approve(focus)
        await h.settle()
        let insert = try #require(h.command.approval)
        #expect(insert.kind == .action(.insertText, direction: nil))
        #expect(insert.isModelProposed)
        #expect(insert.text == "Lake Michigan")
        #expect(h.accessibility.value.isEmpty)
        #expect(h.accessibility.snapshots > beforeFocus)
        let beforeInsert = h.accessibility.snapshots
        await h.controller.approve(insert)
        await h.settle()
        #expect(h.accessibility.snapshots > beforeInsert)
        #expect(h.accessibility.performed == [.focus, .insertText("Lake Michigan")])
        #expect(h.command.status.reason == .modelDone)
        #expect(h.command.status.verifiedSteps == 2)
        #expect(await remote.bodies.count == 3)
        #expect(remote.transport.requests == 0)
    }

    @Test("A submission is bound to the approved contents and field name", arguments: [false, true])
    func confirmField(renamed: Bool) async throws {
        let remote = SessionRemoteFixture(steps: [
            .respond(sessionProposal("confirmField", element: "e1")),
            .respond(sessionProposal("confirmField", element: "e1")),
        ])
        await remote.ready()
        let h = SessionHarness(connections: remote.connections)
        h.accessibility.makeConfirmable(contents: "Lake Michigan")
        h.accessibility.focus = .element(FakeWindowAccessibility.search)
        #expect(await h.start())
        await h.act()
        h.controller.setModelFirst(true)
        await h.submit("Run the search that's already in the box")
        let prompt = try #require(h.controller.consentPrompt)
        await h.controller.allowRemoteAndSend(prompt, allowingImages: false, reviewingText: false)
        await h.settle()
        let approval = try #require(h.command.approval)
        #expect(approval.kind == .action(.confirmField, direction: nil))
        #expect(approval.isModelProposed)
        #expect(approval.text == "Lake Michigan", "the prompt shows exactly what is submitted")
        #expect(h.accessibility.performed.isEmpty)
        if renamed { h.accessibility.renameField("Message Bob") }
        await h.controller.approve(approval)
        await h.settle()
        if renamed {
            #expect(h.accessibility.performed.isEmpty)
            #expect(h.command.status.reason == .targetChanged)
            return
        }
        #expect(h.accessibility.performed == [.confirmField])
        #expect(h.accessibility.value.isEmpty)
        #expect(h.command.status.reason == .verified)
        #expect(h.command.approval == nil)
        #expect(await remote.bodies.count == 1, "a submission ends the task: no further model round")
        #expect(remote.transport.requests == 0)
    }

    @Test("A submission is never offered or performed for an unfocused field")
    func confirmFieldNeedsFocus() async throws {
        let remote = SessionRemoteFixture(steps: [.respond(sessionProposal("confirmField", element: "e1"))])
        await remote.ready()
        let h = SessionHarness(connections: remote.connections)
        h.accessibility.makeConfirmable(contents: "Lake Michigan")
        #expect(await h.start())
        await h.act()
        h.controller.setModelFirst(true)
        await h.submit("Run the search that's already in the box")
        let prompt = try #require(h.controller.consentPrompt)
        await h.controller.allowRemoteAndSend(prompt, allowingImages: false, reviewingText: false)
        await h.settle()
        #expect(await remote.bodies.count == 1)
        #expect(h.command.approval == nil)
        #expect(h.command.status.providerFailure != nil, "not offered for the field, so the proposal is invalid")
        #expect(h.accessibility.performed.isEmpty)
        #expect(h.accessibility.value == "Lake Michigan")
    }

    @Test("A proposed insertion cannot use invented or ambiguous text", arguments: ["Madrid", "Paris"])
    func invalidGoalText(proposed: String) async throws {
        let remote = SessionRemoteFixture(steps: [
            .respond(sessionProposal("insertUserText", element: "e1", textReference: "literal:" + proposed))
        ])
        await remote.ready()
        let h = SessionHarness(connections: remote.connections)
        h.accessibility.focus = .element(FakeWindowAccessibility.search)
        #expect(await h.start())
        await h.act()
        h.controller.setModelFirst(true)
        await h.submit("Compare Paris with Paris in the query field")
        let prompt = try #require(h.controller.consentPrompt)
        await h.controller.allowRemoteAndSend(prompt, allowingImages: false, reviewingText: false)
        await h.settle()
        #expect(await remote.bodies.count == 1)
        #expect(h.command.status.providerFailure != nil)
        #expect(h.command.approval == nil)
        #expect(h.accessibility.performed.isEmpty)
        #expect(h.accessibility.value.isEmpty)
    }

    @Test("A spoken goal can insert an exact unquoted phrase only after approval")
    func spokenInsertion() async throws {
        let remote = SessionRemoteFixture(steps: [
            .respond(sessionProposal("insertUserText", element: "e1", textReference: "literal:São Paulo")),
            .respond(sessionProposal("done"))
        ])
        await remote.ready()
        let h = SessionHarness(connections: remote.connections)
        h.accessibility.focus = .element(FakeWindowAccessibility.search)
        #expect(await h.start())
        await h.act()
        h.controller.setModelFirst(true)
        h.controller.voicePhaseChanged(from: .idle, to: .listening(.holdButton))
        await h.settle()
        h.controller.voicePhaseChanged(from: .listening(.holdButton), to: .finalizing(.holdButton))
        await h.settle()
        let text = "  I’m planning a trip. Put São Paulo in the search box.  "
        await h.controller.receive(.transcript(FinalTranscript(text: text, trigger: .holdButton,
                                                               recordingNanoseconds: 1, releaseToFinalNanoseconds: 1)))
        await h.settle()
        let prompt = try #require(h.controller.consentPrompt)
        await h.controller.allowRemoteAndSend(prompt, allowingImages: false, reviewingText: false)
        await h.settle()
        let approval = try #require(h.command.approval)
        #expect(approval.text == "São Paulo")
        #expect(h.accessibility.performed.isEmpty)
        await h.controller.approve(approval)
        await h.settle()
        #expect(h.accessibility.value == "São Paulo")
        #expect(h.accessibility.performed == [.insertText("São Paulo")])
        #expect(h.command.status.reason == .modelDone)
        #expect(remote.transport.requests == 0)
    }

    @Test("A spoken goal goes through consent, and declining does not run the local interpretation")
    func spokenGoal() async throws {
        let remote = SessionRemoteFixture()
        await remote.ready()
        let h = SessionHarness(connections: remote.connections)
        #expect(await h.start())
        h.controller.setModelFirst(true)
        h.controller.voicePhaseChanged(from: .idle, to: .listening(.holdButton))
        await h.settle()
        h.controller.voicePhaseChanged(from: .listening(.holdButton), to: .finalizing(.holdButton))
        await h.settle()
        let text = "show me the search field"
        await h.controller.receive(.transcript(FinalTranscript(text: text, trigger: .holdButton,
                                                               recordingNanoseconds: 1, releaseToFinalNanoseconds: 1)))
        await h.settle()
        let prompt = try #require(h.controller.consentPrompt)
        #expect(prompt.modelFirst && prompt.request == text)
        h.controller.declineConsent()
        #expect(h.command.highlight == nil)
        #expect(await remote.bodies.isEmpty)
        h.controller.setModelFirst(false)
        await h.submit(text)
        #expect(h.command.highlight?.isModelProposed == false)
    }

    @Test("A grant for local-first requests cannot silently expand to every command")
    func interpretationRequiresFreshConsent() async throws {
        let remote = SessionRemoteFixture()
        await remote.ready()
        let h = SessionHarness(connections: remote.connections)
        #expect(await h.start())
        h.controller.setModelFirst(false)
        try await h.command.grantConsent(try #require(h.command.remote.consentOffer), allowingImages: false, reviewingText: false)
        h.controller.setModelFirst(true)
        #expect(!h.controller.modelFirst)
        await h.submit("show me the search field")
        #expect(h.command.highlight?.isModelProposed == false)
        await h.controller.revokeConsent()
        await h.settle()
        h.controller.setModelFirst(true)
        await h.submit("show me the search field")
        #expect(h.controller.consentPrompt?.modelFirst == true)
        #expect(await remote.bodies.isEmpty)
    }

    @Test("A clarification carries only the last text turn and New Topic clears it")
    func contextualReplies() async throws {
        let question = "Which side should I look on?"
        let remote = SessionRemoteFixture(steps: [
            .respond(sessionProposal("clarify", message: question)), .respond(highlightSearch),
            .respond(highlightSearch), .respond(highlightSearch)
        ])
        await remote.ready()
        let h = SessionHarness(connections: remote.connections)
        #expect(await h.start())
        await h.submit("Where can I adjust the layout?")
        let prompt = try #require(h.controller.consentPrompt)
        await h.controller.allowRemoteAndSend(prompt, allowingImages: false, reviewingText: false)
        await h.settle()
        #expect(h.command.hasFollowUpContext)
        await h.submit("On the left")
        await h.submit("And now?")
        h.command.forgetExchange()
        #expect(!h.command.hasFollowUpContext)
        await h.submit("Start again")
        let requests = await remote.bodies.map { String(decoding: $0, as: UTF8.self) }
        try #require(requests.count == 4)
        #expect(requests[0].contains("Where can I adjust the layout?"))
        #expect(requests[1].contains(question))
        #expect(requests[1].contains("Where can I adjust the layout?"))
        #expect(requests[1].contains("On the left"))
        #expect(!requests[2].contains(question))
        #expect(requests[2].contains("On the left"))
        #expect(!requests[3].contains("And now?"))
        #expect(h.command.hasFollowUpContext)
        await h.controller.revokeConsent()
        #expect(!h.command.hasFollowUpContext)
        #expect(remote.transport.requests == 0)
    }

    @Test("The model sees focus and relative bounds, and can continue beyond three calls")
    func groundedGoal() async throws {
        let remote = SessionRemoteFixture(steps: [
            .respond(sessionProposal("focus", element: "e1")),
            .respond(sessionProposal("insertUserText", element: "e1", textReference: "literal:Ontario")),
            .respond(sessionProposal("insertUserText", element: "e1", textReference: "literal:Canada")),
            .respond(sessionProposal("done"))
        ])
        await remote.ready()
        let h = SessionHarness(connections: remote.connections)
        #expect(await h.start())
        await h.act()
        await h.submit("Put Ontario and then Canada in the field.")
        let prompt = try #require(h.controller.consentPrompt)
        await h.controller.allowRemoteAndSend(prompt, allowingImages: false, reviewingText: false)
        await h.settle()
        for _ in 0..<3 {
            let approval = try #require(h.command.approval)
            await h.controller.approve(approval)
            await h.settle()
        }
        let requests = await remote.bodies
        try #require(requests.count == 4)
        #expect(h.command.status.reason == .modelDone)
        for (index, body) in requests.enumerated() {
            let json = try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])
            let input = try #require(json["input"] as? [[String: Any]])
            let content = try #require(input.first?["content"] as? [[String: Any]])
            let text = try #require(content.first?["text"] as? String)
            let context = try #require(JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
            #expect(context["mode"] as? String == "act")
            let items = try #require(context["elements"] as? [[String: Any]])
            let first = try #require(items.first)
            #expect(first["focused"] as? Bool == (index > 0))
            #expect((first["window_bounds"] as? [Double])?.count == 4)
            let actions = try #require(first["actions"] as? [String])
            #expect(actions.contains("insertUserText") == (index > 0))
            #expect(actions.contains("focus") == (index == 0))
            #expect((context["prior_outcomes"] as? [String])?.count == index)
        }
    }

    @Test("An unknown request asks for consent first; nothing is sent until Allow and Send")
    func consentThenSingleSend() async throws {
        let remote = SessionRemoteFixture(steps: [.respond(highlightSearch), .respond(highlightSearch)])
        await remote.ready()
        let h = SessionHarness(connections: remote.connections)
        #expect(await h.start())
        #expect(h.command.remote.isAvailable)
        #expect(!h.command.remote.consentsToText, "consent is never restored or preset")

        await h.submit(openRequest)
        #expect(h.command.status.reason == .unrecognized)
        let prompt = try #require(h.controller.consentPrompt)
        #expect(prompt.request == openRequest)
        #expect(await remote.bodies.isEmpty)

        await h.controller.allowRemoteAndSend(try #require(h.controller.consentPrompt), allowingImages: false, reviewingText: false)
        await h.settle()
        let bodies = await remote.bodies
        #expect(bodies.count == 1)
        let body = String(decoding: bodies[0], as: UTF8.self)
        #expect(body.contains(openRequest))
        #expect(!body.contains("Synthetic"), "the window title stays local")
        #expect(!body.contains("Fixture"), "the application name stays local")
        #expect(h.command.remote.consentsToText)
        #expect(!h.command.remote.consentsToImages)
        #expect(h.command.status.providerFailure == nil)
        #expect(h.command.highlight?.isModelProposed == true)
        #expect(h.accessibility.performed.isEmpty)
        #expect(remote.transport.requests == 0)

        // Consent lasts for the session: the next unknown request is sent once, without a new card.
        await h.submit("what else is here")
        #expect(h.controller.consentPrompt == nil)
        #expect(await remote.bodies.count == 2)
    }

    @Test("Keep Local sends nothing and records no consent")
    func keepLocal() async throws {
        let remote = SessionRemoteFixture()
        await remote.ready()
        let h = SessionHarness(connections: remote.connections)
        #expect(await h.start())
        await h.submit(openRequest)
        _ = try #require(h.controller.consentPrompt)
        #expect(h.controller.escape(), "Escape declines the card")
        #expect(h.controller.consentPrompt == nil)
        await h.settle()
        #expect(await remote.bodies.isEmpty)
        #expect(!h.command.remote.consentsToText)
        // Later status updates never bring the declined card back.
        h.controller.setMode(.act)
        h.controller.setMode(.guide)
        h.inputs.voice = .denied(.microphone)
        h.controller.refreshCapabilities()
        await h.settle()
        #expect(h.controller.consentPrompt == nil)
    }

    @Test("Recognized commands stay local even with consent")
    func recognizedStaysLocal() async throws {
        let remote = SessionRemoteFixture(steps: [.respond(highlightSearch)])
        await remote.ready()
        let h = SessionHarness(connections: remote.connections)
        #expect(await h.start())
        h.controller.setModelFirst(false)
        await h.submit(openRequest)
        await h.controller.allowRemoteAndSend(try #require(h.controller.consentPrompt), allowingImages: false, reviewingText: false)
        await h.settle()
        #expect(await remote.bodies.count == 1)
        for request in ["show me the search field", "type secret", "click Save", "type \u{7}"] {
            await h.submit(request)
            #expect(h.controller.consentPrompt == nil)
        }
        #expect(await remote.bodies.count == 1, "no recognized, ambiguous or malformed request is routed to the model")
    }

    @Test("Without a selected model unknown requests are explained locally and nothing is offered")
    func localOnly() async {
        let remote = SessionRemoteFixture()
        await remote.connections.start()
        let h = SessionHarness(connections: remote.connections)
        #expect(await h.start())
        #expect(!h.command.remote.isAvailable)
        await h.submit(openRequest)
        #expect(h.command.status.reason == .unrecognized)
        #expect(h.controller.consentPrompt == nil)
        #expect(await remote.scripted.receivedBodies.isEmpty)
    }

    @Test("Switching the model while the card is shown withdraws it; nothing is sent")
    func selectionChangeWithdrawsCard() async throws {
        let remote = SessionRemoteFixture()
        let id = await remote.ready()
        let h = SessionHarness(connections: remote.connections)
        #expect(await h.start())
        await h.submit(openRequest)
        let oldPrompt = try #require(h.controller.consentPrompt)
        await remote.connections.select(id, model: SessionRemoteFixture.untestedModel)
        await h.settle()
        #expect(h.controller.consentPrompt == nil)
        await h.controller.allowRemoteAndSend(oldPrompt, allowingImages: true, reviewingText: false)
        await h.settle()
        #expect(await remote.bodies.isEmpty)
        #expect(!h.command.remote.consentsToText)
    }

    @Test("Every card has its own identity, so a new card starts with images off")
    func promptIdentity() async throws {
        let remote = SessionRemoteFixture()
        await remote.ready()
        let h = SessionHarness(connections: remote.connections)
        #expect(await h.start())
        await h.submit(openRequest)
        let first = try #require(h.controller.consentPrompt)
        h.controller.declineConsent()
        await h.submit("something else entirely")
        let second = try #require(h.controller.consentPrompt)
        #expect(first.id != second.id)
        await h.controller.allowRemoteAndSend(first, allowingImages: true, reviewingText: false)
        #expect(h.controller.consentPrompt == second)
        #expect(!h.command.remote.consentsToText)
        #expect(second.request == "something else entirely")
        #expect(await remote.bodies.isEmpty)
    }

    @Test("Turning remote help off clears consent, returns to Guide and resends nothing")
    func invalidation() async throws {
        let remote = SessionRemoteFixture(steps: [.respond(highlightSearch)])
        await remote.ready()
        let h = SessionHarness(connections: remote.connections)
        #expect(await h.start())
        await h.submit(openRequest)
        await h.controller.allowRemoteAndSend(try #require(h.controller.consentPrompt), allowingImages: false, reviewingText: false)
        await h.settle()
        #expect(h.command.remote.consentsToText)
        await h.act()
        #expect(h.command.status.mode == .act)

        await remote.connections.clearSelection()
        await h.settle()
        #expect(!h.command.remote.consentsToText)
        #expect(!h.command.remote.isAvailable)
        #expect(h.command.status.mode == .guide)
        #expect(h.controller.notice?.contains("Remote help is off") == true)
        #expect(await remote.bodies.count == 1)
    }

    @Test("Withdrawing permission needs a new card for the next unknown request")
    func revoke() async throws {
        let remote = SessionRemoteFixture(steps: [.respond(highlightSearch)])
        await remote.ready()
        let h = SessionHarness(connections: remote.connections)
        #expect(await h.start())
        await h.submit(openRequest)
        await h.controller.allowRemoteAndSend(try #require(h.controller.consentPrompt), allowingImages: false, reviewingText: false)
        await h.settle()
        await h.controller.revokeConsent()
        await h.settle()
        #expect(!h.command.remote.consentsToText)
        await h.submit(openRequest)
        #expect(h.controller.consentPrompt != nil)
        #expect(await remote.bodies.count == 1)
    }

    @Test("A failed model check followed by a pass restores the consent card before text review")
    func reverifiedModelRequiresFreshConsent() async throws {
        let remote = SessionRemoteFixture(steps: [.respond("invalid proposal"), .respond(highlightSearch)])
        let id = await remote.ready()
        let h = SessionHarness(connections: remote.connections)
        #expect(await h.start())
        await h.submit(openRequest)
        await h.controller.allowRemoteAndSend(try #require(h.controller.consentPrompt), allowingImages: false)
        await h.settle()
        #expect(h.command.approval?.kind == .payload)
        #expect(h.controller.escape())
        await h.settle()

        await remote.connections.verify(id, model: SessionRemoteFixture.model, includeImage: false)
        await h.settle()
        #expect(!h.command.remote.isAvailable)
        #expect(!h.command.remote.consentsToText)
        #expect(!h.controller.modelFirst)
        await h.submit("show me the search field")
        #expect(h.command.highlight != nil)
        await remote.connections.verify(id, model: SessionRemoteFixture.model, includeImage: false)
        await h.settle()
        #expect(h.command.remote.isAvailable)
        await h.submit(openRequest)
        let prompt = try #require(h.controller.consentPrompt)
        await h.controller.allowRemoteAndSend(prompt, allowingImages: false)
        await h.settle()
        #expect(h.command.approval?.kind == .payload)
        let bodies = await remote.bodies
        #expect(bodies.count == 2, "Only the two user-requested model tests may reach the provider")
        #expect(bodies.allSatisfy { !String(decoding: $0, as: UTF8.self).contains(openRequest) })
        #expect(remote.transport.requests == 0)
    }

    @Test("The card's default reviews text: Escape sends nothing, Send sends the exact payload once, for the whole consent")
    func textReviewByDefault() async throws {
        let remote = SessionRemoteFixture(steps: [.respond(highlightSearch)])
        await remote.ready()
        let h = SessionHarness(connections: remote.connections)
        #expect(await h.start())
        await h.submit(openRequest)
        await h.controller.allowRemoteAndSend(try #require(h.controller.consentPrompt), allowingImages: false)
        await h.settle()
        #expect(h.command.remote.consentsToText)
        #expect(h.command.remote.reviewsText)
        #expect(RemoteSessionView.consentSummary(h.command.remote) == "Remote help allowed, text only · you review each request")
        let first = try #require(h.command.approval)
        #expect(first.kind == .payload)
        #expect(first.image == nil)
        #expect(first.preview?.payloadText.contains(openRequest) == true)
        #expect(h.controller.escapeCancelsWork)
        #expect(await remote.bodies.isEmpty)

        #expect(h.controller.escape(), "Escape declines the review")
        await h.settle()
        #expect(h.command.approval == nil)
        #expect(h.command.status.message == CommandPayloadReviewEnd.rejected.message)
        #expect(await remote.bodies.isEmpty)
        #expect(h.command.remote.consentsToText, "consent stays; only this request was declined")

        await h.submit("what else is here")
        #expect(h.controller.consentPrompt == nil)
        let second = try #require(h.command.approval)
        let digest = try #require(second.preview?.digest)
        await h.controller.approve(second)
        await h.settle()
        let bodies = await remote.bodies
        #expect(bodies.count == 1)
        #expect(PreparedProviderRequest.digest(of: bodies[0]) == digest)
        #expect(h.command.highlight?.isModelProposed == true)
        #expect(h.accessibility.performed.isEmpty)
        #expect(remote.transport.requests == 0)
    }

    @Test("Opting out on the card is shown for the session")
    func optOutSummary() async throws {
        let remote = SessionRemoteFixture(steps: [.respond(highlightSearch)])
        await remote.ready()
        let h = SessionHarness(connections: remote.connections)
        #expect(await h.start())
        await h.submit(openRequest)
        await h.controller.allowRemoteAndSend(try #require(h.controller.consentPrompt), allowingImages: false, reviewingText: false)
        await h.settle()
        #expect(h.command.approval == nil)
        #expect(await remote.bodies.count == 1)
        #expect(RemoteSessionView.consentSummary(h.command.remote) == "Remote help allowed, text only · text sent without review")
    }
}

@MainActor
@Suite("Session controller: remote gate")
struct SessionRemoteGateTests {
    @Test("A persisted selection this build may not contact is never reported to the session")
    func networkGate() async throws {
        let remote = SessionRemoteFixture(remoteProvidersEnabled: false)
        await remote.connections.start()
        let connection = try await remote.accounts.addAPIKeyConnection(label: "Key", apiKey: "sk-" + String(repeating: "a", count: 40))
        _ = await remote.accounts.select(connection.id, model: SessionRemoteFixture.model)
        await remote.connections.refresh()
        #expect(remote.connections.selection != nil, "the stored selection exists")
        let h = SessionHarness(connections: remote.connections)
        #expect(await h.start())
        #expect(h.command.remote.connection == nil)
        #expect(!h.command.remote.isAvailable)
        await h.submit(openRequest)
        #expect(h.controller.consentPrompt == nil)
        #expect(remote.transport.requests == 0)
    }

    @Test("Session end reasons follow the engine's reason and capability")
    func endReasons() {
        var status = CommandStatus()
        status.reason = .targetLost
        #expect(SessionController.endReason(status) == .targetLost)
        status.reason = .capabilityLost
        status.capability = .targetSelection
        #expect(SessionController.endReason(status) == .targetLost)
        status.capability = .visualCapture
        #expect(SessionController.endReason(status) == .captureLost)
        status.capability = .semanticAccess
        #expect(SessionController.endReason(status) == .permissionRevoked)
        status.reason = .idleExpired
        status.capability = nil
        #expect(SessionController.endReason(status) == .userStop)
    }

    @Test("Only an image covering the whole window at this geometry is used")
    func wholeWindowOnly() {
        let geometry = AccessibilityGeometry(revision: 3, frame: CGRect(x: -800, y: 100, width: 800, height: 600))
        func transform(crop: CGRect, revision: UInt64 = 3, frame: CGRect? = nil) -> VisualGuidanceTransform {
            VisualGuidanceTransform(sessionID: 1, targetID: 7, windowNumber: 7, processID: 777, geometryRevision: revision,
                                    windowFrame: frame ?? geometry.frame, crop: crop, imageWidth: 1600, imageHeight: 1200,
                                    imageDigest: "d")
        }
        #expect(SessionImageSource.showsWholeWindow(transform(crop: CGRect(x: 0, y: 0, width: 800, height: 600)), geometry: geometry))
        #expect(!SessionImageSource.showsWholeWindow(transform(crop: CGRect(x: 0, y: 0, width: 400, height: 600)), geometry: geometry))
        #expect(!SessionImageSource.showsWholeWindow(transform(crop: CGRect(x: 0, y: 0, width: 800, height: 600), revision: 2), geometry: geometry))
        #expect(!SessionImageSource.showsWholeWindow(transform(crop: CGRect(x: 0, y: 0, width: 800, height: 600),
                                                               frame: CGRect(x: 0, y: 100, width: 800, height: 600)), geometry: geometry))
    }

    @Test("Send is offered only for exact image bytes that decode at their stated size")
    func imageDecode() throws {
        let png = try #require(ModelVerification.solidPNG(red: 0, green: 1, blue: 0, size: 8))
        #expect(PayloadApprovalCard.decode(ApprovedImage(data: png, format: .png, pixelWidth: 8, pixelHeight: 8)) != nil)
        #expect(PayloadApprovalCard.decode(ApprovedImage(data: png, format: .png, pixelWidth: 16, pixelHeight: 8)) == nil)
        #expect(PayloadApprovalCard.decode(ApprovedImage(data: Data([0, 1, 2]), format: .png, pixelWidth: 8, pixelHeight: 8)) == nil)
        let headerOnly = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x00])
        #expect(PayloadApprovalCard.decode(ApprovedImage(data: headerOnly, format: .png, pixelWidth: 8, pixelHeight: 8)) == nil,
                "a PNG signature alone never enables Send")
    }
}

@MainActor
@Test("Request details distinguish bytes written from prepared bytes and never infer token totals")
func requestMeasurements() {
    let timing = ProviderTiming(bodyBytes: 99, firstResponse: 12_000_000, sentBodyBytes: 21)
    let rows = RemoteSessionView.measurements(timing, usage: ProviderTokenUsage(inputTokens: 7))
    #expect(rows == ["Time to response headers · 12 ms", "Body sent · 21 bytes", "Reported input tokens · 7"])
    #expect(RemoteSessionView.measurements(ProviderTiming(bodyBytes: 99), usage: nil).isEmpty)
}
