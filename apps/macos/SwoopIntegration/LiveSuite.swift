import CoreGraphics
import Foundation
import os
@preconcurrency import ScreenCaptureKit
import SwoopKit

/// The live checks, in order: launch → Accessibility scope and queries →
/// Guide commands → takeover readiness → one focus change → Act commands →
/// window capture → teardown → the 200-row stress fixture.
///
/// Every check targets only a fixture this suite launched. The only effect
/// is setting `AXFocused` on fixture controls through the gated service or
/// the command engine. No keyboard or pointer events are posted, no menu is
/// opened, nothing is scrolled, no text is inserted (the one insertion the
/// engine proposes is rejected at its approval), nothing is sent over the
/// network and nothing is written to disk.
@MainActor
final class LiveSuite {
    private let configuration: IntegrationConfiguration
    private let fixtureApp: String
    private let report: IntegrationReport
    private let permissions: PermissionState

    private let gate = DispatchGate()
    private let service: SystemAccessibilityService
    private var monitor: TakeoverMonitor?
    private var fixture: FixtureProcess?
    private var window: WindowDescriptor?
    private var geometry: AccessibilityGeometry?
    private var searchFieldID: UInt64?
    private var secureFieldID: UInt64?
    /// Focus-capable, non-secure, enabled elements other than the search field.
    private var otherFocusableIDs: [UInt64] = []
    private var generation: UInt64 = 0
    private var nextActionID: UInt64 = 1

    /// Window-local offset of the fixture's content view (the title bar),
    /// measured from the search field in the snapshot.
    private var contentOffset: CGPoint?

    /// Expected fixture geometry (FixtureLayout v2), content points with a top-left origin.
    private enum Layout {
        static let searchField = CGRect(x: 20, y: 20, width: 360, height: 28)
        static let firstSave = CGRect(x: 400, y: 20, width: 100, height: 28)
        static let secondSave = CGRect(x: 510, y: 20, width: 100, height: 28)
        static let list = CGRect(x: 20, y: 70, width: 360, height: 400)
        /// The Settings tile: the custom surface origin plus the tile frame.
        static let settingsTile = CGRect(x: 415, y: 180, width: 100, height: 100)
    }
    private static let tolerance: CGFloat = 2

    /// Every check name, in report order.
    static let checkNames = [
        "fixture.launch", "ax.scope.ownProcess", "ax.scope", "ax.snapshot",
        "ax.guide.search", "ax.guide.focusSearch", "ax.guide.clickSave", "ax.guide.scroll", "ax.guide.settings", "ax.guide.searchAndType",
        "ax.facts.secure", "ax.dispatch.withoutObservation", "takeover.ready",
        "ax.focus", "ax.dispatch.duplicate", "ax.dispatch.cancelled", "ax.dispatch.secure",
        "act.clickSave", "act.searchAndType", "capture.window", "teardown",
        "stress.launch", "stress.snapshot", "stress.guide.search", "stress.guide.clickSave", "stress.teardown",
    ]

    init(configuration: IntegrationConfiguration, fixtureApp: String, report: IntegrationReport, permissions: PermissionState) {
        self.configuration = configuration
        self.fixtureApp = fixtureApp
        self.report = report
        self.permissions = permissions
        self.service = SystemAccessibilityService(gate: gate)
    }

    private func runs(_ group: CheckGroup) -> Bool { configuration.groups.contains(group) }

    func run() async {
        guard await launchFixture() else { return }
        await accessibilityChecks()
        await takeoverReadiness()
        await focusChecks()
        await actChecks()
        await captureCheck()
        await teardown()
        await stressChecks()
    }

    // MARK: Launch

    private func launchFixture() async -> Bool {
        switch await FixtureProcess.launch(appPath: fixtureApp) {
        case .failure(let problem):
            report.record("fixture.launch", .fail(problem.description))
            return false
        case .success(let launched):
            fixture = launched
        }
        switch await fixture!.window() {
        case .failure(let problem):
            report.record("fixture.launch", .fail(problem.description))
            await teardown()
            return false
        case .success(let found):
            window = found
            geometry = AccessibilityGeometry(revision: 1, frame: found.bounds)
            report.record("fixture.launch", .pass("new process, one window \(Int(found.bounds.width))×\(Int(found.bounds.height)) pt"))
            return true
        }
    }

    // MARK: Accessibility

