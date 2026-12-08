package io.nullhex.rawtty

import android.content.Context
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyProperties
import org.json.JSONObject
import java.io.File
import java.nio.charset.StandardCharsets
import java.security.GeneralSecurityException
import java.security.KeyStore
import javax.crypto.Cipher
import javax.crypto.KeyGenerator
import javax.crypto.SecretKey
import javax.crypto.spec.GCMParameterSpec

/**
 * Hardware-backed Android Keystore AES-256-GCM vault for per-host Ed25519 SSH private keys.
 *
 * Security invariants:
 * - Separate Keystore alias (`rawtty_ssh_master_v1`) from push keys (`rawtty_push_master_v1`).
 * - Excluded from both Android Cloud Backup and Device-to-Device Transfer (`data_extraction_rules.xml`).
 * - Non-biometric master key so lockscreen/fingerprint enrollment changes do not brick hosts.
 * - Atomic `.tmp` + rename writes; detects missing/invalidated master key cleanly without crashing.
 */
object SshKeyStore {
    private const val ANDROID_KEYSTORE = "AndroidKeyStore"
    private const val KEY_ALIAS = "rawtty_ssh_master_v1"
    private const val FILE_NAME = "rawtty_ssh_vault.enc"
    private const val GCM_IV_LEN = 12
    private const val GCM_TAG_BITS = 128

    @Synchronized
    fun putSecret(context: Context, keyRef: String, secret: String) {
        val map = loadMapForWrite(context)
        map[keyRef] = secret
        saveMap(context, map)
    }

    @Synchronized
    fun getSecret(context: Context, keyRef: String): String? {
        val file = File(context.filesDir, FILE_NAME)
        if (!file.exists()) return null
        if (!hasMasterKey()) {
            // Keystore key vanished (e.g. OEM lock-state wipe): report missing so UI flags "Re-pair required".
            return null
        }
        return try {
            val map = decryptVaultFile(file)
            map[keyRef]
        } catch (_: GeneralSecurityException) {
            null
        } catch (_: Exception) {
            null
        }
    }

    @Synchronized
    fun hasSecret(context: Context, keyRef: String): Boolean {
        return !getSecret(context, keyRef).isNullOrEmpty()
    }

    @Synchronized
    fun deleteSecret(context: Context, keyRef: String) {
        val file = File(context.filesDir, FILE_NAME)
        if (!file.exists()) return
        if (!hasMasterKey()) return
        val map = try {
            decryptVaultFile(file)
        } catch (_: GeneralSecurityException) {
            return
        }
        if (map.remove(keyRef) != null) {
            saveMap(context, map)
        }
    }

    @Synchronized
    fun purgeAllSecrets(context: Context) {
        val file = File(context.filesDir, FILE_NAME)
        if (file.exists()) {
            file.delete()
        }
    }

    private fun loadMapForWrite(context: Context): MutableMap<String, String> {
        val file = File(context.filesDir, FILE_NAME)
        if (!file.exists()) return mutableMapOf()
        if (!hasMasterKey()) {
            // Master key was wiped/invalidated: quarantine unreadable blob with timestamp, never silently delete.
            val quarantine = File(context.filesDir, "$FILE_NAME.corrupt.${System.currentTimeMillis()}")
            file.renameTo(quarantine)
            return mutableMapOf()
        }
        // If master key still exists, do NOT silently wipe other hosts' keys on a transient decrypt failure.
        return decryptVaultFile(file)
    }

    private fun decryptVaultFile(file: File): MutableMap<String, String> {
        val raw = file.readBytes()
        if (raw.size <= GCM_IV_LEN + 16) {
            throw GeneralSecurityException("corrupt ssh vault file")
        }
        val iv = raw.copyOfRange(0, GCM_IV_LEN)
        val ct = raw.copyOfRange(GCM_IV_LEN, raw.size)
        val key = getOrCreateMasterKey()
        val cipher = Cipher.getInstance("AES/GCM/NoPadding")
        cipher.init(Cipher.DECRYPT_MODE, key, GCMParameterSpec(GCM_TAG_BITS, iv))
        val plain = cipher.doFinal(ct)
        val obj = JSONObject(String(plain, StandardCharsets.UTF_8))
        val out = mutableMapOf<String, String>()
        val iter = obj.keys()
        while (iter.hasNext()) {
            val k = iter.next()
            out[k] = obj.optString(k, "")
        }
        return out
    }

    private fun saveMap(context: Context, map: Map<String, String>) {
        val obj = JSONObject()
        for ((k, v) in map) {
            obj.put(k, v)
        }
        val plain = obj.toString().toByteArray(StandardCharsets.UTF_8)
        val key = getOrCreateMasterKey()
        val cipher = Cipher.getInstance("AES/GCM/NoPadding")
        cipher.init(Cipher.ENCRYPT_MODE, key)
        val iv = cipher.iv
        val ct = cipher.doFinal(plain)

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
