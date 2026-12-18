import CoreGraphics
import Testing
@testable import SwoopKit

@Suite("Highlight-only controls in the session")
struct HighlightOnlyControlSessionTests {
    private static func control(_ id: UInt64, _ role: AccessibilityRole, label: String?, secure: Bool = false) -> AccessibilityElement {
        AccessibilityElement(id: id, parentID: 0, role: role, actions: [], isEnabled: true, isVisible: true, isSecure: secure,
                             bounds: CGRect(x: 10, y: Double(id) * 30, width: 60, height: 24), label: label)
    }

    private static func snapshot(_ elements: [AccessibilityElement]) -> AccessibilitySnapshot {
        AccessibilitySnapshot(scopeID: 1, generation: 1, observationSequence: 1, geometryRevision: 1,
                              focus: .outsideScope(900), incompleteness: [], elements: elements)
    }

    @Test("Captions name what the control is")
    func names() {
        #expect(CommandStatusView.name(label: "Remember me", role: .checkBox) == "“Remember me” checkbox")
        #expect(CommandStatusView.name(label: "Daily", role: .radioButton) == "“Daily” radio button")
        #expect(CommandStatusView.name(label: "Privacy policy", role: .link) == "“Privacy policy” link")
        #expect(CommandStatusView.name(label: "General", role: .tab) == "“General” tab")
        #expect(CommandStatusView.name(label: "Wi-Fi", role: .toggleSwitch) == "“Wi-Fi” switch")
        #expect(CommandStatusView.name(label: nil, role: .toggleSwitch) == "Unlabeled switch")
    }

    @Test("Privacy checks are unchanged: such controls pass, a secure one withholds remote help")
    func privacy() {
        let privacy = SessionPrivacyGuard(targetBundleIdentifier: "dev.example.Fixture", userExclusions: [], secureInputActive: { false })
        let controls = [
            Self.control(1, .checkBox, label: "Remember me"), Self.control(2, .radioButton, label: "Daily"),
            Self.control(3, .link, label: "Privacy policy"), Self.control(4, .tab, label: "General"),
            Self.control(5, .toggleSwitch, label: "Wi-Fi"),
        ]
        privacy.observe(Self.snapshot(controls))
        #expect(privacy.remoteRefusal == nil)
        privacy.observe(Self.snapshot(controls + [Self.control(6, .checkBox, label: nil, secure: true)]))
        #expect(privacy.remoteRefusal == .secureField)
        privacy.observe(Self.snapshot(controls))
        #expect(privacy.remoteRefusal == nil)
        _ = privacy.updateUserExclusions(["dev.example.fixture"])
        #expect(privacy.remoteRefusal == .excludedApplication)
    }
}
