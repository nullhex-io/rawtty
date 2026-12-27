import CryptoKit
import Foundation

public struct PushAlertPayload: Codable, Equatable, Sendable {
    public let v: Int
    public let terminal_id: String
    public let title: String
    public let body: String
    public let status: String
    public let ts: UInt64
    /// Nil from a host too old to send it.
    public let host_id: String?

    public init(v: Int, terminal_id: String, title: String, body: String, status: String, ts: UInt64,
                host_id: String? = nil) {
        self.v = v
        self.terminal_id = terminal_id
        self.title = title
        self.body = body
        self.status = status
        self.ts = ts
        self.host_id = host_id
    }
}

public enum PushCryptoError: Error, Equatable {
    case invalidBase64
    case invalidKeyLength
    case invalidEnvelopeLength
    case unsupportedVersion(UInt8)
    case emptyDeviceId
    case decryptFailed
    case invalidPayload
}

public enum RawttyPushCrypto {
    public static let protocolVersion: UInt8 = 1
    public static let headerLength = 1 + 32 + 24
    public static let tagLength = 16
    public static let maxPlaintextBytes = 1024
    private static let hkdfInfo = Data("rawtty-push-v1".utf8)

    public static func decodeBase64URL(_ input: String) -> Data? {
        var s = input.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        let rem = s.count % 4
        if rem == 2 {
            s += "=="
        } else if rem == 3 {
            s += "="
        } else if rem == 1 {
            return nil
        }
        return Data(base64Encoded: s)
    }

    public static func encodeBase64URL(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    /// Generates a new X25519 device keypair, returning `(privateKeyB64Url, publicKeyB64Url)`.
    public static func generateDeviceKeypair() -> (privateKeyB64: String, publicKeyB64: String) {
        let priv = Curve25519.KeyAgreement.PrivateKey()
        return (
            encodeBase64URL(priv.rawRepresentation),
            encodeBase64URL(priv.publicKey.rawRepresentation)
        )
    }

    /// Pure-Swift HChaCha20 per draft-irtf-cfrg-xchacha-03 Section 2.2.
    public static func hChaCha20(key: Data, nonce16: Data) -> Data {
        precondition(key.count == 32 && nonce16.count == 16)

        @inline(__always)
        func loadLE32(_ data: Data, _ offset: Int) -> UInt32 {
            let b0 = UInt32(data[data.startIndex + offset])
            let b1 = UInt32(data[data.startIndex + offset + 1]) << 8
            let b2 = UInt32(data[data.startIndex + offset + 2]) << 16
            let b3 = UInt32(data[data.startIndex + offset + 3]) << 24
            return b0 | b1 | b2 | b3
        }

        @inline(__always)
        func rotl(_ v: UInt32, _ n: UInt32) -> UInt32 {
            (v << n) | (v >> (32 - n))
        }

        @inline(__always)
        func qr(_ s: inout [UInt32], _ a: Int, _ b: Int, _ c: Int, _ d: Int) {
            s[a] = s[a] &+ s[b]; s[d] = rotl(s[d] ^ s[a], 16)
            s[c] = s[c] &+ s[d]; s[b] = rotl(s[b] ^ s[c], 12)
            s[a] = s[a] &+ s[b]; s[d] = rotl(s[d] ^ s[a], 8)
            s[c] = s[c] &+ s[d]; s[b] = rotl(s[b] ^ s[c], 7)
        }

        var state: [UInt32] = [
            0x6170_7865, 0x3320_646e, 0x7962_2d32, 0x6b20_6574,
            loadLE32(key, 0), loadLE32(key, 4), loadLE32(key, 8), loadLE32(key, 12),
            loadLE32(key, 16), loadLE32(key, 20), loadLE32(key, 24), loadLE32(key, 28),
            loadLE32(nonce16, 0), loadLE32(nonce16, 4), loadLE32(nonce16, 8), loadLE32(nonce16, 12),
        ]

        for _ in 0..<10 {
            qr(&state, 0, 4, 8, 12)
            qr(&state, 1, 5, 9, 13)
            qr(&state, 2, 6, 10, 14)
            qr(&state, 3, 7, 11, 15)
            qr(&state, 0, 5, 10, 15)
            qr(&state, 1, 6, 11, 12)
            qr(&state, 2, 7, 8, 13)
            qr(&state, 3, 4, 9, 14)
        }

        var out = Data(capacity: 32)
        for idx in [0, 1, 2, 3, 12, 13, 14, 15] {
            var le = state[idx].littleEndian
            withUnsafeBytes(of: &le) { out.append(contentsOf: $0) }
        }
        return out
    }

    public static func decryptBytes(
        devicePrivateKey: Data,
        deviceId: String,
        envelope: Data
    ) throws -> Data {
        guard !deviceId.isEmpty else {
            throw PushCryptoError.emptyDeviceId
        }
        guard devicePrivateKey.count == 32 else {
            throw PushCryptoError.invalidKeyLength
        }
        guard envelope.count >= headerLength + tagLength,
              envelope.count <= headerLength + maxPlaintextBytes + tagLength else {
            throw PushCryptoError.invalidEnvelopeLength
        }
        let version = envelope[envelope.startIndex]
        guard version == protocolVersion else {
            throw PushCryptoError.unsupportedVersion(version)
        }

        let s = envelope.startIndex
        let ephPubData = Data(envelope[(s + 1)..<(s + 33)])
        let nonce24 = Data(envelope[(s + 33)..<(s + 57)])
        let ctStart = s + 57
        let tagStart = envelope.endIndex - tagLength
        let ciphertext = Data(envelope[ctStart..<tagStart])
        let tag = Data(envelope[tagStart..<envelope.endIndex])

        let devPriv: Curve25519.KeyAgreement.PrivateKey
        let ephPub: Curve25519.KeyAgreement.PublicKey
        do {
            devPriv = try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: devicePrivateKey)
            ephPub = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: ephPubData)
        } catch {
            throw PushCryptoError.decryptFailed
        }

