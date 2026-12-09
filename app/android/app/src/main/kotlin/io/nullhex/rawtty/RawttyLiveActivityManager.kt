package io.nullhex.rawtty

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.Context
import android.content.Intent
import android.net.Uri
import android.os.Build
import android.os.Bundle

/**
 * Manages rawtty's Moshi-style Android 16/17 Promoted Ongoing Live Update
 * (status-bar chip / Honor Magic Capsule / top-of-shade live card).
 *
 * Satisfies every Android 16 Live Update promotion rule:
 * - Declares `POST_PROMOTED_NOTIFICATIONS` in AndroidManifest.xml
 * - `setOngoing(true)` + `android.requestPromotedOngoing = true`
 * - Uses supported `BigTextStyle` (no custom RemoteViews), non-colorized, non-group-summary
 * - Dedicated silent `IMPORTANCE_DEFAULT` channel (never `IMPORTANCE_MIN`)
 * - Compact `setShortCriticalText` (<= 7 chars) on API 36+
 */
object RawttyLiveActivityManager {
    const val CHANNEL_ID = "rawtty_live_activity"
    const val NOTIFICATION_ID = 42001
    private const val PREFS_NAME = "rawtty_live_activity_prefs"
    private const val KEY_ENABLED = "enabled"
    private const val KEY_SHOW_DETAILS = "show_details"
    private const val KEY_LAST_HOST = "last_host_name"
    private const val KEY_LAST_WORKING = "last_working_count"
    private const val KEY_LAST_BLOCKED = "last_blocked_count"
    private const val KEY_LAST_UNREAD = "last_unread_count"
    private const val EXTRA_REQUEST_PROMOTED_ONGOING = "android.requestPromotedOngoing"

    fun isEnabled(context: Context): Boolean {
        val prefs = context.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
        return prefs.getBoolean(KEY_ENABLED, true)
    }

    fun isShowDetails(context: Context): Boolean {
        val prefs = context.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
        return prefs.getBoolean(KEY_SHOW_DETAILS, true)
    }

    fun setShowDetails(context: Context, showDetails: Boolean) {
        context.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
            .edit()
            .putBoolean(KEY_SHOW_DETAILS, showDetails)
            .apply()
    }

    fun setEnabled(context: Context, enabled: Boolean) {
        context.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
            .edit()
            .putBoolean(KEY_ENABLED, enabled)
            .apply()
        if (!enabled) {
            cancel(context)
        }
    }

    fun update(
        context: Context,
        hostName: String,
        workingCount: Int,
        blockedCount: Int,
        unreadCount: Int,
        headlineTitle: String,
        headlineStatus: String,
        headlineDetail: String,
        targetTerminalId: String,
        shortChipText: String,
        showDetails: Boolean = true,
    ) {
        setEnabled(context, true)
        setShowDetails(context, showDetails)
        context.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
            .edit()
            .putString(KEY_LAST_HOST, hostName.trim().ifEmpty { "rawtty" })
            .putInt(KEY_LAST_WORKING, workingCount)
            .putInt(KEY_LAST_BLOCKED, blockedCount)
            .putInt(KEY_LAST_UNREAD, unreadCount)
            .apply()
        val nm = context.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
        ensureChannel(nm)

        val cleanHost = hostName.trim().ifEmpty { "rawtty" }
        val cleanTitle = headlineTitle.trim().ifEmpty { cleanHost }
        val contentTitle = if (cleanTitle.equals(cleanHost, ignoreCase = true)) {
            cleanTitle
        } else {
            "$cleanHost · $cleanTitle"
        }
        val cleanDetail = headlineDetail.trim().ifEmpty {
            when (headlineStatus) {
                "blocked" -> "Waiting for confirmation"
                "error" -> "Agent reported an error"
                "working" -> "Agent running"
                "done" -> "Turn finished"
                else -> "Session active"
            }
        }
        val countsParts = buildList {
            if (blockedCount > 0) add("$blockedCount blocked")
            if (workingCount > 0) add("$workingCount working")
            if (unreadCount > 0) add("$unreadCount unread")
        }
        val subText = if (countsParts.isNotEmpty()) {
            countsParts.joinToString(" · ")
        } else {
            headlineStatus.uppercase()
        }

        val chip = shortChipText.trim().ifEmpty {
            when {
                blockedCount > 0 -> "${blockedCount}!"
                workingCount > 0 -> "${workingCount}▶"
                unreadCount > 0 -> "${unreadCount}✓"
                else -> "LIVE"
            }
        }.take(7)

        val launchIntent = Intent(context, MainActivity::class.java).apply {
            action = Intent.ACTION_VIEW
            if (targetTerminalId.isNotBlank()) {
                data = Uri.parse("rawtty://terminal/${Uri.encode(targetTerminalId)}")
                putExtra("terminal_id", targetTerminalId)
            }
            flags = Intent.FLAG_ACTIVITY_SINGLE_TOP or Intent.FLAG_ACTIVITY_CLEAR_TOP
        }
        val pendingIntent = PendingIntent.getActivity(
            context,
            NOTIFICATION_ID,
            launchIntent,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )

        val builder = Notification.Builder(context, CHANNEL_ID)
            .setSmallIcon(R.drawable.ic_stat_rawtty)
            .setContentTitle(contentTitle)
            .setContentText(cleanDetail)
            .setSubText(subText)
            .setStyle(Notification.BigTextStyle().bigText(cleanDetail))
            .setOngoing(true)
            .setOnlyAlertOnce(true)
            .setShowWhen(true)
            .setWhen(System.currentTimeMillis())
            .setCategory(Notification.CATEGORY_STATUS)
            .setVisibility(Notification.VISIBILITY_PUBLIC)
            .setContentIntent(pendingIntent)
            .addExtras(
                Bundle().apply {
                    putBoolean(EXTRA_REQUEST_PROMOTED_ONGOING, true)
                },
            )

        if (Build.VERSION.SDK_INT >= 36) {
            builder.setShortCriticalText(chip)
        }

        try {
            nm.notify(NOTIFICATION_ID, builder.build())
        } catch (_: SecurityException) {
            // POST_NOTIFICATIONS not yet granted on Android 13+.
        }
    }

