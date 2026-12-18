import CoreGraphics
import Testing
@testable import SwoopKit

@Suite("Accessibility classification")
struct AccessibilityClassifierTests {
    @Test("Roles map to the policy's roles; secure fields are flagged whatever their role")
    func roles() {
        #expect(AccessibilityClassifier.role(axRole: "AXButton", subrole: nil) == (.button, false))
        #expect(AccessibilityClassifier.role(axRole: "AXPopUpButton", subrole: nil) == (.menuButton, false))
        #expect(AccessibilityClassifier.role(axRole: "AXMenuButton", subrole: nil) == (.menuButton, false))
        #expect(AccessibilityClassifier.role(axRole: "AXTextField", subrole: "AXSearchField") == (.searchField, false))
        #expect(AccessibilityClassifier.role(axRole: "AXTextField", subrole: nil) == (.textField, false))
        #expect(AccessibilityClassifier.role(axRole: "AXTextField", subrole: "AXSecureTextField") == (.textField, true))
        #expect(AccessibilityClassifier.role(axRole: "AXSecureTextField", subrole: nil) == (.textField, true))
        #expect(AccessibilityClassifier.role(axRole: "AXGroup", subrole: "AXSecureTextField") == (.other, true))
        #expect(AccessibilityClassifier.role(axRole: "AXTextArea", subrole: nil) == (.textArea, false))
        #expect(AccessibilityClassifier.role(axRole: "AXScrollArea", subrole: nil) == (.scrollArea, false))
        #expect(AccessibilityClassifier.role(axRole: "AXStaticText", subrole: nil) == (.other, false))
        #expect(AccessibilityClassifier.role(axRole: nil, subrole: nil) == (.other, false))
    }

    @Test("Check boxes, radio buttons, links, tabs and switches get their own highlight-only roles")
    func highlightOnlyRoles() {
        #expect(AccessibilityClassifier.role(axRole: "AXCheckBox", subrole: nil) == (.checkBox, false))
        #expect(AccessibilityClassifier.role(axRole: "AXCheckBox", subrole: "AXSwitch") == (.toggleSwitch, false))
        #expect(AccessibilityClassifier.role(axRole: "AXCheckBox", subrole: "AXToggle") == (.checkBox, false))
        #expect(AccessibilityClassifier.role(axRole: "AXSwitch", subrole: nil) == (.toggleSwitch, false))
        #expect(AccessibilityClassifier.role(axRole: "AXRadioButton", subrole: nil) == (.radioButton, false))
        #expect(AccessibilityClassifier.role(axRole: "AXRadioButton", subrole: "AXTabButton") == (.tab, false))
        #expect(AccessibilityClassifier.role(axRole: "AXTab", subrole: nil) == (.tab, false))
        #expect(AccessibilityClassifier.role(axRole: "AXLink", subrole: nil) == (.link, false))
        #expect(AccessibilityClassifier.role(axRole: "AXTabGroup", subrole: nil) == (.other, false), "the group is not a tab")
        // A secure subrole is still flagged, whatever the role.
        #expect(AccessibilityClassifier.role(axRole: "AXCheckBox", subrole: "AXSecureTextField") == (.checkBox, true))
        #expect(AccessibilityClassifier.role(axRole: "AXLink", subrole: "AXSecureTextField") == (.link, true))

        let highlightOnly = AccessibilityRole.allCases.filter(\.isHighlightOnly)
        #expect(highlightOnly == [.checkBox, .radioButton, .link, .tab, .toggleSwitch])
        for role in highlightOnly {
            #expect(!role.isEditable && !role.isSingleLineField)
        }
    }

    @Test("Raw values match the core's ABI tags")
    func tags() {
        #expect(AccessibilityRole.allCases.map(\.rawValue) == Array(1...12))
        #expect(AccessibilityActions.focus.rawValue == 1 && AccessibilityActions.scroll.rawValue == 2)
        #expect(AccessibilityActions.openMenu.rawValue == 4 && AccessibilityActions.insertText.rawValue == 8)
        #expect(AccessibilityScrollDirection.up.rawValue == 1 && AccessibilityScrollDirection.down.rawValue == 2)
        #expect(ObservedInputKind.key.rawValue == 4 && ObservedInputDestination.unknown.rawValue == 4)
        #expect(ObservedInputProvenance.unknown.rawValue == 3)
    }

