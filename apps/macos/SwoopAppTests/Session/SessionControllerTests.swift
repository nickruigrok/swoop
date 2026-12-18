import CoreGraphics
import Foundation
import Testing
@testable import SwoopKit

// The app's session wiring over the real command engine, the real
// DispatchGate and TakeoverMonitor, a synthetic window and (for remote help)
// the production ProviderCoordinator with the scripted provider. No
// permission, capture, native input, microphone or network.

@MainActor
@Suite("Session controller: Guide, Act and takeover")
struct SessionActTests {
    @Test("An uncertain action cannot be resumed even if a stale resume flag is set")
    func uncertainActionCannotResume() {
        var status = CommandStatus()
        status.state = .interrupted
        status.canResume = true
        #expect(status.allowsResume)
        status.effectUncertain = true
        #expect(!status.allowsResume)
    }

    @Test("Guide highlights the search field without any input or focus change")
    func guideHighlight() async {
        let h = SessionHarness()
        #expect(await h.start())
        #expect(h.command.status.mode == .guide)
        await h.submit("show me the search field")
        #expect(h.command.status.reason == .located)
        #expect(h.command.highlight?.label == "Search")
        #expect(h.command.highlight?.windowFrame == SessionHarness.window.bounds)
        #expect(h.accessibility.performed.isEmpty)
        #expect(h.focusRequests.isEmpty, "Guide keeps the panel focused")
    }

    @Test("Act stays off without takeover observation; the panel names the missing capability")
    func actNeedsTakeover() async {
        let h = SessionHarness(takeover: false)
        #expect(await h.start())
        #expect(h.controller.act == .missing(.takeoverDetection, .permissionRequired))
        await h.act()
        #expect(h.command.status.mode == .guide)
        await h.submit("focus search")
        #expect(h.command.status.reason == .guideOnly)
        #expect(h.accessibility.performed.isEmpty)
    }

    @Test("Act stays off without Accessibility trust")
    func actNeedsTrust() async {
        let h = SessionHarness()
        h.trusted = false
        h.accessibility.trusted = false
        #expect(await h.start())
        #expect(h.controller.act.missingCapability == .semanticAccess)
        await h.act()
        #expect(h.command.status.mode == .guide)
    }

    @Test("Act: focus search hands focus back to the target first, then focuses once and verifies")
    func actFocusHandsBack() async {
        let h = SessionHarness()
        #expect(await h.start())
        #expect(h.controller.act == .available)
        await h.act()
        #expect(h.command.status.mode == .act)
        await h.submit("focus search")
        #expect(h.focusRequests == [SessionHarness.targetPID])
        #expect(h.accessibility.performed == [.focus])
        #expect(h.command.status.reason == .verified)
    }

    @Test("Act: when focus can't be handed back, nothing is submitted or performed")
    func actFocusRefused() async {
        let h = SessionHarness()
        h.focusReturns = false
        #expect(await h.start())
        await h.act()
        await h.submit("focus search")
        #expect(h.accessibility.performed.isEmpty)
        #expect(h.accessibility.snapshots == 0, "the request never reached the engine")
        #expect(h.controller.notice?.contains("Couldn't switch back") == true)
    }

    @Test("Act: typing asks once, hands focus back on approval and inserts exactly once")
    func approvalHandsBackAndInsertsOnce() async throws {
        let h = SessionHarness()
        h.accessibility.focus = .element(FakeWindowAccessibility.search)
        #expect(await h.start())
        await h.act()
        await h.submit("type hello")
        let approval = try #require(h.command.approval)
        #expect(approval.kind == .action(.insertText, direction: nil))
        #expect(approval.text == "hello")
        #expect(h.accessibility.performed.isEmpty, "insertion waits for approval")
        // The panel click took focus from the target.
        h.accessibility.frontmost = SessionHarness.ownPID
        let requestsBefore = h.focusRequests.count
        await h.controller.approve(approval)
        await h.settle()
        #expect(h.focusRequests.count == requestsBefore + 1)
        #expect(h.accessibility.performed == [.insertText("hello")])
        #expect(h.accessibility.value == "hello")
        #expect(h.command.status.reason == .verified)
        // A second approval of the same object does nothing.
        await h.controller.approve(approval)
        await h.settle()
        #expect(h.accessibility.performed.count == 1)
    }

    @Test("Approval: if focus can't be handed back the approval is rejected and nothing is typed")
    func approvalWithoutFocusRejects() async throws {
        let h = SessionHarness()
        h.accessibility.focus = .element(FakeWindowAccessibility.search)
        #expect(await h.start())
        await h.act()
        await h.submit("type hello")
        let approval = try #require(h.command.approval)
        h.focusReturns = false
        await h.controller.approve(approval)
        await h.settle()
        #expect(h.command.approval == nil)
        #expect(h.command.status.reason == .approvalRejected)
        #expect(h.accessibility.performed.isEmpty)
        #expect(h.accessibility.value.isEmpty)
    }

