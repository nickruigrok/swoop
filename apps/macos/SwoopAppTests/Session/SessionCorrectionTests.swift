import Combine
import CoreGraphics
import Foundation
import Testing
@testable import SwoopKit

// Correcting a model goal mid-task, typed and spoken: the production
// SessionController, CommandSession and core, the fake window and the
// scripted provider. No permission, capture, microphone, input or network.

private let goal = "Put Ontario in the search field."
private let focusFirst = sessionProposal("focus", element: "e1", message: "Focusing the field first.")
private let insertOntario = sessionProposal("insertUserText", element: "e1", textReference: "literal:Ontario")
private let insertQuebec = sessionProposal("insertUserText", element: "e1", textReference: "literal:Quebec")
private let done = sessionProposal("done", message: "Done.")

/// How the user gives a request: the two input paths a correction must support.
enum CorrectionInput: String, CaseIterable, Sendable {
    case typed, spoken
}

/// The request context the model received.
private func context(_ body: Data) throws -> [String: Any] {
    let json = try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])
    let input = try #require(json["input"] as? [[String: Any]])
    let content = try #require(input.first?["content"] as? [[String: Any]])
    let text = try #require(content.first?["text"] as? String)
    return try #require(JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
}

private func instructions(_ body: Data) throws -> String {
    let json = try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])
    return try #require(json["instructions"] as? String)
}

@MainActor
@Suite("Session controller: mid-task correction")
struct SessionCorrectionTests {
    /// An Act goal under text consent, answered by `steps`.
    private func goalHarness(_ steps: [ScriptedProvider.Step],
                             reviewingText: Bool = false) async throws -> (SessionRemoteFixture, SessionHarness) {
        let remote = SessionRemoteFixture(steps: steps)
        await remote.ready()
        let h = SessionHarness(connections: remote.connections)
        #expect(await h.start())
        await h.act()
        h.controller.setModelFirst(true)
        try #require(h.controller.modelFirst)
        await h.submit(goal)
        let prompt = try #require(h.controller.consentPrompt)
        #expect(prompt.request == goal)
        await h.controller.allowRemoteAndSend(prompt, allowingImages: false, reviewingText: reviewingText)
        await h.settle()
        return (remote, h)
    }

    /// One request through the panel's text field or one push-to-talk press.
    private func request(_ text: String, _ h: SessionHarness, _ input: CorrectionInput) async {
        switch input {
        case .typed:
            await h.submit(text)
        case .spoken:
            h.controller.voicePhaseChanged(from: .idle, to: .listening(.holdButton))
            await h.settle()
            h.controller.voicePhaseChanged(from: .listening(.holdButton), to: .finalizing(.holdButton))
            await h.settle()
            await h.controller.receive(.transcript(FinalTranscript(text: text, trigger: .holdButton,
                                                                   recordingNanoseconds: 1, releaseToFinalNanoseconds: 1)))
            await h.settle()
            h.controller.voicePhaseChanged(from: .finalizing(.holdButton), to: .idle)
        }
    }

    /// The goal's focus step approved and verified; the insertion waits for approval.
    private func toInsertion(_ h: SessionHarness) async throws -> CommandApproval {
        let focus = try #require(h.command.approval)
        #expect(focus.kind == .action(.focus, direction: nil))
        await h.controller.approve(focus)
        await h.settle()
        let insert = try #require(h.command.approval)
        #expect(insert.kind == .action(.insertText, direction: nil))
        #expect(insert.text == "Ontario")
        #expect(h.command.status.verifiedSteps == 1)
        return insert
    }

