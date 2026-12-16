import AVFoundation
import CallKit
import CoreLocation
import Darwin
import Flutter
import LocalAuthentication
#if canImport(MetricKit)
import MetricKit
#endif
import MachO
import Security
import Speech
import UIKit
import UniformTypeIdentifiers

#if canImport(MetricKit)
@available(iOS 13.0, *)
private final class RelayChatMetricKitObserver: NSObject, MXMetricManagerSubscriber {
    private let lock = NSLock()
    private var payloadCount: Int = 0
    private var cumulativeCpuSeconds: Double = 0.0
    private var peakMemoryMb: Double = 0.0
    private var latestSummaryTimeMs: Int64 = 0

    func didReceive(_ payloads: [MXMetricPayload]) {
        lock.lock()
        defer { lock.unlock() }
        for payload in payloads {
            payloadCount += 1
            if let cpu = payload.cpuMetrics {
                cumulativeCpuSeconds += cpu.cumulativeCPUTime.converted(to: .seconds).value
            }
            if let mem = payload.memoryMetrics {
                let mb = mem.peakMemoryUsage.converted(to: .megabytes).value
                if mb > peakMemoryMb {
                    peakMemoryMb = mb
                }
            }
            latestSummaryTimeMs = Int64(payload.timeStampEnd.timeIntervalSince1970 * 1000.0)
        }
    }

