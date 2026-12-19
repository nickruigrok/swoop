import Combine
import CoreGraphics
import Foundation
import Testing
@testable import SwoopKit

// Hands-free conversation over the real command engine, wired the way
// SessionModel wires it: push-to-talk phases and outcomes go to the session
// controller, and the session's readiness goes back to the conversation. No
// microphone, recognizer, permission or speech output.

/// ⌃⌥K, a shortcut registration accepts (⌥Space alone is refused: one modifier).
private let controlOptionK = TalkShortcut(keyCode: 0x28, modifiers: [.control, .option])
private let functionKey = TalkShortcut(keyCode: 0x60, modifiers: []) // F5
/// Modifier flags as the window server reports them (generic and left-side device bits).
private let leftControlDown = CGEventFlags(rawValue: CGEventFlags.maskControl.rawValue | 0x01)
private let leftOptionDown = CGEventFlags(rawValue: CGEventFlags.maskAlternate.rawValue | 0x20)
private let controlOptionDown = CGEventFlags(rawValue: leftControlDown.rawValue | leftOptionDown.rawValue)

/// A recording that touches no audio hardware.
@MainActor
private final class SilentHandle: SpeechCaptureHandle {
    let events: @MainActor (SpeechCaptureEvent) -> Void
    private(set) var closed = false
    init(events: @escaping @MainActor (SpeechCaptureEvent) -> Void) { self.events = events }
    func finishAudio() { closed = true }
    func cancel() { closed = true }
}

@MainActor
private final class ScriptedSpeechEngine: SpeechCaptureEngine {
    var capabilityDidChange: (@MainActor () -> Void)?
    private(set) var handles: [SilentHandle] = []
    func capability(for configuration: VoiceConfiguration) -> VoiceCapability { .available }
    func requestAuthorization(for configuration: VoiceConfiguration) async -> VoiceCapability { .available }
    func startCapture(
        configuration: VoiceConfiguration,
        events: @escaping @MainActor (SpeechCaptureEvent) -> Void
    ) async throws(VoiceFailure) -> any SpeechCaptureHandle {
        let handle = SilentHandle(events: events)
        handles.append(handle)
        return handle
    }
}

/// Records what would be read aloud; finishes at once unless `holds`, then
/// when the test calls `finish()` or the conversation stops it. No speech output.
@MainActor
private final class RecordingReadback: VoiceReadback {
    private(set) var spoken: [String] = []
    private(set) var stopCount = 0
    var holds = false
    private var completion: (@MainActor () -> Void)?
    var isSpeaking: Bool { completion != nil }
    func speak(_ text: String, completion: @escaping @MainActor () -> Void) {
        spoken.append(text)
        if holds { self.completion = completion } else { completion() }
    }
    func stop() {
        stopCount += 1
        finish()
    }
    func finish() {
        let completion = self.completion
        self.completion = nil
        completion?()
    }
}

@MainActor
private final class ManualClock: VoiceScheduler {
    private final class Work: VoiceScheduledWork {
        let deadline: UInt64
        let action: @MainActor () -> Void
        var cancelled = false
        init(deadline: UInt64, action: @escaping @MainActor () -> Void) {
            self.deadline = deadline
            self.action = action
        }
        func cancel() { cancelled = true }
    }

    private(set) var now: UInt64 = 1
    private var work: [Work] = []

    func schedule(afterNanoseconds nanoseconds: UInt64, _ action: @escaping @MainActor () -> Void) -> any VoiceScheduledWork {
        let item = Work(deadline: now + nanoseconds, action: action)
        work.append(item)
        return item
    }

    func advance(by nanoseconds: UInt64) {
        let target = now + nanoseconds
        while let next = work.filter({ !$0.cancelled && $0.deadline <= target }).min(by: { $0.deadline < $1.deadline }) {
            now = next.deadline
            next.cancelled = true
            next.action()
        }
        now = target
        work.removeAll { $0.cancelled }
    }
}

@MainActor
private final class HandsFreeHarness {
    let session: SessionHarness
    let engine = ScriptedSpeechEngine()
    let clock = ManualClock()
    let readback = RecordingReadback()
    let pushToTalk: PushToTalkController
    let conversation: VoiceConversationController
    private var previous: PushToTalkPhase = .idle
    private var serial: UInt64 = 0
    private var lastStatus: CommandStatus?
    /// Outcomes with the press they belong to, delivered in `settle` as the panel's task would.
    private var outcomes: [(VoiceOutcome, UInt64)] = []
    private var subscriptions: Set<AnyCancellable> = []

    init(takeover: Bool = true, connections: ConnectionsController? = nil, exemption: TalkShortcutExemption? = nil) {
        session = SessionHarness(takeover: takeover, connections: connections, exemption: exemption)
        pushToTalk = PushToTalkController(engine: engine, scheduler: clock)
        conversation = VoiceConversationController(pushToTalk: pushToTalk, scheduler: clock, readback: readback)
        let controller = session.controller
        pushToTalk.onOutcome = { [weak self] outcome in
            self?.outcomes.append((outcome, controller.voicePress))
        }
        pushToTalk.$phase
            .sink { [weak self] phase in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    let old = self.previous
                    self.previous = phase
                    controller.voicePhaseChanged(from: old, to: phase)
                }
            }
            .store(in: &subscriptions)
    }

    var command: CommandSession { session.command }

    /// Lets the session work, then reports its readiness as the panel does.
    func settle() async {
        let delivered = outcomes
        outcomes = []
        for (outcome, press) in delivered { await session.controller.receive(outcome, press: press) }
        await session.settle()
        if command.status != lastStatus {
            lastStatus = command.status
            serial &+= 1
        }
        session.controller.syncConversation(conversation, choosingTarget: false, responseID: serial)
        await pushToTalk.startTask?.value
        await session.settle()
    }

    var handle: SilentHandle { engine.handles.last! }

    /// A key press in another app that the gate counts on the observer's
    /// thread, exactly as the monitor does, but whose typing notice is
    /// dropped (or still queued: deliver it later with `deliverTypingNotice`).
    func typeWithoutNotice() {
        let key = ObservedInput(kind: .key, destination: .otherApplication, provenance: .physical, isRelease: false,
                                uptimeNanoseconds: DispatchTime.now().uptimeNanoseconds)
        _ = session.gate.handleInput(key, isExempt: false, now: { DispatchTime.now().uptimeNanoseconds })
    }

    /// The late typing notice (``CommandSession/onTyping``).
    func deliverTypingNotice() { session.controller.typingObserved() }
}

