import Combine
import CoreGraphics
import Foundation
import Testing
@testable import SwoopKit

// Requests that wait for the focus hand-back, takeover key routing, restarts
// and geometry recovery. Focus hand-backs are resolved by the test
// (``DeferredFocus``); key events go through the event tap's own
// classification. No permission, capture, native input, microphone or network.

private func transcript(_ text: String) -> VoiceOutcome {
    .transcript(FinalTranscript(text: text, trigger: .holdButton, recordingNanoseconds: 1, releaseToFinalNanoseconds: 1))
}

private let movedBounds = CGRect(x: 160, y: 100, width: 800, height: 600)
private let movedWindow = WindowDescriptor(windowNumber: 7, processID: SessionHarness.targetPID, applicationName: "Fixture",
                                           title: "Synthetic", bounds: movedBounds)
private let controlOptionK = TalkShortcut(keyCode: 0x28, modifiers: [.control, .option]) // ⌃⌥K
private let functionKey = TalkShortcut(keyCode: 0x60, modifiers: []) // F5
/// Left Option down, as the window server reports it (device and generic bits).
private let leftOptionDown = CGEventFlags(rawValue: CGEventFlags.maskAlternate.rawValue | 0x20)
/// Left Control and left Option down.
private let controlOptionDown = CGEventFlags(rawValue: leftOptionDown.rawValue | CGEventFlags.maskControl.rawValue | 0x01)

@MainActor
private func actHarness(_ h: SessionHarness = SessionHarness()) async -> (SessionHarness, DeferredFocus) {
    let focus = DeferredFocus()
    #expect(await h.start())
    await h.act()
    #expect(h.command.status.mode == .act)
    h.deferredFocus = focus
    return (h, focus)
}

@MainActor
@Suite("Session controller: one interaction per focus hand-back")
struct SessionInteractionTests {
    @Test("A later typed request supersedes one still waiting for focus, in either resolution order")
    func typedSupersedesTyped() async {
        for newestFirst in [false, true] {
            let (h, focus) = await actHarness()
            let first = Task { await h.controller.submit("click Save") }
            #expect(await focus.waitForPending(1))
            #expect(h.controller.isReturningFocus)
            let second = Task { await h.controller.submit("focus search") }
            #expect(await focus.waitForPending(2))
            if newestFirst {
                focus.resolveNewest(true)
                await second.value
                await h.settle()
                #expect(h.accessibility.performed == [.focus])
                focus.resolveNext(true)
                await first.value
            } else {
                focus.resolveNext(true)
                await first.value
                #expect(h.accessibility.snapshots == 0, "the superseded request never reached the engine")
                focus.resolveNext(true)
                await second.value
            }
            await h.settle()
            #expect(h.accessibility.performed == [.focus])
            #expect(h.command.candidates.isEmpty, "the earlier request never ran, before or after")
            #expect(h.command.status.reason == .verified)
            #expect(h.controller.lastRequest == "focus search")
            #expect(!h.controller.isReturningFocus)
        }
    }

    @Test("Escape cancels a request waiting for focus instead of stopping")
    func escapeCancelsWaitingRequest() async {
        let (h, focus) = await actHarness()
        let task = Task { await h.controller.submit("focus search") }
        #expect(await focus.waitForPending(1))
        #expect(h.controller.escapeCancelsWork)
        #expect(h.controller.escape())
        #expect(!h.controller.isReturningFocus)
        focus.resolveNext(true)
        await task.value
        await h.settle()
        #expect(h.accessibility.snapshots == 0)
        #expect(h.accessibility.performed.isEmpty)
        #expect(h.ended.isEmpty)
        #expect(h.command.status.isActive)
    }

    @Test("A mode change or teardown while focus is handed back drops the request")
    func modeChangeAndTeardown() async {
        for teardown in [false, true] {
            let (h, focus) = await actHarness()
            let task = Task { await h.controller.submit("focus search") }
            #expect(await focus.waitForPending(1))
            if teardown { h.controller.shutdown() } else { h.controller.setMode(.guide) }
            focus.resolveNext(true)
            await task.value
            if !teardown { await h.settle() }
            #expect(h.accessibility.snapshots == 0)
            #expect(h.accessibility.performed.isEmpty)
            #expect(h.command.status.reason != .guideOnly, "never submitted in the new mode")
        }
    }

    @Test("A model change while focus is handed back drops the request")
    func modelChange() async {
        let remote = SessionRemoteFixture()
        let id = await remote.ready()
        let (h, focus) = await actHarness(SessionHarness(connections: remote.connections))
        let task = Task { await h.controller.submit("focus search") }
        #expect(await focus.waitForPending(1))
        await remote.connections.select(id, model: SessionRemoteFixture.untestedModel)
        focus.resolveNext(true)
        await task.value
        await h.settle()
        #expect(h.accessibility.snapshots == 0)
        #expect(h.accessibility.performed.isEmpty)
        #expect(await remote.bodies.isEmpty)
    }

    @Test("Another voice press supersedes a transcript waiting for focus; the stale one never submits or cancels it")
    func voiceSupersededByNewPress() async {
        for staleReturns in [true, false] {
            let (h, focus) = await actHarness()
            h.controller.voicePhaseChanged(from: .idle, to: .listening(.shortcut))
            h.controller.voicePhaseChanged(from: .listening(.shortcut), to: .finalizing(.shortcut))
            await h.settle()
            let press = h.controller.voicePress
            let stale = Task { await h.controller.receive(transcript("focus search"), press: press) }
            #expect(await focus.waitForPending(1))
            h.controller.voicePhaseChanged(from: .finalizing(.shortcut), to: .idle)
            h.controller.voicePhaseChanged(from: .idle, to: .listening(.shortcut))
            await h.settle()
            #expect(h.command.status.state == .listening)
            #expect(h.cancelledAudio == 0, "the new press keeps its audio")
            focus.resolveNext(staleReturns)
            await stale.value
            await h.settle()
            #expect(h.command.status.state == .listening, "the replacement is still listening")
            #expect(h.cancelledAudio == 0)
            #expect(h.accessibility.snapshots == 0)
            #expect(h.controller.notice?.contains("Couldn't switch back") != true)

            // The new press's own transcript runs.
            h.controller.voicePhaseChanged(from: .listening(.shortcut), to: .finalizing(.shortcut))
            await h.settle()
            let current = Task { await h.controller.receive(transcript("focus search"), press: h.controller.voicePress) }
            #expect(await focus.waitForPending(1))
            focus.resolveNext(true)
            await current.value
            await h.settle()
            #expect(h.accessibility.performed == [.focus])
        }
    }

