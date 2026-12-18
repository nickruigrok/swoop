import CSwoopCore
import CoreGraphics
import Foundation
import Testing
@testable import SwoopKit

@Suite("Command engine bridge")
struct CommandEngineTests {
    @Test("The linked core speaks the command ABI this app was built for")
    func abiVersion() throws {
        #expect(CommandEngine.linkedABIVersion == CommandEngine.expectedABIVersion)
        #expect(CommandEngine.expectedABIVersion == 10)
        _ = try CommandEngine()
    }

    @Test("Swift tags match the header")
    func tags() {
        #expect(CommandEffect.ended.rawValue == UInt32(SWOOP_CMD_EFFECT_ENDED))
        #expect(CommandState.interrupted.rawValue == UInt32(SWOOP_CMD_STATE_INTERRUPTED))
        #expect(CommandReason.valueUnreadable.rawValue == UInt32(SWOOP_CMD_REASON_VALUE_UNREADABLE))
        #expect(CommandReason.providerMissingCredentials.rawValue
                == UInt32(SWOOP_CMD_REASON_PROVIDER_BASE) + UInt32(SWOOP_CMD_PROVIDER_MISSING_CREDENTIALS))
        #expect(CommandAction.insertText.rawValue == UInt32(SWOOP_CMD_ACTION_INSERT_TEXT))
        #expect(CommandCleanup.discardApproval.rawValue == UInt32(SWOOP_CMD_CLEANUP_DISCARD_APPROVAL))
        #expect(CommandDecisionFlags.uncertainEffect.rawValue == UInt32(SWOOP_CMD_FLAG_UNCERTAIN_EFFECT))
        #expect(CommandProviderFailure.missingCredentials.rawValue == UInt32(SWOOP_CMD_PROVIDER_MISSING_CREDENTIALS))
        #expect(AccessibilityRole.scrollArea.rawValue == UInt32(SWOOP_CMD_ROLE_SCROLL_AREA))
        #expect(AccessibilityRole.checkBox.rawValue == UInt32(SWOOP_CMD_ROLE_CHECK_BOX))
        #expect(AccessibilityRole.radioButton.rawValue == UInt32(SWOOP_CMD_ROLE_RADIO_BUTTON))
        #expect(AccessibilityRole.link.rawValue == UInt32(SWOOP_CMD_ROLE_LINK))
        #expect(AccessibilityRole.tab.rawValue == UInt32(SWOOP_CMD_ROLE_TAB))
        #expect(AccessibilityRole.toggleSwitch.rawValue == UInt32(SWOOP_CMD_ROLE_SWITCH))
        #expect(AccessibilityActions.insertText.rawValue == UInt32(SWOOP_CMD_ACTIONS_INSERT_TEXT))
        #expect(AccessibilityActions.press.rawValue == UInt32(SWOOP_CMD_ACTIONS_PRESS))
        #expect(CommandAction.press.rawValue == UInt32(SWOOP_CMD_ACTION_PRESS))
        #expect(CommandEngine.Proposal.Kind.press.rawValue == UInt32(SWOOP_CMD_PROPOSAL_PRESS))
        #expect(ObservedInputDestination.unknown.rawValue == UInt32(SWOOP_CMD_DESTINATION_UNKNOWN))
    }

    @Test("Decisions decode; an unknown tag is rejected instead of acted on")
    func decoding() throws {
        var raw = SwoopCommandDecision()
        raw.effect = UInt32(SWOOP_CMD_EFFECT_HIGHLIGHT)
        raw.reason = UInt32(SWOOP_CMD_REASON_LOCATED)
        raw.state = UInt32(SWOOP_CMD_STATE_READY)
        raw.mode = UInt32(SWOOP_CMD_MODE_GUIDE)
        raw.flags = UInt32(SWOOP_CMD_FLAG_HAS_BOUNDS)
        raw.bounds = SwoopCommandRect(x: 1, y: 2, width: 3, height: 4)
        raw.deadline_ns = UInt64.max
        raw.capability = UInt32.max
        let decision = try CommandEngine.decision(raw)
        #expect(decision.effect == .highlight)
        #expect(decision.bounds == CGRect(x: 1, y: 2, width: 3, height: 4))
        #expect(decision.deadline == nil)
        #expect(decision.capability == nil)
        #expect(decision.flags.isEmpty)

        raw.effect = 99
        #expect(throws: CommandEngineError.unknownValue(field: "effect", value: 99)) { try CommandEngine.decision(raw) }
        raw.effect = UInt32(SWOOP_CMD_EFFECT_NONE)
        raw.flags = 1 << 20
        #expect(throws: CommandEngineError.self) { try CommandEngine.decision(raw) }
    }

    @Test("Requests outside a session are refused by the core")
    func invalidState() throws {
        let engine = try CommandEngine()
        #expect(throws: CommandEngineError.invalidState) { try engine.submitRequest("focus search", source: .typed, now: 1) }
        let stopped = try engine.stop(now: 2)
        #expect(stopped.effect == .ended)
        #expect(try engine.current().state == .inactive)
    }

    @Test("The literal is copied out byte for byte only while current")
    func literalCopy() throws {
        let engine = try CommandEngine()
        var capabilities = CapabilitySnapshot()
        for capability in Capability.allCases { capabilities[capability] = .available }
        _ = try engine.setCapabilities(capabilities, now: 1)
        _ = try engine.start(sessionID: 1, targetID: 1, now: 2)
        _ = try engine.setMode(.act, now: 3)
        let query = try engine.submitRequest("type  héllo wörld ", source: .typed, now: 4)
        #expect(query.effect == .queryElements)
        let field = AccessibilityElement(id: 7, parentID: 0, role: .textField, actions: [.focus, .insertText], isEnabled: true,
                                         isVisible: true, isSecure: false, bounds: CGRect(x: 0, y: 0, width: 10, height: 10), label: "Name")
        let snapshot = AccessibilitySnapshot(scopeID: 1, generation: query.generation, observationSequence: 1, geometryRevision: 0,
                                             focus: .element(7), incompleteness: [], elements: [field])
        let facts = try engine.submitElements(snapshot, requestID: query.requestID, generation: query.generation, now: 5)
        #expect(facts.effect == .readFacts)
        #expect(try engine.text(for: facts.requestID) == "héllo wörld")
        #expect(try engine.text(for: 9_999) == nil)
    }

    @Test("A link label the provider is never shown is never ranked by in a crowded window")
    func withheldLinkLabelsAreNotRanked() throws {
        let link: UInt64 = 300
        func supplied(_ linkLabel: String) throws -> [UInt64] {
            let engine = try CommandEngine()
            var capabilities = CapabilitySnapshot()
            for capability in Capability.allCases { capabilities[capability] = .available }
            _ = try engine.setCapabilities(capabilities, now: 1)
            _ = try engine.start(sessionID: 1, targetID: 1, now: 2)
            _ = try engine.setRemote(connectionID: 1, modelID: 1, available: true, supportsImages: false, now: 3)
            _ = try engine.setConsent(connectionID: 1, modelID: 1, text: true, images: false, now: 4)
            let query = try engine.submitRequest("show me the reset page private-token", source: .typed, modelFirst: true, now: 5)
            #expect(query.effect == .queryElements)
            func element(_ id: UInt64, _ role: AccessibilityRole, _ actions: AccessibilityActions, _ label: String) -> AccessibilityElement {
                AccessibilityElement(id: id, parentID: 0, role: role, actions: actions, isEnabled: true, isVisible: true, isSecure: false,
                                     bounds: CGRect(x: 0, y: Double(id), width: 10, height: 10), label: label)
            }
            // More actionable, unnamed buttons than fit, then the link.
            let elements = (100..<164).map { element($0, .button, [.focus, .press], "Decoration") } + [element(link, .link, [], linkLabel)]
            let snapshot = AccessibilitySnapshot(scopeID: 1, generation: query.generation, observationSequence: 1, geometryRevision: 0,
                                                 focus: .unknown, incompleteness: [], elements: elements)
            let d = try engine.submitElements(snapshot, requestID: query.requestID, generation: query.generation, now: 6)
            #expect(d.effect == .preparePayload)
            #expect(d.flags.contains(.partialElements), "a label left out never makes the snapshot incomplete by itself")
            return try engine.candidates()
        }
        for label in ["Reset page", "RESET  page?", "page private-token", "(reset)"] {
            #expect(try supplied(label).first == link, "a caption the goal names ranks first: \(label)")
        }
        // Each would be named by its words alone, ahead of every button.
        for label in ["//reset/page/private-token", "reset/page?private=token", "reset.page/private-token", "[reset]:page/private-token",
                      "reset@page.private-token.", "reset.page:private-token"] {
            #expect(try supplied(label) == Array(100..<164), "ranked as unnamed: \(label)")
        }
    }
}

