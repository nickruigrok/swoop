import CoreGraphics
import Foundation
import Testing
@testable import SwoopKit

/// Numbered Guide highlights at the provider boundary: the schema form, the
/// strict validator, the payload opt-in and the model test that verifies it.
@Suite("Numbered highlights: schema, validation and model test")
struct NumberedHighlightProposalTests {
    /// The fixture elements with window bounds, in a Guide draft that allows numbered highlights.
    private func draft(numbered: Bool = true) -> ProviderRequestDraft {
        var draft = ProposalFixtures.draft()
        draft.mode = .guide
        draft.allowsNumberedHighlights = numbered
        for index in draft.elements.indices {
            draft.elements[index].windowBounds = CGRect(x: index * 40, y: 0, width: 30, height: 20)
        }
        return draft
    }

    private func request(_ draft: ProviderRequestDraft) -> ProviderRequest {
        ProviderRequest(id: ProviderRequestID(), generation: ProviderGeneration(3), draft: draft)
    }

    private func validate(_ text: String, _ draft: ProviderRequestDraft) -> Result<ProviderProposal, ProviderFailure> {
        let request = request(draft)
        return Result { () throws(ProviderFailure) in try ProposalValidator.validate(text, for: request) }
    }

    /// A highlight whose `element_id` is the raw JSON `ids`.
    private func highlight(_ ids: String, kind: String = "highlight", region: String = "null") -> String {
        #"{"kind":"\#(kind)","element_id":\#(ids),"direction":null,"region":\#(region),"text_ref":null,"message":"1 then 2"}"#
    }

