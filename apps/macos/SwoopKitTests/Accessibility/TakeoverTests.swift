import Foundation
import os
import Testing
@testable import SwoopKit

@Suite("Dispatch gate")
struct DispatchGateTests {
    @Test("Dispatch needs the acting phase, the exact generation and reliable input observation")
    func permits() {
        let gate = DispatchGate()
        #expect(gate.refusal(forGeneration: 0) == .inputObservationUnavailable)
        gate.setInputObservationReliable(true)
        #expect(gate.refusal(forGeneration: 0) == .notArmed)
        #expect(gate.arm(generation: 3, phase: .awaitingApproval))
        #expect(gate.refusal(forGeneration: 3) == .notArmed, "never while awaiting approval")
        #expect(gate.arm(generation: 3, phase: .acting))
        #expect(gate.refusal(forGeneration: 3) == nil)
        #expect(gate.refusal(forGeneration: 2) == .cancelled)
        #expect(gate.refusal(forGeneration: 4) == .cancelled)
    }

    @Test("A cancelled generation never acts again; only a strictly newer one can be armed")
    func cancellation() {
        let gate = DispatchGate()
        gate.setInputObservationReliable(true)
        gate.arm(generation: 5, phase: .acting)
        #expect(gate.cancel(.requested) == 5)
        #expect(gate.cancel(.requested) == nil, "reported once")
        #expect(gate.refusal(forGeneration: 5) == .cancelled)
        #expect(!gate.arm(generation: 5, phase: .acting))
        #expect(!gate.arm(generation: 4, phase: .acting))
        #expect(gate.arm(generation: 6, phase: .acting))
        #expect(gate.refusal(forGeneration: 6) == nil)
    }

    @Test("Losing input observation cancels active work and blocks dispatch")
    func reliability() {
        let gate = DispatchGate()
        gate.setInputObservationReliable(true)
        gate.arm(generation: 1, phase: .acting)
        #expect(gate.setInputObservationReliable(false) == 1)
        #expect(gate.state.cancellation == .observationLost)
        gate.setInputObservationReliable(true)
        #expect(gate.refusal(forGeneration: 1) == .cancelled)
        gate.arm(generation: 2, phase: .acting)
        gate.setInputObservationReliable(false)
        gate.setInputObservationReliable(true)
        #expect(gate.refusal(forGeneration: 2) == .cancelled)

        let idle = DispatchGate()
        idle.setInputObservationReliable(true)
        #expect(idle.setInputObservationReliable(false) == nil, "nothing to cancel while idle")
    }

    @Test("Ending refuses every later arm")
    func end() {
        let gate = DispatchGate()
        gate.setInputObservationReliable(true)
        gate.end()
        #expect(!gate.arm(generation: 10, phase: .acting))
        #expect(gate.refusal(forGeneration: 0) == .cancelled)
    }

    @Test("A focus hand-back is watched without an armed generation: input other than pointer travel takes it over")
    func handBackWatch() throws {
        func input(_ kind: ObservedInputKind) -> ObservedInput {
            ObservedInput(kind: kind, destination: .otherApplication, provenance: .physical, isRelease: false, uptimeNanoseconds: 1)
        }
        let gate = DispatchGate()
        #expect(gate.beginHandBack() == nil, "never without reliable observation")
        gate.setInputObservationReliable(true)
        // Interrupted earlier (Resume): the cancelled generation does not hide input from the watch.
        gate.arm(generation: 2, phase: .acting)
        gate.cancel(.userInput)

        let watch = try #require(gate.beginHandBack())
        _ = gate.handleInput(input(.pointerMove), isExempt: false, now: { 2 })
        _ = gate.handleInput(input(.pointerButton), isExempt: true, now: { 2 })
        #expect(gate.handBackIsClear(watch), "pointer travel and exempt input don't count")
        _ = gate.handleInput(input(.pointerButton), isExempt: false, now: { 2 })
        #expect(!gate.handBackIsClear(watch))
        #expect(!gate.endHandBack(watch))
        #expect(!gate.endHandBack(watch), "ended once")

        let clear = try #require(gate.beginHandBack())
        #expect(gate.endHandBack(clear))

        let lost = try #require(gate.beginHandBack())
        gate.setInputObservationReliable(false)
        #expect(!gate.endHandBack(lost), "lost observation takes it over")

        gate.setInputObservationReliable(true)
        let replaced = try #require(gate.beginHandBack())
        let newer = try #require(gate.beginHandBack())
        #expect(!gate.endHandBack(replaced), "a newer hand-back replaces it")
        gate.end()
        #expect(!gate.endHandBack(newer))
        #expect(gate.beginHandBack() == nil)
    }
}

