package io.relaychat.app

import android.content.Intent
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine

class MainActivity : FlutterActivity() {
    private var blePlugin: RelayMeshBlePlugin? = null
    private var hostPlugin: RelayChatHostPlugin? = null

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        blePlugin = RelayMeshBlePlugin.registerWith(flutterEngine, this)
        hostPlugin = RelayChatHostPlugin.registerWith(flutterEngine, this)
    }

    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        if (hostPlugin?.onActivityResult(requestCode, resultCode, data) == true) {
            return
        }
        super.onActivityResult(requestCode, resultCode, data)
    }

    override fun onDestroy() {
        blePlugin?.stopAll()
        hostPlugin?.dispose()
        super.onDestroy()
    }
}