    private func accessibilityChecks() async {
        let names = ["ax.scope.ownProcess", "ax.scope", "ax.snapshot"] + Self.guideChecks.map(\.name)
            + ["ax.facts.secure", "ax.dispatch.withoutObservation"]
        guard runs(.accessibility) else { return names.forEach { report.record($0, .skip("not selected")) } }
        guard permissions.accessibility else {
            return names.forEach { report.record($0, .skip(PermissionState.missing("Accessibility"))) }
        }
        guard let window, let geometry, let fixture else { return }

        // The service must refuse to scope this process.
        let own = WindowDescriptor(windowNumber: window.windowNumber, processID: getpid(), applicationName: "self", title: nil, bounds: window.bounds)
        switch await service.beginScope(for: own, geometryRevision: 1) {
        case .failure(.ownProcess): report.record("ax.scope.ownProcess", .pass())
        case .failure(let failure): report.record("ax.scope.ownProcess", .fail("expected ownProcess, got \(failure)"))
        case .success: report.record("ax.scope.ownProcess", .fail("scoped its own process"))
        }

        switch await service.beginScope(for: window, geometryRevision: geometry.revision) {
        case .failure(let failure):
            report.record("ax.scope", .fail("\(failure)"))
        case .success(let scope):
            if scope.processID == fixture.processID, scope.windowNumber == window.windowNumber {
                report.record("ax.scope", .pass())
            } else {
                report.record("ax.scope", .fail("scope does not name the fixture window"))
                await service.endScope()
            }
        }
        guard report.passed("ax.scope") else {
            for name in names.dropFirst(2) { report.record(name, .skip("requires ax.scope")) }
            return
        }

        await snapshotCheck(geometry: geometry)
        await guideChecks(window: window, geometry: geometry)
        await secureFactsCheck(geometry: geometry)
        await refusalWithoutObservation(geometry: geometry)
    }

    // MARK: Commands

    /// One request through the real command engine and what it must produce.
    private struct CommandCheck {
        struct Target {
            var role: AccessibilityRole
            /// Layout rectangle (content points), offset by the title bar before comparing.
            var frame: CGRect
            var direction: AccessibilityScrollDirection? = nil
        }

        var name: String
        var request: String
        var intent: CommandIntent
        var effect: CommandEffect
        var reason: CommandReason
        /// The drawable highlight required; nil requires no highlight.
        var highlight: Target?
        /// Layout rectangles of the candidates offered (any order); nil skips the check.
        var candidates: [CGRect]? = nil
    }

    /// Guide requests against the standard fixture: each must resolve from a
    /// complete snapshot to exactly the documented control, or to the
    /// ambiguity between the two Save buttons.
    private static let guideChecks: [CommandCheck] = [
        CommandCheck(name: "ax.guide.search", request: "show me the search field", intent: .showSearchField,
                     effect: .highlight, reason: .located, highlight: .init(role: .searchField, frame: Layout.searchField)),
        CommandCheck(name: "ax.guide.focusSearch", request: "focus search", intent: .focusSearch,
                     effect: .highlight, reason: .guideOnly, highlight: .init(role: .searchField, frame: Layout.searchField)),
        CommandCheck(name: "ax.guide.clickSave", request: "click save", intent: .click,
                     effect: .clarify, reason: .ambiguous, highlight: nil, candidates: [Layout.firstSave, Layout.secondSave]),
        CommandCheck(name: "ax.guide.scroll", request: "scroll down", intent: .scroll,
                     effect: .highlight, reason: .guideOnly, highlight: .init(role: .scrollArea, frame: Layout.list, direction: .down)),
        CommandCheck(name: "ax.guide.settings", request: "find the settings icon", intent: .findSettings,
                     effect: .highlight, reason: .located, highlight: .init(role: .button, frame: Layout.settingsTile)),
        CommandCheck(name: "ax.guide.searchAndType", request: "find search and type swoop", intent: .findSearchAndType,
                     effect: .highlight, reason: .guideOnly, highlight: .init(role: .searchField, frame: Layout.searchField)),
    ]

    /// Why a request could not be observed.
    private struct CommandProblem: Error {
        var text: String
        init(_ text: String) { self.text = text }
    }

    /// What one request produced.
    private struct Observation {
        var status: CommandStatus
        var highlight: CommandHighlight?
        var candidates: [CommandCandidate]
        /// The approval the engine asked for, if any (already answered).
        var approval: CommandApproval?
    }

    /// Starts a fresh session on its own service and gate, submits `request`
    /// and waits for its outcome. Guide sessions have no input monitor, so
    /// nothing can be dispatched. Act sessions get their own listen-only
    /// monitor; a pending approval is always rejected, never approved.
    private func observe(_ request: String, intent: CommandIntent, mode: CommandMode,
                         window: WindowDescriptor, geometry: AccessibilityGeometry) async -> Result<Observation, CommandProblem> {
        let gate = DispatchGate()
        let service = SystemAccessibilityService(gate: gate)
        let monitor = mode == .act ? TakeoverMonitor(source: EventTapInputSource(), gate: gate) : nil
        defer { monitor?.stop() }
        guard let session = try? CommandSession(accessibility: service, gate: gate, takeover: monitor) else {
            return .failure(CommandProblem("command engine unavailable"))
        }
        defer { session.shutdown() }
        var capabilities = CapabilitySnapshot()
        capabilities[.targetSelection] = .available
        capabilities[.overlayPositioning] = .available
        guard await session.start(target: window, geometry: geometry, capabilities: capabilities) else {
            return .failure(CommandProblem("could not start a session (\(session.status.reason))"))
        }
        if mode == .act {
            session.setMode(.act)
            guard session.status.mode == .act else {
                return .failure(CommandProblem("Act unavailable (\(session.status.reason), \(session.status.capability.map { "\($0)" } ?? "no capability"))"))
            }
        }
        session.submit(request)
        await Self.settle(session, intent: intent)
        var approval: CommandApproval?
        if let pending = session.approval {
            approval = pending
            session.reject(pending)
            await Self.settle(session, intent: intent)
        }
        return .success(Observation(status: session.status, highlight: session.highlight, candidates: session.candidates, approval: approval))
    }

