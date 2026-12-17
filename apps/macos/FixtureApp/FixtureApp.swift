import AppKit

/// A deterministic local test window for Swoop. It is a separate app and is
/// never bundled with Swoop.
///
/// Launch arguments:
/// - `--animate-spinner` starts the spinner (off by default so the window is static).
/// - `--delayed-task-seconds <n>` changes the delayed result time (default 1.5).
@main
@MainActor
final class FixtureApplication: NSObject, NSApplicationDelegate {
    private var windowController: FixtureWindowController?

    static func main() {
        let application = NSApplication.shared
        let delegate = FixtureApplication()
        application.delegate = delegate
        application.setActivationPolicy(.regular)
        application.run()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        let arguments = ProcessInfo.processInfo.arguments
        var options = FixtureOptions()
        options.animateSpinner = arguments.contains("--animate-spinner")
        if let index = arguments.firstIndex(of: "--delayed-task-seconds"), index + 1 < arguments.count,
           let seconds = Double(arguments[index + 1]), seconds >= 0 {
            options.delayedTaskSeconds = seconds
        }
        let controller = FixtureWindowController(options: options)
        windowController = controller
        controller.showWindow(nil)
        NSApp.activate()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
}

struct FixtureOptions {
    var animateSpinner = false
    var delayedTaskSeconds = FixtureLayout.defaultDelayedTaskSeconds
}
