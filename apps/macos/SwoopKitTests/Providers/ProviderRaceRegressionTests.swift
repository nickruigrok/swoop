import Foundation
import os
import Testing
@testable import SwoopKit

// Regression tests for reproduced interleavings: stale consent grants after a
// capability downgrade, cleanup retries racing sign-out, removal and sign-in,
// deadlines that include adapter and credential lookup, contradictory stream
// events and usage after a rejection, cancelled sign-ins, and a stale plan
// refresh after a new sign-in. Everything is synthetic: no network, no real
// keychain, no real listener, no browser.

private let raceHostID = "urn:uuid:3f1c4b8e-0000-4000-8000-000000000009"
private let raceTarget = "session-1/window-9"

/// A clock whose next ``now()`` after ``arm()`` blocks the calling thread
/// until ``release()``. Arming it and then calling into an actor that reads
/// the clock first holds that actor, so work queued behind it waits there
/// deterministically. Bounded: it never blocks longer than five seconds.
final class RaceBlockingClock: ProviderClock {
    private struct State {
        var armed = false
        var blocking = false
    }

    let base = ManualProviderClock()
    private let state = OSAllocatedUnfairLock(initialState: State())
    private let gate = DispatchSemaphore(value: 0)

    func arm() { state.withLock { $0.armed = true } }
    var isBlocking: Bool { state.withLock { $0.blocking } }
    func release() { gate.signal() }

    func now() -> UInt64 {
        let block = state.withLock { state -> Bool in
            guard state.armed else { return false }
            state.armed = false
            state.blocking = true
            return true
        }
        if block {
            _ = gate.wait(timeout: .now() + 5)
            state.withLock { $0.blocking = false }
        }
        return base.now()
    }

    func sleep(until deadline: UInt64) async throws { try await base.sleep(until: deadline) }
}

private func raceFailure<T>(_ operation: () async throws(ProviderFailure) -> T) async -> ProviderFailure? {
    do throws(ProviderFailure) {
        _ = try await operation()
        return nil
    } catch {
        return error
    }
}

private func storeRaceSession(_ store: any SecretStore, connection: ConnectionID, expiresAt: Date) throws {
    let registration = PlanRegistration(clientID: "oaiapp_synthetic_client", subject: "user-synthetic-1", email: nil,
                                        hostID: raceHostID)
    try store.write(try JSONEncoder().encode(registration), for: .planRegistration(connection))
    let tokens = PlanTokenSet(accessToken: SecretToken("plan-access"), refreshToken: SecretToken("refresh-0"), idToken: nil,
                              expiresAt: expiresAt, scopes: Set(PlanConstants.scopes), savedAt: expiresAt)
    try store.write(try tokens.encoded(), for: .planTokens(connection))
}

private func racePreferences() -> InMemoryPreferences {
    let preferences = InMemoryPreferences()
    var stored = ProviderPreferences()
    stored.planHostID = raceHostID
    preferences.save(stored)
    return preferences
}

private let bothVerified = ModelCapabilities(structuredProposals: .verified(on: Date(timeIntervalSince1970: 0)),
                                             imageInput: .verified(on: Date(timeIntervalSince1970: 0)))

// MARK: - 1. Consent grant after an idle capability downgrade