    /// Waits until the request finished (or asks for approval), at most 5 s.
    private static func settle(_ session: CommandSession, intent: CommandIntent) async {
        let deadline = ContinuousClock.now + .seconds(5)
        while ContinuousClock.now < deadline {
            if session.approval != nil { return }
            if !session.status.isBusy, session.status.intent == intent, session.status.reason != .none { return }
            try? await Task.sleep(for: .milliseconds(10))
        }
    }

    /// Problems with an observation against `check`; empty when it passes.
    private func problems(_ observation: Observation, _ check: CommandCheck, geometry: AccessibilityGeometry, offset: CGPoint) -> [String] {
        var problems: [String] = []
        let status = observation.status
        if status.intent != check.intent { problems.append("intent \(status.intent), expected \(check.intent)") }
        if status.effect != check.effect { problems.append("effect \(status.effect), expected \(check.effect)") }
        if status.reason != check.reason { problems.append("reason \(status.reason), expected \(check.reason)") }
        if status.effectUncertain { problems.append("an effect may have happened") }
        if let failure = status.accessibilityFailure { problems.append("accessibility \(failure)") }
        switch (check.highlight, observation.highlight) {
        case (nil, nil):
            break
        case (nil, .some):
            problems.append("unexpected highlight")
        case (.some, nil):
            problems.append("no highlight")
        case (let target?, let highlight?):
            if highlight.textOnly { problems.append("highlight is text only") }
            if highlight.geometryRevision != geometry.revision || highlight.windowFrame != geometry.frame {
                problems.append("highlight not drawable for the current geometry")
            }
            if highlight.role != target.role { problems.append("highlight role \(highlight.role.map { "\($0)" } ?? "none"), expected \(target.role)") }
            if highlight.direction != target.direction { problems.append("highlight direction differs") }
            if !Self.matches(highlight.bounds, target.frame, offset: offset) {
                problems.append("highlight at \(Self.describe(highlight.bounds)), expected \(Self.describe(target.frame.offsetBy(dx: offset.x, dy: offset.y)))")
            }
        }
        if let expected = check.candidates {
            let found = observation.candidates
            let matched = expected.allSatisfy { frame in found.contains { $0.role == .button && Self.matches($0.bounds, frame, offset: offset) } }
            if found.count != expected.count || !matched {
                problems.append("candidates \(found.map { Self.describe($0.bounds) }), expected \(expected.count) at the documented frames")
            }
        }
        return problems
    }

    private func guideChecks(window: WindowDescriptor, geometry: AccessibilityGeometry) async {
        guard let offset = contentOffset else {
            return Self.guideChecks.forEach { report.record($0.name, .skip("no unique search field in snapshot")) }
        }
        for check in Self.guideChecks {
            switch await observe(check.request, intent: check.intent, mode: .guide, window: window, geometry: geometry) {
            case .failure(let problem):
                report.record(check.name, .fail(problem.text))
            case .success(let observation):
                var found = problems(observation, check, geometry: geometry, offset: offset)
                if observation.approval != nil { found.append("Guide asked for an approval") }
                report.record(check.name, found.isEmpty
                    ? .pass("\"\(check.request)\": \(check.effect) (\(check.reason))")
                    : .fail(found.joined(separator: "; ")))
            }
        }
    }

    private static func matches(_ bounds: CGRect, _ layout: CGRect, offset: CGPoint) -> Bool {
        let expected = layout.offsetBy(dx: offset.x, dy: offset.y)
        return abs(bounds.minX - expected.minX) <= tolerance && abs(bounds.minY - expected.minY) <= tolerance
            && abs(bounds.width - expected.width) <= tolerance && abs(bounds.height - expected.height) <= tolerance
    }

    private static func describe(_ rect: CGRect) -> String {
        "(\(Int(rect.minX)), \(Int(rect.minY)), \(Int(rect.width))×\(Int(rect.height)))"
    }

    private static func describe(_ incompleteness: AccessibilityIncompleteness) -> String {
        let names: [(AccessibilityIncompleteness, String)] = [
            (.elementCap, "elementCap"), (.depthCap, "depthCap"), (.childrenTruncated, "childrenTruncated"),
            (.timeBudget, "timeBudget"), (.unreadableSubtree, "unreadableSubtree"), (.cancelled, "cancelled"),
            (.unrelatedBranch, "unrelatedBranch"),
        ]
        let present = names.filter { incompleteness.contains($0.0) }.map(\.1)
        return present.isEmpty ? "complete" : "incomplete \(incompleteness.rawValue): " + present.joined(separator: ",")
    }

