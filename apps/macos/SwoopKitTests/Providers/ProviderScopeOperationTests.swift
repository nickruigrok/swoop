import Foundation
import os
import Testing
@testable import SwoopKit

// Targeted tests for the coordinator's conditional scope operations
// (`endScope(ifActive:deselect:)`, `relabel(_:)`, `discardPrepared(_:)`), the
// snapshot's running-cleanup set and the stuck-credential generation check.
// Synthetic only: no network, no keychain, no browser.

private let scopeTarget = "session-1/window-12"
private let scopeCapabilities = ModelCapabilities(structuredProposals: .verified(on: Date(timeIntervalSince1970: 0)),
                                                  imageInput: .verified(on: Date(timeIntervalSince1970: 0)))

private func scopeSelection(_ connection: ProviderConnection, _ model: String = "model-a") -> ModelSelection {
    ModelSelection(connectionID: connection.id, modelID: ModelID(model)!, capabilities: scopeCapabilities)
}

@Suite("Conditional coordinator scope operations")
struct ConditionalScopeTests {
    @Test("An earlier image grant cannot undo a text-only choice on the same capable model")
    func staleImageConsent() async throws {
        let connection = ProviderConnection(kind: .scripted, label: "Test")
        let selection = scopeSelection(connection)
        let coordinator = ProviderCoordinator(clock: ManualProviderClock()) { _ in ScriptedProvider(steps: []) }
        await coordinator.select(connection, selection)
        try await coordinator.grantConsent(targetToken: scopeTarget, allowsImages: true)
        let earlier = await coordinator.generation
        try await coordinator.grantConsent(targetToken: scopeTarget, allowsImages: false)
        _ = try await coordinator.prepare(ProposalFixtures.draft(), targetToken: scopeTarget)
        let before = await coordinator.state
        await #expect(throws: ProviderFailure.superseded) {
            try await coordinator.grantConsent(targetToken: scopeTarget, allowsImages: true,
                                               expectedSelection: selection, expectedGeneration: earlier)
        }
        #expect(await coordinator.state == before)
        #expect(before.consent?.allowsImages == false)
    }

    @Test("Ending A's scope after B was selected changes nothing; ending the active one ends only it")
    func endScopeIfActive() async throws {
        let a = ProviderConnection(kind: .scripted, label: "A")
        let b = ProviderConnection(kind: .scripted, label: "B")
        let coordinator = ProviderCoordinator(clock: ManualProviderClock()) { _ in ScriptedProvider(steps: []) }
        await coordinator.select(b, scopeSelection(b))
        try await coordinator.grantConsent(targetToken: scopeTarget, allowsImages: false)
        let prepared = try await coordinator.prepare(ProposalFixtures.draft(), targetToken: scopeTarget)
        let before = await coordinator.state

        #expect(await coordinator.endScope(ifActive: a.id, deselect: true) == nil)
        #expect(await coordinator.endScope(ifActive: a.id, deselect: false) == nil)
        #expect(await coordinator.state == before, "B keeps its selection, consent, work and generation")
        #expect(await coordinator.state.pendingRequestID == prepared.request.id)

        let ended = try #require(await coordinator.endScope(ifActive: b.id, deselect: false))
        #expect(ended > before.generation)
        let endedState = await coordinator.state
        #expect(endedState.connection?.id == b.id && endedState.consent == nil)
        let deselected = try #require(await coordinator.endScope(ifActive: b.id, deselect: true))
        #expect(deselected > ended)
        let deselectedState = await coordinator.state
        #expect(deselectedState.connection == nil && deselectedState.selection == nil)
    }

    @Test("Relabel updates only the held connection and never selects one")
    func relabel() async throws {
        let a = ProviderConnection(kind: .scripted, label: "A")
        let coordinator = ProviderCoordinator(clock: ManualProviderClock()) { _ in ScriptedProvider(steps: []) }
        var renamed = a
        renamed.label = "Renamed"
        await coordinator.relabel(renamed)
        #expect(await coordinator.state.connection == nil, "nothing held: nothing selected")

        await coordinator.select(a, scopeSelection(a))
        try await coordinator.grantConsent(targetToken: scopeTarget, allowsImages: false)
        let prepared = try await coordinator.prepare(ProposalFixtures.draft(), targetToken: scopeTarget)
        let before = await coordinator.state
        await coordinator.relabel(renamed)
        let after = await coordinator.state
        #expect(after.connection?.label == "Renamed")
        #expect(after.generation == before.generation && after.consent == before.consent)
        #expect(after.pendingRequestID == prepared.request.id)

        await coordinator.relabel(ProviderConnection(kind: .scripted, label: "Other"))
        await coordinator.relabel(ProviderConnection(id: a.id, kind: .openAIAPIKey, label: "Other kind"))
        #expect(await coordinator.state.connection?.label == "Renamed")
    }

    @Test("discardPrepared drops only the exact current prepared payload and keeps the generation")
    func discardPrepared() async throws {
        let a = ProviderConnection(kind: .scripted, label: "A")
        let provider = ScriptedProvider(steps: [.respond(ProposalFixtures.focusSearch)])
        let coordinator = ProviderCoordinator(clock: ManualProviderClock()) { _ in provider }
        await coordinator.select(a, scopeSelection(a))
        try await coordinator.grantConsent(targetToken: scopeTarget, allowsImages: false)

        // The exact current payload is dropped; nothing else changes.
        let refused = try await coordinator.prepare(ProposalFixtures.draft(), targetToken: scopeTarget)
        let before = await coordinator.state
        await coordinator.discardPrepared(refused)
        let after = await coordinator.state
        #expect(after.pendingRequestID == nil)
        #expect(after.generation == before.generation && after.consent == before.consent)
        #expect(await coordinator.submit(refused).result.failure == .superseded)

        // An older payload never drops a newer one, in the same or a later generation.
        let older = try await coordinator.prepare(ProposalFixtures.draft(), targetToken: scopeTarget)
        let newer = try await coordinator.prepare(ProposalFixtures.draft(), targetToken: scopeTarget)
        await coordinator.discardPrepared(older)
        #expect(await coordinator.state.pendingRequestID == newer.request.id)
        await coordinator.cancelActiveWork()
        let afterCancel = try await coordinator.prepare(ProposalFixtures.draft(), targetToken: scopeTarget)
        await coordinator.discardPrepared(newer)
        #expect(await coordinator.state.pendingRequestID == afterCancel.request.id)

        // A payload already submitted is not pending; discarding it leaves the transfer alone.
        let outcome = await coordinator.submit(afterCancel)
        #expect(try outcome.result.get().action == .focus(elementID: "e1"))
        await coordinator.discardPrepared(afterCancel)
        #expect(await coordinator.generation == afterCancel.request.generation)
        #expect(await provider.receivedBodies == [afterCancel.body])
    }
}

