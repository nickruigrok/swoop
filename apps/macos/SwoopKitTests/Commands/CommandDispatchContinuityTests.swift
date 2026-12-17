import Foundation
import Testing
@testable import SwoopKit

/// ABI v4: a native dispatch that is outstanding when the session stops,
/// restarts, changes mode or changes provider stays outstanding in the core
/// until it is reported. The bridge must always report it, never perform it
/// twice, never leave new work blocked, and surface `effectUncertain` from
/// whichever decision says the effect may have happened.
///
/// Each test holds the dispatch deterministically: `beforePerform` holds it
/// before the gate check (it will be refused: not performed), `afterPerform`
/// holds it after the native call (it was performed: submitted).
@Suite("Command dispatch continuity")
@MainActor
struct CommandDispatchContinuityTests {
    private func restart(_ h: CommandHarness) async -> Bool {
        await h.session.start(target: h.scene.descriptor, geometry: h.scene.geometry, capabilities: CommandHarness.capabilities)
    }

    @Test("Stop after the native call: reported late as uncertain; restart is not blocked and nothing replays")
    func stopAfterNativeCall() async throws {
        let h = try CommandHarness()
        await h.startActing()
        let held = Latch()
        h.accessibility.afterPerform = { await held.wait() }
        h.session.submit("focus search")
        #expect(await eventually { held.reached })
        #expect(h.mutations == [.setFocused])

        h.session.stop()
        #expect(!h.session.status.isActive)
        #expect(h.session.status.effectUncertain, "ENDED carries UNCERTAIN_EFFECT while the dispatch is outstanding")
        held.release()
        await h.session.settle()
        #expect(h.session.status.effectUncertain, "the late SUBMITTED report says so again")

        h.accessibility.afterPerform = nil
        #expect(await restart(h))
        #expect(h.session.status.effectUncertain, "kept across the restart until the user moves on")
        h.session.setMode(.act)
        await h.submit("scroll down")
        #expect(h.session.status.engineError == nil)
        #expect(h.session.status.reason == .verified)
        #expect(!h.session.status.effectUncertain)
        #expect(h.mutations == [.setFocused, .increment], "the held focus was never performed again")
        #expect(h.accessibility.performs == 2)
    }

    @Test("Stop and restart before the gate: the new request waits for the report; the old step is refused")
    func restartWhileOutstanding() async throws {
        let h = try CommandHarness()
        await h.startActing()
        let held = Latch()
        h.accessibility.beforePerform = { await held.wait() }
        h.session.submit("focus search")
        #expect(await eventually { held.reached })

        h.session.stop()
        #expect(h.session.status.effectUncertain)
        #expect(await restart(h))
        h.session.setMode(.act)
        #expect(h.session.status.mode == .act)
        // The core refuses requests until the old dispatch is reported: the
        // session waits instead of failing, and nothing happens meanwhile.
        h.session.submit("scroll down")
        try await Task.sleep(for: .milliseconds(20))
        #expect(h.session.status.engineError == nil)
        #expect(h.mutations.isEmpty)

        held.release()
        await h.session.settle()
        #expect(h.session.status.engineError == nil)
        #expect(h.session.status.reason == .verified)
        #expect(h.mutations == [.increment], "the old focus was refused at the gate, the new scroll ran once")
        #expect(h.accessibility.performs == 2)
        #expect(!h.session.status.effectUncertain, "a NOT_PERFORMED report and a new request leave nothing uncertain")
    }

    @Test("Restart over a running session while a dispatch is held after the native call")
    func restartOverSessionAfterNativeCall() async throws {
        let h = try CommandHarness()
        await h.startActing()
        let held = Latch()
        h.accessibility.afterPerform = { await held.wait() }
        h.session.submit("focus search")
        #expect(await eventually { held.reached })

        // A new window is picked: start stops the old session itself.
        #expect(await restart(h))
        #expect(h.session.status.effectUncertain)
        held.release()
        await h.session.settle()
        #expect(h.session.status.effectUncertain)
        #expect(h.session.status.isActive)

        h.accessibility.afterPerform = nil
        await h.submit("show me the search field")
        #expect(h.session.status.reason == .located)
        #expect(!h.session.status.effectUncertain)
        #expect(h.mutations == [.setFocused])
        #expect(h.accessibility.performs == 1)
    }

