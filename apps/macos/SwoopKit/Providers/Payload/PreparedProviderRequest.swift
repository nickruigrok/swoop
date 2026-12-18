import CryptoKit
import Foundation

/// A request whose outbound bytes are final. The preview is derived from these
/// bytes, and the adapter transmits exactly these bytes. Credentials are added
/// by the adapter at send time and never appear here.
public struct PreparedProviderRequest: Sendable {
    public let request: ProviderRequest
    public let connection: ProviderConnection
    public let selection: ModelSelection
    /// The consent grant this payload was prepared under: connection, model,
    /// target and image opt-in. It is sent only while that exact grant holds.
    public let consent: ConsentScope
    /// Fixed endpoint URL, or `nil` for the local scripted provider.
    public let url: URL?
    public let body: Data
    /// Hex SHA-256 of `body`.
    public let digest: String
    public let preview: RequestPreview

    init(request: ProviderRequest, connection: ProviderConnection, selection: ModelSelection, consent: ConsentScope,
         body: Data) throws(ProviderFailure) {
        self.request = request
        self.connection = connection
        self.selection = selection
        self.consent = consent
        self.url = connection.endpoint.responsesURL
        self.body = body
        self.digest = Self.digest(of: body)
        self.preview = try RequestPreview(body: body, digest: digest, connection: connection,
                                          selection: selection, url: url, draft: request.draft)
    }

    public var containsImage: Bool { request.draft.image != nil }

    /// Records the user's approval of exactly this payload, for this target
    /// and image opt-in under the current consent grant.
    public func approve() -> PreviewApproval {
        PreviewApproval(requestID: request.id, digest: digest, consent: consent)
    }

    static func digest(of data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}

/// Single-use approval bound to one request ID, one exact payload and the
/// complete consent grant (connection, model, target and image opt-in).
public struct PreviewApproval: Hashable, Sendable {
    public let requestID: ProviderRequestID
    public let digest: String
    public let consent: ConsentScope
}

/// What the user sees before a transfer, built from the outbound body.
public struct RequestPreview: Hashable, Sendable {
    public struct DataCategory: Hashable, Sendable {
        public let name: String
        public let count: Int
    }

    /// For example "OpenAI · api.openai.com/v1/responses" or "Scripted (on this Mac)".
    public let destination: String
    public let connectionLabel: String
    public let billingSource: BillingSource
    public let modelID: ModelID
    public let byteCount: Int
    public let categories: [DataCategory]
    public let imageByteCount: Int?
    /// The body as pretty-printed JSON, with image bytes replaced by a short
    /// placeholder naming their size and digest.
    public let payloadText: String
    public let digest: String

    init(body: Data, digest: String, connection: ProviderConnection, selection: ModelSelection,
         url: URL?, draft: ProviderRequestDraft) throws(ProviderFailure) {
        guard var object = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] else {
            throw .invalidRequest(.payload)
        }
        var imageBytes: Int?
        if var input = object["input"] as? [[String: Any]] {
            for index in input.indices {
                guard var content = input[index]["content"] as? [[String: Any]] else { continue }
                for part in content.indices where content[part]["type"] as? String == "input_image" {
                    guard let url = content[part]["image_url"] as? String,
                          let comma = url.firstIndex(of: ","),
                          let bytes = Data(base64Encoded: String(url[url.index(after: comma)...])) else {
                        throw .invalidRequest(.payload)
                    }
                    imageBytes = bytes.count
                    let hash = PreparedProviderRequest.digest(of: bytes).prefix(12)
                    let mediaType = url[..<comma].replacingOccurrences(of: "data:", with: "")
                        .replacingOccurrences(of: ";base64", with: "")
                    content[part]["image_url"] = "<\(mediaType) · \(bytes.count) bytes · sha256 \(hash)…>"
                }
                input[index]["content"] = content
            }
            object["input"] = input
        }
        guard let pretty = try? JSONSerialization.data(withJSONObject: object,
                                                       options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]),
              let text = String(data: pretty, encoding: .utf8) else { throw .invalidRequest(.payload) }

        if let url, let host = url.host() {
            destination = "OpenAI · \(host)\(url.path())"
        } else {
            destination = "Scripted (on this Mac)"
        }
        connectionLabel = connection.label
        billingSource = connection.billingSource
        modelID = selection.modelID
        byteCount = body.count
        imageByteCount = imageBytes
        var categories = [DataCategory(name: "Instruction", count: 1)]
        if draft.previousExchange != nil { categories.append(.init(name: "Previous exchange", count: 1)) }
        if let correction = draft.correction {
            categories.append(.init(name: "Corrected goal", count: correction.earlierGoals.count))
            if !correction.verifiedProgress.isEmpty {
                categories.append(.init(name: "Verified progress", count: correction.verifiedProgress.count))
            }
        }
        if !draft.elements.isEmpty { categories.append(.init(name: "Element descriptions", count: draft.elements.count)) }
        if !draft.userTexts.isEmpty { categories.append(.init(name: "Text to insert", count: draft.userTexts.count)) }
        if !draft.priorOutcomes.isEmpty { categories.append(.init(name: "Earlier outcomes", count: draft.priorOutcomes.count)) }
        if draft.image != nil { categories.append(.init(name: "Window image", count: 1)) }
        self.categories = categories
        payloadText = text
        self.digest = digest
    }
}
