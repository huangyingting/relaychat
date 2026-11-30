package io.relaychat.app

import android.annotation.SuppressLint
import android.bluetooth.*
import android.bluetooth.le.*
import android.content.Context
import android.os.Handler
import android.os.Looper
import android.os.ParcelUuid
import android.util.Base64
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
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

        fun registerWith(flutterEngine: FlutterEngine, context: Context): RelayMeshBlePlugin {
            val plugin = RelayMeshBlePlugin(context.applicationContext)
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
    private val connectedCentrals = ConcurrentHashMap.newKeySet<BluetoothDevice>()
    private val clientGatts = ConcurrentHashMap<String, BluetoothGatt>()
    private var scanning = false
    private var advertising = false

    override fun onListen(arguments: Any?, events: EventChannel.EventSink?) {
        eventSink = events
    }

    override fun onCancel(arguments: Any?) {
        eventSink = null
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "setMode" -> {
                val mode = call.argument<String>("mode") ?: "off"
                val btState = applyPowerMode(mode)
                result.success(btState)
            }
            "broadcastFrame" -> {
                val b64 = call.argument<String>("frameBase64")
                if (b64.isNullOrEmpty()) {
                    result.error("invalid_argument", "frameBase64 required", null)
                    return
                }
                val bytes = Base64.decode(b64, Base64.NO_WRAP)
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
        service.addCharacteristic(rx)
        service.addCharacteristic(tx)
        server.addService(service)
        txCharacteristic = tx
        gattServer = server
    }

    private fun startAdvertising(mode: String) {
        val advertiser = adapter?.bluetoothLeAdvertiser ?: return
        if (advertising) {
            advertiser.stopAdvertising(advertiseCallback)
            advertising = false
        }
        val advMode = when (mode) {
            "foreground" -> AdvertiseSettings.ADVERTISE_MODE_LOW_LATENCY
            "emergency" -> AdvertiseSettings.ADVERTISE_MODE_BALANCED
            else -> AdvertiseSettings.ADVERTISE_MODE_LOW_POWER
        }
        val settings = AdvertiseSettings.Builder()
            .setAdvertiseMode(advMode)
            .setConnectable(true)
            .build()
        val data = AdvertiseData.Builder()
            .setIncludeDeviceName(false)
            .addServiceUuid(ParcelUuid(SERVICE_UUID))
            .build()
        advertiser.startAdvertising(settings, data, advertiseCallback)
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
            "emergency" -> ScanSettings.SCAN_MODE_BALANCED
            else -> ScanSettings.SCAN_MODE_LOW_POWER
        }
        val filter = ScanFilter.Builder()
            .setServiceUuid(ParcelUuid(SERVICE_UUID))
            .build()
        val settings = ScanSettings.Builder()
            .setScanMode(scanMode)
            .build()
        scanner.startScan(listOf(filter), settings, scanCallback)
        scanning = true
    }

    private fun broadcastChunk(bytes: ByteArray) {
        val server = gattServer
        val tx = txCharacteristic
        if (server != null && tx != null) {
            tx.value = bytes
            for (device in connectedCentrals) {
                server.notifyCharacteristicChanged(device, tx, false)
            }
        }
        for (gatt in clientGatts.values) {
            val rx = gatt.getService(SERVICE_UUID)?.getCharacteristic(RX_CHAR_UUID) ?: continue
            rx.writeType = BluetoothGattCharacteristic.WRITE_TYPE_NO_RESPONSE
            rx.value = bytes
            gatt.writeCharacteristic(rx)
        }
    }

    private fun emitInboundFrame(bytes: ByteArray, rssi: Int?) {
        val payload = mapOf(
            "frameBase64" to Base64.encodeToString(bytes, Base64.NO_WRAP),
            "rssi" to rssi
        )
        mainHandler.post { eventSink?.success(payload) }
    }

    fun stopAll() {
        if (scanning) {
            adapter?.bluetoothLeScanner?.stopScan(scanCallback)
            scanning = false
        }
        if (advertising) {
            adapter?.bluetoothLeAdvertiser?.stopAdvertising(advertiseCallback)
            advertising = false
        }
        for (g in clientGatts.values) {
            g.close()
        }
        clientGatts.clear()
        connectedCentrals.clear()
        gattServer?.close()
        gattServer = null
    }

    private val advertiseCallback = object : AdvertiseCallback() {}

    private val scanCallback = object : ScanCallback() {
        override fun onScanResult(callbackType: Int, result: ScanResult) {
            val device = result.device ?: return
            val addr = device.address ?: return
            if (!clientGatts.containsKey(addr)) {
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
                gatt.requestMtu(512)
            } else if (newState == BluetoothProfile.STATE_DISCONNECTED) {
                clientGatts.remove(gatt.device.address)
                gatt.close()
            }
        }

        override fun onMtuChanged(gatt: BluetoothGatt, mtu: Int, status: Int) {
            gatt.discoverServices()
        }

        override fun onServicesDiscovered(gatt: BluetoothGatt, status: Int) {
            val tx = gatt.getService(SERVICE_UUID)?.getCharacteristic(TX_CHAR_UUID) ?: return
            gatt.setCharacteristicNotification(tx, true)
        }

        override fun onCharacteristicChanged(
            gatt: BluetoothGatt,
            characteristic: BluetoothGattCharacteristic
        ) {
            val value = characteristic.value ?: return
            emitInboundFrame(value, null)
        }
    }

    private val gattServerCallback = object : BluetoothGattServerCallback() {
        override fun onConnectionStateChange(device: BluetoothDevice, status: Int, newState: Int) {
            if (newState == BluetoothProfile.STATE_CONNECTED) {
                connectedCentrals.add(device)
            } else if (newState == BluetoothProfile.STATE_DISCONNECTED) {
                connectedCentrals.remove(device)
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
            if (value != null && value.isNotEmpty()) {
                emitInboundFrame(value, null)
            }
            if (responseNeeded) {
                gattServer?.sendResponse(device, requestId, BluetoothGatt.GATT_SUCCESS, 0, null)
            }
        }
    }
}
