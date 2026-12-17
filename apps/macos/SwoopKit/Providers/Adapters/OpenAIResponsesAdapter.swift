import Foundation

/// OpenAI Responses API over URLSession. The same adapter serves an API key
/// and an eligible ChatGPT plan; only the token source differs. The endpoint
/// is fixed, every request sets `store: false` and `stream: true`, and
/// nothing is retried automatically.
public struct OpenAIResponsesAdapter: ProviderAdapter {
    let transport: any ProviderHTTPTransport
    let tokens: any BearerTokenSource
    let endpoint: ServiceEndpoint = .openAIV1

    public init(transport: any ProviderHTTPTransport, tokens: any BearerTokenSource) {
        self.transport = transport
        self.tokens = tokens
    }

    static let errorBodyLimit = 64 * 1_024

    public func complete(body: Data) async throws(ProviderFailure) -> String {
        try await complete(body: body, reportingTo: nil)
    }

    public func complete(body: Data, observer: ProviderTransferObserver) async throws(ProviderFailure) -> String {
        try await complete(body: body, reportingTo: observer)
    }

    /// Credential lookup (and a plan token refresh) happens before the
    /// observer sees the request, so it is not counted as upload time.
    private func complete(body: Data, reportingTo observer: ProviderTransferObserver?) async throws(ProviderFailure)
        -> String {
        guard let url = endpoint.responsesURL else { throw .invalidRequest(.payload) }
        var request = try await authorizedRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        request.httpBody = body
        try Task.checkCancellation(or: .cancelled)
        // The credential lookup may have been slow: the approval and the
        // deadline are checked again immediately before anything leaves.
        try observer?.admitSend()
        let response = try await transport.send(request, observer: observer)
        guard response.status == 200 else {
            let errorBody = (try? await response.collect(limit: Self.errorBodyLimit)) ?? Data()
            throw ResponsesErrorMapper.failure(status: response.status, body: errorBody)
        }
        guard response.headers["content-type"]?.lowercased().hasPrefix("text/event-stream") == true else {
            throw .invalidResponse(.unexpectedShape)
        }
        return try await ResponsesStreamReader.proposalText(from: response, observer: observer)
    }

    public func listModels() async throws(ProviderFailure) -> [ModelInfo] {
        guard let url = endpoint.modelsURL else { throw .invalidRequest(.payload) }
        var request = try await authorizedRequest(url: url)
        request.httpMethod = "GET"
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        try Task.checkCancellation(or: .cancelled)
        let response = try await transport.send(request)
        guard response.status == 200 else {
            let errorBody = (try? await response.collect(limit: Self.errorBodyLimit)) ?? Data()
            throw ResponsesErrorMapper.failure(status: response.status, body: errorBody)
        }
        return try ModelCatalog.parse(try await response.collect(limit: ProviderRequestLimits.responseBytes))
    }

    private func authorizedRequest(url: URL) async throws(ProviderFailure) -> URLRequest {
        let token = try await tokens.bearerToken()
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalAndRemoteCacheData)
        request.setValue(token.authorizationHeaderValue, forHTTPHeaderField: "Authorization")
        request.httpShouldHandleCookies = false
        return request
    }
}

extension Task where Success == Never, Failure == Never {
    static func checkCancellation(or failure: ProviderFailure) throws(ProviderFailure) {
        if Task.isCancelled { throw failure }
    }
}
