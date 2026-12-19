import AppKit
import SwiftUI
import Testing
@testable import SwoopKit

@MainActor
@Suite("Connection view layout", .serialized)
struct ConnectionLayoutTests {
    /// Exercise SwiftUI layout with synthetic data without displaying a window or saving images.
    private func render<V: View>(_ view: V, _ name: String, size: NSSize, dark: Bool = false) async {
        _ = NSApplication.shared
        let host = NSHostingView(rootView: view.environment(\.colorScheme, dark ? .dark : .light))
        host.frame = NSRect(origin: .zero, size: size)
        host.layoutSubtreeIfNeeded()
        let fitting = host.fittingSize
        #expect(fitting.width.isFinite && fitting.width > 0, "Invalid width for \(name)")
        #expect(fitting.height.isFinite && fitting.height > 0, "Invalid height for \(name)")
    }

    @Test func pickerTracksConnectionsAfterFirstLayout() async throws {
        _ = NSApplication.shared
        let stored = StoredState()
        let id = stored.addAPIKey(models: [gptModel], select: true)
        let harness = Harness(remote: true, stored: stored)
        let host = NSHostingView(rootView: ConnectionPickerView(controller: harness.connections))
        host.frame = NSRect(x: 0, y: 0, width: 420, height: 90)
        func pickerVisible() -> Bool {
            host.layoutSubtreeIfNeeded()
            return host.fittingSize.height > 0
        }

        #expect(!pickerVisible())
        await harness.connections.start()
        #expect(await eventually { pickerVisible() })
        await harness.connections.remove(id)
        #expect(await eventually { !pickerVisible() })
        await harness.connections.addScriptedConnection()
        #expect(await eventually { pickerVisible() })
        #expect(harness.transport.requests == 0)
    }

    @Test func choosingNoneEndsConsentAndCancelsTheTransfer() async throws {
        let harness = Harness(steps: [.hang])
        let id = await harness.readyScripted()
        let picker = harness.connections.modelPickerSelection(for: id)
        #expect(picker.wrappedValue == scriptedModel)
        harness.invalidations.removeAll()
        let transfer = try await harness.startTransfer()
        defer { transfer.cancel() }
        try #require(await eventually { await harness.scripted.receivedBodies.count == 3 })

        picker.wrappedValue = nil
        try #require(await eventually { harness.invalidations.map(\.reason) == [.selectionCleared] })
        #expect(harness.invalidations.first?.connectionID == id)
        #expect(picker.wrappedValue == nil)
        #expect(harness.preferences.load().selection == nil)
        let state = await harness.coordinator.state
        #expect(state.selection == nil)
        #expect(state.consent == nil)
        #expect(state.inFlightRequestID == nil)
        switch await transfer.value.result {
        case .failure(.cancelled), .failure(.superseded): break
        default: Issue.record("Clearing the model did not cancel the transfer")
        }
    }

    @Test func inactivePickerCannotClearAnotherConnection() async throws {
        let stored = StoredState()
        let first = stored.addAPIKey(models: [gptModel], select: true)
        let second = stored.addAPIKey(models: [gptOther], select: false)
        let harness = Harness(stored: stored)
        await harness.connections.start()
        let previous = try #require(harness.connections.activeSelection)
        let picker = harness.connections.modelPickerSelection(for: first)
        await harness.connections.select(second, model: gptOther)
        harness.invalidations.removeAll()

        picker.wrappedValue = nil
        await harness.connections.clearSelection(ifMatching: previous)
        #expect(await harness.accounts.clearSelection(ifMatching: previous) == false)
        #expect(harness.connections.activeSelection?.connectionID == second)
        #expect(harness.preferences.load().selection?.connectionID == second)
        #expect(await harness.coordinator.state.selection?.connectionID == second)
        #expect(harness.invalidations.isEmpty)
    }

    @Test func settingsAndPicker() async throws {
        let harness = Harness(steps: [.respond(focusSearch)])
        let scripted = await harness.readyScripted()
        _ = try await harness.connections.addAPIKeyConnection(label: "Personal API key", apiKey: apiKey).get()
        await harness.connections.addPlanConnectionAndSignIn()
        _ = await eventually { harness.connections.activities.isEmpty }
        await harness.connections.loadModels(scripted)
        for dark in [false, true] {
            await render(ConnectionSettingsView(controller: harness.connections), "settings", size: NSSize(width: 520, height: 1500), dark: dark)
            await render(ConnectionPickerView(controller: harness.connections).padding(), "picker", size: NSSize(width: 420, height: 90), dark: dark)
        }
        await render(ConnectionVerifySheet(connection: ProviderConnection(kind: .openAIAPIKey, label: "Personal API key"),
                                           model: ModelID("gpt-test")!, imageAlreadyVerified: false, numberedAlreadyVerified: false,
                                           storedMode: .nativeSchema) { _, _, _ in },
                     "verify", size: NSSize(width: 460, height: 680))
        await render(APIKeySheet(mode: .add) { _, _ in .success(()) }, "apikey", size: NSSize(width: 440, height: 300))
    }

    @Test func localOnlyWithAStoredRemoteChoice() async {
        let stored = StoredState()
        _ = stored.addAPIKey(models: [gptModel], select: true)
        _ = stored.addSignedInPlan()
        let harness = Harness(remote: false, stored: stored)
        await harness.connections.start()
        await harness.connections.addScriptedConnection()
        for dark in [false, true] {
            await render(ConnectionSettingsView(controller: harness.connections), "settings-local", size: NSSize(width: 520, height: 1500), dark: dark)
            await render(ConnectionPickerView(controller: harness.connections).padding(), "picker-local", size: NSSize(width: 420, height: 90), dark: dark)
        }
        #expect(harness.transport.requests == 0)
    }
}
