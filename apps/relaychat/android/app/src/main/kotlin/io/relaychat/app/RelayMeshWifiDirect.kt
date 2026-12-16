package io.relaychat.app

import android.Manifest
import android.annotation.SuppressLint
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.content.pm.PackageManager
import android.net.wifi.p2p.WifiP2pConfig
import android.net.wifi.p2p.WifiP2pManager
import android.net.wifi.p2p.nsd.WifiP2pDnsSdServiceInfo
import android.net.wifi.p2p.nsd.WifiP2pDnsSdServiceRequest
import android.os.Build
import android.os.Handler
import android.os.Looper
import java.util.UUID

/** One opt-in session. All P2P operations and state changes run on the main looper. */
@SuppressLint("MissingPermission")
internal class RelayMeshWifiDirect(
    private val context: Context,
    private val inbound: (ByteArray, String) -> Unit
) {
    private val manager = context.getSystemService(WifiP2pManager::class.java)
    private val handler = Handler(Looper.getMainLooper())
    private var channel: WifiP2pManager.Channel? = null
    private var receiver: BroadcastReceiver? = null
    private var starting: ((Boolean) -> Unit)? = null
    private var connecting = false
    private var ownsConnection = false
    private var link: RelayMeshPeerLink? = null
    private val serviceType = "_relaymesh._tcp"
    private val request = WifiP2pDnsSdServiceRequest.newInstance(serviceType)
    private var service: WifiP2pDnsSdServiceInfo? = null
    private var serviceId = ""
    private var sessionSecret = ""
    private var lastConnectAttemptMs = 0L

    private fun secretTag(secret: String): String {
        if (secret.isEmpty()) return ""
        val digest = java.security.MessageDigest.getInstance("SHA-256")
            .digest("relaymesh-p2p-v2:$secret".toByteArray(Charsets.UTF_8))
        return digest.take(4).joinToString("") { "%02x".format(it) }
    }

    val supported get() = manager != null &&
        context.packageManager.hasSystemFeature(PackageManager.FEATURE_WIFI_DIRECT)
    var active = false
        private set
    val connected get() = link?.connected == true

    private fun permitted(): Boolean {
        val permission = if (Build.VERSION.SDK_INT >= 33) {
            Manifest.permission.NEARBY_WIFI_DEVICES
        } else {
            Manifest.permission.ACCESS_FINE_LOCATION
        }
        return context.checkSelfPermission(permission) == PackageManager.PERMISSION_GRANTED
    }

    fun start(pairingSecret: String, done: (Boolean) -> Unit) {
        val trimmedSecret = pairingSecret.trim()
        // Fail closed: require a non-empty >=8-char pairing secret so nearby attackers
        // cannot spoof DNS-SD advertisements or derive the HMAC handshake key (Round-2 #5).
        if (!supported || !permitted() || manager == null || trimmedSecret.length < 8) {
            stop()
            return done(false)
        }
        if (channel != null) return done(active)
        sessionSecret = trimmedSecret
        starting = done
        try {
            var session: WifiP2pManager.Channel? = null
            session = manager.initialize(context, handler.looper) {
                if (channel === session) stop()
            }
            val ch = session ?: return stop()
            channel = ch
            handler.postDelayed({ if (channel === ch && !active) stop() }, 15_000)
            // Do not borrow or tear down a group created by another application.
            manager.requestGroupInfo(ch) { group ->
                if (channel !== ch) return@requestGroupInfo
                if (group != null) stop() else guarded(ch) { discover(manager, ch) }
            }
        } catch (_: RuntimeException) {
            stop()
        }
    }

    private fun guarded(ch: WifiP2pManager.Channel, action: () -> Unit) {
        if (channel !== ch) return
        try {
            if (permitted()) action() else stop()
        } catch (_: RuntimeException) {
            stop()
        }
    }

    private fun listener(ch: WifiP2pManager.Channel, next: () -> Unit) =
        object : WifiP2pManager.ActionListener {
            override fun onSuccess() = guarded(ch, next)
            override fun onFailure(reason: Int) {
                if (channel === ch) stop()
            }
        }

    private fun discover(mgr: WifiP2pManager, ch: WifiP2pManager.Channel) {
        val rx = object : BroadcastReceiver() {
            override fun onReceive(ctx: Context, intent: Intent) = guarded(ch) {
                when (intent.action) {
                    WifiP2pManager.WIFI_P2P_STATE_CHANGED_ACTION -> {
                        if (intent.getIntExtra(WifiP2pManager.EXTRA_WIFI_STATE, -1) ==
                            WifiP2pManager.WIFI_P2P_STATE_DISABLED) stop()
                    }
                    WifiP2pManager.WIFI_P2P_CONNECTION_CHANGED_ACTION -> refreshGroup(mgr, ch)
                }
            }
        }
        val filter = IntentFilter().apply {
            addAction(WifiP2pManager.WIFI_P2P_STATE_CHANGED_ACTION)
            addAction(WifiP2pManager.WIFI_P2P_CONNECTION_CHANGED_ACTION)
        }
        if (Build.VERSION.SDK_INT >= 33) {
            context.registerReceiver(rx, filter, Context.RECEIVER_NOT_EXPORTED)
        } else {
            context.registerReceiver(rx, filter)
        }
        receiver = rx
        val name = "rc-" + UUID.randomUUID().toString()
        serviceId = name
        val tag = secretTag(sessionSecret)
        if (tag.isEmpty()) {
            stop()
            return
        }
        val txt = mapOf("v" to "2", "h" to tag)
        val local = WifiP2pDnsSdServiceInfo.newInstance(name, serviceType, txt)
        service = local
        val matchedTxtPeers = HashSet<String>()
        mgr.setDnsSdResponseListeners(
            ch,
            { instance, type, device ->
                // Strictly require matching pairing-secret TXT hash and rate-limit invitations
                // so spoofed advertisements cannot force arbitrary joins (Alert #14 / Round-2 #5).
                val now = System.currentTimeMillis()
                val secretOk = matchedTxtPeers.contains(device.deviceAddress)
                if (active && !connecting && link == null && secretOk &&
                    now - lastConnectAttemptMs >= 5_000L &&
                    instance.startsWith("rc-") &&
                    instance.length == name.length && instance > name &&
                    type.trimEnd('.').equals("$serviceType.local", ignoreCase = true)
                ) guarded(ch) {
                    lastConnectAttemptMs = now
                    connecting = true
                    serviceId = instance
                    val config = WifiP2pConfig().apply { deviceAddress = device.deviceAddress }
                    mgr.connect(ch, config, listener(ch) { refreshGroup(mgr, ch) })
                    handler.postDelayed({ if (channel === ch && link == null) stop() }, 90_000)
                }
            },
            { _, record, device ->
                if (record["h"] == tag) {
                    matchedTxtPeers.add(device.deviceAddress)
                }
            }
        )
        mgr.addLocalService(ch, local, listener(ch) {
            mgr.addServiceRequest(ch, request, listener(ch) { scan(mgr, ch) })
        })
    }

    private fun scan(mgr: WifiP2pManager, ch: WifiP2pManager.Channel) {
        mgr.discoverServices(ch, listener(ch) {
            active = true
            val done = starting
            starting = null
            done?.invoke(true)
            handler.postDelayed({
                guarded(ch) { if (!connecting && link == null) scan(mgr, ch) }
            }, 90_000)
        })
    }

    private fun refreshGroup(mgr: WifiP2pManager, ch: WifiP2pManager.Channel) {
        mgr.requestConnectionInfo(ch) { info ->
            if (channel !== ch) return@requestConnectionInfo
            if (!info.groupFormed) {
                if (link != null) stop()
                return@requestConnectionInfo
            }
            if (link != null) return@requestConnectionInfo
            guarded(ch) {
                mgr.requestGroupInfo(ch) { group ->
                    if (channel !== ch || group == null || link != null) return@requestGroupInfo
                    val owner = info.groupOwnerAddress ?: return@requestGroupInfo
                    val iface = group.`interface` ?: return@requestGroupInfo
                    ownsConnection = connecting
                    connecting = false
                    val tag = "wifi-direct-" + UUID.randomUUID().toString().take(12)
                    link = RelayMeshPeerLink(
                        owner, iface, info.isGroupOwner, serviceId,
                        dispatch = { handler.post(it) },
                        onFrame = { bytes ->
                            if (channel === ch && permitted()) inbound(bytes, tag)
                        },
                        onClosed = { if (channel === ch) stop() },
                        sessionSecret = sessionSecret
                    ).also { it.start() }
                }
            }
        }
    }

    fun send(frame: ByteArray): Boolean {
        if (active && !permitted()) stop()
        return active && link?.send(frame) == true
    }

    fun stop() {
        val ch = channel
        channel = null
        active = false
        handler.removeCallbacksAndMessages(null)
        receiver?.let { runCatching { context.unregisterReceiver(it) } }
        receiver = null
        link?.close()
        link = null
        if (ch != null && manager != null) {
            runCatching { manager.stopPeerDiscovery(ch, null) }
            runCatching { manager.removeServiceRequest(ch, request, null) }
            service?.let { runCatching { manager.removeLocalService(ch, it, null) } }
            if (connecting) runCatching { manager.cancelConnect(ch, null) }
            if (ownsConnection) runCatching { manager.removeGroup(ch, null) }
            if (Build.VERSION.SDK_INT >= 27) runCatching { ch.close() }
        }
        service = null
        connecting = false
        ownsConnection = false
        val done = starting
        starting = null
        done?.invoke(false)
    }
}
