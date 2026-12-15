package io.relaychat.app

import android.content.Intent
import android.graphics.Color
import android.os.Build
import android.os.Bundle
import android.view.KeyEvent
import android.view.View
import android.view.WindowInsetsController
import android.view.WindowManager
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine

class MainActivity : FlutterActivity() {
    private var blePlugin: RelayMeshBlePlugin? = null
    private var hostPlugin: RelayChatHostPlugin? = null
    private var pendingDeepLink: String? = null

    override fun onCreate(savedInstanceState: Bundle?) {
        // Default to FLAG_SECURE before the first frame renders so E2EE chat previews
        // never leak into the Android Recents screenshot buffer.
        window?.addFlags(WindowManager.LayoutParams.FLAG_SECURE)
        extractDeepLink(intent)?.let { pendingDeepLink = it }
        super.onCreate(savedInstanceState)
        configureEdgeToEdge()
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        setIntent(intent)
        extractDeepLink(intent)?.let { uri ->
            val plugin = hostPlugin
            if (plugin != null) {
                plugin.dispatchDeepLink(uri)
            } else {
                pendingDeepLink = uri
            }
        }
    }

    private fun extractDeepLink(intent: Intent?): String? {
        if (intent == null) return null
        if ((intent.flags and Intent.FLAG_ACTIVITY_LAUNCHED_FROM_HISTORY) != 0) return null
        // Issue #46: Accept private notification taps only via internal Intent action
        // carrying our process-scoped random nonce (blocking external BROWSABLE URI spoofing).
        if (intent.action == RelayChatHostPlugin.ACTION_OPEN_CONVERSATION) {
            val nonce = intent.getStringExtra(RelayChatHostPlugin.EXTRA_INTERNAL_NONCE) ?: return null
            val convId = intent.getStringExtra(RelayChatHostPlugin.EXTRA_CONVERSATION_ID)?.trim() ?: return null
            if (convId.isEmpty() || convId.length > 128) return null
            if (!java.security.MessageDigest.isEqual(
                    nonce.toByteArray(Charsets.UTF_8),
                    RelayChatHostPlugin.INTERNAL_NAV_NONCE.toByteArray(Charsets.UTF_8)
                )
            ) {
                return null
            }
            return "relaychat://open?conversation=${android.net.Uri.encode(convId)}"
        }
        if (intent.action != Intent.ACTION_VIEW) return null
        val raw = intent.dataString?.trim() ?: return null
        if (!raw.startsWith("relaychat://", ignoreCase = true) || raw.length > 4096) {
            return null
        }
        // Reject external browser attempts to invoke internal notification routing.
        if (raw.startsWith("relaychat://open", ignoreCase = true)) {
            return null
        }
        return raw
    }

    private fun configureEdgeToEdge() {
        val w = window ?: return
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
            w.attributes.layoutInDisplayCutoutMode =
                WindowManager.LayoutParams.LAYOUT_IN_DISPLAY_CUTOUT_MODE_SHORT_EDGES
        }
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            w.isNavigationBarContrastEnforced = false
        }
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
            w.setDecorFitsSystemWindows(false)
            w.insetsController?.setSystemBarsAppearance(
                WindowInsetsController.APPEARANCE_LIGHT_STATUS_BARS or
                    WindowInsetsController.APPEARANCE_LIGHT_NAVIGATION_BARS,
                WindowInsetsController.APPEARANCE_LIGHT_STATUS_BARS or
                    WindowInsetsController.APPEARANCE_LIGHT_NAVIGATION_BARS
            )
        } else {
            @Suppress("DEPRECATION")
            w.statusBarColor = Color.TRANSPARENT
            @Suppress("DEPRECATION")
            w.navigationBarColor = Color.TRANSPARENT
            @Suppress("DEPRECATION")
            var flags = View.SYSTEM_UI_FLAG_LAYOUT_STABLE or
                View.SYSTEM_UI_FLAG_LAYOUT_FULLSCREEN or
                View.SYSTEM_UI_FLAG_LAYOUT_HIDE_NAVIGATION or
                View.SYSTEM_UI_FLAG_LIGHT_STATUS_BAR
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                @Suppress("DEPRECATION")
                flags = flags or View.SYSTEM_UI_FLAG_LIGHT_NAVIGATION_BAR
            }
            @Suppress("DEPRECATION")
            w.decorView.systemUiVisibility = flags
        }
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        val host = RelayChatHostPlugin.registerWith(flutterEngine, this)
        hostPlugin = host
        blePlugin = RelayMeshBlePlugin.registerWith(flutterEngine, this, host::requestWifiDirectPermission)
        pendingDeepLink?.let {
            hostPlugin?.setInitialDeepLink(it)
            pendingDeepLink = null
        }
    }

    override fun onRequestPermissionsResult(
        requestCode: Int,
        permissions: Array<out String>,
        grantResults: IntArray
    ) {
        if (hostPlugin?.onRequestPermissionsResult(requestCode, grantResults) == true) {
            return
        }
        super.onRequestPermissionsResult(requestCode, permissions, grantResults)
    }

    @Deprecated("Deprecated in Java")
    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        if (hostPlugin?.onActivityResult(requestCode, resultCode, data) == true) {
            return
        }
        @Suppress("DEPRECATION")
        super.onActivityResult(requestCode, resultCode, data)
    }

    override fun dispatchKeyEvent(event: KeyEvent): Boolean {
        val plugin = hostPlugin
        if (plugin != null &&
            plugin.isWalkieTalkiePttEnabled() &&
            event.keyCode == KeyEvent.KEYCODE_VOLUME_DOWN
        ) {
            if (event.action == KeyEvent.ACTION_DOWN && event.repeatCount == 0) {
                plugin.dispatchPttKey(pressed = true)
                return true
            } else if (event.action == KeyEvent.ACTION_UP) {
                plugin.dispatchPttKey(pressed = false)
                return true
            }
            return true
        }
        return super.dispatchKeyEvent(event)
    }

    override fun onDestroy() {
        blePlugin?.dispose()
        RelayChatMeshService.stop(this)
        hostPlugin?.dispose()
        super.onDestroy()
    }
}
