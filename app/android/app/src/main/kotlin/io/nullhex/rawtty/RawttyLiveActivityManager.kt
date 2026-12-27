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
    private const val KEY_SCOPE = "scope"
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

    fun getScope(context: Context): String {
        val prefs = context.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
        val raw = prefs.getString(KEY_SCOPE, "needs_input") ?: "needs_input"
        return when (raw) {
            "needs_input", "alerts", "all", "pinned" -> raw
            else -> "needs_input"
        }
    }

    fun setScope(context: Context, scope: String) {
        val normalized = when (scope) {
            "needs_input", "alerts", "all", "pinned" -> scope
            else -> "needs_input"
        }
        context.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
            .edit()
            .putString(KEY_SCOPE, normalized)
            .apply()
    }

    fun isShowDetails(context: Context): Boolean {
        val prefs = context.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
        return prefs.getBoolean(KEY_SHOW_DETAILS, false)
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
        scope: String = "needs_input",
        showDetails: Boolean = true,
    ) {
        setEnabled(context, true)
        setScope(context, scope)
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
        val normStatus = headlineStatus.lowercase().trim()
        val statusLabel = when (normStatus) {
            "blocked" -> "Needs Input"
            "error" -> "Error"
            "working" -> "Running"
            "done" -> "Done"
            else -> "Pinned"
        }
        val accentColor = when (normStatus) {
            "blocked" -> 0xFFF59E0B.toInt()
            "error" -> 0xFFF43F5E.toInt()
            "working" -> 0xFF38BDF8.toInt()
            "done" -> 0xFF22C55E.toInt()
            else -> 0xFF818CF8.toInt()
        }
        val cleanDetail = headlineDetail.trim().ifEmpty {
            when (normStatus) {
                "blocked" -> "Waiting for confirmation"
                "error" -> "Agent reported an error"
                "working" -> "Agent running"
                "done" -> "Turn finished"
                else -> "Session active"
            }
        }
        val countsParts = buildList {
            if (blockedCount > 0) add("$blockedCount waiting")
            if (workingCount > 0) add("$workingCount running")
            if (blockedCount == 0 && workingCount == 0 && unreadCount > 1) {
                add("$unreadCount finished")
            }
        }
        val subText = if (countsParts.isNotEmpty()) {
            "$cleanHost · ${countsParts.joinToString(" · ")}"
        } else {
            "$cleanHost · $statusLabel"
        }

        val chip = shortChipText.trim().ifEmpty {
            when {
                blockedCount > 0 -> if (normStatus == "error" && blockedCount == 1) {
                    "Error"
                } else if (blockedCount > 99) {
                    "99+!"
                } else if (blockedCount > 1) {
                    "$blockedCount wait"
                } else {
                    "Action"
                }
                workingCount > 0 -> if (workingCount > 99) {
                    "99+ run"
                } else if (workingCount > 1) {
                    "$workingCount live"
                } else {
                    "Active"
                }
                unreadCount > 0 -> if (unreadCount > 99) {
                    "99+ ok"
                } else if (unreadCount > 1) {
                    "$unreadCount done"
                } else {
                    "Done"
                }
                else -> "Pinned"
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
            .setColor(accentColor)
            .setContentTitle(cleanTitle)
            .setContentText(cleanDetail)
            .setSubText(subText)
            .setStyle(Notification.BigTextStyle().bigText(cleanDetail))
            .setOngoing(true)
            .setOnlyAlertOnce(true)
            .setShowWhen(false)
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

        val scope = getScope(context)
        val normalized = status.lowercase().trim()
        val isBlocked = normalized == "blocked" || normalized == "error"
        // Honor user's Live Activity scope for background alerts too:
        // - needs_input: ignore non-blocking ("done") alerts
        // - pinned: background push payload doesn't include pinned state; do not spawn unpinned capsules
        if (scope == "needs_input" && !isBlocked) return
        if (scope == "pinned") return

        val prefs = context.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
        val showDetails = isShowDetails(context)
        val prevHost = prefs.getString(KEY_LAST_HOST, "rawtty") ?: "rawtty"
        val prevWorking = prefs.getInt(KEY_LAST_WORKING, 0)
        val prevBlocked = prefs.getInt(KEY_LAST_BLOCKED, 0)
        val prevUnread = prefs.getInt(KEY_LAST_UNREAD, 0)

        val nextBlocked = if (isBlocked) prevBlocked + 1 else prevBlocked
        val nextWorking = if (scope == "needs_input" || scope == "alerts") {
            0
        } else if (normalized == "done") {
            (prevWorking - 1).coerceAtLeast(0)
        } else {
            prevWorking
        }
        val nextUnread = if (scope == "needs_input") 0 else (prevUnread + 1)
        val chip = when {
            isBlocked -> if (normalized == "error" && nextBlocked == 1) {
                "Error"
            } else if (nextBlocked > 99) {
                "99+!"
            } else if (nextBlocked > 1) {
                "$nextBlocked wait"
            } else {
                "Action"
            }
            nextWorking > 0 -> if (nextWorking > 99) {
                "99+ run"
            } else if (nextWorking > 1) {
                "$nextWorking live"
            } else {
                "Active"
            }
            else -> if (nextUnread > 99) {
                "99+ ok"
            } else if (nextUnread > 1) {
                "$nextUnread done"
            } else {
                "Done"
            }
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
            scope = scope,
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
