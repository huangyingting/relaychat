# RelayChat (微联)

**RelayChat (微联)** is a full-stack, zero-knowledge decentralized messenger (`v0.2.1`, application ID `io.relaychat.app`) that combines **global online Nostr & OpenMLS messaging** with **zero-internet nearby Bluetooth/LAN mesh networking**, delivered through a familiar WeChat-style multi-platform client completely independent of legacy `0xchat` runtime plugins.

---

## Core Capabilities

- **Online Private Messaging (`nostr`)**: `NIP-17` gift-wrapped DMs (`NIP-44 v2` + `NIP-59` randomized timestamps), `NIP-00/02/05/42/46/49/65` identity, contacts, handle lookup, remote `bunker://` signing, and encrypted `ncryptsec1` backups, plus `NIP-28` public channels.
- **Scalable Forward-Secret Groups (`marmot`)**: `OpenMLS` (`RFC 9420`, `openmls 0.9.2`, `kind 443/444/445`) with forward secrecy, post-compromise key rotation, unlinkable relay routing IDs, and multi-device leaf pairing.
- **Offline Near-Field Mesh (`relaymesh` & `bitchat`)**: `RelayMesh v1` (`100B` binary header + CBOR + `Noise XX` 1:1 DMs + up to 512-chunk GATT media/voice streaming + opt-in store-and-forward couriers + ISO 18004 QR verification & key-change quarantine) and `BitChat v1` binary packet compatibility.
- **Encrypted Media & Calls**: Blossom `AES-256-GCM` attachments & 16 kHz WAV voice notes (`BUD-01/02/06/11`), plus WebRTC / LiveKit SFU audio/video calls with `AES-256-GCM` SFrame media ratchets and encrypted `NIP-17`/MLS signaling.
- **Consumer-Grade Multi-Platform UI**: WeChat-inspired 4-tab layout (`消息 · 通讯录 · 发现 · 我`), custom Chinese typography & bespoke `WeChatControls` kit (select popovers, switches, checkboxes, segmented controls, dialogs), PIN/biometric vault lock, and native host bridges across **Android, iOS, Linux, macOS, and Windows**.

---

## Architecture Snapshot

| Layer | Path | Technology |
| :--- | :--- | :--- |
| **Native Core Engine** | `native/relaychat_nostr/` | **Rust `1.100+` (`edition = "2024"`)** — cryptography, wire framing, OpenMLS, encrypted SQLite vault, C-ABI FFI |
| **Pure-Dart Domain** | `packages/relaychat_core/` | **Dart `3.14+`** — immutable models, ISO 18004 QR encoder, `session_generation`-fenced `RelayChatController` |
| **3-Isolate FFI Bridge** | `packages/relaychat_native/` | **Dart `dart:ffi`** — `relaychat-ffi-worker`, `relaychat-ffi-realtime`, and zero-polling `relaychat-event-pump` |
| **Multi-Platform UI** | `packages/relaychat_ui/` & `apps/relaychat/` | **Flutter `3.50+`** (`material_ui`) + Kotlin / Swift / C++ native host plugins (`io.relaychat.app`) |
| **Optional Backend** | `services/relaychatd/` | **Go `1.27+`** (SQLite WAL & PostgreSQL `pgx/v5`) — NIP-98 auth, wake-only FCM/APNs push, Blossom store, LiveKit Call Admission |
| **Contracts & Schemas** | `api/`, `schema/`, `tools/` | OpenAPI 3.1, JSON Schema, SQLite/PostgreSQL DDL, and `tools/validate_design.py` |

![RelayChat Full-Stack Sovereign Architecture](docs/architecture/system-architecture.svg)

---

## Documentation Hub

All documentation is organized systematically under [**`docs/README.md`**](docs/README.md):

