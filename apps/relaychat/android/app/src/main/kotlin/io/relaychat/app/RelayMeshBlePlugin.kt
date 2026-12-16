package io.relaychat.app

import android.annotation.SuppressLint
import android.bluetooth.*
import android.bluetooth.le.*
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.os.ParcelUuid
import android.util.Base64
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.security.MessageDigest
import java.security.SecureRandom
import java.util.UUID
import java.util.concurrent.ConcurrentHashMap

/**
 * Dual-role Android BLE GATT bridge with an opt-in Wi-Fi Direct link. Both carry the
 * same opaque Mesh chunks on broadcastFrame / ble_frames. A true broadcast result
 * means a transport accepted the chunk, not that a remote user received it.
 * wifi_direct_active indicates successful discovery startup; wifi_direct_connected_peers
 * counts handshaken links. coded_phy_active describes advertising, not negotiated links.
 */
@SuppressLint("MissingPermission")
class RelayMeshBlePlugin(
    private val context: Context,
    private val requestWifiPermission: ((Boolean) -> Unit) -> Unit
) :
    MethodChannel.MethodCallHandler,
    EventChannel.StreamHandler {

    companion object {
        private const val METHOD_CHANNEL = "io.relaychat.mesh/ble"
        private const val EVENT_CHANNEL = "io.relaychat.mesh/ble_frames"

        val SERVICE_UUID: UUID = UUID.fromString("6E400001-B5A3-F393-E0A9-E50E24DCCA9E")
        val RX_CHAR_UUID: UUID = UUID.fromString("6E400002-B5A3-F393-E0A9-E50E24DCCA9E")
        val TX_CHAR_UUID: UUID = UUID.fromString("6E400003-B5A3-F393-E0A9-E50E24DCCA9E")
        val CCCD_UUID: UUID = UUID.fromString("00002902-0000-1000-8000-00805f9b34fb")

        // Official permissionlesstech/bitchat BLE GATT Service & Characteristic UUIDs
        val BITCHAT_SERVICE_UUID: UUID = UUID.fromString("F47B5E2D-4A9E-4C5A-9B3F-8E1D2C3A4B5C")
        val BITCHAT_CHAR_UUID: UUID = UUID.fromString("A1B2C3D4-E5F6-4A5B-8C9D-0E1F2A3B4C5D")

        @Volatile
        private var activeInstance: RelayMeshBlePlugin? = null

        fun onAdaptivePowerProfileChanged(profile: String) {
            val inst = activeInstance ?: return
            inst.mainHandler.post {
                if (inst.requestedMode == "foreground" && (inst.scanning || inst.advertising || inst.scanDutyRunnable != null)) {
                    if (inst.hasBleRuntimePermissions()) {
                        // Pause idle Wi-Fi Direct P2P discovery when stepping down to
                        // background/power-save so the ~120 mW Wi-Fi P2P radio sleeps.
                        if (profile != "foreground" && inst.wifiDirect.active && !inst.wifiDirect.connected) {
                            inst.wifiGeneration++
                            inst.wifiDirect.stop()
                        }
                        inst.applyPowerMode(profile)
                    } else {
                        inst.stopAll()
                    }
                }
            }
        }

        fun registerWith(
            flutterEngine: FlutterEngine,
            context: Context,
            requestWifiPermission: ((Boolean) -> Unit) -> Unit
        ): RelayMeshBlePlugin {
            val plugin = RelayMeshBlePlugin(context.applicationContext, requestWifiPermission)
            activeInstance = plugin
            MethodChannel(flutterEngine.dartExecutor.binaryMessenger, METHOD_CHANNEL)
                .setMethodCallHandler(plugin)
            EventChannel(flutterEngine.dartExecutor.binaryMessenger, EVENT_CHANNEL)
                .setStreamHandler(plugin)
            return plugin
        }
    }

    private val mainHandler = Handler(Looper.getMainLooper())
    private val bluetoothManager =
        context.getSystemService(Context.BLUETOOTH_SERVICE) as? BluetoothManager
    private val adapter: BluetoothAdapter? get() = bluetoothManager?.adapter

    private var eventSink: EventChannel.EventSink? = null
    private var gattServer: BluetoothGattServer? = null
    private var txCharacteristic: BluetoothGattCharacteristic? = null
    private var bitchatCharacteristic: BluetoothGattCharacteristic? = null
    private val connectedCentrals = ConcurrentHashMap.newKeySet<BluetoothDevice>()
    private val clientGatts = ConcurrentHashMap<String, BluetoothGatt>()
    private val readyClients = ConcurrentHashMap.newKeySet<BluetoothGatt>()
    private val codedClients = mutableSetOf<BluetoothGatt>()
    private val subscriptions = ConcurrentHashMap.newKeySet<Pair<BluetoothDevice, UUID>>()
    private val cccdLock = Any()
    private val pendingCccdWrites = HashMap<String, ArrayDeque<BluetoothGattDescriptor>>()
    private val serverServiceLock = Any()
    private val pendingServerServices = ArrayDeque<BluetoothGattService>()
    private val deviceRssiMap = ConcurrentHashMap<String, Int>()
    private val sessionSalt = ByteArray(16).also { SecureRandom().nextBytes(it) }
    private var scanning = false
    private var advertising = false
    private var requestedMode = "off"
    private var radioMode = "off"
    private var advertiseCallback: AdvertiseCallback? = null
    private var scanCallback: ScanCallback? = null
    @Volatile private var session = 0
    private var wifiGeneration = 0
    private var codedPhyActive = false
    private var extendedAdvCallback: AdvertisingSetCallback? = null
    private val wifiDirect = RelayMeshWifiDirect(context) { bytes, tag ->
        emitInboundFrame(bytes, null, tag)
    }
    private var watchingAdapter = false
    private val adapterReceiver = object : BroadcastReceiver() {
        override fun onReceive(ctx: Context, intent: Intent) {
            if (intent.action == BluetoothAdapter.ACTION_STATE_CHANGED &&
                (!hasBleRuntimePermissions() || adapter?.isEnabled != true)) {
                stopAll()
                RelayChatMeshService.stop(context)
            }
        }
    }

    private fun isCodedPhySupported(): Boolean = runCatching {
        adapter?.isLeCodedPhySupported == true && adapter?.isLeExtendedAdvertisingSupported == true
    }.getOrDefault(false)

    fun dispose() {
        if (activeInstance === this) activeInstance = null
        eventSink = null
        stopAll()
    }

    private fun peerSourceTag(address: String?): String {
        if (address.isNullOrEmpty()) return "ble-peer"
        val digest = MessageDigest.getInstance("SHA-256").apply {
            update(sessionSalt)
            update(address.toByteArray(Charsets.UTF_8))
        }.digest()
        val hex = digest.take(6).joinToString("") { "%02x".format(it) }
        return "ble-$hex"
    }

    override fun onListen(arguments: Any?, events: EventChannel.EventSink?) {
        eventSink = events
    }

    override fun onCancel(arguments: Any?) {
        eventSink = null
    }

    private fun hasBleRuntimePermissions(): Boolean {
        val required = if (android.os.Build.VERSION.SDK_INT >= android.os.Build.VERSION_CODES.S) {
            arrayOf(
                android.Manifest.permission.BLUETOOTH_SCAN,
                android.Manifest.permission.BLUETOOTH_ADVERTISE,
                android.Manifest.permission.BLUETOOTH_CONNECT
            )
        } else {
            arrayOf(android.Manifest.permission.ACCESS_FINE_LOCATION)
        }
        return required.all {
            context.checkSelfPermission(it) == android.content.pm.PackageManager.PERMISSION_GRANTED
        }
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "startMesh", "setMode" -> {
                val mode = call.argument<String>("mode") ?: "foreground"
                requestedMode = mode
                if (mode != "off" && !hasBleRuntimePermissions()) {
                    stopAll()
                    RelayChatMeshService.stop(context)
                    result.success("unauthorized")
                    return
                }
                val btState = applyPowerMode(mode)
                if (mode != "off" && btState == "poweredOn") {
                    RelayChatMeshService.start(context)
                } else {
                    RelayChatMeshService.stop(context)
                }
                result.success(btState)
            }
            "stopMesh" -> {
                stopAll()
                RelayChatMeshService.stop(context)
                result.success("off")
            }
            "getStatus" -> {
                val bt = adapter
                val state = when {
                    bt == null -> "unsupported"
                    !hasBleRuntimePermissions() -> "unauthorized"
                    !bt.isEnabled -> "poweredOff"
                    else -> "poweredOn"
                }
                result.success(
                    mapOf(
                        "state" to state,
                        "advertising" to (advertising || codedPhyActive),
                        "scanning" to scanning,
                        "coded_phy_supported" to isCodedPhySupported(),
                        "coded_phy_active" to codedPhyActive,
                        "coded_phy_connected_peers" to codedClients.count { it in readyClients },
                        "wifi_direct_supported" to wifiDirect.supported,
                        "wifi_direct_active" to wifiDirect.active,
                        "wifi_direct_connected_peers" to if (wifiDirect.connected) 1 else 0,
                        "connected_peers" to (connectedCentrals.size + readyClients.size)
                    )
                )
            }
            "startWifiDirect" -> {
                if (requestedMode == "off" || !wifiDirect.supported) {
                    result.success(false)
                    return
                }
                val pairingSecret = call.argument<String>("pairing_secret")?.trim() ?: ""
                if (pairingSecret.length < 8) {
                    result.success(false)
                    return
                }
                val generation = wifiGeneration
                requestWifiPermission { granted ->
                    if (!granted || generation != wifiGeneration) result.success(false)
                    else wifiDirect.start(pairingSecret = pairingSecret) { result.success(it) }
                }
            }
            "stopWifiDirect" -> {
                wifiGeneration++
                wifiDirect.stop()
                result.success(true)
            }
            "broadcastFrame" -> {
                val b64 = call.argument<String>("frame_b64")
                    ?: call.argument<String>("frameBase64")
                if (b64.isNullOrEmpty() || b64.length > 88000) {
                    result.error("invalid_argument", "frame_b64 required", null)
                    return
                }
                val bytes = try {
                    Base64.decode(b64, Base64.DEFAULT)
                } catch (_: IllegalArgumentException) {
                    result.error("invalid_argument", "malformed base64 frame", null)
                    return
                }
                if (bytes.isEmpty() || bytes.size > 65536) {
                    result.error("invalid_argument", "BLE frame size out of bounds", null)
                    return
                }
                val accepted = wifiDirect.send(bytes)
                val ble = hasBleRuntimePermissions() && broadcastChunk(bytes)
                result.success(accepted || ble)
            }
            else -> result.notImplemented()
        }
    }

    private fun applyPowerMode(mode: String): String {
        if (mode == "off") {
            stopAll()
            return "off"
        }
        val bt = adapter ?: run {
            stopAll()
            return "unsupported"
        }
        if (!bt.isEnabled) {
            stopAll()
            return "poweredOff"
        }
        if (mode == radioMode && scanning && (advertising || codedPhyActive)) return "poweredOn"
        if (!watchingAdapter) {
            val filter = IntentFilter(BluetoothAdapter.ACTION_STATE_CHANGED)
            watchingAdapter = runCatching {
                if (Build.VERSION.SDK_INT >= 33) {
                    // Bluetooth broadcasts originate from a privileged non-system UID.
                    context.registerReceiver(adapterReceiver, filter, Context.RECEIVER_EXPORTED)
                } else {
                    context.registerReceiver(adapterReceiver, filter)
                }
                true
            }.getOrDefault(false)
        }
        radioMode = mode
        runCatching { ensureGattServer() }
        startAdvertising(mode)
        startScanning(mode)
        if (!scanning && advertiseCallback == null && extendedAdvCallback == null) {
            stopAll()
            return "unsupported"
        }
        return "poweredOn"
    }

    private fun ensureGattServer() {
        if (gattServer != null) return
        val mgr = bluetoothManager ?: return
        val server = mgr.openGattServer(context, serverCallbacks(session)) ?: return
        val service = BluetoothGattService(SERVICE_UUID, BluetoothGattService.SERVICE_TYPE_PRIMARY)

        val rx = BluetoothGattCharacteristic(
            RX_CHAR_UUID,
            BluetoothGattCharacteristic.PROPERTY_WRITE or
                BluetoothGattCharacteristic.PROPERTY_WRITE_NO_RESPONSE,
            BluetoothGattCharacteristic.PERMISSION_WRITE
        )
        val tx = BluetoothGattCharacteristic(
            TX_CHAR_UUID,
            BluetoothGattCharacteristic.PROPERTY_NOTIFY,
            BluetoothGattCharacteristic.PERMISSION_READ
        )
        val cccd = BluetoothGattDescriptor(
            CCCD_UUID,
            BluetoothGattDescriptor.PERMISSION_READ or BluetoothGattDescriptor.PERMISSION_WRITE
        )
        tx.addDescriptor(cccd)
        service.addCharacteristic(rx)
        service.addCharacteristic(tx)

        // Expose official permissionlesstech/bitchat primary GATT service so native BitChat peers
        // can discover, subscribe, and write v1 binary frames directly to RelayChat peripherals.
        val bcService = BluetoothGattService(BITCHAT_SERVICE_UUID, BluetoothGattService.SERVICE_TYPE_PRIMARY)
        val bcChar = BluetoothGattCharacteristic(
            BITCHAT_CHAR_UUID,
            BluetoothGattCharacteristic.PROPERTY_READ or
                BluetoothGattCharacteristic.PROPERTY_WRITE or
                BluetoothGattCharacteristic.PROPERTY_WRITE_NO_RESPONSE or
                BluetoothGattCharacteristic.PROPERTY_NOTIFY,
            BluetoothGattCharacteristic.PERMISSION_READ or BluetoothGattCharacteristic.PERMISSION_WRITE
        )
        val bcCccd = BluetoothGattDescriptor(
            CCCD_UUID,
            BluetoothGattDescriptor.PERMISSION_READ or BluetoothGattDescriptor.PERMISSION_WRITE
        )
        bcChar.addDescriptor(bcCccd)
        bcService.addCharacteristic(bcChar)

        txCharacteristic = tx
        bitchatCharacteristic = bcChar
        gattServer = server
        // Android's BluetoothGattServer requires waiting for onServiceAdded() before adding the
        // next service; enqueue both and pump sequentially so neither service is silently dropped.
        val firstService = synchronized(serverServiceLock) {
            pendingServerServices.clear()
            pendingServerServices.addLast(bcService)
            service
        }
        if (!server.addService(firstService)) {
            addNextPendingServerService(server)
        }
    }

    private fun addNextPendingServerService(server: BluetoothGattServer) {
        while (true) {
            val next = synchronized(serverServiceLock) {
                pendingServerServices.removeFirstOrNull()
            } ?: return
            if (server.addService(next)) {
                return
            }
        }
    }

    private fun stopAdvertising() {
        advertiseCallback?.let { cb -> runCatching { adapter?.bluetoothLeAdvertiser?.stopAdvertising(cb) } }
        extendedAdvCallback?.let { cb -> runCatching { adapter?.bluetoothLeAdvertiser?.stopAdvertisingSet(cb) } }
        advertiseCallback = null
        extendedAdvCallback = null
        advertising = false
        codedPhyActive = false
    }

    private fun startAdvertising(mode: String) {
        stopAdvertising()
        val advertiser = runCatching { adapter?.bluetoothLeAdvertiser }.getOrNull() ?: return
        val advMode = when (mode) {
            "emergency" -> AdvertiseSettings.ADVERTISE_MODE_LOW_LATENCY
            "foreground", "long_range" -> AdvertiseSettings.ADVERTISE_MODE_BALANCED
            else -> AdvertiseSettings.ADVERTISE_MODE_LOW_POWER
        }
        val txPower = when (mode) {
            "emergency", "long_range" -> AdvertiseSettings.ADVERTISE_TX_POWER_HIGH
            "foreground" -> AdvertiseSettings.ADVERTISE_TX_POWER_MEDIUM
            else -> AdvertiseSettings.ADVERTISE_TX_POWER_LOW
        }
        val data = AdvertiseData.Builder()
            .setIncludeDeviceName(false)
            .addServiceUuid(ParcelUuid(SERVICE_UUID))
            .build()
        // Place the second 128-bit UUID in scanResponse so both 18-byte AD structures fit cleanly
        // within the 31-byte legacy BLE advertisement + 31-byte scan response PDU limits.
        val scanResponse = AdvertiseData.Builder()
            .setIncludeDeviceName(false)
            .addServiceUuid(ParcelUuid(BITCHAT_SERVICE_UUID))
            .build()

        if (isCodedPhySupported() && (mode == "long_range" || mode == "emergency")) {
            val extParams = AdvertisingSetParameters.Builder()
                .setLegacyMode(false)
                .setConnectable(true)
                .setScannable(false)
                .setPrimaryPhy(BluetoothDevice.PHY_LE_CODED)
                .setSecondaryPhy(BluetoothDevice.PHY_LE_CODED)
                .setInterval(AdvertisingSetParameters.INTERVAL_MEDIUM)
                .setTxPowerLevel(AdvertisingSetParameters.TX_POWER_HIGH)
                .build()
            val cb = object : AdvertisingSetCallback() {
                override fun onAdvertisingSetStarted(set: AdvertisingSet?, txPower: Int, status: Int) {
                    if (extendedAdvCallback !== this) {
                        if (set != null) runCatching { advertiser.stopAdvertisingSet(this) }
                        return
                    }
                    codedPhyActive = status == ADVERTISE_SUCCESS && set != null
                    if (!codedPhyActive) extendedAdvCallback = null
                }

                override fun onAdvertisingSetStopped(set: AdvertisingSet?) {
                    if (extendedAdvCallback === this) {
                        extendedAdvCallback = null
                        codedPhyActive = false
                    }
                }
            }
            extendedAdvCallback = cb
            runCatching {
                advertiser.startAdvertisingSet(extParams, data, null, null, null, cb)
            }.onFailure {
                extendedAdvCallback = null
            }
        }

        val settings = AdvertiseSettings.Builder()
            .setAdvertiseMode(advMode)
            .setTxPowerLevel(txPower)
            .setConnectable(true)
            .build()
        val legacy = object : AdvertiseCallback() {
            override fun onStartSuccess(settings: AdvertiseSettings) {
                if (advertiseCallback === this) advertising = true
                else runCatching { advertiser.stopAdvertising(this) }
            }

            override fun onStartFailure(errorCode: Int) {
                if (advertiseCallback === this) advertiseCallback = null
            }
        }
        advertiseCallback = legacy
        runCatching { advertiser.startAdvertising(settings, data, scanResponse, legacy) }
            .onFailure { advertiseCallback = null }
    }

    private var scanDutyRunnable: Runnable? = null

    private fun stopScanning() {
        scanDutyRunnable?.let { mainHandler.removeCallbacks(it) }
        scanDutyRunnable = null
        scanCallback?.let { cb -> runCatching { adapter?.bluetoothLeScanner?.stopScan(cb) } }
        scanCallback = null
        scanning = false
    }

    private fun startScanning(mode: String, legacy: Boolean = false) {
        stopScanning()
        val scanner = runCatching { adapter?.bluetoothLeScanner }.getOrNull() ?: return
        // Issue #56: Use BALANCED scan for normal foreground (~65% less BLE radio energy than
        // 100% duty-cycle LOW_LATENCY), reserving LOW_LATENCY strictly for emergency SOS bursts.
        val scanMode = when (mode) {
            "emergency" -> ScanSettings.SCAN_MODE_LOW_LATENCY
            "foreground", "long_range" -> ScanSettings.SCAN_MODE_BALANCED
            else -> ScanSettings.SCAN_MODE_LOW_POWER
        }
        val meshFilter = ScanFilter.Builder()
            .setServiceUuid(ParcelUuid(SERVICE_UUID))
            .build()
        val bitchatFilter = ScanFilter.Builder()
            .setServiceUuid(ParcelUuid(BITCHAT_SERVICE_UUID))
            .build()
        val settingsBuilder = ScanSettings.Builder()
            .setScanMode(scanMode)
        if (mode != "emergency" && mode != "foreground") {
            settingsBuilder
                .setMatchMode(ScanSettings.MATCH_MODE_STICKY)
                .setNumOfMatches(ScanSettings.MATCH_NUM_ONE_ADVERTISEMENT)
        }
        val coded = !legacy && isCodedPhySupported() && (mode == "long_range" || mode == "emergency")
        if (coded) {
            settingsBuilder
                .setLegacy(false)
                .setPhy(ScanSettings.PHY_LE_ALL_SUPPORTED)
        }
        val callback = object : ScanCallback() {
            override fun onScanFailed(errorCode: Int) {
                if (scanCallback !== this) return
                scanning = false
                scanCallback = null
                if (coded) startScanning(mode, legacy = true)
            }

            override fun onScanResult(callbackType: Int, result: ScanResult) {
                if (scanCallback !== this || !hasBleRuntimePermissions()) return
                val device = result.device ?: return
                val addr = device.address ?: return
                if (deviceRssiMap.size >= 256 && !deviceRssiMap.containsKey(addr)) {
                    deviceRssiMap.keys.firstOrNull()?.let { deviceRssiMap.remove(it) }
                }
                if (clientGatts.containsKey(addr)) {
                    deviceRssiMap[addr] = result.rssi
                    return
                }
                if (clientGatts.size >= 8) return
                val phy = if (coded && result.primaryPhy == BluetoothDevice.PHY_LE_CODED) {
                    BluetoothDevice.PHY_LE_CODED_MASK
                } else BluetoothDevice.PHY_LE_1M_MASK
                val gatt = runCatching {
                    device.connectGatt(context, false, clientGattCallback, BluetoothDevice.TRANSPORT_LE, phy, mainHandler)
                }.getOrNull() ?: return
                deviceRssiMap[addr] = result.rssi
                clientGatts[addr] = gatt
                mainHandler.postDelayed({
                    if (clientGatts[addr] === gatt && !readyClients.contains(gatt)) dropClient(gatt)
                }, 30_000)
            }
        }
        scanCallback = callback
        scanning = true
        runCatching { scanner.startScan(listOf(meshFilter, bitchatFilter), settingsBuilder.build(), callback) }
            .onFailure { callback.onScanFailed(ScanCallback.SCAN_FAILED_INTERNAL_ERROR) }

        // Issue #56: True duty-cycled background BLE scanning (4s active scan / 26s radio sleep = 13% duty)
        // slashes idle BLE radio consumption ~3x vs continuous SCAN_MODE_LOW_POWER.
        if (scanning && (mode == "background" || mode == "low_power")) {
            val activeSession = session
            val pauseRunnable = Runnable {
                if (session != activeSession || radioMode != mode || scanCallback !== callback) return@Runnable
                runCatching { adapter?.bluetoothLeScanner?.stopScan(callback) }
                scanCallback = null
                scanning = false
                val resumeRunnable = Runnable {
                    if (session != activeSession || radioMode != mode) return@Runnable
                    startScanning(mode, legacy = legacy)
                }
                scanDutyRunnable = resumeRunnable
                mainHandler.postDelayed(resumeRunnable, 26_000L)
            }
            scanDutyRunnable = pauseRunnable
            mainHandler.postDelayed(pauseRunnable, 4_000L)
        }
    }

    // Android permits a single outstanding write/notification per connection.
    private val pendingWrites = mutableMapOf<Any, ArrayDeque<() -> Boolean>>()

    private fun enqueue(peer: Any, write: () -> Boolean): Boolean {
        val queue = pendingWrites.getOrPut(peer) { ArrayDeque() }
        if (queue.size >= 128) return false
        queue.addLast(write)
        if (queue.size > 1) return true
        if (runCatching(write).getOrDefault(false)) return true
        pendingWrites.remove(peer)
        return false
    }

    private fun advance(peer: Any) {
        val queue = pendingWrites[peer] ?: return
        queue.removeFirstOrNull()
        while (queue.isNotEmpty()) {
            if (runCatching(queue.first()).getOrDefault(false)) return
            queue.removeFirst()
        }
        pendingWrites.remove(peer)
    }

    @Suppress("DEPRECATION")
    private fun broadcastChunk(bytes: ByteArray): Boolean {
        if (bytes.size > 512) return false
        var accepted = false
        val server = gattServer
        if (server != null) {
            for (device in connectedCentrals) {
                val ch = listOfNotNull(txCharacteristic, bitchatCharacteristic)
                    .firstOrNull { (device to it.uuid) in subscriptions } ?: continue
                val sent = enqueue(device) {
                    if ((device to ch.uuid) !in subscriptions) false
                    else if (Build.VERSION.SDK_INT >= 33) {
                        server.notifyCharacteristicChanged(device, ch, false, bytes) == BluetoothStatusCodes.SUCCESS
                    } else {
                        ch.value = bytes
                        server.notifyCharacteristicChanged(device, ch, false)
                    }
                }
                accepted = accepted || sent
            }
        }
        for (gatt in readyClients) {
            val rx = gatt.getService(SERVICE_UUID)?.getCharacteristic(RX_CHAR_UUID)
                ?: gatt.getService(BITCHAT_SERVICE_UUID)?.getCharacteristic(BITCHAT_CHAR_UUID)
                ?: continue
            val sent = enqueue(gatt) {
                if (Build.VERSION.SDK_INT >= 33) {
                    gatt.writeCharacteristic(rx, bytes, BluetoothGattCharacteristic.WRITE_TYPE_NO_RESPONSE) ==
                        BluetoothStatusCodes.SUCCESS
                } else {
                    rx.writeType = BluetoothGattCharacteristic.WRITE_TYPE_NO_RESPONSE
                    rx.value = bytes
                    gatt.writeCharacteristic(rx)
                }
            }
            accepted = accepted || sent
        }
        return accepted
    }

    private fun emitInboundFrame(bytes: ByteArray, rssi: Int?, sourceTag: String = "ble-peer") {
        val generation = session
        val encoded = Base64.encodeToString(bytes, Base64.NO_WRAP)
        val payload = mapOf(
            "source_tag" to sourceTag,
            "frame_b64" to encoded,
            "frameBase64" to encoded,
            "rssi" to rssi
        )
        if (Looper.myLooper() === Looper.getMainLooper()) eventSink?.success(payload)
        else mainHandler.post { if (session == generation) eventSink?.success(payload) }
    }

    fun stopAll() {
        session++
        wifiGeneration++
        if (watchingAdapter) runCatching { context.unregisterReceiver(adapterReceiver) }
        watchingAdapter = false
        requestedMode = "off"
        radioMode = "off"
        wifiDirect.stop()
        stopScanning()
        stopAdvertising()
        for (g in clientGatts.values) {
            runCatching { g.disconnect() }
            runCatching { g.close() }
        }
        pendingWrites.clear()
        subscriptions.clear()
        readyClients.clear()
        codedClients.clear()
        clientGatts.clear()
        synchronized(cccdLock) { pendingCccdWrites.clear() }
        synchronized(serverServiceLock) { pendingServerServices.clear() }
        deviceRssiMap.clear()
        connectedCentrals.clear()
        try {
            gattServer?.close()
        } catch (_: Exception) {
        }
        gattServer = null
        txCharacteristic = null
        bitchatCharacteristic = null
    }

    private fun dropClient(gatt: BluetoothGatt) {
        val addr = gatt.device.address
        if (!clientGatts.remove(addr, gatt)) return
        pendingWrites.remove(gatt)
        readyClients.remove(gatt)
        codedClients.remove(gatt)
        synchronized(cccdLock) { pendingCccdWrites.remove(addr) }
        deviceRssiMap.remove(addr)
        runCatching { gatt.disconnect() }
        runCatching { gatt.close() }
    }

    private val clientGattCallback = object : BluetoothGattCallback() {
        override fun onPhyUpdate(gatt: BluetoothGatt, txPhy: Int, rxPhy: Int, status: Int) {
            if (clientGatts[gatt.device.address] !== gatt || status != BluetoothGatt.GATT_SUCCESS) return
            if (txPhy == BluetoothDevice.PHY_LE_CODED && rxPhy == BluetoothDevice.PHY_LE_CODED) {
                codedClients.add(gatt)
            } else {
                codedClients.remove(gatt)
            }
        }

        override fun onPhyRead(gatt: BluetoothGatt, txPhy: Int, rxPhy: Int, status: Int) {
            onPhyUpdate(gatt, txPhy, rxPhy, status)
        }

        override fun onConnectionStateChange(gatt: BluetoothGatt, status: Int, newState: Int) {
            if (clientGatts[gatt.device.address] !== gatt) return
            if (status != BluetoothGatt.GATT_SUCCESS || newState == BluetoothProfile.STATE_DISCONNECTED) {
                dropClient(gatt)
            } else if (newState == BluetoothProfile.STATE_CONNECTED) {
                if (radioMode in listOf("long_range", "emergency") && isCodedPhySupported()) {
                    runCatching {
                        gatt.setPreferredPhy(
                            BluetoothDevice.PHY_LE_CODED_MASK, BluetoothDevice.PHY_LE_CODED_MASK,
                            BluetoothDevice.PHY_OPTION_S8
                        )
                    }
                }
                if (!runCatching { gatt.requestMtu(512) || gatt.discoverServices() }.getOrDefault(false))
                    dropClient(gatt)
            }
        }

        override fun onMtuChanged(gatt: BluetoothGatt, mtu: Int, status: Int) {
            if (clientGatts[gatt.device.address] !== gatt || gatt in readyClients) return
            if (!runCatching { gatt.discoverServices() }.getOrDefault(false)) dropClient(gatt)
        }

        override fun onCharacteristicWrite(gatt: BluetoothGatt, ch: BluetoothGattCharacteristic, status: Int) {
            advance(gatt)
        }

        @Suppress("DEPRECATION")
        private fun writeNextCccd(gatt: BluetoothGatt) {
            val next = synchronized(cccdLock) {
                val queue = pendingCccdWrites[gatt.device.address] ?: return
                val item = queue.removeFirstOrNull()
                if (item == null) {
                    pendingCccdWrites.remove(gatt.device.address)
                }
                item
            }
            if (next == null) {
                readyClients.add(gatt)
                if (isCodedPhySupported()) runCatching { gatt.readPhy() }
                return
            }
            val started = runCatching {
                if (Build.VERSION.SDK_INT >= 33) {
                    gatt.writeDescriptor(next, BluetoothGattDescriptor.ENABLE_NOTIFICATION_VALUE) ==
                        BluetoothStatusCodes.SUCCESS
                } else {
                    next.value = BluetoothGattDescriptor.ENABLE_NOTIFICATION_VALUE
                    gatt.writeDescriptor(next)
                }
            }.getOrDefault(false)
            if (!started) dropClient(gatt)
        }

        override fun onServicesDiscovered(gatt: BluetoothGatt, status: Int) {
            if (clientGatts[gatt.device.address] !== gatt) return
            if (status != BluetoothGatt.GATT_SUCCESS) return dropClient(gatt)
            val notifyChars = listOfNotNull(
                gatt.getService(SERVICE_UUID)?.getCharacteristic(TX_CHAR_UUID),
                gatt.getService(BITCHAT_SERVICE_UUID)?.getCharacteristic(BITCHAT_CHAR_UUID)
            )
            val descriptors = ArrayDeque<BluetoothGattDescriptor>()
            for (ch in notifyChars) {
                if (!runCatching { gatt.setCharacteristicNotification(ch, true) }.getOrDefault(false)) continue
                ch.getDescriptor(CCCD_UUID)?.let { descriptors.addLast(it) }
            }
            if (descriptors.isEmpty()) return dropClient(gatt)
            synchronized(cccdLock) { pendingCccdWrites[gatt.device.address] = descriptors }
            writeNextCccd(gatt)
        }

        override fun onDescriptorWrite(
            gatt: BluetoothGatt,
            descriptor: BluetoothGattDescriptor,
            status: Int
        ) {
            if (clientGatts[gatt.device.address] !== gatt) return
            if (status == BluetoothGatt.GATT_SUCCESS) writeNextCccd(gatt) else dropClient(gatt)
        }

        @Deprecated("Deprecated in API 33")
        @Suppress("DEPRECATION")
        override fun onCharacteristicChanged(
            gatt: BluetoothGatt,
            characteristic: BluetoothGattCharacteristic
        ) {
            if (android.os.Build.VERSION.SDK_INT >= android.os.Build.VERSION_CODES.TIRAMISU) return
            val value = characteristic.value ?: return
            if (clientGatts[gatt.device.address] === gatt && value.isNotEmpty()) {
                emitInboundFrame(
                    value,
                    deviceRssiMap[gatt.device.address],
                    peerSourceTag(gatt.device.address)
                )
            }
        }

        override fun onCharacteristicChanged(
            gatt: BluetoothGatt,
            characteristic: BluetoothGattCharacteristic,
            value: ByteArray
        ) {
            if (clientGatts[gatt.device.address] === gatt && value.isNotEmpty()) {
                emitInboundFrame(
                    value,
                    deviceRssiMap[gatt.device.address],
                    peerSourceTag(gatt.device.address)
                )
            }
        }
    }

    private fun serverCallbacks(generation: Int) = object : BluetoothGattServerCallback() {
        override fun onNotificationSent(device: BluetoothDevice, status: Int) {
            mainHandler.post { if (session == generation) advance(device) }
        }

        override fun onServiceAdded(status: Int, service: BluetoothGattService?) {
            if (session != generation) return
            val server = gattServer ?: return
            runCatching { addNextPendingServerService(server) }
        }

        override fun onConnectionStateChange(device: BluetoothDevice, status: Int, newState: Int) {
            if (session != generation) return
            if (newState == BluetoothProfile.STATE_CONNECTED) {
                if (connectedCentrals.size < 16) {
                    connectedCentrals.add(device)
                } else {
                    gattServer?.cancelConnection(device)
                }
            } else if (newState == BluetoothProfile.STATE_DISCONNECTED) {
                connectedCentrals.remove(device)
                subscriptions.removeAll { it.first == device }
                mainHandler.post { if (session == generation) pendingWrites.remove(device) }
            }
        }

        override fun onCharacteristicReadRequest(
            device: BluetoothDevice,
            requestId: Int,
            offset: Int,
            characteristic: BluetoothGattCharacteristic
        ) {
            if (session != generation) return
            if (characteristic.uuid == BITCHAT_CHAR_UUID || characteristic.uuid == TX_CHAR_UUID) {
                gattServer?.sendResponse(device, requestId, BluetoothGatt.GATT_SUCCESS, 0, ByteArray(0))
            } else {
                gattServer?.sendResponse(device, requestId, BluetoothGatt.GATT_READ_NOT_PERMITTED, offset, null)
            }
        }

        override fun onDescriptorReadRequest(
            device: BluetoothDevice,
            requestId: Int,
            offset: Int,
            descriptor: BluetoothGattDescriptor
        ) {
            if (session != generation) return
            gattServer?.sendResponse(
                device,
                requestId,
                BluetoothGatt.GATT_SUCCESS,
                0,
                if ((device to descriptor.characteristic.uuid) in subscriptions)
                    BluetoothGattDescriptor.ENABLE_NOTIFICATION_VALUE
                else BluetoothGattDescriptor.DISABLE_NOTIFICATION_VALUE
            )
        }

        override fun onDescriptorWriteRequest(
            device: BluetoothDevice,
            requestId: Int,
            descriptor: BluetoothGattDescriptor,
            preparedWrite: Boolean,
            responseNeeded: Boolean,
            offset: Int,
            value: ByteArray?
        ) {
            if (session != generation) return
            if (descriptor.uuid != CCCD_UUID) {
                if (responseNeeded) {
                    gattServer?.sendResponse(device, requestId, BluetoothGatt.GATT_REQUEST_NOT_SUPPORTED, offset, null)
                }
                return
            }
            if (offset != 0 || preparedWrite || value == null || value.size != 2) {
                if (responseNeeded) {
                    gattServer?.sendResponse(device, requestId, BluetoothGatt.GATT_INVALID_OFFSET, offset, null)
                }
                return
            }
            val subscription = device to descriptor.characteristic.uuid
            when {
                value.contentEquals(BluetoothGattDescriptor.ENABLE_NOTIFICATION_VALUE) -> subscriptions.add(subscription)
                value.contentEquals(BluetoothGattDescriptor.DISABLE_NOTIFICATION_VALUE) -> subscriptions.remove(subscription)
                else -> {
                    if (responseNeeded) gattServer?.sendResponse(
                        device, requestId, BluetoothGatt.GATT_REQUEST_NOT_SUPPORTED, offset, null
                    )
                    return
                }
            }
            if (responseNeeded) {
                gattServer?.sendResponse(device, requestId, BluetoothGatt.GATT_SUCCESS, 0, null)
            }
        }

        override fun onCharacteristicWriteRequest(
            device: BluetoothDevice,
            requestId: Int,
            characteristic: BluetoothGattCharacteristic,
            preparedWrite: Boolean,
            responseNeeded: Boolean,
            offset: Int,
            value: ByteArray?
        ) {
            if (session != generation) return
            if (characteristic.uuid != RX_CHAR_UUID && characteristic.uuid != BITCHAT_CHAR_UUID) {
                if (responseNeeded) {
                    gattServer?.sendResponse(
                        device,
                        requestId,
                        BluetoothGatt.GATT_REQUEST_NOT_SUPPORTED,
                        offset,
                        null
                    )
                }
                return
            }
            if (offset != 0 || preparedWrite) {
                if (responseNeeded) {
                    gattServer?.sendResponse(
                        device,
                        requestId,
                        BluetoothGatt.GATT_INVALID_OFFSET,
                        offset,
                        null
                    )
                }
                return
            }
            if (value != null && value.isNotEmpty() && value.size <= 65536) {
                emitInboundFrame(
                    value,
                    deviceRssiMap[device.address],
                    peerSourceTag(device.address)
                )
            }
            if (responseNeeded) {
                gattServer?.sendResponse(device, requestId, BluetoothGatt.GATT_SUCCESS, 0, null)
            }
        }
    }
}