@Suite("Takeover monitor")
struct TakeoverMonitorTests {
    private let target: pid_t = 4242
    private let own: pid_t = 1

    private func raw(_ kind: ObservedInputKind, release: Bool = false, to pid: pid_t, from source: pid_t = 0, hid: Bool = true, at time: UInt64 = 1) -> RawInputEvent {
        RawInputEvent(kind: kind, isRelease: release, targetProcessID: pid, sourceProcessID: source, isFromHIDSystem: hid, uptimeNanoseconds: time)
    }

    private func collect(_ monitor: TakeoverMonitor, count: Int) async -> [TakeoverSignal] {
        var signals: [TakeoverSignal] = []
        for await signal in monitor.signals {
            signals.append(signal)
            if signals.count == count { break }
        }
        return signals
    }

    @Test("Classification: destination by target process, provenance by HID origin")
    func classify() {
        let c = { (r: RawInputEvent) in TakeoverMonitor.classify(r, ownProcessID: 1, targetProcessID: 4242) }
        #expect(c(raw(.key, to: 4242)).destination == .target)
        #expect(c(raw(.key, to: 1)).destination == .swoopPanel)
        #expect(c(raw(.key, to: 77)).destination == .otherApplication)
        #expect(c(raw(.pointerMove, to: 0)).destination == .unknown)
        #expect(c(raw(.key, to: 4242)).provenance == .physical)
        #expect(c(raw(.key, to: 4242, from: 1, hid: false)).provenance == .selfGenerated)
        #expect(c(raw(.key, to: 4242, from: 99, hid: false)).provenance == .unknown)
    }

    @Test("Act is unavailable when observation cannot start; nothing is retried or prompted")
    func unavailable() {
        for status in [InputObservationStatus.permissionRequired, .unsupported, .temporarilyUnavailable] {
            let gate = DispatchGate()
            let source = FakeAXInputSource(status: status)
            let monitor = TakeoverMonitor(source: source, gate: gate, ownProcessID: own)
            #expect(!monitor.start(targetProcessID: target))
            #expect(source.startCount == 0)
            #expect(!monitor.isReliable)
            #expect(monitor.status == status)
            #expect(gate.refusal(forGeneration: 0) == .inputObservationUnavailable)
        }
        let gate = DispatchGate()
        let failing = TakeoverMonitor(source: FakeAXInputSource(startResult: false), gate: gate, ownProcessID: own)
        #expect(!failing.start(targetProcessID: target))
        #expect(failing.status == .temporarilyUnavailable)
    }

    @Test("Physical input while acting cancels the generation synchronously, before any signal is consumed")
    func immediate() async {
        let gate = DispatchGate()
        let source = FakeAXInputSource()
        let monitor = TakeoverMonitor(source: source, gate: gate, ownProcessID: own)
        #expect(monitor.start(targetProcessID: target))
        gate.arm(generation: 9, phase: .acting)
        #expect(gate.refusal(forGeneration: 9) == nil)

        source.send(raw(.pointerMove, to: 0))
        #expect(gate.refusal(forGeneration: 9) == .cancelled, "inhibited on the observer's thread")
        #expect(gate.state.cancellation == .userInput)

        let signals = await collect(monitor, count: 2)
        #expect(signals.first == .cancelled(generation: 9, reason: .userInput))
        #expect(signals.last == .input(ObservedInput(kind: .pointerMove, destination: .unknown, provenance: .physical, isRelease: false, uptimeNanoseconds: 1), generation: 9))
    }

    @Test("Every kind cancels while acting when aimed at the target, another app or an unknown destination, or of unknown origin")
    func everythingCancels() {
        let cases: [RawInputEvent] = [
            raw(.key, to: target), raw(.scroll, to: 77), raw(.pointerButton, to: target),
            raw(.pointerMove, to: 0), raw(.key, release: true, to: target),
            raw(.key, to: target, from: 99, hid: false), raw(.pointerMove, to: 0, from: 99, hid: false),
        ]
        for event in cases {
            let gate = DispatchGate()
            let source = FakeAXInputSource()
            let monitor = TakeoverMonitor(source: source, gate: gate, ownProcessID: own)
            monitor.start(targetProcessID: target)
            gate.arm(generation: 1, phase: .acting)
            source.send(event)
            #expect(gate.refusal(forGeneration: 1) == .cancelled, "\(event)")
        }
    }

