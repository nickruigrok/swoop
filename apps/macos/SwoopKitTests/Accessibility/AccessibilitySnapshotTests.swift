import ApplicationServices
import CoreGraphics
import Testing
@testable import SwoopKit

@Suite("Accessibility snapshots")
struct AccessibilitySnapshotTests {
    @Test("Reports policy roles with labels, actions and window-local bounds; complete for a small window")
    func reportsFixture() async throws {
        let scene = AXFixtureScene()
        scene.backend.set("AXDescription", .string("Password"), on: scene.password)
        scene.backend.set("AXTitle", .string("Account password"), on: scene.password)
        let service = try await scene.scopedService()
        let snapshot = try await service.snapshot(generation: 7, geometry: scene.geometry).get()

        #expect(snapshot.isComplete)
        #expect(snapshot.generation == 7)
        #expect(snapshot.geometryRevision == 1)
        #expect(snapshot.elements.count == 6, "search, two Save buttons, Filters, password, scroll area")
        #expect(snapshot.elements.allSatisfy { $0.id != 0 })
        #expect(Set(snapshot.elements.map(\.id)).count == snapshot.elements.count)

        let search = try #require(snapshot.element(labeled: "Search").first)
        #expect(search.role == .searchField)
        #expect(search.actions == [.focus, .insertText])
        #expect(search.bounds == CGRect(x: 10, y: 5, width: 200, height: 24))
        #expect(search.isEnabled && search.isVisible && !search.isSecure)

        #expect(snapshot.element(labeled: "Save").count == 2, "duplicates are reported, never deduplicated")
        #expect(snapshot.element(labeled: "Save").allSatisfy { $0.role == .button && $0.actions == [.focus, .press] })

        let filters = try #require(snapshot.element(labeled: "Filters").first)
        #expect(filters.role == .menuButton)
        #expect(filters.actions == [.focus, .openMenu])

        let password = try #require(snapshot.elements.first { $0.isSecure })
        #expect(password.role == .textField)
        #expect(password.label == nil, "no placeholder is read from a secure field")
        #expect(!password.actions.contains(.insertText))

        let scroll = try #require(snapshot.elements.first { $0.role == .scrollArea })
        #expect(scroll.actions == [.scroll])
        #expect(scroll.isEnabled, "scroll areas without AXEnabled count as enabled")
    }

    @Test("Snapshots never read field values, selections or secure contents")
    func noContentReads() async throws {
        let scene = AXFixtureScene()
        let service = try await scene.scopedService()
        scene.backend.clearReads()
        _ = try await service.snapshot(generation: 1, geometry: scene.geometry).get()
        let names = Set(scene.backend.reads.map(\.0))
        #expect(!names.contains("AXValue"))
        #expect(!names.contains("AXSelectedText"))
        #expect(!names.contains("AXSelectedTextRange"))
        #expect(!scene.backend.reads.contains { $0.1 == scene.password && ($0.0 == "AXPlaceholderValue" || $0.0 == "AXValue") })
        #expect(scene.backend.mutations.isEmpty)
    }

    @Test("Parent IDs name the nearest reported ancestor")
    func parents() async throws {
        let scene = AXFixtureScene()
        let group = scene.backend.add("AXGroup", in: scene.scrollArea, frame: CGRect(x: -780, y: 200, width: 100, height: 20))
        scene.backend.add("AXButton", in: group, frame: CGRect(x: -780, y: 200, width: 50, height: 20), title: "Row", settable: ["AXFocused"])
        let service = try await scene.scopedService()
        let snapshot = try await service.snapshot(generation: 1, geometry: scene.geometry).get()
        let scrollID = try #require(snapshot.elements.first { $0.role == .scrollArea }?.id)
        #expect(snapshot.element(labeled: "Row").first?.parentID == scrollID)
        #expect(snapshot.element(labeled: "Search").first?.parentID == 0)
    }

    @Test("IDs are stable for the same element across snapshots and sequences increase")
    func stableIDs() async throws {
        let scene = AXFixtureScene()
        let service = try await scene.scopedService()
        let first = try await service.snapshot(generation: 1, geometry: scene.geometry).get()
        let second = try await service.snapshot(generation: 2, geometry: scene.geometry).get()
        #expect(first.elements.map(\.id) == second.elements.map(\.id))
        #expect(second.observationSequence > first.observationSequence)
    }

