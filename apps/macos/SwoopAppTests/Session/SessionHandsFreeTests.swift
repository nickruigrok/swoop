import Combine
import Foundation
import Testing
@testable import SwoopKit

// Hands-free conversation over the real command engine, wired the way
// SessionModel wires it: push-to-talk phases and outcomes go to the session
// controller, and the session's readiness goes back to the conversation. No
// microphone, recognizer, permission or speech output.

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
    let session = SessionHarness()
    let engine = ScriptedSpeechEngine()
    let clock = ManualClock()
    let pushToTalk: PushToTalkController
    let conversation: VoiceConversationController
    private var previous: PushToTalkPhase = .idle
    private var serial: UInt64 = 0
    private var lastStatus: CommandStatus?
    /// Outcomes with the press they belong to, delivered in `settle` as the panel's task would.
    private var outcomes: [(VoiceOutcome, UInt64)] = []
    private var subscriptions: Set<AnyCancellable> = []

    init() {
        pushToTalk = PushToTalkController(engine: engine, scheduler: clock)
        conversation = VoiceConversationController(pushToTalk: pushToTalk, scheduler: clock)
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
}