    func snapshot() -> [String: Any] {
        lock.lock()
        defer { lock.unlock() }
        return [
            "payload_count": payloadCount,
            "cumulative_cpu_seconds": cumulativeCpuSeconds,
            "peak_memory_mb": peakMemoryMb,
            "latest_timestamp_ms": latestSummaryTimeMs,
        ]
    }
}
#endif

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
    AVAudioPlayerDelegate,
    UIDocumentPickerDelegate,
    AVCaptureMetadataOutputObjectsDelegate,
    CXProviderDelegate
{
    private weak var rootController: UIViewController?
    private var mediaChannel: FlutterMethodChannel?
    private var initialDeepLink: String?
    private var initialDeepLinkConsumed: Bool = false
    private var audioPlayer: AVAudioPlayer?
    private var audioRecorder: AVAudioRecorder?
    private var callAudioEngine: AVAudioEngine?
    private var callPlayerNode: AVAudioPlayerNode?
    private lazy var locationManager: CLLocationManager = CLLocationManager()
    private var activeVoiceTempUrl: URL?
    private var isRecordingVoice: Bool = false
    private var pendingPickResult: FlutterResult?
    private var pendingScanResult: FlutterResult?
    private var isEvaluatingBiometrics: Bool = false
    private var scannerController: UIViewController?
    private var captureSession: AVCaptureSession?
    private var callEventSink: FlutterEventSink?
    private var powerObservers: [NSObjectProtocol] = []
    private var metricObserver: AnyObject?
    private(set) var screenPrivacyEnabled: Bool = true

    func dispose() {
        for obs in powerObservers {
            NotificationCenter.default.removeObserver(obs)
        }
        powerObservers.removeAll()
        #if canImport(MetricKit)
        if #available(iOS 13.0, *), let obs = metricObserver as? RelayChatMetricKitObserver {
            MXMetricManager.shared.remove(obs)
        }
        #endif
        metricObserver = nil
        captureSession?.stopRunning()
        captureSession = nil
        scannerController?.dismiss(animated: false)
        scannerController = nil
        let pickCb = pendingPickResult
        pendingPickResult = nil
        pickCb?(nil)
        let scanCb = pendingScanResult
        pendingScanResult = nil
        scanCb?(nil)
        isRecordingVoice = false
        audioRecorder?.stop()
        audioRecorder = nil
        if let tempUrl = activeVoiceTempUrl {
            Self.secureRemoveFile(at: tempUrl)
            activeVoiceTempUrl = nil
        }
        audioPlayer?.stop()
        audioPlayer = nil
        stopIosCallAudioEngine()
        deactivateAudioSessionIfIdle()
    }

    private func deactivateAudioSessionIfIdle() {
        guard callAudioEngine == nil, !isRecordingVoice, audioPlayer?.isPlaying != true else {
            return
        }
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        if audioPlayer === player {
            audioPlayer = nil
        }
        deactivateAudioSessionIfIdle()
    }

    private static func readThermalStateLabel() -> String {
        switch ProcessInfo.processInfo.thermalState {
        case .nominal, .fair:
            return "nominal"
        case .serious:
            return "severe"
        case .critical:
            return "critical"
        @unknown default:
            return "nominal"
        }
    }

    private static func readIsCharging() -> Bool {
        let device = UIDevice.current
        let prev = device.isBatteryMonitoringEnabled
        device.isBatteryMonitoringEnabled = true
        let state = device.batteryState
        device.isBatteryMonitoringEnabled = prev
        return state == .charging || state == .full
    }

    private func registerPowerAndMetricObservers() {
        let nc = NotificationCenter.default
        let pushState: (Notification) -> Void = { [weak self] _ in
            guard let self = self else { return }
            let payload: [String: Any] = [
                "power_save": ProcessInfo.processInfo.isLowPowerModeEnabled,
                "charging": Self.readIsCharging(),
                "thermal_state": Self.readThermalStateLabel(),
            ]
            DispatchQueue.main.async {
                self.mediaChannel?.invokeMethod("powerStateChanged", arguments: payload)
            }
        }
        powerObservers.append(
            nc.addObserver(
                forName: Notification.Name.NSProcessInfoPowerStateDidChange,
                object: nil,
                queue: .main,
                using: pushState
            )
        )
        powerObservers.append(
            nc.addObserver(
                forName: ProcessInfo.thermalStateDidChangeNotification,
                object: nil,
                queue: .main,
                using: pushState
            )
        )
        #if canImport(MetricKit)
        if #available(iOS 13.0, *) {
            let obs = RelayChatMetricKitObserver()
            MXMetricManager.shared.add(obs)
            metricObserver = obs
        }
        #endif
    }

    private static func secureRemoveFile(at url: URL) {
        if let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
           let size = attrs[.size] as? Int, size > 0, size <= 16 * 1024 * 1024,
           let handle = try? FileHandle(forWritingTo: url) {
            let zeros = Data(repeating: 0, count: min(size, 65536))
            var remaining = size
            while remaining > 0 {
                let chunk = remaining >= zeros.count ? zeros : zeros.prefix(remaining)
                try? handle.write(contentsOf: chunk)
                remaining -= chunk.count
            }
            try? handle.synchronize()
            try? handle.close()
        }
        try? FileManager.default.removeItem(at: url)
    }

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
    private var callIdByUUID: [UUID: String] = [:]

    init(rootController: UIViewController?) {
        self.rootController = rootController
        super.init()
    }

    static func register(with messenger: FlutterBinaryMessenger, rootController: UIViewController?) -> RelayChatHostPlugin {
        let instance = RelayChatHostPlugin(rootController: rootController)
        let mediaCh = FlutterMethodChannel(name: "io.relaychat.media/host", binaryMessenger: messenger)
        mediaCh.setMethodCallHandler(instance.handleMedia)
        instance.mediaChannel = mediaCh
        FlutterMethodChannel(name: "io.relaychat.media/scanner", binaryMessenger: messenger)
            .setMethodCallHandler(instance.handleScanner)
        FlutterMethodChannel(name: "io.relaychat.security/biometrics", binaryMessenger: messenger)
            .setMethodCallHandler(instance.handleBiometrics)
        FlutterMethodChannel(name: "io.relaychat.rtc/callkit", binaryMessenger: messenger)
            .setMethodCallHandler(instance.handleCallKit)
        FlutterEventChannel(name: "io.relaychat.rtc/callkit_events", binaryMessenger: messenger)
            .setStreamHandler(instance)
        instance.registerPowerAndMetricObservers()
        return instance
    }

    func dispatchDeepLink(_ uri: String) {
        let trimmed = uri.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = trimmed.lowercased()
        // Reject external `relaychat://open` internal notification route on iOS (Alert #16).
        guard lower.hasPrefix("relaychat://"),
              !lower.hasPrefix("relaychat://open"),
              trimmed.count <= 4096
        else {
            return
        }
        if !initialDeepLinkConsumed {
            initialDeepLink = trimmed
            return
        }
        if let ch = mediaChannel {
            DispatchQueue.main.async {
                ch.invokeMethod("deepLinkReceived", arguments: ["uri": trimmed])
            }
        } else {
            initialDeepLink = trimmed
        }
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
                // Upgrade vault directory to Class A (`FileProtectionType.complete`, Alert #3)
                // so a locked seized iPhone in AFU state cannot read vault files or attachments.
                try fm.createDirectory(
                    at: vaultUrl,
                    withIntermediateDirectories: true,
                    attributes: [
                        .posixPermissions: NSNumber(value: Int16(0o700)),
                        .protectionKey: FileProtectionType.complete,
                    ]
                )
                try fm.setAttributes(
                    [
                        .posixPermissions: NSNumber(value: Int16(0o700)),
                        .protectionKey: FileProtectionType.complete,
                    ],
                    ofItemAtPath: vaultUrl.path
                )
                var resourceValues = URLResourceValues()
                resourceValues.isExcludedFromBackup = true
                try vaultUrl.setResourceValues(resourceValues)
                // Recursively apply Class A (`FileProtectionType.complete`) to every child
                // file and subdirectory inside the vault (Round-2 #2).
                if let enumerator = fm.enumerator(
                    at: vaultUrl,
                    includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey]
                ) {
                    for case let itemUrl as URL in enumerator {
                        let vals = try? itemUrl.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
                        if vals?.isSymbolicLink == true { continue }
                        let mode: Int16 = (vals?.isDirectory == true) ? 0o700 : 0o600
                        try? fm.setAttributes(
                            [
                                .posixPermissions: NSNumber(value: mode),
                                .protectionKey: FileProtectionType.complete,
                            ],
                            ofItemAtPath: itemUrl.path
                        )
                    }
                }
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
            if isRecordingVoice || audioRecorder != nil {
                result(FlutterError(code: "busy", message: "Voice recording already active", details: nil))
                return
            }
            isRecordingVoice = true
            let durationMs = min(max((args?["duration_ms"] as? Int) ?? 1800, 300), 60_000)
            let rawRate = (args?["sample_rate_hz"] as? Int) ?? 16000
            let sampleRate = Double(min(max(rawRate, 8_000), 48_000))
            captureVoicePcm(durationMs: durationMs, sampleRate: sampleRate, result: result)

        case "playAudio":
            guard let path = (args?["path"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !path.isEmpty,
                  !path.contains("..")
            else {
                result(FlutterError(code: "invalid_argument", message: "valid path required", details: nil))
                return
            }
            let fileUrl = URL(fileURLWithPath: path)
            let values = try? fileUrl.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
            guard values?.isSymbolicLink != true, values?.isRegularFile == true else {
                result(FlutterError(code: "not_found", message: "Audio file missing or invalid", details: nil))
                return
            }
            let resolvedPath = fileUrl.resolvingSymlinksInPath().path
            let allowedRoots = [
                FileManager.default.temporaryDirectory.resolvingSymlinksInPath().path,
                (try? FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: false).resolvingSymlinksInPath().path),
                (try? FileManager.default.url(for: .cachesDirectory, in: .userDomainMask, appropriateFor: nil, create: false).resolvingSymlinksInPath().path),
            ].compactMap { $0 }
            guard allowedRoots.contains(where: { resolvedPath.hasPrefix($0 + "/") }) else {
                result(FlutterError(code: "forbidden", message: "Audio path outside app sandbox", details: nil))
                return
            }
            do {
                try AVAudioSession.sharedInstance().setCategory(.playback, mode: .default)
                try AVAudioSession.sharedInstance().setActive(true)
                let player = try AVAudioPlayer(contentsOf: fileUrl)
                player.delegate = self
                player.enableRate = true
                player.play()
                audioPlayer = player
                result(true)
            } catch {
                result(FlutterError(code: "playback_failed", message: error.localizedDescription, details: nil))
            }

        case "stopAudio":
            audioPlayer?.stop()
            audioPlayer = nil
            deactivateAudioSessionIfIdle()
            result(true)

        case "playAudioBytes":
            guard let b64 = (args?["audio_b64"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !b64.isEmpty,
                  b64.count <= 22_000_000,
                  let data = Data(base64Encoded: b64, options: .ignoreUnknownCharacters),
                  !data.isEmpty,
                  data.count <= 16 * 1024 * 1024
            else {
                result(FlutterError(code: "invalid_argument", message: "valid audio_b64 required", details: nil))
                return
            }
            do {
                try AVAudioSession.sharedInstance().setCategory(.playback, mode: .default)
                try AVAudioSession.sharedInstance().setActive(true)
                let player = try AVAudioPlayer(data: data)
                player.delegate = self
                player.enableRate = true
                player.play()
                audioPlayer = player
                result(true)
            } catch {
                deactivateAudioSessionIfIdle()
                result(FlutterError(code: "playback_failed", message: error.localizedDescription, details: nil))
            }

        case "copySensitiveClipboard":
            let text = (args?["text"] as? String) ?? ""
            let clearMs = min(max((args?["clear_after_ms"] as? Int) ?? 45_000, 5_000), 300_000)
            if !text.isEmpty {
                // Prevent Universal Clipboard iCloud/BLE exfiltration & set OS expiration (Alert #11).
                let item: [String: Any] = [UIPasteboard.typeAutomatic: text]
                let options: [UIPasteboard.OptionsKey: Any] = [
                    .localOnly: true,
                    .expirationDate: Date().addingTimeInterval(Double(clearMs) / 1000.0),
                ]
                UIPasteboard.general.setItems([item], options: options)
                result(true)
            } else {
                result(false)
            }

        case "clearClipboard":
            let expected = args?["expected_text"] as? String
            if expected == nil || UIPasteboard.general.string == expected {
                UIPasteboard.general.items = []
            }
            result(true)

        case "scrubTempFile":
            if let path = (args?["path"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
               !path.isEmpty, !path.contains("..") {
                let tmpRoot = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().path
                let fileUrl = URL(fileURLWithPath: path)
                let resolved = fileUrl.resolvingSymlinksInPath().path
                if resolved.hasPrefix(tmpRoot + "/") {
                    Self.secureRemoveFile(at: fileUrl)
                }
            }
            result(true)

        case "scrubAllPickedTempFiles":
            let fm = FileManager.default
            let tmpDir = fm.temporaryDirectory
            if let items = try? fm.contentsOfDirectory(at: tmpDir, includingPropertiesForKeys: nil) {
                for url in items where url.lastPathComponent.hasPrefix("relaychat_pick_") {
                    Self.secureRemoveFile(at: url)
                }
            }
            result(true)

        case "getDeviceSecurityPosture":
            result(Self.collectDeviceSecurityPosture())

        case "setPlaybackSpeed":
            let speed = Float(min(max((args?["speed"] as? Double) ?? 1.0, 0.5), 2.5))
            audioPlayer?.enableRate = true
            audioPlayer?.rate = speed
            result(true)

        case "seekAudio":
            let posMs = max((args?["position_ms"] as? Int) ?? 0, 0)
            if let player = audioPlayer {
                let target = min(TimeInterval(posMs) / 1000.0, max(player.duration, 0))
                player.currentTime = target
            }
            result(true)

        case "setAudioRoute":
            let route = (args?["route"] as? String) ?? "speaker"
            let session = AVAudioSession.sharedInstance()
            if route == "reset" {
                try? session.overrideOutputAudioPort(.none)
                try? session.setCategory(.ambient, mode: .default)
                deactivateAudioSessionIfIdle()
            } else if route == "speaker" {
                try? session.setCategory(.playAndRecord, mode: .voiceChat, options: [.defaultToSpeaker, .allowBluetooth])
                try? session.overrideOutputAudioPort(.speaker)
            } else {
                try? session.setCategory(.playAndRecord, mode: .voiceChat, options: [.allowBluetooth])
                try? session.overrideOutputAudioPort(.none)
            }
            result(true)

        case "getInitialDeepLink":
            initialDeepLinkConsumed = true
            let link = initialDeepLink
            initialDeepLink = nil
            result(link)

        case "getOrCreateVaultKek":
            result(getOrCreateKeychainVaultKek())

        case "getOfflineLocation":
            result(readIosOfflineLocation())

        case "batteryPercent":
            let device = UIDevice.current
            let monitoring = device.isBatteryMonitoringEnabled
            device.isBatteryMonitoringEnabled = true
            let level = device.batteryLevel
            device.isBatteryMonitoringEnabled = monitoring
            if level >= 0 { result(Int((level * 100).rounded())) } else { result(nil) }

        case "isPowerSaveMode":
            result(ProcessInfo.processInfo.isLowPowerModeEnabled)

        case "isCharging":
            result(Self.readIsCharging())

        case "getThermalState":
            result(Self.readThermalStateLabel())

        case "getEnergyMetricsSummary":
            #if canImport(MetricKit)
            if #available(iOS 13.0, *), let obs = metricObserver as? RelayChatMetricKitObserver {
                result(obs.snapshot())
                return
            }
            #endif
            result(nil)

        case "startCallAudioStream":
            let callId = (args?["call_id"] as? String) ?? ""
            result(startIosCallAudioEngine(callId: callId))

        case "stopCallAudioStream":
            stopIosCallAudioEngine()
            result(true)

        case "playCallAudioFrame":
            if let b64 = args?["frame_b64"] as? String,
               let pcmData = Data(base64Encoded: b64),
               !pcmData.isEmpty, pcmData.count <= 32768 {
                enqueueIosCallPcm(pcmData)
            }
            result(true)

        case "requestPermissions":
            let scope = (args?["scope"] as? String) ?? "bluetooth"
            if scope == "microphone" {
                AVAudioSession.sharedInstance().requestRecordPermission { granted in
                    DispatchQueue.main.async { result(granted) }
                }
            } else {
                result(true)
            }

        case "transcribeAudioOffline":
            guard let path = (args?["path"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !path.isEmpty,
                  FileManager.default.fileExists(atPath: path) else {
                result(["ok": false, "reason": "audio_file_missing"])
                return
            }
            let localeId = (args?["locale"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let recognizer = (localeId != nil && !localeId!.isEmpty)
                ? SFSpeechRecognizer(locale: Locale(identifier: localeId!))
                : SFSpeechRecognizer()
            guard let rec = recognizer, rec.isAvailable, rec.supportsOnDeviceRecognition else {
                result(["ok": false, "reason": "on_device_stt_unavailable"])
                return
            }
            SFSpeechRecognizer.requestAuthorization { authStatus in
                guard authStatus == .authorized else {
                    DispatchQueue.main.async {
                        result(["ok": false, "reason": "speech_permission_denied"])
                    }
                    return
                }
                let req = SFSpeechURLRecognitionRequest(url: URL(fileURLWithPath: path))
                // Strictly enforce 100% on-device offline recognition — zero audio leaves the device.
                req.requiresOnDeviceRecognition = true
                req.shouldReportPartialResults = false
                var responded = false
                rec.recognitionTask(with: req) { res, err in
                    guard !responded else { return }
                    if let res = res, res.isFinal {
                        responded = true
                        DispatchQueue.main.async {
                            result(["ok": true, "text": res.bestTranscription.formattedString])
                        }
                    } else if err != nil {
                        responded = true
                        DispatchQueue.main.async {
                            result(["ok": false, "reason": "on_device_stt_failed"])
                        }
                    }
                }
            }

        default:
            result(FlutterMethodNotImplemented)
        }
    }

    private func captureVoicePcm(durationMs: Int, sampleRate: Double, result: @escaping FlutterResult) {
        AVAudioSession.sharedInstance().requestRecordPermission { [weak self] granted in
            DispatchQueue.main.async {
                guard let self = self else {
                    result(FlutterError(code: "mic_denied", message: "Microphone permission denied", details: nil))
                    return
                }
                guard granted else {
                    self.isRecordingVoice = false
                    result(FlutterError(code: "mic_denied", message: "Microphone permission denied", details: nil))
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
                    self.activeVoiceTempUrl = tempUrl
                    guard recorder.record() else {
                        self.isRecordingVoice = false
                        self.audioRecorder = nil
                        self.activeVoiceTempUrl = nil
                        Self.secureRemoveFile(at: tempUrl)
                        result(FlutterError(code: "record_failed", message: "Recorder failed to start", details: nil))
                        return
                    }
                    try? FileManager.default.setAttributes(
                        [
                            .posixPermissions: NSNumber(value: Int16(0o600)),
                            .protectionKey: FileProtectionType.complete,
                        ],
                        ofItemAtPath: tempUrl.path
                    )
                    DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(durationMs)) { [weak self] in
                        guard let self = self, self.audioRecorder === recorder else {
                            recorder.stop()
                            Self.secureRemoveFile(at: tempUrl)
                            result(FlutterError(code: "record_cancelled", message: "Recording interrupted", details: nil))
                            return
                        }
                        recorder.stop()
                        self.isRecordingVoice = false
                        self.audioRecorder = nil
                        self.activeVoiceTempUrl = nil
                        self.deactivateAudioSessionIfIdle()
                        defer { Self.secureRemoveFile(at: tempUrl) }
                        if let wavData = try? Data(contentsOf: tempUrl) {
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
                    self.isRecordingVoice = false
                    self.audioRecorder = nil
                    self.activeVoiceTempUrl = nil
                    Self.secureRemoveFile(at: tempUrl)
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
            return wav
        }
        var offset = 12
        while offset <= wav.count - 8 {
            let chunkId = String(data: wav.subdata(in: offset..<(offset + 4)), encoding: .ascii) ?? ""
            let lenBytes = wav.subdata(in: (offset + 4)..<(offset + 8))
            let chunkLenU32 = lenBytes.withUnsafeBytes { ptr -> UInt32 in
                guard let base = ptr.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return 0 }
                return UInt32(base[0])
                    | (UInt32(base[1]) << 8)
                    | (UInt32(base[2]) << 16)
                    | (UInt32(base[3]) << 24)
            }
            let dataStart = offset + 8
            let remaining = wav.count - dataStart
            let clampedLen = min(Int(chunkLenU32), remaining)
            if chunkId == "data" {
                return wav.subdata(in: dataStart..<(dataStart + clampedLen))
            }
            if Int(chunkLenU32) > remaining {
                break
            }
            let chunkLen = Int(chunkLenU32)
            let padded = chunkLen + (chunkLen % 2)
            if padded > remaining {
                break
            }
            offset = dataStart + padded
        }
        return Data()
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
        guard values?.isSymbolicLink != true,
              values?.isRegularFile == true,
              let size = values?.fileSize,
              size > 0,
              size <= maxBytes
        else {
            try? FileManager.default.removeItem(at: url)
            cb?(nil)
            return
        }
        let rawName = url.lastPathComponent
        let cleanName = String(
            rawName.unicodeScalars
                .filter { $0.value >= 0x20 && $0.value != 0x7F && $0 != "/" && $0 != "\\" }
                .prefix(80)
        )
        let safeName = cleanName.isEmpty ? "file.bin" : cleanName
        let stagedUrl = FileManager.default.temporaryDirectory.appendingPathComponent(
            "relaychat_pick_\(UUID().uuidString)_\(safeName)"
        )
        do {
            try FileManager.default.copyItem(at: url, to: stagedUrl)
            try? FileManager.default.setAttributes(
                [
                    .posixPermissions: NSNumber(value: Int16(0o600)),
                    .protectionKey: FileProtectionType.complete,
                ],
                ofItemAtPath: stagedUrl.path
            )
            // Zero-overwrite & delete the original Inbox copy so only the prefixed staged file exists (Round-2 #3).
            Self.secureRemoveFile(at: url)
            cb?(stagedUrl.path)
        } catch {
            Self.secureRemoveFile(at: url)
            cb?(nil)
        }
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
              let str = readable.stringValue,
              !str.isEmpty,
              !str.contains("\0"),
              str.count <= 4096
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
        if call.method == "clearAllPins" {
            let q: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: "io.relaychat.vault.pin.v2",
                kSecAttrSynchronizable as String: kCFBooleanFalse!,
            ]
            SecItemDelete(q as CFDictionary)
            result(true)
            return
        }
        guard let rawAccountId = args?["account_id"] as? String else {
            result(nil)
            return
        }
        let accountId = rawAccountId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !accountId.isEmpty, accountId.count <= 128,
              accountId.unicodeScalars.allSatisfy({ $0.value >= 0x20 && $0.value != 0x7F })
        else {
            result(call.method == "unlockPin" ? nil : false)
            return
        }
        switch call.method {
        case "savePin":
            guard let pin = args?["pin"] as? String,
                  !pin.isEmpty,
                  pin.count <= 256,
                  let data = pin.data(using: .utf8)
            else {
                result(false)
                return
            }
            let query: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: "io.relaychat.vault.pin.v2",
                kSecAttrAccount as String: accountId,
                kSecAttrSynchronizable as String: kCFBooleanFalse!,
            ]
            SecItemDelete(query as CFDictionary)
            var accessErr: Unmanaged<CFError>?
            guard let accessControl = SecAccessControlCreateWithFlags(
                kCFAllocatorDefault,
                kSecAttrAccessibleWhenPasscodeSetThisDeviceOnly,
                [.biometryCurrentSet],
                &accessErr
            ) else {
                result(false)
                return
            }
            var addQuery = query
            addQuery[kSecValueData as String] = data
            addQuery[kSecAttrAccessControl as String] = accessControl
            result(SecItemAdd(addQuery as CFDictionary, nil) == errSecSuccess)

        case "clearPin":
            let query: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: "io.relaychat.vault.pin.v2",
                kSecAttrAccount as String: accountId,
                kSecAttrSynchronizable as String: kCFBooleanFalse!,
            ]
            let status = SecItemDelete(query as CFDictionary)
            result(status == errSecSuccess || status == errSecItemNotFound)

        case "unlockPin":
            guard !isEvaluatingBiometrics else {
                result(nil)
                return
            }
            // Enforce hardware Keychain ACL (`biometryCurrentSet`) atomically inside
            // `SecItemCopyMatching` via `kSecUseAuthenticationContext` (Alert #3).
            let context = LAContext()
            context.localizedReason = "验证面容 ID 或触控 ID 以解密 RelayChat 加密保险箱"
            isEvaluatingBiometrics = true
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                let query: [String: Any] = [
                    kSecClass as String: kSecClassGenericPassword,
                    kSecAttrService as String: "io.relaychat.vault.pin.v2",
                    kSecAttrAccount as String: accountId,
                    kSecAttrSynchronizable as String: kCFBooleanFalse!,
                    kSecReturnData as String: true,
                    kSecMatchLimit as String: kSecMatchLimitOne,
                    kSecUseAuthenticationContext as String: context,
                ]
                var out: AnyObject?
                let status = SecItemCopyMatching(query as CFDictionary, &out)
                let pin: String?
                if status == errSecSuccess, let data = out as? Data {
                    pin = String(data: data, encoding: .utf8)
                } else {
                    pin = nil
                }
                DispatchQueue.main.async {
                    self?.isEvaluatingBiometrics = false
                    result(pin)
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
            let rawCallId = ((args?["call_id"] as? String) ?? "call").trimmingCharacters(in: .whitespacesAndNewlines)
            let callId = String(
                String.UnicodeScalarView(
                    rawCallId.unicodeScalars.filter { $0.value >= 0x20 && $0.value != 0x7F }
                ).prefix(128)
            )
            let safeCallId = callId.isEmpty ? "call" : callId
            let rawCaller = ((args?["caller_pubkey"] as? String) ?? "RelayChat Peer").trimmingCharacters(in: .whitespacesAndNewlines)
            let caller = String(
                String.UnicodeScalarView(
                    rawCaller.unicodeScalars.filter { $0.value >= 0x20 && $0.value != 0x7F }
                ).prefix(128)
            )
            let safeCaller = caller.isEmpty ? "RelayChat Peer" : caller
            let hasVideo = (args?["video"] as? Bool) ?? false
            if let staleUUID = activeCallUUID {
                let endStale = CXEndCallAction(call: staleUUID)
                callController.request(CXTransaction(action: endStale)) { _ in }
            }
            let uuid = UUID()
            activeCallUUID = uuid
            activeCallId = safeCallId
            callIdByUUID[uuid] = safeCallId
            let update = CXCallUpdate()
            // Avoid leaking caller pubkeys into iOS CallKit Recents / iCloud call history.
            update.remoteHandle = CXHandle(type: .generic, value: "RelayChat")
            update.localizedCallerName = "RelayChat Encrypted Call"
            update.hasVideo = hasVideo
            callProvider.reportNewIncomingCall(with: uuid, update: update) { [weak self] err in
                DispatchQueue.main.async {
                    if err != nil, self?.activeCallUUID == uuid {
                        self?.activeCallUUID = nil
                        self?.activeCallId = nil
                        self?.callIdByUUID.removeValue(forKey: uuid)
                    }
                    result(err == nil)
                }
            }

        case "dismissIncomingCall":
            let requestedId = args?["call_id"] as? String
            if requestedId == nil || requestedId == activeCallId, let uuid = activeCallUUID {
                let end = CXEndCallAction(call: uuid)
                callController.request(CXTransaction(action: end)) { _ in }
                activeCallUUID = nil
                activeCallId = nil
                callIdByUUID.removeValue(forKey: uuid)
            }
            result(true)

        default:
            result(FlutterMethodNotImplemented)
        }
    }

    func providerDidReset(_ provider: CXProvider) {
        activeCallUUID = nil
        activeCallId = nil
        callIdByUUID.removeAll()
    }

    func provider(_ provider: CXProvider, perform action: CXAnswerCallAction) {
        try? AVAudioSession.sharedInstance().setCategory(.playAndRecord, mode: .voiceChat, options: [.allowBluetooth, .defaultToSpeaker])
        try? AVAudioSession.sharedInstance().setActive(true)
        let answeredId = callIdByUUID[action.callUUID] ?? activeCallId ?? "call"
        callEventSink?([
            "event": "answer",
            "call_id": answeredId,
        ])
        action.fulfill()
    }

    func provider(_ provider: CXProvider, perform action: CXEndCallAction) {
        let endedId = callIdByUUID.removeValue(forKey: action.callUUID) ?? activeCallId ?? "call"
        if activeCallUUID == action.callUUID {
            activeCallUUID = nil
            activeCallId = nil
        }
        callEventSink?([
            "event": "end",
            "call_id": endedId,
        ])
        deactivateAudioSessionIfIdle()
        action.fulfill()
    }

    func provider(_ provider: CXProvider, perform action: CXSetMutedCallAction) {
        let targetId = callIdByUUID[action.callUUID] ?? activeCallId ?? "call"
        callEventSink?([
            "event": "mute",
            "call_id": targetId,
            "muted": action.isMuted,
        ])
        action.fulfill()
    }

    // MARK: - Keychain Vault KEK (#11) & Full-Duplex Call Audio (#7)

    private func readIosOfflineLocation() -> [String: Any]? {
        let mgr = locationManager
        let status: CLAuthorizationStatus
        if #available(iOS 14.0, *) {
            status = mgr.authorizationStatus
        } else {
            status = CLLocationManager.authorizationStatus()
        }
        if status == .notDetermined {
            mgr.requestWhenInUseAuthorization()
            return nil
        }
        guard status == .authorizedWhenInUse || status == .authorizedAlways,
              let loc = mgr.location,
              abs(loc.timestamp.timeIntervalSinceNow) <= 600.0
        else { return nil }
        return [
            "lat": loc.coordinate.latitude,
            "lon": loc.coordinate.longitude,
            "accuracy_m": max(0.0, loc.horizontalAccuracy),
            "age_s": Int(max(0.0, -loc.timestamp.timeIntervalSinceNow)),
        ]
    }

    private static func collectDeviceSecurityPosture() -> [String: Any] {
        let jbPaths = [
            "/Applications/Cydia.app",
            "/Applications/Sileo.app",
            "/Applications/Zebra.app",
            "/Library/MobileSubstrate/MobileSubstrate.dylib",
            "/usr/sbin/sshd",
            "/bin/bash",
            "/var/jb",
        ]
        #if targetEnvironment(simulator)
        let jailbroken = false
        #else
        let jailbroken = jbPaths.contains { FileManager.default.fileExists(atPath: $0) }
        #endif
        var info = kinfo_proc()
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, getpid()]
        var size = MemoryLayout<kinfo_proc>.stride
        let rc = sysctl(&mib, UInt32(mib.count), &info, &size, nil, 0)
        let debuggerAttached = (rc == 0) && ((info.kp_proc.p_flag & P_TRACED) != 0)
        var hookingDetected = false
        let imageCount = _dyld_image_count()
        for i in 0..<imageCount {
            if let namePtr = _dyld_get_image_name(i) {
                let name = String(cString: namePtr).lowercased()
                if name.contains("frida") || name.contains("substrate") || name.contains("ellekit") {
                    hookingDetected = true
                    break
                }
            }
        }
        return [
            "rooted": jailbroken,
            "debugger_attached": debuggerAttached,
            "hooking_detected": hookingDetected,
            "compromised": jailbroken || debuggerAttached || hookingDetected,
        ]
    }

    private func getOrCreateKeychainVaultKek() -> String? {
        // Class A (`WhenPasscodeSetThisDeviceOnly`) KEK prevents AFU forensic extraction (Alert #3).
        let v2Query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "io.relaychat.vault.kek",
            kSecAttrAccount as String: "vault_kek_v2",
            kSecAttrSynchronizable as String: kCFBooleanFalse!,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var existingV2: AnyObject?
        let statusV2 = SecItemCopyMatching(v2Query as CFDictionary, &existingV2)
        if statusV2 == errSecSuccess, let data = existingV2 as? Data, data.count == 32 {
            return data.base64EncodedString()
        }
        if statusV2 != errSecItemNotFound {
            return nil
        }

        var keyBytes = Data(count: 32)
        let rc = keyBytes.withUnsafeMutableBytes { ptr in
            SecRandomCopyBytes(kSecRandomDefault, 32, ptr.baseAddress!)
        }
        guard rc == errSecSuccess else { return nil }

        let addV2: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "io.relaychat.vault.kek",
            kSecAttrAccount as String: "vault_kek_v2",
            kSecAttrSynchronizable as String: kCFBooleanFalse!,
            kSecValueData as String: keyBytes,
            kSecAttrAccessible as String: kSecAttrAccessibleWhenPasscodeSetThisDeviceOnly,
        ]
        var addStatus = SecItemAdd(addV2 as CFDictionary, nil)
        if addStatus != errSecSuccess {
            // Fallback on passcode-less simulator/dev devices to WhenUnlockedThisDeviceOnly
            // (still Class A — never AFU Class C).
            var fallbackV2 = addV2
            fallbackV2[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
            addStatus = SecItemAdd(fallbackV2 as CFDictionary, nil)
        }
        guard addStatus == errSecSuccess else { return nil }
        return keyBytes.base64EncodedString()
    }

    private func startIosCallAudioEngine(callId: String) -> Bool {
        stopIosCallAudioEngine()
        guard !callId.isEmpty else { return false }
        let engine = AVAudioEngine()
        let playerNode = AVAudioPlayerNode()
        guard let captureFmt = AVAudioFormat(
            commonFormat: .pcmFormatInt16,
            sampleRate: 16_000,
            channels: 1,
            interleaved: true
        ), let playbackFmt = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: 16_000,
            channels: 1,
            interleaved: false
        ) else { return false }

        do {
            // Configure and activate AVAudioSession BEFORE accessing engine.inputNode so hwFmt is valid.
            try AVAudioSession.sharedInstance().setCategory(
                .playAndRecord,
                mode: .voiceChat,
                options: [.defaultToSpeaker, .allowBluetooth]
            )
            try AVAudioSession.sharedInstance().setActive(true)

            engine.attach(playerNode)
            engine.connect(playerNode, to: engine.mainMixerNode, format: playbackFmt)

            let input = engine.inputNode
            let hwFmt = input.outputFormat(forBus: 0)
            guard hwFmt.sampleRate > 0, hwFmt.channelCount > 0,
                  let converter = AVAudioConverter(from: hwFmt, to: captureFmt)
            else {
                return false
            }

            let ratio = captureFmt.sampleRate / hwFmt.sampleRate
            input.installTap(onBus: 0, bufferSize: 1024, format: hwFmt) { [weak self] buffer, _ in
                guard let self = self else { return }
                let cap = max(512, AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 64)
                guard let outBuf = AVAudioPCMBuffer(pcmFormat: captureFmt, frameCapacity: cap)
                else { return }
                var err: NSError?
                var consumed = false
                converter.convert(to: outBuf, error: &err) { _, outStatus in
                    if consumed {
                        outStatus.pointee = .noDataNow
                        return nil
                    }
                    consumed = true
                    outStatus.pointee = .haveData
                    return buffer
                }
                if err == nil, outBuf.frameLength > 0, let ch = outBuf.int16ChannelData {
                    let byteLen = Int(outBuf.frameLength) * 2
                    let data = Data(bytes: ch[0], count: byteLen)
                    let b64 = data.base64EncodedString()
                    DispatchQueue.main.async {
                        self.mediaChannel?.invokeMethod(
                            "callAudioCaptured",
                            arguments: ["call_id": callId, "frame_b64": b64]
                        )
                    }
                }
            }

            try engine.start()
            playerNode.play()
            callAudioEngine = engine
            callPlayerNode = playerNode
            return true
        } catch {
            engine.inputNode.removeTap(onBus: 0)
            playerNode.stop()
            engine.stop()
            stopIosCallAudioEngine()
            return false
        }
    }

    private func enqueueIosCallPcm(_ pcmData: Data) {
        guard let playerNode = callPlayerNode,
              let fmt = AVAudioFormat(
                  commonFormat: .pcmFormatFloat32,
                  sampleRate: 16_000,
                  channels: 1,
                  interleaved: false
              )
        else { return }
        let frames = AVAudioFrameCount(pcmData.count / 2)
        guard frames > 0, let buf = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: frames),
              let dst = buf.floatChannelData
        else { return }
        buf.frameLength = frames
        let dstPtr = dst[0]
        pcmData.withUnsafeBytes { raw in
            let src = raw.bindMemory(to: Int16.self)
            let count = min(Int(frames), src.count)
            for i in 0..<count {
                dstPtr[i] = Float(Int16(littleEndian: src[i])) / 32768.0
            }
        }
        playerNode.scheduleBuffer(buf, completionHandler: nil)
    }

    private func stopIosCallAudioEngine() {
        callAudioEngine?.inputNode.removeTap(onBus: 0)
        callPlayerNode?.stop()
        callAudioEngine?.stop()
        callPlayerNode = nil
        callAudioEngine = nil
        deactivateAudioSessionIfIdle()
    }
}
