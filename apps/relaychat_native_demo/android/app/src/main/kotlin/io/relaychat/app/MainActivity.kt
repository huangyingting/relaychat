package io.relaychat.app

import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine

class MainActivity : FlutterActivity() {
    private var blePlugin: RelayMeshBlePlugin? = null

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        blePlugin = RelayMeshBlePlugin.registerWith(flutterEngine, this)
    }

    override fun onDestroy() {
        blePlugin?.stopAll()
        super.onDestroy()
    }
}