@Suite("A grant read before a capability downgrade fails atomically")
struct StaleGrantAfterDowngradeTests {
    @Test("An image grant captured before an idle downgrade to text only changes nothing and keeps the new work")
    func imageGrantAfterIdleDowngrade() async throws {
        let connection = ProviderConnection(kind: .scripted, label: "Test")
        let withImages = ModelSelection(connectionID: connection.id, modelID: ModelID("model-a")!, capabilities: bothVerified)
        let provider = ScriptedProvider(steps: [.respond(ProposalFixtures.focusSearch)])
        let coordinator = ProviderCoordinator(clock: ManualProviderClock()) { _ in provider }
        await coordinator.select(connection, withImages)
        try await coordinator.grantConsent(targetToken: raceTarget, allowsImages: false)
        // A prompt captures the generation and the image-capable selection.
        let captured = await coordinator.generation

        // While idle, the same pair loses its image capability.
        var textOnly = withImages
        textOnly.capabilities.imageInput = .unverified
        await coordinator.select(connection, textOnly)
        #expect(await coordinator.generation == captured, "an idle capability update keeps the generation")
        let prepared = try await coordinator.prepare(ProposalFixtures.draft(), targetToken: raceTarget)
        let before = await coordinator.state

        await #expect(throws: ProviderFailure.superseded) {
            try await coordinator.grantConsent(targetToken: raceTarget, allowsImages: true,
                                               expectedSelection: withImages, expectedGeneration: captured)
        }
        let after = await coordinator.state
        #expect(after == before, "consent, generation and the prepared payload are untouched")
        #expect(after.consent?.allowsImages == false, "images are not restored")
        #expect(after.pendingRequestID == prepared.request.id)
        // A text grant read before the downgrade still names a capability that
        // was lost: also refused.
        await #expect(throws: ProviderFailure.superseded) {
            try await coordinator.grantConsent(targetToken: raceTarget, allowsImages: false,
                                               expectedSelection: withImages, expectedGeneration: captured)
        }
        #expect(await coordinator.state == before)

        // The new work is still sent.
        let outcome = await coordinator.submit(prepared)
        #expect(try outcome.result.get().action == .focus(elementID: "e1"))
    }

    @Test("A successful atomic grant leaves a generation that the next grant can bind to")
    func successfulGrantLeavesValidGeneration() async throws {
        let connection = ProviderConnection(kind: .scripted, label: "Test")
        let selection = ModelSelection(connectionID: connection.id, modelID: ModelID("model-a")!, capabilities: bothVerified)
        let coordinator = ProviderCoordinator(clock: ManualProviderClock()) { _ in ScriptedProvider(steps: []) }
        await coordinator.select(connection, selection)
        try await coordinator.grantConsent(targetToken: raceTarget, allowsImages: false)
        _ = try await coordinator.prepare(ProposalFixtures.draft(), targetToken: raceTarget)

        // Changing the terms cancels the prepared work and advances the generation,
        // as CommandSession expects: it reads the generation after the grant.
        let first = await coordinator.generation
        try await coordinator.grantConsent(targetToken: raceTarget, allowsImages: true, expectedSelection: selection,
                                           expectedGeneration: first)
        let granted = await coordinator.generation
        #expect(granted > first)
        #expect(await coordinator.state.consent?.allowsImages == true)
        #expect(await coordinator.state.pendingRequestID == nil)
        // The generation read after the grant binds the next offer.
        try await coordinator.grantConsent(targetToken: raceTarget, allowsImages: true, expectedSelection: selection,
                                           expectedGeneration: granted)
        #expect(await coordinator.generation == granted)
        try await coordinator.grantConsent(targetToken: raceTarget, allowsImages: false, expectedSelection: selection,
                                           expectedGeneration: granted)
        #expect(await coordinator.state.consent?.allowsImages == false)
    }
}

// MARK: - 2. Cleanup retries and running credential operations

@Suite("A cleanup retry never takes credentials a running operation still owns")
struct CleanupRetryOwnershipTests {
    @Test("A delayed cleanup retry cannot delete credentials from a completed sign-in")
    func staleCleanupAfterSignIn() async throws {
        let store = InMemorySecretStore()
        let id = ProviderConnection(kind: .chatGPTPlan, label: "Plan").id
        let plan = PlanSessionManager(store: store, transport: ScriptedTransport { _ throws(ProviderFailure) in
            throw .network(offline: true)
        }, disabled: [id])
        let registration = PlanRegistration(clientID: "test", subject: "test", email: nil, hostID: raceHostID)
        let tokens = PlanTokenSet(accessToken: SecretToken("new"), refreshToken: nil, idToken: nil,
                                  expiresAt: Date().addingTimeInterval(3600), scopes: Set(PlanConstants.scopes), savedAt: Date())
        try await plan.storeSignIn(registration, tokens: tokens, for: id)
        #expect(await plan.retryCleanup(id, includingRegistration: false))
        #expect(await plan.summary(for: id).isSignedIn)
    }

    @Test("A retry while a sign-out or removal waits for the coordinator leaves the tokens for revocation",
          arguments: [false, true])
    func retryDuringSuspendedCleanup(removing: Bool) async throws {
        let clock = RaceBlockingClock()
        let store = InMemorySecretStore()
        let revoked = OSAllocatedUnfairLock<[String]>(initialState: [])
        let transport = ScriptedTransport { request throws(ProviderFailure) in
            guard request.url == PlanConstants.revocationURL else { throw .network(offline: true) }
            revoked.withLock { $0.append(FakeAuthorizationServer.form(request.httpBody ?? Data())["token"] ?? "") }
            return HTTPFixtures.response(status: 200, body: Data())
        }
        let accounts = ProviderAccounts(preferences: racePreferences(), secrets: store, transport: transport, clock: clock,
                                        browser: { _ in false },
                                        callbackListener: { () throws(ProviderFailure) in throw .cancelled },
                                        jwks: StaticKeys(available: []))
        let plan = await accounts.addPlanConnection(label: "Plan")
        try storeRaceSession(store, connection: plan.id, expiresAt: Date().addingTimeInterval(3_600))

        // Hold the coordinator: its next clock read blocks the actor.
        clock.arm()
        let coordinator = accounts.coordinator
        let holder = Task.detached { _ = try? await coordinator.prepare(ProposalFixtures.draft(), targetToken: raceTarget) }
        #expect(await eventually { clock.isBlocking })

        let operation = Task.detached { () -> CredentialRemovalOutcome? in
            if removing { return await accounts.remove(plan.id) }
            return await accounts.signOut(plan.id)
        }
        // The durable marker is written before the operation waits for the coordinator.
        #expect(await eventually { await accounts.snapshot.pendingCredentialCleanup.contains(plan.id) })

        let remaining = await accounts.retryCredentialCleanup()
        #expect(try store.read(.planTokens(plan.id)) != nil, "the retry deleted tokens the operation must revoke")
        #expect(try store.read(.planRegistration(plan.id)) != nil)
        #expect(await accounts.snapshot.pendingCredentialCleanup.contains(plan.id), "the durable marker stays")
        #expect(!remaining.contains(plan.id), "a running operation is not a retryable failure")
        #expect(revoked.withLock { $0 }.isEmpty)

        clock.release()
        await holder.value
        let outcome = try #require(await operation.value)
        #expect(outcome.revocation == .confirmed)
        #expect(outcome.credentialsDeleted)
        #expect(revoked.withLock { $0 } == ["refresh-0"], "the refresh token was read and revoked")
        #expect(await accounts.snapshot.pendingCredentialCleanup.isEmpty)
        #expect(try store.read(.planTokens(plan.id)) == nil)
    }

