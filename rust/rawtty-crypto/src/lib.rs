//! Content-blind E2E push notification envelope (`push-v1`).
//!
//! Wire format (base64url without padding):
//! `[version: 1B = 0x01][ephemeral_x25519_pub: 32B][xchacha20_nonce: 24B][ciphertext || tag]`
//!
//! KDF: `HKDF-SHA256(ikm = X25519(eph_priv, dev_pub), salt = eph_pub || dev_pub, info = "rawtty-push-v1")` -> 32B key
//! AAD: `"rawtty-push-v1:" || device_id`
//! AEAD: `XChaCha20-Poly1305` (draft-irtf-cfrg-xchacha-03)

use base64::engine::general_purpose::URL_SAFE_NO_PAD;
use base64::Engine;
use chacha20poly1305::aead::{Aead, KeyInit, Payload};
use chacha20poly1305::{XChaCha20Poly1305, XNonce};
use hkdf::Hkdf;
use rand_core::{OsRng, RngCore};
use serde::{Deserialize, Serialize};
use sha2::Sha256;
use thiserror::Error;
use x25519_dalek::{PublicKey, StaticSecret};
use zeroize::Zeroize;

pub const PROTOCOL_VERSION: u8 = 1;
pub const HKDF_INFO: &[u8] = b"rawtty-push-v1";
pub const PAIRING_SAS_INFO: &[u8] = b"rawtty-pair-sas-v1";
pub const AAD_PREFIX: &str = "rawtty-push-v1:";
pub const MAX_PLAINTEXT_BYTES: usize = 1024;
pub const HEADER_LEN: usize = 1 + 32 + 24;
pub const TAG_LEN: usize = 16;

/// Generate `num_bytes` of cryptographically secure OS randomness as base64url (no pad).
pub fn generate_random_b64url(num_bytes: usize) -> String {
    let mut raw = vec![0u8; num_bytes];
    OsRng.fill_bytes(&mut raw);
    let out = URL_SAFE_NO_PAD.encode(&raw);
    raw.zeroize();
    out
}

/// Derive a deterministic 6-digit pairing Short Authentication String (`NNN-NNN`)
/// bound to `(pair_secret, nonce, permanent_ssh_pubkey)` using HKDF-SHA256.
pub fn derive_pairing_sas(
    pair_secret_b64: &str,
    nonce: &str,
    ssh_pubkey: &str,
) -> Result<String, CryptoError> {
    let secret = URL_SAFE_NO_PAD
        .decode(pair_secret_b64.trim())
        .map_err(|_| CryptoError::InvalidBase64)?;
    if secret.len() < 16 {
        return Err(CryptoError::InvalidKeyLength);
    }
    // Algorithm and key only: the phone also has the key's comment here, the host does not.
    let key: Vec<&str> = ssh_pubkey.split_whitespace().take(2).collect();
    let key = key.join(" ");
    let mut info = Vec::with_capacity(PAIRING_SAS_INFO.len() + nonce.len() + key.len() + 2);
    info.extend_from_slice(PAIRING_SAS_INFO);
    info.push(b':');
    info.extend_from_slice(nonce.trim().as_bytes());
    info.push(b':');
    info.extend_from_slice(key.as_bytes());

    let hk = Hkdf::<Sha256>::new(None, &secret);
    let mut okm = [0u8; 4];
    hk.expand(&info, &mut okm)
        .map_err(|_| CryptoError::EncryptFailed)?;
    let num = u32::from_be_bytes(okm) % 1_000_000;
    Ok(format!("{:03}-{:03}", num / 1000, num % 1000))
}

/// Truncate UTF-8 string safely on character boundary so byte length <= `max_bytes`.
pub fn truncate_utf8_bytes(s: &str, max_bytes: usize) -> String {
    if s.len() <= max_bytes {
        return s.to_string();
    }
    let mut end = max_bytes;
    while end > 0 && !s.is_char_boundary(end) {
        end -= 1;
    }
    s[..end].to_string()
}