    private func snapshotCheck(geometry: AccessibilityGeometry) async {
        let snapshot: AccessibilitySnapshot
        switch await service.snapshot(generation: generation, geometry: geometry) {
        case .failure(let failure):
            return report.record("ax.snapshot", .fail("\(failure)"))
        case .success(let value):
            snapshot = value
        }
        let elements = snapshot.elements
        let searchFields = elements.filter { $0.role == .searchField }
        let secure = elements.filter(\.isSecure)
        let buttons = elements.filter { $0.role == .button }.count
        let menuButtons = elements.filter { $0.role == .menuButton }.count
        let saves = elements.filter { $0.role == .button && $0.label == "Save" }.count
        let settings = elements.filter { $0.role == .button && $0.label == "Settings" && $0.isEnabled && $0.isVisible }.count
        let scrollAreas = elements.filter { $0.role == .scrollArea && $0.actions.contains(.scroll) }.count
        searchFieldID = searchFields.count == 1 ? searchFields[0].id : nil
        secureFieldID = secure.count == 1 ? secure[0].id : nil
        otherFocusableIDs = elements.filter {
            $0.id != searchFieldID && !$0.isSecure && $0.isEnabled && $0.isVisible && $0.actions.contains(.focus)
        }.map(\.id)

        var problems: [String] = []
        // The standard fixture fits one bounded query: anything less cannot
        // prove the uniqueness Guide and Act rely on.
        if !snapshot.isComplete { problems.append(Self.describe(snapshot.incompleteness)) }
        if elements.isEmpty { problems.append("no elements") }
        if searchFields.count != 1 { problems.append("expected 1 search field, found \(searchFields.count)") }
        if secure.count != 1 { problems.append("expected 1 secure field, found \(secure.count)") }
        if secure.contains(where: { $0.label != nil }) { problems.append("secure field carries a label") }
        if buttons < 2 { problems.append("expected ≥ 2 buttons, found \(buttons)") }
        if menuButtons < 1 { problems.append("expected ≥ 1 menu button (Filters), found \(menuButtons)") }
        if saves != 2 { problems.append("expected 2 Save buttons, found \(saves)") }
        if settings != 1 { problems.append("expected 1 enabled, visible Settings button, found \(settings)") }
        if scrollAreas != 1 { problems.append("expected 1 scrollable list, found \(scrollAreas)") }
        if let field = searchFields.first {
            let bounds = field.bounds
            let expected = Layout.searchField
            // Window-local: x and width match the layout; y adds the title bar.
            if abs(bounds.minX - expected.minX) > Self.tolerance || abs(bounds.width - expected.width) > Self.tolerance
                || bounds.minY < expected.minY - Self.tolerance || bounds.minY > expected.minY + 64 {
                problems.append("search field bounds (\(Int(bounds.minX)), \(Int(bounds.minY)), \(Int(bounds.width))×\(Int(bounds.height))) differ from layout")
            }
            if !field.isVisible || !field.isEnabled { problems.append("search field not visible and enabled") }
            contentOffset = CGPoint(x: bounds.minX - expected.minX, y: bounds.minY - expected.minY)
        }
        let windowRect = CGRect(origin: .zero, size: geometry.frame.size).insetBy(dx: -Self.tolerance, dy: -Self.tolerance)
        let outside = elements.filter { $0.isVisible && !$0.bounds.intersects(windowRect) }.count
        if outside > 0 { problems.append("\(outside) visible elements outside the window") }

        let detail = "\(elements.count) elements, \(buttons) buttons, \(menuButtons) menu buttons, " + Self.describe(snapshot.incompleteness)
        report.record("ax.snapshot", problems.isEmpty ? .pass(detail) : .fail(problems.joined(separator: "; ")))
    }

    private func secureFactsCheck(geometry: AccessibilityGeometry) async {
        guard let secureFieldID else { return report.record("ax.facts.secure", .skip("no unique secure field in snapshot")) }
        switch await service.facts(for: secureFieldID, content: [.value, .selection], geometry: geometry) {
        case .failure(let failure):
            report.record("ax.facts.secure", .fail("\(failure)"))
        case .success(let facts):
            if facts.isSecure, facts.value == nil, facts.selection == nil {
                report.record("ax.facts.secure", .pass("value and selection not read"))
            } else {
                report.record("ax.facts.secure", .fail("secure field content was read or field not marked secure"))
            }
        }
    }

    /// With no input observer running, even an authorized focus must refuse.
    private func refusalWithoutObservation(geometry: AccessibilityGeometry) async {
        let name = "ax.dispatch.withoutObservation"
        guard let searchFieldID else { return report.record(name, .skip("no unique search field in snapshot")) }
        guard case .success(let authorized) = await service.facts(for: searchFieldID, content: [], geometry: geometry) else {
            return report.record(name, .fail("facts unavailable"))
        }
        let outcome = await perform(.focus, elementID: searchFieldID, authorized: authorized, geometry: geometry).outcome
        report.record(name, outcome == .notPerformed(.inputObservationUnavailable)
            ? .pass("refused: inputObservationUnavailable")
            : .fail("expected refusal inputObservationUnavailable, got \(outcome)"))
    }