    @Test("A retry queued while a sign-in stores its tokens neither deletes them nor clears the marker under it")
    func retryDuringSignInStore() async throws {
        let server = try FakeAuthorizationServer()
        let store = FailingSecretStore()
        let preferences = racePreferences()
        let now = server.now
        let listener = OSAllocatedUnfairLock<FakeCallbackListener?>(initialState: nil)
        let accounts = ProviderAccounts(
            preferences: preferences, secrets: store, transport: server.transport, clock: ManualProviderClock(), now: { now },
            browser: { url in
                let query = Dictionary((URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? [])
                    .map { ($0.name, $0.value ?? "") }, uniquingKeysWith: { first, _ in first })
                server.expectNonce(query["nonce"] ?? "")
                listener.withLock { $0 }?.deliver(["state": query["state"] ?? "", "code": "code-1",
                                                   "client_id": "oaiapp_synthetic_client"])
                return true
            },
            callbackListener: { () throws(ProviderFailure) -> any CallbackListening in
                let created = FakeCallbackListener()
                listener.withLock { $0 = created }
                return created
            },
            jwks: StaticKeys(available: [server.key.jwk]))
        let plan = await accounts.addPlanConnection(label: "Plan")
        try storeRaceSession(store, connection: plan.id, expiresAt: now.addingTimeInterval(3_600))
        store.failDeletes([.planTokens])
        #expect(await accounts.signOut(plan.id).credentialsDeleted == false)
        #expect(await accounts.snapshot.pendingCredentialCleanup == [plan.id])
        store.failDeletes([])

        // While the plan manager writes the new tokens, the user retries the cleanup.
        let retried = OSAllocatedUnfairLock(initialState: (started: false, finished: false))
        store.onWrite { key in
            guard key == .planTokens(plan.id), !retried.withLock({ $0.started }) else { return }
            retried.withLock { $0.started = true }
            let done = DispatchSemaphore(value: 0)
            Task.detached {
                _ = await accounts.retryCredentialCleanup()
                retried.withLock { $0.finished = true }
                done.signal()
            }
            // Gives a retry time to queue on the plan manager behind this write.
            _ = done.wait(timeout: .now() + 0.5)
        }
        let summary = try await accounts.signIn(plan.id)
        #expect(await eventually { retried.withLock { $0.finished } })

        #expect(summary.isSignedIn)
        #expect(try store.read(.planTokens(plan.id)) != nil, "the new session's tokens were deleted")
        #expect(await accounts.planSummary(plan.id).isSignedIn)
        #expect(await accounts.snapshot.pendingCredentialCleanup.isEmpty)
        #expect(preferences.load().pendingCredentialCleanup.isEmpty)
    }
}

// MARK: - 4. Deadline and approval expiry around slow lookups

/// Hands out a key only after `gate` opens, like a slow keychain or refresh.
private struct SlowTokenSource: BearerTokenSource {
    let gate: ProviderTestGate

    func bearerToken() async throws(ProviderFailure) -> SecretToken {
        await gate.wait()
        return SecretToken("sk-synthetic-ABCDEFGHIJKLMNOP0123456789")
    }
}

@Suite("The request deadline includes adapter and credential lookup")
struct LookupDeadlineTests {
    private func ready(_ coordinator: ProviderCoordinator) async throws -> PreparedProviderRequest {
        let connection = ProviderConnection(kind: .openAIAPIKey, label: "Key")
        await coordinator.select(connection, ModelSelection(connectionID: connection.id, modelID: ModelID("model-a")!,
                                                            capabilities: bothVerified))
        try await coordinator.grantConsent(targetToken: raceTarget, allowsImages: false)
        return try await coordinator.prepare(ProposalFixtures.draft(), targetToken: raceTarget)
    }

