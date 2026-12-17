import AppKit

/// The menu-bar item with Start, Settings and Quit.
@MainActor
final class StatusMenuController: NSObject {
    private let statusItem: NSStatusItem
    private let onStart: () -> Void
    private let onSettings: () -> Void

    init(onStart: @escaping () -> Void, onSettings: @escaping () -> Void) {
        self.onStart = onStart
        self.onSettings = onSettings
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        super.init()

        if let button = statusItem.button {
            button.image = NSImage(systemSymbolName: "scope", accessibilityDescription: "Swoop")
            button.image?.isTemplate = true
            button.toolTip = "Swoop"
        }

        let menu = NSMenu()
        let start = NSMenuItem(title: "Start", action: #selector(start), keyEquivalent: "")
        start.target = self
        menu.addItem(start)
        let settings = NSMenuItem(title: "Settings…", action: #selector(settings), keyEquivalent: ",")
        settings.target = self
        menu.addItem(settings)
        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: "Quit Swoop", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
        statusItem.menu = menu
    }

    @objc private func start() { onStart() }
    @objc private func settings() { onSettings() }
}
