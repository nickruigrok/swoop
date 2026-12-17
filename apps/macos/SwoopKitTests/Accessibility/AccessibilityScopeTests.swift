import CoreGraphics
import Testing
@testable import SwoopKit

@Suite("Accessibility scope")
struct AccessibilityScopeTests {
    @Test("Resolves exactly the selected window by owner and frame, bounding the app's messaging timeout")
    func resolves() async throws {
        let scene = AXFixtureScene()
        let service = scene.service()
        let scope = try await service.beginScope(for: scene.descriptor, geometryRevision: 3).get()
        #expect(scope.processID == AXFixtureScene.pid)
        #expect(scope.windowNumber == 77)
        #expect(scope.geometry == AccessibilityGeometry(revision: 3, frame: AXFixtureScene.windowFrame))
        #expect(scene.backend.timeouts == [0.25])
    }

    @Test("Untrusted, own-process, missing or reassigned windows fail closed without prompting")
    func refusals() async {
        let scene = AXFixtureScene()
        let service = scene.service()

        scene.backend.trusted = false
        #expect(await service.beginScope(for: scene.descriptor, geometryRevision: 1) == .failure(.notTrusted))
        scene.backend.trusted = true

        var own = scene.descriptor
        own = WindowDescriptor(windowNumber: own.windowNumber, processID: AXFixtureScene.ownPID, applicationName: "Swoop", title: nil, bounds: own.bounds)
        #expect(await service.beginScope(for: own, geometryRevision: 1) == .failure(.ownProcess))

        scene.server.put(WindowDescriptor(windowNumber: 77, processID: 999, applicationName: "Other", title: nil, bounds: AXFixtureScene.windowFrame))
        #expect(await service.beginScope(for: scene.descriptor, geometryRevision: 1) == .failure(.ownerChanged))

        scene.server.remove(77)
        #expect(await service.beginScope(for: scene.descriptor, geometryRevision: 1) == .failure(.windowGone))

        var moved = scene.descriptor
        moved = WindowDescriptor(windowNumber: 77, processID: AXFixtureScene.pid, applicationName: "Fixture", title: "Fixture", bounds: moved.bounds.offsetBy(dx: 30, dy: 0))
        scene.server.put(moved)
        #expect(await service.beginScope(for: scene.descriptor, geometryRevision: 1) == .failure(.geometryChanged))
        #expect(await service.scope == nil)
    }

    @Test("Two Accessibility windows with the same frame are ambiguous unless a known title separates them")
    func ambiguity() async {
        let untitled = AXFixtureScene(title: nil)
        untitled.backend.add("AXWindow", in: untitled.app, frame: AXFixtureScene.windowFrame, title: "Twin")
        #expect(await untitled.service().beginScope(for: untitled.descriptor, geometryRevision: 1) == .failure(.ambiguousWindow))

        let titled = AXFixtureScene(title: "Fixture")
        titled.backend.add("AXWindow", in: titled.app, frame: AXFixtureScene.windowFrame, title: "Twin")
        #expect(await titled.service().beginScope(for: titled.descriptor, geometryRevision: 1).map(\.processID) == .success(AXFixtureScene.pid))

        let renamed = AXFixtureScene(title: "Fixture")
        renamed.backend.set("AXTitle", .string("Renamed"), on: renamed.window)
        #expect(await renamed.service().beginScope(for: renamed.descriptor, geometryRevision: 1) == .failure(.windowNotFound))
    }

    @Test("A window whose Accessibility frame differs from the window server is not the target")
    func frameMismatch() async {
        let scene = AXFixtureScene()
        scene.backend.set("AXPosition", .point(CGPoint(x: 0, y: 0)), on: scene.window)
        #expect(await scene.service().beginScope(for: scene.descriptor, geometryRevision: 1) == .failure(.windowNotFound))
    }

    @Test("Too many windows to inspect fail closed")
    func windowCap() async {
        let scene = AXFixtureScene()
        var limits = AccessibilityLimits()
        limits.maximumWindows = 1
        scene.backend.add("AXWindow", in: scene.app, frame: CGRect(x: 0, y: 0, width: 300, height: 300), title: "Other")
        #expect(await scene.service(limits: limits).beginScope(for: scene.descriptor, geometryRevision: 1) == .failure(.ambiguousWindow))
    }

    @Test("Every query re-checks the window: moved, destroyed, replaced or stale geometry fails closed")
    func reverify() async throws {
        let scene = AXFixtureScene()
        let service = try await scene.scopedService()
        let geometry = scene.geometry

        #expect(await service.snapshot(generation: 1, geometry: AccessibilityGeometry(revision: 2, frame: geometry.frame)).axFailure == .geometryChanged)

        scene.backend.set("AXPosition", .point(CGPoint(x: -700, y: 100)), on: scene.window)
        #expect(await service.snapshot(generation: 1, geometry: geometry).axFailure == .geometryChanged)
        scene.backend.set("AXPosition", .point(AXFixtureScene.windowFrame.origin), on: scene.window)
        #expect(await service.snapshot(generation: 1, geometry: geometry).axFailure == nil)

        scene.server.put(WindowDescriptor(windowNumber: 77, processID: 5, applicationName: "Other", title: nil, bounds: AXFixtureScene.windowFrame))
        #expect(await service.snapshot(generation: 1, geometry: geometry).axFailure == .ownerChanged)
        scene.server.put(scene.descriptor)

        scene.backend.remove(scene.window)
        #expect(await service.snapshot(generation: 1, geometry: geometry).axFailure == .scopeLost)
        scene.server.remove(77)
        #expect(await service.snapshot(generation: 1, geometry: geometry).axFailure == .windowGone)
    }