    @Test("A slow adapter lookup counts against the ten-second deadline; nothing is sent")
    func slowAdapterResolution() async throws {
        let clock = ManualProviderClock()
        let gate = ProviderTestGate()
        let provider = ScriptedProvider(steps: [.respond(ProposalFixtures.focusSearch)])
        let coordinator = ProviderCoordinator(clock: clock) { _ in
            await gate.wait()
            return provider
        }
        let prepared = try await ready(coordinator)
        let submission = Task { await coordinator.submit(prepared) }
        // The deadline is armed while the adapter is still being looked up.
        #expect(await eventually { gate.arrivals == 1 && clock.sleeperCount == 1 })
        clock.advance(by: .seconds(10))
        gate.open()
        let outcome = await submission.value
        #expect(outcome.result.failure == .timedOut)
        #expect(await provider.receivedBodies.isEmpty)
        #expect(await coordinator.state.inFlightRequestID == nil)
    }

    @Test("A credential lookup that ends after the approval expired sends nothing (31 s after preparation)")
    func approvalExpiresDuringCredentialLookup() async throws {
        let clock = ManualProviderClock()
        let gate = ProviderTestGate()
        let transport = ScriptedTransport { _ throws(ProviderFailure) in
            HTTPFixtures.completed(text: ProposalFixtures.focusSearch)
        }
        let adapter = OpenAIResponsesAdapter(transport: transport, tokens: SlowTokenSource(gate: gate))
        let coordinator = ProviderCoordinator(clock: clock, approvalWindow: .seconds(30)) { _ in adapter }
        let prepared = try await ready(coordinator)

        clock.advance(by: .seconds(25))
        let submission = Task { await coordinator.submit(prepared) }
        // Submitted inside the approval window; the deadline (35 s) is armed.
        #expect(await eventually { gate.arrivals == 1 && clock.sleeperCount == 1 })
        clock.advance(by: .seconds(6))
        gate.open()
        let outcome = await submission.value
        #expect(!gate.expired)
        #expect(outcome.result.failure == .superseded)
        #expect(transport.requests.isEmpty, "the expired approval was sent")
    }

    @Test("A credential lookup inside both windows still sends exactly once")
    func lookupInsideWindowsSends() async throws {
        let clock = ManualProviderClock()
        let gate = ProviderTestGate()
        let transport = ScriptedTransport { _ throws(ProviderFailure) in
            HTTPFixtures.completed(text: ProposalFixtures.focusSearch)
        }
        let adapter = OpenAIResponsesAdapter(transport: transport, tokens: SlowTokenSource(gate: gate))
        let coordinator = ProviderCoordinator(clock: clock, approvalWindow: .seconds(30)) { _ in adapter }
        let prepared = try await ready(coordinator)
        let submission = Task { await coordinator.submit(prepared) }
        #expect(await eventually { gate.arrivals == 1 && clock.sleeperCount == 1 })
        clock.advance(by: .seconds(9))
        gate.open()
        let outcome = await submission.value
        #expect(try outcome.result.get().action == .focus(elementID: "e1"))
        #expect(transport.requests.count == 1)
    }
}

// MARK: - 6. Contradictory content parts and usage after a rejection

@Suite("Content parts must agree with the completed answer; usage survives a rejection")
struct ContentPartAndUsageTests {
    private let text = ProposalFixtures.focusSearch
    private static var usage: [String: Any] { ["input_tokens": 120, "output_tokens": 30, "total_tokens": 150] }

    private func read(_ events: [[String: Any]], observer: ProviderTransferObserver? = nil) async
        -> Result<String, ProviderFailure> {
        do throws(ProviderFailure) {
            return .success(try await ResponsesStreamReader.proposalText(from: HTTPFixtures.sse(events), observer: observer))
        } catch {
            return .failure(error)
        }
    }

    private var completed: [String: Any] { HTTPFixtures.completedEvents(text: text).last! }

    private var completedWithUsage: [String: Any] {
        var event = completed
        var response = event["response"] as! [String: Any]
        response["usage"] = Self.usage
        event["response"] = response
        return event
    }

    private func part(_ type: String, _ part: [String: Any]) -> [String: Any] {
        ["type": type, "item_id": "msg_synthetic", "output_index": 0, "content_index": 0, "part": part]
    }

    private func itemDone(_ content: [[String: Any]]) -> [String: Any] {
        ["type": "response.output_item.done",
         "item": ["type": "message", "id": "msg_synthetic", "role": "assistant", "status": "completed", "content": content]]
    }

    @Test("A refusal content part before a valid completion is a refusal")
    func refusalPartBeforeCompletion() async {
        let refusal = part("response.content_part.done", ["type": "refusal", "refusal": "I can't help with that."])
        #expect(await read([refusal, completed]).failure == .refusal)
        let added = part("response.content_part.added", ["type": "refusal", "refusal": ""])
        #expect(await read([added, completed]).failure == .refusal)
    }

