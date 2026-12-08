import Foundation
import XCTest
@testable import RawttyPushCrypto

private struct TestVectorFile: Decodable {
    let protocolName: String
    let vectors: [TestVector]

    enum CodingKeys: String, CodingKey {
        case protocolName = "protocol"
        case vectors
    }
}

private struct TestVector: Decodable {
    let name: String
    let device_id: String
    let device_private_key_b64: String
    let ciphertext_b64: String
    let expect_ok: Bool
    let expected_plaintext_json: String?
}

final class RawttyPushCryptoTests: XCTestCase {
    func testHChaCha20RfcDraftVector() {
        // draft-irtf-cfrg-xchacha-03 Section 2.2.1 test vector
        let key = Data((0..<32).map { UInt8($0) })
        let nonce = Data([
            0x00, 0x00, 0x00, 0x09, 0x00, 0x00, 0x00, 0x4a,
            0x00, 0x00, 0x00, 0x00, 0x31, 0x41, 0x59, 0x27,
        ])
        let expected = Data([
            0x82, 0x41, 0x3b, 0x42, 0x27, 0xb2, 0x7b, 0xfe,
            0xd3, 0x0e, 0x42, 0x50, 0x8a, 0x87, 0x7d, 0x73,
            0xa0, 0xf9, 0xe4, 0xd5, 0x8a, 0x74, 0xa8, 0x53,
            0xc1, 0x2e, 0xc4, 0x13, 0x26, 0xd3, 0xec, 0xdc,
        ])
        XCTAssertEqual(RawttyPushCrypto.hChaCha20(key: key, nonce16: nonce), expected)
    }

    func testSharedPushV1TestVectors() throws {
        let thisFile = URL(fileURLWithPath: #filePath)
        // Tests/RawttyPushCryptoTests/RawttyPushCryptoTests.swift -> repo root
        let repoRoot = thisFile
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let vectorURL = repoRoot.appendingPathComponent("crypto/test-vectors/push-v1.json")
        let data = try Data(contentsOf: vectorURL)
        let vf = try JSONDecoder().decode(TestVectorFile.self, from: data)
        XCTAssertEqual(vf.protocolName, "rawtty-push-v1")
        XCTAssertGreaterThanOrEqual(vf.vectors.count, 4)

        for v in vf.vectors {
            if v.expect_ok {
                let got = try RawttyPushCrypto.decryptAlert(
                    devicePrivateKeyB64: v.device_private_key_b64,
                    deviceId: v.device_id,
                    ciphertextB64: v.ciphertext_b64
                )
                let expectedData = Data(v.expected_plaintext_json!.utf8)
                let expected = try JSONDecoder().decode(PushAlertPayload.self, from: expectedData)
                XCTAssertEqual(got, expected, "Vector \(v.name) mismatch")
            } else {
                XCTAssertThrowsError(
                    try RawttyPushCrypto.decryptAlert(
                        devicePrivateKeyB64: v.device_private_key_b64,
                        deviceId: v.device_id,
                        ciphertextB64: v.ciphertext_b64
                    ),
                    "Negative vector \(v.name) should have failed"
                )
            }
        }
    }
}
