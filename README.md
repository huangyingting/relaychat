# RelayChat

RelayChat is a full-stack decentralized messenger combining **online Nostr messaging** (NIP-17 gift-wrapped private DMs, NIP-00/02/05/46/65 social & remote-signer workflows, Marmot/OpenMLS RFC 9420 forward-secret groups + multi-device leaf pairing, NIP-28 public channels, Blossom AES-256-GCM E2EE attachments & voice notes, NIP-98/EdDSA authenticated device sessions, wake-only push notifications, and WebRTC/LiveKit SFU E2EE audio/video calls with NIP-17/MLS signaling) with **offline near-field mesh networking** (`RelayMesh v1` 100-byte binary header + CBOR payloads, Noise XX 1:1 DMs, 512-chunk GATT media & voice-note streaming, opt-in store-and-forward couriers, ISO 18004 QR identity verification & key-change quarantine, and authentic `permissionlesstech/bitchat` v1 binary packet + Noise XX DM compatibility), completely independent of `0xchat` runtime plugins.

## Full-Stack Architecture & Latest Stable Frameworks

- **Client UI (`packages/relaychat_ui` & `apps/relaychat`)**: **Flutter `3.50.1` / Dart `3.14.0`** (`material_ui: ^1.1.0`), authentic **WeChat (`微联`) consumer UX & visual language** (`#07C160` brand green, `#95EC69` / `#FFFFFF` speech bubbles, `#EDEDED` chat canvas, `#2E2E2E` desktop sidebar, mobile full-screen conversation immersion, `消息 · 通讯录 · 发现 · 我` 4-tab navigation, zero-jargon progressive disclosure hiding cryptographic/server internals by default, 1-step nickname onboarding, PIN/biometric lock screen, QR business card, inline image & waveform voice-note player, incoming call banner, and public-broadcast consent guard), plus native Android (`RelayMeshBlePlugin.kt`, `RelayChatHostPlugin.kt`, `RelayChatConnectionService.kt`), iOS (`RelayMeshBlePlugin.swift`, `RelayChatHostPlugin.swift`), Linux, macOS, and Windows host projects (`io.relaychat.app`).
- **Reactive Domain (`packages/relaychat_core`)**: Pure-Dart immutable state snapshots, ISO 18004 QR encoder (`QrCodeMatrix`), `RelayChatEngineGateway`, and unidirectional `RelayChatController` enforcing `session_generation` isolation across account switches, PIN vault locks, wipes, and background completions.
- **Zero-Jank FFI Bridge (`packages/relaychat_native`)**: `WorkerIsolateEngineGateway` spawns a **persistent Command Worker Isolate** (`relaychat-ffi-worker`), a **Realtime Query/Media Isolate** (`relaychat-ffi-realtime`), and a **dedicated Event-Pump Isolate** (`relaychat-event-pump`) over C-ABI (`librelaychat_nostr`), keeping heavy Argon2id KDFs, cryptography, SQLite WAL I/O, and network operations 100% off the Flutter UI thread with zero timer polling.
- **Native Core Engine (`native/relaychat_nostr`)**: **Rust `1.100.0` (`edition = "2024"`)** implementing `schema/client.sql` with XChaCha20-Poly1305 encrypted at-rest storage, Argon2id PIN vault lock + NIP-49 (`ncryptsec1`) portable backups, NIP-17 / NIP-44 v2 / NIP-59 / NIP-42 / NIP-00 / NIP-02 / NIP-05 / NIP-46 (`bunker://`) / NIP-65, `openmls 0.9.2` Marmot groups (`kind 443/444/445`) & multi-device leaf pairing, Blossom E2EE media & 16kHz WAV voice notes (`BUD-01/02/06/11`), WebRTC ICE/DTLS-SRTP SDP negotiation + AES-256-GCM SFrame media ratchets with encrypted NIP-17/MLS call signaling, `RelayMesh v1` binary wire (`100B` header + `ciborium` CBOR + up to 512 GATT chunks + key-pin quarantine), and authentic `BitChat v1` binary wire (`13B/14B` big-endian header, Ed25519 signatures, LZ4 decompression, and `0x10/0x11` Noise XX DMs).
- **Backend Services (`services/relaychatd`)**: **Go `1.27.4`** single-binary HTTP daemon supporting both SQLite WAL and **PostgreSQL (`pgx/v5`)**, Auxiliary API (`NIP-98` verification, `Ed25519` JWS Bearer access tokens, one-time refresh token rotation with reuse revocation, device/push registration, synced preferences, relay bootstrap, privacy-preserving diagnostics), wake-only FCM HTTP v1 / APNs push dispatcher (`POST /v1/push/wake`), Blossom Ciphertext Store (`PUT/GET/HEAD/DELETE /{sha256}`, `PUT /upload`), and Call Admission (`HS256` LiveKit JoinGrant JWT + `Ed25519` signed `InvitationCapability` + LiveKit Twirp `RoomService` `RemoveParticipant` / `DeleteRoom` enforcement).

