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
    private var sessionPanel: NSPanel?
    private var settingsWindow: NSWindow?
    private var session: SessionModel?
    /// Why the previous session ended on its own, shown once in the picker.
    private var lastEndNotice: String?
    /// Created on first use; creating it prompts for nothing and opens nothing.
    private lazy var voice = VoiceServices.live()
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
    }

    func start() {
        if let sessionPanel, session != nil {
            present(sessionPanel)
            return
        }
        // Each Start refreshes the list and selection, even for an open picker.
        pickerRevision += 1
        let revision = pickerRevision
        let windows = WindowCatalog.eligible(WindowCatalog.onScreenWindows(), excludingProcess: ProcessInfo.processInfo.processIdentifier)
        let suggestion = WindowCatalog.suggestion(in: windows, rememberedProcess: lastExternalApplication)
        let notice = lastEndNotice
        lastEndNotice = nil
        let view = TargetPickerView(
            windows: windows,
            suggestion: suggestion,
            notice: notice,
            onCancel: { [weak self] in
                guard let self, self.pickerRevision == revision else { return }
                self.closePicker()
            },
            onSelect: { [weak self] window in
                guard let self, self.pickerRevision == revision, self.pickerPanel?.isVisible == true else { return }
                guard let current = WindowCatalog.confirm(window, current: WindowCatalog.lookup(windowNumber: window.windowNumber)) else {
                    self.start()
                    return
                }
                self.closePicker()
                self.beginSession(target: current)
            }
        )
        if let pickerPanel {
            // A new hosting view also resets SwiftUI's selection to the fresh suggestion.
            pickerPanel.contentView = NSHostingView(rootView: view)
            present(pickerPanel)
            return
        }
        let panel = makePanel(title: "Choose a window", content: view, size: NSSize(width: 520, height: 420))
        pickerPanel = panel
        present(panel)
    }

    func showSettings() {
        if settingsWindow == nil {
            let window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 560, height: 720),
                styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: true
            )
            window.title = "Swoop Settings"
            window.isReleasedWhenClosed = false
            window.contentView = NSHostingView(rootView: SettingsView(voice: voice, connections: connections, exclusions: exclusions))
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
        session?.end(reason: .quit)
    }

    /// The user confirmed `target` in the picker. A new target is a new
    /// session in Guide, with no remote consent.
    private func beginSession(target: WindowDescriptor) {
        session?.end(reason: .targetChanged)
        let connectionsReady = startConnections()
        let model = SessionModel(target: target, voice: voice, connections: connections, exclusions: exclusions)
        model.onEnded = { [weak self, weak model] notice in
            guard let self, let model, self.session === model else { return }
            self.lastEndNotice = notice
            self.closeSession()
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
        pickerPanel?.close()
        pickerPanel = nil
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