    @Test("Labels: first non-empty candidate, rejected when too long or containing controls or bidi overrides")
    func labels() {
        #expect(AccessibilityClassifier.label(from: [nil, "  ", "Filters"], maximumBytes: 512) == "Filters")
        #expect(AccessibilityClassifier.label(from: ["Save", "Description"], maximumBytes: 512) == "Save")
        #expect(AccessibilityClassifier.label(from: ["Sa\u{202E}ve", "Fallback"], maximumBytes: 512) == nil)
        #expect(AccessibilityClassifier.label(from: ["Line\nbreak"], maximumBytes: 512) == nil)
        #expect(AccessibilityClassifier.label(from: ["Tab\there"], maximumBytes: 512) == nil)
        #expect(AccessibilityClassifier.label(from: [String(repeating: "é", count: 300)], maximumBytes: 512) == nil)
        #expect(AccessibilityClassifier.label(from: [nil, nil], maximumBytes: 512) == nil)
    }

    @Test("Literals are checked again at the effect boundary, never trimmed")
    func literals() {
        #expect(AccessibilityClassifier.literalProblem("invoice") == nil)
        #expect(AccessibilityClassifier.literalProblem("  hello  ") == nil)
        #expect(AccessibilityClassifier.literalProblem("   ") == .empty)
        #expect(AccessibilityClassifier.literalProblem("") == .empty)
        #expect(AccessibilityClassifier.literalProblem("a\nb") == .disallowedCharacter)
        #expect(AccessibilityClassifier.literalProblem("a\u{2028}b") == .disallowedCharacter)
        #expect(AccessibilityClassifier.literalProblem("a\u{7}b") == .disallowedCharacter)
        #expect(AccessibilityClassifier.literalProblem("a\u{2066}b") == .disallowedCharacter)
        #expect(AccessibilityClassifier.literalProblem(String(repeating: "a", count: 4096)) == nil)
        #expect(AccessibilityClassifier.literalProblem(String(repeating: "a", count: 4097)) == .tooLong)
    }

    @Test("UTF-16 selections convert to UTF-8 bytes and never split a scalar")
    func selections() {
        let value = "a😀é"  // UTF-16: a(1) 😀(2) é(1); UTF-8: 1 + 4 + 2
        #expect(AccessibilityClassifier.utf8Selection(in: value, location: 0, length: 0) == AccessibilityTextSelection(start: 0, length: 0))
        #expect(AccessibilityClassifier.utf8Selection(in: value, location: 1, length: 2) == AccessibilityTextSelection(start: 1, length: 4))
        #expect(AccessibilityClassifier.utf8Selection(in: value, location: 4, length: 0) == AccessibilityTextSelection(start: 7, length: 0))
        #expect(AccessibilityClassifier.utf8Selection(in: value, location: 2, length: 0) == nil, "inside a surrogate pair")
        #expect(AccessibilityClassifier.utf8Selection(in: value, location: 1, length: 1) == nil)
        #expect(AccessibilityClassifier.utf8Selection(in: value, location: 5, length: 0) == nil)
        #expect(AccessibilityClassifier.utf8Selection(in: value, location: -1, length: 1) == nil)
        #expect(AccessibilityClassifier.utf8Selection(in: value, location: 0, length: Int.max) == nil)
    }