    @Test("An ordered list highlights the first and numbers the rest, in the model's order")
    func acceptsOrderedList() throws {
        let two = try validate(highlight(#"["e2","e1"]"#), draft()).get()
        #expect(two.action == .highlight(.element("e2")))
        #expect(two.numberedTargets == ["e1"])
        #expect(two.explanation == "1 then 2")
        let three = try validate(highlight(#"[ "e3" , "e1", "e2" ]"#), draft()).get()
        #expect(three.action == .highlight(.element("e3")))
        #expect(three.numberedTargets == ["e1", "e2"])
        // The single forms are unchanged, with or without the opt-in.
        for allowed in [true, false] {
            let single = try validate(highlight(#""e1""#), draft(numbered: allowed)).get()
            #expect(single.action == .highlight(.element("e1")) && single.numberedTargets.isEmpty)
        }
    }

    @Test("Malformed, mixed, unknown, duplicate and unbounded lists are rejected", arguments: [
        (#"[]"#, ProviderFailure.invalidResponse(.invalidValue)),
        (#"["e1"]"#, .invalidResponse(.invalidValue)),
        (#"["e1","e1"]"#, .invalidResponse(.invalidValue)),
        (#"["e1","e2","e1"]"#, .invalidResponse(.invalidValue)),
        (#"["e1","e9"]"#, .invalidResponse(.unknownElement)),
        (#"["e1",null]"#, .invalidResponse(.invalidValue)),
        (#"["e1",2]"#, .invalidResponse(.invalidValue)),
        (#"["e1",true]"#, .invalidResponse(.invalidValue)),
        (#"["e1",["e2"]]"#, .invalidResponse(.invalidValue)),
        (#"["e1",{"id":"e2"}]"#, .invalidResponse(.invalidValue)),
        (#"["e1",""]"#, .invalidResponse(.invalidValue)),
        (#"["e1","e2",]"#, .invalidResponse(.malformedJSON)),
        (#"["e1","e2","e3","e1","e2"]"#, .invalidResponse(.invalidValue)),
    ])
    func rejectsBadLists(ids: String, failure: ProviderFailure) {
        #expect(validate(highlight(ids), draft()).failure == failure, "\(ids)")
    }

    @Test("At most four targets")
    func bounded() {
        var draft = draft()
        draft.elements.append(contentsOf: (4...5).map { index in
            var element = ProposalElement(id: "e\(index)", role: "button", label: "B\(index)", actions: [.highlight])
            element.windowBounds = CGRect(x: index * 40, y: 0, width: 30, height: 20)
            return element
        })
        #expect(ProposalSchema.maxNumberedTargets == 4)
        #expect((try? validate(highlight(#"["e1","e2","e3","e4"]"#), draft).get())?.numberedTargets == ["e2", "e3", "e4"])
        #expect(validate(highlight(#"["e1","e2","e3","e4","e5"]"#), draft).failure == .invalidResponse(.invalidValue))
    }

    @Test("Every entry must be offered highlight and have window bounds; secure fields never do")
    func everyTargetChecked() {
        var noBounds = draft()
        noBounds.elements[1].windowBounds = nil
        #expect(validate(highlight(#"["e1","e2"]"#), noBounds).failure == .invalidResponse(.invalidValue))
        var empty = draft()
        empty.elements[0].windowBounds = .zero
        #expect(validate(highlight(#"["e1","e2"]"#), empty).failure == .invalidResponse(.invalidValue))
        var notOffered = draft()
        notOffered.elements[2] = ProposalElement(id: "e3", role: "scrollArea", label: nil, actions: [.scroll])
        notOffered.elements[2].windowBounds = CGRect(x: 0, y: 40, width: 30, height: 20)
        #expect(validate(highlight(#"["e1","e3"]"#), notOffered).failure == .invalidResponse(.actionNotOffered))
        // A secure field is described by role only: no bounds, so never numbered.
        let payload = CommandRemotePayload(request: "compare", candidates: [1, 2], elements: [
            1: AccessibilityElement(id: 1, parentID: 0, role: .textField, actions: [], isEnabled: true, isVisible: true, isSecure: true,
                                    bounds: CGRect(x: 0, y: 0, width: 50, height: 20), label: "Password"),
            2: AccessibilityElement(id: 2, parentID: 0, role: .button, actions: [], isEnabled: true, isVisible: true, isSecure: false,
                                    bounds: CGRect(x: 60, y: 0, width: 50, height: 20), label: "Sign In"),
        ], image: nil, mode: .guide, numberedHighlights: true)
        #expect(payload.draft.allowsNumberedHighlights)
        #expect(validate(highlight(#"["e2","e1"]"#), payload.draft).failure == .invalidResponse(.invalidValue))
    }

    @Test("A list is only accepted where it was offered: a Guide highlight with the opt-in")
    func onlyWhereOffered() {
        let list = highlight(#"["e1","e2"]"#)
        #expect(validate(list, draft(numbered: false)).failure == .invalidResponse(.invalidValue))
        #expect(validate(list, ProposalFixtures.draft()).failure == .invalidResponse(.invalidValue))
        for kind in ["focus", "openMenu", "press", "scroll", "clarify", "done"] {
            #expect(validate(highlight(#"["e1","e2"]"#, kind: kind), draft()).failure == .invalidResponse(.invalidValue), "\(kind)")
        }
        // Mixed with a region, or with a duplicated key.
        #expect(validate(highlight(#"["e1","e2"]"#, region: #"{"x":0,"y":0,"width":0.5,"height":0.5}"#), draft()).failure
            == .invalidResponse(.invalidValue))
        let duplicate = highlight(#"["e1","e2"]"#).replacingOccurrences(of: #""kind""#, with: #""element_id":"e3","kind""#)
        #expect(validate(duplicate, draft()).failure == .invalidResponse(.malformedJSON))
        // The opt-in itself exists only in Guide.
        var act = draft()
        act.mode = .act
        #expect(Result { () throws(ProviderFailure) in try act.validate() }.failure == .invalidRequest(.payload))
        #expect(Result { () throws(ProviderFailure) in try draft().validate() }.failure == nil)
    }

    @Test("The payload opts in for Guide only and maps every target back to its scoped element")
    func payloadMapping() throws {
        let elements: [UInt64: AccessibilityElement] = [
            10: AccessibilityElement(id: 10, parentID: 0, role: .searchField, actions: [], isEnabled: true, isVisible: true, isSecure: false,
                                     bounds: CGRect(x: 0, y: 0, width: 50, height: 20), label: "Search"),
            11: AccessibilityElement(id: 11, parentID: 0, role: .button, actions: [], isEnabled: true, isVisible: true, isSecure: false,
                                     bounds: CGRect(x: 60, y: 0, width: 50, height: 20), label: "Filters"),
        ]
        func payload(_ mode: CommandMode?, numbered: Bool = true) -> CommandRemotePayload {
            CommandRemotePayload(request: "compare", candidates: [11, 10], elements: elements, image: nil, mode: mode,
                                 numberedHighlights: numbered)
        }
        #expect(payload(.guide).draft.allowsNumberedHighlights)
        #expect(!payload(.guide, numbered: false).draft.allowsNumberedHighlights)
        #expect(!payload(.act).draft.allowsNumberedHighlights)
        #expect(!payload(nil).draft.allowsNumberedHighlights)
        let guide = payload(.guide)
        let proposal = try validate(highlight(#"["e2","e1"]"#), guide.draft).get()
        #expect(guide.elementIDs["e2"] == 10)
        #expect(guide.numberedElements(for: proposal) == [11])
        // The action itself maps exactly like a single highlight of the first target.
        let mapped = guide.proposal(for: proposal, requestID: 1, generation: 2)
        #expect(mapped.kind == .highlight && mapped.elementReference == 2)
        var unknown = proposal
        unknown.numberedTargets = ["e7"]
        #expect(guide.numberedElements(for: unknown) == nil)
    }

    /// The `element_id` schema a request body sends: in `text.format`, or
    /// written into the instructions after the instructed JSON rule.
    static func sentElementSchema(_ body: Data) throws -> [String: Any] {
        let object = try #require(try JSONSerialization.jsonObject(with: body) as? [String: Any])
        var schema = ((object["text"] as? [String: Any])?["format"] as? [String: Any])?["schema"] as? [String: Any]
        if schema == nil {
            let instructions = try #require(object["instructions"] as? String)
            let range = try #require(instructions.range(of: ProposalSchema.instructedJSONRule + "\n"))
            schema = try JSONSerialization.jsonObject(with: Data(instructions[range.upperBound...].utf8)) as? [String: Any]
        }
        let properties = try #require(schema?["properties"] as? [String: Any])
        return try #require(properties["element_id"] as? [String: Any])
    }

    /// The list form: separate string, null and string-array branches, with
    /// no length keywords (not every structured output model accepts them).
    static func isListForm(_ elementSchema: [String: Any]) -> Bool {
        guard let options = elementSchema["anyOf"] as? [[String: Any]], options.count == 3, elementSchema.count == 1 else { return false }
        return options[0] as? [String: String] == ["type": "string"]
            && options[1] as? [String: String] == ["type": "null"]
            && options[2].count == 2 && options[2]["type"] as? String == "array"
            && options[2]["items"] as? [String: String] == ["type": "string"]
    }

    @Test("The list form is in the schema and instructions only when offered, in both output modes")
    func schemaForm() throws {
        let single = try #require(ProposalSchema.schema(for: draft(numbered: false))["properties"] as? [String: Any])["element_id"]
        #expect((single as? [String: [String]]) == ["type": ["string", "null"]])
        let numbered = try #require((ProposalSchema.schema(for: draft())["properties"] as? [String: Any])?["element_id"] as? [String: Any])
        #expect(Self.isListForm(numbered))

        #expect(ProposalSchema.instructions(for: draft()).contains(ProposalSchema.numberedHighlightRule))
        #expect(ProposalSchema.numberedHighlightRule.contains("ordered list of 2 to \(ProposalSchema.maxNumberedTargets) distinct IDs"))
        #expect(!ProposalSchema.instructions(for: draft(numbered: false)).contains(ProposalSchema.numberedHighlightRule))

        let model = try #require(ModelID("m"))
        for mode in ProposalOutputMode.allCases {
            for numbered in [true, false] {
                let body = try ResponsesRequestBuilder.body(for: request(draft(numbered: numbered)), model: model, outputMode: mode)
                let text = String(decoding: body, as: UTF8.self)
                let sent = try Self.sentElementSchema(body)
                #expect(Self.isListForm(sent) == numbered, "\(mode)")
                if !numbered { #expect((sent as? [String: [String]]) == ["type": ["string", "null"]], "\(mode)") }
                #expect(!text.contains("minItems") && !text.contains("maxItems"), "\(mode)")
                #expect(text.contains("ordered list of 2 to 4") == numbered, "\(mode)")
            }
        }
    }

    @Test("The model test sends the list form and passes only the exact ordered answer")
    func verificationCheck() throws {
        let probe = ModelVerification.numberedRequest()
        #expect(probe.draft.allowsNumberedHighlights && probe.draft.mode == .guide)
        #expect(Result { () throws(ProviderFailure) in try probe.draft.validate() }.failure == nil)
        let model = try #require(ModelID("m"))
        for mode in ProposalOutputMode.allCases {
            let (_, body) = try ModelVerification.numberedBody(model: model, outputMode: mode)
            let text = String(decoding: body, as: UTF8.self)
            #expect(Self.isListForm(try Self.sentElementSchema(body)), "\(mode)")
            #expect(!text.contains("minItems") && !text.contains("maxItems"), "\(mode)")
            #expect(text.contains(ProposalSchema.numberedHighlightRule.prefix(40)), "\(mode)")
        }
        let answers: [(String, Bool)] = [
            (highlight(#"["e1","e2"]"#), true),
            (highlight(#"["e2","e1"]"#), false),
            (highlight(#"["e1","e2","e3"]"#), false),
            (highlight(#""e1""#), false),
            (highlight(#"["e1","e1"]"#), false),
            (highlight(#"["e1","e2"]"#, kind: "focus"), false),
            ("```json\n\(highlight(#"["e1","e2"]"#))\n```", false),
            (ProposalFixtures.json(kind: "done"), false),
        ]
        for (answer, passes) in answers {
            #expect(ModelVerification.checkNumbered(answer, request: probe) == passes, "\(answer)")
        }
        // The offline demo answers it, through the same validator.
        let (_, body) = try ModelVerification.numberedBody(model: model)
        guard case .respond(let answer, _) = OfflineDemo.step(answering: body) else {
            Issue.record("no answer")
            return
        }
        #expect(ModelVerification.checkNumbered(answer, request: probe))
        let (_, single) = try ModelVerification.proposalBody(model: model)
        guard case .respond(let singleAnswer, _) = OfflineDemo.step(answering: single) else {
            Issue.record("no answer")
            return
        }
        #expect(ModelVerification.checkProposal(singleAnswer, request: ModelVerification.proposalRequest()))
    }

    @Test("Stored results from before numbered highlights, or unreadable ones, verify nothing")
    func storedCapabilities() throws {
        let legacy = #"{"structuredProposals":{"verified":{"on":0}},"imageInput":{"unverified":{}},"outputMode":"nativeSchema"}"#
        let decoded = try JSONDecoder().decode(ModelCapabilities.self, from: Data(legacy.utf8))
        #expect(decoded.structuredProposals.isVerified)
        #expect(decoded.numberedHighlights == .unverified)
        let garbled = legacy.replacingOccurrences(of: #""outputMode""#, with: #""numberedHighlights":"yes","outputMode""#)
        #expect(try JSONDecoder().decode(ModelCapabilities.self, from: Data(garbled.utf8)).numberedHighlights == .unverified)
        let verified = ModelCapabilities(structuredProposals: .verified(on: Date(timeIntervalSince1970: 5)),
                                         numberedHighlights: .verified(on: Date(timeIntervalSince1970: 6)))
        #expect(try JSONDecoder().decode(ModelCapabilities.self, from: JSONEncoder().encode(verified)) == verified)
    }
}

/// The opt-in numbered step of a user-initiated model test, over the
/// production accounts, adapter and validator with a scripted transport.
@Suite("Numbered highlights: model test")
struct NumberedHighlightVerificationTests {
    private let syntheticKey = "sk-synthetic-ABCDEFGHIJKLMNOP0123456789"

    /// Answers proposal checks with `proposal`, the numbered check with
    /// `numbered` (or a format rejection when nil) and image checks with green.
    private func transport(proposal: String = ProposalFixtures.focusSearch, numbered: String?) -> ScriptedTransport {
        ScriptedTransport { request throws(ProviderFailure) in
            let body = String(decoding: request.httpBody ?? Data(), as: UTF8.self)
            if body.contains("input_image") { return HTTPFixtures.completed(text: #"{"color":"green"}"#) }
            guard body.contains("walk me through") else { return HTTPFixtures.completed(text: proposal) }
            guard let numbered else {
                return HTTPFixtures.json(["error": ["type": "invalid_request_error", "param": "text.format"]], status: 400)
            }
            return HTTPFixtures.completed(text: numbered)
        }
    }

    private func verify(_ transport: ScriptedTransport, includeNumbered: Bool = true,
                        includeImage: Bool = false) async throws -> (ModelVerificationReport, ModelCapabilities) {
        let accounts = ProviderAccounts(preferences: InMemoryPreferences(), secrets: InMemorySecretStore(), transport: transport,
                                        clock: ManualProviderClock(), browser: { _ in false },
                                        callbackListener: { () throws(ProviderFailure) in throw .cancelled },
                                        jwks: StaticKeys(available: []))
        let connection = try await accounts.addAPIKeyConnection(label: "Key", apiKey: syntheticKey)
        let model = try #require(ModelID("m"))
        await accounts.select(connection.id, model: model)
        let report = try await accounts.verifyReporting(connection.id, model: model, includeImage: includeImage,
                                                        outputMode: .nativeSchema, includeNumbered: includeNumbered)
        let stored = try #require(await accounts.snapshot.selection?.capabilities)
        return (report, stored)
    }

    private static let ordered = #"{"kind":"highlight","element_id":["e1","e2"],"direction":null,"region":null,"text_ref":null,"message":"1, 2"}"#

    @Test("A correct ordered answer verifies numbered highlights next to proposals and images")
    func passes() async throws {
        let transport = transport(numbered: Self.ordered)
        let (report, stored) = try await verify(transport, includeImage: true)
        #expect(report.proposal == .passed && report.numbered == .passed && report.image == .passed)
        #expect(stored.numberedHighlights.isVerified && stored.structuredProposals.isVerified && stored.imageInput.isVerified)
        #expect(transport.requests.count == 3)
    }

    @Test("A wrong answer or a rejected schema only keeps Guide to single targets", arguments: [
        (Optional(ProposalFixtures.json(kind: "highlight", element: "e1")), ModelVerificationOutcome.invalidAnswer),
        (Optional(#"{"kind":"highlight","element_id":["e2","e1"],"direction":null,"region":null,"text_ref":null,"message":""}"#),
         .invalidAnswer),
        (Optional("not json"), .invalidAnswer),
        (nil, .formatUnsupported),
    ])
    func failsSafely(answer: String?, outcome: ModelVerificationOutcome) async throws {
        let (report, stored) = try await verify(transport(numbered: answer), includeImage: true)
        #expect(report.proposal == .passed && report.image == .passed)
        #expect(report.numbered == outcome)
        #expect(stored.numberedHighlights == .unsupported)
        #expect(stored.structuredProposals.isVerified && stored.imageInput.isVerified)
    }

    @Test("Skipped unless asked, and never sent after a failed proposal step")
    func skipped() async throws {
        let notAsked = transport(numbered: Self.ordered)
        let (report, stored) = try await verify(notAsked, includeNumbered: false)
        #expect(report.numbered == nil && stored.numberedHighlights == .unverified)
        #expect(notAsked.requests.count == 1)

        let failing = transport(proposal: ProposalFixtures.json(kind: "done"), numbered: Self.ordered)
        let (failed, after) = try await verify(failing)
        #expect(failed.proposal == .invalidAnswer && failed.numbered == nil)
        #expect(after.numberedHighlights == .unverified)
        #expect(failing.requests.count == 1)
    }
}
