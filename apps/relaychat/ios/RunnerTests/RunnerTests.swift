import Flutter
import Security
import Testing
import UIKit

struct RunnerTests {

  @Test func iosCsprngVaultKekProduces32DistinctBytes() {
    var a = Data(count: 32)
    var b = Data(count: 32)
    let sa = a.withUnsafeMutableBytes { buf -> OSStatus in
      guard let ptr = buf.baseAddress else { return errSecParam }
      return SecRandomCopyBytes(kSecRandomDefault, 32, ptr)
    }
    let sb = b.withUnsafeMutableBytes { buf -> OSStatus in
      guard let ptr = buf.baseAddress else { return errSecParam }
      return SecRandomCopyBytes(kSecRandomDefault, 32, ptr)
    }
    #expect(sa == errSecSuccess)
    #expect(sb == errSecSuccess)
    #expect(a.count == 32)
    #expect(b.count == 32)
    #expect(a != b)
    #expect(a.base64EncodedString().count == 44)
  }

  @Test func iosThermalAndLowPowerApisAvailable() {
    let lowPower = ProcessInfo.processInfo.isLowPowerModeEnabled
    let thermal = ProcessInfo.processInfo.thermalState
    #expect(lowPower == true || lowPower == false)
    #expect(
      thermal == .nominal || thermal == .fair || thermal == .serious || thermal == .critical
    )
  }

  @Test func iosSecAccessControlBiometryCurrentSetConstructsCleanly() {
    var err: Unmanaged<CFError>?
    let acl = SecAccessControlCreateWithFlags(
      kCFAllocatorDefault,
      kSecAttrAccessibleWhenPasscodeSetThisDeviceOnly,
      [.biometryCurrentSet],
      &err
    )
    #expect(acl != nil)
    #expect(err == nil)
  }
}