    @Test("Correct stops the goal at once; the correction carries the goal and its verified step as untrusted context",
          arguments: CorrectionInput.allCases)
    func correctMidTask(input: CorrectionInput) async throws {
        let (remote, h) = try await goalHarness([.respond(focusFirst), .respond(insertOntario), .respond(insertQuebec), .respond(done)])
        let stale = try await toInsertion(h)
        #expect(await remote.bodies.count == 2)
        #expect(h.controller.canCorrect)

        h.controller.beginCorrection()
        // Earlier pending work is invalidated before anything else happens.
        #expect(h.command.approval == nil)
        #expect(!h.command.status.state.isActing)
        let armed = try #require(h.command.correction)
        #expect(armed.goal == goal)
        #expect(armed.verifiedSteps == 1)
        #expect(!armed.lastStepUncertain)
        #expect(!h.controller.canCorrect, "one correction at a time")
        #expect(!h.controller.canResume, "Resume is not offered over a correction")
        #expect(h.controller.escapeCancelsWork, "Escape cancels the correction before it would stop the session")
        await h.controller.approve(stale)
        await h.settle()
        #expect(h.accessibility.performed == [.focus], "the stale approval does nothing")
        #expect(h.accessibility.value.isEmpty)
        #expect(await remote.bodies.count == 2, "nothing is sent until the correction")

        let correction = "Use Quebec."
        await request(correction, h, input)
        #expect(h.command.correction == nil, "consumed by the request")
        #expect(h.command.correctedGoal?.goal == goal)
        let insert = try #require(h.command.approval)
        #expect(insert.text == "Quebec")
        #expect(insert.id != stale.id)
        let bodies = await remote.bodies
        try #require(bodies.count == 3)
        let sent = try context(bodies[2])
        #expect(sent["request"] as? String == correction)
        #expect(sent["previous_exchange"] == nil)
        #expect((sent["prior_outcomes"] as? [String])?.isEmpty == true, "the corrected task starts its own progress")
        let carried = try #require(sent["correction"] as? [String: Any])
        #expect(Set(carried.keys) == ["earlier_goals", "verified_progress", "last_step_uncertain"])
        #expect(carried["earlier_goals"] as? [String] == [goal])
        let progress = try #require(carried["verified_progress"] as? [String])
        #expect(progress.count == 1)
        #expect(progress.first?.hasPrefix("focus") == true && progress.first?.hasSuffix(": verified") == true)
        #expect(carried["last_step_uncertain"] as? Bool == false)
        #expect(try instructions(bodies[2]).contains(ProposalSchema.correctionRule))
        let text = String(decoding: bodies[2], as: UTF8.self)
        #expect(!text.contains("Focusing the field first."), "model responses are never carried")
        #expect(!text.contains("e1: verified"), "element IDs are never carried")

        await h.controller.approve(insert)
        await h.settle()
        #expect(h.accessibility.performed == [.focus, .insertText("Quebec")])
        #expect(h.accessibility.value == "Quebec")
        #expect(h.command.status.reason == .modelDone)
        let all = await remote.bodies
        try #require(all.count == 4)
        let next = try context(all[3])
        #expect((next["correction"] as? [String: Any])?["earlier_goals"] as? [String] == [goal],
                "every step of the corrected task keeps the same context")
        #expect((next["prior_outcomes"] as? [String])?.count == 1)
        #expect(remote.transport.requests == 0)
    }

    @Test("Words alone never steer: without Correct a request is a new goal with no earlier context",
          arguments: CorrectionInput.allCases)
    func wordsNeverSteer(input: CorrectionInput) async throws {
        let (remote, h) = try await goalHarness([.respond(focusFirst), .respond(insertOntario), .respond(insertQuebec)])
        _ = try await toInsertion(h)
        let request = "No, wait, I meant Quebec instead of that."
        await self.request(request, h, input)
        #expect(h.command.correctedGoal == nil)
        let bodies = await remote.bodies
        try #require(bodies.count == 3)
        let sent = try context(bodies[2])
        #expect(sent["request"] as? String == request)
        #expect(sent["correction"] == nil)
        #expect(!String(decoding: bodies[2], as: UTF8.self).contains(goal))
        #expect(!(try instructions(bodies[2]).contains(ProposalSchema.correctionRule)))
    }

    @Test("Earlier goals are context only: they cannot supply the text to insert")
    func earlierGoalsSupplyNoText() async throws {
        let (remote, h) = try await goalHarness([.respond(focusFirst), .respond(insertOntario), .respond(insertOntario)])
        _ = try await toInsertion(h)
        h.controller.beginCorrection()
        await h.submit("Pick the other city.")
        #expect(await remote.bodies.count == 3)
        #expect(h.command.approval == nil)
        #expect(h.command.status.providerFailure != nil, "only the correction itself can supply insertion text")
        #expect(h.accessibility.performed == [.focus])
        #expect(h.accessibility.value.isEmpty)
    }

    @Test("A dispatch in flight is reported before the correction starts, is never counted as verified, and is flagged as uncertain",
          arguments: CorrectionInput.allCases)
    func lateDispatch(input: CorrectionInput) async throws {
        let (remote, h) = try await goalHarness([.respond(focusFirst), .respond(insertQuebec)])
        let latch = SessionLatch()
        h.accessibility.afterPerform = { await latch.wait() }
        let focus = try #require(h.command.approval)
        await h.controller.approve(focus)
        #expect(await eventuallyTrue { latch.isReached })
        #expect(h.accessibility.performed == [.focus], "the effect happened; its report is still outstanding")

        h.controller.beginCorrection()
        let armed = try #require(h.command.correction)
        #expect(armed.verifiedSteps == 0)
        let correction = "Use Quebec."
        switch input {
        case .typed:
            await h.controller.submit(correction)
        case .spoken:
            // Listening itself waits for the report; the press is queued behind it.
            h.controller.voicePhaseChanged(from: .idle, to: .listening(.holdButton))
        }
        #expect(await remote.bodies.count == 1, "nothing is prepared or sent while the earlier dispatch is outstanding")
        #expect(h.command.correction != nil, "still armed until the correction actually starts")

        latch.release()
        await h.settle()
        if input == .spoken {
            h.controller.voicePhaseChanged(from: .listening(.holdButton), to: .finalizing(.holdButton))
            await h.settle()
            await h.controller.receive(.transcript(FinalTranscript(text: correction, trigger: .holdButton,
                                                                   recordingNanoseconds: 1, releaseToFinalNanoseconds: 1)))
            await h.settle()
        }
        let bodies = await remote.bodies
        try #require(bodies.count == 2)
        let carried = try #require(try context(bodies[1])["correction"] as? [String: Any])
        #expect((carried["verified_progress"] as? [String])?.isEmpty == true, "an unverified step is not progress")
        #expect(carried["last_step_uncertain"] as? Bool == true)
        #expect(h.command.correctedGoal?.lastStepUncertain == true)
        #expect(h.command.approval?.text == "Quebec")
        #expect(h.accessibility.performed == [.focus], "nothing more happens without approval")
    }

    @Test("An approval waiting for the focus hand-back is never approved after Correct")
    func staleHandBack() async throws {
        let (remote, h) = try await goalHarness([.respond(focusFirst), .respond(insertOntario), .respond(insertQuebec)])
        let insert = try await toInsertion(h)
        let deferred = DeferredFocus()
        h.deferredFocus = deferred
        let approving = Task { await h.controller.approve(insert) }
        #expect(await deferred.waitForPending(1))
        #expect(h.controller.canCorrect, "Correct stays available while focus is handed back")
        h.controller.beginCorrection()
        #expect(!h.controller.isReturningFocus)
        deferred.resolveNext(true)
        await approving.value
        await h.settle()
        #expect(h.accessibility.performed == [.focus])
        #expect(h.accessibility.value.isEmpty)
        #expect(h.command.approval == nil)
        #expect(h.command.correction != nil)
        #expect(await remote.bodies.count == 2)

        h.deferredFocus = nil
        await h.submit("Use Quebec.")
        #expect(h.command.approval?.text == "Quebec")
        #expect(await remote.bodies.count == 3)
    }

    enum Drop: String, CaseIterable, Sendable {
        case escape, revokeConsent, modeChange
    }

    @Test("A correction is scoped: Escape, withdrawn consent or a mode change drops it and nothing is carried",
          arguments: Drop.allCases)
    func scopeDropsCorrection(drop: Drop) async throws {
        let (remote, h) = try await goalHarness([.respond(focusFirst), .respond(insertOntario), .respond(done)])
        _ = try await toInsertion(h)
        h.controller.beginCorrection()
        try #require(h.command.correction != nil)
        switch drop {
        case .escape:
            #expect(h.controller.escape())
            #expect(h.controller.notice == "Correction cancelled. Nothing more was done.")
            #expect(!h.controller.escape(), "with nothing left to cancel Escape is Stop")
        case .revokeConsent:
            await h.controller.revokeConsent()
        case .modeChange:
            h.controller.setMode(.guide)
        }
        await h.settle()
        #expect(h.command.correction == nil)
        #expect(!h.controller.canCorrect || drop == .escape)
        let before = await remote.bodies.count
        await h.submit("Use Quebec.")
        #expect(h.command.correctedGoal == nil)
        if drop == .revokeConsent {
            // A new card shows exactly what would be sent: the new text alone.
            #expect(h.controller.consentPrompt?.request == "Use Quebec.")
            #expect(await remote.bodies.count == before)
            return
        }
        let bodies = await remote.bodies
        try #require(bodies.count == before + 1)
        #expect(try context(bodies[before])["correction"] == nil)
    }

    @Test("The text review choice is kept: the corrected payload and its context are shown before anything is sent")
    func reviewKept() async throws {
        let (remote, h) = try await goalHarness([.respond(focusFirst), .respond(insertQuebec)], reviewingText: true)
        let first = try #require(h.command.approval)
        #expect(first.kind == .payload)
        await h.controller.approve(first)
        await h.settle()
        let focus = try #require(h.command.approval)
        #expect(focus.kind == .action(.focus, direction: nil))
        h.controller.beginCorrection()
        #expect(h.command.remote.reviewsText)
        await h.submit("Use Quebec.")
        let review = try #require(h.command.approval)
        #expect(review.kind == .payload)
        let preview = try #require(review.preview)
        #expect(preview.payloadText.contains("earlier_goals"))
        #expect(preview.payloadText.contains(goal))
        #expect(preview.categories.contains { $0.name == "Corrected goal" && $0.count == 1 })
        #expect(await remote.bodies.count == 1, "nothing is sent before Send")
        h.controller.reject(review)
        await h.settle()
        #expect(await remote.bodies.count == 1)
        #expect(h.command.remote.consentsToText && h.command.remote.reviewsText)
        #expect(h.accessibility.performed.isEmpty)
    }

    @Test("While armed, the banner follows the outstanding dispatch's report; the correction carries uncertainty only if it was submitted",
          arguments: [true, false])
    func uncertaintyFollowsReport(submitted: Bool) async throws {
        let (remote, h) = try await goalHarness([.respond(focusFirst), .respond(insertQuebec)])
        let latch = SessionLatch()
        let accessibility = h.accessibility
        if !submitted {
            // The target loses focus first: the dispatch is refused and never submitted.
            accessibility.beforePerform = { accessibility.frontmost = 999 }
        }
        accessibility.afterPerform = { await latch.wait() }
        let focus = try #require(h.command.approval)
        await h.controller.approve(focus)
        #expect(await eventuallyTrue { latch.isReached })

        h.controller.beginCorrection()
        #expect(h.command.correction?.lastStepUncertain == true, "provisional while the report is outstanding")
        latch.release()
        await h.settle()
        accessibility.beforePerform = nil
        #expect(h.command.correction?.lastStepUncertain == submitted, "the banner shows the settled report before anything is sent")
        #expect(CorrectionView.armedDetail(try #require(h.command.correction)).contains("may have taken effect") == submitted)
        #expect(await remote.bodies.count == 1)

        await h.submit("Use Quebec.")
        let bodies = await remote.bodies
        try #require(bodies.count == 2)
        let carried = try #require(try context(bodies[1])["correction"] as? [String: Any])
        #expect(carried["last_step_uncertain"] as? Bool == submitted)
        #expect(h.command.correctedGoal?.lastStepUncertain == submitted)
        #expect(h.accessibility.performed == (submitted ? [.focus] : []))
    }

    @Test("Chained corrections disclose exactly the bounded goals and progress sent, and keep inherited uncertainty")
    func chainedCorrections() async throws {
        let (remote, h) = try await goalHarness([.respond(focusFirst)] + Array(repeating: .respond(insertQuebec), count: 4))
        let latch = SessionLatch()
        h.accessibility.afterPerform = { await latch.wait() }
        let focus = try #require(h.command.approval)
        await h.controller.approve(focus)
        #expect(await eventuallyTrue { latch.isReached })
        h.controller.beginCorrection()
        latch.release()
        await h.settle()
        h.accessibility.afterPerform = nil
        #expect(h.command.correction?.lastStepUncertain == true, "the focus step was submitted but never verified")

        let corrections = ["Use Quebec.", "Quebec, please.", "Really, Quebec.", "Quebec it is."]
        var sent: [[String]] = []
        var shown: [CommandCorrection] = []
        for (index, text) in corrections.enumerated() {
            if index > 0 {
                #expect(h.command.approval?.text == "Quebec")
                #expect(!h.command.status.effectUncertain, "the corrected task itself dispatched nothing")
                h.controller.beginCorrection()
            }
            shown.append(try #require(h.command.correction))
            await h.submit(text)
            let bodies = await remote.bodies
            try #require(bodies.count == index + 2)
            let carried = try #require(try context(bodies[index + 1])["correction"] as? [String: Any])
            #expect(carried["last_step_uncertain"] as? Bool == true, "uncertainty is inherited by every later correction")
            #expect((carried["verified_progress"] as? [String])?.isEmpty == true)
            sent.append(try #require(carried["earlier_goals"] as? [String]))
        }
        #expect(sent == [[goal], [goal, corrections[0]], [goal, corrections[0], corrections[1]],
                         [goal, corrections[1], corrections[2]]], "the original goal and the most recent corrections")
        #expect(shown.map(\.goal) == [goal] + corrections.prefix(3))
        #expect(shown.map(\.earlierGoals) == sent.map { $0.count - 1 }, "the banner counts exactly the goals sent")
        #expect(shown.allSatisfy { $0.verifiedSteps == 0 && $0.lastStepUncertain })
        #expect(CorrectionView.armedDetail(shown[3]).contains("The goal and 2 earlier goals go with your correction as context."))
        #expect(h.accessibility.performed == [.focus])
    }

    @Test("The banner states the goals and verified steps carried")
    func disclosureText() {
        func detail(_ goals: Int, _ steps: Int) -> String {
            CorrectionView.armedDetail(CommandCorrection(goal: goal, earlierGoals: goals, verifiedSteps: steps, lastStepUncertain: false))
        }
        #expect(detail(0, 0).contains("The goal goes with your correction as context."))
        #expect(detail(0, 1).contains("The goal and its 1 verified step go with"))
        #expect(detail(1, 0).contains("The goal and 1 earlier goal go with"))
        #expect(detail(2, 3).contains("The goal, 2 earlier goals and 3 verified steps go with"))
        #expect(!detail(2, 3).contains("may have taken effect"))
    }

    @Test("A correction is always taken by a model request: \"find the settings icon\" goes to the model with its context, never to the visual-fallback card",
          arguments: CorrectionInput.allCases)
    func visualFallbackUnreachable(input: CorrectionInput) async throws {
        let (remote, h) = try await goalHarness([.respond(focusFirst), .respond(insertOntario), .respond(done)])
        _ = try await toInsertion(h)
        h.controller.beginCorrection()
        h.controller.setModelFirst(false)
        #expect(h.controller.modelFirst, "interpretation cannot change under consent, so the correction stays model-first")
        await request("find the settings icon", h, input)
        #expect(h.controller.consentPrompt == nil, "no consent card, and no visual-fallback card")
        #expect(h.command.status.intent == .open)
        #expect(!h.command.remote.consentsToImages)
        let bodies = await remote.bodies
        try #require(bodies.count == 3)
        let carried = try #require(try context(bodies[2])["correction"] as? [String: Any])
        #expect(carried["earlier_goals"] as? [String] == [goal])
        #expect(h.command.correctedGoal?.goal == goal)
    }

    enum ScopeChange: String, CaseIterable, Sendable {
        case targetLost, modelSwitch
    }

    @Test("Target loss or a model switch drops an armed correction; nothing earlier is carried or sent",
          arguments: ScopeChange.allCases)
    func scopeChangeDropsCorrection(change: ScopeChange) async throws {
        let (remote, h) = try await goalHarness([.respond(focusFirst), .respond(insertOntario)])
        _ = try await toInsertion(h)
        h.controller.beginCorrection()
        try #require(h.command.correction != nil)
        switch change {
        case .targetLost:
            h.window = nil
            await h.controller.refreshTarget()
            #expect(h.ended.first?.0 == .targetLost)
        case .modelSwitch:
            await remote.connections.select(remote.connections.connections[0].id, model: SessionRemoteFixture.untestedModel)
        }
        await h.settle()
        #expect(h.command.correction == nil)
        #expect(h.command.correctedGoal == nil)
        #expect(!h.controller.canCorrect)
        await h.submit("Use Quebec.")
        #expect(h.command.correctedGoal == nil)
        #expect(await remote.bodies.count == 2, "nothing more is sent: no consent covers a new target or model")
        #expect(h.accessibility.performed == [.focus])
    }

    @Test("Correct is offered only for a model goal in progress, never for local commands or a finished goal")
    func availability() async throws {
        let remote = SessionRemoteFixture(steps: [.respond(done)])
        await remote.ready()
        let h = SessionHarness(connections: remote.connections)
        #expect(await h.start())
        #expect(!h.controller.canCorrect)
        h.controller.setModelFirst(false)
        await h.submit("show me the search field")
        #expect(h.command.highlight?.isModelProposed == false)
        #expect(!h.controller.canCorrect, "a local command is not a model goal")
        h.controller.beginCorrection()
        #expect(h.command.correction == nil)

        let (goalRemote, g) = try await goalHarness([.respond(done)])
        #expect(await goalRemote.bodies.count == 1)
        #expect(g.command.status.reason == .modelDone)
        #expect(!g.controller.canCorrect, "a finished goal is followed up, not corrected")
    }

    enum CorrectionReentry: String, CaseIterable, Sendable {
        case stop, newRequest
    }

    @Test("Stop or a new goal from an observer as a spoken correction begins owns the session: the correction's context is never kept for it",
          arguments: CorrectionReentry.allCases)
    func reentrantSpokenCorrection(reentry: CorrectionReentry) async throws {
        let insertMontreal = sessionProposal("insertUserText", element: "e1", textReference: "literal:Montreal")
        let (remote, h) = try await goalHarness([.respond(focusFirst), .respond(insertOntario), .respond(insertMontreal)])
        _ = try await toInsertion(h)
        h.controller.beginCorrection()
        try #require(h.command.correction != nil)
        h.controller.voicePhaseChanged(from: .idle, to: .listening(.holdButton))
        await h.settle()
        h.controller.voicePhaseChanged(from: .listening(.holdButton), to: .finalizing(.holdButton))
        await h.settle()
        try #require(h.command.status.state == .listening)
        let newGoal = "Put Montreal in the search field."
        var armed = false
        var reentered = false
        // The first status published for the accepted transcript is the
        // correction's cleared presentation, before its decision is handled.
        let observer = h.command.$status.sink { status in
            MainActor.assumeIsolated {
                guard armed, !reentered, status.state == .listening, h.command.correction == nil else { return }
                reentered = true
                switch reentry {
                case .stop: h.command.stop()
                case .newRequest: h.command.submit(newGoal, modelFirst: true)
                }
            }
        }
        armed = true
        await h.controller.receive(.transcript(FinalTranscript(text: "Use Quebec.", trigger: .holdButton,
                                                               recordingNanoseconds: 1, releaseToFinalNanoseconds: 1)))
        observer.cancel()
        await h.settle()
        h.controller.voicePhaseChanged(from: .finalizing(.holdButton), to: .idle)
        await h.settle()
        #expect(reentered)
        #expect(h.command.correction == nil)
        #expect(h.command.correctedGoal == nil, "the correction's context was never kept for the session the observer took over")
        let bodies = await remote.bodies
        switch reentry {
        case .stop:
            #expect(h.command.status.state == .inactive)
            #expect(!h.controller.canCorrect)
            #expect(bodies.count == 2, "nothing more is sent")
        case .newRequest:
            try #require(bodies.count == 3)
            let sent = try context(bodies[2])
            #expect(sent["request"] as? String == newGoal)
            #expect(sent["correction"] == nil, "the newer goal is sent standalone, never with the older correction's context")
            #expect(!(try instructions(bodies[2]).contains(ProposalSchema.correctionRule)))
            #expect(h.command.status.engineError == nil)
            #expect(h.command.approval?.text == "Montreal", "the newer goal runs to its own approval")
        }
        #expect(h.accessibility.performed == [.focus])
    }
}