    @Test("An outcome of an earlier press never touches the current press")
    func outcomeOfEarlierPress() async {
        let h = SessionHarness()
        #expect(await h.start())
        h.controller.voicePhaseChanged(from: .idle, to: .listening(.holdButton))
        await h.settle()
        let old = h.controller.voicePress
        h.controller.voicePhaseChanged(from: .listening(.holdButton), to: .idle)
        h.controller.voicePhaseChanged(from: .idle, to: .listening(.holdButton))
        await h.settle()
        await h.controller.receive(transcript("show me the search field"), press: old)
        await h.controller.receive(.cancelled(.user), press: old)
        await h.settle()
        #expect(h.command.status.state == .listening)
        #expect(h.command.highlight == nil)
        #expect(h.accessibility.snapshots == 0)
        #expect(h.cancelledAudio == 0)
        #expect(h.controller.notice?.contains("newer spoken request") == true)
    }

    @Test("An approval waiting for focus is dropped by Cancel or by a newer request")
    func approvalSuperseded() async throws {
        for newRequest in [false, true] {
            let h = SessionHarness()
            h.accessibility.focus = .element(FakeWindowAccessibility.search)
            #expect(await h.start())
            await h.act()
            await h.submit("type hello")
            let approval = try #require(h.command.approval)
            let focus = DeferredFocus()
            h.deferredFocus = focus
            let approving = Task { await h.controller.approve(approval) }
            #expect(await focus.waitForPending(1))
            var request: Task<Void, Never>?
            if newRequest {
                request = Task { await h.controller.submit("focus search") }
                #expect(await focus.waitForPending(2))
            } else {
                h.controller.reject(approval)
            }
            focus.resolveNext(true)
            await approving.value
            await h.settle()
            #expect(h.accessibility.value.isEmpty, "nothing typed")
            #expect(!h.accessibility.performed.contains(.insertText("hello")))
            if let request {
                focus.resolveNext(true)
                await request.value
                await h.settle()
                #expect(h.accessibility.performed == [.focus])
            } else {
                #expect(h.accessibility.performed.isEmpty)
            }
        }
    }

