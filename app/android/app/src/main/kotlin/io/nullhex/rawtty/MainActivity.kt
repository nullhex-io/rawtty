package io.nullhex.rawtty

import android.Manifest
import android.app.Activity
import android.app.NotificationManager
import android.content.ClipData
import android.content.ClipboardManager
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.graphics.Matrix
import android.media.ExifInterface
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.provider.MediaStore
import android.provider.OpenableColumns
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
import java.io.ByteArrayInputStream
import java.io.ByteArrayOutputStream
import kotlin.math.max

class MainActivity : FlutterActivity() {
    companion object {
        private const val PUSH_CHANNEL_NAME = "io.nullhex.rawtty/push"
        private const val VAULT_CHANNEL_NAME = "io.nullhex.rawtty/vault"
        private const val REQ_POST_NOTIFICATIONS = 1001
        private const val REQ_PICK_IMAGE = 1002
        private const val REQ_PICK_FILE = 1003
        private const val MAX_IMAGE_DIM = 2048
        private const val MAX_DIRECT_PASS_BYTES = 4 * 1024 * 1024
        private const val PNG_THRESHOLD_BYTES = 2 * 1024 * 1024
        private const val MAX_UPLOAD_BYTES = 6 * 1024 * 1024
        private const val HARD_CAP_BYTES = 8 * 1024 * 1024
        private val mainHandler = Handler(Looper.getMainLooper())

        @Volatile
        private var activeChannel: MethodChannel? = null

        @Volatile
        private var latestFcmToken: String? = null

        @Volatile
        var isAppForeground: Boolean = false
            private set

        fun openInBrowser(context: Context, uri: Uri): Boolean {
            val scheme = uri.scheme?.lowercase()
            if ((scheme != "http" && scheme != "https") || uri.host.isNullOrBlank()) return false
            return try {
                context.startActivity(
                    Intent(Intent.ACTION_VIEW, uri).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK),
                )
                true
            } catch (_: Exception) {
                false
            }
        }