    @Test("A menu button without AXShowMenu is only a button; disabled, hidden and off-window controls are flagged")
    func eligibility() async throws {
        let scene = AXFixtureScene()
        let f = AXFixtureScene.windowFrame
        scene.backend.update(scene.filters) { $0.actions = ["AXPress"] }
        scene.backend.add("AXButton", in: scene.window, frame: CGRect(x: f.minX + 5, y: f.minY + 5, width: 10, height: 10), title: "Disabled", enabled: false)
        scene.backend.add("AXButton", in: scene.window, frame: CGRect(x: f.maxX + 5, y: f.minY, width: 10, height: 10), title: "Outside")
        scene.backend.add("AXButton", in: scene.window, frame: CGRect(x: f.minX + 5, y: f.minY + 5, width: 10, height: 10), title: "Hidden", extra: ["AXHidden": .bool(true)])
        scene.backend.add("AXButton", in: scene.window, frame: nil, title: "NoFrame")
        scene.backend.add("AXButton", in: scene.window, frame: CGRect(x: f.minX, y: f.minY, width: 10, height: 10), title: "Unknown", enabled: nil)
        let service = try await scene.scopedService()
        let snapshot = try await service.snapshot(generation: 1, geometry: scene.geometry).get()

        let filters = try #require(snapshot.element(labeled: "Filters").first)
        #expect(filters.role == .button)
        #expect(!filters.actions.contains(.openMenu))
        #expect(snapshot.element(labeled: "Disabled").first?.isEnabled == false)
        #expect(snapshot.element(labeled: "Outside").first?.isVisible == false)
        #expect(snapshot.element(labeled: "Hidden").first?.isVisible == false)
        #expect(snapshot.element(labeled: "NoFrame").first?.isVisible == false)
        #expect(snapshot.element(labeled: "NoFrame").first?.bounds == .zero)
        #expect(snapshot.element(labeled: "Unknown").first?.isEnabled == false, "controls without AXEnabled fail closed")
    }

    @Test("The element cap bounds work and marks the result incomplete")
    func elementCap() async throws {
        let scene = AXFixtureScene()
        for index in 0..<300 {
            scene.backend.add("AXButton", in: scene.scrollArea, frame: CGRect(x: -780, y: 200 + index, width: 50, height: 1), title: "Row \(index)")
        }
        let service = try await scene.scopedService()
        scene.backend.clearReads()
        let snapshot = try await service.snapshot(generation: 1, geometry: scene.geometry).get()
        #expect(!snapshot.isComplete)
        #expect(snapshot.incompleteness.contains(.elementCap))
        #expect(snapshot.elements.count <= 200)
        #expect(Set(scene.backend.reads.filter { $0.0 == "AXRole" }.map(\.1)).count <= 201, "at most the cap plus the window are described")
    }

    @Test("Children beyond one bounded read and nodes below the depth cap mark the result incomplete")
    func depthAndWidth() async throws {
        let scene = AXFixtureScene()
        var parent = scene.window
        for _ in 0..<14 { parent = scene.backend.add("AXGroup", in: parent, frame: AXFixtureScene.windowFrame) }
        scene.backend.add("AXButton", in: parent, frame: AXFixtureScene.windowFrame, title: "Deep")
        let service = try await scene.scopedService()
        let snapshot = try await service.snapshot(generation: 1, geometry: scene.geometry).get()
        #expect(snapshot.incompleteness.contains(.depthCap))
        #expect(snapshot.element(labeled: "Deep").isEmpty)

        let wide = AXFixtureScene()
        for index in 0..<5 { wide.backend.add("AXButton", in: wide.toolbar, frame: CGRect(x: -790, y: 105, width: 5, height: 5), title: "W\(index)") }
        var limits = AccessibilityLimits()
        limits.maximumChildrenPerNode = 3
        let narrow = try await wide.scopedService(limits: limits)
        let truncated = try await narrow.snapshot(generation: 1, geometry: wide.geometry).get()
        #expect(truncated.incompleteness.contains(.childrenTruncated))
    }

    @Test("Unreadable subtrees and an exhausted time budget mark the result incomplete instead of failing")
    func unreadable() async throws {
        let scene = AXFixtureScene()
        scene.backend.update(scene.toolbar) { $0.readError = .cannotComplete }
        let service = try await scene.scopedService()
        let snapshot = try await service.snapshot(generation: 1, geometry: scene.geometry).get()
        #expect(snapshot.incompleteness.contains(.unreadableSubtree))
        #expect(snapshot.element(labeled: "Search").isEmpty)

        let slow = AXFixtureScene()
        let clock = slow.clock
        slow.backend.onCall = { _ in clock.advance(50_000_000) }
        var limits = AccessibilityLimits()
        limits.queryBudgetNanoseconds = 200_000_000
        let slowService = try await slow.scopedService(limits: limits)
        let partial = try await slowService.snapshot(generation: 1, geometry: slow.geometry).get()
        #expect(partial.incompleteness.contains(.timeBudget))
        #expect(partial.elements.count < 6)
    }

