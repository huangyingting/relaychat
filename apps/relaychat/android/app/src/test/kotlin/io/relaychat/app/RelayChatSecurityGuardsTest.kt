package io.relaychat.app

import org.junit.Assert.*
import org.junit.Test

class RelayChatSecurityGuardsTest {
    private val openAction = "io.relaychat.app.OPEN_CONVERSATION"
    private val nonce = "7a1f3d90-1122-4334-9556-778899aabbcc"

    @Test
    fun internalNotificationTapRequiresValidProcessNonce() {
        val ok = RelayChatSecurityGuards.resolveNotificationOrDeepLink(
            action = openAction,
            launchedFromHistory = false,
            dataString = null,
            internalNonce = nonce,
            expectedNonce = nonce,
            conversationId = "conv:alice/1",
            openAction = openAction
        )
        assertEquals("relaychat://open?conversation=conv%3Aalice%2F1", ok)

        // Missing or spoofed nonce must be rejected.
        assertNull(
            RelayChatSecurityGuards.resolveNotificationOrDeepLink(
                action = openAction,
                launchedFromHistory = false,
                dataString = null,
                internalNonce = null,
                expectedNonce = nonce,
                conversationId = "conv-1",
                openAction = openAction
            )
        )
        assertNull(
            RelayChatSecurityGuards.resolveNotificationOrDeepLink(
                action = openAction,
                launchedFromHistory = false,
                dataString = null,
                internalNonce = "spoofed-nonce",
                expectedNonce = nonce,
                conversationId = "conv-1",
                openAction = openAction
            )
        )
        // History replay must be rejected even with a matching nonce.
        assertNull(
            RelayChatSecurityGuards.resolveNotificationOrDeepLink(
                action = openAction,
                launchedFromHistory = true,
                dataString = null,
                internalNonce = nonce,
                expectedNonce = nonce,
                conversationId = "conv-1",
                openAction = openAction
            )
        )
        // Empty or oversized conversation IDs must be rejected.
        assertNull(
            RelayChatSecurityGuards.resolveNotificationOrDeepLink(
                action = openAction,
                launchedFromHistory = false,
                dataString = null,
                internalNonce = nonce,
                expectedNonce = nonce,
                conversationId = "   ",
                openAction = openAction
            )
        )
        assertNull(
            RelayChatSecurityGuards.resolveNotificationOrDeepLink(
                action = openAction,
                launchedFromHistory = false,
                dataString = null,
                internalNonce = nonce,
                expectedNonce = nonce,
                conversationId = "x".repeat(129),
                openAction = openAction
            )
        )
    }

    @Test
    fun externalBrowserCannotSpoofInternalOpenDeepLink() {
        assertNull(
            RelayChatSecurityGuards.resolveNotificationOrDeepLink(
                action = RelayChatSecurityGuards.ACTION_VIEW,
                launchedFromHistory = false,
                dataString = "relaychat://open?conversation=secret-room",
                internalNonce = null,
                expectedNonce = nonce,
                conversationId = null,
                openAction = openAction
            )
        )
        assertNull(
            RelayChatSecurityGuards.resolveNotificationOrDeepLink(
                action = RelayChatSecurityGuards.ACTION_VIEW,
                launchedFromHistory = false,
                dataString = "RELAYCHAT://OPEN?conversation=secret-room",
                internalNonce = null,
                expectedNonce = nonce,
                conversationId = null,
                openAction = openAction
            )
        )
        // Non-internal invite/contact deep links remain allowed.
        val invite = RelayChatSecurityGuards.resolveNotificationOrDeepLink(
            action = RelayChatSecurityGuards.ACTION_VIEW,
            launchedFromHistory = false,
            dataString = "relaychat://invite?npub=npub1test123",
            internalNonce = null,
            expectedNonce = nonce,
            conversationId = null,
            openAction = openAction
        )
        assertEquals("relaychat://invite?npub=npub1test123", invite)

        // Non-relaychat schemes or oversized URIs are rejected.
        assertNull(
            RelayChatSecurityGuards.resolveNotificationOrDeepLink(
                action = RelayChatSecurityGuards.ACTION_VIEW,
                launchedFromHistory = false,
                dataString = "https://evil.example/open",
                internalNonce = null,
                expectedNonce = nonce,
                conversationId = null,
                openAction = openAction
            )
        )
        assertNull(
            RelayChatSecurityGuards.resolveNotificationOrDeepLink(
                action = RelayChatSecurityGuards.ACTION_VIEW,
                launchedFromHistory = false,
                dataString = "relaychat://invite?p=" + "a".repeat(4100),
                internalNonce = null,
                expectedNonce = nonce,
                conversationId = null,
                openAction = openAction
            )
        )
    }

