package io.relaychat.app

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.os.Build

/**
 * Google-free UnifiedPush connector receiver (`org.unifiedpush.android.connector.*`)
 * supporting zero-knowledge silent wake pushes (`#8`).
 * Push payloads contain zero plaintext message bodies or sender names.
 */
class RelayChatUnifiedPushReceiver : BroadcastReceiver() {
    companion object {
        const val PREFS_NAME = "relaychat_unifiedpush"
        const val KEY_ENDPOINT = "endpoint"
        const val KEY_TOKEN = "token"
        private const val WAKE_CHANNEL_ID = "io.relaychat.messages.wake"
        private const val WAKE_NOTIF_ID = 42022

        @Volatile
        var onEndpointChanged: ((String?) -> Unit)? = null

        @Volatile
        var onWakeMessage: (() -> Unit)? = null

        fun getOrCreateToken(context: Context): String {
            val prefs = context.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
            val existing = prefs.getString(KEY_TOKEN, null)?.trim()
            if (!existing.isNullOrEmpty() && existing.length >= 16) return existing
            val fresh = java.util.UUID.randomUUID().toString()
            prefs.edit().putString(KEY_TOKEN, fresh).commit()
            return fresh
        }

        fun isSafeUnifiedPushEndpoint(raw: String?): Boolean {
            val trimmed = raw?.trim() ?: return false
            if (trimmed.isEmpty() || trimmed.length > 2048 || !trimmed.startsWith("https://")) {
                return false
            }
            val uri = runCatching { java.net.URI(trimmed) }.getOrNull() ?: return false
            if (!uri.scheme.equals("https", ignoreCase = true)) return false
            if (!uri.userInfo.isNullOrEmpty()) return false
            if (uri.port != -1 && uri.port != 443) return false
            val host = uri.host?.lowercase()?.trimEnd('.') ?: return false
            if (host.isEmpty() || host == "localhost" || host.endsWith(".local") || host.endsWith(".internal")) {
                return false
            }
            // Reject literal loopback, RFC1918, link-local, or unique-local IP literals (anti-SSRF #40).
            val bare = host.removePrefix("[").removeSuffix("]")
            if (bare == "::1" || bare == "::" || bare.startsWith("fe80:") ||
                bare.startsWith("fc") || bare.startsWith("fd") ||
                bare.startsWith("127.") || bare.startsWith("10.") ||
                bare.startsWith("192.168.") || bare.startsWith("169.254.") ||
                bare == "0.0.0.0"
            ) {
                return false
            }
            val octets = bare.split('.')
            if (octets.size == 4 && octets.all { it.toIntOrNull() in 0..255 }) {
                val a = octets[0].toInt()
                val b = octets[1].toInt()
                if (a == 172 && b in 16..31) return false
                if (a == 100 && b in 64..127) return false // CGNAT
            }
            return true
        }

        fun savedEndpoint(context: Context): String? =
            context.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
                .getString(KEY_ENDPOINT, null)
                ?.trim()
                ?.takeIf { isSafeUnifiedPushEndpoint(it) }
    }

    override fun onReceive(context: Context, intent: Intent?) {
        val action = intent?.action ?: return
        val prefs = context.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
        val expectedToken = prefs.getString(KEY_TOKEN, null)?.trim()
        val incomingToken = intent.getStringExtra("token")?.trim()
        if (expectedToken.isNullOrEmpty() || incomingToken.isNullOrEmpty()) {
            return
        }
        val expectedBytes = expectedToken.toByteArray(Charsets.UTF_8)
        val incomingBytes = incomingToken.toByteArray(Charsets.UTF_8)
        if (!java.security.MessageDigest.isEqual(expectedBytes, incomingBytes)) {
            return
        }
        when (action) {
            "org.unifiedpush.android.connector.NEW_ENDPOINT" -> {
                val endpoint = intent.getStringExtra("endpoint")?.trim()
                if (isSafeUnifiedPushEndpoint(endpoint)) {
                    prefs.edit().putString(KEY_ENDPOINT, endpoint).apply()
                    onEndpointChanged?.invoke(endpoint)
                }
            }
            "org.unifiedpush.android.connector.UNREGISTERED",
            "org.unifiedpush.android.connector.REGISTRATION_FAILED" -> {
                prefs.edit().remove(KEY_ENDPOINT).apply()
                onEndpointChanged?.invoke(null)
            }
            "org.unifiedpush.android.connector.MESSAGE" -> {
                val liveListener = onWakeMessage
                if (liveListener != null) {
                    liveListener.invoke()
                } else {
                    // UI is backgrounded/killed: schedule immediate background job + show redacted wake notification.
                    RelayChatBackgroundSyncService.scheduleImmediate(context)
                    showRedactedWakeNotification(context)
                }
            }
        }
    }

    private fun showRedactedWakeNotification(context: Context) {
        val nm = context.getSystemService(Context.NOTIFICATION_SERVICE) as? NotificationManager ?: return
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            val ch = NotificationChannel(
                WAKE_CHANNEL_ID,
                "RelayChat Encrypted Wake Push",
                NotificationManager.IMPORTANCE_DEFAULT
            ).apply {
                lockscreenVisibility = Notification.VISIBILITY_PRIVATE
            }
            nm.createNotificationChannel(ch)
        }
        val openIntent = Intent(context, MainActivity::class.java).apply {
            flags = Intent.FLAG_ACTIVITY_SINGLE_TOP or Intent.FLAG_ACTIVITY_CLEAR_TOP
        }
        val pi = PendingIntent.getActivity(
            context,
            WAKE_NOTIF_ID,
            openIntent,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
        )
        val builder = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            Notification.Builder(context, WAKE_CHANNEL_ID)
        } else {
            @Suppress("DEPRECATION")
            Notification.Builder(context)
        }
        val notif = builder
            .setSmallIcon(R.mipmap.ic_launcher)
            .setContentTitle("微联 RelayChat")
            .setContentText("New encrypted activity — open to decrypt")
            .setVisibility(Notification.VISIBILITY_PRIVATE)
            .setAutoCancel(true)
            .setContentIntent(pi)
            .build()
        runCatching { nm.notify(WAKE_NOTIF_ID, notif) }
    }
}
