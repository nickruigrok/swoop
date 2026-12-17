import CoreGraphics
import Foundation
import Testing
@testable import SwoopKit

@Suite("Native dispatch")
struct NativeDispatchTests {
    /// Snapshot, then the facts the core would authorize with.
    private func prepare(_ scene: AXFixtureScene, label: String? = nil, role: AccessibilityRole? = nil, primitive: NativePrimitive,
                         limits: AccessibilityLimits = .default) async throws -> (AccessibilityService<FakeAXBackend>, NativeDispatchRequest) {
        let service = try await scene.scopedService(limits: limits)
        let snapshot = try await service.snapshot(generation: 1, geometry: scene.geometry).get()
        let element = try #require(snapshot.elements.first { (label == nil || $0.label == label) && (role == nil || $0.role == role) })
        let facts = try await service.facts(for: element.id, content: .needed(for: primitive), geometry: scene.geometry).get()
        let request = NativeDispatchRequest(generation: 1, actionID: 100, elementID: element.id, primitive: primitive, geometry: scene.geometry, authorized: facts)
        return (service, request)
    }

    private func refusal(_ report: NativeDispatchReport) -> DispatchRefusal? {
        if case .notPerformed(let refusal) = report.outcome { return refusal }
        return nil
    }

    @Test("Focus: one AXFocused set after fresh preconditions, evidence read separately")
    func focus() async throws {
        let scene = AXFixtureScene()
        let (service, request) = try await prepare(scene, label: "Search", primitive: .focus)
        scene.armActing()
        let report = await service.perform(request)
        #expect(report.outcome == .submitted(error: nil))
        #expect(report.preconditions?.observationSequence ?? 0 > request.authorized.observationSequence)
        #expect(scene.backend.mutations.map(\.0) == [.setFocused])
        #expect(scene.backend.mutations.map(\.1) == [scene.search])

        let evidence = try await service.facts(for: request.elementID, content: [], geometry: scene.geometry).get()
        #expect(evidence.focus == .element(request.elementID))
    }

    @Test("Each action ID is dispatched at most once, even after a failure")
    func singleDispatch() async throws {
        let scene = AXFixtureScene()
        let (service, request) = try await prepare(scene, label: "Search", primitive: .focus)
        scene.armActing()
        #expect(await service.perform(request).outcome == .submitted(error: nil))
        #expect(refusal(await service.perform(request)) == .duplicateAction)

        var refused = request
        refused.actionID = 101
        refused.generation = 2
        #expect(refusal(await service.perform(refused)) == .cancelled)
        scene.gate.arm(generation: 2, phase: .acting)
        #expect(refusal(await service.perform(refused)) == .duplicateAction, "a refused ID is consumed too")
        #expect(scene.backend.mutations.count == 1)
    }

    @Test("No dispatch without an armed gate, reliable observation or the current generation")
    func gateRequired() async throws {
        let scene = AXFixtureScene()
        let (service, request) = try await prepare(scene, label: "Search", primitive: .focus)
        var next = request

        #expect(refusal(await service.perform(next)) == .cancelled, "the gate is not at this generation")
        scene.gate.arm(generation: 1, phase: .acting)
        next.actionID += 1
        #expect(refusal(await service.perform(next)) == .inputObservationUnavailable)
        scene.gate.setInputObservationReliable(true)
        scene.gate.arm(generation: 1, phase: .awaitingApproval)
        next.actionID += 1
        #expect(refusal(await service.perform(next)) == .notArmed)
        scene.gate.arm(generation: 1, phase: .acting)
        scene.gate.cancel(.userInput)
        next.actionID += 1
        #expect(refusal(await service.perform(next)) == .cancelled)
        #expect(scene.backend.mutations.isEmpty)
    }

    @Test("Takeover observed while preconditions are read stops the effect at the final check")
    func takeoverDuringPreconditions() async throws {
        let scene = AXFixtureScene()
        let source = FakeAXInputSource()
        let monitor = TakeoverMonitor(source: source, gate: scene.gate, ownProcessID: AXFixtureScene.ownPID)
        let (service, request) = try await prepare(scene, label: "Search", primitive: .insertText("invoice"))
        #expect(monitor.start(targetProcessID: AXFixtureScene.pid))
        scene.gate.arm(generation: 1, phase: .acting)
        scene.backend.focus(scene.search, application: scene.app)
        let authorized = try await service.facts(for: request.elementID, content: [.value, .selection], geometry: scene.geometry).get()
        var typed = request
        typed.authorized = authorized

        // The user presses a key while the worker re-reads the field.
        scene.backend.onCall = { name in
            if name == "AXSelectedTextRange" {
                source.send(RawInputEvent(kind: .key, targetProcessID: AXFixtureScene.pid, sourceProcessID: 0, isFromHIDSystem: true, uptimeNanoseconds: 5))
            }
        }
        let report = await service.perform(typed)
        #expect(refusal(report) == .cancelled)
        #expect(report.preconditions != nil, "preconditions were read, then the gate refused")
        #expect(scene.backend.mutations.isEmpty, "pending text is never submitted after takeover")
    }

    @Test("Search and type: focus, verify, then insert the approved literal exactly once")
    func searchAndType() async throws {
        let scene = AXFixtureScene()
        let service = try await scene.scopedService()
        scene.armActing(generation: 1)

        let snapshot = try await service.snapshot(generation: 1, geometry: scene.geometry).get()
        let search = try #require(snapshot.element(labeled: "Search").first)
        let before = try await service.facts(for: search.id, content: [], geometry: scene.geometry).get()
        let focus = NativeDispatchRequest(generation: 1, actionID: 1, elementID: search.id, primitive: .focus, geometry: scene.geometry, authorized: before)
        #expect(await service.perform(focus).outcome == .submitted(error: nil))
        let focused = try await service.facts(for: search.id, content: [.value, .selection], geometry: scene.geometry).get()
        #expect(focused.focus == .element(search.id))

        // Approval: dispatch suspended, then a new acting phase.
        scene.gate.arm(generation: 1, phase: .awaitingApproval)
        scene.gate.arm(generation: 1, phase: .acting)
        let insert = NativeDispatchRequest(generation: 1, actionID: 2, elementID: search.id, primitive: .insertText("invoice"), geometry: scene.geometry, authorized: focused)
        #expect(await service.perform(insert).outcome == .submitted(error: nil))
        #expect(await service.perform(insert).outcome == .notPerformed(.duplicateAction))

        let evidence = try await service.facts(for: search.id, content: [.value, .selection], geometry: scene.geometry).get()
        #expect(evidence.value == "invoice")
        #expect(evidence.selection == AccessibilityTextSelection(start: 7, length: 0))
        #expect(scene.backend.mutations.map(\.0) == [.setFocused, .replaceSelectedText("invoice")])
    }

    @Test("Text insertion refuses secure fields, secure input, lost focus, inactive apps and changed text")
    func insertionRefusals() async throws {
        func focusedScene() -> AXFixtureScene {
            let scene = AXFixtureScene()
            scene.backend.focus(scene.search, application: scene.app)
            return scene
        }

        var scene = focusedScene()
        var (service, request) = try await prepare(scene, label: "Search", primitive: .insertText("hello"))
        scene.armActing()
        scene.backend.secureInput = true
        #expect(refusal(await service.perform(request)) == .secureInputActive)

        scene = focusedScene()
        (service, request) = try await prepare(scene, label: "Search", primitive: .insertText("hello"))
        scene.armActing()
        scene.backend.set("AXValue", .string("x"), on: scene.search)
        #expect(refusal(await service.perform(request)) == .textStateChanged)

        scene = focusedScene()
        (service, request) = try await prepare(scene, label: "Search", primitive: .insertText("hello"))
        scene.armActing()
        scene.backend.set("AXSelectedTextRange", nil, on: scene.search)
        #expect(refusal(await service.perform(request)) == .textStateChanged, "an unreadable selection cannot be verified")

        scene = focusedScene()
        (service, request) = try await prepare(scene, label: "Search", primitive: .insertText("hello"))
        scene.armActing()
        scene.backend.focusedApplication = 999
        #expect(refusal(await service.perform(request)) == .applicationNotFocused)

        scene = focusedScene()
        (service, request) = try await prepare(scene, label: "Search", primitive: .insertText("hello"))
        scene.armActing()
        scene.backend.focus(scene.saveA, application: scene.app)
        #expect(refusal(await service.perform(request)) == .focusChanged)

        scene = AXFixtureScene()
        (service, request) = try await prepare(scene, label: "Search", primitive: .insertText("hello"))
        scene.armActing()
        #expect(refusal(await service.perform(request)) == .focusChanged, "insertion needs the target focused")

        scene = focusedScene()
        (service, request) = try await prepare(scene, label: "Search", primitive: .insertText("a\nb"))
        scene.armActing()
        #expect(refusal(await service.perform(request)) == .invalidLiteral)

        scene = AXFixtureScene()
        scene.backend.focus(scene.password, application: scene.app)
        (service, request) = try await prepare(scene, role: .textField, primitive: .insertText("hunter2"))
        #expect(request.authorized.isSecure)
        #expect(request.authorized.value == nil, "a secure field's value is never read")
        scene.armActing()
        #expect(refusal(await service.perform(request)) == .secureField)
        #expect(!scene.backend.reads.contains { $0.1 == scene.password && $0.0 == "AXValue" })

        #expect(scene.backend.mutations.isEmpty)
    }

