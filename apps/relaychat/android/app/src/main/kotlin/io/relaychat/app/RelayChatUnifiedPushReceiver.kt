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

        private fun isBlockedIpv4(b0: Int, b1: Int, b2: Int = 0): Boolean =
            b0 == 0 ||
                b0 == 10 ||
                b0 == 127 ||
                (b0 == 100 && b1 in 64..127) || // RFC 6598 CGNAT
                (b0 == 169 && b1 == 254) || // Link-local / cloud metadata
                (b0 == 172 && b1 in 16..31) || // RFC1918
                (b0 == 192 && b1 == 0 && b2 == 0) || // RFC 6890 IETF protocol assignments
                (b0 == 192 && b1 == 0 && b2 == 2) || // TEST-NET-1
                (b0 == 192 && b1 == 168) || // RFC1918
                (b0 == 198 && b1 in 18..19) || // RFC 2544 benchmarking
                (b0 == 198 && b1 == 51 && b2 == 100) || // TEST-NET-2
                (b0 == 203 && b1 == 0 && b2 == 113) || // TEST-NET-3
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
            if (host.isEmpty() ||
                host == "localhost" ||
                host.endsWith(".localhost") ||
                host.endsWith(".local") ||
                host.endsWith(".internal")
            ) {
                return false
            }
            val bare = host.removePrefix("[").removeSuffix("]")
            // Reject IPv6 literals via real numeric parsing (blocks loopback, ULA, link-local,
            // IPv4-mapped/compatible/translated, NAT64, 6to4, Teredo, discard & documentation, Round-2 #7).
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
                    if (isBlockedIpv4(
                            bytes[0].toInt() and 0xff,
                            bytes[1].toInt() and 0xff,
                            bytes[2].toInt() and 0xff
                        )
                    ) {
                        return false
                    }
                } else if (bytes.size == 16) {
                    val b0 = bytes[0].toInt() and 0xff
                    val b1 = bytes[1].toInt() and 0xff
                    val b2 = bytes[2].toInt() and 0xff
                    val b3 = bytes[3].toInt() and 0xff
                    // Unique Local Address fc00::/7, link-local fe80::/10, deprecated site-local fec0::/10
                    if ((b0 and 0xfe) == 0xfc) return false
                    if (b0 == 0xfe && (b1 and 0xc0) == 0x80) return false
                    if (b0 == 0xfe && (b1 and 0xc0) == 0xc0) return false
                    // NAT64 Well-Known 64:ff9b::/96 & Local-Use 64:ff9b:1::/48
                    val isNat64 = b0 == 0x00 && b1 == 0x64 && b2 == 0xff && b3 == 0x9b &&
                        ((4..11).all { bytes[it] == 0.toByte() } ||
                            (bytes[4] == 0.toByte() && bytes[5] == 1.toByte()))
                    if (isNat64) return false
                    // 6to4 2002::/16, Teredo 2001:0000::/32, Documentation 2001:0db8::/32, Discard 0100::/64
                    if (b0 == 0x20 && b1 == 0x02) return false
                    if (b0 == 0x20 && b1 == 0x01 && b2 == 0x00 && b3 == 0x00) return false
                    if (b0 == 0x20 && b1 == 0x01 && b2 == 0x0d && b3 == 0xb8) return false
                    if (b0 == 0x01 && b1 == 0x00 && (2..7).all { bytes[it] == 0.toByte() }) return false
                    // IPv4-compatible ::a.b.c.d & IPv4-translated ::ffff:0:a.b.c.d
                    val isV4Compat = (0..11).all { bytes[it] == 0.toByte() }
                    val isV4Translated = (0..7).all { bytes[it] == 0.toByte() } &&
                        bytes[8] == 0xff.toByte() && bytes[9] == 0xff.toByte() &&
                        bytes[10] == 0.toByte() && bytes[11] == 0.toByte()
                    if (isV4Compat || isV4Translated) return false
                    // IPv4-mapped IPv6 ::ffff:a.b.c.d
                    val isV4Mapped = (0..9).all { bytes[it] == 0.toByte() } &&
                        bytes[10] == 0xff.toByte() && bytes[11] == 0xff.toByte()
                    if (isV4Mapped && isBlockedIpv4(
                            bytes[12].toInt() and 0xff,
                            bytes[13].toInt() and 0xff,
                            bytes[14].toInt() and 0xff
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
                if (isBlockedIpv4(octets[0], octets[1], octets[2])) return false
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
