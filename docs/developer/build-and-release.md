# Build, Packaging & Multi-Platform Release Guide

> **Back to Hub**: [Documentation Hub](../README.md) · **Previous**: [Getting Started](getting-started.md)

RelayChat ships a single unified client (`apps/relaychat`, application ID `io.relaychat.app`) across **Android, iOS, Linux, macOS, and Windows**, bundling the Rust multi-plane engine (`native/relaychat_nostr`) into each platform package.

---

## 1. Native Engine Cross-Compilation (`scripts/build_mobile_native.sh`)

The helper script `scripts/build_mobile_native.sh` compiles `native/relaychat_nostr` with `--release --lib --locked` and `umask 022` (so packaged shared libraries have standard readable permissions):

```sh
./scripts/build_mobile_native.sh --linux     # target/release/librelaychat_nostr.so
./scripts/build_mobile_native.sh --macos     # target/release/librelaychat_nostr.dylib
./scripts/build_mobile_native.sh --windows   # target/release/relaychat_nostr.dll
./scripts/build_mobile_native.sh --android   # apps/relaychat/android/app/src/main/jniLibs/{arm64-v8a,armeabi-v7a,x86_64}/librelaychat_nostr.so
./scripts/build_mobile_native.sh --ios       # apps/relaychat/ios/Frameworks/RelayChatNostr.xcframework
./scripts/build_mobile_native.sh --all       # Current host desktop target + Android (+ iOS on macOS)
```

| Platform | Required Native Artifact | Bundled Location Inside Client |
| :--- | :--- | :--- |
| **Android** | `librelaychat_nostr.so` (`arm64-v8a`, `armeabi-v7a`, `x86_64`) | `lib/<abi>/librelaychat_nostr.so` inside APK/AAB |
| **iOS** | `RelayChatNostr.xcframework` (`aarch64-apple-ios` + universal simulator `.a`) | Statically linked into `Runner.app` (`DynamicLibrary.process()`) |
| **Linux x64** | `librelaychat_nostr.so` | `bundle/lib/librelaychat_nostr.so` |
| **macOS ARM64** | `librelaychat_nostr.dylib` (`@rpath/librelaychat_nostr.dylib`) | `RelayChat.app/Contents/Frameworks/librelaychat_nostr.dylib` |
| **Windows x64** | `relaychat_nostr.dll` | `Release/relaychat_nostr.dll` beside `relaychat.exe` |

### First-Party Offline ASR Shims (`scripts/build_asr_native.sh`)

Release builds also compile and bundle RelayChat's first-party C FFI offline speech shim (`native/relaychat_asr/`, linked against `k2-fsa/sherpa-onnx` `v1.12.14`) so SenseVoice Small offline voice transcription works out-of-the-box without external runtimes:

| Platform | Bundled ASR Artifacts |
| :--- | :--- |
| **Android** | `lib/<abi>/{librelaychat_sherpa.so, libsherpa-onnx-c-api.so, libonnxruntime.so}` |
| **Linux x64** | `bundle/lib/{librelaychat_sherpa.so, libsherpa-onnx-c-api.so, libonnxruntime.so}` |
| **macOS ARM64** | `RelayChat.app/Contents/Frameworks/{librelaychat_sherpa.dylib, libsherpa-onnx-c-api.dylib, libonnxruntime*.dylib}` |
| **Windows x64** | `Release/{relaychat_sherpa.dll, sherpa-onnx-c-api.dll, onnxruntime*.dll}` |

---

## 2. Platform Release Builds (Local)

### Linux x64

```sh
./scripts/build_mobile_native.sh --linux
cd apps/relaychat
flutter pub get
flutter build linux --release

VERSION="v$(awk '/^version:/ {print $2}' pubspec.yaml | cut -d+ -f1)"
STAGE="relaychat-${VERSION}-linux-x64"
mkdir -p "dist/${STAGE}"
cp -a build/linux/x64/release/bundle/. "dist/${STAGE}/"
tar -C dist -czf "dist/${STAGE}.tar.gz" "${STAGE}"
rm -rf "dist/${STAGE}"
```

### Android (Universal APK, ARM64 Split APK, AAB)

Requires Android NDK `27.2.12479018` (`ANDROID_NDK_HOME`) and `cargo-ndk` (`cargo install cargo-ndk --locked`).

```sh
./scripts/build_mobile_native.sh --android
cd apps/relaychat
flutter pub get
flutter build apk --release
flutter build apk --release --split-per-abi --target-platform android-arm64
flutter build appbundle --release
```

Release builds are **R8-minified and resource-shrunk** (`proguard-rules.pro`) and **fail fast** if no release keystore is configured:
- **Production signing**: set `RELAYCHAT_KEYSTORE_PATH`, `RELAYCHAT_KEYSTORE_PASSWORD`, `RELAYCHAT_KEY_ALIAS`, and `RELAYCHAT_KEY_PASSWORD`.
- **Local / CI dry-run testing only**: pass `-PallowDebugReleaseSigning` or set `RELAYCHAT_ALLOW_DEBUG_RELEASE_SIGNING=1` to opt into debug signing explicitly.

### macOS ARM64

```sh
./scripts/build_mobile_native.sh --macos
cd apps/relaychat
flutter pub get
flutter build macos --release

APP_BUNDLE="build/macos/Build/Products/Release/RelayChat.app"
mkdir -p "${APP_BUNDLE}/Contents/Frameworks"
cp ../../native/relaychat_nostr/target/release/librelaychat_nostr.dylib \
  "${APP_BUNDLE}/Contents/Frameworks/librelaychat_nostr.dylib"
install_name_tool -id "@rpath/librelaychat_nostr.dylib" \
  "${APP_BUNDLE}/Contents/Frameworks/librelaychat_nostr.dylib"
codesign --force --deep --sign - "${APP_BUNDLE}"
```

