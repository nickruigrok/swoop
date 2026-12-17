import CoreGraphics
import Testing
@testable import SwoopKit

@Suite("Visual guidance privacy policy")
struct VisualPrivacyPolicyTests {
    let policy = VisualPrivacyPolicy(userExcludedBundleIdentifiers: ["dev.example.Vault"])
    let target = VisualFixture.target()

    private func checkIdentity(_ identity: VisualWindowIdentity?) throws(VisualGuidanceFailure) {
        try policy.check(identity: identity, target: target, ownProcessID: VisualFixture.ownPID, tolerance: 1)
    }

    @Test("Only the same, unchanged, ordinary window of an identified, allowed app passes")
    func identity() throws {
        try checkIdentity(VisualFixture.identity())
        try checkIdentity(VisualFixture.identity(frame: VisualFixture.frame.offsetBy(dx: 0.5, dy: -0.5)))
        #expect(throws: VisualGuidanceFailure.targetGone) { try checkIdentity(nil) }
        #expect(throws: VisualGuidanceFailure.targetChanged) { try checkIdentity(VisualFixture.identity(pid: 701)) }
        #expect(throws: VisualGuidanceFailure.geometryChanged) { try checkIdentity(VisualFixture.identity(frame: VisualFixture.frame.offsetBy(dx: 3, dy: 0))) }
        #expect(throws: VisualGuidanceFailure.geometryChanged) {
            try checkIdentity(VisualFixture.identity(frame: CGRect(origin: VisualFixture.frame.origin, size: CGSize(width: 820, height: 500))))
        }
        #expect(throws: VisualGuidanceFailure.ineligibleWindow) { try checkIdentity(VisualFixture.identity(layer: 25)) }
        #expect(throws: VisualGuidanceFailure.ineligibleWindow) { try checkIdentity(VisualFixture.identity(onScreen: false)) }
        #expect(throws: VisualGuidanceFailure.unidentifiedApplication) { try checkIdentity(VisualFixture.identity(bundle: nil)) }
        #expect(throws: VisualGuidanceFailure.unidentifiedApplication) { try checkIdentity(VisualFixture.identity(bundle: "")) }
        #expect(throws: VisualGuidanceFailure.ownProcess) {
            try policy.check(identity: VisualFixture.identity(), target: target, ownProcessID: VisualFixture.pid, tolerance: 1)
        }
    }

    @Test("Password managers, authentication UI and user exclusions are refused, ignoring case")
    func exclusions() {
        for bundle in ["com.1password.1password", "com.apple.keychainaccess", "COM.APPLE.SECURITYAGENT", "com.apple.Passwords", "dev.example.vault"] {
            #expect(throws: VisualGuidanceFailure.excludedApplication, "\(bundle)") { try checkIdentity(VisualFixture.identity(bundle: bundle)) }
        }
        #expect(VisualPrivacyPolicy().excludedBundleIdentifiers == VisualPrivacyPolicy.defaultExcludedBundleIdentifiers)
    }

    private func checkSemantics(_ evidence: VisualSemanticEvidence, crop: CGRect = CGRect(x: 0, y: 0, width: 400, height: 250),
                                generation: UInt64 = VisualFixture.generation) throws(VisualGuidanceFailure) -> AccessibilitySnapshot {
        try policy.check(semantics: evidence, target: target, generation: generation, crop: crop, tolerance: 1)
    }

    @Test("Secure fields in or near the crop, hidden or not, or focused anywhere, withhold the image")
    func secureFields() throws {
        let inside = VisualFixture.element(id: 7, bounds: CGRect(x: 100, y: 100, width: 120, height: 22), secure: true)
        let nearEdge = VisualFixture.element(id: 8, bounds: CGRect(x: 405, y: 100, width: 120, height: 22), secure: true)
        let far = VisualFixture.element(id: 9, bounds: CGRect(x: 600, y: 400, width: 120, height: 22), secure: true)
        let hiddenFar = VisualFixture.element(id: 10, bounds: CGRect(x: 600, y: 300, width: 120, height: 22), secure: true, visible: false)
        let hiddenInside = VisualFixture.element(id: 13, bounds: CGRect(x: 100, y: 100, width: 120, height: 22), secure: true, visible: false)
        let plain = VisualFixture.element(id: 11, bounds: CGRect(x: 100, y: 100, width: 120, height: 22))

        #expect(throws: VisualGuidanceFailure.secureContentVisible) { try checkSemantics(VisualFixture.snapshot(elements: [plain, inside])) }
        #expect(throws: VisualGuidanceFailure.secureContentVisible, "within the safety margin") {
            try checkSemantics(VisualFixture.snapshot(elements: [nearEdge]))
        }
        #expect(throws: VisualGuidanceFailure.secureContentVisible, "focused secure field outside the crop") {
            try checkSemantics(VisualFixture.snapshot(elements: [far], focus: .element(9)))
        }
        #expect(throws: VisualGuidanceFailure.secureContentVisible, "reported hidden, but its bounds meet the crop") {
            try checkSemantics(VisualFixture.snapshot(elements: [hiddenInside]))
        }

        let snapshot = try checkSemantics(VisualFixture.snapshot(elements: [plain, far, hiddenFar], focus: .outsideScope(9)))
        #expect(snapshot.elements.count == 3, "outside-scope placeholders never match an element; known bounds clear of the crop pass")
        // A focused ordinary field is fine.
        _ = try checkSemantics(VisualFixture.snapshot(elements: [plain], focus: .element(11)))
    }

    @Test("Secure fields with unknown bounds withhold the image even when reported not visible")
    func unknownSecureBounds() {
        // The reader reports an unreadable frame as an empty rectangle at the origin, not visible.
        let unknown: [(String, CGRect)] = [
            ("unreadable frame", .zero),
            ("empty far away", CGRect(x: 700, y: 450, width: 0, height: 0)),
            ("zero width", CGRect(x: 700, y: 450, width: 0, height: 20)),
            ("infinite origin", CGRect(x: CGFloat.infinity, y: 0, width: 10, height: 10)),
            ("NaN size", CGRect(x: 700, y: 450, width: CGFloat.nan, height: 10)),
            ("null", .null),
        ]
        for (name, bounds) in unknown {
            for visible in [false, true] {
                let element = VisualFixture.element(id: 12, bounds: bounds, secure: true, visible: visible)
                #expect(throws: VisualGuidanceFailure.secureContentVisible, "\(name), visible \(visible)") {
                    try checkSemantics(VisualFixture.snapshot(elements: [element]))
                }
            }
        }
        let plainUnknown = VisualFixture.element(id: 14, bounds: .zero, visible: false)
        #expect((try? checkSemantics(VisualFixture.snapshot(elements: [plainUnknown]))) != nil, "only secure fields need known bounds")
    }

    @Test("Missing, incomplete or unreadable semantics withhold the image")
    func incompleteSemantics() {
        #expect(throws: VisualGuidanceFailure.semanticsUnavailable) { try checkSemantics(.unavailable) }
        let flags: [AccessibilityIncompleteness] = [.elementCap, .depthCap, .childrenTruncated, .timeBudget, .unreadableSubtree, .cancelled]
        for flag in flags {
            #expect(throws: VisualGuidanceFailure.semanticsIncomplete, "\(flag.rawValue)") {
                try checkSemantics(VisualFixture.snapshot(incompleteness: flag))
            }
        }
        #expect(throws: VisualGuidanceFailure.semanticsIncomplete, "unreadable focus may be a secure field") {
            try checkSemantics(VisualFixture.snapshot(focus: .unknown))
        }
        let plain = VisualFixture.element(id: 11, bounds: CGRect(x: 100, y: 100, width: 120, height: 22))
        #expect(throws: VisualGuidanceFailure.semanticsIncomplete, "focus on an element the snapshot does not list") {
            try checkSemantics(VisualFixture.snapshot(elements: [plain], focus: .element(55)))
        }
    }

    @Test("Evidence of another scope, window, process, generation or geometry is refused")
    func crossScopeSemantics() throws {
        _ = try checkSemantics(VisualFixture.snapshot())
        // Within the geometry tolerance.
        _ = try checkSemantics(VisualFixture.snapshot(scope: VisualFixture.scope(frame: VisualFixture.frame.offsetBy(dx: 0.5, dy: 0))))
        let stale: [(String, VisualSemanticEvidence)] = [
            ("older revision", VisualFixture.snapshot(revision: 2)),
            ("scope at another revision", VisualFixture.snapshot(scope: VisualFixture.scope(revision: 2))),
            ("scope at another frame", VisualFixture.snapshot(scope: VisualFixture.scope(frame: VisualFixture.frame.offsetBy(dx: 0, dy: 30)))),
            ("scope resized", VisualFixture.snapshot(scope: VisualFixture.scope(frame: CGRect(x: -1200, y: 80, width: 640, height: 500)))),
            ("another window", VisualFixture.snapshot(scope: VisualFixture.scope(windowNumber: 9002))),
            ("another process", VisualFixture.snapshot(scope: VisualFixture.scope(pid: 701))),
            ("snapshot of another scope", VisualFixture.snapshot(scopeID: 2)),
            ("scope of another snapshot", VisualFixture.snapshot(scope: VisualFixture.scope(id: 2))),
            ("another generation", VisualFixture.snapshot(generation: 2)),
        ]
        for (name, evidence) in stale {
            #expect(throws: VisualGuidanceFailure.semanticsStale, "\(name)") { try checkSemantics(evidence) }
        }
        #expect(throws: VisualGuidanceFailure.semanticsStale, "request of another generation") {
            try checkSemantics(VisualFixture.snapshot(), generation: 7)
        }
    }

    @Test("Post-capture evidence must be a newer read of the same scope and is checked for new secure fields")
    func revalidation() throws {
        let crop = CGRect(x: 0, y: 0, width: 800, height: 500)
        let baseline = try checkSemantics(VisualFixture.snapshot(), crop: crop)
        func revalidate(_ evidence: VisualSemanticEvidence) throws(VisualGuidanceFailure) {
            _ = try policy.checkRevalidated(evidence, baseline: baseline, target: target, generation: VisualFixture.generation,
                                            crop: crop, tolerance: 1)
        }
        try revalidate(VisualFixture.fresh())

        let sheetField = VisualFixture.element(id: 20, bounds: CGRect(x: 250, y: 120, width: 300, height: 24), secure: true)
        let cases: [(String, VisualSemanticEvidence, VisualGuidanceFailure)] = [
            ("the same read again", VisualFixture.snapshot(sequence: 1), .semanticsStale),
            ("an older read", VisualFixture.snapshot(sequence: 0), .semanticsStale),
            ("a new scope", VisualFixture.snapshot(sequence: 2, scopeID: 2, scope: VisualFixture.scope(id: 2)), .semanticsStale),
            ("another generation", VisualFixture.snapshot(sequence: 2, generation: 2), .semanticsStale),
            ("a new geometry revision", VisualFixture.snapshot(revision: 4, sequence: 2, scope: VisualFixture.scope(revision: 4)), .semanticsStale),
            ("password sheet appeared, same geometry", VisualFixture.fresh(elements: [sheetField]), .secureContentVisible),
            ("focus moved into a secure field", VisualFixture.fresh(elements: [sheetField.withBounds(CGRect(x: 9000, y: 0, width: 10, height: 10))],
                                                                    focus: .element(20)), .secureContentVisible),
            ("re-read incomplete", VisualFixture.snapshot(incompleteness: .timeBudget, sequence: 2), .semanticsIncomplete),
            ("re-read focus unreadable", VisualFixture.snapshot(focus: .unknown, sequence: 2), .semanticsIncomplete),
            ("re-read failed", .unavailable, .semanticsUnavailable),
        ]
        for (name, evidence, expected) in cases {
            #expect(throws: expected, "\(name)") { try revalidate(evidence) }
        }
    }
}

extension AccessibilityElement {
    func withBounds(_ bounds: CGRect) -> Self {
        var copy = self
        copy.bounds = bounds
        return copy
    }
}
