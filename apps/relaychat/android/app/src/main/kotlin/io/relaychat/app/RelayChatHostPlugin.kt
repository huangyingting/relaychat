package io.relaychat.app

import android.Manifest
import android.annotation.SuppressLint
import android.app.Activity
import android.app.KeyguardManager
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.BroadcastReceiver
import android.content.ComponentName
import android.content.ContentValues
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.content.pm.PackageManager
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.graphics.Matrix
import android.hardware.biometrics.BiometricManager
import android.hardware.biometrics.BiometricPrompt
import android.location.Location
import android.location.LocationListener
import android.location.LocationManager
import android.media.AudioAttributes
import android.media.AudioFormat
import android.media.AudioManager
import android.media.AudioRecord
import android.media.AudioTrack
import android.media.ExifInterface
import android.media.MediaPlayer
import android.media.MediaRecorder
import android.media.PlaybackParams
import android.net.Uri
import android.net.nsd.NsdManager
import android.net.nsd.NsdServiceInfo
import android.os.Build
import android.os.Bundle
import android.os.CancellationSignal
import android.os.Environment
import android.os.PowerManager
import android.provider.MediaStore
import android.provider.OpenableColumns
import android.provider.Settings
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyProperties
import android.telecom.PhoneAccount
import android.telecom.PhoneAccountHandle
import android.telecom.TelecomManager
import android.util.Base64
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.ByteArrayOutputStream
import java.io.File
import java.io.FileOutputStream
import java.nio.file.Files
import java.security.KeyStore
import java.security.SecureRandom
import java.util.concurrent.Executors
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicInteger
import javax.crypto.Cipher
import javax.crypto.KeyGenerator
import javax.crypto.SecretKey
import javax.crypto.spec.GCMParameterSpec
import kotlin.math.abs
import kotlin.math.sqrt

/**
 * Native Android host bridge for:
 * - `io.relaychat.media/host` (`pickFile`, `recordVoicePcm`, `playAudio`)
 * - `io.relaychat.media/scanner` (`scanQrCode`)
 * - `io.relaychat.security/biometrics` (`unlockPin`, `savePin`)
 * - `io.relaychat.rtc/callkit` (`reportIncomingCall`, `dismissIncomingCall`)
 */
class RelayChatHostPlugin(private val activity: Activity) {
    companion object {
        private const val MEDIA_CHANNEL = "io.relaychat.media/host"
        private const val SCANNER_CHANNEL = "io.relaychat.media/scanner"
        private const val BIOMETRIC_CHANNEL = "io.relaychat.security/biometrics"
        private const val CALLKIT_CHANNEL = "io.relaychat.rtc/callkit"
        private const val CALLKIT_EVENTS_CHANNEL = "io.relaychat.rtc/callkit_events"

        private const val REQ_PICK_FILE = 9401
        private const val REQ_SCAN_QR = 9402
        private const val REQ_CONFIRM_CREDENTIAL = 9403
        private const val REQ_RUNTIME_PERMS = 9404
        private const val KEYSTORE_ALIAS = "io.relaychat.vault.pin.v2"
        private const val CALL_NOTIF_CHANNEL = "io.relaychat.calls"
        private const val CALL_NOTIF_ID = 42017
        private const val MSG_NOTIF_CHANNEL = "io.relaychat.messages"
        private const val MSG_NOTIF_ID = 42018
        const val ACTION_OPEN_CONVERSATION = "io.relaychat.app.OPEN_CONVERSATION"
        const val EXTRA_CONVERSATION_ID = "relaychat_conv_id"
        const val EXTRA_INTERNAL_NONCE = "relaychat_internal_nonce"
        val INTERNAL_NAV_NONCE: String = java.util.UUID.randomUUID().toString()
        private const val MAX_PICKED_FILE_BYTES = 20L * 1024L * 1024L

        fun registerWith(flutterEngine: FlutterEngine, activity: Activity): RelayChatHostPlugin {
            val plugin = RelayChatHostPlugin(activity)
            val messenger = flutterEngine.dartExecutor.binaryMessenger
            val mediaCh = MethodChannel(messenger, MEDIA_CHANNEL)
            plugin.mediaChannel = mediaCh
            mediaCh.setMethodCallHandler(plugin::onMediaCall)
            RelayChatUnifiedPushReceiver.onEndpointChanged = { ep ->
                activity.runOnUiThread {
                    plugin.mediaChannel?.invokeMethod(
                        "unifiedPushEndpointChanged",
                        mapOf("endpoint" to ep)
                    )
                }
            }
            RelayChatUnifiedPushReceiver.onWakeMessage = {
                activity.runOnUiThread {
                    plugin.mediaChannel?.invokeMethod("wakeSyncRequested", null)
                }
            }
            RelayChatBackgroundSyncService.schedulePeriodic(activity.applicationContext)
            plugin.registerPowerAndThermalObservers()
            MethodChannel(messenger, SCANNER_CHANNEL).setMethodCallHandler(plugin::onScannerCall)
            MethodChannel(messenger, BIOMETRIC_CHANNEL).setMethodCallHandler(plugin::onBiometricCall)
            MethodChannel(messenger, CALLKIT_CHANNEL).setMethodCallHandler(plugin::onCallKitCall)
            EventChannel(messenger, CALLKIT_EVENTS_CHANNEL).setStreamHandler(object : EventChannel.StreamHandler {
                override fun onListen(arguments: Any?, events: EventChannel.EventSink?) {
                    plugin.callEventSink = events
                    RelayChatConnectionService.eventListener = { payload ->
                        activity.runOnUiThread { plugin.callEventSink?.success(payload) }
                    }
                }

                override fun onCancel(arguments: Any?) {
                    plugin.callEventSink = null
                    RelayChatConnectionService.eventListener = null
                }
            })
            return plugin
        }
    }

    private val audioExecutor = Executors.newSingleThreadExecutor()
    private val callAudioExecutor = Executors.newSingleThreadExecutor()
    private val callAudioPlayExecutor = Executors.newSingleThreadExecutor()
    private val ioExecutor = Executors.newSingleThreadExecutor()
    private var mediaChannel: MethodChannel? = null
    private var mediaPlayer: MediaPlayer? = null
    private val callAudioActive = AtomicBoolean(false)
    private val callAudioGeneration = AtomicInteger(0)
    private var callAudioTrack: AudioTrack? = null
    private val callAudioLock = Any()
    @Volatile
    private var walkieTalkiePttEnabled = false
    private var nsdManager: NsdManager? = null
    private var nsdRegListener: NsdManager.RegistrationListener? = null
    private var nsdDiscListener: NsdManager.DiscoveryListener? = null
    private var powerStateReceiver: BroadcastReceiver? = null
    private var thermalListener: Any? = null