    @Test("A moved window, a destroyed element, a dialog or changed bounds refuse without effect")
    func targetChanges() async throws {
        var scene = AXFixtureScene()
        var (service, request) = try await prepare(scene, label: "Search", primitive: .focus)
        scene.armActing()
        scene.backend.set("AXPosition", .point(CGPoint(x: 0, y: 0)), on: scene.window)
        #expect(refusal(await service.perform(request)) == .accessibility(.geometryChanged))

        scene = AXFixtureScene()
        (service, request) = try await prepare(scene, label: "Search", primitive: .focus)
        scene.armActing()
        scene.backend.remove(scene.search)
        #expect(refusal(await service.perform(request)) == .accessibility(.staleElement))

        scene = AXFixtureScene()
        (service, request) = try await prepare(scene, label: "Search", primitive: .focus)
        scene.armActing()
        scene.backend.add("AXSheet", in: scene.window, frame: AXFixtureScene.windowFrame)
        #expect(refusal(await service.perform(request)) == .blockedByDialog)

        scene = AXFixtureScene()
        (service, request) = try await prepare(scene, label: "Search", primitive: .focus)
        scene.armActing()
        scene.backend.set("AXSize", .size(CGSize(width: 120, height: 24)), on: scene.search)
        #expect(refusal(await service.perform(request)) == .targetChanged)

        scene = AXFixtureScene()
        (service, request) = try await prepare(scene, label: "Search", primitive: .focus)
        scene.armActing()
        scene.backend.set("AXEnabled", .bool(false), on: scene.search)
        #expect(refusal(await service.perform(request)) == .targetChanged)

        scene = AXFixtureScene()
        (service, request) = try await prepare(scene, label: "Search", primitive: .focus)
        scene.armActing()
        var forged = request
        forged.elementID = 999_999
        #expect(refusal(await service.perform(forged)) == .targetChanged, "authorized facts must name the same element")
        forged.authorized.elementID = 999_999
        forged.actionID += 1
        #expect(refusal(await service.perform(forged)) == .accessibility(.unknownElement))

        #expect(scene.backend.mutations.isEmpty)
    }

    @Test("Unsupported primitives are refused instead of substituted")
    func unsupported() async throws {
        let scene = AXFixtureScene()
        let (service, request) = try await prepare(scene, label: "Save", primitive: .focus)
        scene.armActing()
        var menu = request
        menu.primitive = .openMenu
        #expect(refusal(await service.perform(menu)) == .targetChanged, "a plain button exposes no menu operation")
        var typing = request
        typing.actionID += 1
        typing.primitive = .insertText("x")
        #expect(refusal(await service.perform(typing)) != nil)
        #expect(scene.backend.mutations.isEmpty)
    }

    @Test("Open menu uses AXShowMenu once; menu state is evidence")
    func openMenu() async throws {
        let scene = AXFixtureScene()
        let (service, request) = try await prepare(scene, label: "Filters", primitive: .openMenu)
        #expect(request.authorized.menuOpen == false)
        scene.armActing()
        #expect(await service.perform(request).outcome == .submitted(error: nil))
        #expect(scene.backend.mutations.map(\.0) == [.showMenu])
        let evidence = try await service.facts(for: request.elementID, content: .menuState, geometry: scene.geometry).get()
        #expect(evidence.menuOpen == true)
    }

    @Test("Scroll: one step action on the scroll bar, or one bounded value step, never repeated")
    func scroll() async throws {
        let scene = AXFixtureScene()
        let (service, request) = try await prepare(scene, role: .scrollArea, primitive: .scroll(.down))
        #expect(request.authorized.scroll == AccessibilityScrollFacts(position: 0, atStart: true, atEnd: false))
        scene.armActing()
        #expect(await service.perform(request).outcome == .submitted(error: nil))
        #expect(scene.backend.mutations.map(\.0) == [.increment])
        #expect(scene.backend.mutations.map(\.1) == [scene.scrollBar])
        let evidence = try await service.facts(for: request.elementID, content: .scroll, geometry: scene.geometry).get()
        #expect((evidence.scroll?.position ?? 0) > 0)

        let valueScene = AXFixtureScene()
        valueScene.backend.update(valueScene.scrollBar) { spec in
            spec.actions = []
            spec.settable = ["AXValue"]
            spec.attributes["AXValue"] = .number(0.5)
        }
        var limits = AccessibilityLimits()
        limits.scrollValueStep = 0.125
        let (valueService, up) = try await prepare(valueScene, role: .scrollArea, primitive: .scroll(.up), limits: limits)
        valueScene.armActing()
        #expect(await valueService.perform(up).outcome == .submitted(error: nil))
        #expect(valueScene.backend.mutations.map(\.0) == [.setScrollBarValue(0.375)])

        let fixed = AXFixtureScene()
        fixed.backend.update(fixed.scrollBar) { $0.actions = [] }
        let service2 = try await fixed.scopedService()
        let snapshot = try await service2.snapshot(generation: 1, geometry: fixed.geometry).get()
        #expect(snapshot.elements.first { $0.role == .scrollArea }?.actions.contains(.scroll) == false)
    }

    @Test("Errors that prove no effect are refusals; ambiguous errors are submitted and never retried")
    func nativeErrors() async throws {
        let scene = AXFixtureScene()
        scene.backend.update(scene.search) { $0.applyError = .attributeUnsupported }
        let (service, request) = try await prepare(scene, label: "Search", primitive: .focus)
        scene.armActing()
        #expect(refusal(await service.perform(request)) == .rejected(.attributeUnsupported))

        let busy = AXFixtureScene()
        busy.backend.update(busy.search) { $0.applyError = .cannotComplete }
        let (busyService, busyRequest) = try await prepare(busy, label: "Search", primitive: .focus)
        busy.armActing()
        #expect(await busyService.perform(busyRequest).outcome == .submitted(error: .cannotComplete))
        #expect(busy.backend.mutations.count == 1)
    }

    @Test("Preconditions compare every authorized fact")
    func preconditionRules() {
        let base = AccessibilityFacts(elementID: 5, observationSequence: 1, geometryRevision: 1, focus: .element(5), role: .searchField,
                                      actions: [.focus, .insertText], isEnabled: true, isVisible: true, isSecure: false, isBlocked: false,
                                      isApplicationFocused: true, bounds: CGRect(x: 0, y: 0, width: 10, height: 10),
                                      value: "", selection: AccessibilityTextSelection(start: 0, length: 0), scroll: nil, menuOpen: nil)
        var fresh = base
        fresh.observationSequence = 2
        let check = { (primitive: NativePrimitive, fresh: AccessibilityFacts) in
            DispatchPreconditions.check(primitive, elementID: 5, authorized: base, fresh: fresh, boundsTolerance: 1)
        }
        #expect(check(.insertText("a"), fresh) == nil)
        #expect(check(.focus, base) == .staleAuthorization)

        var moved = fresh
        moved.bounds.origin.x = 0.5
        #expect(check(.focus, moved) == nil, "within tolerance")
        moved.bounds.origin.x = 2
        #expect(check(.focus, moved) == .targetChanged)

        var revision = fresh
        revision.geometryRevision = 2
        #expect(check(.focus, revision) == .targetChanged)

        var outside = fresh
        outside.focus = .outsideScope(77)
        #expect(check(.focus, outside) == .focusChanged)

        var noActions = fresh
        noActions.actions = [.focus]
        #expect(check(.insertText("a"), noActions) == .targetChanged)
        #expect(check(.scroll(.down), fresh) == .targetChanged)
    }
}

// MARK: - Regressions (review findings)

extension NativeDispatchTests {
    @Test("A newer generation disarmed in Ready refuses the older authorization at dispatch")
    func supersededGeneration() async throws {
        let scene = AXFixtureScene()
        let (service, request) = try await prepare(scene, label: "Search", primitive: .focus)
        scene.armActing(generation: 1)
        scene.gate.disarm(generation: 2)
        #expect(!scene.gate.arm(generation: 1, phase: .acting))
        #expect(refusal(await service.perform(request)) == .cancelled)
        #expect(scene.backend.mutations.isEmpty)
    }

    @Test("Every primitive needs readable focus and the target application active, at authorization and at dispatch")
    func focusAndActiveApplication() async throws {
        // Unknown focus (focus tracking unsupported) at authorization and now: never matches.
        var scene = AXFixtureScene()
        scene.backend.update(scene.app) { $0.attributeErrors["AXFocusedUIElement"] = .attributeUnsupported }
        var (service, request) = try await prepare(scene, role: .scrollArea, primitive: .scroll(.down))
        #expect(request.authorized.focus == .unknown)
        scene.armActing()
        #expect(refusal(await service.perform(request)) == .focusChanged)

        // Focus becomes unreadable after authorization.
        scene = AXFixtureScene()
        (service, request) = try await prepare(scene, label: "Filters", primitive: .openMenu)
        scene.armActing()
        scene.backend.focus(nil, application: scene.app)
        #expect(refusal(await service.perform(request)) == .focusChanged)

        // Another application is active: no primitive dispatches.
        for primitive in [NativePrimitive.focus, .scroll(.down)] {
            scene = AXFixtureScene()
            (service, request) = try await prepare(scene, role: primitive == .focus ? .searchField : .scrollArea, primitive: primitive)
            scene.armActing()
            scene.backend.focusedApplication = 999
            #expect(refusal(await service.perform(request)) == .applicationNotFocused, "\(primitive)")
        }

        // The active application cannot be determined.
        scene = AXFixtureScene()
        (service, request) = try await prepare(scene, label: "Search", primitive: .focus)
        scene.armActing()
        scene.backend.focusedApplicationError = .cannotComplete
        #expect(refusal(await service.perform(request)) == .applicationNotFocused)
        #expect(scene.backend.mutations.isEmpty)
    }

