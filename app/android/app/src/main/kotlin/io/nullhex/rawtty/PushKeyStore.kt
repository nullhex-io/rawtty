package io.nullhex.rawtty

import android.content.Context
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyProperties
import org.json.JSONObject
import java.io.File
import java.nio.charset.StandardCharsets
import java.security.GeneralSecurityException
import java.security.KeyStore
import java.util.UUID
import javax.crypto.Cipher
import javax.crypto.KeyGenerator
import javax.crypto.SecretKey
import javax.crypto.spec.GCMParameterSpec

data class StoredPushIdentity(
    val deviceId: String,
    val privateKeyB64: String,
    val publicKeyB64: String,
)

/**
 * Stores the device X25519 private key in a small atomic file wrapped directly with an
 * Android Keystore AES-256-GCM key (avoiding deprecated EncryptedSharedPreferences).
 */
object PushKeyStore {
    private const val ANDROID_KEYSTORE = "AndroidKeyStore"
    private const val KEY_ALIAS = "rawtty_push_master_v1"
    private const val FILE_NAME = "rawtty_push_identity.enc"
    private const val GCM_IV_LEN = 12
    private const val GCM_TAG_BITS = 128

    @Synchronized
    fun ensureIdentity(context: Context): StoredPushIdentity {
        val file = File(context.filesDir, FILE_NAME)
        if (file.exists()) {
            if (!hasMasterKey()) {
                // Restored ciphertext without hardware Keystore key is permanently undecryptable;
                // rotate cleanly rather than bricking push forever.
                file.delete()
            } else {
                // Master key exists: never silently overwrite on transient Keystore read failure.
                return decryptIdentityFile(file)
            }
        }

        val kp = RawttyPushCrypto.generateDeviceKeypair()
        val identity = StoredPushIdentity(
            deviceId = "android-${UUID.randomUUID()}",
            privateKeyB64 = kp.privateKeyB64,
            publicKeyB64 = kp.publicKeyB64,
        )
        saveIdentity(context, identity)
        return identity
    }

    @Synchronized
    fun loadIdentity(context: Context): StoredPushIdentity? {
        val file = File(context.filesDir, FILE_NAME)
        if (!file.exists()) return null
        return try {
            // Decrypting would create a missing key, and ensureIdentity would then never rotate.
            if (!hasMasterKey()) return null
            decryptIdentityFile(file)
        } catch (_: GeneralSecurityException) {
            null
        } catch (_: Exception) {
            null
        }
    }

    private fun decryptIdentityFile(file: File): StoredPushIdentity {
        val raw = file.readBytes()
        if (raw.size <= GCM_IV_LEN + 16) {
            throw GeneralSecurityException("corrupt push identity file")
        }
        val iv = raw.copyOfRange(0, GCM_IV_LEN)
        val ct = raw.copyOfRange(GCM_IV_LEN, raw.size)
        val key = getOrCreateMasterKey()
        val cipher = Cipher.getInstance("AES/GCM/NoPadding")
        cipher.init(Cipher.DECRYPT_MODE, key, GCMParameterSpec(GCM_TAG_BITS, iv))
        val plain = cipher.doFinal(ct)
        val obj = JSONObject(String(plain, StandardCharsets.UTF_8))
        return StoredPushIdentity(
            deviceId = obj.getString("device_id"),
            privateKeyB64 = obj.getString("private_key_b64"),
            publicKeyB64 = obj.getString("public_key_b64"),
        )
    }

    private fun saveIdentity(context: Context, identity: StoredPushIdentity) {
        val json = JSONObject().apply {
            put("device_id", identity.deviceId)
            put("private_key_b64", identity.privateKeyB64)
            put("public_key_b64", identity.publicKeyB64)
        }.toString().toByteArray(StandardCharsets.UTF_8)

        val key = getOrCreateMasterKey()
        val cipher = Cipher.getInstance("AES/GCM/NoPadding")
        cipher.init(Cipher.ENCRYPT_MODE, key)
        val iv = cipher.iv
        val ct = cipher.doFinal(json)

        val payload = ByteArray(iv.size + ct.size)
        System.arraycopy(iv, 0, payload, 0, iv.size)
        System.arraycopy(ct, 0, payload, iv.size, ct.size)

        val target = File(context.filesDir, FILE_NAME)
        val tmp = File(context.filesDir, "$FILE_NAME.tmp")
        tmp.writeBytes(payload)
        if (!tmp.renameTo(target)) {
            target.writeBytes(payload)
            tmp.delete()
        }
    }

    private fun hasMasterKey(): Boolean {
        val ks = KeyStore.getInstance(ANDROID_KEYSTORE).apply { load(null) }
        return ks.containsAlias(KEY_ALIAS)
    }

    private fun getOrCreateMasterKey(): SecretKey {
        val ks = KeyStore.getInstance(ANDROID_KEYSTORE).apply { load(null) }
        val existing = ks.getKey(KEY_ALIAS, null) as? SecretKey
        if (existing != null) return existing

        val spec = KeyGenParameterSpec.Builder(
            KEY_ALIAS,
            KeyProperties.PURPOSE_ENCRYPT or KeyProperties.PURPOSE_DECRYPT,
        )
            .setBlockModes(KeyProperties.BLOCK_MODE_GCM)
            .setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE)
            .setKeySize(256)
            .build()
        return KeyGenerator.getInstance(KeyProperties.KEY_ALGORITHM_AES, ANDROID_KEYSTORE).run {
            init(spec)
            generateKey()
        }
    }
}
