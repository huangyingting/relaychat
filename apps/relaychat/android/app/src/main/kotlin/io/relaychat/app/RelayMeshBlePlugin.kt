package io.relaychat.app

import android.annotation.SuppressLint
import android.bluetooth.*
import android.bluetooth.le.*
import android.content.Context
import android.net.wifi.p2p.WifiP2pManager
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
 * Dual-role Android BLE Central + Peripheral GATT bridge for RelayMesh v1 & BitChat.
 * Bridges raw GATT write/notify chunks to Flutter -> WorkerIsolate -> Rust (`mesh_ingest_ble_frame`).
 */
@SuppressLint("MissingPermission")
class RelayMeshBlePlugin(private val context: Context) :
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
                if (inst.scanning || inst.advertising) {
                    if (inst.hasBleRuntimePermissions()) {
                        inst.applyPowerMode(profile)
                    }
                }
            }
        }

        fun registerWith(flutterEngine: FlutterEngine, context: Context): RelayMeshBlePlugin {
            val plugin = RelayMeshBlePlugin(context.applicationContext)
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
    private val cccdLock = Any()
    private val pendingCccdWrites = HashMap<String, ArrayDeque<BluetoothGattDescriptor>>()
    private val serverServiceLock = Any()
    private val pendingServerServices = ArrayDeque<BluetoothGattService>()
    private val deviceRssiMap = ConcurrentHashMap<String, Int>()
    private val sessionSalt = ByteArray(16).also { SecureRandom().nextBytes(it) }
    private var scanning = false
    private var advertising = false
    private var codedPhyActive = false
    private var extendedAdvCallback: AdvertisingSetCallback? = null
    private var wifiP2pManager: WifiP2pManager? = null
    private var wifiP2pChannel: WifiP2pManager.Channel? = null
    private var wifiDirectActive = false

    private fun isCodedPhySupported(): Boolean =
        Build.VERSION.SDK_INT >= Build.VERSION_CODES.O &&
            (adapter?.isLeCodedPhySupported == true)

    private fun hasWifiDirectRuntimePermission(): Boolean {
        val perm = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            android.Manifest.permission.NEARBY_WIFI_DEVICES
        } else {
            android.Manifest.permission.ACCESS_FINE_LOCATION
        }
        return context.checkSelfPermission(perm) ==
            android.content.pm.PackageManager.PERMISSION_GRANTED
    }

    private fun startWifiDirectDiscovery(): Boolean {
        if (!hasWifiDirectRuntimePermission()) {
            wifiDirectActive = false
            return false
        }
        val mgr = context.getSystemService(Context.WIFI_P2P_SERVICE) as? WifiP2pManager ?: return false
        wifiP2pManager = mgr
        val ch = wifiP2pChannel ?: mgr.initialize(context, Looper.getMainLooper(), null)
        wifiP2pChannel = ch ?: return false
        runCatching {
            mgr.discoverPeers(ch, object : WifiP2pManager.ActionListener {
                override fun onSuccess() {
                    wifiDirectActive = true
                }
                override fun onFailure(reason: Int) {
                    wifiDirectActive = false
                }
            })
        }
        wifiDirectActive = true
        return true
    }

    private fun stopWifiDirectDiscovery() {
        val mgr = wifiP2pManager
        val ch = wifiP2pChannel
        if (mgr != null && ch != null) {
            runCatching { mgr.stopPeerDiscovery(ch, null) }
        }
        wifiDirectActive = false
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
                    !bt.isEnabled -> "poweredOff"
                    else -> "poweredOn"
                }
                result.success(
                    mapOf(
                        "state" to state,
                        "advertising" to advertising,
                        "scanning" to scanning,
                        "coded_phy_supported" to isCodedPhySupported(),
                        "coded_phy_active" to codedPhyActive,
                        "wifi_direct_supported" to (context.getSystemService(Context.WIFI_P2P_SERVICE) != null),
                        "wifi_direct_active" to wifiDirectActive,
                        "connected_peers" to (connectedCentrals.size + clientGatts.size)
                    )
                )
            }
            "startWifiDirect" -> {
                result.success(startWifiDirectDiscovery())
            }
            "stopWifiDirect" -> {
                stopWifiDirectDiscovery()
                result.success(true)
            }
            "broadcastFrame" -> {
                val b64 = call.argument<String>("frame_b64")
                    ?: call.argument<String>("frameBase64")
                if (b64.isNullOrEmpty()) {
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
                broadcastChunk(bytes)
                result.success(true)
            }
            else -> result.notImplemented()
        }
    }

    private fun applyPowerMode(mode: String): String {
        val bt = adapter ?: return "unsupported"
        if (!bt.isEnabled) {
            stopAll()
            return "poweredOff"
        }
        if (mode == "off") {
            stopAll()
            return "poweredOn"
        }

        ensureGattServer()
        startAdvertising(mode)
        startScanning(mode)
        return "poweredOn"
    }

    private fun ensureGattServer() {
        if (gattServer != null) return
        val mgr = bluetoothManager ?: return
        val server = mgr.openGattServer(context, gattServerCallback) ?: return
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

    private fun startAdvertising(mode: String) {
        val advertiser = adapter?.bluetoothLeAdvertiser ?: return
        if (advertising) {
            advertiser.stopAdvertising(advertiseCallback)
            advertising = false
        }
        val advMode = when (mode) {
            "foreground" -> AdvertiseSettings.ADVERTISE_MODE_LOW_LATENCY
            "emergency", "long_range" -> AdvertiseSettings.ADVERTISE_MODE_BALANCED
            else -> AdvertiseSettings.ADVERTISE_MODE_LOW_POWER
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

        // Issue #17: Enable BLE 5.0 Coded PHY (Long Range, 200-400m outdoor single hop)
        // on Android 8+ when supported and requested by long_range/emergency modes.
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O &&
            isCodedPhySupported() &&
            (mode == "long_range" || mode == "emergency")
        ) {
            extendedAdvCallback?.let { cb ->
                runCatching { advertiser.stopAdvertisingSet(cb) }
            }
            val extParams = AdvertisingSetParameters.Builder()
                .setLegacyMode(false)
                .setConnectable(true)
                .setScannable(false)
                .setPrimaryPhy(BluetoothDevice.PHY_LE_CODED)
                .setSecondaryPhy(BluetoothDevice.PHY_LE_CODED)
                .setInterval(AdvertisingSetParameters.INTERVAL_MEDIUM)
                .setTxPowerLevel(AdvertisingSetParameters.TX_POWER_HIGH)
                .build()
            val cb = object : AdvertisingSetCallback() {}
            extendedAdvCallback = cb
            runCatching {
                advertiser.startAdvertisingSet(extParams, data, null, null, null, cb)
                codedPhyActive = true
            }.onFailure {
                codedPhyActive = false
            }
        } else {
            codedPhyActive = false
        }

        val settings = AdvertiseSettings.Builder()
            .setAdvertiseMode(advMode)
            .setConnectable(true)
            .build()
        advertiser.startAdvertising(settings, data, scanResponse, advertiseCallback)
        advertising = true
    }

    private fun startScanning(mode: String) {
        val scanner = adapter?.bluetoothLeScanner ?: return
        if (scanning) {
            scanner.stopScan(scanCallback)
            scanning = false
        }
        val scanMode = when (mode) {
            "foreground" -> ScanSettings.SCAN_MODE_LOW_LATENCY
            "emergency", "long_range" -> ScanSettings.SCAN_MODE_BALANCED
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
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O && isCodedPhySupported()) {
            settingsBuilder
                .setLegacy(false)
                .setPhy(ScanSettings.PHY_LE_ALL_SUPPORTED)
        }
        scanner.startScan(listOf(meshFilter, bitchatFilter), settingsBuilder.build(), scanCallback)
        scanning = true
    }

    @Suppress("DEPRECATION")
    private fun broadcastChunk(bytes: ByteArray) {
        val server = gattServer
        if (server != null) {
            for (ch in listOfNotNull(txCharacteristic, bitchatCharacteristic)) {
                for (device in connectedCentrals) {
                    if (android.os.Build.VERSION.SDK_INT >= android.os.Build.VERSION_CODES.TIRAMISU) {
                        server.notifyCharacteristicChanged(device, ch, false, bytes)
                    } else {
                        ch.value = bytes
                        server.notifyCharacteristicChanged(device, ch, false)
                    }
                }
            }
        }
        for (gatt in clientGatts.values) {
            val rx = gatt.getService(SERVICE_UUID)?.getCharacteristic(RX_CHAR_UUID)
                ?: gatt.getService(BITCHAT_SERVICE_UUID)?.getCharacteristic(BITCHAT_CHAR_UUID)
                ?: continue
            if (android.os.Build.VERSION.SDK_INT >= android.os.Build.VERSION_CODES.TIRAMISU) {
                gatt.writeCharacteristic(
                    rx,
                    bytes,
                    BluetoothGattCharacteristic.WRITE_TYPE_NO_RESPONSE
                )
            } else {
                rx.writeType = BluetoothGattCharacteristic.WRITE_TYPE_NO_RESPONSE
                rx.value = bytes
                gatt.writeCharacteristic(rx)
            }
        }
    }

    private fun emitInboundFrame(bytes: ByteArray, rssi: Int?, sourceTag: String = "ble-peer") {
        val encoded = Base64.encodeToString(bytes, Base64.NO_WRAP)
        val payload = mapOf(
            "source_tag" to sourceTag,
            "frame_b64" to encoded,
            "frameBase64" to encoded,
            "rssi" to rssi
        )
        mainHandler.post { eventSink?.success(payload) }
    }

    fun stopAll() {
        if (scanning) {
            try {
                adapter?.bluetoothLeScanner?.stopScan(scanCallback)
            } catch (_: Exception) {
            }
            scanning = false
        }
        if (advertising) {
            try {
                adapter?.bluetoothLeAdvertiser?.stopAdvertising(advertiseCallback)
            } catch (_: Exception) {
            }
            advertising = false
        }
        for (g in clientGatts.values) {
            try {
                g.disconnect()
                g.close()
            } catch (_: Exception) {
            }
        }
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

    private val advertiseCallback = object : AdvertiseCallback() {
        override fun onStartFailure(errorCode: Int) {
            advertising = false
        }
    }

    private val scanCallback = object : ScanCallback() {
        override fun onScanFailed(errorCode: Int) {
            scanning = false
        }

        override fun onScanResult(callbackType: Int, result: ScanResult) {
            val device = result.device ?: return
            val addr = device.address ?: return
            deviceRssiMap[addr] = result.rssi
            if (!clientGatts.containsKey(addr) && clientGatts.size < 8) {
                val gatt = device.connectGatt(context, false, clientGattCallback, BluetoothDevice.TRANSPORT_LE)
                if (gatt != null) {
                    clientGatts[addr] = gatt
                }
            }
        }
    }

    private val clientGattCallback = object : BluetoothGattCallback() {
        override fun onConnectionStateChange(gatt: BluetoothGatt, status: Int, newState: Int) {
            if (newState == BluetoothProfile.STATE_CONNECTED) {
                if (!gatt.requestMtu(512)) {
                    gatt.discoverServices()
                }
            } else if (newState == BluetoothProfile.STATE_DISCONNECTED) {
                clientGatts.remove(gatt.device.address)
                synchronized(cccdLock) { pendingCccdWrites.remove(gatt.device.address) }
                deviceRssiMap.remove(gatt.device.address)
                gatt.close()
            }
        }

        override fun onMtuChanged(gatt: BluetoothGatt, mtu: Int, status: Int) {
            if (!gatt.discoverServices()) {
                clientGatts.remove(gatt.device.address)
                synchronized(cccdLock) { pendingCccdWrites.remove(gatt.device.address) }
                gatt.disconnect()
                gatt.close()
            }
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
            } ?: return
            if (android.os.Build.VERSION.SDK_INT >= android.os.Build.VERSION_CODES.TIRAMISU) {
                gatt.writeDescriptor(next, BluetoothGattDescriptor.ENABLE_NOTIFICATION_VALUE)
            } else {
                next.value = BluetoothGattDescriptor.ENABLE_NOTIFICATION_VALUE
                gatt.writeDescriptor(next)
            }
        }

        override fun onServicesDiscovered(gatt: BluetoothGatt, status: Int) {
            if (status != BluetoothGatt.GATT_SUCCESS) {
                clientGatts.remove(gatt.device.address)
                synchronized(cccdLock) { pendingCccdWrites.remove(gatt.device.address) }
                gatt.disconnect()
                gatt.close()
                return
            }
            val notifyChars = listOfNotNull(
                gatt.getService(SERVICE_UUID)?.getCharacteristic(TX_CHAR_UUID),
                gatt.getService(BITCHAT_SERVICE_UUID)?.getCharacteristic(BITCHAT_CHAR_UUID)
            )
            if (notifyChars.isEmpty()) {
                clientGatts.remove(gatt.device.address)
                gatt.disconnect()
                gatt.close()
                return
            }
            val descriptors = ArrayDeque<BluetoothGattDescriptor>()
            for (ch in notifyChars) {
                gatt.setCharacteristicNotification(ch, true)
                ch.getDescriptor(CCCD_UUID)?.let { descriptors.addLast(it) }
            }
            if (descriptors.isNotEmpty()) {
                synchronized(cccdLock) { pendingCccdWrites[gatt.device.address] = descriptors }
                writeNextCccd(gatt)
            }
        }

        override fun onDescriptorWrite(
            gatt: BluetoothGatt,
            descriptor: BluetoothGattDescriptor,
            status: Int
        ) {
            writeNextCccd(gatt)
        }

        @Deprecated("Deprecated in API 33")
        @Suppress("DEPRECATION")
        override fun onCharacteristicChanged(
            gatt: BluetoothGatt,
            characteristic: BluetoothGattCharacteristic
        ) {
            if (android.os.Build.VERSION.SDK_INT >= android.os.Build.VERSION_CODES.TIRAMISU) return
            val value = characteristic.value ?: return
            if (value.isNotEmpty()) {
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
            if (value.isNotEmpty()) {
                emitInboundFrame(
                    value,
                    deviceRssiMap[gatt.device.address],
                    peerSourceTag(gatt.device.address)
                )
            }
        }
    }

    private val gattServerCallback = object : BluetoothGattServerCallback() {
        override fun onServiceAdded(status: Int, service: BluetoothGattService?) {
            val server = gattServer ?: return
            addNextPendingServerService(server)
        }

        override fun onConnectionStateChange(device: BluetoothDevice, status: Int, newState: Int) {
            if (newState == BluetoothProfile.STATE_CONNECTED) {
                if (connectedCentrals.size < 16) {
                    connectedCentrals.add(device)
                } else {
                    gattServer?.cancelConnection(device)
                }
            } else if (newState == BluetoothProfile.STATE_DISCONNECTED) {
                connectedCentrals.remove(device)
            }
        }

        override fun onCharacteristicReadRequest(
            device: BluetoothDevice,
            requestId: Int,
            offset: Int,
            characteristic: BluetoothGattCharacteristic
        ) {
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
            gattServer?.sendResponse(
                device,
                requestId,
                BluetoothGatt.GATT_SUCCESS,
                0,
                BluetoothGattDescriptor.ENABLE_NOTIFICATION_VALUE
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
