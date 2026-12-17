import Foundation

public struct ServerSentEvent: Hashable, Sendable {
    public let event: String?
    public let data: String
}

/// Incremental `text/event-stream` parser with bounded line length.
struct ServerSentEventParser {
    static let maximumLineBytes = 512 * 1_024

    private var line = Data()
    private var event: String?
    private var dataLines: [String] = []
    private var skipLeadingLineFeed = false

    /// Feeds bytes and returns the events they complete.
    mutating func feed(_ chunk: Data) throws(ProviderFailure) -> [ServerSentEvent] {
        var events: [ServerSentEvent] = []
        for byte in chunk {
            if skipLeadingLineFeed {
                skipLeadingLineFeed = false
                if byte == UInt8(ascii: "\n") { continue }
            }
            switch byte {
            case UInt8(ascii: "\n"), UInt8(ascii: "\r"):
                skipLeadingLineFeed = byte == UInt8(ascii: "\r")
                if let completed = try endLine() { events.append(completed) }
            default:
                line.append(byte)
                guard line.count <= Self.maximumLineBytes else { throw .invalidResponse(.tooLarge) }
            }
        }
        return events
    }

    /// Flushes a final event not followed by a blank line.
    mutating func finish() throws(ProviderFailure) -> ServerSentEvent? {
        if !line.isEmpty { _ = try endLine() }
        return dispatch()
    }

    private mutating func endLine() throws(ProviderFailure) -> ServerSentEvent? {
        defer { line.removeAll(keepingCapacity: true) }
        guard !line.isEmpty else { return dispatch() }
        guard let text = String(data: line, encoding: .utf8) else { throw .invalidResponse(.malformedJSON) }
        if text.hasPrefix(":") { return nil }
        let field: Substring
        var value: Substring
        if let colon = text.firstIndex(of: ":") {
            field = text[..<colon]
            value = text[text.index(after: colon)...]
            if value.first == " " { value = value.dropFirst() }
        } else {
            field = Substring(text)
            value = ""
        }
        switch field {
        case "event": event = String(value)
        case "data": dataLines.append(String(value))
        default: break
        }
        return nil
    }

    private mutating func dispatch() -> ServerSentEvent? {
        defer {
            event = nil
            dataLines.removeAll()
        }
        guard !dataLines.isEmpty else { return nil }
        return ServerSentEvent(event: event, data: dataLines.joined(separator: "\n"))
    }
}
