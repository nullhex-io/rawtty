package io.nullhex.rawtty

import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.Context
import android.content.Intent
import android.net.Uri
import androidx.core.app.NotificationCompat
import com.google.firebase.messaging.FirebaseMessagingService
import com.google.firebase.messaging.RemoteMessage
import java.security.GeneralSecurityException

/**
 * Handles data-only HIGH-priority FCM messages while backgrounded or swiped away (not user Force Stop).
 * Decrypts `ct` using Keystore-wrapped X25519 key + Tink XChaCha20-Poly1305 with zero Flutter boot.
 */
class RawttyMessagingService : FirebaseMessagingService() {
    companion object {
        const val CHANNEL_ID = "rawtty_alerts"
        private const val FALLBACK_TITLE = "rawtty"
        private const val FALLBACK_BODY = "Agent needs attention"
    }

    override fun onNewToken(token: String) {
        MainActivity.onFcmTokenUpdated(token)
    }

    override fun onMessageReceived(message: RemoteMessage) {
        val ct = message.data["ct"]
        var title = FALLBACK_TITLE
        var body = FALLBACK_BODY
        var status = "blocked"
        var terminalId: String? = null
        var hostId = ""
        var decrypted = false

        if (!ct.isNullOrBlank()) {
            try {
                val identity = PushKeyStore.loadIdentity(applicationContext)
                if (identity != null) {
                    val alert = RawttyPushCrypto.decryptAlert(
                        devicePrivateKeyB64 = identity.privateKeyB64,
                        deviceId = identity.deviceId,
                        ciphertextB64 = ct,
                    )
                    title = alert.title.ifBlank { FALLBACK_TITLE }
                    body = alert.body.ifBlank { FALLBACK_BODY }
                    status = alert.status.ifBlank { "blocked" }
                    terminalId = alert.terminalId.ifBlank { null }
                    hostId = alert.hostId
                    decrypted = true
                }
            } catch (_: GeneralSecurityException) {
                // Fail-safe fallback when Keystore or AEAD decryption fails.
            } catch (_: Exception) {
                // Fail-safe fallback on malformed ciphertext/JSON.
            }
        }

        // With details off, the alert itself must not say more than the capsule does.
        val showDetails = RawttyLiveActivityManager.isShowDetails(applicationContext)
        showNotification(
            title = if (showDetails) title else FALLBACK_TITLE,
            body = when {
                showDetails -> body
                status.lowercase().trim() == "done" -> "Turn finished"
                else -> FALLBACK_BODY
            },
            status = status,
            terminalId = terminalId,
            hostId = hostId,
        )
        if (decrypted) {
            RawttyLiveActivityManager.updateFromPushAlert(
                context = applicationContext,
                title = title,
                body = body,
                status = status,
                terminalId = terminalId,
                hostId = hostId,
            )
        }
    }

    private fun showNotification(
        title: String,
        body: String,
        status: String,
        terminalId: String?,
        hostId: String,
    ) {
        val nm = getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
        val channel = NotificationChannel(
            CHANNEL_ID,
            "rawtty Agent Alerts",
            NotificationManager.IMPORTANCE_HIGH,
        ).apply {
            description = "Encrypted coding-agent blocked/done alerts"
            enableVibration(true)
        }
        nm.createNotificationChannel(channel)

        val launchIntent = Intent(this, MainActivity::class.java).apply {
            action = Intent.ACTION_VIEW
            if (!terminalId.isNullOrBlank()) {
                data = Uri.parse("rawtty://terminal/${Uri.encode(terminalId)}")
                putExtra("terminal_id", terminalId)
                if (hostId.isNotEmpty()) putExtra("host_id", hostId)
            }
            flags = Intent.FLAG_ACTIVITY_SINGLE_TOP or Intent.FLAG_ACTIVITY_CLEAR_TOP
        }

        // Two hosts' sessions can share an id, and must not share an alert or its tap.
        val alertKey = if (hostId.isEmpty()) terminalId else "$hostId/$terminalId"
        val reqCode = (alertKey?.hashCode() ?: 0) and 0x7fffffff
        val pendingIntent = PendingIntent.getActivity(
            this,
            reqCode,
            launchIntent,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )

        val normStatus = status.lowercase().trim()
        val accentColor = when (normStatus) {
            "blocked" -> 0xFFF59E0B.toInt()
            "error" -> 0xFFF43F5E.toInt()
            "working" -> 0xFF38BDF8.toInt()
            "done" -> 0xFF22C55E.toInt()
            else -> 0xFF818CF8.toInt()
        }
        val subText = when (normStatus) {
            "blocked" -> "Needs Input"
            "error" -> "Error"
            "working" -> "Running"
            "done" -> "Done"
            else -> null
        }

        val notif = NotificationCompat.Builder(this, CHANNEL_ID)
            .setSmallIcon(R.drawable.ic_stat_rawtty)
            .setColor(accentColor)
            .setContentTitle(title)
            .setContentText(body)
            .setSubText(subText)
            .setStyle(NotificationCompat.BigTextStyle().bigText(body))
            .setPriority(NotificationCompat.PRIORITY_HIGH)
            .setCategory(NotificationCompat.CATEGORY_MESSAGE)
            .setAutoCancel(true)
            .setContentIntent(pendingIntent)
            .build()

        val notifId = if (terminalId != null) reqCode else (System.currentTimeMillis() % 100000).toInt()
        nm.notify(notifId, notif)
    }
}
