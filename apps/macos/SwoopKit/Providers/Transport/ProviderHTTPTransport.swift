import Foundation
import os

/// A response whose body arrives in chunks. Cancelling the consuming task
/// cancels the underlying network task.
public struct ProviderHTTPResponse: Sendable {
    public let status: Int
    /// Header names lowercased.
    public let headers: [String: String]
    public let body: AsyncThrowingStream<Data, Error>

    public init(status: Int, headers: [String: String], body: AsyncThrowingStream<Data, Error>) {
        self.status = status
        self.headers = headers
        self.body = body
    }

    /// Collects the body, failing once it exceeds `limit` bytes.
    public func collect(limit: Int) async throws(ProviderFailure) -> Data {
        var data = Data()
        do {
            for try await chunk in body {
                try Task.checkCancellation()
                data.append(chunk)
                if data.count > limit { throw ProviderFailure.invalidResponse(.tooLarge) }
            }
        } catch let failure as ProviderFailure {
            throw failure
        } catch {
            throw ProviderFailure(transportError: error)
        }
        return data
    }
}

/// Replaceable HTTP transport. Production uses ``URLSessionProviderTransport``;
/// tests use scripted responses and never touch the network.
public protocol ProviderHTTPTransport: Sendable {
    func send(_ request: URLRequest) async throws(ProviderFailure) -> ProviderHTTPResponse
    /// Sends `request` and reports to `observer` what the HTTP stack observes
    /// of this request only. The default reports nothing.
    func send(_ request: URLRequest, observer: ProviderTransferObserver?) async throws(ProviderFailure)
        -> ProviderHTTPResponse
}

extension ProviderHTTPTransport {
    public func send(_ request: URLRequest, observer: ProviderTransferObserver?) async throws(ProviderFailure)
        -> ProviderHTTPResponse {
        try await send(request)
    }
}

extension ProviderFailure {
    init(transportError error: Error) {
        if error is CancellationError {
            self = .cancelled
            return
        }
        switch (error as? URLError)?.code {
        case .cancelled?: self = .cancelled
        case .timedOut?: self = .timedOut
        case .notConnectedToInternet?, .networkConnectionLost?, .dataNotAllowed?, .internationalRoamingOff?:
            self = .network(offline: true)
        default: self = .network(offline: false)
        }
    }
}

/// URLSession transport with an ephemeral, cache-free, cookie-free
/// configuration. Redirects are refused so a credential header never follows
/// a response to another location.
///
/// The body is bounded where it is produced: the reader stops, cancels the
/// network task and fails the stream with `.invalidResponse(.tooLarge)` once a
/// response exceeds ``Limits/bodyBytes`` or ``Limits/chunks``, or if more
/// chunks are waiting than the consumer has taken. Nothing grows without bound
/// even if the consumer stops reading.
public final class URLSessionProviderTransport: ProviderHTTPTransport {
    public struct Limits: Hashable, Sendable {
        /// Largest body accepted from any endpoint this transport serves.
        public var bodyBytes: Int
        /// Most chunks one body may be delivered in (chunks end at line ends).
        public var chunks: Int
        /// Most chunks buffered for a consumer that has not taken them yet.
        public var bufferedChunks: Int
        /// Largest chunk; longer lines are split.
        public var chunkBytes: Int

        public init(bodyBytes: Int = ProviderRequestLimits.responseBytes, chunks: Int = 65_536,
                    bufferedChunks: Int = 65_536, chunkBytes: Int = 4_096) {
            self.bodyBytes = bodyBytes
            self.chunks = chunks
            self.bufferedChunks = bufferedChunks
            self.chunkBytes = chunkBytes
        }
    }

    private let session: URLSession
    private let limits: Limits

    public convenience init(timeout: TimeInterval = 30, limits: Limits = Limits()) {
        self.init(timeout: timeout, limits: limits, protocolClasses: nil)
    }

    /// `protocolClasses` lets tests serve responses from an in-process
    /// `URLProtocol` instead of the network.
    init(timeout: TimeInterval, limits: Limits, protocolClasses: [AnyClass]?) {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.urlCredentialStorage = nil
        configuration.waitsForConnectivity = false
        configuration.timeoutIntervalForRequest = timeout
        configuration.timeoutIntervalForResource = timeout
        configuration.tlsMinimumSupportedProtocolVersion = .TLSv12
        if let protocolClasses { configuration.protocolClasses = protocolClasses }
        session = URLSession(configuration: configuration, delegate: RedirectRefusal(), delegateQueue: nil)
        self.limits = limits
    }

    deinit { session.invalidateAndCancel() }

    public func send(_ request: URLRequest) async throws(ProviderFailure) -> ProviderHTTPResponse {
        try await send(request, observer: nil)
    }