    /**
     * Updates the Live Update capsule directly from an on-device decrypted E2E FCM alert
     * while the app is backgrounded or suspended.
     */
    fun updateFromPushAlert(
        context: Context,
        title: String,
        body: String,
        status: String,
        terminalId: String?,
    ) {
        if (!isEnabled(context)) return
        // While foregrounded, live SSH HostController owns the Live Update state directly.
        if (MainActivity.isAppForeground) return
        val prefs = context.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
        val showDetails = isShowDetails(context)
        val prevHost = prefs.getString(KEY_LAST_HOST, "rawtty") ?: "rawtty"
        val prevWorking = prefs.getInt(KEY_LAST_WORKING, 0)
        val prevBlocked = prefs.getInt(KEY_LAST_BLOCKED, 0)
        val prevUnread = prefs.getInt(KEY_LAST_UNREAD, 0)

        val normalized = status.lowercase().trim()
        val isBlocked = normalized == "blocked" || normalized == "error"
        val nextBlocked = if (isBlocked) prevBlocked + 1 else prevBlocked
        val nextWorking = if (normalized == "done") (prevWorking - 1).coerceAtLeast(0) else prevWorking
        val nextUnread = prevUnread + 1
        val chip = when {
            isBlocked && nextWorking > 0 -> "${nextBlocked}! ${nextWorking}▶"
            isBlocked -> "${nextBlocked}!"
            nextWorking > 0 -> "${nextWorking}▶"
            else -> "${nextUnread}✓"
        }
        val safeHost = if (showDetails) prevHost else "rawtty"
        val safeTitle = if (showDetails) title else "Active Agents"
        val safeDetail = if (showDetails) {
            body
        } else if (isBlocked) {
            "Waiting for confirmation"
        } else {
            "Turn finished"
        }
        update(
            context = context,
            hostName = safeHost,
            workingCount = nextWorking,
            blockedCount = nextBlocked,
            unreadCount = nextUnread,
            headlineTitle = safeTitle,
            headlineStatus = normalized.ifEmpty { "done" },
            headlineDetail = safeDetail,
            targetTerminalId = terminalId.orEmpty(),
            shortChipText = chip,
            showDetails = showDetails,
        )
    }

    fun cancel(context: Context) {
        val nm = context.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
        nm.cancel(NOTIFICATION_ID)
    }

    private fun ensureChannel(nm: NotificationManager) {
        val channel = NotificationChannel(
            CHANNEL_ID,
            "rawtty Live Activity",
            NotificationManager.IMPORTANCE_DEFAULT,
        ).apply {
            description = "Live status of active and blocked coding agents in status bar & lock screen"
            setSound(null, null)
            enableVibration(false)
            enableLights(false)
            setShowBadge(false)
        }
        nm.createNotificationChannel(channel)
    }
}