@Suite("Remote payload mapping")
struct CommandRemotePayloadTests {
    private func element(_ id: UInt64, _ role: AccessibilityRole, _ label: String?, _ actions: AccessibilityActions, secure: Bool = false) -> AccessibilityElement {
        AccessibilityElement(id: id, parentID: 0, role: role, actions: actions, isEnabled: true, isVisible: true, isSecure: secure,
                             bounds: CGRect(x: 0, y: 0, width: 10, height: 10), label: label)
    }

    @Test("Candidates become e1…eN in order, with offered operations; references map back to 1-based refs")
    func elements() {
        let elements: [UInt64: AccessibilityElement] = [
            10: element(10, .searchField, "Search", [.focus, .insertText]),
            11: element(11, .menuButton, "Filters", [.focus, .openMenu]),
            12: element(12, .scrollArea, nil, [.scroll]),
        ]
        let payload = CommandRemotePayload(request: "do it", candidates: [11, 10, 12], elements: elements, image: nil)
        #expect(payload.draft.elements.map(\.id) == ["e1", "e2", "e3"])
        #expect(payload.draft.elements[0].role == "menuButton")
        #expect(payload.draft.elements[0].actions == [.highlight, .focus, .openMenu])
        #expect(payload.draft.elements[1].actions == [.highlight, .focus, .insertUserText])
        #expect(payload.draft.elements[2].actions == [.highlight, .scroll])

        let proposal = ProviderProposal(requestID: ProviderRequestID(), generation: ProviderGeneration(1),
                                        action: .openMenu(elementID: "e1"), explanation: "")
        let mapped = payload.proposal(for: proposal, requestID: 5, generation: 6)
        #expect(mapped.kind == .openMenu)
        #expect(mapped.elementReference == 1)
        #expect(mapped.requestID == 5 && mapped.generation == 6)
    }

