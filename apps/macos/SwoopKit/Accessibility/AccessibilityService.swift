import CoreGraphics
import Dispatch
import Darwin

/// Command verification requires evidence from the exact submitted action.
public enum AccessibilityFactsPurpose: Sendable {
    /// Standalone observers follow the dispatch gate's current phase.
    case automatic
    case precondition
    case verification(actionID: UInt64, generation: UInt64)
}

/// Scoped, bounded Accessibility queries and single native dispatch for one
/// session's selected window.
///
/// * **Isolation.** The actor runs on its own serial dispatch queue, so
///   potentially blocking Accessibility calls never run on the main thread or
///   the cooperative pool, and are serialized. Every call to the target app is
///   bounded by a messaging timeout set both as the process default and on the
///   application handle (element handles do not inherit the latter), and
///   each query, facts read and dispatch by a time budget.
/// * **Scope.** Work is confined to exactly one Accessibility window that
///   matches the chosen ``WindowDescriptor`` by owner process instance and
///   frame (and title when known). Zero or several matches, conflicting
///   titles, a partial window list, a hidden or minimized window fail closed.
///   Every call re-checks the window's existence, owner, process instance,
///   visibility and geometry. Children are only described or expanded after
///   their owner and `AXParent` prove they belong to the window. The
///   window's own standard title bar buttons, positively identified by the
///   window itself, are described but never expanded: their subtrees are
///   system UI.
/// * **IDs.** Callers only see opaque scoped IDs; native handles never leave
///   the worker. IDs are never reused within the service.
/// * **Decisions stay in the core.** The service reports elements, facts and
///   whether a dispatch was submitted. Target matching, policy and
///   verification verdicts belong to `swoop-core`'s command engine.
/// * **Effects.** Only focus, one small scroll increment, `AXShowMenu`,
///   `AXPress` on an approved, labeled `AXButton` and insertion of an
///   approved literal, each through Accessibility, at most
///   once per action ID, after fresh preconditions, independent final checks
///   (classification, scroll bar identity, active application, focus, the
///   selected window as the focused window, secure input) and a final ``DispatchGate`` check immediately before the call.
public actor AccessibilityService<Backend: AccessibilityBackend> {
    public typealias WindowLookup = @Sendable (CGWindowID) -> WindowDescriptor?
    /// Identifies one running instance of a process (its start time), or nil
    /// when it does not exist. A changed value means the PID was reused.
    public typealias ProcessIdentityLookup = @Sendable (pid_t) -> UInt64?
    typealias Node = Backend.Node

    private struct ScopeState {
        var scope: AccessibilityScope
        var application: Node
        var window: Node
        /// Placeholder focus ID for focus outside the window. Names no element.
        var outsideFocusID: UInt64
        /// Placeholder focus ID for "no control focused" while the selected
        /// window is the application's focused window. Names no element.
        var noFocusID: UInt64
        var processIdentity: UInt64
    }

    private struct TraversalEntry {
        var node: Node
        var depth: Int
        var parentID: UInt64
    }

    private struct FactsRead {
        var facts: AccessibilityFacts
        /// The validated vertical scroll bar the facts were read from.
        var scrollBar: Node?
    }

    /// The scroll bar a facts read relied on, keyed by its observation sequence.
    private struct ScrollBinding {
        var elementID: UInt64
        var bar: Node
    }

    /// What a submitted dispatch acted on. Facts read for that element while
    /// its generation is still verifying must come from the same control
    /// (and the same scroll bar) in the active application's selected window.
    private struct VerificationBinding {
        var actionID: UInt64
        var generation: UInt64
        var scopeID: UInt64
        var elementID: UInt64
        var role: AccessibilityRole
        var scrollBar: Node?
    }

    private static var maximumScrollBindings: Int { 256 }

    private nonisolated let queue: DispatchSerialQueue
    public nonisolated var unownedExecutor: UnownedSerialExecutor { queue.asUnownedSerialExecutor() }

    private let backend: Backend
    private let reader: AccessibilityReader<Backend>
    private let limits: AccessibilityLimits
    private let gate: DispatchGate
    private let ownProcessID: pid_t
    private let windowLookup: WindowLookup
    private let processIdentity: ProcessIdentityLookup
    private let clock: @Sendable () -> UInt64

    private var registry: ElementRegistry<Node>
    private var current: ScopeState?
    private var sequence: UInt64 = 0
    private var dispatchedActions: Set<UInt64> = []
    private var scrollBindings: [UInt64: ScrollBinding] = [:]
    private var verification: VerificationBinding?

    /// - Parameters:
    ///   - gate: Shared with the ``TakeoverMonitor`` that cancels it.
    ///   - windowLookup: Fresh window-server metadata for a window number.
    ///   - processIdentity: The running instance of a process. Defaults to its start time.
    ///   - clock: Monotonic nanoseconds for query budgets and timings.
    public init(
        backend: Backend,
        gate: DispatchGate,
        limits: AccessibilityLimits = .default,
        ownProcessID: pid_t = getpid(),
        windowLookup: @escaping WindowLookup = { WindowCatalog.lookup(windowNumber: $0) },
        processIdentity: @escaping ProcessIdentityLookup = { ProcessInstanceIdentity.launchIdentity(of: $0) },
        clock: @escaping @Sendable () -> UInt64 = { DispatchTime.now().uptimeNanoseconds }
    ) {
        let limits = limits.normalized
        self.queue = DispatchSerialQueue(label: "swoop.accessibility", qos: .userInitiated)
        self.backend = backend
        self.reader = AccessibilityReader(backend: backend, limits: limits)
        self.limits = limits
        self.gate = gate
        self.ownProcessID = ownProcessID
        self.windowLookup = windowLookup
        self.processIdentity = processIdentity
        self.clock = clock
        self.registry = ElementRegistry(capacity: limits.registryCapacity)
    }

    /// Whether Swoop is trusted for Accessibility. Never prompts.
    public func isTrusted() -> Bool { backend.isProcessTrusted() }

    public var scope: AccessibilityScope? { current?.scope }

    // MARK: Capabilities

    /// The Accessibility and takeover rows, measured now: trust, a scope that
    /// still verifies at `geometry`, focus tracking that dispatch can rely on
    /// and takeover, which is unavailable while Secure Event Input hides
    /// keystrokes from the event tap. Never prompts.
    ///
    /// Focus tracking is available only when the active application is
    /// readable, the target application's focused window is the selected
    /// window (another window or a dialog needs the selected window handed
    /// back first, see ``handBackStatus(geometry:)``) and focus is known: a
    /// focused element whose place relative to the window is known, or no
    /// focused control at all (`AXFocusedUIElement` has no value), which is
    /// reported as its own placeholder and lets focus, scroll and open-menu
    /// dispatch (never text insertion). An unsupported `AXFocusedUIElement`
    /// is unknown focus, which dispatch always refuses, so it is not claimed.
    public func capabilityReport(geometry: AccessibilityGeometry, takeover: InputObservationStatus) -> AccessibilityCapabilityReport {
        let trusted = backend.isProcessTrusted()
        var scoped = false
        var focusTracked = false
        if trusted, let state = current {
            do throws(AccessibilityFailure) {
                try verify(state, geometry: geometry)
                scoped = true
                focusTracked = focusTrackingWorks(state)
            } catch {}
        }
        let takeoverStatus: InputObservationStatus = takeover == .available && backend.isSecureEventInputEnabled() ? .temporarilyUnavailable : takeover
        return AccessibilityCapabilityReport(trusted: trusted, scopeResolved: scoped, focusTracking: focusTracked, takeover: takeoverStatus)
    }

    private func focusTrackingWorks(_ state: ScopeState) -> Bool {
        guard case .success = backend.focusedApplicationProcessID() else { return false }
        do throws(AXCallError) {
            guard try reader.element(AXName.focusedWindow, of: state.application) == state.window else { return false }
            let deadline = QueryDeadline(budget: limits.queryBudgetNanoseconds, clock: clock)
            return try readFocus(state, deadline: deadline).isKnown
        } catch {
            return false
        }
    }

    // MARK: Hand-back

    /// Whether the selected window can be acted on now. Call it after the app
    /// activated the target application (hand-back) and before asking the
    /// core to authorize a dispatch. Reads only; never activates, raises,
    /// focuses or prompts, and issues no IDs.
    ///
    /// * `.failure`: the scope no longer verifies at `geometry` (same
    ///   failures as every query).
    /// * `.success(.ready)`: the target application is active before and
    ///   after the reads, its focused window is the selected window, no sheet
    ///   covers it and focus is known (a placed focused element, or no
    ///   focused control).
    /// * Otherwise the first reason in this order: `.applicationInactive`,
    ///   `.dialogFocused`, `.otherWindowFocused`, `.focusUnknown` (also for
    ///   unreadable attributes or an exhausted time budget).
    ///
    /// `.ready` is a moment's observation, not an authorization: dispatch
    /// still re-checks everything itself.
    public func handBackStatus(geometry: AccessibilityGeometry) -> Result<AccessibilityHandBack, AccessibilityFailure> {
        Result { () throws(AccessibilityFailure) -> AccessibilityHandBack in
            guard let state = current else { throw .noScope }
            try verify(state, geometry: geometry)
            guard isApplicationActive(state) else { return .applicationInactive }
            let processID = state.scope.processID
            let deadline = QueryDeadline(budget: limits.queryBudgetNanoseconds, clock: clock)
            let status: AccessibilityHandBack
            do throws(AXCallError) {
                switch try reader.windowFocus(window: state.window, application: state.application, processID: processID, deadline: deadline) {
                case .dialog: status = .dialogFocused
                case .other: status = .otherWindowFocused
                case .unknown: status = .focusUnknown
                case .selected:
                    status = try readFocus(state, deadline: deadline).isKnown ? .ready : .focusUnknown
                }
            } catch {
                if error == .apiDisabled { throw .notTrusted }
                status = .focusUnknown
            }
            // The application may have lost activation while the window was read.
            guard isApplicationActive(state) else { return .applicationInactive }
            return status
        }
    }

    private func isApplicationActive(_ state: ScopeState) -> Bool {
        (try? backend.focusedApplicationProcessID().get()) == state.scope.processID
    }

    // MARK: Scope

    /// Resolves the Accessibility window for `descriptor`, replacing any
    /// previous scope and invalidating all of its IDs.
    public func beginScope(for descriptor: WindowDescriptor, geometryRevision: UInt64) -> Result<AccessibilityScope, AccessibilityFailure> {
        endScope()
        return Result { () throws(AccessibilityFailure) -> AccessibilityScope in
            guard backend.isProcessTrusted() else { throw .notTrusted }
            guard descriptor.processID != ownProcessID else { throw .ownProcess }
            guard let fresh = windowLookup(descriptor.windowNumber) else { throw .windowGone }
            guard fresh.processID == descriptor.processID else { throw .ownerChanged }
            guard Self.isShown(fresh) else { throw .windowNotFound }
            guard framesMatch(fresh.bounds, descriptor.bounds) else { throw .geometryChanged }
            let freshTitle = Self.nonEmpty(fresh.title), selectedTitle = Self.nonEmpty(descriptor.title)
            // Two different known titles are conflicting identity evidence.
            if let freshTitle, let selectedTitle, freshTitle != selectedTitle { throw .ambiguousWindow }
            let title = freshTitle ?? selectedTitle
            let processID = fresh.processID
            guard let identity = processIdentity(processID) else { throw .windowGone }

            let application = backend.applicationElement(for: processID)
            try mapScope { () throws(AXCallError) in
                try Self.require(backend.setDefaultMessagingTimeout(seconds: limits.messagingTimeoutSeconds))
                try Self.require(backend.setMessagingTimeout(seconds: limits.messagingTimeoutSeconds, for: application))
            }
            let applicationHidden = try mapScope { () throws(AXCallError) -> Bool in
                guard try reader.processID(of: application) == processID else { throw .invalidElement }
                return try reader.bool(AXName.hidden, of: application) == true
            }
            guard !applicationHidden else { throw .windowNotFound }

            let windows = try mapScope { () throws(AXCallError) in
                try reader.children(AXName.windows, of: application, limit: limits.maximumWindows)
            }
            // A partial list cannot prove the match is unique.
            guard windows.total <= limits.maximumWindows, windows.nodes.count == windows.total else { throw .ambiguousWindow }

            var matches: [Node] = []
            for window in windows.nodes {
                let match = try mapScope { () throws(AXCallError) -> WindowMatch in
                    guard try reader.processID(of: window) == processID else { return .conflict }
                    guard try reader.string(AXName.role, of: window) == AXName.windowRole else { return .noMatch }
                    guard let frame = try reader.frame(of: window) else { return .conflict }
                    guard framesMatch(frame, fresh.bounds) else { return .noMatch }
                    if let title {
                        guard let axTitle = try reader.string(AXName.title, of: window) else { return .conflict }
                        if axTitle != title { return .noMatch }
                    }
                    return .match
                }
                switch match {
                case .match: matches.append(window)
                case .noMatch: break
                case .conflict: throw .ambiguousWindow
                }
            }
            guard !matches.isEmpty else { throw .windowNotFound }
            guard matches.count == 1 else { throw .ambiguousWindow }
            let minimized = try mapScope { () throws(AXCallError) in try reader.bool(AXName.minimized, of: matches[0]) == true }
            guard !minimized else { throw .windowNotFound }

            let scope = AccessibilityScope(
                id: registry.mint(),
                windowNumber: fresh.windowNumber,
                processID: processID,
                geometry: AccessibilityGeometry(revision: geometryRevision, frame: fresh.bounds)
            )
            current = ScopeState(scope: scope, application: application, window: matches[0], outsideFocusID: registry.mint(),
                                 noFocusID: registry.mint(), processIdentity: identity)
            return scope
        }
    }

    /// Accepts a new geometry revision for the same window after it moved
    /// or resized. Element IDs stay valid; bounds are reported in the new frame.
    ///
    /// A strictly newer revision is adopted even when the window does not
    /// verify at it yet (Accessibility frames can lag the window server at the
    /// end of a drag, or the window is briefly minimized): the failure is
    /// returned, every later call at that revision verifies the window afresh
    /// and succeeds once it settles, and calls at the older revision fail.
    /// Nothing is trusted from the adoption itself. Repeating the current
    /// revision with the same frame only re-verifies; any other revision that
    /// is not newer fails with `.geometryChanged` and changes nothing.
    public func updateGeometry(_ geometry: AccessibilityGeometry) -> Result<AccessibilityScope, AccessibilityFailure> {
        Result { () throws(AccessibilityFailure) -> AccessibilityScope in
            guard var state = current else { throw .noScope }
            let retry = geometry == state.scope.geometry
            guard retry || geometry.revision > state.scope.geometry.revision else { throw .geometryChanged }
            state.scope.geometry = geometry
            current = state
            try verify(state, geometry: geometry)
            return state.scope
        }
    }

    /// Ends the scope. Every ID issued so far stops resolving.
    public func endScope() {
        current = nil
        registry.reset()
        scrollBindings.removeAll()
        verification = nil
    }

    // MARK: Queries

    /// One bounded enumeration of the scoped window, focused subtree first.
    /// Reports only roles the policy uses (and the focused element), never
    /// field values. `incompleteness` says why uniqueness cannot be claimed.
    public func snapshot(generation: UInt64, geometry: AccessibilityGeometry) async -> Result<AccessibilitySnapshot, AccessibilityFailure> {
        do throws(AccessibilityFailure) {
            return .success(try await enumerate(generation: generation, geometry: geometry))
        } catch {
            return .failure(error)
        }
    }

    /// Re-reads one element. Field contents only when `content` asks, the
    /// element is editable and not secure on a re-check immediately before
    /// the read, and no process holds Secure Event Input.
    ///
    /// Before dispatch (authorization) the facts describe the element as it
    /// is, including an inactive application (`isApplicationFocused`) or
    /// another focused window (`isBlocked`); the core and the dispatch
    /// preconditions refuse those.
    ///
    /// After a submitted dispatch, reads of the dispatched element are
    /// verification evidence until its generation moves on (a newer
    /// generation, a new dispatch, the next approval or a new scope). Such a
    /// read fails instead of returning facts that could verify success when
    /// the target application is not active before and after the read, its
    /// focused window is not the selected window or a dialog covers it
    /// (`.unreadable`), or the element's control or the scroll bar the
    /// dispatch used changed (`.staleElement`). A changed owner fails as for
    /// every query (`.ownerChanged`). Each of these leaves verification
    /// inconclusive: it never reports success.
    public func facts(for elementID: UInt64, content: AccessibilityFactsContent, geometry: AccessibilityGeometry,
               purpose: AccessibilityFactsPurpose = .automatic) -> Result<AccessibilityFacts, AccessibilityFailure> {
        Result { () throws(AccessibilityFailure) -> AccessibilityFacts in
            guard let state = current else { throw .noScope }
            try verify(state, geometry: geometry)
            guard let node = registry.node(for: elementID) else { throw .unknownElement }
            let binding = verificationBinding(for: elementID, state: state)
            switch purpose {
            case .verification(let actionID, let generation):
                guard binding?.actionID == actionID, binding?.generation == generation else { throw .staleElement }
            case .precondition:
                return try readFacts(node, id: elementID, content: content, state: state).facts
            case .automatic: break
            }
            guard let binding else {
                return try readFacts(node, id: elementID, content: content, state: state).facts
            }
            guard isApplicationActive(state) else { throw .unreadable }
            let read = try readFacts(node, id: elementID, content: content, state: state)
            try checkEvidence(read, binding: binding, state: state)
            return read.facts
        }
    }

    /// The binding that makes a read of `elementID` verification evidence,
    /// dropping it once its generation has moved on or the gate left the
    /// acting phase without a cancellation (the next step's approval, or a
    /// clean disarm to idle): later reads are ordinary facts again. A
    /// cancelled generation keeps it: late evidence then still cannot verify
    /// success.
    private func verificationBinding(for elementID: UInt64, state: ScopeState) -> VerificationBinding? {
        guard let binding = verification else { return nil }
        let gate = gate.state
        let finished = binding.scopeID != state.scope.id || gate.generation != binding.generation
            || (gate.phase != .acting && gate.cancellation == nil)
        if finished {
            verification = nil
            return nil
        }
        return binding.elementID == elementID ? binding : nil
    }

    /// Verification evidence must come from the active application's selected
    /// window, uncovered, and from the very control (and scroll bar) the
    /// dispatch acted on.
    private func checkEvidence(_ read: FactsRead, binding: VerificationBinding, state: ScopeState) throws(AccessibilityFailure) {
        let facts = read.facts
        guard facts.isApplicationFocused, !facts.isBlocked else { throw .unreadable }
        guard !facts.isSecure, Self.sameControl(facts.role, binding.role) else { throw .staleElement }
        if let bar = binding.scrollBar {
            guard let now = read.scrollBar, now == bar else { throw .staleElement }
        }
        let focusedWindow: Node?
        do throws(AXCallError) {
            focusedWindow = try reader.element(AXName.focusedWindow, of: state.application)
        } catch {
            throw Self.elementFailure(error)
        }
        guard focusedWindow == state.window, isApplicationActive(state) else { throw .unreadable }
    }

    /// A menu button whose `AXShowMenu` is momentarily not reported reads as a button.
    private static func sameControl(_ now: AccessibilityRole, _ then: AccessibilityRole) -> Bool {
        now == then || Set([now, then]) == [.button, .menuButton]
    }

    // MARK: Dispatch

    /// Performs exactly one authorized primitive, or refuses without effect.
    /// Never retries. After `.submitted`, gather evidence with ``facts(for:content:geometry:)``.
    public func perform(_ request: NativeDispatchRequest) -> NativeDispatchReport {
        let start = clock()
        var preconditions: AccessibilityFacts?
        func report(_ outcome: NativeDispatchOutcome) -> NativeDispatchReport {
            let now = clock()
            return NativeDispatchReport(actionID: request.actionID, generation: request.generation, outcome: outcome,
                                        preconditions: preconditions, elapsedNanoseconds: now >= start ? now - start : 0)
        }
        func refuse(_ refusal: DispatchRefusal) -> NativeDispatchReport { report(.notPerformed(refusal)) }

        guard dispatchedActions.insert(request.actionID).inserted else { return refuse(.duplicateAction) }
        // A new dispatch ends verification of the previous one.
        verification = nil
        if let refusal = gate.refusal(forGeneration: request.generation) { return refuse(refusal) }
        if Task.isCancelled { return refuse(.cancelled) }
        if case .insertText(let text) = request.primitive, AccessibilityClassifier.literalProblem(text) != nil {
            return refuse(.invalidLiteral)
        }
        guard request.authorized.elementID == request.elementID else { return refuse(.targetChanged) }
        guard let state = current else { return refuse(.accessibility(.noScope)) }
        do throws(AccessibilityFailure) {
            try verify(state, geometry: request.geometry)
        } catch {
            return refuse(.accessibility(error))
        }
        guard let node = registry.node(for: request.elementID) else { return refuse(.accessibility(.unknownElement)) }
        // The event tap cannot see keystrokes while any process holds secure
        // input, so takeover is compromised: nothing is dispatched.
        if backend.isSecureEventInputEnabled() { return refuse(.secureInputActive) }

        let fresh: FactsRead
        do throws(AccessibilityFailure) {
            fresh = try readFacts(node, id: request.elementID, content: .needed(for: request.primitive), state: state)
        } catch {
            return refuse(.accessibility(error))
        }
        preconditions = fresh.facts
        if let refusal = DispatchPreconditions.check(request.primitive, elementID: request.elementID, authorized: request.authorized,
                                                     fresh: fresh.facts, boundsTolerance: limits.boundsTolerance) {
            return refuse(refusal)
        }

        // A scroll goes to the very scroll bar the authorized facts were read from.
        var scrollBar: Node?
        if case .scroll = request.primitive {
            guard let bound = scrollBindings[request.authorized.observationSequence], bound.elementID == request.elementID,
                  let bar = fresh.scrollBar, bound.bar == bar else { return refuse(.targetChanged) }
            scrollBar = bar
        }

        let effect: (target: Node, mutation: NativeMutation)
        switch resolveEffect(request.primitive, node: node, scrollBar: scrollBar) {
        case .success(let resolved): effect = resolved
        case .failure(let refusal): return refuse(refusal)
        }

        if let refusal = finalCheck(node: node, fresh: fresh.facts, scrollBar: scrollBar, exactRole: request.primitive == .press, state: state) {
            return refuse(refusal)
        }
        if backend.isSecureEventInputEnabled() { return refuse(.secureInputActive) }

        // The last check before the native call: nothing may start after a
        // cancellation has been observed.
        if let refusal = gate.refusal(forGeneration: request.generation) { return refuse(refusal) }
        if Task.isCancelled { return refuse(.cancelled) }

        let result = backend.apply(effect.mutation, to: effect.target)
        if case .failure(let error) = result, DispatchPreconditions.provesNoEffect(error) { return refuse(.rejected(error)) }
        verification = VerificationBinding(actionID: request.actionID, generation: request.generation, scopeID: state.scope.id, elementID: request.elementID,
                                           role: fresh.facts.role, scrollBar: scrollBar)
        if case .failure(let error) = result { return report(.submitted(error: error)) }
        return report(.submitted(error: nil))
    }

    // MARK: Internals

    /// Independent re-reads right before the effect, not taken from the facts:
    /// classification (never a secure field), the bound scroll bar, the
    /// active application, the focused element and, last, positive proof that
    /// the application's focused window is the selected window with no sheet,
    /// dialog or modal state. A readable focused element alone is not that
    /// proof: another window or an unreadable focused window refuses too.
    /// `exactRole` (a press) refuses a pop-up or menu button that reads as a button.
    private func finalCheck(node: Node, fresh: AccessibilityFacts, scrollBar: Node?, exactRole: Bool, state: ScopeState) -> DispatchRefusal? {
        let processID = state.scope.processID
        do throws(AXCallError) {
            let now = try reader.classification(of: node)
            if now.secure { return .secureField }
            guard now.role == fresh.role || (!exactRole && now.role == .menuButton && fresh.role == .button) else { return .targetChanged }
            if let scrollBar {
                guard try reader.verticalScrollBar(of: node, processID: processID) == scrollBar else { return .targetChanged }
            }
            guard case .success(let active) = backend.focusedApplicationProcessID(), active == processID else { return .applicationNotFocused }
            let deadline = QueryDeadline(budget: limits.queryBudgetNanoseconds, clock: clock)
            let focusNow = focus(of: try readFocus(state, deadline: deadline), state: state)
            guard focusNow != .unknown, focusNow == fresh.focus else { return .focusChanged }
            switch try reader.windowFocus(window: state.window, application: state.application, processID: processID, deadline: deadline) {
            case .selected: return nil
            case .dialog, .other: return .blockedByDialog
            case .unknown: return .focusChanged
            }
        } catch {
            return .accessibility(Self.elementFailure(error))
        }
    }

    private func resolveEffect(_ primitive: NativePrimitive, node: Node, scrollBar: Node?) -> Result<(target: Node, mutation: NativeMutation), DispatchRefusal> {
        switch primitive {
        case .focus: return .success((node, .setFocused))
        case .openMenu: return .success((node, .showMenu))
        case .press: return .success((node, .press))
        case .insertText(let text): return .success((node, .replaceSelectedText(text)))
        case .confirmField: return .success((node, .confirm))
        case .scroll(let direction):
            guard let bar = scrollBar else { return .failure(.unsupportedAction) }
            do throws(AXCallError) {
                guard let mechanism = try reader.scrollMechanism(of: bar) else { return .failure(.unsupportedAction) }
                switch mechanism {
                case .stepActions:
                    return .success((bar, direction == .down ? .increment : .decrement))
                case .settableValue:
                    guard let position = try reader.number(AXName.value, of: bar) else { return .failure(.accessibility(.unreadable)) }
                    let step = direction == .down ? limits.scrollValueStep : -limits.scrollValueStep
                    return .success((bar, .setScrollBarValue(min(max(position + step, 0), 1))))
                }
            } catch {
                return .failure(.accessibility(Self.elementFailure(error)))
            }
        }
    }

    private func enumerate(generation: UInt64, geometry: AccessibilityGeometry) async throws(AccessibilityFailure) -> AccessibilitySnapshot {
        guard let state = current else { throw .noScope }
        try verify(state, geometry: geometry)
        let scopeID = state.scope.id
        let processID = state.scope.processID
        let deadline = QueryDeadline(budget: limits.queryBudgetNanoseconds, clock: clock)

        var elements: [AccessibilityElement] = []
        var incompleteness: AccessibilityIncompleteness = []
        var visited = Set<Node>()
        var expanded = Set<Node>()
        var parentForChildren: [Node: UInt64] = [:]
        var visitedCount = 0
        var stop = false

        var focusRead = FocusRead(node: nil, containment: .unknown)
        do throws(AXCallError) {
            focusRead = try readFocus(state, deadline: deadline)
        } catch {
            if error == .apiDisabled { throw .notTrusted }
            if deadline.isExpired { incompleteness.insert(.timeBudget) }
        }
        let focusedNode = focusRead.node
        let focusContainment = focusRead.containment
        let snapshotFocus = focus(of: focusRead, state: state)

        // Visits one node and returns the parent ID its children should use.
        func visit(_ node: Node, parentID: UInt64) throws(AccessibilityFailure) -> UInt64? {
            visitedCount += 1
            do throws(AXCallError) {
                guard let (description, _) = try reader.describe(node, windowFrame: geometry.frame, force: node == focusedNode, processID: processID) else { return parentID }
                let id = registry.id(for: node)
                elements.append(AccessibilityElement(id: id, parentID: parentID, role: description.role, actions: description.actions,
                                                     isEnabled: description.isEnabled, isVisible: description.isVisible,
                                                     isSecure: description.isSecure, bounds: description.bounds, label: description.label))
                return id
            } catch {
                if error == .apiDisabled { throw .notTrusted }
                incompleteness.insert(.unreadableSubtree)
                return nil
            }
        }

        // Whether a described child's children are read. Only the window's
        // own standard title bar buttons, which the window names itself, are
        // leaves: their system UI subtree is never read, so it neither adds
        // elements nor marks the snapshot incomplete. A failed check reads
        // nothing more from that child and marks the snapshot incomplete.
        func expands(_ child: Node, under parent: Node) throws(AccessibilityFailure) -> Bool {
            guard parent == state.window else { return true }
            do throws(AXCallError) {
                return try !reader.isStandardTitleBarButton(child, of: parent)
            } catch {
                if error == .apiDisabled { throw .notTrusted }
                incompleteness.insert(.unreadableSubtree)
                return false
            }
        }

        // Focused subtree first: the path from the window to the focused
        // element, already proven to belong to the window by containment.
        if case .inside(let path) = focusContainment {
            if path.count > limits.maximumDepth { incompleteness.insert(.depthCap) }
            var parentID: UInt64 = 0
            for node in path.prefix(limits.maximumDepth) {
                guard visitedCount < limits.maximumVisited else { incompleteness.insert(.elementCap); stop = true; break }
                visited.insert(node)
                guard let next = try visit(node, parentID: parentID) else { break }
                parentID = next
                parentForChildren[node] = next
                if try await outOfBudget(visited: visitedCount, deadline: deadline, scopeID: scopeID) {
                    incompleteness.insert(.timeBudget)
                    stop = true
                    break
                }
            }
        }

        var queue: [TraversalEntry] = [TraversalEntry(node: state.window, depth: 0, parentID: 0)]
        expanded.insert(state.window)
        var head = 0
        while !stop, head < queue.count {
            if deadline.isExpired { incompleteness.insert(.timeBudget); break }
            let entry = queue[head]
            head += 1
            let children: (nodes: [Node], total: Int)
            do throws(AXCallError) {
                if entry.depth >= limits.maximumDepth {
                    if try reader.children(AXName.children, of: entry.node, limit: 1).total > 0 { incompleteness.insert(.depthCap) }
                    continue
                }
                children = try reader.children(AXName.children, of: entry.node, limit: limits.maximumChildrenPerNode)
            } catch {
                if error == .apiDisabled { throw .notTrusted }
                if entry.node == state.window { throw Self.scopeFailure(error) }
                incompleteness.insert(.unreadableSubtree)
                continue
            }
            if children.total > children.nodes.count { incompleteness.insert(.childrenTruncated) }
            for child in children.nodes where !expanded.contains(child) {
                if deadline.isExpired { incompleteness.insert(.timeBudget); stop = true; break }
                expanded.insert(child)
                if visited.contains(child) {
                    // On the focus path: already described, still expand it.
                    if try expands(child, under: entry.node) {
                        queue.append(TraversalEntry(node: child, depth: entry.depth + 1, parentID: parentForChildren[child] ?? entry.parentID))
                    }
                    continue
                }
                guard visitedCount < limits.maximumVisited else {
                    incompleteness.insert(.elementCap)
                    stop = true
                    break
                }
                visited.insert(child)
                // Owner and parent first: nothing else is read from a child
                // that does not belong to this window.
                let related: Bool
                do throws(AXCallError) {
                    related = try reader.belongs(child, to: entry.node, processID: processID)
                } catch {
                    if error == .apiDisabled { throw .notTrusted }
                    incompleteness.insert(.unreadableSubtree)
                    continue
                }
                guard related else {
                    incompleteness.insert(.unrelatedBranch)
                    continue
                }
                if let parentID = try visit(child, parentID: entry.parentID), try expands(child, under: entry.node) {
                    queue.append(TraversalEntry(node: child, depth: entry.depth + 1, parentID: parentID))
                }
                if try await outOfBudget(visited: visitedCount, deadline: deadline, scopeID: scopeID) {
                    incompleteness.insert(.timeBudget)
                    stop = true
                    break
                }
            }
        }

        // The window must still be the same, at the same place, after the pass.
        guard let after = current, after.scope.id == scopeID else { throw .scopeLost }
        try verify(after, geometry: geometry)

        sequence += 1
        return AccessibilitySnapshot(
            scopeID: scopeID,
            generation: generation,
            observationSequence: sequence,
            geometryRevision: geometry.revision,
            focus: snapshotFocus,
            incompleteness: incompleteness,
            elements: elements
        )
    }

    /// Between nodes: yields every batch, then reports whether the time
    /// budget is spent. Throws when the scope changed or the task was cancelled.
    private func outOfBudget(visited: Int, deadline: QueryDeadline, scopeID: UInt64) async throws(AccessibilityFailure) -> Bool {
        if visited % limits.batchSize == 0 {
            await Task.yield()
            // Another call may have replaced the scope while yielded.
            guard current?.scope.id == scopeID else { throw .scopeLost }
        }
        if Task.isCancelled { throw .cancelled }
        return deadline.isExpired
    }

    private func readFacts(_ node: Node, id: UInt64, content: AccessibilityFactsContent, state: ScopeState) throws(AccessibilityFailure) -> FactsRead {
        let processID = state.scope.processID
        let deadline = QueryDeadline(budget: limits.queryBudgetNanoseconds, clock: clock)
        do throws(AXCallError) {
            guard case .inside = try reader.containment(of: node, in: state.window, processID: processID, deadline: deadline) else { throw AXCallError.invalidElement }
            guard let (description, scrollBar) = try reader.describe(node, windowFrame: state.scope.geometry.frame, force: true, processID: processID) else {
                throw AXCallError.invalidElement
            }
            let focusRead = try readFocus(state, deadline: deadline)
            let blocked = try reader.isBlocked(window: state.window, application: state.application, processID: processID, deadline: deadline)
            let applicationFocused = (try? backend.focusedApplicationProcessID().get()) == processID

            var isSecure = description.isSecure
            var value: String?
            var selection: AccessibilityTextSelection?
            if description.role.isEditable, !isSecure, !content.isDisjoint(with: [.value, .selection]) {
                if deadline.isExpired { throw AXCallError.cannotComplete }
                // Re-classify immediately before the sensitive read: a field
                // that became secure is never read.
                let now = try reader.classification(of: node)
                if now.secure {
                    isSecure = true
                } else if now.role.isEditable, !backend.isSecureEventInputEnabled() {
                    value = try reader.value(of: node)
                    if content.contains(.selection), let value { selection = try reader.selection(of: node, value: value) }
                    if !content.contains(.value) { value = nil }
                }
            }
            var scroll: AccessibilityScrollFacts?
            if content.contains(.scroll), description.role == .scrollArea, let scrollBar { scroll = try reader.scrollFacts(ofBar: scrollBar) }
            let menuOpen = content.contains(.menuState) && description.role == .menuButton ? try reader.menuOpen(of: node) : nil
            if deadline.isExpired { throw AXCallError.cannotComplete }

            sequence += 1
            if description.role == .scrollArea, let scrollBar { bindScrollBar(scrollBar, elementID: id, sequence: sequence) }
            let facts = AccessibilityFacts(
                elementID: id,
                observationSequence: sequence,
                geometryRevision: state.scope.geometry.revision,
                focus: focus(of: focusRead, state: state),
                role: description.role,
                actions: description.actions,
                isEnabled: description.isEnabled,
                isVisible: description.isVisible,
                isSecure: isSecure,
                isBlocked: blocked,
                isApplicationFocused: applicationFocused,
                bounds: description.bounds,
                value: value,
                selection: selection,
                scroll: scroll,
                menuOpen: menuOpen,
                label: isSecure ? nil : description.label
            )
            return FactsRead(facts: facts, scrollBar: description.role == .scrollArea ? scrollBar : nil)
        } catch {
            throw Self.elementFailure(error)
        }
    }

    private func bindScrollBar(_ bar: Node, elementID: UInt64, sequence: UInt64) {
        scrollBindings[sequence] = ScrollBinding(elementID: elementID, bar: bar)
        while scrollBindings.count > Self.maximumScrollBindings, let oldest = scrollBindings.keys.min() {
            scrollBindings.removeValue(forKey: oldest)
        }
    }

    /// One read of the application's focused element. Reading never
    /// registers an element: only ``focus(of:state:)`` issues IDs, so
    /// hand-back and capability checks leave the registry untouched.
    private struct FocusRead {
        var node: Node?
        var containment: Containment<Node>
        /// `AXFocusedUIElement` had no value while the selected window is the
        /// application's focused window: no control is focused.
        var noFocusInSelectedWindow = false

        /// A focused element whose place relative to the window is known, or
        /// no focused control in the selected window.
        var isKnown: Bool {
            if noFocusInSelectedWindow { return true }
            guard node != nil else { return false }
            if case .unknown = containment { return false }
            return true
        }
    }

    /// The focus to report for `read`, registering a focused element inside
    /// the window. Only for snapshots, facts and dispatch checks.
    private func focus(of read: FocusRead, state: ScopeState) -> AccessibilityFocus {
        if read.noFocusInSelectedWindow { return .outsideScope(state.noFocusID) }
        guard let node = read.node else { return .unknown }
        switch read.containment {
        case .inside: return .element(registry.id(for: node))
        case .outside: return .outsideScope(state.outsideFocusID)
        case .unknown: return .unknown
        }
    }

    /// Reads where keyboard focus is. `AXFocusedUIElement` with no value
    /// means no control is focused: that is the "no focus" placeholder, but
    /// only while the selected window is the application's focused window.
    /// An unsupported attribute, an unexpected value type or another focused
    /// window is unknown focus. Other errors propagate.
    private func readFocus(_ state: ScopeState, deadline: QueryDeadline) throws(AXCallError) -> FocusRead {
        switch backend.attribute(AXName.focusedUIElement, of: state.application) {
        case .success(.element(let node)):
            let containment = try reader.containment(of: node, in: state.window, processID: state.scope.processID, deadline: deadline)
            return FocusRead(node: node, containment: containment)
        case .failure(.noValue):
            let selected = try reader.element(AXName.focusedWindow, of: state.application) == state.window
            return FocusRead(node: nil, containment: .unknown, noFocusInSelectedWindow: selected)
        case .success, .failure(.attributeUnsupported):
            return FocusRead(node: nil, containment: .unknown)
        case .failure(let error):
            throw error
        }
    }

    /// Re-checks window existence, owner, process instance, visibility and
    /// frame against `geometry`.
    private func verify(_ state: ScopeState, geometry: AccessibilityGeometry) throws(AccessibilityFailure) {
        guard geometry.revision == state.scope.geometry.revision else { throw .geometryChanged }
        guard backend.isProcessTrusted() else { throw .notTrusted }
        let processID = state.scope.processID
        guard let fresh = windowLookup(state.scope.windowNumber) else { throw .windowGone }
        guard fresh.processID == processID else { throw .ownerChanged }
        // The same PID now names another process instance.
        guard processIdentity(processID) == state.processIdentity else { throw .ownerChanged }
        guard Self.isShown(fresh) else { throw .windowNotFound }
        guard framesMatch(fresh.bounds, geometry.frame) else { throw .geometryChanged }
        let window = try mapScope { () throws(AXCallError) -> WindowState in
            guard try reader.processID(of: state.window) == processID else { return .replaced }
            let frame = try reader.frame(of: state.window)
            if try reader.bool(AXName.minimized, of: state.window) == true { return .hidden }
            if try reader.bool(AXName.hidden, of: state.application) == true { return .hidden }
            return .shown(frame)
        }
        switch window {
        case .replaced: throw .ownerChanged
        case .hidden: throw .windowNotFound
        case .shown(nil): throw .scopeLost
        case .shown(let frame?): guard framesMatch(frame, geometry.frame) else { throw .geometryChanged }
        }
    }

    private static func isShown(_ window: WindowDescriptor) -> Bool { window.isOnScreen && window.alpha > 0 }

    private static func nonEmpty(_ title: String?) -> String? { title?.isEmpty == false ? title : nil }

    private static func require(_ result: Result<Void, AXCallError>) throws(AXCallError) {
        if case .failure(let error) = result { throw error }
    }

    private func framesMatch(_ a: CGRect, _ b: CGRect) -> Bool {
        AccessibilityClassifier.framesMatch(a, b, tolerance: limits.frameTolerance)
    }

    private func mapScope<T>(_ body: () throws(AXCallError) -> T) throws(AccessibilityFailure) -> T {
        do throws(AXCallError) { return try body() } catch { throw Self.scopeFailure(error) }
    }

    static func scopeFailure(_ error: AXCallError) -> AccessibilityFailure {
        switch error {
        case .apiDisabled: .notTrusted
        case .invalidElement: .scopeLost
        case .cannotComplete: .timedOut
        default: .unreadable
        }
    }

    static func elementFailure(_ error: AXCallError) -> AccessibilityFailure {
        switch error {
        case .apiDisabled: .notTrusted
        case .invalidElement: .staleElement
        case .cannotComplete: .timedOut
        default: .unreadable
        }
    }
}

/// How one Accessibility window relates to the selected window.
private enum WindowMatch { case match, noMatch, conflict }

/// The scoped Accessibility window on re-verification.
private enum WindowState { case shown(CGRect?), replaced, hidden }

/// The production service.
public typealias SystemAccessibilityService = AccessibilityService<SystemAccessibilityBackend>

extension AccessibilityService where Backend == SystemAccessibilityBackend {
    public init(gate: DispatchGate, limits: AccessibilityLimits = .default) {
        self.init(backend: SystemAccessibilityBackend(), gate: gate, limits: limits)
    }
}