    @Test("Resume runs after the hand-back, unless it was cancelled meanwhile")
    func resume() async throws {
        for cancel in [false, true] {
            let h = SessionHarness()
            #expect(await h.start())
            await h.act()
            let input = h.input
            h.accessibility.beforePerform = { input.physical(.pointerMove, to: SessionHarness.targetPID) }
            await h.submit("focus search")
            #expect(await eventuallyTrue { h.command.status.state == .interrupted })
            try #require(h.command.status.allowsResume)
            h.accessibility.beforePerform = nil
            let focus = DeferredFocus()
            h.deferredFocus = focus
            let resuming = Task { await h.controller.resume() }
            #expect(await focus.waitForPending(1))
            if cancel { #expect(h.controller.escape()) }
            focus.resolveNext(true)
            await resuming.value
            await h.settle()
            if cancel {
                #expect(h.command.status.state == .interrupted)
                #expect(h.accessibility.performed.isEmpty)
            } else {
                #expect(h.accessibility.performed == [.focus])
            }
        }
    }

    /// An interruption that can be resumed, before any hand-back is deferred.
    private func interrupted(_ h: SessionHarness) async throws {
        #expect(await h.start())
        await h.act()
        let input = h.input
        h.accessibility.beforePerform = { input.physical(.pointerMove, to: SessionHarness.targetPID) }
        await h.submit("focus search")
        #expect(await eventuallyTrue { h.command.status.state == .interrupted })
        try #require(h.controller.canResume)
        h.accessibility.beforePerform = nil
    }

    @Test("Input outside the panel while focus is handed back drops a typed request, Resume or spoken request",
          arguments: ["typed", "resume", "spoken"])
    func takeoverDuringHandBack(_ path: String) async throws {
        let h = SessionHarness()
        if path == "resume" { try await interrupted(h) } else { #expect(await h.start()); await h.act() }
        if path == "spoken" {
            h.controller.voicePhaseChanged(from: .idle, to: .listening(.shortcut))
            h.controller.voicePhaseChanged(from: .listening(.shortcut), to: .finalizing(.shortcut))
            await h.settle()
        }
        let focus = DeferredFocus()
        h.deferredFocus = focus
        let task = Task {
            switch path {
            case "resume": await h.controller.resume()
            case "spoken": await h.controller.receive(transcript("focus search"), press: h.controller.voicePress)
            default: await h.controller.submit("focus search")
            }
        }
        #expect(await focus.waitForPending(1))
        // Panel clicks and pointer travel are not a takeover; a click in another app is.
        h.input.physical(.pointerButton, to: SessionHarness.ownPID)
        h.input.physical(.pointerMove, to: SessionHarness.targetPID)
        #expect(h.gate.state.handBack?.takenOver == false)
        h.input.physical(.pointerButton, to: 999)
        focus.resolveNext(true)
        await task.value
        await h.settle()
        #expect(h.accessibility.performed.isEmpty, "\(path)")
        #expect(h.controller.notice?.contains("You used the mouse or keyboard") == true, "\(path)")
        #expect(h.command.status.state != .listening)
        #expect(h.gate.state.handBack == nil)
        if path == "resume" { #expect(h.command.status.state == .interrupted) }
    }

    @Test("A click between focus confirmation and arming the command cancels the request")
    func takeoverAsCommandStarts() async {
        let h = SessionHarness()
        #expect(await h.start())
        await h.act()
        let observe = h.command.onDecision
        var injected = false
        h.command.onDecision = { decision in
            observe?(decision)
            if decision.effect == .queryElements, !injected {
                injected = true
                h.input.physical(.pointerButton, to: SessionHarness.targetPID)
            }
        }
        await h.submit("focus search")
        h.command.onDecision = observe
        #expect(injected)
        #expect(h.accessibility.performed.isEmpty)
        #expect(h.gate.state.handBack == nil)
        await h.submit("focus search")
        #expect(h.accessibility.performed == [.focus])
    }

    @Test("A hand-back with only panel clicks and pointer travel goes ahead")
    func handBackWithoutTakeover() async {
        let (h, focus) = await actHarness()
        let task = Task { await h.controller.submit("focus search") }
        #expect(await focus.waitForPending(1))
        h.input.physical(.pointerButton, to: SessionHarness.ownPID)
        h.input.physical(.pointerMove, to: 999)
        focus.resolveNext(true)
        await task.value
        await h.settle()
        #expect(h.accessibility.performed == [.focus])
        #expect(h.gate.state.handBack == nil)
    }

    @Test("A failed replacement cannot resume the command it interrupted while resolving")
    func replacementInterruptsResolution() async {
        let h = SessionHarness()
        #expect(await h.start())
        await h.act()
        h.command.submit("scroll down")
        #expect(h.command.status.state == .resolving)
        h.focusReturns = false
        await h.controller.submit("click Save")
        #expect(h.controller.lastRequest == "click Save")
        #expect(!h.controller.canResume)
        h.focusReturns = true
        await h.controller.resume()
        await h.settle()
        #expect(h.accessibility.performed.isEmpty)
    }

    @Test("Losing Act during a move cannot restore an older model request under the replacement label")
    func supersessionSurvivesCapabilityChanges() async throws {
        let remote = SessionRemoteFixture(steps: [.respond(sessionProposal("done"))])
        await remote.ready()
        let h = SessionHarness(connections: remote.connections)
        #expect(await h.start())
        await h.act()
        let offer = try #require(h.command.remote.consentOffer)
        try await h.command.grantConsent(offer, allowingImages: false, reviewingText: false)
        h.command.submit("where is my calendar")
        #expect(h.command.status.state == .resolving)
        h.focusReturns = false
        await h.controller.submit("click Save")
        let interrupted = h.command.status.generation
        h.window = movedWindow
        h.accessibility.geometryFailures = [.geometryChanged]
        await h.controller.refreshTarget()
        await h.controller.refreshTarget()
        await h.settle()
        #expect(h.command.status.generation != interrupted)
        #expect(h.controller.lastRequest == "click Save")
        #expect(!h.controller.canResume)
        h.focusReturns = true
        await h.controller.resume()
        h.command.resume()
        await h.settle()
        #expect(await remote.bodies.isEmpty)
        #expect(h.accessibility.performed.isEmpty)
    }

    @Test("A queued command cannot survive Escape or a failed replacement", arguments: [false, true])
    func discardQueuedRequest(replace: Bool) async {
        let sequencer = CommandSequencer()
        let h = SessionHarness(sequencer: sequencer)
        #expect(await h.start())
        await h.act()
        let report = DeferredFocus()
        let dispatch = sequencer.beginDispatch()
        sequencer.track(dispatch, Task {
            _ = await report.wait()
            sequencer.endDispatch(dispatch)
        })
        #expect(await report.waitForPending(1))
        await h.controller.submit("scroll down")
        #expect(h.command.hasQueuedAction)
        if replace {
            h.focusReturns = false
            await h.controller.submit("click Save")
        } else {
            #expect(h.controller.escapeCancelsWork)
            #expect(h.controller.escape())
        }
        #expect(!h.command.hasQueuedAction)
        report.resolveNext(true)
        await h.settle()
        #expect(h.accessibility.performed.isEmpty)
    }

    @Test("A replacement supersedes a pending approval before its hand-back, and a failed one never resumes the old task")
    func replacementSupersedesAtOnce() async throws {
        let h = SessionHarness()
        h.accessibility.focus = .element(FakeWindowAccessibility.search)
        #expect(await h.start())
        await h.act()
        await h.submit("type hello")
        let approval = try #require(h.command.approval)
        let focus = DeferredFocus()
        h.deferredFocus = focus
        let replacing = Task { await h.controller.submit("focus search") }
        #expect(await focus.waitForPending(1))
        #expect(h.command.approval == nil, "the approval can't be answered while the replacement waits")
        await h.controller.approve(approval)
        focus.resolveNext(false)
        await replacing.value
        await h.settle()
        #expect(h.accessibility.value.isEmpty)
        #expect(h.accessibility.performed.isEmpty)

        // Interrupted, then a replacement whose hand-back fails: Resume is gone.
        let r = SessionHarness()
        try await interrupted(r)
        r.focusReturns = false
        await r.submit("scroll down")
        #expect(r.controller.lastRequest == "scroll down")
        #expect(r.command.status.state == .interrupted)
        #expect(!r.controller.canResume, "the old task is never resumed under the new request")
        r.focusReturns = true
        await r.controller.resume()
        await r.settle()
        #expect(r.accessibility.performed.isEmpty)
    }
}

@MainActor
@Suite("Session controller: the selected window after the hand-back")
struct SessionHandBackTests {
    @Test("Work waits (bounded) until the selected window itself is ready")
    func waitsUntilReady() async {
        let h = SessionHarness(handBackTimeout: .seconds(3))
        h.handBacks = [.success(.otherWindowFocused), .success(.focusUnknown), .success(.ready)]
        #expect(await h.start())
        await h.act()
        await h.submit("focus search")
        #expect(h.handBackChecks == 3)
        #expect(h.accessibility.performed == [.focus])
    }

    @Test("A window that never becomes ready refuses with the reason; nothing is submitted")
    func refusesWithReason() async {
        let cases: [(Result<AccessibilityHandBack, AccessibilityFailure>, String)] = [
            (.success(.dialogFocused), "dialog or sheet"),
            (.success(.otherWindowFocused), "Another Fixture window"),
            (.success(.focusUnknown), "couldn't tell what is focused"),
            (.success(.applicationInactive), "Couldn't switch back"),
            (.failure(.windowNotFound), "couldn't confirm the selected window"),
        ]
        for (status, message) in cases {
            let h = SessionHarness()
            h.handBacks = [status]
            #expect(await h.start())
            await h.act()
            await h.submit("focus search")
            #expect(h.accessibility.snapshots == 0, "\(status)")
            #expect(h.accessibility.performed.isEmpty)
            #expect(h.controller.notice?.contains(message) == true, "\(String(describing: h.controller.notice))")
        }
    }

    @Test("An approval whose window is covered by a dialog is rejected; nothing is typed")
    func approvalRefused() async throws {
        let h = SessionHarness()
        h.accessibility.focus = .element(FakeWindowAccessibility.search)
        #expect(await h.start())
        await h.act()
        await h.submit("type hello")
        let approval = try #require(h.command.approval)
        h.handBacks = [.success(.dialogFocused)]
        await h.controller.approve(approval)
        await h.settle()
        #expect(h.command.approval == nil)
        #expect(h.command.status.reason == .approvalRejected)
        #expect(h.accessibility.value.isEmpty)
        #expect(h.controller.notice?.contains("dialog or sheet") == true)
    }
}

@MainActor
@Suite("Session controller: which keys are a takeover")
struct SessionTakeoverKeyTests {
    private func performs(_ h: SessionHarness, during event: @escaping @Sendable () -> Void) async -> Bool {
        h.accessibility.beforePerform = event
        await h.submit("focus search")
        return h.accessibility.performed == [.focus]
    }

    @Test("The Return key-up after a typed Act request is not a takeover")
    func returnKeyUp() async {
        let h = SessionHarness(exemption: TalkShortcutExemption())
        #expect(await h.start())
        await h.act()
        let input = h.input
        #expect(await performs(h) { input.key(.keyUp, keyCode: 0x24, to: SessionHarness.targetPID) })
        #expect(h.command.status.reason == .verified)
    }

    @Test("Lifting the talk shortcut's modifier after its release is not a takeover")
    func modifierReleaseAfterShortcut() async {
        let exemption = TalkShortcutExemption()
        exemption.setShortcut(controlOptionK)
        let h = SessionHarness(exemption: exemption)
        #expect(await h.start())
        await h.act()
        let input = h.input
        #expect(await performs(h) { input.key(.flagsChanged, keyCode: 0x3A, flags: [], to: SessionHarness.targetPID) })
    }

    @Test("The registered shortcut's own press is exempt; any other key press still cancels, held or not")
    func onlyTheShortcutPress() async {
        let exemption = TalkShortcutExemption()
        exemption.setShortcut(controlOptionK)
        let filter: EventTapInputSource.KeyFilter = exemption.matches
        let target = SessionHarness.targetPID
        let cases: [(String, @Sendable (FakeInputSource) -> Void, Bool)] = [
            ("shortcut press", { $0.key(.keyDown, keyCode: 0x28, flags: controlOptionDown, filter: filter, to: target) }, true),
            ("unrelated key", { $0.key(.keyDown, keyCode: 0x00, flags: controlOptionDown, filter: filter, to: target) }, false),
            ("shortcut key, other modifiers", {
                $0.key(.keyDown, keyCode: 0x28, flags: CGEventFlags(rawValue: controlOptionDown.rawValue | CGEventFlags.maskShift.rawValue | 0x02),
                       filter: filter, to: target)
            }, false),
            ("modifier press", { $0.key(.flagsChanged, keyCode: 0x38, flags: CGEventFlags(rawValue: CGEventFlags.maskShift.rawValue | 0x02), to: target) }, false),
            // Hands-free waits for the next key to tell ⌃⌥K from typing; takeover never does.
            ("the shortcut's own modifier press", { $0.key(.flagsChanged, keyCode: 0x3A, flags: controlOptionDown, filter: filter, to: target) }, false),
        ]
        for (name, send, exempt) in cases {
            let h = SessionHarness(exemption: exemption)
            #expect(await h.start())
            await h.act()
            let input = h.input
            #expect(await performs(h) { send(input) } == exempt, "\(name)")
            if !exempt { #expect(h.accessibility.refusals.contains(.cancelled), "\(name)") }
        }
        // Unregistered (inactive, unavailable or being re-recorded): its press is an ordinary key.
        exemption.setShortcut(nil)
        let h = SessionHarness(exemption: exemption)
        #expect(await h.start())
        await h.act()
        let input = h.input
        #expect(!(await performs(h) { input.key(.keyDown, keyCode: 0x28, flags: controlOptionDown, filter: filter, to: target) }))
    }

    @Test("The event tap tells releases from presses and passes only the filter's yes or no")
    func keyFacts() {
        let exemption = TalkShortcutExemption()
        exemption.setShortcut(controlOptionK)
        let filter: EventTapInputSource.KeyFilter = exemption.matches
        func facts(_ type: CGEventType, _ keyCode: Int64, _ flags: CGEventFlags, _ filter: EventTapInputSource.KeyFilter? = nil) -> [Bool] {
            let facts = EventTapInputSource.keyFacts(type, keyCode: keyCode, flags: flags, filter: filter)
            return [facts.isRelease, facts.matchesKeyFilter]
        }
        let alternate = CGEventFlags.maskAlternate.rawValue
        #expect(facts(.keyUp, 0x24, []) == [true, false])
        #expect(facts(.keyDown, 0x00, []) == [false, false])
        #expect(facts(.flagsChanged, 0x3A, leftOptionDown) == [false, false], "left Option pressed")
        #expect(facts(.flagsChanged, 0x3A, []) == [true, false], "left Option released")
        #expect(facts(.flagsChanged, 0x3A, CGEventFlags(rawValue: alternate | 0x40)) == [true, false], "left released, right held")
        #expect(facts(.flagsChanged, 0x3D, leftOptionDown) == [true, false], "right released, left held")
        #expect(facts(.flagsChanged, 0x3A, .maskAlternate) == [false, false], "no device bits: a press")
        #expect(facts(.flagsChanged, 0x39, []) == [false, false], "Caps Lock is never a release")
        #expect(facts(.keyDown, 0x28, controlOptionDown, filter) == [false, true])
        #expect(facts(.keyDown, 0x28, [], filter) == [false, false])
        #expect(facts(.keyUp, 0x28, controlOptionDown, filter) == [true, false], "the filter sees key-downs only")
        #expect(facts(.flagsChanged, 0x3F, [], filter) == [false, false], "Fn is not part of ⌃⌥K")
        exemption.setShortcut(functionKey)
        #expect(facts(.flagsChanged, 0x3F, [], filter) == [true, false], "Fn let go: a release, for a function-key shortcut")
        #expect(facts(.flagsChanged, 0x3F, .maskSecondaryFn, filter) == [false, false], "Fn pressed")
        #expect(facts(.flagsChanged, 0x3F, []) == [false, false], "no filter: an ordinary key")
        exemption.setShortcut(nil)
        #expect(facts(.keyDown, 0x28, controlOptionDown, filter) == [false, false])
        #expect(facts(.flagsChanged, 0x3F, [], filter) == [false, false])

        // Modifier presses: a yes or no only, for Command, Shift, Option and Control going down.
        func modifier(_ type: CGEventType, _ keyCode: Int64, _ flags: CGEventFlags) -> Bool {
            EventTapInputSource.keyFacts(type, keyCode: keyCode, flags: flags, filter: nil).isModifierPress
        }
        #expect(modifier(.flagsChanged, 0x3A, leftOptionDown), "left Option pressed")
        #expect(modifier(.flagsChanged, 0x3A, .maskAlternate), "no device bits: still a modifier press")
        #expect(modifier(.flagsChanged, 0x38, CGEventFlags(rawValue: CGEventFlags.maskShift.rawValue | 0x02)), "left Shift pressed")
        #expect(!modifier(.flagsChanged, 0x3A, []), "a release is not a press")
        #expect(!modifier(.flagsChanged, 0x39, []), "Caps Lock is an ordinary key")
        #expect(!modifier(.flagsChanged, 0x3F, .maskSecondaryFn), "no filter: Fn is an ordinary key")
        #expect(!modifier(.keyDown, 0x28, controlOptionDown), "a key-down with Control and Option held is a key")
        #expect(!modifier(.keyUp, 0x3A, []))
        // Fn is a modifier press only while the registered shortcut is a function key.
        func fnPressIsModifier(_ shortcut: TalkShortcut?) -> Bool {
            exemption.setShortcut(shortcut)
            return EventTapInputSource.keyFacts(.flagsChanged, keyCode: 0x3F, flags: .maskSecondaryFn, filter: filter).isModifierPress
        }
        #expect(fnPressIsModifier(functionKey), "Fn going down for F5")
        #expect(!fnPressIsModifier(controlOptionK), "Fn is not part of ⌃⌥K")
        #expect(!fnPressIsModifier(nil), "nothing registered")
    }

    @Test("The shortcuts these tests register pass registration validation; ⌥Space does not")
    func testShortcutsAreRegistrable() {
        #expect(controlOptionK.isValid)
        #expect(functionKey.isValid)
        #expect(TalkShortcut(keyCode: 0x31, modifiers: [.option]).rejection == .needsTwoModifiers)
    }

    @Test("Fn going down cancels acting work at once, even for a function-key shortcut")
    func fnPressCancels() async {
        for shortcut in [functionKey, controlOptionK] {
            let exemption = TalkShortcutExemption()
            exemption.setShortcut(shortcut)
            let filter: EventTapInputSource.KeyFilter = exemption.matches
            let h = SessionHarness(exemption: exemption)
            #expect(await h.start())
            await h.act()
            let input = h.input
            #expect(!(await performs(h) {
                input.key(.flagsChanged, keyCode: 0x3F, flags: .maskSecondaryFn, filter: filter, to: SessionHarness.targetPID)
            }), "\(shortcut)")
            #expect(h.accessibility.refusals.contains(.cancelled), "\(shortcut)")
        }
    }

    @Test("Letting go of Fn is not a takeover only while the talk shortcut is a function key")
    func fnRelease() async {
        for (shortcut, exempt) in [(functionKey, true), (controlOptionK, false)] {
            let exemption = TalkShortcutExemption()
            exemption.setShortcut(shortcut)
            let filter: EventTapInputSource.KeyFilter = exemption.matches
            let h = SessionHarness(exemption: exemption)
            #expect(await h.start())
            await h.act()
            let input = h.input
            #expect(await performs(h) { input.key(.flagsChanged, keyCode: 0x3F, flags: [], filter: filter, to: SessionHarness.targetPID) }
                    == exempt, "\(shortcut)")
        }
    }