## Documentation & Visual Guides

- **End-User Guide (with 9 High-DPI Screen Captures)**: [English (`docs/user-guide/README.md`)](docs/user-guide/README.md) · [简体中文 (`docs/user-guide/README.zh-CN.md`)](docs/user-guide/README.zh-CN.md)
- **Full-Stack System Architecture & Detailed Design**: [English (`docs/architecture/system-architecture.md`)](docs/architecture/system-architecture.md) · [简体中文 (`docs/architecture/system-architecture.zh-CN.md`)](docs/architecture/system-architecture.zh-CN.md) · [Architecture SVG Diagram (`docs/architecture/system-architecture.svg`)](docs/architecture/system-architecture.svg)
- **Subsystem Specs & Historical Audit Trail**: [`docs/design/README.zh-CN.md`](docs/design/README.zh-CN.md), [`docs/implementation/full-stack-v9-audit-100-passes.zh-CN.md`](docs/implementation/full-stack-v9-audit-100-passes.zh-CN.md), [`docs/implementation/full-stack-v8-audit-100-passes.zh-CN.md`](docs/implementation/full-stack-v8-audit-100-passes.zh-CN.md), [`docs/implementation/full-stack-v7-audit-10-passes.zh-CN.md`](docs/implementation/full-stack-v7-audit-10-passes.zh-CN.md), [`docs/implementation/full-stack-v6-audit-10-passes.zh-CN.md`](docs/implementation/full-stack-v6-audit-10-passes.zh-CN.md), [`docs/implementation/full-stack-v5-audit-10-passes.zh-CN.md`](docs/implementation/full-stack-v5-audit-10-passes.zh-CN.md), [`docs/implementation/full-stack-v4-audit-10-passes.zh-CN.md`](docs/implementation/full-stack-v4-audit-10-passes.zh-CN.md), [`docs/implementation/full-stack-v3-audit-10-passes.zh-CN.md`](docs/implementation/full-stack-v3-audit-10-passes.zh-CN.md), [`docs/implementation/full-stack-v2.zh-CN.md`](docs/implementation/full-stack-v2.zh-CN.md), and [`docs/implementation/full-stack-v1.zh-CN.md`](docs/implementation/full-stack-v1.zh-CN.md).

### Quick Start (Standalone RelayChat Full Stack)

```sh
# 1. Build & test Go 1.27+ services (SQLite + PostgreSQL + Blossom + Push + LiveKit Call Admission)
(cd services/relaychatd && go test -race ./... && CGO_ENABLED=0 go build -o bin/relaychatd ./cmd/relaychatd)

# 2. Build & test Rust 1.100+ (edition 2024) multi-plane engine (debug + release)
cargo test --manifest-path native/relaychat_nostr/Cargo.toml --locked
cargo build --manifest-path native/relaychat_nostr/Cargo.toml --locked --lib --example local_relay
./scripts/build_mobile_native.sh --linux

# 3. Run Dart & Flutter 3.50+ / Dart 3.14+ verification and build Linux desktop bundle
(cd packages/relaychat_core && flutter analyze && flutter test)
(cd packages/relaychat_native && flutter analyze && flutter test)
(cd packages/relaychat_ui && flutter analyze && flutter test)
(cd apps/relaychat && flutter analyze && flutter test && flutter build linux --release)

# 4. Cross-compile mobile native artifacts when building Android APK / iOS IPA
# ./scripts/build_mobile_native.sh --android   # requires Android NDK + cargo-ndk
# ./scripts/build_mobile_native.sh --ios       # requires macOS + Xcode

# 5. Launch optional local Go service + RelayChat desktop client
./services/relaychatd/bin/relaychatd -listen 127.0.0.1:8787 &
./apps/relaychat/build/linux/x64/release/bundle/relaychat

# 6. Or self-host Auxiliary + Blossom + Call Admission + PostgreSQL via Docker Compose
# docker compose -f deploy/docker-compose.yml up -d --build
```

