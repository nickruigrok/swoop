import Foundation

/// Turns untrusted structured output into one typed proposal, or rejects it.
/// Every provider, including the scripted one, goes through this validator.
public enum ProposalValidator {
    public static func validate(_ text: String, for request: ProviderRequest) throws(ProviderFailure) -> ProviderProposal {
        let data = Data(text.utf8)
        guard data.count <= ProviderRequestLimits.proposalBytes else { throw .invalidResponse(.tooLarge) }
        let parsed: Any
        do {
            parsed = try JSONSerialization.jsonObject(with: data, options: [])
        } catch {
            throw .invalidResponse(.malformedJSON)
        }
        guard let object = parsed as? [String: Any] else { throw .invalidResponse(.unexpectedShape) }
        try requireExactFields(object, ProposalSchema.fields)

        let kind = try string(object["kind"])
        let draft = request.draft
        let elementID: String?
        var numbered: [String] = []
        if let list = object["element_id"] as? [Any] {
            // Only a Guide highlight that was offered the list form; every
            // entry a distinct ID string. The first is the highlight itself.
            guard draft.allowsNumberedHighlights, kind == "highlight",
                  (2...ProposalSchema.maxNumberedTargets).contains(list.count) else { throw .invalidResponse(.invalidValue) }
            var ids: [String] = []
            for entry in list {
                guard let id = try optionalString(entry), !ids.contains(id) else { throw .invalidResponse(.invalidValue) }
                try requireNumberable(id, in: draft)
                ids.append(id)
            }
            elementID = ids.first
            numbered = Array(ids.dropFirst())
        } else {
            elementID = try optionalString(object["element_id"])
        }
        let directionValue = try optionalString(object["direction"])
        let textReference = try parseTextReference(object["text_ref"], allowingLiteral: request.draft.allowsInstructionText)
        let region = try optionalRegion(object["region"])
        try checkMemberCount(data, expected: object.count + (region == nil ? 0 : ProposalSchema.regionFields.count))
        let message = try string(object["message"]).trimmingCharacters(in: .whitespacesAndNewlines)
        guard message.count <= ProposalSchema.messageCharacters,
              !ProviderRequestDraft.hasControlCharacters(message) else { throw .invalidResponse(.invalidValue) }

        let direction: ProposalScrollDirection?
        if let directionValue {
            guard let parsedDirection = ProposalScrollDirection(rawValue: directionValue) else {
                throw .invalidResponse(.invalidValue)
            }
            direction = parsedDirection
        } else {
            direction = nil
        }

        let unused = Unused(elementID: elementID == nil, direction: direction == nil, region: region == nil,
                            textReference: textReference == nil)
        let action: ProviderProposal.Action
        switch kind {
        case "highlight":
            try unused.require(direction: true, textReference: true)
            switch (elementID, region) {
            case (let id?, nil):
                try requireElement(id, offering: .highlight, in: draft)
                action = .highlight(.element(id))
            case (nil, let rect?):
                guard draft.image != nil else { throw .invalidResponse(.regionWithoutImage) }
                action = .highlight(.imageRegion(rect))
            default:
                throw .invalidResponse(.invalidValue)
            }
        case "focus":
            try unused.require(direction: true, region: true, textReference: true)
            let id = try present(elementID)
            try requireElement(id, offering: .focus, in: draft)
            action = .focus(elementID: id)
        case "scroll":
            try unused.require(region: true, textReference: true)
            if let elementID { try requireElement(elementID, offering: .scroll, in: draft) }
            action = .scroll(elementID: elementID, direction: try present(direction))
        case "openMenu":
            try unused.require(direction: true, region: true, textReference: true)
            let id = try present(elementID)
            try requireElement(id, offering: .openMenu, in: draft)
            action = .openMenu(elementID: id)
        case "press":
            try unused.require(direction: true, region: true, textReference: true)
            let id = try present(elementID)
            try requireElement(id, offering: .press, in: draft)
            action = .press(elementID: id)
        case "insertUserText":
            try unused.require(direction: true, region: true)
            let id = try present(elementID)
            let reference = try present(textReference)
            try requireElement(id, offering: .insertUserText, in: draft)
            if draft.allowsInstructionText, let literal = literalBytes(reference) {
                action = .insertInstructionText(elementID: id, utf8Range: try instructionRange(of: literal, in: draft.instruction))
            } else {
                guard draft.userTexts.contains(where: { $0.id == reference }) else {
                    throw .invalidResponse(.unknownTextReference)
                }
                action = .insertUserText(elementID: id, textReference: reference)
            }
        case "confirmField":
            try unused.require(direction: true, region: true, textReference: true)
            let id = try present(elementID)
            try requireElement(id, offering: .confirmField, in: draft)
            action = .confirmField(elementID: id)
        case "clarify":
            try unused.require(elementID: true, direction: true, region: true, textReference: true)
            guard !message.isEmpty else { throw .invalidResponse(.missingField) }
            action = .clarify(question: message)
        case "done":
            try unused.require(elementID: true, direction: true, region: true, textReference: true)
            action = .done
        case "unsupported":
            try unused.require(elementID: true, direction: true, region: true, textReference: true)
            action = .unsupported
        default:
            throw .invalidResponse(.invalidValue)
        }
        var proposal = ProviderProposal(requestID: request.id, generation: request.generation, action: action, explanation: message)
        proposal.numberedTargets = numbered
        return proposal
    }