    @Test("Exempt: key releases and the registered shortcut's press; pointer input always counts")
    func exemption() {
        let exemption = TalkShortcutExemption()
        func key(release: Bool = false, matched: Bool = false) -> ObservedInput {
            ObservedInput(kind: .key, destination: .target, provenance: .physical, isRelease: release, uptimeNanoseconds: 1,
                          matchesKeyFilter: matched)
        }
        let click = ObservedInput(kind: .pointerButton, destination: .target, provenance: .physical, isRelease: true, uptimeNanoseconds: 1)
        #expect(exemption.isExempt(key(release: true)))
        #expect(!exemption.isExempt(key(matched: true)), "nothing registered")
        exemption.setShortcut(controlOptionK)
        #expect(exemption.isExempt(key(matched: true)))
        #expect(!exemption.isExempt(key()))
        #expect(!exemption.isExempt(click))
    }
}

@MainActor
@Suite("Session controller: restarts, geometry and idle polling")
struct SessionRestartTests {
    @Test("Overlapping refreshes and starts never end the session")
    func overlappingRestarts() async {
        let h = SessionHarness()
        h.trusted = false
        h.accessibility.trusted = false
        #expect(await h.start())
        h.trusted = true
        h.accessibility.trusted = true
        async let first: Void = h.controller.refreshAccess()
        async let second: Void = h.controller.refreshAccess()
        _ = await (first, second)
        await h.settle()
        #expect(h.ended.isEmpty)
        #expect(h.command.status.isActive)
        #expect(h.controller.act == .available)
        #expect(h.accessibility.scopedBounds.count == 1, "one restart")

        async let a = h.controller.start()
        async let b = h.controller.start()
        let results = await [a, b]
        await h.settle()
        #expect(results.contains(true))
        #expect(h.ended.isEmpty, "a superseded start is not a lost target")
        #expect(h.command.status.isActive)
    }

