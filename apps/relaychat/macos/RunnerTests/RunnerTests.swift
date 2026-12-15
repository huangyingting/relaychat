import Cocoa
import FlutterMacOS
import Security
import Testing

@testable import RelayChat

struct RunnerTests {

  @Test func randomVaultKekHas32DistinctBytes() {
    let a = MainFlutterWindow.generateRandomVaultKekBytes()
    let b = MainFlutterWindow.generateRandomVaultKekBytes()
    #expect(a != nil)
    #expect(b != nil)
    #expect(a?.count == 32)
    #expect(b?.count == 32)
    #expect(a != b)
    #expect(a?.base64EncodedString().count == 44)
  }

  @Test func keychainVaultKekRoundTripWhenKeychainIsAccessible() {
    let service = "io.relaychat.app.test.\(UUID().uuidString)"
    let account = "vault_kek_unit_test"
    let deleteQuery: [String: Any] = [
      kSecClass as String: kSecClassGenericPassword,
      kSecAttrService as String: service,
      kSecAttrAccount as String: account,
    ]
    defer { SecItemDelete(deleteQuery as CFDictionary) }

    // Headless unsigned CI environments may disallow Keychain writes (errSecMissingEntitlement
    // / errSecInteractionNotAllowed); when Keychain succeeds, verify exact persistence & size.
    if let first = MainFlutterWindow.getOrCreateVaultKek(service: service, account: account) {
      let second = MainFlutterWindow.getOrCreateVaultKek(service: service, account: account)
      #expect(first == second)
      let decoded = Data(base64Encoded: first)
      #expect(decoded?.count == 32)
    }
  }
}