    @Test("A new geometry revision is accepted only for the same window at its new frame")
    func updateGeometry() async throws {
        let scene = AXFixtureScene()
        let service = try await scene.scopedService()
        let snapshot = try await service.snapshot(generation: 1, geometry: scene.geometry).get()
        let searchID = try #require(snapshot.element(labeled: "Search").first?.id)

        let moved = AXFixtureScene.windowFrame.offsetBy(dx: 50, dy: 20)
        let next = AccessibilityGeometry(revision: 2, frame: moved)
        #expect(await service.updateGeometry(next).axFailure == .geometryChanged, "window server still reports the old frame")

        scene.server.put(WindowDescriptor(windowNumber: 77, processID: AXFixtureScene.pid, applicationName: "Fixture", title: "Fixture", bounds: moved))
        scene.backend.set("AXPosition", .point(moved.origin), on: scene.window)
        for node in [scene.toolbar, scene.search] {
            scene.backend.update(node) { spec in
                if case .point(let p)? = spec.attributes["AXPosition"] { spec.attributes["AXPosition"] = .point(CGPoint(x: p.x + 50, y: p.y + 20)) }
            }
        }
        #expect(await service.updateGeometry(next).map(\.geometry) == .success(next), "the same revision re-verifies once settled")
        #expect(await service.updateGeometry(AccessibilityGeometry(revision: 2, frame: AXFixtureScene.windowFrame)).axFailure == .geometryChanged,
                "a revision names one frame")
        #expect(await service.updateGeometry(scene.geometry).axFailure == .geometryChanged, "revisions only increase")
        #expect(await service.scope?.geometry == next)

        let facts = try await service.facts(for: searchID, content: [], geometry: next).get()
        #expect(facts.bounds == CGRect(x: 10, y: 5, width: 200, height: 24), "window-local bounds survive a move")
        #expect(facts.geometryRevision == 2)
        #expect(await service.facts(for: searchID, content: [], geometry: scene.geometry).axFailure == .geometryChanged)
    }

    @Test("Starting a new scope invalidates every earlier ID")
    func rescope() async throws {
        let scene = AXFixtureScene()
        let service = try await scene.scopedService()
        let first = try await service.snapshot(generation: 1, geometry: scene.geometry).get()
        _ = try await service.beginScope(for: scene.descriptor, geometryRevision: 1).get()
        for element in first.elements {
            #expect(await service.facts(for: element.id, content: [], geometry: scene.geometry).axFailure == .unknownElement)
        }
        let second = try await service.snapshot(generation: 1, geometry: scene.geometry).get()
        #expect(Set(first.elements.map(\.id)).isDisjoint(with: second.elements.map(\.id)))
        #expect(second.scopeID != first.scopeID)

        await service.endScope()
        #expect(await service.snapshot(generation: 1, geometry: scene.geometry).axFailure == .noScope)
    }
}

extension Result {
    var axFailure: Failure? {
        if case .failure(let error) = self { return error }
        return nil
    }
}

// MARK: - Regressions (review findings)

extension AccessibilityScopeTests {
    @Test("Messaging timeouts are set as the process default and on the application handle; failures fail the scope")
    func messagingTimeouts() async {
        let scene = AXFixtureScene()
        #expect(await scene.service().beginScope(for: scene.descriptor, geometryRevision: 1).axFailure == nil)
        #expect(scene.backend.defaultTimeouts == [0.25], "element handles do not inherit the application's timeout")
        #expect(scene.backend.timeouts == [0.25])

        let failing = AXFixtureScene()
        failing.backend.defaultTimeoutError = .illegalArgument
        #expect(await failing.service().beginScope(for: failing.descriptor, geometryRevision: 1) == .failure(.unreadable), "process default not set")
        failing.backend.defaultTimeoutError = nil
        failing.backend.timeoutError = .illegalArgument
        #expect(await failing.service().beginScope(for: failing.descriptor, geometryRevision: 1) == .failure(.unreadable), "application timeout not set")
        failing.backend.timeoutError = .apiDisabled
        #expect(await failing.service().beginScope(for: failing.descriptor, geometryRevision: 1) == .failure(.notTrusted))
    }