#[derive(Debug, Error, PartialEq, Eq)]
pub enum CryptoError {
    #[error("plaintext exceeds {MAX_PLAINTEXT_BYTES} byte limit")]
    PlaintextTooLarge,
    #[error("invalid base64url encoding")]
    InvalidBase64,
    #[error("invalid key length (expected 32 bytes)")]
    InvalidKeyLength,
    #[error("invalid envelope length")]
    InvalidEnvelopeLength,
    #[error("unsupported protocol version: {0}")]
    UnsupportedVersion(u8),
    #[error("weak or degenerate X25519 shared secret")]
    WeakSharedSecret,
    #[error("AEAD encryption failed")]
    EncryptFailed,
    #[error("AEAD authentication/decryption failed")]
    DecryptFailed,
    #[error("invalid JSON payload")]
    InvalidJson,
    #[error("empty device id")]
    EmptyDeviceId,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct PushAlertPayload {
    pub v: u8,
    pub terminal_id: String,
    pub title: String,
    pub body: String,
    pub status: String,
    pub ts: u64,
    /// The host's own id, which pairing gave the app; session ids repeat across hosts.
    /// Absent from older hosts.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub host_id: Option<String>,
}

#[derive(Clone, Serialize, Deserialize)]
pub struct DeviceKeypair {
    pub private_key_b64: String,
    pub public_key_b64: String,
}

impl std::fmt::Debug for DeviceKeypair {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("DeviceKeypair")
            .field("private_key_b64", &"<redacted>")
            .field("public_key_b64", &self.public_key_b64)
            .finish()
    }
}

pub fn generate_device_keypair() -> DeviceKeypair {
    let mut raw = [0u8; 32];
    OsRng.fill_bytes(&mut raw);
    let secret = StaticSecret::from(raw);
    let public = PublicKey::from(&secret);
    let out = DeviceKeypair {
        private_key_b64: URL_SAFE_NO_PAD.encode(secret.to_bytes()),
        public_key_b64: URL_SAFE_NO_PAD.encode(public.as_bytes()),
    };
    raw.zeroize();
    out
}

pub fn decode_key32(b64: &str) -> Result<[u8; 32], CryptoError> {
    let bytes = URL_SAFE_NO_PAD
        .decode(b64.trim())
        .map_err(|_| CryptoError::InvalidBase64)?;
    let arr: [u8; 32] = bytes
        .try_into()
        .map_err(|_| CryptoError::InvalidKeyLength)?;
    Ok(arr)
}

fn derive_aead_key(
    shared_secret: &[u8; 32],
    ephemeral_pub: &[u8; 32],
    device_pub: &[u8; 32],
) -> Result<[u8; 32], CryptoError> {
    if shared_secret.iter().all(|&b| b == 0) {
        return Err(CryptoError::WeakSharedSecret);
    }
    let mut salt = [0u8; 64];
    salt[..32].copy_from_slice(ephemeral_pub);
    salt[32..].copy_from_slice(device_pub);

    let hk = Hkdf::<Sha256>::new(Some(&salt), shared_secret);
    let mut okm = [0u8; 32];
    hk.expand(HKDF_INFO, &mut okm)
        .map_err(|_| CryptoError::EncryptFailed)?;
    Ok(okm)
}

fn build_aad(device_id: &str) -> Result<Vec<u8>, CryptoError> {
    if device_id.is_empty() {
        return Err(CryptoError::EmptyDeviceId);
    }
    let mut aad = Vec::with_capacity(AAD_PREFIX.len() + device_id.len());
    aad.extend_from_slice(AAD_PREFIX.as_bytes());
    aad.extend_from_slice(device_id.as_bytes());
    Ok(aad)
}