    private struct Unused {
        let elementID: Bool, direction: Bool, region: Bool, textReference: Bool

        /// Fields a kind does not use must be null.
        func require(elementID: Bool = false, direction: Bool = false, region: Bool = false,
                     textReference: Bool = false) throws(ProviderFailure) {
            if elementID && !self.elementID || direction && !self.direction
                || region && !self.region || textReference && !self.textReference {
                throw .invalidResponse(.invalidValue)
            }
        }
    }

    // Foundation collapses duplicate keys and accepts trailing commas. Once
    // both dictionaries have exact fields, each extra member is a duplicate.
    // Count separators only outside strings, including for escaped key names.
    static func checkMemberCount(_ data: Data, expected: Int) throws(ProviderFailure) {
        var members = 0
        var inString = false
        var afterComma = false
        var bytes = data.makeIterator()
        while let byte = bytes.next() {
            if inString {
                if byte == UInt8(ascii: "\\") { _ = bytes.next() }
                else if byte == UInt8(ascii: "\"") { inString = false }
                continue
            }
            switch byte {
            case 9, 10, 13, 32: continue
            case UInt8(ascii: "\""): inString = true
            case UInt8(ascii: ":"): members += 1
            // A trailing comma, in an object or in a numbered list.
            case UInt8(ascii: "}") where afterComma, UInt8(ascii: "]") where afterComma:
                throw .invalidResponse(.malformedJSON)
            default: break
            }
            afterComma = byte == UInt8(ascii: ",")
        }
        guard members == expected else { throw .invalidResponse(.malformedJSON) }
    }

    private static func requireExactFields(_ object: [String: Any], _ fields: Set<String>) throws(ProviderFailure) {
        let keys = Set(object.keys)
        guard keys.isSubset(of: fields) else { throw .invalidResponse(.unknownField) }
        guard keys == fields else { throw .invalidResponse(.missingField) }
    }

    private static func requireElement(_ id: String, offering action: ProposalElementAction,
                                       in draft: ProviderRequestDraft) throws(ProviderFailure) {
        guard let element = draft.elements.first(where: { $0.id == id }) else { throw .invalidResponse(.unknownElement) }
        guard element.actions.contains(action) else { throw .invalidResponse(.actionNotOffered) }
    }

    /// A numbered entry: a supplied element offering `highlight` that has
    /// window bounds (so never a secure field, which is described by role only).
    private static func requireNumberable(_ id: String, in draft: ProviderRequestDraft) throws(ProviderFailure) {
        try requireElement(id, offering: .highlight, in: draft)
        guard let bounds = draft.elements.first(where: { $0.id == id })?.windowBounds, !bounds.isEmpty else {
            throw .invalidResponse(.invalidValue)
        }
    }

