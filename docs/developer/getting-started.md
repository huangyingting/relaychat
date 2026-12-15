# Developer Getting Started Guide

> **Back to Hub**: [Documentation Hub](../README.md) · **Next**: [Build & Release Guide](build-and-release.md)

This guide covers everything needed to set up a local development environment, understand the repository layout, run RelayChat locally, and execute the full verification suite across Rust, C/C++, Kotlin, Swift, Dart, Flutter, PostgreSQL/SQLite DDL, and Python contract validators.

---

## 1. Toolchain Prerequisites

| Component | Recommended Version | Notes |
| :--- | :--- | :--- |
| **Rust** | `1.100+` (`edition = "2024"`) | With `rustfmt`, `clippy`, and optional `llvm-tools-preview` (`cargo-llvm-cov`) |
| **Flutter / Dart** | Flutter `3.50+` / Dart `3.14+` | Used by `packages/relaychat_*` and `apps/relaychat` |
| **Linux Desktop Build & Test Deps** | `clang`, `llvm`, `lld`, `cmake`, `ninja-build`, `pkg-config`, `libgtk-3-dev`, `libcurl4-openssl-dev`, `xvfb` | Required to compile Linux Flutter host runner (`sentry-native` needs `libcurl4-openssl-dev`), C ASR shims, and GTK tray tests |
| **Python 3** | `3.12+` | Required for `tools/validate_design.py` and `tools/tests` |
| **Mobile Cross-Build (Optional)** | Android NDK `27.2.12479018` + `cargo-ndk` + JDK 21, or macOS + Xcode | Required for Android APK/AAB, Android JUnit, or iOS/macOS builds |

---

## 2. Repository Layout

```text
.
├── apps/relaychat/                # Standalone multi-platform Flutter app (io.relaychat.app)
│   ├── android/                   # Kotlin host plugins (BLE, Keystore KEK, SecurityGuards, ConnectionService)
│   ├── ios/                       # Swift host plugins (CoreBluetooth, Keychain KEK, CallKit)
│   ├── linux/                     # C++ GTK3 runner + Secret Service KEK + GTK/security native tests
│   ├── macos/                     # macOS Cocoa runner + Keychain KEK + Swift RunnerTests
│   └── windows/                   # Win32 C++ runner + DPAPI KEK
├── packages/
│   ├── relaychat_core/            # Pure-Dart domain models, QR encoder, reactive RelayChatController
│   ├── relaychat_native/          # 5-Isolate / 4-Lane C-ABI FFI bridge (WorkerIsolateEngineGateway) + real-stack E2E
│   └── relaychat_ui/              # WeChat-style Material 3 UI, offline ASR client, opt-in GlitchTip/Sentry diagnostics
├── native/
│   ├── relaychat_nostr/           # Rust multi-plane crypto/protocol engine, encrypted SQLite vault, fuzz targets & CLI bot
│   └── relaychat_asr/             # First-party C FFI offline ASR shims (librelaychat_sherpa / librelaychat_crispasr) + CTest
├── services/relaychatd/           # Pure-Rust (axum + rusqlite WAL) Auxiliary, Blossom, Call Admission & Metrics daemon
├── deploy/                        # Dockerfile, Caddyfile, Prometheus config & Docker Compose (--profile selfhost / observability)
├── api/                           # OpenAPI 3.1 & JSON Schema machine-validated contracts
├── schema/                        # Canonical SQLite (client.sql) & PostgreSQL (services.sql, calls.sql)
├── scripts/                       # Cross-platform engine & ASR shim build scripts (build_mobile_native.sh, build_asr_native.sh)
├── research/                      # Clean-room reverse-engineering & protocol research datasets
├── tools/                         # Design contract & doc-hub validator + APK/JADX/ELF inspectors
└── docs/                          # Systematic documentation hub (see docs/README.md)
```

---

## 3. Running RelayChat Locally (Desktop)

### Step 1 — Build the Rust Native Engine

```sh
# Release build via helper script (produces target/release/librelaychat_nostr.so/.dylib/.dll)
./scripts/build_mobile_native.sh

# Local fault-injection Nostr relay fixture used by relaychat_native integration tests
cargo build --manifest-path native/relaychat_nostr/Cargo.toml --release --locked --example local_relay
```

> **Dev-Mode Library Selection**: In non-product builds, `WorkerIsolateEngineGateway` automatically inspects both `native/relaychat_nostr/target/debug/` and `target/release/` and loads the **most recently modified** library so fresh builds are never shadowed by stale artifacts. You can also pin an explicit path with `--dart-define=RELAYCHAT_NATIVE_LIBRARY=/abs/path/to/lib`.

### Step 2 — Optional Local Auxiliary Service (`relaychatd`) & Test Relay

```sh
# Terminal A: Optional local test Nostr relay (test fixture only — not for production)
./native/relaychat_nostr/target/release/examples/local_relay

# Terminal B: Optional local Pure-Rust Auxiliary + Blossom + Call Admission daemon (SQLite WAL)
cargo build --manifest-path services/relaychatd/Cargo.toml --locked --release --bin relaychatd
./services/relaychatd/target/release/relaychatd --listen 127.0.0.1:8787
```

### Step 3 — Run the Flutter App

```sh
cd apps/relaychat
flutter pub get
flutter run -d linux   # or -d macos / -d windows
```