    @Test("The final check re-reads focus and the active application independently of the fresh facts")
    func independentFinalCheck() async throws {
        var scene = AXFixtureScene()
        var (service, request) = try await prepare(scene, label: "Search", primitive: .focus)
        scene.armActing()
        let counter = AXCounter()
        let backend = scene.backend, saveA = scene.saveA, app = scene.app
        // After the fresh facts were read (first active-application read), focus moves.
        backend.onCall = { name in
            if name == "focusedApplication", counter.next(name) == 1 { backend.focus(saveA, application: app) }
        }
        #expect(refusal(await service.perform(request)) == .focusChanged)
        #expect(scene.backend.mutations.isEmpty)

        scene = AXFixtureScene()
        (service, request) = try await prepare(scene, label: "Search", primitive: .focus)
        scene.armActing()
        let counter2 = AXCounter()
        let backend2 = scene.backend
        // The final check's classification read (the second subrole read); the active application is read next.
        backend2.onCall = { name in
            if name == "AXSubrole", counter2.next(name) == 2 { backend2.focusedApplication = 999 }
        }
        #expect(refusal(await service.perform(request)) == .applicationNotFocused)
        #expect(scene.backend.mutations.isEmpty)
    }

    @Test("A target that turns secure, or Secure Event Input, right before the effect refuses every primitive")
    func secureRecheckAtDispatch() async throws {
        var scene = AXFixtureScene()
        var (service, request) = try await prepare(scene, label: "Search", primitive: .focus)
        scene.armActing()
        let counter = AXCounter()
        let backend = scene.backend
        let field = scene.search
        backend.onCall = { name in
            if name == "focusedApplication", counter.next(name) == 1 { backend.set("AXSubrole", .string("AXSecureTextField"), on: field) }
        }
        #expect(refusal(await service.perform(request)) == .secureField)

        scene = AXFixtureScene()
        (service, request) = try await prepare(scene, role: .scrollArea, primitive: .scroll(.down))
        scene.armActing()
        let counter2 = AXCounter()
        let backend2 = scene.backend
        backend2.onCall = { name in
            // The final check's active-application read: the next call is the effect.
            if name == "focusedApplication", counter2.next(name) == 2 { backend2.secureInput = true }
        }
        #expect(refusal(await service.perform(request)) == .secureInputActive, "takeover cannot see keystrokes")

        scene = AXFixtureScene()
        (service, request) = try await prepare(scene, label: "Filters", primitive: .openMenu)
        scene.armActing()
        scene.backend.secureInput = true
        #expect(refusal(await service.perform(request)) == .secureInputActive)
        #expect(scene.backend.mutations.isEmpty)
    }

    @Test("Takeover lost or compromised during dispatch inhibits Act")
    func takeoverCompromised() async throws {
        let scene = AXFixtureScene()
        let source = FakeAXInputSource()
        let monitor = TakeoverMonitor(source: source, gate: scene.gate, ownProcessID: AXFixtureScene.ownPID)
        let (service, request) = try await prepare(scene, label: "Search", primitive: .focus)
        #expect(monitor.start(targetProcessID: AXFixtureScene.pid))
        scene.gate.arm(generation: 1, phase: .acting)
        scene.backend.onCall = { name in if name == "AXSubrole" { source.loseReliability() } }
        #expect(refusal(await service.perform(request)) == .cancelled)
        #expect(scene.backend.mutations.isEmpty)
        scene.backend.onCall = nil

        let report = await service.capabilityReport(geometry: scene.geometry, takeover: monitor.status)
        #expect(report.takeoverDetection == .temporarilyUnavailable)
    }

    @Test("Capabilities measure focus tracking, scope verification and Secure Event Input")
    func capabilityReport() async throws {
        let scene = AXFixtureScene()
        let service = try await scene.scopedService()
        let all = await service.capabilityReport(geometry: scene.geometry, takeover: .available)
        #expect(all == AccessibilityCapabilityReport(trusted: true, scopeResolved: true, focusTracking: true, takeover: .available))

        scene.backend.focusedApplicationError = .cannotComplete
        #expect(await service.capabilityReport(geometry: scene.geometry, takeover: .available).focusTracking == .temporarilyUnavailable)
        scene.backend.focusedApplicationError = nil
        scene.backend.update(scene.saveB) { $0.processID = 999 }
        #expect(await service.capabilityReport(geometry: scene.geometry, takeover: .available).focusTracking == .temporarilyUnavailable,
                "focus that cannot be placed is not tracked")
        scene.backend.update(scene.saveB) { $0.processID = AXFixtureScene.pid }

        scene.backend.secureInput = true
        #expect(await service.capabilityReport(geometry: scene.geometry, takeover: .available).takeoverDetection == .temporarilyUnavailable)
        scene.backend.secureInput = false

        scene.backend.set("AXPosition", .point(.zero), on: scene.window)
        let moved = await service.capabilityReport(geometry: scene.geometry, takeover: .available)
        #expect(moved.targetVerification == .temporarilyUnavailable && moved.nativeEffects == .temporarilyUnavailable)

        scene.backend.trusted = false
        #expect(await service.capabilityReport(geometry: scene.geometry, takeover: .available).semanticAccess == .permissionRequired)
    }

    @Test("Scroll dispatch goes to the authorized scroll bar: swapped bars and sliders are refused")
    func scrollBarBinding() async throws {
        // Swapped for another valid scroll bar after authorization.
        var scene = AXFixtureScene()
        var (service, request) = try await prepare(scene, role: .scrollArea, primitive: .scroll(.down))
        scene.armActing()
        let f = AXFixtureScene.windowFrame
        let other = scene.backend.add("AXScrollBar", in: scene.scrollArea, frame: CGRect(x: f.minX + 575, y: f.minY + 90, width: 15, height: 300),
                                      actions: ["AXIncrement", "AXDecrement"], extra: ["AXValue": .number(0)])
        scene.backend.set("AXVerticalScrollBar", .element(other), on: scene.scrollArea)
        #expect(refusal(await service.perform(request)) == .targetChanged)

        // Swapped for a slider after authorization.
        scene = AXFixtureScene()
        (service, request) = try await prepare(scene, role: .scrollArea, primitive: .scroll(.down))
        scene.armActing()
        let slider = scene.backend.add("AXSlider", in: scene.scrollArea, frame: nil, actions: ["AXIncrement", "AXDecrement"], extra: ["AXValue": .number(0)])
        scene.backend.set("AXVerticalScrollBar", .element(slider), on: scene.scrollArea)
        #expect(refusal(await service.perform(request)) == .targetChanged)

        // Swapped between the fresh read and the effect.
        scene = AXFixtureScene()
        (service, request) = try await prepare(scene, role: .scrollArea, primitive: .scroll(.down))
        scene.armActing()
        let late = scene.backend.add("AXScrollBar", in: scene.scrollArea, frame: nil, actions: ["AXIncrement", "AXDecrement"], extra: ["AXValue": .number(0)])
        let backend = scene.backend, area = scene.scrollArea
        backend.onCall = { name in if name == "AXValue" { backend.set("AXVerticalScrollBar", .element(late), on: area) } }
        #expect(refusal(await service.perform(request)) == .targetChanged)

        // Authorized facts that never bound a bar (forged sequence).
        scene = AXFixtureScene()
        (service, request) = try await prepare(scene, role: .scrollArea, primitive: .scroll(.down))
        scene.armActing()
        request.authorized.observationSequence = 0
        #expect(refusal(await service.perform(request)) == .targetChanged)
        #expect(scene.backend.mutations.isEmpty)
    }

    @Test("Value-step scrolling clamps at the edges; an unreadable value refuses")
    func scrollValueEdges() async throws {
        func valueScene(_ value: AXAttributeValue<Int>?) -> AXFixtureScene {
            let scene = AXFixtureScene()
            scene.backend.update(scene.scrollBar) { spec in
                spec.actions = []
                spec.settable = ["AXValue"]
                spec.attributes["AXValue"] = value
            }
            return scene
        }
        var scene = valueScene(.number(0.98))
        var (service, request) = try await prepare(scene, role: .scrollArea, primitive: .scroll(.down))
        scene.armActing()
        #expect(await service.perform(request).outcome == .submitted(error: nil))
        #expect(scene.backend.mutations.map(\.0) == [.setScrollBarValue(1)])

        scene = valueScene(.number(0))
        (service, request) = try await prepare(scene, role: .scrollArea, primitive: .scroll(.up))
        scene.armActing()
        #expect(await service.perform(request).outcome == .submitted(error: nil))
        #expect(scene.backend.mutations.map(\.0) == [.setScrollBarValue(0)])

        scene = valueScene(nil)
        (service, request) = try await prepare(scene, role: .scrollArea, primitive: .scroll(.down))
        #expect(request.authorized.scroll == nil)
        scene.armActing()
        #expect(refusal(await service.perform(request)) == .accessibility(.unreadable))
        #expect(scene.backend.mutations.isEmpty)
    }
}

