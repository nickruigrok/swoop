import AppKit

/// A deterministic local test window for Swoop. It is a separate app and is
/// never bundled with Swoop.
///
/// Launch arguments:
/// - `--animate-spinner` starts the spinner (off by default so the window is static).
/// - `--delayed-task-seconds <n>` changes the delayed result time (default 1.5).
/// - `--list-rows <n>` changes the number of list rows (default 40, 1...1000).
///   `--list-rows 200` is the stress case that exceeds one bounded
///   Accessibility query.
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
        let options = FixtureOptions(arguments: ProcessInfo.processInfo.arguments)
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
    var listRowCount = FixtureLayout.listRowCount

    init(animateSpinner: Bool = false, delayedTaskSeconds: Double = FixtureLayout.defaultDelayedTaskSeconds,
         listRowCount: Int = FixtureLayout.listRowCount) {
        self.animateSpinner = animateSpinner
        self.delayedTaskSeconds = delayedTaskSeconds
        self.listRowCount = listRowCount
    }

    /// Reads the launch arguments. Missing or invalid values keep the defaults.
    init(arguments: [String]) {
        self.init()
        animateSpinner = arguments.contains("--animate-spinner")
        if let seconds = Self.value(after: "--delayed-task-seconds", in: arguments).flatMap(Double.init), seconds.isFinite, seconds >= 0 {
            delayedTaskSeconds = seconds
        }
        if let rows = Self.value(after: "--list-rows", in: arguments).flatMap({ Int($0) }), FixtureLayout.listRowRange.contains(rows) {
            listRowCount = rows
        }
    }

    private static func value(after flag: String, in arguments: [String]) -> String? {
        guard let index = arguments.firstIndex(of: flag), index + 1 < arguments.count else { return nil }
        return arguments[index + 1]
    }
}
