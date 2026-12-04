# Developer Getting Started Guide

> **Back to Hub**: [Documentation Hub](../README.md) · **Next**: [Build & Release Guide](build-and-release.md)

This guide covers everything needed to set up a local development environment, understand the repository layout, run RelayChat locally, and execute the full verification suite across Rust, Go, Dart, Flutter, and Python contract validators.

---

## 1. Toolchain Prerequisites

| Component | Recommended Version | Notes |
| :--- | :--- | :--- |
| **Rust** | `1.100+` (`edition = "2024"`) | With `rustfmt` and `clippy` components |
| **Go** | `1.27+` | Required for `services/relaychatd` and Rust↔Go interop tests |
| **Flutter / Dart** | Flutter `3.50+` / Dart `3.14+` | Used by `packages/relaychat_*` and `apps/relaychat` |
| **Linux Desktop Build Deps** | `clang`, `llvm`, `lld`, `cmake`, `ninja-build`, `pkg-config`, `libgtk-3-dev` | Required to compile Linux Flutter host runner |
| **Python 3** | `3.12+` | Optional; required for `tools/validate_design.py` and `tools/tests` |
| **Mobile Cross-Build (Optional)** | Android NDK `27.2.12479018` + `cargo-ndk`, or macOS + Xcode | Required only for Android APK/AAB or iOS IPA builds |

---

## 2. Repository Layout

```text
.
├── apps/relaychat/                # Standalone multi-platform Flutter app (io.relaychat.app)
│   ├── android/                   # Kotlin host plugins (BLE, Keystore, ConnectionService)
│   ├── ios/                       # Swift host plugins (CoreBluetooth, Keychain, CallKit)
│   ├── linux/                     # C++ GTK3 runner + host MethodChannel
│   ├── macos/                     # macOS Cocoa runner
│   └── windows/                   # Win32 C++ runner
├── packages/
│   ├── relaychat_core/            # Pure-Dart domain models, QR encoder, RelayChatController
│   ├── relaychat_native/          # 3-Isolate C-ABI FFI bridge (WorkerIsolateEngineGateway)
│   └── relaychat_ui/              # WeChat-style Flutter UI + custom CJK WeChatControls kit
├── native/relaychat_nostr/        # Rust multi-plane crypto/protocol engine + CLI binary
├── services/relaychatd/           # Go zero-plaintext Auxiliary, Blossom & Call Admission daemon
├── deploy/                        # Dockerfile & Docker Compose stack (relaychatd + Postgres)
├── api/                           # OpenAPI 3.1 & JSON Schema machine-validated contracts
├── schema/                        # Canonical SQLite (client.sql) & PostgreSQL (services/calls.sql)
├── scripts/                       # Cross-platform native build script (build_mobile_native.sh)
├── tools/                         # Design contract validator & clean-room APK inspectors
└── docs/                          # Systematic documentation hub (see docs/README.md)
```

> **Note on Legacy Directories**: Root `lib/` and upstream `packages/0xchat-core`, `packages/base_framework`, `packages/business_modules`, `packages/nostr-dart`, and `packages/cashu-dart` are isolated historical bootstrap code and are **not** imported by `apps/relaychat`, `packages/relaychat_*`, `native/relaychat_nostr`, or `services/relaychatd`. See [Legacy Bootstrap Reference](../reference/legacy-bootstrap.md).

---

## 3. Running RelayChat Locally (Desktop)

### Step 1 — Build the Rust Native Engine

```sh
# Debug build (fast iteration) + local fault-injection Nostr relay example
cargo build --manifest-path native/relaychat_nostr/Cargo.toml --locked --lib --example local_relay

# Or release build via the helper script (produces target/release/librelaychat_nostr.so/.dylib/.dll)
./scripts/build_mobile_native.sh
```

