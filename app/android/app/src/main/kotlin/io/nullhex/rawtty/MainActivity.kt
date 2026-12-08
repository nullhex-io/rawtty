package io.nullhex.rawtty

import android.Manifest
import android.content.Intent
import android.content.pm.PackageManager
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import androidx.core.app.ActivityCompat
import androidx.core.content.ContextCompat
import com.google.firebase.FirebaseApp
import com.google.firebase.messaging.FirebaseMessaging
import com.google.mlkit.vision.barcode.common.Barcode
import com.google.mlkit.vision.codescanner.GmsBarcodeScannerOptions
import com.google.mlkit.vision.codescanner.GmsBarcodeScanning
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

class MainActivity : FlutterActivity() {
    companion object {
        private const val PUSH_CHANNEL_NAME = "io.nullhex.rawtty/push"
        private const val VAULT_CHANNEL_NAME = "io.nullhex.rawtty/vault"
        private const val REQ_POST_NOTIFICATIONS = 1001
        private val mainHandler = Handler(Looper.getMainLooper())

        @Volatile
        private var activeChannel: MethodChannel? = null

        @Volatile
        private var latestFcmToken: String? = null

        fun onFcmTokenUpdated(token: String) {
            latestFcmToken = token
            mainHandler.post {
                activeChannel?.invokeMethod("onPushToken", token)
            }
        }
    }