    @Test("Finished output text parts must match the completed text; matching parts are accepted")
    func outputTextParts() async {
        let added = part("response.content_part.added", ["type": "output_text", "text": ""])
        let done = part("response.content_part.done", ["type": "output_text", "text": text])
        #expect(await read([added, done, completed]) == .success(text))
        let other = part("response.content_part.done",
                         ["type": "output_text", "text": ProposalFixtures.json(kind: "highlight", element: "e2")])
        #expect(await read([other, completed]).failure == .invalidResponse(.unexpectedShape))
        #expect(await read([done, done, completed]).failure == .invalidResponse(.multipleOutputs))
        #expect(await read([part("response.content_part.done", ["type": "output_image"]), completed]).failure
            == .invalidResponse(.unexpectedShape))
    }

    @Test("Usage from the terminal event after a refusal or rejection in a finished item is reported")
    func usageAfterRejection() async {
        let duplicate = ProviderTransferObserver(clock: ManualProviderClock())
        let done: [String: Any] = ["type": "response.output_text.done", "text": text]
        #expect(await read([done, done, completedWithUsage], observer: duplicate).failure == .invalidResponse(.multipleOutputs))
        #expect(duplicate.marks.usage?.totalTokens == 150)

        let refused = ProviderTransferObserver(clock: ManualProviderClock())
        #expect(await read([itemDone([["type": "refusal", "refusal": "no"]]), completedWithUsage], observer: refused).failure
            == .refusal)
        #expect(refused.marks.usage == ProviderTokenUsage(inputTokens: 120, outputTokens: 30, totalTokens: 150))

        let tool = ProviderTransferObserver(clock: ManualProviderClock())
        let call: [String: Any] = ["type": "response.output_item.done",
                                   "item": ["type": "function_call", "name": "click", "arguments": "{}"]]
        #expect(await read([call, completedWithUsage], observer: tool).failure == .invalidResponse(.toolCall))
        #expect(tool.marks.usage?.totalTokens == 150)

        let failed = ProviderTransferObserver(clock: ManualProviderClock())
        let failure: [String: Any] = ["type": "response.failed",
                                      "response": ["status": "failed", "usage": Self.usage, "error": ["code": "server_error"]]]
        #expect(await read([itemDone([["type": "refusal", "refusal": "no"]]), failure], observer: failed).failure == .refusal,
                "the first rejection decides the outcome")
        #expect(failed.marks.usage?.inputTokens == 120)

        // Without a terminal event the rejection is still the outcome.
        #expect(await read([itemDone([["type": "refusal", "refusal": "no"]])]).failure == .refusal)
    }

    @Test("Waiting for usage after a rejection is bounded by an event count, even if the stream never ends")
    func drainIsBounded() async {
        var text = ""
        func add(_ event: [String: Any]) {
            let data = String(data: try! JSONSerialization.data(withJSONObject: event), encoding: .utf8)!
            text += "event: \(event["type"] as! String)\ndata: \(data)\n\n"
        }
        add(itemDone([["type": "refusal", "refusal": "no"]]))
        for _ in 0..<ResponsesStreamReader.drainEventLimit { add(["type": "response.in_progress"]) }
        add(completedWithUsage)
        let bytes = Data(text.utf8)
        // The body never finishes: the reader must stop on its own.
        let held = OSAllocatedUnfairLock<AsyncThrowingStream<Data, Error>.Continuation?>(initialState: nil)
        let body = AsyncThrowingStream<Data, Error> { continuation in
            continuation.yield(bytes)
            held.withLock { $0 = continuation }
        }
        let observer = ProviderTransferObserver(clock: ManualProviderClock())
        let response = ProviderHTTPResponse(status: 200, headers: ["content-type": "text/event-stream"], body: body)
        let result: ProviderFailure?
        do throws(ProviderFailure) {
            _ = try await ResponsesStreamReader.proposalText(from: response, observer: observer)
            result = nil
        } catch {
            result = error
        }
        #expect(result == .refusal)
        #expect(observer.marks.usage == nil, "usage after the bound is not read")
        held.withLock { $0?.finish() }
    }
}

// MARK: - 7. A cancelled sign-in opens no browser

@Suite("A sign-in cancelled before the browser opens never opens it")
struct CancelledSignInTests {
    private func accounts(opened: OSAllocatedUnfairLock<Int>, listener: @escaping CallbackListenerFactory) -> ProviderAccounts {
        ProviderAccounts(preferences: racePreferences(), secrets: InMemorySecretStore(), transport: ScriptedTransport.refusingAll(),
                         clock: ManualProviderClock(), browser: { _ in opened.withLock { $0 += 1 }; return true },
                         callbackListener: listener, jwks: StaticKeys(available: []))
    }

