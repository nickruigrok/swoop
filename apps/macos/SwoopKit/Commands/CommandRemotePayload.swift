import CoreGraphics
import Foundation

/// Builds the provider draft for one `PREPARE_PAYLOAD` decision and maps the
/// validated provider proposal back to the command ABI. Pure: no I/O, no policy.
///
/// * Elements are exactly the engine's candidates, in order, as `e1`, `e2`, …
///   (proposal reference `n` is candidate `n`). Labels only; never values.
/// * User text the model may reference is each quoted segment of the request
///   (`"…"` or `“…”`), as `t1`, `t2`, … The core receives the byte
///   range of the request, never the model's copy of the text.
/// * Only with `allowsUnquotedText`, the model may instead name an exact,
///   unique span of the request as `literal:<span>`. The validator resolves
///   it to a byte range of the request and this payload re-checks that range
///   against its own copy of the request; the core again receives only the
///   range. Without the opt-in such a reference is rejected as unknown.
struct CommandRemotePayload: Sendable {
    /// Elements described, by provider ID.
    let elementReferences: [String: UInt32]
    /// User texts offered, by provider ID: UTF-8 byte range of the request.
    let textRanges: [String: Range<UInt32>]
    /// Whether an exact unquoted span of the request may be proposed for insertion.
    var allowsUnquotedText: Bool { draft.allowsInstructionText }
    let draft: ProviderRequestDraft

    /// `focus` is the snapshot's focused element: only that field
    /// may be offered `confirmField`.
    init(request: String, candidates: [UInt64], elements: [UInt64: AccessibilityElement], image: ApprovedImage?,
         priorOutcomes: [String] = [], allowsUnquotedText: Bool = false,
         mode: CommandMode? = nil, focus: AccessibilityFocus = .unknown, partialElements: Bool = false,
         previousExchange: PreviousExchange? = nil) {
        var described: [ProposalElement] = []
        var references: [String: UInt32] = [:]
        for (index, id) in candidates.prefix(ProviderRequestLimits.elementCount).enumerated() {
            let providerID = "e\(index + 1)"
            references[providerID] = UInt32(index + 1)
            let element = elements[id]
            // A secure (password) field is never described beyond its role:
            // no label, and nothing but a highlight may be proposed for it.
            let secure = element?.isSecure == true
            let label = element.flatMap(Self.describedLabel)
            var actions = secure ? [.highlight] : element.map { Self.offeredActions($0, focused: focus == .element(id)) } ?? [.highlight]
            let focused = focus == .element(id)
            if mode != nil {
                if focused { actions.remove(.focus) } else { actions.remove(.insertUserText) }
            }
            var item = ProposalElement(id: providerID, role: Self.roleName(element?.role), label: label, actions: actions)
            if mode != nil, let element, !secure {
                if focus != .unknown { item.focused = focused }
                let rect = element.bounds
                if rect.minX.isFinite, rect.minY.isFinite, rect.width.isFinite, rect.height.isFinite, !rect.isEmpty {
                    item.windowBounds = rect
                }
            }
            described.append(item)
        }
        var texts: [UserTextReference] = []
        var ranges: [String: Range<UInt32>] = [:]
        // Unusable quotes (blank, or text Swoop won't type) are skipped before
        // the limit applies, so they never crowd out a later usable one.
        for range in Self.quotedRanges(in: request) {
            guard texts.count < ProviderRequestLimits.userTextCount else { break }
            let bytes = Array(request.utf8)[Int(range.lowerBound)..<Int(range.upperBound)]
            let text = String(decoding: bytes, as: UTF8.self)
            guard !text.trimmingCharacters(in: .whitespaces).isEmpty,
                  AccessibilityClassifier.literalProblem(text) == nil else { continue }
            let providerID = "t\(texts.count + 1)"
            texts.append(UserTextReference(id: providerID, text: text))
            ranges[providerID] = range
        }
        elementReferences = references
        textRanges = ranges
        var draft = ProviderRequestDraft(instruction: request, elements: described, userTexts: texts, priorOutcomes: priorOutcomes,
                                     image: image, allowsInstructionText: allowsUnquotedText)
        draft.mode = mode
        draft.partialElements = partialElements
        draft.previousExchange = previousExchange
        self.draft = draft
    }

    /// The engine digest of a payload: the first 64 bits of its SHA-256 (never zero).
    static func digest(of prepared: PreparedProviderRequest) -> UInt64 {
        let value = UInt64(prepared.digest.prefix(16), radix: 16) ?? 0
        return value == 0 ? 1 : value
    }