    @Test("Conflicting titles between the selection and the window server, or an unreadable AX title, are ambiguous")
    func conflictingTitles() async {
        let scene = AXFixtureScene(title: "Fixture")
        scene.server.put(WindowDescriptor(windowNumber: 77, processID: AXFixtureScene.pid, applicationName: "Fixture", title: "Other", bounds: AXFixtureScene.windowFrame))
        #expect(await scene.service().beginScope(for: scene.descriptor, geometryRevision: 1) == .failure(.ambiguousWindow))

        let unreadable = AXFixtureScene(title: "Fixture")
        unreadable.backend.set("AXTitle", nil, on: unreadable.window)
        #expect(await unreadable.service().beginScope(for: unreadable.descriptor, geometryRevision: 1) == .failure(.ambiguousWindow))
    }

    @Test("Partial window lists, foreign windows and unreadable window frames cannot prove uniqueness")
    func partialWindowLists() async {
        let partial = AXFixtureScene()
        partial.backend.update(partial.app) { $0.extraTotal = 1 }
        #expect(await partial.service().beginScope(for: partial.descriptor, geometryRevision: 1) == .failure(.ambiguousWindow))

        let foreign = AXFixtureScene()
        let other = foreign.backend.add("AXWindow", in: foreign.app, frame: CGRect(x: 0, y: 0, width: 300, height: 300), title: "Other")
        foreign.backend.update(other) { $0.processID = 999 }
        #expect(await foreign.service().beginScope(for: foreign.descriptor, geometryRevision: 1) == .failure(.ambiguousWindow))

        let blind = AXFixtureScene()
        blind.backend.add("AXWindow", in: blind.app, frame: nil, title: "Frameless")
        #expect(await blind.service().beginScope(for: blind.descriptor, geometryRevision: 1) == .failure(.ambiguousWindow))
    }

    @Test("Hidden, minimized or off-screen windows and hidden applications are not scoped, and lose an existing scope")
    func hiddenWindows() async throws {
        let offscreen = AXFixtureScene()
        offscreen.server.put(WindowDescriptor(windowNumber: 77, processID: AXFixtureScene.pid, applicationName: "Fixture", title: "Fixture",
                                              bounds: AXFixtureScene.windowFrame, isOnScreen: false))
        #expect(await offscreen.service().beginScope(for: offscreen.descriptor, geometryRevision: 1) == .failure(.windowNotFound))

        let transparent = AXFixtureScene()
        transparent.server.put(WindowDescriptor(windowNumber: 77, processID: AXFixtureScene.pid, applicationName: "Fixture", title: "Fixture",
                                                bounds: AXFixtureScene.windowFrame, alpha: 0))
        #expect(await transparent.service().beginScope(for: transparent.descriptor, geometryRevision: 1) == .failure(.windowNotFound))

        let minimized = AXFixtureScene()
        minimized.backend.set("AXMinimized", .bool(true), on: minimized.window)
        #expect(await minimized.service().beginScope(for: minimized.descriptor, geometryRevision: 1) == .failure(.windowNotFound))

        let hiddenApp = AXFixtureScene()
        hiddenApp.backend.set("AXHidden", .bool(true), on: hiddenApp.app)
        #expect(await hiddenApp.service().beginScope(for: hiddenApp.descriptor, geometryRevision: 1) == .failure(.windowNotFound))

        let scene = AXFixtureScene()
        let service = try await scene.scopedService()
        scene.backend.set("AXMinimized", .bool(true), on: scene.window)
        #expect(await service.snapshot(generation: 1, geometry: scene.geometry).axFailure == .windowNotFound)
        scene.backend.set("AXMinimized", .bool(false), on: scene.window)
        scene.backend.set("AXHidden", .bool(true), on: scene.app)
        #expect(await service.snapshot(generation: 1, geometry: scene.geometry).axFailure == .windowNotFound)
        scene.backend.set("AXHidden", nil, on: scene.app)
        #expect(await service.snapshot(generation: 1, geometry: scene.geometry).axFailure == nil)
    }

    @Test("A new instance of the application (reused PID) or a window element of another process ends the scope")
    func instanceReplacement() async throws {
        let unknown = AXFixtureScene()
        unknown.processes.set(AXFixtureScene.pid, nil)
        #expect(await unknown.service().beginScope(for: unknown.descriptor, geometryRevision: 1) == .failure(.windowGone))

        let scene = AXFixtureScene()
        let service = try await scene.scopedService()
        let snapshot = try await service.snapshot(generation: 1, geometry: scene.geometry).get()
        let search = try #require(snapshot.element(labeled: "Search").first)
        scene.processes.set(AXFixtureScene.pid, 2)
        #expect(await service.snapshot(generation: 1, geometry: scene.geometry).axFailure == .ownerChanged)
        #expect(await service.facts(for: search.id, content: [], geometry: scene.geometry).axFailure == .ownerChanged)

        let moved = AXFixtureScene()
        let movedService = try await moved.scopedService()
        moved.backend.update(moved.window) { $0.processID = 999 }
        #expect(await movedService.snapshot(generation: 1, geometry: moved.geometry).axFailure == .ownerChanged)
    }
}