    @Test("Cancelled before the sign-in starts")
    func cancelledBeforeStart() async throws {
        let opened = OSAllocatedUnfairLock(initialState: 0)
        let accounts = accounts(opened: opened, listener: { () throws(ProviderFailure) -> any CallbackListening in
            FakeCallbackListener()
        })
        let plan = await accounts.addPlanConnection(label: "Plan")
        let start = ProviderTestGate()
        let signIn = Task {
            await start.wait()
            return await raceFailure { () throws(ProviderFailure) in try await accounts.signIn(plan.id) }
        }
        #expect(await eventually { start.arrivals == 1 })
        signIn.cancel()
        start.open()
        #expect(await signIn.value == .cancelled)
        #expect(opened.withLock { $0 } == 0)
    }

    @Test("Cancelled while the callback listener starts")
    func cancelledWhileListening() async throws {
        let opened = OSAllocatedUnfairLock(initialState: 0)
        let listenerGate = ProviderTestGate()
        let accounts = accounts(opened: opened, listener: { () throws(ProviderFailure) -> any CallbackListening in
            await listenerGate.wait()
            return FakeCallbackListener()
        })
        let plan = await accounts.addPlanConnection(label: "Plan")
        let signIn = Task { await raceFailure { () throws(ProviderFailure) in try await accounts.signIn(plan.id) } }
        #expect(await eventually { listenerGate.arrivals == 1 })
        signIn.cancel()
        listenerGate.open()
        #expect(await signIn.value == .cancelled)
        #expect(!listenerGate.expired)
        #expect(opened.withLock { $0 } == 0)
    }
}

// MARK: - Plan refresh of a previous session

@Suite("A new session never waits for the previous session's refresh")
struct StaleRefreshAfterSignInTests {
    @Test("After a sign-in, a new token source gets the new token at once while the old refresh still runs")
    func newSessionDoesNotJoinStaleRefresh() async throws {
        let server = try FakeAuthorizationServer()
        let gate = ProviderTestGate()
        let auth = server.transport
        let transport = ScriptedTransport { request throws(ProviderFailure) in
            if FakeAuthorizationServer.form(request.httpBody ?? Data())["grant_type"] == "refresh_token" { await gate.wait() }
            return try await auth.send(request)
        }
        let store = InMemorySecretStore()
        let connection = ConnectionID()
        try storeRaceSession(store, connection: connection, expiresAt: server.now.addingTimeInterval(3_600))
        let late = server.now.addingTimeInterval(3_590)
        let manager = PlanSessionManager(store: store, transport: transport, clock: ManualProviderClock(), now: { late })

        let stale = Task { await raceFailure { () throws(ProviderFailure) in
            try await manager.tokenSource(for: connection).bearerToken()
        } }
        #expect(await eventually { gate.arrivals == 1 })
        let fresh = PlanTokenSet(accessToken: SecretToken("fresh-token"), refreshToken: SecretToken("refresh-new"),
                                 idToken: nil, expiresAt: server.now.addingTimeInterval(7_200),
                                 scopes: Set(PlanConstants.scopes), savedAt: server.now)
        try await manager.storeSignIn(PlanRegistration(clientID: "oaiapp_synthetic_client", subject: "user-synthetic-1",
                                                       email: nil, hostID: raceHostID), tokens: fresh, for: connection)

        // The refresh of the previous session is still held at the gate.
        let current = Task { () -> Result<String, ProviderFailure> in
            do throws(ProviderFailure) {
                return .success(try await manager.tokenSource(for: connection).bearerToken().value)
            } catch {
                return .failure(error)
            }
        }
        let value = await current.value
        #expect(!gate.expired, "the new caller waited for the previous session's refresh")
        #expect(value == .success("fresh-token"))

        gate.open()
        #expect(await stale.value == .cancelled)
        #expect(try await manager.tokenSource(for: connection).bearerToken().value == "fresh-token")
    }
}

// MARK: - Consent grants and capability downgrades

@Suite("Every grant starts a generation; a lost capability withdraws its grant for good")
struct ConsentGenerationTests {
    private func setUp() async -> (ProviderCoordinator, ProviderConnection, ModelSelection) {
        let connection = ProviderConnection(kind: .scripted, label: "Test")
        let selection = ModelSelection(connectionID: connection.id, modelID: ModelID("model-a")!, capabilities: bothVerified)
        let coordinator = ProviderCoordinator(clock: ManualProviderClock()) { _ in ScriptedProvider(steps: []) }
        await coordinator.select(connection, selection)
        return (coordinator, connection, selection)
    }

