import Combine
import CoreGraphics
import Foundation
import Testing
@testable import SwoopKit

/// End-to-end offline flows: the real command core (Rust, through the C ABI),
/// the real ``AccessibilityService`` over a synthetic tree, the real
/// ``DispatchGate`` and ``TakeoverMonitor`` with a scripted input source, and a
/// manual clock. No permission, capture, native input or network is used.
@Suite("Command session")
@MainActor
struct CommandSessionTests {
    private let second = CommandHarness.second
    private let ms = CommandHarness.millisecond

    // MARK: Guide

    @Test("Guide distinguishes a partial match and never draws outside the window")
    func tentativeHighlight() async throws {
        let h = try CommandHarness()
        #expect(await h.start())
        h.scene.backend.update(h.scene.scrollArea) { $0.readError = .cannotComplete }
        await h.submit("show me the search field")
        var highlight = try #require(h.session.highlight)
        #expect(highlight.isTentative && highlight.canDraw)
        #expect(h.session.status.reason == .incompleteEnumeration)
        #expect(h.mutations.isEmpty)
        highlight.bounds.origin.x = highlight.windowFrame.width
        #expect(!highlight.canDraw)
        highlight.bounds = .zero
        #expect(!highlight.canDraw)
    }

    @Test("Guide: show me the search field highlights it in window points without any input")
    func guideHighlight() async throws {
        let h = try CommandHarness()
        #expect(await h.start())
        #expect(h.session.status.mode == .guide)
        await h.submit("show me the search field")

        let highlight = try #require(h.session.highlight)
        #expect(highlight.label == "Search")
        #expect(highlight.role == .searchField)
        #expect(highlight.bounds == CGRect(x: 10, y: 5, width: 200, height: 24))
        #expect(highlight.globalBounds == CGRect(x: -790, y: 105, width: 200, height: 24))
        #expect(!highlight.textOnly)
        #expect(h.session.status.reason == .located)
        #expect(h.session.status.state == .ready)
        #expect(h.mutations.isEmpty)
        #expect(h.scene.gate.state.phase == .idle)
    }

    @Test("Guide: focus search and scroll highlight instead of acting; scroll carries its direction")
    func guideNeverActs() async throws {
        let h = try CommandHarness()
        await h.start()
        await h.submit("focus search")
        #expect(h.session.status.reason == .guideOnly)
        #expect(h.session.highlight?.label == "Search")

        await h.submit("scroll down")
        #expect(h.session.status.reason == .guideOnly)
        #expect(h.session.highlight?.role == .scrollArea)
        #expect(h.session.highlight?.direction == .down)

        await h.submit("find search and type invoice")
        #expect(h.session.highlight?.label == "Search")
        #expect(h.session.approval == nil)
        #expect(h.mutations.isEmpty)
    }

    @Test("Ambiguity is clarified locally with the matching controls")
    func ambiguity() async throws {
        let h = try CommandHarness()
        await h.start()
        await h.submit("click Save")
        #expect(h.session.status.effect == .clarify)
        #expect(h.session.status.reason == .ambiguous)
        #expect(h.session.candidates.count == 2)
        #expect(h.session.candidates.allSatisfy { $0.label == "Save" && $0.role == .button })
        #expect(h.session.highlight == nil)
        #expect(h.mutations.isEmpty)
    }

    @Test("Malformed literals and unknown requests are answered locally")
    func localRefusals() async throws {
        let h = try CommandHarness()
        await h.start()
        await h.submit("type \u{202E}evil")
        #expect(h.session.status.effect == .clarify)
        #expect(h.session.status.reason == .literalControlCharacter)
        await h.submit("delete everything")
        #expect(h.session.status.reason == .unrecognized)
        #expect(h.mutations.isEmpty)
    }

    // MARK: Act

    @Test("Act is unavailable without reliable takeover detection")
    func actNeedsTakeover() async throws {
        let h = try CommandHarness(takeover: false)
        await h.start()
        h.session.setMode(.act)
        await h.session.settle()
        #expect(h.session.status.mode == .guide)
        #expect(h.session.status.reason == .actUnavailable)
        #expect(h.session.status.capability == .takeoverDetection)
    }

    @Test("Act: focus search performs one AX focus and verifies it")
    func actFocus() async throws {
        let h = try CommandHarness()
        await h.startActing()
        #expect(h.session.status.mode == .act)
        await h.submit("focus search")
        #expect(h.session.status.effect == .complete)
        #expect(h.session.status.reason == .verified)
        #expect(h.mutations == [.setFocused])
        #expect(h.mutatedNodes == [h.scene.search])
        #expect(h.scene.gate.state.phase == .idle)
    }

    @Test("Act: one scroll increment, verified; already at the top is a boundary without dispatch")
    func actScroll() async throws {
        let h = try CommandHarness()
        await h.startActing()
        await h.submit("scroll up")
        #expect(h.session.status.reason == .boundary)
        #expect(h.mutations.isEmpty)

        await h.submit("scroll down")
        #expect(h.session.status.reason == .verified)
        #expect(h.mutations == [.increment])
        #expect(h.mutatedNodes == [h.scene.scrollBar])
    }

    @Test("Act: click Filters opens the known menu once and verifies it is open")
    func actMenu() async throws {
        let h = try CommandHarness()
        await h.startActing()
        await h.submit("click Filters")
        #expect(h.session.status.reason == .verified)
        #expect(h.mutations == [.showMenu])
        #expect(h.mutatedNodes == [h.scene.filters])
    }