    // MARK: Takeover

    private func takeoverReadiness() async {
        let name = "takeover.ready"
        guard runs(.takeover) else { return report.record(name, .skip("not selected")) }
        guard configuration.liveInputAllowed else {
            return report.record(name, .skip("set \(IntegrationConfiguration.liveInputVariable)=1 to start the listen-only event tap"))
        }
        guard permissions.inputMonitoring else { return report.record(name, .skip(PermissionState.missing("Input Monitoring"))) }
        guard let fixture else { return }

        // Listen-only. Signals are never consumed or printed by this harness.
        let monitor = TakeoverMonitor(source: EventTapInputSource(), gate: gate)
        self.monitor = monitor
        let started = monitor.start(targetProcessID: fixture.processID)
        var problems: [String] = []
        if !started { problems.append("monitor did not start") }
        if monitor.status != .available { problems.append("status \(monitor.status)") }
        if !monitor.isReliable || !gate.state.isInputObservationReliable { problems.append("observation not reliable") }
        if permissions.accessibility, report.passed("ax.scope") {
            guard let geometry else { return report.record(name, .fail("missing scoped window geometry")) }
            let capabilities = await service.capabilityReport(geometry: geometry, takeover: monitor.status)
            let rows = [capabilities.semanticAccess, capabilities.focusTracking, capabilities.targetVerification,
                        capabilities.nativeEffects, capabilities.takeoverDetection]
            if rows.contains(where: { $0 != .available }) { problems.append("capability rows not all available") }
        }
        report.record(name, problems.isEmpty ? .pass("event tap running, gate observation reliable") : .fail(problems.joined(separator: "; ")))
    }

    // MARK: Focus

    private func focusChecks() async {
        let names = ["ax.focus", "ax.dispatch.duplicate", "ax.dispatch.cancelled", "ax.dispatch.secure"]
        guard runs(.focus) else { return names.forEach { report.record($0, .skip("not selected")) } }
        guard report.passed("ax.scope"), report.passed("takeover.ready") else {
            return names.forEach { report.record($0, .skip("requires ax.scope and takeover.ready")) }
        }
        guard let geometry, let searchFieldID else {
            return names.forEach { report.record($0, .skip("no unique search field in snapshot")) }
        }

        // If the search field already has focus, move focus to another fixture
        // control first so the final readback proves a change.
        var lastActionID: UInt64?
        if case .success(let before) = await service.facts(for: searchFieldID, content: [], geometry: geometry),
           before.focus == .element(searchFieldID), let other = otherFocusableIDs.first {
            if case .interrupted = await focus(other, geometry: geometry) {
                return names.forEach { report.record($0, .skip("physical input kept cancelling the gate (takeover worked); retry without touching the Mac")) }
            }
        }
        switch await focus(searchFieldID, geometry: geometry) {
        case .interrupted:
            return names.forEach { report.record($0, .skip("physical input kept cancelling the gate (takeover worked); retry without touching the Mac")) }
        case .failed(let reason):
            report.record("ax.focus", .fail(reason))
        case .performed(let actionID):
            lastActionID = actionID
            switch await service.facts(for: searchFieldID, content: [], geometry: geometry) {
            case .success(let after) where after.focus == .element(searchFieldID):
                report.record("ax.focus", .pass("focus read back on the search field"))
            case .success(let after):
                report.record("ax.focus", .fail("focus after dispatch is \(Self.describe(after.focus)), not the search field"))
            case .failure(let failure):
                report.record("ax.focus", .fail("readback failed: \(failure)"))
            }
        }

        await duplicateCheck(actionID: lastActionID, elementID: searchFieldID, geometry: geometry)
        await cancelledCheck(elementID: searchFieldID, geometry: geometry)
        await secureRefusalCheck(geometry: geometry)
    }

    private enum FocusResult { case performed(actionID: UInt64), interrupted, failed(String) }

    /// Arms a fresh generation, authorizes from fresh facts and performs one
    /// focus. Retries (new generation and action ID) only when physical input
    /// cancelled the gate, at most three times.
    private func focus(_ elementID: UInt64, geometry: AccessibilityGeometry) async -> FocusResult {
        for _ in 0..<3 {
            generation += 1
            guard gate.arm(generation: generation, phase: .acting) else { return .failed("gate refused to arm") }
            defer { gate.disarm(generation: generation) }
            guard case .success(let authorized) = await service.facts(for: elementID, content: [], geometry: geometry) else {
                return .failed("facts unavailable before dispatch")
            }
            let dispatched = await perform(.focus, elementID: elementID, authorized: authorized, geometry: geometry)
            switch dispatched.outcome {
            case .submitted(error: nil):
                return .performed(actionID: dispatched.actionID)
            case .submitted(error: let error?):
                return .failed("submitted with error \(error)")
            case .notPerformed(.cancelled) where gate.state.cancellation == .userInput:
                try? await Task.sleep(for: .milliseconds(500))
                continue
            case .notPerformed(let refusal):
                return .failed("refused: \(refusal)")
            }
        }
        return .interrupted
    }