    @Test("Losing trust mid-query fails instead of returning a partial snapshot")
    func trustLost() async throws {
        let scene = AXFixtureScene()
        let service = try await scene.scopedService()
        let backend = scene.backend
        backend.onCall = { name in if name == "AXTitle" { backend.trusted = false } }
        #expect(await service.snapshot(generation: 1, geometry: scene.geometry).axFailure == .notTrusted)
    }

    @Test("Focus: the focused subtree comes first; focus elsewhere is a placeholder that names no element")
    func focus() async throws {
        let scene = AXFixtureScene()
        scene.backend.focus(scene.search, application: scene.app)
        let service = try await scene.scopedService()
        let snapshot = try await service.snapshot(generation: 1, geometry: scene.geometry).get()
        let search = try #require(snapshot.element(labeled: "Search").first)
        #expect(snapshot.focus == .element(search.id))
        #expect(snapshot.elements.first?.id == search.id, "the focused path is described first")

        let other = scene.backend.add("AXWindow", in: scene.app, frame: CGRect(x: 0, y: 0, width: 300, height: 300), title: "Other")
        let field = scene.backend.add("AXTextField", in: other, frame: CGRect(x: 10, y: 10, width: 100, height: 20), title: "Elsewhere")
        scene.backend.focus(field, application: scene.app)
        let outside = try await service.snapshot(generation: 1, geometry: scene.geometry).get()
        guard case .outsideScope(let placeholder) = outside.focus else {
            Issue.record("expected focus outside scope, got \(outside.focus)")
            return
        }
        #expect(!outside.elements.contains { $0.id == placeholder })
        #expect(outside.element(labeled: "Elsewhere").isEmpty, "other windows are never enumerated")
        #expect(await service.facts(for: placeholder, content: [], geometry: scene.geometry).axFailure == .unknownElement)

        // No control focused (no value) in the selected window: its own placeholder.
        scene.backend.focus(nil, application: scene.app)
        let none = try await service.snapshot(generation: 1, geometry: scene.geometry).get()
        guard case .outsideScope(let nothing) = none.focus else {
            Issue.record("expected the no-focus placeholder, got \(none.focus)")
            return
        }
        #expect(nothing != placeholder, "no focus is never confused with focus in another window")
        #expect(!none.elements.contains { $0.id == nothing })
        #expect(try await service.snapshot(generation: 1, geometry: scene.geometry).get().focus == none.focus, "stable within a scope")
        #expect(await service.facts(for: nothing, content: [], geometry: scene.geometry).axFailure == .unknownElement)

        // No value while another window is the focused one: unknown.
        scene.backend.set("AXFocusedWindow", .element(other), on: scene.app)
        #expect(try await service.snapshot(generation: 1, geometry: scene.geometry).get().focus == .unknown)
        scene.backend.set("AXFocusedWindow", .element(scene.window), on: scene.app)

        // An application that does not support focus tracking: unknown.
        scene.backend.update(scene.app) { $0.attributeErrors["AXFocusedUIElement"] = .attributeUnsupported }
        #expect(try await service.snapshot(generation: 1, geometry: scene.geometry).get().focus == .unknown)
    }
}

// MARK: - Regressions (review findings)

extension AccessibilitySnapshotTests {
    @Test("Children of another process or with another AXParent are neither described nor expanded")
    func unrelatedBranches() async throws {
        let scene = AXFixtureScene()
        let foreign = scene.backend.add("AXGroup", in: scene.toolbar, frame: CGRect(x: -790, y: 105, width: 50, height: 20), title: "Foreign")
        scene.backend.update(foreign) { $0.processID = 999 }
        let foreignChild = scene.backend.add("AXButton", in: foreign, frame: CGRect(x: -790, y: 105, width: 10, height: 10), title: "Inside foreign")

        let otherWindow = scene.backend.add("AXWindow", in: scene.app, frame: CGRect(x: 0, y: 0, width: 300, height: 300), title: "Other")
        let stray = scene.backend.add("AXButton", in: otherWindow, frame: CGRect(x: 10, y: 10, width: 10, height: 10), title: "Stray")
        scene.backend.update(scene.toolbar) { $0.children.append(stray) }  // listed here, but its parent is another window

        let service = try await scene.scopedService()
        scene.backend.clearReads()
        let snapshot = try await service.snapshot(generation: 1, geometry: scene.geometry).get()
        #expect(snapshot.incompleteness.contains(.unrelatedBranch))
        #expect(!snapshot.isComplete)
        #expect(snapshot.element(labeled: "Foreign").isEmpty)
        #expect(snapshot.element(labeled: "Inside foreign").isEmpty)
        #expect(snapshot.element(labeled: "Stray").isEmpty)
        #expect(snapshot.element(labeled: "Search").count == 1, "related siblings are still reported")
        for node in [foreign, stray] {
            let names = Set(scene.backend.reads.filter { $0.1 == node }.map(\.0))
            #expect(names.isSubset(of: ["pid", "AXParent"]), "only ownership is read from an unrelated child: \(names)")
        }
        #expect(!scene.backend.reads.contains { $0.1 == foreignChild }, "an unrelated branch is never expanded")
    }

