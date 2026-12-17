import Foundation
import os
import Testing
@testable import SwoopKit

// The app's production connection composition, offline: in-memory
// preferences and secrets and a transport that refuses everything. Covers the
// Debug offline demonstration (capability checks in any order, repeated, and
// a harmless answer to ordinary requests, keeping nothing) and Release, where
// a restored scripted connection must deliver nothing.

private final class DemoPreferences: ProviderPreferencesStore {
    private let stored: OSAllocatedUnfairLock<ProviderPreferences>
    init(_ preferences: ProviderPreferences = ProviderPreferences()) { stored = OSAllocatedUnfairLock(initialState: preferences) }
    func load() -> ProviderPreferences { stored.withLock { $0 } }
    func save(_ preferences: ProviderPreferences) { stored.withLock { $0 = preferences } }
}

/// Counts every access; holds nothing.
private final class DemoSecrets: SecretStore {
    private let count = OSAllocatedUnfairLock(initialState: 0)
    var accesses: Int { count.withLock { $0 } }
    func read(_ key: SecretKey) throws(SecretStoreError) -> Data? { count.withLock { $0 += 1 }; return nil }
    func write(_ data: Data, for key: SecretKey) throws(SecretStoreError) { count.withLock { $0 += 1 } }
    func delete(_ key: SecretKey) throws(SecretStoreError) { count.withLock { $0 += 1 } }
}

/// Fails every request as offline and counts attempts.
private final class RefusingTransport: ProviderHTTPTransport {
    private let count = OSAllocatedUnfairLock(initialState: 0)
    var attempts: Int { count.withLock { $0 } }
    func send(_ request: URLRequest) async throws(ProviderFailure) -> ProviderHTTPResponse {
        count.withLock { $0 += 1 }
        throw .network(offline: true)
    }
}

private let demoModel = ScriptedProvider.defaultModels[0].id
private let target = "session-demo/window-1"

private func demoDraft(_ instruction: String = "show me the search field", image: ApprovedImage? = nil) -> ProviderRequestDraft {
    ProviderRequestDraft(instruction: instruction,
                         elements: [ProposalElement(id: "e1", role: "searchField", label: "Search", actions: [.highlight, .focus])],
                         image: image)
}

private func demoImage() -> ApprovedImage {
    ApprovedImage(data: ModelVerification.solidPNG(red: 0.2, green: 0.3, blue: 0.9, size: 8)!, format: .png,
                  pixelWidth: 8, pixelHeight: 8)
}

/// A proposal body as the coordinator builds it.
private func normalBody(_ draft: ProviderRequestDraft) throws -> (ProviderRequest, Data) {
    let request = ProviderRequest(id: ProviderRequestID(), generation: ProviderGeneration(0), draft: draft)
    return (request, try ResponsesRequestBuilder.body(for: request, model: demoModel))
}

/// Collects every `Data` and `String` reachable by reflection, so a retained
/// body or a fragment of one would show up.
private func reachableValues(_ value: Any, depth: Int = 0, into found: inout [String]) {
    guard depth < 8 else { return }
    if let data = value as? Data { found.append(String(decoding: data, as: UTF8.self)); return }
    if let string = value as? String { found.append(string); return }
    for child in Mirror(reflecting: value).children { reachableValues(child.value, depth: depth + 1, into: &found) }
}

@MainActor
private struct Composition {
    let preferences: DemoPreferences
    let secrets = DemoSecrets()
    let transport = RefusingTransport()
    let connections: ConnectionsController

    init(debug: Bool, preferences: ProviderPreferences = ProviderPreferences()) {
        self.preferences = DemoPreferences(preferences)
        connections = ConnectionsComposition.makeController(
            offersScriptedProvider: debug, preferences: self.preferences, secrets: secrets, transport: transport)
    }

    var coordinator: ProviderCoordinator { connections.accounts.coordinator }

    func submit(_ draft: ProviderRequestDraft) async throws -> ProviderSubmissionResult {
        try await coordinator.grantConsent(targetToken: target, allowsImages: draft.image != nil)
        let prepared = try await coordinator.prepare(draft, targetToken: target)
        return await coordinator.submit(prepared, approval: draft.image == nil ? nil : prepared.approve())
    }
}

@MainActor
struct OfflineDemoCompositionTests {
    // MARK: Debug composition