### Multi-Platform Release Artifacts & Naming Convention

Automated multi-platform client releases are built by [`.github/workflows/relaychat-release.yml`](.github/workflows/relaychat-release.yml) on every `v*` tag push or manual `workflow_dispatch` trigger (application ID: `io.relaychat.app`):

| Platform | Standardized Filename (`<version>` = `vX.Y.Z`) | Format |
| :--- | :--- | :--- |
| Android (Universal) | `relaychat-<version>-android-universal.apk` | Universal APK (`arm64-v8a`, `armeabi-v7a`, `x86_64`) |
| Android (ARM64) | `relaychat-<version>-android-arm64-v8a.apk` | Split ABI APK (`arm64-v8a`) |
| Android (Google Play) | `relaychat-<version>-android.aab` | Android App Bundle |
| iOS (ARM64) | `relaychat-<version>-ios-arm64-unsigned.ipa` | Unsigned IPA (ad-hoc/re-sign ready) |
| Linux (x64) | `relaychat-<version>-linux-x64.tar.gz` | Portable tarball (`relaychat` + `librelaychat_nostr.so`) |
| macOS (ARM64) | `relaychat-<version>-macos-arm64.zip` | Signed/ad-hoc `.app` bundle (`RelayChat.app`) |
| Windows (x64) | `relaychat-<version>-windows-x64.zip` | Portable zip (`relaychat.exe` + `relaychat_nostr.dll`) |
| Checksums | `SHA256SUMS.txt` | SHA-256 manifest covering every published artifact |

---

## Legacy Bootstrap Boundary (Initial Historical Reference)

