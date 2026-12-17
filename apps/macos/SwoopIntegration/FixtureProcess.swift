import AppKit
import Foundation
import os
import SwoopKit

/// The PID of the fixture this harness launched, for emergency teardown from
/// a signal handler or the watchdog. Zero when none is running.
let launchedFixturePID = OSAllocatedUnfairLock<pid_t>(initialState: 0)

/// Kills only the fixture this harness launched. Safe from any thread.
func killLaunchedFixture() {
    let pid = launchedFixturePID.withLock { pid -> pid_t in
        defer { pid = 0 }
        return pid
    }
    if pid > 0 { kill(pid, SIGKILL) }
}

enum FixtureProblem: Error, Equatable, Sendable {
    case notAnApplication
    case notTheFixture
    case launchFailed
    case notRegistered
    case unexpectedProcess
    case windowNotFound(count: Int)

    var description: String {
        switch self {
        case .notAnApplication: "the fixture path is not an application bundle"
        case .notTheFixture: "the bundle is not SwoopFixture (bundle identifier must end in .fixture, executable SwoopFixture)"
        case .launchFailed: "the fixture process did not start"
        case .notRegistered: "the fixture did not finish launching within 10 s"
        case .unexpectedProcess: "the launched process is not the expected fixture"
        case .windowNotFound(let count): "expected exactly one fixture window within 10 s, found \(count)"
        }
    }
}

/// Which fixture configuration to launch. Only these fixed argument sets
/// are ever passed to the fixture.
enum FixtureVariant: Sendable {
    /// The default window: 40 list rows, small enough for one complete query.
    case standard
    /// 200 list rows (`--list-rows 200`): exceeds the bounded Accessibility
    /// query on purpose, so uniqueness can never be claimed.
    case stressList

    var arguments: [String] {
        switch self {
        case .standard: []
        case .stressList: ["--list-rows", "200"]
        }
    }
}

/// One newly launched SwoopFixture process, owned by this harness. Every
/// live check is scoped to its PID. Other processes are never launched,
/// signalled or inspected beyond window-server metadata filtered by PID.
@MainActor
final class FixtureProcess {
    static let executableName = "SwoopFixture"
    static let bundleSuffix = ".fixture"

    let bundleIdentifier: String
    private let process: Process
    var processID: pid_t { process.processIdentifier }
    var isRunning: Bool { process.isRunning }

    private init(bundleIdentifier: String, process: Process) {
        self.bundleIdentifier = bundleIdentifier
        self.process = process
    }

    /// Checks that `path` is the fixture app and returns its executable.
    static func validate(appPath: String) -> Result<(executable: URL, bundleIdentifier: String), FixtureProblem> {
        let url = URL(fileURLWithPath: appPath).standardizedFileURL.resolvingSymlinksInPath()
        guard url.pathExtension == "app", let bundle = Bundle(url: url) else { return .failure(.notAnApplication) }
        guard let identifier = bundle.bundleIdentifier, identifier.hasSuffix(bundleSuffix),
              let executable = bundle.executableURL?.standardizedFileURL.resolvingSymlinksInPath(),
              executable.lastPathComponent == executableName,
              executable.path.hasPrefix(url.path + "/")
        else { return .failure(.notTheFixture) }
        return .success((executable, identifier))
    }

    /// Launches a new fixture instance as a child process, without restoring
    /// saved state and with its output discarded. Instances that were already
    /// running are left alone and never targeted.
    static func launch(appPath: String, variant: FixtureVariant = .standard) async -> Result<FixtureProcess, FixtureProblem> {
        let validated: (executable: URL, bundleIdentifier: String)
        switch validate(appPath: appPath) {
        case .success(let value): validated = value
        case .failure(let problem): return .failure(problem)
        }
        let earlier = Set(NSRunningApplication.runningApplications(withBundleIdentifier: validated.bundleIdentifier).map(\.processIdentifier))

        let process = Process()
        process.executableURL = validated.executable
        process.arguments = ["-ApplePersistenceIgnoreState", "YES"] + variant.arguments
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
        } catch {
            return .failure(.launchFailed)
        }
        let fixture = FixtureProcess(bundleIdentifier: validated.bundleIdentifier, process: process)
        launchedFixturePID.withLock { $0 = process.processIdentifier }

        guard !earlier.contains(process.processIdentifier) else {
            await fixture.terminate()
            return .failure(.unexpectedProcess)
        }
        let registered = await poll(timeout: 10) { () -> Bool? in
            guard process.isRunning else { return false }
            guard let running = NSRunningApplication(processIdentifier: process.processIdentifier) else { return nil }
            guard running.bundleIdentifier == validated.bundleIdentifier else { return false }
            return running.isFinishedLaunching ? true : nil
        }
        guard registered == true else {
            await fixture.terminate()
            return .failure(registered == false ? .unexpectedProcess : .notRegistered)
        }
        return .success(fixture)
    }

    /// The fixture's single ordinary window, from window-server metadata
    /// filtered to the fixture's PID before anything else is looked at.
    func window(timeout: TimeInterval = 10) async -> Result<WindowDescriptor, FixtureProblem> {
        let pid = processID
        var lastCount = 0
        // WindowServer reports the animated opening frame before AppKit
        // exposes matching Accessibility bounds. Wait for stable geometry.
        var previous: WindowDescriptor?
        var stableSamples = 0
        let found = await Self.poll(timeout: timeout) { () -> WindowDescriptor? in
            let windows = WindowCatalog.onScreenWindows().filter { $0.processID == pid && $0.layer == 0 }
            lastCount = windows.count
            guard windows.count == 1, let window = windows.first,
                  window.bounds.width >= WindowCatalog.minimumSize.width,
                  window.bounds.height >= WindowCatalog.minimumSize.height else {
                // A transient miss breaks the run: stability restarts from zero.
                previous = nil
                stableSamples = 0
                return nil
            }
            defer { previous = window }
            if previous?.windowNumber == window.windowNumber, previous?.bounds == window.bounds {
                stableSamples += 1
            } else {
                stableSamples = 0
            }
            return stableSamples >= 2 ? window : nil
        }
        return found.map { .success($0) } ?? .failure(.windowNotFound(count: lastCount))
    }

    /// SIGTERM, then SIGKILL after 3 s. Returns whether the process exited.
    @discardableResult
    func terminate() async -> Bool {
        let pid = processID
        defer { launchedFixturePID.withLock { if $0 == pid { $0 = 0 } } }
        guard process.isRunning else { return true }
        process.terminate()
        if await Self.poll(timeout: 3, { [process] in process.isRunning ? nil : true }) == true { return true }
        kill(pid, SIGKILL)
        return await Self.poll(timeout: 2, { [process] in process.isRunning ? nil : true }) == true
    }

    /// Calls `probe` every 100 ms until it returns a value or `timeout` passes.
    static func poll<T>(timeout: TimeInterval, _ probe: () -> T?) async -> T? {
        let deadline = Date().addingTimeInterval(timeout)
        while true {
            if let value = probe() { return value }
            if Date() >= deadline { return nil }
            try? await Task.sleep(for: .milliseconds(100))
        }
    }
}
