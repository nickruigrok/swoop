import Foundation

/// Builds the exact Responses API body that will be transmitted. Only fields
/// accepted by both the API-key route and the ChatGPT plan route are used:
/// `model`, `instructions`, `input`, `store: false`, `stream: true` and, in
/// the native schema output mode only, `text`. No tools are ever offered.
/// Production requests and capability tests are built here alike.
enum ResponsesRequestBuilder {
    static func body(for request: ProviderRequest, model: ModelID,
                     outputMode: ProposalOutputMode = .nativeSchema) throws(ProviderFailure) -> Data {
        var content: [[String: Any]] = [["type": "input_text", "text": try contextText(for: request.draft)]]
        if let image = request.draft.image {
            content.append([
                "type": "input_image",
                "image_url": "data:\(image.format.rawValue);base64,\(image.data.base64EncodedString())",
                "detail": "high",
            ])
        }
        return try encode(model: model, instructions: ProposalSchema.instructions(for: request.draft), content: content,
                          format: ProposalSchema.responseFormat(for: request.draft), outputMode: outputMode)
    }

    /// In ``ProposalOutputMode/instructedJSON``, `format`'s schema is written
    /// into the instructions and no `text` field is sent.
    static func encode(model: ModelID, instructions: String, content: [[String: Any]], format: [String: Any],
                       outputMode: ProposalOutputMode) throws(ProviderFailure) -> Data {
        var body: [String: Any] = [
            "model": model.rawValue,
            "input": [["role": "user", "content": content]],
            "store": false,
            "stream": true,
        ]
        switch outputMode {
        case .nativeSchema:
            body["instructions"] = instructions
            body["text"] = ["format": format]
        case .instructedJSON:
            guard let schema = format["schema"] as? [String: Any],
                  let schemaText = String(data: try serialize(schema), encoding: .utf8) else {
                throw .invalidRequest(.payload)
            }
            body["instructions"] = "\(instructions)\n\n\(ProposalSchema.instructedJSONRule)\n\(schemaText)"
        }
        return try serialize(body)
    }

    /// The user content as one JSON document, so labels and window text stay
    /// clearly delimited data rather than free-form prose.
    static func contextText(for draft: ProviderRequestDraft) throws(ProviderFailure) -> String {
        let elements: [[String: Any]] = draft.elements.map { element in
            var item: [String: Any] = [
                "id": element.id,
                "role": element.role,
                "label": element.label.map { $0 as Any } ?? NSNull(),
                "actions": element.actions.map(\.rawValue).sorted(),
            ]
            if let bounds = element.windowBounds {
                item["window_bounds"] = [bounds.minX, bounds.minY, bounds.width, bounds.height]
            }
            if let focused = element.focused { item["focused"] = focused }
            return item
        }
        var context: [String: Any] = [
            "request": draft.instruction,
            "elements": elements,
            "user_texts": draft.userTexts.map { ["id": $0.id, "text": $0.text] },
            "prior_outcomes": draft.priorOutcomes,
            "image": draft.image.map { ["width": $0.pixelWidth, "height": $0.pixelHeight] as Any } ?? NSNull(),
        ]
        if let mode = draft.mode { context["mode"] = mode == .guide ? "guide" : "act" }
        if draft.partialElements { context["partial_elements"] = true }
        if let exchange = draft.previousExchange {
            context["previous_exchange"] = ["request": exchange.request, "response": exchange.response]
        }
        if let correction = draft.correction {
            context["correction"] = [
                "earlier_goals": correction.earlierGoals,
                "verified_progress": correction.verifiedProgress,
                "last_step_uncertain": correction.lastStepUncertain,
            ] as [String: Any]
        }
        guard let text = String(data: try serialize(context), encoding: .utf8) else { throw .invalidRequest(.payload) }
        return text
    }

    static func serialize(_ object: Any) throws(ProviderFailure) -> Data {
        guard JSONSerialization.isValidJSONObject(object),
              let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes])
        else { throw .invalidRequest(.payload) }
        return data
    }
}
