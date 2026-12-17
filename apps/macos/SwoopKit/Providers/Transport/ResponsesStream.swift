import Foundation

/// Reads a streamed Responses API answer and returns the structured output
/// text only after `response.completed`. Partial output is never returned, so
/// nothing can act on it.
///
/// Every event must be a JSON object whose `type` agrees with the SSE event
/// name. Events that contradict the final answer end the request: a streamed
/// refusal, a tool or other non-message output item, a finished message item
/// that is malformed, not from the assistant, not completed, refused or holds
/// more than one text, a finished text that differs from the completed
/// output, or a completed response whose status, error or message shape says
/// it did not complete.
///
/// A rejection found in a finished output item, a content part or a tool-call
/// event is final, but the reader keeps reading (at most
/// ``drainEventLimit`` more events, within the byte limit) for the terminal
/// event, only to report the token usage it carries. Nothing read after a
/// rejection can turn it into a proposal.
enum ResponsesStreamReader {
    /// Events read after a rejection while waiting for the terminal event's usage.
    static let drainEventLimit = 64

    /// What earlier events announced, checked against `response.completed`.
    struct Observed {
        var refused = false
        var finishedTexts: [String] = []
        /// `response.output_text.done` events seen; one output allows only one.
        var finishedTextEvents = 0
        /// Output texts announced by finished message items.
        var finishedItemTexts = 0
        /// `response.content_part.done` events with output text seen.
        var finishedPartEvents = 0
        /// Token counts reported by a terminal event, also when it ends the request with a failure.
        var usage: ProviderTokenUsage?
        /// The failure a non-terminal event decided. Only the terminal event's
        /// usage is read after it.
        var rejection: ProviderFailure?
        /// Events read since `rejection`.
        var drainedEvents = 0
    }

    /// Reports the provider's token usage, when a terminal event carries it,
    /// to `observer` before returning or throwing.
    static func proposalText(from response: ProviderHTTPResponse, limit: Int = ProviderRequestLimits.responseBytes,
                             observer: ProviderTransferObserver? = nil) async throws(ProviderFailure) -> String {
        var parser = ServerSentEventParser()
        var observed = Observed()
        defer { if let usage = observed.usage { observer?.report(usage: usage) } }
        var received = 0
        do {
            for try await chunk in response.body {
                try Task.checkCancellation()
                received += chunk.count
                guard received <= limit else { throw ProviderFailure.invalidResponse(.tooLarge) }
                for event in try parser.feed(chunk) {
                    if let text = try read(event, observed: &observed) { return text }
                }
            }
            if let event = try parser.finish(), let text = try read(event, observed: &observed) { return text }
        } catch let failure as ProviderFailure {
            throw observed.rejection ?? failure
        } catch {
            throw observed.rejection ?? ProviderFailure(transportError: error)
        }
        if let rejection = observed.rejection { throw rejection }
        throw .invalidResponse(.streamEndedEarly)
    }

    /// Handles one event, or after a rejection only looks for the terminal
    /// event's usage and then throws the rejection.
    static func read(_ event: ServerSentEvent, observed: inout Observed) throws(ProviderFailure) -> String? {
        if let rejection = observed.rejection {
            observed.drainedEvents += 1
            let terminal = terminalEvent(event)
            if terminal.isTerminal {
                observed.usage = terminal.usage
                throw rejection
            }
            if observed.drainedEvents >= drainEventLimit { throw rejection }
            return nil
        }
        return try handle(event, observed: &observed)
    }

    /// Whether `event` is a well-formed terminal event (`response.completed`,
    /// `.failed`, `.incomplete` or `error`), and the usage it reports.
    private static func terminalEvent(_ event: ServerSentEvent) -> (isTerminal: Bool, usage: ProviderTokenUsage?) {
        guard let object = (try? JSONSerialization.jsonObject(with: Data(event.data.utf8))) as? [String: Any],
              let type = object["type"] as? String ?? event.event, event.event == nil || event.event == type else {
            return (false, nil)
        }
        switch type {
        case "response.completed", "response.failed", "response.incomplete":
            return (true, ProviderTokenUsage(responsesUsage: (object["response"] as? [String: Any])?["usage"]))
        case "error":
            return (true, nil)
        default:
            return (false, nil)
        }
    }