    @Test func debugOffersTheOfflineDemoAndVerifiesRepeatedly() async throws {
        let app = Composition(debug: true)
        #expect(app.connections.configuration.offersScriptedProvider)
        #expect(app.connections.configuration.remoteProvidersEnabled)
        await app.connections.start()
        await app.connections.addScriptedConnection()
        let id = try #require(app.connections.connections.first { $0.kind == .scripted }?.id)
        await app.connections.loadModels(id)
        #expect(app.connections.catalogs[id]?.map(\.id) == [demoModel])
        await app.connections.select(id, model: demoModel)

        // Text only, then with the image, then both again: every round passes.
        var imageTested = false
        for includeImage in [false, true, true, false, true] {
            await app.connections.verify(id, model: demoModel, includeImage: includeImage)
            imageTested = imageTested || includeImage
            let capabilities = app.connections.capabilities(id, model: demoModel)
            #expect(capabilities.structuredProposals.isVerified)
            // A text-only round keeps an earlier image result.
            #expect(capabilities.imageInput.isVerified == imageTested)
            #expect(app.connections.notices[id]?.tone == .info)
        }
        #expect(app.connections.activeSelection?.capabilities.imageInput.isVerified == true)
        #expect(app.transport.attempts == 0, "nothing leaves the Mac")
        #expect(app.secrets.accesses == 0, "no credential is read or stored")
    }

    @Test func debugAnswersOrdinaryRequestsWithTheHarmlessProposal() async throws {
        let app = Composition(debug: true)
        await app.connections.start()
        await app.connections.addScriptedConnection()
        let id = try #require(app.connections.connections.first?.id)
        await app.connections.select(id, model: demoModel)
        await app.connections.verify(id, model: demoModel, includeImage: true)

        var answers: [ProviderProposal] = []
        for draft in [demoDraft(), demoDraft("type my password into the field"), demoDraft(image: demoImage()), demoDraft()] {
            let result = try await app.submit(draft)
            answers.append(try result.result.get())
        }
        #expect(answers.allSatisfy { $0.action == .unsupported })
        #expect(Set(answers.map(\.explanation)) == [OfflineDemo.message])
        #expect(app.transport.attempts == 0)
        #expect(app.secrets.accesses == 0)
    }

    // MARK: The demo adapter

    @Test func syntheticChecksPassInAnyOrderAndRepeat() async throws {
        let demo = ScriptedProvider.offlineDemo()
        let image = try ModelVerification.imageBody(model: demoModel)
        let (normalRequest, normal) = try normalBody(demoDraft())
        // Image first, checks interleaved with ordinary requests, each repeated.
        for kind in ["image", "text", "image", "image", "normal", "text", "text", "normal", "image", "text"] {
            switch kind {
            case "image":
                #expect(ModelVerification.checkImage(try await demo.complete(body: image)))
            case "text":
                let (request, body) = try ModelVerification.proposalBody(model: demoModel)
                let answer = try await demo.complete(body: body)
                #expect(ModelVerification.checkProposal(answer, request: request))
                #expect(try ProposalValidator.validate(answer, for: request).action == .highlight(.element("e1")))
            default:
                let answer = try await demo.complete(body: normal)
                #expect(try ProposalValidator.validate(answer, for: normalRequest).action == .unsupported)
            }
        }
    }

    @Test func ordinaryAnswersAreDeterministicAndValidForAnyRequest() async throws {
        let demo = ScriptedProvider.offlineDemo()
        let drafts = [
            demoDraft(),
            ProviderRequestDraft(instruction: "scroll down", elements: []),
            ProviderRequestDraft(instruction: "fill it in", elements: [
                ProposalElement(id: "f1", role: "textField", label: "Name", actions: [.insertUserText]),
            ], userTexts: [UserTextReference(id: "t1", text: "Ada")]),
            demoDraft(image: demoImage()),
        ]
        var texts: Set<String> = []
        for draft in drafts {
            let (request, body) = try normalBody(draft)
            let answer = try await demo.complete(body: body)
            texts.insert(answer)
            let proposal = try ProposalValidator.validate(answer, for: request)
            #expect(proposal.action == .unsupported)
            #expect(proposal.explanation == OfflineDemo.message)
        }
        #expect(texts == [OfflineDemo.unsupportedProposal], "one fixed answer, whatever the request")
        #expect(try await demo.listModels() == ScriptedProvider.defaultModels)
    }

