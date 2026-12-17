import AppKit
import Carbon.HIToolbox
import Foundation
import Testing
@testable import SwoopKit

@Suite("Talk shortcut")
struct TalkShortcutTests {
    typealias Key = TalkShortcut.Key

    @Test(arguments: [
        (TalkShortcut(keyCode: Key.space, modifiers: [.control, .option, .command]), nil),
        (TalkShortcut(keyCode: Key.s, modifiers: [.control, .option]), nil),
        (TalkShortcut(keyCode: Key.s, modifiers: [.option, .command, .shift]), nil),
        (TalkShortcut(keyCode: Key.f13, modifiers: []), nil),
        (TalkShortcut(keyCode: 0x60, modifiers: [.shift]), nil), // F5
        (TalkShortcut(keyCode: Key.s, modifiers: [.command]), TalkShortcutRejection.needsTwoModifiers),
        (TalkShortcut(keyCode: Key.s, modifiers: [.command, .shift]), .needsTwoModifiers),
        (TalkShortcut(keyCode: Key.a, modifiers: [.control]), .needsTwoModifiers),
        (TalkShortcut(keyCode: Key.space, modifiers: [.option]), .needsTwoModifiers),
        (TalkShortcut(keyCode: Key.space, modifiers: [.option, .shift]), .needsTwoModifiers),
        (TalkShortcut(keyCode: Key.space, modifiers: []), .needsTwoModifiers),
        (TalkShortcut(keyCode: Key.escape, modifiers: [.control, .option]), .escapeReserved),
        (TalkShortcut(keyCode: Key.escape, modifiers: [.option, .command]), .escapeReserved),
        (TalkShortcut(keyCode: 0x3A, modifiers: [.control, .option]), .modifierOnly),
        (TalkShortcut(keyCode: Key.space, modifiers: [.option, .command]), .reservedBySystem),
        (TalkShortcut(keyCode: Key.space, modifiers: [.control, .option]), .reservedBySystem),
        (TalkShortcut(keyCode: Key.q, modifiers: [.control, .command]), .reservedBySystem),
        (TalkShortcut(keyCode: Key.four, modifiers: [.control, .shift, .command]), .reservedBySystem),
    ])
    func validation(shortcut: TalkShortcut, expected: TalkShortcutRejection?) {
        #expect(shortcut.rejection == expected)
        #expect(shortcut.isValid == (expected == nil))
    }

    @Test func displayAndAccessibilityNames() {
        let shortcut = TalkShortcut(keyCode: Key.space, modifiers: [.command, .shift, .option, .control])
        #expect(shortcut.displayString == "⌃⌥⇧⌘Space")
        #expect(shortcut.accessibilityLabel == "Control Option Shift Command Space")
        #expect(TalkShortcut(keyCode: Key.f13, modifiers: []).displayString == "F13")
        #expect(TalkShortcut(keyCode: 0x0B, modifiers: [.control, .option]).displayString == "⌃⌥B")
        #expect(TalkShortcut(keyCode: 0x52, modifiers: [.control, .option]).keyName == "Key 82")
        let escape = TalkShortcut(keyCode: Key.escape, modifiers: [.control, .option])
        #expect(escape.displayString == "⌃⌥Escape", "the cancel key is named, never \"Key 53\"")
        #expect(escape.accessibilityLabel == "Control Option Escape")
        #expect(TalkShortcut(keyCode: Key.f13, modifiers: []).cancelCombination.displayString == "Escape")
    }

    @Test(arguments: [
        (TalkShortcut.Modifiers([.option, .command]), true),
        (TalkShortcut.Modifiers([.option, .shift, .command]), true),
        (TalkShortcut.Modifiers([.control, .option, .command]), false),
        (TalkShortcut.Modifiers([.control, .option]), false),
        (TalkShortcut.Modifiers(), false),
    ])
    func forceQuitIsNeverACancelKey(modifiers: TalkShortcut.Modifiers, reserved: Bool) {
        let shortcut = TalkShortcut(keyCode: 0x11, modifiers: modifiers) // T
        #expect(shortcut.cancelCombinationIsReserved == reserved)
    }