    @Test("Swoop's own panel, self-posted events and caller exemptions do not cancel")
    func exemptions() {
        let gate = DispatchGate()
        let source = FakeAXInputSource()
        let monitor = TakeoverMonitor(source: source, gate: gate, ownProcessID: own, exemption: { $0.kind == .key && $0.isRelease && $0.destination == .target })
        monitor.start(targetProcessID: target)
        gate.arm(generation: 1, phase: .acting)
        source.send(raw(.pointerButton, to: own))
        source.send(raw(.key, to: own))
        source.send(raw(.key, to: target, from: own, hid: false))
        source.send(raw(.key, release: true, to: target))
        #expect(gate.refusal(forGeneration: 1) == nil)
        source.send(raw(.key, release: true, to: 77))
        #expect(gate.refusal(forGeneration: 1) == .cancelled)
    }

    @Test("A panel click reaches the core during approval without cancelling it. Idle typing sends only a notice.")
    func approvalAndIdle() async {
        let gate = DispatchGate()
        let source = FakeAXInputSource()
        var monitor: TakeoverMonitor? = TakeoverMonitor(source: source, gate: gate, ownProcessID: own)
        let stream = monitor!.signals
        monitor!.start(targetProcessID: target)

        source.send(raw(.key, to: target, at: 1))
        gate.arm(generation: 2, phase: .awaitingApproval)
        source.send(raw(.pointerButton, to: own, at: 2))
        #expect(gate.state.cancellation == nil)
        #expect(gate.state.phase == .awaitingApproval)

        // Teardown cancels the approval, so the stream ends with that cancellation.
        monitor = nil  // finishes the stream, so a missing signal fails instead of hanging
        var signals: [TakeoverSignal] = []
        for await signal in stream { signals.append(signal) }
        #expect(Array(signals.dropLast()) == [.typing, .input(ObservedInput(kind: .pointerButton, destination: .swoopPanel, provenance: .physical, isRelease: false, uptimeNanoseconds: 2), generation: 2)])
        #expect(signals.last == .cancelled(generation: 2, reason: .observationLost))
    }

    @Test("Idle: a non-exempt key press is counted and noticed, nothing is cancelled or forwarded; exempt keys and pointer input are not typing")
    func idleTyping() async {
        let gate = DispatchGate()
        let source = FakeAXInputSource()
        var monitor: TakeoverMonitor? = TakeoverMonitor(source: source, gate: gate, ownProcessID: own,
                                                         exemption: { $0.kind == .key && $0.isRelease })
        let stream = monitor!.signals
        monitor!.start(targetProcessID: target)
        #expect(gate.state.phase == .idle)

        // Not typing: Swoop's panel, Swoop's own events, caller-exempt releases, pointer input.
        source.send(raw(.key, to: own, at: 1))
        source.send(raw(.key, to: target, from: own, hid: false, at: 2))
        source.send(raw(.key, release: true, to: 77, at: 3))
        source.send(raw(.pointerButton, to: 77, at: 4))
        source.send(raw(.scroll, to: target, at: 5))
        source.send(raw(.pointerMove, to: 0, at: 6))
        #expect(gate.state.typingRevision == 0)

        // Typing in the target, another app, an unknown destination or from an unknown origin.
        source.send(raw(.key, to: target, at: 7))
        source.send(raw(.key, to: 77, at: 8))
        source.send(raw(.key, to: 0, at: 9))
        source.send(raw(.key, to: target, from: 99, hid: false, at: 10))
        #expect(gate.state.typingRevision == 4)
        #expect(gate.state.cancellation == nil)
        #expect(gate.arm(generation: 1, phase: .acting), "idle typing never cancels a later task")

        // While a task is active the key cancels it and is forwarded instead; no typing notice.
        source.send(raw(.key, to: 77, at: 11))
        #expect(gate.state.cancellation == .userInput)
        #expect(gate.state.typingRevision == 5, "counted in every phase")

        monitor = nil
        var signals: [TakeoverSignal] = []
        for await signal in stream { signals.append(signal) }
        let typing = signals.filter { $0 == .typing }.count
        #expect(typing == 4)
        #expect(!signals.contains { if case .input(let i, _) = $0 { i.uptimeNanoseconds < 11 } else { false } }, "nothing forwarded while idle")
        #expect(signals.contains(.cancelled(generation: 1, reason: .userInput)))
    }