extension NativeDispatchTests {
    @Test("Preconditions: unknown focus and an inactive application refuse every primitive")
    func preconditionFocusRules() {
        var base = AccessibilityFacts(elementID: 5, observationSequence: 1, geometryRevision: 1, focus: .element(9), role: .scrollArea,
                                      actions: [.focus, .scroll, .openMenu], isEnabled: true, isVisible: true, isSecure: false, isBlocked: false,
                                      isApplicationFocused: true, bounds: CGRect(x: 0, y: 0, width: 10, height: 10),
                                      value: nil, selection: nil, scroll: nil, menuOpen: nil)
        var fresh = base
        fresh.observationSequence = 2
        for primitive in [NativePrimitive.focus, .scroll(.down)] {
            #expect(DispatchPreconditions.check(primitive, elementID: 5, authorized: base, fresh: fresh, boundsTolerance: 1) == nil)

            var unknown = fresh
            unknown.focus = .unknown
            var unknownBase = base
            unknownBase.focus = .unknown
            #expect(DispatchPreconditions.check(primitive, elementID: 5, authorized: unknownBase, fresh: unknown, boundsTolerance: 1) == .focusChanged,
                    "unknown never equals unknown")
            #expect(DispatchPreconditions.check(primitive, elementID: 5, authorized: base, fresh: unknown, boundsTolerance: 1) == .focusChanged)

            var inactive = fresh
            inactive.isApplicationFocused = false
            #expect(DispatchPreconditions.check(primitive, elementID: 5, authorized: base, fresh: inactive, boundsTolerance: 1) == .applicationNotFocused)
            var inactiveBase = base
            inactiveBase.isApplicationFocused = false
            #expect(DispatchPreconditions.check(primitive, elementID: 5, authorized: inactiveBase, fresh: fresh, boundsTolerance: 1) == .applicationNotFocused)
        }
        base.role = .menuButton
        fresh.role = .menuButton
        fresh.isApplicationFocused = false
        #expect(DispatchPreconditions.check(.openMenu, elementID: 5, authorized: base, fresh: fresh, boundsTolerance: 1) == .applicationNotFocused)
    }
}

// MARK: - Focus tracking, hand-back and verification evidence

extension NativeDispatchTests {
    /// Another ordinary window of the fixture application, focused.
    @discardableResult
    private func focusOtherWindow(_ scene: AXFixtureScene, subrole: String? = nil, extra: [String: AXAttributeValue<Int>] = [:]) -> Int {
        let other = scene.backend.add("AXWindow", subrole: subrole, in: scene.app, frame: CGRect(x: 0, y: 0, width: 300, height: 200),
                                      title: "Other", extra: extra)
        scene.backend.set("AXFocusedWindow", .element(other), on: scene.app)
        return other
    }

    private func restoreWindow(_ scene: AXFixtureScene) {
        scene.backend.set("AXFocusedWindow", .element(scene.window), on: scene.app)
    }

    private func failure(_ result: Result<AccessibilityFacts, AccessibilityFailure>) -> AccessibilityFailure? {
        if case .failure(let failure) = result { return failure }
        return nil
    }

    @Test("Focus tracking is claimed only when dispatch can rely on it: not for unsupported focus, another window or a dialog")
    func focusTrackingClaims() async throws {
        let scene = AXFixtureScene()
        let service = try await scene.scopedService()
        let report = { await service.capabilityReport(geometry: scene.geometry, takeover: .available) }
        #expect(await report().focusTracking == .available)

        scene.backend.focus(nil, application: scene.app)
        #expect(await report().focusTracking == .available, "no focused control in the selected window is known focus")
        scene.backend.update(scene.app) { $0.attributeErrors["AXFocusedUIElement"] = .attributeUnsupported }
        #expect(await report().focusTracking == .temporarilyUnavailable, "dispatch refuses unknown focus, so it is not claimed")
        scene.backend.set("AXFocusedUIElement", .string("not an element"), on: scene.app)
        scene.backend.update(scene.app) { $0.attributeErrors = [:] }
        #expect(await report().focusTracking == .temporarilyUnavailable, "an unexpected value type is unknown focus")
        scene.backend.update(scene.app) { $0.attributeErrors["AXFocusedUIElement"] = .cannotComplete }
        #expect(await report().focusTracking == .temporarilyUnavailable)
        scene.backend.update(scene.app) { $0.attributeErrors = [:] }
        scene.backend.focus(scene.saveB, application: scene.app)

        focusOtherWindow(scene)
        #expect(await report().focusTracking == .temporarilyUnavailable, "another window needs the selected window handed back")
        focusOtherWindow(scene, subrole: "AXDialog")
        #expect(await report().focusTracking == .temporarilyUnavailable)
        scene.backend.set("AXFocusedWindow", nil, on: scene.app)
        #expect(await report().focusTracking == .temporarilyUnavailable, "an unreadable focused window is not the selected one")
        restoreWindow(scene)
        #expect(await report().focusTracking == .available)
        #expect(await report() == AccessibilityCapabilityReport(trusted: true, scopeResolved: true, focusTracking: true, takeover: .available))
    }

    @Test("Hand-back: ready only for the active application's selected window with readable focus")
    func handBack() async throws {
        let scene = AXFixtureScene()
        let service = try await scene.scopedService()
        let status = { await service.handBackStatus(geometry: scene.geometry) }
        #expect(await status() == .success(.ready))

        scene.backend.focusedApplication = 999
        #expect(await status() == .success(.applicationInactive))
        scene.backend.focusedApplicationError = .cannotComplete
        #expect(await status() == .success(.applicationInactive), "an unknown active application is not the target")
        scene.backend.focusedApplicationError = nil
        scene.backend.focusedApplication = AXFixtureScene.pid

        let other = focusOtherWindow(scene)
        #expect(await status() == .success(.otherWindowFocused))
        scene.backend.set("AXSubrole", .string("AXDialog"), on: other)
        #expect(await status() == .success(.dialogFocused))
        scene.backend.set("AXSubrole", .string("AXSystemDialog"), on: other)
        #expect(await status() == .success(.dialogFocused))
        scene.backend.set("AXSubrole", nil, on: other)
        scene.backend.set("AXModal", .bool(true), on: other)
        #expect(await status() == .success(.dialogFocused), "a modal window is a dialog")
        scene.backend.update(other) { $0.processID = 999 }
        #expect(await status() == .success(.focusUnknown), "a focused window of another process is not placed")
        restoreWindow(scene)

        let sheet = scene.backend.add("AXSheet", in: scene.window, frame: AXFixtureScene.windowFrame)
        #expect(await status() == .success(.dialogFocused), "a sheet covers the selected window whatever is focused")
        scene.backend.remove(sheet)
        scene.backend.update(scene.window) { $0.children.removeAll { $0 == sheet } }

        scene.backend.focus(nil, application: scene.app)
        #expect(await status() == .success(.ready), "no focused control is known focus")
        scene.backend.update(scene.app) { $0.attributeErrors["AXFocusedUIElement"] = .attributeUnsupported }
        #expect(await status() == .success(.focusUnknown))
        scene.backend.update(scene.app) { $0.attributeErrors = [:] }
        scene.backend.focus(scene.saveB, application: scene.app)
        scene.backend.set("AXFocusedWindow", nil, on: scene.app)
        #expect(await status() == .success(.focusUnknown))
        restoreWindow(scene)

        // Activation lost while the window was read.
        let backend = scene.backend
        backend.onCall = { name in if name == "AXFocusedUIElement" { backend.focusedApplication = 999 } }
        #expect(await status() == .success(.applicationInactive))
        backend.onCall = nil
        backend.focusedApplication = AXFixtureScene.pid
        #expect(await status() == .success(.ready))

        // Scope failures come first and nothing is ever changed or read from fields.
        backend.set("AXPosition", .point(.zero), on: scene.window)
        #expect(await status() == .failure(.geometryChanged))
        await service.endScope()
        #expect(await status() == .failure(.noScope))
        #expect(scene.backend.mutations.isEmpty)
        #expect(!scene.backend.reads.contains { $0.0 == "AXValue" || $0.0 == "AXSelectedTextRange" })
    }

    @Test("Another focused window blocks authorization until the selected window is handed back")
    func handBackBeforeAuthorization() async throws {
        let scene = AXFixtureScene()
        focusOtherWindow(scene)
        let (service, request) = try await prepare(scene, label: "Search", primitive: .focus)
        #expect(request.authorized.isBlocked, "the core refuses blocked facts")
        #expect(await service.handBackStatus(geometry: scene.geometry) == .success(.otherWindowFocused))
        scene.armActing()
        #expect(refusal(await service.perform(request)) == .blockedByDialog)

        restoreWindow(scene)
        #expect(await service.handBackStatus(geometry: scene.geometry) == .success(.ready))
        let authorized = try await service.facts(for: request.elementID, content: [], geometry: scene.geometry).get()
        #expect(!authorized.isBlocked && authorized.isApplicationFocused)
        var next = request
        next.actionID += 1
        next.authorized = authorized
        #expect(await service.perform(next).outcome == .submitted(error: nil))
        #expect(scene.backend.mutations.map(\.0) == [.setFocused])
    }

