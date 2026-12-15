import Cocoa
import FlutterMacOS
import Security

class MainFlutterWindow: NSWindow {
  private static let kekService = "io.relaychat.app"
  private static let kekAccount = "vault_kek"

  override func awakeFromNib() {
    let flutterViewController = FlutterViewController()
    let windowFrame = self.frame
    self.contentViewController = flutterViewController
    self.setFrame(windowFrame, display: true)

    RegisterGeneratedPlugins(registry: flutterViewController)
    registerHostChannel(messenger: flutterViewController.engine.binaryMessenger)

    super.awakeFromNib()
  }

  /// Issue #46: Exposes macOS Keychain-backed 32-byte Vault KEK so desktop
  /// vaults wrap `vault.key` in `KEK1` ciphertext instead of raw bytes on disk.
  private func registerHostChannel(messenger: FlutterBinaryMessenger) {
    let channel = FlutterMethodChannel(
      name: "io.relaychat.media/host",
      binaryMessenger: messenger
    )
    channel.setMethodCallHandler { [weak self] call, result in
      switch call.method {
      case "getOrCreateVaultKek":
        result(self?.getOrCreateVaultKek())
      default:
        result(FlutterMethodNotImplemented)
      }
    }
  }

  static func generateRandomVaultKekBytes() -> Data? {
    var raw = Data(count: 32)
    let genStatus = raw.withUnsafeMutableBytes { buf -> OSStatus in
      guard let ptr = buf.baseAddress else { return errSecParam }
      return SecRandomCopyBytes(kSecRandomDefault, 32, ptr)
    }
    guard genStatus == errSecSuccess else { return nil }
    return raw
  }

  static func getOrCreateVaultKek(
    service: String = kekService,
    account: String = kekAccount
  ) -> String? {
    let query: [String: Any] = [
      kSecClass as String: kSecClassGenericPassword,
      kSecAttrService as String: service,
      kSecAttrAccount as String: account,
      kSecReturnData as String: true,
      kSecMatchLimit as String: kSecMatchLimitOne,
    ]
    var item: CFTypeRef?
    let status = SecItemCopyMatching(query as CFDictionary, &item)
    if status == errSecSuccess, let data = item as? Data, data.count == 32 {
      return data.base64EncodedString()
    }
    guard let raw = generateRandomVaultKekBytes() else { return nil }
    let addQuery: [String: Any] = [
      kSecClass as String: kSecClassGenericPassword,
      kSecAttrService as String: service,
      kSecAttrAccount as String: account,
      kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
      kSecValueData as String: raw,
    ]
    SecItemDelete(query as CFDictionary)
    guard SecItemAdd(addQuery as CFDictionary, nil) == errSecSuccess else {
      return nil
    }
    return raw.base64EncodedString()
  }

  private func getOrCreateVaultKek() -> String? {
    return Self.getOrCreateVaultKek()
  }
}