    private var pendingTerminalId: String? = null
    private var pendingPermissionResult: MethodChannel.Result? = null

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        extractTerminalId(intent)?.let { pendingTerminalId = it }
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        setIntent(intent)
        extractTerminalId(intent)?.let { tid ->
            val channel = activeChannel
            if (channel != null) {
                channel.invokeMethod("onTerminalDeepLink", tid)
            } else {
                pendingTerminalId = tid
            }
        }
    }

    override fun onRequestPermissionsResult(
        requestCode: Int,
        permissions: Array<out String>,
        grantResults: IntArray,
    ) {
        super.onRequestPermissionsResult(requestCode, permissions, grantResults)
        if (requestCode == REQ_POST_NOTIFICATIONS) {
            val granted = grantResults.isNotEmpty() &&
                grantResults[0] == PackageManager.PERMISSION_GRANTED
            val cb = pendingPermissionResult
            pendingPermissionResult = null
            if (granted) {
                fetchFcmTokenAsync { token ->
                    if (!token.isNullOrBlank()) {
                        mainHandler.post { activeChannel?.invokeMethod("onPushToken", token) }
                    }
                }
            }
            cb?.success(granted)
        }
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        val messenger = flutterEngine.dartExecutor.binaryMessenger

        val pushChannel = MethodChannel(messenger, PUSH_CHANNEL_NAME)
        activeChannel = pushChannel

        pushChannel.setMethodCallHandler { call, result ->
            when (call.method) {
                "ensurePushIdentity" -> {
                    val identity = try {
                        PushKeyStore.ensureIdentity(applicationContext)
                    } catch (e: Exception) {
                        result.error("KEYSTORE_ERROR", e.message ?: "Keystore failure", null)
                        return@setMethodCallHandler
                    }
                    fetchFcmTokenAsync { token ->
                        val payload = hashMapOf<String, Any>(
                            "platform" to "android",
                            "device_id" to identity.deviceId,
                            "public_key_b64" to identity.publicKeyB64,
                        )
                        if (!token.isNullOrBlank()) {
                            payload["push_token"] = token
                        }
                        mainHandler.post { result.success(payload) }
                    }
                }
                "requestPushPermission" -> {
                    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU &&
                        ContextCompat.checkSelfPermission(
                            this,
                            Manifest.permission.POST_NOTIFICATIONS,
                        ) != PackageManager.PERMISSION_GRANTED
                    ) {
                        pendingPermissionResult?.success(false)
                        pendingPermissionResult = result
                        ActivityCompat.requestPermissions(
                            this,
                            arrayOf(Manifest.permission.POST_NOTIFICATIONS),
                            REQ_POST_NOTIFICATIONS,
                        )
                    } else {
                        fetchFcmTokenAsync { token ->
                            if (!token.isNullOrBlank()) {
                                mainHandler.post { pushChannel.invokeMethod("onPushToken", token) }
                            }
                        }
                        result.success(true)
                    }
                }
                "getInitialTerminalId" -> {
                    val tid = pendingTerminalId
                    pendingTerminalId = null
                    result.success(tid)
                }
                else -> result.notImplemented()
            }
        }

        val vaultChannel = MethodChannel(messenger, VAULT_CHANNEL_NAME)
        vaultChannel.setMethodCallHandler { call, result ->
            when (call.method) {
                "getAppSupportDir" -> {
                    result.success(applicationContext.filesDir.absolutePath)
                }
                "excludeFromBackup" -> {
                    // Handled statically by backup_rules.xml + data_extraction_rules.xml.
                    result.success(true)
                }
                "putSecret" -> {
                    val keyRef = call.argument<String>("keyRef")
                    val value = call.argument<String>("value")
                    if (keyRef.isNullOrBlank() || value == null) {
                        result.error("BAD_ARGS", "keyRef and value required", null)
                        return@setMethodCallHandler
                    }
                    try {
                        SshKeyStore.putSecret(applicationContext, keyRef, value)
                        result.success(true)
                    } catch (e: Exception) {
                        result.error("KEYSTORE_WRITE", e.message ?: "Keystore write failed", null)
                    }
                }
                "getSecret" -> {
                    val keyRef = call.argument<String>("keyRef")
                    if (keyRef.isNullOrBlank()) {
                        result.success(null)
                        return@setMethodCallHandler
                    }
                    result.success(SshKeyStore.getSecret(applicationContext, keyRef))
                }
                "hasSecret" -> {
                    val keyRef = call.argument<String>("keyRef")
                    if (keyRef.isNullOrBlank()) {
                        result.success(false)
                        return@setMethodCallHandler
                    }
                    result.success(SshKeyStore.hasSecret(applicationContext, keyRef))
                }
                "deleteSecret" -> {
                    val keyRef = call.argument<String>("keyRef")
                    if (!keyRef.isNullOrBlank()) {
                        SshKeyStore.deleteSecret(applicationContext, keyRef)
                    }
                    result.success(true)
                }
                "purgeAllSecrets" -> {
                    SshKeyStore.purgeAllSecrets(applicationContext)
                    result.success(true)
                }
                "scanQrCode" -> {
                    try {
                        val options = GmsBarcodeScannerOptions.Builder()
                            .setBarcodeFormats(Barcode.FORMAT_QR_CODE)
                            .enableAutoZoom()
                            .build()
                        val scanner = GmsBarcodeScanning.getClient(this, options)
                        scanner.startScan()
                            .addOnSuccessListener { barcode ->
                                result.success(barcode.rawValue)
                            }
                            .addOnCanceledListener {
                                result.success(null)
                            }
                            .addOnFailureListener { e ->
                                result.error("QR_SCAN_FAILED", e.message ?: "QR scanner unavailable", null)
                            }
                    } catch (e: Exception) {
                        result.error("QR_SCAN_UNAVAILABLE", e.message ?: "QR scanner unavailable", null)
                    }
                }
                else -> result.notImplemented()
            }
        }
    }

    override fun cleanUpFlutterEngine(flutterEngine: FlutterEngine) {
        activeChannel = null
        pendingPermissionResult = null
        super.cleanUpFlutterEngine(flutterEngine)
    }

    private fun fetchFcmTokenAsync(callback: (String?) -> Unit) {
        if (!latestFcmToken.isNullOrBlank()) {
            callback(latestFcmToken)
            return
        }
        try {
            if (FirebaseApp.getApps(applicationContext).isEmpty()) {
                callback(null)
                return
            }
            FirebaseMessaging.getInstance().token
                .addOnSuccessListener { token ->
                    latestFcmToken = token
                    callback(token)
                }
                .addOnFailureListener {
                    callback(null)
                }
        } catch (_: Exception) {
            callback(null)
        }
    }

    private fun extractTerminalId(intent: Intent?): String? {
        if (intent == null) return null
        intent.getStringExtra("terminal_id")?.takeIf { it.isNotBlank() }?.let { return it }
        val uri: Uri = intent.data ?: return null
        if (uri.scheme.equals("rawtty", ignoreCase = true) &&
            uri.host.equals("terminal", ignoreCase = true)
        ) {
            return uri.path?.trim('/')?.takeIf { it.isNotBlank() }
        }
        return null
    }
}