    @Test("Focus paths through another process, parent cycles or deeper than the depth cap are handled closed")
    func focusPaths() async throws {
        let scene = AXFixtureScene()
        let service = try await scene.scopedService()

        scene.backend.update(scene.toolbar) { $0.processID = 999 }
        scene.backend.focus(scene.search, application: scene.app)
        #expect(try await service.snapshot(generation: 1, geometry: scene.geometry).get().focus == .unknown, "a foreign ancestor breaks containment")
        scene.backend.update(scene.toolbar) { $0.processID = AXFixtureScene.pid }

        let a = scene.backend.add("AXButton", in: scene.toolbar, frame: nil, title: "A")
        let b = scene.backend.add("AXGroup", in: a, frame: nil)
        scene.backend.set("AXParent", .element(b), on: a)
        scene.backend.focus(a, application: scene.app)
        #expect(try await service.snapshot(generation: 1, geometry: scene.geometry).get().focus == .unknown, "a parent cycle ends the walk")

        var parent = scene.window
        for _ in 0..<14 { parent = scene.backend.add("AXGroup", in: parent, frame: AXFixtureScene.windowFrame) }
        let deep = scene.backend.add("AXButton", in: parent, frame: AXFixtureScene.windowFrame, title: "Deep")
        scene.backend.focus(deep, application: scene.app)
        let snapshot = try await service.snapshot(generation: 1, geometry: scene.geometry).get()
        #expect(snapshot.incompleteness.contains(.depthCap))
        #expect(snapshot.element(labeled: "Deep").isEmpty)
    }

    @Test("The time budget covers the focus parent walk, not only described nodes")
    func budgetCoversParentWalk() async throws {
        let scene = AXFixtureScene()
        scene.backend.focus(scene.search, application: scene.app)
        var limits = AccessibilityLimits()
        limits.queryBudgetNanoseconds = 120_000_000
        let service = try await scene.scopedService(limits: limits)
        let clock = scene.clock
        scene.backend.onCall = { _ in clock.advance(50_000_000) }
        let snapshot = try await service.snapshot(generation: 1, geometry: scene.geometry).get()
        #expect(snapshot.incompleteness.contains(.timeBudget))
        #expect(snapshot.focus == .unknown, "an unfinished containment walk proves nothing")
        #expect(snapshot.elements.isEmpty)
    }

    @Test("A slider, a foreign bar, a bar of another area or a horizontal bar is never treated as the vertical scroll bar")
    func scrollBarValidation() async throws {
        func scrollActions(_ configure: (AXFixtureScene) -> Void) async throws -> (AccessibilityActions?, AccessibilityScrollFacts?, AXFixtureScene) {
            let scene = AXFixtureScene()
            configure(scene)
            let service = try await scene.scopedService()
            let snapshot = try await service.snapshot(generation: 1, geometry: scene.geometry).get()
            let area = try #require(snapshot.elements.first { $0.role == .scrollArea })
            let facts = try await service.facts(for: area.id, content: .scroll, geometry: scene.geometry).get()
            return (area.actions, facts.scroll, scene)
        }

        var (actions, scroll, scene) = try await scrollActions { _ in }
        #expect(actions == [.scroll])
        #expect(scroll != nil)

        (actions, scroll, scene) = try await scrollActions { scene in
            let slider = scene.backend.add("AXSlider", in: scene.scrollArea, frame: CGRect(x: -225, y: 190, width: 15, height: 300),
                                           settable: ["AXValue"], actions: ["AXIncrement", "AXDecrement"], extra: ["AXValue": .number(0.5)])
            scene.backend.set("AXVerticalScrollBar", .element(slider), on: scene.scrollArea)
        }
        #expect(actions?.contains(.scroll) == false)
        #expect(scroll == nil)
        #expect(!scene.backend.reads.contains { $0.0 == "AXValue" }, "a slider's value is never read as scroll state")

        (actions, scroll, _) = try await scrollActions { scene in scene.backend.update(scene.scrollBar) { $0.processID = 999 } }
        #expect(actions?.contains(.scroll) == false)
        #expect(scroll == nil)

        (actions, scroll, _) = try await scrollActions { scene in scene.backend.set("AXParent", .element(scene.toolbar), on: scene.scrollBar) }
        #expect(actions?.contains(.scroll) == false)

        (actions, scroll, _) = try await scrollActions { scene in scene.backend.set("AXOrientation", .string("AXHorizontalOrientation"), on: scene.scrollBar) }
        #expect(actions?.contains(.scroll) == false)

        (actions, _, _) = try await scrollActions { scene in scene.backend.set("AXOrientation", .string("AXVerticalOrientation"), on: scene.scrollBar) }
        #expect(actions == [.scroll])
    }