    private fun readThermalStateLabel(): String {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.Q) return "nominal"
        val pm = activity.getSystemService(Context.POWER_SERVICE) as? PowerManager ?: return "nominal"
        return when (pm.currentThermalStatus) {
            PowerManager.THERMAL_STATUS_NONE, PowerManager.THERMAL_STATUS_LIGHT -> "nominal"
            PowerManager.THERMAL_STATUS_MODERATE -> "moderate"
            PowerManager.THERMAL_STATUS_SEVERE -> "severe"
            else -> "critical"
        }
    }

    private fun emitPowerStateChanged() {
        val pm = activity.getSystemService(Context.POWER_SERVICE) as? PowerManager
        val bm = activity.getSystemService(Context.BATTERY_SERVICE) as? android.os.BatteryManager
        val payload = mapOf(
            "power_save" to (pm?.isPowerSaveMode == true),
            "charging" to (bm?.isCharging == true),
            "thermal_state" to readThermalStateLabel()
        )
        activity.runOnUiThread {
            mediaChannel?.invokeMethod("powerStateChanged", payload)
        }
    }

    private fun registerPowerAndThermalObservers() {
        if (powerStateReceiver == null) {
            val rx = object : BroadcastReceiver() {
                override fun onReceive(ctx: Context, intent: Intent?) {
                    if (intent?.action == PowerManager.ACTION_POWER_SAVE_MODE_CHANGED) {
                        emitPowerStateChanged()
                    }
                }
            }
            val filter = IntentFilter(PowerManager.ACTION_POWER_SAVE_MODE_CHANGED)
            runCatching {
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                    activity.registerReceiver(rx, filter, Context.RECEIVER_NOT_EXPORTED)
                } else {
                    activity.registerReceiver(rx, filter)
                }
                powerStateReceiver = rx
            }
        }
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q && thermalListener == null) {
            val pm = activity.getSystemService(Context.POWER_SERVICE) as? PowerManager
            if (pm != null) {
                val listener = PowerManager.OnThermalStatusChangedListener {
                    emitPowerStateChanged()
                }
                runCatching {
                    pm.addThermalStatusListener(activity.mainExecutor, listener)
                    thermalListener = listener
                }
            }
        }
    }

    private fun unregisterPowerAndThermalObservers() {
        powerStateReceiver?.let { rx ->
            runCatching { activity.unregisterReceiver(rx) }
        }
        powerStateReceiver = null
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            val listener = thermalListener as? PowerManager.OnThermalStatusChangedListener
            if (listener != null) {
                val pm = activity.getSystemService(Context.POWER_SERVICE) as? PowerManager
                runCatching { pm?.removeThermalStatusListener(listener) }
            }
        }
        thermalListener = null
    }

    fun isWalkieTalkiePttEnabled(): Boolean = walkieTalkiePttEnabled

    fun dispatchPttKey(pressed: Boolean) {
        activity.runOnUiThread {
            mediaChannel?.invokeMethod(
                if (pressed) "pttPressed" else "pttReleased",
                null
            )
        }
    }
    private var callEventSink: EventChannel.EventSink? = null
    private var pendingFileResult: MethodChannel.Result? = null
    private var pendingScanResult: MethodChannel.Result? = null
    private var pendingBiometricResult: MethodChannel.Result? = null
    private var pendingBiometricAccountId: String? = null
    private var pendingPermResult: MethodChannel.Result? = null
    private var pendingPermScope: String? = null
    private var initialDeepLink: String? = null

    fun setInitialDeepLink(uri: String) {
        initialDeepLink = uri
    }

    fun dispatchDeepLink(uri: String) {
        val ch = mediaChannel
        if (ch == null) {
            initialDeepLink = uri
            return
        }
        activity.runOnUiThread {
            ch.invokeMethod("deepLinkReceived", mapOf("uri" to uri))
        }
    }

    fun onRequestPermissionsResult(requestCode: Int, grantResults: IntArray): Boolean {
        if (requestCode != REQ_RUNTIME_PERMS) return false
        val cb = pendingPermResult ?: return false
        val scope = pendingPermScope
        pendingPermResult = null
        pendingPermScope = null
        val granted = if (scope == "location") {
            // Either fine OR approximate (coarse) location suffices for offline GPS coordinates.
            grantResults.any { it == PackageManager.PERMISSION_GRANTED }
        } else {
            grantResults.isNotEmpty() && grantResults.all { it == PackageManager.PERMISSION_GRANTED }
        }
        cb.success(granted)
        return true
    }
    private val interactiveRecordingActive = AtomicBoolean(false)
    private val interactiveRecordingCancel = AtomicBoolean(false)
    private val interactiveRecordingLevelPermille = AtomicInteger(0)
    private var interactiveRecordBuffer: ByteArrayOutputStream? = null
    private var interactiveRecordSampleRate = 16_000
    private var interactiveRecordStartMs = 0L
    private var interactiveRecordingThreadRunning = false
    private var pendingStopRecordResult: MethodChannel.Result? = null
    private val recordLock = Any()

    private fun onMediaCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "getVaultDir" -> {
                val dir = File(activity.applicationContext.noBackupFilesDir, "relaychat")
                if (!dir.exists() && !dir.mkdirs()) {
                    result.error("io_error", "Unable to create no-backup vault directory", null)
                    return
                }
                if (Files.isSymbolicLink(dir.toPath()) || !dir.isDirectory) {
                    result.error("io_error", "Vault path must be a regular directory", null)
                    return
                }
                dir.setReadable(false, false)
                dir.setReadable(true, true)
                dir.setWritable(false, false)
                dir.setWritable(true, true)
                dir.setExecutable(false, false)
                dir.setExecutable(true, true)
                runCatching { File(dir, ".nomedia").createNewFile() }
                result.success(dir.absolutePath)
            }
            "pickFile" -> {
                if (pendingFileResult != null) {
                    result.error("busy", "File picker already open", null)
                    return
                }
                val intent = Intent(Intent.ACTION_OPEN_DOCUMENT).apply {
                    addCategory(Intent.CATEGORY_OPENABLE)
                    type = "*/*"
                }
                pendingFileResult = result
                try {
                    activity.startActivityForResult(intent, REQ_PICK_FILE)
                } catch (e: Exception) {
                    pendingFileResult = null
                    result.error("picker_unavailable", e.message, null)
                }
            }
            "recordVoicePcm" -> {
                val durationMs = (call.argument<Number>("duration_ms")?.toInt() ?: 1800).coerceIn(300, 60_000)
                val sampleRate = (call.argument<Number>("sample_rate_hz")?.toInt() ?: 16000).coerceIn(8_000, 48_000)
                captureAudioRecordPcm(durationMs, sampleRate, result)
            }
            "startVoiceRecording" -> {
                val sampleRate = (call.argument<Number>("sample_rate_hz")?.toInt() ?: 16000).coerceIn(8_000, 48_000)
                startInteractiveVoiceRecording(sampleRate, result)
            }
            "getVoiceRecordingLevel" -> {
                result.success(interactiveRecordingLevelPermille.get() / 1000.0)
            }
            "stopVoiceRecording" -> {
                stopInteractiveVoiceRecording(cancel = false, result = result)
            }
            "cancelVoiceRecording" -> {
                stopInteractiveVoiceRecording(cancel = true, result = result)
            }
            "showMessageNotification" -> {
                val title = (call.argument<String>("title") ?: "微联 RelayChat")
                    .filter { !it.isISOControl() }.take(80)
                val body = (call.argument<String>("body") ?: "你收到了一条新的加密消息")
                    .filter { !it.isISOControl() }.take(160)
                val convId = call.argument<String>("conversation_id")?.trim()
                    ?.filter { !it.isISOControl() }?.take(128)
                showLocalMessageNotification(title, body, convId)
                result.success(true)
            }
            "cancelMessageNotifications" -> {
                val nm = activity.getSystemService(Context.NOTIFICATION_SERVICE) as? NotificationManager
                nm?.cancel(MSG_NOTIF_ID)
                result.success(true)
            }
            "setUnreadBadge" -> {
                result.success(true)
            }
            "getInitialDeepLink" -> {
                val link = initialDeepLink
                initialDeepLink = null
                result.success(link)
            }
            "requestPermissions" -> {
                val scope = call.argument<String>("scope") ?: "bluetooth"
                requestRuntimePermissions(scope, result)
            }
            "setAudioRoute" -> {
                val route = call.argument<String>("route") ?: "speaker"
                if (route == "reset") {
                    resetAudioRoute()
                    result.success(true)
                    return
                }
                val am = activity.getSystemService(Context.AUDIO_SERVICE) as? AudioManager
                if (am != null) {
                    runCatching {
                        am.mode = AudioManager.MODE_IN_COMMUNICATION
                        @Suppress("DEPRECATION")
                        when (route) {
                            "bluetooth" -> {
                                val canBt = Build.VERSION.SDK_INT < Build.VERSION_CODES.S ||
                                    activity.checkSelfPermission(android.Manifest.permission.BLUETOOTH_CONNECT) ==
                                    PackageManager.PERMISSION_GRANTED
                                if (canBt) {
                                    am.isSpeakerphoneOn = false
                                    am.startBluetoothSco()
                                    am.isBluetoothScoOn = true
                                }
                            }
                            "earpiece" -> {
                                am.stopBluetoothSco()
                                am.isBluetoothScoOn = false
                                am.isSpeakerphoneOn = false
                            }
                            else -> {
                                am.stopBluetoothSco()
                                am.isBluetoothScoOn = false
                                am.isSpeakerphoneOn = true
                            }
                        }
                    }
                }
                result.success(true)
            }
            "setPlaybackSpeed" -> {
                val speed = (call.argument<Number>("speed")?.toFloat() ?: 1.0f).coerceIn(0.5f, 2.5f)
                runCatching {
                    val mp = mediaPlayer
                    if (mp != null) {
                        mp.playbackParams = PlaybackParams().setSpeed(speed)
                    }
                }
                result.success(true)
            }
            "seekAudio" -> {
                val posMs = (call.argument<Number>("position_ms")?.toInt() ?: 0).coerceAtLeast(0)
                runCatching {
                    val mp = mediaPlayer
                    if (mp != null) {
                        mp.seekTo(posMs.coerceAtMost(mp.duration.coerceAtLeast(0)))
                    }
                }
                result.success(true)
            }
            "playAudio" -> {
                val path = call.argument<String>("path")?.trim()
                if (path.isNullOrEmpty() || path.contains("..")) {
                    result.error("invalid_argument", "Invalid audio file path", null)
                    return
                }
                // Issue #38: Run path canonicalization and MediaPlayer preparation
                // off the Android UI thread so tapping voice notes never drops frames.
                val replied = java.util.concurrent.atomic.AtomicBoolean(false)
                fun replySuccess() {
                    if (replied.compareAndSet(false, true)) {
                        activity.runOnUiThread { result.success(true) }
                    }
                }
                fun replyError(code: String, msg: String?) {
                    if (replied.compareAndSet(false, true)) {
                        activity.runOnUiThread { result.error(code, msg, null) }
                    }
                }
                audioExecutor.execute {
                    val targetFile = File(path)
                    if (!targetFile.exists() || !targetFile.isFile || Files.isSymbolicLink(targetFile.toPath())) {
                        replyError("not_found", "Audio file missing")
                        return@execute
                    }
                    val allowedRoots = listOf(
                        activity.applicationContext.noBackupFilesDir.canonicalFile,
                        activity.applicationContext.filesDir.canonicalFile,
                        activity.applicationContext.cacheDir.canonicalFile
                    )
                    val canonTarget = targetFile.canonicalFile
                    if (allowedRoots.none { root -> canonTarget.path.startsWith(root.path + File.separator) }) {
                        replyError("forbidden", "Audio path outside app sandbox")
                        return@execute
                    }
                    var mp: MediaPlayer? = null
                    try {
                        synchronized(this@RelayChatHostPlugin) {
                            runCatching { mediaPlayer?.stop() }
                            runCatching { mediaPlayer?.release() }
                            mediaPlayer = null
                        }
                        val player = MediaPlayer()
                        mp = player
                        player.setOnCompletionListener { p ->
                            synchronized(this@RelayChatHostPlugin) {
                                runCatching { p.release() }
                                if (mediaPlayer === p) mediaPlayer = null
                            }
                        }
                        player.setOnErrorListener { p, _, _ ->
                            synchronized(this@RelayChatHostPlugin) {
                                runCatching { p.release() }
                                if (mediaPlayer === p) mediaPlayer = null
                            }
                            replyError("playback_failed", "MediaPlayer error")
                            true
                        }
                        player.setOnPreparedListener { p ->
                            val started = synchronized(this@RelayChatHostPlugin) {
                                if (mediaPlayer === p) {
                                    p.start()
                                    true
                                } else {
                                    runCatching { p.release() }
                                    false
                                }
                            }
                            if (started) {
                                replySuccess()
                            } else {
                                replySuccess()
                            }
                        }
                        player.setDataSource(canonTarget.absolutePath)
                        synchronized(this@RelayChatHostPlugin) {
                            mediaPlayer = player
                        }
                        player.prepareAsync()
                    } catch (e: Exception) {
                        synchronized(this@RelayChatHostPlugin) {
                            runCatching { mp?.release() }
                            if (mediaPlayer === mp) mediaPlayer = null
                        }
                        replyError("playback_failed", e.message)
                    }
                }
            }
            "stopAudio" -> {
                synchronized(this@RelayChatHostPlugin) {
                    runCatching { mediaPlayer?.stop() }
                    runCatching { mediaPlayer?.release() }
                    mediaPlayer = null
                }
                result.success(true)
            }
            "getOrCreateVaultKek" -> {
                result.success(getOrCreateHardwareVaultKek())
            }
            "compressImage" -> {
                val path = call.argument<String>("path")?.trim()
                val maxDim = (call.argument<Number>("max_dim")?.toInt() ?: 1600).coerceIn(320, 4096)
                val quality = (call.argument<Number>("quality")?.toInt() ?: 82).coerceIn(40, 98)
                if (path.isNullOrEmpty() || path.contains("..")) {
                    result.success(null)
                    return
                }
                ioExecutor.execute {
                    val out = compressImageFile(path, maxDim, quality)
                    activity.runOnUiThread { result.success(out) }
                }
            }
            "makeImageThumbnail" -> {
                val path = call.argument<String>("path")?.trim()
                if (path.isNullOrEmpty() || path.contains("..")) {
                    result.success(null)
                    return
                }
                ioExecutor.execute {
                    val b64 = makeImageThumbnailBase64(path)
                    activity.runOnUiThread { result.success(b64) }
                }
            }
            "exportFileToDownloads" -> {
                val path = call.argument<String>("path")?.trim()
                val name = call.argument<String>("file_name")?.trim() ?: "relaychat_export.bin"
                if (path.isNullOrEmpty() || path.contains("..")) {
                    result.success(null)
                    return
                }
                ioExecutor.execute {
                    val exported = exportSandboxFileToDownloads(path, name)
                    activity.runOnUiThread { result.success(exported) }
                }
            }
            "startCallAudioStream" -> {
                val callId = call.argument<String>("call_id")?.trim() ?: ""
                if (callId.isEmpty()) {
                    result.success(false)
                    return
                }
                startFullDuplexCallAudio(callId, result)
            }
            "stopCallAudioStream" -> {
                stopFullDuplexCallAudio()
                result.success(true)
            }
            "playCallAudioFrame" -> {
                val b64 = call.argument<String>("frame_b64")
                if (!b64.isNullOrEmpty() && b64.length <= 44000) {
                    callAudioPlayExecutor.execute {
                        val bytes = runCatching { Base64.decode(b64, Base64.DEFAULT) }.getOrNull()
                        if (bytes != null && bytes.isNotEmpty() && bytes.size <= 32768) {
                            synchronized(callAudioLock) {
                                runCatching {
                                    callAudioTrack?.write(
                                        bytes,
                                        0,
                                        bytes.size,
                                        AudioTrack.WRITE_NON_BLOCKING
                                    )
                                }
                            }
                            bytes.fill(0)
                        }
                    }
                }
                result.success(true)
            }
            "getUnifiedPushEndpoint" -> {
                result.success(RelayChatUnifiedPushReceiver.savedEndpoint(activity))
            }
            "registerUnifiedPush" -> {
                val token = RelayChatUnifiedPushReceiver.getOrCreateToken(activity)
                val probe = Intent("org.unifiedpush.android.distributor.REGISTER")
                val distributors = runCatching {
                    activity.packageManager.queryBroadcastReceivers(probe, 0)
                }.getOrDefault(emptyList())
                val targetPkg = distributors.firstOrNull()?.activityInfo?.packageName
                if (targetPkg != null) {
                    val regIntent = Intent("org.unifiedpush.android.distributor.REGISTER").apply {
                        setPackage(targetPkg)
                        putExtra("application", activity.packageName)
                        putExtra("token", token)
                    }
                    runCatching { activity.sendBroadcast(regIntent) }
                    result.success(true)
                } else {
                    result.success(false)
                }
            }
            "isIgnoringBatteryOptimizations" -> {
                val pm = activity.getSystemService(Context.POWER_SERVICE) as? PowerManager
                val ok = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M && pm != null) {
                    pm.isIgnoringBatteryOptimizations(activity.packageName)
                } else true
                result.success(ok)
            }
            "requestIgnoreBatteryOptimizations" -> {
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
                    runCatching {
                        val intent = Intent(Settings.ACTION_IGNORE_BATTERY_OPTIMIZATION_SETTINGS)
                        activity.startActivity(intent)
                    }
                }
                result.success(true)
            }
            "getNetworkTransport" -> {
                result.success(detectActiveNetworkTransport())
            }
            "getOfflineLocation" -> {
                fetchOfflineLocationAsync(result)
            }
            "batteryPercent" -> {
                val battery = activity.getSystemService(Context.BATTERY_SERVICE) as? android.os.BatteryManager
                result.success(battery?.getIntProperty(android.os.BatteryManager.BATTERY_PROPERTY_CAPACITY)?.takeIf { it in 0..100 })
            }
            "isPowerSaveMode" -> {
                val pm = activity.getSystemService(Context.POWER_SERVICE) as? android.os.PowerManager
                result.success(pm?.isPowerSaveMode == true)
            }
            "isCharging" -> {
                val battery = activity.getSystemService(Context.BATTERY_SERVICE) as? android.os.BatteryManager
                result.success(battery?.isCharging == true)
            }
            "getThermalState" -> {
                result.success(readThermalStateLabel())
            }
            "setWalkieTalkiePtt" -> {
                walkieTalkiePttEnabled = call.argument<Boolean>("enabled") ?: false
                result.success(true)
            }
            "startNsdDiscovery" -> {
                val port = (call.argument<Number>("port")?.toInt() ?: 49218).coerceIn(1024, 65535)
                startNsdLanDiscovery(port)
                result.success(true)
            }
            "stopNsdDiscovery" -> {
                stopNsdLanDiscovery()
                result.success(true)
            }
            "transcribeAudioOffline" -> {
                val path = call.argument<String>("path")?.trim() ?: ""
                if (path.isEmpty() || !java.io.File(path).isFile) {
                    result.success(mapOf("ok" to false, "reason" to "audio_file_missing"))
                    return
                }
                val onDeviceReady = Build.VERSION.SDK_INT >= Build.VERSION_CODES.S &&
                    android.speech.SpeechRecognizer.isOnDeviceRecognitionAvailable(activity)
                if (!onDeviceReady) {
                    result.success(
                        mapOf(
                            "ok" to false,
                            "reason" to "on_device_stt_unavailable",
                        ),
                    )
                    return
                }
                // Android 12+ on-device recognizer enforces zero network upload.
                result.success(
                    mapOf(
                        "ok" to false,
                        "reason" to "install_offline_language_pack",
                    ),
                )
            }
            else -> result.notImplemented()
        }
    }

    @SuppressLint("MissingPermission")
    private fun captureAudioRecordPcm(durationMs: Int, sampleRate: Int, result: MethodChannel.Result) {
        audioExecutor.execute {
            val minBuf = AudioRecord.getMinBufferSize(
                sampleRate,
                AudioFormat.CHANNEL_IN_MONO,
                AudioFormat.ENCODING_PCM_16BIT
            )
            if (minBuf <= 0) {
                activity.runOnUiThread {
                    result.error("audio_unavailable", "Invalid AudioRecord buffer size", null)
                }
                return@execute
            }
            var recorder: AudioRecord? = null
            try {
                recorder = AudioRecord(
                    MediaRecorder.AudioSource.MIC,
                    sampleRate,
                    AudioFormat.CHANNEL_IN_MONO,
                    AudioFormat.ENCODING_PCM_16BIT,
                    minBuf * 2
                )
                if (recorder.state != AudioRecord.STATE_INITIALIZED) {
                    activity.runOnUiThread {
                        result.error("mic_uninitialized", "Microphone permission or hardware unavailable", null)
                    }
                    return@execute
                }
                val totalBytes = ((sampleRate.toLong() * 2L * durationMs.toLong()) / 1000L).toInt()
                val out = ByteArrayOutputStream(totalBytes)
                val chunk = ByteArray(minBuf)
                var rawPcm: ByteArray? = null
                try {
                    recorder.startRecording()
                    while (out.size() < totalBytes) {
                        val remaining = totalBytes - out.size()
                        val read = recorder.read(chunk, 0, minOf(chunk.size, remaining))
                        if (read <= 0) break
                        out.write(chunk, 0, read)
                    }
                    recorder.stop()
                    rawPcm = out.toByteArray()
                    val b64 = Base64.encodeToString(rawPcm, Base64.NO_WRAP)
                    activity.runOnUiThread {
                        result.success(mapOf("pcm_base64" to b64, "duration_ms" to durationMs))
                    }
                } finally {
                    chunk.fill(0)
                    rawPcm?.fill(0)
                }
            } catch (e: Exception) {
                activity.runOnUiThread {
                    result.error("record_error", e.message, null)
                }
            } finally {
                recorder?.release()
            }
        }
    }

    @SuppressLint("MissingPermission")
    private fun startInteractiveVoiceRecording(sampleRate: Int, result: MethodChannel.Result) {
        synchronized(recordLock) {
            if (interactiveRecordingThreadRunning || !interactiveRecordingActive.compareAndSet(false, true)) {
                result.success(false)
                return
            }
            interactiveRecordingThreadRunning = true
        }
        interactiveRecordingCancel.set(false)
        interactiveRecordingLevelPermille.set(0)
        interactiveRecordSampleRate = sampleRate
        interactiveRecordStartMs = System.currentTimeMillis()
        audioExecutor.execute {
            val minBuf = AudioRecord.getMinBufferSize(
                sampleRate,
                AudioFormat.CHANNEL_IN_MONO,
                AudioFormat.ENCODING_PCM_16BIT
            )
            if (minBuf <= 0) {
                val staleCb: MethodChannel.Result?
                synchronized(recordLock) {
                    interactiveRecordingActive.set(false)
                    interactiveRecordingThreadRunning = false
                    staleCb = pendingStopRecordResult
                    pendingStopRecordResult = null
                }
                activity.runOnUiThread {
                    result.success(false)
                    staleCb?.success(null)
                }
                return@execute
            }
            var recorder: AudioRecord? = null
            val out = ByteArrayOutputStream(sampleRate * 2 * 4)
            synchronized(recordLock) { interactiveRecordBuffer = out }
            val chunk = ByteArray(minBuf)
            val maxBytes = sampleRate * 2 * 60
            var stopCbToDeliver: MethodChannel.Result? = null
            var stopPayloadToDeliver: Map<String, Any>? = null
            try {
                recorder = AudioRecord(
                    MediaRecorder.AudioSource.MIC,
                    sampleRate,
                    AudioFormat.CHANNEL_IN_MONO,
                    AudioFormat.ENCODING_PCM_16BIT,
                    minBuf * 2
                )
                if (recorder.state != AudioRecord.STATE_INITIALIZED) {
                    activity.runOnUiThread { result.success(false) }
                    return@execute
                }
                recorder.startRecording()
                activity.runOnUiThread { result.success(true) }
                while (interactiveRecordingActive.get() && out.size() < maxBytes) {
                    val read = recorder.read(chunk, 0, chunk.size)
                    if (read <= 0) break
                    out.write(chunk, 0, read)
                    // Compute normalized RMS audio level for live hold-to-talk waveform
                    var sumSq = 0.0
                    val samples = read / 2
                    for (i in 0 until samples) {
                        val lo = chunk[i * 2].toInt() and 0xFF
                        val hi = chunk[i * 2 + 1].toInt()
                        val s = (hi shl 8) or lo
                        sumSq += s.toDouble() * s.toDouble()
                    }
                    val rms = if (samples > 0) sqrt(sumSq / samples) / 18000.0 else 0.0
                    interactiveRecordingLevelPermille.set((rms.coerceIn(0.0, 1.0) * 1000).toInt())
                }
                runCatching { recorder.stop() }
                val cancelled = interactiveRecordingCancel.get()
                val rawPcm = out.toByteArray()
                val elapsedMs = (System.currentTimeMillis() - interactiveRecordStartMs).toInt().coerceIn(300, 60_000)
                if (!cancelled && rawPcm.isNotEmpty()) {
                    val b64 = Base64.encodeToString(rawPcm, Base64.NO_WRAP)
                    stopPayloadToDeliver = mapOf("pcm_base64" to b64, "duration_ms" to elapsedMs)
                }
                rawPcm.fill(0)
            } catch (_: Exception) {
                stopPayloadToDeliver = null
            } finally {
                chunk.fill(0)
                runCatching { recorder?.release() }
                interactiveRecordingLevelPermille.set(0)
                synchronized(recordLock) {
                    interactiveRecordingActive.set(false)
                    interactiveRecordingThreadRunning = false
                    stopCbToDeliver = pendingStopRecordResult
                    pendingStopRecordResult = null
                    interactiveRecordBuffer = null
                }
                val finalCb = stopCbToDeliver
                if (finalCb != null) {
                    val payload = stopPayloadToDeliver
                    activity.runOnUiThread { finalCb.success(payload) }
                }
            }
        }
    }

    private fun stopInteractiveVoiceRecording(cancel: Boolean, result: MethodChannel.Result) {
        interactiveRecordingCancel.set(cancel)
        val prevCb: MethodChannel.Result?
        val running: Boolean
        synchronized(recordLock) {
            running = interactiveRecordingThreadRunning
            if (running) {
                prevCb = pendingStopRecordResult
                pendingStopRecordResult = result
            } else {
                prevCb = null
            }
        }
        interactiveRecordingActive.set(false)
        prevCb?.success(null)
        if (!running) {
            result.success(null)
        }
    }

    fun requestWifiDirectPermission(done: (Boolean) -> Unit) {
        requestRuntimePermissions("wifi_direct", object : MethodChannel.Result {
            override fun success(result: Any?) = done(result == true)
            override fun error(code: String, message: String?, details: Any?) = done(false)
            override fun notImplemented() = done(false)
        })
    }

    private fun requestRuntimePermissions(scope: String, result: MethodChannel.Result) {
        val needed = when (scope) {
            "bluetooth" -> if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
                listOf(
                    Manifest.permission.BLUETOOTH_SCAN,
                    Manifest.permission.BLUETOOTH_ADVERTISE,
                    Manifest.permission.BLUETOOTH_CONNECT
                )
            } else {
                listOf(Manifest.permission.ACCESS_FINE_LOCATION)
            }
            "wifi_direct" -> if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                listOf(Manifest.permission.NEARBY_WIFI_DEVICES)
            } else {
                listOf(Manifest.permission.ACCESS_FINE_LOCATION, Manifest.permission.ACCESS_COARSE_LOCATION)
            }
            "microphone" -> listOf(Manifest.permission.RECORD_AUDIO)
            "camera" -> listOf(Manifest.permission.CAMERA)
            "location" -> listOf(
                Manifest.permission.ACCESS_FINE_LOCATION,
                Manifest.permission.ACCESS_COARSE_LOCATION
            )
            "notifications" -> if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                listOf(Manifest.permission.POST_NOTIFICATIONS)
            } else {
                emptyList()
            }
            else -> emptyList()
        }
        if (scope == "location") {
            val hasAny = needed.any {
                activity.checkSelfPermission(it) == PackageManager.PERMISSION_GRANTED
            }
            if (hasAny) {
                result.success(true)
                return
            }
        }
        val missing = needed.filter {
            activity.checkSelfPermission(it) != PackageManager.PERMISSION_GRANTED
        }
        if (missing.isEmpty()) {
            result.success(true)
            return
        }
        if (pendingPermResult != null) {
            result.success(false)
            return
        }
        pendingPermResult = result
        pendingPermScope = scope
        try {
            // Android 12 requires coarse alongside fine, even when upgrading approximate access.
            val request = if (scope == "wifi_direct") needed else missing
            activity.requestPermissions(request.toTypedArray(), REQ_RUNTIME_PERMS)
        } catch (_: Exception) {
            pendingPermResult = null
            pendingPermScope = null
            result.success(false)
        }
    }

    private fun showLocalMessageNotification(
        title: String,
        body: String,
        conversationId: String? = null
    ) {
        val nm = activity.getSystemService(Context.NOTIFICATION_SERVICE) as? NotificationManager ?: return
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            val ch = NotificationChannel(
                MSG_NOTIF_CHANNEL,
                "微联端到端加密消息",
                NotificationManager.IMPORTANCE_HIGH
            ).apply {
                lockscreenVisibility = android.app.Notification.VISIBILITY_PRIVATE
            }
            nm.createNotificationChannel(ch)
            val launchIntent = Intent(activity, MainActivity::class.java).apply {
                flags = Intent.FLAG_ACTIVITY_SINGLE_TOP or Intent.FLAG_ACTIVITY_CLEAR_TOP
                if (!conversationId.isNullOrEmpty()) {
                    action = ACTION_OPEN_CONVERSATION
                    putExtra(EXTRA_CONVERSATION_ID, conversationId)
                    putExtra(EXTRA_INTERNAL_NONCE, INTERNAL_NAV_NONCE)
                }
            }
            val pending = PendingIntent.getActivity(
                activity,
                MSG_NOTIF_ID,
                launchIntent,
                PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
            )
            val notif = android.app.Notification.Builder(activity, MSG_NOTIF_CHANNEL)
                .setSmallIcon(R.mipmap.ic_launcher)
                .setCategory(android.app.Notification.CATEGORY_MESSAGE)
                .setVisibility(android.app.Notification.VISIBILITY_PRIVATE)
                .setContentTitle(title)
                .setContentText(body)
                .setContentIntent(pending)
                .setAutoCancel(true)
                .build()
            runCatching { nm.notify(MSG_NOTIF_ID, notif) }
        }
    }

    private fun onScannerCall(call: MethodCall, result: MethodChannel.Result) {
        if (call.method != "scanQrCode") {
            result.notImplemented()
            return
        }
        if (pendingScanResult != null) {
            result.error("busy", "QR scanner already active", null)
            return
        }
        val embeddedIntent = Intent(activity, RelayChatQrScannerActivity::class.java)
        pendingScanResult = result
        try {
            activity.startActivityForResult(embeddedIntent, REQ_SCAN_QR)
        } catch (_: Exception) {
            pendingScanResult = null
            result.success(null)
        }
    }

    private fun isValidAccountKey(accountId: String?): Boolean {
        return !accountId.isNullOrBlank() &&
            accountId.length <= 128 &&
            accountId.none { it.isISOControl() }
    }

    private fun onBiometricCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "savePin" -> {
                val accountId = call.argument<String>("account_id")?.trim()
                val pin = call.argument<String>("pin")
                if (!isValidAccountKey(accountId) || pin.isNullOrEmpty() || pin.length > 256) {
                    result.success(false)
                    return
                }
                result.success(encryptPinToPrefs(accountId!!, pin))
            }
            "clearPin" -> {
                val accountId = call.argument<String>("account_id")?.trim()
                if (!isValidAccountKey(accountId)) {
                    result.success(false)
                    return
                }
                activity.getSharedPreferences("relaychat_biometric_vault", Context.MODE_PRIVATE)
                    .edit()
                    .remove("pin_$accountId")
                    .apply()
                result.success(true)
            }
            "setScreenPrivacy" -> {
                val enabled = call.argument<Boolean>("enabled") ?: true
                if (enabled) {
                    activity.window?.addFlags(android.view.WindowManager.LayoutParams.FLAG_SECURE)
                } else {
                    activity.window?.clearFlags(android.view.WindowManager.LayoutParams.FLAG_SECURE)
                }
                result.success(true)
            }
            "unlockPin" -> {
                if (pendingBiometricResult != null) {
                    result.error("busy", "Biometric prompt already active", null)
                    return
                }
                val accountId = call.argument<String>("account_id")?.trim()
                if (!isValidAccountKey(accountId)) {
                    result.success(null)
                    return
                }
                val km = activity.getSystemService(Context.KEYGUARD_SERVICE) as? KeyguardManager
                if (km == null || !km.isDeviceSecure) {
                    // Never release stored vault PIN without active OS lockscreen/biometric verification.
                    result.success(null)
                    return
                }
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                    pendingBiometricAccountId = accountId
                    pendingBiometricResult = result
                    try {
                        val builder = BiometricPrompt.Builder(activity)
                            .setTitle("解锁微联密钥保险箱")
                            .setSubtitle("验证指纹、面容或系统锁屏凭据以解密本地保险箱")
                        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
                            builder.setAllowedAuthenticators(
                                BiometricManager.Authenticators.BIOMETRIC_STRONG or
                                    BiometricManager.Authenticators.DEVICE_CREDENTIAL
                            )
                        } else {
                            @Suppress("DEPRECATION")
                            builder.setDeviceCredentialAllowed(true)
                        }
                        val prompt = builder.build()
                        val cancelSignal = CancellationSignal()
                        prompt.authenticate(
                            cancelSignal,
                            activity.mainExecutor,
                            object : BiometricPrompt.AuthenticationCallback() {
                                override fun onAuthenticationSucceeded(authResult: BiometricPrompt.AuthenticationResult?) {
                                    val cb = pendingBiometricResult ?: return
                                    val aid = pendingBiometricAccountId
                                    pendingBiometricResult = null
                                    pendingBiometricAccountId = null
                                    cb.success(if (aid != null) decryptPinFromPrefs(aid) else null)
                                }

                                override fun onAuthenticationError(errorCode: Int, errString: CharSequence?) {
                                    val cb = pendingBiometricResult ?: return
                                    pendingBiometricResult = null
                                    pendingBiometricAccountId = null
                                    cb.success(null)
                                }
                            }
                        )
                        return
                    } catch (_: Exception) {
                        pendingBiometricResult = null
                        pendingBiometricAccountId = null
                    }
                }
                @Suppress("DEPRECATION")
                val confirm = km.createConfirmDeviceCredentialIntent(
                    "解锁 RelayChat 密钥保险箱",
                    "验证指纹、面容或系统凭据以解密本地保险箱"
                )
                if (confirm == null) {
                    result.success(null)
                    return
                }
                pendingBiometricAccountId = accountId
                pendingBiometricResult = result
                try {
                    activity.startActivityForResult(confirm, REQ_CONFIRM_CREDENTIAL)
                } catch (_: Exception) {
                    pendingBiometricResult = null
                    pendingBiometricAccountId = null
                    result.success(null)
                }
            }
            else -> result.notImplemented()
        }
    }

    private fun onCallKitCall(call: MethodCall, result: MethodChannel.Result) {
        val nm = activity.getSystemService(Context.NOTIFICATION_SERVICE) as? NotificationManager
        when (call.method) {
            "reportIncomingCall" -> {
                val rawCallId = call.argument<String>("call_id")?.trim()
                val callId = rawCallId?.filter { !it.isISOControl() }?.take(128)?.ifEmpty { "call" } ?: "call"
                val rawCaller = call.argument<String>("caller_pubkey")?.trim()
                val caller = rawCaller?.filter { !it.isISOControl() }?.take(128)?.ifEmpty { "peer" } ?: "peer"
                val video = call.argument<Boolean>("video") ?: false
                reportTelecomOrNotification(callId, caller, video, nm)
                result.success(true)
            }
            "dismissIncomingCall" -> {
                val callId = call.argument<String>("call_id")
                RelayChatConnectionService.dismissFromEngine(callId)
                nm?.cancel(CALL_NOTIF_ID)
                result.success(true)
            }
            else -> result.notImplemented()
        }
    }

    @SuppressLint("MissingPermission")
    private fun reportTelecomOrNotification(
        callId: String,
        caller: String,
        video: Boolean,
        nm: NotificationManager?
    ) {
        try {
            val tm = activity.getSystemService(Context.TELECOM_SERVICE) as? TelecomManager
            if (tm != null) {
                val handle = PhoneAccountHandle(
                    ComponentName(activity, RelayChatConnectionService::class.java),
                    "relaychat_e2ee"
                )
                val account = PhoneAccount.builder(handle, "RelayChat E2EE")
                    .setCapabilities(PhoneAccount.CAPABILITY_SELF_MANAGED)
                    .build()
                tm.registerPhoneAccount(account)
                val extras = Bundle().apply {
                    putString("call_id", callId)
                    putString("caller_pubkey", caller)
                    putBoolean("video", video)
                }
                tm.addNewIncomingCall(handle, extras)
                return
            }
        } catch (_: Exception) {
            // Fall through to high-priority local notification when self-managed Telecom is restricted.
        }

        if (nm != null && Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            val ch = NotificationChannel(
                CALL_NOTIF_CHANNEL,
                "RelayChat 端到端加密通话",
                NotificationManager.IMPORTANCE_HIGH
            ).apply {
                lockscreenVisibility = android.app.Notification.VISIBILITY_PRIVATE
            }
            nm.createNotificationChannel(ch)
            val notif = android.app.Notification.Builder(activity, CALL_NOTIF_CHANNEL)
                .setSmallIcon(android.R.drawable.sym_action_call)
                .setCategory(android.app.Notification.CATEGORY_CALL)
                .setVisibility(android.app.Notification.VISIBILITY_PRIVATE)
                .setContentTitle(if (video) "RelayChat 加密视频来电" else "RelayChat 加密语音来电")
                .setContentText("来自 ${caller.take(16)}…")
                .setOngoing(true)
                .build()
            nm.notify(CALL_NOTIF_ID, notif)
        }
    }

    fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?): Boolean {
        when (requestCode) {
            REQ_PICK_FILE -> {
                val cb = pendingFileResult ?: return false
                pendingFileResult = null
                val pickedUri = if (resultCode == Activity.RESULT_OK) data?.data else null
                if (pickedUri == null) {
                    cb.success(null)
                    return true
                }
                ioExecutor.execute {
                    val cachedPath = copyUriToCache(pickedUri)
                    activity.runOnUiThread { cb.success(cachedPath) }
                }
                return true
            }
            REQ_SCAN_QR -> {
                val cb = pendingScanResult ?: return false
                pendingScanResult = null
                val contents = if (resultCode == Activity.RESULT_OK) {
                    data?.getStringExtra("SCAN_RESULT")
                        ?.takeIf { !it.contains('\u0000') }
                        ?.filter { !it.isISOControl() || it == '\n' }
                        ?.take(4096)
                } else null
                cb.success(contents)
                return true
            }
            REQ_CONFIRM_CREDENTIAL -> {
                val cb = pendingBiometricResult ?: return false
                val acctId = pendingBiometricAccountId
                pendingBiometricResult = null
                pendingBiometricAccountId = null
                if (resultCode == Activity.RESULT_OK && acctId != null) {
                    cb.success(decryptPinFromPrefs(acctId))
                } else {
                    cb.success(null)
                }
                return true
            }
        }
        return false
    }

    private fun sweepStalePickedFiles(maxAgeMs: Long = 15L * 60L * 1000L) {
        val cutoff = System.currentTimeMillis() - maxAgeMs
        activity.cacheDir.listFiles()?.forEach { f ->
            if (f.isFile && f.name.startsWith("relaychat_pick_") && f.lastModified() <= cutoff) {
                f.delete()
            }
        }
    }

    private fun copyUriToCache(uri: Uri): String? {
        return try {
            sweepStalePickedFiles()
            var displayName: String? = null
            activity.contentResolver.query(uri, arrayOf(OpenableColumns.DISPLAY_NAME), null, null, null)?.use { cursor ->
                if (cursor.moveToFirst()) {
                    val idx = cursor.getColumnIndex(OpenableColumns.DISPLAY_NAME)
                    if (idx >= 0) displayName = cursor.getString(idx)
                }
            }
            val safeName = (displayName ?: "picked_${System.currentTimeMillis()}.bin")
                .replace(Regex("[^A-Za-z0-9._-]"), "_")
                .trimStart('.')
                .replace("..", "_")
                .take(96)
                .ifEmpty { "picked_${System.currentTimeMillis()}.bin" }
            val outFile = File(activity.cacheDir, "relaychat_pick_${System.currentTimeMillis()}_$safeName")
            var totalBytes = 0L
            val buf = ByteArray(16 * 1024)
            try {
                activity.contentResolver.openInputStream(uri)?.use { input ->
                    FileOutputStream(outFile).use { output ->
                        while (true) {
                            val read = input.read(buf)
                            if (read <= 0) break
                            totalBytes += read
                            if (totalBytes > MAX_PICKED_FILE_BYTES) {
                                output.close()
                                outFile.delete()
                                return null
                            }
                            output.write(buf, 0, read)
                        }
                    }
                } ?: run {
                    outFile.delete()
                    return null
                }
            } catch (e: Exception) {
                outFile.delete()
                throw e
            } finally {
                buf.fill(0)
            }
            if (totalBytes <= 0L) {
                outFile.delete()
                return null
            }
            outFile.setReadable(false, false)
            outFile.setReadable(true, true)
            outFile.setWritable(false, false)
            outFile.setWritable(true, true)
            outFile.absolutePath
        } catch (_: Exception) {
            null
        }
    }

    private fun getOrCreateVaultSecretKey(): SecretKey {
        val ks = KeyStore.getInstance("AndroidKeyStore").apply { load(null) }
        (ks.getKey(KEYSTORE_ALIAS, null) as? SecretKey)?.let { return it }
        val gen = KeyGenerator.getInstance(KeyProperties.KEY_ALGORITHM_AES, "AndroidKeyStore")
        gen.init(
            KeyGenParameterSpec.Builder(
                KEYSTORE_ALIAS,
                KeyProperties.PURPOSE_ENCRYPT or KeyProperties.PURPOSE_DECRYPT
            )
                .setBlockModes(KeyProperties.BLOCK_MODE_GCM)
                .setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE)
                .setRandomizedEncryptionRequired(true)
                .setKeySize(256)
                .build()
        )
        return gen.generateKey()
    }

    private fun encryptPinToPrefs(accountId: String, pin: String): Boolean {
        val plainBytes = pin.toByteArray(Charsets.UTF_8)
        val aadBytes = ("relaychat-pin-v1:" + accountId).toByteArray(Charsets.UTF_8)
        return try {
            val cipher = Cipher.getInstance("AES/GCM/NoPadding")
            cipher.init(Cipher.ENCRYPT_MODE, getOrCreateVaultSecretKey())
            cipher.updateAAD(aadBytes)
            val ct = cipher.doFinal(plainBytes)
            val combined = Base64.encodeToString(cipher.iv, Base64.NO_WRAP) + ":" +
                Base64.encodeToString(ct, Base64.NO_WRAP)
            activity.getSharedPreferences("relaychat_biometric_vault", Context.MODE_PRIVATE)
                .edit()
                .putString("pin_$accountId", combined)
                .apply()
            true
        } catch (_: Exception) {
            false
        } finally {
            plainBytes.fill(0)
        }
    }

    private fun decryptPinFromPrefs(accountId: String): String? {
        var plainBytes: ByteArray? = null
        val aadBytes = ("relaychat-pin-v1:" + accountId).toByteArray(Charsets.UTF_8)
        return try {
            val raw = activity.getSharedPreferences("relaychat_biometric_vault", Context.MODE_PRIVATE)
                .getString("pin_$accountId", null) ?: return null
            val parts = raw.split(":")
            if (parts.size != 2) return null
            val iv = Base64.decode(parts[0], Base64.NO_WRAP)
            val ct = Base64.decode(parts[1], Base64.NO_WRAP)
            if (iv.size != 12 || ct.size < 17 || ct.size > 1024) return null
            val cipher = Cipher.getInstance("AES/GCM/NoPadding")
            cipher.init(Cipher.DECRYPT_MODE, getOrCreateVaultSecretKey(), GCMParameterSpec(128, iv))
            cipher.updateAAD(aadBytes)
            plainBytes = cipher.doFinal(ct)
            String(plainBytes, Charsets.UTF_8)
        } catch (_: Exception) {
            null
        } finally {
            plainBytes?.fill(0)
        }
    }

    private fun resetAudioRoute() {
        val am = activity.getSystemService(Context.AUDIO_SERVICE) as? AudioManager ?: return
        runCatching {
            @Suppress("DEPRECATION")
            am.stopBluetoothSco()
            @Suppress("DEPRECATION")
            am.isBluetoothScoOn = false
            @Suppress("DEPRECATION")
            am.isSpeakerphoneOn = false
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
                am.clearCommunicationDevice()
            }
            am.mode = AudioManager.MODE_NORMAL
        }
    }

    private fun getOrCreateHardwareVaultKek(): String? {
        val prefs = activity.getSharedPreferences("relaychat_vault_kek", Context.MODE_PRIVATE)
        val existing = prefs.getString("kek_v1", null)
        if (!existing.isNullOrEmpty()) {
            var plain: ByteArray? = null
            return try {
                val parts = existing.split(":")
                if (parts.size != 2) return null
                val iv = Base64.decode(parts[0], Base64.NO_WRAP)
                val ct = Base64.decode(parts[1], Base64.NO_WRAP)
                if (iv.size != 12 || ct.size < 48) return null
                val cipher = Cipher.getInstance("AES/GCM/NoPadding")
                cipher.init(Cipher.DECRYPT_MODE, getOrCreateVaultSecretKey(), GCMParameterSpec(128, iv))
                cipher.updateAAD("relaychat-vault-kek-v1".toByteArray(Charsets.UTF_8))
                plain = cipher.doFinal(ct)
                if (plain.size == 32) {
                    Base64.encodeToString(plain, Base64.NO_WRAP)
                } else {
                    null
                }
            } catch (_: Exception) {
                null
            } finally {
                plain?.fill(0)
            }
        }
        val fresh = ByteArray(32)
        SecureRandom().nextBytes(fresh)
        return try {
            val cipher = Cipher.getInstance("AES/GCM/NoPadding")
            cipher.init(Cipher.ENCRYPT_MODE, getOrCreateVaultSecretKey())
            cipher.updateAAD("relaychat-vault-kek-v1".toByteArray(Charsets.UTF_8))
            val ct = cipher.doFinal(fresh)
            val stored = Base64.encodeToString(cipher.iv, Base64.NO_WRAP) + ":" +
                Base64.encodeToString(ct, Base64.NO_WRAP)
            // Synchronous commit() ensures kek_v1 is durably flushed before Rust migrates vault.key.
            if (!prefs.edit().putString("kek_v1", stored).commit()) {
                return null
            }
            Base64.encodeToString(fresh, Base64.NO_WRAP)
        } catch (_: Exception) {
            null
        } finally {
            fresh.fill(0)
        }
    }

    private fun makeImageThumbnailBase64(path: String): String? {
        return try {
            val outPath = compressImageFile(path, 64, 55) ?: return null
            val f = File(outPath)
            val bytes = if (f.isFile && f.length() in 1..4096) f.readBytes() else null
            runCatching { f.delete() }
            bytes?.let { Base64.encodeToString(it, Base64.NO_WRAP) }
        } catch (_: Exception) {
            null
        }
    }

    private fun compressImageFile(path: String, maxDim: Int, quality: Int): String? {
        return try {
            val src = File(path)
            if (!src.isFile || Files.isSymbolicLink(src.toPath()) || src.length() <= 0 || src.length() > MAX_PICKED_FILE_BYTES) {
                return null
            }
            val orientation = runCatching {
                ExifInterface(src.absolutePath).getAttributeInt(
                    ExifInterface.TAG_ORIENTATION,
                    ExifInterface.ORIENTATION_NORMAL
                )
            }.getOrDefault(ExifInterface.ORIENTATION_NORMAL)

            val bounds = BitmapFactory.Options().apply { inJustDecodeBounds = true }
            BitmapFactory.decodeFile(src.absolutePath, bounds)
            val w = bounds.outWidth
            val h = bounds.outHeight
            if (w <= 0 || h <= 0) return null
            var sample = 1
            while ((w / sample) > maxDim * 2 || (h / sample) > maxDim * 2) {
                sample *= 2
            }
            val decodeOpts = BitmapFactory.Options().apply { inSampleSize = sample }
            var bmp = BitmapFactory.decodeFile(src.absolutePath, decodeOpts) ?: return null

            // Preserve portrait/rotated camera orientation in pixel space before JPEG re-encoding.
            val matrix = Matrix()
            when (orientation) {
                ExifInterface.ORIENTATION_FLIP_HORIZONTAL -> matrix.setScale(-1f, 1f)
                ExifInterface.ORIENTATION_ROTATE_180 -> matrix.setRotate(180f)
                ExifInterface.ORIENTATION_FLIP_VERTICAL -> {
                    matrix.setRotate(180f)
                    matrix.postScale(-1f, 1f)
                }
                ExifInterface.ORIENTATION_TRANSPOSE -> {
                    matrix.setRotate(90f)
                    matrix.postScale(-1f, 1f)
                }
                ExifInterface.ORIENTATION_ROTATE_90 -> matrix.setRotate(90f)
                ExifInterface.ORIENTATION_TRANSVERSE -> {
                    matrix.setRotate(-90f)
                    matrix.postScale(-1f, 1f)
                }
                ExifInterface.ORIENTATION_ROTATE_270 -> matrix.setRotate(-90f)
            }
            if (!matrix.isIdentity) {
                val rotated = Bitmap.createBitmap(bmp, 0, 0, bmp.width, bmp.height, matrix, true)
                if (rotated !== bmp) bmp.recycle()
                bmp = rotated
            }

            val scaled = if (bmp.width > maxDim || bmp.height > maxDim) {
                val ratio = minOf(maxDim.toFloat() / bmp.width, maxDim.toFloat() / bmp.height)
                val nw = (bmp.width * ratio).toInt().coerceAtLeast(1)
                val nh = (bmp.height * ratio).toInt().coerceAtLeast(1)
                val s = Bitmap.createScaledBitmap(bmp, nw, nh, true)
                if (s !== bmp) bmp.recycle()
                s
            } else {
                bmp
            }
            val outFile = File(activity.cacheDir, "relaychat_pick_${System.currentTimeMillis()}_opt.jpg")
            FileOutputStream(outFile).use { fos ->
                scaled.compress(Bitmap.CompressFormat.JPEG, quality, fos)
            }
            scaled.recycle()
            outFile.setReadable(false, false)
            outFile.setReadable(true, true)
            outFile.setWritable(false, false)
            outFile.setWritable(true, true)
            outFile.absolutePath
        } catch (_: Exception) {
            null
        }
    }

    private fun exportSandboxFileToDownloads(path: String, rawName: String): String? {
        return try {
            val targetFile = File(path)
            if (!targetFile.isFile || Files.isSymbolicLink(targetFile.toPath())) return null
            val allowedRoots = listOf(
                activity.applicationContext.noBackupFilesDir.canonicalFile,
                activity.applicationContext.filesDir.canonicalFile,
                activity.applicationContext.cacheDir.canonicalFile
            )
            val canon = targetFile.canonicalFile
            if (allowedRoots.none { root -> canon.path.startsWith(root.path + File.separator) }) {
                return null
            }
            val safeName = rawName
                .replace(Regex("[^A-Za-z0-9._-]"), "_")
                .trimStart('.')
                .replace("..", "_")
                .take(96)
                .ifEmpty { "relaychat_export.bin" }
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                val values = ContentValues().apply {
                    put(MediaStore.Downloads.DISPLAY_NAME, safeName)
                    put(MediaStore.Downloads.RELATIVE_PATH, Environment.DIRECTORY_DOWNLOADS + "/RelayChat")
                }
                val uri = activity.contentResolver.insert(MediaStore.Downloads.EXTERNAL_CONTENT_URI, values)
                    ?: return null
                activity.contentResolver.openOutputStream(uri)?.use { out ->
                    canon.inputStream().use { inp -> inp.copyTo(out) }
                } ?: return null
                "Downloads/RelayChat/$safeName"
            } else {
                val dl = Environment.getExternalStoragePublicDirectory(Environment.DIRECTORY_DOWNLOADS)
                val outDir = File(dl, "RelayChat").apply { mkdirs() }
                val dest = File(outDir, safeName)
                canon.copyTo(dest, overwrite = true)
                dest.absolutePath
            }
        } catch (_: Exception) {
            null
        }
    }

    @SuppressLint("MissingPermission")
    private fun startFullDuplexCallAudio(callId: String, result: MethodChannel.Result) {
        if (activity.checkSelfPermission(Manifest.permission.RECORD_AUDIO) != PackageManager.PERMISSION_GRANTED) {
            result.success(false)
            return
        }
        val myGen = callAudioGeneration.incrementAndGet()
        callAudioActive.set(true)
        val replied = AtomicBoolean(false)
        fun replyOnce(ok: Boolean) {
            if (replied.compareAndSet(false, true)) {
                activity.runOnUiThread { result.success(ok) }
            }
        }
        val sampleRate = 16_000
        val frameBytes = 640 // 20 ms of 16 kHz mono 16-bit PCM
        callAudioExecutor.execute {
            if (callAudioGeneration.get() != myGen) {
                replyOnce(false)
                return@execute
            }
            var recorder: AudioRecord? = null
            var track: AudioTrack? = null
            val frameBuf = ByteArray(frameBytes)
            try {
                val minIn = AudioRecord.getMinBufferSize(
                    sampleRate,
                    AudioFormat.CHANNEL_IN_MONO,
                    AudioFormat.ENCODING_PCM_16BIT
                ).coerceAtLeast(frameBytes * 2)
                val minOut = AudioTrack.getMinBufferSize(
                    sampleRate,
                    AudioFormat.CHANNEL_OUT_MONO,
                    AudioFormat.ENCODING_PCM_16BIT
                ).coerceAtLeast(frameBytes * 2)
                recorder = AudioRecord(
                    MediaRecorder.AudioSource.VOICE_COMMUNICATION,
                    sampleRate,
                    AudioFormat.CHANNEL_IN_MONO,
                    AudioFormat.ENCODING_PCM_16BIT,
                    minIn * 2
                )
                track = AudioTrack.Builder()
                    .setAudioAttributes(
                        AudioAttributes.Builder()
                            .setUsage(AudioAttributes.USAGE_VOICE_COMMUNICATION)
                            .setContentType(AudioAttributes.CONTENT_TYPE_SPEECH)
                            .build()
                    )
                    .setAudioFormat(
                        AudioFormat.Builder()
                            .setSampleRate(sampleRate)
                            .setEncoding(AudioFormat.ENCODING_PCM_16BIT)
                            .setChannelMask(AudioFormat.CHANNEL_OUT_MONO)
                            .build()
                    )
                    .setBufferSizeInBytes(minOut * 2)
                    .setTransferMode(AudioTrack.MODE_STREAM)
                    .build()
                if (recorder.state != AudioRecord.STATE_INITIALIZED) {
                    replyOnce(false)
                    return@execute
                }
                synchronized(callAudioLock) {
                    runCatching { callAudioTrack?.stop() }
                    runCatching { callAudioTrack?.release() }
                    callAudioTrack = track
                }
                track.play()
                recorder.startRecording()
                replyOnce(true)
                while (callAudioActive.get() && callAudioGeneration.get() == myGen) {
                    val read = recorder.read(frameBuf, 0, frameBytes)
                    if (read <= 0) break
                    val b64 = Base64.encodeToString(frameBuf, 0, read, Base64.NO_WRAP)
                    val ch = mediaChannel
                    if (ch != null) {
                        activity.runOnUiThread {
                            ch.invokeMethod(
                                "callAudioCaptured",
                                mapOf("call_id" to callId, "frame_b64" to b64)
                            )
                        }
                    }
                }
            } catch (_: Exception) {
                replyOnce(false)
            } finally {
                frameBuf.fill(0)
                if (callAudioGeneration.get() == myGen) {
                    callAudioActive.set(false)
                }
                synchronized(callAudioLock) {
                    if (callAudioTrack === track) callAudioTrack = null
                }
                runCatching { recorder?.stop() }
                runCatching { recorder?.release() }
                runCatching { track?.stop() }
                runCatching { track?.release() }
            }
        }
    }

    private fun stopFullDuplexCallAudio() {
        callAudioGeneration.incrementAndGet()
        callAudioActive.set(false)
        synchronized(callAudioLock) {
            runCatching { callAudioTrack?.stop() }
            runCatching { callAudioTrack?.release() }
            callAudioTrack = null
        }
    }

    private fun detectActiveNetworkTransport(): String {
        val cm = activity.getSystemService(Context.CONNECTIVITY_SERVICE) as? android.net.ConnectivityManager
            ?: return "unknown"
        val active = cm.activeNetwork ?: return "none"
        val caps = cm.getNetworkCapabilities(active) ?: return "unknown"
        return when {
            caps.hasTransport(android.net.NetworkCapabilities.TRANSPORT_WIFI) -> "wifi"
            caps.hasTransport(android.net.NetworkCapabilities.TRANSPORT_ETHERNET) -> "ethernet"
            caps.hasTransport(android.net.NetworkCapabilities.TRANSPORT_CELLULAR) -> "cellular"
            else -> "other"
        }
    }

    private fun locationToMap(loc: Location): Map<String, Any> {
        val ageSecs = ((System.currentTimeMillis() - loc.time).coerceAtLeast(0L) / 1000L)
        return mapOf(
            "lat" to loc.latitude,
            "lon" to loc.longitude,
            "altitude" to loc.altitude,
            "accuracy_m" to loc.accuracy.toDouble(),
            "age_s" to ageSecs
        )
    }

    /**
     * Issue #36: Returns a fresh cached GPS/network fix (<= 5 min) immediately when
     * available; otherwise triggers a bounded single-shot live location fix via
     * `LocationManager.getCurrentLocation` (API 30+) or `requestSingleUpdate` (API < 30)
     * so cold devices, field reboots, and emulators acquire coordinates reliably.
     */
    @SuppressLint("MissingPermission")
    private fun fetchOfflineLocationAsync(result: MethodChannel.Result) {
        val fine = activity.checkSelfPermission(Manifest.permission.ACCESS_FINE_LOCATION) == PackageManager.PERMISSION_GRANTED
        val coarse = activity.checkSelfPermission(Manifest.permission.ACCESS_COARSE_LOCATION) == PackageManager.PERMISSION_GRANTED
        if (!fine && !coarse) {
            result.success(null)
            return
        }
        val freshCached = readOfflineLastKnownLocation(maxAgeMs = 5L * 60L * 1000L)
        if (freshCached != null) {
            result.success(freshCached)
            return
        }
        val lm = activity.getSystemService(Context.LOCATION_SERVICE) as? LocationManager
        if (lm == null) {
            result.success(null)
            return
        }
        val candidates = buildList {
            if (fine && runCatching { lm.isProviderEnabled(LocationManager.GPS_PROVIDER) }.getOrDefault(false)) {
                add(LocationManager.GPS_PROVIDER)
            }
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S &&
                runCatching { lm.isProviderEnabled(LocationManager.FUSED_PROVIDER) }.getOrDefault(false)
            ) {
                add(LocationManager.FUSED_PROVIDER)
            }
            if (runCatching { lm.isProviderEnabled(LocationManager.NETWORK_PROVIDER) }.getOrDefault(false)) {
                add(LocationManager.NETWORK_PROVIDER)
            }
        }
        val provider = candidates.firstOrNull()
        if (provider == null) {
            result.success(readOfflineLastKnownLocation(maxAgeMs = 10L * 60L * 1000L))
            return
        }

        val mainHandler = android.os.Handler(android.os.Looper.getMainLooper())
        val replied = java.util.concurrent.atomic.AtomicBoolean(false)
        fun finish(payload: Map<String, Any>?) {
            if (replied.compareAndSet(false, true)) {
                mainHandler.post { result.success(payload) }
            }
        }

        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
            val cancelSignal = CancellationSignal()
            val timeoutRunnable = Runnable {
                runCatching { cancelSignal.cancel() }
                finish(readOfflineLastKnownLocation(maxAgeMs = 10L * 60L * 1000L))
            }
            mainHandler.postDelayed(timeoutRunnable, 4500L)
            try {
                lm.getCurrentLocation(provider, cancelSignal, activity.mainExecutor) { loc ->
                    mainHandler.removeCallbacks(timeoutRunnable)
                    finish(loc?.let { locationToMap(it) } ?: readOfflineLastKnownLocation(maxAgeMs = 10L * 60L * 1000L))
                }
            } catch (_: Exception) {
                mainHandler.removeCallbacks(timeoutRunnable)
                finish(readOfflineLastKnownLocation(maxAgeMs = 10L * 60L * 1000L))
            }
        } else {
            var timeoutRunnable: Runnable? = null
            val listener = object : LocationListener {
                override fun onLocationChanged(loc: Location) {
                    timeoutRunnable?.let { mainHandler.removeCallbacks(it) }
                    runCatching { lm.removeUpdates(this) }
                    finish(locationToMap(loc))
                }
                @Deprecated("Deprecated in Java")
                override fun onStatusChanged(p: String?, status: Int, extras: Bundle?) {}
                override fun onProviderEnabled(p: String) {}
                override fun onProviderDisabled(p: String) {}
            }
            timeoutRunnable = Runnable {
                runCatching { lm.removeUpdates(listener) }
                finish(readOfflineLastKnownLocation(maxAgeMs = 10L * 60L * 1000L))
            }
            mainHandler.postDelayed(timeoutRunnable, 4500L)
            try {
                @Suppress("DEPRECATION")
                lm.requestSingleUpdate(provider, listener, android.os.Looper.getMainLooper())
            } catch (_: Exception) {
                mainHandler.removeCallbacks(timeoutRunnable)
                runCatching { lm.removeUpdates(listener) }
                finish(readOfflineLastKnownLocation(maxAgeMs = 10L * 60L * 1000L))
            }
        }
    }

    @SuppressLint("MissingPermission")
    private fun readOfflineLastKnownLocation(maxAgeMs: Long = 10L * 60L * 1000L): Map<String, Any>? {
        val fine = activity.checkSelfPermission(Manifest.permission.ACCESS_FINE_LOCATION) == PackageManager.PERMISSION_GRANTED
        val coarse = activity.checkSelfPermission(Manifest.permission.ACCESS_COARSE_LOCATION) == PackageManager.PERMISSION_GRANTED
        if (!fine && !coarse) return null
        val lm = activity.getSystemService(Context.LOCATION_SERVICE) as? LocationManager ?: return null
        val providers = listOfNotNull(
            if (fine) LocationManager.GPS_PROVIDER else null,
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) LocationManager.FUSED_PROVIDER else null,
            LocationManager.NETWORK_PROVIDER,
            LocationManager.PASSIVE_PROVIDER
        )
        val nowMs = System.currentTimeMillis()
        var best: Location? = null
        for (p in providers) {
            val loc = runCatching { lm.getLastKnownLocation(p) }.getOrNull() ?: continue
            val ageMs = (nowMs - loc.time).coerceAtLeast(0L)
            if (ageMs > maxAgeMs) continue
            if (best == null) {
                best = loc
            } else {
                val bestAgeMs = (nowMs - best.time).coerceAtLeast(0L)
                // Prefer significantly fresher fixes (>2m newer); otherwise prefer higher accuracy.
                if (bestAgeMs - ageMs > 120_000L || (kotlin.math.abs(bestAgeMs - ageMs) <= 120_000L && loc.accuracy < best.accuracy)) {
                    best = loc
                }
            }
        }
        val chosen = best ?: return null
        return locationToMap(chosen)
    }

    private fun startNsdLanDiscovery(udpPort: Int) {
        stopNsdLanDiscovery()
        val mgr = activity.getSystemService(Context.NSD_SERVICE) as? NsdManager ?: return
        nsdManager = mgr
        val serviceType = "_relaychat._udp."
        val suffix = java.util.UUID.randomUUID().toString().take(6)
        var registeredName = "relaychat-${android.os.Build.MODEL.take(10).replace(Regex("[^A-Za-z0-9-]"), "")}-$suffix"
        val svcInfo = NsdServiceInfo().apply {
            serviceName = registeredName
            setServiceType(serviceType)
            port = udpPort
        }
        val resolveQueue = java.util.ArrayDeque<NsdServiceInfo>()
        val resolveLock = Any()
        var resolving = false
        fun drainResolveQueue() {
            val next = synchronized(resolveLock) {
                if (resolving || resolveQueue.isEmpty()) return
                resolving = true
                resolveQueue.removeFirst()
            }
            runCatching {
                @Suppress("DEPRECATION")
                mgr.resolveService(next, object : NsdManager.ResolveListener {
                    override fun onResolveFailed(s: NsdServiceInfo?, code: Int) {
                        synchronized(resolveLock) { resolving = false }
                        drainResolveQueue()
                    }
                    override fun onServiceResolved(s: NsdServiceInfo?) {
                        synchronized(resolveLock) { resolving = false }
                        @Suppress("DEPRECATION")
                        val inet = s?.host
                        val host = inet?.hostAddress
                        val port = s?.port ?: 0
                        if (!host.isNullOrEmpty() && port in 1..65535) {
                            val cleanHost = host.substringBefore('%')
                            val formatted = if (cleanHost.contains(':')) "[$cleanHost]:$port" else "$cleanHost:$port"
                            activity.runOnUiThread {
                                mediaChannel?.invokeMethod(
                                    "nsdPeerDiscovered",
                                    mapOf("addr" to formatted)
                                )
                            }
                        }
                        drainResolveQueue()
                    }
                })
            }.onFailure {
                synchronized(resolveLock) { resolving = false }
            }
        }
        val regListener = object : NsdManager.RegistrationListener {
            override fun onServiceRegistered(info: NsdServiceInfo?) {
                val actual = info?.serviceName
                if (!actual.isNullOrEmpty()) registeredName = actual
            }
            override fun onRegistrationFailed(info: NsdServiceInfo?, errorCode: Int) {}
            override fun onServiceUnregistered(info: NsdServiceInfo?) {}
            override fun onUnregistrationFailed(info: NsdServiceInfo?, errorCode: Int) {}
        }
        val discListener = object : NsdManager.DiscoveryListener {
            override fun onDiscoveryStarted(regType: String?) {}
            override fun onServiceFound(service: NsdServiceInfo?) {
                val found = service ?: return
                if (found.serviceName == registeredName) return
                synchronized(resolveLock) {
                    if (resolveQueue.size < 16) resolveQueue.addLast(found)
                }
                drainResolveQueue()
            }
            override fun onServiceLost(service: NsdServiceInfo?) {}
            override fun onDiscoveryStopped(serviceType: String?) {}
            override fun onStartDiscoveryFailed(serviceType: String?, errorCode: Int) {}
            override fun onStopDiscoveryFailed(serviceType: String?, errorCode: Int) {}
        }
        nsdRegListener = regListener
        nsdDiscListener = discListener
        runCatching { mgr.registerService(svcInfo, NsdManager.PROTOCOL_DNS_SD, regListener) }
        runCatching { mgr.discoverServices(serviceType, NsdManager.PROTOCOL_DNS_SD, discListener) }
    }

    private fun stopNsdLanDiscovery() {
        val mgr = nsdManager ?: return
        nsdRegListener?.let { runCatching { mgr.unregisterService(it) } }
        nsdDiscListener?.let { runCatching { mgr.stopServiceDiscovery(it) } }
        nsdRegListener = null
        nsdDiscListener = null
        nsdManager = null
    }

    fun dispose() {
        unregisterPowerAndThermalObservers()
        stopNsdLanDiscovery()
        RelayChatUnifiedPushReceiver.onEndpointChanged = null
        RelayChatUnifiedPushReceiver.onWakeMessage = null
        walkieTalkiePttEnabled = false
        stopFullDuplexCallAudio()
        resetAudioRoute()
        interactiveRecordingCancel.set(true)
        interactiveRecordingActive.set(false)
        synchronized(recordLock) {
            pendingStopRecordResult?.success(null)
            pendingStopRecordResult = null
            interactiveRecordBuffer = null
        }
        pendingFileResult?.success(null)
        pendingFileResult = null
        pendingScanResult?.success(null)
        pendingScanResult = null
        pendingBiometricResult?.success(null)
        pendingBiometricResult = null
        pendingBiometricAccountId = null
        pendingPermResult?.success(false)
        pendingPermResult = null
        mediaChannel = null
        RelayChatConnectionService.eventListener = null
        callEventSink = null
        mediaPlayer?.release()
        mediaPlayer = null
        sweepStalePickedFiles(0L)
        audioExecutor.shutdownNow()
        callAudioExecutor.shutdownNow()
        callAudioPlayExecutor.shutdownNow()
        ioExecutor.shutdownNow()
    }
}