@MainActor
@Suite("Session controller: hands-free conversation")
struct SessionHandsFreeTests {
    @Test("Hands-free turns take the spoken-request path; partial speech never acts; the next turn waits for the session")
    func turnsUseTheRequestPath() async {
        let h = HandsFreeHarness()
        #expect(await h.session.start())
        await h.settle()
        #expect(h.conversation.start())
        await h.settle()
        #expect(h.conversation.phase == .listening)
        #expect(h.command.status.state == .listening)

        h.handle.events(.partial("show me the search"))
        await h.settle()
        #expect(h.command.highlight == nil, "partial speech never acts")
        #expect(h.session.accessibility.snapshots == 0)

        h.handle.events(.partial("show me the search field"))
        h.clock.advance(by: h.conversation.configuration.endOfUtteranceNanoseconds)
        #expect(h.conversation.phase == .finishing)
        h.handle.events(.final("show me the search field"))
        await h.settle()
        #expect(h.command.status.reason == .located)
        #expect(h.command.highlight?.label == "Search")
        #expect(h.session.controller.lastRequest == "show me the search field")
        #expect(h.engine.handles.count == 1, "no new turn before the gap")

        h.clock.advance(by: h.conversation.configuration.turnGapNanoseconds)
        await h.settle()
        #expect(h.conversation.phase == .listening)
        #expect(h.engine.handles.count == 2)
        #expect(h.command.status.state == .listening)
    }

    @Test("Opening the switch picker discards speech and cancelling the switch does not reopen the mic")
    func switchStopsListening() async {
        let h = HandsFreeHarness()
        #expect(await h.session.start())
        await h.settle()
        #expect(h.conversation.start())
        await h.settle()
        let handle = h.handle
        handle.events(.partial("focus search"))
        h.session.controller.syncConversation(h.conversation, choosingTarget: true, responseID: 1)
        #expect(handle.closed)
        handle.events(.final("focus search"))
        await h.settle()
        h.clock.advance(by: 1_000_000_000)
        #expect(h.conversation.lastEnd == .interrupted)
        #expect(h.engine.handles.count == 1)
        #expect(h.session.accessibility.snapshots == 0)
    }

    @Test("A takeover ends hands-free even if the interrupted command is resumed")
    func takeoverStopsListening() async {
        let h = HandsFreeHarness()
        #expect(await h.session.start())
        await h.session.act()
        let input = h.session.input
        h.session.accessibility.beforePerform = { input.physical(.pointerMove, to: SessionHarness.targetPID) }
        await h.settle()
        #expect(h.conversation.start())
        await h.settle()
        h.handle.events(.final("focus search"))
        await h.settle()
        #expect(await eventuallyTrue { h.command.status.state == .interrupted })
        await h.settle()
        #expect(h.conversation.lastEnd == .interrupted)
        h.session.accessibility.beforePerform = nil
        await h.session.controller.resume()
        await h.settle()
        h.clock.advance(by: 1_000_000_000)
        #expect(h.conversation.phase == .off)
        #expect(h.engine.handles.count == 1)
    }

    /// Ways a spoken Act turn's focus hand-back can be lost while the target
    /// is still being activated.
    enum HandBackLoss: String, CaseIterable, CustomTestStringConvertible {
        /// A click in another application during the hand-back.
        case click
        /// Input observation becomes unreliable during the hand-back.
        case reliabilityLost
        /// Input observation is already unreliable: the hand-back never starts.
        case unreliableBefore
        /// The interaction ends (Escape) during the hand-back, then a click.
        case endedThenClick
        var testDescription: String { rawValue }
    }

    @Test("A takeover during a spoken turn's focus hand-back ends hands-free at once: no capture, no readback",
          arguments: HandBackLoss.allCases)
    func handBackTakeoverStopsHandsFree(_ loss: HandBackLoss) async {
        let h = HandsFreeHarness()
        #expect(await h.session.start())
        await h.session.act()
        await h.settle()
        h.conversation.readsResponsesAloud = true
        #expect(h.conversation.start())
        await h.settle()
        #expect(h.conversation.phase == .listening)
        let focus = DeferredFocus()
        h.session.deferredFocus = focus
        if loss == .unreliableBefore { h.session.gate.setInputObservationReliable(false) }

        h.handle.events(.final("focus search"))
        let turn = Task { await h.settle() }
        if loss != .unreliableBefore {
            #expect(await focus.waitForPending(1))
            #expect(h.session.controller.isReturningFocus)
            switch loss {
            case .click: h.session.input.physical(.pointerButton, to: 999)
            case .reliabilityLost: h.session.gate.setInputObservationReliable(false)
            case .endedThenClick:
                #expect(h.session.controller.escape())
                h.session.input.physical(.pointerButton, to: 999)
            case .unreliableBefore: break
            }
            focus.resolveNext(true)
        }
        await turn.value
        #expect(h.conversation.phase == .off, "stopped as the hand-back ended, before any later sync")
        #expect(h.conversation.lastEnd == .interrupted)
        #expect(h.command.status.state != .listening)

        for _ in 0..<5 {
            h.clock.advance(by: h.conversation.configuration.turnGapNanoseconds)
            await h.settle()
        }
        h.clock.advance(by: 60_000_000_000)
        await h.settle()
        #expect(h.conversation.phase == .off)
        #expect(h.engine.handles.count == 1, "the microphone never reopened")
        #expect(h.readback.spoken.isEmpty, "nothing was read aloud")
        #expect(h.session.accessibility.performed.isEmpty)
        #expect(focus.pending == 0)
    }