    @Test("Before dispatch, facts describe an inactive application; after dispatch they cannot verify")
    func verificationNeedsActiveApplication() async throws {
        let scene = AXFixtureScene()
        let (service, request) = try await prepare(scene, label: "Search", primitive: .focus)
        scene.backend.focusedApplication = 999
        let before = try await service.facts(for: request.elementID, content: [], geometry: scene.geometry).get()
        #expect(!before.isApplicationFocused, "pre-dispatch facts are reported, the core refuses them")
        scene.backend.focusedApplication = AXFixtureScene.pid

        scene.armActing()
        #expect(await service.perform(request).outcome == .submitted(error: nil))
        scene.backend.focusedApplication = 999
        #expect(failure(await service.facts(for: request.elementID, content: [], geometry: scene.geometry)) == .unreadable)

        let next = try await service.facts(for: request.elementID, content: [], geometry: scene.geometry,
                                           purpose: .precondition).get()
        #expect(!next.isApplicationFocused)
        let evidencePurpose = AccessibilityFactsPurpose.verification(actionID: request.actionID, generation: request.generation)
        #expect(failure(await service.facts(for: request.elementID, content: [], geometry: scene.geometry,
                                            purpose: evidencePurpose)) == .unreadable)
        scene.backend.focusedApplication = AXFixtureScene.pid
        for stale in [AccessibilityFactsPurpose.verification(actionID: request.actionID + 1, generation: request.generation),
                      .verification(actionID: request.actionID, generation: request.generation + 1)] {
            #expect(failure(await service.facts(for: request.elementID, content: [], geometry: scene.geometry,
                                                purpose: stale)) == .staleElement)
        }

        // Activation lost while the evidence was read.
        scene.backend.focusedApplication = AXFixtureScene.pid
        let backend = scene.backend
        let counter = AXCounter()
        backend.onCall = { name in if name == "focusedApplication", counter.next(name) == 2 { backend.focusedApplication = 999 } }
        #expect(failure(await service.facts(for: request.elementID, content: [], geometry: scene.geometry)) == .unreadable)
        backend.onCall = nil
        backend.focusedApplication = AXFixtureScene.pid

        let evidence = try await service.facts(for: request.elementID, content: [], geometry: scene.geometry).get()
        #expect(evidence.focus == .element(request.elementID))
    }

    @Test("After dispatch, evidence from another focused window, a dialog or a changed owner or control cannot verify")
    func verificationRejectsWrongWindowAndControl() async throws {
        func dispatched() async throws -> (AXFixtureScene, AccessibilityService<FakeAXBackend>, NativeDispatchRequest) {
            let scene = AXFixtureScene()
            let (service, request) = try await prepare(scene, label: "Search", primitive: .focus)
            scene.armActing()
            #expect(await service.perform(request).outcome == .submitted(error: nil))
            return (scene, service, request)
        }

        var (scene, service, request) = try await dispatched()
        focusOtherWindow(scene)
        #expect(failure(await service.facts(for: request.elementID, content: [], geometry: scene.geometry)) == .unreadable)
        focusOtherWindow(scene, subrole: "AXDialog")
        #expect(failure(await service.facts(for: request.elementID, content: [], geometry: scene.geometry)) == .unreadable)
        restoreWindow(scene)
        scene.backend.add("AXSheet", in: scene.window, frame: AXFixtureScene.windowFrame)
        #expect(failure(await service.facts(for: request.elementID, content: [], geometry: scene.geometry)) == .unreadable)

        (scene, service, request) = try await dispatched()
        scene.backend.set("AXRole", .string("AXButton"), on: scene.search)
        scene.backend.set("AXSubrole", nil, on: scene.search)
        #expect(failure(await service.facts(for: request.elementID, content: [], geometry: scene.geometry)) == .staleElement)

        (scene, service, request) = try await dispatched()
        scene.backend.set("AXSubrole", .string("AXSecureTextField"), on: scene.search)
        #expect(failure(await service.facts(for: request.elementID, content: [], geometry: scene.geometry)) == .staleElement)

        (scene, service, request) = try await dispatched()
        scene.backend.update(scene.search) { $0.processID = 999 }
        #expect(failure(await service.facts(for: request.elementID, content: [], geometry: scene.geometry)) == .staleElement)

        (scene, service, request) = try await dispatched()
        scene.processes.set(AXFixtureScene.pid, 2)
        #expect(failure(await service.facts(for: request.elementID, content: [], geometry: scene.geometry)) == .ownerChanged)
    }

    @Test("A replaced scroll bar cannot verify a scroll, even when its position moved")
    func verificationRejectsReplacedScrollBar() async throws {
        let scene = AXFixtureScene()
        let (service, request) = try await prepare(scene, role: .scrollArea, primitive: .scroll(.down))
        scene.armActing()
        #expect(await service.perform(request).outcome == .submitted(error: nil))
        let moved = try await service.facts(for: request.elementID, content: .scroll, geometry: scene.geometry).get()
        #expect((moved.scroll?.position ?? 0) > 0, "the bar the dispatch used is evidence")

        let f = AXFixtureScene.windowFrame
        let replacement = scene.backend.add("AXScrollBar", in: scene.scrollArea, frame: CGRect(x: f.minX + 575, y: f.minY + 90, width: 15, height: 300),
                                            actions: ["AXIncrement", "AXDecrement"], extra: ["AXValue": .number(0.9)])
        scene.backend.set("AXVerticalScrollBar", .element(replacement), on: scene.scrollArea)
        #expect(failure(await service.facts(for: request.elementID, content: .scroll, geometry: scene.geometry)) == .staleElement)
        scene.backend.set("AXVerticalScrollBar", nil, on: scene.scrollArea)
        #expect(failure(await service.facts(for: request.elementID, content: .scroll, geometry: scene.geometry)) == .staleElement)
    }

    @Test("Verification ends with the next approval, a newer generation, a new dispatch or a new scope, never with a cancellation")
    func verificationLifetime() async throws {
        func inactiveRead(_ scene: AXFixtureScene, _ service: AccessibilityService<FakeAXBackend>, _ id: UInt64) async -> AccessibilityFailure? {
            scene.backend.focusedApplication = 999
            defer { scene.backend.focusedApplication = AXFixtureScene.pid }
            return failure(await service.facts(for: id, content: [], geometry: scene.geometry))
        }
        func dispatched() async throws -> (AXFixtureScene, AccessibilityService<FakeAXBackend>, NativeDispatchRequest) {
            let scene = AXFixtureScene()
            let (service, request) = try await prepare(scene, label: "Search", primitive: .focus)
            scene.armActing()
            #expect(await service.perform(request).outcome == .submitted(error: nil))
            return (scene, service, request)
        }

        var (scene, service, request) = try await dispatched()
        #expect(await inactiveRead(scene, service, request.elementID) == .unreadable)
        // Other elements are never verification evidence for this dispatch.
        let snapshot = try await service.snapshot(generation: 1, geometry: scene.geometry).get()
        let save = try #require(snapshot.element(labeled: "Save").first)
        #expect(await inactiveRead(scene, service, save.id) == nil)
        scene.gate.arm(generation: 1, phase: .awaitingApproval)
        #expect(await inactiveRead(scene, service, request.elementID) == nil, "the next step's approval reads are pre-dispatch")
        scene.gate.arm(generation: 1, phase: .acting)
        #expect(await inactiveRead(scene, service, request.elementID) == nil, "verification does not resume")

        (scene, service, request) = try await dispatched()
        scene.gate.arm(generation: 2, phase: .acting)
        #expect(await inactiveRead(scene, service, request.elementID) == nil)

        (scene, service, request) = try await dispatched()
        scene.gate.cancel(.userInput)
        #expect(await inactiveRead(scene, service, request.elementID) == .unreadable, "late evidence after takeover stays strict")

        (scene, service, request) = try await dispatched()
        var refused = request
        refused.actionID += 1
        scene.gate.cancel(.requested)
        #expect(refusal(await service.perform(refused)) == .cancelled)
        #expect(await inactiveRead(scene, service, request.elementID) == nil, "a new dispatch attempt ends the previous verification")

        (scene, service, request) = try await dispatched()
        _ = try await service.beginScope(for: scene.descriptor, geometryRevision: 1).get()
        #expect(failure(await service.facts(for: request.elementID, content: [], geometry: scene.geometry)) == .unknownElement)

        // A dispatch refused before any effect never starts verification.
        scene = AXFixtureScene()
        (service, request) = try await prepare(scene, label: "Search", primitive: .focus)
        scene.armActing()
        scene.backend.update(scene.search) { $0.applyError = .attributeUnsupported }
        #expect(refusal(await service.perform(request)) == .rejected(.attributeUnsupported))
        #expect(await inactiveRead(scene, service, request.elementID) == nil)

        // An ambiguous error may have had an effect: verification is strict.
        scene = AXFixtureScene()
        (service, request) = try await prepare(scene, label: "Search", primitive: .focus)
        scene.armActing()
        scene.backend.update(scene.search) { $0.applyError = .cannotComplete }
        #expect(await service.perform(request).outcome == .submitted(error: .cannotComplete))
        #expect(await inactiveRead(scene, service, request.elementID) == .unreadable)
    }
}

// MARK: - No focused control, transient geometry