    @Test("Input Monitoring that needs a relaunch restarts once, then never again")
    func inputMonitoringNeedsRelaunch() async {
        let h = SessionHarness(takeover: false)
        h.inputMonitoring = false
        #expect(await h.start())
        #expect(h.accessibility.scopedBounds.count == 1)
        h.inputMonitoring = true // granted, but the event tap still can't start
        await h.controller.refreshAccess()
        await h.settle()
        #expect(h.accessibility.scopedBounds.count == 2)
        #expect(h.controller.notice?.contains("Quit and reopen") == true)
        for _ in 0..<3 {
            await h.controller.refreshAccess()
            await h.settle()
        }
        #expect(h.accessibility.scopedBounds.count == 2, "no restart loop")
        #expect(h.ended.isEmpty)
    }

    @Test("A restart after the window moved scopes it where it is now")
    func restartAfterMove() async {
        let h = SessionHarness()
        h.trusted = false
        h.accessibility.trusted = false
        #expect(await h.start())
        h.window = movedWindow
        h.accessibility.liveBounds = movedBounds
        h.trusted = true
        h.accessibility.trusted = true
        await h.controller.refreshAccess()
        await h.settle()
        #expect(h.accessibility.scopedBounds == [movedBounds])
        #expect(h.controller.windowFrame == movedBounds)
        #expect(h.controller.act == .available)
        #expect(h.ended.isEmpty)
        await h.submit("show me the search field")
        #expect(h.command.highlight?.label == "Search")
    }