The repository originally bootstrapped from [0xchat](https://github.com/0xchat-app/0xchat-app-main).
The legacy upstream shell remains isolated in root `lib/` while `apps/relaychat`, `packages/relaychat_*`, `native/relaychat_nostr`, and `services/relaychatd` contain our completely independent implementation.

## Our application boundary

`packages/relaychat_core` contains our MIT-licensed messaging contracts and
conversation rules, with no dependency on 0xchat, Flutter, storage or cryptography.
`packages/relaychat_ui` owns our inbox and text-only direct-chat interface;
`lib/relaychat/presentation` keeps compatibility exports for the bootstrap.
Only `lib/relaychat/infrastructure/oxchat_gateway.dart` imports the upstream
messaging implementation. Replace that adapter, rather than importing upstream
models into our interface, when our own backend is ready.

The adapter calls upstream's private-message API and preserves its callback handlers;
its actual deployed wire path has not been independently verified.
A relay acknowledgement means **accepted by a relay**, not delivered or read.
Timed-out publishes may still arrive; the interface preserves the draft and
does not retry automatically.

### Run our shell over the 0xchat engine

Requires Flutter `3.38.10`.

```sh
flutter pub get
flutter run --dart-define=RELAYCHAT_SHELL=true
```

Create/import an identity using the bootstrap button, then return to our shell
or restart the app. Contacts and message history use the upstream account database
and relay connections. Onboarding, groups, attachments, calls and settings remain
in the bootstrap. Accounts with an app passcode use upstream's unlock flow and
upstream home until our own lock-screen integration is implemented.

Without the define, the original 0xchat launch flow is unchanged.
Native package identifiers, icons, Firebase configuration and release workflows
are still upstream's: **do not publish mobile releases under this configuration**.
The new shell has not been validated with two devices or against Mosavi.

### Offline interface preview

```sh
flutter run -d chrome --target lib/relaychat_preview.dart
flutter build web --target lib/relaychat_preview.dart --no-wasm-dry-run
```

The preview explicitly uses an in-memory adapter. It performs no encryption,
relay communication or real delivery. It is not the production browser client.

### Our native NIP-17 implementation (Linux P0)

`native/relaychat_nostr` now owns standard NIP-17 encryption, recipient kind-10050
relay discovery, NIP-42 authentication, self copies, deduplication and relay-OK
tracking. `packages/relaychat_native` connects our existing Flutter interface to
it through a C JSON ABI, off the UI thread. Neither package imports 0xchat.
`apps/relaychat` packages this frontend independently: it uses only
Flutter and our own UI/domain/bridge packages, without upstream Tor, wallet or
WebRTC plugins. The root native entry remains a bootstrap compatibility wrapper.
The [implementation record](docs/implementation/nip17-p0.zh-CN.md) describes the
actual API, data, behavior, interoperability fixtures and remaining work.

Requires stable Rust, Flutter `3.50+` and standard Flutter desktop/mobile build tools
(Clang/LLVM/LLD, CMake, Ninja, pkg-config and GTK3 development packages on Linux).

```sh
cargo build --manifest-path native/relaychat_nostr/Cargo.toml --locked --lib --example local_relay
NATIVE_LIBRARY="$PWD/native/relaychat_nostr/target/debug/librelaychat_nostr.so"
cd apps/relaychat
flutter pub get
flutter run -d linux --dart-define=RELAYCHAT_NATIVE_LIBRARY="$NATIVE_LIBRARY"
```

Enter your chosen relay URLs and create an ephemeral identity. Open two instances
using the same discovery relay, copy each displayed public key into the other's
new-chat dialog, and exchange text. The optional private inbox relay list is
published separately; the peer must publish kind 10050. No NIP-04 fallback.
For local-only development, run this in another terminal at the repository root
and use its printed URL:

```sh
native/relaychat_nostr/target/debug/examples/local_relay
```

This localhost relay is a fault-injection **test fixture, not a production relay**.
For a release-mode bundle, run from the repository root:

```sh
./scripts/build_mobile_native.sh --linux
(cd apps/relaychat && flutter pub get && flutter build linux --release)
./apps/relaychat/build/linux/x64/release/bundle/relaychat
```

The entry finds the bundled library, then falls back to the source-tree debug
library when launched from the repository root. Override with
`--dart-define=RELAYCHAT_NATIVE_LIBRARY=/absolute/path/to/library.so` for nested
development runs. Mobile packaging and real-device tests remain outstanding.
The standalone app has its own development identifier; bootstrap identifiers,
icons and release configuration remain unchanged. Neither is a production release.

### Focused checks

```sh
(cd packages/relaychat_core && dart pub get && dart test && dart analyze)
flutter test test/relaychat_home_test.dart test/relaychat_gateway_test.dart
flutter analyze lib/relaychat lib/relaychat_preview.dart test/relaychat_home_test.dart test/relaychat_gateway_test.dart
python3 -m unittest discover -s tools/tests
```

Native and cross-language checks (build the library/example first):

```sh
cargo test --manifest-path native/relaychat_nostr/Cargo.toml --locked
cargo fmt --manifest-path native/relaychat_nostr/Cargo.toml --check
cargo clippy --manifest-path native/relaychat_nostr/Cargo.toml --all-targets --locked -- -D warnings
(cd packages/relaychat_native && dart pub get && dart test && dart analyze)
flutter test test/relaychat_native_interop_test.dart
(cd apps/relaychat && flutter pub get && flutter test && flutter analyze)
```

## Mosavi artifact research

最新实施方案请阅读[完整自有产品设计包](docs/design/README.zh-CN.md)：
Nostr 在线主协议、Marmot/MLS 群、原生 BLE 离线平面，以及 API、数据、技术栈和 UI。
这些是设计与契约，不表示当前 0xchat 原型已完成 MDK/mesh/通话集成。
新增原生 NIP-17 P0 实现与设计范围的区别见上述实施记录。

团队架构设计请先阅读[中文研究总结与架构设计](docs/architecture.zh-CN.md)。

The detailed [Android technical dossier](docs/mosavi-reverse-engineering.md)
documents recovered protocols, group keys, encrypted transport, media format,
calls, storage, and implementation decisions. This is comprehensive static
research, not complete runtime/server/native recovery.
The JSON inventories include 154 application API contracts, 10 third-party
contracts, 703 model schemas, deployment origins with secrets removed, and
native-library metadata.

`research/mosavi-1.9.4.json` is a sanitized, reproducible static APK report.
`research/upstream.json` records the upstream commit, license boundaries,
replacement sequence and known release blockers. No Mosavi APK, source,
artwork or credential values are committed.

```sh
python3 -m venv .venv
.venv/bin/pip install -r tools/requirements-apk.txt
curl -fL https://download.mosavi.io/original_apk/mosavi_1.9.4.apk -o /tmp/mosavi-1.9.4.apk
.venv/bin/python tools/apk_inspector.py /tmp/mosavi-1.9.4.apk --output /tmp/mosavi-report.json
```

The inspected APK identifies a native Android implementation and packages
Stream Video, Firebase Messaging, WCDB/MMKV, secp256k1 and libsodium. Its
identifiers include NIP-04, NIP-44 v2, gift wrapping, group administration,
message recall and disappearing messages. These are static indicators,
not proof of active behavior, encryption guarantees or wire compatibility.
In particular, Nostr identity compatibility does not establish compatible
private groups or call signaling. No server authentication was bypassed and
no runtime traffic was intercepted.

The new domain package is MIT-licensed. Preserve upstream notices: the
application/UI is MIT, while `chatcore` and some protocol components are
LGPL-3.0. Review all dependencies and distribution obligations before release;
isolating an adapter does not remove those obligations.

## Upstream 0xchat documentation

A secure, open-source chat app built on the [Nostr](https://nostr.com) protocol.

Available on **Android · iOS · macOS · Linux · Windows**.

## Reliable Hosting

Since Nostr servers are heavily spammed, for reliable media hosting we recommend self-hosting your own media distributor using [Originless](https://github.com/besoeasy/Originless) and adding it as your own server in 0xchat.

## Project Layout

0xchat is a single repository. Every package it builds on lives under
`packages/` and is wired up as a local path dependency, so a plain `git clone`
gives you the whole tree — there are no submodules to initialise:

| Path | Contents |
| --- | --- |
| `packages/0xchat-core` | Nostr client core (`chatcore`) |
| `packages/nostr-dart` | Nostr protocol library (`nostr_core_dart`) |
| `packages/cashu-dart` | Cashu ecash library (`cashu_dart`) |
| `packages/base_framework/*` | Shared infrastructure: common, theme, network, cache manager, localizable, module service, push |
| `packages/business_modules/*` | Features: home, login, chat, chat UI, usercenter, discovery, calling, wallet |

A change spanning several of these is a single pull request.

## Getting Started

Requires Flutter `3.38.10`.

**1. Install dependencies**

```sh
flutter pub get
```

(`sh ox_pub_get.sh` still works and does the same thing.)

**2. iOS / macOS — install CocoaPods dependencies**

```sh
(cd ios && pod install)   # iOS
(cd macos && pod install) # macOS
```

**3. Build**

```sh
flutter build apk       # Android
flutter build ios       # iOS
flutter build macos     # macOS
flutter build linux     # Linux
flutter build windows   # Windows
```

**4. Windows — build the installer**

`flutter build windows` leaves a loose folder under `build/`. To produce the
same `setup.exe` that CI attaches to releases, compile the
[Inno Setup](https://jrsoftware.org/isinfo.php) script afterwards:

```sh
"C:\Program Files (x86)\Inno Setup 6\ISCC.exe" windows\packaging\oxchat.iss
```

The installer is written to `dist/`. It installs per-user by default (no admin
prompt, with an all-users option on the first page), creates a Start Menu
shortcut and an optional desktop shortcut, and registers an uninstaller.

**Build and test with Docker (Linux only)**

Use the included Dockerfile to build and test in a clean container without
installing Flutter or system build dependencies on your machine.

```sh
docker build -t oxchat-linux-builder . && docker run --rm -v "$PWD":/workspace -v /tmp/oxchat-pub-cache:/root/.pub-cache oxchat-linux-builder && ./build/linux/x64/release/bundle/oxchat_app_main
```

