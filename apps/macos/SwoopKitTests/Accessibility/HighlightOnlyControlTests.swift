import CoreGraphics
import Foundation
import Testing
@testable import SwoopKit

/// Labeled check boxes, radio buttons, links, tabs and switches added to the
/// fixture window. Each exposes what a real control would (a settable focus,
/// `AXPress`, a value, a URL, static text inside a link) so the tests can
/// prove none of it is queried, offered or acted on.
struct HighlightOnlyControls {
    static let url = "https://example.invalid/account?token=private-token"
    static let linkText = "Confidential paragraph"

    let remember: Int
    let daily: Int
    let privacy: Int
    let linkTextNode: Int
    let general: Int
    let wifi: Int

    var all: [Int] { [remember, daily, privacy, general, wifi] }

    init(in scene: AXFixtureScene) {
        let f = AXFixtureScene.windowFrame
        let backend = scene.backend
        func frame(_ column: Int) -> CGRect {
            CGRect(x: f.minX + 220 + CGFloat(column) * 70, y: f.minY + 50, width: 60, height: 24)
        }
        remember = backend.add("AXCheckBox", in: scene.window, frame: frame(0), title: "Remember me", settable: ["AXFocused", "AXValue"],
                               actions: ["AXPress"], extra: ["AXValue": .number(1)])
        daily = backend.add("AXRadioButton", in: scene.window, frame: frame(1), title: "Daily", settable: ["AXFocused"],
                            actions: ["AXPress"], extra: ["AXValue": .number(0)])
        privacy = backend.add("AXLink", in: scene.window, frame: frame(2), description: "Privacy policy", settable: ["AXFocused"],
                              actions: ["AXPress"], extra: ["AXURL": .string(Self.url), "AXValue": .string(Self.linkText)])
        linkTextNode = backend.add("AXStaticText", in: privacy, frame: frame(2), extra: ["AXValue": .string(Self.linkText)])
        general = backend.add("AXRadioButton", subrole: "AXTabButton", in: scene.window, frame: frame(3), title: "General",
                              settable: ["AXFocused"], actions: ["AXPress"], extra: ["AXValue": .number(1)])
        wifi = backend.add("AXCheckBox", subrole: "AXSwitch", in: scene.window, frame: frame(4), description: "Wi-Fi",
                           settable: ["AXFocused", "AXValue"], actions: ["AXPress"], extra: ["AXValue": .number(1)])
    }

    /// Attribute reads, settable queries and action queries that would
    /// collect a value, a URL or an operation from one of the controls.
    func forbiddenReads(in backend: FakeAXBackend) -> [(String, Int)] {
        let nodes = Set(all + [linkTextNode])
        return backend.reads.filter { name, node in
            nodes.contains(node) && (name == "AXValue" || name == "AXURL" || name == "AXPlaceholderValue"
                                     || name == "AXNumberOfCharacters" || name == "AXSelectedTextRange"
                                     || name == "actions" || name.hasPrefix("settable:"))
        }
    }
}

@Suite("Highlight-only controls")
struct HighlightOnlyControlTests {
    @Test("Described with honest roles, labels and no operations; values, URLs and link text are never read")
    func snapshot() async throws {
        let scene = AXFixtureScene()
        let controls = HighlightOnlyControls(in: scene)
        let service = try await scene.scopedService()
        scene.backend.clearReads()
        let snapshot = try await service.snapshot(generation: 1, geometry: scene.geometry).get()
        #expect(snapshot.isComplete)

        let expected: [(String, AccessibilityRole)] = [
            ("Remember me", .checkBox), ("Daily", .radioButton), ("Privacy policy", .link), ("General", .tab), ("Wi-Fi", .toggleSwitch),
        ]
        for (label, role) in expected {
            let element = try #require(snapshot.element(labeled: label).first, "\(label)")
            #expect(element.role == role)
            #expect(element.actions.isEmpty, "\(label) is offered no operation")
            #expect(element.isEnabled && element.isVisible && !element.isSecure)
            #expect(element.bounds.width == 60 && element.bounds.height == 24)
        }
        #expect(snapshot.element(labeled: HighlightOnlyControls.linkText).isEmpty, "static text is never described")
        #expect(!snapshot.elements.contains { $0.label?.contains("example.invalid") == true })
        #expect(controls.forbiddenReads(in: scene.backend).isEmpty)
        // Existing roles keep their operations.
        #expect(snapshot.element(labeled: "Search").first?.actions.contains(.focus) == true)
        #expect(snapshot.element(labeled: "Filters").first?.actions.contains(.openMenu) == true)
    }