    @Test("The first grant advances the generation, so a second offer shown with it is stale")
    func firstGrantRejectsEarlierOffer() async throws {
        let (coordinator, _, selection) = await setUp()
        // Two offers read at the same generation, for example a text-only and an image prompt.
        let offered = await coordinator.generation
        try await coordinator.grantConsent(targetToken: raceTarget, allowsImages: false, expectedSelection: selection,
                                           expectedGeneration: offered)
        let granted = await coordinator.state
        #expect(granted.generation > offered)
        #expect(granted.consent?.allowsImages == false)
        await #expect(throws: ProviderFailure.superseded) {
            try await coordinator.grantConsent(targetToken: raceTarget, allowsImages: true, expectedSelection: selection,
                                               expectedGeneration: offered)
        }
        #expect(await coordinator.state == granted, "the stale offer changed nothing")
        // The same terms again change nothing at all.
        try await coordinator.grantConsent(targetToken: raceTarget, allowsImages: false)
        #expect(await coordinator.state == granted)
    }

    @Test("An image downgrade withdraws the image grant, keeps text, and a restore brings neither images nor an old offer back")
    func imageDowngradeIsPermanent() async throws {
        let (coordinator, connection, selection) = await setUp()
        try await coordinator.grantConsent(targetToken: raceTarget, allowsImages: true)
        let imageGrant = try #require(await coordinator.state.consent)
        let offered = await coordinator.generation
        let image = try await coordinator.prepare(ProposalFixtures.draft(image: ProposalFixtures.syntheticImage),
                                                  targetToken: raceTarget)

        var textOnly = selection
        textOnly.capabilities.imageInput = .unverified
        let downgraded = await coordinator.select(connection, textOnly)
        #expect(downgraded > offered)
        let consent = try #require(await coordinator.state.consent, "text consent is kept")
        #expect(!consent.allowsImages && consent.targetToken == raceTarget && consent != imageGrant)
        #expect(await coordinator.state.pendingRequestID == nil)
        #expect(await coordinator.submit(image, approval: image.approve()).result.failure == .superseded)

        // Text keeps working under the kept consent.
        _ = try await coordinator.prepare(ProposalFixtures.draft(), targetToken: raceTarget)

        // Restoring the capability restores nothing.
        await coordinator.select(connection, selection)
        #expect(await coordinator.state.consent?.allowsImages == false)
        await #expect(throws: ProviderFailure.imageNotApproved) {
            try await coordinator.prepare(ProposalFixtures.draft(image: ProposalFixtures.syntheticImage), targetToken: raceTarget)
        }
        // An image offer read before the downgrade cannot grant again either.
        await #expect(throws: ProviderFailure.superseded) {
            try await coordinator.grantConsent(targetToken: raceTarget, allowsImages: true, expectedSelection: selection,
                                               expectedGeneration: offered)
        }
        #expect(await coordinator.state.consent?.allowsImages == false)
    }

    @Test("A structured-proposal downgrade clears consent and starts a generation; a restore resurrects nothing")
    func textDowngradeClearsConsent() async throws {
        let (coordinator, connection, selection) = await setUp()
        try await coordinator.grantConsent(targetToken: raceTarget, allowsImages: false)
        let offered = await coordinator.generation
        _ = try await coordinator.prepare(ProposalFixtures.draft(), targetToken: raceTarget)

        var unverified = selection
        unverified.capabilities.structuredProposals = .unsupported
        #expect(await coordinator.select(connection, unverified) > offered)
        #expect(await coordinator.state.consent == nil)
        #expect(await coordinator.state.pendingRequestID == nil)

        await coordinator.select(connection, selection)
        #expect(await coordinator.state.consent == nil, "consent is not restored with the capability")
        await #expect(throws: ProviderFailure.consentRequired) {
            try await coordinator.prepare(ProposalFixtures.draft(), targetToken: raceTarget)
        }
        await #expect(throws: ProviderFailure.superseded) {
            try await coordinator.grantConsent(targetToken: raceTarget, allowsImages: false, expectedSelection: selection,
                                               expectedGeneration: offered)
        }
        #expect(await coordinator.state.consent == nil)
    }

    @Test("Images are granted only for a verified image capability, by either grant call")
    func imageGrantNeedsVerifiedImages() async throws {
        let (coordinator, connection, selection) = await setUp()
        var textOnly = selection
        textOnly.capabilities.imageInput = .unverified
        await coordinator.select(connection, textOnly)
        let before = await coordinator.state
        await #expect(throws: ProviderFailure.unsupportedCapability(.imageInput)) {
            try await coordinator.grantConsent(targetToken: raceTarget, allowsImages: true)
        }
        #expect(await coordinator.state == before)
        await #expect(throws: ProviderFailure.superseded) {
            try await coordinator.grantConsent(targetToken: raceTarget, allowsImages: true, expectedSelection: textOnly,
                                               expectedGeneration: before.generation)
        }
        #expect(await coordinator.state == before)
    }
}

// MARK: - Storing a sign-in

private func tokenResult(_ manager: PlanSessionManager, _ connection: ConnectionID) async -> Result<String, ProviderFailure> {
    do throws(ProviderFailure) {
        return .success(try await manager.accessToken(for: connection).value)
    } catch {
        return .failure(error)
    }
}

