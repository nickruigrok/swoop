import Darwin
import Testing
@testable import SwoopKit

// The optional Show Swoop shortcut brings back an open picker unchanged,
// then the open session, and otherwise starts choosing a window.

@Suite("Show Swoop route")
struct ShowSwoopRouteTests {
    @Test(arguments: [
        (false, false, ShowSwoopRoute.chooseWindow),
        (false, true, .session),
        (true, false, .picker),
        (true, true, .picker),
    ])
    func route(pickerVisible: Bool, sessionOpen: Bool, expected: ShowSwoopRoute) {
        #expect(ShowSwoopRoute(pickerVisible: pickerVisible, sessionOpen: sessionOpen) == expected)
    }

    /// Read when the shortcut fires, before Swoop activates: only Swoop
    /// itself, active and frontmost, is its own panel's input.
    @Test(arguments: [
        (true, pid_t?(42), ShowSwoopOrigin.swoop),
        (false, pid_t?(42), .otherApplication),
        (false, pid_t?(7), .otherApplication),
        (true, pid_t?(7), .otherApplication),
        (true, nil, .otherApplication),
        (false, nil, .otherApplication),
    ])
    func origin(swoopIsActive: Bool, frontmost: pid_t?, expected: ShowSwoopOrigin) {
        #expect(ShowSwoopOrigin(swoopIsActive: swoopIsActive, frontmostProcess: frontmost, ownProcess: 42) == expected)
    }

    @MainActor
    @Test func eachPressRoutesFromTheCurrentState() throws {
        let registrar = RecordingRegistrar()
        let shortcut = TalkShortcut(keyCode: TalkShortcut.Key.s, modifiers: [.control, .option, .command])
        let service = TalkShortcutService(registrar: registrar, store: StubShortcutStore(shortcut))
        @MainActor final class WindowState {
            var pickerVisible = false
            var sessionOpen = false
            var routes: [ShowSwoopRoute] = []

            func show() {
                routes.append(ShowSwoopRoute(pickerVisible: pickerVisible, sessionOpen: sessionOpen))
            }
        }
        let windows = WindowState()
        service.activate(onPress: windows.show)
        let press = try #require(registrar.handler)

        press(.pressed)
        press(.pressed)
        press(.released)
        windows.pickerVisible = true
        press(.pressed)
        press(.released)
        windows.pickerVisible = false
        windows.sessionOpen = true
        press(.pressed)
        press(.released)
        // Switching windows from the session: the picker comes first.
        windows.pickerVisible = true
        press(.pressed)
        #expect(windows.routes == [.chooseWindow, .picker, .session, .picker])

        service.deactivate()
        press(.released)
        press(.pressed)
        #expect(windows.routes.count == 4, "nothing routes after shutdown")
        #expect(registrar.unregistered == 1)
    }

    @Test func statusText() {
        let shortcut = TalkShortcut(keyCode: TalkShortcut.Key.s, modifiers: [.control, .option, .command])
        #expect(ShowSwoopText.status(.unassigned).hasPrefix("Off."))
        #expect(ShowSwoopText.status(.active(shortcut)).contains("⌃⌥⌘S"))
        #expect(ShowSwoopText.status(.active(shortcut)).contains("never turns on the microphone"))
        #expect(ShowSwoopText.status(.unavailable(shortcut, .alreadyTaken)).contains("another app"))
        #expect(ShowSwoopText.status(.unavailable(shortcut, .failed(-1))).contains("try again"))
    }
}

/// Registers nothing with the OS; keeps the one live handler.
@MainActor
private final class RecordingRegistrar: HotKeyRegistrar {
    private final class Registration: HotKeyRegistration {
        let onUnregister: () -> Void
        init(onUnregister: @escaping () -> Void) { self.onUnregister = onUnregister }
        func unregister() { onUnregister() }
    }

    private(set) var handler: (@MainActor (HotKeyEvent) -> Void)?
    private(set) var unregistered = 0

    func register(
        _ shortcut: TalkShortcut,
        handler: @escaping @MainActor (HotKeyEvent) -> Void
    ) throws(HotKeyRegistrationError) -> any HotKeyRegistration {
        self.handler = handler
        return Registration { [weak self] in self?.unregistered += 1 }
    }
}

@MainActor
private final class StubShortcutStore: TalkShortcutStore {
    private var stored: TalkShortcut?
    init(_ stored: TalkShortcut?) { self.stored = stored }
    func load() -> TalkShortcut? { stored }
    func save(_ shortcut: TalkShortcut?) { stored = shortcut }
}
