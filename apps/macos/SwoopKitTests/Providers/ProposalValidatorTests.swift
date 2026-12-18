import Foundation
import Testing
@testable import SwoopKit

@Suite("Proposal validation")
struct ProposalValidatorTests {
    let request = ProposalFixtures.request()

    private func validate(_ text: String, request: ProviderRequest? = nil) -> Result<ProviderProposal, ProviderFailure> {
        Result { () throws(ProviderFailure) in try ProposalValidator.validate(text, for: request ?? self.request) }
    }

    @Test("Accepts every allowed kind with its exact fields")
    func acceptsAllowedKinds() throws {
        let cases: [(String, ProviderProposal.Action)] = [
            (ProposalFixtures.json(kind: "highlight", element: "e2"), .highlight(.element("e2"))),
            (ProposalFixtures.json(kind: "focus", element: "e1"), .focus(elementID: "e1")),
            (ProposalFixtures.json(kind: "scroll", direction: "down"), .scroll(elementID: nil, direction: .down)),
            (ProposalFixtures.json(kind: "scroll", element: "e3", direction: "up"), .scroll(elementID: "e3", direction: .up)),
            (ProposalFixtures.json(kind: "openMenu", element: "e2"), .openMenu(elementID: "e2")),
            (ProposalFixtures.json(kind: "insertUserText", element: "e1", textRef: "t1"),
             .insertUserText(elementID: "e1", textReference: "t1")),
            (ProposalFixtures.json(kind: "clarify", message: "Which search field?"), .clarify(question: "Which search field?")),
            (ProposalFixtures.json(kind: "done"), .done),
            (ProposalFixtures.json(kind: "unsupported"), .unsupported),
        ]
        for (text, expected) in cases {
            let proposal = try validate(text).get()
            #expect(proposal.action == expected)
            #expect(proposal.requestID == request.id)
            #expect(proposal.generation == request.generation)
        }
    }