    @Test func buildsFromRecorderModifierFlags() {
        let shortcut = TalkShortcut(keyCode: Key.space, modifierFlags: [.control, .option, .capsLock, .function, .numericPad])
        #expect(shortcut == TalkShortcut(keyCode: Key.space, modifiers: [.control, .option]))
        let all = TalkShortcut(keyCode: Key.s, modifierFlags: [.command, .shift, .option, .control])
        #expect(all.modifiers == [.command, .shift, .option, .control])
    }

    @Test func codableRoundTripAndStableEncoding() throws {
        let shortcut = TalkShortcut(keyCode: Key.s, modifiers: [.control, .option])
        let data = try #require(UserDefaultsTalkShortcutStore.encode(shortcut))
        #expect(UserDefaultsTalkShortcutStore.decode(data) == shortcut)
        let json = try #require(String(data: data, encoding: .utf8))
        #expect(json.contains("\"keyCode\":1"))
        #expect(json.contains("\"modifiers\":3"))
        #expect(UserDefaultsTalkShortcutStore.encode(nil) == nil)
    }

    @Test func storedGarbageOrInvalidLoadsAsUnassigned() throws {
        #expect(UserDefaultsTalkShortcutStore.decode(nil) == nil)
        #expect(UserDefaultsTalkShortcutStore.decode(Data("not json".utf8)) == nil)
        let invalid = try #require(UserDefaultsTalkShortcutStore.encode(TalkShortcut(keyCode: Key.s, modifiers: [.command])))
        #expect(UserDefaultsTalkShortcutStore.decode(invalid) == nil)
    }

    @Test func keyCodesMatchCarbon() {
        #expect(Key.a == UInt16(kVK_ANSI_A))
        #expect(Key.s == UInt16(kVK_ANSI_S))
        #expect(Key.d == UInt16(kVK_ANSI_D))
        #expect(Key.f == UInt16(kVK_ANSI_F))
        #expect(Key.h == UInt16(kVK_ANSI_H))
        #expect(Key.m == UInt16(kVK_ANSI_M))
        #expect(Key.q == UInt16(kVK_ANSI_Q))
        #expect(Key.w == UInt16(kVK_ANSI_W))
        #expect(Key.three == UInt16(kVK_ANSI_3))
        #expect(Key.four == UInt16(kVK_ANSI_4))
        #expect(Key.space == UInt16(kVK_Space))
        #expect(Key.escape == UInt16(kVK_Escape))
        #expect(Key.f13 == UInt16(kVK_F13))
        let functionKeys = [kVK_F1, kVK_F2, kVK_F3, kVK_F4, kVK_F5, kVK_F6, kVK_F7, kVK_F8, kVK_F9, kVK_F10,
                            kVK_F11, kVK_F12, kVK_F13, kVK_F14, kVK_F15, kVK_F16, kVK_F17, kVK_F18, kVK_F19, kVK_F20]
        for (index, code) in functionKeys.enumerated() {
            #expect(Key.functionKeys[UInt16(code)] == "F\(index + 1)")
        }
        let modifiers = [kVK_Command, kVK_RightCommand, kVK_Shift, kVK_RightShift, kVK_Option, kVK_RightOption,
                         kVK_Control, kVK_RightControl, kVK_CapsLock, kVK_Function]
        #expect(Set(modifiers.map { UInt16($0) }) == Key.modifierKeys)
        let letters: [(Int, String)] = [(kVK_ANSI_B, "B"), (kVK_ANSI_Z, "Z"), (kVK_ANSI_0, "0"), (kVK_ANSI_9, "9"),
                                        (kVK_Return, "Return"), (kVK_UpArrow, "Up Arrow"), (kVK_ANSI_Grave, "`")]
        for (code, name) in letters {
            #expect(Key.names[UInt16(code)] == name)
        }
    }

