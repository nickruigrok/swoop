import Foundation
import Network
import os

/// Receives the OAuth redirect on 127.0.0.1 for one sign-in attempt. It accepts
/// loopback connections only, answers exactly one callback request and is
/// closed on completion, cancellation or timeout. It never serves anything else.
public protocol CallbackListening: Sendable {
    var port: UInt16 { get }
    /// The query items of the first request to the callback path.
    func callback() async throws(ProviderFailure) -> [String: String]
    func close()
}

/// Starts a listener for one attempt.
public typealias CallbackListenerFactory = @Sendable () async throws(ProviderFailure) -> any CallbackListening

public final class LoopbackCallbackListener: CallbackListening {
    private struct State {
        var waiter: CheckedContinuation<[String: String], Error>?
        var result: Result<[String: String], ProviderFailure>?
        var closed = false
        var receiving: [ObjectIdentifier: NWConnection] = [:]
    }

    public let port: UInt16
    private let listener: NWListener
    private let queue: DispatchQueue
    private let state = OSAllocatedUnfairLock(initialState: State())

    static let maximumRequestBytes = 16 * 1_024

    private init(listener: NWListener, port: UInt16, queue: DispatchQueue) {
        self.listener = listener
        self.port = port
        self.queue = queue
    }

    /// Binds the preferred port, or any free port if it is taken. Only the port
    /// may differ between attempts, so the redirect URI stays valid.
    public static func start(preferredPort: UInt16 = PlanConstants.preferredCallbackPort) async throws(ProviderFailure)
        -> LoopbackCallbackListener {
        do {
            return try await bind(port: preferredPort)
        } catch {
            return try await bind(port: 0)
        }
    }

    private static func bind(port: UInt16) async throws(ProviderFailure) -> LoopbackCallbackListener {
        let parameters = NWParameters.tcp
        parameters.requiredInterfaceType = .loopback
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: NWEndpoint.Port(rawValue: port) ?? .any)
        parameters.acceptLocalOnly = true
        let listener: NWListener
        do {
            listener = try NWListener(using: parameters)
        } catch {
            throw .network(offline: false)
        }
        let queue = DispatchQueue(label: "swoop.provider.callback-listener")
        let ready = OSAllocatedUnfairLock<CheckedContinuation<UInt16, Error>?>(initialState: nil)
        let boundPort: UInt16
        do {
            boundPort = try await withCheckedThrowingContinuation { continuation in
                ready.withLock { $0 = continuation }
                listener.stateUpdateHandler = { state in
                    switch state {
                    case .ready:
                        ready.withLock { $0.take() }?.resume(returning: listener.port?.rawValue ?? 0)
                    case .failed(let error), .waiting(let error):
                        ready.withLock { $0.take() }?.resume(throwing: error)
                    case .cancelled:
                        ready.withLock { $0.take() }?.resume(throwing: CancellationError())
                    default:
                        break
                    }
                }
                listener.newConnectionHandler = { $0.cancel() }
                listener.start(queue: queue)
            }
        } catch {
            listener.cancel()
            throw .network(offline: false)
        }
        guard boundPort != 0 else {
            listener.cancel()
            throw .network(offline: false)
        }
        let result = LoopbackCallbackListener(listener: listener, port: boundPort, queue: queue)
        listener.stateUpdateHandler = { [weak result] state in
            if case .failed = state { result?.deliver(.failure(.network(offline: false))) }
        }
        listener.newConnectionHandler = { [weak result] connection in
            guard let result else { return connection.cancel() }
            result.accept(connection)
        }
        return result
    }

    public func callback() async throws(ProviderFailure) -> [String: String] {
        do {
            return try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { continuation in
                    let early: Result<[String: String], ProviderFailure>? = state.withLock { state in
                        if let result = state.result { return result }
                        state.waiter = continuation
                        return nil
                    }
                    if let early { continuation.resume(with: early) }
                }
            } onCancel: {
                deliver(.failure(.cancelled))
            }
        } catch let failure as ProviderFailure {
            throw failure
        } catch {
            throw .cancelled
        }
    }

    public func close() {
        deliver(.failure(.cancelled))
    }

    private func deliver(_ result: Result<[String: String], ProviderFailure>) {
        let waiter: CheckedContinuation<[String: String], Error>? = state.withLock { state in
            guard state.result == nil else { return nil }
            state.result = result
            state.closed = true
            return state.waiter.take()
        }
        listener.cancel()
        let connections = state.withLock { state in
            defer { state.receiving.removeAll() }
            return Array(state.receiving.values)
        }
        for connection in connections { connection.cancel() }
        waiter?.resume(with: result.mapError { $0 as Error })
    }

    private func accept(_ connection: NWConnection) {
        let id = ObjectIdentifier(connection)
        let accepted = state.withLock { state in
            guard !state.closed, state.receiving.count < 8 else { return false }
            state.receiving[id] = connection
            return true
        }
        guard accepted else { return connection.cancel() }
        queue.asyncAfter(deadline: .now() + 5) { [weak self, weak connection] in
            guard let connection, let self else { return }
            if self.state.withLock({ $0.receiving.removeValue(forKey: id) != nil }) {
                connection.cancel()
            }
        }
        connection.start(queue: queue)
        receive(on: connection, buffer: Data())
    }

    private func receive(on connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 4_096) { [weak self] content, _, isComplete, error in
            guard let self else { return connection.cancel() }
            var buffer = buffer
            if let content { buffer.append(content) }
            let completeHeaders = buffer.firstRange(of: Data("\r\n\r\n".utf8)) != nil
            if !completeHeaders, error == nil, !isComplete, buffer.count < Self.maximumRequestBytes {
                self.receive(on: connection, buffer: buffer)
                return
            }
            let active = self.state.withLock { $0.receiving.removeValue(forKey: ObjectIdentifier(connection)) != nil }
            guard active, let request = LoopbackHTTP.parse(buffer) else { return connection.cancel() }
            self.respond(to: request, on: connection)
        }
    }

    private func respond(to request: LoopbackHTTP.Request, on connection: NWConnection) {
        let isCallback = request.method == "GET" && request.path == PlanConstants.callbackPath
        let response = isCallback ? LoopbackHTTP.completionResponse : LoopbackHTTP.notFoundResponse
        connection.send(content: response, completion: .contentProcessed { _ in connection.cancel() })
        if isCallback { deliver(.success(request.query)) }
    }
}