    @Test("Act: find search and type focuses, asks once, inserts exactly once and verifies",
          arguments: ["find search and type hello", "find search then type hello"])
    func searchAndType(request: String) async throws {
        let h = try CommandHarness()
        await h.startActing()
        await h.submit(request)

        let approval = try #require(h.session.approval)
        #expect(approval.kind == .action(.insertText, direction: nil))
        #expect(approval.text == "hello")
        #expect(!approval.isModelProposed)
        #expect(approval.bounds == CGRect(x: 10, y: 5, width: 200, height: 24))
        #expect(h.session.status.state == .awaitingApproval)
        #expect(h.mutations == [.setFocused], "focus is automatic; insertion waits for approval")
        #expect(h.scene.gate.state.phase == .awaitingApproval)

        h.session.approve(approval)
        await h.session.settle()
        #expect(h.session.status.reason == .verified)
        #expect(h.mutations == [.setFocused, .replaceSelectedText("hello")])
        #expect(h.session.approval == nil)

        // The same approval can never be used again.
        h.session.approve(approval)
        await h.session.settle()
        #expect(h.mutations.count == 2)
    }

    @Test("Rejecting an approval discards the task without inserting")
    func rejection() async throws {
        let h = try CommandHarness()
        await h.startActing()
        h.scene.backend.focus(h.scene.search, application: h.scene.app)
        await h.submit("type hello")
        let approval = try #require(h.session.approval)
        h.session.reject(approval)
        await h.session.settle()
        #expect(h.session.status.reason == .approvalRejected)
        #expect(h.mutations.isEmpty)
    }

    @Test("An approval expires exactly at its deadline")
    func approvalExpiry() async throws {
        let h = try CommandHarness()
        await h.startActing()
        h.scene.backend.focus(h.scene.search, application: h.scene.app)
        await h.submit("type hello")
        let approval = try #require(h.session.approval)
        let expiry = try #require(approval.expiresAt)
        #expect(expiry == h.clock.now() + 30 * second)
        #expect(h.session.scheduledDeadline == expiry)

        await h.advance(to: expiry - 1)
        #expect(h.session.approval == approval)
        #expect(h.session.status.state == .awaitingApproval)

        await h.advance(to: expiry)
        #expect(h.session.approval == nil)
        #expect(h.session.status.reason == .approvalExpired)
        h.session.approve(approval)
        await h.session.settle()
        #expect(h.mutations.isEmpty)
    }

    @Test("A geometry change during approval re-resolves; the old approval is dead")
    func geometryInvalidatesApproval() async throws {
        let h = try CommandHarness()
        await h.startActing()
        h.scene.backend.focus(h.scene.search, application: h.scene.app)
        await h.submit("type hello")
        let first = try #require(h.session.approval)

        await h.session.updateGeometry(AccessibilityGeometry(revision: 2, frame: AXFixtureScene.windowFrame))
        await h.session.settle()
        let second = try #require(h.session.approval)
        #expect(second.id != first.id)
        #expect(second.geometryRevision == 2)

        h.session.approve(first)
        await h.session.settle()
        #expect(h.mutations.isEmpty)
        h.session.approve(second)
        await h.session.settle()
        #expect(h.mutations == [.replaceSelectedText("hello")])
        #expect(h.session.status.reason == .verified)
    }

    // MARK: Takeover and stale results

    @Test("Physical input while resolving interrupts; nothing is performed; resume completes")
    func takeoverWhileResolving() async throws {
        let h = try CommandHarness()
        await h.startActing()
        let latch = Latch()
        h.accessibility.beforeSnapshot = { await latch.wait() }
        h.session.submit("focus search")
        #expect(await eventually { latch.reached })
        #expect(h.scene.gate.state.phase == .acting)

        h.physicalInput()
        #expect(h.scene.gate.state.cancellation == .userInput, "the native gate cancels before the engine hears")
        h.accessibility.beforeSnapshot = nil
        latch.release()
        await h.session.settle()
        #expect(await eventually { h.session.status.state == .interrupted })
        #expect(h.session.status.canResume)
        #expect(!h.session.status.effectUncertain)
        #expect(h.mutations.isEmpty)

        h.session.resume()
        await h.session.settle()
        #expect(h.session.status.reason == .verified)
        #expect(h.mutations == [.setFocused])
    }

    // The takeover signals are read on the main actor after the test's own
    // synchronous turn, so everything below up to `settle` happens before the
    // session hears of the input from the stream: the order a loaded main
    // actor gives `takeoverWhileResolving`.

    @Test("A takeover already reported from the gate is not replayed into the resumed task")
    func lateTakeoverSignalAfterResume() async throws {
        let h = try CommandHarness()
        await h.startActing()
        let latch = Latch()
        h.accessibility.beforeSnapshot = { await latch.wait() }
        h.session.submit("focus search")
        #expect(await eventually { latch.reached })

        h.physicalInput()
        h.session.escape()
        #expect(h.session.status.state == .interrupted)
        #expect(h.session.status.canResume)
        h.accessibility.beforeSnapshot = nil
        h.session.resume()
        latch.release()
        await h.session.settle()
        #expect(h.session.status.reason == .verified)
        #expect(h.mutations == [.setFocused])
    }

    @Test("A takeover already reported at Send is not replayed into the next request")
    func lateTakeoverSignalAfterRefusedSend() async throws {
        let h = try CommandHarness()
        await h.startActing()
        h.scene.backend.focus(h.scene.search, application: h.scene.app)
        await h.submit("type hello")
        let approval = try #require(h.session.approval)

        h.physicalInput()
        h.session.approve(approval)
        #expect(h.session.approval == nil)
        #expect(!h.session.status.state.isActing)
        h.session.submit("type hello")
        await h.session.settle()
        let next = try #require(h.session.approval)
        #expect(next.id != approval.id)
        h.session.approve(next)
        await h.session.settle()
        #expect(h.session.status.reason == .verified)
        #expect(h.mutations == [.replaceSelectedText("hello")])
    }