    @Test("Unreadable enabled state fails closed; a secure subrole is never labeled")
    func failClosed() async throws {
        let scene = AXFixtureScene()
        let f = AXFixtureScene.windowFrame
        scene.backend.add("AXCheckBox", in: scene.window, frame: CGRect(x: f.minX + 220, y: f.minY + 50, width: 60, height: 24),
                          title: "Unknown state", enabled: nil)
        scene.backend.add("AXLink", subrole: "AXSecureTextField", in: scene.window,
                          frame: CGRect(x: f.minX + 300, y: f.minY + 50, width: 60, height: 24), title: "Secret link")
        let service = try await scene.scopedService()
        let snapshot = try await service.snapshot(generation: 1, geometry: scene.geometry).get()
        let unknown = try #require(snapshot.element(labeled: "Unknown state").first)
        #expect(unknown.role == .checkBox && !unknown.isEnabled)
        #expect(snapshot.element(labeled: "Secret link").isEmpty)
        let secure = try #require(snapshot.elements.first { $0.role == .link })
        #expect(secure.isSecure && secure.label == nil && secure.actions.isEmpty)
    }

    @Test("A facts read never collects the checked state, even when a value is requested")
    func facts() async throws {
        let scene = AXFixtureScene()
        let controls = HighlightOnlyControls(in: scene)
        let service = try await scene.scopedService()
        let snapshot = try await service.snapshot(generation: 1, geometry: scene.geometry).get()
        for label in ["Remember me", "Wi-Fi", "Privacy policy"] {
            let element = try #require(snapshot.element(labeled: label).first)
            scene.backend.clearReads()
            let facts = try await service.facts(for: element.id, content: [.value, .selection, .scroll, .menuState],
                                                geometry: scene.geometry).get()
            #expect(facts.role == element.role)
            #expect(facts.actions.isEmpty)
            #expect(facts.value == nil && facts.selection == nil && facts.scroll == nil && facts.menuOpen == nil)
            #expect(facts.label == label)
            #expect(controls.forbiddenReads(in: scene.backend).isEmpty, "\(label)")
        }
    }

