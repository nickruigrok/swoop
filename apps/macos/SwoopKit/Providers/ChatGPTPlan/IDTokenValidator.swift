import Foundation
import Security

/// One RSA signing key from the issuer's published JWKS.
public struct RSAJSONWebKey: Hashable, Sendable {
    public let keyID: String
    public let modulus: Data
    public let exponent: Data

    public init(keyID: String, modulus: Data, exponent: Data) {
        self.keyID = keyID
        self.modulus = modulus
        self.exponent = exponent
    }

    /// Parses `{"keys": [...]}`, keeping RSA signature keys only.
    static func parseSet(_ data: Data) throws(ProviderFailure) -> [RSAJSONWebKey] {
        guard let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let keys = object["keys"] as? [[String: Any]] else { throw .invalidResponse(.unexpectedShape) }
        return keys.compactMap { key in
            guard key["kty"] as? String == "RSA", (key["use"] as? String ?? "sig") == "sig",
                  (key["alg"] as? String ?? "RS256") == "RS256",
                  let kid = key["kid"] as? String,
                  let n = (key["n"] as? String).flatMap(JWT.base64URLDecode),
                  let e = (key["e"] as? String).flatMap(JWT.base64URLDecode),
                  n.count >= 256 else { return nil }
            return RSAJSONWebKey(keyID: kid, modulus: n, exponent: e)
        }
    }

    /// A Security framework key from the PKCS#1 `RSAPublicKey` encoding.
    func secKey() -> SecKey? {
        let der = DER.sequence(DER.unsignedInteger(modulus) + DER.unsignedInteger(exponent))
        let attributes: [String: Any] = [
            kSecAttrKeyType as String: kSecAttrKeyTypeRSA,
            kSecAttrKeyClass as String: kSecAttrKeyClassPublic,
        ]
        return SecKeyCreateWithData(der as CFData, attributes as CFDictionary, nil)
    }
}

/// Supplies the issuer's signing keys.
public protocol JSONWebKeySource: Sendable {
    /// Returns the keys, fetching again when `refresh` is set.
    func keys(refresh: Bool) async throws(ProviderFailure) -> [RSAJSONWebKey]
}

/// Fetches and caches the published JWKS in memory.
public actor RemoteJSONWebKeySource: JSONWebKeySource {
    private let transport: any ProviderHTTPTransport
    private var cached: [RSAJSONWebKey]?

    public init(transport: any ProviderHTTPTransport) { self.transport = transport }

    public func keys(refresh: Bool) async throws(ProviderFailure) -> [RSAJSONWebKey] {
        if !refresh, let cached { return cached }
        var request = URLRequest(url: PlanConstants.jwksURL, cachePolicy: .reloadIgnoringLocalAndRemoteCacheData)
        request.httpMethod = "GET"
        let response = try await transport.send(request)
        guard response.status == 200 else { throw .serviceUnavailable }
        let keys = try RSAJSONWebKey.parseSet(try await response.collect(limit: 64 * 1_024))
        cached = keys
        return keys
    }
}

/// Claims Swoop uses from a validated ID token.
public struct IDTokenClaims: Hashable, Sendable {
    /// Opaque, stable account identity. Does not identify a workspace.
    public let subject: String
    public let email: String?
}

/// Verifies an ID token's RS256 signature against the issuer's keys and checks
/// issuer, audience, expiry and nonce.
struct IDTokenValidator: Sendable {
    let keys: any JSONWebKeySource
    var leeway: TimeInterval = 120

    enum Problem: Error, Hashable, Sendable {
        case malformed, unsupportedAlgorithm, unknownKey, badSignature
        case issuer, audience, expired, nonce, subject
        case keysUnavailable(ProviderFailure)
    }

    func validate(_ token: SecretToken, clientID: String, nonce: String?, now: Date) async throws(Problem) -> IDTokenClaims {
        let parts = token.value.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3,
              let headerData = JWT.base64URLDecode(String(parts[0])),
              let payloadData = JWT.base64URLDecode(String(parts[1])),
              let signature = JWT.base64URLDecode(String(parts[2])),
              let header = (try? JSONSerialization.jsonObject(with: headerData)) as? [String: Any],
              let claims = (try? JSONSerialization.jsonObject(with: payloadData)) as? [String: Any] else {
            throw .malformed
        }
        guard header["alg"] as? String == "RS256" else { throw .unsupportedAlgorithm }
        let keyID = header["kid"] as? String
        let signedInput = Data("\(parts[0]).\(parts[1])".utf8)

        var key = try await findKey(keyID, refresh: false)
        if key == nil { key = try await findKey(keyID, refresh: true) }
        guard let key, let secKey = key.secKey() else { throw .unknownKey }
        guard SecKeyVerifySignature(secKey, .rsaSignatureMessagePKCS1v15SHA256, signedInput as CFData,
                                    signature as CFData, nil) else { throw .badSignature }

        guard claims["iss"] as? String == PlanConstants.issuer else { throw .issuer }
        let audiences = (claims["aud"] as? [String]) ?? (claims["aud"] as? String).map { [$0] } ?? []
        guard audiences.contains(clientID) else { throw .audience }
        guard let exp = (claims["exp"] as? NSNumber)?.doubleValue,
              Date(timeIntervalSince1970: exp + leeway) > now else { throw .expired }
        if let nonce {
            guard let claimed = claims["nonce"] as? String, PlanCallback.constantTimeEqual(claimed, nonce) else {
                throw .nonce
            }
        }
        guard let subject = claims["sub"] as? String, !subject.isEmpty, subject.count <= 255 else { throw .subject }
        let email = (claims["email"] as? String).flatMap { $0.count <= 320 ? $0 : nil }
        return IDTokenClaims(subject: subject, email: email)
    }

    private func findKey(_ keyID: String?, refresh: Bool) async throws(Problem) -> RSAJSONWebKey? {
        let available: [RSAJSONWebKey]
        do {
            available = try await keys.keys(refresh: refresh)
        } catch {
            throw .keysUnavailable(error)
        }
        if let keyID { return available.first { $0.keyID == keyID } }
        return available.count == 1 ? available[0] : nil
    }
}

enum JWT {
    static func base64URLDecode(_ text: String) -> Data? {
        var base64 = text.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        guard !base64.contains("=") else { return nil }
        base64 += String(repeating: "=", count: (4 - base64.count % 4) % 4)
        return Data(base64Encoded: base64)
    }
}

/// Just enough DER to encode an RSA public key.
enum DER {
    static func length(_ count: Int) -> Data {
        if count < 0x80 { return Data([UInt8(count)]) }
        var bytes: [UInt8] = []
        var value = count
        while value > 0 {
            bytes.insert(UInt8(value & 0xFF), at: 0)
            value >>= 8
        }
        return Data([0x80 | UInt8(bytes.count)] + bytes)
    }

    static func unsignedInteger(_ magnitude: Data) -> Data {
        var bytes = Data(magnitude.drop { $0 == 0 })
        if bytes.isEmpty { bytes = Data([0]) }
        if bytes[bytes.startIndex] & 0x80 != 0 { bytes.insert(0, at: bytes.startIndex) }
        return Data([0x02]) + length(bytes.count) + bytes
    }

    static func sequence(_ content: Data) -> Data {
        Data([0x30]) + length(content.count) + content
    }
}
