import Flutter
import UIKit

@main
@objc class AppDelegate: FlutterAppDelegate {
    private var blePlugin: RelayMeshBlePlugin?

    override func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
    ) -> Bool {
        if let controller = window?.rootViewController as? FlutterViewController {
            blePlugin = RelayMeshBlePlugin.register(with: controller.binaryMessenger)
        }
        GeneratedPluginRegistrant.register(with: self)
        return super.application(application, didFinishLaunchingWithOptions: launchOptions)
    }
}
