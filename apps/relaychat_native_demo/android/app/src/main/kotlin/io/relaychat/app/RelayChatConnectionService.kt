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
    }

    override fun onCreateIncomingConnection(
        connectionManagerPhoneAccount: PhoneAccountHandle?,
        request: ConnectionRequest?
    ): Connection {
        val caller = request?.extras?.getString("caller_pubkey") ?: "RelayChat E2EE Peer"
        val conn = object : Connection() {
            override fun onAnswer() {
                setActive()
            }

            override fun onReject() {
                setDisconnected(DisconnectCause(DisconnectCause.REJECTED))
                destroy()
                activeConnection = null
            }

            override fun onDisconnect() {
                setDisconnected(DisconnectCause(DisconnectCause.LOCAL))
                destroy()
                activeConnection = null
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