@Suite("Cleanup state and stuck credentials")
struct CleanupStateTests {
    @Test("A running sign-out's marker is reported as in progress, not as a failure")
    func inProgressMarker() async throws {
        let clock = RaceBlockingClock()
        let store = InMemorySecretStore()
        let transport = ScriptedTransport { request throws(ProviderFailure) in
            guard request.url == PlanConstants.revocationURL else { throw .network(offline: true) }
            return HTTPFixtures.response(status: 200, body: Data())
        }
        let accounts = ProviderAccounts(preferences: InMemoryPreferences(), secrets: store, transport: transport, clock: clock,
                                        browser: { _ in false },
                                        callbackListener: { () throws(ProviderFailure) in throw .cancelled },
                                        jwks: StaticKeys(available: []))
        let plan = await accounts.addPlanConnection(label: "Plan")
        clock.arm()
        let coordinator = accounts.coordinator
        let holder = Task.detached { _ = try? await coordinator.prepare(ProposalFixtures.draft(), targetToken: scopeTarget) }
        #expect(await eventually { clock.isBlocking })
        let signOut = Task.detached { await accounts.signOut(plan.id) }
        #expect(await eventually { await accounts.snapshot.pendingCredentialCleanup.contains(plan.id) })
        #expect(await accounts.snapshot.credentialCleanupInProgress == [plan.id])
        #expect(await accounts.retryCredentialCleanup().isEmpty)
        clock.release()
        await holder.value
        #expect(await signOut.value.credentialsDeleted)
        let snapshot = await accounts.snapshot
        #expect(snapshot.pendingCredentialCleanup.isEmpty && snapshot.credentialCleanupInProgress.isEmpty)
    }

    @Test("Stuck credentials of an earlier plan session do not block the current one")
    func stuckCredentialsOfEarlierSession() async throws {
        let store = InMemorySecretStore()
        let accounts = ProviderAccounts(preferences: InMemoryPreferences(), secrets: store,
                                        transport: ScriptedTransport { _ throws(ProviderFailure) in
                                            HTTPFixtures.response(status: 200, body: Data())
                                        },
                                        clock: ManualProviderClock(), browser: { _ in false },
                                        callbackListener: { () throws(ProviderFailure) in throw .cancelled },
                                        jwks: StaticKeys(available: []))
        let plan = await accounts.addPlanConnection(label: "Plan")
        // A sign-out (as a sign-in would) starts a new plan session.
        #expect(await accounts.signOut(plan.id).credentialsDeleted)
        await accounts.recordStuckCredentials(plan.id, generation: 0)
        #expect(await accounts.snapshot.pendingCredentialCleanup.isEmpty, "a late report of the earlier session")
        await accounts.recordStuckCredentials(plan.id, generation: 1)
        #expect(await accounts.snapshot.pendingCredentialCleanup == [plan.id], "a report of the current session")
    }
}