    @Test("Rejects malformed, unknown, missing and oversized output")
    func rejectsShape() {
        let valid = ProposalFixtures.focusSearch
        #expect(validate("{").failure == .invalidResponse(.malformedJSON))
        #expect(validate("[]").failure == .invalidResponse(.unexpectedShape))
        #expect(validate(valid.replacingOccurrences(of: "\"kind\"", with: "\"tool\":\"shell\",\"kind\"")).failure
            == .invalidResponse(.unknownField))
        #expect(validate(#"{"kind":"done","message":""}"#).failure == .invalidResponse(.missingField))
        #expect(validate(ProposalFixtures.json(kind: "click", element: "e2")).failure == .invalidResponse(.invalidValue))
        #expect(validate(ProposalFixtures.json(kind: "done", message: String(repeating: "x", count: 281))).failure
            == .invalidResponse(.invalidValue))
        #expect(validate(String(repeating: " ", count: 9_000) + valid).failure == .invalidResponse(.tooLarge))
        #expect(validate(ProposalFixtures.json(kind: "done", message: "line\u{7}bell")).failure == .invalidResponse(.invalidValue))
    }

    @Test("Only one unambiguous JSON object can become a proposal")
    func ambiguousReplies() throws {
        let valid = ProposalFixtures.focusSearch
        for reply in [
            "Here is the proposal: " + valid, valid + valid, "```json\n" + valid + "\n```",
            String(valid.dropLast()) + ", \n}",
            valid.replacingOccurrences(of: #""kind""#, with: #""k\u0069nd":"focus","kind""#),
        ] {
            #expect(validate(reply).failure == .invalidResponse(.malformedJSON))
        }
        let region = #"{"kind":"highlight","element_id":null,"direction":null,"text_ref":null,"message":"","region":{"x":0,"x":0.1,"y":0,"width":0.5,"height":0.5}}"#
        let image = ProposalFixtures.request(image: ProposalFixtures.syntheticImage)
        #expect(validate(region, request: image).failure == .invalidResponse(.malformedJSON))
        let message = #"Search: "A: B", path C:\folder, }"#
        let proposal = try validate(ProposalFixtures.json(kind: "clarify", message: message)).get()
        #expect(proposal.action == .clarify(question: message))
    }

    @Test("Names only supplied elements, offered actions and supplied text references")
    func rejectsUnsuppliedReferences() {
        #expect(validate(ProposalFixtures.json(kind: "focus", element: "e9")).failure == .invalidResponse(.unknownElement))
        #expect(validate(ProposalFixtures.json(kind: "openMenu", element: "e1")).failure == .invalidResponse(.actionNotOffered))
        #expect(validate(ProposalFixtures.json(kind: "focus", element: "e2")).failure == .invalidResponse(.actionNotOffered))
        #expect(validate(ProposalFixtures.json(kind: "insertUserText", element: "e1", textRef: "t2")).failure
            == .invalidResponse(.unknownTextReference))
        #expect(validate(ProposalFixtures.json(kind: "insertUserText", element: "e2", textRef: "t1")).failure
            == .invalidResponse(.actionNotOffered))
        #expect(validate(ProposalFixtures.json(kind: "insertUserText", element: "e1")).failure
            == .invalidResponse(.missingField))
    }

    @Test("Rejects field combinations a kind does not use")
    func rejectsExtraFields() {
        #expect(validate(ProposalFixtures.json(kind: "focus", element: "e1", direction: "up")).failure
            == .invalidResponse(.invalidValue))
        #expect(validate(ProposalFixtures.json(kind: "done", element: "e1")).failure == .invalidResponse(.invalidValue))
        #expect(validate(ProposalFixtures.json(kind: "clarify", textRef: "t1", message: "?")).failure
            == .invalidResponse(.invalidValue))
        #expect(validate(ProposalFixtures.json(kind: "clarify", message: "  ")).failure == .invalidResponse(.missingField))
        #expect(validate(ProposalFixtures.json(kind: "scroll", direction: "left")).failure == .invalidResponse(.invalidValue))
        #expect(validate(ProposalFixtures.json(kind: "scroll")).failure == .invalidResponse(.missingField))
    }

    @Test("Image regions need a supplied image and finite bounds inside it")
    func imageRegions() throws {
        let region = ["x": 0.25, "y": 0.5, "width": 0.5, "height": 0.25]
        #expect(validate(ProposalFixtures.json(kind: "highlight", region: region)).failure
            == .invalidResponse(.regionWithoutImage))

        let withImage = ProposalFixtures.request(image: ProposalFixtures.syntheticImage)
        let proposal = try validate(ProposalFixtures.json(kind: "highlight", region: region), request: withImage).get()
        #expect(proposal.action == .highlight(.imageRegion(NormalizedImageRect(x: 0.25, y: 0.5, width: 0.5, height: 0.25)!)))

        for bad in [["x": 0.8, "y": 0, "width": 0.5, "height": 0.1], ["x": -0.1, "y": 0, "width": 0.5, "height": 0.1],
                    ["x": 0, "y": 0, "width": 0, "height": 0.1]] {
            #expect(validate(ProposalFixtures.json(kind: "highlight", region: bad), request: withImage).failure
                == .invalidResponse(.invalidValue))
        }
        #expect(validate(ProposalFixtures.json(kind: "highlight", element: "e1", region: region), request: withImage).failure
            == .invalidResponse(.invalidValue))
        let booleanRegion = #"{"kind":"highlight","element_id":null,"direction":null,"text_ref":null,"message":"","#
            + #""region":{"x":true,"y":0,"width":0.5,"height":0.5}}"#
        #expect(validate(booleanRegion, request: withImage).failure == .invalidResponse(.invalidValue))
        let extraRegionField = #"{"kind":"highlight","element_id":null,"direction":null,"text_ref":null,"message":"","#
            + #""region":{"x":0,"y":0,"width":0.5,"height":0.5,"click":true}}"#
        #expect(validate(extraRegionField, request: withImage).failure == .invalidResponse(.unknownField))
    }
}

// MARK: Unquoted spans of the instruction

@Suite("Proposal validation: unquoted instruction text")
struct UnquotedInstructionTextTests {
    static let instruction = "put hello in the search box"

    private func request(_ instruction: String = Self.instruction, allows: Bool = true,
                         userTexts: [UserTextReference] = []) -> ProviderRequest {
        ProviderRequest(id: ProviderRequestID(), generation: ProviderGeneration(1),
                        draft: ProviderRequestDraft(instruction: instruction, elements: ProposalFixtures.elements,
                                                    userTexts: userTexts, allowsInstructionText: allows))
    }