    @Test("A frame the Accessibility scope refused once is offered again until it is accepted")
    func transientGeometryFailure() async {
        for failure in [AccessibilityFailure.geometryChanged, .windowNotFound] {
            let h = SessionHarness()
            #expect(await h.start())
            h.window = movedWindow
            h.accessibility.geometryFailures = [failure]
            await h.controller.refreshTarget()
            await h.settle()
            #expect(h.controller.windowFrame == movedBounds)
            await h.controller.refreshTarget() // same bounds: offered again
            await h.settle()
            #expect(h.ended.isEmpty)
            await h.submit("show me the search field")
            #expect(h.command.status.reason == .located, "\(failure)")
            #expect(h.command.highlight?.geometryRevision == h.controller.geometryRevision)
        }
    }

    @Test("Guide shows a fresh highlight when a request recovers the moved window before the next poll")
    func highlightAfterImmediateGeometryRecovery() async {
        let h = SessionHarness()
        #expect(await h.start())
        h.window = movedWindow
        h.accessibility.geometryFailures = [.geometryChanged]
        await h.controller.refreshTarget()
        await h.submit("show me the search field")
        #expect(h.command.highlight?.geometryRevision == 2)
        #expect(h.controller.visibleHighlight == h.command.highlight)
        await h.controller.refreshTarget()
        #expect(h.controller.visibleHighlight?.geometryRevision == 2)
    }

    @Test("Once the session's own retry scoped a refused frame, polling stops offering it again")
    func geometryRetrySucceeded() async {
        let h = SessionHarness()
        #expect(await h.start())
        h.window = movedWindow
        h.accessibility.geometryFailures = [.geometryChanged]
        await h.controller.refreshTarget()
        await h.settle()
        #expect(h.controller.geometryRevision == 2)
        h.clock.advance(by: 10_000_000_000) // the command session's own retry
        #expect(await eventuallyTrue { h.command.status.accessibilityFailure == nil })
        for _ in 0..<3 { await h.controller.refreshTarget() }
        #expect(h.controller.geometryRevision == 2, "nothing left to offer")
        await h.submit("show me the search field")
        #expect(h.controller.visibleHighlight?.geometryRevision == 2)
    }

    @Test("The recorded scope survives a failure that leaves the window in place; a lost target clears it")
    func recordedScope() async {
        let fake = FakeWindowAccessibility(gate: DispatchGate(), targetProcessID: SessionHarness.targetPID)
        let recording = ScopeRecordingAccessibility(fake)
        _ = await recording.beginScope(for: SessionHarness.window, geometryRevision: 1)
        fake.geometryFailures = [.geometryChanged]
        _ = await recording.updateGeometry(AccessibilityGeometry(revision: 2, frame: movedBounds))
        #expect(recording.currentScope?.geometry.revision == 1)
        _ = await recording.updateGeometry(AccessibilityGeometry(revision: 3, frame: movedBounds))
        #expect(recording.currentScope?.geometry.revision == 3)
        fake.geometryFailures = [.windowGone]
        _ = await recording.updateGeometry(AccessibilityGeometry(revision: 4, frame: movedBounds))
        #expect(recording.currentScope == nil)
    }

    @Test("Polling an unchanged window publishes nothing")
    func idlePollingIsSilent() async {
        let h = SessionHarness()
        #expect(await h.start())
        let changes = ChangeCounter()
        let subscription = h.controller.objectWillChange.sink { _ in changes.count += 1 }
        for _ in 0..<5 { await h.controller.refreshTarget() }
        subscription.cancel()
        #expect(changes.count == 0)
    }
}

@MainActor
@Suite("Session controller: consent across provider changes")
struct SessionConsentTimingTests {
    private let openRequest = "where do I change the theme"

    @Test("Right after sign-out no consent is offered while the account summary is still stale")
    func signOutWindow() async {
        let remote = SessionRemoteFixture()
        let id = await remote.ready()
        let h = SessionHarness(connections: remote.connections)
        #expect(await h.start())
        #expect(h.command.remote.isAvailable)
        let generation = await remote.accounts.coordinator.state.generation
        remote.connections.invalidations.send(ConnectionInvalidation(reason: .signedOut, generation: generation, connectionID: id))
        await h.settle()
        #expect(!h.command.remote.isAvailable)
        #expect(h.command.remote.consentOffer == nil)
        await h.submit(openRequest)
        #expect(h.controller.consentPrompt == nil)
        remote.connections.invalidations.send(ConnectionInvalidation(reason: .signedIn, generation: generation, connectionID: id))
        await h.settle()
        #expect(h.command.remote.isAvailable)
        #expect(await remote.bodies.isEmpty)
    }

    @Test("Hands-free stays paused between dismissing the consent card and recording the grant")
    func grantBlocksNewTurn() async throws {
        let remote = SessionRemoteFixture()
        await remote.ready()
        let gated = GatedAssistant(remote.accounts.coordinator)
        let h = SessionHarness(connections: remote.connections, assistant: gated)
        #expect(await h.start())
        await h.submit(openRequest)
        let prompt = try #require(h.controller.consentPrompt)
        gated.holdGrants()
        let grant = Task { await h.controller.allowRemoteAndSend(prompt, allowingImages: false) }
        #expect(await eventuallyTrue { gated.isWaiting })
        #expect(h.controller.consentPrompt == nil)
        #expect(h.controller.blocksConversation)
        gated.release()
        await grant.value
        await h.settle()
        #expect(h.command.approval?.kind == .payload)
        #expect(await remote.bodies.isEmpty)
    }

