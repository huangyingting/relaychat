# RelayChat (微联) Client App

Multi-platform Flutter desktop & mobile client (`io.relaychat.app`) backed by the Rust sovereign multi-plane engine (`native/relaychat_nostr`) and pure-Dart reactive domain (`packages/relaychat_core`, `packages/relaychat_native`, `packages/relaychat_ui`).

## Supported Platforms

| Platform | Target Directory | Native Engine Bundling |
| :--- | :--- | :--- |
| Android | `android/` | `android/app/src/main/jniLibs/{arm64-v8a,armeabi-v7a,x86_64}/librelaychat_nostr.so` |
| iOS | `ios/` | `ios/Frameworks/RelayChatNostr.xcframework` (`DynamicLibrary.process()`) |
| Linux | `linux/` | `build/linux/x64/release/bundle/lib/librelaychat_nostr.so` |
| macOS | `macos/` | `RelayChat.app/Contents/Frameworks/librelaychat_nostr.dylib` |
| Windows | `windows/` | `build/windows/x64/runner/Release/relaychat_nostr.dll` |

## Local Build & Run

From the repository root:

```sh
# 1. Build the Rust native multi-plane engine for the current OS
./scripts/build_mobile_native.sh

# 2. Fetch dependencies, test, and build
cd apps/relaychat
flutter pub get
flutter test
flutter build linux --release
./build/linux/x64/release/bundle/relaychat
```

Application ID across all platforms: `io.relaychat.app`.