    /// The same action ID must never dispatch twice.
    private func duplicateCheck(actionID: UInt64?, elementID: UInt64, geometry: AccessibilityGeometry) async {
        let name = "ax.dispatch.duplicate"
        guard let actionID else { return report.record(name, .skip("requires a performed focus")) }
        generation += 1
        gate.arm(generation: generation, phase: .acting)
        defer { gate.disarm(generation: generation) }
        guard case .success(let authorized) = await service.facts(for: elementID, content: [], geometry: geometry) else {
            return report.record(name, .fail("facts unavailable"))
        }
        let request = NativeDispatchRequest(generation: generation, actionID: actionID, elementID: elementID,
                                            primitive: .focus, geometry: geometry, authorized: authorized)
        let outcome = await service.perform(request).outcome
        report.record(name, outcome == .notPerformed(.duplicateAction) ? .pass() : .fail("expected duplicateAction, got \(outcome)"))
    }

    /// A cancelled generation must refuse before any effect.
    private func cancelledCheck(elementID: UInt64, geometry: AccessibilityGeometry) async {
        let name = "ax.dispatch.cancelled"
        generation += 1
        gate.arm(generation: generation, phase: .acting)
        guard case .success(let authorized) = await service.facts(for: elementID, content: [], geometry: geometry) else {
            return report.record(name, .fail("facts unavailable"))
        }
        gate.cancel(.requested)
        let outcome = await perform(.focus, elementID: elementID, authorized: authorized, geometry: geometry).outcome
        report.record(name, outcome == .notPerformed(.cancelled) ? .pass() : .fail("expected cancelled, got \(outcome)"))
    }

    /// Secure fields are never a dispatch target, even when armed.
    private func secureRefusalCheck(geometry: AccessibilityGeometry) async {
        let name = "ax.dispatch.secure"
        guard let secureFieldID else { return report.record(name, .skip("no unique secure field in snapshot")) }
        generation += 1
        gate.arm(generation: generation, phase: .acting)
        defer { gate.disarm(generation: generation) }
        guard case .success(let authorized) = await service.facts(for: secureFieldID, content: [], geometry: geometry) else {
            return report.record(name, .fail("facts unavailable"))
        }
        let outcome = await perform(.focus, elementID: secureFieldID, authorized: authorized, geometry: geometry).outcome
        switch outcome {
        case .notPerformed(.secureField): report.record(name, .pass())
        case .notPerformed(.cancelled) where gate.state.cancellation == .userInput:
            report.record(name, .skip("physical input cancelled the gate (takeover worked)"))
        default: report.record(name, .fail("expected secureField, got \(outcome)"))
        }
    }

    private func perform(_ primitive: NativePrimitive, elementID: UInt64, authorized: AccessibilityFacts, geometry: AccessibilityGeometry) async -> NativeDispatchReport {
        let actionID = nextActionID
        nextActionID += 1
        return await service.perform(NativeDispatchRequest(generation: gate.state.generation, actionID: actionID, elementID: elementID,
                                                           primitive: primitive, geometry: geometry, authorized: authorized))
    }

    private static func describe(_ focus: AccessibilityFocus) -> String {
        switch focus {
        case .element: "another element"
        case .outsideScope: "outside the window"
        case .unknown: "unknown"
        }
    }

    // MARK: Act

    /// Act resolution through the real engine with its own listen-only
    /// monitor. "click save" must stop at the ambiguity without any effect.
    /// "find search and type" may focus the search field (the only effect
    /// this suite allows) and must then ask to approve the insertion into
    /// exactly that field; the approval is rejected and the field stays empty.
    private func actChecks() async {
        let names = ["act.clickSave", "act.searchAndType"]
        guard runs(.focus) else { return names.forEach { report.record($0, .skip("not selected")) } }
        guard report.passed("ax.scope"), report.passed("takeover.ready") else {
            return names.forEach { report.record($0, .skip("requires ax.scope and takeover.ready")) }
        }
        guard let window, let geometry, let offset = contentOffset, let searchFieldID else {
            return names.forEach { report.record($0, .skip("no unique search field in snapshot")) }
        }

        let ambiguity = CommandCheck(name: "act.clickSave", request: "click save", intent: .click, effect: .clarify, reason: .ambiguous,
                                     highlight: nil, candidates: [Layout.firstSave, Layout.secondSave])
        switch await observe(ambiguity.request, intent: ambiguity.intent, mode: .act, window: window, geometry: geometry) {
        case .failure(let problem):
            report.record(ambiguity.name, .fail(problem.text))
        case .success(let observation) where observation.status.reason == .interrupted:
            report.record(ambiguity.name, .skip("physical input interrupted the request (takeover worked)"))
        case .success(let observation):
            var found = problems(observation, ambiguity, geometry: geometry, offset: offset)
            if observation.approval != nil { found.append("asked for an approval instead of clarifying") }
            report.record(ambiguity.name, found.isEmpty ? .pass("ambiguous in Act: asked which Save, nothing performed") : .fail(found.joined(separator: "; ")))
        }

        let name = "act.searchAndType"
        switch await observe("find search and type swoop", intent: .findSearchAndType, mode: .act, window: window, geometry: geometry) {
        case .failure(let problem):
            report.record(name, .fail(problem.text))
        case .success(let observation) where observation.status.reason == .interrupted:
            report.record(name, .skip("physical input interrupted the request (takeover worked)"))
        case .success(let observation):
            var found: [String] = []
            if let approval = observation.approval {
                if approval.kind != .action(.insertText, direction: nil) { found.append("approval is not for text insertion") }
                if approval.text != "swoop" { found.append("approval does not show the literal") }
                if !(approval.bounds.map { Self.matches($0, Layout.searchField, offset: offset) } ?? false) {
                    found.append("approval does not target the search field")
                }
            } else {
                found.append("no insertion approval (\(observation.status.effect), \(observation.status.reason))")
            }
            if observation.status.reason != .approvalRejected { found.append("ended with \(observation.status.reason), expected approvalRejected") }
            switch await service.facts(for: searchFieldID, content: [.value], geometry: geometry) {
            case .success(let facts) where (facts.value ?? "").isEmpty: break
            case .success: found.append("the search field changed")
            case .failure(let failure): found.append("search field unreadable afterwards: \(failure)")
            }
            report.record(name, found.isEmpty ? .pass("resolved to the search field, insertion approval rejected, field unchanged") : .fail(found.joined(separator: "; ")))
        }
    }