    @Test("Takeover of the resumed task still interrupts it")
    func takeoverAfterLateSignal() async throws {
        let h = try CommandHarness()
        await h.startActing()
        let latch = Latch()
        h.accessibility.beforeSnapshot = { await latch.wait() }
        h.session.submit("focus search")
        #expect(await eventually { latch.reached })

        h.physicalInput()
        h.session.escape()
        h.session.resume()
        h.physicalInput()
        h.accessibility.beforeSnapshot = nil
        latch.release()
        await h.session.settle()
        #expect(await eventually { h.session.status.state == .interrupted })
        #expect(h.mutations.isEmpty)
    }

    @Test("Every late takeover signal reported from the gate is ignored by the resumed task, not only the one after the cancellation")
    func lateTakeoverSignalsAfterResume() async throws {
        let h = try CommandHarness()
        await h.startActing()
        let latch = Latch()
        h.accessibility.beforeSnapshot = { await latch.wait() }
        h.session.submit("focus search")
        #expect(await eventually { latch.reached })

        h.physicalInput()
        h.physicalInput(.key)
        h.session.escape()
        #expect(h.session.status.canResume)
        h.accessibility.beforeSnapshot = nil
        h.session.resume()
        latch.release()
        await h.session.settle()
        #expect(h.session.status.reason == .verified)
        #expect(h.mutations == [.setFocused])
    }

    @Test("Pointer travel and a click that cancels approval do not interrupt the next request")
    func lateApprovalInputsAfterRefusedSend() async throws {
        let h = try CommandHarness()
        await h.startActing()
        h.scene.backend.focus(h.scene.search, application: h.scene.app)
        await h.submit("type hello")
        let approval = try #require(h.session.approval)

        // The gate permits pointer travel and cancels on the click.
        // The session has not yet read the cancellation signal.
        h.physicalInput(.pointerMove)
        h.physicalInput()
        h.session.approve(approval)
        #expect(!h.session.status.state.isActing)
        let latch = Latch()
        h.accessibility.beforeSnapshot = { await latch.wait() }
        h.session.submit("focus search")
        #expect(await eventually { latch.reached })
        #expect(h.session.status.state.isActing)
        h.accessibility.beforeSnapshot = nil
        latch.release()
        await h.session.settle()
        #expect(h.session.status.reason == .verified)
        #expect(h.mutations == [.setFocused])
    }

    @Test("Pointer travel allowed during an approval does not interrupt the approved work when its signal is read late")
    func lateApprovalPointerTravelAfterApprove() async throws {
        let h = try CommandHarness()
        await h.startActing()
        h.scene.backend.focus(h.scene.search, application: h.scene.app)
        await h.submit("type hello")
        let approval = try #require(h.session.approval)
        #expect(h.scene.gate.state.phase == .awaitingApproval)

        // Travel to the panel's Approve button: allowed, and the approval
        // keeps the same generation, so only the signal's timing differs.
        h.physicalInput(.pointerMove)
        #expect(h.scene.gate.state.cancellation == nil)
        h.session.approve(approval)
        await h.session.settle()
        #expect(h.session.status.reason == .verified)
        #expect(h.mutations == [.replaceSelectedText("hello")])
    }

    @Test("Pointer travel into the target after Approve still interrupts at once")
    func pointerTravelAfterApproveInterrupts() async throws {
        let h = try CommandHarness()
        await h.startActing()
        h.scene.backend.focus(h.scene.search, application: h.scene.app)
        await h.submit("type hello")
        let approval = try #require(h.session.approval)

        h.physicalInput(.pointerMove)
        let input = h.input, gate = h.scene.gate
        h.accessibility.beforePerform = {
            input.send(RawInputEvent(kind: .pointerMove, targetProcessID: AXFixtureScene.pid, sourceProcessID: 0,
                                     isFromHIDSystem: true, uptimeNanoseconds: 2))
            #expect(gate.state.cancellation == .userInput, "the native gate cancels on the observer's thread")
        }
        h.session.approve(approval)
        await h.session.settle()
        #expect(h.accessibility.performs == 1)
        #expect(h.mutations.isEmpty)
        #expect(await eventually { h.session.status.state == .interrupted })
        #expect(!h.session.status.effectUncertain)
    }

    // The monitor's stream keeps only the newest 64 signals; the first yield
    // goes straight to the waiting reader, the rest are buffered. A panel
    // click (never an interruption) takes that first slot, so the takeover's
    // `.cancelled` and input are buffered. A burst of panel clicks after
    // Resume then pushes them out: with 63 the `.cancelled` is dropped but
    // its input survives, with more both are (68: 70 inputs in all).
    @Test("A late takeover signal is ignored whatever an overflow dropped around it", arguments: [62, 63, 64, 68])
    func lateTakeoverSignalAfterOverflow(burst: Int) async throws {
        let h = try CommandHarness()
        await h.startActing()
        let latch = Latch()
        h.accessibility.beforeSnapshot = { await latch.wait() }
        h.session.submit("focus search")
        #expect(await eventually { latch.reached })

        h.physicalInput(process: AXFixtureScene.ownPID)
        h.physicalInput()
        h.session.escape()
        h.session.resume()
        #expect(h.scene.gate.state.phase == .acting)
        for _ in 0..<burst { h.physicalInput(process: AXFixtureScene.ownPID) }
        #expect(h.scene.gate.state.cancellation == nil, "panel input never cancels")
        h.accessibility.beforeSnapshot = nil
        latch.release()
        await h.session.settle()
        #expect(h.session.status.reason == .verified)
        #expect(h.mutations == [.setFocused])
    }

    @Test("Takeover of the resumed task after an overflow still interrupts it")
    func takeoverAfterOverflow() async throws {
        let h = try CommandHarness()
        await h.startActing()
        let latch = Latch()
        h.accessibility.beforeSnapshot = { await latch.wait() }
        h.session.submit("focus search")
        #expect(await eventually { latch.reached })

        h.physicalInput()
        h.session.escape()
        h.session.resume()
        for _ in 0..<69 { h.physicalInput(process: AXFixtureScene.ownPID) }
        h.physicalInput()
        h.accessibility.beforeSnapshot = nil
        latch.release()
        await h.session.settle()
        #expect(await eventually { h.session.status.state == .interrupted })
        #expect(h.mutations.isEmpty)
    }