    @Test("Idle: a scroll toward the target is noticed, coalesced and never forwarded; the panel and other apps are not")
    func idleScroll() async {
        let gate = DispatchGate()
        let source = FakeAXInputSource()
        var monitor: TakeoverMonitor? = TakeoverMonitor(source: source, gate: gate, ownProcessID: own)
        let stream = monitor!.signals
        monitor!.start(targetProcessID: target)
        let step = TakeoverMonitor.scrollNoticeNanoseconds

        source.send(raw(.scroll, to: own, at: 1))                            // Swoop's panel
        source.send(raw(.scroll, to: 77, at: 2))                             // another application
        source.send(raw(.scroll, to: target, from: own, hid: false, at: 3))  // Swoop's own
        source.send(raw(.scroll, to: target, at: 10))                        // noticed
        source.send(raw(.scroll, to: target, at: 10 + step / 2))             // coalesced
        source.send(raw(.scroll, to: 0, at: 10 + step))                      // unknown destination: noticed
        source.send(raw(.pointerButton, to: target, at: 20 + 3 * step))      // not a scroll
        #expect(gate.state.cancellation == nil && gate.state.typingRevision == 0)

        monitor = nil
        var signals: [TakeoverSignal] = []
        for await signal in stream { signals.append(signal) }
        #expect(signals.filter { $0 == .scrolled }.count == 2)
        #expect(!signals.contains { if case .input = $0 { true } else { false } }, "nothing forwarded while idle")
    }

    @Test("A modifier press is typing unless the talk shortcut's own key follows; it still cancels acting work at once")
    func modifierPresses() async {
        func key(release: Bool = false, modifier: Bool = false, matched: Bool = false, to pid: pid_t = 77, at time: UInt64) -> RawInputEvent {
            RawInputEvent(kind: .key, isRelease: release, targetProcessID: pid, sourceProcessID: 0, isFromHIDSystem: true,
                          uptimeNanoseconds: time, matchesKeyFilter: matched, isModifierPress: modifier)
        }
        let gate = DispatchGate()
        let source = FakeAXInputSource()
        // As the app's exemption: releases and the registered shortcut's press.
        var monitor: TakeoverMonitor? = TakeoverMonitor(source: source, gate: gate, ownProcessID: own,
                                                         exemption: { $0.kind == .key && ($0.isRelease || $0.matchesKeyFilter) })
        let stream = monitor!.signals
        monitor!.start(targetProcessID: target)

        // ⌥ then the shortcut's key: push to talk, never typing.
        source.send(key(modifier: true, at: 1))
        #expect(gate.state.typingRevision == 0, "held until the next key event")
        source.send(key(matched: true, at: 2))
        source.send(key(release: true, at: 3))
        source.send(key(release: true, at: 4))
        #expect(gate.state.typingRevision == 0)

        // ⌥ tapped alone: typing once it is let go.
        source.send(key(modifier: true, at: 5))
        source.send(key(release: true, at: 6))
        #expect(gate.state.typingRevision == 1)

        // ⌥ then another key: typing once, not twice.
        source.send(key(modifier: true, at: 7))
        source.send(key(at: 8))
        #expect(gate.state.typingRevision == 2)

        // Two modifiers held for a shortcut that is not registered: the plain key counts.
        source.send(key(modifier: true, at: 9))
        source.send(key(modifier: true, at: 10))
        source.send(key(at: 11))
        #expect(gate.state.typingRevision == 3)

        // A modifier aimed at Swoop's own panel is not typing elsewhere.
        source.send(key(modifier: true, to: own, at: 12))
        source.send(key(release: true, to: own, at: 13))
        #expect(gate.state.typingRevision == 3)
        #expect(gate.state.cancellation == nil, "idle input never cancels")

        // Acting: the modifier press cancels at once, before its key event is known.
        #expect(gate.arm(generation: 1, phase: .acting))
        source.send(key(modifier: true, to: target, at: 14))
        #expect(gate.state.cancellation == .userInput)
        #expect(gate.refusal(forGeneration: 1) == .cancelled)
        source.send(key(matched: true, to: target, at: 15))
        #expect(gate.state.typingRevision == 3, "the shortcut's key consumed it")

        monitor = nil
        var signals: [TakeoverSignal] = []
        for await signal in stream { signals.append(signal) }
        #expect(signals.filter { $0 == .typing }.count == 3, "one notice per counted key, none for the shortcut")
        #expect(signals.contains(.cancelled(generation: 1, reason: .userInput)))
    }

    @Test("An explicit hands-free start forgets a held modifier press and nothing else")
    func explicitStartForgetsHeldModifier() {
        let gate = DispatchGate()
        func key(release: Bool = false, modifier: Bool = false) -> ObservedInput {
            ObservedInput(kind: .key, destination: .otherApplication, provenance: .physical, isRelease: release,
                          uptimeNanoseconds: 1, isModifierPress: modifier)
        }
        func handle(_ input: ObservedInput, exempt: Bool = false) -> Bool {
            gate.handleInput(input, isExempt: exempt, now: { 1 }).typed
        }
        #expect(handle(key()))
        #expect(!handle(key(modifier: true)), "held before the start")
        let takeovers = gate.state.takeoverRevision
        #expect(gate.typingRevisionForExplicitStart() == 1, "the count itself is unchanged")
        #expect(gate.state.takeoverRevision == takeovers)
        #expect(gate.state.cancellation == nil)
        #expect(!handle(key(release: true), exempt: true), "let go after the start: not typing")
        // Keys pressed after the start count as before.
        #expect(!handle(key(modifier: true)))
        #expect(handle(key(release: true), exempt: true), "held during hands-free, let go alone: typing")
        #expect(handle(key()))
        #expect(gate.typingRevisionForExplicitStart() == 3)
    }

