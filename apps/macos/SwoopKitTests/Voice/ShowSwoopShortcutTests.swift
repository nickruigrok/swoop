import Foundation
import Testing
@testable import SwoopKit

/// The optional app-wide Show Swoop shortcut: one action per press, never
/// Escape or voice, and never the same combination as the talk shortcut.
@MainActor
@Suite("Show Swoop shortcut")
struct ShowSwoopShortcutTests {
    let registrar = FakeHotKeyRegistrar()
    let show = TalkShortcut(keyCode: TalkShortcut.Key.s, modifiers: [.control, .option, .command])
    let talk = TalkShortcut(keyCode: TalkShortcut.Key.space, modifiers: [.control, .option, .command])

    /// A Show Swoop service activated as the app does, counting presses.
    func showService(_ shortcut: TalkShortcut? = nil) -> (TalkShortcutService, () -> Int) {
        let service = TalkShortcutService(registrar: registrar, store: MemoryTalkShortcutStore(shortcut))
        var presses = 0
        service.activate(onPress: { presses += 1 })
        return (service, { presses })
    }

    @Test func offByDefaultAndRegistersNothing() {
        let (service, presses) = showService()
        #expect(service.status == .unassigned)
        #expect(registrar.attempts.isEmpty)
        #expect(presses() == 0)
    }

    @Test func runsOncePerPressAndIgnoresRepeatsAndRelease() throws {
        let (service, presses) = showService()
        try service.setShortcut(show)
        #expect(service.status == .active(show))
        let registration = try #require(registrar.active)
        registration.send(.released)
        registration.send(.pressed)
        registration.send(.pressed)
        registration.send(.pressed)
        #expect(presses() == 1, "key repeats are one press")
        registration.send(.released)
        registration.send(.pressed)
        #expect(presses() == 2)
        registration.send(.interrupted)
        #expect(presses() == 2)
        #expect(registrar.activeCancelKey == nil, "never takes Escape, even while held")
        #expect(registrar.liveShortcuts == [show])
    }

    @Test func recordingPausesItAndRestoresIt() throws {
        let (service, presses) = showService(show)
        let first = try #require(registrar.active)
        service.beginRecording()
        #expect(service.isRecording)
        #expect(service.status == .inactive(show))
        #expect(registrar.liveShortcuts.isEmpty)
        first.send(.pressed)
        #expect(presses() == 0, "a press while recording records instead")
        service.endRecording()
        #expect(!service.isRecording)
        try #require(registrar.active).send(.pressed)
        #expect(presses() == 1)
    }

    @Test func conflictIsReportedAndRetriedOnlyOnRequest() throws {
        registrar.failure = .alreadyTaken
        let (service, presses) = showService(show)
        #expect(service.status == .unavailable(show, .alreadyTaken))
        #expect(registrar.attempts.count == 1, "no retry loop")
        registrar.failure = nil
        #expect(registrar.attempts.count == 1, "retried only on request")
        service.activate()
        #expect(service.status == .active(show))
        try #require(registrar.active).send(.pressed)
        #expect(presses() == 1, "the retry keeps the action")
    }

    @Test func shutdownUnregistersAndIgnoresLateEvents() throws {
        let (service, presses) = showService(show)
        let registration = try #require(registrar.active)
        registration.send(.pressed)
        service.deactivate()
        #expect(registrar.liveShortcuts.isEmpty)
        #expect(service.status == .inactive(show))
        registration.send(.released)
        registration.send(.pressed)
        #expect(presses() == 1)
    }

