import Foundation
import os
import Security
import Testing
@testable import SwoopKit

/// Monotonic clock that only moves when a test advances it.
final class ManualProviderClock: ProviderClock {
    private struct Sleeper {
        let deadline: UInt64
        let continuation: CheckedContinuation<Void, Error>
    }

    private struct State {
        var now: UInt64 = 1_000_000_000
        var sleepers: [UUID: Sleeper] = [:]
        var cancelled: Set<UUID> = []
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    func now() -> UInt64 { state.withLock { $0.now } }

    var sleeperCount: Int { state.withLock { $0.sleepers.count } }

    func hasSleeper(until deadline: UInt64) -> Bool {
        state.withLock { state in state.sleepers.values.contains { $0.deadline == deadline } }
    }

    func sleep(until deadline: UInt64) async throws {
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                let resume: Result<Void, Error>? = state.withLock { state in
                    if state.cancelled.remove(id) != nil { return .failure(CancellationError()) }
                    if deadline <= state.now { return .success(()) }
                    state.sleepers[id] = Sleeper(deadline: deadline, continuation: continuation)
                    return nil
                }
                if let resume { continuation.resume(with: resume) }
            }
        } onCancel: {
            let sleeper: Sleeper? = state.withLock { state in
                if let sleeper = state.sleepers.removeValue(forKey: id) { return sleeper }
                state.cancelled.insert(id)
                return nil
            }
            sleeper?.continuation.resume(throwing: CancellationError())
        }
    }

    func advance(by duration: Duration) {
        let (seconds, attoseconds) = duration.components
        let nanoseconds = UInt64(seconds) * 1_000_000_000 + UInt64(attoseconds / 1_000_000_000)
        let due: [Sleeper] = state.withLock { state in
            state.now += nanoseconds
            let now = state.now
            let ready = state.sleepers.filter { $0.value.deadline <= now }
            for key in ready.keys { state.sleepers.removeValue(forKey: key) }
            return Array(ready.values)
        }
        for sleeper in due { sleeper.continuation.resume() }
    }
}

/// Waits (by yielding, with a bound) until `condition` holds.
func eventually(_ condition: @Sendable () async -> Bool) async -> Bool {
    for _ in 0..<2_000 {
        if await condition() { return true }
        await Task.yield()
        try? await Task.sleep(nanoseconds: 1_000_000)
    }
    return await condition()
}

final class InMemorySecretStore: SecretStore {
    private let items = OSAllocatedUnfairLock<[String: Data]>(initialState: [:])

    func read(_ key: SecretKey) throws(SecretStoreError) -> Data? { items.withLock { $0[key.account] } }
    func write(_ data: Data, for key: SecretKey) throws(SecretStoreError) { items.withLock { $0[key.account] = data } }
    func delete(_ key: SecretKey) throws(SecretStoreError) { _ = items.withLock { $0.removeValue(forKey: key.account) } }

    var accounts: Set<String> { items.withLock { Set($0.keys) } }
    var allBytes: Data { items.withLock { $0.values.reduce(Data(), +) } }
}

final class InMemoryPreferences: ProviderPreferencesStore {
    private let stored = OSAllocatedUnfairLock<Data?>(initialState: nil)

    func load() -> ProviderPreferences {
        guard let data = stored.withLock({ $0 }) else { return ProviderPreferences() }
        return (try? JSONDecoder().decode(ProviderPreferences.self, from: data)) ?? ProviderPreferences()
    }

    func save(_ preferences: ProviderPreferences) {
        stored.withLock { $0 = try? JSONEncoder().encode(preferences) }
    }

    var json: String { stored.withLock { $0.flatMap { String(data: $0, encoding: .utf8) } } ?? "" }
}

/// Records every request and answers from a handler. Never touches the network.
final class ScriptedTransport: ProviderHTTPTransport {
    typealias Handler = @Sendable (URLRequest) async throws(ProviderFailure) -> ProviderHTTPResponse

    private let recorded = OSAllocatedUnfairLock<[URLRequest]>(initialState: [])
    private let handler: Handler

    init(_ handler: @escaping Handler) { self.handler = handler }

    static func refusingAll() -> ScriptedTransport {
        ScriptedTransport { _ throws(ProviderFailure) in throw .network(offline: true) }
    }

    var requests: [URLRequest] { recorded.withLock { $0 } }

    func send(_ request: URLRequest) async throws(ProviderFailure) -> ProviderHTTPResponse {
        recorded.withLock { $0.append(request) }
        return try await handler(request)
    }
}

enum HTTPFixtures {
    static func response(status: Int = 200, contentType: String = "application/json", body: Data,
                         chunkSize: Int = 37) -> ProviderHTTPResponse {
        let chunks = stride(from: 0, to: body.count, by: chunkSize).map { body[$0..<min($0 + chunkSize, body.count)] }
        let stream = AsyncThrowingStream<Data, Error> { continuation in
            for chunk in chunks { continuation.yield(Data(chunk)) }
            continuation.finish()
        }
        return ProviderHTTPResponse(status: status, headers: ["content-type": contentType], body: stream)
    }

    static func json(_ object: Any, status: Int = 200) -> ProviderHTTPResponse {
        response(status: status, body: try! JSONSerialization.data(withJSONObject: object))
    }

    static func sse(_ events: [[String: Any]], crlf: Bool = false) -> ProviderHTTPResponse {
        let newline = crlf ? "\r\n" : "\n"
        var text = ": keep-alive\(newline)\(newline)"
        for event in events {
            let data = String(data: try! JSONSerialization.data(withJSONObject: event), encoding: .utf8)!
            text += "event: \(event["type"] as? String ?? "message")\(newline)data: \(data)\(newline)\(newline)"
        }
        return response(contentType: "text/event-stream; charset=utf-8", body: Data(text.utf8))
    }