    @Test("Pointer moves are coalesced when forwarded, other kinds never are")
    func coalescing() async {
        let gate = DispatchGate()
        let source = FakeAXInputSource()
        let monitor = TakeoverMonitor(source: source, gate: gate, ownProcessID: own)
        monitor.start(targetProcessID: target)
        gate.arm(generation: 1, phase: .awaitingApproval)
        source.send(raw(.pointerMove, to: own, at: 1_000))
        source.send(raw(.pointerMove, to: own, at: 2_000))
        source.send(raw(.pointerMove, to: own, at: 3_000))
        source.send(raw(.key, to: own, at: 4_000))
        source.send(raw(.pointerMove, to: own, at: 5_000))
        let signals = await collect(monitor, count: 3)
        #expect(signals.map { signal -> UInt64 in if case .input(let i, _) = signal { i.uptimeNanoseconds } else { 0 } } == [1_000, 4_000, 5_000])
    }

    @Test("Losing observation cancels active work, reports it and never resumes silently")
    func lost() async {
        let gate = DispatchGate()
        let source = FakeAXInputSource()
        let monitor = TakeoverMonitor(source: source, gate: gate, ownProcessID: own)
        monitor.start(targetProcessID: target)
        gate.arm(generation: 4, phase: .acting)
        source.loseReliability()
        #expect(!monitor.isReliable)
        #expect(gate.refusal(forGeneration: 4) == .cancelled)
        #expect(!gate.arm(generation: 4, phase: .acting))
        gate.arm(generation: 5, phase: .acting)
        #expect(gate.refusal(forGeneration: 5) == .inputObservationUnavailable)
        #expect(await collect(monitor, count: 1) == [.cancelled(generation: 4, reason: .observationLost)])
        #expect(source.stopCount == 1)
    }

    @Test("Stopping the monitor cancels active work")
    func stop() {
        let gate = DispatchGate()
        let source = FakeAXInputSource()
        let monitor = TakeoverMonitor(source: source, gate: gate, ownProcessID: own)
        monitor.start(targetProcessID: target)
        gate.arm(generation: 1, phase: .acting)
        monitor.stop()
        #expect(gate.state.cancellation == .observationLost)
        source.send(raw(.key, to: target))
        #expect(source.stopCount == 1)
    }

    @Test("The system event tap never starts inside unit tests")
    func systemTapDisabledInTests() {
        let source = EventTapInputSource(environment: [:])
        #expect(source.status() == .temporarilyUnavailable)
        #expect(!source.start(InputEventHandlers(event: { _ in }, reliabilityLost: {})))
        #expect(EventTapInputSource.isUnitTestProcess(environment: ["XCTestConfigurationFilePath": "/x"]))
    }
}

// MARK: - Regressions (review findings)

extension DispatchGateTests {
    @Test("Disarming a newer generation permanently invalidates the older authorization")
    func disarmSupersedes() {
        let gate = DispatchGate()
        gate.setInputObservationReliable(true)
        #expect(gate.arm(generation: 5, phase: .acting))
        #expect(gate.refusal(forGeneration: 5) == nil)

        gate.disarm(generation: 6)
        #expect(gate.state.generation == 6)
        #expect(gate.state.phase == .idle)
        #expect(gate.refusal(forGeneration: 5) == .cancelled, "the old generation can no longer dispatch")
        #expect(!gate.arm(generation: 5, phase: .acting), "and can never be re-armed")
        #expect(!gate.arm(generation: 5, phase: .awaitingApproval))
        #expect(gate.refusal(forGeneration: 5) == .cancelled)

        gate.disarm(generation: 4)
        #expect(gate.state.generation == 6, "an older disarm is ignored")
        #expect(gate.arm(generation: 6, phase: .acting), "the newer generation was not cancelled")
        #expect(gate.refusal(forGeneration: 6) == nil)
        gate.disarm(generation: 5)
        #expect(gate.refusal(forGeneration: 6) == nil, "a stale disarm does not touch the current generation")
    }