    /// The ABI proposal for a validated provider proposal. Anything the core
    /// cannot accept (an unknown element, a scroll without a target) is passed
    /// through as-is so the core rejects it; nothing is inferred here.
    func proposal(for provider: ProviderProposal, requestID: UInt64, generation: UInt64) -> CommandEngine.Proposal {
        func make(_ kind: CommandEngine.Proposal.Kind) -> CommandEngine.Proposal {
            CommandEngine.Proposal(requestID: requestID, generation: generation, kind: kind)
        }
        func element(_ id: String) -> UInt32 { elementReferences[id] ?? UInt32.max }
        switch provider.action {
        case .highlight(.element(let id)):
            var p = make(.highlight)
            p.elementReference = element(id)
            return p
        case .highlight(.imageRegion(let region)):
            var p = make(.highlight)
            p.rect = CGRect(x: region.x, y: region.y, width: region.width, height: region.height)
            return p
        case .focus(let id):
            var p = make(.focus)
            p.elementReference = element(id)
            return p
        case .scroll(let id, let direction):
            var p = make(.scroll)
            if let id { p.elementReference = element(id) }
            p.direction = direction == .up ? .up : .down
            return p
        case .openMenu(let id):
            var p = make(.openMenu)
            p.elementReference = element(id)
            return p
        case .press(let id):
            var p = make(.press)
            p.elementReference = element(id)
            return p
        case .insertUserText(let id, let reference):
            var p = make(.insertUserText)
            p.elementReference = element(id)
            p.text = textRanges[reference] ?? Self.invalidTextRange
            return p
        case .insertInstructionText(let id, let range):
            var p = make(.insertUserText)
            p.elementReference = element(id)
            p.text = unquotedRange(range) ?? Self.invalidTextRange
            return p
        case .confirmField(let id):
            var p = make(.confirmField)
            p.elementReference = element(id)
            return p
        case .clarify:
            return make(.clarify)
        case .done:
            return make(.done)
        case .unsupported:
            return make(.unsupported)
        }
    }

    /// A range no request has, so the core rejects the reference.
    static let invalidTextRange: Range<UInt32> = (UInt32.max - 1)..<UInt32.max

    /// `range` as the core's text range, only when unquoted text was opted in
    /// and `range` is still a usable span of this request: inside it, on
    /// character boundaries, and text Swoop would type.
    private func unquotedRange(_ range: Range<Int>) -> Range<UInt32>? {
        let request = draft.instruction
        let utf8 = request.utf8
        guard allowsUnquotedText, range.lowerBound >= 0, range.upperBound <= utf8.count, !range.isEmpty,
              let lower = UInt32(exactly: range.lowerBound), let upper = UInt32(exactly: range.upperBound) else { return nil }
        let start = utf8.index(utf8.startIndex, offsetBy: range.lowerBound)
        let end = utf8.index(utf8.startIndex, offsetBy: range.upperBound)
        guard start.samePosition(in: request) != nil, end.samePosition(in: request) != nil,
              AccessibilityClassifier.literalProblem(String(request[start..<end])) == nil else { return nil }
        return lower..<upper
    }

    /// Display-only model text, cut at a character boundary to the core's 500-byte cap.
    static func explanation(_ text: String) -> String {
        let cleaned = String(text.unicodeScalars.filter { !AccessibilityClassifier.isDisallowed($0) }.map(Character.init))
        guard cleaned.utf8.count > 500 else { return cleaned }
        var result = ""
        for character in cleaned {
            guard result.utf8.count + String(character).utf8.count <= 500 else { break }
            result.append(character)
        }
        return result
    }

    static func failureCode(_ failure: ProviderFailure) -> CommandProviderFailure {
        switch failure {
        case .cancelled, .superseded, .requestInFlight: .cancelled
        case .timedOut: .timeout
        case .blockedForPrivacy, .consentRequired, .imageNotApproved, .noSelection, .permissionDenied, .notEligible: .permissionDenied
        case .notSignedIn: .missingCredentials
        case .authorizationExpired, .authorizationRejected: .authorizationExpired
        case .quotaExceeded: .quota
        case .rateLimited: .rateLimited
        case .unsupportedCapability, .invalidRequest: .unsupportedCapability
        case .invalidResponse: .invalidResponse
        case .refusal: .refusal
        case .network(let offline): offline ? .offline : .network
        case .serviceUnavailable: .network
        default: .missingCredentials
        }
    }

    static func roleName(_ role: AccessibilityRole?) -> String {
        switch role {
        case .button: "button"
        case .menuButton: "menuButton"
        case .textField: "textField"
        case .searchField: "searchField"
        case .textArea: "textArea"
        case .scrollArea: "scrollArea"
        case .other, nil: "other"
        }
    }

    /// The element's label exactly as the provider may see it, or nil when it
    /// is secure, has no label, a blank one, or one the provider would reject
    /// (too long, or a control or format character). An unusable label is
    /// left out rather than changed, and never invalidates the whole request.
    static func describedLabel(_ element: AccessibilityElement) -> String? {
        guard !element.isSecure, let label = element.label, !label.allSatisfy(\.isWhitespace),
              ProviderRequestDraft.isDescribableLabel(label) else { return nil }
        return label
    }