    static func completedEvents(text: String) -> [[String: Any]] {
        [
            ["type": "response.created", "response": ["id": "resp_synthetic", "status": "in_progress"]],
            ["type": "response.output_text.delta", "delta": String(text.prefix(5))],
            ["type": "response.completed", "response": [
                "id": "resp_synthetic", "status": "completed",
                "output": [
                    ["type": "reasoning", "summary": [] as [Any]],
                    ["type": "message", "role": "assistant", "content": [["type": "output_text", "text": text]]],
                ],
            ] as [String: Any]],
        ]
    }

    static func completed(text: String) -> ProviderHTTPResponse { sse(completedEvents(text: text)) }
}

enum ProposalFixtures {
    static let elements = [
        ProposalElement(id: "e1", role: "searchField", label: "Search", actions: [.highlight, .focus, .insertUserText]),
        ProposalElement(id: "e2", role: "button", label: "Filters", actions: [.highlight, .openMenu]),
        ProposalElement(id: "e3", role: "scrollArea", label: nil, actions: [.highlight, .scroll]),
    ]

    static func draft(image: ApprovedImage? = nil) -> ProviderRequestDraft {
        ProviderRequestDraft(instruction: "find search and type invoice", elements: elements,
                             userTexts: [UserTextReference(id: "t1", text: "invoice")],
                             priorOutcomes: ["focus e1: verified"], image: image)
    }

    static func request(image: ApprovedImage? = nil) -> ProviderRequest {
        ProviderRequest(id: ProviderRequestID(), generation: ProviderGeneration(4), draft: draft(image: image))
    }

    static func json(kind: String, element: String? = nil, direction: String? = nil,
                     region: [String: Double]? = nil, textRef: String? = nil, message: String = "ok") -> String {
        let object: [String: Any] = [
            "kind": kind,
            "element_id": element.map { $0 as Any } ?? NSNull(),
            "direction": direction.map { $0 as Any } ?? NSNull(),
            "region": region.map { $0 as Any } ?? NSNull(),
            "text_ref": textRef.map { $0 as Any } ?? NSNull(),
            "message": message,
        ]
        return String(data: try! JSONSerialization.data(withJSONObject: object, options: .sortedKeys), encoding: .utf8)!
    }

    static let focusSearch = json(kind: "focus", element: "e1", message: "Focus the search field.")

    static var syntheticImage: ApprovedImage {
        ApprovedImage(data: ModelVerification.solidPNG(red: 1, green: 0, blue: 0, size: 8)!, format: .png,
                      pixelWidth: 8, pixelHeight: 8)
    }
}

/// An RSA key pair generated in memory (never stored in a keychain) to sign
/// synthetic ID tokens.
struct TestSigningKey: @unchecked Sendable {
    let privateKey: SecKey
    let jwk: RSAJSONWebKey

    init(keyID: String = "test-key") throws {
        let attributes: [String: Any] = [kSecAttrKeyType as String: kSecAttrKeyTypeRSA, kSecAttrKeySizeInBits as String: 2048]
        var error: Unmanaged<CFError>?
        guard let key = SecKeyCreateRandomKey(attributes as CFDictionary, &error),
              let publicKey = SecKeyCopyPublicKey(key),
              let der = SecKeyCopyExternalRepresentation(publicKey, &error) as Data? else {
            throw CancellationError()
        }
        privateKey = key
        let (modulus, exponent) = try Self.parsePKCS1(der)
        jwk = RSAJSONWebKey(keyID: keyID, modulus: modulus, exponent: exponent)
    }

    func sign(claims: [String: Any], header: [String: Any]? = nil) -> String {
        let header = header ?? ["alg": "RS256", "kid": jwk.keyID, "typ": "JWT"]
        let encodedHeader = AuthorizationAttempt.base64URL(try! JSONSerialization.data(withJSONObject: header))
        let encodedClaims = AuthorizationAttempt.base64URL(try! JSONSerialization.data(withJSONObject: claims))
        let input = Data("\(encodedHeader).\(encodedClaims)".utf8)
        let signature = SecKeyCreateSignature(privateKey, .rsaSignatureMessagePKCS1v15SHA256, input as CFData, nil)! as Data
        return "\(encodedHeader).\(encodedClaims).\(AuthorizationAttempt.base64URL(signature))"
    }

    var jwksJSON: [String: Any] {
        ["keys": [["kty": "RSA", "kid": jwk.keyID, "use": "sig", "alg": "RS256",
                   "n": AuthorizationAttempt.base64URL(jwk.modulus), "e": AuthorizationAttempt.base64URL(jwk.exponent)]]]
    }

    private static func parsePKCS1(_ der: Data) throws -> (Data, Data) {
        var bytes = [UInt8](der)[...]
        func readLength() throws -> Int {
            let first = bytes.removeFirst()
            if first < 0x80 { return Int(first) }
            var length = 0
            for _ in 0..<Int(first & 0x7F) { length = length << 8 | Int(bytes.removeFirst()) }
            return length
        }
        func readInteger() throws -> Data {
            guard bytes.removeFirst() == 0x02 else { throw CancellationError() }
            let length = try readLength()
            let value = Data(bytes.prefix(length))
            bytes = bytes.dropFirst(length)
            return value
        }
        guard bytes.removeFirst() == 0x30 else { throw CancellationError() }
        _ = try readLength()
        return (try readInteger(), try readInteger())
    }
}

struct StaticKeys: JSONWebKeySource {
    let available: [RSAJSONWebKey]
    func keys(refresh: Bool) async throws(ProviderFailure) -> [RSAJSONWebKey] { available }
}