    @Test("A clear focus hand-back for a spoken Act turn acts, reads the response and opens the next turn")
    func handBackWithoutTakeoverContinues() async {
        let h = HandsFreeHarness()
        #expect(await h.session.start())
        await h.session.act()
        await h.settle()
        h.conversation.readsResponsesAloud = true
        #expect(h.conversation.start())
        await h.settle()
        let focus = DeferredFocus()
        h.session.deferredFocus = focus

        h.handle.events(.final("focus search"))
        let turn = Task { await h.settle() }
        #expect(await focus.waitForPending(1))
        // Panel clicks and pointer travel are not a takeover.
        h.session.input.physical(.pointerButton, to: SessionHarness.ownPID)
        h.session.input.physical(.pointerMove, to: 999)
        focus.resolveNext(true)
        await turn.value
        await h.settle()
        #expect(h.session.accessibility.performed == [.focus])
        #expect(h.command.status.reason == .verified)
        #expect(h.conversation.phase == .waiting)
        #expect(h.engine.handles.count == 1)

        h.clock.advance(by: h.conversation.configuration.turnGapNanoseconds)
        await h.settle()
        #expect(h.readback.spoken.count == 1, "the response is read once")
        h.clock.advance(by: h.conversation.configuration.turnGapNanoseconds)
        await h.settle()
        #expect(h.conversation.phase == .listening)
        #expect(h.engine.handles.count == 2)
        #expect(h.command.status.state == .listening)
    }

    @Test("Stopping hands-free discards the turn and leaves the session ready, with nothing done")
    func stopDiscards() async {
        let h = HandsFreeHarness()
        #expect(await h.session.start())
        await h.settle()
        #expect(h.conversation.start())
        await h.settle()
        h.handle.events(.partial("show me the search field"))
        h.conversation.stop(.typed)
        await h.settle()
        #expect(h.handle.closed)
        #expect(h.command.status.state == .ready)
        #expect(h.command.highlight == nil)
        #expect(h.session.accessibility.snapshots == 0)
        h.clock.advance(by: 60_000_000_000)
        await h.settle()
        #expect(h.engine.handles.count == 1, "never restarts on its own")
    }

    // MARK: Typing stops hands-free

    /// Where a key press goes while hands-free listens in Guide (gate idle).
    enum TypingDestination: String, CaseIterable, CustomTestStringConvertible {
        case target, otherApplication, unknown
        var testDescription: String { rawValue }
        var processID: pid_t {
            switch self {
            case .target: SessionHarness.targetPID
            case .otherApplication: 999
            case .unknown: 0
            }
        }
    }

    /// Starts hands-free and waits until its first turn is listening.
    private func listening(_ h: HandsFreeHarness) async {
        #expect(await h.session.start())
        await h.settle()
        #expect(h.session.controller.typingStopsHandsFree)
        #expect(h.conversation.start())
        await h.settle()
        #expect(h.conversation.phase == .listening)
        #expect(h.command.status.state == .listening)
        #expect(h.session.gate.state.phase == .idle, "nothing armed while listening")
    }

    /// Nothing was done, the session is ready, and the microphone never reopens.
    private func expectDiscarded(_ h: HandsFreeHarness) async {
        #expect(h.conversation.phase == .off)
        #expect(h.conversation.lastEnd == .typed)
        #expect(h.command.status.state == .ready)
        #expect(h.command.highlight == nil)
        #expect(h.session.accessibility.snapshots == 0)
        #expect(h.session.controller.lastRequest != "show me the search field")
        for _ in 0..<3 {
            h.clock.advance(by: h.conversation.configuration.turnGapNanoseconds)
            await h.settle()
        }
        h.clock.advance(by: 60_000_000_000)
        await h.settle()
        #expect(h.conversation.phase == .off)
        #expect(h.engine.handles.count == 1, "never restarts on its own")
    }

    @Test("Typing anywhere but Swoop's panel while hands-free listens stops it and discards the turn",
          arguments: TypingDestination.allCases)
    func typingWhileListeningStops(_ destination: TypingDestination) async {
        let h = HandsFreeHarness()
        await listening(h)
        let handle = h.handle
        handle.events(.partial("show me the search field"))
        h.session.input.key(.keyDown, keyCode: 0x00, to: destination.processID)
        #expect(await eventuallyTrue { h.conversation.phase == .off }, "the idle gate's typing notice stops hands-free")
        #expect(handle.closed, "the microphone closed")
        handle.events(.final("show me the search field"))
        await h.settle()
        await expectDiscarded(h)
    }

    @Test("Typing while a hands-free turn finalizes discards the final transcript that arrives afterwards")
    func typingWhileFinalizingDiscards() async {
        let h = HandsFreeHarness()
        await listening(h)
        h.handle.events(.partial("show me the search field"))
        h.clock.advance(by: h.conversation.configuration.endOfUtteranceNanoseconds)
        #expect(h.conversation.phase == .finishing)
        h.session.input.key(.keyDown, keyCode: 0x00, to: SessionHarness.targetPID)
        #expect(await eventuallyTrue { h.conversation.phase == .off })
        h.handle.events(.final("show me the search field"))
        await h.settle()
        await expectDiscarded(h)
    }

    @Test("A transcript delivered before the typing notice is read is still discarded: the gate counted the key")
    func lateTranscriptDiscarded() async {
        let h = HandsFreeHarness()
        await listening(h)
        h.handle.events(.partial("show me the search field"))
        // The notice is dropped; the transcript reaches the session first.
        h.typeWithoutNotice()
        h.handle.events(.final("show me the search field"))
        #expect(h.conversation.phase == .off, "the conversation read the count itself")
        await h.settle()
        #expect(h.session.controller.notice?.contains("You typed while hands-free was on") == true)
        await expectDiscarded(h)
    }

    @Test("A key typed before hands-free started does not stop it")
    func typingBeforeTheStart() async {
        let h = HandsFreeHarness()
        #expect(await h.session.start())
        await h.settle()
        h.session.input.key(.keyDown, keyCode: 0x00, to: 999)
        #expect(h.session.gate.state.typingRevision == 1)
        #expect(h.conversation.start())
        await h.settle()
        #expect(h.conversation.phase == .listening)
        h.handle.events(.final("show me the search field"))
        await h.settle()
        #expect(h.command.status.reason == .located)
        #expect(h.command.highlight?.label == "Search")
        h.clock.advance(by: h.conversation.configuration.turnGapNanoseconds)
        await h.settle()
        #expect(h.conversation.phase == .listening)
        #expect(h.engine.handles.count == 2)
    }

