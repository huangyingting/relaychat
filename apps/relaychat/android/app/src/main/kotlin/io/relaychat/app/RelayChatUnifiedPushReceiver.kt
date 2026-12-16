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
        const val KEY_DISTRIBUTOR_PKG = "distributor_pkg"
        const val KEY_DISTRIBUTOR_SIG = "distributor_sig_sha256"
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

        fun pinDistributorAndRotateToken(
            context: Context,
            packageName: String,
            signingCertSha256: String
        ): String {
            val prefs = context.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
            val prevPkg = prefs.getString(KEY_DISTRIBUTOR_PKG, null)
            val prevSig = prefs.getString(KEY_DISTRIBUTOR_SIG, null)
            val existing = prefs.getString(KEY_TOKEN, null)?.trim()
            val token = if (prevPkg == packageName &&
                prevSig == signingCertSha256 &&
                !existing.isNullOrEmpty() &&
                existing.length >= 16
            ) {
                existing
            } else {
                java.util.UUID.randomUUID().toString()
            }
            prefs.edit()
                .putString(KEY_DISTRIBUTOR_PKG, packageName)
                .putString(KEY_DISTRIBUTOR_SIG, signingCertSha256)
                .putString(KEY_TOKEN, token)
                .apply()
            return token
        }

        fun pinnedDistributorPackage(context: Context): String? =
            context.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
                .getString(KEY_DISTRIBUTOR_PKG, null)
                ?.trim()
                ?.takeIf { it.isNotEmpty() }

        private fun isBlockedIpv4(b0: Int, b1: Int): Boolean =
            b0 == 0 ||
                b0 == 10 ||
                b0 == 127 ||
                (b0 == 100 && b1 in 64..127) || // CGNAT
                (b0 == 169 && b1 == 254) || // Link-local / cloud metadata
                (b0 == 172 && b1 in 16..31) || // RFC1918
                (b0 == 192 && b1 == 168) || // RFC1918
                b0 >= 224 // Multicast / reserved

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
            val bare = host.removePrefix("[").removeSuffix("]")
            // Reject IPv6 literals via real numeric parsing (blocks [::1], [::ffff:127.0.0.1],
            // [0:0:0:0:0:0:0:1], [fe80::1], [fc00::1], [fd12::1] without false-blocking fdroid.org).
            if (host.startsWith("[") || bare.contains(':')) {
                val addr = runCatching { java.net.InetAddress.getByName(bare) }.getOrNull()
                    ?: return false
                if (addr.isAnyLocalAddress ||
                    addr.isLoopbackAddress ||
                    addr.isLinkLocalAddress ||
                    addr.isSiteLocalAddress ||
                    addr.isMulticastAddress
                ) {
                    return false
                }
                val bytes = addr.address
                if (bytes.size == 4) {
                    if (isBlockedIpv4(bytes[0].toInt() and 0xff, bytes[1].toInt() and 0xff)) {
                        return false
                    }
                } else if (bytes.size == 16) {
                    val first = bytes[0].toInt() and 0xff
                    // Unique Local Address fc00::/7
                    if ((first and 0xfe) == 0xfc) return false
                    // IPv4-mapped IPv6 ::ffff:a.b.c.d
                    val isV4Mapped = (0..9).all { bytes[it] == 0.toByte() } &&
                        bytes[10] == 0xff.toByte() && bytes[11] == 0xff.toByte()
                    if (isV4Mapped && isBlockedIpv4(
                            bytes[12].toInt() and 0xff,
                            bytes[13].toInt() and 0xff
                        )
                    ) {
                        return false
                    }
                }
                return true
            }
            // Reject obfuscated single-integer / hex / octal IPv4 literals (e.g. 2130706433, 0x7f000001).
            val labels = bare.split('.')
            if (labels.all { lbl ->
                    lbl.isNotEmpty() && (
                        lbl.all { it.isDigit() } ||
                            (lbl.startsWith("0x") && lbl.length > 2 && lbl.substring(2).all { it.isDigit() || it in 'a'..'f' })
                        )
                }
            ) {
                if (labels.size != 4 || labels.any { it.startsWith("0x") || (it.length > 1 && it.startsWith("0")) }) {
                    return false
                }
                val octets = labels.map { it.toIntOrNull() ?: return false }
                if (octets.any { it !in 0..255 }) return false
                if (isBlockedIpv4(octets[0], octets[1])) return false
                return true
            }
            // Standard DNS hostname: must contain at least one dot and valid LDH labels.
            if (!bare.contains('.')) return false
            val validDns = labels.all { lbl ->
                lbl.length in 1..63 &&
                    !lbl.startsWith('-') && !lbl.endsWith('-') &&
                    lbl.all { it in 'a'..'z' || it in '0'..'9' || it == '-' }
            }
            return validDns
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
        // Refuse all broadcasts unless the user explicitly pinned a distributor (Alert #6).
        if (prefs.getString(KEY_DISTRIBUTOR_PKG, null).isNullOrBlank()) {
            return
        }
        val expectedToken = prefs.getString(KEY_TOKEN, null)
        val incomingToken = intent.getStringExtra("token")
        if (!RelayChatSecurityGuards.verifyConstantTimeToken(expectedToken, incomingToken)) {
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