    // MARK: Stress

    /// A fresh fixture with 200 list rows exceeds one bounded query. The
    /// snapshot must say so, the user's request must still get the one
    /// visible search field (marked as possibly not unique), and a label
    /// match must never be claimed unique or ambiguous.
    private func stressChecks() async {
        let names = ["stress.launch", "stress.snapshot", "stress.guide.search", "stress.guide.clickSave", "stress.teardown"]
        guard runs(.accessibility) else { return names.forEach { report.record($0, .skip("not selected")) } }
        guard permissions.accessibility else {
            return names.forEach { report.record($0, .skip(PermissionState.missing("Accessibility"))) }
        }

        let stress: FixtureProcess
        switch await FixtureProcess.launch(appPath: fixtureApp, variant: .stressList) {
        case .failure(let problem):
            report.record("stress.launch", .fail(problem.description))
            return names.dropFirst().forEach { report.record($0, .skip("requires stress.launch")) }
        case .success(let launched):
            stress = launched
        }
        let gate = DispatchGate()
        let service = SystemAccessibilityService(gate: gate)
        await stressBody(stress, service: service)
        await service.endScope()
        gate.end()
        let exited = await stress.terminate()
        report.record("stress.teardown", exited ? .pass("stress fixture exited") : .fail("stress fixture did not exit"))
    }

    private func stressBody(_ stress: FixtureProcess, service: SystemAccessibilityService) async {
        let rest = ["stress.snapshot", "stress.guide.search", "stress.guide.clickSave"]
        let window: WindowDescriptor
        switch await stress.window() {
        case .failure(let problem):
            report.record("stress.launch", .fail(problem.description))
            return rest.forEach { report.record($0, .skip("requires stress.launch")) }
        case .success(let found):
            window = found
        }
        let geometry = AccessibilityGeometry(revision: 1, frame: window.bounds)
        guard case .success = await service.beginScope(for: window, geometryRevision: geometry.revision) else {
            report.record("stress.launch", .fail("could not scope the stress fixture window"))
            return rest.forEach { report.record($0, .skip("requires stress.launch")) }
        }
        report.record("stress.launch", .pass("new process with --list-rows 200"))

        guard case .success(let snapshot) = await service.snapshot(generation: 1, geometry: geometry) else {
            report.record("stress.snapshot", .fail("snapshot failed"))
            return rest.dropFirst().forEach { report.record($0, .skip("requires stress.snapshot")) }
        }
        let searchFields = snapshot.elements.filter { $0.role == .searchField }
        var problems: [String] = []
        if snapshot.isComplete || snapshot.incompleteness.isDisjoint(with: [.elementCap, .childrenTruncated]) {
            problems.append("expected the 200-row list to exhaust the query, got \(Self.describe(snapshot.incompleteness))")
        }
        if searchFields.count != 1 { problems.append("expected the search field among the elements seen, found \(searchFields.count)") }
        report.record("stress.snapshot", problems.isEmpty
            ? .pass("\(snapshot.elements.count) elements, \(Self.describe(snapshot.incompleteness))")
            : .fail(problems.joined(separator: "; ")))
        guard let field = searchFields.first, searchFields.count == 1 else {
            return rest.dropFirst().forEach { report.record($0, .skip("no unique search field in the stress snapshot")) }
        }
        let offset = CGPoint(x: field.bounds.minX - Layout.searchField.minX, y: field.bounds.minY - Layout.searchField.minY)

        let checks = [
            // The exact user request still gets a drawable highlight, marked
            // as found in an incomplete enumeration.
            CommandCheck(name: "stress.guide.search", request: "show me the search field", intent: .showSearchField,
                         effect: .highlight, reason: .incompleteEnumeration, highlight: .init(role: .searchField, frame: Layout.searchField)),
            // Never unique, never "ambiguous": the enumeration cannot tell.
            CommandCheck(name: "stress.guide.clickSave", request: "click save", intent: .click,
                         effect: .clarify, reason: .incompleteEnumeration, highlight: nil),
        ]
        for check in checks {
            switch await observe(check.request, intent: check.intent, mode: .guide, window: window, geometry: geometry) {
            case .failure(let problem):
                report.record(check.name, .fail(problem.text))
            case .success(let observation):
                let found = self.problems(observation, check, geometry: geometry, offset: offset)
                report.record(check.name, found.isEmpty
                    ? .pass("\"\(check.request)\": \(check.effect) (\(check.reason))")
                    : .fail(found.joined(separator: "; ")))
            }
        }
    }