    @Test func carbonModifierMapping() {
        #expect(CarbonHotKeyRegistrar.carbonModifiers([]) == 0)
        #expect(CarbonHotKeyRegistrar.carbonModifiers([.command]) == UInt32(cmdKey))
        #expect(CarbonHotKeyRegistrar.carbonModifiers([.control, .option, .shift, .command])
            == UInt32(cmdKey | optionKey | controlKey | shiftKey))
    }
}

@MainActor
@Suite("Talk shortcut service")
struct TalkShortcutServiceTests {
    let registrar = FakeHotKeyRegistrar()
    let valid = TalkShortcut(keyCode: TalkShortcut.Key.space, modifiers: [.control, .option, .command])
    let other = TalkShortcut(keyCode: TalkShortcut.Key.f13, modifiers: [])

    @Test func unassignedByDefaultAndNothingRegistered() {
        let service = TalkShortcutService(registrar: registrar, store: MemoryTalkShortcutStore())
        #expect(service.status == .unassigned)
        service.activate()
        #expect(service.status == .unassigned)
        #expect(registrar.attempts.isEmpty)
    }

    @Test func registersOnlyWhileActive() throws {
        let store = MemoryTalkShortcutStore()
        let service = TalkShortcutService(registrar: registrar, store: store)
        try service.setShortcut(valid)
        #expect(store.stored == valid)
        #expect(service.status == .inactive(valid))
        #expect(registrar.attempts.isEmpty)

        service.activate()
        #expect(service.status == .active(valid))
        #expect(registrar.active?.shortcut == valid)

        service.activate()
        #expect(registrar.attempts.count == 1, "already registered")

        service.deactivate()
        #expect(service.status == .inactive(valid))
        #expect(registrar.active == nil)
    }

    @Test func loadsSavedShortcut() {
        let service = TalkShortcutService(registrar: registrar, store: MemoryTalkShortcutStore(valid))
        #expect(service.currentShortcut == valid)
        #expect(service.status == .inactive(valid))
        #expect(registrar.attempts.isEmpty, "loading never registers")
    }