    @Test("Secure fields are never read through facts, whichever role form they use")
    func secureFacts() async throws {
        let scene = AXFixtureScene()
        let f = AXFixtureScene.windowFrame
        let roleForm = scene.backend.add("AXSecureTextField", in: scene.window, frame: CGRect(x: f.minX + 300, y: f.minY + 50, width: 100, height: 24),
                                         settable: ["AXFocused", "AXSelectedText"],
                                         extra: ["AXValue": .string("pw"), "AXSelectedTextRange": .range(location: 0, length: 0)])
        let service = try await scene.scopedService()
        let snapshot = try await service.snapshot(generation: 1, geometry: scene.geometry).get()
        let secure = snapshot.elements.filter(\.isSecure)
        #expect(secure.count == 2)
        scene.backend.clearReads()
        for element in secure {
            let facts = try await service.facts(for: element.id, content: [.value, .selection], geometry: scene.geometry).get()
            #expect(facts.isSecure && facts.value == nil && facts.selection == nil)
        }
        #expect(!scene.backend.reads.contains { ($0.1 == scene.password || $0.1 == roleForm) && ["AXValue", "AXSelectedTextRange", "AXNumberOfCharacters"].contains($0.0) })
    }

    @Test("A field that turns secure, or Secure Event Input, just before the value read stops the read")
    func sensitiveReadRecheck() async throws {
        let scene = AXFixtureScene()
        let service = try await scene.scopedService()
        let search = try #require(try await service.snapshot(generation: 1, geometry: scene.geometry).get().element(labeled: "Search").first)
        let backend = scene.backend, field = scene.search
        backend.onCall = { name in
            if name == "focusedApplication" { backend.set("AXSubrole", .string("AXSecureTextField"), on: field) }
        }
        backend.clearReads()
        let facts = try await service.facts(for: search.id, content: [.value, .selection], geometry: scene.geometry).get()
        #expect(facts.isSecure)
        #expect(facts.value == nil && facts.selection == nil)
        #expect(!backend.reads.contains { $0.1 == field && ($0.0 == "AXValue" || $0.0 == "AXSelectedTextRange") })

        backend.onCall = nil
        backend.set("AXSubrole", .string("AXSearchField"), on: field)
        backend.onCall = { name in if name == "focusedApplication" { backend.secureInput = true } }
        backend.clearReads()
        let blocked = try await service.facts(for: search.id, content: [.value, .selection], geometry: scene.geometry).get()
        #expect(blocked.value == nil && blocked.selection == nil)
        #expect(!backend.reads.contains { $0.1 == field && $0.0 == "AXValue" })
    }

    @Test("Truncated window children or a foreign child never imply that no dialog is open")
    func truncatedDialogs() async throws {
        let scene = AXFixtureScene()
        var limits = AccessibilityLimits()
        limits.maximumChildrenPerNode = 2   // the window has three children
        let service = try await scene.scopedService(limits: limits)
        let snapshot = try await service.snapshot(generation: 1, geometry: scene.geometry).get()
        let search = try #require(snapshot.element(labeled: "Search").first)
        #expect(try await service.facts(for: search.id, content: [], geometry: scene.geometry).get().isBlocked)

        let foreign = AXFixtureScene()
        let child = foreign.backend.add("AXGroup", in: foreign.window, frame: nil)
        foreign.backend.update(child) { $0.processID = 999 }
        let foreignService = try await foreign.scopedService()
        let id = try #require(try await foreignService.snapshot(generation: 1, geometry: foreign.geometry).get().element(labeled: "Search").first?.id)
        #expect(try await foreignService.facts(for: id, content: [], geometry: foreign.geometry).get().isBlocked)

        let clear = AXFixtureScene()
        let clearService = try await clear.scopedService()
        let clearID = try #require(try await clearService.snapshot(generation: 1, geometry: clear.geometry).get().element(labeled: "Search").first?.id)
        #expect(try await clearService.facts(for: clearID, content: [], geometry: clear.geometry).get().isBlocked == false)
    }