    @Test func eitherShortcutRejectsTheOthersCombination() throws {
        let talkStore = MemoryTalkShortcutStore(talk)
        let talkService = TalkShortcutService(registrar: registrar, store: talkStore)
        let showStore = MemoryTalkShortcutStore()
        let showService = TalkShortcutService(registrar: registrar, store: showStore)

        #expect(throws: TalkShortcutRejection.usedBySwoop) { try showService.setShortcut(talk, distinctFrom: talkService) }
        #expect(showStore.saves == 0)
        #expect(showService.status == .unassigned)
        try showService.setShortcut(show, distinctFrom: talkService)
        #expect(showStore.stored == show)

        #expect(throws: TalkShortcutRejection.usedBySwoop) { try talkService.setShortcut(show, distinctFrom: showService) }
        #expect(talkStore.stored == talk, "the talk shortcut is unchanged")
        #expect(throws: TalkShortcutRejection.needsTwoModifiers) {
            try talkService.setShortcut(TalkShortcut(keyCode: TalkShortcut.Key.s, modifiers: [.command]), distinctFrom: showService)
        }
        try talkService.setShortcut(nil, distinctFrom: showService)
        #expect(talkStore.stored == nil, "clearing is always allowed")
        try talkService.setShortcut(talk, distinctFrom: showService)
        #expect(talkStore.stored == talk)
        #expect(TalkShortcutRejection.usedBySwoop.message == "Swoop already uses this shortcut. Choose another.")
    }

    @Test func independentOfPushToTalk() async throws {
        let engine = FakeSpeechEngine()
        let controller = PushToTalkController(engine: engine, scheduler: ManualVoiceScheduler())
        let log = OutcomeLog(controller)
        let talkService = TalkShortcutService(registrar: registrar, store: MemoryTalkShortcutStore(talk))
        controller.bind(to: talkService)
        let (showService, presses) = showService(show)
        let showRegistration = try #require(registrar.active)
        #expect(registrar.liveShortcuts == [show], "app-wide while voice is off")

        showRegistration.send(.pressed)
        showRegistration.send(.released)
        #expect(presses() == 1)
        #expect(controller.phase == .idle, "never starts listening")
        #expect(engine.handles.isEmpty)

        // A session owns voice: both are registered and each keeps its own role.
        talkService.activate()
        #expect(Set(registrar.liveShortcuts) == [show, talk])
        let talkRegistration = try #require(registrar.registrations.last { $0.isRegistered && $0.shortcut == talk })
        talkRegistration.send(.pressed)
        #expect(controller.phase == .listening(.shortcut))
        await controller.startTask?.value
        #expect(registrar.activeCancelKey?.shortcut == talk.cancelCombination, "Escape still cancels a talk hold")
        showRegistration.send(.pressed)
        #expect(presses() == 2)
        #expect(controller.phase == .listening(.shortcut), "showing Swoop leaves the recording alone")
        talkRegistration.send(.released)
        #expect(controller.phase == .finalizing(.shortcut))

        // Recording either shortcut pauses both, as the Settings recorder does.
        for service in [showService, talkService] { service.beginRecording() }
        #expect(registrar.liveShortcuts.isEmpty)
        for service in [showService, talkService] { service.endRecording() }
        #expect(Set(registrar.liveShortcuts) == [show, talk])

        // The session ends: only the talk shortcut goes away.
        talkService.deactivate()
        #expect(registrar.liveShortcuts == [show])
        controller.cancel()
        #expect(log.transcripts.isEmpty)
    }

    @Test func persistsSeparatelyFromTheTalkShortcut() throws {
        let suite = "dev.ruigrok.swoop.tests.shortcuts.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let talkStore = UserDefaultsTalkShortcutStore(defaults: defaults)
        let showStore = UserDefaultsTalkShortcutStore(defaults: defaults, key: UserDefaultsTalkShortcutStore.showSwoopKey)
        #expect(UserDefaultsTalkShortcutStore.showSwoopKey != UserDefaultsTalkShortcutStore.defaultKey)
        talkStore.save(talk)
        #expect(showStore.load() == nil, "off until chosen")
        showStore.save(show)
        #expect(UserDefaultsTalkShortcutStore(defaults: defaults, key: UserDefaultsTalkShortcutStore.showSwoopKey).load() == show)
        #expect(talkStore.load() == talk)
        showStore.save(nil)
        #expect(showStore.load() == nil)
        #expect(talkStore.load() == talk)
    }
}
