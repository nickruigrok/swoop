import CoreGraphics
import Foundation
import Testing
@testable import SwoopKit

@Suite("Responses payload, preview and stream")
struct ResponsesPayloadTests {
    let model = ModelID("gpt-test-model")!
    let connection = ProviderConnection(kind: .openAIAPIKey, label: "Synthetic key")

    @Test("The model is told when only part of the window was supplied")
    func partialWindow() throws {
        var draft = ProposalFixtures.draft()
        let complete = try ResponsesRequestBuilder.contextText(for: draft)
        #expect(!complete.contains("partial_elements"))
        draft.partialElements = true
        let partial = try ResponsesRequestBuilder.contextText(for: draft)
        #expect(try object(Data(partial.utf8))["partial_elements"] as? Bool == true)
    }

    private func prepared(image: ApprovedImage? = nil) throws -> PreparedProviderRequest {
        let request = ProposalFixtures.request(image: image)
        let selection = ModelSelection(connectionID: connection.id, modelID: model)
        let consent = ConsentScope(selection: selection, targetToken: "synthetic-target", allowsImages: image != nil)
        return try PreparedProviderRequest(request: request, connection: connection, selection: selection, consent: consent,
                                           body: ResponsesRequestBuilder.body(for: request, model: model))
    }

    private func object(_ data: Data) throws -> [String: Any] {
        try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    @Test("Body uses only fields accepted by both routes, with a strict schema and no tools")
    func bodyFields() throws {
        let body = try object(try prepared().body)
        #expect(Set(body.keys) == ["model", "instructions", "input", "text", "store", "stream"])
        #expect(body["store"] as? Bool == false)
        #expect(body["stream"] as? Bool == true)
        #expect(body["model"] as? String == "gpt-test-model")
        let format = try #require((body["text"] as? [String: Any])?["format"] as? [String: Any])
        #expect(format["type"] as? String == "json_schema")
        #expect(format["strict"] as? Bool == true)
        #expect(format["name"] as? String == ProposalSchema.name)
        let schema = try #require(format["schema"] as? [String: Any])
        #expect(schema["additionalProperties"] as? Bool == false)
        #expect(Set(schema["required"] as? [String] ?? []) == ProposalSchema.fields)

        let input = try #require(body["input"] as? [[String: Any]])
        #expect(input.count == 1 && input[0]["role"] as? String == "user")
        let content = try #require(input[0]["content"] as? [[String: Any]])
        #expect(content.map { $0["type"] as? String } == ["input_text"])
        let context = try object(Data(try #require(content[0]["text"] as? String).utf8))
        #expect(context["request"] as? String == "find search and type invoice")
        #expect((context["elements"] as? [[String: Any]])?.count == 3)
        #expect(context["image"] is NSNull)
    }

    @Test("A text-only request contains no image bytes")
    func textOnlyHasNoImage() throws {
        let body = try prepared().body
        #expect(!String(decoding: body, as: UTF8.self).contains("input_image"))
        #expect(!String(decoding: body, as: UTF8.self).contains("base64"))
    }

    @Test("Preview is derived from the outbound bytes and summarizes the image")
    func previewFromPayload() throws {
        let image = ProposalFixtures.syntheticImage
        let prepared = try prepared(image: image)
        #expect(prepared.containsImage)
        #expect(prepared.preview.byteCount == prepared.body.count)
        #expect(prepared.preview.digest == prepared.digest)
        #expect(prepared.digest == PreparedProviderRequest.digest(of: prepared.body))
        #expect(prepared.preview.imageByteCount == image.data.count)
        #expect(prepared.preview.destination == "OpenAI · api.openai.com/v1/responses")
        #expect(prepared.preview.billingSource == .openAIAPI)
        #expect(prepared.preview.categories.map(\.name).contains("Window image"))
        #expect(prepared.preview.payloadText.contains("image/png · \(image.data.count) bytes"))
        #expect(!prepared.preview.payloadText.contains(image.data.base64EncodedString()))
        #expect(prepared.preview.payloadText.contains("find search and type invoice"))
        #expect(String(decoding: prepared.body, as: UTF8.self).contains(image.data.base64EncodedString()))
        #expect(prepared.approve() == PreviewApproval(requestID: prepared.request.id, digest: prepared.digest,
                                                      consent: prepared.consent))
    }

    @Test("Draft validation rejects malformed input instead of truncating it")
    func draftValidation() {
        func failure(_ draft: ProviderRequestDraft) -> ProviderFailure? {
            Result { () throws(ProviderFailure) in try draft.validate() }.failure
        }
        #expect(failure(ProposalFixtures.draft()) == nil)
        #expect(failure(ProviderRequestDraft(instruction: "   ")) == .invalidRequest(.instruction))
        #expect(failure(ProviderRequestDraft(instruction: "a\nb")) == .invalidRequest(.instruction))
        #expect(failure(ProviderRequestDraft(instruction: String(repeating: "é", count: 2_049))) == .invalidRequest(.instruction))
        #expect(failure(ProviderRequestDraft(instruction: "x", elements: [
            ProposalElement(id: "e1", role: "button", label: nil, actions: []),
            ProposalElement(id: "e1", role: "button", label: nil, actions: []),
        ])) == .invalidRequest(.elements))
        #expect(failure(ProviderRequestDraft(instruction: "x", elements: [
            ProposalElement(id: "E 1", role: "button", label: nil, actions: []),
        ])) == .invalidRequest(.elements))
        #expect(failure(ProviderRequestDraft(instruction: "x", userTexts: [UserTextReference(id: "t1", text: "a\u{0}b")]))
            == .invalidRequest(.userText))
        let notPNG = ApprovedImage(data: Data([1, 2, 3, 4, 5, 6, 7, 8]), format: .png, pixelWidth: 1, pixelHeight: 1)
        #expect(failure(ProviderRequestDraft(instruction: "x", image: notPNG)) == .invalidRequest(.image))
    }

    @Test("Server-sent events parse across chunk boundaries, CRLF, comments and multi-line data")
    func serverSentEvents() throws {
        var parser = ServerSentEventParser()
        let text = ": comment\r\nevent: one\r\ndata: {\"a\":\r\ndata: 1}\r\n\r\ndata: two\n\nid: 7\ndata: three"
        var events: [ServerSentEvent] = []
        for byte in Data(text.utf8) { events += try parser.feed(Data([byte])) }
        if let last = try parser.finish() { events.append(last) }
        #expect(events == [ServerSentEvent(event: "one", data: "{\"a\":\n1}"), ServerSentEvent(event: nil, data: "two"),
                           ServerSentEvent(event: nil, data: "three")])

        var bounded = ServerSentEventParser()
        let long = Data(("data: " + String(repeating: "x", count: ServerSentEventParser.maximumLineBytes + 1)).utf8)
        #expect(Result { () throws(ProviderFailure) in try bounded.feed(long) }.failure == .invalidResponse(.tooLarge))
    }

    @Test("Returns output only after response.completed and rejects every other ending")
    func streamEndings() async {
        func read(_ response: ProviderHTTPResponse, limit: Int = ProviderRequestLimits.responseBytes) async
            -> Result<String, ProviderFailure> {
            do throws(ProviderFailure) {
                return .success(try await ResponsesStreamReader.proposalText(from: response, limit: limit))
            } catch {
                return .failure(error)
            }
        }
        let text = ProposalFixtures.focusSearch
        #expect(await read(HTTPFixtures.completed(text: text)) == .success(text))
        #expect(await read(HTTPFixtures.sse(HTTPFixtures.completedEvents(text: text), crlf: true)) == .success(text))
        #expect(await read(HTTPFixtures.sse(Array(HTTPFixtures.completedEvents(text: text).dropLast()))).failure
            == .invalidResponse(.streamEndedEarly))
        #expect(await read(HTTPFixtures.completed(text: text), limit: 100).failure == .invalidResponse(.tooLarge))
        #expect(await read(HTTPFixtures.sse([["type": "response.incomplete", "response": [:] as [String: Any]]])).failure
            == .invalidResponse(.incomplete))

        let usageLimit: [String: Any] = ["type": "response.failed", "response": [
            "error": ["code": "subscription_sharing_usage_limit_exceeded", "message": "synthetic"]]]
        #expect(await read(HTTPFixtures.sse([["type": "response.output_text.delta", "delta": "{"], usageLimit])).failure
            == .quotaExceeded)
        #expect(await read(HTTPFixtures.sse([["type": "error", "code": "rate_limit_exceeded", "message": "x"]])).failure
            == .rateLimited)

        func completed(_ output: [[String: Any]]) -> ProviderHTTPResponse {
            HTTPFixtures.sse([["type": "response.completed", "response": ["status": "completed", "output": output] as [String: Any]]])
        }
        #expect(await read(completed([["type": "message", "role": "assistant", "content": [["type": "refusal", "refusal": "no"]]]])).failure
            == .refusal)
        #expect(await read(completed([["type": "function_call", "name": "click", "arguments": "{}"]])).failure
            == .invalidResponse(.toolCall))
        #expect(await read(completed([["type": "computer_call", "action": [:] as [String: Any]]])).failure
            == .invalidResponse(.toolCall))
        let two: [[String: Any]] = [["type": "message", "role": "assistant", "content": [["type": "output_text", "text": text],
                                                                   ["type": "output_text", "text": text]]]]
        #expect(await read(completed(two)).failure == .invalidResponse(.multipleOutputs))
        #expect(await read(completed([])).failure == .invalidResponse(.missingField))
        #expect(await read(HTTPFixtures.response(contentType: "text/event-stream", body: Data("data: nope\n\n".utf8))).failure
            == .invalidResponse(.malformedJSON))
    }

    @Test("Maps documented error codes and HTTP statuses without keeping messages")
    func errorMapping() {
        let cases: [(Int, String?, String?, ProviderFailure)] = [
            (403, "subscription_sharing_user_not_eligible", nil, .notEligible),
            (429, "subscription_sharing_usage_limit_exceeded", nil, .quotaExceeded),
            (503, "subscription_sharing_usage_unavailable", nil, .serviceUnavailable),
            (400, "subscription_sharing_unsupported_capability", "input[0].content[1].image_url", .unsupportedCapability(.imageInput)),
            (400, "subscription_sharing_unsupported_capability", "text.format", .unsupportedCapability(.structuredProposals)),
            (403, "subscription_sharing_route_not_supported", nil, .permissionDenied),
            (401, "subscription_sharing_invalid_user", nil, .authorizationRejected),
            (403, "chatpass_v2_scope_not_authorized", nil, .notEligible),
            (503, "subscription_sharing_user_unavailable", nil, .serviceUnavailable),
            (429, "insufficient_quota", nil, .quotaExceeded),
            (429, "rate_limit_exceeded", nil, .rateLimited),
            (401, "invalid_api_key", nil, .authorizationRejected),
            (404, "model_not_found", "model", .unsupportedCapability(.model)),
            (401, nil, nil, .authorizationRejected),
            (403, nil, nil, .permissionDenied),
            (502, nil, nil, .serviceUnavailable),
            (418, nil, nil, .invalidResponse(.httpStatus)),
        ]
        for (status, code, param, expected) in cases {
            var error: [String: Any] = ["message": "synthetic message sk-synthetic-should-not-survive"]
            if let code { error["code"] = code }
            if let param { error["param"] = param }
            let body = try! JSONSerialization.data(withJSONObject: ["error": error])
            let failure = ResponsesErrorMapper.failure(status: status, body: body)
            #expect(failure == expected, "status \(status) code \(code ?? "nil")")
            #expect(!String(describing: failure).contains("sk-synthetic"))
        }
        #expect(ResponsesErrorMapper.failure(status: 403, body: Data(#"{"detail":"Region blocked"}"#.utf8)) == .permissionDenied)
    }

    @Test("Parses API-key and plan model lists")
    func modelCatalog() throws {
        let apiList = try JSONSerialization.data(withJSONObject: ["object": "list", "data": [
            ["id": "gpt-b", "object": "model"], ["id": "text-embedding-3-small"], ["id": "gpt-a"], ["id": "bad id"]]])
        #expect(try ModelCatalog.parse(apiList).map(\.id.rawValue) == ["gpt-a", "gpt-b"])
        let planList = try JSONSerialization.data(withJSONObject: ["models": [
            ["slug": "gpt-plan-2", "display_name": "Plan Two", "visibility": "list"],
            ["slug": "gpt-hidden", "display_name": "Hidden", "visibility": "hide"],
            ["slug": "gpt-plan-1", "display_name": "Plan One", "visibility": "list"]]])
        let models = try ModelCatalog.parse(planList)
        #expect(models.map(\.id.rawValue) == ["gpt-plan-2", "gpt-plan-1"])
        #expect(models.first?.displayName == "Plan Two")
        #expect(Result { () throws(ProviderFailure) in try ModelCatalog.parse(Data("{}".utf8)) }.failure
            == .invalidResponse(.unexpectedShape))
    }
}

