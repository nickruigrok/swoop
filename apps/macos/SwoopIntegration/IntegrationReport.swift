import Foundation

/// The result of one check. Details carry check names, counts, enum cases and
/// geometry only: never labels, field values, window titles, pixels, key
/// codes or pointer positions.
enum CheckOutcome: Equatable, Sendable {
    case pass(String? = nil)
    case fail(String)
    case skip(String)
}

/// Prints one line per check as it completes, then a summary.
@MainActor
final class IntegrationReport {
    private(set) var passed = 0
    private(set) var failed = 0
    private(set) var skipped = 0
    private var outcomes: [String: CheckOutcome] = [:]

    func record(_ name: String, _ outcome: CheckOutcome) {
        outcomes[name] = outcome
        switch outcome {
        case .pass(let detail):
            passed += 1
            emit("PASS  \(name)" + (detail.map { " — \($0)" } ?? ""))
        case .fail(let reason):
            failed += 1
            emit("FAIL  \(name) — \(reason)")
        case .skip(let reason):
            skipped += 1
            emit("SKIP  \(name) — \(reason)")
        }
    }

    func passed(_ name: String) -> Bool {
        if case .pass = outcomes[name] { return true }
        return false
    }

    func note(_ text: String) { emit("      \(text)") }

    func summary(strict: Bool) -> Int32 {
        emit("")
        emit("integration: \(passed) passed, \(failed) failed, \(skipped) skipped" + (strict && skipped > 0 ? " (strict: skips fail)" : ""))
        if failed > 0 || (strict && skipped > 0) { return IntegrationExit.failed }
        return IntegrationExit.success
    }

    func emit(_ line: String) {
        print(line)
        fflush(stdout)
    }
}

enum IntegrationExit {
    static let success: Int32 = 0
    static let failed: Int32 = 1
    /// Bad arguments or an unsuitable session: nothing was launched.
    static let refused: Int32 = 2
    static let interrupted: Int32 = 130
}