    @Test func invalidShortcutChangesNothing() throws {
        let store = MemoryTalkShortcutStore(valid)
        let service = TalkShortcutService(registrar: registrar, store: store)
        service.activate()
        #expect(throws: TalkShortcutRejection.needsTwoModifiers) {
            try service.setShortcut(TalkShortcut(keyCode: TalkShortcut.Key.s, modifiers: [.command]))
        }
        #expect(store.saves == 0)
        #expect(service.status == .active(valid))
        #expect(registrar.attempts.count == 1)
    }

    @Test func conflictIsReportedWithoutRetryLoop() throws {
        registrar.failure = .alreadyTaken
        let service = TalkShortcutService(registrar: registrar, store: MemoryTalkShortcutStore(valid))
        service.activate()
        #expect(service.status == .unavailable(valid, .alreadyTaken))
        #expect(registrar.attempts.count == 1)

        registrar.failure = nil
        try service.setShortcut(other)
        #expect(service.status == .active(other))
    }

    @Test func explicitActivateRetriesOnce() {
        registrar.failure = .failed(-1)
        let service = TalkShortcutService(registrar: registrar, store: MemoryTalkShortcutStore(valid))
        service.activate()
        #expect(registrar.attempts.count == 1)
        registrar.failure = nil
        service.activate()
        #expect(registrar.attempts.count == 2)
        #expect(service.status == .active(valid))
    }

    @Test func unassignClearsStoreAndRegistration() throws {
        let store = MemoryTalkShortcutStore(valid)
        let service = TalkShortcutService(registrar: registrar, store: store)
        service.activate()
        try service.setShortcut(nil)
        #expect(store.stored == nil)
        #expect(service.status == .unassigned)
        #expect(registrar.active == nil)
    }

    @Test func pressesAreCoalescedAndPaired() {
        let service = TalkShortcutService(registrar: registrar, store: MemoryTalkShortcutStore(valid))
        var events: [TalkShortcutEvent] = []
        service.onEvent = { events.append($0) }
        service.activate()
        let registration = registrar.active!
        registration.send(.released)
        registration.send(.pressed)
        registration.send(.pressed)
        #expect(service.isHeld)
        registration.send(.released)
        registration.send(.released)
        #expect(events == [.pressed, .released])
    }

    @Test func losingRegistrationWhileHeldInterrupts() throws {
        let service = TalkShortcutService(registrar: registrar, store: MemoryTalkShortcutStore(valid))
        var events: [TalkShortcutEvent] = []
        service.onEvent = { events.append($0) }
        service.activate()
        let old = registrar.active!
        old.send(.pressed)
        try service.setShortcut(other)
        #expect(events == [.pressed, .interrupted])
        #expect(!service.isHeld)

        old.send(.released)
        old.send(.pressed)
        #expect(events.count == 2, "stale registration events are ignored")
    }

    @Test func recordingSuspendsRegistration() throws {
        let service = TalkShortcutService(registrar: registrar, store: MemoryTalkShortcutStore(valid))
        service.activate()
        service.beginRecording()
        #expect(service.status == .inactive(valid))
        #expect(registrar.active == nil)
        try service.setShortcut(other)
        #expect(registrar.active == nil, "stays suspended until recording ends")
        service.endRecording()
        #expect(service.status == .active(other))
    }

    @Test func drivesPushToTalk() async {
        let engine = FakeSpeechEngine()
        let controller = PushToTalkController(engine: engine, scheduler: ManualVoiceScheduler())
        let log = OutcomeLog(controller)
        let service = TalkShortcutService(registrar: registrar, store: MemoryTalkShortcutStore(valid))
        controller.bind(to: service)
        service.activate()

        registrar.active!.send(.pressed)
        #expect(controller.phase == .listening(.shortcut))
        await controller.startTask?.value
        engine.lastHandle!.emit(.partial("scroll"))
        registrar.active!.send(.released)
        #expect(controller.phase == .finalizing(.shortcut))
        engine.lastHandle!.emit(.final("scroll down"))
        #expect(log.transcripts.map(\.trigger) == [.shortcut])

        registrar.active!.send(.pressed)
        await controller.startTask?.value
        service.deactivate()
        #expect(log.outcomes.last == .cancelled(.interrupted), "deactivation never submits a held press")
        #expect(controller.phase == .idle)
        #expect(engine.handles.last!.cancelCount == 1)
    }

    // MARK: Escape while the shortcut is held, from any app

    /// A service bound to a fresh controller, as the app wires it.
    func boundService(_ shortcut: TalkShortcut? = nil) -> (TalkShortcutService, PushToTalkController, FakeSpeechEngine, ManualVoiceScheduler) {
        let engine = FakeSpeechEngine()
        let scheduler = ManualVoiceScheduler()
        let controller = PushToTalkController(engine: engine, scheduler: scheduler)
        let service = TalkShortcutService(registrar: registrar, store: MemoryTalkShortcutStore(shortcut ?? valid))
        controller.bind(to: service)
        service.activate()
        return (service, controller, engine, scheduler)
    }

    @Test func cancelKeyIsRegisteredOnlyWhileHeldWithTheShortcutsModifiers() async {
        let (service, controller, _, _) = boundService()
        let log = OutcomeLog(controller)
        #expect(registrar.liveShortcuts == [valid], "nothing extra while not held")
        #expect(service.cancelKeyStatus == .inactive)

        registrar.active!.send(.pressed)
        let escape = TalkShortcut(keyCode: TalkShortcut.Key.escape, modifiers: [.control, .option, .command])
        #expect(valid.cancelCombination == escape)
        #expect(registrar.liveShortcuts == [valid, escape], "only Escape with the held modifiers; no other key")
        #expect(service.cancelKeyStatus == .active(escape))

        registrar.active!.send(.released)
        #expect(registrar.liveShortcuts == [valid], "Escape is back to the frontmost app after release")
        #expect(service.cancelKeyStatus == .inactive)
        #expect(log.outcomes == [.failed(.noSpeech)])
    }

    @Test func cancelKeyGoesAwayWithTheRegistration() async throws {
        let (service, controller, _, _) = boundService()
        let log = OutcomeLog(controller)
        registrar.active!.send(.pressed)
        await controller.startTask?.value
        let staleCancel = registrar.activeCancelKey!
        service.deactivate()
        #expect(registrar.liveShortcuts.isEmpty)
        #expect(log.outcomes == [.cancelled(.interrupted)])
        staleCancel.send(.pressed)
        #expect(log.outcomes == [.cancelled(.interrupted)], "stale cancel key events are ignored")
    }

    @Test func unboundServiceNeverTakesEscape() {
        let service = TalkShortcutService(registrar: registrar, store: MemoryTalkShortcutStore(other))
        var events: [TalkShortcutEvent] = []
        service.onEvent = { events.append($0) }
        service.activate()
        registrar.active!.send(.pressed)
        #expect(events == [.pressed])
        #expect(registrar.liveShortcuts == [other], "no recording is known to be owned, so Escape is left alone")
        #expect(service.cancelKeyStatus == .inactive)
    }

    @Test func rejectedFunctionKeyPressDuringAHoldButtonRecordingTakesNoEscape() async {
        let (service, controller, _, _) = boundService(other) // F13, so its cancel key is bare Escape
        let log = OutcomeLog(controller)
        #expect(controller.press(.holdButton))
        await controller.startTask?.value
        registrar.active!.send(.pressed)
        #expect(service.isHeld)
        #expect(registrar.liveShortcuts == [other], "bare Escape still reaches the frontmost app")
        #expect(service.cancelKeyStatus == .inactive)
        #expect(!registrar.attempts.contains(other.cancelCombination), "not even attempted")
        registrar.active!.send(.released)
        #expect(controller.phase == .listening(.holdButton), "the hold button keeps recording")
        #expect(log.outcomes.isEmpty)
    }

    @Test func refusedPressWhileVoiceIsUnavailableTakesNoEscape() {
        let (service, controller, engine, _) = boundService(other)
        engine.currentCapability = .temporarilyUnavailable(.recognizerBusy)
        registrar.active!.send(.pressed)
        #expect(controller.phase == .idle)
        #expect(registrar.liveShortcuts == [other])
        #expect(service.cancelKeyStatus == .inactive)
    }

    @Test(arguments: ["escape", "limit", "failure", "capability"])
    func cancelKeyIsReleasedWhenTheRecordingEndsBeforeKeyUp(ending: String) async {
        let (service, controller, engine, scheduler) = boundService(other)
        let log = OutcomeLog(controller)
        registrar.active!.send(.pressed)
        await controller.startTask?.value
        #expect(registrar.liveShortcuts == [other, other.cancelCombination])
        switch ending {
        case "escape": registrar.activeCancelKey!.send(.pressed)
        case "limit": scheduler.advance(by: 30_000_000_000)
        case "failure": engine.lastHandle!.emit(.failed(.audioInterrupted))
        default:
            engine.currentCapability = .temporarilyUnavailable(.noInputDevice)
            controller.refreshCapability()
        }
        #expect(log.outcomes.count == 1)
        #expect(controller.phase == .idle)
        #expect(service.isHeld, "F13 is still down")
        #expect(registrar.liveShortcuts == [other], "bare Escape is given back before key-up")
        #expect(service.cancelKeyStatus == .inactive)
        registrar.active!.send(.released)
        #expect(log.outcomes.count == 1)
        #expect(registrar.attempts.filter { $0 == other.cancelCombination }.count == 1, "never re-registered")
    }

    @Test func forceQuitCombinationIsNeverRegistered() async {
        let shortcut = TalkShortcut(keyCode: 0x11, modifiers: [.option, .command]) // ⌥⌘T
        #expect(shortcut.isValid)
        let (service, controller, _, _) = boundService(shortcut)
        registrar.active!.send(.pressed)
        await controller.startTask?.value
        #expect(controller.phase == .listening(.shortcut), "push-to-talk still works")
        #expect(!registrar.attempts.contains(shortcut.cancelCombination), "⌥⌘Escape is never attempted")
        #expect(registrar.liveShortcuts == [shortcut])
        #expect(service.cancelKeyStatus == .unavailable(shortcut.cancelCombination, .alreadyTaken))
        registrar.active!.send(.released)
        #expect(service.cancelKeyStatus == .inactive)
    }

    @Test func cancelKeyConflictFailsConservatively() async {
        registrar.cancelKeyFailure = .alreadyTaken
        let engine = FakeSpeechEngine()
        let controller = PushToTalkController(engine: engine, scheduler: ManualVoiceScheduler())
        let service = TalkShortcutService(registrar: registrar, store: MemoryTalkShortcutStore(valid))
        controller.bind(to: service)
        service.activate()
        registrar.active!.send(.pressed)
        let escape = valid.cancelCombination
        #expect(service.cancelKeyStatus == .unavailable(escape, .alreadyTaken))
        #expect(controller.phase == .listening(.shortcut), "push-to-talk still works")
        await controller.startTask?.value
        #expect(registrar.liveShortcuts == [valid], "nothing else is taken instead")
        #expect(registrar.attempts.filter { $0 == escape }.count == 1, "no retry loop")
        registrar.active!.send(.released)
        #expect(service.cancelKeyStatus == .inactive)
    }

    @Test func escapeCancelsAShortcutRecordingFromAnotherApp() async {
        let engine = FakeSpeechEngine()
        let controller = PushToTalkController(engine: engine, scheduler: ManualVoiceScheduler())
        let log = OutcomeLog(controller)
        let service = TalkShortcutService(registrar: registrar, store: MemoryTalkShortcutStore(valid))
        controller.bind(to: service)
        service.activate()

        registrar.active!.send(.pressed)
        await controller.startTask?.value
        engine.lastHandle!.emit(.partial("type delete everything"))
        registrar.activeCancelKey!.send(.pressed)
        #expect(log.outcomes == [.cancelled(.user)])
        #expect(controller.phase == .idle)
        #expect(engine.lastHandle!.cancelCount == 1, "microphone closed")
        #expect(engine.lastHandle!.finishCount == 0, "never finalized")
        #expect(engine.authorizationRequests == 0)

        registrar.active!.send(.released)
        #expect(log.outcomes.count == 1, "the later release submits nothing")
        registrar.active!.send(.pressed)
        #expect(controller.phase == .listening(.shortcut), "the next hold works")
    }

    @Test func escapeDuringAShortcutHoldNeverCancelsTheHoldButton() async {
        let (service, controller, _, _) = boundService()
        defer { withExtendedLifetime(service) {} }
        let log = OutcomeLog(controller)

        #expect(controller.press(.holdButton))
        registrar.active!.send(.pressed)
        #expect(registrar.activeCancelKey == nil, "the refused shortcut press takes no Escape")
        controller.cancel(.user, ownedBy: .shortcut)
        #expect(controller.phase == .listening(.holdButton))
        #expect(log.outcomes.isEmpty)
    }

    @Test func discardedServiceUnregistersEverything() async {
        let engine = FakeSpeechEngine()
        let controller = PushToTalkController(engine: engine, scheduler: ManualVoiceScheduler())
        var service: TalkShortcutService? = TalkShortcutService(registrar: registrar, store: MemoryTalkShortcutStore(valid))
        controller.bind(to: service!)
        service!.activate()
        registrar.active!.send(.pressed)
        #expect(registrar.liveShortcuts.count == 2)
        service = nil
        #expect(registrar.liveShortcuts.isEmpty, "no global key outlives the service")
        controller.cancel()
    }
}
