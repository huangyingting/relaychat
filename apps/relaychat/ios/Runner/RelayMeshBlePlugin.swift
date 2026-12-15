import CoreBluetooth
import CryptoKit
import Flutter
import Foundation
import Security

/// Dual-role CoreBluetooth Central + Peripheral bridge for RelayMesh v1 & BitChat on iOS.
/// Supports CoreBluetooth State Restoration (`bluetooth-central`, `bluetooth-peripheral`)
/// and streams raw GATT chunks across `io.relaychat.mesh/ble_frames` into the Rust engine.
final class RelayMeshBlePlugin: NSObject,
    FlutterStreamHandler,
    CBCentralManagerDelegate,
    CBPeripheralDelegate,
    CBPeripheralManagerDelegate
{
    static let serviceUUID = CBUUID(string: "6E400001-B5A3-F393-E0A9-E50E24DCCA9E")
    static let rxCharUUID = CBUUID(string: "6E400002-B5A3-F393-E0A9-E50E24DCCA9E")
    static let txCharUUID = CBUUID(string: "6E400003-B5A3-F393-E0A9-E50E24DCCA9E")
    static let bitchatServiceUUID = CBUUID(string: "F47B5E2D-4A9E-4C5A-9B3F-8E1D2C3A4B5C")
    static let bitchatCharUUID = CBUUID(string: "A1B2C3D4-E5F6-4A5B-8C9D-0E1F2A3B4C5D")

    private var eventSink: FlutterEventSink?
    private var centralManager: CBCentralManager?
    private var peripheralManager: CBPeripheralManager?
    private var txCharacteristic: CBMutableCharacteristic?
    private var bitchatCharacteristic: CBMutableCharacteristic?
    private var discoveredPeripherals: [UUID: CBPeripheral] = [:]
    private var rxCharacteristics: [UUID: CBCharacteristic] = [:]
    private var lastRssi: [UUID: NSNumber] = [:]
    private var lastRssiTime: [UUID: TimeInterval] = [:]
    private var scanDutyTimer: DispatchSourceTimer?
    private var isDutyScanning: Bool = false
    private var desiredMode: String = "off"
    private let sessionSalt: Data = {
        var bytes = [UInt8](repeating: 0, count: 16)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        return Data(bytes)
    }()

    static func register(with messenger: FlutterBinaryMessenger) -> RelayMeshBlePlugin {
        let instance = RelayMeshBlePlugin()
        let methodChannel = FlutterMethodChannel(
            name: "io.relaychat.mesh/ble",
            binaryMessenger: messenger
        )
        methodChannel.setMethodCallHandler(instance.handle)

        let eventChannel = FlutterEventChannel(
            name: "io.relaychat.mesh/ble_frames",
            binaryMessenger: messenger
        )
        eventChannel.setStreamHandler(instance)
        return instance
    }

    func onListen(withArguments arguments: Any?, eventSink events: @escaping FlutterEventSink) -> FlutterError? {
        self.eventSink = events
        return nil
    }

    func onCancel(withArguments arguments: Any?) -> FlutterError? {
        self.eventSink = nil
        return nil
    }

    private func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
        switch call.method {
        case "startMesh", "setMode":
            let args = call.arguments as? [String: Any]
            let mode = (args?["mode"] as? String) ?? "foreground"
            result(applyMode(mode))
        case "stopMesh":
            stopAll()
            result("off")
        case "getStatus":
            let connectedCount = discoveredPeripherals.values.filter { $0.state == .connected }.count
            let isScanningNow = (desiredMode == "background" || desiredMode == "low_power")
                ? isDutyScanning
                : (desiredMode != "off" && centralManager?.state == .poweredOn)
            result([
                "state": mapState(centralManager?.state ?? .unknown),
                "advertising": peripheralManager?.isAdvertising ?? false,
                "scanning": isScanningNow,
                "connected_peers": connectedCount,
            ])
        case "broadcastFrame":
            let args = call.arguments as? [String: Any]
            let b64 = (args?["frame_b64"] as? String) ?? (args?["frameBase64"] as? String)
            guard let encoded = b64,
                  let data = Data(base64Encoded: encoded, options: .ignoreUnknownCharacters),
                  !data.isEmpty,
                  data.count <= 65536
            else {
                result(FlutterError(code: "invalid_argument", message: "valid frame_b64 required", details: nil))
                return
            }
            broadcastFrame(data)
            result(true)
        default:
            result(FlutterMethodNotImplemented)
        }
    }

    private func applyMode(_ mode: String) -> String {
        desiredMode = mode
        if centralManager == nil {
            centralManager = CBCentralManager(
                delegate: self,
                queue: .main,
                options: [CBCentralManagerOptionRestoreIdentifierKey: "io.relaychat.mesh.central"]
            )
        }
        if peripheralManager == nil {
            peripheralManager = CBPeripheralManager(
                delegate: self,
                queue: .main,
                options: [CBPeripheralManagerOptionRestoreIdentifierKey: "io.relaychat.mesh.peripheral"]
            )
        }
        if mode == "off" {
            stopRadio()
        } else {
            syncRadioIfPoweredOn()
        }
        return mapState(centralManager?.state ?? .unknown)
    }

    private func cancelScanDutyTimer() {
        scanDutyTimer?.cancel()
        scanDutyTimer = nil
        isDutyScanning = false
    }

    private func scheduleDutyPhase(scanning: Bool, delaySeconds: Int) {
        cancelScanDutyTimer()
        isDutyScanning = scanning
        let timer = DispatchSource.makeTimerSource(queue: .main)
        // 2-second leeway lets iOS coalesce wakeups with neighboring system timers.
        timer.schedule(deadline: .now() + .seconds(delaySeconds), leeway: .seconds(2))
        timer.setEventHandler { [weak self] in
            guard let self = self else { return }
            guard self.desiredMode == "background" || self.desiredMode == "low_power",
                  self.centralManager?.state == .poweredOn
            else {
                self.cancelScanDutyTimer()
                return
            }
            if scanning {
                self.centralManager?.stopScan()
                self.scheduleDutyPhase(scanning: false, delaySeconds: 26)
            } else {
                self.centralManager?.scanForPeripherals(
                    withServices: [Self.serviceUUID, Self.bitchatServiceUUID],
                    options: [CBCentralManagerScanOptionAllowDuplicatesKey: false]
                )
                self.scheduleDutyPhase(scanning: true, delaySeconds: 4)
            }
        }
        scanDutyTimer = timer
        timer.resume()
    }

    private func syncRadioIfPoweredOn() {
        guard desiredMode != "off" else { return }
        cancelScanDutyTimer()
        if centralManager?.state == .poweredOn {
            // Only allow duplicate BLE scan callbacks in emergency SOS mode;
            // hardware deduplication avoids continuous main-thread wakeups on iOS.
            let allowDuplicates = desiredMode == "emergency"
            centralManager?.scanForPeripherals(
                withServices: [Self.serviceUUID, Self.bitchatServiceUUID],
                options: [CBCentralManagerScanOptionAllowDuplicatesKey: allowDuplicates]
            )
            // True 4s scan / 26s sleep (13% duty cycle) in background/low_power modes.
            if desiredMode == "background" || desiredMode == "low_power" {
                scheduleDutyPhase(scanning: true, delaySeconds: 4)
            }
        }
        if peripheralManager?.state == .poweredOn {
            if txCharacteristic == nil {
                let rx = CBMutableCharacteristic(
                    type: Self.rxCharUUID,
                    properties: [.write, .writeWithoutResponse],
                    value: nil,
                    permissions: [.writeable]
                )
                let tx = CBMutableCharacteristic(
                    type: Self.txCharUUID,
                    properties: [.notify],
                    value: nil,
                    permissions: [.readable]
                )
                let svc = CBMutableService(type: Self.serviceUUID, primary: true)
                svc.characteristics = [rx, tx]
                txCharacteristic = tx
                peripheralManager?.add(svc)

                let bcChar = CBMutableCharacteristic(
                    type: Self.bitchatCharUUID,
                    properties: [.read, .write, .writeWithoutResponse, .notify],
                    value: nil,
                    permissions: [.readable, .writeable]
                )
                let bcSvc = CBMutableService(type: Self.bitchatServiceUUID, primary: true)
                bcSvc.characteristics = [bcChar]
                bitchatCharacteristic = bcChar
                peripheralManager?.add(bcSvc)
            }
            if !(peripheralManager?.isAdvertising ?? false) {
                peripheralManager?.startAdvertising([
                    CBAdvertisementDataServiceUUIDsKey: [Self.serviceUUID, Self.bitchatServiceUUID]
                ])
            }
        }
    }

    func stopAll() {
        desiredMode = "off"
        stopRadio()
    }

    private func stopRadio() {
        cancelScanDutyTimer()
        centralManager?.stopScan()
        for p in discoveredPeripherals.values {
            centralManager?.cancelPeripheralConnection(p)
        }
        discoveredPeripherals.removeAll()
        rxCharacteristics.removeAll()
        lastRssi.removeAll()
        lastRssiTime.removeAll()
        peripheralManager?.stopAdvertising()
    }

    private func broadcastFrame(_ data: Data) {
        if let tx = txCharacteristic {
            _ = peripheralManager?.updateValue(data, for: tx, onSubscribedCentrals: nil)
        }
        if let bc = bitchatCharacteristic {
            _ = peripheralManager?.updateValue(data, for: bc, onSubscribedCentrals: nil)
        }
        for (id, peripheral) in discoveredPeripherals {
            if let rx = rxCharacteristics[id], peripheral.state == .connected {
                peripheral.writeValue(data, for: rx, type: .withoutResponse)
            }
        }
    }

    private func emitInbound(_ data: Data, rssi: NSNumber?, sourceTag: String = "ble-peer") {
        let encoded = data.base64EncodedString()
        var payload: [String: Any] = [
            "source_tag": sourceTag,
            "frame_b64": encoded,
            "frameBase64": encoded,
        ]
        if let rssi = rssi {
            payload["rssi"] = rssi.intValue
        }
        eventSink?(payload)
    }

    private func mapState(_ state: CBManagerState) -> String {
        switch state {
        case .poweredOn: return "poweredOn"
        case .poweredOff: return "poweredOff"
        case .unauthorized: return "unauthorized"
        case .unsupported: return "unsupported"
        case .resetting: return "resetting"
        default: return "unknown"
        }
    }

    // MARK: - CBCentralManagerDelegate

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        if central.state == .poweredOn {
            syncRadioIfPoweredOn()
        } else {
            discoveredPeripherals.removeAll()
            rxCharacteristics.removeAll()
            lastRssi.removeAll()
        }
    }

    func centralManager(_ central: CBCentralManager, willRestoreState dict: [String: Any]) {
        if let peripherals = dict[CBCentralManagerRestoredStatePeripheralsKey] as? [CBPeripheral] {
            for p in peripherals.prefix(8) {
                p.delegate = self
                discoveredPeripherals[p.identifier] = p
                if p.state == .connected {
                    p.discoverServices([Self.serviceUUID, Self.bitchatServiceUUID])
                }
            }
        }
    }

    private func peerSourceTag(_ uuid: UUID) -> String {
        var input = Data(sessionSalt)
        input.append(contentsOf: uuid.uuidString.utf8)
        let digest = SHA256.hash(data: input)
        let prefixHex = digest.prefix(4).map { String(format: "%02x", $0) }.joined()
        return "ble-\(prefixHex)"
    }

    func centralManager(
        _ central: CBCentralManager,
        didDiscover peripheral: CBPeripheral,
        advertisementData: [String: Any],
        rssi RSSI: NSNumber
    ) {
        let now = ProcessInfo.processInfo.systemUptime
        if lastRssi.count >= 256, lastRssi[peripheral.identifier] == nil,
           let oldestKey = lastRssiTime.min(by: { $0.value < $1.value })?.key {
            lastRssi.removeValue(forKey: oldestKey)
            lastRssiTime.removeValue(forKey: oldestKey)
        }
        if (now - (lastRssiTime[peripheral.identifier] ?? 0)) >= 1.5 {
            lastRssi[peripheral.identifier] = RSSI
            lastRssiTime[peripheral.identifier] = now
        }
        if discoveredPeripherals[peripheral.identifier] == nil, discoveredPeripherals.count < 8 {
            peripheral.delegate = self
            discoveredPeripherals[peripheral.identifier] = peripheral
            central.connect(peripheral, options: nil)
        }
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        peripheral.discoverServices([Self.serviceUUID, Self.bitchatServiceUUID])
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        rxCharacteristics.removeValue(forKey: peripheral.identifier)
        lastRssi.removeValue(forKey: peripheral.identifier)
        discoveredPeripherals.removeValue(forKey: peripheral.identifier)
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        rxCharacteristics.removeValue(forKey: peripheral.identifier)
        lastRssi.removeValue(forKey: peripheral.identifier)
        discoveredPeripherals.removeValue(forKey: peripheral.identifier)
    }

    // MARK: - CBPeripheralDelegate

    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        guard let services = peripheral.services else { return }
        for svc in services {
            if svc.uuid == Self.serviceUUID {
                peripheral.discoverCharacteristics([Self.rxCharUUID, Self.txCharUUID], for: svc)
            } else if svc.uuid == Self.bitchatServiceUUID {
                peripheral.discoverCharacteristics([Self.bitchatCharUUID], for: svc)
            }
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        guard let chars = service.characteristics else { return }
        for ch in chars {
            if ch.uuid == Self.rxCharUUID ||
                (ch.uuid == Self.bitchatCharUUID && rxCharacteristics[peripheral.identifier] == nil)
            {
                rxCharacteristics[peripheral.identifier] = ch
            }
            if ch.uuid == Self.txCharUUID || ch.uuid == Self.bitchatCharUUID {
                peripheral.setNotifyValue(true, for: ch)
            }
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        if let value = characteristic.value, !value.isEmpty, value.count <= 65536 {
            emitInbound(
                value,
                rssi: lastRssi[peripheral.identifier],
                sourceTag: peerSourceTag(peripheral.identifier)
            )
        }
    }

    // MARK: - CBPeripheralManagerDelegate

    func peripheralManagerDidUpdateState(_ peripheral: CBPeripheralManager) {
        if peripheral.state == .poweredOn {
            syncRadioIfPoweredOn()
        } else if peripheral.state == .resetting {
            txCharacteristic = nil
            bitchatCharacteristic = nil
        }
    }

    func peripheralManager(_ peripheral: CBPeripheralManager, willRestoreState dict: [String: Any]) {
        if let services = dict[CBPeripheralManagerRestoredStateServicesKey] as? [CBMutableService] {
            for svc in services {
                for ch in svc.characteristics ?? [] {
                    if let mutableChar = ch as? CBMutableCharacteristic {
                        if mutableChar.uuid == Self.txCharUUID {
                            txCharacteristic = mutableChar
                        } else if mutableChar.uuid == Self.bitchatCharUUID {
                            bitchatCharacteristic = mutableChar
                        }
                    }
                }
            }
        }
    }

    func peripheralManager(_ peripheral: CBPeripheralManager, didReceiveRead request: CBATTRequest) {
        if request.characteristic.uuid == Self.bitchatCharUUID || request.characteristic.uuid == Self.txCharUUID {
            request.value = Data()
            peripheral.respond(to: request, withResult: .success)
        } else {
            peripheral.respond(to: request, withResult: .readNotPermitted)
        }
    }

    func peripheralManager(_ peripheral: CBPeripheralManager, didReceiveWrite requests: [CBATTRequest]) {
        for req in requests {
            guard req.characteristic.uuid == Self.rxCharUUID || req.characteristic.uuid == Self.bitchatCharUUID else {
                peripheral.respond(to: req, withResult: .requestNotSupported)
                continue
            }
            guard req.offset == 0 else {
                peripheral.respond(to: req, withResult: .invalidOffset)
                continue
            }
            if let value = req.value, !value.isEmpty, value.count <= 65536 {
                emitInbound(
                    value,
                    rssi: nil,
                    sourceTag: peerSourceTag(req.central.identifier)
                )
            }
            peripheral.respond(to: req, withResult: .success)
        }
    }
}