    @Test("Takeover of the resumed task interrupts it even when typing overflows all of its signals")
    func takeoverWithDroppedSignals() async throws {
        let h = try CommandHarness()
        await h.startActing()
        let latch = Latch()
        h.accessibility.beforeSnapshot = { await latch.wait() }
        h.session.submit("focus search")
        #expect(await eventually { latch.reached })

        h.physicalInput()
        h.session.escape()
        h.session.resume()
        h.physicalInput()
        // Each key while the cancelled gate is idle yields a typing notice:
        // 70 of them leave none of either takeover's signals in the stream.
        for _ in 0..<70 { h.physicalInput(.key) }
        h.accessibility.beforeSnapshot = nil
        latch.release()
        await h.session.settle()
        #expect(await eventually { h.session.status.state == .interrupted })
        #expect(h.mutations.isEmpty)
    }

    @Test("Takeover at the dispatch boundary: the native call is refused and reported")
    func takeoverAtDispatch() async throws {
        let h = try CommandHarness()
        await h.startActing()
        let input = h.input
        h.accessibility.beforePerform = {
            input.send(RawInputEvent(kind: .key, targetProcessID: AXFixtureScene.pid, sourceProcessID: 0, isFromHIDSystem: true, uptimeNanoseconds: 1))
        }
        await h.submit("focus search")
        #expect(h.accessibility.performs == 1)
        #expect(h.mutations.isEmpty)
        #expect(await eventually { h.session.status.state == .interrupted })
        #expect(h.session.status.canResume, "NOT_PERFORMED was reported, so nothing may have happened")
        #expect(!h.session.status.effectUncertain)
    }

    @Test("A result that arrives after Escape is ignored")
    func staleSnapshotIgnored() async throws {
        let h = try CommandHarness()
        await h.start()
        let latch = Latch()
        h.accessibility.beforeSnapshot = { await latch.wait() }
        h.session.submit("show me the search field")
        #expect(await eventually { latch.reached })
        let generation = h.session.status.generation

        h.session.escape()
        #expect(h.session.status.state == .interrupted)
        #expect(h.session.status.generation > generation)
        latch.release()
        await h.session.settle()
        #expect(h.session.highlight == nil)
        #expect(h.session.status.state == .interrupted)
        #expect(!h.decisions.contains { $0.effect == .highlight })
    }

    @Test("Mode change during an approval cancels it; a later approve does nothing")
    func modeChangeCancels() async throws {
        let h = try CommandHarness()
        await h.startActing()
        h.scene.backend.focus(h.scene.search, application: h.scene.app)
        await h.submit("type hello")
        let approval = try #require(h.session.approval)
        h.session.setMode(.guide)
        await h.session.settle()
        #expect(h.session.approval == nil)
        h.session.approve(approval)
        await h.session.settle()
        #expect(h.mutations.isEmpty)
        #expect(h.session.status.mode == .guide)
    }

    // MARK: Deadlines

    @Test("Unverifiable effect: re-query every 250 ms, then Couldn't verify at exactly 2 s, never replayed")
    func verificationDeadline() async throws {
        let h = try CommandHarness()
        await h.startActing()
        // The app reports a timeout: the call may have had an effect, but focus never moves.
        h.scene.backend.update(h.scene.search) { $0.applyError = .cannotComplete }
        await h.submit("focus search")
        #expect(h.mutations == [.setFocused])
        #expect(h.session.status.state == .verifying)
        let reported = h.clock.now()
        #expect(h.session.scheduledDeadline == reported + 250 * ms)

        for step in 1...7 {
            await h.advance(to: reported + UInt64(step) * 250 * ms)
            #expect(h.session.status.state == .verifying)
        }
        await h.advance(to: reported + 2 * second - 1)
        #expect(h.session.status.state == .verifying)
        await h.advance(to: reported + 2 * second)
        #expect(h.session.status.state == .ready)
        #expect(h.session.status.reason == .unverified)
        #expect(h.mutations == [.setFocused], "never replayed")
    }

    @Test("Editing a draft gives the user another idle interval without submitting a request")
    func editingDraft() async throws {
        let h = try CommandHarness()
        await h.start()
        let deadline = try #require(h.session.scheduledDeadline)
        await h.advance(to: deadline - second)
        h.session.draftEdited()
        let extended = h.clock.now() + 60 * second
        #expect(h.session.scheduledDeadline == extended)
        await h.advance(to: deadline)
        #expect(h.session.status.state == .ready)
        #expect(h.mutations.isEmpty)
        await h.advance(to: extended)
        #expect(h.session.status.reason == .idleExpired)
    }

    @Test("An idle session ends exactly at the idle deadline and releases its scope")
    func idleExpiry() async throws {
        let h = try CommandHarness()
        await h.start()
        let deadline = try #require(h.session.scheduledDeadline)
        #expect(deadline == h.clock.now() + 60 * second)
        await h.advance(to: deadline - 1)
        #expect(h.session.status.isActive)
        await h.advance(to: deadline)
        #expect(!h.session.status.isActive)
        #expect(h.session.status.reason == .idleExpired)
        #expect(h.session.target == nil)
        #expect(await h.accessibility.base.scope == nil)
    }

    @Test("Stop ends the session from an approval and cancels the gate")
    func stop() async throws {
        let h = try CommandHarness()
        await h.startActing()
        h.scene.backend.focus(h.scene.search, application: h.scene.app)
        await h.submit("type hello")
        #expect(h.session.approval != nil)
        h.session.stop()
        await h.session.settle()
        #expect(h.session.status.state == .inactive)
        #expect(h.session.status.reason == .stopped)
        #expect(h.session.approval == nil)
        #expect(h.session.highlight == nil)
        #expect(h.scene.gate.state.cancellation != nil)
        #expect(h.mutations.isEmpty)
    }