/// Minimal parsing of the single redirect request.
enum LoopbackHTTP {
    struct Request: Hashable {
        let method: String
        let path: String
        let query: [String: String]
    }

    /// Parses the request line once the header block is complete.
    static func parse(_ data: Data) -> Request? {
        guard data.count <= LoopbackCallbackListener.maximumRequestBytes,
              let end = data.firstRange(of: Data("\r\n\r\n".utf8)),
              let head = String(data: data[..<end.lowerBound], encoding: .utf8),
              let requestLine = head.split(separator: "\r\n", omittingEmptySubsequences: false).first else { return nil }
        let parts = requestLine.split(separator: " ")
        guard parts.count == 3, parts[2].hasPrefix("HTTP/1."),
              var components = URLComponents(string: String(parts[1])) else { return nil }
        // Form-encoded queries use '+' for space. Decode escaped literal plus signs only afterwards.
        components.percentEncodedQuery = components.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%20")
        var query: [String: String] = [:]
        for item in components.queryItems ?? [] where query[item.name] == nil {
            query[item.name] = item.value ?? ""
        }
        return Request(method: String(parts[0]), path: components.path, query: query)
    }

    static let completionResponse = response(status: "200 OK", body: """
    <!doctype html><meta charset="utf-8"><title>Swoop</title>\
    <p style="font:15px -apple-system,sans-serif;margin:3em">Swoop received the sign-in result. You can close this tab.</p>
    """)

    static let notFoundResponse = response(status: "404 Not Found", body: "")

    private static func response(status: String, body: String) -> Data {
        let bytes = Data(body.utf8)
        let head = "HTTP/1.1 \(status)\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: \(bytes.count)\r\n"
            + "Cache-Control: no-store\r\nReferrer-Policy: no-referrer\r\nConnection: close\r\n\r\n"
        return Data(head.utf8) + bytes
    }
}

extension Optional {
    fileprivate mutating func take() -> Wrapped? {
        defer { self = nil }
        return self
    }
}
