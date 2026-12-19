import AppKit
import Combine
import SwiftUI
import SwoopKit

/// Owns the app's windows and the single active session.
@MainActor
final class AppController {
    private var lastExternalApplication: pid_t?
    private var activationObserver: NSObjectProtocol?
    private var pickerPanel: NSPanel?
    private var pickerRevision = 0
    private var pickerCloseObserver: NSObjectProtocol?
    /// The session the open picker would switch, if it was opened to switch.
    private weak var pickerHandoffSession: SessionModel?
    private var sessionPanel: NSPanel?
    private var settingsWindow: NSWindow?
    private var session: SessionModel?
    /// Why the previous session ended on its own, shown once in the picker.
    private var lastEndNotice: String?
    /// Created on first use; creating it prompts for nothing and opens nothing.
    private lazy var voice = VoiceServices.live()
    /// Optional and app-wide. Registers nothing until the user chooses a
    /// shortcut, and never uses voice.
    private let showSwoopShortcut = TalkShortcutService(
        registrar: CarbonHotKeyRegistrar.shared,
        store: UserDefaultsTalkShortcutStore(key: UserDefaultsTalkShortcutStore.showSwoopKey))
    /// Optional remote help.
    /// Created on first use; construction reads nothing and sends nothing.
    private lazy var connections: ConnectionsController = {
        let controller = ConnectionsComposition.makeController(offersScriptedProvider: Self.isDebugBuild)
        controller.onOpenSettings = { [weak self] in self?.showSettings() }
        return controller
    }()
    private var connectionsStart: Task<Void, Never>?
    /// Apps the user excluded from remote help, field reads and typing.
    /// Bundle identifiers only, in local preferences.
    private lazy var exclusions = ExcludedApplicationsStore(defaults: .standard)

    private static var isDebugBuild: Bool {
        #if DEBUG
        true
        #else
        false
        #endif
    }