    /// Whether the typing notice reaches the session after typing between turns.
    enum BetweenTurnsNotice: String, CaseIterable, CustomTestStringConvertible {
        /// Observed and delivered as usual.
        case delivered
        /// Counted by the gate; the notice never arrives.
        case dropped
        /// Counted by the gate; the notice arrives only after the pause between turns.
        case delayed
        var testDescription: String { rawValue }
    }

    @Test("Typing between turns keeps the handed-over request, stops hands-free and never reopens the microphone",
          arguments: BetweenTurnsNotice.allCases)
    func typingBetweenTurns(_ notice: BetweenTurnsNotice) async {
        let h = HandsFreeHarness()
        await listening(h)
        h.handle.events(.final("show me the search field"))
        await h.settle()
        #expect(h.command.status.reason == .located)
        #expect(h.conversation.phase == .waiting)
        switch notice {
        case .delivered:
            h.session.input.key(.keyDown, keyCode: 0x00, to: 999)
            #expect(await eventuallyTrue { h.conversation.phase == .off }, "stopped at once, before the pause ends")
        case .dropped, .delayed:
            h.typeWithoutNotice()
        }
        // The pause ends: the conversation reads the count before the microphone could open.
        h.clock.advance(by: h.conversation.configuration.turnGapNanoseconds)
        #expect(h.conversation.phase == .off)
        #expect(h.conversation.lastEnd == .typed)
        if notice == .delayed { h.deliverTypingNotice() }
        await h.settle()
        #expect(h.command.highlight?.label == "Search", "typing afterwards does not undo the request")
        #expect(h.command.status.state == .ready)
        for _ in 0..<3 {
            h.clock.advance(by: h.conversation.configuration.turnGapNanoseconds)
            await h.settle()
        }
        h.clock.advance(by: 60_000_000_000)
        await h.settle()
        #expect(h.conversation.phase == .off)
        #expect(h.conversation.lastEnd == .typed)
        #expect(h.engine.handles.count == 1, "the microphone never reopened")
    }

    @Test("Typing after a turn ends but before the session takes its transcript discards it, even without the notice")
    func typingBeforeSubmission() async {
        let h = HandsFreeHarness()
        await listening(h)
        h.handle.events(.final("show me the search field"))
        #expect(h.conversation.phase == .waiting, "the turn ended")
        // Typed before the transcript reaches the session; no notice arrives.
        h.typeWithoutNotice()
        await h.settle()
        #expect(h.session.controller.notice?.contains("You typed while hands-free was on") == true)
        await expectDiscarded(h)
    }

    /// How typing reaches hands-free while it reads a response aloud.
    enum ReadbackTyping: String, CaseIterable, CustomTestStringConvertible {
        /// A real key press: the notice stops reading at once.
        case notice
        /// No notice; the next session update reads the count.
        case nextUpdate
        /// No notice and no update; reading ends by itself.
        case readbackEnds
        var testDescription: String { rawValue }
    }

    @Test("Typing while a response is read aloud stops reading and never reopens the microphone",
          arguments: ReadbackTyping.allCases)
    func typingDuringReadback(_ path: ReadbackTyping) async {
        let h = HandsFreeHarness()
        h.readback.holds = true
        h.conversation.readsResponsesAloud = true
        await listening(h)
        h.handle.events(.final("show me the search field"))
        await h.settle()
        h.clock.advance(by: h.conversation.configuration.turnGapNanoseconds)
        await h.settle()
        #expect(h.conversation.phase == .speaking)
        #expect(h.readback.isSpeaking)
        switch path {
        case .notice:
            h.session.input.key(.keyDown, keyCode: 0x00, to: 999)
            #expect(await eventuallyTrue { h.conversation.phase == .off })
            #expect(h.readback.stopCount == 1, "reading stopped")
        case .nextUpdate:
            h.typeWithoutNotice()
            #expect(h.conversation.phase == .speaking)
            await h.settle()
            #expect(h.conversation.phase == .off)
            #expect(h.readback.stopCount == 1, "reading stopped")
        case .readbackEnds:
            h.typeWithoutNotice()
            h.readback.finish()
            #expect(h.conversation.phase == .off)
        }
        #expect(h.conversation.lastEnd == .typed)
        #expect(!h.readback.isSpeaking)
        for _ in 0..<3 {
            h.clock.advance(by: h.conversation.configuration.turnGapNanoseconds)
            await h.settle()
        }
        h.clock.advance(by: 60_000_000_000)
        await h.settle()
        #expect(h.conversation.phase == .off)
        #expect(h.engine.handles.count == 1, "the microphone never reopened")
        #expect(h.readback.spoken.count == 1)
    }

    @Test("After typing stopped hands-free, an explicit restart listens again; earlier typing and a late notice don't stop it")
    func explicitRestartAfterTyping() async {
        let h = HandsFreeHarness()
        await listening(h)
        h.handle.events(.final("show me the search field"))
        await h.settle()
        h.typeWithoutNotice()
        h.clock.advance(by: h.conversation.configuration.turnGapNanoseconds)
        await h.settle()
        #expect(h.conversation.lastEnd == .typed)
        #expect(h.engine.handles.count == 1)

        // The user starts hands-free again, as the panel does: sync, then start.
        h.session.controller.syncConversation(h.conversation, choosingTarget: false, responseID: 99)
        #expect(h.conversation.start())
        await h.settle()
        #expect(h.conversation.phase == .listening)
        #expect(h.engine.handles.count == 2)
        // The earlier key's notice arrives only now.
        h.deliverTypingNotice()
        await h.settle()
        #expect(h.conversation.phase == .listening, "typing before the restart doesn't count")
        h.handle.events(.final("show me the search field"))
        await h.settle()
        #expect(h.session.controller.notice == nil)
        #expect(h.command.status.reason == .located)
        h.clock.advance(by: h.conversation.configuration.turnGapNanoseconds)
        await h.settle()
        #expect(h.conversation.phase == .listening)
        #expect(h.engine.handles.count == 3)

        // Typing after the restart stops it again.
        h.session.input.key(.keyDown, keyCode: 0x00, to: 999)
        #expect(await eventuallyTrue { h.conversation.phase == .off })
        #expect(h.conversation.lastEnd == .typed)
        h.clock.advance(by: 60_000_000_000)
        await h.settle()
        #expect(h.engine.handles.count == 3)
    }