    /// `focus searchField "Search": verified`, for the model's next request,
    /// or nil when no summary fits. Role and only the label that was described
    /// to the model; a label that was left out is left out here too.
    static func verifiedOutcome(_ action: CommandAction, direction: AccessibilityScrollDirection?,
                                element: AccessibilityElement?) -> String? {
        var summary = "\(action)"
        if let direction { summary += " \(direction)" }
        summary += " \(roleName(element?.role))"
        if let label = element.flatMap(describedLabel) {
            let allowance = max(0, ProviderRequestLimits.priorOutcomeCharacters - summary.count - 16)
            summary += " \"\(label.prefix(allowance))\""
        }
        summary += ": verified"
        let clean = explanation(summary)
        guard clean.count <= ProviderRequestLimits.priorOutcomeCharacters,
              !ProviderRequestDraft.hasControlCharacters(clean) else { return nil }
        return clean
    }

    /// Operations the element exposes. The core still decides what a proposal may do.
    /// Submitting is offered only for the focused field that lists `AXConfirm`.
    static func offeredActions(_ element: AccessibilityElement, focused: Bool = false) -> Set<ProposalElementAction> {
        var actions: Set<ProposalElementAction> = [.highlight]
        if element.actions.contains(.focus) { actions.insert(.focus) }
        if element.role == .scrollArea, element.actions.contains(.scroll) { actions.insert(.scroll) }
        if element.role == .menuButton, element.actions.contains(.openMenu) { actions.insert(.openMenu) }
        // Only a button whose label is described can be pressed: the approval
        // must name it, and the model must see the same name.
        if element.role == .button, element.actions.contains(.press),
           describedLabel(element) != nil { actions.insert(.press) }
        if element.role.isEditable, !element.isSecure, element.actions.contains(.insertText) { actions.insert(.insertUserText) }
        if focused, element.role.isSingleLineField, !element.isSecure, element.isEnabled, element.isVisible,
           element.actions.contains(.confirm) { actions.insert(.confirmField) }
        return actions
    }

    /// UTF-8 byte ranges of the contents of each quoted segment.
    static func quotedRanges(in text: String) -> [Range<UInt32>] {
        let pairs: [UInt8: [UInt8]] = [0x22: [0x22]]
        let curlyOpen: [UInt8] = [0xE2, 0x80, 0x9C], curlyClose: [UInt8] = [0xE2, 0x80, 0x9D]
        let bytes = Array(text.utf8)
        var ranges: [Range<UInt32>] = []
        var index = 0
        while index < bytes.count {
            let opener: [UInt8]?, closer: [UInt8]?
            if let close = pairs[bytes[index]] {
                opener = [bytes[index]]
                closer = close
            } else if bytes[index...].starts(with: curlyOpen) {
                opener = curlyOpen
                closer = curlyClose
            } else {
                opener = nil
                closer = nil
            }
            guard let opener, let closer else { index += 1; continue }
            let start = index + opener.count
            var end = start
            var found = false
            while end < bytes.count {
                if bytes[end...].starts(with: closer) { found = true; break }
                end += 1
            }
            guard found else { break }
            if end > start, let lower = UInt32(exactly: start), let upper = UInt32(exactly: end) {
                ranges.append(lower..<upper)
            }
            index = end + closer.count
        }
        return ranges
    }
}

/// Why a request outside the local grammar can never be sent for remote help,
/// checked before consent is asked. Mirrors the instruction limits of
/// ``ProviderRequestDraft`` (which the core's request limits do not share), so
/// the user is told why instead of being asked to allow a send that would
/// fail. Local commands are not affected: they never reach this check.
public enum CommandRemoteInstructionProblem: Sendable, Equatable {
    /// Over ``ProviderRequestLimits/instructionBytes`` UTF-8 bytes.
    case tooLong
    /// A tab, line break or other control character.
    case controlCharacters

    /// The problem with sending `request` as an instruction, or nil if it can be sent.
    public init?(request: String) {
        if request.utf8.count > ProviderRequestLimits.instructionBytes {
            self = .tooLong
        } else if ProviderRequestDraft.hasControlCharacters(request) {
            self = .controlCharacters
        } else {
            return nil
        }
    }

    public var message: String {
        switch self {
        case .tooLong:
            "That request is too long to send for remote help (over \(ProviderRequestLimits.instructionBytes.formatted()) bytes). Shorten it and ask again. Nothing was sent."
        case .controlCharacters:
            "That request contains a tab or another control character, which can't be sent for remote help. Remove it and ask again. Nothing was sent."
        }
    }
}
