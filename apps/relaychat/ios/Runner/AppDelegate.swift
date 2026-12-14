import Flutter
import UIKit

@main
@objc class AppDelegate: FlutterAppDelegate {
    private var blePlugin: RelayMeshBlePlugin?
    private var hostPlugin: RelayChatHostPlugin?
    private var privacyBlurView: UIVisualEffectView?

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
        if let url = launchOptions?[.url] as? URL {
            hostPlugin?.dispatchDeepLink(url.absoluteString)
        }
        return ok
    }

    override func application(
        _ app: UIApplication,
        open url: URL,
        options: [UIApplication.OpenURLOptionsKey: Any] = [:]
    ) -> Bool {
        if url.scheme?.lowercased() == "relaychat" {
            hostPlugin?.dispatchDeepLink(url.absoluteString)
            return true
        }
        return super.application(app, open: url, options: options)
    }

    override func applicationWillResignActive(_ application: UIApplication) {
        if (hostPlugin?.screenPrivacyEnabled ?? true), privacyBlurView == nil, let win = window {
            let blur = UIVisualEffectView(effect: UIBlurEffect(style: .regular))
            blur.frame = win.bounds
            blur.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            let opaqueBacking = UIView(frame: blur.bounds)
            opaqueBacking.backgroundColor = .systemBackground
            opaqueBacking.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            blur.contentView.addSubview(opaqueBacking)
            win.addSubview(blur)
            privacyBlurView = blur
        }
        super.applicationWillResignActive(application)
    }

    override func applicationDidBecomeActive(_ application: UIApplication) {
        privacyBlurView?.removeFromSuperview()
        privacyBlurView = nil
        super.applicationDidBecomeActive(application)
    }

    override func applicationWillTerminate(_ application: UIApplication) {
        blePlugin?.stopAll()
        hostPlugin?.dispose()
        super.applicationWillTerminate(application)
    }
}