    @Test("Facts reads have their own time budget, parent walks included")
    func factsBudget() async throws {
        let scene = AXFixtureScene()
        var limits = AccessibilityLimits()
        limits.queryBudgetNanoseconds = 120_000_000
        let service = try await scene.scopedService(limits: limits)
        let id = try #require(try await service.snapshot(generation: 1, geometry: scene.geometry).get().element(labeled: "Search").first?.id)
        let clock = scene.clock
        scene.backend.onCall = { _ in clock.advance(50_000_000) }
        #expect(await service.facts(for: id, content: [], geometry: scene.geometry).axFailure == .timedOut)
    }

    @Test("Descriptions never contain labels, field values or literals")
    func redaction() async throws {
        let facts = AccessibilityFacts(elementID: 5, observationSequence: 1, geometryRevision: 1, focus: .element(5), role: .searchField,
                                       actions: [.focus, .insertText], isEnabled: true, isVisible: true, isSecure: false, isBlocked: false,
                                       isApplicationFocused: true, bounds: .zero, value: "field-secret", selection: AccessibilityTextSelection(start: 0, length: 3),
                                       scroll: nil, menuOpen: nil)
        let element = AccessibilityElement(id: 1, parentID: 0, role: .button, actions: [.focus], isEnabled: true, isVisible: true,
                                           isSecure: false, bounds: .zero, label: "label-secret")
        let snapshot = AccessibilitySnapshot(scopeID: 1, generation: 1, observationSequence: 1, geometryRevision: 1, focus: .unknown,
                                             incompleteness: [], elements: [element])
        let primitive = NativePrimitive.insertText("literal-secret")
        let request = NativeDispatchRequest(generation: 1, actionID: 1, elementID: 5, primitive: primitive,
                                            geometry: AccessibilityGeometry(revision: 1, frame: .zero), authorized: facts)
        let report = NativeDispatchReport(actionID: 1, generation: 1, outcome: .submitted(error: nil), preconditions: facts, elapsedNanoseconds: 0)
        let values: [Any] = [facts, element, snapshot, primitive, request, report, NativeMutation.replaceSelectedText("literal-secret"),
                             AXAttributeValue<Int>.string("field-secret"), [facts], Optional(request) as Any]
        for value in values {
            var dumped = ""
            dump(value, to: &dumped)
            for text in [String(describing: value), String(reflecting: value), "\(value)", dumped] {
                #expect(!text.contains("secret"), "\(type(of: value)) leaked")
            }
        }
    }
}

// MARK: - Window chrome (macOS 26 full screen button)

extension AccessibilitySnapshotTests {
    /// Adds a title bar button to the scene's window whose child, like the
    /// macOS 26 tiling group, names another `AXParent`.
    @discardableResult
    private func titleBarButton(_ scene: AXFixtureScene, subrole: String, windowAttributes: [String] = []) -> (button: Int, child: Int) {
        let f = AXFixtureScene.windowFrame
        let button = scene.backend.add("AXButton", subrole: subrole, in: scene.window, frame: CGRect(x: f.minX + 50, y: f.minY + 4, width: 14, height: 14),
                                       description: "full screen button", actions: ["AXPress"])
        let child = scene.backend.add("AXGroup", in: button, frame: CGRect(x: f.minX + 40, y: f.minY + 20, width: 200, height: 80), title: "Tiling")
        scene.backend.set("AXParent", .element(scene.app), on: child)
        for attribute in windowAttributes { scene.backend.set(attribute, .element(button), on: scene.window) }
        return (button, child)
    }

    @Test("A full screen button the window names is a leaf: its system subtree neither adds elements nor makes the snapshot incomplete")
    func verifiedTitleBarButtonIsLeaf() async throws {
        for (subrole, attribute) in [("AXFullScreenButton", "AXFullScreenButton"), ("AXFullScreenButton", "AXZoomButton"),
                                     ("AXZoomButton", "AXZoomButton"), ("AXCloseButton", "AXCloseButton"), ("AXMinimizeButton", "AXMinimizeButton")] {
            let scene = AXFixtureScene()
            let (_, child) = titleBarButton(scene, subrole: subrole, windowAttributes: [attribute])
            let service = try await scene.scopedService()
            scene.backend.clearReads()
            let snapshot = try await service.snapshot(generation: 1, geometry: scene.geometry).get()
            #expect(snapshot.isComplete, "\(subrole) named by \(attribute): \(snapshot.incompleteness.rawValue)")
            #expect(snapshot.element(labeled: "full screen button").count == 1, "the button itself is still reported")
            #expect(snapshot.element(labeled: "Tiling").isEmpty)
            #expect(!scene.backend.reads.contains { $0.1 == child }, "nothing is read from the system subtree")
            #expect(snapshot.element(labeled: "Save").count == 2 && snapshot.element(labeled: "Search").count == 1)
        }
    }