    @Test("Exempt input does not stop hands-free: the talk shortcut's press, key releases, Swoop's panel and pointer input")
    func exemptInputKeepsListening() async {
        let exemption = TalkShortcutExemption()
        #expect(controlOptionK.isValid)
        exemption.setShortcut(controlOptionK)
        let filter: EventTapInputSource.KeyFilter = exemption.matches
        let h = HandsFreeHarness(exemption: exemption)
        await listening(h)
        let other: pid_t = 999
        // ⌃ and ⌥ go down first, one after the other as on a real keyboard, then K.
        h.session.input.key(.flagsChanged, keyCode: 0x3B, flags: leftControlDown, filter: filter, to: other)
        h.session.input.key(.flagsChanged, keyCode: 0x3A, flags: controlOptionDown, filter: filter, to: other)
        h.session.input.key(.keyDown, keyCode: 0x28, flags: controlOptionDown, filter: filter, to: other)
        h.session.input.key(.keyUp, keyCode: 0x28, flags: controlOptionDown, to: other)
        h.session.input.key(.flagsChanged, keyCode: 0x3A, flags: leftControlDown, to: other)
        h.session.input.key(.flagsChanged, keyCode: 0x3B, flags: [], to: other)
        h.session.input.key(.keyDown, keyCode: 0x00, to: SessionHarness.ownPID)
        h.session.input.physical(.pointerButton, to: other)
        h.session.input.physical(.scroll, to: SessionHarness.targetPID)
        h.session.input.physical(.pointerMove, to: other)
        #expect(h.session.gate.state.typingRevision == 0)
        await h.settle()
        #expect(h.conversation.phase == .listening)
        h.handle.events(.final("show me the search field"))
        await h.settle()
        #expect(h.command.status.reason == .located)
        #expect(h.conversation.phase == .waiting)
    }

    /// Which of the talk shortcut's two paths sees ⌃⌥K's K first.
    enum ShortcutOrder: String, CaseIterable, CustomTestStringConvertible {
        /// The input observer sees K before the hot key fires.
        case observerFirst
        /// The hot key fires before the input observer sees K.
        case hotKeyFirst
        var testDescription: String { rawValue }
    }

    @Test("⌃⌥K during hands-free: ⌃ and ⌥ going down are not typing, push to talk wins and keeps its transcript",
          arguments: ShortcutOrder.allCases)
    func controlOptionKTakesOverFromHandsFree(_ order: ShortcutOrder) async {
        let exemption = TalkShortcutExemption()
        exemption.setShortcut(controlOptionK)
        let filter: EventTapInputSource.KeyFilter = exemption.matches
        let h = HandsFreeHarness(exemption: exemption)
        await listening(h)
        let other: pid_t = 999

        h.session.input.key(.flagsChanged, keyCode: 0x3B, flags: leftControlDown, filter: filter, to: other)
        h.session.input.key(.flagsChanged, keyCode: 0x3A, flags: controlOptionDown, filter: filter, to: other)
        #expect(h.session.gate.state.typingRevision == 0, "⌃⌥ alone is not typing yet")
        await h.settle()
        #expect(h.conversation.phase == .listening)
        switch order {
        case .observerFirst:
            h.session.input.key(.keyDown, keyCode: 0x28, flags: controlOptionDown, filter: filter, to: other)
            #expect(h.pushToTalk.press(.shortcut))
        case .hotKeyFirst:
            #expect(h.pushToTalk.press(.shortcut))
            h.session.input.key(.keyDown, keyCode: 0x28, flags: controlOptionDown, filter: filter, to: other)
        }
        await h.settle()
        #expect(h.conversation.phase == .off)
        #expect(h.conversation.lastEnd == .pushToTalk, "the panel says push to talk, not typing")
        #expect(h.pushToTalk.phase == .listening(.shortcut))

        h.handle.events(.partial("show me the search field"))
        h.session.input.key(.keyUp, keyCode: 0x28, flags: controlOptionDown, filter: filter, to: other)
        h.session.input.key(.flagsChanged, keyCode: 0x3A, flags: leftControlDown, filter: filter, to: other)
        h.session.input.key(.flagsChanged, keyCode: 0x3B, flags: [], filter: filter, to: other)
        #expect(h.session.gate.state.typingRevision == 0, "the shortcut's ⌃⌥ never counted")
        h.pushToTalk.release(.shortcut)
        h.handle.events(.final("show me the search field"))
        await h.settle()
        #expect(h.command.status.reason == .located)
        #expect(h.command.highlight?.label == "Search")
        #expect(h.session.controller.notice == nil)
        #expect(h.conversation.lastEnd == .pushToTalk)
        h.clock.advance(by: 60_000_000_000)
        await h.settle()
        #expect(h.conversation.phase == .off, "push to talk never restarts hands-free")
    }

    @Test("Fn, then F5 during hands-free: Fn going down and let go is not typing, push to talk wins")
    func fnThenFunctionKeyTakesOverFromHandsFree() async {
        let exemption = TalkShortcutExemption()
        #expect(functionKey.isValid)
        exemption.setShortcut(functionKey)
        let filter: EventTapInputSource.KeyFilter = exemption.matches
        let h = HandsFreeHarness(exemption: exemption)
        await listening(h)
        let other: pid_t = 999

        h.session.input.key(.flagsChanged, keyCode: 0x3F, flags: .maskSecondaryFn, filter: filter, to: other)
        #expect(h.session.gate.state.typingRevision == 0, "Fn alone is not typing yet")
        await h.settle()
        #expect(h.conversation.phase == .listening)
        h.session.input.key(.keyDown, keyCode: 0x60, flags: .maskSecondaryFn, filter: filter, to: other)
        #expect(h.pushToTalk.press(.shortcut))
        await h.settle()
        #expect(h.conversation.phase == .off)
        #expect(h.conversation.lastEnd == .pushToTalk, "the panel says push to talk, not typing")

        h.handle.events(.partial("show me the search field"))
        h.session.input.key(.keyUp, keyCode: 0x60, flags: .maskSecondaryFn, filter: filter, to: other)
        h.session.input.key(.flagsChanged, keyCode: 0x3F, flags: [], filter: filter, to: other)
        #expect(h.session.gate.state.typingRevision == 0, "the shortcut's Fn never counted")
        h.pushToTalk.release(.shortcut)
        h.handle.events(.final("show me the search field"))
        await h.settle()
        #expect(h.command.status.reason == .located)
        #expect(h.session.controller.notice == nil)
        #expect(h.conversation.lastEnd == .pushToTalk)
    }