    private func insert(_ textRef: String?, element: String = "e1", in request: ProviderRequest)
        -> Result<ProviderProposal, ProviderFailure> {
        let text = ProposalFixtures.json(kind: "insertUserText", element: element, textRef: textRef)
        return Result { () throws(ProviderFailure) in try ProposalValidator.validate(text, for: request) }
    }

    @Test("Without the opt-in a literal reference is an unknown ID, exactly as before")
    func requiresOptIn() {
        let off = request(allows: false)
        #expect(insert("literal:hello", in: off).failure == .invalidResponse(.unknownTextReference))
        #expect(insert("literal:" + String(repeating: "a", count: 60), in: off).failure == .invalidResponse(.invalidValue),
                "the old 64-character bound on text_ref still applies")
        let fixture = ProposalFixtures.request()
        #expect(!fixture.draft.allowsInstructionText)
        #expect(insert("literal:invoice", in: fixture).failure == .invalidResponse(.unknownTextReference))
    }

    @Test("An exact unique span resolves to its UTF-8 byte range; the model's copy is not kept")
    func resolvesExactSpan() throws {
        let proposal = try insert("literal:hello", in: request()).get()
        #expect(proposal.action == .insertInstructionText(elementID: "e1", utf8Range: 4..<9))

        let unicode = "tape “x” puis café crème 🎉 ici"
        let range = try #require(unicode.utf8.firstRange(of: "café crème 🎉".utf8))
        let start = unicode.utf8.distance(from: unicode.utf8.startIndex, to: range.lowerBound)
        let end = unicode.utf8.distance(from: unicode.utf8.startIndex, to: range.upperBound)
        #expect(try insert("literal:café crème 🎉", in: request(unicode)).get().action
            == .insertInstructionText(elementID: "e1", utf8Range: start..<end))

        // Quoted references are unchanged alongside the opt-in.
        let quoted = request(#"type "abc" and hello"#, userTexts: [UserTextReference(id: "t1", text: "abc")])
        #expect(try insert("t1", in: quoted).get().action == .insertUserText(elementID: "e1", textReference: "t1"))
    }

    @Test("Invented, label, changed, ambiguous or partial text is rejected")
    func rejectsAnythingButTheUsersExactBytes() {
        let plain = request()
        for invented in ["literal:goodbye", "literal:Hello", "literal:HELLO", "literal:hello!", "literal:helo",
                         "literal:Search", "literal:Filters", "literal:hello in the search field",
                         "literal:hello\u{00A0}in", "literal:put hello in the search box now"] {
            #expect(insert(invented, in: plain).failure == .invalidResponse(.unknownTextReference), "\(invented)")
        }
        // The prefix itself is matched byte for byte; anything else is just an unknown ID.
        for notLiteral in ["Literal:hello", "literal :hello", "literal\u{FF1A}hello", "hello"] {
            #expect(insert(notLiteral, in: plain).failure == .invalidResponse(.unknownTextReference), "\(notLiteral)")
        }
        // More than one occurrence, overlapping ones included.
        #expect(insert("literal:hello", in: request("type hello then hello")).failure
            == .invalidResponse(.unknownTextReference))
        #expect(insert("literal:aa", in: request("type aaa")).failure == .invalidResponse(.unknownTextReference))
        // No Unicode normalization in either direction.
        let composed = "type caf\u{E9} now", decomposed = "type cafe\u{301} now"
        #expect(insert("literal:cafe\u{301}", in: request(composed)).failure == .invalidResponse(.unknownTextReference))
        #expect(insert("literal:caf\u{E9}", in: request(decomposed)).failure == .invalidResponse(.unknownTextReference))
        // Never part of a character: a base letter without its combining mark, or a lone mark.
        #expect(insert("literal:type cafe", in: request(decomposed)).failure == .invalidResponse(.unknownTextReference))
        #expect(insert("literal:\u{301} now", in: request(decomposed)).failure == .invalidResponse(.unknownTextReference))
        // Bounds and content.
        #expect(insert("literal:", in: plain).failure == .invalidResponse(.invalidValue))
        #expect(insert("literal:  ", in: request("type  x")).failure == .invalidResponse(.invalidValue))
        let long = String(repeating: "a", count: ProviderRequestLimits.userTextBytes + 1)
        #expect(insert("literal:" + long, in: request("x")).failure == .invalidResponse(.invalidValue))
        #expect(insert("literal:line\nbreak", in: plain).failure == .invalidResponse(.unknownTextReference))
    }

    @Test("Element, action and field rules are unchanged for literal references")
    func keepsOtherRules() {
        let plain = request()
        #expect(insert("literal:hello", element: "e2", in: plain).failure == .invalidResponse(.actionNotOffered))
        #expect(insert("literal:hello", element: "e9", in: plain).failure == .invalidResponse(.unknownElement))
        let focus = ProposalFixtures.json(kind: "focus", element: "e1", textRef: "literal:hello")
        #expect(Result { () throws(ProviderFailure) in try ProposalValidator.validate(focus, for: plain) }.failure
            == .invalidResponse(.invalidValue))
    }
}