// MARK: - Window images wait for an interrupted corrected task's dispatch report

/// Grants consent through the session, returning the failure if refused.
@MainActor
private func widen(_ h: SessionHarness, images: Bool = true) async throws -> ProviderFailure? {
    let offer = try #require(h.command.remote.consentOffer)
    do throws(ProviderFailure) {
        try await h.command.grantConsent(offer, allowingImages: images, reviewingText: false)
        return nil
    } catch {
        return error
    }
}

extension SessionCorrectionTests {
    /// A corrected Act goal under text consent whose focus step is approved
    /// and dispatched, its report held by `latch`, then interrupted. With
    /// `submitted` false the target loses focus first: the dispatch is
    /// refused, so the report makes the task resumable.
    private func interruptedCorrectedDispatch(submitted: Bool, _ latch: SessionLatch,
                                              after: [ScriptedProvider.Step]) async throws -> (SessionRemoteFixture, SessionHarness) {
        let (remote, h) = try await goalHarness([.respond(focusFirst), .respond(focusFirst)] + after)
        try #require(h.command.approval != nil)
        h.controller.beginCorrection()
        await h.submit("Use Quebec.")
        try #require(h.command.correctedGoal?.goal == goal)
        try #require(await remote.bodies.count == 2)
        let focus = try #require(h.command.approval)
        let accessibility = h.accessibility
        if !submitted { accessibility.beforePerform = { accessibility.frontmost = 999 } }
        accessibility.afterPerform = { await latch.wait() }
        await h.controller.approve(focus)
        #expect(await eventuallyTrue { latch.isReached })
        // Escape while the dispatch is still being reported (no settle: it would wait for the report).
        h.command.escape()
        #expect(await eventuallyTrue { h.command.status.state == .interrupted })
        accessibility.beforePerform = nil
        return (remote, h)
    }

    @Test("Window images wait for an interrupted corrected task's dispatch report: unsubmitted, the task resumes with its correction context; submitted, images can be turned on and nothing is resumed",
          arguments: [false, true])
    func imagesWaitForInterruptedDispatch(submitted: Bool) async throws {
        let latch = SessionLatch()
        let (remote, h) = try await interruptedCorrectedDispatch(submitted: submitted, latch, after: [.respond(done)])
        #expect(h.command.hasUnreportedDispatch)
        #expect(!h.controller.canResume, "the report decides whether it can be resumed")
        #expect(h.controller.goalImageRestriction
            == "Wait until the interrupted step of the corrected task is reported before turning on window images.")
        #expect(!h.controller.canChangeGoalImages)
        await h.controller.setGoalImages(true)
        #expect(h.controller.notice == h.controller.goalImageRestriction, "the toggle says why")
        // The session refuses too, whatever the toggle showed.
        #expect(try await widen(h) == .requestInFlight)
        #expect(!h.command.remote.consentsToImages)
        #expect(h.command.remote.consentsToText)
        #expect(h.command.correctedGoal?.goal == goal, "the correction context is kept")

        latch.release()
        await h.settle()
        h.accessibility.afterPerform = nil
        #expect(!h.command.hasUnreportedDispatch)
        #expect(h.accessibility.performed == (submitted ? [.focus] : []))
        #expect(await remote.bodies.count == 2)

        if submitted {
            // Settled, and not resumable: images can be turned on now.
            #expect(!h.command.status.canResume)
            #expect(!h.controller.canResume)
            #expect(h.controller.goalImageRestriction == nil)
            #expect(h.controller.canChangeGoalImages)
            #expect(h.controller.canCorrect, "the correction context is still intact")
            #expect(try await widen(h) == nil)
            await h.settle()
            #expect(h.command.remote.consentsToImages)
            #expect(h.command.correctedGoal == nil)
            // The wider grant discarded the earlier goals and verified progress:
            // correcting now would carry only the latest, relative instruction.
            #expect(!h.controller.canCorrect)
            #expect(!h.command.canCorrect)
            h.controller.beginCorrection()
            #expect(h.command.correction == nil)
            #expect(!h.command.beginCorrection())
            #expect(h.command.correction == nil)
            #expect(!h.command.requestScope.isCorrection, "the next request is a new goal")
            h.command.resume()
            await h.settle()
            #expect(await remote.bodies.count == 2, "nothing is sent standalone")
            #expect(h.accessibility.performed == [.focus])
            #expect(!h.controller.canCorrect)
            return
        }