    /// How Fn is used without the talk shortcut's key.
    enum LoneFn: String, CaseIterable, CustomTestStringConvertible {
        /// F5 is the shortcut; Fn is let go without it.
        case letGo
        /// F5 is the shortcut; another key follows Fn instead.
        case anotherKey
        /// ⌃⌥K is the shortcut: Fn is an ordinary key.
        case notAFunctionKeyShortcut
        var testDescription: String { rawValue }
    }

    @Test("Fn without the talk shortcut's key is typing and ends hands-free", arguments: LoneFn.allCases)
    func loneFnStopsHandsFree(_ use: LoneFn) async {
        let exemption = TalkShortcutExemption()
        exemption.setShortcut(use == .notAFunctionKeyShortcut ? controlOptionK : functionKey)
        let filter: EventTapInputSource.KeyFilter = exemption.matches
        let h = HandsFreeHarness(exemption: exemption)
        await listening(h)
        let handle = h.handle
        handle.events(.partial("show me the search field"))
        h.session.input.key(.flagsChanged, keyCode: 0x3F, flags: .maskSecondaryFn, filter: filter, to: 999)
        #expect(h.session.gate.state.typingRevision == (use == .notAFunctionKeyShortcut ? 1 : 0))
        switch use {
        case .letGo: h.session.input.key(.flagsChanged, keyCode: 0x3F, flags: [], filter: filter, to: 999)
        case .anotherKey: h.session.input.key(.keyDown, keyCode: 0x7B, flags: .maskSecondaryFn, filter: filter, to: 999) // Left Arrow
        case .notAFunctionKeyShortcut: break
        }
        #expect(h.session.gate.state.typingRevision == 1)
        #expect(await eventuallyTrue { h.conversation.phase == .off })
        #expect(handle.closed)
        handle.events(.final("show me the search field"))
        await h.settle()
        await expectDiscarded(h)
    }

    /// Where a modifier held since before hands-free started is let go.
    enum ReleaseTarget: String, CaseIterable, CustomTestStringConvertible {
        case otherApplication
        case swoopPanel
        var testDescription: String { rawValue }
        var processID: pid_t { self == .swoopPanel ? SessionHarness.ownPID : 999 }
    }

    @Test("A modifier held down elsewhere before an explicit start is not typing when let go after the microphone opens",
          arguments: ReleaseTarget.allCases)
    func modifierHeldBeforeTheStart(_ target: ReleaseTarget) async {
        let exemption = TalkShortcutExemption()
        exemption.setShortcut(controlOptionK)
        let filter: EventTapInputSource.KeyFilter = exemption.matches
        let h = HandsFreeHarness(exemption: exemption)
        #expect(await h.session.start())
        await h.settle()
        h.session.input.key(.flagsChanged, keyCode: 0x3A, flags: leftOptionDown, filter: filter, to: 999)
        #expect(h.conversation.start())
        await h.settle()
        #expect(h.conversation.phase == .listening)
        h.session.input.key(.flagsChanged, keyCode: 0x3A, flags: [], filter: filter, to: target.processID)
        #expect(h.session.gate.state.typingRevision == 0)
        await h.settle()
        #expect(h.conversation.phase == .listening)
        h.handle.events(.final("show me the search field"))
        await h.settle()
        #expect(h.command.status.reason == .located, "the turn's transcript stands")

        // A modifier pressed during hands-free still counts when let go alone.
        h.session.input.key(.flagsChanged, keyCode: 0x3A, flags: leftOptionDown, filter: filter, to: 999)
        h.session.input.key(.flagsChanged, keyCode: 0x3A, flags: [], filter: filter, to: target.processID)
        #expect(h.session.gate.state.typingRevision == 1)
        #expect(await eventuallyTrue { h.conversation.phase == .off })
        #expect(h.conversation.lastEnd == .typed)
    }

    @Test("An explicit restart forgets a key held since before it (a modifier, or Fn for a function-key shortcut); typing still ends it",
          arguments: [false, true])
    func restartForgetsHeldModifier(fn: Bool) async {
        let exemption = TalkShortcutExemption()
        exemption.setShortcut(fn ? functionKey : controlOptionK)
        let filter: EventTapInputSource.KeyFilter = exemption.matches
        let h = HandsFreeHarness(exemption: exemption)
        await listening(h)
        h.session.input.key(.keyDown, keyCode: 0x00, to: 999)
        #expect(await eventuallyTrue { h.conversation.phase == .off })
        #expect(h.conversation.lastEnd == .typed)
        await h.settle()

        // Held down while hands-free is off; let go after the user starts it again.
        if fn {
            h.session.input.key(.flagsChanged, keyCode: 0x3F, flags: .maskSecondaryFn, filter: filter, to: 999)
        } else {
            h.session.input.key(.flagsChanged, keyCode: 0x3B, flags: leftControlDown, filter: filter, to: 999)
        }
        h.session.controller.syncConversation(h.conversation, choosingTarget: false, responseID: 99)
        #expect(h.conversation.start())
        await h.settle()
        #expect(h.conversation.phase == .listening)
        let revision = h.session.gate.state.typingRevision
        h.session.input.key(.flagsChanged, keyCode: fn ? 0x3F : 0x3B, flags: [], filter: filter, to: 999)
        #expect(h.session.gate.state.typingRevision == revision, "let go after the restart: not typing")
        await h.settle()
        #expect(h.conversation.phase == .listening)

        // Ordinary typing after the restart still ends it.
        h.session.input.key(.keyDown, keyCode: 0x00, to: 999)
        #expect(await eventuallyTrue { h.conversation.phase == .off })
        #expect(h.conversation.lastEnd == .typed)
    }