    @Test("Mode change after the native call: uncertain, reported, then new work runs")
    func modeChangeAfterNativeCall() async throws {
        let h = try CommandHarness()
        await h.startActing()
        let held = Latch()
        h.accessibility.afterPerform = { await held.wait() }
        h.session.submit("focus search")
        #expect(await eventually { held.reached })

        h.session.setMode(.guide)
        #expect(h.session.status.mode == .guide)
        #expect(h.session.status.reason == .modeChanged)
        #expect(h.session.status.effectUncertain)
        held.release()
        await h.session.settle()
        #expect(h.session.status.effectUncertain)
        #expect(!h.session.status.canResume)

        h.accessibility.afterPerform = nil
        await h.submit("show me the search field")
        #expect(h.session.status.engineError == nil)
        #expect(h.session.status.reason == .located)
        #expect(!h.session.status.effectUncertain)
        #expect(h.mutations == [.setFocused])
        #expect(h.accessibility.performs == 1)
    }

    @Test("Mode change before the gate: the step is refused and reported; Act works again")
    func modeChangeBeforeGate() async throws {
        let h = try CommandHarness()
        await h.startActing()
        let held = Latch()
        h.accessibility.beforePerform = { await held.wait() }
        h.session.submit("focus search")
        #expect(await eventually { held.reached })

        h.session.setMode(.guide)
        #expect(h.session.status.effectUncertain)
        h.session.setMode(.act)
        held.release()
        await h.session.settle()
        #expect(h.mutations.isEmpty)

        await h.submit("scroll down")
        #expect(h.session.status.reason == .verified)
        #expect(h.mutations == [.increment])
        #expect(!h.session.status.effectUncertain)
    }

    @Test("Provider change before the gate: uncertain, refused, reported; nothing blocked")
    func providerChangeBeforeGate() async throws {
        let assistant = HookedAssistant(provider: ScriptedProvider(steps: [.respond(ScriptedRemote.proposal("done"))]))
        let h = try CommandHarness(assistant: assistant)
        await h.startActing()
        await h.session.selectModel(ScriptedRemote.connection, ScriptedRemote.selection(), signedIn: true)
        let held = Latch()
        h.accessibility.beforePerform = { await held.wait() }
        h.session.submit("focus search")
        #expect(await eventually { held.reached })

        let other = ModelSelection(connectionID: ScriptedRemote.connection.id, modelID: ModelID("other-model")!,
                                   capabilities: ScriptedRemote.selection().capabilities)
        await h.session.selectModel(ScriptedRemote.connection, other, signedIn: true)
        #expect(h.session.status.reason == .providerChanged)
        #expect(h.session.status.mode == .guide)
        #expect(h.session.status.effectUncertain)
        held.release()
        await h.session.settle()
        #expect(h.mutations.isEmpty)
        #expect(h.accessibility.performs == 1)

        h.session.setMode(.act)
        await h.submit("scroll down")
        #expect(h.session.status.engineError == nil)
        #expect(h.session.status.reason == .verified)
        #expect(h.mutations == [.increment])
    }

    @Test("Provider change after the native call keeps the effect uncertain through the late report")
    func providerChangeAfterNativeCall() async throws {
        let assistant = HookedAssistant(provider: ScriptedProvider(steps: [.respond(ScriptedRemote.proposal("done"))]))
        let h = try CommandHarness(assistant: assistant)
        await h.startActing()
        await h.session.selectModel(ScriptedRemote.connection, ScriptedRemote.selection(), signedIn: true)
        let held = Latch()
        h.accessibility.afterPerform = { await held.wait() }
        h.session.submit("focus search")
        #expect(await eventually { held.reached })

        await h.session.selectModel(nil, nil, signedIn: false)
        #expect(h.session.status.effectUncertain)
        held.release()
        await h.session.settle()
        #expect(h.session.status.effectUncertain)
        #expect(h.mutations == [.setFocused])

        h.accessibility.afterPerform = nil
        await h.submit("show me the search field")
        #expect(h.session.status.reason == .located)
        #expect(!h.session.status.effectUncertain)
        #expect(h.accessibility.performs == 1)
    }

    @Test("Resume waits for the outstanding report instead of failing")
    func resumeWaitsForReport() async throws {
        let h = try CommandHarness()
        await h.startActing()
        let held = Latch()
        h.accessibility.beforePerform = { await held.wait() }
        h.session.submit("focus search")
        #expect(await eventually { held.reached })
        h.session.escape()
        #expect(h.session.status.state == .interrupted)
        #expect(h.session.status.effectUncertain)
        #expect(!h.session.status.canResume)
        held.release()
        await h.session.settle()
        // NOT_PERFORMED: the engine says nothing happened and resume is allowed.
        #expect(h.session.status.canResume)
        #expect(!h.session.status.effectUncertain)
        h.accessibility.beforePerform = nil
        h.session.resume()
        await h.session.settle()
        #expect(h.session.status.engineError == nil)
        #expect(h.session.status.reason == .verified)
        #expect(h.mutations == [.setFocused])
    }
}