    @Test("Ended gates ignore disarm and report the cancellation for any generation")
    func endedCancellation() {
        let gate = DispatchGate()
        gate.setInputObservationReliable(true)
        gate.arm(generation: 2, phase: .acting)
        #expect(gate.cancellation(forGeneration: 2) == nil)
        gate.end()
        gate.disarm(generation: 9)
        #expect(gate.state.generation == 2)
        #expect(gate.cancellation(forGeneration: 2) == .sessionEnded)
        #expect(gate.cancellation(forGeneration: 9) == .sessionEnded)
    }
}

extension TakeoverMonitorTests {
    /// Signals nobody reads: the buffer keeps only the newest 64.
    private func flood(_ source: FakeAXInputSource, count: Int) {
        for index in 0..<count {
            source.send(raw(.key, to: own, at: UInt64(index + 1)))
        }
    }

    @Test("Awaiting approval: the gate itself cancels on non-pointer input even when signals are never read or were dropped")
    func approvalInterruptionWithoutConsumer() {
        let gate = DispatchGate()
        let source = FakeAXInputSource()
        let monitor = TakeoverMonitor(source: source, gate: gate, ownProcessID: own)
        #expect(monitor.start(targetProcessID: target))
        #expect(gate.arm(generation: 2, phase: .awaitingApproval))

        flood(source, count: 500)  // panel typing: exempt, overflows the unread stream
        source.send(raw(.pointerMove, to: target, at: 600))
        source.send(raw(.pointerMove, to: 77, at: 601))
        source.send(raw(.pointerMove, to: 0, at: 602))
        #expect(gate.state.cancellation == nil, "pointer travel is allowed while dispatch is suspended (core rule)")
        #expect(gate.state.phase == .awaitingApproval)

        source.send(raw(.pointerButton, to: 77, at: 700))
        #expect(gate.state.cancellation == .userInput, "input to another app interrupts the approval natively")
        #expect(gate.cancellation(forGeneration: 2) == .userInput)
        #expect(!gate.arm(generation: 2, phase: .acting), "an approval interrupted natively can never act")
        #expect(gate.refusal(forGeneration: 2) == .cancelled)

        for kind in [ObservedInputKind.key, .scroll, .pointerButton] {
            let gate = DispatchGate()
            let source = FakeAXInputSource()
            let monitor = TakeoverMonitor(source: source, gate: gate, ownProcessID: own)
            monitor.start(targetProcessID: target)
            gate.arm(generation: 1, phase: .awaitingApproval)
            source.send(raw(kind, to: target))
            #expect(gate.refusal(forGeneration: 1) == .cancelled, "\(kind)")
        }
    }

    @Test("Approval clicks on Swoop's panel are exempt natively and in the core; unknown destinations still cancel")
    func panelApproval() async {
        let gate = DispatchGate()
        let source = FakeAXInputSource()
        let monitor = TakeoverMonitor(source: source, gate: gate, ownProcessID: own)
        monitor.start(targetProcessID: target)
        gate.arm(generation: 3, phase: .awaitingApproval)
        source.send(raw(.pointerMove, to: own, at: 1))
        source.send(raw(.pointerButton, to: own, at: 2))
        source.send(raw(.pointerButton, release: true, to: own, at: 3))
        #expect(gate.state.cancellation == nil)
        #expect(gate.arm(generation: 3, phase: .acting), "approval proceeds")
        let signals = await collect(monitor, count: 3)
        #expect(signals.allSatisfy { if case .input(let i, _) = $0 { i.destination == .swoopPanel } else { false } })

        // A click whose target the window server did not annotate still yields to the user.
        let unknownGate = DispatchGate()
        let unknownSource = FakeAXInputSource()
        let unknown = TakeoverMonitor(source: unknownSource, gate: unknownGate, ownProcessID: own)
        unknown.start(targetProcessID: target)
        unknownGate.arm(generation: 1, phase: .awaitingApproval)
        unknownSource.send(raw(.pointerButton, to: 0))
        #expect(unknownGate.refusal(forGeneration: 1) == .cancelled)
        #expect(EventTapInputSource.tapLocation == .cgAnnotatedSessionEventTap, "the tap sees target annotations")
    }