    @Test("User text is each quoted segment, as a UTF-8 byte range of the request")
    func quotedText() {
        let request = #"type “café crème” then "42" and "" and "unterminated"#
        let payload = CommandRemotePayload(request: request, candidates: [], elements: [:], image: nil)
        #expect(payload.draft.userTexts.map(\.text) == ["café crème", "42"])
        let bytes = Array(request.utf8)
        for reference in payload.draft.userTexts {
            let range = payload.textRanges[reference.id]!
            #expect(String(decoding: bytes[Int(range.lowerBound)..<Int(range.upperBound)], as: UTF8.self) == reference.text)
        }
        let proposal = ProviderProposal(requestID: ProviderRequestID(), generation: ProviderGeneration(1),
                                        action: .insertUserText(elementID: "e9", textReference: "t2"), explanation: "")
        let mapped = payload.proposal(for: proposal, requestID: 1, generation: 1)
        #expect(mapped.text == payload.textRanges["t2"])
        #expect(mapped.elementReference == UInt32.max, "an unknown element stays unknown for the core to reject")
    }

    @Test("Unquoted spans map back to the request's own byte range only with the opt-in")
    func unquotedText() {
        let request = #"put hello in the "search" box"#
        let elements: [UInt64: AccessibilityElement] = [10: element(10, .searchField, "Search", [.focus, .insertText])]
        let off = CommandRemotePayload(request: request, candidates: [10], elements: elements, image: nil)
        let on = CommandRemotePayload(request: request, candidates: [10], elements: elements, image: nil, allowsUnquotedText: true)
        #expect(!off.allowsUnquotedText && !off.draft.allowsInstructionText)
        #expect(on.allowsUnquotedText && on.draft.allowsInstructionText)
        // Quoted references are identical either way.
        #expect(on.draft.userTexts == off.draft.userTexts && on.textRanges == off.textRanges)
        #expect(on.draft.userTexts.map(\.text) == ["search"])

        func mapped(_ payload: CommandRemotePayload, _ range: Range<Int>) -> CommandEngine.Proposal {
            payload.proposal(for: ProviderProposal(requestID: ProviderRequestID(), generation: ProviderGeneration(1),
                                                   action: .insertInstructionText(elementID: "e1", utf8Range: range),
                                                   explanation: ""), requestID: 1, generation: 1)
        }
        let accepted = mapped(on, 4..<9)
        #expect(accepted.kind == .insertUserText && accepted.elementReference == 1)
        #expect(accepted.text == 4..<9)
        #expect(String(decoding: Array(request.utf8)[4..<9], as: UTF8.self) == "hello")

        // Without the opt-in, or for a range this request cannot supply, the core gets a range it rejects.
        #expect(mapped(off, 4..<9).text == CommandRemotePayload.invalidTextRange)
        for bad in [4..<4, 0..<(request.utf8.count + 1), 3..<4, 100..<200] {
            #expect(mapped(on, bad).text == CommandRemotePayload.invalidTextRange, "\(bad)")
        }
        let accented = CommandRemotePayload(request: "type café now", candidates: [10], elements: elements, image: nil,
                                            allowsUnquotedText: true)
        #expect(mapped(accented, 5..<9).text == CommandRemotePayload.invalidTextRange, "splits é")
        #expect(mapped(accented, 5..<10).text == 5..<10)
        let bidi = CommandRemotePayload(request: "type a\u{202E}b now", candidates: [10], elements: elements, image: nil,
                                        allowsUnquotedText: true)
        #expect(mapped(bidi, 5..<10).text == CommandRemotePayload.invalidTextRange, "text Swoop won't type")
    }