    /// With an `observer`, a delegate attached to this request's task alone
    /// reports when the request was handed to URLSession, upload progress and
    /// when the response headers arrived. The delegate refuses redirects too.
    /// The observer's send admission is asked here once more, synchronously
    /// and immediately before URLSession gets the request, so nothing that
    /// happened since the adapter asked (the hop into this call included) is
    /// missed.
    public func send(_ request: URLRequest, observer: ProviderTransferObserver?) async throws(ProviderFailure)
        -> ProviderHTTPResponse {
        guard request.url?.scheme == "https" else { throw .invalidRequest(.payload) }
        let delegate = observer.map { TransferTaskDelegate(observer: $0, knownBodyBytes: Int64(request.httpBody?.count ?? 0)) }
        let bytes: URLSession.AsyncBytes
        let response: URLResponse
        try Task.checkCancellation(or: .cancelled)
        try observer?.admitSend()
        observer?.markRequestStarted()
        do {
            (bytes, response) = try await session.bytes(for: request, delegate: delegate)
        } catch {
            throw ProviderFailure(transportError: error)
        }
        observer?.markResponseStarted()
        let networkTask = bytes.task
        guard let http = response as? HTTPURLResponse else {
            networkTask.cancel()
            throw .invalidResponse(.unexpectedShape)
        }
        var headers: [String: String] = [:]
        for (key, value) in http.allHeaderFields {
            if let key = key as? String, let value = value as? String { headers[key.lowercased()] = value }
        }
        let body = Self.boundedBody(UncheckedBytes(bytes: bytes), limits: limits) { networkTask.cancel() }
        return ProviderHTTPResponse(status: http.statusCode, headers: headers, body: body)
    }

    /// Reads `bytes` into line-sized chunks, enforcing `limits` on the
    /// producer side. On overflow it fails the stream explicitly, stops
    /// reading and calls `cancel` (which cancels the network task). It does
    /// the same when the consumer ends the stream.
    static func boundedBody<Bytes: AsyncSequence & Sendable>(
        _ bytes: Bytes, limits: Limits, cancel: @escaping @Sendable () -> Void
    ) -> AsyncThrowingStream<Data, Error> where Bytes.Element == UInt8 {
        let (stream, continuation) = AsyncThrowingStream<Data, Error>.makeStream(
            bufferingPolicy: .bufferingOldest(max(1, limits.bufferedChunks)))
        // Registered before reading starts, so an early end by the consumer is never missed.
        let reader = OSAllocatedUnfairLock<Task<Void, Never>?>(initialState: nil)
        continuation.onTermination = { _ in
            reader.withLock { $0 }?.cancel()
            cancel()
        }
        let task = Task {
            var buffer = Data()
            buffer.reserveCapacity(min(limits.chunkBytes, 4_096))
            var total = 0
            var chunks = 0
            /// Returns false when reading must stop.
            func emit() -> Bool {
                guard !buffer.isEmpty else { return true }
                chunks += 1
                guard chunks <= limits.chunks else { return overflow() }
                switch continuation.yield(buffer) {
                case .enqueued:
                    buffer.removeAll(keepingCapacity: true)
                    return true
                case .dropped:
                    return overflow()
                case .terminated:
                    cancel()
                    return false
                @unknown default:
                    return overflow()
                }
            }
            func overflow() -> Bool {
                continuation.finish(throwing: ProviderFailure.invalidResponse(.tooLarge))
                cancel()
                return false
            }
            do {
                for try await byte in bytes {
                    total += 1
                    guard total <= limits.bodyBytes else {
                        _ = overflow()
                        return
                    }
                    buffer.append(byte)
                    // Yield at line ends so streamed events are not held back.
                    if byte == UInt8(ascii: "\n") || buffer.count >= limits.chunkBytes {
                        guard emit() else { return }
                    }
                }
                guard emit() else { return }
                continuation.finish()
            } catch {
                continuation.finish(throwing: error)
                cancel()
            }
        }
        reader.withLock { $0 = task }
        return stream
    }
}

/// `URLSession.AsyncBytes` is not declared `Sendable`; it is consumed by
/// exactly one reader task.
private struct UncheckedBytes: AsyncSequence, @unchecked Sendable {
    typealias Element = UInt8
    let bytes: URLSession.AsyncBytes
    func makeAsyncIterator() -> URLSession.AsyncBytes.AsyncIterator { bytes.makeAsyncIterator() }
}

/// Per-request delegate: reports only this task's upload progress to its own
/// observer. It refuses redirects itself, so attaching it never weakens the
/// session-wide refusal.
final class TransferTaskDelegate: NSObject, URLSessionTaskDelegate, Sendable {
    let observer: ProviderTransferObserver
    let knownBodyBytes: Int64

    init(observer: ProviderTransferObserver, knownBodyBytes: Int64) {
        self.observer = observer
        self.knownBodyBytes = knownBodyBytes
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didSendBodyData bytesSent: Int64,
                    totalBytesSent: Int64, totalBytesExpectedToSend: Int64) {
        observer.markBodySent(totalBytes: totalBytesSent, expectedBytes: totalBytesExpectedToSend,
                              knownBodyBytes: knownBodyBytes)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest) async -> URLRequest? {
        nil
    }
}

private final class RedirectRefusal: NSObject, URLSessionTaskDelegate, Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest) async -> URLRequest? {
        nil
    }
}