    @Test("Caller-exempted input and allowed approval travel are not forwarded; the input that cancels is always forwarded, even within the coalescing window")
    func forwarding() async {
        let gate = DispatchGate()
        let source = FakeAXInputSource()
        var monitor: TakeoverMonitor? = TakeoverMonitor(source: source, gate: gate, ownProcessID: own,
                                                         exemption: { $0.kind == .key && $0.isRelease && $0.destination == .target })
        let stream = monitor!.signals
        monitor!.start(targetProcessID: target)
        gate.arm(generation: 1, phase: .awaitingApproval)
        source.send(raw(.key, release: true, to: target, at: 1_000))   // exempt: neither cancels nor forwarded
        source.send(raw(.pointerMove, to: target, at: 2_000))           // allowed: decided here, not forwarded
        #expect(gate.state.cancellation == nil)
        gate.arm(generation: 1, phase: .acting)                         // Approve: same generation, now acting
        source.send(raw(.pointerMove, to: target, at: 3_000))           // 1 µs later: cancels, must be forwarded
        #expect(gate.state.cancellation == .userInput)
        gate.arm(generation: 2, phase: .acting)
        source.send(raw(.pointerMove, to: target, at: 4_000))           // 1 µs after a forwarded move: cancels, forwarded
        #expect(gate.state.cancellation == .userInput)

        monitor = nil  // finishes the stream, so a missing signal fails instead of hanging
        var signals: [TakeoverSignal] = []
        for await signal in stream { signals.append(signal) }
        let move = { (t: UInt64, g: UInt64) in TakeoverSignal.input(ObservedInput(kind: .pointerMove, destination: .target, provenance: .physical, isRelease: false, uptimeNanoseconds: t), generation: g) }
        #expect(signals == [.cancelled(generation: 1, reason: .userInput), move(3_000, 1),
                            .cancelled(generation: 2, reason: .userInput), move(4_000, 2)])
    }

    @Test("Every forwarded input carries the gate generation it arrived in, read with the cancellation decision")
    func forwardedGeneration() async {
        let gate = DispatchGate()
        let source = FakeAXInputSource()
        var monitor: TakeoverMonitor? = TakeoverMonitor(source: source, gate: gate, ownProcessID: own)
        let stream = monitor!.signals
        monitor!.start(targetProcessID: target)
        gate.arm(generation: 4, phase: .awaitingApproval)
        source.send(raw(.pointerMove, to: target, at: 1_000))           // allowed for 4: not forwarded
        source.send(raw(.pointerMove, to: own, at: 1_500))              // panel: forwarded for 4, allowed
        source.send(raw(.pointerButton, to: target, at: 2_000))         // cancels 4
        source.send(raw(.pointerButton, to: target, at: 3_000))         // 4 is idle now: not forwarded
        gate.disarm(generation: 5)
        gate.arm(generation: 6, phase: .acting)
        source.send(raw(.pointerButton, to: own, at: 4_000))            // panel: forwarded for 6, allowed
        source.send(raw(.key, to: target, at: 5_000))                   // cancels 6

        monitor = nil  // finishes the stream, so a missing signal fails instead of hanging
        var signals: [TakeoverSignal] = []
        for await signal in stream { signals.append(signal) }
        let input = { (kind: ObservedInputKind, destination: ObservedInputDestination, t: UInt64, generation: UInt64) in
            TakeoverSignal.input(ObservedInput(kind: kind, destination: destination, provenance: .physical, isRelease: false,
                                               uptimeNanoseconds: t), generation: generation)
        }
        #expect(signals == [
            input(.pointerMove, .swoopPanel, 1_500, 4),
            .cancelled(generation: 4, reason: .userInput), input(.pointerButton, .target, 2_000, 4),
            input(.pointerButton, .swoopPanel, 4_000, 6),
            .cancelled(generation: 6, reason: .userInput), input(.key, .target, 5_000, 6),
        ])
    }

    @Test("Takeover latency is measured from the event's own timestamp to gate inhibition")
    func latency() {
        let gate = DispatchGate()
        let source = FakeAXInputSource()
        let monitor = TakeoverMonitor(source: source, gate: gate, ownProcessID: own, clock: { 10_000 })
        monitor.start(targetProcessID: target)
        gate.arm(generation: 1, phase: .acting)
        source.send(RawInputEvent(kind: .key, targetProcessID: target, sourceProcessID: 0, isFromHIDSystem: true,
                                  uptimeNanoseconds: 9_000, eventUptimeNanoseconds: 4_000))
        let inhibition = gate.state.inhibition
        #expect(inhibition == DispatchGate.Inhibition(eventUptimeNanoseconds: 4_000, observedUptimeNanoseconds: 9_000, inhibitedUptimeNanoseconds: 10_000))
        #expect(inhibition?.latencyNanoseconds == 6_000)
        #expect(TakeoverMonitor.classify(RawInputEvent(kind: .key, targetProcessID: target, sourceProcessID: 0, isFromHIDSystem: true,
                                                       uptimeNanoseconds: 9, eventUptimeNanoseconds: 7),
                                         ownProcessID: own, targetProcessID: target).eventUptimeNanoseconds == 7)
        gate.arm(generation: 2, phase: .acting)
        #expect(gate.state.inhibition == nil, "a newer generation starts clean")
    }

    @Test("Event timestamps convert from either nanoseconds or mach ticks, never into the future")
    func eventTimestamps() {
        let arm64 = (numer: UInt64(125), denom: UInt64(3))
        let now: UInt64 = 1_000_000_000
        #expect(EventTimestamp.uptimeNanoseconds(23_000_000, now: now, timebase: arm64) == 958_333_333, "ticks")
        #expect(EventTimestamp.uptimeNanoseconds(999_000_000, now: now, timebase: arm64) == 999_000_000, "already nanoseconds")
        #expect(EventTimestamp.uptimeNanoseconds(0, now: now, timebase: arm64) == nil)
        #expect(EventTimestamp.uptimeNanoseconds(2_000_000_000, now: now, timebase: (1, 1)) == nil)
    }

    @Test("Loss reported while starting wins: start fails and never marks observation reliable")
    func lossDuringStart() {
        let gate = DispatchGate()
        let source = FakeAXInputSource()
        source.onStart = { handlers in handlers.reliabilityLost() }
        let monitor = TakeoverMonitor(source: source, gate: gate, ownProcessID: own)
        #expect(!monitor.start(targetProcessID: target))
        #expect(!monitor.isReliable)
        #expect(!gate.state.isInputObservationReliable)
        gate.arm(generation: 1, phase: .acting)
        #expect(gate.refusal(forGeneration: 1) == .inputObservationUnavailable)
        #expect(source.stopCount >= 1, "the started source is torn down")

        source.onStart = nil
        #expect(monitor.start(targetProcessID: target), "an explicit new start may succeed")
        #expect(monitor.isReliable)
    }

    @Test("Callbacks from an earlier start are ignored after stop and restart")
    func staleCallbacks() {
        let gate = DispatchGate()
        let source = FakeAXInputSource()
        let captured = OSAllocatedUnfairLock<InputEventHandlers?>(initialState: nil)
        source.onStart = { handlers in captured.withLock { $0 = handlers } }
        let monitor = TakeoverMonitor(source: source, gate: gate, ownProcessID: own)
        monitor.start(targetProcessID: target)
        let old = captured.withLock { $0 }!
        monitor.stop()
        #expect(monitor.start(targetProcessID: target))
        gate.arm(generation: 1, phase: .acting)

        old.reliabilityLost()
        #expect(monitor.isReliable, "a late loss from the old tap does not affect the new one")
        source.send(raw(.key, to: target), via: old)
        #expect(gate.refusal(forGeneration: 1) == nil, "late events from the old tap are ignored")
        source.send(raw(.key, to: target))
        #expect(gate.refusal(forGeneration: 1) == .cancelled)
    }

    @Test("Tearing down the monitor invalidates the gate it backed; a successor's gate is untouched")
    func teardown() {
        let gate = DispatchGate()
        let source = FakeAXInputSource()
        do {
            let monitor = TakeoverMonitor(source: source, gate: gate, ownProcessID: own)
            #expect(monitor.start(targetProcessID: target))
            gate.arm(generation: 1, phase: .acting)
            #expect(gate.refusal(forGeneration: 1) == nil)
        }
        #expect(!gate.state.isInputObservationReliable, "the service still holds the gate: it must not stay reliable")
        #expect(gate.state.cancellation == .observationLost)
        #expect(gate.refusal(forGeneration: 1) == .cancelled)
        #expect(source.stopCount == 1)

        let shared = DispatchGate()
        let successor = TakeoverMonitor(source: FakeAXInputSource(), gate: shared, ownProcessID: own)
        do {
            let replaced = TakeoverMonitor(source: FakeAXInputSource(), gate: shared, ownProcessID: own)
            replaced.start(targetProcessID: target)
            #expect(successor.start(targetProcessID: target))
            #expect(!replaced.isReliable, "reliability now belongs to the successor")
        }
        #expect(successor.isReliable)
        #expect(shared.state.isInputObservationReliable)
    }
}

@Test("Double Escape needs two consecutive presses within half a second and resets after a stop")
func doubleEscapeStopsOnce() {
    var gesture = DoubleEscapeGesture()
    let stops = [
        gesture.press(isEscape: true, at: 1),
        gesture.press(isEscape: false, at: 2),
        gesture.press(isEscape: true, at: 3),
        gesture.press(isEscape: true, at: 500_000_004),
        gesture.press(isEscape: true, at: 1_000_000_004),
        gesture.press(isEscape: true, at: 1_000_000_005)
    ]
    #expect(stops == [false, false, false, false, true, false])
}