/// Deterministic encryption helper used for cross-language test vectors and tests.
pub fn encrypt_bytes_deterministic(
    device_pub_bytes: &[u8; 32],
    device_id: &str,
    plaintext: &[u8],
    ephemeral_priv_bytes: [u8; 32],
    nonce: [u8; 24],
) -> Result<Vec<u8>, CryptoError> {
    if plaintext.len() > MAX_PLAINTEXT_BYTES {
        return Err(CryptoError::PlaintextTooLarge);
    }
    let aad = build_aad(device_id)?;
    let eph_secret = StaticSecret::from(ephemeral_priv_bytes);
    let eph_pub = PublicKey::from(&eph_secret);
    let dev_pub = PublicKey::from(*device_pub_bytes);

    let mut shared = eph_secret.diffie_hellman(&dev_pub).to_bytes();
    let mut key = derive_aead_key(&shared, eph_pub.as_bytes(), device_pub_bytes)?;
    shared.zeroize();

    let cipher = XChaCha20Poly1305::new((&key).into());
    key.zeroize();

    let ct = cipher
        .encrypt(
            XNonce::from_slice(&nonce),
            Payload {
                msg: plaintext,
                aad: &aad,
            },
        )
        .map_err(|_| CryptoError::EncryptFailed)?;

    let mut envelope = Vec::with_capacity(HEADER_LEN + ct.len());
    envelope.push(PROTOCOL_VERSION);
    envelope.extend_from_slice(eph_pub.as_bytes());
    envelope.extend_from_slice(&nonce);
    envelope.extend_from_slice(&ct);
    Ok(envelope)
}

/// Encrypt raw plaintext bytes using fresh OS randomness and return base64url envelope.
pub fn encrypt_bytes(
    device_pub_bytes: &[u8; 32],
    device_id: &str,
    plaintext: &[u8],
) -> Result<String, CryptoError> {
    let mut eph_priv = [0u8; 32];
    let mut nonce = [0u8; 24];
    OsRng.fill_bytes(&mut eph_priv);
    OsRng.fill_bytes(&mut nonce);
    let res = encrypt_bytes_deterministic(device_pub_bytes, device_id, plaintext, eph_priv, nonce);
    eph_priv.zeroize();
    Ok(URL_SAFE_NO_PAD.encode(res?))
}

/// Encrypt a structured `PushAlertPayload` into a base64url `ct` envelope.
pub fn encrypt_alert(
    device_pub_b64: &str,
    device_id: &str,
    payload: &PushAlertPayload,
) -> Result<String, CryptoError> {
    let pub_bytes = decode_key32(device_pub_b64)?;
    let json = serde_json::to_vec(payload).map_err(|_| CryptoError::InvalidJson)?;
    encrypt_bytes(&pub_bytes, device_id, &json)
}

/// Decrypt a raw binary envelope into plaintext bytes.
pub fn decrypt_bytes(
    device_priv_bytes: &[u8; 32],
    device_id: &str,
    envelope: &[u8],
) -> Result<Vec<u8>, CryptoError> {
    if envelope.len() < HEADER_LEN + TAG_LEN
        || envelope.len() > HEADER_LEN + MAX_PLAINTEXT_BYTES + TAG_LEN
    {
        return Err(CryptoError::InvalidEnvelopeLength);
    }
    if envelope[0] != PROTOCOL_VERSION {
        return Err(CryptoError::UnsupportedVersion(envelope[0]));
    }
    let aad = build_aad(device_id)?;

    let mut eph_pub_bytes = [0u8; 32];
    eph_pub_bytes.copy_from_slice(&envelope[1..33]);
    let nonce = &envelope[33..57];
    let ct = &envelope[57..];

    let dev_secret = StaticSecret::from(*device_priv_bytes);
    let dev_pub = PublicKey::from(&dev_secret);
    let eph_pub = PublicKey::from(eph_pub_bytes);

    let mut shared = dev_secret.diffie_hellman(&eph_pub).to_bytes();
    let mut key = derive_aead_key(&shared, &eph_pub_bytes, dev_pub.as_bytes())?;
    shared.zeroize();

    let cipher = XChaCha20Poly1305::new((&key).into());
    key.zeroize();

    cipher
        .decrypt(
            XNonce::from_slice(nonce),
            Payload {
                msg: ct,
                aad: &aad,
            },
        )
        .map_err(|_| CryptoError::DecryptFailed)
}