    private static func present<T>(_ value: T?) throws(ProviderFailure) -> T {
        guard let value else { throw .invalidResponse(.missingField) }
        return value
    }

    private static func string(_ value: Any?) throws(ProviderFailure) -> String {
        guard let string = value as? String else { throw .invalidResponse(.invalidValue) }
        return string
    }

    private static func optionalString(_ value: Any?) throws(ProviderFailure) -> String? {
        if value is NSNull { return nil }
        let text = try string(value)
        guard !text.isEmpty, text.count <= 64 else { throw .invalidResponse(.invalidValue) }
        return text
    }

    /// `text_ref`: a supplied ID as before, or, only when `allowingLiteral`,
    /// a `literal:` span that may be longer than an ID. Without the opt-in a
    /// `literal:` value is just an unknown ID, exactly as before.
    private static func parseTextReference(_ value: Any?, allowingLiteral: Bool) throws(ProviderFailure) -> String? {
        if allowingLiteral, let text = value as? String, literalBytes(text) != nil { return text }
        return try optionalString(value)
    }

    /// The UTF-8 bytes after the ``ProposalSchema/literalTextPrefix``, compared
    /// as bytes (never by canonical equivalence), or nil for any other value.
    static func literalBytes(_ reference: String) -> [UInt8]? {
        let prefix = ProposalSchema.literalTextPrefix.utf8
        guard reference.utf8.starts(with: prefix) else { return nil }
        return Array(reference.utf8.dropFirst(prefix.count))
    }

    /// The single UTF-8 byte range of `instruction` equal to `literal` byte
    /// for byte. No normalization, case folding or trimming: a span that is
    /// absent, occurs more than once (overlaps included), or does not start
    /// and end on a character boundary is rejected, as is blank or control
    /// text and anything over ``ProviderRequestLimits/userTextBytes``.
    static func instructionRange(of literal: [UInt8], in instruction: String) throws(ProviderFailure) -> Range<Int> {
        guard !literal.isEmpty, literal.count <= ProviderRequestLimits.userTextBytes else {
            throw .invalidResponse(.invalidValue)
        }
        let bytes = Array(instruction.utf8)
        var found: Range<Int>?
        if literal.count <= bytes.count {
            for start in 0...(bytes.count - literal.count)
            where bytes[start] == literal[0] && bytes[start..<(start + literal.count)].elementsEqual(literal) {
                guard found == nil else { throw .invalidResponse(.unknownTextReference) }
                found = start..<(start + literal.count)
            }
        }
        guard let found else { throw .invalidResponse(.unknownTextReference) }
        let utf8 = instruction.utf8
        let lower = utf8.index(utf8.startIndex, offsetBy: found.lowerBound)
        let upper = utf8.index(utf8.startIndex, offsetBy: found.upperBound)
        guard lower.samePosition(in: instruction) != nil, upper.samePosition(in: instruction) != nil else {
            throw .invalidResponse(.unknownTextReference)
        }
        let text = instruction[lower..<upper]
        guard !text.allSatisfy(\.isWhitespace), !ProviderRequestDraft.hasControlCharacters(String(text)) else {
            throw .invalidResponse(.invalidValue)
        }
        return found
    }

    private static func optionalRegion(_ value: Any?) throws(ProviderFailure) -> NormalizedImageRect? {
        if value is NSNull { return nil }
        guard let object = value as? [String: Any] else { throw .invalidResponse(.invalidValue) }
        try requireExactFields(object, ProposalSchema.regionFields)
        guard let rect = NormalizedImageRect(x: try number(object["x"]), y: try number(object["y"]),
                                             width: try number(object["width"]), height: try number(object["height"]))
        else { throw .invalidResponse(.invalidValue) }
        return rect
    }

    private static func number(_ value: Any?) throws(ProviderFailure) -> Double {
        // JSONSerialization represents booleans as NSNumber too; reject them.
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else {
            throw .invalidResponse(.invalidValue)
        }
        return number.doubleValue
    }
}