    @Test("Without positive identification by the window, a title bar subrole changes nothing: the foreign child stays an unrelated branch")
    func unverifiedTitleBarButtonExpands() async throws {
        // Subrole only: the window does not name the button.
        var scene = AXFixtureScene()
        var (button, child) = titleBarButton(scene, subrole: "AXFullScreenButton")
        var snapshot = try await scene.scopedService().snapshot(generation: 1, geometry: scene.geometry).get()
        #expect(snapshot.incompleteness == .unrelatedBranch)

        // The window names another node.
        scene = AXFixtureScene()
        (button, child) = titleBarButton(scene, subrole: "AXFullScreenButton")
        scene.backend.set("AXFullScreenButton", .element(scene.saveA), on: scene.window)
        snapshot = try await scene.scopedService().snapshot(generation: 1, geometry: scene.geometry).get()
        #expect(snapshot.incompleteness == .unrelatedBranch)

        // The window names it, but under an attribute that does not match its subrole.
        scene = AXFixtureScene()
        (button, child) = titleBarButton(scene, subrole: "AXCloseButton", windowAttributes: ["AXFullScreenButton"])
        snapshot = try await scene.scopedService().snapshot(generation: 1, geometry: scene.geometry).get()
        #expect(snapshot.incompleteness == .unrelatedBranch)

        // Named by the window but not a title bar subrole, or not a button.
        scene = AXFixtureScene()
        (button, child) = titleBarButton(scene, subrole: "AXSomethingElse", windowAttributes: ["AXFullScreenButton"])
        snapshot = try await scene.scopedService().snapshot(generation: 1, geometry: scene.geometry).get()
        #expect(snapshot.incompleteness == .unrelatedBranch)
        scene = AXFixtureScene()
        (button, child) = titleBarButton(scene, subrole: "AXFullScreenButton", windowAttributes: ["AXFullScreenButton"])
        scene.backend.set("AXRole", .string("AXGroup"), on: button)
        snapshot = try await scene.scopedService().snapshot(generation: 1, geometry: scene.geometry).get()
        #expect(snapshot.incompleteness == .unrelatedBranch)

        // Only direct children of the scoped window qualify: the same button
        // inside a group is expanded with every ownership check.
        scene = AXFixtureScene()
        let f = AXFixtureScene.windowFrame
        let nested = scene.backend.add("AXButton", subrole: "AXFullScreenButton", in: scene.toolbar,
                                       frame: CGRect(x: f.minX + 50, y: f.minY + 4, width: 14, height: 14), actions: ["AXPress"])
        let nestedChild = scene.backend.add("AXGroup", in: nested, frame: nil, title: "Tiling")
        scene.backend.set("AXParent", .element(scene.app), on: nestedChild)
        scene.backend.set("AXFullScreenButton", .element(nested), on: scene.window)
        let service = try await scene.scopedService()
        scene.backend.clearReads()
        snapshot = try await service.snapshot(generation: 1, geometry: scene.geometry).get()
        #expect(snapshot.incompleteness == .unrelatedBranch)
        let names = Set(scene.backend.reads.filter { $0.1 == nestedChild }.map(\.0))
        #expect(names.isSubset(of: ["pid", "AXParent"]), "ownership still decides: \(names)")
        _ = (button, child)
    }

    @Test("A verified title bar button's subtree is never read, even a child that claims to be an app control")
    func leafHidesNothingOfTheApp() async throws {
        let scene = AXFixtureScene()
        let (button, _) = titleBarButton(scene, subrole: "AXFullScreenButton", windowAttributes: ["AXFullScreenButton"])
        // An app-owned child of the button (correct AXParent) is not read either:
        // the button's subtree belongs to the system frame, not to app content.
        let owned = scene.backend.add("AXButton", in: button, frame: CGRect(x: -750, y: 104, width: 10, height: 10), title: "Save")
        let service = try await scene.scopedService()
        scene.backend.clearReads()
        let snapshot = try await service.snapshot(generation: 1, geometry: scene.geometry).get()
        #expect(snapshot.isComplete)
        #expect(snapshot.element(labeled: "Save").count == 2, "only the window's own Save buttons")
        #expect(!scene.backend.reads.contains { $0.1 == owned })
    }

