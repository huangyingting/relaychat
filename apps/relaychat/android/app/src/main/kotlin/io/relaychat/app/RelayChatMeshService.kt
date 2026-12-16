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
import android.os.PowerManager

/**
 * Persistent foreground service (`connectedDevice`) that keeps RelayMesh v1 /
 * BitChat BLE GATT scanning, advertising, and store-and-forward courier relay
 * alive when the Android screen locks, with adaptive screen/battery BLE duty cycling (#8).
 */
class RelayChatMeshService : Service() {
    private var powerReceiver: BroadcastReceiver? = null
    private var screenInteractive = true
    private var batteryPercent = 100
    private var charging = false
    private var powerSaveMode = false
    private var lastAdaptiveMode: String? = null

    companion object {
        private const val CHANNEL_ID = "io.relaychat.mesh.service"
        private const val NOTIF_ID = 42019
        const val ACTION_START = "io.relaychat.mesh.START"
        const val ACTION_STOP = "io.relaychat.mesh.STOP"

        /**
         * Resolves the power-optimal BLE radio profile for normal foreground mesh
         * sessions (never overrides explicit emergency SOS mode):
         * - `"background"` (4s scan / 26s sleep 13% duty cycle, `LOW_POWER`, `TX_POWER_LOW`)
         *   whenever OS Battery Saver is enabled, the screen is locked, or unplugged
         *   battery drops to <= 20%.
         * - `"foreground"` (`BALANCED`, `TX_POWER_MEDIUM`) only when the screen is
         *   actively on and power conditions allow.
         */
        fun resolveAdaptiveBleMode(
            screenInteractive: Boolean,
            batteryPercent: Int,
            charging: Boolean,
            powerSaveMode: Boolean
        ): String = when {
            powerSaveMode -> "background"
            !charging && batteryPercent in 0..20 -> "background"
            !screenInteractive -> "background"
            else -> "foreground"
        }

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
        val pm = getSystemService(Context.POWER_SERVICE) as? PowerManager
        val bm = getSystemService(Context.BATTERY_SERVICE) as? BatteryManager
        screenInteractive = pm?.isInteractive ?: true
        powerSaveMode = pm?.isPowerSaveMode ?: false
        charging = bm?.isCharging ?: false
        batteryPercent = bm?.getIntProperty(BatteryManager.BATTERY_PROPERTY_CAPACITY)
            ?.takeIf { it in 0..100 } ?: 100

        val filter = IntentFilter().apply {
            addAction(Intent.ACTION_SCREEN_ON)
            addAction(Intent.ACTION_SCREEN_OFF)
            addAction(Intent.ACTION_BATTERY_CHANGED)
            addAction(PowerManager.ACTION_POWER_SAVE_MODE_CHANGED)
        }
        val rx = object : BroadcastReceiver() {
            override fun onReceive(ctx: Context, intent: Intent?) {
                when (intent?.action) {
                    Intent.ACTION_SCREEN_ON -> screenInteractive = true
                    Intent.ACTION_SCREEN_OFF -> screenInteractive = false
                    PowerManager.ACTION_POWER_SAVE_MODE_CHANGED -> {
                        val powerMgr = ctx.getSystemService(Context.POWER_SERVICE) as? PowerManager
                        powerSaveMode = powerMgr?.isPowerSaveMode == true
                    }
                    Intent.ACTION_BATTERY_CHANGED -> {
                        val level = intent.getIntExtra(BatteryManager.EXTRA_LEVEL, -1)
                        val scale = intent.getIntExtra(BatteryManager.EXTRA_SCALE, 100).coerceAtLeast(1)
                        if (level >= 0) {
                            batteryPercent = (level * 100) / scale
                        }
                        val plugged = intent.getIntExtra(BatteryManager.EXTRA_PLUGGED, 0)
                        charging = plugged != 0
                    }
                }
                val adaptiveMode = resolveAdaptiveBleMode(
                    screenInteractive = screenInteractive,
                    batteryPercent = batteryPercent,
                    charging = charging,
                    powerSaveMode = powerSaveMode
                )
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