    @Test("Explanations are display-only, stripped of control characters and capped at 500 bytes")
    func explanation() {
        #expect(CommandRemotePayload.explanation("ok\u{202E}\n") == "ok")
        let long = String(repeating: "é", count: 400)
        let capped = CommandRemotePayload.explanation(long)
        #expect(capped.utf8.count == 500)
        #expect(capped.allSatisfy { $0 == "é" })
    }

    /// A real label: the zero-width joiners in the family emoji are format
    /// characters, which Accessibility accepts and provider validation does not.
    static let joinedLabel = "Family \u{1F468}\u{200D}\u{1F469}\u{200D}\u{1F467}"

    @Test("A label the provider would reject is left out, not altered; the request stays valid and its button can't be pressed")
    func unusableLabels() throws {
        #expect(AccessibilityClassifier.label(from: [Self.joinedLabel], maximumBytes: 512) == Self.joinedLabel,
                "Accessibility can report this label")
        let longest = String(repeating: "a", count: ProviderRequestLimits.elementLabelCharacters)
        let tooLong = longest + "a"
        let emoji = "Caf\u{E9} \u{2615}\u{FE0F}"
        let elements: [UInt64: AccessibilityElement] = [
            10: element(10, .button, Self.joinedLabel, [.focus, .press]),
            11: element(11, .button, tooLong, [.press]),
            12: element(12, .button, "   ", [.press]),
            13: element(13, .button, "", [.press]),
            14: element(14, .button, "Save", [.press]),
            15: element(15, .button, longest, [.press]),
            16: element(16, .textField, Self.joinedLabel, [.focus, .insertText]),
            17: element(17, .button, emoji, [.press]),
        ]
        let payload = CommandRemotePayload(request: "press it", candidates: Array(10...17), elements: elements, image: nil,
                                           mode: .act, focus: .element(16))
        let described = payload.draft.elements
        #expect(described.map(\.label) == [nil, nil, nil, nil, "Save", longest, nil, emoji])
        #expect(described[0].actions == [.highlight, .focus], "no press for a label the model can't see")
        #expect(described[1].actions == [.highlight] && described[2].actions == [.highlight] && described[3].actions == [.highlight])
        #expect(described[4].actions.contains(.press) && described[5].actions.contains(.press) && described[7].actions.contains(.press))
        #expect(described[6].actions == [.highlight, .insertUserText], "other operations are still offered")
        #expect(payload.elementReferences.count == 8, "every candidate is still described")
        #expect(Result { () throws(ProviderFailure) in try payload.draft.validate() }.failure == nil)