/// Decrypt a base64url `ct` envelope into a structured `PushAlertPayload`.
pub fn decrypt_alert(
    device_priv_b64: &str,
    device_id: &str,
    ct_b64: &str,
) -> Result<PushAlertPayload, CryptoError> {
    let priv_bytes = decode_key32(device_priv_b64)?;
    let envelope = URL_SAFE_NO_PAD
        .decode(ct_b64.trim())
        .map_err(|_| CryptoError::InvalidBase64)?;
    let plain = decrypt_bytes(&priv_bytes, device_id, &envelope)?;
    let alert: PushAlertPayload =
        serde_json::from_slice(&plain).map_err(|_| CryptoError::InvalidJson)?;
    if alert.v != PROTOCOL_VERSION {
        return Err(CryptoError::UnsupportedVersion(alert.v));
    }
    Ok(alert)
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct TestVectorFile {
    pub protocol: String,
    pub vectors: Vec<TestVector>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct TestVector {
    pub name: String,
    pub device_id: String,
    pub device_private_key_b64: String,
    pub device_public_key_b64: String,
    pub ephemeral_private_key_b64: String,
    pub nonce_b64: String,
    pub ciphertext_b64: String,
    pub expect_ok: bool,
    pub expected_plaintext_json: Option<String>,
}

pub fn build_standard_test_vectors() -> TestVectorFile {
    // Fixed deterministic test keys (TEST ONLY - never used in production).
    let dev_priv_raw: [u8; 32] = [
        0x40, 0x41, 0x42, 0x43, 0x44, 0x45, 0x46, 0x47, 0x48, 0x49, 0x4a, 0x4b, 0x4c, 0x4d, 0x4e,
        0x4f, 0x50, 0x51, 0x52, 0x53, 0x54, 0x55, 0x56, 0x57, 0x58, 0x59, 0x5a, 0x5b, 0x5c, 0x5d,
        0x5e, 0x5f,
    ];
    let dev_secret = StaticSecret::from(dev_priv_raw);
    let dev_pub = PublicKey::from(&dev_secret);
    let dev_priv_b64 = URL_SAFE_NO_PAD.encode(dev_secret.to_bytes());
    let dev_pub_b64 = URL_SAFE_NO_PAD.encode(dev_pub.as_bytes());

    let eph_priv_1: [u8; 32] = [
        0x10, 0x11, 0x12, 0x13, 0x14, 0x15, 0x16, 0x17, 0x18, 0x19, 0x1a, 0x1b, 0x1c, 0x1d, 0x1e,
        0x1f, 0x20, 0x21, 0x22, 0x23, 0x24, 0x25, 0x26, 0x27, 0x28, 0x29, 0x2a, 0x2b, 0x2c, 0x2d,
        0x2e, 0x2f,
    ];
    let nonce_1: [u8; 24] = [
        0xa0, 0xa1, 0xa2, 0xa3, 0xa4, 0xa5, 0xa6, 0xa7, 0xa8, 0xa9, 0xaa, 0xab, 0xac, 0xad, 0xae,
        0xaf, 0xb0, 0xb1, 0xb2, 0xb3, 0xb4, 0xb5, 0xb6, 0xb7,
    ];

    let payload_1 = PushAlertPayload {
        v: 1,
        terminal_id: "t7".into(),
        title: "rawtty".into(),
        body: "Claude Code is Blocked".into(),
        status: "blocked".into(),
        ts: 1765200000,
        host_id: None,
    };
    let json_1 = serde_json::to_string(&payload_1).unwrap();
    let env_1 = encrypt_bytes_deterministic(
        dev_pub.as_bytes(),
        "dev-iphone-duo-01",
        json_1.as_bytes(),
        eph_priv_1,
        nonce_1,
    )
    .unwrap();
    let ct_1 = URL_SAFE_NO_PAD.encode(&env_1);

    // Second valid vector with Unicode emoji & CJK to verify UTF-8 fidelity across Rust/Swift/Kotlin.
    let eph_priv_2: [u8; 32] = [0x77; 32];
    let nonce_2: [u8; 24] = [0x33; 24];
    let payload_2 = PushAlertPayload {
        v: 1,
        terminal_id: "dex/t12".into(),
        title: "rawtty".into(),
        body: "Build finished ✓ 日本語".into(),
        status: "done".into(),
        ts: 1765200123,
        host_id: None,
    };
    let json_2 = serde_json::to_string(&payload_2).unwrap();
    let env_2 = encrypt_bytes_deterministic(
        dev_pub.as_bytes(),
        "dev-honor-v6-02",
        json_2.as_bytes(),
        eph_priv_2,
        nonce_2,
    )
    .unwrap();
    let ct_2 = URL_SAFE_NO_PAD.encode(&env_2);

    // Negative vector 1: tampered ciphertext bit
    let mut tampered = env_1.clone();
    let last = tampered.len() - 1;
    tampered[last] ^= 0x01;

    // Negative vector 2: wrong device_id (AAD mismatch)
    // Uses valid ct_1 with a different device_id.

    TestVectorFile {
        protocol: "rawtty-push-v1".into(),
        vectors: vec![
            TestVector {
                name: "valid_blocked_ascii".into(),
                device_id: "dev-iphone-duo-01".into(),
                device_private_key_b64: dev_priv_b64.clone(),
                device_public_key_b64: dev_pub_b64.clone(),
                ephemeral_private_key_b64: URL_SAFE_NO_PAD.encode(eph_priv_1),
                nonce_b64: URL_SAFE_NO_PAD.encode(nonce_1),
                ciphertext_b64: ct_1.clone(),
                expect_ok: true,
                expected_plaintext_json: Some(json_1),
            },
            TestVector {
                name: "valid_done_utf8".into(),
                device_id: "dev-honor-v6-02".into(),
                device_private_key_b64: dev_priv_b64.clone(),
                device_public_key_b64: dev_pub_b64.clone(),
                ephemeral_private_key_b64: URL_SAFE_NO_PAD.encode(eph_priv_2),
                nonce_b64: URL_SAFE_NO_PAD.encode(nonce_2),
                ciphertext_b64: ct_2,
                expect_ok: true,
                expected_plaintext_json: Some(json_2),
            },
            TestVector {
                name: "invalid_tampered_tag".into(),
                device_id: "dev-iphone-duo-01".into(),
                device_private_key_b64: dev_priv_b64.clone(),
                device_public_key_b64: dev_pub_b64.clone(),
                ephemeral_private_key_b64: URL_SAFE_NO_PAD.encode(eph_priv_1),
                nonce_b64: URL_SAFE_NO_PAD.encode(nonce_1),
                ciphertext_b64: URL_SAFE_NO_PAD.encode(tampered),
                expect_ok: false,
                expected_plaintext_json: None,
            },
            TestVector {
                name: "invalid_wrong_device_id_aad".into(),
                device_id: "dev-wrong-device".into(),
                device_private_key_b64: dev_priv_b64,
                device_public_key_b64: dev_pub_b64,
                ephemeral_private_key_b64: URL_SAFE_NO_PAD.encode(eph_priv_1),
                nonce_b64: URL_SAFE_NO_PAD.encode(nonce_1),
                ciphertext_b64: ct_1,
                expect_ok: false,
                expected_plaintext_json: None,
            },
        ],
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn round_trip_random_keys_and_vectors() {
        let kp = generate_device_keypair();
        let alert = PushAlertPayload {
            v: 1,
            terminal_id: "t42".into(),
            title: "rawtty".into(),
            body: "Needs approval".into(),
            status: "blocked".into(),
            ts: 1765200999,
            host_id: Some("host-1".into()),
        };
        let ct = encrypt_alert(&kp.public_key_b64, "device-1", &alert).unwrap();
        let decoded = decrypt_alert(&kp.private_key_b64, "device-1", &ct).unwrap();
        assert_eq!(decoded, alert);

        // Verify all standard vectors pass/fail as declared.
        let vf = build_standard_test_vectors();
        for v in vf.vectors {
            let res = decrypt_alert(&v.device_private_key_b64, &v.device_id, &v.ciphertext_b64);
            if v.expect_ok {
                let got = res.unwrap_or_else(|e| panic!("vector {} failed: {e}", v.name));
                let expected: PushAlertPayload =
                    serde_json::from_str(v.expected_plaintext_json.as_deref().unwrap()).unwrap();
                assert_eq!(got, expected, "vector {}", v.name);
            } else {
                assert!(res.is_err(), "vector {} unexpectedly succeeded", v.name);
            }
        }
    }

    #[test]
    fn rejects_oversized_plaintext() {
        let kp = generate_device_keypair();
        let pub_bytes = decode_key32(&kp.public_key_b64).unwrap();
        let big = vec![b'a'; MAX_PLAINTEXT_BYTES + 1];
        assert_eq!(
            encrypt_bytes(&pub_bytes, "d1", &big),
            Err(CryptoError::PlaintextTooLarge)
        );
    }

    #[test]
    fn pairing_sas_and_utf8_truncation_are_deterministic_and_safe() {
        let secret = URL_SAFE_NO_PAD.encode([0xABu8; 32]);
        let sas1 = derive_pairing_sas(&secret, "nonce-123", "ssh-ed25519 AAAAC3Nza test").unwrap();
        let sas2 = derive_pairing_sas(&secret, "nonce-123", "ssh-ed25519 AAAAC3Nza test").unwrap();
        let sas3 = derive_pairing_sas(&secret, "nonce-123", "ssh-ed25519 OTHERKEY test").unwrap();
        assert_eq!(sas1, sas2);
        assert_eq!(sas1.len(), 7);
        assert_eq!(sas1.as_bytes()[3], b'-');
        assert_ne!(sas1, sas3);
        // The phone has the key with its label, the host has it without.
        let bare = derive_pairing_sas(&secret, "nonce-123", "ssh-ed25519 AAAAC3Nza").unwrap();
        assert_eq!(sas1, bare);
        // Installed hosts show this code for this key.
        assert_eq!(bare, "351-205");

        // Multi-byte UTF-8 truncation must never split a codepoint.
        let s = "hello 日本語 🚀 world";
        for cap in 0..=s.len() {
            let t = truncate_utf8_bytes(s, cap);
            assert!(t.len() <= cap);
            assert!(s.starts_with(&t));
        }
    }

    #[test]
    fn checked_in_test_vectors_match_implementation() {
        let path = std::path::Path::new(env!("CARGO_MANIFEST_DIR"))
            .join("../../crypto/test-vectors/push-v1.json");
        let raw = std::fs::read_to_string(&path)
            .unwrap_or_else(|e| panic!("missing shared vector file {}: {e}", path.display()));
        let vf: TestVectorFile = serde_json::from_str(&raw).expect("parse push-v1.json");
        assert_eq!(vf.protocol, "rawtty-push-v1");
        let mut positive_count = 0usize;
        for v in vf.vectors {
            let res = decrypt_alert(&v.device_private_key_b64, &v.device_id, &v.ciphertext_b64);
            if v.expect_ok {
                positive_count += 1;
                let got = res.unwrap_or_else(|e| panic!("vector {} failed: {e}", v.name));
                let expected_json = v.expected_plaintext_json.as_deref().unwrap();
                let expected: PushAlertPayload = serde_json::from_str(expected_json).unwrap();
                assert_eq!(got, expected);

                // Also pin the encrypt path byte-for-byte against the checked-in ciphertext.
                let dev_pub = decode_key32(&v.device_public_key_b64).unwrap();
                let eph_priv = decode_key32(&v.ephemeral_private_key_b64).unwrap();
                let nonce_vec = URL_SAFE_NO_PAD.decode(&v.nonce_b64).unwrap();
                let nonce: [u8; 24] = nonce_vec.try_into().unwrap();
                let re_encrypted = encrypt_bytes_deterministic(
                    &dev_pub,
                    &v.device_id,
                    expected_json.as_bytes(),
                    eph_priv,
                    nonce,
                )
                .unwrap();
                assert_eq!(
                    URL_SAFE_NO_PAD.encode(&re_encrypted),
                    v.ciphertext_b64,
                    "encrypt path drifted from checked-in vector {}",
                    v.name
                );
            } else {
                assert!(res.is_err(), "negative vector {} succeeded", v.name);
            }
        }
        assert!(positive_count >= 2, "expected at least 2 positive vectors");
    }
}