    @Test("A modifier tapped on its own while hands-free listens is typing: no blanket modifier exemption")
    func loneModifierStopsHandsFree() async {
        let exemption = TalkShortcutExemption()
        exemption.setShortcut(controlOptionK)
        let filter: EventTapInputSource.KeyFilter = exemption.matches
        let h = HandsFreeHarness(exemption: exemption)
        await listening(h)
        let handle = h.handle
        handle.events(.partial("show me the search field"))
        h.session.input.key(.flagsChanged, keyCode: 0x3A, flags: leftOptionDown, filter: filter, to: 999)
        h.session.input.key(.flagsChanged, keyCode: 0x3A, flags: [], filter: filter, to: 999)
        #expect(h.session.gate.state.typingRevision == 1)
        #expect(await eventuallyTrue { h.conversation.phase == .off })
        #expect(handle.closed)
        handle.events(.final("show me the search field"))
        await h.settle()
        await expectDiscarded(h)
    }

    @Test("Push to talk keeps its transcript while the user types, also after taking over from hands-free",
          arguments: [false, true])
    func pushToTalkIgnoresTyping(fromHandsFree: Bool) async {
        let h = HandsFreeHarness()
        if fromHandsFree {
            await listening(h)
        } else {
            #expect(await h.session.start())
            await h.settle()
        }
        #expect(h.pushToTalk.press(.holdButton))
        await h.settle()
        if fromHandsFree { #expect(h.conversation.lastEnd == .pushToTalk) }
        h.handle.events(.partial("show me the search field"))
        h.session.input.key(.keyDown, keyCode: 0x00, to: 999)
        await h.settle()
        #expect(h.pushToTalk.phase == .listening(.holdButton))
        h.pushToTalk.release(.holdButton)
        h.handle.events(.final("show me the search field"))
        await h.settle()
        #expect(h.command.status.reason == .located)
        #expect(h.command.highlight?.label == "Search")
        #expect(h.session.controller.notice == nil)
    }

    @Test("Without Input Monitoring the session says typing elsewhere can't stop hands-free; Stop still does")
    func typingUnobservedWithoutInputMonitoring() async {
        let h = HandsFreeHarness(takeover: false)
        #expect(await h.session.start())
        await h.settle()
        #expect(!h.session.controller.typingStopsHandsFree)
        #expect(h.conversation.start(), "hands-free stays an explicit choice")
        await h.settle()
        #expect(h.conversation.phase == .listening)
        h.conversation.stop(.user)
        await h.settle()
        #expect(h.handle.closed)
        #expect(h.command.status.state == .ready)
    }

    // MARK: Correction

    private static let goal = "Put Ontario in the search field."

    /// A model goal in Act under text consent, its first step waiting for approval.
    private func goalAwaitingApproval(_ steps: [ScriptedProvider.Step]) async throws -> (SessionRemoteFixture, HandsFreeHarness) {
        let remote = SessionRemoteFixture(steps: steps)
        await remote.ready()
        let h = HandsFreeHarness(connections: remote.connections)
        // As SessionModel wires it: the engine's audio cancel cancels push to talk.
        let pushToTalk = h.pushToTalk
        h.session.controller.onCancelAudio = { pushToTalk.cancel(.interrupted) }
        #expect(await h.session.start())
        await h.session.act()
        h.session.controller.setModelFirst(true)
        await h.session.submit(Self.goal)
        let prompt = try #require(h.session.controller.consentPrompt)
        await h.session.controller.allowRemoteAndSend(prompt, allowingImages: false, reviewingText: false)
        await h.settle()
        try #require(h.command.approval != nil)
        return (remote, h)
    }

    @Test("Correct ends hands-free: rejecting the approval never reopens the microphone, so speech never becomes the correction")
    func correctStopsHandsFree() async throws {
        let (remote, h) = try await goalAwaitingApproval([.respond(sessionProposal("focus", element: "e1"))])
        #expect(h.conversation.start())
        await h.settle()
        #expect(h.conversation.phase == .awaitingApproval)
        #expect(h.engine.handles.isEmpty)

        h.session.controller.beginCorrection()
        await h.settle()
        #expect(h.command.approval == nil, "the approval was declined")
        #expect(h.command.correction != nil)
        #expect(h.conversation.phase == .off)
        #expect(h.session.controller.blocksConversation, "hands-free waits while a correction is armed")
        for _ in 0..<5 {
            h.clock.advance(by: h.conversation.configuration.turnGapNanoseconds)
            await h.settle()
        }
        #expect(h.engine.handles.isEmpty, "the microphone never reopened")

        // Starting hands-free again while armed never opens the microphone either.
        #expect(h.conversation.start())
        for _ in 0..<5 {
            h.clock.advance(by: h.conversation.configuration.turnGapNanoseconds)
            await h.settle()
        }
        #expect(h.conversation.phase == .waiting)
        #expect(h.engine.handles.isEmpty)
        #expect(h.command.status.state != .listening)

        h.session.controller.cancelCorrection()
        await h.settle()
        #expect(h.conversation.phase == .off, "Cancel Correction ends hands-free; it never restarts by itself")
        h.clock.advance(by: 60_000_000_000)
        await h.settle()
        #expect(h.engine.handles.isEmpty)
        #expect(await remote.bodies.count == 1, "nothing was sent")
        #expect(h.session.accessibility.performed.isEmpty)
    }

    enum PressPhase: String, CaseIterable, CustomTestStringConvertible {
        case recording, finalizing
        var testDescription: String { rawValue }
    }

    @Test("Cancel Correction while a held press records or finalizes stops capture and listening; its late transcript is discarded",
          arguments: PressPhase.allCases)
    func cancelCorrectionDiscardsPress(_ phase: PressPhase) async throws {
        let (remote, h) = try await goalAwaitingApproval([.respond(sessionProposal("focus", element: "e1"))])
        h.session.controller.beginCorrection()
        await h.settle()
        try #require(h.command.correction != nil)

        #expect(h.pushToTalk.press(.holdButton))
        await h.settle()
        let handle = h.handle
        #expect(h.command.status.state == .listening)
        handle.events(.partial("Use Quebec"))
        if phase == .finalizing {
            h.pushToTalk.release(.holdButton)
            await h.settle()
            #expect(h.pushToTalk.phase == .finalizing(.holdButton))
            #expect(h.command.status.state == .listening, "the engine waits for the final transcript")
        }

        h.session.controller.cancelCorrection()
        #expect(h.pushToTalk.phase == .idle, "capture is cancelled at once")
        #expect(handle.closed)
        #expect(h.command.status.state != .listening, "the engine stopped listening")
        #expect(h.command.correction == nil)
        handle.events(.final("Use Quebec."))
        if phase == .recording { h.pushToTalk.release(.holdButton) }
        await h.settle()
        #expect(h.session.controller.notice == "Correction cancelled. Nothing more was done.")
        #expect(h.session.controller.lastRequest == Self.goal, "the spoken correction was never submitted")
        #expect(await remote.bodies.count == 1, "nothing was sent")
        #expect(h.command.approval == nil)
        #expect(h.session.accessibility.performed.isEmpty)
    }

    // MARK: Show Swoop pressed in another app

    /// F13 has no modifier, so no modifier press reaches the event tap first.
    private static let f13 = Int64(TalkShortcut.Key.f13)

    /// Starts hands-free, with or without input observation, until its first turn listens.
    private func handsFreeListening(monitored: Bool) async -> HandsFreeHarness {
        let h = HandsFreeHarness(takeover: monitored)
        #expect(await h.session.start())
        await h.settle()
        #expect(h.session.controller.typingStopsHandsFree == monitored)
        #expect(h.conversation.start())
        await h.settle()
        #expect(h.conversation.phase == .listening)
        return h
    }

    @Test("Show Swoop pressed in another app ends a listening turn at once, also without Input Monitoring",
          arguments: [true, false])
    func showSwoopEndsListening(monitored: Bool) async {
        let h = await handsFreeListening(monitored: monitored)
        let handle = h.handle
        handle.events(.partial("show me the search field"))
        // The window server delivers the shortcut to Swoop: the tap exempts it.
        h.session.input.key(.keyDown, keyCode: Self.f13, to: SessionHarness.ownPID)
        await h.settle()
        #expect(h.conversation.phase == .listening, "the event tap alone misses it")
        h.session.controller.showSwoopPressed(.otherApplication)
        #expect(h.conversation.phase == .off, "before Swoop activates")
        #expect(h.conversation.lastEnd == .typed)
        #expect(handle.closed, "the microphone closed")
        handle.events(.final("show me the search field"))
        await h.settle()
        await expectDiscarded(h)
    }

    @Test("A transcript that reaches the session after Show Swoop was pressed elsewhere is discarded, also without Input Monitoring",
          arguments: [true, false])
    func showSwoopDiscardsLateTranscript(monitored: Bool) async {
        let h = await handsFreeListening(monitored: monitored)
        h.handle.events(.final("show me the search field"))
        #expect(h.conversation.phase == .waiting, "the turn ended; its transcript is still on its way")
        h.session.controller.showSwoopPressed(.otherApplication)
        #expect(h.conversation.phase == .off)
        await h.settle()
        #expect(h.session.controller.notice?.contains("You typed while hands-free was on") == true)
        await expectDiscarded(h)
    }

    @Test("Show Swoop pressed in Swoop's own window keeps hands-free listening")
    func showSwoopInOwnWindowKeepsListening() async {
        let h = await handsFreeListening(monitored: true)
        let typing = h.session.gate.state.typingRevision
        h.session.input.key(.keyDown, keyCode: Self.f13, to: SessionHarness.ownPID)
        h.session.controller.showSwoopPressed(.swoop)
        await h.settle()
        #expect(h.conversation.phase == .listening)
        #expect(h.session.gate.state.typingRevision == typing)
        h.handle.events(.final("show me the search field"))
        await h.settle()
        #expect(h.command.highlight?.label == "Search")
    }

    @Test("Show Swoop pressed elsewhere keeps push to talk's transcript, as typing does")
    func showSwoopKeepsPushToTalk() async {
        let h = HandsFreeHarness()
        #expect(await h.session.start())
        await h.settle()
        #expect(h.pushToTalk.press(.holdButton))
        await h.settle()
        h.handle.events(.partial("show me the search field"))
        h.session.controller.showSwoopPressed(.otherApplication)
        await h.settle()
        #expect(h.pushToTalk.phase == .listening(.holdButton))
        h.pushToTalk.release(.holdButton)
        h.handle.events(.final("show me the search field"))
        await h.settle()
        #expect(h.command.highlight?.label == "Search")
        #expect(h.session.controller.notice == nil)
    }

    @Test("Show Swoop pressed in another app withdraws an Act approval and ends hands-free waiting on it; nothing is done")
    func showSwoopWithdrawsApproval() async throws {
        let (remote, h) = try await goalAwaitingApproval([.respond(sessionProposal("focus", element: "e1"))])
        #expect(h.conversation.start())
        await h.settle()
        #expect(h.conversation.phase == .awaitingApproval)
        let approval = try #require(h.command.approval)
        h.session.input.key(.keyDown, keyCode: Self.f13, to: SessionHarness.ownPID)
        await h.settle()
        #expect(h.command.approval != nil, "the tap exempts it")
        h.session.controller.showSwoopPressed(.otherApplication)
        #expect(h.command.approval == nil, "withdrawn before Swoop shows its panel")
        #expect(h.conversation.phase == .off)
        #expect(h.conversation.lastEnd == .typed)
        // A late click on the old card does nothing.
        await h.session.controller.approve(approval)
        for _ in 0..<3 {
            h.clock.advance(by: h.conversation.configuration.turnGapNanoseconds)
            await h.settle()
        }
        #expect(h.session.accessibility.performed.isEmpty)
        #expect(await remote.bodies.count == 1, "nothing more was sent")
        #expect(h.engine.handles.isEmpty, "the microphone never opened")
    }
}
