import AppKit
import Testing
@testable import SwoopKit

/// The Settings recorder, driven through a fake key monitor: no NSEvent
/// monitor, no Carbon registration and no real key presses.
@MainActor
@Suite("Shortcut recording")
struct ShortcutRecordingTests {
    typealias Key = TalkShortcut.Key

    /// Stands in for the local key-down monitor.
    @MainActor
    final class FakeKeyMonitor {
        private(set) var handler: ShortcutRecording.KeyHandler?
        private(set) var installs = 0
        private(set) var removals = 0

        var install: ShortcutRecording.KeyMonitor {
            { [self] handler in
                installs += 1
                self.handler = handler
                return { [self] in
                    removals += 1
                    self.handler = nil
                }
            }
        }

        /// Delivers a key-down as the monitor would; true when it was consumed.
        @discardableResult
        func press(_ keyCode: UInt16, _ flags: NSEvent.ModifierFlags = [], isRepeat: Bool = false) -> Bool {
            handler?(keyCode, flags, isRepeat) ?? false
        }
    }

    let registrar = FakeHotKeyRegistrar()
    let monitor = FakeKeyMonitor()
    let talk = TalkShortcut(keyCode: Key.space, modifiers: [.control, .option, .command])
    let show = TalkShortcut(keyCode: Key.s, modifiers: [.control, .option, .command])
    let showFlags: NSEvent.ModifierFlags = [.control, .option, .command]

    /// Show Swoop active (as the app activates it) and talk active unless
    /// `talkActive` is false, with a recorder for Show Swoop.
    func setUp(talkActive: Bool = true, keyWindow: NSWindow? = nil)
        -> (recording: ShortcutRecording, showService: TalkShortcutService, talkService: TalkShortcutService) {
        let showService = TalkShortcutService(registrar: registrar, store: MemoryTalkShortcutStore(show))
        showService.activate(onPress: {})
        let talkService = TalkShortcutService(registrar: registrar, store: MemoryTalkShortcutStore(talk))
        if talkActive { talkService.activate() }
        let recording = ShortcutRecording(
            service: showService, other: talkService, keyMonitor: monitor.install, keyWindow: { keyWindow })
        return (recording, showService, talkService)
    }

    /// Starts recording and presses the talk shortcut, which Show Swoop may not share.
    func startWithDuplicate(_ recording: ShortcutRecording, _ showService: TalkShortcutService,
                            _ talkService: TalkShortcutService) {
        recording.start()
        #expect(recording.isRecording)
        #expect(showService.isRecording && talkService.isRecording)
        #expect(registrar.liveShortcuts.isEmpty, "both shortcuts are paused while recording")
        #expect(monitor.press(Key.space, [.control, .option, .command]), "the duplicate is consumed")
        #expect(recording.message == TalkShortcutRejection.usedBySwoop.message)
        #expect(recording.isRecording, "a refused combination keeps recording")
        #expect(showService.currentShortcut == show, "nothing changes on rejection")
    }

    /// Recording ended: no monitor, no message, both shortcuts restored.
    func expectEnded(_ recording: ShortcutRecording, _ showService: TalkShortcutService,
                     _ talkService: TalkShortcutService, show expectedShow: TalkShortcut) {
        #expect(!recording.isRecording)
        #expect(recording.message == nil, "no stale error after recording ends")
        #expect(monitor.handler == nil && monitor.removals == monitor.installs, "the key monitor is removed")
        #expect(!showService.isRecording && !talkService.isRecording)
        #expect(showService.status == .active(expectedShow))
        #expect(talkService.status == .active(talk))
        #expect(Set(registrar.liveShortcuts) == [expectedShow, talk])
    }

    @Test func cancelAfterADuplicateClearsTheMessageAndRestoresBoth() {
        let (recording, showService, talkService) = setUp()
        startWithDuplicate(recording, showService, talkService)
        recording.stop() // Cancel
        expectEnded(recording, showService, talkService, show: show)
    }

    @Test func losingTheWindowAfterADuplicateClearsTheMessageAndRestoresBoth() {
        let window = NSWindow(contentRect: .zero, styleMask: [], backing: .buffered, defer: true)
        let elsewhere = NSWindow(contentRect: .zero, styleMask: [], backing: .buffered, defer: true)
        let (recording, showService, talkService) = setUp(keyWindow: window)
        startWithDuplicate(recording, showService, talkService)
        recording.windowResignedKey(elsewhere)
        #expect(recording.isRecording, "another window resigning key is ignored")
        #expect(recording.message != nil)
        recording.windowResignedKey(window)
        expectEnded(recording, showService, talkService, show: show)
    }

    @Test func escapeAfterADuplicateClearsTheMessageAndRestoresBoth() {
        let (recording, showService, talkService) = setUp()
        startWithDuplicate(recording, showService, talkService)
        #expect(monitor.press(Key.escape, [.control, .option]), "Escape with modifiers still cancels")
        expectEnded(recording, showService, talkService, show: show)
    }

    @Test func aValidCombinationIsSavedAndRestoresBoth() {
        let (recording, showService, talkService) = setUp()
        startWithDuplicate(recording, showService, talkService)
        #expect(monitor.press(Key.h, showFlags, isRepeat: true), "a repeat is consumed")
        #expect(recording.isRecording, "and ignored")
        let chosen = TalkShortcut(keyCode: Key.h, modifiers: [.control, .option, .command])
        #expect(monitor.press(Key.h, showFlags.union(.capsLock)))
        #expect(showService.currentShortcut == chosen)
        expectEnded(recording, showService, talkService, show: chosen)
        #expect(!monitor.press(Key.f13), "keys after recording are not consumed")
    }

    @Test func anInactiveTalkShortcutStaysInactive() {
        let (recording, showService, talkService) = setUp(talkActive: false)
        #expect(talkService.status == .inactive(talk))
        recording.start()
        monitor.press(Key.space, [.control, .option, .command])
        #expect(recording.message != nil)
        recording.stop()
        #expect(recording.message == nil)
        #expect(talkService.status == .inactive(talk), "recording never activates the talk shortcut")
        #expect(showService.status == .active(show))
        #expect(registrar.liveShortcuts == [show])

        recording.start()
        let chosen = TalkShortcut(keyCode: Key.h, modifiers: [.control, .option, .command])
        monitor.press(Key.h, showFlags)
        #expect(!recording.isRecording)
        #expect(talkService.status == .inactive(talk))
        #expect(registrar.liveShortcuts == [chosen])
    }

    @Test func startingIsRefusedWhileTheOtherRecorderRecords() {
        let (recording, showService, talkService) = setUp()
        let talkRecording = ShortcutRecording(
            service: talkService, other: showService, keyMonitor: monitor.install, keyWindow: { nil })
        talkRecording.start()
        recording.start()
        #expect(!recording.isRecording)
        #expect(monitor.installs == 1)
        talkRecording.windowResignedKey(nil) // unknown window: any resign ends it
        expectEnded(talkRecording, showService, talkService, show: show)
    }
}
