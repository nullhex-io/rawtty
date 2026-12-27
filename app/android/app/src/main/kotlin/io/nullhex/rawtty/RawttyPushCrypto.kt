package io.nullhex.rawtty

import com.google.crypto.tink.aead.internal.InsecureNonceXChaCha20Poly1305
import com.google.crypto.tink.subtle.Hkdf
import com.google.crypto.tink.subtle.X25519
import org.json.JSONObject
import java.nio.charset.StandardCharsets
import java.security.GeneralSecurityException
import java.util.Base64

data class PushAlertPayload(
    val v: Int,
    val terminalId: String,
    val title: String,
    val body: String,
    val status: String,
    val ts: Long,
    /** Empty from a host too old to send it. */
    val hostId: String,
)

data class DeviceKeypair(
    val privateKeyB64: String,
    val publicKeyB64: String,
)

/**
 * Pure Kotlin/Tink implementation of the `rawtty-push-v1` E2E push envelope:
 * X25519 + HKDF-SHA256 + XChaCha20-Poly1305.
 * Runs inside background `FirebaseMessagingService` with zero Flutter/Rust boot.
 */
object RawttyPushCrypto {
    private const val PROTOCOL_VERSION: Byte = 1
    private const val HEADER_LEN = 1 + 32 + 24
    private const val TAG_LEN = 16
    private const val MAX_PLAINTEXT_BYTES = 1024
    private val HKDF_INFO = "rawtty-push-v1".toByteArray(StandardCharsets.UTF_8)

    fun encodeBase64Url(bytes: ByteArray): String =
        Base64.getUrlEncoder().withoutPadding().encodeToString(bytes)

    fun decodeBase64Url(input: String): ByteArray =
        Base64.getUrlDecoder().decode(input.trim())

    fun generateDeviceKeypair(): DeviceKeypair {
        val priv = X25519.generatePrivateKey()
        val pub = X25519.publicFromPrivate(priv)
        return DeviceKeypair(
            privateKeyB64 = encodeBase64Url(priv),
            publicKeyB64 = encodeBase64Url(pub),
        )
    }

    @Throws(GeneralSecurityException::class)
    fun decryptBytes(
        devicePrivateKey: ByteArray,
        deviceId: String,
        envelope: ByteArray,
    ): ByteArray {
        if (deviceId.isEmpty()) {
            throw GeneralSecurityException("empty device id")
        }
        if (devicePrivateKey.size != 32) {
            throw GeneralSecurityException("invalid private key length")
        }
        if (envelope.size < HEADER_LEN + TAG_LEN ||
            envelope.size > HEADER_LEN + MAX_PLAINTEXT_BYTES + TAG_LEN
        ) {
            throw GeneralSecurityException("invalid envelope length")
        }
        if (envelope[0] != PROTOCOL_VERSION) {
            throw GeneralSecurityException("unsupported protocol version")
        }

        val ephPub = envelope.copyOfRange(1, 33)
        val nonce = envelope.copyOfRange(33, 57)
        val ctAndTag = envelope.copyOfRange(57, envelope.size)

        val devPub = X25519.publicFromPrivate(devicePrivateKey)
        val sharedSecret = X25519.computeSharedSecret(devicePrivateKey, ephPub)
        if (sharedSecret.all { it == 0.toByte() }) {
            throw GeneralSecurityException("weak X25519 shared secret")
        }

        val salt = ByteArray(64)
        System.arraycopy(ephPub, 0, salt, 0, 32)
        System.arraycopy(devPub, 0, salt, 32, 32)

        val aeadKey = Hkdf.computeHkdf("HMACSHA256", sharedSecret, salt, HKDF_INFO, 32)
        val aad = "rawtty-push-v1:$deviceId".toByteArray(StandardCharsets.UTF_8)

        val cipher = InsecureNonceXChaCha20Poly1305(aeadKey)
        return cipher.decrypt(nonce, ctAndTag, aad)
    }

    @Throws(Exception::class)
    fun decryptAlert(
        devicePrivateKeyB64: String,
        deviceId: String,
        ciphertextB64: String,
    ): PushAlertPayload {
        val privBytes = decodeBase64Url(devicePrivateKeyB64)
        val envBytes = decodeBase64Url(ciphertextB64)
        val plain = decryptBytes(privBytes, deviceId, envBytes)
        val obj = JSONObject(String(plain, StandardCharsets.UTF_8))
        val version = obj.getInt("v")
        if (version != PROTOCOL_VERSION.toInt()) {
            throw GeneralSecurityException("unsupported payload version: $version")
        }
        return PushAlertPayload(
            v = version,
            terminalId = obj.getString("terminal_id"),
            title = obj.getString("title"),
            body = obj.getString("body"),
            status = obj.getString("status"),
            ts = obj.getLong("ts"),
            hostId = obj.optString("host_id"),
        )
    }
}