        let sharedSecret: SharedSecret
        do {
            sharedSecret = try devPriv.sharedSecretFromKeyAgreement(with: ephPub)
        } catch {
            throw PushCryptoError.decryptFailed
        }

        var salt = Data(capacity: 64)
        salt.append(ephPubData)
        salt.append(devPriv.publicKey.rawRepresentation)

        let aeadKey = sharedSecret.hkdfDerivedSymmetricKey(
            using: SHA256.self,
            salt: salt,
            sharedInfo: hkdfInfo,
            outputByteCount: 32
        )
        let aeadKeyBytes = aeadKey.withUnsafeBytes { Data($0) }
        let subkey = hChaCha20(key: aeadKeyBytes, nonce16: Data(nonce24.prefix(16)))

        var chachaNonceBytes = Data([0, 0, 0, 0])
        chachaNonceBytes.append(nonce24.suffix(8))

        let aad = Data("rawtty-push-v1:\(deviceId)".utf8)
        do {
            let nonce12 = try ChaChaPoly.Nonce(data: chachaNonceBytes)
            let box = try ChaChaPoly.SealedBox(nonce: nonce12, ciphertext: ciphertext, tag: tag)
            return try ChaChaPoly.open(box, using: SymmetricKey(data: subkey), authenticating: aad)
        } catch {
            throw PushCryptoError.decryptFailed
        }
    }

    public static func decryptAlert(
        devicePrivateKeyB64: String,
        deviceId: String,
        ciphertextB64: String
    ) throws -> PushAlertPayload {
        guard let privData = decodeBase64URL(devicePrivateKeyB64),
              let envData = decodeBase64URL(ciphertextB64) else {
            throw PushCryptoError.invalidBase64
        }
        let plain = try decryptBytes(
            devicePrivateKey: privData,
            deviceId: deviceId,
            envelope: envData
        )
        let alert: PushAlertPayload
        do {
            alert = try JSONDecoder().decode(PushAlertPayload.self, from: plain)
        } catch {
            throw PushCryptoError.invalidPayload
        }
        guard alert.v == Int(protocolVersion) else {
            throw PushCryptoError.unsupportedVersion(UInt8(clamping: alert.v))
        }
        return alert
    }
}