extension NativeDispatchTests {
    @Test("With no focused control in the selected window, focus, scroll and open menu dispatch; text insertion never does")
    func noFocusedControl() async throws {
        func unfocused() -> AXFixtureScene {
            let scene = AXFixtureScene()
            scene.backend.focus(nil, application: scene.app)
            return scene
        }

        var scene = unfocused()
        var (service, request) = try await prepare(scene, label: "Search", primitive: .focus)
        guard case .outsideScope = request.authorized.focus else {
            Issue.record("expected the no-focus placeholder, got \(request.authorized.focus)")
            return
        }
        scene.armActing()
        #expect(await service.perform(request).outcome == .submitted(error: nil))
        let evidence = try await service.facts(for: request.elementID, content: [], geometry: scene.geometry).get()
        #expect(evidence.focus == .element(request.elementID), "the core verifies focus moving from nothing to the target")

        for (role, primitive) in [(AccessibilityRole.scrollArea, NativePrimitive.scroll(.down)), (.menuButton, .openMenu)] {
            scene = unfocused()
            (service, request) = try await prepare(scene, role: role, primitive: primitive)
            scene.armActing()
            #expect(await service.perform(request).outcome == .submitted(error: nil), "\(primitive)")
        }

        scene = unfocused()
        (service, request) = try await prepare(scene, label: "Search", primitive: .insertText("hello"))
        scene.armActing()
        #expect(refusal(await service.perform(request)) == .focusChanged, "insertion needs the field itself focused")

        // Something gains focus between authorization and dispatch.
        scene = unfocused()
        (service, request) = try await prepare(scene, role: .scrollArea, primitive: .scroll(.down))
        scene.armActing()
        scene.backend.focus(scene.saveA, application: scene.app)
        #expect(refusal(await service.perform(request)) == .focusChanged)

        // Focus becomes unsupported between authorization and dispatch.
        scene = unfocused()
        (service, request) = try await prepare(scene, label: "Search", primitive: .focus)
        scene.armActing()
        scene.backend.update(scene.app) { $0.attributeErrors["AXFocusedUIElement"] = .attributeUnsupported }
        #expect(refusal(await service.perform(request)) == .focusChanged)

        // Between the fresh facts and the effect: the final check re-reads focus.
        scene = unfocused()
        (service, request) = try await prepare(scene, label: "Search", primitive: .focus)
        scene.armActing()
        let counter = AXCounter()
        let backend = scene.backend, saveA = scene.saveA, app = scene.app
        backend.onCall = { name in
            if name == "focusedApplication", counter.next(name) == 1 { backend.focus(saveA, application: app) }
        }
        #expect(refusal(await service.perform(request)) == .focusChanged)

        // No value while another window is focused is unknown, and blocked.
        scene = unfocused()
        focusOtherWindow(scene)
        (service, request) = try await prepare(scene, label: "Search", primitive: .focus)
        #expect(request.authorized.focus == .unknown && request.authorized.isBlocked)
        scene.armActing()
        #expect(refusal(await service.perform(request)) == .blockedByDialog)
        #expect(scene.backend.mutations.count == 0)
    }

    @Test("A geometry update that fails while the window settles is adopted; later work at that revision recovers")
    func transientGeometryUpdate() async throws {
        let scene = AXFixtureScene()
        let service = try await scene.scopedService()
        let snapshot = try await service.snapshot(generation: 1, geometry: scene.geometry).get()
        let searchID = try #require(snapshot.element(labeled: "Search").first?.id)

        // The window server already reports the new frame; Accessibility lags.
        let moved = AXFixtureScene.windowFrame.offsetBy(dx: 40, dy: 10)
        let next = AccessibilityGeometry(revision: 2, frame: moved)
        scene.server.put(WindowDescriptor(windowNumber: 77, processID: AXFixtureScene.pid, applicationName: "Fixture", title: "Fixture", bounds: moved))
        #expect(await service.updateGeometry(next).axFailure == .geometryChanged)
        #expect(await service.snapshot(generation: 1, geometry: next).axFailure == .geometryChanged, "nothing is trusted before it settles")
        #expect(await service.capabilityReport(geometry: next, takeover: .available).targetVerification == .temporarilyUnavailable)
        #expect(await service.handBackStatus(geometry: next) == .failure(.geometryChanged))

        // Accessibility catches up: no further update is needed.
        scene.backend.set("AXPosition", .point(moved.origin), on: scene.window)
        let settled = try await service.snapshot(generation: 1, geometry: next).get()
        #expect(settled.geometryRevision == 2 && settled.element(labeled: "Search").first?.id == searchID)
        #expect(await service.capabilityReport(geometry: next, takeover: .available)
                == AccessibilityCapabilityReport(trusted: true, scopeResolved: true, focusTracking: true, takeover: .available))
        #expect(await service.facts(for: searchID, content: [], geometry: scene.geometry).axFailure == .geometryChanged,
                "the older revision is retired")

        // Minimized and restored at the same place.
        let third = AccessibilityGeometry(revision: 3, frame: moved)
        scene.backend.set("AXMinimized", .bool(true), on: scene.window)
        #expect(await service.updateGeometry(third).axFailure == .windowNotFound)
        #expect(await service.facts(for: searchID, content: [], geometry: third).axFailure == .windowNotFound)
        scene.backend.set("AXMinimized", .bool(false), on: scene.window)
        #expect(try await service.facts(for: searchID, content: [], geometry: third).get().geometryRevision == 3)
        #expect(await service.updateGeometry(third).map(\.geometry) == .success(third), "an identical retry re-verifies")

        // A replaced owner still ends the scope's usefulness at any revision.
        scene.processes.set(AXFixtureScene.pid, 9)
        #expect(await service.updateGeometry(AccessibilityGeometry(revision: 4, frame: moved)).axFailure == .ownerChanged)
        #expect(await service.facts(for: searchID, content: [], geometry: AccessibilityGeometry(revision: 4, frame: moved)).axFailure == .ownerChanged)
    }
}

// MARK: - Window focus identity and strict children

/// Delegates to a ``FakeAXBackend`` but can make `AXChildren` of chosen
/// nodes unsupported or valueless, which the fake itself never reports.
final class ChildrenFailingAXBackend: AccessibilityBackend, @unchecked Sendable {
    typealias Node = Int

    let base: FakeAXBackend
    private let lock = NSLock()
    private var failures: [Int: AXCallError] = [:]

    init(_ base: FakeAXBackend) { self.base = base }

    func failChildren(of node: Int, with error: AXCallError?) { lock.withLock { failures[node] = error } }

    private func failure(_ name: String, _ node: Int) -> AXCallError? {
        name == "AXChildren" ? lock.withLock { failures[node] } : nil
    }

    func isProcessTrusted() -> Bool { base.isProcessTrusted() }
    func applicationElement(for processID: pid_t) -> Int { base.applicationElement(for: processID) }
    func setDefaultMessagingTimeout(seconds: Float) -> Result<Void, AXCallError> { base.setDefaultMessagingTimeout(seconds: seconds) }
    func setMessagingTimeout(seconds: Float, for application: Int) -> Result<Void, AXCallError> {
        base.setMessagingTimeout(seconds: seconds, for: application)
    }
    func processID(of node: Int) -> Result<pid_t, AXCallError> { base.processID(of: node) }
    func attribute(_ name: String, of node: Int) -> Result<AXAttributeValue<Int>, AXCallError> {
        if let error = failure(name, node) { return .failure(error) }
        return base.attribute(name, of: node)
    }
    func elements(_ name: String, of node: Int, limit: Int) -> Result<(nodes: [Int], total: Int), AXCallError> {
        if let error = failure(name, node) { return .failure(error) }
        return base.elements(name, of: node, limit: limit)
    }
    func isSettable(_ name: String, of node: Int) -> Result<Bool, AXCallError> { base.isSettable(name, of: node) }
    func actionNames(of node: Int) -> Result<[String], AXCallError> { base.actionNames(of: node) }
    func focusedApplicationProcessID() -> Result<pid_t, AXCallError> { base.focusedApplicationProcessID() }
    func isSecureEventInputEnabled() -> Bool { base.isSecureEventInputEnabled() }
    func apply(_ mutation: NativeMutation, to node: Int) -> Result<Void, AXCallError> { base.apply(mutation, to: node) }
}

extension AXFixtureScene {
    /// A scoped service over `backend`, which wraps this scene's fake.
    func scopedService(backend: ChildrenFailingAXBackend) async throws -> AccessibilityService<ChildrenFailingAXBackend> {
        let server = server, clock = clock, processes = processes
        let service = AccessibilityService(backend: backend, gate: gate, ownProcessID: Self.ownPID,
                                           windowLookup: { server.lookup($0) }, processIdentity: { processes.identity($0) },
                                           clock: { clock.now })
        _ = try await service.beginScope(for: descriptor, geometryRevision: 1).get()
        return service
    }
}

extension NativeDispatchTests {
    @Test("Unsupported or missing window AXChildren fail closed for hand-back, authorization, dispatch and verification")
    func strictWindowChildren() async throws {
        for error in [AXCallError.attributeUnsupported, .noValue] {
            let scene = AXFixtureScene()
            let backend = ChildrenFailingAXBackend(scene.backend)
            let service = try await scene.scopedService(backend: backend)
            let snapshot = try await service.snapshot(generation: 1, geometry: scene.geometry).get()
            let search = try #require(snapshot.element(labeled: "Search").first)
            let handBack = { await service.handBackStatus(geometry: scene.geometry) }
            let facts = { try await service.facts(for: search.id, content: [], geometry: scene.geometry).get() }
            #expect(await handBack() == .success(.ready))

            backend.failChildren(of: scene.window, with: error)
            #expect(await handBack() == .success(.focusUnknown), "\(error): no children read is not \"no sheet\"")
            #expect(try await facts().isBlocked, "\(error): authorization facts must not claim the window is uncovered")

            // Authorized while the children were readable; they vanish before dispatch.
            backend.failChildren(of: scene.window, with: nil)
            let authorized = try await facts()
            #expect(!authorized.isBlocked)
            backend.failChildren(of: scene.window, with: error)
            scene.armActing()
            var request = NativeDispatchRequest(generation: 1, actionID: 100, elementID: search.id, primitive: .focus,
                                                geometry: scene.geometry, authorized: authorized)
            #expect(refusal(await service.perform(request)) == .blockedByDialog)
            #expect(scene.backend.mutations.isEmpty)

            // Vanishing only at the final check refuses too.
            backend.failChildren(of: scene.window, with: nil)
            request.actionID = 101
            request.authorized = try await facts()
            let counter = AXCounter()
            let window = scene.window
            scene.backend.onCall = { name in
                if name == "focusedApplication", counter.next(name) == 2 { backend.failChildren(of: window, with: error) }
            }
            #expect(refusal(await service.perform(request)) == .focusChanged)
            scene.backend.onCall = nil
            #expect(scene.backend.mutations.isEmpty)

            // After a submitted dispatch, such a read cannot verify.
            backend.failChildren(of: scene.window, with: nil)
            request.actionID = 102
            request.authorized = try await facts()
            #expect(await service.perform(request).outcome == .submitted(error: nil))
            backend.failChildren(of: scene.window, with: error)
            #expect(failure(await service.facts(for: search.id, content: [], geometry: scene.geometry)) == .unreadable)
        }
    }