        // Resumable now: the resumable guidance holds, and the session still refuses.
        #expect(h.controller.canResume)
        #expect(h.controller.goalImageRestriction
            == "Resume the corrected task or start a new request before turning on window images.")
        #expect(!h.controller.canChangeGoalImages)
        #expect(try await widen(h) == .requestInFlight)
        #expect(!h.command.remote.consentsToImages)
        #expect(h.command.correctedGoal?.goal == goal)

        await h.controller.resume()
        await h.settle()
        let bodies = await remote.bodies
        try #require(bodies.count == 3)
        #expect(try context(bodies[2])["request"] as? String == "Use Quebec.")
        let carried = try #require(try context(bodies[2])["correction"] as? [String: Any])
        #expect(carried["earlier_goals"] as? [String] == [goal], "Resume keeps the correction context")
        #expect(h.command.correctedGoal?.goal == goal)
        #expect(!String(decoding: bodies[2], as: UTF8.self).contains("input_image"))
    }

    @Test("Turning on window images keeps an uncorrected goal correctable: its goal is the whole chain")
    func imagesKeepOrdinaryCorrection() async throws {
        let (remote, h) = try await goalHarness([.respond(focusFirst)])
        try #require(h.command.approval != nil)
        #expect(try await widen(h) == nil)
        await h.settle()
        #expect(h.command.remote.consentsToImages)
        #expect(h.controller.canCorrect)
        h.controller.beginCorrection()
        let armed = try #require(h.command.correction)
        #expect(armed.goal == goal)
        #expect(armed.earlierGoals == 0)
        #expect(await remote.bodies.count == 1)
    }

    @Test("Switching to Guide drops the corrected task even before its dispatch report arrives",
          arguments: [false, true])
    func guideAllowsImagesAfterDroppingCorrection(submitted: Bool) async throws {
        let latch = SessionLatch()
        let (remote, h) = try await interruptedCorrectedDispatch(submitted: submitted, latch, after: [])
        h.controller.setMode(.guide)
        #expect(h.command.status.state == .ready)
        #expect(h.command.hasUnreportedDispatch)
        #expect(h.controller.goalImageRestriction == nil)
        #expect(h.controller.canChangeGoalImages)
        let failure = try await widen(h)
        latch.release()
        await h.settle()
        h.accessibility.afterPerform = nil
        #expect(failure == nil)
        #expect(h.command.remote.consentsToImages)
        #expect(!h.controller.canResume)
        h.command.resume()
        await h.settle()
        #expect(await remote.bodies.count == 2)
    }

    @Test("Withdrawing remote help is never held back by an unreported dispatch of a corrected task; the late report resumes nothing")
    func withdrawalDuringUnreportedDispatch() async throws {
        let latch = SessionLatch()
        let (remote, h) = try await interruptedCorrectedDispatch(submitted: false, latch, after: [.respond(done)])
        #expect(h.command.hasUnreportedDispatch)
        // Narrowing (here all the way) runs at once, while the report is still outstanding.
        let withdrawal = Task { @MainActor in await h.controller.revokeConsent() }
        #expect(await eventuallyTrue { !h.command.remote.consentsToText })
        #expect(h.command.correctedGoal == nil)
        latch.release()
        await withdrawal.value
        await h.settle()
        h.accessibility.afterPerform = nil
        #expect(!h.controller.canResume)
        h.command.resume()
        await h.settle()
        #expect(await remote.bodies.count == 2, "nothing is sent standalone")
        #expect(h.accessibility.performed.isEmpty)
    }

    @Test("A corrected task started while a wider grant is in the coordinator keeps its context: the grant is withdrawn and nothing is sent standalone")
    func correctionStartedDuringWidening() async throws {
        let remote = SessionRemoteFixture(steps: [.respond(focusFirst), .respond(insertQuebec)])
        await remote.ready()
        let gated = GatedAssistant(remote.connections.accounts.coordinator)
        let h = SessionHarness(connections: remote.connections, assistant: gated)
        #expect(await h.start())
        await h.act()
        h.controller.setModelFirst(true)
        await h.submit(goal)
        await h.controller.allowRemoteAndSend(try #require(h.controller.consentPrompt), allowingImages: false, reviewingText: false)
        await h.settle()
        try #require(h.command.approval != nil)
        h.controller.beginCorrection()
        try #require(h.command.correction != nil)
        #expect(h.command.correctedGoal == nil, "armed, not started: nothing holds a correction context yet")

        gated.holdGrants()
        let offer = try #require(h.command.remote.consentOffer)
        let grant = Task { @MainActor () -> ProviderFailure? in
            do throws(ProviderFailure) {
                try await h.command.grantConsent(offer, allowingImages: true, reviewingText: false)
                return nil
            } catch {
                return error
            }
        }
        #expect(await eventuallyTrue { gated.isWaiting })
        // The correction starts while the coordinator records the wider grant.
        await h.controller.submit("Use Quebec.")
        for _ in 0..<50 { await Task.yield() }
        #expect(h.command.correctedGoal?.goal == goal)
        gated.release()
        #expect(await grant.value == .requestInFlight)
        await h.settle()
        #expect(!h.command.remote.consentsToImages)
        #expect(!h.command.remote.consentsToText, "withdrawn, fail closed")
        #expect(h.command.correctedGoal == nil)
        let bodies = await remote.bodies
        #expect(bodies.count == 1, "the correction is never sent without its context")
        for body in bodies { #expect(!String(decoding: body, as: UTF8.self).contains("Use Quebec.")) }
        #expect(h.accessibility.performed.isEmpty)
    }
}

@MainActor
@Suite("Session controller: correcting goals with window images")
struct SessionCorrectionImageTests {
    @Test("With window images on, a correction captures and approves its own fresh image; the earlier one is never sent or carried")
    func freshImageOnly() async throws {
        let h = VisualHarness(steps: [.respond(done)])
        await h.start()
        h.controller.setModelFirst(true)
        let original = "where is the gear for the theme"
        await h.submit(original)
        let prompt = try #require(h.controller.consentPrompt)
        await h.controller.allowRemoteAndSend(prompt, allowingImages: true, reviewingText: false)
        await h.settle()
        let earlier = try #require(h.command.approval)
        #expect(earlier.image != nil)
        #expect(h.frames.captures == 1)
        #expect(h.controller.canCorrect)

        h.controller.beginCorrection()
        #expect(h.command.approval == nil)
        await h.controller.approve(earlier)
        await h.settle()
        #expect(await h.remote.bodies.isEmpty, "the earlier image is never sent")

        await h.submit("the one for notifications instead")
        let fresh = try #require(h.command.approval)
        #expect(fresh.image != nil)
        #expect(fresh.id != earlier.id)
        #expect(h.frames.captures == 2, "the correction captures its own image")
        #expect(h.command.remote.consentsToImages, "the image choice is kept")
        await h.controller.approve(fresh)
        await h.settle()
        let bodies = await h.remote.bodies
        try #require(bodies.count == 1)
        let text = String(decoding: bodies[0], as: UTF8.self)
        #expect(text.components(separatedBy: "input_image").count == 2, "exactly one image: the approved fresh one")
        let carried = try #require(try context(bodies[0])["correction"] as? [String: Any])
        #expect(carried["earlier_goals"] as? [String] == [original])
        #expect((carried["verified_progress"] as? [String])?.isEmpty == true)
    }

    @Test("Turning window images off drops an armed correction: the next request carries no earlier goal")
    func goalImagesChangeDropsCorrection() async throws {
        let h = VisualHarness(steps: [.respond(done)])
        await h.start()
        h.controller.setModelFirst(true)
        await h.submit("where is the gear for the theme")
        let prompt = try #require(h.controller.consentPrompt)
        await h.controller.allowRemoteAndSend(prompt, allowingImages: true, reviewingText: false)
        await h.settle()
        #expect(h.command.approval?.image != nil)
        h.controller.beginCorrection()
        await h.settle()
        try #require(h.command.correction != nil)
        #expect(h.controller.canChangeGoalImages)
        await h.controller.setGoalImages(false)
        await h.settle()
        #expect(!h.command.remote.consentsToImages)
        #expect(h.command.correction == nil, "a correction is bound to the grant it was armed under")
        await h.submit("the one for notifications instead")
        #expect(h.command.correctedGoal == nil)
        #expect(h.frames.captures == 1, "text only now")
        let bodies = await h.remote.bodies
        try #require(bodies.count == 1)
        #expect(try context(bodies[0])["correction"] == nil)
        #expect(!String(decoding: bodies[0], as: UTF8.self).contains("gear for the theme"))
    }
}

// MARK: - Scope losses discard everything started for a correction

/// How far a push-to-talk press for a correction got before its scope was lost.
enum CorrectionPressStage: String, CaseIterable, Sendable {
    /// Still held: recording.
    case recording
    /// Released: the recognizer is finalizing the transcript.
    case finalizing
}

/// How a transcript of that press reaches the controller after the loss.
enum LateDelivery: String, CaseIterable, Sendable {
    /// Delivered for the press it belongs to (read before the loss, as push to talk does).
    case boundToPress
    /// Delivered as if for whatever press is current now.
    case current
}

private func spoken(_ text: String) -> VoiceOutcome {
    .transcript(FinalTranscript(text: text, trigger: .holdButton, recordingNanoseconds: 1, releaseToFinalNanoseconds: 1))
}

/// Starts a hold-to-talk press and takes it to `stage`. Returns the press.
@MainActor
private func beginPress(_ controller: SessionController, to stage: CorrectionPressStage) -> UInt64 {
    controller.voicePhaseChanged(from: .idle, to: .listening(.holdButton))
    let press = controller.voicePress
    if stage == .finalizing {
        controller.voicePhaseChanged(from: .listening(.holdButton), to: .finalizing(.holdButton))
    }
    return press
}

/// Delivers a late transcript for `press`, then ends the press.
@MainActor
private func deliverLate(_ text: String, press: UInt64, _ delivery: LateDelivery, stage: CorrectionPressStage,
                         _ controller: SessionController) async {
    await controller.receive(spoken(text), press: delivery == .boundToPress ? press : nil)
    let phase: PushToTalkPhase = stage == .finalizing ? .finalizing(.holdButton) : .listening(.holdButton)
    controller.voicePhaseChanged(from: phase, to: .idle)
}

@MainActor
private final class AudioCancellations {
    var count = 0
}

extension SessionCorrectionTests {
    enum SpokenLoss: String, CaseIterable, Sendable {
        case revokeConsent, modeChange, modelSwitch, actFallsBackToGuide, targetLost
    }

    /// Applies `loss`. With `settling` off, only the remote queue is settled
    /// (a dispatch the test holds keeps the command session busy).
    private func lose(_ loss: SpokenLoss, _ h: SessionHarness, _ remote: SessionRemoteFixture, settling: Bool = true) async {
        switch loss {
        case .revokeConsent:
            await h.controller.revokeConsent()
        case .modeChange:
            h.controller.setMode(.guide)
        case .modelSwitch:
            await remote.connections.select(remote.connections.connections[0].id, model: SessionRemoteFixture.untestedModel)
        case .actFallsBackToGuide:
            // Act loses a capability: the engine falls back to Guide by itself, without setMode.
            h.accessibility.trusted = false
            await h.command.refreshCapabilities()
        case .targetLost:
            h.window = nil
            await h.controller.refreshTarget()
        }
        if settling { await h.settle() } else { await h.controller.settleRemote() }
    }

    @Test("Speech for a correction whose scope is lost is discarded: recording stops and a late transcript is never sent, as a correction or a new goal",
          arguments: SpokenLoss.allCases, CorrectionPressStage.allCases)
    func lateTranscriptAfterScopeLoss(loss: SpokenLoss, stage: CorrectionPressStage) async throws {
        for delivery in LateDelivery.allCases {
            let (remote, h) = try await goalHarness([.respond(focusFirst), .respond(insertOntario), .respond(done)])
            _ = try await toInsertion(h)
            h.controller.beginCorrection()
            try #require(h.command.correction != nil)
            let press = beginPress(h.controller, to: stage)
            await h.settle()
            try #require(h.command.status.state == .listening)
            let audioBefore = h.cancelledAudio

            await lose(loss, h, remote)
            #expect(h.command.correction == nil, "\(delivery)")
            #expect(h.command.status.state != .listening, "the recording is discarded with the correction")
            #expect(h.cancelledAudio > audioBefore, "push to talk is cancelled")

            let late = "Use Quebec."
            await deliverLate(late, press: press, delivery, stage: stage, h.controller)
            await h.settle()
            #expect(await remote.bodies.count == 2, "nothing is sent for it: \(loss) \(delivery)")
            #expect(h.command.correctedGoal == nil)
            #expect(h.command.approval == nil)
            #expect(h.controller.lastRequest != late, "the transcript never became a request")
            #expect(h.accessibility.performed == [.focus])
            #expect(h.accessibility.value.isEmpty)
            #expect(h.controller.notice?.localizedCaseInsensitiveContains("nothing") ?? true, "nothing claims it was used")
        }
    }

    @Test("Act falling back to Guide drops an armed correction; restoring Act does not revive it or its context")
    func actFallbackDropsCorrection() async throws {
        let (remote, h) = try await goalHarness([.respond(focusFirst), .respond(insertOntario), .respond(done)])
        _ = try await toInsertion(h)
        h.controller.beginCorrection()
        try #require(h.command.correction != nil)
        h.accessibility.trusted = false
        await h.command.refreshCapabilities()
        await h.settle()
        #expect(h.command.status.mode == .guide)
        #expect(h.command.correction == nil, "a correction is scoped to the mode it was armed in")
        #expect(h.controller.notice?.contains("correction was discarded") == true)

        h.accessibility.trusted = true
        await h.command.refreshCapabilities()
        await h.settle()
        await h.act()
        try #require(h.command.status.mode == .act)
        #expect(h.command.correction == nil, "restoring Act does not revive the correction")
        #expect(h.command.remote.consentsToText, "consent is unrelated to the mode")
        let request = "Use Quebec."
        await h.submit(request)
        #expect(h.command.correctedGoal == nil)
        let bodies = await remote.bodies
        try #require(bodies.count == 3)
        let sent = try context(bodies[2])
        #expect(sent["request"] as? String == request)
        #expect(sent["correction"] == nil, "a new goal with no earlier context")
        #expect(!String(decoding: bodies[2], as: UTF8.self).contains(goal))
    }

    enum HandBackLoss: String, CaseIterable, Sendable {
        case revokeConsent, modelSwitch, actFallsBackToGuide
    }

    @Test("A correction waiting for the focus hand-back returns to nothing when its scope is lost meanwhile",
          arguments: HandBackLoss.allCases, CorrectionInput.allCases)
    func handBackAfterScopeLoss(loss: HandBackLoss, input: CorrectionInput) async throws {
        let (remote, h) = try await goalHarness([.respond(focusFirst), .respond(insertOntario), .respond(done)])
        _ = try await toInsertion(h)
        h.controller.beginCorrection()
        try #require(h.command.correction != nil)
        let deferred = DeferredFocus()
        h.deferredFocus = deferred
        let correction = "Use Quebec."
        let pending: Task<Void, Never>
        switch input {
        case .typed:
            pending = Task { await h.controller.submit(correction) }
        case .spoken:
            let press = beginPress(h.controller, to: .finalizing)
            await h.settle()
            try #require(h.command.status.state == .listening)
            pending = Task { await h.controller.receive(spoken(correction), press: press) }
        }
        #expect(await deferred.waitForPending(1))
        let lossCase: SpokenLoss = switch loss {
        case .revokeConsent: .revokeConsent
        case .modelSwitch: .modelSwitch
        case .actFallsBackToGuide: .actFallsBackToGuide
        }
        await lose(lossCase, h, remote)
        #expect(h.command.correction == nil)
        deferred.resolveNext(true)
        await pending.value
        await h.settle()
        h.deferredFocus = nil
        if input == .spoken { h.controller.voicePhaseChanged(from: .finalizing(.holdButton), to: .idle) }
        #expect(await remote.bodies.count == 2, "nothing is sent for it")
        #expect(h.command.correctedGoal == nil)
        #expect(h.command.approval == nil)
        #expect(h.command.status.state != .listening)
        #expect(h.accessibility.performed == [.focus])
    }

    enum QueuedLoss: String, CaseIterable, Sendable {
        case revokeConsent, modelSwitch, modeChange
    }

    @Test("A correction queued behind an outstanding dispatch is discarded with its scope, typed or spoken",
          arguments: QueuedLoss.allCases, CorrectionInput.allCases)
    func queuedCorrectionAfterScopeLoss(loss: QueuedLoss, input: CorrectionInput) async throws {
        let (remote, h) = try await goalHarness([.respond(focusFirst), .respond(insertQuebec), .respond(done)])
        let latch = SessionLatch()
        h.accessibility.afterPerform = { await latch.wait() }
        let focus = try #require(h.command.approval)
        await h.controller.approve(focus)
        #expect(await eventuallyTrue { latch.isReached })
        h.controller.beginCorrection()
        try #require(h.command.correction != nil)
        let correction = "Use Quebec."
        var press: UInt64 = 0
        switch input {
        case .typed: await h.controller.submit(correction)
        case .spoken: press = beginPress(h.controller, to: .recording)
        }
        #expect(h.command.hasQueuedAction, "waiting for the dispatch report")
        let lossCase: SpokenLoss = switch loss {
        case .revokeConsent: .revokeConsent
        case .modelSwitch: .modelSwitch
        case .modeChange: .modeChange
        }
        await lose(lossCase, h, remote, settling: false)
        #expect(h.command.correction == nil)
        #expect(!h.command.hasQueuedAction, "the queued correction is dropped with it")
        latch.release()
        await h.settle()
        if input == .spoken {
            #expect(h.command.status.state != .listening, "listening never begins for a dropped correction")
            await deliverLate(correction, press: press, .boundToPress, stage: .recording, h.controller)
        }
        await h.settle()
        #expect(await remote.bodies.count == 1, "nothing more is sent")
        #expect(h.command.correctedGoal == nil)
        #expect(h.command.approval == nil)
        #expect(h.accessibility.performed == [.focus])
    }

    @Test("Ordinary speech after a dropped correction is submitted normally")
    func ordinarySpeechAfterDrop() async throws {
        let (remote, h) = try await goalHarness([.respond(focusFirst), .respond(insertOntario), .respond(insertQuebec)])
        _ = try await toInsertion(h)
        h.controller.beginCorrection()
        let stale = beginPress(h.controller, to: .finalizing)
        await h.settle()
        h.controller.setMode(.guide)
        await h.settle()
        await deliverLate("Use Ontario.", press: stale, .boundToPress, stage: .finalizing, h.controller)
        await h.settle()
        #expect(await remote.bodies.count == 2)
        await h.act()

        let request = "Put Quebec in the search field."
        let press = beginPress(h.controller, to: .finalizing)
        await h.settle()
        #expect(press != stale)
        await h.controller.receive(spoken(request), press: press)
        await h.settle()
        h.controller.voicePhaseChanged(from: .finalizing(.holdButton), to: .idle)
        let bodies = await remote.bodies
        try #require(bodies.count == 3)
        let sent = try context(bodies[2])
        #expect(sent["request"] as? String == request)
        #expect(sent["correction"] == nil)
        #expect(h.command.approval?.text == "Quebec")
        #expect(h.controller.lastRequest == request)
    }
}

@MainActor
@Suite("Session controller: correction speech across window image changes")
struct SessionCorrectionImageScopeTests {
    private let original = "where is the gear for the theme"

    /// A model goal with window images on, its image approval declined by Correct.
    private func armedWithImages(_ steps: [ScriptedProvider.Step]) async throws -> (VisualHarness, AudioCancellations) {
        let h = VisualHarness(steps: steps)
        await h.start()
        let audio = AudioCancellations()
        h.controller.onCancelAudio = { audio.count += 1 }
        h.controller.setModelFirst(true)
        await h.submit(original)
        let prompt = try #require(h.controller.consentPrompt)
        await h.controller.allowRemoteAndSend(prompt, allowingImages: true, reviewingText: false)
        await h.settle()
        try #require(h.command.approval?.image != nil)
        h.controller.beginCorrection()
        await h.settle()
        try #require(h.command.correction != nil)
        try #require(h.controller.goalImagesEnabled)
        return (h, audio)
    }

    /// Re-runs the capability test of the same model: images pass or fail,
    /// proposals pass. Returns how many bodies the provider has received,
    /// the test's own requests included.
    @discardableResult
    private func reverify(_ h: VisualHarness) async -> Int {
        let id = h.remote.connections.connections[0].id
        await h.remote.connections.verify(id, model: SessionRemoteFixture.model, includeImage: true)
        await h.settle()
        return await h.remote.bodies.count
    }

    private static let verifyProposal = ScriptedProvider.Step.respond(sessionProposal("focus", element: "e1"))

    @Test("Turning window images off while a correction is spoken discards it: a late transcript is never sent standalone under the retained text consent",
          arguments: CorrectionPressStage.allCases, LateDelivery.allCases)
    func lateTranscriptAfterImageOptOut(stage: CorrectionPressStage, delivery: LateDelivery) async throws {
        let (h, audio) = try await armedWithImages([.respond(done)])
        let press = beginPress(h.controller, to: stage)
        await h.settle()
        try #require(h.command.status.state == .listening)
        await h.controller.setGoalImages(false)
        await h.settle()
        #expect(!h.command.remote.consentsToImages)
        #expect(h.command.remote.consentsToText, "text consent is kept")
        #expect(h.command.correction == nil)
        #expect(h.command.status.state != .listening, "the recording is discarded")
        #expect(audio.count >= 1)
        #expect(h.controller.notice?.contains("correction in progress was discarded") == true)

        let late = "the one for notifications instead"
        await deliverLate(late, press: press, delivery, stage: stage, h.controller)
        await h.settle()
        #expect(await h.remote.bodies.isEmpty, "never sent standalone")
        #expect(h.command.correctedGoal == nil)
        #expect(h.command.approval == nil)
        #expect(h.controller.lastRequest != late)
        #expect(h.frames.captures == 1)

        // Ordinary speech still works afterwards: a new goal, text only, with no earlier context.
        let next = beginPress(h.controller, to: .finalizing)
        await h.settle()
        await h.controller.receive(spoken(late), press: next)
        await h.settle()
        h.controller.voicePhaseChanged(from: .finalizing(.holdButton), to: .idle)
        let bodies = await h.remote.bodies
        try #require(bodies.count == 1)
        #expect(try context(bodies[0])["request"] as? String == late)
        #expect(try context(bodies[0])["correction"] == nil)
        #expect(!String(decoding: bodies[0], as: UTF8.self).contains(original))
        #expect(h.frames.captures == 1, "text only now")
    }

    @Test("Losing image verification of the same model narrows consent like the opt-out: the correction and its speech are discarded and a restore revives neither",
          arguments: CorrectionPressStage.allCases)
    func imageVerificationLoss(stage: CorrectionPressStage) async throws {
        let (h, audio) = try await armedWithImages([
            Self.verifyProposal, .respond(#"{"color":"red"}"#), Self.verifyProposal, .respond(#"{"color":"green"}"#), .respond(done),
        ])
        let press = beginPress(h.controller, to: stage)
        await h.settle()
        try #require(h.command.status.state == .listening)
        let verified = await reverify(h)
        #expect(h.command.remote.selection?.capabilities.imageInput.isVerified == false)
        #expect(h.command.remote.isAvailable)
        #expect(!h.command.remote.consentsToImages)
        #expect(h.command.remote.consentsToText, "text consent is kept")
        #expect(h.command.correction == nil, "consent actually narrowed: the correction ends like a manual opt-out")
        #expect(h.command.status.state != .listening)
        #expect(audio.count >= 1)

        let late = "the one for notifications instead"
        await deliverLate(late, press: press, .boundToPress, stage: stage, h.controller)
        await h.settle()
        #expect(await h.remote.bodies.count == verified, "only the capability test reached the provider")
        #expect(h.controller.lastRequest != late)

        let restored = await reverify(h)
        #expect(h.command.remote.selection?.capabilities.imageInput.isVerified == true)
        #expect(!h.command.remote.consentsToImages, "image consent does not return with the flag")
        #expect(h.command.correction == nil, "nor does the correction")
        await h.submit(late)
        #expect(h.command.correctedGoal == nil)
        let bodies = await h.remote.bodies
        try #require(bodies.count == restored + 1)
        #expect(try context(bodies[restored])["request"] as? String == late)
        #expect(try context(bodies[restored])["correction"] == nil)
        #expect(!String(decoding: bodies[restored], as: UTF8.self).contains(original))
        #expect(h.frames.captures == 1)
    }

    @Test("Image verification loss with no correction armed keeps ordinary speech")
    func imageVerificationLossKeepsOrdinarySpeech() async throws {
        let h = VisualHarness(steps: [Self.verifyProposal, .respond(#"{"color":"red"}"#), .respond(done)])
        await h.start()
        h.controller.setModelFirst(true)
        await h.submit(original)
        await h.controller.allowRemoteAndSend(try #require(h.controller.consentPrompt), allowingImages: true, reviewingText: false)
        await h.settle()
        #expect(h.controller.escape())
        await h.settle()
        try #require(h.command.correction == nil)
        let verified = await reverify(h)
        #expect(!h.command.remote.consentsToImages)
        let request = "the one for notifications"
        let press = beginPress(h.controller, to: .finalizing)
        await h.settle()
        try #require(h.command.status.state == .listening)
        await h.controller.receive(spoken(request), press: press)
        await h.settle()
        h.controller.voicePhaseChanged(from: .finalizing(.holdButton), to: .idle)
        let bodies = await h.remote.bodies
        try #require(bodies.count == verified + 1)
        #expect(try context(bodies[verified])["request"] as? String == request)
        #expect(h.controller.lastRequest == request)
    }
}

// MARK: - Send binds typed requests; stale drafts are never sent

/// What made a draft typed for a correction stale before it was sent.
enum StaleDraftCause: String, CaseIterable, Sendable {
    /// Cancel Correction.
    case cancelled
    /// A scope change dropped the correction (here a mode change).
    case dropped
    /// Used by a spoken correction, then Correct again: another correction is armed.
    case rearmed
}

extension SessionCorrectionTests {
    /// What the panel's Send does: binds the draft at once, then submits in a task.
    private func send(_ text: String, _ h: SessionHarness) async -> Bool {
        guard let scope = h.controller.bindDraft(text) else { return false }
        await h.controller.submit(text, scope: scope)
        await h.settle()
        return true
    }

    @Test("Send binds the correction at once: Cancel Correction before its task runs cancels it, and nothing is superseded")
    func sendBindsBeforeTheTask() async throws {
        let (remote, h) = try await goalHarness([.respond(focusFirst), .respond(insertOntario), .respond(insertQuebec)])
        _ = try await toInsertion(h)
        h.controller.beginCorrection()
        await h.settle()
        let text = "Use Quebec."
        h.controller.draftEdited(text)
        let scope = try #require(h.controller.bindDraft(text))
        #expect(scope.isCorrection, "sent for the armed correction")

        // The task Send scheduled has not run yet.
        h.controller.cancelCorrection()
        await h.settle()
        let resumable = h.controller.canResume
        await h.controller.submit(text, scope: scope)
        await h.settle()
        #expect(h.controller.notice?.hasPrefix("The correction you sent was discarded") == true)
        #expect(h.controller.lastRequest == goal)
        #expect(h.controller.canResume == resumable, "the stopped goal was not superseded")
        #expect(h.command.correctedGoal == nil)
        #expect(h.command.approval == nil)
        #expect(await remote.bodies.count == 2, "nothing was sent, as a correction or a new goal")
        #expect(h.accessibility.performed == [.focus])
    }

    @Test("A request sent as a new goal is cancelled when Correct comes before its task runs; the correction stays armed")
    func correctBeforeTheTaskCancelsNewGoal() async throws {
        let (remote, h) = try await goalHarness([.respond(focusFirst), .respond(insertOntario), .respond(insertQuebec)])
        _ = try await toInsertion(h)
        let text = "Put Quebec in the search field."
        h.controller.draftEdited(text)
        let scope = try #require(h.controller.bindDraft(text))
        #expect(!scope.isCorrection)
        h.controller.beginCorrection()
        await h.settle()
        await h.controller.submit(text, scope: scope)
        await h.settle()
        #expect(h.controller.notice?.hasPrefix("The request you sent was discarded because Correct was chosen") == true)
        #expect(h.command.correction != nil, "the correction is still waiting for its request")
        #expect(h.controller.lastRequest == goal)
        #expect(await remote.bodies.count == 2)
    }

    @Test("A draft typed before Correct is sent as the correction")
    func draftBeforeCorrectFollowsIt() async throws {
        let (remote, h) = try await goalHarness([.respond(focusFirst), .respond(insertOntario), .respond(insertQuebec)])
        _ = try await toInsertion(h)
        let text = "Use Quebec."
        h.controller.draftEdited(text)
        h.controller.beginCorrection()
        await h.settle()
        #expect(await send(text, h))
        #expect(h.command.correctedGoal?.goal == goal)
        let bodies = await remote.bodies
        try #require(bodies.count == 3)
        #expect((try context(bodies[2])["correction"] as? [String: Any])?["earlier_goals"] as? [String] == [goal])
        #expect(h.command.approval?.text == "Quebec")
    }

    @Test("A draft typed for a correction that is gone is never sent, as a new goal or another correction; sending it again sends it for what is armed then",
          arguments: StaleDraftCause.allCases)
    func staleDraftIsNotSent(cause: StaleDraftCause) async throws {
        let (remote, h) = try await goalHarness([.respond(focusFirst), .respond(insertOntario), .respond(insertQuebec), .respond(insertQuebec)])
        _ = try await toInsertion(h)
        h.controller.beginCorrection()
        await h.settle()
        let text = "Use Quebec."
        let spokenCorrection = "Use Quebec instead."
        h.controller.draftEdited(text)
        switch cause {
        case .cancelled:
            h.controller.cancelCorrection()
        case .dropped:
            h.controller.setMode(.guide)
        case .rearmed:
            await request(spokenCorrection, h, .spoken)
            try #require(h.command.correctedGoal?.goal == goal)
            try #require(h.command.approval != nil)
            h.controller.beginCorrection()
            try #require(h.command.correction?.goal == spokenCorrection)
        }
        await h.settle()
        let sent = cause == .rearmed ? 3 : 2

        #expect(!(await send(text, h)), "the stale draft is kept, not sent")
        let expected = cause == .rearmed
            ? "This request was typed for an earlier correction, so it was not sent. Send it again to use it as the current correction."
            : "This request was typed for a correction that was cancelled, so it was not sent. Send it again to start it as a new goal."
        #expect(h.controller.notice == expected)
        #expect(await remote.bodies.count == sent)
        #expect(h.controller.lastRequest == (cause == .rearmed ? spokenCorrection : goal))
        #expect((h.command.correction != nil) == (cause == .rearmed))

        // Sent again, deliberately: for exactly what is armed now.
        #expect(await send(text, h))
        let bodies = await remote.bodies
        try #require(bodies.count == sent + 1)
        let carried = try context(bodies[sent])["correction"] as? [String: Any]
        #expect(try context(bodies[sent])["request"] as? String == text)
        if cause == .rearmed {
            #expect(carried?["earlier_goals"] as? [String] == [goal, spokenCorrection])
            #expect(h.command.correctedGoal?.goal == spokenCorrection)
        } else {
            #expect(carried == nil, "a new goal, with no earlier context")
            #expect(h.command.correctedGoal == nil)
        }
    }

    @Test("Replacing a nonempty draft during a correction keeps it bound after cancellation")
    func replaceDraftDuringCorrection() async throws {
        let (remote, h) = try await goalHarness([.respond(focusFirst), .respond(insertOntario), .respond(insertQuebec)])
        _ = try await toInsertion(h)
        h.controller.draftEdited("Another request")
        h.controller.beginCorrection()
        // Select All and paste delivers the replacement without an empty edit.
        h.controller.draftEdited("Use Quebec.")
        h.controller.cancelCorrection()
        await h.settle()
        #expect(!(await send("Use Quebec.", h)))
        #expect(await remote.bodies.count == 2)
        #expect(h.controller.lastRequest == goal)
    }

    @Test("Emptying the draft forgets what it was typed for")
    func emptiedDraftRebinds() async throws {
        let (remote, h) = try await goalHarness([.respond(focusFirst), .respond(insertOntario), .respond(insertQuebec)])
        _ = try await toInsertion(h)
        h.controller.beginCorrection()
        h.controller.draftEdited("Use Quebec.")
        h.controller.cancelCorrection()
        await h.settle()
        h.controller.draftEdited("")
        let text = "Put Quebec in the search field."
        h.controller.draftEdited(text)
        #expect(await send(text, h))
        let bodies = await remote.bodies
        try #require(bodies.count == 3)
        #expect(try context(bodies[2])["correction"] == nil)
    }
}

// MARK: - Window images while correcting

extension SessionCorrectionImageScopeTests {
    /// The same model's capability test runs again and image input fails;
    /// waits until the session has narrowed image consent. Never settles, so
    /// it can run while a query or the remote queue is held.
    private static func loseImageVerification(_ h: VisualHarness) async {
        let id = h.remote.connections.connections[0].id
        await h.remote.connections.verify(id, model: SessionRemoteFixture.model, includeImage: true)
        for _ in 0..<500 where h.command.remote.consentsToImages { await Task.yield() }
    }

    private static let failedImageTest: [ScriptedProvider.Step] = [verifyProposal, .respond(#"{"color":"red"}"#)]

    @Test("A corrected goal whose element query is pending when the same model loses image verification ends as the opt-out ends it: its instruction is never sent standalone")
    func imageVerificationLossDuringCorrectedQuery() async throws {
        let (h, _) = try await armedWithImages(Self.failedImageTest + [.respond(done)])
        let correction = "the one for notifications instead"
        let observed = CorrectedQuery()
        h.window.hook(atSnapshot: h.window.snapshots + 1) {
            // The corrected task waits for its elements (a pending query in the core).
            observed.corrected = h.command.correctedGoal?.goal
            await Self.loseImageVerification(h)
            observed.narrowed = !h.command.remote.consentsToImages
        }
        await h.submit(correction)
        #expect(h.window.hookRan)
        #expect(observed.corrected == original, "the query belonged to the corrected task")
        #expect(observed.narrowed)
        #expect(h.command.remote.consentsToText, "text consent is kept")
        #expect(h.command.correctedGoal == nil)
        #expect(h.command.status.state == .ready, "the corrected task ended")
        #expect(!h.controller.canResume, "and cannot be resumed standalone")
        #expect(h.command.approval == nil)
        let bodies = await h.remote.bodies
        #expect(bodies.count == 2, "only the capability test reached the provider")
        #expect(!bodies.contains { String(decoding: $0, as: UTF8.self).contains(correction) })
        #expect(h.frames.captures == 1)

        // A new request afterwards is an ordinary text-only goal.
        await h.submit(correction)
        let after = await h.remote.bodies
        try #require(after.count == 3)
        #expect(try context(after[2])["request"] as? String == correction)
        #expect(try context(after[2])["correction"] == nil)
        #expect(!String(decoding: after[2], as: UTF8.self).contains(original))
        #expect(h.frames.captures == 1)
    }

    @Test("Ordinary model work whose element query is pending when image verification is lost keeps running, text only")
    func imageVerificationLossDuringOrdinaryQuery() async throws {
        let h = VisualHarness(steps: Self.failedImageTest + [.respond(done)])
        await h.start()
        h.controller.setModelFirst(true)
        await h.submit(original)
        await h.controller.allowRemoteAndSend(try #require(h.controller.consentPrompt), allowingImages: true, reviewingText: false)
        await h.settle()
        try #require(h.command.approval?.image != nil)
        #expect(h.controller.escape())
        await h.settle()
        let request = "the one for notifications"
        h.window.hook(atSnapshot: h.window.snapshots + 1) { await Self.loseImageVerification(h) }
        await h.submit(request)
        #expect(h.window.hookRan)
        #expect(!h.command.remote.consentsToImages)
        let bodies = await h.remote.bodies
        try #require(bodies.count == 3)
        #expect(try context(bodies[2])["request"] as? String == request)
        #expect(!String(decoding: bodies[2], as: UTF8.self).contains("input_image"), "text only")
        #expect(h.frames.captures == 1)
        #expect(h.command.status.reason == .modelDone)
    }

    @Test("Image verification loss queued behind the remote queue narrows at once: a correction typed meanwhile is never sent and nothing is captured for it")
    func selectionHopNarrowsBeforeSuspending() async throws {
        let (h, _) = try await armedWithImages(Self.failedImageTest + [.respond(done)])
        let correction = "the one for notifications instead"
        h.controller.draftEdited(correction)
        h.gated.holdSelections()
        let id = h.remote.connections.connections[0].id
        await h.remote.connections.verify(id, model: SessionRemoteFixture.model, includeImage: true)
        for _ in 0..<500 where !h.gated.isWaiting { await Task.yield() }
        try #require(h.gated.isWaiting, "the new selection waits on the remote queue")
        #expect(!h.command.remote.consentsToImages, "narrowed before the selection suspended")
        #expect(h.command.correction == nil)
        #expect(h.controller.bindDraft(correction) == nil, "typed for the dropped correction")
        #expect(h.controller.notice?.contains("typed for a correction that was cancelled") == true)
        // Even submitted directly, it is a new goal now: no image is captured for it.
        await h.controller.submit(correction)
        for _ in 0..<50 { await Task.yield() }
        #expect(h.command.correctedGoal == nil)
        #expect(h.frames.captures == 1)

        h.gated.release()
        await h.settle()
        #expect(h.command.remote.selection?.capabilities.imageInput.isVerified == false)
        let bodies = await h.remote.bodies
        try #require(bodies.count == 3)
        #expect(try context(bodies[2])["request"] as? String == correction)
        #expect(try context(bodies[2])["correction"] == nil)
        #expect(!String(decoding: bodies[2], as: UTF8.self).contains(original))
        #expect(!String(decoding: bodies[2], as: UTF8.self).contains("input_image"))
        #expect(h.frames.captures == 1)
    }
}

/// What a held query observed (written on the main actor by the hook).
@MainActor
private final class CorrectedQuery {
    var corrected: String?
    var narrowed = false
}

extension SessionCorrectionImageTests {
    @Test("Only a resumable interruption keeps images off after sending a correction")
    func interruptedCorrectionImageAccess() async throws {
        let h = VisualHarness(steps: [.respond(done)])
        await h.start()
        h.controller.setModelFirst(true)
        await h.submit("where is the gear for the theme")
        await h.controller.allowRemoteAndSend(try #require(h.controller.consentPrompt), allowingImages: false, reviewingText: true)
        await h.settle()
        h.controller.beginCorrection()
        await h.settle()
        try #require(h.command.correction != nil)
        h.window.hook(atSnapshot: h.window.snapshots + 1) {
            #expect(h.command.correctedGoal != nil)
            #expect(h.controller.goalImageRestriction == nil)
            #expect(!h.controller.canChangeGoalImages)
            h.command.escape()
        }
        await h.submit("the one for notifications instead")
        try #require(h.window.hookRan)
        try #require(h.controller.canResume)
        #expect(!h.controller.canChangeGoalImages)
        await h.controller.setGoalImages(true)
        #expect(h.controller.notice?.contains("Resume") == true)
        h.command.supersedeRequest()
        try #require(!h.controller.canResume)
        #expect(h.controller.canChangeGoalImages)
        await h.controller.setGoalImages(true)
        await h.settle()
        #expect(h.command.remote.consentsToImages)
    }

    @Test("Window images can't be turned on during a correction, even from a toggle drawn before Correct; the correction and its notice are kept")
    func enablingImagesWaitsForCorrection() async throws {
        let h = VisualHarness(steps: [.respond(done)])
        await h.start()
        h.controller.setModelFirst(true)
        await h.submit("where is the gear for the theme")
        await h.controller.allowRemoteAndSend(try #require(h.controller.consentPrompt), allowingImages: false, reviewingText: true)
        await h.settle()
        try #require(h.command.approval != nil, "the text payload waits for review")
        #expect(h.controller.goalImageRestriction == nil)
        #expect(h.controller.canCorrect)

        h.controller.beginCorrection()
        await h.settle()
        try #require(h.command.correction != nil)
        #expect(h.controller.goalImageRestriction != nil)
        #expect(!h.controller.canChangeGoalImages)
        await h.controller.setGoalImages(true)
        await h.settle()
        #expect(!h.command.remote.consentsToImages)
        #expect(h.command.correction != nil, "never discarded silently")
        #expect(h.controller.notice == "Finish or cancel the correction before turning on window images.")

        h.controller.cancelCorrection()
        await h.settle()
        #expect(h.controller.goalImageRestriction == nil)
        #expect(h.controller.canChangeGoalImages)
        await h.controller.setGoalImages(true)
        await h.settle()
        #expect(h.command.remote.consentsToImages)
        #expect(await h.remote.bodies.isEmpty)
    }

    @Test("Turning window images off stays possible during a correction and says it was dropped")
    func optOutDuringCorrection() async throws {
        let h = VisualHarness(steps: [.respond(done)])
        await h.start()
        h.controller.setModelFirst(true)
        await h.submit("where is the gear for the theme")
        await h.controller.allowRemoteAndSend(try #require(h.controller.consentPrompt), allowingImages: true, reviewingText: false)
        await h.settle()
        h.controller.beginCorrection()
        await h.settle()
        try #require(h.command.correction != nil)
        #expect(h.controller.goalImageRestriction == nil)
        #expect(h.controller.canChangeGoalImages)
        await h.controller.setGoalImages(false)
        await h.settle()
        #expect(!h.command.remote.consentsToImages)
        #expect(h.command.correction == nil)
        #expect(h.controller.notice == "Window images are off. Model steps send text only. The correction in progress was discarded and nothing was sent for it.")
    }
}

// MARK: - Speech for a correction keeps the stopped goal until it is taken up

/// How speech for a correction ended without being taken up.
enum UnusedCorrectionSpeech: String, CaseIterable, Sendable {
    case cancelledWhileRecording, cancelledWhileFinalizing, recognitionFailed, pushToTalkCancelled, recordingLimit
}

/// What the user does after a correction transcript came too late.
enum AfterLateCorrection: String, CaseIterable, Sendable {
    case speakAgain, resumeOriginal
}

extension SessionCorrectionTests {
    /// The goal taken over at the native boundary of its approved insertion
    /// (after its verified focus step), so nothing was typed and it is
    /// resumable, then corrected.
    private func armedCorrection(_ steps: [ScriptedProvider.Step]) async throws -> (SessionRemoteFixture, SessionHarness) {
        let (remote, h) = try await goalHarness(steps)
        let insert = try await toInsertion(h)
        let input = h.input
        h.accessibility.beforePerform = { input.physical(.pointerMove, to: SessionHarness.targetPID) }
        await h.controller.approve(insert)
        #expect(await eventuallyTrue { h.command.status.state == .interrupted })
        await h.settle()
        h.accessibility.beforePerform = nil
        try #require(h.accessibility.performed == [.focus])
        try #require(h.command.status.allowsResume)
        try #require(h.controller.canCorrect)
        h.controller.beginCorrection()
        try #require(h.command.correction?.verifiedSteps == 1)
        try #require(h.command.status.state == .interrupted)
        return (remote, h)
    }

    /// Resume continues the original goal: its own request and verified step, no correction.
    private func expectResumesOriginal(_ h: SessionHarness, _ remote: SessionRemoteFixture) async throws {
        #expect(h.controller.canResume)
        await h.controller.resume()
        await h.settle()
        let bodies = await remote.bodies
        try #require(bodies.count == 3)
        let sent = try context(bodies[2])
        #expect(sent["request"] as? String == goal)
        #expect(sent["correction"] == nil, "nothing of the unused correction is carried")
        #expect((sent["prior_outcomes"] as? [String])?.count == 1, "the verified focus step is kept")
        #expect(!String(decoding: bodies[2], as: UTF8.self).contains("Quebec"))
        #expect(h.command.correctedGoal == nil)
        #expect(h.command.approval?.text == "Ontario")
        #expect(h.accessibility.performed == [.focus])
    }

    @Test("Speech for a correction that is never taken up keeps the stopped goal: Cancel Correction, then Resume continues it",
          arguments: UnusedCorrectionSpeech.allCases)
    func unusedCorrectionSpeechKeepsTheGoal(end: UnusedCorrectionSpeech) async throws {
        let (remote, h) = try await armedCorrection([.respond(focusFirst), .respond(insertOntario), .respond(insertOntario)])
        let stage: CorrectionPressStage = end == .cancelledWhileFinalizing ? .finalizing : .recording
        _ = beginPress(h.controller, to: stage)
        await h.settle()
        try #require(h.command.status.state == .listening)
        #expect(!h.controller.canResume, "nothing is resumed while the correction is spoken")
        let phase: PushToTalkPhase = stage == .finalizing ? .finalizing(.holdButton) : .listening(.holdButton)
        switch end {
        case .cancelledWhileRecording, .cancelledWhileFinalizing:
            h.controller.cancelCorrection()
        case .recognitionFailed:
            await h.controller.receive(.failed(.startFailed))
            h.controller.voicePhaseChanged(from: phase, to: .idle)
        case .pushToTalkCancelled:
            await h.controller.receive(.cancelled(.user))
            h.controller.voicePhaseChanged(from: phase, to: .idle)
        case .recordingLimit:
            h.clock.advance(by: 30_000_000_000)
            await h.settle()
            #expect(h.command.status.reason == .voiceFailed)
            h.controller.voicePhaseChanged(from: phase, to: .idle)
        }
        await h.settle()
        #expect(h.command.status.state == .interrupted, "\(end)")
        #expect(h.command.status.allowsResume, "\(end)")
        #expect(h.command.status.verifiedSteps == 1)
        if end == .cancelledWhileRecording || end == .cancelledWhileFinalizing {
            #expect(h.command.correction == nil)
        } else {
            #expect(h.command.correction?.goal == goal, "the correction stays armed")
            #expect(h.command.requestScope.isCorrection)
            #expect(!h.controller.canResume, "Resume is not offered over a correction")
            h.controller.cancelCorrection()
            await h.settle()
        }
        #expect(await remote.bodies.count == 2, "nothing is sent for the unused speech")
        try await expectResumesOriginal(h, remote)
    }

    @Test("A correction spoken again after a recognition failure replaces the stopped goal; Resume then continues the correction")
    func correctionRetriedAfterFailure() async throws {
        let (remote, h) = try await armedCorrection([.respond(focusFirst), .respond(insertOntario), .respond(insertQuebec),
                                                     .respond(insertQuebec)])
        _ = beginPress(h.controller, to: .recording)
        await h.settle()
        await h.controller.receive(.failed(.startFailed))
        h.controller.voicePhaseChanged(from: .listening(.holdButton), to: .idle)
        await h.settle()
        try #require(h.command.correction != nil)

        let correction = "Use Quebec."
        await request(correction, h, .spoken)
        await h.settle()
        #expect(h.command.correction == nil, "consumed by the transcript")
        #expect(h.command.correctedGoal?.goal == goal)
        var bodies = await remote.bodies
        try #require(bodies.count == 3)
        var sent = try context(bodies[2])
        #expect(sent["request"] as? String == correction)
        var carried = try #require(sent["correction"] as? [String: Any])
        #expect(carried["earlier_goals"] as? [String] == [goal])
        #expect((carried["verified_progress"] as? [String])?.count == 1)
        #expect(carried["last_step_uncertain"] as? Bool == false)
        let insert = try #require(h.command.approval)
        #expect(insert.text == "Quebec")

        // The original goal was replaced: Resume continues the correction.
        let input = h.input
        h.accessibility.beforePerform = { input.physical(.pointerMove, to: SessionHarness.targetPID) }
        await h.controller.approve(insert)
        #expect(await eventuallyTrue { h.command.status.state == .interrupted })
        await h.settle()
        h.accessibility.beforePerform = nil
        try #require(h.controller.canResume)
        await h.controller.resume()
        await h.settle()
        bodies = await remote.bodies
        try #require(bodies.count == 4)
        sent = try context(bodies[3])
        #expect(sent["request"] as? String == correction)
        carried = try #require(sent["correction"] as? [String: Any])
        #expect(carried["earlier_goals"] as? [String] == [goal])
        #expect(h.command.approval?.text == "Quebec")
        #expect(h.accessibility.performed == [.focus])
    }

    @Test("A correction transcript arriving at the finalization deadline is never taken up: the stopped goal, its correction context and Resume stay as they were",
          arguments: AfterLateCorrection.allCases)
    func lateCorrectionTranscript(next: AfterLateCorrection) async throws {
        let answer: ScriptedProvider.Step = next == .speakAgain ? .respond(insertQuebec) : .respond(insertOntario)
        let (remote, h) = try await armedCorrection([.respond(focusFirst), .respond(insertOntario), answer])
        let armed = try #require(h.command.correction)
        _ = beginPress(h.controller, to: .finalizing)
        await h.settle()
        try #require(h.command.status.state == .listening)
        // The window closes while the transcript is handed over; it is
        // submitted at that very instant, before the session's timer runs.
        h.clock.advance(by: 5_000_000_000)
        h.command.submitTranscript("Use Quebec.", modelFirst: true)
        #expect(h.command.status.reason == .voiceFailed)
        #expect(h.command.status.state == .interrupted)
        #expect(h.command.status.allowsResume, "the stopped goal is still resumable")
        #expect(h.command.status.verifiedSteps == 1)
        #expect(h.command.correction == armed, "the correction is still armed, as disclosed")
        #expect(h.command.requestScope.isCorrection)
        #expect(h.command.correctedGoal == nil)
        h.controller.voicePhaseChanged(from: .finalizing(.holdButton), to: .idle)
        await h.settle()
        #expect(h.command.status.state == .interrupted)
        #expect(await remote.bodies.count == 2, "nothing was sent")

        switch next {
        case .speakAgain:
            await request("Use Quebec.", h, .spoken)
            await h.settle()
            let bodies = await remote.bodies
            try #require(bodies.count == 3)
            let carried = try #require(try context(bodies[2])["correction"] as? [String: Any])
            #expect(carried["earlier_goals"] as? [String] == [goal], "the goal is carried as before")
            #expect((carried["verified_progress"] as? [String])?.count == 1, "and its verified step")
            #expect(h.command.correctedGoal?.goal == goal)
            #expect(h.command.approval?.text == "Quebec")
        case .resumeOriginal:
            h.controller.cancelCorrection()
            await h.settle()
            try await expectResumesOriginal(h, remote)
        }
    }

    @Test("A late correction transcript keeps an uncertain last step: the correction still says so when it is spoken again")
    func lateCorrectionTranscriptKeepsUncertainty() async throws {
        let (remote, h) = try await goalHarness([.respond(focusFirst), .respond(insertQuebec)])
        let latch = SessionLatch()
        h.accessibility.afterPerform = { await latch.wait() }
        await h.controller.approve(try #require(h.command.approval))
        #expect(await eventuallyTrue { latch.isReached })
        h.controller.beginCorrection()
        try #require(h.command.correction != nil)
        _ = beginPress(h.controller, to: .recording)
        latch.release()
        await h.settle()
        h.accessibility.afterPerform = nil
        try #require(h.command.status.state == .listening)
        #expect(h.command.status.effectUncertain)
        #expect(h.command.correction?.lastStepUncertain == true)
        h.controller.voicePhaseChanged(from: .listening(.holdButton), to: .finalizing(.holdButton))
        await h.settle()

        h.clock.advance(by: 5_000_000_000)
        h.command.submitTranscript("Use Quebec.", modelFirst: true)
        #expect(h.command.status.reason == .voiceFailed)
        #expect(h.command.status.state == .ready, "a submitted step is never kept")
        #expect(!h.command.status.allowsResume)
        #expect(h.command.status.effectUncertain, "the uncertain step stays visible")
        #expect(h.command.correction?.lastStepUncertain == true, "the correction is still armed, uncertain")
        h.controller.voicePhaseChanged(from: .finalizing(.holdButton), to: .idle)
        await h.settle()
        #expect(await remote.bodies.count == 1)

        await request("Use Quebec.", h, .spoken)
        await h.settle()
        let bodies = await remote.bodies
        try #require(bodies.count == 2)
        let carried = try #require(try context(bodies[1])["correction"] as? [String: Any])
        #expect(carried["earlier_goals"] as? [String] == [goal])
        #expect((carried["verified_progress"] as? [String])?.isEmpty == true)
        #expect(carried["last_step_uncertain"] as? Bool == true)
        #expect(h.command.correctedGoal?.lastStepUncertain == true)
    }

    @Test("Superseded work is never kept for a correction's speech, and a late transcript does not revive it")
    func supersededGoalIsNotKept() async throws {
        let (remote, h) = try await armedCorrection([.respond(focusFirst), .respond(insertOntario), .respond(insertOntario)])
        h.command.supersedeRequest()
        #expect(!h.command.status.allowsResume)
        _ = beginPress(h.controller, to: .finalizing)
        await h.settle()
        try #require(h.command.status.state == .listening)
        h.clock.advance(by: 5_000_000_000)
        h.command.submitTranscript("Use Quebec.", modelFirst: true)
        #expect(h.command.status.reason == .voiceFailed)
        #expect(h.command.status.state == .ready)
        #expect(!h.command.status.canResume)
        #expect(h.command.correction != nil)
        h.controller.voicePhaseChanged(from: .finalizing(.holdButton), to: .idle)
        h.controller.cancelCorrection()
        await h.settle()
        #expect(!h.controller.canResume)
        h.command.resume()
        await h.settle()
        #expect(await remote.bodies.count == 2, "nothing is resumed or sent")
        #expect(h.accessibility.performed == [.focus])
    }

    @Test("Losing scope while a correction is spoken leaves the stopped goal exactly as losing it without speech does",
          arguments: SpokenLoss.allCases)
    func scopeLossWhileSpeakingMatchesInterrupted(loss: SpokenLoss) async throws {
        var outcomes: [(state: CommandState, resumable: Bool)] = []
        for speaking in [false, true] {
            let (remote, h) = try await armedCorrection([.respond(focusFirst), .respond(insertOntario), .respond(insertOntario)])
            if speaking {
                _ = beginPress(h.controller, to: .recording)
                await h.settle()
                try #require(h.command.status.state == .listening)
            }
            await lose(loss, h, remote)
            if speaking {
                h.controller.voicePhaseChanged(from: .listening(.holdButton), to: .idle)
                await h.settle()
            }
            #expect(h.command.correction == nil, "\(loss) speaking: \(speaking)")
            #expect(h.command.status.state != .listening)
            outcomes.append((h.command.status.state, h.command.status.allowsResume))
            #expect(await remote.bodies.count == 2, "nothing is sent")
        }
        #expect(outcomes[0].state == outcomes[1].state, "\(loss)")
        #expect(outcomes[0].resumable == outcomes[1].resumable, "\(loss)")
        if loss != .actFallsBackToGuide {
            #expect(!outcomes[1].resumable, "\(loss) invalidates the stopped goal")
        }
    }

    @Test("Window images can't be turned on while a correction of a corrected task is spoken: the task keeps its chain")
    func widenWhileSpeakingCorrectionOfCorrectedTask() async throws {
        let latch = SessionLatch()
        let (remote, h) = try await interruptedCorrectedDispatch(submitted: false, latch, after: [.respond(focusFirst)])
        latch.release()
        await h.settle()
        h.accessibility.afterPerform = nil
        try #require(h.controller.canResume)
        h.controller.beginCorrection()
        try #require(h.command.correction != nil)
        _ = beginPress(h.controller, to: .recording)
        await h.settle()
        try #require(h.command.status.state == .listening)

        #expect(try await widen(h) == .requestInFlight)
        #expect(!h.command.remote.consentsToImages)
        #expect(h.command.correction != nil)
        #expect(h.command.correctedGoal?.goal == goal, "the correction context is kept")

        h.controller.cancelCorrection()
        await h.settle()
        try #require(h.controller.canResume)
        await h.controller.resume()
        await h.settle()
        let bodies = await remote.bodies
        try #require(bodies.count == 3)
        #expect(try context(bodies[2])["request"] as? String == "Use Quebec.")
        let carried = try #require(try context(bodies[2])["correction"] as? [String: Any])
        #expect(carried["earlier_goals"] as? [String] == [goal], "Resume keeps the correction context")
    }
}

/// Where an observer re-enters the command session.
enum ReentryChannel: String, CaseIterable, Sendable {
    /// `onDecision`, as the controller reads each decision.
    case decision
    /// `$status`, as the app ends a session from its status.
    case status
}

/// Runs `body` once, re-entrantly, when `channel` first delivers `reason`.
@MainActor
private final class Reentry {
    private(set) var fired = false
    private let command: CommandSession
    private let previous: (@MainActor (CommandDecision) -> Void)?
    private var subscription: AnyCancellable?

    init(_ channel: ReentryChannel, _ command: CommandSession, on reason: CommandReason,
         _ body: @escaping @MainActor () -> Void) {
        self.command = command
        previous = command.onDecision
        switch channel {
        case .decision:
            command.onDecision = { [previous] decision in
                previous?(decision)
                MainActor.assumeIsolated { self.fire(decision.reason == reason, body) }
            }
        case .status:
            subscription = command.$status.sink { status in
                MainActor.assumeIsolated { self.fire(status.reason == reason, body) }
            }
        }
    }

    private func fire(_ matches: Bool, _ body: () -> Void) {
        guard matches, !fired else { return }
        fired = true
        body()
    }

    func end() {
        subscription?.cancel()
        command.onDecision = previous
    }
}

extension SessionCorrectionTests {
    @Test("Stop from an observer of a late correction transcript ends the session: the stopped task, its correction and Resume are never put back",
          arguments: ReentryChannel.allCases)
    func reentrantStopOnLateCorrectionTranscript(channel: ReentryChannel) async throws {
        // A corrected task, stopped at its approval and corrected again.
        let (remote, h) = try await armedCorrection([.respond(focusFirst), .respond(insertOntario), .respond(insertQuebec)])
        await request("Use Quebec.", h, .typed)
        await h.settle()
        try #require(h.command.correctedGoal?.goal == goal)
        try #require(h.command.approval?.text == "Quebec")
        h.controller.beginCorrection()
        try #require(h.command.correction != nil)
        var dropped: [Bool] = []
        h.command.onCorrectionDropped = { dropped.append($0) }
        _ = beginPress(h.controller, to: .finalizing)
        await h.settle()
        try #require(h.command.status.state == .listening)
        h.clock.advance(by: 5_000_000_000)
        let reentry = Reentry(channel, h.command, on: .voiceFailed) { h.command.stop() }
        h.command.submitTranscript("Use Quebec.", modelFirst: true)
        reentry.end()
        #expect(reentry.fired, "the late transcript was refused while the observer watched")
        #expect(h.command.status.state == .inactive, "Stop is never overwritten by the refused transcript")
        #expect(h.command.status.reason == .stopped)
        #expect(!h.command.status.canResume)
        #expect(h.command.correction == nil, "the correction ended with the session")
        #expect(h.command.correctedGoal == nil)
        #expect(!h.command.requestScope.isCorrection)
        #expect(!h.command.canCorrect)
        #expect(h.command.target == nil)
        #expect(dropped.count <= 1, "the correction is dropped once, by Stop, never re-armed and dropped again")
        h.controller.voicePhaseChanged(from: .finalizing(.holdButton), to: .idle)
        await h.settle()
        #expect(h.command.status.state == .inactive)
        #expect(!h.controller.canResume)
        h.command.resume()
        await h.settle()
        #expect(await remote.bodies.count == 3, "nothing is resumed or sent")
        #expect(h.accessibility.performed == [.focus])
    }

    @Test("A correction transcript the engine refuses is never taken up: the stopped goal, its correction and Resume stay as they were")
    func refusedCorrectionTranscript() async throws {
        let (remote, h) = try await armedCorrection([.respond(focusFirst), .respond(insertOntario), .respond(insertOntario)])
        let armed = try #require(h.command.correction)
        _ = beginPress(h.controller, to: .finalizing)
        await h.settle()
        try #require(h.command.status.state == .listening)
        h.command.submitTranscript("Use \u{202E}Quebec.", modelFirst: true)
        #expect(h.command.status.reason == .controlCharacter)
        #expect(h.command.status.state == .interrupted)
        #expect(h.command.status.allowsResume, "the stopped goal is still resumable")
        #expect(h.command.status.verifiedSteps == 1)
        #expect(h.command.correction == armed, "the correction is still armed, as disclosed")
        #expect(h.command.requestScope.isCorrection)
        #expect(h.command.correctedGoal == nil)
        h.controller.voicePhaseChanged(from: .finalizing(.holdButton), to: .idle)
        await h.settle()
        #expect(await remote.bodies.count == 2, "nothing was sent")
        h.controller.cancelCorrection()
        await h.settle()
        try await expectResumesOriginal(h, remote)
    }
}
