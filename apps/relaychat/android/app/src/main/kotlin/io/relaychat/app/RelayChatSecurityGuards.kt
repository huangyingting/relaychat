package io.relaychat.app

import java.net.URLEncoder
import java.security.MessageDigest

/**
 * Pure JVM-testable Android security validators for notification deep links
 * and UnifiedPush token verification (Issues #40, #46, #51).
 */
internal object RelayChatSecurityGuards {
    const val ACTION_VIEW = "android.intent.action.VIEW"

    fun verifyConstantTimeToken(expected: String?, incoming: String?): Boolean {
        val a = expected?.trim()
        val b = incoming?.trim()
        if (a.isNullOrEmpty() || b.isNullOrEmpty()) return false
        return MessageDigest.isEqual(
            a.toByteArray(Charsets.UTF_8),
            b.toByteArray(Charsets.UTF_8)
        )
    }

    /**
     * Resolves an incoming Activity intent into a validated `relaychat://` URI,
     * returning `null` for history replays, spoofed internal notification actions,
     * external `relaychat://open` attempts, or malformed URIs.
     */
    fun resolveNotificationOrDeepLink(
        action: String?,
        launchedFromHistory: Boolean,
        dataString: String?,
        internalNonce: String?,
        expectedNonce: String,
        conversationId: String?,
        openAction: String = RelayChatHostPlugin.ACTION_OPEN_CONVERSATION
    ): String? {
        if (launchedFromHistory || action.isNullOrEmpty()) return null

        if (action == openAction) {
            if (!verifyConstantTimeToken(expectedNonce, internalNonce)) {
                return null
            }
            val convId = conversationId?.trim() ?: return null
            if (convId.isEmpty() || convId.length > 128) return null
            val encoded = URLEncoder.encode(convId, Charsets.UTF_8.name()).replace("+", "%20")
            return "relaychat://open?conversation=$encoded"
        }

        if (action != ACTION_VIEW) return null
        val raw = dataString?.trim() ?: return null
        if (!raw.startsWith("relaychat://", ignoreCase = true) || raw.length > 4096) {
            return null
        }
        // Reject external browser attempts to invoke internal notification routing.
        if (raw.startsWith("relaychat://open", ignoreCase = true)) {
            return null
        }
        return raw
    }
}