    /// Returns the output text for a completed response, throws for terminal
    /// or contradicting events and returns `nil` for events that do not end
    /// the stream.
    static func handle(_ event: ServerSentEvent, observed: inout Observed) throws(ProviderFailure) -> String? {
        guard let object = (try? JSONSerialization.jsonObject(with: Data(event.data.utf8))) as? [String: Any] else {
            throw .invalidResponse(.malformedJSON)
        }
        let declared = object["type"]
        guard declared == nil || declared is String, let type = declared as? String ?? event.event else {
            throw .invalidResponse(.malformedJSON)
        }
        // The SSE event name and the payload type must agree.
        if let name = event.event, name != type { throw .invalidResponse(.unexpectedShape) }
        switch type {
        case "response.completed":
            guard let response = object["response"] as? [String: Any] else { throw .invalidResponse(.unexpectedShape) }
            observed.usage = ProviderTokenUsage(responsesUsage: response["usage"])
            let text = try outputText(of: response)
            if observed.refused { throw .refusal }
            guard observed.finishedTexts.allSatisfy({ $0 == text }) else { throw .invalidResponse(.unexpectedShape) }
            return text
        case "response.failed":
            let response = object["response"] as? [String: Any]
            observed.usage = ProviderTokenUsage(responsesUsage: response?["usage"])
            let error = response?["error"] as? [String: Any]
            throw ResponsesErrorMapper.failure(code: error?["code"] as? String, param: error?["param"] as? String, status: nil)
        case "response.incomplete":
            observed.usage = ProviderTokenUsage(responsesUsage: (object["response"] as? [String: Any])?["usage"])
            throw .invalidResponse(.incomplete)
        case "error":
            let error = object["error"] as? [String: Any] ?? object
            throw ResponsesErrorMapper.failure(code: error["code"] as? String, param: error["param"] as? String, status: nil)
        case "response.refusal.delta", "response.refusal.done":
            observed.refused = true
            return nil
        case "response.content_part.added", "response.content_part.done":
            // A refusal part contradicts any later completed output text.
            guard let part = object["part"] as? [String: Any] else {
                return reject(.invalidResponse(.unexpectedShape), &observed)
            }
            switch part["type"] as? String {
            case "refusal":
                return reject(.refusal, &observed)
            case "output_text":
                guard type == "response.content_part.done" else { return nil }
                guard let text = part["text"] as? String else { return reject(.invalidResponse(.unexpectedShape), &observed) }
                observed.finishedPartEvents += 1
                guard observed.finishedPartEvents <= 1 else { return reject(.invalidResponse(.multipleOutputs), &observed) }
                observed.finishedTexts.append(text)
                return nil
            default:
                return reject(.invalidResponse(.unexpectedShape), &observed)
            }
        case "response.output_text.done":
            guard let text = object["text"] as? String else { return reject(.invalidResponse(.unexpectedShape), &observed) }
            observed.finishedTextEvents += 1
            // A repeated event is rejected even when the text is identical.
            guard observed.finishedTextEvents <= 1 else { return reject(.invalidResponse(.multipleOutputs), &observed) }
            observed.finishedTexts.append(text)
            return nil
        case "response.output_item.added", "response.output_item.done":
            guard let item = object["item"] as? [String: Any] else { return reject(.invalidResponse(.unexpectedShape), &observed) }
            switch item["type"] as? String {
            case "reasoning":
                return nil
            case "message":
                // An added item is still empty; a finished one must already be a valid
                // assistant message, and its text must be the completed text.
                guard type == "response.output_item.done" else { return nil }
                let texts: [String]
                do throws(ProviderFailure) {
                    texts = try messageTexts(of: item)
                } catch {
                    return reject(error, &observed)
                }
                observed.finishedItemTexts += texts.count
                guard observed.finishedItemTexts <= 1 else { return reject(.invalidResponse(.multipleOutputs), &observed) }
                observed.finishedTexts.append(contentsOf: texts)
                return nil
            case nil: return reject(.invalidResponse(.unexpectedShape), &observed)
            default: return reject(.invalidResponse(.toolCall), &observed)
            }
        default:
            // Tool-call argument streams announce a tool call even before it completes.
            if type.hasPrefix("response.function_call") || type.hasPrefix("response.custom_tool_call")
                || type.hasPrefix("response.mcp_") || type.hasPrefix("response.computer_call") {
                return reject(.invalidResponse(.toolCall), &observed)
            }
            return nil
        }
    }

    /// Records the final failure of a non-terminal event. The stream is read
    /// on only for the terminal event's usage (bounded); see ``read(_:observed:)``.
    private static func reject(_ failure: ProviderFailure, _ observed: inout Observed) -> String? {
        if observed.rejection == nil { observed.rejection = failure }
        return nil
    }

