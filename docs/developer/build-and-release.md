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

### Android (Per-ABI Split APKs & Play Store AAB)

Requires Android NDK `27.2.12479018` (`ANDROID_NDK_HOME`) and `cargo-ndk` (`cargo install cargo-ndk --locked`).

```sh
./scripts/build_mobile_native.sh --android
cd apps/relaychat
flutter pub get
flutter build apk --release --split-per-abi --split-debug-info=build/app/symbols --obfuscate
flutter build appbundle --release --split-debug-info=build/app/symbols --obfuscate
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
| Android (ARM64 — Recommended) | `relaychat-<version>-android-arm64-v8a.apk` | Lean compressed split APK for modern 64-bit devices (`~25–30 MB`) |
| Android (ARMv7 32-bit) | `relaychat-<version>-android-armeabi-v7a.apk` | Split APK for legacy 32-bit ARM devices |
| Android (x86_64) | `relaychat-<version>-android-x86_64.apk` | Split APK for emulators & x86_64 Chromebooks |
| Android (Play Store) | `relaychat-<version>-android.aab` | Signed Android App Bundle |
| iOS (ARM64) | `relaychat-<version>-ios-arm64-unsigned.ipa` | Unsigned IPA ready for ad-hoc or enterprise re-signing |
| Linux (x64) | `relaychat-<version>-linux-x64.tar.gz` | Portable tarball (`relaychat` + `lib/librelaychat_nostr.so` + `librelaychat_sherpa.so`) |
| macOS (ARM64) | `relaychat-<version>-macos-arm64.zip` | `RelayChat.app` bundle with embedded `librelaychat_nostr.dylib` + `librelaychat_sherpa.dylib` |
| Windows (x64) | `relaychat-<version>-windows-x64.zip` | Portable zip (`relaychat.exe` + `relaychat_nostr.dll` + `relaychat_sherpa.dll`) |
| Self-Host Services | `relaychatd-<version>-linux-x64`, `relaychat-bot-<version>-linux-x64` | Standalone Linux x64 Rust service binaries |
| Checksums | `SHA256SUMS.txt` | Sorted SHA-256 digest manifest covering all release files |

---

## 4. 3-File CI, CD & `dev -> main` Release Automation (`.github/workflows/`)

| Workflow | Trigger | Purpose |
| :--- | :--- | :--- |
| `.github/workflows/ci.yml` | Push to `dev`/`main`, Pull Requests, Manual | **Smart path-filtered 7-job CI**: always runs `security-and-contracts` (40s: `gitleaks`, blocking `cargo-audit`, version parity, shell lint, OpenAPI/SQLite/PG16 live DDL & doc-hub check), skips heavy native/desktop jobs on docs-only commits, runs full 5-platform verification on `dev -> main` PRs & `main`, and automatically maintains the single rolling **`dev -> main` Release PR** on every push to `dev` |
| `.github/workflows/deploy-vm.yml` | Called in parallel by `release.yml`, or standalone `workflow_dispatch` (`ref` / `rollback_image`) | Builds & pushes `deploy/Dockerfile.relaychatd` to GHCR, runs **Trivy** `CRITICAL` CVE scan, deploys via WebStack to `relaychat.genisisiq.com`, and runs **`verify-live`** (`/v1/healthz`, `x-request-id`, `/v1/capabilities`, and `403` guards on `/v1/diagnostics/summary` & `/metrics`). Standalone dispatch enables 2-minute server hotfixes or instant rollback without waiting for client builds |
| `.github/workflows/release.yml` | After `CI` passes on `main`, push tag `v*`, or Manual `workflow_dispatch` | **Single-DAG unified release pipeline**: auto-computes next SemVer from Conventional Commits, syncs `pubspec.yaml` / `Cargo.toml` / `Cargo.lock` / `CHANGELOG.md`, tags `vX.Y.Z` & fast-forwards `dev`, then runs **`deploy-server` + all 5 signed client platforms** (per-ABI Android APKs + AAB, Linux, Windows, macOS, iOS, `librelaychat_sherpa`, Rust services) in parallel, and publishes directly to **GitHub Releases** with `SHA256SUMS.txt` |

### Cutting a New Versioned Release (`dev -> main` Workflow)

1. Do all day-to-day development on `dev` (or feature branches merged into `dev`). Every push to `dev` runs path-filtered CI and refreshes the single open **`dev -> main` Release PR** with an up-to-date SemVer & Changelog preview.
2. When ready to ship a release, review the green 5-platform CI checks on the `dev -> main` PR and click **Merge**.
3. Merging into `main` automatically runs `CI` and then launches the single-DAG **`Release`** pipeline: bumps versions + `CHANGELOG.md`, tags `vX.Y.Z`, fast-forwards `dev`, deploys `relaychatd` live (`Deploy VM`), builds all 5 signed platform packages, and publishes directly to **GitHub Releases**.

### Required Repository Secrets for Tagged Android Releases

Tagged (`v*`) or published (`publish_release=true`) Android releases **fail fast** unless these secrets are configured (non-tag dry-run dispatches opt into debug signing automatically):
- `RELAYCHAT_KEYSTORE_BASE64` — Base64-encoded JKS/PKCS12 keystore (decoded under `umask 077` in the runner)
- `RELAYCHAT_KEYSTORE_PASSWORD`
- `RELAYCHAT_KEY_ALIAS`
- `RELAYCHAT_KEY_PASSWORD`