    @Test("Physical input right before dispatch cancels the step: nothing is performed")
    func takeoverBeforeDispatch() async {
        let h = SessionHarness()
        #expect(await h.start())
        await h.act()
        let input = h.input
        h.accessibility.beforePerform = { input.physical(.pointerMove, to: SessionHarness.targetPID) }
        await h.submit("focus search")
        #expect(h.accessibility.performed.isEmpty)
        #expect(h.accessibility.refusals.contains(.cancelled))
        #expect(await eventuallyTrue { h.command.status.state == .interrupted || h.command.status.state == .ready })
        #expect(h.command.status.reason != .verified)
    }

    @Test("Ambiguous labels are clarified with the matching controls, never guessed")
    func ambiguity() async {
        let h = SessionHarness()
        #expect(await h.start())
        await h.act()
        await h.submit("click Save")
        #expect(h.command.status.reason == .ambiguous)
        #expect(h.command.candidates.count == 2)
        #expect(CommandStatusView.identicalMatchSummary(h.command.candidates) == "2 matches for “Save” button")
        #expect(h.accessibility.performed.isEmpty)
    }

    @Test("Escape cancels the approval; with nothing running it reports nothing to cancel")
    func escape() async throws {
        let h = SessionHarness()
        h.accessibility.focus = .element(FakeWindowAccessibility.search)
        #expect(await h.start())
        #expect(!h.controller.escape())
        await h.act()
        await h.submit("type hello")
        _ = try #require(h.command.approval)
        #expect(h.controller.escapeCancelsWork)
        #expect(h.controller.escape())
        await h.settle()
        #expect(h.command.approval == nil)
        #expect(h.accessibility.performed.isEmpty)
    }
}

@MainActor
@Suite("Session controller: voice, window and lifecycle")
struct SessionLifecycleTests {
    @Test("Voice: press, release and the final transcript take the typed path; partial speech never acts")
    func voiceLifecycle() async {
        let h = SessionHarness()
        #expect(await h.start())
        h.controller.voicePhaseChanged(from: .idle, to: .listening(.holdButton))
        await h.settle()
        #expect(h.command.status.state == .listening)
        h.controller.voicePhaseChanged(from: .listening(.holdButton), to: .finalizing(.holdButton))
        await h.settle()
        #expect(h.command.status.state == .listening, "finalizing waits for the transcript")
        await h.controller.receive(.transcript(FinalTranscript(text: "show me the search field", trigger: .holdButton, recordingNanoseconds: 1, releaseToFinalNanoseconds: 1)))
        await h.settle()
        #expect(h.command.status.reason == .located)
        #expect(h.command.highlight?.label == "Search")
        #expect(h.controller.lastRequest == "show me the search field")
    }

    @Test("Voice: a cancelled or failed press discards the draft")
    func voiceCancelled() async {
        let h = SessionHarness()
        #expect(await h.start())
        h.controller.voicePhaseChanged(from: .idle, to: .listening(.shortcut))
        await h.settle()
        await h.controller.receive(.cancelled(.user))
        await h.settle()
        #expect(h.command.status.state == .ready)
        #expect(h.command.highlight == nil)
        h.controller.voicePhaseChanged(from: .idle, to: .listening(.shortcut))
        await h.settle()
        await h.controller.receive(.failed(.audioOverflow))
        await h.settle()
        #expect(h.command.status.state == .ready)
        #expect(h.accessibility.snapshots == 0)
    }

    @Test("Voice: a transcript that arrives when Swoop isn't listening is discarded, not executed")
    func lateTranscript() async {
        let h = SessionHarness()
        #expect(await h.start())
        await h.controller.receive(.transcript(FinalTranscript(text: "show me the search field", trigger: .holdButton, recordingNanoseconds: 1, releaseToFinalNanoseconds: 1)))
        await h.settle()
        #expect(h.command.highlight == nil)
        #expect(h.accessibility.snapshots == 0)
        #expect(h.controller.notice != nil)
    }

    @Test("Stop during listening cancels audio through the engine")
    func stopCancelsAudio() async {
        let h = SessionHarness()
        #expect(await h.start())
        h.controller.voicePhaseChanged(from: .idle, to: .listening(.holdButton))
        await h.settle()
        #expect(h.controller.escape())
        await h.settle()
        #expect(h.cancelledAudio >= 1)
        #expect(h.command.status.state == .ready)
    }

