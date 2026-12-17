import AppKit

/// Entry point. Launch shows an inactive menu-bar item and nothing else: no
/// permission request, microphone, capture or network activity.
@main
@MainActor
final class SwoopApplication: NSObject, NSApplicationDelegate {
    private var statusMenu: StatusMenuController?
    #if !SWOOP_SHELL_ONLY
    private var controller: AppController?
    #endif

    static func main() {
        let application = NSApplication.shared
        let delegate = SwoopApplication()
        application.delegate = delegate
        application.setActivationPolicy(.accessory)
        application.run()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        #if SWOOP_SHELL_ONLY
        // Benchmark baseline: the same menu-bar shell without the core or features.
        statusMenu = StatusMenuController(onStart: {}, onSettings: {})
        #else
        let controller = AppController()
        self.controller = controller
        statusMenu = StatusMenuController(
            onStart: { controller.start() },
            onSettings: { controller.showSettings() }
        )
        #endif
    }

    func applicationWillTerminate(_ notification: Notification) {
        #if !SWOOP_SHELL_ONLY
        controller?.shutDown()
        #endif
    }
}
