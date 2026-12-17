import Dispatch
import Foundation

/// Opt-in live integration harness. Run through `scripts/test-integration.sh`
/// (`make test-integration`).
///
/// Without `SWOOP_INTEGRATION=1` it reports every check as skipped and exits
/// successfully without launching anything or reading any permission.
@main
enum SwoopIntegration {
    /// The whole run, including teardown, must finish within this time.
    static let watchdogSeconds = 120

    static func main() async {
        setvbuf(stdout, nil, _IOLBF, 0)
        let code = await run(arguments: Array(CommandLine.arguments.dropFirst()), environment: ProcessInfo.processInfo.environment)
        exit(code)
    }

    @MainActor
    static func run(arguments: [String], environment: [String: String]) async -> Int32 {
        let report = IntegrationReport()
        let configuration: IntegrationConfiguration
        switch IntegrationConfiguration.parse(arguments: arguments, environment: environment) {
        case .success(let value): configuration = value
        case .failure(let problem):
            report.emit("refused: \(problem)")
            report.emit(IntegrationConfiguration.usage)
            return IntegrationExit.refused
        }

        switch configuration.mode {
        case .list:
            report.emit(IntegrationConfiguration.usage)
            report.emit("")
            report.emit("checks: " + LiveSuite.checkNames.joined(separator: ", "))
            report.emit("selected groups: " + configuration.groups.sorted().map(\.rawValue).joined(separator: ","))
            return IntegrationExit.success
        case .disabled:
            report.record("integration", .skip("disabled; set \(IntegrationConfiguration.enableVariable)=1 to run live checks against a fresh SwoopFixture"))
            return report.summary(strict: false)
        case .run(let fixtureApp):
            if let refusal = ConsoleSession.current().refusal {
                report.emit("refused: \(refusal). Live checks need an unlocked, logged-in console session.")
                return IntegrationExit.refused
            }
            if case .failure(let problem) = FixtureProcess.validate(appPath: fixtureApp) {
                report.emit("refused: \(problem.description)")
                return IntegrationExit.refused
            }
            installEmergencyTeardown()
            let permissions = PermissionState.preflight()
            report.emit("permissions (preflight, no prompt): \(permissions.summary)")
            report.emit("live input: " + (configuration.liveInputAllowed ? "allowed (listen-only)" : "not allowed"))
            report.emit("groups: " + configuration.groups.sorted().map(\.rawValue).joined(separator: ","))
            report.emit("Do not use the keyboard or mouse until the run ends.")
            report.emit("")
            await LiveSuite(configuration: configuration, fixtureApp: fixtureApp, report: report, permissions: permissions).run()
            return report.summary(strict: configuration.strict)
        }
    }

    /// Kills the launched fixture on Ctrl-C, SIGTERM, SIGHUP or when the
    /// watchdog fires. Only the fixture's own PID is ever signalled.
    private static func installEmergencyTeardown() {
        let queue = DispatchQueue(label: "swoop.integration.signals")
        for signalNumber in [SIGINT, SIGTERM, SIGHUP] {
            signal(signalNumber, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: signalNumber, queue: queue)
            source.setEventHandler {
                killLaunchedFixture()
                print("interrupted: fixture terminated")
                exit(IntegrationExit.interrupted)
            }
            source.resume()
            signalSources.append(source)
        }
        queue.asyncAfter(deadline: .now() + .seconds(watchdogSeconds)) {
            killLaunchedFixture()
            print("watchdog: run exceeded \(watchdogSeconds) s, fixture terminated")
            exit(IntegrationExit.failed)
        }
    }

    /// Keeps the signal sources alive for the process lifetime.
    nonisolated(unsafe) private static var signalSources: [any DispatchSourceSignal] = []
}