        // The model cannot press the button it could not see named.
        let request = ProviderRequest(id: ProviderRequestID(), generation: ProviderGeneration(1), draft: payload.draft)
        for id in ["e1", "e2", "e3", "e4"] {
            let press = ScriptedRemote.proposal("press", element: id)
            #expect(Result { () throws(ProviderFailure) in try ProposalValidator.validate(press, for: request) }.failure
                == .invalidResponse(.actionNotOffered), "\(id)")
        }
        let pressSave = try ProposalValidator.validate(ScriptedRemote.proposal("press", element: "e5"), for: request)
        #expect(payload.proposal(for: pressSave, requestID: 1, generation: 1).elementReference == 5)
    }

    @Test("Provider validation of labels stays strict: nothing is normalized to fit")
    func strictLabelValidation() {
        func failure(_ label: String) -> ProviderFailure? {
            let draft = ProviderRequestDraft(instruction: "x", elements: [ProposalElement(id: "e1", role: "button", label: label, actions: [])])
            return Result { () throws(ProviderFailure) in try draft.validate() }.failure
        }
        #expect(failure(Self.joinedLabel) == .invalidRequest(.elements))
        #expect(failure("a\u{0}b") == .invalidRequest(.elements))
        #expect(failure(String(repeating: "a", count: ProviderRequestLimits.elementLabelCharacters + 1)) == .invalidRequest(.elements))
        #expect(failure(String(repeating: "a", count: ProviderRequestLimits.elementLabelCharacters)) == nil)
        #expect(!ProviderRequestDraft.isDescribableLabel(Self.joinedLabel))
    }

    @Test("Verified outcomes name only a described label and always fit the provider's rules")
    func verifiedOutcomes() {
        func outcome(_ action: CommandAction, _ element: AccessibilityElement?,
                     direction: AccessibilityScrollDirection? = nil) -> String? {
            CommandRemotePayload.verifiedOutcome(action, direction: direction, element: element)
        }
        #expect(outcome(.focus, element(1, .searchField, "Search", [.focus])) == #"focus searchField "Search": verified"#)
        #expect(outcome(.focus, element(1, .textField, Self.joinedLabel, [.focus])) == "focus textField: verified")
        #expect(outcome(.focus, element(1, .button, "   ", [.focus])) == "focus button: verified")
        #expect(outcome(.focus, element(1, .textField, "Password", [.focus], secure: true)) == "focus textField: verified")
        #expect(outcome(.scroll, element(1, .scrollArea, nil, [.scroll]), direction: .down) == "scroll down scrollArea: verified")
        #expect(outcome(.focus, nil) == "focus other: verified")
        let long = outcome(.openMenu, element(1, .menuButton, String(repeating: "a", count: 256), [.openMenu]))
        #expect(long?.hasPrefix(#"openMenu menuButton "aaa"#) == true)
        #expect((long?.count ?? .max) <= ProviderRequestLimits.priorOutcomeCharacters)

        let outcomes = [
            outcome(.focus, element(1, .textField, Self.joinedLabel, [.focus])),
            outcome(.focus, element(1, .textField, String(repeating: "\u{200D}", count: 300), [.focus])),
            long,
        ].compactMap { $0 }
        #expect(outcomes.count == 3)
        let draft = ProviderRequestDraft(instruction: "x", priorOutcomes: outcomes)
        #expect(Result { () throws(ProviderFailure) in try draft.validate() }.failure == nil)
    }

    @Test("Provider failures map to the core's codes")
    func failures() {
        #expect(CommandRemotePayload.failureCode(.timedOut) == .timeout)
        #expect(CommandRemotePayload.failureCode(.network(offline: true)) == .offline)
        #expect(CommandRemotePayload.failureCode(.notSignedIn) == .missingCredentials)
        #expect(CommandRemotePayload.failureCode(.invalidResponse(.unknownElement)) == .invalidResponse)
        #expect(CommandRemotePayload.failureCode(.superseded) == .cancelled)
    }
}