    // MARK: Voice

    @Test("A final transcript takes the same path as typing")
    func voiceSameAsTyped() async throws {
        let h = try CommandHarness()
        await h.start()
        var audioCancelled = 0
        h.session.onCancelAudio = { audioCancelled += 1 }
        h.session.beginListening()
        await h.session.settle()
        #expect(h.session.status.state == .listening)
        h.session.releaseListening()
        h.session.submitTranscript("show me the search field")
        await h.session.settle()
        #expect(h.session.highlight?.label == "Search")
        #expect(h.session.status.reason == .located)

        // A released draft without a transcript is discarded exactly 5 s after release.
        h.session.beginListening()
        await h.session.settle()
        h.session.releaseListening()
        await h.session.settle()
        let deadline = try #require(h.session.scheduledDeadline)
        #expect(deadline == h.clock.now() + 5 * second)
        await h.advance(to: deadline)
        #expect(h.session.status.state == .ready)
        #expect(h.session.status.reason == .voiceFailed)
        #expect(audioCancelled == 1)
    }

    /// Listening released and its finalization window just closed: a
    /// transcript submitted now is refused (the session's timer has not run).
    private func lateTranscriptWindow(_ h: CommandHarness) async throws {
        h.session.beginListening()
        await h.session.settle()
        h.session.releaseListening()
        await h.session.settle()
        h.clock.advance(to: try #require(h.session.scheduledDeadline))
        try #require(h.session.status.state == .listening)
    }

    @Test("A new request from an observer of a late transcript is kept: the refused transcript never overwrites it")
    func reentrantRequestOnLateTranscript() async throws {
        let h = try CommandHarness()
        await h.start()
        try await lateTranscriptWindow(h)
        var started = false
        let observer = h.session.$status.sink { status in
            guard status.reason == .voiceFailed, !started else { return }
            started = true
            MainActor.assumeIsolated { h.session.submit("show me the search field") }
        }
        h.session.submitTranscript("scroll down")
        observer.cancel()
        #expect(started)
        await h.session.settle()
        #expect(h.session.status.state == .ready)
        #expect(h.session.status.reason == .located, "the observer's request ran to its end")
        #expect(h.session.highlight?.label == "Search")
        #expect(h.session.status.engineError == nil)
        #expect(h.mutations.isEmpty)
    }

    @Test("Stop from an observer as a spoken request begins ends it: the request's decision is never handled")
    func reentrantStopAsSpokenRequestBegins() async throws {
        let h = try CommandHarness()
        await h.startActing()
        await h.submit("focus search")
        try #require(h.session.status.verifiedSteps == 1)
        h.session.beginListening()
        await h.session.settle()
        try #require(h.session.status.state == .listening)
        var stopped = false
        // The first status published for the transcript is the new request's
        // cleared presentation, before its decision is handled.
        let observer = h.session.$status.sink { status in
            guard status.verifiedSteps == 0, !stopped else { return }
            stopped = true
            MainActor.assumeIsolated { h.session.stop() }
        }
        let decisions = h.decisions.count
        h.session.submitTranscript("scroll down")
        observer.cancel()
        #expect(stopped)
        #expect(h.session.status.state == .inactive, "Stop is never overwritten by the request it ended")
        #expect(h.session.status.reason == .stopped)
        #expect(h.decisions.dropFirst(decisions).map(\.effect) == [.ended], "the transcript's own decision was never handled")
        await h.session.settle()
        #expect(h.session.status.state == .inactive)
        #expect(h.mutations == [.setFocused], "nothing was scrolled")
    }

    @Test("A late transcript changes nothing; one the grammar refuses still replaces the previous task")
    func lateAndRefusedTranscripts() async throws {
        let h = try CommandHarness()
        await h.startActing()
        await h.submit("focus search")
        try #require(h.session.status.verifiedSteps == 1)
        try await lateTranscriptWindow(h)
        h.session.submitTranscript("scroll down")
        #expect(h.session.status.reason == .voiceFailed)
        #expect(h.session.status.state == .ready)
        #expect(h.session.status.verifiedSteps == 1, "nothing of a new request began")

        h.session.beginListening()
        await h.session.settle()
        h.session.submitTranscript("type \u{202E}evil")
        #expect(h.session.status.reason == .literalControlCharacter)
        #expect(h.session.status.state == .ready)
        #expect(h.session.status.verifiedSteps == 0, "the engine took the transcript up and discarded the previous task")
        await h.session.settle()
        #expect(h.mutations == [.setFocused])
    }

    // MARK: Remote assistance

    @Test("Without consent an unrecognized request stays local; nothing is sent")
    func remoteNeedsConsent() async throws {
        let assistant = DraftAnsweringAssistant { _ in ScriptedRemote.proposal("done") }
        let h = try CommandHarness(assistant: assistant)
        await h.start()
        await h.session.selectModel(ScriptedRemote.connection, ScriptedRemote.selection(), signedIn: true)
        #expect(h.session.remote.isAvailable)
        await h.submit("open the second filter please")
        #expect(h.session.status.reason == .unrecognized)
        #expect(assistant.drafts.isEmpty)
    }

    @Test("Through the production coordinator: the scripted model's proposal is only a Guide highlight")
    func scriptedProviderGuide() async throws {
        let provider = ScriptedProvider(steps: [.respond(ScriptedRemote.proposal("highlight", element: "e1", message: "This one"))])
        let h = try CommandHarness(assistant: ScriptedRemote.coordinator(provider))
        await h.start()
        await h.session.selectModel(ScriptedRemote.connection, ScriptedRemote.selection(), signedIn: true)
        try await h.grantConsent()
        #expect(h.session.remote.consentsToText)
        #expect(!h.session.remote.consentsToImages)

        h.session.submit("where do I start")
        #expect(await eventually { h.session.status.state == .ready && h.session.highlight != nil })
        let highlight = try #require(h.session.highlight)
        #expect(highlight.isModelProposed)
        #expect(h.session.status.reason == .located)
        #expect(h.session.status.modelExplanation == "This one")
        #expect(h.mutations.isEmpty)

        let bodies = await provider.receivedBodies
        #expect(bodies.count == 1)
        let body = String(decoding: bodies[0], as: UTF8.self)
        #expect(body.contains("where do I start"))
        #expect(!body.contains("•••"), "secure field values never leave")
        #expect(!body.contains("Password"), "secure elements are never described")
    }

    @Test("A proposal naming an element that was never supplied does nothing")
    func maliciousProposal() async throws {
        let provider = ScriptedProvider(steps: [.respond(ScriptedRemote.proposal("focus", element: "e99"))])
        let h = try CommandHarness(assistant: ScriptedRemote.coordinator(provider))
        await h.startActing()
        await h.session.selectModel(ScriptedRemote.connection, ScriptedRemote.selection(), signedIn: true)
        try await h.grantConsent()
        h.session.submit("do the thing")
        #expect(await eventually { h.session.status.reason == .providerInvalidResponse })
        #expect(h.session.status.providerFailure == .invalidResponse(.unknownElement))
        #expect(h.session.highlight == nil)
        #expect(h.session.approval == nil)
        #expect(h.mutations.isEmpty)
    }

    @Test("Act: a model-proposed focus needs approval, then performs once")
    func modelProposedFocus() async throws {
        let assistant = DraftAnsweringAssistant { draft in
            draft.priorOutcomes.isEmpty
                ? ScriptedRemote.proposal("focus", element: DraftAnsweringAssistant.id(of: "Search", in: draft), message: "Search field")
                : ScriptedRemote.proposal("done")
        }
        let h = try CommandHarness(assistant: assistant)
        await h.startActing()
        await h.session.selectModel(ScriptedRemote.connection, ScriptedRemote.selection(), signedIn: true)
        try await h.grantConsent()
        await h.submit("go to the search box")

        let approval = try #require(h.session.approval)
        #expect(approval.isModelProposed)
        #expect(approval.kind == .action(.focus, direction: nil))
        #expect(h.mutations.isEmpty)
        let draft = try #require(assistant.drafts.first)
        #expect(draft.instruction == "go to the search box")
        #expect(!draft.elements.contains { $0.label == "Password" })

        h.session.approve(approval)
        await h.session.settle()
        #expect(h.mutations == [.setFocused])
        #expect(h.mutatedNodes == [h.scene.search])
        // The verified step is reported back; the model then says it is done.
        #expect(assistant.drafts.count == 2)
        #expect(assistant.drafts.last?.priorOutcomes == [#"focus searchField "Search": verified"#])
        #expect(h.session.status.reason == .modelDone)
    }

    @Test("Act: emoji labels the provider can't take are left out; the goal continues and Save can't be pressed")
    func unusableLabelsContinue() async throws {
        let assistant = DraftAnsweringAssistant { draft in
            draft.priorOutcomes.isEmpty
                ? ScriptedRemote.proposal("focus", element: draft.elements.first { $0.role == "searchField" }?.id)
                : ScriptedRemote.proposal("done")
        }
        let h = try CommandHarness(assistant: assistant)
        let joined = CommandRemotePayloadTests.joinedLabel
        for node in [h.scene.search, h.scene.saveA, h.scene.saveB] { h.scene.backend.set("AXTitle", .string(joined), on: node) }
        await h.startActing()
        await h.session.selectModel(ScriptedRemote.connection, ScriptedRemote.selection(), signedIn: true)
        try await h.grantConsent()
        await h.submit("go to the search box")

        let draft = try #require(assistant.drafts.first, "the request is sent, not rejected as invalid")
        #expect(!draft.elements.contains { $0.label == joined })
        #expect(!draft.elements.contains { $0.actions.contains(.press) })
        #expect(draft.elements.first { $0.role == "searchField" }.map { $0.label == nil && $0.actions.contains(.focus) } == true)
        let approval = try #require(h.session.approval)
        #expect(approval.kind == .action(.focus, direction: nil))
        h.session.approve(approval)
        await h.session.settle()
        #expect(h.mutations == [.setFocused])
        #expect(h.mutatedNodes == [h.scene.search])
        #expect(assistant.drafts.count == 2, "the verified step does not invalidate the next request")
        #expect(assistant.drafts.last?.priorOutcomes == ["focus searchField: verified"])
        #expect(h.session.status.reason == .modelDone)
    }

    @Test("Act: a model inserts only the user's quoted text, after approval")
    func modelInsertsUserText() async throws {
        let assistant = DraftAnsweringAssistant { draft in
            draft.priorOutcomes.isEmpty
                ? ScriptedRemote.proposal("insertUserText", element: DraftAnsweringAssistant.id(of: "Search", in: draft),
                                          text: draft.userTexts.first?.id)
                : ScriptedRemote.proposal("done")
        }
        let h = try CommandHarness(assistant: assistant)
        await h.startActing()
        h.scene.backend.focus(h.scene.search, application: h.scene.app)
        await h.session.selectModel(ScriptedRemote.connection, ScriptedRemote.selection(), signedIn: true)
        try await h.grantConsent()
        await h.submit(#"put "invoice 42" where it belongs"#)

        #expect(assistant.drafts.first?.userTexts.map(\.text) == ["invoice 42"])
        let approval = try #require(h.session.approval)
        #expect(approval.text == "invoice 42")
        #expect(approval.isModelProposed)
        h.session.approve(approval)
        await h.session.settle()
        #expect(h.mutations == [.replaceSelectedText("invoice 42")])
        #expect(h.session.status.reason == .modelDone)
    }

    @Test("A response that arrives after Escape is discarded")
    func lateProviderResult() async throws {
        let provider = ScriptedProvider(steps: [.respondIgnoringCancellation(ScriptedRemote.proposal("focus", element: "e1"), after: .milliseconds(150))])
        let h = try CommandHarness(assistant: ScriptedRemote.coordinator(provider))
        await h.startActing()
        await h.session.selectModel(ScriptedRemote.connection, ScriptedRemote.selection(), signedIn: true)
        try await h.grantConsent()
        h.session.submit("help me")
        #expect(await eventually { h.session.remote.isBusy && h.session.status.effect == .transmit })
        h.session.escape()
        #expect(h.session.status.state == .interrupted)
        try await Task.sleep(for: .milliseconds(400))
        await h.session.settle()
        #expect(h.session.status.state == .interrupted)
        #expect(h.session.highlight == nil)
        #expect(h.session.approval == nil)
        #expect(h.mutations.isEmpty)
    }

    @Test("Changing the model clears consent; the next request stays local")
    func modelChangeClearsConsent() async throws {
        let assistant = DraftAnsweringAssistant { _ in ScriptedRemote.proposal("done") }
        let h = try CommandHarness(assistant: assistant)
        await h.start()
        await h.session.selectModel(ScriptedRemote.connection, ScriptedRemote.selection(), signedIn: true)
        try await h.grantConsent()
        let other = ModelSelection(connectionID: ScriptedRemote.connection.id, modelID: ModelID("other-model")!,
                                   capabilities: ScriptedRemote.selection().capabilities)
        await h.session.selectModel(ScriptedRemote.connection, other, signedIn: true)
        #expect(!h.session.remote.consentsToText)
        await h.submit("open something")
        #expect(h.session.status.reason == .unrecognized)
        #expect(assistant.drafts.isEmpty)
    }
}

// MARK: - Model-proposed press

extension CommandSessionTests {
    private nonisolated static func pressSave(_ draft: ProviderRequestDraft) -> String {
        draft.priorOutcomes.isEmpty
            ? ScriptedRemote.proposal("press", element: DraftAnsweringAssistant.id(of: "Save", in: draft), message: "Save it")
            : ScriptedRemote.proposal("done")
    }

    @Test("Act: a model-proposed press asks first, presses once and ends as Couldn't verify, uncertain")
    func modelProposedPress() async throws {
        let assistant = DraftAnsweringAssistant { Self.pressSave($0) }
        let h = try CommandHarness(assistant: assistant)
        await h.startActing()
        await h.session.selectModel(ScriptedRemote.connection, ScriptedRemote.selection(), signedIn: true)
        try await h.grantConsent()
        await h.submit("save my work")

        let draft = try #require(assistant.drafts.first)
        #expect(draft.elements.first { $0.label == "Save" }?.actions.contains(.press) == true)
        #expect(draft.elements.first { $0.label == "Filters" }?.actions.contains(.press) == false)
        let approval = try #require(h.session.approval)
        #expect(approval.kind == .action(.press, direction: nil))
        #expect(approval.isModelProposed)
        #expect(approval.label == "Save")
        #expect(approval.role == .button)
        #expect(h.session.highlight?.label == "Save", "the target is highlighted while the person decides")
        #expect(h.mutations.isEmpty)

        h.session.approve(approval)
        await h.session.settle()
        #expect(h.mutations == [.press])
        #expect(h.mutatedNodes == [h.scene.saveB], "the focused Save button is the first one described")
        #expect(h.session.status.effect == .complete)
        #expect(h.session.status.reason == .unverified)
        #expect(h.session.status.effectUncertain)
        #expect(assistant.drafts.count == 1, "an unverifiable press never continues the goal")
        #expect(h.scene.gate.state.phase == .idle)
    }

    @Test("A press whose button was relabeled after approval is refused without effect")
    func relabeledPress() async throws {
        let assistant = DraftAnsweringAssistant { Self.pressSave($0) }
        let h = try CommandHarness(assistant: assistant)
        await h.startActing()
        await h.session.selectModel(ScriptedRemote.connection, ScriptedRemote.selection(), signedIn: true)
        try await h.grantConsent()
        await h.submit("save my work")
        let approval = try #require(h.session.approval)
        for node in [h.scene.saveA, h.scene.saveB] { h.scene.backend.set("AXTitle", .string("Delete"), on: node) }
        h.session.approve(approval)
        await h.session.settle()
        #expect(h.mutations.isEmpty)
        #expect(h.session.status.reason == .targetChanged)
        #expect(!h.session.status.effectUncertain)
    }

    @Test("Guide: a model-proposed press is only a highlight")
    func guidePress() async throws {
        let assistant = DraftAnsweringAssistant { Self.pressSave($0) }
        let h = try CommandHarness(assistant: assistant)
        await h.start()
        await h.session.selectModel(ScriptedRemote.connection, ScriptedRemote.selection(), signedIn: true)
        try await h.grantConsent()
        await h.submit("save my work")
        #expect(h.session.status.effect == .highlight)
        #expect(h.session.status.reason == .guideOnly)
        #expect(h.session.highlight?.label == "Save")
        #expect(h.session.highlight?.isModelProposed == true)
        #expect(h.session.approval == nil)
        #expect(h.mutations.isEmpty)
    }
}

// MARK: - Re-entrant observers

/// Observers (`onDecision` and `$status`) may call back into the session while
/// a decision is prepared, reported or published. A call that only repeats the
/// engine's current work never displaces that decision. One that replaces the
/// work does, but only after the decision's own bookkeeping is done: its
/// cleanup, its PERFORM's outstanding dispatch and the end of the session.
@Suite("Command session: re-entrant observers")
@MainActor
struct CommandReentrancyTests {
    /// Where an observer re-enters while a decision is handled.
    enum Reentry: String, CaseIterable, Sendable {
        /// A spoken request's cleared presentation, published before its decision is handled.
        case preparing
        /// `onDecision` for the decision.
        case observing
        /// The decision's status as it is published.
        case publishing
    }

    /// Calls that change nothing the engine is doing.
    enum Repeat: String, CaseIterable, Sendable {
        case currentMode, sameCapabilities
    }

    enum Follow: String, CaseIterable, Sendable {
        case request, listening
    }

    private static func call(_ call: Repeat, _ h: CommandHarness) {
        switch call {
        case .currentMode: h.session.setMode(.guide)
        case .sameCapabilities: h.session.updateCapabilities(CommandHarness.capabilities)
        }
    }

    @Test("The current mode or unchanged capabilities from an observer never drop a spoken request's step",
          arguments: Reentry.allCases, Repeat.allCases)
    func repeatKeepsRequest(reentry: Reentry, call: Repeat) async throws {
        let h = try CommandHarness()
        await h.start()
        h.session.beginListening()
        await h.session.settle()
        try #require(h.session.status.state == .listening)
        var armed = false
        var calls = 0
        let record = h.session.onDecision
        h.session.onDecision = { d in
            record?(d)
            guard reentry == .observing, armed, d.state == .resolving else { return }
            armed = false
            calls += 1
            Self.call(call, h)
        }
        let observer = h.session.$status.sink { status in
            let at: CommandState = reentry == .preparing ? .listening : .resolving
            guard reentry != .observing, armed, status.state == at else { return }
            armed = false
            calls += 1
            MainActor.assumeIsolated { Self.call(call, h) }
        }
        armed = true
        h.session.submitTranscript("show me the search field")
        observer.cancel()
        #expect(calls == 1)
        await h.session.settle()
        #expect(h.session.status.reason == .located, "the request's own step ran")
        #expect(h.session.highlight?.label == "Search")
        #expect(h.session.status.engineError == nil)
        #expect(h.mutations.isEmpty)
    }

    @Test("A refused late transcript cancels audio even when an observer of its decision starts a new request")
    func cleanupBeforeObservers() async throws {
        let h = try CommandHarness()
        await h.start()
        var audioCancelled = 0
        h.session.onCancelAudio = { audioCancelled += 1 }
        h.session.beginListening()
        await h.session.settle()
        h.session.releaseListening()
        await h.session.settle()
        h.clock.advance(to: try #require(h.session.scheduledDeadline))
        try #require(h.session.status.state == .listening)
        var started = false
        let record = h.session.onDecision
        h.session.onDecision = { d in
            record?(d)
            guard d.reason == .voiceFailed, !started else { return }
            started = true
            h.session.submit("show me the search field")
        }
        h.session.submitTranscript("scroll down")
        #expect(started)
        #expect(audioCancelled == 1, "the refused transcript's CANCEL_AUDIO was applied")
        await h.session.settle()
        #expect(audioCancelled == 1, "and never replayed on the newer request")
        #expect(h.session.status.reason == .located, "the observer's request ran to its end")
        #expect(h.session.highlight?.label == "Search")
        #expect(h.session.status.engineError == nil)
    }

    @Test("The end of a session releases it even when an observer of the end updates capabilities",
          arguments: [Reentry.observing, .publishing])
    func endReleasesSession(reentry: Reentry) async throws {
        let h = try CommandHarness()
        await h.start()
        await h.submit("show me the search field")
        try #require(h.session.highlight != nil)
        var called = false
        let record = h.session.onDecision
        h.session.onDecision = { d in
            record?(d)
            guard reentry == .observing, d.effect == .ended, !called else { return }
            called = true
            h.session.updateCapabilities(CommandHarness.capabilities)
        }
        let observer = h.session.$status.sink { status in
            guard reentry == .publishing, status.state == .inactive, !called else { return }
            called = true
            MainActor.assumeIsolated { h.session.updateCapabilities(CommandHarness.capabilities) }
        }
        h.session.targetLost()
        observer.cancel()
        #expect(called)
        #expect(h.session.status.state == .inactive)
        #expect(h.session.status.reason == .targetLost)
        #expect(h.session.target == nil, "the session was released")
        #expect(h.session.highlight == nil)
        #expect(h.scene.gate.state.cancellation != nil)
        await h.session.settle()
        #expect(h.session.target == nil)
    }

    @Test("A request or listening started by an observer of a PERFORM waits for its dispatch to be reported",
          arguments: [Reentry.observing, .publishing], Follow.allCases)
    func performOutstandingBeforeObservers(reentry: Reentry, follow: Follow) async throws {
        let h = try CommandHarness()
        await h.startActing()
        var called = false
        let next = {
            called = true
            switch follow {
            case .request: h.session.submit("scroll down")
            case .listening: h.session.beginListening()
            }
        }
        let record = h.session.onDecision
        h.session.onDecision = { d in
            record?(d)
            guard reentry == .observing, d.effect == .perform, !called else { return }
            next()
        }
        let observer = h.session.$status.sink { status in
            guard reentry == .publishing, status.effect == .perform, !called else { return }
            MainActor.assumeIsolated { next() }
        }
        h.session.submit("focus search")
        await h.session.settle()
        observer.cancel()
        #expect(called)
        #expect(h.session.status.engineError == nil, "nothing reached the core while the dispatch was outstanding")
        #expect(!h.session.hasUnreportedDispatch)
        switch follow {
        case .request:
            #expect(h.session.status.reason == .verified, "the observer's request ran once the dispatch was reported")
            #expect(h.mutations.last == .increment)
        case .listening:
            #expect(h.session.status.state == .listening)
        }
    }
}