    @Test
    fun constantTimeTokenVerificationRejectsMismatchAndEmpty() {
        assertTrue(RelayChatSecurityGuards.verifyConstantTimeToken("tok-abc-1234", " tok-abc-1234 "))
        assertFalse(RelayChatSecurityGuards.verifyConstantTimeToken("tok-abc-1234", "tok-abc-1235"))
        assertFalse(RelayChatSecurityGuards.verifyConstantTimeToken("", ""))
        assertFalse(RelayChatSecurityGuards.verifyConstantTimeToken(null, "tok-abc-1234"))
        assertFalse(RelayChatSecurityGuards.verifyConstantTimeToken("tok-abc-1234", null))
    }

    @Test
    fun unifiedPushAntiSsrfRejectsPrivateAndMalformedEndpoints() {
        val blocked = listOf(
            null,
            "",
            "http://push.ntfy.sh/topic",
            "https://user:pass@push.ntfy.sh/topic",
            "https://push.ntfy.sh:8443/topic",
            "https://localhost/push",
            "https://localhost./push",
            "https://sub.localhost/push",
            "https://printer.local/push",
            "https://metadata.internal/push",
            "https://127.0.0.1/push",
            "https://10.0.0.5/push",
            "https://172.16.0.1/push",
            "https://172.31.255.254/push",
            "https://192.0.0.1/push",
            "https://192.168.1.1/push",
            "https://198.18.0.1/push",
            "https://169.254.169.254/latest/meta-data/",
            "https://100.64.0.1/push",
            "https://0.0.0.0/push",
            "https://[::1]/push",
            "https://[0:0:0:0:0:0:0:1]/push",
            "https://[::ffff:127.0.0.1]/push",
            "https://[::ffff:10.0.0.1]/push",
            "https://[::127.0.0.1]/push",
            "https://[::ffff:0:127.0.0.1]/push",
            "https://[64:ff9b::127.0.0.1]/push",
            "https://[64:ff9b:1::10.0.0.1]/push",
            "https://[2002:7f00:0001::1]/push",
            "https://[2001:0000:4136:e378::1]/push",
            "https://[2001:db8::1]/push",
            "https://[100::1]/push",
            "https://2130706433/push",
            "https://0x7f000001/push",
            "https://0177.0.0.1/push",
            "https://[fe80::1]/push",
            "https://[fc00::1]/push",
            "https://[fd12:3456::1]/push",
            "https://push.ntfy.sh/" + "a".repeat(2050)
        )
        for (url in blocked) {
            assertFalse("Expected SSRF/invalid endpoint to be rejected: $url",
                RelayChatUnifiedPushReceiver.isSafeUnifiedPushEndpoint(url))
        }

        val allowed = listOf(
            "https://ntfy.sh/up_relaychat_topic",
            "https://fdroid.org/unifiedpush",
            "https://fcm.googleapis.com/push",
            "https://push.example.org:443/unifiedpush",
            "https://172.32.0.1/up",
            "https://100.128.0.1/up"
        )
        for (url in allowed) {
            assertTrue("Expected public HTTPS UnifiedPush endpoint to be accepted: $url",
                RelayChatUnifiedPushReceiver.isSafeUnifiedPushEndpoint(url))
        }
    }

    @Test
    fun meshServiceAdaptiveBleModeNeverEscalatesToEmergencyOnLockScreen() {
        // Screen locked must step down to low-power background duty cycle (never emergency SOS!).
        assertEquals(
            "background",
            RelayChatMeshService.resolveAdaptiveBleMode(
                screenInteractive = false,
                batteryPercent = 90,
                charging = false,
                powerSaveMode = false
            )
        )
        // OS Battery Saver forces background duty cycle even with screen on and charging.
        assertEquals(
            "background",
            RelayChatMeshService.resolveAdaptiveBleMode(
                screenInteractive = true,
                batteryPercent = 85,
                charging = true,
                powerSaveMode = true
            )
        )
        // Low unplugged battery (<= 20%) forces background duty cycle.
        assertEquals(
            "background",
            RelayChatMeshService.resolveAdaptiveBleMode(
                screenInteractive = true,
                batteryPercent = 20,
                charging = false,
                powerSaveMode = false
            )
        )
        // Charging at 15% with screen on and Battery Saver off allows balanced foreground.
        assertEquals(
            "foreground",
            RelayChatMeshService.resolveAdaptiveBleMode(
                screenInteractive = true,
                batteryPercent = 15,
                charging = true,
                powerSaveMode = false
            )
        )
        // Active screen + healthy battery uses balanced foreground.
        assertEquals(
            "foreground",
            RelayChatMeshService.resolveAdaptiveBleMode(
                screenInteractive = true,
                batteryPercent = 65,
                charging = false,
                powerSaveMode = false
            )
        )
    }
}