    @Test("The final check needs the selected window to be the focused window, even while the focused element is still readable")
    func finalCheckWindowIdentity() async throws {
        /// Changes the window state right after the fresh facts were read
        /// (the final check's active-application read), then dispatches.
        func dispatch(changing change: @escaping @Sendable (AXFixtureScene) -> Void) async throws -> (DispatchRefusal?, AXFixtureScene) {
            let scene = AXFixtureScene()
            let (service, request) = try await prepare(scene, label: "Search", primitive: .focus)
            scene.armActing()
            let counter = AXCounter()
            scene.backend.onCall = { name in
                if name == "focusedApplication", counter.next(name) == 2 { change(scene) }
            }
            let outcome = refusal(await service.perform(request))
            scene.backend.onCall = nil
            return (outcome, scene)
        }

        var (outcome, scene) = try await dispatch { scene in
            let other = scene.backend.add("AXWindow", in: scene.app, frame: CGRect(x: 0, y: 0, width: 300, height: 200), title: "Other")
            scene.backend.set("AXFocusedWindow", .element(other), on: scene.app)
        }
        #expect(outcome == .blockedByDialog, "another window focused; AXFocusedUIElement still names a control in the selected window")
        #expect(scene.backend.mutations.isEmpty)

        (outcome, scene) = try await dispatch { $0.backend.set("AXFocusedWindow", nil, on: $0.app) }
        #expect(outcome == .focusChanged, "an unreadable focused window is not the selected window")
        #expect(scene.backend.mutations.isEmpty)

        (outcome, scene) = try await dispatch { $0.backend.set("AXModal", .bool(true), on: $0.window) }
        #expect(outcome == .blockedByDialog, "the selected window turned modal")
        #expect(scene.backend.mutations.isEmpty)

        (outcome, scene) = try await dispatch { $0.backend.add("AXSheet", in: $0.window, frame: AXFixtureScene.windowFrame) }
        #expect(outcome == .blockedByDialog)
        #expect(scene.backend.mutations.isEmpty)

        (outcome, scene) = try await dispatch { _ in }
        #expect(outcome == nil, "unchanged, the dispatch goes ahead")
        #expect(scene.backend.mutations.map(\.0) == [.setFocused])
    }

    @Test("A selected window that is itself a dialog or modal is a dialog, never ready")
    func selectedWindowDialogState() async throws {
        let scene = AXFixtureScene()
        let service = try await scene.scopedService()
        let status = { await service.handBackStatus(geometry: scene.geometry) }
        #expect(await status() == .success(.ready))
        scene.backend.set("AXModal", .bool(true), on: scene.window)
        #expect(await status() == .success(.dialogFocused))
        scene.backend.set("AXModal", nil, on: scene.window)
        for subrole in ["AXDialog", "AXSystemDialog"] {
            scene.backend.set("AXSubrole", .string(subrole), on: scene.window)
            #expect(await status() == .success(.dialogFocused), "\(subrole)")
        }
        scene.backend.set("AXSubrole", .string("AXStandardWindow"), on: scene.window)
        #expect(await status() == .success(.ready))

        // Dispatch refuses a selected window that turned into a dialog after authorization.
        let snapshot = try await service.snapshot(generation: 1, geometry: scene.geometry).get()
        let search = try #require(snapshot.element(labeled: "Search").first)
        let authorized = try await service.facts(for: search.id, content: [], geometry: scene.geometry).get()
        scene.backend.set("AXSubrole", .string("AXDialog"), on: scene.window)
        scene.armActing()
        let request = NativeDispatchRequest(generation: 1, actionID: 100, elementID: search.id, primitive: .focus,
                                            geometry: scene.geometry, authorized: authorized)
        #expect(refusal(await service.perform(request)) == .blockedByDialog)
        #expect(scene.backend.mutations.isEmpty)
    }
}

// MARK: - Read-only checks and verification lifetime

extension NativeDispatchTests {
    @Test("Hand-back and capability checks read focus without issuing element IDs")
    func readOnlyFocusChecks() async throws {
        /// IDs of a snapshot taken with focus on Save B, after `before` ran
        /// while focus was on Save A.
        func ids(before: (AccessibilityService<FakeAXBackend>, AXFixtureScene) async -> Void) async throws -> [UInt64] {
            let scene = AXFixtureScene()
            let service = try await scene.scopedService()
            scene.backend.focus(scene.saveA, application: scene.app)
            await before(service, scene)
            scene.backend.focus(scene.saveB, application: scene.app)
            return try await service.snapshot(generation: 1, geometry: scene.geometry).get().elements.map(\.id)
        }
        let reference = try await ids { _, _ in }
        let checked = try await ids { service, scene in
            for _ in 0..<3 {
                #expect(await service.handBackStatus(geometry: scene.geometry) == .success(.ready))
                #expect(await service.capabilityReport(geometry: scene.geometry, takeover: .available).focusTracking == .available)
            }
        }
        #expect(checked == reference, "Save A got no ID before the snapshot described it")

        // Focus that is known without an element still counts.
        let scene = AXFixtureScene()
        let service = try await scene.scopedService()
        scene.backend.focus(nil, application: scene.app)
        #expect(await service.handBackStatus(geometry: scene.geometry) == .success(.ready))
        scene.backend.update(scene.app) { $0.attributeErrors["AXFocusedUIElement"] = .attributeUnsupported }
        #expect(await service.handBackStatus(geometry: scene.geometry) == .success(.focusUnknown))
    }

    @Test("A clean return to idle ends verification; a cancelled one keeps it strict")
    func verificationEndsWhenIdle() async throws {
        func dispatched() async throws -> (AXFixtureScene, AccessibilityService<FakeAXBackend>, NativeDispatchRequest) {
            let scene = AXFixtureScene()
            let (service, request) = try await prepare(scene, label: "Search", primitive: .focus)
            scene.armActing()
            #expect(await service.perform(request).outcome == .submitted(error: nil))
            return (scene, service, request)
        }
        func inactiveRead(_ scene: AXFixtureScene, _ service: AccessibilityService<FakeAXBackend>, _ id: UInt64) async -> AccessibilityFailure? {
            scene.backend.focusedApplication = 999
            defer { scene.backend.focusedApplication = AXFixtureScene.pid }
            return failure(await service.facts(for: id, content: [], geometry: scene.geometry))
        }

        var (scene, service, request) = try await dispatched()
        scene.gate.disarm(generation: 1)
        #expect(await inactiveRead(scene, service, request.elementID) == nil, "an idle read after the task is ordinary facts")
        scene.gate.arm(generation: 1, phase: .acting)
        #expect(await inactiveRead(scene, service, request.elementID) == nil, "verification does not resume")

        (scene, service, request) = try await dispatched()
        scene.gate.cancel(.userInput)
        #expect(scene.gate.state.phase == .idle)
        #expect(await inactiveRead(scene, service, request.elementID) == .unreadable, "late evidence after takeover stays strict")
    }
}

// MARK: - Press

extension NativeDispatchTests {
    @Test("Press: one AXPress on the approved, labeled button; never replayed")
    func press() async throws {
        let scene = AXFixtureScene()
        let (service, request) = try await prepare(scene, label: "Save", primitive: .press)
        #expect(request.authorized.label == "Save")
        scene.armActing()
        #expect(await service.perform(request).outcome == .submitted(error: nil))
        #expect(scene.backend.mutations.map(\.0) == [.press])
        // The focused Save button is enumerated first: exactly that node is pressed.
        #expect(scene.backend.mutations.map(\.1) == [scene.saveB])
        #expect(refusal(await service.perform(request)) == .duplicateAction)
        #expect(scene.backend.mutations.count == 1)
    }

    @Test("Press refuses a relabeled button, a control that is no longer a plain button and a lost press operation")
    func pressRefusals() async throws {
        let relabeled = AXFixtureScene()
        var (service, request) = try await prepare(relabeled, label: "Save", primitive: .press)
        for node in [relabeled.saveA, relabeled.saveB] { relabeled.backend.set("AXTitle", .string("Delete"), on: node) }
        relabeled.armActing()
        #expect(refusal(await service.perform(request)) == .targetChanged)
        #expect(relabeled.backend.mutations.isEmpty)

        let popUp = AXFixtureScene()
        (service, request) = try await prepare(popUp, label: "Save", primitive: .press)
        for node in [popUp.saveA, popUp.saveB] { popUp.backend.set("AXRole", .string("AXPopUpButton"), on: node) }
        popUp.armActing()
        #expect(refusal(await service.perform(request)) == .targetChanged)
        #expect(popUp.backend.mutations.isEmpty)

        let menu = AXFixtureScene()
        (service, request) = try await prepare(menu, label: "Filters", primitive: .openMenu)
        var press = request
        press.primitive = .press
        menu.armActing()
        #expect(refusal(await service.perform(press)) == .targetChanged, "a menu button exposes no press")
        #expect(menu.backend.mutations.isEmpty)
    }