    @Test("An unknown request while the offer is being re-issued gets its card once it is; a newer request drops it")
    func cardWaitsForOffer() async throws {
        for superseded in [false, true] {
            let remote = SessionRemoteFixture()
            await remote.ready()
            let gated = GatedAssistant(remote.accounts.coordinator)
            let h = SessionHarness(connections: remote.connections, assistant: gated)
            #expect(await h.start())
            #expect(h.command.remote.consentOffer != nil)
            h.controller.setModelFirst(false)
            gated.holdRevocations()
            let revoking = Task { await h.command.revokeConsent() }
            #expect(await eventuallyTrue { h.command.remote.consentOffer == nil })
            await h.controller.submit(openRequest)
            #expect(await eventuallyTrue { h.command.status.reason == .unrecognized })
            #expect(h.controller.consentPrompt == nil, "no offer to bind yet")
            #expect(h.controller.blocksConversation, "the next turn must wait for the pending offer")
            if superseded { await h.controller.submit("show me the search field") }
            gated.release()
            await revoking.value
            await h.settle()
            if superseded {
                #expect(h.controller.consentPrompt == nil)
            } else {
                let prompt = try #require(h.controller.consentPrompt)
                #expect(prompt.request == openRequest)
            }
            #expect(await remote.bodies.isEmpty)
        }
    }
}

/// Counted on the main thread, where `objectWillChange` publishes.
private final class ChangeCounter: @unchecked Sendable {
    var count = 0
}

/// F13: a Show Swoop shortcut with no modifier, so no modifier press reaches
/// the event tap as another app's input first.
private let f13 = Int64(TalkShortcut.Key.f13)

@MainActor
@Suite("Session controller: Show Swoop pressed in another app")
struct SessionShowSwoopTakeoverTests {
    /// The window server delivers the global shortcut to Swoop, so the event
    /// tap classifies it as panel input and exempts it.
    private func tapSeesF13DeliveredToSwoop(_ h: SessionHarness) {
        h.input.key(.keyDown, keyCode: f13, to: SessionHarness.ownPID)
    }

    /// Counts the engine's interruptions.
    private func countInterruptions(_ h: SessionHarness) -> () -> Int {
        countDecisions(h) { $0.effect == .interrupted }
    }

    /// Counts the engine's decisions matching `matches`.
    private func countDecisions(_ h: SessionHarness, _ matches: @escaping (CommandDecision) -> Bool) -> () -> Int {
        final class Count { var value = 0 }
        let count = Count()
        let observe = h.command.onDecision
        h.command.onDecision = { decision in
            observe?(decision)
            if matches(decision) { count.value += 1 }
        }
        return { count.value }
    }

    @Test("F13 from another app that the event tap exempted stops acting work at once, before Swoop shows; Resume still runs")
    func stopsActingWorkWithoutTheTap() async {
        let h = SessionHarness()
        #expect(await h.start())
        await h.act()
        let interruptions = countInterruptions(h)
        h.command.submit("focus search")
        #expect(h.gate.state.phase == .acting)
        tapSeesF13DeliveredToSwoop(h)
        #expect(h.gate.state.cancellation == nil, "the tap exempts it as panel input")
        let typing = h.gate.state.typingRevision
        let generation = h.gate.state.generation
        h.controller.showSwoopPressed(.otherApplication)
        // Synchronously, before the shortcut's callback presents anything.
        #expect(h.gate.refusal(forGeneration: generation) == .cancelled)
        #expect(h.gate.state.typingRevision == typing &+ 1, "counted as one key press, never which key")
        #expect(h.command.status.state == .interrupted)
        await h.settle()
        #expect(h.accessibility.performed.isEmpty)
        #expect(interruptions() == 1)
        #expect(h.controller.canResume, "an ordinary takeover: Resume is offered")
        await h.controller.resume()
        await h.settle()
        #expect(h.accessibility.performed == [.focus])
    }

    @Test("When the event tap also took the press over, the callback cancels and interrupts nothing again",
          arguments: [true, false])
    func noDuplicateCancellation(tapFirst: Bool) async {
        let h = SessionHarness()
        #expect(await h.start())
        await h.act()
        let interruptions = countInterruptions(h)
        h.command.submit("focus search")
        #expect(h.gate.state.phase == .acting)
        let generation = h.gate.state.generation
        if tapFirst {
            // The tap attributed the press to the frontmost app and cancelled first.
            h.input.key(.keyDown, keyCode: f13, to: 999)
            let inhibition = h.gate.state.inhibition
            #expect(inhibition != nil)
            h.controller.showSwoopPressed(.otherApplication)
            // The tap's recorded takeover is reconciled now, not cancelled
            // again; its late signals find nothing left to interrupt.
            #expect(interruptions() == 1)
            #expect(h.command.status.state == .interrupted)
        } else {
            h.controller.showSwoopPressed(.otherApplication)
            #expect(interruptions() == 1)
            // A late tap observation of the same press finds nothing left to cancel.
            h.input.key(.keyDown, keyCode: f13, to: 999)
        }
        #expect(h.gate.refusal(forGeneration: generation) == .cancelled)
        await h.settle()
        #expect(interruptions() == 1, "interrupted once")
        #expect(h.command.status.state == .interrupted)
        #expect(h.controller.canResume)
        #expect(h.accessibility.performed.isEmpty)
        // Resumed work is a newer generation: no late signal of the press touches it.
        await h.controller.resume()
        await h.settle()
        #expect(h.accessibility.performed == [.focus])
        #expect(interruptions() == 1)
    }