    @Test("A moved window starts a new geometry revision and drops the stale highlight")
    func geometryChange() async {
        let h = SessionHarness()
        #expect(await h.start())
        await h.submit("show me the search field")
        #expect(h.command.highlight != nil)
        h.window = WindowDescriptor(windowNumber: 7, processID: SessionHarness.targetPID, applicationName: "Fixture",
                                    title: "Synthetic", bounds: CGRect(x: 160, y: 100, width: 800, height: 600))
        await h.controller.refreshTarget()
        await h.settle()
        #expect(h.controller.geometryRevision == 2)
        #expect(h.controller.windowFrame.minX == 160)
        #expect(h.command.highlight == nil)
        await h.submit("show me the search field")
        #expect(h.command.highlight?.geometryRevision == 2)
    }

    @Test("The overlay hides the highlight while the window is off screen or its frame isn't scoped, until a fresh one")
    func highlightPlacement() async throws {
        let h = SessionHarness()
        #expect(await h.start())
        await h.submit("show me the search field")
        let shown = try #require(h.controller.visibleHighlight)
        #expect(shown == h.command.highlight)

        let window = SessionHarness.window
        h.window = WindowDescriptor(windowNumber: window.windowNumber, processID: window.processID, applicationName: "Fixture",
                                    title: "Synthetic", bounds: window.bounds, isOnScreen: false)
        await h.controller.refreshTarget()
        await h.settle()
        #expect(h.controller.visibleHighlight == nil, "minimized or on another Space")
        h.window = window
        await h.controller.refreshTarget()
        await h.settle()
        #expect(h.controller.visibleHighlight == nil, "back on screen: the old outline is not drawn again")
        await h.submit("show me the search field")
        #expect(h.controller.visibleHighlight != nil, "a fresh answer is")

        // Moved, and the scope has not taken the new frame yet.
        h.window = WindowDescriptor(windowNumber: 7, processID: SessionHarness.targetPID, applicationName: "Fixture",
                                    title: "Synthetic", bounds: CGRect(x: 160, y: 100, width: 800, height: 600))
        h.accessibility.geometryFailures = [.geometryChanged]
        await h.controller.refreshTarget()
        await h.settle()
        #expect(h.controller.visibleHighlight == nil)
    }

    @Test("A session that ends with an action in flight reports it may have taken effect, from the ending status")
    func uncertainEnd() async throws {
        let h = SessionHarness()
        #expect(await h.start())
        await h.act()
        let held = SessionLatch()
        h.accessibility.afterPerform = { await held.wait() }
        var staleRead: Bool?
        let base = h.controller.onEnded
        h.controller.onEnded = { [weak h] reason, message, uncertain in
            staleRead = h?.command.status.effectUncertain
            base?(reason, message, uncertain)
        }
        let submitting = Task { await h.controller.submit("focus search") }
        #expect(await eventuallyTrue { held.isReached })
        await submitting.value
        h.window = nil
        await h.controller.refreshTarget()
        #expect(h.ended.first?.0 == .targetLost)
        #expect(h.endedUncertain == [true])
        #expect(staleRead == false, "the published status still held the previous value when the end was reported")
        held.release()
        await h.settle()
    }

    @Test("A closed window or a reused window number ends the session once")
    func targetLost() async {
        for replacement in [nil, WindowDescriptor(windowNumber: 7, processID: 999, applicationName: "Other", title: nil,
                                                  bounds: SessionHarness.window.bounds)] {
            let h = SessionHarness()
            #expect(await h.start())
            h.window = replacement
            await h.controller.refreshTarget()
            await h.settle()
            #expect(!h.command.status.isActive)
            #expect(h.ended.count == 1)
            #expect(h.ended.first?.0 == .targetLost, "reason \(h.command.status.reason), capability \(String(describing: h.command.status.capability))")
            await h.controller.refreshTarget()
            #expect(h.ended.count == 1)
        }
    }

    @Test("A window that can't be scoped never starts a session")
    func startFails() async {
        let h = SessionHarness()
        h.accessibility.scopeFailure = .windowGone
        #expect(!(await h.start()))
        #expect(h.ended.first?.0 == .targetLost)
    }

    @Test("Losing voice is reported as a capability change; Act is unaffected")
    func capabilityChange() async {
        let h = SessionHarness()
        #expect(await h.start())
        h.inputs.voice = .denied(.microphone)
        h.controller.refreshCapabilities()
        await h.settle()
        h.controller.voicePhaseChanged(from: .idle, to: .listening(.holdButton))
        await h.settle()
        #expect(h.command.status.state != .listening)
        #expect(h.controller.act == .available)
    }

    @Test("Shutdown ends the command session and the gate; nothing restarts")
    func shutdown() async {
        let h = SessionHarness()
        #expect(await h.start())
        h.controller.shutdown()
        #expect(!h.command.status.isActive)
        #expect(h.gate.state.isEnded)
        #expect(h.ended.isEmpty, "a Stop the panel asked for is not reported back")
        #expect(!(await h.controller.start()))
    }