    @Test func unrecognizedBodiesAreRefused() async {
        let demo = ScriptedProvider.offlineDemo()
        for body in [Data(), Data("not json".utf8), Data(#"{"text":{"format":{"name":"other"}}}"#.utf8)] {
            await #expect(throws: ProviderFailure.invalidRequest(.payload)) { try await demo.complete(body: body) }
        }
    }

    @Test func cancelledRequestsGetNoAnswer() async throws {
        let demo = ScriptedProvider.offlineDemo()
        let (_, body) = try normalBody(demoDraft())
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await demo.complete(body: body)
        }
        await #expect(throws: ProviderFailure.cancelled) { try await task.value }
    }

    @Test func theDemoKeepsNoRequestBody() async throws {
        let demo = ScriptedProvider.offlineDemo()
        let marker = "retention-marker-\(UUID().uuidString)"
        let (_, body) = try normalBody(demoDraft(marker, image: demoImage()))
        let (_, check) = try ModelVerification.proposalBody(model: demoModel)
        for _ in 0..<3 {
            _ = try await demo.complete(body: body)
            _ = try await demo.complete(body: check)
            _ = try await demo.complete(body: try ModelVerification.imageBody(model: demoModel))
        }
        #expect(await demo.receivedBodies.isEmpty)
        var reachable: [String] = []
        reachableValues(demo, into: &reachable)
        #expect(!reachable.contains { $0.contains(marker) || $0.contains("input_image") })

        // Through the production composition as well.
        let app = Composition(debug: true)
        await app.connections.start()
        await app.connections.addScriptedConnection()
        let id = try #require(app.connections.connections.first?.id)
        await app.connections.select(id, model: demoModel)
        await app.connections.verify(id, model: demoModel, includeImage: false)
        _ = try await app.submit(demoDraft(marker))
        reachable = []
        reachableValues(app.connections.accounts, into: &reachable)
        #expect(!reachable.contains { $0.contains(marker) })
        let saved = try JSONEncoder().encode(app.preferences.load())
        #expect(!String(decoding: saved, as: UTF8.self).contains(marker), "nothing of the request is persisted")
    }

    // MARK: Release composition

    @Test func releaseNeverUsesARestoredScriptedConnection() async throws {
        // Preferences left by a Debug build: a scripted connection, verified and selected.
        let restored = ProviderConnection(kind: .scripted, label: "Scripted (offline)")
        let verified = ModelCapabilities(structuredProposals: .verified(on: Date()), imageInput: .verified(on: Date()))
        let selection = ModelSelection(connectionID: restored.id, modelID: demoModel, capabilities: verified)
        var stored = ProviderPreferences()
        stored.connections = [restored]
        stored.selection = selection
        stored.verifiedModels = [selection]

        let app = Composition(debug: false, preferences: stored)
        #expect(!app.connections.configuration.offersScriptedProvider)
        await app.connections.start()

        // Nothing new can be added.
        await app.connections.addScriptedConnection()
        #expect(app.connections.connections.map(\.id) == [restored.id])

        // No models, no capability test.
        await app.connections.loadModels(restored.id)
        #expect(app.connections.catalogs[restored.id] == nil)
        await #expect(throws: ProviderFailure.noSelection) {
            try await app.connections.accounts.verify(restored.id, model: demoModel, includeImage: true)
        }

        // No proposal, even with the stored verified selection and consent.
        for draft in [demoDraft(), demoDraft(image: demoImage())] {
            let result = try await app.submit(draft)
            switch result.result {
            case .success(let proposal): Issue.record("a restored scripted connection answered: \(proposal)")
            case .failure(let failure): #expect(failure == .notSignedIn)
            }
        }
        #expect(app.transport.attempts == 0)
    }

    @Test func releaseBuildFlagRemovesTheScriptedProviderEvenIfOffered() {
        // `makeController` combines the caller's choice with the build flag;
        // in Debug (where tests run) the caller's choice decides.
        #expect(ConnectionsComposition.buildAllowsScriptedProvider)
        #expect(!Composition(debug: false).connections.configuration.offersScriptedProvider)
        #expect(Composition(debug: true).connections.configuration.offersScriptedProvider)
    }
}