    // MARK: Capture

    private func captureCheck() async {
        let name = "capture.window"
        guard runs(.capture) else { return report.record(name, .skip("not selected")) }
        // Preflight first: SCShareableContent would show the system prompt.
        guard permissions.screenRecording else { return report.record(name, .skip(PermissionState.missing("Screen Recording"))) }
        guard let window, let fixture else { return }

        let content: SCShareableContent
        do {
            content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        } catch {
            return report.record(name, .fail("shareable content unavailable"))
        }
        // Exactly the fixture's window, matched by number and owner PID.
        guard let scWindow = content.windows.first(where: {
            $0.windowID == window.windowNumber && $0.owningApplication?.processID == fixture.processID
        }) else {
            return report.record(name, .fail("fixture window not offered by ScreenCaptureKit"))
        }

        struct Counts { var samples = 0; var complete = 0; var width: UInt32 = 0; var height: UInt32 = 0; var stopped = false }
        let counts = OSAllocatedUnfairLock(initialState: Counts())
        let frames = LatestFrameStore()
        let capture = WindowCaptureService(window: scWindow, clock: SessionClock(), frames: frames, onSample: { sample in
            counts.withLock { counts in
                counts.samples += 1
                if sample.status == .complete, sample.pixelWidth > 0, sample.pixelHeight > 0 {
                    counts.complete += 1
                    counts.width = sample.pixelWidth
                    counts.height = sample.pixelHeight
                }
            }
        }, onStop: {
            counts.withLock { $0.stopped = true }
        })

        do {
            try await capture.startCapture()
        } catch {
            await capture.stopCapture()
            return report.record(name, .fail("stream did not start"))
        }
        _ = await FixtureProcess.poll(timeout: 5) { counts.withLock { $0.complete > 0 ? true : nil } }
        let retainedWhileRunning = frames.retainedCount
        await capture.stopCapture()
        let retainedAfterStop = frames.retainedCount
        let result = counts.withLock { $0 }

        var problems: [String] = []
        if result.complete == 0 { problems.append("no complete frame within 5 s (\(result.samples) samples)") }
        if max(result.width, result.height) > WindowCaptureService.maximumLongEdge { problems.append("output exceeds \(WindowCaptureService.maximumLongEdge) px") }
        if retainedWhileRunning > 2 { problems.append("\(retainedWhileRunning) buffers retained") }
        if retainedAfterStop != 0 { problems.append("\(retainedAfterStop) buffers retained after stop") }
        if result.stopped { problems.append("stream stopped by the system") }
        report.record(name, problems.isEmpty
            ? .pass("\(result.complete) complete frames, \(result.width)×\(result.height) px, buffers released")
            : .fail(problems.joined(separator: "; ")))
    }

    // MARK: Teardown

    private func teardown() async {
        var problems: [String] = []
        if let monitor {
            monitor.stop()
            if monitor.isReliable || gate.state.isInputObservationReliable { problems.append("observation still reliable after stop") }
        }
        gate.end()
        if gate.arm(generation: generation + 1, phase: .acting) { problems.append("gate re-armed after end") }

        if let searchFieldID, let geometry {
            await service.endScope()
            if case .success = await service.facts(for: searchFieldID, content: [], geometry: geometry) {
                problems.append("element resolved after endScope")
            }
        } else {
            await service.endScope()
        }

        if let fixture {
            let pid = fixture.processID
            if !(await fixture.terminate()) { problems.append("fixture did not exit") }
            let gone = await FixtureProcess.poll(timeout: 3) {
                WindowCatalog.onScreenWindows().contains { $0.processID == pid } ? nil : true
            }
            if gone != true { problems.append("fixture window still listed") }
            if let window, permissions.accessibility {
                switch await service.beginScope(for: window, geometryRevision: 2) {
                case .failure(.windowGone), .failure(.ownerChanged): break
                case .failure(let failure): problems.append("scope after quit: expected windowGone, got \(failure)")
                case .success: problems.append("scoped a window after the fixture quit")
                }
                await service.endScope()
            }
        }
        report.record("teardown", problems.isEmpty ? .pass("monitor stopped, gate ended, scope ended, fixture exited") : .fail(problems.joined(separator: "; ")))
    }
}