    @Test("Press preconditions: a plain button carrying exactly the authorized, non-blank label")
    func pressPreconditionRules() {
        let base = AccessibilityFacts(elementID: 5, observationSequence: 1, geometryRevision: 1, focus: .element(9), role: .button,
                                      actions: [.focus, .press], isEnabled: true, isVisible: true, isSecure: false, isBlocked: false,
                                      isApplicationFocused: true, bounds: CGRect(x: 0, y: 0, width: 10, height: 10),
                                      value: nil, selection: nil, scroll: nil, menuOpen: nil, label: "Send")
        var fresh = base
        fresh.observationSequence = 2
        let check = { (authorized: AccessibilityFacts, fresh: AccessibilityFacts) in
            DispatchPreconditions.check(.press, elementID: 5, authorized: authorized, fresh: fresh, boundsTolerance: 1)
        }
        #expect(check(base, fresh) == nil)
        var renamed = fresh
        renamed.label = "Delete"
        #expect(check(base, renamed) == .targetChanged)
        var unlabeled = fresh
        unlabeled.label = nil
        var unlabeledBase = base
        unlabeledBase.label = nil
        #expect(check(unlabeledBase, unlabeled) == .targetChanged, "an unlabeled control is never pressed")
        var blank = fresh
        blank.label = "  "
        var blankBase = base
        blankBase.label = "  "
        #expect(check(blankBase, blank) == .targetChanged)
        var noPress = fresh
        noPress.actions = [.focus]
        #expect(check(base, noPress) == .targetChanged)
        var menuButton = fresh
        menuButton.role = .menuButton
        var menuBase = base
        menuBase.role = .menuButton
        #expect(check(menuBase, menuButton) == .unsupportedAction)
        var blocked = fresh
        blocked.isBlocked = true
        #expect(check(base, blocked) == .blockedByDialog)
        #expect(check(base, base) == .staleAuthorization)
    }
}

// MARK: - Submitting a field

@Suite("Native dispatch: submitting a field")
struct ConfirmFieldDispatchTests {
    /// The fixture's search field holding `value`, listing `AXConfirm` when `listed`.
    private func scene(value: String = "invoice", listed: Bool = true, focused: Bool = true) -> AXFixtureScene {
        let scene = AXFixtureScene()
        scene.backend.update(scene.search) {
            if listed { $0.actions = ["AXConfirm"] }
            $0.attributes["AXValue"] = .string(value)
            $0.attributes["AXNumberOfCharacters"] = .number(Double(value.utf16.count))
        }
        if focused { scene.backend.focus(scene.search, application: scene.app) }
        return scene
    }

    private func prepare(_ scene: AXFixtureScene) async throws -> (AccessibilityService<FakeAXBackend>, NativeDispatchRequest) {
        let service = try await scene.scopedService()
        let snapshot = try await service.snapshot(generation: 1, geometry: scene.geometry).get()
        let element = try #require(snapshot.elements.first { $0.label == "Search" })
        let facts = try await service.facts(for: element.id, content: .needed(for: .confirmField), geometry: scene.geometry).get()
        let request = NativeDispatchRequest(generation: 1, actionID: 300, elementID: element.id, primitive: .confirmField,
                                            geometry: scene.geometry, authorized: facts)
        return (service, request)
    }

    private func refusal(_ report: NativeDispatchReport) -> DispatchRefusal? {
        if case .notPerformed(let refusal) = report.outcome { return refusal }
        return nil
    }

    @Test("Only a non-secure single-line field that lists AXConfirm reports the operation")
    func reportedOnlyWhenListed() async throws {
        let scene = scene()
        let f = AXFixtureScene.windowFrame
        let area = scene.backend.add("AXTextArea", in: scene.window, frame: CGRect(x: f.minX + 430, y: f.minY + 50, width: 150, height: 30),
                                     description: "Notes", settable: ["AXFocused", "AXSelectedText"], actions: ["AXConfirm"])
        let plain = scene.backend.add("AXTextField", in: scene.window, frame: CGRect(x: f.minX + 220, y: f.minY + 50, width: 200, height: 24),
                                      placeholder: "Name", settable: ["AXFocused", "AXSelectedText"], actions: ["AXPress"])
        scene.backend.update(scene.password) { $0.actions = ["AXConfirm"] }
        scene.backend.update(scene.saveA) { $0.actions = ["AXPress", "AXConfirm"] }
        _ = (area, plain)
        let service = try await scene.scopedService()
        let snapshot = try await service.snapshot(generation: 1, geometry: scene.geometry).get()
        func actions(_ label: String) -> AccessibilityActions? { snapshot.elements.first { $0.label == label }?.actions }
        #expect(actions("Search")?.contains(.confirm) == true)
        #expect(actions("Notes")?.contains(.confirm) == false, "a text area is never submitted")
        #expect(actions("Name")?.contains(.confirm) == false, "never inferred from the role")
        #expect(snapshot.elements.filter { $0.label == "Save" }.allSatisfy { !$0.actions.contains(.confirm) })
        let password = try #require(snapshot.elements.first { $0.isSecure })
        #expect(!password.actions.contains(.confirm), "a secure field is never submitted")
    }

    @Test("AXConfirm once on the focused field, with only its value read, never replayed")
    func confirmsOnce() async throws {
        let scene = scene()
        let (service, request) = try await prepare(scene)
        #expect(request.authorized.actions.contains(.confirm))
        #expect(request.authorized.value == "invoice")
        #expect(request.authorized.selection == nil, "only the value is read")
        scene.armActing()
        #expect(await service.perform(request).outcome == .submitted(error: nil))
        #expect(refusal(await service.perform(request)) == .duplicateAction)
        #expect(scene.backend.mutations.map(\.0) == [.confirm])
        #expect(scene.backend.mutations.map(\.1) == [scene.search])

        let evidence = try await service.facts(for: request.elementID, content: .value, geometry: scene.geometry).get()
        #expect(evidence.value == "")
    }

    @Test("Refused before any effect: not listed, not focused, contents changed, secure input or a refused call")
    func refusals() async throws {
        var s = scene(listed: false)
        var (service, request) = try await prepare(s)
        s.armActing()
        #expect(refusal(await service.perform(request)) == .targetChanged)

        s = scene(focused: false)
        (service, request) = try await prepare(s)
        s.armActing()
        #expect(refusal(await service.perform(request)) == .focusChanged)

        s = scene()
        (service, request) = try await prepare(s)
        s.armActing()
        s.backend.update(s.search) { $0.attributes["AXValue"] = .string("invoices") }
        #expect(refusal(await service.perform(request)) == .textStateChanged, "the approved contents changed")

        s = scene()
        (service, request) = try await prepare(s)
        s.armActing()
        s.backend.secureInput = true
        #expect(refusal(await service.perform(request)) == .secureInputActive)

        s = scene()
        (service, request) = try await prepare(s)
        s.armActing()
        s.backend.update(s.search) { $0.applyError = .actionUnsupported }
        #expect(refusal(await service.perform(request)) == .rejected(.actionUnsupported))
        #expect(s.backend.mutations.map(\.0) == [.confirm], "the one attempt was refused by Accessibility")

        s = scene()
        (service, request) = try await prepare(s)
        s.armActing()
        s.backend.update(s.search) { $0.applyError = .cannotComplete }
        #expect(await service.perform(request).outcome == .submitted(error: .cannotComplete), "may have happened: verify, never replay")
    }

    @Test("Preconditions: role, focus and the exact approved contents")
    func preconditionRules() {
        let base = AccessibilityFacts(elementID: 5, observationSequence: 1, geometryRevision: 1, focus: .element(5), role: .textField,
                                      actions: [.focus, .insertText, .confirm], isEnabled: true, isVisible: true, isSecure: false,
                                      isBlocked: false, isApplicationFocused: true, bounds: CGRect(x: 0, y: 0, width: 10, height: 10),
                                      value: "hi", selection: nil, scroll: nil, menuOpen: nil)
        let check = { (authorized: AccessibilityFacts, fresh: AccessibilityFacts) in
            DispatchPreconditions.check(.confirmField, elementID: 5, authorized: authorized, fresh: fresh, boundsTolerance: 1)
        }
        var fresh = base
        fresh.observationSequence = 2
        #expect(check(base, fresh) == nil)

        var changed = fresh
        changed.label = "Message Bob"
        #expect(check(base, changed) == .targetChanged)
        changed = fresh
        var composed = base
        composed.value = "é"
        changed.value = "e\u{301}"
        #expect(check(composed, changed) == .textStateChanged)
        changed.value = "hi!"
        #expect(check(base, changed) == .textStateChanged)
        changed.value = nil
        #expect(check(base, changed) == .textStateChanged, "unreadable contents are never submitted")

        var elsewhere = fresh
        elsewhere.focus = .element(6)
        #expect(check(base, elsewhere) == .focusChanged)

        var unlisted = fresh
        unlisted.actions = [.focus, .insertText]
        #expect(check(base, unlisted) == .targetChanged)

        var secure = fresh
        secure.isSecure = true
        secure.value = nil
        #expect(check(base, secure) == .secureField)

        var area = base
        area.role = .textArea
        var areaFresh = area
        areaFresh.observationSequence = 2
        #expect(check(area, areaFresh) == .unsupportedAction)
    }
}