    @Test("When the event tap took over first and typing pushed its signals out, the callback still withdraws an approval or a queued request at once",
          arguments: ["approval", "queued"])
    func reconcilesTakeoverWhoseSignalsOverflowed(_ path: String) async throws {
        let sequencer = CommandSequencer()
        let h = SessionHarness(sequencer: sequencer)
        h.accessibility.focus = .element(FakeWindowAccessibility.search)
        #expect(await h.start())
        await h.act()
        let interruptions = countInterruptions(h)
        let rejections = countDecisions(h) { $0.reason == .approvalRejected }
        let report = DeferredFocus()
        if path == "approval" {
            await h.submit("type hello")
            _ = try #require(h.command.approval)
        } else {
            let dispatch = sequencer.beginDispatch()
            sequencer.track(dispatch, Task {
                _ = await report.wait()
                sequencer.endDispatch(dispatch)
            })
            #expect(await report.waitForPending(1))
            await h.controller.submit("scroll down")
            #expect(h.command.hasQueuedAction)
        }
        #expect(h.gate.state.phase == .awaitingApproval)
        // Stay on the main actor: the tap cancels first, then 70 typing
        // notices push its `.cancelled` and input out of the 64-entry stream.
        h.input.key(.keyDown, keyCode: f13, to: 999)
        #expect(h.gate.state.cancellation == .userInput)
        for _ in 0..<70 { h.input.key(.keyDown, keyCode: f13, to: 999) }
        h.controller.showSwoopPressed(.otherApplication)
        // Synchronously, before the shortcut's callback presents anything.
        #expect(h.command.approval == nil, "\(path)")
        #expect(!h.command.hasQueuedAction, "\(path)")
        if path == "approval" {
            // Withdrawn as Escape would, the same as when the tap's signals arrive.
            #expect(h.command.status.reason == .approvalRejected)
            #expect(rejections() == 1)
        }
        if path == "queued" { report.resolveNext(true) }
        await h.settle()
        #expect(rejections() == (path == "approval" ? 1 : 0), "withdrawn once: \(path)")
        #expect(interruptions() == 0, "\(path)")
        #expect(h.command.approval == nil, "\(path)")
        #expect(h.accessibility.performed.isEmpty, "\(path)")
        #expect(h.accessibility.value.isEmpty, "\(path)")
        // Newer work is untouched by the reconciled takeover.
        await h.submit("focus search")
        #expect(h.accessibility.performed == [.focus], "\(path)")
        #expect(h.command.status.reason == .verified, "\(path)")
        #expect(interruptions() == 0, "\(path)")
    }

    @Test("Show Swoop pressed in Swoop's own window is exempt like any key in the panel")
    func ownWindowIsExempt() async {
        let h = SessionHarness()
        #expect(await h.start())
        await h.act()
        h.accessibility.frontmost = SessionHarness.targetPID
        let typing = h.gate.state.typingRevision
        let takeovers = h.gate.state.takeoverRevision
        h.command.submit("focus search")
        tapSeesF13DeliveredToSwoop(h)
        h.controller.showSwoopPressed(.swoop)
        #expect(h.gate.state.cancellation == nil)
        #expect(h.gate.state.typingRevision == typing)
        #expect(h.gate.state.takeoverRevision == takeovers)
        await h.settle()
        #expect(h.accessibility.performed == [.focus])
        #expect(h.command.status.reason == .verified)
    }

    @Test("Show Swoop pressed in another app during a focus hand-back drops a typed request, Resume or spoken request",
          arguments: ["typed", "resume", "spoken"])
    func dropsHandBack(_ path: String) async throws {
        let h = SessionHarness()
        #expect(await h.start())
        await h.act()
        if path == "resume" {
            let input = h.input
            h.accessibility.beforePerform = { input.physical(.pointerMove, to: SessionHarness.targetPID) }
            await h.submit("focus search")
            #expect(await eventuallyTrue { h.command.status.state == .interrupted })
            try #require(h.controller.canResume)
            h.accessibility.beforePerform = nil
        }
        if path == "spoken" {
            h.controller.voicePhaseChanged(from: .idle, to: .listening(.shortcut))
            h.controller.voicePhaseChanged(from: .listening(.shortcut), to: .finalizing(.shortcut))
            await h.settle()
        }
        let focus = DeferredFocus()
        h.deferredFocus = focus
        let task = Task {
            switch path {
            case "resume": await h.controller.resume()
            case "spoken": await h.controller.receive(transcript("focus search"), press: h.controller.voicePress)
            default: await h.controller.submit("focus search")
            }
        }
        #expect(await focus.waitForPending(1))
        tapSeesF13DeliveredToSwoop(h)
        #expect(h.gate.state.handBack?.takenOver == false, "the tap exempts it")
        h.controller.showSwoopPressed(.otherApplication)
        #expect(h.gate.state.handBack?.takenOver == true)
        focus.resolveNext(true)
        await task.value
        await h.settle()
        #expect(h.accessibility.performed.isEmpty, "\(path)")
        #expect(h.controller.notice?.contains("You used the mouse or keyboard") == true, "\(path)")
        #expect(h.command.status.state != .listening)
        #expect(h.gate.state.handBack == nil)
        if path == "resume" {
            #expect(h.command.status.state == .interrupted)
            #expect(h.controller.canResume, "the interruption can still be resumed")
        }
    }

    @Test("Show Swoop pressed in another app drops a request waiting for an outstanding dispatch")
    func dropsQueuedRequest() async {
        let sequencer = CommandSequencer()
        let h = SessionHarness(sequencer: sequencer)
        #expect(await h.start())
        await h.act()
        let report = DeferredFocus()
        let dispatch = sequencer.beginDispatch()
        sequencer.track(dispatch, Task {
            _ = await report.wait()
            sequencer.endDispatch(dispatch)
        })
        #expect(await report.waitForPending(1))
        await h.controller.submit("scroll down")
        #expect(h.command.hasQueuedAction)
        tapSeesF13DeliveredToSwoop(h)
        #expect(h.command.hasQueuedAction, "the tap exempts it")
        h.controller.showSwoopPressed(.otherApplication)
        #expect(!h.command.hasQueuedAction, "dropped at once")
        report.resolveNext(true)
        await h.settle()
        #expect(h.accessibility.performed.isEmpty)
    }

    @Test("Show Swoop pressed elsewhere with nothing running leaves the session ready; Act runs afterwards")
    func idleChangesNothing() async {
        let h = SessionHarness()
        #expect(await h.start())
        await h.act()
        h.controller.showSwoopPressed(.otherApplication)
        await h.settle()
        #expect(h.command.status.state == .ready)
        await h.submit("focus search")
        #expect(h.accessibility.performed == [.focus])
    }
}