// MARK: Output modes

/// Native schema and JSON by instructions share one builder, one schema, one
/// validator and the same consent, approval and invalidation rules. Nothing
/// depends on a model name, and nothing switches mode on its own.
@Suite("Proposal output modes")
struct ProposalOutputModeTests {
    static let modelIDs = ["gpt-test-model", "m", "Acme.Large_v3", "vendor-x:2026-12-01", String(repeating: "z", count: 128)]
    let syntheticKey = "sk-synthetic-ABCDEFGHIJKLMNOP0123456789"
    let verifiedAt = CapabilityVerification.verified(on: Date(timeIntervalSince1970: 1_800_000_000))

    private func object(_ data: Data) throws -> [String: Any] {
        try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    /// Answers like the Responses API: rejects `text.format` when `acceptsFormat`
    /// is false, otherwise answers proposal checks with `proposal` and image
    /// checks with `color`.
    private func transport(acceptsFormat: Bool = false, proposal: String = ProposalFixtures.focusSearch,
                           color: String = #"{"color":"green"}"#) -> ScriptedTransport {
        ScriptedTransport { request throws(ProviderFailure) in
            let body = (try? JSONSerialization.jsonObject(with: request.httpBody ?? Data())) as? [String: Any] ?? [:]
            if body["text"] != nil, !acceptsFormat {
                return HTTPFixtures.json(["error": ["type": "invalid_request_error", "param": "text.format"]], status: 400)
            }
            let isImage = String(decoding: request.httpBody ?? Data(), as: UTF8.self).contains("input_image")
            return HTTPFixtures.completed(text: isImage ? color : proposal)
        }
    }

    private func accounts(_ transport: ScriptedTransport) -> (ProviderAccounts, InMemoryPreferences) {
        let preferences = InMemoryPreferences()
        let accounts = ProviderAccounts(preferences: preferences, secrets: InMemorySecretStore(), transport: transport,
                                        clock: ManualProviderClock(), browser: { _ in false },
                                        callbackListener: { () throws(ProviderFailure) in throw .cancelled },
                                        jwks: StaticKeys(available: []))
        return (accounts, preferences)
    }

    private func bodies(_ transport: ScriptedTransport) throws -> [[String: Any]] {
        try transport.requests.map { try object(try #require($0.httpBody)) }
    }

    @Test("JSON by instructions sends no text.format and embeds the native schema, for any model ID", arguments: modelIDs)
    func instructedBody(raw: String) throws {
        let model = try #require(ModelID(raw))
        for image in [nil, ProposalFixtures.syntheticImage] {
            let request = ProposalFixtures.request(image: image)
            let native = try object(ResponsesRequestBuilder.body(for: request, model: model, outputMode: .nativeSchema))
            let instructed = try object(ResponsesRequestBuilder.body(for: request, model: model, outputMode: .instructedJSON))
            #expect(Set(instructed.keys) == ["model", "instructions", "input", "store", "stream"])
            #expect(instructed["model"] as? String == raw)
            #expect(instructed["store"] as? Bool == false && instructed["stream"] as? Bool == true)
            #expect((instructed["input"] as? NSArray) == (native["input"] as? NSArray), "identical user content")
            #expect(native["instructions"] as? String == ProposalSchema.instructions)
            let instructions = try #require(instructed["instructions"] as? String)
            #expect(instructions.hasPrefix(ProposalSchema.instructions + "\n\n" + ProposalSchema.instructedJSONRule + "\n"))
            let embedded = try object(Data(instructions.dropFirst(
                (ProposalSchema.instructions + "\n\n" + ProposalSchema.instructedJSONRule + "\n").count).utf8))
            let format = try #require((native["text"] as? [String: Any])?["format"] as? [String: Any])
            #expect(NSDictionary(dictionary: embedded) == (format["schema"] as? NSDictionary), "the same schema")
        }
    }

    @Test("The production coordinator builds, previews and validates in the selected mode")
    func productionPath() async throws {
        let connection = ProviderConnection(kind: .openAIAPIKey, label: "Key")
        let selection = ModelSelection(connectionID: connection.id, modelID: try #require(ModelID("Acme.Large_v3")),
                                       capabilities: ModelCapabilities(structuredProposals: verifiedAt, imageInput: verifiedAt,
                                                                       outputMode: .instructedJSON))
        let region = ProposalFixtures.json(kind: "highlight", region: ["x": 0.1, "y": 0.1, "width": 0.2, "height": 0.2])
        let fenced = "```json\n\(ProposalFixtures.focusSearch)\n```"
        let scripted = ScriptedProvider(steps: [
            .respond(ProposalFixtures.focusSearch), .respond(region),
            .respond(fenced), .respond("Sure. \(ProposalFixtures.focusSearch)"), .respond(ProposalFixtures.focusSearch + "\n{}"),
            .respond(#"{"kind":"done","element_id":null,"direction":null,"region":null,"text_ref":null,"message":"","extra":1}"#),
            .fail(.invalidResponse(.toolCall)), .fail(.refusal),
        ])
        let coordinator = ProviderCoordinator { _ in scripted }
        await coordinator.select(connection, selection)
        try await coordinator.grantConsent(targetToken: "t", allowsImages: true)

        let text = try await coordinator.prepare(ProposalFixtures.draft(), targetToken: "t")
        #expect(try object(text.body)["text"] == nil)
        #expect(text.preview.payloadText.contains("Reply with exactly one JSON object"))
        #expect(!text.preview.payloadText.contains("json_schema"))
        #expect(text.preview.billingSource == .openAIAPI && text.preview.modelID == selection.modelID)
        #expect(try (await coordinator.submit(text)).result.get().action == .focus(elementID: "e1"))

        let image = ProposalFixtures.syntheticImage
        let withImage = try await coordinator.prepare(ProposalFixtures.draft(image: image), targetToken: "t")
        #expect(try object(withImage.body)["text"] == nil)
        #expect(withImage.preview.imageByteCount == image.data.count)
        #expect(!withImage.preview.payloadText.contains(image.data.base64EncodedString()))
        // The image approval rule is unchanged: without it nothing is sent.
        #expect((await coordinator.submit(withImage)).result.failure == .imageNotApproved)
        let approved = try await coordinator.prepare(ProposalFixtures.draft(image: image), targetToken: "t")
        guard case .highlight(.imageRegion) = try (await coordinator.submit(approved, approval: approved.approve())).result.get().action
        else { Issue.record("expected a region highlight"); return }

        // The same strict validator: nothing is extracted, repaired or retried.
        let expected: [ProviderFailure] = [.invalidResponse(.malformedJSON), .invalidResponse(.malformedJSON),
                                           .invalidResponse(.malformedJSON), .invalidResponse(.unknownField),
                                           .invalidResponse(.toolCall), .refusal]
        for failure in expected {
            let prepared = try await coordinator.prepare(ProposalFixtures.draft(), targetToken: "t")
            #expect((await coordinator.submit(prepared)).result.failure == failure)
        }
    }

    @Test("An unquoted span goes from the model's answer to the request's own byte range", arguments: ProposalOutputMode.allCases)
    func unquotedTextEndToEnd(mode: ProposalOutputMode) async throws {
        let request = "put hello in the search box"
        let field = AccessibilityElement(id: 10, parentID: 0, role: .searchField, actions: [.focus, .insertText], isEnabled: true,
                                         isVisible: true, isSecure: false, bounds: CGRect(x: 0, y: 0, width: 10, height: 10),
                                         label: "Search")
        let on = CommandRemotePayload(request: request, candidates: [10], elements: [10: field], image: nil,
                                      allowsUnquotedText: true)
        let off = CommandRemotePayload(request: request, candidates: [10], elements: [10: field], image: nil)
        func answer(_ textRef: String) -> String { ProposalFixtures.json(kind: "insertUserText", element: "e1", textRef: textRef) }

        let connection = ProviderConnection(kind: .openAIAPIKey, label: "Key")
        let selection = ModelSelection(connectionID: connection.id, modelID: try #require(ModelID("gpt-test-model")),
                                       capabilities: ModelCapabilities(structuredProposals: verifiedAt, outputMode: mode))
        let scripted = ScriptedProvider(steps: [
            .respond(answer("literal:hello")), .respond(answer("literal:goodbye")), .respond(answer("literal:Search")),
            .respond(answer("literal:hello")),
        ])
        let coordinator = ProviderCoordinator { _ in scripted }
        await coordinator.select(connection, selection)
        try await coordinator.grantConsent(targetToken: "t", allowsImages: false)

        // The opt-in adds one rule to the instructions, in either mode; the schema is unchanged.
        let prepared = try await coordinator.prepare(on.draft, targetToken: "t")
        let body = try object(prepared.body)
        let instructions = try #require(body["instructions"] as? String)
        let withRule = ProposalSchema.instructions + "\n\n" + ProposalSchema.instructionTextRule
        switch mode {
        case .nativeSchema:
            #expect(instructions == withRule)
            #expect(body["text"] != nil)
        case .instructedJSON:
            #expect(instructions.hasPrefix(withRule + "\n\n" + ProposalSchema.instructedJSONRule + "\n"))
            #expect(body["text"] == nil)
        }
        #expect(prepared.preview.payloadText.contains("literal:"))

        let proposal = try (await coordinator.submit(prepared)).result.get()
        #expect(proposal.action == .insertInstructionText(elementID: "e1", utf8Range: 4..<9))
        let mapped = on.proposal(for: proposal, requestID: 7, generation: 8)
        #expect(mapped.kind == .insertUserText && mapped.elementReference == 1 && mapped.text == 4..<9)
        #expect(mapped.requestID == 7 && mapped.generation == 8)

        // Invented text and an element's label are rejected before anything is mapped.
        for _ in 0..<2 {
            let next = try await coordinator.prepare(on.draft, targetToken: "t")
            #expect((await coordinator.submit(next)).result.failure == .invalidResponse(.unknownTextReference))
        }

        // Without the opt-in the instructions are exactly as before and the same answer is rejected.
        let plain = try await coordinator.prepare(off.draft, targetToken: "t")
        let plainInstructions = try #require(try object(plain.body)["instructions"] as? String)
        #expect(!plainInstructions.contains(ProposalSchema.instructionTextRule))
        if mode == .nativeSchema { #expect(plainInstructions == ProposalSchema.instructions) }
        #expect((await coordinator.submit(plain)).result.failure == .invalidResponse(.unknownTextReference))
    }

    @Test("A native-format rejection is reported, never retried in another mode; an explicit prompt-only test then passes")
    func promptOnlyVerification() async throws {
        let transport = transport()
        let (accounts, preferences) = accounts(transport)
        let connection = try await accounts.addAPIKeyConnection(label: "Key", apiKey: syntheticKey)
        let model = try #require(ModelID("vendor-x:2026-12-01"))
        await accounts.select(connection.id, model: model)

        let native = try await accounts.verifyReporting(connection.id, model: model, includeImage: true, outputMode: .nativeSchema)
        #expect(native.proposal == .formatUnsupported && native.image == nil)
        #expect(native.capabilities == ModelCapabilities(structuredProposals: .unsupported, outputMode: .nativeSchema))
        #expect(transport.requests.count == 1, "no automatic retry and no image step")

        let instructed = try await accounts.verifyReporting(connection.id, model: model, includeImage: true,
                                                            outputMode: .instructedJSON)
        #expect(instructed.proposal == .passed && instructed.image == .passed)
        #expect(instructed.capabilities.structuredProposals.isVerified && instructed.capabilities.imageInput.isVerified)
        #expect(instructed.capabilities.outputMode == .instructedJSON)
        #expect(transport.requests.count == 3)
        let sent = try bodies(transport).suffix(2)
        #expect(sent.allSatisfy { $0["text"] == nil })
        #expect(sent.allSatisfy { ($0["instructions"] as? String)?.contains(ProposalSchema.instructedJSONRule) == true })
        #expect((sent.last?["instructions"] as? String)?.contains(#""enum":["red","green","blue"]"#) == true)
        #expect(await accounts.snapshot.selection?.capabilities.outputMode == .instructedJSON)
        #expect(await accounts.coordinator.state.selection?.capabilities.outputMode == .instructedJSON)
        #expect(preferences.json.contains("instructedJSON"))

        // A failed test of the other mode keeps the verified one.
        let retest = try await accounts.verifyReporting(connection.id, model: model, includeImage: false, outputMode: .nativeSchema)
        #expect(retest.proposal == .formatUnsupported)
        #expect(retest.capabilities == instructed.capabilities)
        #expect(await accounts.snapshot.selection?.capabilities == instructed.capabilities)
        #expect(transport.requests.count == 4)
    }

    @Test("Answers that are not a valid probe proposal mark the tested mode unsupported, once each")
    func invalidProbeAnswers() async throws {
        let probe = ModelVerification.proposalRequest()
        let answers: [(String, ModelVerificationOutcome)] = [
            ("```json\n\(ProposalFixtures.focusSearch)\n```", .invalidAnswer),
            ("Here it is: \(ProposalFixtures.focusSearch)", .invalidAnswer),
            (ProposalFixtures.json(kind: "done"), .invalidAnswer),
            (ProposalFixtures.json(kind: "unsupported"), .invalidAnswer),
            (ProposalFixtures.json(kind: "highlight", element: "e2"), .invalidAnswer),
            (ProposalFixtures.json(kind: "highlight", element: "e1"), .passed),
            (ProposalFixtures.focusSearch, .passed),
        ]
        for (answer, outcome) in answers {
            #expect(ModelVerification.checkProposal(answer, request: probe) == (outcome == .passed), "\(answer)")
            let transport = transport(proposal: answer)
            let (accounts, _) = accounts(transport)
            let connection = try await accounts.addAPIKeyConnection(label: "Key", apiKey: syntheticKey)
            let report = try await accounts.verifyReporting(connection.id, model: try #require(ModelID("m")), includeImage: true,
                                                            outputMode: .instructedJSON)
            #expect(report.proposal == outcome)
            #expect(report.capabilities.structuredProposals.isVerified == (outcome == .passed))
            #expect(transport.requests.count == (outcome == .passed ? 2 : 1))
        }

        let streams: [(ProviderHTTPResponse, ModelVerificationOutcome)] = [
            (HTTPFixtures.sse([["type": "response.output_item.added", "item": ["type": "function_call", "name": "click"]]]),
             .invalidAnswer),
            (HTTPFixtures.sse([["type": "response.refusal.delta", "delta": "No."]]
                + HTTPFixtures.completedEvents(text: ProposalFixtures.focusSearch)), .refused),
        ]
        for (response, outcome) in streams {
            let transport = ScriptedTransport { _ throws(ProviderFailure) in response }
            let (accounts, _) = accounts(transport)
            let connection = try await accounts.addAPIKeyConnection(label: "Key", apiKey: syntheticKey)
            let report = try await accounts.verifyReporting(connection.id, model: try #require(ModelID("m")), includeImage: true,
                                                            outputMode: .instructedJSON)
            #expect(report.proposal == outcome)
            #expect(report.capabilities == ModelCapabilities(structuredProposals: .unsupported, outputMode: .instructedJSON))
            #expect(transport.requests.count == 1)
        }
    }

    @Test("A wrong colour in the prompt-only image check leaves images off")
    func instructedImageCheck() async throws {
        let transport = transport(color: #"{"color":"red"}"#)
        let (accounts, _) = accounts(transport)
        let connection = try await accounts.addAPIKeyConnection(label: "Key", apiKey: syntheticKey)
        let report = try await accounts.verifyReporting(connection.id, model: try #require(ModelID("m")), includeImage: true,
                                                        outputMode: .instructedJSON)
        #expect(report.proposal == .passed && report.image == .invalidAnswer)
        #expect(report.capabilities.structuredProposals.isVerified && report.capabilities.imageInput == .unsupported)
        let image = try #require(try bodies(transport).last)
        #expect(image["text"] == nil)
        #expect(String(decoding: try JSONSerialization.data(withJSONObject: image), as: UTF8.self).contains("input_image"))
    }

    @Test("Account access and availability failures are not format results")
    func accessFailures() async throws {
        let cases: [(Int, [String: Any], ProviderFailure)] = [
            (401, ["error": ["code": "invalid_api_key"]], .authorizationRejected),
            (403, ["error": ["type": "permission_error"]], .permissionDenied),
            (429, ["error": ["code": "insufficient_quota"]], .quotaExceeded),
            (404, ["error": ["code": "model_not_found"]], .unsupportedCapability(.model)),
        ]
        for (status, body, failure) in cases {
            let data = try JSONSerialization.data(withJSONObject: body)
            let transport = ScriptedTransport { _ throws(ProviderFailure) in HTTPFixtures.response(status: status, body: data) }
            let (accounts, _) = accounts(transport)
            let connection = try await accounts.addAPIKeyConnection(label: "Key", apiKey: syntheticKey)
            let model = try #require(ModelID("m"))
            await #expect(throws: failure) {
                try await accounts.verifyReporting(connection.id, model: model, includeImage: true, outputMode: .instructedJSON)
            }
            let stored = await accounts.snapshot.verifiedModels
            if failure == .unsupportedCapability(.model) {
                #expect(stored.map(\.capabilities) == [ModelCapabilities(structuredProposals: .unsupported, imageInput: .unsupported,
                                                                         outputMode: .instructedJSON)])
            } else {
                #expect(stored.isEmpty, "nothing recorded for \(failure)")
            }
            #expect(transport.requests.count == 1)
        }
    }

    @Test("Changing the output mode of the selected pair ends its scope; a refresh in the same mode does not")
    func modeSwitchInvalidates() async throws {
        let connection = ProviderConnection(kind: .openAIAPIKey, label: "Key")
        let native = ModelSelection(connectionID: connection.id, modelID: try #require(ModelID("m")),
                                    capabilities: ModelCapabilities(structuredProposals: verifiedAt))
        var instructed = native
        instructed.capabilities.outputMode = .instructedJSON
        let coordinator = ProviderCoordinator { _ in ScriptedProvider(steps: [.respond(ProposalFixtures.focusSearch)]) }
        await coordinator.select(connection, native)
        try await coordinator.grantConsent(targetToken: "t", allowsImages: false)
        let stale = try await coordinator.prepare(ProposalFixtures.draft(), targetToken: "t")

        var refreshed = native
        refreshed.capabilities.structuredProposals = .verified(on: Date(timeIntervalSince1970: 1_900_000_000))
        await coordinator.select(connection, refreshed)
        let kept = await coordinator.state
        #expect(kept.consent != nil && kept.pendingRequestID == stale.request.id, "same mode: nothing ends")

        let before = await coordinator.generation
        await coordinator.select(connection, instructed)
        let state = await coordinator.state
        #expect(state.consent == nil && state.pendingRequestID == nil && state.generation > before)
        #expect((await coordinator.submit(stale)).result.failure == .superseded)
        await #expect(throws: ProviderFailure.superseded) {
            try await coordinator.grantConsent(targetToken: "t", allowsImages: false, expectedSelection: native,
                                               expectedGeneration: state.generation)
        }
        try await coordinator.grantConsent(targetToken: "t", allowsImages: false, expectedSelection: instructed,
                                           expectedGeneration: state.generation)
        let fresh = try await coordinator.prepare(ProposalFixtures.draft(), targetToken: "t")
        #expect(try object(fresh.body)["text"] == nil)
    }

    @Test("Stored results without a mode stay native; an unknown mode verifies nothing")
    func persistenceCompatibility() throws {
        let capabilities = ModelCapabilities(structuredProposals: verifiedAt, imageInput: verifiedAt, outputMode: .instructedJSON)
        let encoded = try JSONEncoder().encode(capabilities)
        #expect(try JSONDecoder().decode(ModelCapabilities.self, from: encoded) == capabilities)

        var legacy = try object(encoded)
        legacy["outputMode"] = nil
        let old = try JSONDecoder().decode(ModelCapabilities.self, from: JSONSerialization.data(withJSONObject: legacy))
        #expect(old == ModelCapabilities(structuredProposals: verifiedAt, imageInput: verifiedAt, outputMode: .nativeSchema))

        legacy["outputMode"] = "someFutureMode"
        let future = try JSONDecoder().decode(ModelCapabilities.self, from: JSONSerialization.data(withJSONObject: legacy))
        #expect(future == .unverified)
    }
}

@Test("Image verification accepts only one unambiguous color answer")
func imageVerificationShape() {
    #expect(ModelVerification.checkImage(#"{"color":"green"}"#))
    #expect(!ModelVerification.checkImage(#"{"color":"red","color":"green"}"#))
    #expect(!ModelVerification.checkImage(#"{"color":"green",}"#))
    #expect(!ModelVerification.checkImage(#"{"color":"green","extra":true}"#))
}