@Suite("A sign-in changes stored state only when its write succeeds")
struct SignInStoreTests {
    @Test("A failed write keeps the running refresh tracked: the stored refresh token is sent once")
    func failedWriteKeepsRefresh() async throws {
        let server = try FakeAuthorizationServer()
        let gate = ProviderTestGate()
        defer { gate.open() }
        let auth = server.transport
        let transport = ScriptedTransport { request throws(ProviderFailure) in
            if FakeAuthorizationServer.form(request.httpBody ?? Data())["grant_type"] == "refresh_token" { await gate.wait() }
            return try await auth.send(request)
        }
        let store = FailingSecretStore()
        let connection = ConnectionID()
        try storeRaceSession(store, connection: connection, expiresAt: server.now.addingTimeInterval(3_600))
        let late = server.now.addingTimeInterval(3_590)
        let manager = PlanSessionManager(store: store, transport: transport, clock: ManualProviderClock(), now: { late })

        let first = Task { await tokenResult(manager, connection) }
        #expect(await eventually { gate.arrivals == 1 })
        let generation = manager.generation(connection)
        store.failWrites([.planTokens])
        let fresh = PlanTokenSet(accessToken: SecretToken("fresh-token"), refreshToken: SecretToken("refresh-new"),
                                 idToken: nil, expiresAt: server.now.addingTimeInterval(7_200),
                                 scopes: Set(PlanConstants.scopes), savedAt: server.now)
        await #expect(throws: ProviderFailure.credentialStorage) {
            try await manager.storeSignIn(PlanRegistration(clientID: "oaiapp_synthetic_client", subject: "user-synthetic-1",
                                                           email: nil, hostID: raceHostID), tokens: fresh, for: connection)
        }
        store.failWrites([])
        #expect(manager.generation(connection) == generation, "a failed write changes nothing")

        // A caller after the failed write joins the running refresh instead of starting another one.
        let second = Task { await tokenResult(manager, connection) }
        for _ in 0..<20 {
            await Task.yield()
            try? await Task.sleep(nanoseconds: 1_000_000)
        }
        #expect(gate.arrivals == 1, "the same refresh token was sent twice")
        gate.open()
        #expect(await first.value == .success("synthetic-access-1"))
        #expect(await second.value == .success("synthetic-access-1"))
        #expect(server.refreshCount == 1)
        #expect(!gate.expired)
    }

    @Test("A sign-in cancelled right before the store writes nothing")
    func cancelledStoreWritesNothing() async throws {
        let store = InMemorySecretStore()
        let connection = ConnectionID()
        let manager = PlanSessionManager(store: store, transport: ScriptedTransport.refusingAll(), clock: ManualProviderClock())
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let tokens = PlanTokenSet(accessToken: SecretToken("a"), refreshToken: SecretToken("r"), idToken: nil,
                                  expiresAt: now.addingTimeInterval(3_600), scopes: Set(PlanConstants.scopes), savedAt: now)
        let registration = PlanRegistration(clientID: "oaiapp_synthetic_client", subject: "user-synthetic-1", email: nil,
                                            hostID: raceHostID)
        let generation = manager.generation(connection)
        let outcome = Task { () -> ProviderFailure? in
            withUnsafeCurrentTask { $0?.cancel() }
            return await raceFailure { () throws(ProviderFailure) in
                try await manager.storeSignIn(registration, tokens: tokens, for: connection)
            }
        }
        #expect(await outcome.value == .cancelled)
        #expect(store.accounts.isEmpty)
        #expect(manager.generation(connection) == generation)
    }
}

private enum InvalidTokenReply: CaseIterable, Sendable {
    case malformed, badRequest, forbidden, oversized

    var response: ProviderHTTPResponse {
        switch self {
        case .malformed: HTTPFixtures.json([:])
        case .badRequest: HTTPFixtures.json([:], status: 400)
        case .forbidden: HTTPFixtures.json([:], status: 403)
        case .oversized: HTTPFixtures.json(["padding": String(repeating: "x", count: 300_000)])
        }
    }
}

@Test("Invalid token responses never change a verified model", arguments: InvalidTokenReply.allCases)
private func malformedRefreshPreservesVerification(reply: InvalidTokenReply) async throws {
    let store = InMemorySecretStore()
    let transport = ScriptedTransport { request throws(ProviderFailure) in
        if request.url?.lastPathComponent == "token" { return reply.response }
        return HTTPFixtures.completed(text: ProposalFixtures.focusSearch)
    }
    let accounts = ProviderAccounts(preferences: racePreferences(), secrets: store, transport: transport)
    let plan = await accounts.addPlanConnection(label: "Plan")
    let model = try #require(ModelID("verified-model"))
    try storeRaceSession(store, connection: plan.id, expiresAt: Date().addingTimeInterval(3600))
    let verified = try await accounts.verify(plan.id, model: model, includeImage: false)
    #expect(verified.structuredProposals.isVerified)
    try storeRaceSession(store, connection: plan.id, expiresAt: .distantPast)
    await #expect(throws: ProviderFailure.invalidRefreshResponse) {
        try await accounts.verify(plan.id, model: model, includeImage: false)
    }
    #expect(transport.requests.map { $0.url?.lastPathComponent } == ["responses", "token"])
    #expect(await accounts.select(plan.id, model: model)?.capabilities == verified)
}
