package io.relaychat.app

import android.content.Intent
import android.os.Bundle
import android.view.WindowManager
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine

class MainActivity : FlutterActivity() {
    private var blePlugin: RelayMeshBlePlugin? = null
    private var hostPlugin: RelayChatHostPlugin? = null

    override fun onCreate(savedInstanceState: Bundle?) {
        // Default to FLAG_SECURE before the first frame renders so E2EE chat previews
        // never leak into the Android Recents screenshot buffer.
        window?.addFlags(WindowManager.LayoutParams.FLAG_SECURE)
        super.onCreate(savedInstanceState)
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        blePlugin = RelayMeshBlePlugin.registerWith(flutterEngine, this)
        hostPlugin = RelayChatHostPlugin.registerWith(flutterEngine, this)
    }

    @Deprecated("Deprecated in Java")
    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        if (hostPlugin?.onActivityResult(requestCode, resultCode, data) == true) {
            return
        }
        @Suppress("DEPRECATION")
        super.onActivityResult(requestCode, resultCode, data)
    }

    override fun onDestroy() {
        blePlugin?.stopAll()
        hostPlugin?.dispose()
        super.onDestroy()
    }
}
