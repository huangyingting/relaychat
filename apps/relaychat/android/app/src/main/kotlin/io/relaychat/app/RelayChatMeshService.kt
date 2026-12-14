package io.relaychat.app

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.content.pm.ServiceInfo
import android.os.BatteryManager
import android.os.Build
import android.os.IBinder

/**
 * Persistent foreground service (`connectedDevice`) that keeps RelayMesh v1 /
 * BitChat BLE GATT scanning, advertising, and store-and-forward courier relay
 * alive when the Android screen locks, with adaptive screen/battery BLE duty cycling (#8).
 */
class RelayChatMeshService : Service() {
    private var powerReceiver: BroadcastReceiver? = null
    private var screenInteractive = true
    private var lowBattery = false
    private var lastAdaptiveMode: String? = null

    companion object {
        private const val CHANNEL_ID = "io.relaychat.mesh.service"
        private const val NOTIF_ID = 42019
        const val ACTION_START = "io.relaychat.mesh.START"
        const val ACTION_STOP = "io.relaychat.mesh.STOP"

        fun start(context: Context) {
            val intent = Intent(context, RelayChatMeshService::class.java).apply {
                action = ACTION_START
            }
            runCatching {
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                    context.startForegroundService(intent)
                } else {
                    context.startService(intent)
                }
            }
        }

        fun stop(context: Context) {
            runCatching {
                context.stopService(Intent(context, RelayChatMeshService::class.java))
            }
        }
    }

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        if (intent?.action == ACTION_STOP) {
            stopForeground(STOP_FOREGROUND_REMOVE)
            stopSelf()
            return START_NOT_STICKY
        }
        val notif = buildNotification()
        val started = runCatching {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                startForeground(
                    NOTIF_ID,
                    notif,
                    ServiceInfo.FOREGROUND_SERVICE_TYPE_CONNECTED_DEVICE
                )
            } else {
                startForeground(NOTIF_ID, notif)
            }
            true
        }.getOrElse {
            stopSelf()
            false
        }
        if (!started) {
            return START_NOT_STICKY
        }
        registerAdaptivePowerReceiver()
        return START_NOT_STICKY
    }

    private fun registerAdaptivePowerReceiver() {
        if (powerReceiver != null) return
        val filter = IntentFilter().apply {
            addAction(Intent.ACTION_SCREEN_ON)
            addAction(Intent.ACTION_SCREEN_OFF)
            addAction(Intent.ACTION_BATTERY_CHANGED)
        }
        val rx = object : BroadcastReceiver() {
            override fun onReceive(ctx: Context, intent: Intent?) {
                when (intent?.action) {
                    Intent.ACTION_SCREEN_ON -> screenInteractive = true
                    Intent.ACTION_SCREEN_OFF -> screenInteractive = false
                    Intent.ACTION_BATTERY_CHANGED -> {
                        val level = intent.getIntExtra(BatteryManager.EXTRA_LEVEL, -1)
                        val scale = intent.getIntExtra(BatteryManager.EXTRA_SCALE, 100).coerceAtLeast(1)
                        val pct = if (level >= 0) (level * 100) / scale else 100
                        lowBattery = pct < 15
                    }
                }
                // Map to RelayMeshBlePlugin modes:
                // - "balanced" => LOW_POWER (battery < 15%)
                // - "emergency" => BALANCED (screen locked)
                // - "foreground" => LOW_LATENCY (screen active)
                val adaptiveMode = when {
                    lowBattery -> "balanced"
                    !screenInteractive -> "emergency"
                    else -> "foreground"
                }
                if (adaptiveMode != lastAdaptiveMode) {
                    lastAdaptiveMode = adaptiveMode
                    RelayMeshBlePlugin.onAdaptivePowerProfileChanged(adaptiveMode)
                }
            }
        }
        powerReceiver = rx
        runCatching {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                registerReceiver(rx, filter, Context.RECEIVER_NOT_EXPORTED)
            } else {
                registerReceiver(rx, filter)
            }
        }
    }

    override fun onDestroy() {
        powerReceiver?.let { rx ->
            runCatching { unregisterReceiver(rx) }
        }
        powerReceiver = null
        super.onDestroy()
    }

    private fun buildNotification(): Notification {
        val nm = getSystemService(Context.NOTIFICATION_SERVICE) as? NotificationManager
        if (nm != null && Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            val ch = NotificationChannel(
                CHANNEL_ID,
                "RelayMesh Offline Service",
                NotificationManager.IMPORTANCE_LOW
            ).apply {
                setShowBadge(false)
                lockscreenVisibility = Notification.VISIBILITY_PUBLIC
            }
            nm.createNotificationChannel(ch)
        }
        val openIntent = Intent(this, MainActivity::class.java).apply {
            flags = Intent.FLAG_ACTIVITY_SINGLE_TOP or Intent.FLAG_ACTIVITY_CLEAR_TOP
        }
        val pi = PendingIntent.getActivity(
            this,
            NOTIF_ID,
            openIntent,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
        )
        val builder = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            Notification.Builder(this, CHANNEL_ID)
        } else {
            @Suppress("DEPRECATION")
            Notification.Builder(this)
        }
        return builder
            .setSmallIcon(R.mipmap.ic_launcher)
            .setContentTitle("RelayChat · Offline Mesh Active")
            .setContentText("Listening for nearby encrypted BLE peers & couriers")
            .setOngoing(true)
            .setContentIntent(pi)
            .build()
    }
}
