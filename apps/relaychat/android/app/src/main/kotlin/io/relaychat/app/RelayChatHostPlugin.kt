package io.relaychat.app

import android.annotation.SuppressLint
import android.app.Activity
import android.app.KeyguardManager
import android.app.NotificationChannel
import android.app.NotificationManager
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.media.AudioFormat
import android.media.AudioRecord
import android.media.MediaPlayer
import android.media.MediaRecorder
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.provider.OpenableColumns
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
import java.util.concurrent.Executors
import javax.crypto.Cipher
import javax.crypto.KeyGenerator
import javax.crypto.SecretKey
import javax.crypto.spec.GCMParameterSpec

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
        private const val KEYSTORE_ALIAS = "io.relaychat.vault.pin.v2"
        private const val CALL_NOTIF_CHANNEL = "io.relaychat.calls"
        private const val CALL_NOTIF_ID = 42017
        private const val MAX_PICKED_FILE_BYTES = 20L * 1024L * 1024L

        fun registerWith(flutterEngine: FlutterEngine, activity: Activity): RelayChatHostPlugin {
            val plugin = RelayChatHostPlugin(activity)
            val messenger = flutterEngine.dartExecutor.binaryMessenger
            MethodChannel(messenger, MEDIA_CHANNEL).setMethodCallHandler(plugin::onMediaCall)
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
    private val ioExecutor = Executors.newSingleThreadExecutor()
    private var mediaPlayer: MediaPlayer? = null
    private var callEventSink: EventChannel.EventSink? = null
    private var pendingFileResult: MethodChannel.Result? = null
    private var pendingScanResult: MethodChannel.Result? = null
    private var pendingBiometricResult: MethodChannel.Result? = null
    private var pendingBiometricAccountId: String? = null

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
            "playAudio" -> {
                val path = call.argument<String>("path")?.trim()
                if (path.isNullOrEmpty() || path.contains("..")) {
                    result.error("invalid_argument", "Invalid audio file path", null)
                    return
                }
                val targetFile = File(path)
                if (!targetFile.exists() || !targetFile.isFile || Files.isSymbolicLink(targetFile.toPath())) {
                    result.error("not_found", "Audio file missing", null)
                    return
                }
                val allowedRoots = listOf(
                    activity.applicationContext.noBackupFilesDir.canonicalFile,
                    activity.applicationContext.filesDir.canonicalFile,
                    activity.applicationContext.cacheDir.canonicalFile
                )
                val canonTarget = targetFile.canonicalFile
                if (allowedRoots.none { root -> canonTarget.path.startsWith(root.path + File.separator) }) {
                    result.error("forbidden", "Audio path outside app sandbox", null)
                    return
                }
                try {
                    mediaPlayer?.release()
                    mediaPlayer = MediaPlayer().apply {
                        setOnCompletionListener { mp ->
                            mp.release()
                            if (mediaPlayer === mp) mediaPlayer = null
                        }
                        setOnErrorListener { mp, _, _ ->
                            mp.release()
                            if (mediaPlayer === mp) mediaPlayer = null
                            true
                        }
                        setDataSource(canonTarget.absolutePath)
                        prepare()
                        start()
                    }
                    result.success(true)
                } catch (e: Exception) {
                    result.error("playback_failed", e.message, null)
                }
            }
            "stopAudio" -> {
                runCatching { mediaPlayer?.stop() }
                runCatching { mediaPlayer?.release() }
                mediaPlayer = null
                result.success(true)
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

    private fun onScannerCall(call: MethodCall, result: MethodChannel.Result) {
        if (call.method != "scanQrCode") {
            result.notImplemented()
            return
        }
        if (pendingScanResult != null) {
            result.error("busy", "QR scanner already active", null)
            return
        }
        val intent = Intent("com.google.zxing.client.android.SCAN").apply {
            putExtra("SCAN_MODE", "QR_CODE_MODE")
        }
        if (intent.resolveActivity(activity.packageManager) == null) {
            result.success(null)
            return
        }
        pendingScanResult = result
        try {
            activity.startActivityForResult(intent, REQ_SCAN_QR)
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

    fun dispose() {
        pendingFileResult?.success(null)
        pendingFileResult = null
        pendingScanResult?.success(null)
        pendingScanResult = null
        pendingBiometricResult?.success(null)
        pendingBiometricResult = null
        pendingBiometricAccountId = null
        RelayChatConnectionService.eventListener = null
        callEventSink = null
        mediaPlayer?.release()
        mediaPlayer = null
        sweepStalePickedFiles(0L)
        audioExecutor.shutdownNow()
        ioExecutor.shutdownNow()
    }
}
