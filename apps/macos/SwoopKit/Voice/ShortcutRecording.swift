import AppKit
import Combine

/// Records one of Swoop's shortcuts from Settings. While recording, both
/// shortcuts are unregistered, so pressing either records it instead of
/// triggering it. Ending the recording in any way restores both and clears
/// any message.
@MainActor
public final class ShortcutRecording: ObservableObject {
    /// Handles a key-down; true when the recorder consumed it.
    public typealias KeyHandler = @MainActor (_ keyCode: UInt16, _ flags: NSEvent.ModifierFlags, _ isRepeat: Bool) -> Bool
    /// Installs a key-down monitor that calls the handler and returns its removal.
    public typealias KeyMonitor = @MainActor (@escaping KeyHandler) -> @MainActor @Sendable () -> Void

    @Published public private(set) var isRecording = false
    /// Why the last key press was refused. Only shown while recording.
    @Published public private(set) var message: String?
    private weak var service: TalkShortcutService?
    private weak var other: TalkShortcutService?
    private let keyMonitor: KeyMonitor
    private let keyWindow: @MainActor () -> NSWindow?
    /// The window that was key when recording started.
    private weak var window: NSWindow?
    // Read in `deinit`, which is nonisolated; written only on the main actor.
    private nonisolated(unsafe) var removeMonitor: (@MainActor @Sendable () -> Void)?
    /// The shortcuts unregistered for this recording.
    private nonisolated(unsafe) var paused: [TalkShortcutService] = []

    /// `keyMonitor` and `keyWindow` default to the app's local key-down
    /// monitor and key window; tests supply their own.
    public init(
        service: TalkShortcutService,
        other: TalkShortcutService,
        keyMonitor: @escaping KeyMonitor = ShortcutRecording.localKeyDownMonitor,
        keyWindow: @escaping @MainActor () -> NSWindow? = { NSApp?.keyWindow }
    ) {
        self.service = service
        self.other = other
        self.keyMonitor = keyMonitor
        self.keyWindow = keyWindow
    }

    deinit {
        // Never leave a key monitor installed or a shortcut unregistered.
        guard removeMonitor != nil || !paused.isEmpty else { return }
        let removeMonitor = removeMonitor
        let paused = paused
        Task { @MainActor in
            removeMonitor?()
            for service in paused { service.endRecording() }
        }
    }

    public func start() {
        guard !isRecording, let service, let other, !service.isRecording, !other.isRecording else { return }
        isRecording = true
        message = nil
        window = keyWindow()
        paused = [service, other]
        for service in paused { service.beginRecording() }
        removeMonitor = keyMonitor { [weak self] keyCode, flags, isRepeat in
            self?.handle(keyCode: keyCode, flags: flags, isRepeat: isRepeat) ?? false
        }
    }

    /// Ends recording (Cancel, Escape, a saved shortcut or a lost window),
    /// restores both shortcuts and clears the message.
    public func stop() {
        guard isRecording else { return }
        isRecording = false
        message = nil
        window = nil
        removeMonitor?()
        removeMonitor = nil
        let resumed = paused
        paused = []
        for service in resumed { service.endRecording() }
    }

    /// Stops only when the recorder's own window (or, if unknown, any window) resigns key.
    public func windowResignedKey(_ resigned: NSWindow?) {
        guard isRecording else { return }
        if let window, let resigned, resigned !== window { return }
        stop()
    }

    private func handle(keyCode: UInt16, flags: NSEvent.ModifierFlags, isRepeat: Bool) -> Bool {
        guard isRecording, let service, let other else { return false }
        if isRepeat { return true }
        let candidate = TalkShortcut(keyCode: keyCode, modifierFlags: flags)
        if candidate.rejection == .escapeReserved {
            // Escape is never a shortcut; it cancels recording.
            stop()
            return true
        }
        do {
            try service.setShortcut(candidate, distinctFrom: other)
            stop()
        } catch {
            message = error.message
        }
        return true
    }

    /// The app's local key-down monitor: consumed presses never reach the window.
    public static func localKeyDownMonitor(_ handler: @escaping KeyHandler) -> @MainActor @Sendable () -> Void {
        let monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            let keyCode = event.keyCode
            let flags = event.modifierFlags
            let isRepeat = event.isARepeat
            let consumed = MainActor.assumeIsolated { handler(keyCode, flags, isRepeat) }
            return consumed ? nil : event
        }
        nonisolated(unsafe) let installed = monitor
        return { if let installed { NSEvent.removeMonitor(installed) } }
    }
}