    /// Requires a response with status `completed`, no error or incomplete
    /// details, and exactly one `output_text` in assistant messages that
    /// themselves completed. Refusals and any tool or other output item end
    /// the request without a proposal.
    static func outputText(of response: [String: Any]) throws(ProviderFailure) -> String {
        guard let status = response["status"] else { throw .invalidResponse(.missingField) }
        guard let status = status as? String else { throw .invalidResponse(.unexpectedShape) }
        guard status == "completed" else { throw .invalidResponse(.incomplete) }
        guard isAbsent(response["error"]), isAbsent(response["incomplete_details"]) else {
            throw .invalidResponse(.incomplete)
        }
        guard let output = response["output"] as? [[String: Any]] else { throw .invalidResponse(.unexpectedShape) }
        var texts: [String] = []
        for item in output {
            switch item["type"] as? String {
            case "reasoning":
                continue
            case "message":
                texts.append(contentsOf: try messageTexts(of: item))
            case nil:
                throw .invalidResponse(.unexpectedShape)
            default:
                throw .invalidResponse(.toolCall)
            }
        }
        guard texts.count <= 1 else { throw .invalidResponse(.multipleOutputs) }
        guard let text = texts.first else { throw .invalidResponse(.missingField) }
        return text
    }

    /// The output texts of one message item. It must come from the assistant,
    /// have completed if it states a status, and hold a non-empty array of
    /// content objects that are all `output_text` parts. A refusal part ends
    /// the request.
    static func messageTexts(of item: [String: Any]) throws(ProviderFailure) -> [String] {
        guard let role = item["role"] else { throw .invalidResponse(.missingField) }
        guard role as? String == "assistant" else { throw .invalidResponse(.unexpectedShape) }
        if let itemStatus = item["status"] {
            guard let itemStatus = itemStatus as? String else { throw .invalidResponse(.unexpectedShape) }
            guard itemStatus == "completed" else { throw .invalidResponse(.incomplete) }
        }
        guard let content = item["content"] else { throw .invalidResponse(.missingField) }
        guard let parts = content as? [Any], !parts.isEmpty else { throw .invalidResponse(.unexpectedShape) }
        var texts: [String] = []
        for part in parts {
            guard let part = part as? [String: Any] else { throw .invalidResponse(.unexpectedShape) }
            switch part["type"] as? String {
            case "output_text":
                guard let text = part["text"] as? String else { throw .invalidResponse(.unexpectedShape) }
                texts.append(text)
            case "refusal":
                throw .refusal
            default:
                throw .invalidResponse(.unexpectedShape)
            }
        }
        return texts
    }

    private static func isAbsent(_ value: Any?) -> Bool { value == nil || value is NSNull }
}

/// Maps documented error codes and HTTP statuses to typed failures. Provider
/// messages are not retained: they are diagnostic text, not stable codes.
enum ResponsesErrorMapper {
    static func failure(status: Int, body: Data) -> ProviderFailure {
        let object = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any]
        let error = object?["error"] as? [String: Any]
        return failure(code: error?["code"] as? String ?? error?["type"] as? String,
                       param: error?["param"] as? String, status: status)
    }

    static func failure(code: String?, param: String?, status: Int?) -> ProviderFailure {
        switch code {
        case "subscription_sharing_user_not_eligible", "chatpass_v2_scope_not_authorized":
            return .notEligible
        case "subscription_sharing_usage_limit_exceeded", "insufficient_quota":
            return .quotaExceeded
        case "rate_limit_exceeded":
            return .rateLimited
        case "subscription_sharing_usage_unavailable", "subscription_sharing_user_unavailable", "server_error":
            return .serviceUnavailable
        case "subscription_sharing_unsupported_capability":
            return .unsupportedCapability(capability(for: param))
        case "subscription_sharing_route_not_supported", "chatpass_v2_invalid_authorization_context":
            return .permissionDenied
        case "subscription_sharing_invalid_user", "invalid_api_key":
            return .authorizationRejected
        case "model_not_found":
            return .unsupportedCapability(.model)
        default:
            break
        }
        switch status {
        case 400?: return .unsupportedCapability(capability(for: param))
        case 401?: return .authorizationRejected
        case 403?: return .permissionDenied
        case 404?: return .unsupportedCapability(.model)
        case 408?: return .timedOut
        case 429?: return .rateLimited
        case let status? where (500...599).contains(status): return .serviceUnavailable
        case nil: return .invalidResponse(.incomplete)
        default: return .invalidResponse(.httpStatus)
        }
    }

    static func capability(for param: String?) -> ProviderCapability {
        guard let param = param?.lowercased() else { return .other }
        if param.contains("image") { return .imageInput }
        if param.hasPrefix("text") || param.contains("format") || param.contains("schema") { return .structuredProposals }
        if param == "model" { return .model }
        return .other
    }
}