    @Test("Bounds are window-local, finite and bounded; visibility needs area inside the window")
    func geometry() {
        let origin = CGPoint(x: -800, y: -50)
        let local = AccessibilityClassifier.windowLocalBounds(position: CGPoint(x: -790, y: -45), size: CGSize(width: 20, height: 10), windowOrigin: origin)
        #expect(local == CGRect(x: 10, y: 5, width: 20, height: 10))
        #expect(AccessibilityClassifier.windowLocalBounds(position: CGPoint(x: CGFloat.nan, y: 0), size: .zero, windowOrigin: origin) == nil)
        #expect(AccessibilityClassifier.windowLocalBounds(position: .zero, size: CGSize(width: -1, height: 1), windowOrigin: .zero) == nil)
        #expect(AccessibilityClassifier.windowLocalBounds(position: CGPoint(x: 2e6, y: 0), size: .zero, windowOrigin: .zero) == nil)

        let size = CGSize(width: 100, height: 100)
        #expect(AccessibilityClassifier.isVisible(bounds: CGRect(x: 90, y: 90, width: 20, height: 20), windowSize: size, hidden: false))
        #expect(!AccessibilityClassifier.isVisible(bounds: CGRect(x: 100, y: 0, width: 20, height: 20), windowSize: size, hidden: false))
        #expect(!AccessibilityClassifier.isVisible(bounds: CGRect(x: 10, y: 10, width: 0, height: 20), windowSize: size, hidden: false))
        #expect(!AccessibilityClassifier.isVisible(bounds: CGRect(x: 10, y: 10, width: 20, height: 20), windowSize: size, hidden: true))
    }

    @Test("Accessibility queries respect the traversal limits")
    func limits() {
        var limits = AccessibilityLimits()
        limits.maximumVisited = 10_000
        limits.maximumDepth = 0
        limits.messagingTimeoutSeconds = .infinity
        limits.scrollValueStep = 5
        let normalized = limits.normalized
        #expect(normalized.maximumVisited == 200)
        #expect(normalized.maximumDepth == 1)
        #expect(normalized.messagingTimeoutSeconds == 0.25)
        #expect(normalized.scrollValueStep == 0.2)
    }

    @Test("Registry IDs are non-zero, stable per node and never reused after reset or eviction")
    func registry() {
        var registry = ElementRegistry<String>(capacity: 200)
        let a = registry.id(for: "a")
        #expect(a != 0)
        #expect(registry.id(for: "a") == a)
        let b = registry.id(for: "b")
        #expect(b != a)
        registry.reset()
        #expect(registry.node(for: a) == nil)
        let a2 = registry.id(for: "a")
        #expect(a2 != a && a2 != b)

        var small = ElementRegistry<Int>(capacity: 3)
        let ids = (0..<5).map { small.id(for: $0) }
        #expect(Set(ids).count == 5)
        #expect(small.count == 3)
        #expect(small.node(for: ids[0]) == nil, "evicted IDs fail closed")
        #expect(small.node(for: ids[4]) == 4)
    }

    @Test("Capability report: nothing is available without trust, a scope and reliable takeover")
    func capabilities() {
        let none = AccessibilityCapabilityReport(trusted: false, scopeResolved: false, focusTracking: true, takeover: .permissionRequired)
        #expect(none.semanticAccess == .permissionRequired)
        #expect(none.nativeEffects == .permissionRequired)
        #expect(none.takeoverDetection == .permissionRequired)

        let unscoped = AccessibilityCapabilityReport(trusted: true, scopeResolved: false, focusTracking: true, takeover: .available)
        #expect(unscoped.semanticAccess == .available)
        #expect(unscoped.targetVerification == .temporarilyUnavailable)

        let blind = AccessibilityCapabilityReport(trusted: true, scopeResolved: true, focusTracking: false, takeover: .available)
        #expect(blind.focusTracking == .temporarilyUnavailable, "focus that cannot be read is not tracked")
        #expect(blind.nativeEffects == .available)

        let all = AccessibilityCapabilityReport(trusted: true, scopeResolved: true, focusTracking: true, takeover: .available)
        var snapshot = CapabilitySnapshot()
        all.apply(to: &snapshot)
        for capability in [Capability.semanticAccess, .focusTracking, .targetVerification, .nativeEffects, .takeoverDetection] {
            #expect(snapshot[capability] == .available)
        }
        #expect(snapshot[.visualCapture] == .unsupported, "rows it does not own stay untouched")
    }
}
