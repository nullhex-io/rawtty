package io.nullhex.rawtty

import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Test
import java.io.File
import java.nio.charset.StandardCharsets

class RawttyPushCryptoTest {
    @Test
    fun sharedPushV1TestVectorsMatchByteExact() {
        val candidates = listOf(
            File("../../../crypto/test-vectors/push-v1.json"),
            File("../../crypto/test-vectors/push-v1.json"),
            File("../crypto/test-vectors/push-v1.json"),
        )
        val vectorFile = candidates.firstOrNull { it.exists() }
            ?: error("Could not locate crypto/test-vectors/push-v1.json from ${File(".").absolutePath}")

        val root = JSONObject(vectorFile.readText(StandardCharsets.UTF_8))
        assertEquals("rawtty-push-v1", root.getString("protocol"))
        val vectors = root.getJSONArray("vectors")
        assertTrue("Expected at least 4 test vectors", vectors.length() >= 4)

        for (i in 0 until vectors.length()) {
            val v = vectors.getJSONObject(i)
            val name = v.getString("name")
            val deviceId = v.getString("device_id")
            val privB64 = v.getString("device_private_key_b64")
            val ctB64 = v.getString("ciphertext_b64")
            val expectOk = v.getBoolean("expect_ok")

            if (expectOk) {
                val got = RawttyPushCrypto.decryptAlert(privB64, deviceId, ctB64)
                val expJson = JSONObject(v.getString("expected_plaintext_json"))
                assertEquals("vector $name v", expJson.getInt("v"), got.v)
                assertEquals("vector $name terminal_id", expJson.getString("terminal_id"), got.terminalId)
                assertEquals("vector $name title", expJson.getString("title"), got.title)
                assertEquals("vector $name body", expJson.getString("body"), got.body)
                assertEquals("vector $name status", expJson.getString("status"), got.status)
                assertEquals("vector $name ts", expJson.getLong("ts"), got.ts)
            } else {
                try {
                    RawttyPushCrypto.decryptAlert(privB64, deviceId, ctB64)
                    fail("Negative vector $name unexpectedly decrypted")
                } catch (_: Exception) {
                    // Expected
                }
            }
        }
    }
}