### iOS ARM64 (Unsigned IPA)

```sh
./scripts/build_mobile_native.sh --ios
cd apps/relaychat
flutter pub get
(cd ios && pod install --repo-update)
flutter build ios --release --no-codesign
mkdir -p dist/Payload
cp -R build/ios/iphoneos/Runner.app dist/Payload/RelayChat.app
(cd dist && zip -qry "relaychat-vX.Y.Z-ios-arm64-unsigned.ipa" Payload)
rm -rf dist/Payload
```

### Windows x64

```powershell
cargo build --manifest-path native/relaychat_nostr/Cargo.toml --release --lib --locked
Set-Location apps/relaychat
flutter pub get
flutter build windows --release
```

---

## 3. Standardized Release Artifact Naming

Every official release uses a consistent naming schema derived from `apps/relaychat/pubspec.yaml` (`vX.Y.Z`):

| Platform | Standardized Filename | Notes |
| :--- | :--- | :--- |
| Android (Universal) | `relaychat-<version>-android-universal.apk` | Bundles `arm64-v8a`, `armeabi-v7a`, `x86_64` |
| Android (ARM64) | `relaychat-<version>-android-arm64-v8a.apk` | Smaller split APK for modern 64-bit devices |
| Android (Play Store) | `relaychat-<version>-android.aab` | Android App Bundle |
| iOS (ARM64) | `relaychat-<version>-ios-arm64-unsigned.ipa` | Unsigned IPA ready for ad-hoc or enterprise re-signing |
| Linux (x64) | `relaychat-<version>-linux-x64.tar.gz` | Portable tarball (`relaychat` + `lib/librelaychat_nostr.so`) |
| macOS (ARM64) | `relaychat-<version>-macos-arm64.zip` | `RelayChat.app` bundle with embedded `librelaychat_nostr.dylib` |
| Windows (x64) | `relaychat-<version>-windows-x64.zip` | Portable zip (`relaychat.exe` + `relaychat_nostr.dll`) |
| Checksums | `SHA256SUMS.txt` | Sorted SHA-256 digest manifest covering all release files |

---

## 4. CI, CD & Release Automation (`.github/workflows/`)

| Workflow | Trigger | Purpose |
| :--- | :--- | :--- |
| `.github/workflows/relaychat.yml` | Push to `main`, Pull Requests, Manual | **7 parallel cached jobs**: Security (`gitleaks`, blocking `cargo-audit`, version parity, OpenAPI/SQLite/PG16 live DDL & doc-hub check), Rust (`relaychatd` + `relaychat_nostr` + `cargo-llvm-cov`), Flutter packages + real-engine E2E + LCOV, Linux native tests (C ASR ASan/UBSan CTest, Secret Service KEK, GTK tray) + release bundle, Android Kotlin JUnit + R8 APK compile, macOS Swift Keychain compile + `RunnerTests`, and Windows DPAPI + Rust DLL compile |
| `.github/workflows/deploy-vm.yml` | After `RelayChat checks` passes on `main`, or Manual (`ref` / `rollback_image`) | Builds & pushes `deploy/Dockerfile.relaychatd` to GHCR, runs **Trivy** `CRITICAL` CVE scan, deploys via WebStack to `relaychat.genisisiq.com`, and executes automated post-deploy **Live Smoke Verification** (`/v1/healthz`, `/v1/capabilities`, `x-request-id`, and `403` guards on `/v1/diagnostics/summary` & `/metrics`) |
| `.github/workflows/relaychat-release.yml` | Push tag `v*`, or Manual `workflow_dispatch` | Validates tag against `apps/relaychat/pubspec.yaml`, runs Android JUnit, builds all 5 client platforms + `librelaychat_sherpa` + Rust self-host services (`relaychatd`, `relaychat_bot`), verifies native library packaging, generates `SHA256SUMS.txt`, and publishes the GitHub Release |

### Cutting a New Versioned Release

1. Bump `version:` in **both** `apps/relaychat/pubspec.yaml` and `native/relaychat_nostr/Cargo.toml` (CI enforces exact `X.Y.Z` parity), plus `packages/relaychat_{core,native,ui}/pubspec.yaml` if package contracts changed.
2. Run the full verification suite ([Getting Started §4](getting-started.md#4-verification--test-suite-by-layer)).
3. Commit and push to `main` and wait for all 7 CI jobs + `Deploy VM` to pass.
4. Tag and push matching `pubspec.yaml`:
   ```sh
   git tag -a v0.2.2 -m "RelayChat v0.2.2"
   git push origin v0.2.2
   ```
5. The `RelayChat Release` workflow validates the tag, builds all five platform bundles (including `librelaychat_sherpa`), computes `SHA256SUMS.txt`, and publishes the GitHub Release.

### Required Repository Secrets for Tagged Android Releases

Tagged (`v*`) or published (`publish_release=true`) Android releases **fail fast** unless these secrets are configured (non-tag dry-run dispatches opt into debug signing automatically):
- `RELAYCHAT_KEYSTORE_BASE64` — Base64-encoded JKS/PKCS12 keystore (decoded under `umask 077` in the runner)
- `RELAYCHAT_KEYSTORE_PASSWORD`
- `RELAYCHAT_KEY_ALIAS`
- `RELAYCHAT_KEY_PASSWORD`