| Section | Documents | Status |
| :--- | :--- | :--- |
| **Documentation Hub** | [Master Index & Reading Map (`docs/README.md`)](docs/README.md) | Current |
| **End-User Guides** | [English (`docs/user-guide/README.md`)](docs/user-guide/README.md) · [简体中文 (`docs/user-guide/README.zh-CN.md`)](docs/user-guide/README.zh-CN.md) (with 9 screenshots) | Current |
| **Developer & Release** | [Getting Started (`docs/developer/getting-started.md`)](docs/developer/getting-started.md) · [Build & Release (`docs/developer/build-and-release.md`)](docs/developer/build-and-release.md) · [Client App (`apps/relaychat/README.md`)](apps/relaychat/README.md) | Current |
| **Self-Hosting & Ops** | [Deployment & Operations (`docs/operations/deployment.md`)](docs/operations/deployment.md) | Current |
| **System Architecture** | [English (`docs/architecture/system-architecture.md`)](docs/architecture/system-architecture.md) · [简体中文 (`docs/architecture/system-architecture.zh-CN.md`)](docs/architecture/system-architecture.zh-CN.md) | Current |
| **Security & Audits** | [Security Model & Audit Summary (`docs/security/audit-summary.md`)](docs/security/audit-summary.md) | Current |
| **Design Baseline** | [Product Design Package (`docs/design/README.zh-CN.md`)](docs/design/README.zh-CN.md) | Reference |
| **Historical Archive** | [Implementation & Audit Archive (`docs/implementation/README.md`)](docs/implementation/README.md) · [Legacy Bootstrap & Research (`docs/reference/legacy-bootstrap.md`)](docs/reference/legacy-bootstrap.md) | Archive |

---

## Quick Start

```sh
# 1. Build & test Go backend (SQLite + PostgreSQL + Blossom + Push + LiveKit Call Admission)
(cd services/relaychatd && go test -race ./... && CGO_ENABLED=0 go build -o bin/relaychatd ./cmd/relaychatd)

# 2. Build & test Rust multi-plane engine
cargo test --manifest-path native/relaychat_nostr/Cargo.toml --locked
./scripts/build_mobile_native.sh --linux

# 3. Verify Dart/Flutter packages and build standalone Linux desktop client
(cd packages/relaychat_core && dart analyze --fatal-infos && dart test)
(cd packages/relaychat_native && dart analyze --fatal-infos && dart test)
(cd packages/relaychat_ui && flutter analyze --fatal-infos && flutter test)
(cd apps/relaychat && flutter analyze --fatal-infos && flutter test && flutter build linux --release)

# 4. Launch optional local relaychatd + RelayChat desktop client
./services/relaychatd/bin/relaychatd -listen 127.0.0.1:8787 &
./apps/relaychat/build/linux/x64/release/bundle/relaychat
```

For full toolchain prerequisites, Android/iOS/macOS/Windows cross-builds, and Docker Compose deployment (`deploy/docker-compose.yml`), see [Getting Started](docs/developer/getting-started.md), [Build & Release](docs/developer/build-and-release.md), and [Deployment Guide](docs/operations/deployment.md).

---

## Multi-Platform Release Artifacts

Automated releases are built by [`.github/workflows/relaychat-release.yml`](.github/workflows/relaychat-release.yml) on every `v*` tag or manual dispatch (`io.relaychat.app`):

| Platform | Standardized Filename (`<version>` = `vX.Y.Z`) | Format |
| :--- | :--- | :--- |
| Android (Universal) | `relaychat-<version>-android-universal.apk` | Universal APK (`arm64-v8a`, `armeabi-v7a`, `x86_64`) |
| Android (ARM64) | `relaychat-<version>-android-arm64-v8a.apk` | Split ABI APK (`arm64-v8a`) |
| Android (Google Play) | `relaychat-<version>-android.aab` | Android App Bundle |
| iOS (ARM64) | `relaychat-<version>-ios-arm64-unsigned.ipa` | Unsigned IPA (re-sign ready) |
| Linux (x64) | `relaychat-<version>-linux-x64.tar.gz` | Portable tarball (`relaychat` + `librelaychat_nostr.so`) |
| macOS (ARM64) | `relaychat-<version>-macos-arm64.zip` | Signed/ad-hoc `.app` bundle (`RelayChat.app`) |
| Windows (x64) | `relaychat-<version>-windows-x64.zip` | Portable zip (`relaychat.exe` + `relaychat_nostr.dll`) |
| Checksums | `SHA256SUMS.txt` | SHA-256 manifest covering every published artifact |

---

## Legacy Bootstrap & License Boundary

The independent RelayChat codebase (`apps/relaychat`, `packages/relaychat_*`, `native/relaychat_nostr`, `services/relaychatd`) has no runtime dependency on the historical `0xchat` bootstrap isolated in root `lib/`. See [`docs/reference/legacy-bootstrap.md`](docs/reference/legacy-bootstrap.md) for bootstrap isolation details, upstream license notices (`MIT` / `LGPL-3.0`), and clean-room Mosavi static research artifacts.

