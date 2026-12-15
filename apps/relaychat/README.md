# RelayChat (微联) Client App

> **Back to Hub**: [Documentation Hub](../../docs/README.md) · [Getting Started](../../docs/developer/getting-started.md) · [Build & Release Guide](../../docs/developer/build-and-release.md)

Multi-platform Flutter desktop & mobile client (`v0.2.1`, application ID `io.relaychat.app`) backed by the Rust sovereign multi-plane engine (`native/relaychat_nostr`) and pure-Dart reactive domain (`packages/relaychat_core`, `packages/relaychat_native`, `packages/relaychat_ui`).

## Supported Platforms & Host Bridges

| Platform | Target Directory | Host Plugins & Native Engine Bundling |
| :--- | :--- | :--- |
| **Android** | `android/` | `RelayMeshBlePlugin.kt`, `RelayChatHostPlugin.kt` (Keystore KEK, async audio, GPS, network transport), `RelayChatSecurityGuards.kt`, `RelayChatUnifiedPushReceiver.kt`, `RelayChatConnectionService.kt`, `network_security_config.xml` · `jniLibs/{arm64-v8a,armeabi-v7a,x86_64}/{librelaychat_nostr.so, librelaychat_sherpa.so}` |
| **iOS** | `ios/` | `RelayMeshBlePlugin.swift`, `RelayChatHostPlugin.swift` (Keychain KEK, CallKit, biometrics) · `ios/Frameworks/RelayChatNostr.xcframework` (`DynamicLibrary.process()`) |
| **Linux** | `linux/` | C++ GTK3 runner + Secret Service KEK (`linux_security_helpers.h`) + XEmbed system tray · `bundle/lib/{librelaychat_nostr.so, librelaychat_sherpa.so}` |
| **macOS** | `macos/` | Cocoa runner + macOS Keychain KEK (`MainFlutterWindow.swift`) + Swift `RunnerTests` · `RelayChat.app/Contents/Frameworks/{librelaychat_nostr.dylib, librelaychat_sherpa.dylib}` |
| **Windows** | `windows/` | Win32 runner + DPAPI KEK (`flutter_window.cpp`) · `Release/{relaychat_nostr.dll, relaychat_sherpa.dll}` |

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

### First-Party Offline Voice Transcription (`native/relaychat_asr/`)

RelayChat ships first-party C FFI offline speech shims (`native/relaychat_asr/`):
- **SenseVoice Small (`librelaychat_sherpa`)**: Built automatically in `.github/workflows/relaychat-release.yml` via `scripts/build_asr_native.sh` against `k2-fsa/sherpa-onnx` (`v1.12.14`) for Android, Linux, macOS, and Windows. The 228 MB INT8 ONNX pack (`zh`/`yue`/`en`/`ja`/`ko`/auto) is an opt-in SHA-256-verified in-app download.
- **Cohere Transcribe 2.0 Nano (`librelaychat_crispasr`)**: Optional desktop GGUF runtime (339 MB Q5_K model); set `RELAYCHAT_CRISPASR_LIB_DIR` before `flutter build linux --release` to bundle a locally built runtime (`librelaychat_crispasr.so` or dev-only read-only fallback). In release builds (`kReleaseMode`), only app-bundled libraries are loaded (no external `PATH`/system search).

For a real CPU smoke test with local fixtures (`nano.gguf` or SenseVoice `model.int8.onnx` + `tokens.txt`, plus sample WAVs), run from `packages/relaychat_ui`:

```sh
RELAYCHAT_NANO_FIXTURES=/absolute/path/to/fixtures flutter test test/cohere_transcribe_nano_test.dart
```