    @Test("A title bar check that cannot be read marks the snapshot incomplete and reads nothing below the button")
    func unreadableTitleBarCheck() async throws {
        let scene = AXFixtureScene()
        let (button, child) = titleBarButton(scene, subrole: "AXFullScreenButton", windowAttributes: ["AXFullScreenButton"])
        let service = try await scene.scopedService()
        // The button is described (first role and subrole reads); the
        // window's attribute read for the check then fails.
        scene.backend.update(scene.window) { $0.attributeErrors["AXFullScreenButton"] = .cannotComplete }
        scene.backend.clearReads()
        let snapshot = try await service.snapshot(generation: 1, geometry: scene.geometry).get()
        #expect(snapshot.incompleteness == .unreadableSubtree)
        #expect(!scene.backend.reads.contains { $0.1 == child })
        _ = button
    }
}

extension AccessibilitySnapshotTests {
    @Test("Press is offered only for an AXButton exposing AXPress, never a pop-up or secure control")
    func pressOperation() async throws {
        let scene = AXFixtureScene()
        let f = AXFixtureScene.windowFrame
        // A pop-up button without AXShowMenu reads as a button but is never pressable.
        scene.backend.add("AXPopUpButton", in: scene.toolbar, frame: CGRect(x: f.minX + 450, y: f.minY + 5, width: 60, height: 24),
                          title: "Sort", settable: ["AXFocused"], actions: ["AXPress"])
        // A button without AXPress exposes no press.
        scene.backend.add("AXButton", in: scene.toolbar, frame: CGRect(x: f.minX + 520, y: f.minY + 5, width: 60, height: 24),
                          title: "Inert", settable: ["AXFocused"], actions: [])
        let service = try await scene.scopedService()
        let snapshot = try await service.snapshot(generation: 1, geometry: scene.geometry).get()
        let sort = try #require(snapshot.element(labeled: "Sort").first)
        #expect(sort.role == .button)
        #expect(!sort.actions.contains(.press))
        let inert = try #require(snapshot.element(labeled: "Inert").first)
        #expect(inert.role == .button && !inert.actions.contains(.press))
        #expect(snapshot.element(labeled: "Filters").first?.actions.contains(.press) == false)
        let save = try #require(snapshot.element(labeled: "Save").first)
        let facts = try await service.facts(for: save.id, content: .needed(for: .press), geometry: scene.geometry).get()
        #expect(facts.label == "Save")
        #expect(facts.actions.contains(.press))
        #expect(!facts.description.contains("Save"), "labels are redacted from descriptions")
    }

    @Test("A button whose action list cannot be read is never reported, and the snapshot is never complete")
    func unreadableActionList() async throws {
        let scene = AXFixtureScene()
        let f = AXFixtureScene.windowFrame
        let tile = scene.backend.add("AXButton", in: scene.window, frame: CGRect(x: f.minX + 450, y: f.minY + 60, width: 100, height: 100),
                                     description: "Settings")
        // What AppKit answers for a custom button element that implements no
        // press: AXUIElementCopyActionNames fails with kAXErrorFailure.
        #expect(SystemAccessibilityBackend.map(.failure) == .failure(-25200))
        scene.backend.update(tile) { $0.actionsError = SystemAccessibilityBackend.map(.failure) }
        let service = try await scene.scopedService()
        let snapshot = try await service.snapshot(generation: 1, geometry: scene.geometry).get()
        #expect(snapshot.incompleteness == .unreadableSubtree)
        #expect(snapshot.element(labeled: "Settings").isEmpty, "never described with guessed actions")
        #expect(snapshot.element(labeled: "Save").count == 2, "the rest of the window is still reported")

        // An empty but readable action list is no press, not an error.
        scene.backend.update(tile) { $0.actionsError = nil }
        let readable = try await service.snapshot(generation: 2, geometry: scene.geometry).get()
        #expect(readable.isComplete)
        let settings = try #require(readable.element(labeled: "Settings").first)
        #expect(settings.role == .button && settings.isEnabled && settings.isVisible)
        #expect(!settings.actions.contains(.press))

        // A press makes it an actionable button.
        scene.backend.update(tile) { $0.actions = ["AXPress"] }
        let pressable = try await service.snapshot(generation: 3, geometry: scene.geometry).get()
        #expect(pressable.isComplete)
        #expect(pressable.element(labeled: "Settings").first?.actions.contains(.press) == true)
    }
}
