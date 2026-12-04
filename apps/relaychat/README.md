# RelayChat (微联) Client App

> **Back to Hub**: [Documentation Hub](../../docs/README.md) · [Getting Started](../../docs/developer/getting-started.md) · [Build & Release Guide](../../docs/developer/build-and-release.md)

Multi-platform Flutter desktop & mobile client (`v0.2.1`, application ID `io.relaychat.app`) backed by the Rust sovereign multi-plane engine (`native/relaychat_nostr`) and pure-Dart reactive domain (`packages/relaychat_core`, `packages/relaychat_native`, `packages/relaychat_ui`).

## Supported Platforms & Host Bridges

| Platform | Target Directory | Host Plugins & Native Engine Bundling |
| :--- | :--- | :--- |
| **Android** | `android/` | `RelayMeshBlePlugin.kt`, `RelayChatHostPlugin.kt`, `RelayChatConnectionService.kt` · `android/app/src/main/jniLibs/{arm64-v8a,armeabi-v7a,x86_64}/librelaychat_nostr.so` |
| **iOS** | `ios/` | `RelayMeshBlePlugin.swift`, `RelayChatHostPlugin.swift` · `ios/Frameworks/RelayChatNostr.xcframework` (`DynamicLibrary.process()`) |
| **Linux** | `linux/` | C++ GTK3 runner + `io.relaychat.media/host` channel · `build/linux/x64/release/bundle/lib/librelaychat_nostr.so` |
| **macOS** | `macos/` | Cocoa runner · `RelayChat.app/Contents/Frameworks/librelaychat_nostr.dylib` |
| **Windows** | `windows/` | Win32 runner · `build/windows/x64/runner/Release/relaychat_nostr.dll` |

## Local Build & Verification

From the repository root:

```sh
# 1. Build the Rust native multi-plane engine for the current OS
./scripts/build_mobile_native.sh

# 2. Fetch dependencies, analyze, test, and build release bundle
cd apps/relaychat
flutter pub get
flutter analyze --fatal-infos
flutter test
flutter build linux --release
./build/linux/x64/release/bundle/relaychat
```

For cross-compilation (`--android`, `--ios`, `--macos`, `--windows`), signing secrets, and standardized release artifact naming, see [Build & Release Guide](../../docs/developer/build-and-release.md).

