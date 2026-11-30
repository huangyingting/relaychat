import Flutter
import UIKit

@main
@objc class AppDelegate: FlutterAppDelegate {
    private var blePlugin: RelayMeshBlePlugin?
    private var hostPlugin: RelayChatHostPlugin?

    override func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
    ) -> Bool {
        GeneratedPluginRegistrant.register(with: self)
        let ok = super.application(application, didFinishLaunchingWithOptions: launchOptions)
        if let controller = window?.rootViewController as? FlutterViewController {
            blePlugin = RelayMeshBlePlugin.register(with: controller.binaryMessenger)
            hostPlugin = RelayChatHostPlugin.register(
                with: controller.binaryMessenger,
                rootController: controller
            )
        }
        return ok
    }
}