@Suite("Submitting a field: bridge and payload")
struct ConfirmFieldBridgeTests {
    private func element(_ id: UInt64, _ role: AccessibilityRole, _ label: String, _ actions: AccessibilityActions,
                         secure: Bool = false) -> AccessibilityElement {
        AccessibilityElement(id: id, parentID: 0, role: role, actions: actions, isEnabled: true, isVisible: true, isSecure: secure,
                             bounds: CGRect(x: 0, y: 0, width: 10, height: 10), label: label)
    }

    @Test("Swift tags match the header")
    func tags() {
        #expect(CommandAction.confirmField.rawValue == UInt32(SWOOP_CMD_ACTION_CONFIRM_FIELD))
        #expect(AccessibilityActions.confirm.rawValue == UInt32(SWOOP_CMD_ACTIONS_CONFIRM))
        #expect(CommandEngine.Proposal.Kind.confirmField.rawValue == UInt32(SWOOP_CMD_PROPOSAL_CONFIRM_FIELD))
        #expect(CommandAction.confirmField.factsContent == .value)
        #expect(AccessibilityFactsContent.needed(for: .confirmField) == .value)
        #expect(NativePrimitive.confirmField.requiredAction == .confirm)
        #expect(ProposalSchema.kinds.contains("confirmField"))
    }

    @Test("Submission is offered only for the focused, non-secure single-line field that lists it")
    func offered() {
        let elements: [UInt64: AccessibilityElement] = [
            10: element(10, .textField, "Message", [.focus, .insertText, .confirm]),
            11: element(11, .searchField, "Search", [.focus, .confirm]),
            12: element(12, .textArea, "Notes", [.focus, .insertText, .confirm]),
            13: element(13, .textField, "Password", [.focus, .confirm], secure: true),
            14: element(14, .textField, "Name", [.focus, .insertText]),
        ]
        func offered(focus: UInt64?) -> [Set<ProposalElementAction>] {
            CommandRemotePayload(request: "send it", candidates: [10, 11, 12, 13, 14], elements: elements, image: nil,
                                 focus: focus.map(AccessibilityFocus.element) ?? .unknown).draft.elements.map(\.actions)
        }
        #expect(offered(focus: 10)[0] == [.highlight, .focus, .insertUserText, .confirmField])
        #expect(offered(focus: 10)[1...].allSatisfy { !$0.contains(.confirmField) })
        #expect(offered(focus: 11)[1].contains(.confirmField))
        #expect(offered(focus: nil).allSatisfy { !$0.contains(.confirmField) })
        #expect(!offered(focus: 12)[2].contains(.confirmField), "a text area")
        #expect(offered(focus: 13)[3] == [.highlight], "a secure field")
        #expect(!offered(focus: 14)[4].contains(.confirmField), "not listed")
    }

    @Test("A submission proposal maps to the core kind with only its element")
    func mapping() {
        let elements: [UInt64: AccessibilityElement] = [10: element(10, .textField, "Message", [.focus, .confirm])]
        let payload = CommandRemotePayload(request: "send it", candidates: [10], elements: elements, image: nil, focus: .element(10))
        func mapped(_ id: String) -> CommandEngine.Proposal {
            payload.proposal(for: ProviderProposal(requestID: ProviderRequestID(), generation: ProviderGeneration(1),
                                                   action: .confirmField(elementID: id), explanation: ""), requestID: 3, generation: 4)
        }
        let p = mapped("e1")
        #expect(p.kind == .confirmField && p.elementReference == 1)
        #expect(p.text == nil && p.direction == nil && p.rect == nil)
        #expect(mapped("e9").elementReference == UInt32.max, "an unknown element stays unknown for the core to reject")
    }
}
