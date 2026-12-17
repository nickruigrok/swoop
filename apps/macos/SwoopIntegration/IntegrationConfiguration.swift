import Foundation

/// Groups of live checks. Fixture launch and teardown always run when any
/// group runs.
enum CheckGroup: String, CaseIterable, Comparable, Sendable {
    /// Scope, bounded snapshot, facts and dispatch refusals. Needs Accessibility.
    case accessibility = "ax"
    /// Listen-only event tap readiness and shutdown. Needs Input Monitoring
    /// and `SWOOP_ALLOW_LIVE_INPUT=1`.
    case takeover
    /// One Accessibility focus change inside the fixture, read back by facts.
    /// Implies `ax` and `takeover` (the gate refuses without observation).
    case focus
    /// One ScreenCaptureKit stream of the fixture window only. Needs Screen Recording.
    case capture

    static func < (lhs: Self, rhs: Self) -> Bool {
        allCases.firstIndex(of: lhs)! < allCases.firstIndex(of: rhs)!
    }

    var implied: Set<CheckGroup> {
        switch self {
        case .focus: [.focus, .accessibility, .takeover]
        default: [self]
        }
    }
}

/// Opt-in switches, read once from the arguments and environment. Nothing
/// here touches a permission or another process.
struct IntegrationConfiguration: Equatable, Sendable {
    static let enableVariable = "SWOOP_INTEGRATION"
    static let liveInputVariable = "SWOOP_ALLOW_LIVE_INPUT"
    static let checksVariable = "SWOOP_INTEGRATION_CHECKS"
    static let strictVariable = "SWOOP_INTEGRATION_STRICT"

    enum Mode: Equatable, Sendable {
        /// Print the checks and gates, launch nothing.
        case list
        /// The master gate is off: report disabled and exit successfully.
        case disabled
        case run(fixtureApp: String)
    }

    var mode: Mode
    var liveInputAllowed: Bool
    var strict: Bool
    var groups: Set<CheckGroup>

    enum Problem: Error, Equatable, Sendable {
        case unknownArgument(String)
        case missingFixturePath
        case unknownCheck(String)
        case emptySelection
    }

    static let usage = """
        usage: SwoopIntegration --fixture <path/to/SwoopFixture.app>
               SwoopIntegration --list

        Opt-in live checks against a newly launched SwoopFixture process only.
        Environment:
          \(enableVariable)=1           required; otherwise every check is skipped
          \(liveInputVariable)=1      allow the listen-only event tap (takeover, focus)
          \(checksVariable)=ax,takeover,focus,capture   subset (default: all)
          \(strictVariable)=1    treat skipped checks as failures
        Nothing here prompts for a permission. Missing permissions skip checks.
        """

    static func parse(arguments: [String], environment: [String: String]) -> Result<Self, Problem> {
        var fixture: String?
        var list = false
        var index = 0
        while index < arguments.count {
            let argument = arguments[index]
            switch argument {
            case "--list":
                list = true
            case "--fixture":
                guard index + 1 < arguments.count, !arguments[index + 1].isEmpty else { return .failure(.missingFixturePath) }
                fixture = arguments[index + 1]
                index += 1
            default:
                return .failure(.unknownArgument(argument))
            }
            index += 1
        }

        var groups = Set(CheckGroup.allCases)
        if let raw = environment[checksVariable]?.trimmingCharacters(in: .whitespaces), !raw.isEmpty {
            groups = []
            for name in raw.split(separator: ",").map({ $0.trimmingCharacters(in: .whitespaces) }) where !name.isEmpty {
                guard let group = CheckGroup(rawValue: name) else { return .failure(.unknownCheck(name)) }
                groups.formUnion(group.implied)
            }
            if groups.isEmpty { return .failure(.emptySelection) }
        }

        let mode: Mode
        if list {
            mode = .list
        } else if environment[enableVariable] != "1" {
            mode = .disabled
        } else if let fixture {
            mode = .run(fixtureApp: fixture)
        } else {
            return .failure(.missingFixturePath)
        }
        return .success(Self(
            mode: mode,
            liveInputAllowed: environment[liveInputVariable] == "1",
            strict: environment[strictVariable] == "1",
            groups: groups
        ))
    }
}