extension Result {
    var failure: Failure? {
        if case .failure(let failure) = self { return failure }
        return nil
    }
}

extension ProposalValidatorTests {
    private static let pressRequest = ProviderRequest(
        id: ProviderRequestID(), generation: ProviderGeneration(4),
        draft: ProviderRequestDraft(instruction: "send it", elements: [
            ProposalElement(id: "e1", role: "button", label: "Send", actions: [.highlight, .focus, .press]),
            ProposalElement(id: "e2", role: "button", label: "Filters", actions: [.highlight, .openMenu]),
        ], userTexts: [], priorOutcomes: [], image: nil))

    @Test("Press names exactly one element that offers it, and nothing else")
    func press() throws {
        let request = Self.pressRequest
        let proposal = try validate(ProposalFixtures.json(kind: "press", element: "e1"), request: request).get()
        #expect(proposal.action == .press(elementID: "e1"))
        #expect(validate(ProposalFixtures.json(kind: "press", element: "e2"), request: request).failure == .invalidResponse(.actionNotOffered))
        #expect(validate(ProposalFixtures.json(kind: "press", element: "e9"), request: request).failure == .invalidResponse(.unknownElement))
        #expect(validate(ProposalFixtures.json(kind: "press"), request: request).failure == .invalidResponse(.missingField))
        #expect(validate(ProposalFixtures.json(kind: "press", element: "e1", direction: "down"), request: request).failure
            == .invalidResponse(.invalidValue))
        #expect(validate(ProposalFixtures.json(kind: "press", element: "e1", textRef: "t1"), request: request).failure
            == .invalidResponse(.invalidValue))
        #expect(ProposalSchema.kinds.contains("press"))
    }
}

@Suite("Submitting a field: proposal validation")
struct ConfirmFieldProposalTests {
    private func request(offering actions: Set<ProposalElementAction>) -> ProviderRequest {
        let draft = ProviderRequestDraft(instruction: "send my message",
                                         elements: [ProposalElement(id: "e1", role: "textField", label: "Message", actions: actions)])
        return ProviderRequest(id: ProviderRequestID(), generation: ProviderGeneration(1), draft: draft)
    }

    private func validate(_ text: String, _ request: ProviderRequest) -> Result<ProviderProposal, ProviderFailure> {
        Result { () throws(ProviderFailure) in try ProposalValidator.validate(text, for: request) }
    }

    @Test("Names one offered element and nothing else")
    func confirmField() throws {
        let offered = request(offering: [.highlight, .confirmField])
        #expect(try validate(ProposalFixtures.json(kind: "confirmField", element: "e1"), offered).get().action
            == .confirmField(elementID: "e1"))
        #expect(validate(ProposalFixtures.json(kind: "confirmField", element: "e1"), request(offering: [.highlight, .focus])).failure
            == .invalidResponse(.actionNotOffered))
        #expect(validate(ProposalFixtures.json(kind: "confirmField", element: "e2"), offered).failure == .invalidResponse(.unknownElement))
        #expect(validate(ProposalFixtures.json(kind: "confirmField"), offered).failure == .invalidResponse(.missingField))
        #expect(validate(ProposalFixtures.json(kind: "confirmField", element: "e1", textRef: "t1"), offered).failure
            == .invalidResponse(.invalidValue))
        #expect(validate(ProposalFixtures.json(kind: "confirmField", element: "e1", direction: "down"), offered).failure
            == .invalidResponse(.invalidValue))
        #expect(validate(ProposalFixtures.json(kind: "confirmField", element: "e1", region: ["x": 0, "y": 0, "width": 1, "height": 1]),
                         offered).failure == .invalidResponse(.invalidValue))
    }
}