        fun onFcmTokenUpdated(token: String) {
            latestFcmToken = token
            mainHandler.post {
                activeChannel?.invokeMethod("onPushToken", token)
            }
        }
    }

    private var pendingLink: Map<String, String>? = null
    private var pendingPermissionResult: MethodChannel.Result? = null
    private var pendingImagePickResult: MethodChannel.Result? = null
    private var pendingFilePickResult: MethodChannel.Result? = null

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        extractLink(intent)?.let { pendingLink = it }
        // Not when the system only recreates the screen, perhaps under an open share sheet.
        if (savedInstanceState == null) ShareFileProvider.clear(applicationContext)
    }

    override fun onResume() {
        super.onResume()
        isAppForeground = true
    }

    override fun onPause() {
        isAppForeground = false
        super.onPause()
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        setIntent(intent)
        extractLink(intent)?.let { link ->
            val channel = activeChannel
            if (channel != null) {
                channel.invokeMethod("onTerminalDeepLink", link)
            } else {
                pendingLink = link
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

    @Suppress("DEPRECATION")
    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        super.onActivityResult(requestCode, resultCode, data)
        if (requestCode == REQ_PICK_FILE) {
            val cb = pendingFilePickResult ?: return
            pendingFilePickResult = null
            val uri = data?.data
            if (resultCode != Activity.RESULT_OK || uri == null) {
                cb.success(null)
                return
            }
            Thread {
                val picked = runCatching { readPickedFile(uri) }
                mainHandler.post {
                    picked.fold(cb::success) {
                        cb.error("FILE_PICK_FAILED", it.message ?: "Could not read the file", null)
                    }
                }
            }.start()
            return
        }
        if (requestCode == REQ_PICK_IMAGE) {
            val cb = pendingImagePickResult
            pendingImagePickResult = null
            if (cb == null) return
            if (resultCode != Activity.RESULT_OK || data?.data == null) {
                cb.success(null)
                return
            }
            val uri = data.data!!
            Thread {
                try {
                    val payload = readAndNormalizeImageUri(uri, defaultStem = "photo")
                    if (payload == null) {
                        mainHandler.post {
                            cb.error(
                                "IMAGE_DECODE_FAILED",
                                "Selected image could not be decoded or exceeds 8 MiB limit",
                                null,
                            )
                        }
                    } else {
                        mainHandler.post { cb.success(payload) }
                    }
                } catch (t: Throwable) {
                    mainHandler.post {
                        cb.error("IMAGE_PICK_FAILED", t.message ?: "Failed to read image", null)
                    }
                }
            }.start()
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
                    val link = pendingLink
                    pendingLink = null
                    result.success(link)
                }
                "updateLiveActivity" -> {
                    val hostId = call.argument<String>("host_id") ?: ""
                    val hostName = call.argument<String>("host_name") ?: "rawtty"
                    val workingCount = (call.argument<Number>("working_count")?.toInt()) ?: 0
                    val blockedCount = (call.argument<Number>("blocked_count")?.toInt()) ?: 0
                    val unreadCount = (call.argument<Number>("unread_count")?.toInt()) ?: 0
                    val headlineTitle = call.argument<String>("headline_title") ?: hostName
                    val headlineStatus = call.argument<String>("headline_status") ?: "working"
                    val headlineDetail = call.argument<String>("headline_detail") ?: ""
                    val targetTerminalId = call.argument<String>("target_terminal_id") ?: ""
                    val shortChipText = call.argument<String>("short_chip_text") ?: ""
                    val scope = call.argument<String>("scope") ?: "needs_input"
                    val showDetails = call.argument<Boolean>("show_details") ?: true
                    val blockedIds = call.argument<List<String>>("blocked_ids").orEmpty().toSet()
                    val unreadIds = call.argument<List<String>>("unread_ids").orEmpty().toSet()
                    RawttyLiveActivityManager.update(
                        context = applicationContext,
                        hostId = hostId,
                        hostName = hostName,
                        workingCount = workingCount,
                        blockedCount = blockedCount,
                        unreadCount = unreadCount,
                        headlineTitle = headlineTitle,
                        headlineStatus = headlineStatus,
                        headlineDetail = headlineDetail,
                        targetTerminalId = targetTerminalId,
                        shortChipText = shortChipText,
                        scope = scope,
                        showDetails = showDetails,
                        blockedIds = blockedIds,
                        unreadIds = unreadIds,
                    )
                    // Without the permission the post is dropped silently. Answering false
                    // makes the app try again.
                    result.success(
                        getSystemService(NotificationManager::class.java).areNotificationsEnabled(),
                    )
                }
                "endLiveActivity" -> {
                    val disabled = call.argument<Boolean>("disabled") ?: false
                    val scope = call.argument<String>("scope")
                    val showDetails = call.argument<Boolean>("show_details")
                    if (scope != null) {
                        RawttyLiveActivityManager.setScope(applicationContext, scope)
                    }
                    if (showDetails != null) {
                        RawttyLiveActivityManager.setShowDetails(applicationContext, showDetails)
                    }
                    RawttyLiveActivityManager.setEnabled(applicationContext, !disabled)
                    RawttyLiveActivityManager.cancel(applicationContext)
                    result.success(true)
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
                "getClipboardImage" -> {
                    handleGetClipboardImage(result)
                }
                "pickImage" -> {
                    handlePickImage(result)
                }
                "pickFile" -> {
                    handlePickFile(result)
                }
                "openExternalUrl" -> {
                    val raw = call.argument<String>("url")?.trim().orEmpty()
                    result.success(openInBrowser(this, Uri.parse(raw)))
                }
                "openHostPage" -> {
                    if (isAppForeground) {
                        HostPageActivity.open(this, call.argument<String>("url").orEmpty()) {
                            result.success(it)
                        }
                    } else {
                        result.success(true)
                    }
                }
                "shareFile" -> {
                    val name = call.argument<String>("name")
                    val mime = call.argument<String>("mime")
                    val bytes = call.argument<ByteArray>("bytes")
                    if (name.isNullOrEmpty() || mime.isNullOrEmpty() || bytes == null) {
                        result.error("BAD_ARGS", "name, mime and bytes required", null)
                        return@setMethodCallHandler
                    }
                    shareFile(name, mime, bytes, result)
                }
                "setKeepScreenOn" -> {
                    val flag = android.view.WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON
                    if (call.argument<Boolean>("on") == true) window.addFlags(flag) else window.clearFlags(flag)
                    result.success(null)
                }
                else -> result.notImplemented()
            }
        }
    }

    override fun cleanUpFlutterEngine(flutterEngine: FlutterEngine) {
        activeChannel = null
        pendingPermissionResult = null
        pendingImagePickResult?.success(null)
        pendingImagePickResult = null
        super.cleanUpFlutterEngine(flutterEngine)
    }

    private fun shareFile(name: String, mime: String, bytes: ByteArray, result: MethodChannel.Result) {
        try {
            val uri = ShareFileProvider.put(applicationContext, name, mime, bytes)
            val send = Intent(Intent.ACTION_SEND)
                .setType(mime)
                .putExtra(Intent.EXTRA_STREAM, uri)
                .addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
            // The read grant covers the clip, which also gives the sheet its preview.
            send.clipData = ClipData.newRawUri(null, uri)
            startActivity(Intent.createChooser(send, null))
            result.success(null)
        } catch (e: Exception) {
            result.error("SHARE_FAILED", e.message ?: "Could not share the file", null)
        }
    }

    private fun handleGetClipboardImage(result: MethodChannel.Result) {
        val cm = getSystemService(Context.CLIPBOARD_SERVICE) as? ClipboardManager
        val clip = try {
            cm?.primaryClip
        } catch (_: Exception) {
            null
        }
        if (clip == null || clip.itemCount == 0) {
            result.success(null)
            return
        }
        var imageUri: Uri? = null
        val clipHasImageMime = clip.description.hasMimeType("image/*")
        for (i in 0 until clip.itemCount) {
            val uri = clip.getItemAt(i)?.uri ?: continue
            // Strictly restrict clipboard image reads to content:// providers (never file://).
            if (uri.scheme != "content") continue
            val mime = try {
                contentResolver.getType(uri)
            } catch (_: Exception) {
                null
            }
            if (mime?.startsWith("image/") == true || clipHasImageMime) {
                imageUri = uri
                break
            }
        }
        if (imageUri == null) {
            result.success(null)
            return
        }
        val targetUri = imageUri
        Thread {
            try {
                val payload = readAndNormalizeImageUri(targetUri, defaultStem = "paste")
                if (payload == null) {
                    mainHandler.post {
                        result.error(
                            "IMAGE_DECODE_FAILED",
                            "Clipboard image could not be decoded or exceeds 8 MiB limit",
                            null,
                        )
                    }
                } else {
                    mainHandler.post { result.success(payload) }
                }
            } catch (t: Throwable) {
                mainHandler.post {
                    result.error(
                        "CLIPBOARD_IMAGE_FAILED",
                        t.message ?: "Failed to read clipboard image",
                        null,
                    )
                }
            }
        }.start()
    }

    @Suppress("DEPRECATION")
    private fun handlePickImage(result: MethodChannel.Result) {
        if (pendingImagePickResult != null) {
            result.error("BUSY", "Photo picker already open", null)
            return
        }
        pendingImagePickResult = result
        val intent = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            Intent(MediaStore.ACTION_PICK_IMAGES).apply {
                type = "image/*"
            }
        } else {
            Intent(Intent.ACTION_OPEN_DOCUMENT).apply {
                addCategory(Intent.CATEGORY_OPENABLE)
                type = "image/*"
            }
        }
        try {
            startActivityForResult(intent, REQ_PICK_IMAGE)
        } catch (e: Exception) {
            pendingImagePickResult = null
            result.error("IMAGE_PICK_UNAVAILABLE", e.message ?: "No photo picker available", null)
        }
    }

    private fun handlePickFile(result: MethodChannel.Result) {
        if (pendingFilePickResult != null) {
            result.error("BUSY", "File picker already open", null)
            return
        }
        pendingFilePickResult = result
        val intent = Intent(Intent.ACTION_OPEN_DOCUMENT).apply {
            addCategory(Intent.CATEGORY_OPENABLE)
            type = "*/*"
        }
        try {
            startActivityForResult(intent, REQ_PICK_FILE)
        } catch (e: Exception) {
            pendingFilePickResult = null
            result.error("FILE_PICK_UNAVAILABLE", e.message ?: "No file picker available", null)
        }
    }

    private fun readPickedFile(uri: Uri): HashMap<String, Any> {
        val bytes = readUpTo(uri, HARD_CAP_BYTES) ?: error("The file is larger than 8 MB")
        if (bytes.isEmpty()) error("The file is empty")
        val columns = arrayOf(OpenableColumns.DISPLAY_NAME)
        val name = contentResolver.query(uri, columns, null, null, null)?.use {
            if (it.moveToFirst()) it.getString(0) else null
        }
        return hashMapOf("name" to (name?.trim()?.ifEmpty { null } ?: "file"), "bytes" to bytes)
    }

    private fun queryDisplayStem(uri: Uri, fallback: String): String {
        try {
            contentResolver.query(uri, arrayOf(OpenableColumns.DISPLAY_NAME), null, null, null)?.use { c ->
                if (c.moveToFirst()) {
                    val idx = c.getColumnIndex(OpenableColumns.DISPLAY_NAME)
                    if (idx >= 0) {
                        val raw = c.getString(idx)?.trim().orEmpty()
                        if (raw.isNotEmpty()) {
                            val dot = raw.lastIndexOf('.')
                            val stem = if (dot > 0) raw.substring(0, dot) else raw
                            if (stem.isNotEmpty()) return stem
                        }
                    }
                }
            }
        } catch (_: Exception) {
            // Fall through to default stem.
        }
        return fallback
    }

    private fun readUpTo(uri: Uri, limitBytes: Int): ByteArray? {
        contentResolver.openInputStream(uri)?.use { input ->
            val out = ByteArrayOutputStream()
            val buf = ByteArray(16 * 1024)
            var total = 0
            while (true) {
                val n = input.read(buf)
                if (n <= 0) break
                total += n
                if (total > limitBytes) return null
                out.write(buf, 0, n)
            }
            return out.toByteArray()
        }
        return null
    }

    private fun readExifOrientation(uri: Uri, cachedBytes: ByteArray?): Int {
        return try {
            val exif = if (cachedBytes != null) {
                ExifInterface(ByteArrayInputStream(cachedBytes))
            } else {
                contentResolver.openInputStream(uri)?.use { ExifInterface(it) } ?: return ExifInterface.ORIENTATION_NORMAL
            }
            exif.getAttributeInt(ExifInterface.TAG_ORIENTATION, ExifInterface.ORIENTATION_NORMAL)
        } catch (_: Exception) {
            ExifInterface.ORIENTATION_NORMAL
        }
    }

    private fun applyExifTransform(bmp: Bitmap, orientation: Int): Bitmap {
        val m = Matrix()
        when (orientation) {
            ExifInterface.ORIENTATION_FLIP_HORIZONTAL -> m.setScale(-1f, 1f)
            ExifInterface.ORIENTATION_ROTATE_180 -> m.setRotate(180f)
            ExifInterface.ORIENTATION_FLIP_VERTICAL -> {
                m.setRotate(180f)
                m.postScale(-1f, 1f)
            }
            ExifInterface.ORIENTATION_TRANSPOSE -> {
                m.setRotate(90f)
                m.postScale(-1f, 1f)
            }
            ExifInterface.ORIENTATION_ROTATE_90 -> m.setRotate(90f)
            ExifInterface.ORIENTATION_TRANSVERSE -> {
                m.setRotate(-90f)
                m.postScale(-1f, 1f)
            }
            ExifInterface.ORIENTATION_ROTATE_270 -> m.setRotate(-90f)
            else -> return bmp
        }
        val rotated = Bitmap.createBitmap(bmp, 0, 0, bmp.width, bmp.height, m, true)
        if (rotated !== bmp) bmp.recycle()
        return rotated
    }

    private fun readAndNormalizeImageUri(uri: Uri, defaultStem: String): HashMap<String, Any>? {
        val mime = contentResolver.getType(uri)?.lowercase().orEmpty()
        val stem = queryDisplayStem(uri, defaultStem)
        val isPng = mime == "image/png"
        val isJpg = mime == "image/jpeg" || mime == "image/jpg"

        // Fast path: small upright PNG/JPEG <= 4 MiB and <= 2048px.
        val smallRaw = readUpTo(uri, MAX_DIRECT_PASS_BYTES)
        val orientation = readExifOrientation(uri, smallRaw)
        val boundsOpts = BitmapFactory.Options().apply { inJustDecodeBounds = true }
        if (smallRaw != null) {
            BitmapFactory.decodeByteArray(smallRaw, 0, smallRaw.size, boundsOpts)
        } else {
            contentResolver.openInputStream(uri)?.use {
                BitmapFactory.decodeStream(it, null, boundsOpts)
            }
        }
        val srcW = boundsOpts.outWidth
        val srcH = boundsOpts.outHeight
        if (srcW <= 0 || srcH <= 0) return null

        val upright = orientation == ExifInterface.ORIENTATION_UNDEFINED ||
            orientation == ExifInterface.ORIENTATION_NORMAL
        if (smallRaw != null &&
            (isPng || isJpg) &&
            upright &&
            max(srcW, srcH) <= MAX_IMAGE_DIM
        ) {
            val ext = if (isPng) "png" else "jpg"
            return hashMapOf("name" to "$stem.$ext", "bytes" to smallRaw)
        }

        // Subsample during decode to prevent OOM on high-MP phone camera photos.
        var sampleSize = 1
        while ((srcW / (sampleSize * 2)) >= MAX_IMAGE_DIM || (srcH / (sampleSize * 2)) >= MAX_IMAGE_DIM) {
            sampleSize *= 2
        }
        val decodeOpts = BitmapFactory.Options().apply { inSampleSize = sampleSize }
        var bmp = if (smallRaw != null) {
            BitmapFactory.decodeByteArray(smallRaw, 0, smallRaw.size, decodeOpts)
        } else {
            contentResolver.openInputStream(uri)?.use {
                BitmapFactory.decodeStream(it, null, decodeOpts)
            }
        } ?: return null

        bmp = applyExifTransform(bmp, orientation)

        val longest = max(bmp.width, bmp.height)
        if (longest > MAX_IMAGE_DIM) {
            val scale = MAX_IMAGE_DIM.toFloat() / longest.toFloat()
            val newW = max(1, (bmp.width * scale).toInt())
            val newH = max(1, (bmp.height * scale).toInt())
            val scaled = Bitmap.createScaledBitmap(bmp, newW, newH, true)
            if (scaled !== bmp) bmp.recycle()
            bmp = scaled
        }

        try {
            if (!isJpg) {
                val pngOut = ByteArrayOutputStream()
                if (bmp.compress(Bitmap.CompressFormat.PNG, 100, pngOut) && pngOut.size() <= PNG_THRESHOLD_BYTES) {
                    return hashMapOf("name" to "$stem.png", "bytes" to pngOut.toByteArray())
                }
            }
            val jpgOut = ByteArrayOutputStream()
            if (bmp.compress(Bitmap.CompressFormat.JPEG, 86, jpgOut) && jpgOut.size() <= MAX_UPLOAD_BYTES) {
                return hashMapOf("name" to "$stem.jpg", "bytes" to jpgOut.toByteArray())
            }
            val jpgSmall = ByteArrayOutputStream()
            if (bmp.compress(Bitmap.CompressFormat.JPEG, 68, jpgSmall) && jpgSmall.size() <= HARD_CAP_BYTES) {
                return hashMapOf("name" to "$stem.jpg", "bytes" to jpgSmall.toByteArray())
            }
            return null
        } finally {
            bmp.recycle()
        }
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

    /** The session a tap names, and its host when the alert said which. */
    private fun extractLink(intent: Intent?): Map<String, String>? {
        val terminalId = extractTerminalId(intent) ?: return null
        val hostId = intent?.getStringExtra("host_id").orEmpty()
        return if (hostId.isEmpty()) {
            mapOf("terminal_id" to terminalId)
        } else {
            mapOf("terminal_id" to terminalId, "host_id" to hostId)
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