    @Test("Refresh restarts in Guide only after access was actually gained")
    func refreshAccess() async {
        let h = SessionHarness(takeover: false)
        #expect(await h.start())
        h.inputMonitoring = false
        await h.controller.refreshAccess()
        #expect(h.controller.act.missingCapability == .takeoverDetection)
        h.input.available = true
        h.inputMonitoring = true
        await h.controller.refreshAccess()
        await h.settle()
        #expect(h.controller.act == .available)
        #expect(h.command.status.mode == .guide)
        #expect(h.ended.isEmpty)
    }
}

@MainActor
@Suite("Capability rows")
struct SessionCapabilityTests {
    @Test("App rows map without prompting; only available enables")
    func rows() {
        var inputs = SessionCapabilityInputs(screenRecordingGranted: false, imageSourceAvailable: true,
                                             voice: .permissionRequired(.microphone), shortcut: .unassigned)
        var rows = inputs.snapshot
        #expect(rows[.targetSelection] == .available)
        #expect(rows[.visualCapture] == .permissionRequired)
        #expect(rows[.localTranscription] == .permissionRequired)
        #expect(rows[.talkShortcut] == .unsupported)
        #expect(rows[.semanticAccess] == .unsupported, "the session owns the Accessibility rows")
        inputs.imageSourceAvailable = false
        inputs.screenRecordingGranted = true
        inputs.targetOnScreen = false
        rows = inputs.snapshot
        #expect(rows[.visualCapture] == .unsupported)
        #expect(rows[.overlayPositioning] == .temporarilyUnavailable)
    }

    @Test("Act availability follows the engine's required capabilities in order")
    func act() {
        let app = SessionCapabilityInputs(voice: .available).snapshot
        func report(trusted: Bool = true, scoped: Bool = true, focus: Bool = true,
                    takeover: InputObservationStatus = .available) -> AccessibilityCapabilityReport {
            AccessibilityCapabilityReport(trusted: trusted, scopeResolved: scoped, focusTracking: focus, takeover: takeover)
        }
        #expect(ActAvailability(app: app, report: report(), takeover: .available) == .available)
        #expect(ActAvailability(app: app, report: nil, takeover: .available).missingCapability == .semanticAccess)
        #expect(ActAvailability(app: app, report: report(trusted: false), takeover: .available).missingCapability == .semanticAccess)
        #expect(ActAvailability(app: app, report: report(scoped: false), takeover: .available).missingCapability == .focusTracking)
        #expect(ActAvailability(app: app, report: report(focus: false), takeover: .available).missingCapability == .focusTracking)
        #expect(ActAvailability(app: app, report: report(takeover: .permissionRequired), takeover: .permissionRequired)
                == .missing(.takeoverDetection, .permissionRequired))
        #expect(ActAvailability(app: app, report: report(), takeover: .temporarilyUnavailable)
                == .missing(.takeoverDetection, .temporarilyUnavailable), "a lost observer is never masked by an older report")
        var lost = SessionCapabilityInputs(voice: .available)
        lost.targetSelected = false
        #expect(ActAvailability(app: lost.snapshot, report: report(), takeover: .available).missingCapability == .targetSelection)
    }

    @Test("Held or not, the talk shortcut exempts only key releases and its own registered press")
    func shortcutExemption() {
        let exemption = TalkShortcutExemption()
        let key = ObservedInput(kind: .key, destination: .target, provenance: .physical, isRelease: false, uptimeNanoseconds: 1)
        let click = ObservedInput(kind: .pointerButton, destination: .target, provenance: .physical, isRelease: false, uptimeNanoseconds: 1)
        let shortcut = TalkShortcut(keyCode: 0x28, modifiers: [.control, .option]) // ⌃⌥K
        #expect(shortcut.isValid)
        exemption.setShortcut(shortcut)
        #expect(!exemption.isExempt(key), "an unrelated key press still cancels")
        #expect(!exemption.isExempt(click))
        #expect(exemption.matches(0x28, modifiers: [.control, .option]))
        #expect(!exemption.matches(0x28, modifiers: [.control, .option, .shift]))
        #expect(!exemption.matches(0x00, modifiers: [.control, .option]))
    }
}

/// Polls a main-actor condition for paths driven by the takeover stream.
@MainActor
func eventuallyTrue(timeout: Duration = .seconds(3), _ condition: @MainActor () -> Bool) async -> Bool {
    let end = ContinuousClock.now + timeout
    while ContinuousClock.now < end {
        if condition() { return true }
        try? await Task.sleep(for: .milliseconds(2))
    }
    return condition()
}
