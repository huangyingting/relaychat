import AVFoundation
import CallKit
import Flutter
import LocalAuthentication
import Security
import UIKit
import UniformTypeIdentifiers

private final class ScannerPreviewViewController: UIViewController {
    var previewLayer: AVCaptureVideoPreviewLayer?
    var onDismissedBySystem: (() -> Void)?

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        previewLayer?.frame = view.bounds
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        if isBeingDismissed {
            onDismissedBySystem?()
        }
    }
}

/// Native iOS host bridge for:
/// - `io.relaychat.media/host` (`pickFile`, `recordVoicePcm`, `playAudio`)
/// - `io.relaychat.media/scanner` (`scanQrCode`)
/// - `io.relaychat.security/biometrics` (`unlockPin`, `savePin`)
/// - `io.relaychat.rtc/callkit` (`reportIncomingCall`, `dismissIncomingCall`)
final class RelayChatHostPlugin: NSObject,
    FlutterStreamHandler,
    UIDocumentPickerDelegate,
    AVCaptureMetadataOutputObjectsDelegate,
    CXProviderDelegate
{
    private weak var rootController: UIViewController?
    private var audioPlayer: AVAudioPlayer?
    private var audioRecorder: AVAudioRecorder?
    private var pendingPickResult: FlutterResult?
    private var pendingScanResult: FlutterResult?
    private var scannerController: UIViewController?
    private var captureSession: AVCaptureSession?
    private var callEventSink: FlutterEventSink?
    private(set) var screenPrivacyEnabled: Bool = true

    private lazy var callProvider: CXProvider = {
        let config = CXProviderConfiguration(localizedName: "RelayChat")
        config.supportsVideo = true
        config.maximumCallsPerCallGroup = 1
        config.supportedHandleTypes = [.generic]
        let provider = CXProvider(configuration: config)
        provider.setDelegate(self, queue: .main)
        return provider
    }()
    private let callController = CXCallController()
    private var activeCallUUID: UUID?
    private var activeCallId: String?

    init(rootController: UIViewController?) {
        self.rootController = rootController
        super.init()
    }

    static func register(with messenger: FlutterBinaryMessenger, rootController: UIViewController?) -> RelayChatHostPlugin {
        let instance = RelayChatHostPlugin(rootController: rootController)
        FlutterMethodChannel(name: "io.relaychat.media/host", binaryMessenger: messenger)
            .setMethodCallHandler(instance.handleMedia)
        FlutterMethodChannel(name: "io.relaychat.media/scanner", binaryMessenger: messenger)
            .setMethodCallHandler(instance.handleScanner)
        FlutterMethodChannel(name: "io.relaychat.security/biometrics", binaryMessenger: messenger)
            .setMethodCallHandler(instance.handleBiometrics)
        FlutterMethodChannel(name: "io.relaychat.rtc/callkit", binaryMessenger: messenger)
            .setMethodCallHandler(instance.handleCallKit)
        FlutterEventChannel(name: "io.relaychat.rtc/callkit_events", binaryMessenger: messenger)
            .setStreamHandler(instance)
        return instance
    }

    func onListen(withArguments arguments: Any?, eventSink events: @escaping FlutterEventSink) -> FlutterError? {
        callEventSink = events
        return nil
    }

    func onCancel(withArguments arguments: Any?) -> FlutterError? {
        callEventSink = nil
        return nil
    }

    // MARK: - Media / Voice / Picker

    private func handleMedia(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
        let args = call.arguments as? [String: Any]
        switch call.method {
        case "getVaultDir":
            do {
                let fm = FileManager.default
                let appSupport = try fm.url(
                    for: .applicationSupportDirectory,
                    in: .userDomainMask,
                    appropriateFor: nil,
                    create: true
                )
                var vaultUrl = appSupport.appendingPathComponent("RelayChat", isDirectory: true)
                try fm.createDirectory(at: vaultUrl, withIntermediateDirectories: true)
                var resourceValues = URLResourceValues()
                resourceValues.isExcludedFromBackup = true
                try vaultUrl.setResourceValues(resourceValues)
                result(vaultUrl.path)
            } catch {
                result(FlutterError(code: "io_error", message: error.localizedDescription, details: nil))
            }

        case "pickFile":
            guard let presenter = rootController, pendingPickResult == nil else {
                result(nil)
                return
            }
            pendingPickResult = result
            let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.item], asCopy: true)
            picker.delegate = self
            presenter.present(picker, animated: true)

        case "recordVoicePcm":
            if audioRecorder != nil {
                result(FlutterError(code: "busy", message: "Voice recording already active", details: nil))
                return
            }
            let durationMs = min(max((args?["duration_ms"] as? Int) ?? 1800, 300), 60_000)
            let rawRate = (args?["sample_rate_hz"] as? Int) ?? 16000
            let sampleRate = Double(min(max(rawRate, 8_000), 48_000))
            captureVoicePcm(durationMs: durationMs, sampleRate: sampleRate, result: result)

        case "playAudio":
            guard let path = args?["path"] as? String else {
                result(FlutterError(code: "invalid_argument", message: "path required", details: nil))
                return
            }
            do {
                try AVAudioSession.sharedInstance().setCategory(.playback, mode: .default)
                try AVAudioSession.sharedInstance().setActive(true)
                audioPlayer = try AVAudioPlayer(contentsOf: URL(fileURLWithPath: path))
                audioPlayer?.play()
                result(true)
            } catch {
                result(FlutterError(code: "playback_failed", message: error.localizedDescription, details: nil))
            }

        case "stopAudio":
            audioPlayer?.stop()
            audioPlayer = nil
            result(true)

        default:
            result(FlutterMethodNotImplemented)
        }
    }

    private func captureVoicePcm(durationMs: Int, sampleRate: Double, result: @escaping FlutterResult) {
        AVAudioSession.sharedInstance().requestRecordPermission { [weak self] granted in
            guard granted, let self = self else {
                DispatchQueue.main.async {
                    result(FlutterError(code: "mic_denied", message: "Microphone permission denied", details: nil))
                }
                return
            }
            let tempUrl = FileManager.default.temporaryDirectory
                .appendingPathComponent("relaychat_rec_\(UUID().uuidString).wav")
            let settings: [String: Any] = [
                AVFormatIDKey: Int(kAudioFormatLinearPCM),
                AVSampleRateKey: sampleRate,
                AVNumberOfChannelsKey: 1,
                AVLinearPCMBitDepthKey: 16,
                AVLinearPCMIsBigEndianKey: false,
                AVLinearPCMIsFloatKey: false,
            ]
            do {
                try AVAudioSession.sharedInstance().setCategory(.playAndRecord, mode: .voiceChat, options: [.defaultToSpeaker])
                try AVAudioSession.sharedInstance().setActive(true)
                let recorder = try AVAudioRecorder(url: tempUrl, settings: settings)
                self.audioRecorder = recorder
                recorder.record()
                DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(durationMs)) {
                    recorder.stop()
                    self.audioRecorder = nil
                    if let wavData = try? Data(contentsOf: tempUrl) {
                        try? FileManager.default.removeItem(at: tempUrl)
                        let rawPcm = Self.extractWavDataChunk(from: wavData)
                        result([
                            "pcm_base64": rawPcm.base64EncodedString(),
                            "duration_ms": durationMs,
                        ])
                    } else {
                        result(FlutterError(code: "record_failed", message: "Empty capture", details: nil))
                    }
                }
            } catch {
                DispatchQueue.main.async {
                    result(FlutterError(code: "record_failed", message: error.localizedDescription, details: nil))
                }
            }
        }
    }

    /// Walks RIFF/WAVE chunks so CoreAudio `FLLR` 4 KB alignment filler chunks are skipped
    /// cleanly instead of leaking header bytes into the captured 16-bit PCM voice frame.
    private static func extractWavDataChunk(from wav: Data) -> Data {
        guard wav.count >= 12,
              String(data: wav.subdata(in: 0..<4), encoding: .ascii) == "RIFF",
              String(data: wav.subdata(in: 8..<12), encoding: .ascii) == "WAVE"
        else {
            return wav.count > 44 ? wav.subdata(in: 44..<wav.count) : wav
        }
        var offset = 12
        while offset + 8 <= wav.count {
            let chunkId = String(data: wav.subdata(in: offset..<(offset + 4)), encoding: .ascii) ?? ""
            let lenBytes = wav.subdata(in: (offset + 4)..<(offset + 8))
            let chunkLen = lenBytes.withUnsafeBytes { ptr -> Int in
                guard let base = ptr.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return 0 }
                let b0 = Int(base[0])
                let b1 = Int(base[1]) << 8
                let b2 = Int(base[2]) << 16
                let b3 = Int(base[3]) << 24
                return b0 | b1 | b2 | b3
            }
            let dataStart = offset + 8
            if chunkLen < 0 || dataStart > wav.count {
                break
            }
            let clampedEnd = min(dataStart + chunkLen, wav.count)
            if chunkId == "data" {
                return wav.subdata(in: dataStart..<clampedEnd)
            }
            let padded = chunkLen + (chunkLen % 2)
            offset = dataStart + padded
        }
        return wav.count > 44 ? wav.subdata(in: 44..<wav.count) : wav
    }

    func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
        let cb = pendingPickResult
        pendingPickResult = nil
        guard let url = urls.first else {
            cb?(nil)
            return
        }
        let maxBytes = 20 * 1024 * 1024
        let values = try? url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey, .isSymbolicLinkKey])
        if values?.isSymbolicLink == true || values?.isRegularFile == false {
            try? FileManager.default.removeItem(at: url)
            cb?(nil)
            return
        }
        if let size = values?.fileSize, (size <= 0 || size > maxBytes) {
            try? FileManager.default.removeItem(at: url)
            cb?(nil)
            return
        }
        try? FileManager.default.setAttributes(
            [
                .posixPermissions: NSNumber(value: Int16(0o600)),
                .protectionKey: FileProtectionType.completeUnlessOpen,
            ],
            ofItemAtPath: url.path
        )
        cb?(url.path)
    }

    func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
        let cb = pendingPickResult
        pendingPickResult = nil
        cb?(nil)
    }

    // MARK: - Native QR Scanner

    private func handleScanner(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
        guard call.method == "scanQrCode" else {
            result(FlutterMethodNotImplemented)
            return
        }
        guard pendingScanResult == nil else {
            result(FlutterError(code: "busy", message: "QR scanner already active", details: nil))
            return
        }
        guard let presenter = rootController,
              let device = AVCaptureDevice.default(for: .video),
              let input = try? AVCaptureDeviceInput(device: device)
        else {
            result(nil)
            return
        }
        let session = AVCaptureSession()
        let output = AVCaptureMetadataOutput()
        guard session.canAddInput(input), session.canAddOutput(output) else {
            result(nil)
            return
        }
        session.addInput(input)
        session.addOutput(output)
        output.setMetadataObjectsDelegate(self, queue: .main)
        output.metadataObjectTypes = [.qr]

        let vc = ScannerPreviewViewController()
        let preview = AVCaptureVideoPreviewLayer(session: session)
        preview.frame = vc.view.bounds
        preview.videoGravity = .resizeAspectFill
        vc.previewLayer = preview
        vc.onDismissedBySystem = { [weak self] in
            self?.finishScan(with: nil)
        }
        vc.view.layer.addSublayer(preview)

        let closeBtn = UIButton(type: .system)
        closeBtn.setTitle("取消扫码", for: .normal)
        closeBtn.frame = CGRect(x: 24, y: 56, width: 100, height: 40)
        closeBtn.addTarget(self, action: #selector(cancelQrScan), for: .touchUpInside)
        vc.view.addSubview(closeBtn)

        pendingScanResult = result
        scannerController = vc
        captureSession = session
        presenter.present(vc, animated: true) {
            DispatchQueue.global(qos: .userInitiated).async {
                session.startRunning()
            }
        }
    }

    @objc private func cancelQrScan() {
        finishScan(with: nil)
    }

    func metadataOutput(
        _ output: AVCaptureMetadataOutput,
        didOutput metadataObjects: [AVMetadataObject],
        from connection: AVCaptureConnection
    ) {
        guard let readable = metadataObjects.first as? AVMetadataMachineReadableCodeObject,
              let str = readable.stringValue
        else { return }
        finishScan(with: str)
    }

    private func finishScan(with value: String?) {
        captureSession?.stopRunning()
        captureSession = nil
        scannerController?.dismiss(animated: true)
        scannerController = nil
        let cb = pendingScanResult
        pendingScanResult = nil
        cb?(value)
    }

    // MARK: - Biometrics (FaceID / TouchID + Keychain)

    private func handleBiometrics(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
        let args = call.arguments as? [String: Any]
        if call.method == "setScreenPrivacy" {
            screenPrivacyEnabled = (args?["enabled"] as? Bool) ?? true
            result(true)
            return
        }
        guard let accountId = args?["account_id"] as? String else {
            result(nil)
            return
        }
        switch call.method {
        case "savePin":
            guard let pin = args?["pin"] as? String, let data = pin.data(using: .utf8) else {
                result(false)
                return
            }
            let query: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: "io.relaychat.vault.pin",
                kSecAttrAccount as String: accountId,
            ]
            SecItemDelete(query as CFDictionary)
            var addQuery = query
            addQuery[kSecValueData as String] = data
            addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
            result(SecItemAdd(addQuery as CFDictionary, nil) == errSecSuccess)

        case "clearPin":
            let query: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: "io.relaychat.vault.pin",
                kSecAttrAccount as String: accountId,
            ]
            let status = SecItemDelete(query as CFDictionary)
            result(status == errSecSuccess || status == errSecItemNotFound)

        case "unlockPin":
            let context = LAContext()
            var authError: NSError?
            guard context.canEvaluatePolicy(.deviceOwnerAuthentication, error: &authError) else {
                result(nil)
                return
            }
            context.evaluatePolicy(
                .deviceOwnerAuthentication,
                localizedReason: "验证面容 ID 或设备密码以解锁 RelayChat 加密保险箱"
            ) { success, _ in
                DispatchQueue.main.async {
                    guard success else {
                        result(nil)
                        return
                    }
                    let query: [String: Any] = [
                        kSecClass as String: kSecClassGenericPassword,
                        kSecAttrService as String: "io.relaychat.vault.pin",
                        kSecAttrAccount as String: accountId,
                        kSecReturnData as String: true,
                        kSecMatchLimit as String: kSecMatchLimitOne,
                    ]
                    var out: AnyObject?
                    let status = SecItemCopyMatching(query as CFDictionary, &out)
                    if status == errSecSuccess, let data = out as? Data, let pin = String(data: data, encoding: .utf8) {
                        result(pin)
                    } else {
                        result(nil)
                    }
                }
            }

        default:
            result(FlutterMethodNotImplemented)
        }
    }

    // MARK: - CallKit

    private func handleCallKit(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
        let args = call.arguments as? [String: Any]
        switch call.method {
        case "reportIncomingCall":
            let callId = (args?["call_id"] as? String) ?? "call"
            let caller = (args?["caller_pubkey"] as? String) ?? "RelayChat Peer"
            let hasVideo = (args?["video"] as? Bool) ?? false
            if let staleUUID = activeCallUUID {
                let endStale = CXEndCallAction(call: staleUUID)
                callController.request(CXTransaction(action: endStale)) { _ in }
            }
            let uuid = UUID()
            activeCallUUID = uuid
            activeCallId = callId
            let update = CXCallUpdate()
            update.remoteHandle = CXHandle(type: .generic, value: String(caller.prefix(16)))
            update.localizedCallerName = "RelayChat (\(caller.prefix(12))…)"
            update.hasVideo = hasVideo
            callProvider.reportNewIncomingCall(with: uuid, update: update) { err in
                result(err == nil)
            }

        case "dismissIncomingCall":
            let requestedId = args?["call_id"] as? String
            if requestedId == nil || requestedId == activeCallId, let uuid = activeCallUUID {
                let end = CXEndCallAction(call: uuid)
                callController.request(CXTransaction(action: end)) { _ in }
                activeCallUUID = nil
                activeCallId = nil
            }
            result(true)

        default:
            result(FlutterMethodNotImplemented)
        }
    }

    func providerDidReset(_ provider: CXProvider) {
        activeCallUUID = nil
        activeCallId = nil
    }

    func provider(_ provider: CXProvider, perform action: CXAnswerCallAction) {
        try? AVAudioSession.sharedInstance().setCategory(.playAndRecord, mode: .voiceChat, options: [.allowBluetooth, .defaultToSpeaker])
        try? AVAudioSession.sharedInstance().setActive(true)
        callEventSink?([
            "event": "answer",
            "call_id": activeCallId ?? "call",
        ])
        action.fulfill()
    }

    func provider(_ provider: CXProvider, perform action: CXEndCallAction) {
        let endedId = activeCallId ?? "call"
        activeCallUUID = nil
        activeCallId = nil
        callEventSink?([
            "event": "end",
            "call_id": endedId,
        ])
        action.fulfill()
    }

    func provider(_ provider: CXProvider, perform action: CXSetMutedCallAction) {
        callEventSink?([
            "event": "mute",
            "call_id": activeCallId ?? "call",
            "muted": action.isMuted,
        ])
        action.fulfill()
    }
}