    @Test("Native dispatch refuses every primitive on them, even with forged authorization")
    func dispatchRefused() async throws {
        let scene = AXFixtureScene()
        _ = HighlightOnlyControls(in: scene)
        let service = try await scene.scopedService()
        let snapshot = try await service.snapshot(generation: 1, geometry: scene.geometry).get()
        scene.armActing()
        var actionID: UInt64 = 100
        for label in ["Remember me", "Daily", "Privacy policy", "General", "Wi-Fi"] {
            let element = try #require(snapshot.element(labeled: label).first)
            for primitive in [NativePrimitive.focus, .press, .openMenu, .confirmField, .insertText("x"), .scroll(.down)] {
                var authorized = try await service.facts(for: element.id, content: .needed(for: primitive), geometry: scene.geometry).get()
                // As if a compromised caller claimed the operation was approved.
                authorized.actions = [.focus, .press, .openMenu, .confirm, .insertText, .scroll]
                actionID += 1
                let request = NativeDispatchRequest(generation: 1, actionID: actionID, elementID: element.id, primitive: primitive,
                                                    geometry: scene.geometry, authorized: authorized)
                let report = await service.perform(request)
                #expect(report.outcome == .notPerformed(.unsupportedAction), "\(primitive) on \(label)")
            }
        }
        #expect(scene.backend.mutations.isEmpty)

        let base = AccessibilityFacts(elementID: 5, observationSequence: 1, geometryRevision: 1, focus: .element(5), role: .checkBox,
                                      actions: [.focus, .press], isEnabled: true, isVisible: true, isSecure: false, isBlocked: false,
                                      isApplicationFocused: true, bounds: CGRect(x: 0, y: 0, width: 10, height: 10),
                                      value: nil, selection: nil, scroll: nil, menuOpen: nil, label: "Remember me")
        var fresh = base
        fresh.observationSequence = 2
        for primitive in [NativePrimitive.focus, .press] {
            #expect(DispatchPreconditions.check(primitive, elementID: 5, authorized: base, fresh: fresh, boundsTolerance: 1) == .unsupportedAction)
            var button = fresh
            button.role = .button
            #expect(DispatchPreconditions.check(primitive, elementID: 5, authorized: base, fresh: button, boundsTolerance: 1) == .unsupportedAction,
                    "authorized as a check box")
        }
    }

    @Test("A link label that is not a descriptive caption is never serialized for the provider; other labels are described as before")
    func urlLabelsLeftOut() async throws {
        let scene = AXFixtureScene()
        _ = HighlightOnlyControls(in: scene)
        let f = AXFixtureScene.windowFrame
        let withheld: [(title: String?, description: String?)] = [
            ("https://example.invalid/reset?token=private-token", nil),
            (nil, "Open example.invalid/account?token=private-token now"),
            ("Write to private-token@example.invalid", nil),
            ("Contact private-token@example.invalid.", nil),
            ("Download (sig=private-token)", nil),
            ("Ask WWW.EXAMPLE.INVALID", nil),
            ("10.0.0.1:8443/reset/private-token", nil),
            ("[::1]:8080/reset/private-token", nil),
            (nil, "//internal/reset/private-token"),
            ("Admin at 10.0.0.1:8443", nil),
            ("example．invalid／reset", nil),
            ("private。example。invalid", nil),
            (nil, "private｡example｡invalid"),
        ]
        let kept = ["Privacy policy", "Forgot password?", "Größe ändern", "設定を開く", "Version 2.0: notes", "C++ docs"]
        for (index, label) in withheld.enumerated() {
            scene.backend.add("AXLink", in: scene.window,
                              frame: CGRect(x: f.minX + 220 + CGFloat(index) * 30, y: f.minY + 90, width: 24, height: 24),
                              title: label.title, description: label.description)
        }
        for (index, label) in kept.dropFirst().enumerated() {
            scene.backend.add("AXLink", in: scene.window,
                              frame: CGRect(x: f.minX + 220 + CGFloat(index) * 30, y: f.minY + 120, width: 24, height: 24), title: label)
        }
        let service = try await scene.scopedService()
        let snapshot = try await service.snapshot(generation: 1, geometry: scene.geometry).get()
        let elements = Dictionary(uniqueKeysWithValues: snapshot.elements.map { ($0.id, $0) })
        let links = snapshot.elements.filter { $0.role == .link }
        #expect(links.count == withheld.count + kept.count)
        let ids = snapshot.elements.map(\.id)
        let payload = CommandRemotePayload(request: "where is the privacy policy", candidates: ids, elements: elements, image: nil,
                                           mode: .guide, focus: .unknown)
        for (index, id) in ids.enumerated() where elements[id]?.role == .link {
            let described = payload.draft.elements[index]
            let label = try #require(elements[id]?.label)
            #expect(described.role == "link")
            #expect(described.actions == [.highlight], "still highlight only")
            #expect(described.label == (kept.contains(label) ? label : nil), "\(label)")
        }

        let request = ProviderRequest(id: ProviderRequestID(), generation: ProviderGeneration(1), draft: payload.draft)
        for mode in ProposalOutputMode.allCases {
            let body = try ResponsesRequestBuilder.body(for: request, model: ModelID("gpt-test-model")!, outputMode: mode)
            let bytes = Array(body)
            for leaked in ["private。example。invalid", "private｡example｡invalid", "example.invalid", "example\u{FF0E}invalid", "private-token", "sig=", "10.0.0.1", "8443", "8080", "::1",
                           "//internal", "/reset"] {
                #expect(bytes.firstRange(of: Array(leaked.utf8)) == nil, "\(leaked) in \(mode)")
            }
            let text = String(decoding: body, as: UTF8.self)
            for described in kept + ["Remember me", "Search", "Filters"] {
                let encoded = String(decoding: try JSONEncoder().encode(described), as: UTF8.self).dropFirst().dropLast()
                #expect(text.contains(encoded), "\(described) in \(mode)")
            }
        }
        // The same text on a control that is not a link is still described.
        let button = AccessibilityElement(id: 1, parentID: 0, role: .button, actions: [], isEnabled: true, isVisible: true,
                                          isSecure: false, bounds: CGRect(x: 0, y: 0, width: 10, height: 10), label: "Node.js and/or 10.0.0.1")
        #expect(CommandRemotePayload.describedLabel(button) == "Node.js and/or 10.0.0.1")
        #expect(!CommandRemotePayload.withholdsLinkLabel(button))
    }

    @Test("Only captions that read as words are descriptive, whatever the script; addresses anywhere in them are not")
    func captionPolicy() {
        for text in [
            "https://example.invalid/a", "“https://example.invalid”", "FILE:///Users/someone/notes", "mailto:someone@example.invalid",
            "someone@example.invalid", "Contact alice@example.invalid.", "Contact alice@example.invalid!", "(alice@example.invalid)",
            "www.example.invalid", "Open example.invalid/account?token=x now", "Reset (sig=abc)",
            "intranet.example:8443", "10.0.0.1/admin", "10.0.0.1:8443", "Admin at 10.0.0.1:8443.", "10.0.0.1",
            "10.0.0.1:8443/reset/private-token", "[::1]:8080/reset/private-token", "//internal/reset/private-token",
            "localhost:3000", "tel:+15551234", "Docs at пример.рф/путь", "пример.рф", "example.invalid#section", "Go:https://x",
            "example．invalid／reset", "\\\\server\\share", "~/notes", "snake_case", "Node.js", "and/or", "v1.2.3", "a=b",
            "%2Freset", "Go:(here)",
        ] {
            #expect(!CommandRemotePayload.isDescriptiveCaption(text), "\(text)")
        }
        for text in [
            "Privacy policy", "Terms & conditions", "Learn more…", "Learn more...", "e.g. this", "Step 2: review", "Note:",
            "10:30 meeting", "Ratio 16:9", "Version 2.0: notes", "Größe ändern", "設定を開く", "设置，隐私。", "ノート・パソコン",
            "مرحبا بك", "हिन्दी में पढ़ें", "„Zitat“ lesen", "@mention", "#1 pick", "Q&A", "Forgot password?", "Don't show again",
            "Read the FAQ (PDF, 2 MB)", "C++ docs", "C# docs", "50% off!", "$5 credit", "€5 Rabatt", "Wi-Fi settings", "U.S. news",
            "→ Next", "Next ›", "© 2026 Acme™", "😀 Fun", "Ⅻ chapters", "",
        ] {
            #expect(CommandRemotePayload.isDescriptiveCaption(text), "\(text)")
        }
    }

    @Test("The provider payload names the role and offers only highlight")
    func payload() {
        let roles: [(AccessibilityRole, String)] = [
            (.checkBox, "checkBox"), (.radioButton, "radioButton"), (.link, "link"), (.tab, "tab"), (.toggleSwitch, "switch"),
        ]
        var elements: [UInt64: AccessibilityElement] = [:]
        for (index, (role, _)) in roles.enumerated() {
            let id = UInt64(index + 1)
            // Operations an adapter must never report for these roles are still not offered.
            elements[id] = AccessibilityElement(id: id, parentID: 0, role: role, actions: [.focus, .press, .openMenu, .insertText, .confirm, .scroll],
                                                isEnabled: true, isVisible: true, isSecure: false,
                                                bounds: CGRect(x: 10, y: 10 + Double(index) * 30, width: 60, height: 24), label: "Option \(index)")
        }
        let payload = CommandRemotePayload(request: "which option", candidates: [1, 2, 3, 4, 5], elements: elements, image: nil,
                                           mode: .guide, focus: .element(1))
        for (index, (_, name)) in roles.enumerated() {
            let described = payload.draft.elements[index]
            #expect(described.role == name)
            #expect(described.label == "Option \(index)")
            #expect(described.actions == [.highlight])
        }
    }
}
