package io.relaychat.app

import android.net.Uri
import android.telecom.Connection
import android.telecom.ConnectionRequest
import android.telecom.ConnectionService
import android.telecom.DisconnectCause
import android.telecom.PhoneAccountHandle
import android.telecom.TelecomManager

/**
 * Self-managed Android Telecom [ConnectionService] surfacing encrypted NIP-17 / OpenMLS
 * WebRTC call invitations to the OS incoming-call UI without revealing metadata to carriers.
 */
class RelayChatConnectionService : ConnectionService() {
    companion object {
        @Volatile
        var activeConnection: Connection? = null

        @Volatile
        var activeCallId: String? = null

        @Volatile
        var eventListener: ((Map<String, Any?>) -> Unit)? = null

        fun dismissFromEngine(callId: String? = null) {
            if (callId != null && activeCallId != null && callId != activeCallId) {
                return
            }
            val conn = activeConnection ?: return
            activeConnection = null
            activeCallId = null
            conn.setDisconnected(DisconnectCause(DisconnectCause.REMOTE))
            conn.destroy()
        }
    }

    override fun onCreateIncomingConnection(
        connectionManagerPhoneAccount: PhoneAccountHandle?,
        request: ConnectionRequest?
    ): Connection {
        activeConnection?.let { stale ->
            stale.setDisconnected(DisconnectCause(DisconnectCause.CANCELED))
            stale.destroy()
            activeConnection = null
        }
        val callId = request?.extras?.getString("call_id") ?: "call"
        val caller = request?.extras?.getString("caller_pubkey") ?: "RelayChat E2EE Peer"
        activeCallId = callId
        val conn = object : Connection() {
            override fun onAnswer() {
                setActive()
                eventListener?.invoke(mapOf("event" to "answer", "call_id" to callId))
            }

            override fun onReject() {
                setDisconnected(DisconnectCause(DisconnectCause.REJECTED))
                destroy()
                activeConnection = null
                activeCallId = null
                eventListener?.invoke(mapOf("event" to "reject", "call_id" to callId))
            }

            override fun onDisconnect() {
                setDisconnected(DisconnectCause(DisconnectCause.LOCAL))
                destroy()
                activeConnection = null
                activeCallId = null
                eventListener?.invoke(mapOf("event" to "end", "call_id" to callId))
            }
        }
        conn.connectionProperties = Connection.PROPERTY_SELF_MANAGED
        conn.setAddress(Uri.fromParts("sip", caller.take(16), null), TelecomManager.PRESENTATION_ALLOWED)
        conn.setCallerDisplayName("RelayChat (${caller.take(12)}…)", TelecomManager.PRESENTATION_ALLOWED)
        conn.setRinging()
        activeConnection = conn
        return conn
    }
}