> **Dev-Mode Library Selection**: In non-product builds, `WorkerIsolateEngineGateway` automatically inspects both `native/relaychat_nostr/target/debug/` and `target/release/` and loads the **most recently modified** library so fresh debug builds are never shadowed by stale release artifacts. You can still pin an explicit path with `--dart-define=RELAYCHAT_NATIVE_LIBRARY=/abs/path/to/lib`.

### Step 2 — Optional Local Auxiliary Service (`relaychatd`) & Test Relay

```sh
# Terminal A: Optional local test Nostr relay (test fixture only — not for production)
./native/relaychat_nostr/target/debug/examples/local_relay

# Terminal B: Optional local Go Auxiliary + Blossom + Call Admission daemon (SQLite WAL)
(cd services/relaychatd && CGO_ENABLED=0 go build -o bin/relaychatd ./cmd/relaychatd)
./services/relaychatd/bin/relaychatd -listen 127.0.0.1:8787
```

### Step 3 — Run the Flutter App

```sh
cd apps/relaychat
flutter pub get
flutter run -d linux   # or -d macos / -d windows
```

---

## 4. Verification & Test Suite by Layer

Run targeted checks for the subsystem you modify, or run all five layers before opening a pull request:

### Rust Engine (`native/relaychat_nostr`)

```sh
cd native/relaychat_nostr
cargo fmt --check
cargo clippy --all-targets --locked -- -D warnings
cargo test --locked
```

### Go Backend (`services/relaychatd`)

```sh
cd services/relaychatd
gofmt -l . | (! grep .)
go vet ./...
go test -race -count=1 ./...
CGO_ENABLED=0 go build -o bin/relaychatd ./cmd/relaychatd
```

### Pure-Dart Core & FFI Bridge (`packages/relaychat_core`, `packages/relaychat_native`)

```sh
(cd packages/relaychat_core && dart pub get && dart format --output=none --set-exit-if-changed . && dart analyze --fatal-infos && dart test)
(cd packages/relaychat_native && dart pub get && dart format --output=none --set-exit-if-changed . && dart analyze --fatal-infos && dart test)
```

> `relaychat_native` tests spawn a real `WorkerIsolateEngineGateway` against `librelaychat_nostr` and `local_relay`; rebuild the Rust library and `local_relay` example whenever Rust code changes.

### Flutter UI & Client App (`packages/relaychat_ui`, `apps/relaychat`)

```sh
(cd packages/relaychat_ui && flutter pub get && dart format --output=none --set-exit-if-changed lib test && flutter analyze --fatal-infos && flutter test)
(cd apps/relaychat && flutter pub get && dart format --output=none --set-exit-if-changed lib test && flutter analyze --fatal-infos && flutter test)
```

### Design Contracts, OpenAPI, SQL Schemas & Doc Links (`tools/`)

```sh
python3 -m venv .venv-design
.venv-design/bin/pip install -r tools/requirements-design.txt
.venv-design/bin/python -m unittest discover -s tools/tests -v
.venv-design/bin/python tools/validate_design.py
bash -n scripts/build_mobile_native.sh
```

---

## 5. Common Development Pitfalls

- **Vault Directory Isolation**: Set `RELAYCHAT_DATA_DIR=/tmp/relaychat-dev-a` (or `--dart-define=RELAYCHAT_DATA_DIR=...`) when launching two desktop instances simultaneously so each instance owns its own encrypted SQLite vault.
- **Rust ↔ Dart FFI Mismatches**: Whenever adding a command or event to `native/relaychat_nostr/src/ffi.rs`, update `api/native-bridge.json`, `api/native-types.schema.json`, `packages/relaychat_core`, and `packages/relaychat_native`, then run `tools/validate_design.py` to verify contract parity.
- **Go ↔ OpenAPI Drift**: `tools/validate_design.py` automatically compares registered routes in `services/relaychatd/internal/server/server.go` against `api/relaychat-services.openapi.yaml` and `api/relaychat-calls.openapi.yaml`. Keep both synchronized in the same commit.
