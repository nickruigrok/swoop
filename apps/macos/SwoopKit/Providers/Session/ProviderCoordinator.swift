import Foundation
import os

/// Owns the active provider selection, the generation counter, consent and the
/// single in-flight request. Every result is checked against the current
/// generation before it is returned, so a late or cancelled response can never
/// produce a proposal. The coordinator only returns proposals; the session's
/// policy evaluator decides what, if anything, happens.
public actor ProviderCoordinator {
    public typealias AdapterResolver = @Sendable (ProviderConnection) async -> (any ProviderAdapter)?

    public struct State: Hashable, Sendable {
        public let generation: ProviderGeneration
        public let connection: ProviderConnection?
        public let selection: ModelSelection?
        public let consent: ConsentScope?
        public let pendingRequestID: ProviderRequestID?
        public let inFlightRequestID: ProviderRequestID?
    }

    private struct Pending {
        let prepared: PreparedProviderRequest
        let expires: UInt64
        let preparation: UInt64
    }

    private struct InFlight {
        let id: ProviderRequestID
        let containsImage: Bool
        let cancel: @Sendable () -> Void
    }

    private let clock: any ProviderClock
    private let requestDeadline: Duration
    private let approvalWindow: Duration
    private let resolveAdapter: AdapterResolver

    public private(set) var generation = ProviderGeneration(0)
    private var connection: ProviderConnection?
    private var selection: ModelSelection?
    private var consent: ConsentScope?
    private var pending: Pending?
    private var inFlight: InFlight?

    /// - Parameters:
    ///   - requestDeadline: Limit for one transfer, from submission to a completed response.
    ///   - approvalWindow: How long a prepared payload stays submittable.
    ///   - adapter: Returns the adapter for a connection, or `nil` if it has no credential.
    public init(clock: any ProviderClock = SystemProviderClock(),
                requestDeadline: Duration = ProviderRequestLimits.defaultDeadline,
                approvalWindow: Duration = .seconds(30),
                adapter: @escaping AdapterResolver) {
        self.clock = clock
        self.requestDeadline = requestDeadline
        self.approvalWindow = approvalWindow
        resolveAdapter = adapter
    }

    public var state: State {
        State(generation: generation, connection: connection, selection: selection, consent: consent,
              pendingRequestID: pending?.prepared.request.id, inFlightRequestID: inFlight?.id)
    }

    // MARK: Selection and invalidation

    /// Changes the connection and model. Cancels active work, starts a new
    /// generation and clears consent; the previous prompt is never resent.
    /// Updating only the verified capabilities or the label of the same
    /// connection (same ID and kind) and model keeps the task and consent,
    /// unless prepared or running work relies on a capability that is no
    /// longer verified; that work is cancelled.
    ///
    /// Losing a verified capability withdraws what relied on it, for good:
    /// losing structured proposals clears consent; losing image input
    /// withdraws an image opt-in and keeps consent for text only. Either
    /// starts a new generation (so no offer read earlier can grant again)
    /// and cancels prepared and running work. Restoring the capability later
    /// restores nothing; the user has to grant again.
    @discardableResult
    public func select(_ connection: ProviderConnection?, _ selection: ModelSelection?) -> ProviderGeneration {
        precondition(selection == nil || selection?.connectionID == connection?.id, "Selection must bind its connection")
        if let current = self.selection, let selection, current.binds(selection), let connection,
           let existing = self.connection, existing.id == connection.id, existing.kind == connection.kind {
            // A label is display text only; admission compares the ID and kind.
            self.connection = connection
            self.selection = selection
            if current.capabilities.outputMode != selection.capabilities.outputMode { return endScope() }
            if current.capabilities.structuredProposals.isVerified, !selection.capabilities.structuredProposals.isVerified {
                // Every request needs structured proposals: no grant survives.
                return endScope()
            }
            if let consent, consent.allowsImages, !selection.capabilities.imageInput.isVerified {
                // A new text-only grant: an image approval made under the old one never matches it.
                self.consent = ConsentScope(selection: selection, targetToken: consent.targetToken, allowsImages: false)
                return cancelActiveWork()
            }
            let pendingUnsupported = pending.map { !Self.supports(image: $0.prepared.containsImage, selection) } ?? false
            let runningUnsupported = inFlight.map { !Self.supports(image: $0.containsImage, selection) } ?? false
            if pendingUnsupported || runningUnsupported { return cancelActiveWork() }
            return generation
        }
        self.connection = connection
        self.selection = selection
        return endScope()
    }

    /// Stop, takeover, mode change or a rejected approval: cancels the request,
    /// discards any prepared payload and starts a new generation. Consent for
    /// the current session remains.
    @discardableResult
    public func cancelActiveWork() -> ProviderGeneration {
        inFlight?.cancel()
        inFlight = nil
        pending = nil
        generation = generation.next
        return generation
    }

    /// Session end or target change: also clears consent.
    @discardableResult
    public func endScope() -> ProviderGeneration {
        consent = nil
        return cancelActiveWork()
    }

    /// Records consent for the current selection and target. Granting the
    /// same terms again changes nothing. Any other grant, the first one
    /// included, starts a new generation and cancels prepared and running
    /// work first, so nothing prepared or approved under the earlier terms
    /// can be sent and no offer read before the grant can replace it.
    /// An image opt-in needs a verified image capability; otherwise it throws
    /// `.unsupportedCapability(.imageInput)` and changes nothing.
    public func grantConsent(targetToken: String, allowsImages: Bool) throws(ProviderFailure) {
        guard let selection else { throw .noSelection }
        if allowsImages, !selection.capabilities.imageInput.isVerified { throw .unsupportedCapability(.imageInput) }
        let proposed = ConsentScope(selection: selection, targetToken: targetToken, allowsImages: allowsImages)
        if let consent, consent.hasSameTerms(as: proposed) { return }
        // Even while idle, a grant invalidates every prompt read before it:
        // two offers shown at once can never both be granted.
        cancelActiveWork()
        consent = proposed
    }

    /// Atomic variant for a caller that read the selection and generation
    /// earlier: grants only if the current selection is still the same
    /// connection and model as `expectedSelection`, the generation is still
    /// `expectedGeneration`, no capability verified in `expectedSelection` has
    /// since been lost, and an image opt-in is still backed by a verified
    /// image capability. A capability update of the same pair keeps the
    /// generation while idle (unless it withdraws an image opt-in), so a
    /// grant read before a downgrade still finds it: the capability check is
    /// what refuses it. Everything is checked
    /// before anything changes; if anything is stale it throws `.superseded`
    /// and leaves consent, prepared and running work untouched. Otherwise it
    /// behaves exactly like ``grantConsent(targetToken:allowsImages:)``, and
    /// ``generation`` afterwards is the one the grant leaves current.
    public func grantConsent(targetToken: String, allowsImages: Bool, expectedSelection: ModelSelection,
                             expectedGeneration: ProviderGeneration) throws(ProviderFailure) {
        guard generation == expectedGeneration, let selection, selection.binds(expectedSelection),
              selection.capabilities.outputMode == expectedSelection.capabilities.outputMode,
              !Self.lostCapability(from: expectedSelection.capabilities, to: selection.capabilities),
              !allowsImages || selection.capabilities.imageInput.isVerified else {
            throw .superseded
        }
        try grantConsent(targetToken: targetToken, allowsImages: allowsImages)
    }

    /// Whether a capability verified in `expected` is no longer verified in `current`.
    private static func lostCapability(from expected: ModelCapabilities, to current: ModelCapabilities) -> Bool {
        (expected.structuredProposals.isVerified && !current.structuredProposals.isVerified)
            || (expected.imageInput.isVerified && !current.imageInput.isVerified)
    }

    public func revokeConsent() {
        consent = nil
        cancelActiveWork()
    }

    /// Updates the label of the connection the coordinator holds, if it is
    /// `connection` (same ID and kind). Keeps consent, prepared and running
    /// work and the generation; never selects anything.
    public func relabel(_ connection: ProviderConnection) {
        guard let current = self.connection, current.id == connection.id, current.kind == connection.kind else { return }
        self.connection = connection
    }

    /// Ends the scope only if `id` is the active connection, checked and
    /// applied in one step: a connection selected meanwhile is never ended
    /// or deselected on behalf of another one. With `deselect`, also clears
    /// the connection and selection. Returns the new generation, or `nil`
    /// (and changes nothing) when `id` is not active.
    @discardableResult
    public func endScope(ifActive id: ConnectionID, deselect: Bool) -> ProviderGeneration? {
        guard connection?.id == id else { return nil }
        if deselect {
            connection = nil
            selection = nil
        }
        return endScope()
    }

    /// A credential of `connection` changed or was removed: ends the scope if
    /// it is selected, optionally forgets its verified capabilities and
    /// optionally clears the selection. Does nothing for other connections.
    func invalidate(connection id: ConnectionID, resetCapabilities: Bool, deselect: Bool = false) {
        guard connection?.id == id else { return }
        if deselect {
            connection = nil
            selection = nil
        } else if resetCapabilities, var selection {
            selection.capabilities = .unverified
            self.selection = selection
        }
        endScope()
    }

    // MARK: Requests

    /// Validates the draft and builds the exact outbound payload and its
    /// preview. Nothing is sent. Replaces any earlier prepared payload.
    public func prepare(_ draft: ProviderRequestDraft, targetToken: String) throws(ProviderFailure) -> PreparedProviderRequest {
        let started = clock.now()
        guard let connection, let selection else { throw .noSelection }
        guard let consent, consent.covers(selection, targetToken: targetToken) else { throw .consentRequired }
        guard selection.capabilities.structuredProposals.isVerified else {
            throw .unsupportedCapability(.structuredProposals)
        }
        if draft.image != nil {
            guard consent.allowsImages else { throw .imageNotApproved }
            guard selection.capabilities.imageInput.isVerified else { throw .unsupportedCapability(.imageInput) }
        }
        try draft.validate()
        let request = ProviderRequest(id: ProviderRequestID(), generation: generation, draft: draft)
        let body = try ResponsesRequestBuilder.body(for: request, model: selection.modelID,
                                                    outputMode: selection.capabilities.outputMode)
        let prepared = try PreparedProviderRequest(request: request, connection: connection, selection: selection,
                                                   consent: consent, body: body)
        let now = clock.now()
        pending = Pending(prepared: prepared, expires: clock.deadline(after: approvalWindow),
                          preparation: now - min(now, started))
        return prepared
    }

    /// Drops `prepared` if it is exactly the current prepared payload: the
    /// same request ID, generation and digest. Used when the payload is
    /// refused locally before it is sent. Does not advance the generation and
    /// leaves consent, running work and any other (newer) prepared payload
    /// untouched.
    public func discardPrepared(_ prepared: PreparedProviderRequest) {
        guard let pending, pending.prepared.request.id == prepared.request.id,
              pending.prepared.request.generation == prepared.request.generation,
              prepared.request.generation == generation,
              pending.prepared.digest == prepared.digest else { return }
        self.pending = nil
    }

    /// Sends a prepared payload once. A payload with an image needs the
    /// approval returned by ``PreparedProviderRequest/approve()`` for exactly
    /// those bytes. Everything is checked again immediately before the bytes
    /// leave: generation, the exact payload, its expiry, the selection and its
    /// verified capabilities, and the complete consent grant.
    ///
    /// `admission` is the caller's own synchronous check (a session asks its
    /// dispatch gate whether the task was taken over). It is asked before
    /// adapter resolution, again after it, and at every send boundary after
    /// that: before the adapter gets the body, after its credential lookup
    /// and in the transport right before the HTTP stack gets the request. A
    /// refusal before the transfer starts also drops exactly this prepared
    /// payload (no generation change: newer work and consent are untouched).
    public func submit(_ prepared: PreparedProviderRequest, approval: PreviewApproval? = nil,
                       admission: ProviderSendAdmission? = nil) async -> ProviderSubmissionResult {
        let submitted = clock.now()
        var timing = ProviderTiming(bodyBytes: prepared.body.count)
        var usage: ProviderTokenUsage?
        let request = prepared.request
        func finish(_ result: Result<ProviderProposal, ProviderFailure>) -> ProviderSubmissionResult {
            let finished = self.clock.now()
            timing.total = finished - min(finished, submitted)
            return ProviderSubmissionResult(requestID: request.id, generation: request.generation, result: result,
                                            timing: timing, usage: usage)
        }

        if Task.isCancelled { return finish(.failure(.cancelled)) }
        if let refusal = callerRefusal(prepared, admission) { return finish(.failure(refusal)) }
        if let failure = admissionFailure(prepared, approval: approval) { return finish(.failure(failure)) }
        guard let connection, let pending else { return finish(.failure(.superseded)) }
        timing.preparation = pending.preparation
        // The deadline covers adapter resolution and credential lookup too.
        let deadline = clock.deadline(after: requestDeadline)
        let resolver = resolveAdapter
        let requestClock = clock
        let lookup = Task { await Self.resolve(resolver, connection, clock: requestClock, deadline: deadline) }
        inFlight = InFlight(id: request.id, containsImage: prepared.containsImage, cancel: { lookup.cancel() })
        let resolved = await withTaskCancellationHandler { await lookup.value } onCancel: { lookup.cancel() }
        if inFlight?.id == request.id { inFlight = nil }
        guard request.generation == generation else { return finish(.failure(.superseded)) }
        // A takeover discards the prepared bytes even if lookup failed or timed out.
        if let refusal = callerRefusal(prepared, admission) { return finish(.failure(refusal)) }
        guard case .success(let resolvedAdapter) = resolved else {
            if case .failure(let failure) = resolved { return finish(.failure(failure)) }
            return finish(.failure(.cancelled))
        }
        guard let adapter = resolvedAdapter else { return finish(.failure(.notSignedIn)) }
        // The caller may have been cancelled while the resolver suspended: never start the transfer.
        if Task.isCancelled { return finish(.failure(.cancelled)) }
        // The resolver may have suspended; check everything again before anything leaves.
        if let failure = admissionFailure(prepared, approval: approval) { return finish(.failure(failure)) }
        guard clock.now() < deadline else { return finish(.failure(.timedOut)) }
        let approvalExpires = self.pending?.expires ?? 0
        self.pending = nil
        let sentUnder = consent

        let started = clock.now()
        let clock = clock
        let body = prepared.body
        // One observer per transfer: a late or concurrent transfer reports only to its own.
        // It is asked before the adapter gets the body, by the adapter after
        // its credential lookup and by the transport before the HTTP stack
        // gets the request, so a slow lookup cannot send an expired approval
        // or work the caller's admission no longer allows.
        let observer = ProviderTransferObserver(clock: clock)
        observer.limitSend(approvalExpires: approvalExpires, deadline: deadline, admission: admission)
        let task = Task { await Self.race(adapter: adapter, body: body, observer: observer, clock: clock, deadline: deadline) }
        let cancel: @Sendable () -> Void = {
            observer.seal()
            task.cancel()
        }
        inFlight = InFlight(id: request.id, containsImage: prepared.containsImage, cancel: cancel)
        let outcome = await withTaskCancellationHandler { await task.value } onCancel: { cancel() }
        if inFlight?.id == request.id { inFlight = nil }
        let responded = clock.now()
        // Reports arriving after this point (an adapter ignoring cancellation) are dropped.
        let marks = observer.seal()
        timing.response = responded - min(responded, started)
        timing.apply(marks)
        usage = marks.usage

        guard request.generation == generation, consent == sentUnder else { return finish(.failure(.superseded)) }
        switch outcome {
        case .failure(let failure):
            return finish(.failure(failure))
        case .success(let text):
            let result = Result { () throws(ProviderFailure) in try ProposalValidator.validate(text, for: request) }
            let validated = clock.now()
            timing.validation = validated - min(validated, responded)
            if case .success = result { timing.validatedProposal = validated - min(validated, started) }
            return finish(result)
        }
    }

    /// The caller's refusal, if its admission refuses now. The caller's work
    /// is over, so exactly `prepared` is dropped if it is still the prepared
    /// payload; nothing else changes.
    private func callerRefusal(_ prepared: PreparedProviderRequest, _ admission: ProviderSendAdmission?) -> ProviderFailure? {
        guard let refusal = admission?() else { return nil }
        discardPrepared(prepared)
        return refusal
    }

    /// Why `prepared` may not be sent now, or `nil` if it may.
    private func admissionFailure(_ prepared: PreparedProviderRequest, approval: PreviewApproval?) -> ProviderFailure? {
        guard prepared.request.generation == generation else { return .superseded }
        guard let pending, pending.prepared.request.id == prepared.request.id,
              pending.prepared.digest == prepared.digest,
              pending.prepared.consent == prepared.consent,
              PreparedProviderRequest.digest(of: prepared.body) == prepared.digest else { return .superseded }
        // Expired at the deadline itself, not only after it.
        guard clock.now() < pending.expires else {
            self.pending = nil
            return .superseded
        }
        guard let connection, let selection, prepared.connection.id == connection.id,
              prepared.connection.kind == connection.kind, prepared.selection.binds(selection),
              prepared.selection.capabilities.outputMode == selection.capabilities.outputMode else { return .superseded }
        guard let consent, consent == prepared.consent,
              consent.covers(selection, targetToken: prepared.consent.targetToken) else { return .consentRequired }
        guard selection.capabilities.structuredProposals.isVerified else {
            return .unsupportedCapability(.structuredProposals)
        }
        if prepared.containsImage {
            guard consent.allowsImages else { return .imageNotApproved }
            guard selection.capabilities.imageInput.isVerified else { return .unsupportedCapability(.imageInput) }
            guard let approval, approval == prepared.approve() else { return .imageNotApproved }
        }
        guard inFlight == nil else { return .requestInFlight }
        return nil
    }

    private static func supports(image: Bool, _ selection: ModelSelection) -> Bool {
        selection.capabilities.structuredProposals.isVerified && (!image || selection.capabilities.imageInput.isVerified)
    }

    /// Resolves the adapter, or fails with `.timedOut` at `deadline` or
    /// `.cancelled` on cancellation, even if the resolver ignores both.
    private static func resolve(_ resolver: @escaping AdapterResolver, _ connection: ProviderConnection,
                                clock: any ProviderClock,
                                deadline: UInt64) async -> Result<(any ProviderAdapter)?, ProviderFailure> {
        let once = ResumeOnce<Result<(any ProviderAdapter)?, ProviderFailure>>()
        let work = Task { await resolver(connection) }
        let timer = Task { try await clock.sleep(until: deadline) }
        let outcome = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                once.install(continuation)
                Task { once.resume(.success(await work.value)) }
                Task {
                    if (try? await timer.value) != nil { once.resume(.failure(.timedOut)) }
                }
            }
        } onCancel: {
            work.cancel()
            once.resume(.failure(.cancelled))
        }
        work.cancel()
        timer.cancel()
        if case .success = outcome, clock.now() >= deadline { return .failure(.timedOut) }
        return outcome
    }

    /// Resolves with the first of: the adapter's answer, the deadline or
    /// cancellation. Returns promptly even if the adapter ignores cancellation.
    /// An answer is accepted only if the monotonic clock is still before the
    /// deadline when it is returned; one arriving at or after it is a timeout.
    static func race(adapter: any ProviderAdapter, body: Data, observer: ProviderTransferObserver? = nil,
                     clock: any ProviderClock, deadline: UInt64) async -> Result<String, ProviderFailure> {
        await race(clock: clock, deadline: deadline, observer: observer) { () throws(ProviderFailure) in
            if let observer {
                // Every adapter is admitted here, also one that never asks the
                // observer itself (a custom or scripted adapter).
                try observer.admitSend()
                return try await adapter.complete(body: body, observer: observer)
            }
            return try await adapter.complete(body: body)
        }
    }

    static func race<Value: Sendable>(
        clock: any ProviderClock, deadline: UInt64, observer: ProviderTransferObserver? = nil,
        operation: @escaping @Sendable () async throws(ProviderFailure) -> Value
    ) async -> Result<Value, ProviderFailure> {
        guard !Task.isCancelled else { return .failure(.cancelled) }
        let once = ResumeOnce<Result<Value, ProviderFailure>>()
        let work = Task { () -> Result<Value, ProviderFailure> in
            guard !Task.isCancelled else { return .failure(.cancelled) }
            guard clock.now() < deadline else { return .failure(.timedOut) }
            do throws(ProviderFailure) { return .success(try await operation()) }
            catch { return .failure(error) }
        }
        let timer = Task { try await clock.sleep(until: deadline) }
        let outcome = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                once.install(continuation)
                Task { once.resume(await work.value) }
                Task {
                    if (try? await timer.value) != nil {
                        observer?.seal()
                        once.resume(.failure(.timedOut))
                        work.cancel()
                    }
                }
            }
        } onCancel: {
            observer?.seal()
            work.cancel()
            once.resume(.failure(.cancelled))
        }
        work.cancel()
        timer.cancel()
        if case .success = outcome, clock.now() >= deadline { return .failure(.timedOut) }
        return outcome
    }
}

/// Resumes a continuation exactly once, whichever result arrives first. A
/// result that arrives before the continuation is installed is kept.
private final class ResumeOnce<Value: Sendable>: Sendable {
    private struct Slot {
        var continuation: CheckedContinuation<Value, Never>?
        var early: Value?
        var done = false
    }

    private let slot = OSAllocatedUnfairLock(initialState: Slot())

    func install(_ continuation: CheckedContinuation<Value, Never>) {
        let early: Value? = slot.withLock { slot in
            if let early = slot.early { return early }
            slot.continuation = continuation
            return nil
        }
        if let early { continuation.resume(returning: early) }
    }

    func resume(_ result: Value) {
        let continuation: CheckedContinuation<Value, Never>? = slot.withLock { slot in
            guard !slot.done else { return nil }
            slot.done = true
            if let continuation = slot.continuation { return continuation }
            slot.early = result
            return nil
        }
        continuation?.resume(returning: result)
    }
}