    init() {
        let ownProcess = ProcessInfo.processInfo.processIdentifier
        if let frontmost = NSWorkspace.shared.frontmostApplication, frontmost.processIdentifier != ownProcess {
            lastExternalApplication = frontmost.processIdentifier
        }
        // Remember the frontmost app before Swoop opens a panel. Only the
        // process ID is kept, in memory, to preselect a window locally.
        activationObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
        ) { [weak self] notification in
            guard let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                  app.processIdentifier != ownProcess else { return }
            let pid = app.processIdentifier
            MainActor.assumeIsolated { self?.lastExternalApplication = pid }
        }
        showSwoopShortcut.activate(onPress: { [weak self] in self?.showSwoop() })
    }

    func start() {
        if let sessionPanel, session != nil {
            present(sessionPanel)
            return
        }
        let notice = lastEndNotice
        lastEndNotice = nil
        showPicker(notice: notice, handoff: nil)
    }

    /// The Show Swoop shortcut: brings forward what is open, or starts choosing a window.
    private func showSwoop() {
        // Before anything below activates Swoop: the window server delivers
        // the shortcut to Swoop, where input observation exempts it as panel
        // input, so pressed in another app the session hears of it here.
        session?.showSwoopPressed(ShowSwoopOrigin(
            swoopIsActive: NSApp.isActive, frontmostProcess: NSWorkspace.shared.frontmostApplication?.processIdentifier,
            ownProcess: ProcessInfo.processInfo.processIdentifier))
        switch ShowSwoopRoute(pickerVisible: pickerPanel?.isVisible == true, sessionOpen: session != nil && sessionPanel != nil) {
        case .picker: if let pickerPanel { present(pickerPanel) }
        case .session: if let sessionPanel { present(sessionPanel) }
        case .chooseWindow: start()
        }
    }

    /// The user asked, from the session panel, to move to another window.
    /// The current session keeps its window until one is confirmed; Cancel
    /// keeps it unchanged. Lists windows locally, like Start, and reads or
    /// sends nothing else.
    func switchTarget() {
        guard let session, !session.isEnded else { return start() }
        showPicker(notice: nil, handoff: TargetHandoff(current: session.target, draft: session.draft))
        session.setChoosingTarget(true)
    }

    /// Shows the picker, refreshing the list and selection even when it is open.
    private func showPicker(notice: String?, handoff: TargetHandoff?) {
        pickerRevision += 1
        let revision = pickerRevision
        let windows = WindowCatalog.eligible(WindowCatalog.onScreenWindows(), excludingProcess: ProcessInfo.processInfo.processIdentifier)
        let suggestion = WindowCatalog.suggestion(in: windows, rememberedProcess: lastExternalApplication)
        // Only this picker may switch the session it was opened for.
        let switching = handoff == nil ? nil : session
        pickerHandoffSession = switching
        let view = TargetPickerView(
            windows: windows,
            suggestion: suggestion,
            notice: notice,
            handoff: handoff,
            onCancel: { [weak self] in
                guard let self, self.pickerRevision == revision else { return }
                self.closePicker()
                if let switching, switching === self.session, let sessionPanel = self.sessionPanel {
                    self.present(sessionPanel)
                }
            },
            onSelect: { [weak self] window, draft in
                guard let self, self.pickerRevision == revision, self.pickerPanel?.isVisible == true else { return }
                guard let current = WindowCatalog.confirm(window, current: WindowCatalog.lookup(windowNumber: window.windowNumber)) else {
                    // The window changed: list again, keeping the switch and the carried text.
                    if let handoff, let switching, switching === self.session, !switching.isEnded {
                        var refreshed = handoff
                        refreshed.draft = draft.isEmpty ? handoff.draft : draft
                        refreshed.carriesDraft = !draft.isEmpty
                        self.showPicker(notice: nil, handoff: refreshed)
                    } else {
                        self.start()
                    }
                    return
                }
                self.closePicker()
                guard let handoff else { return self.beginSession(target: current) }
                self.handOff(from: switching, previousName: handoff.currentName, to: current, draft: draft)
            }
        )
        if let pickerPanel {
            // A new hosting view also resets SwiftUI's selection to the fresh suggestion.
            pickerPanel.contentView = NSHostingView(rootView: view)
            pickerPanel.isFloatingPanel = handoff != nil
            pickerPanel.title = handoff == nil ? "Choose a window" : "Switch window"
            present(pickerPanel)
            return
        }
        let panel = makePanel(title: handoff == nil ? "Choose a window" : "Switch window", content: view,
                              size: NSSize(width: 520, height: handoff == nil ? 420 : 520))
        panel.isFloatingPanel = handoff != nil
        pickerPanel = panel
        // Closing the picker with its close button is Cancel.
        pickerCloseObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.willCloseNotification, object: panel, queue: .main
        ) { [weak self, weak panel] _ in
            MainActor.assumeIsolated {
                guard let self, let panel else { return }
                self.pickerClosed(panel)
            }
        }
        present(panel)
    }

    /// Confirmed switch: ends the previous session (its work, approvals,
    /// consent and scope) and starts a separate session on `target` in Guide.
    /// `draft` is shown for editing and never sent on its own.
    private func handOff(from previous: SessionModel?, previousName: String, to target: WindowDescriptor, draft: String) {
        var endNotice = lastEndNotice
        lastEndNotice = nil
        var status: CommandStatus?
        if let previous, previous === session {
            // Read before ending: ending clears approvals and may change the status.
            status = previous.command?.status
            previous.end(reason: .targetChanged)
            // Ending is synchronous; its message (the last action may have
            // taken effect) belongs in the new session, not the next Start.
            endNotice = [endNotice, lastEndNotice].compactMap { $0 }.joined(separator: " ")
            lastEndNotice = nil
        }
        let notice = TargetHandoff.notice(previous: previousName, status: status, endNotice: endNotice)
        beginSession(target: target, draft: draft, handoffNotice: notice)
    }

    func showSettings() {
        if settingsWindow == nil {
            let window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 560, height: 720),
                styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: true
            )
            window.title = "Swoop Settings"
            window.isReleasedWhenClosed = false
            window.contentView = NSHostingView(rootView: SettingsView(voice: voice, showSwoopShortcut: showSwoopShortcut,
                                                                  connections: connections, exclusions: exclusions))
            window.center()
            settingsWindow = window
        }
        let ready = startConnections()
        Task { [connections] in
            await ready.value
            await connections.refreshPlanAccounts()
        }
        if let settingsWindow { present(settingsWindow) }
    }

    func shutDown() {
        showSwoopShortcut.deactivate()
        session?.end(reason: .quit)
    }

    /// The user confirmed `target` in the picker. A new target is a new
    /// session in Guide, with no remote consent.
    private func beginSession(target: WindowDescriptor, draft: String = "", handoffNotice: String? = nil) {
        session?.end(reason: .targetChanged)
        let connectionsReady = startConnections()
        let model = SessionModel(target: target, voice: voice, connections: connections, exclusions: exclusions,
                                 draft: draft, handoffNotice: handoffNotice)
        model.onEnded = { [weak self, weak model] notice in
            guard let self, let model, self.session === model else { return }
            self.lastEndNotice = notice
            // A switch can no longer happen from an ended session: close its
            // picker. The notice shows on the next Start, as for any ending.
            if self.pickerHandoffSession === model { self.closePicker() }
            self.closeSession()
        }
        model.onSwitchTarget = { [weak self, weak model] in
            guard let self, let model, self.session === model else { return }
            self.switchTarget()
        }
        model.onCancelSwitch = { [weak self, weak model] in
            guard let self, let model, self.session === model else { return }
            self.closePicker()
            if let sessionPanel = self.sessionPanel { self.present(sessionPanel) }
        }
        session = model
        let panel = makePanel(title: "Swoop", content: SessionPanelView(model: model), size: NSSize(width: 460, height: 680))
        panel.isFloatingPanel = true
        sessionPanel = panel
        // The close button ends the session like Stop; ending closes the panel once.
        model.endWhenClosed(panel)
        present(panel)
        // The stored selection is applied first so the session sees it. Nothing is sent.
        Task {
            await connectionsReady.value
            guard session === model else { return }
            await connections.refreshSelectedPlan()
            guard session === model else { return }
            await model.start()
        }
    }

    /// Restores the stored connection selection on first use (Settings or a
    /// session), never at launch. Reads preferences only; sends nothing and
    /// restores no consent.
    @discardableResult
    private func startConnections() -> Task<Void, Never> {
        if let connectionsStart { return connectionsStart }
        let connections = connections
        let task = Task { await connections.start() }
        connectionsStart = task
        return task
    }

    private func closePicker() {
        let panel = pickerPanel
        forgetPicker()
        panel?.close()
    }

    /// The picker closed by its own close button: same as Cancel.
    private func pickerClosed(_ panel: NSPanel) {
        guard pickerPanel === panel else { return }
        pickerRevision += 1
        forgetPicker()
    }

    private func forgetPicker() {
        if let pickerCloseObserver { NotificationCenter.default.removeObserver(pickerCloseObserver) }
        pickerCloseObserver = nil
        pickerPanel = nil
        pickerHandoffSession = nil
        session?.setChoosingTarget(false)
    }

    private func closeSession() {
        let panel = sessionPanel
        session = nil
        sessionPanel = nil
        panel?.close()
    }

    private func makePanel<Content: View>(title: String, content: Content, size: NSSize) -> NSPanel {
        let panel = NSPanel(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.titled, .closable, .resizable, .utilityWindow],
            backing: .buffered, defer: true
        )
        panel.title = title
        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = false
        panel.contentView = NSHostingView(rootView: content)
        panel.center()
        return panel
    }

    private func present(_ window: NSWindow) {
        NSApp.activate()
        window.makeKeyAndOrderFront(nil)
    }
}