---

## 4. Verification & Test Suite by Layer

Run targeted checks for the subsystem you modify, or run all layers before opening a pull request:

### Pure-Rust Backend (`services/relaychatd`)

```sh
cargo fmt --manifest-path services/relaychatd/Cargo.toml --check
cargo clippy --manifest-path services/relaychatd/Cargo.toml --all-targets --locked -- -D warnings
cargo test --manifest-path services/relaychatd/Cargo.toml --locked
cargo build --manifest-path services/relaychatd/Cargo.toml --locked --release --bin relaychatd
```

### Rust Multi-Plane Engine (`native/relaychat_nostr`)

```sh
cargo fmt --manifest-path native/relaychat_nostr/Cargo.toml --check
cargo clippy --manifest-path native/relaychat_nostr/Cargo.toml --all-targets --locked -- -D warnings
cargo test --manifest-path native/relaychat_nostr/Cargo.toml --locked
cargo build --manifest-path native/relaychat_nostr/Cargo.toml --locked --release --lib
```

### First-Party C ASR Shim & Linux/Android/macOS Native Tests

```sh
# C ASR FFI shim tests (Stub ABI + Full Mock Sherpa/CrispASR under ASan/UBSan)
cmake -S native/relaychat_asr -B /tmp/rc-asr-test -DRELAYCHAT_ASR_TARGET=sherpa -DRELAYCHAT_ASR_BUILD_TESTS=ON
cmake --build /tmp/rc-asr-test && ctest --test-dir /tmp/rc-asr-test --output-on-failure

# Linux C++ Secret Service KEK & GTK3 XEmbed system tray tests
clang++ -std=c++17 -Wall -Wextra -Werror apps/relaychat/linux/test/linux_security_helpers_test.cc \
  $(pkg-config --cflags --libs gio-2.0 glib-2.0) -o /tmp/linux_sec_test && /tmp/linux_sec_test
clang++ -std=c++14 apps/relaychat/linux/test/system_tray_test.cc \
  $(pkg-config --cflags --libs gtk+-3.0) -o /tmp/tray_test && xvfb-run -a /tmp/tray_test

# Android Kotlin JUnit tests (deep-link nonce guard, anti-SSRF UnifiedPush, Wi-Fi Direct peer link)
(cd apps/relaychat && flutter build apk --config-only && (cd android && ./gradlew testDebugUnitTest --no-daemon))
```

### Pure-Dart Core, Real-Stack FFI E2E, Flutter UI & Real-Engine UI E2E

```sh
(cd packages/relaychat_core && dart pub get && dart format --output=none --set-exit-if-changed . && dart analyze && dart test)
(cd packages/relaychat_native && dart pub get && dart format --output=none --set-exit-if-changed . && dart analyze && dart test)
(cd packages/relaychat_ui && flutter pub get && dart format --output=none --set-exit-if-changed lib test && flutter analyze && flutter test --coverage)
(cd apps/relaychat && flutter pub get && dart format --output=none --set-exit-if-changed lib test && flutter analyze && flutter test)
```

> `relaychat_native` (`real_stack_e2e_test.dart`) and `apps/relaychat` (`real_engine_ui_e2e_test.dart`) execute against the **real** compiled `librelaychat_nostr` library, `local_relay`, and `relaychatd` binary; rebuild them whenever Rust code changes.

### Security Audits, Design Contracts, OpenAPI, SQL Schemas & Doc Hub (`tools/`)

```sh
cargo audit --ignore RUSTSEC-2026-0620 -f services/relaychatd/Cargo.lock
cargo audit --ignore RUSTSEC-2026-0620 --ignore RUSTSEC-2026-0387 --ignore RUSTSEC-2026-0330 --ignore RUSTSEC-2026-0331 -f native/relaychat_nostr/Cargo.lock
python3 -m venv .venv-design
.venv-design/bin/pip install -r tools/requirements-design.txt
.venv-design/bin/python -m unittest discover -s tools/tests -v
.venv-design/bin/python tools/validate_design.py
bash -n scripts/build_mobile_native.sh scripts/build_asr_native.sh
```

---

## 5. Common Development Pitfalls

- **Vault Directory Isolation**: Set `RELAYCHAT_DATA_DIR=/tmp/relaychat-dev-a` (or `--dart-define=RELAYCHAT_DATA_DIR=...`) when launching two desktop instances simultaneously so each instance owns its own encrypted SQLite vault.
- **Version Parity**: CI enforces that `apps/relaychat/pubspec.yaml` (`X.Y.Z`) and `native/relaychat_nostr/Cargo.toml` (`version = "X.Y.Z"`) match so native crash/diagnostic reports carry the exact release version.
- **Rust ↔ Dart FFI Mismatches**: Whenever adding a command or event to `native/relaychat_nostr/src/ffi.rs`, update `api/native-bridge.json`, `api/native-types.schema.json`, `packages/relaychat_core`, and `packages/relaychat_native`, then run `tools/validate_design.py` to verify contract parity.
- **Rust `relaychatd` ↔ OpenAPI Drift**: `tools/validate_design.py` automatically compares registered routes in `services/relaychatd/src/server.rs` against `api/relaychat-services.openapi.yaml` and `api/relaychat-calls.openapi.yaml`. Keep both synchronized in the same commit.
