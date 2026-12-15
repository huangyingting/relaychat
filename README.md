# RelayChat (微联)

**RelayChat (微联)** is a full-stack, zero-knowledge decentralized messenger (`io.relaychat.app`) that combines **global online Nostr & OpenMLS messaging** with **zero-internet nearby Bluetooth/LAN mesh networking**, delivered through a non-blocking, fine-grained reactive WeChat-style multi-platform client built from first principles in **Rust, Dart, and Flutter**.

---

## Core Capabilities

- **Online Private Messaging (`nostr`)**: `NIP-17` gift-wrapped DMs (`NIP-44 v2` + `NIP-59` randomized timestamps), `NIP-00/02/05/42/46/49/65` identity, contacts, handle lookup, remote `bunker://` signing, and encrypted `ncryptsec1` backups, plus `NIP-28` public channels and Tor/SOCKS5 proxy support.
- **Scalable Forward-Secret Groups (`marmot`)**: `OpenMLS` (`RFC 9420`, `openmls 0.9.2`, `kind 443/444/445`) with forward secrecy, post-compromise key rotation, unlinkable relay routing IDs, group announcements, and multi-device leaf pairing.
- **Offline Near-Field Mesh (`relaymesh` & `bitchat`)**: `RelayMesh v1` (`100B` binary header + CBOR + `Noise XX` 1:1 DMs + up to 512-chunk GATT media/voice streaming + opt-in store-and-forward couriers + SOS Emergency Broadcast + Offline Location Cards + Walkie-Talkie PTT + ISO 18004 QR verification & key-change quarantine) and `BitChat v1` binary packet compatibility.
- **Encrypted Media & Calls**: Blossom `AES-256-GCM` attachments & 16 kHz WAV voice notes (`BUD-01/02/06/11`, `1x/1.5x/2x` playback + waveform seek + Hold-to-Talk), plus WebRTC / LiveKit SFU audio/video calls with `AES-256-GCM` SFrame media ratchets and encrypted `NIP-17`/MLS signaling.
- **Non-Blocking Reactive Multi-Platform UI**: Authentic shadow-free WeChat 4.0 4-tab layout (`消息 · 通讯录 · 发现 · 我`) with **5-isolate / 4-lane FFI concurrency**, **zero-refetch delta-patch events**, **optimistic concurrent sends**, **fine-grained `ValueNotifier` slices**, **zero-sync-I/O `UiAssetCache`**, **lightweight SIL OFL 1.1 typography (`Inter` + `JetBrains Mono`, ~1.5 MB + OS-native CJK)**, neutral Light/Dark themes, bilingual ZH/EN UI, PIN/Duress/biometric vault lock, and native host bridges across **Android, iOS, Linux, macOS, and Windows**.

---

## Architecture Snapshot

| Layer | Path | Technology |
| :--- | :--- | :--- |
| **Native Core Engine** | `native/relaychat_nostr/` | **Rust `1.100+` (`edition = "2024"`)** — cryptography, wire framing, OpenMLS, encrypted SQLite vault, C-ABI FFI |
| **Pure-Dart Domain** | `packages/relaychat_core/` | **Dart `3.14+`** — immutable models, ISO 18004 QR encoder, delta-patching + optimistic `RelayChatController` with domain revision bitmasks |
| **5-Isolate / 4-Lane FFI Bridge** | `packages/relaychat_native/` | **Dart `dart:ffi`** — parallel `command`, `media`, `sync`, and `realtime` worker lanes plus zero-polling `relaychat-event-pump` |
| **Reactive Multi-Platform UI** | `packages/relaychat_ui/` & `apps/relaychat/` | **Flutter `3.50+`** (`material_ui`), shadow-free WeChat 4.0 flat design, `ValueNotifier` state slices, `UiAssetCache`, lightweight `Inter`/`JetBrainsMono` (~1.5 MB) + OS-native CJK fonts, + Kotlin / Swift / C++ native host plugins (`io.relaychat.app`) |
| **Optional Pure-Rust Backend** | `services/relaychatd/` | **Rust (`axum` + bundled `rusqlite` WAL)** — NIP-98/BUD-11 auth, AES-256-GCM encrypted wake-only FCM/APNs/UnifiedPush, Blossom store, LiveKit Call Admission + Twirp, Team NIP-05, HTTPS `/invite`, 1-scan QR, & WebStack VM CI/CD |
| **Contracts & Schemas** | `api/`, `schema/`, `tools/` | OpenAPI 3.1, JSON Schema, SQLite/PostgreSQL DDL, and `tools/validate_design.py` |

![RelayChat Full-Stack Sovereign Architecture](docs/architecture/system-architecture.svg)

---

## Documentation Hub

All documentation is organized systematically under [**`docs/README.md`**](docs/README.md):

| Section | Documents | Status |
| :--- | :--- | :--- |
| **Documentation Hub** | [Master Index & Reading Map (`docs/README.md`)](docs/README.md) | Current |
| **End-User Guides** | [English (`docs/user-guide/README.md`)](docs/user-guide/README.md) · [简体中文 (`docs/user-guide/README.zh-CN.md`)](docs/user-guide/README.zh-CN.md) (with 12 high-DPI screenshots across all 3 signature themes) | Current |
| **Developer & Release** | [Getting Started (`docs/developer/getting-started.md`)](docs/developer/getting-started.md) · [Build & Release (`docs/developer/build-and-release.md`)](docs/developer/build-and-release.md) · [Client App (`apps/relaychat/README.md`)](apps/relaychat/README.md) | Current |
| **Self-Hosting & Ops** | [Deployment & Operations (`docs/operations/deployment.md`)](docs/operations/deployment.md) · [Observability & Crash Diagnostics (`docs/operations/observability.md`)](docs/operations/observability.md) | Current |
| **System Architecture** | [English (`docs/architecture/system-architecture.md`)](docs/architecture/system-architecture.md) · [简体中文 (`docs/architecture/system-architecture.zh-CN.md`)](docs/architecture/system-architecture.zh-CN.md) · [Client Reactive Architecture & Design Considerations (`docs/architecture/client-reactive-and-design-considerations.md`)](docs/architecture/client-reactive-and-design-considerations.md) | Current |
| **Security & Audits** | [Security Policy (`SECURITY.md`)](SECURITY.md) · [Audit Summary (`docs/security/audit-summary.md`)](docs/security/audit-summary.md) · [Local Vault Threat Model (`docs/security/local-vault-threat-model.md`)](docs/security/local-vault-threat-model.md) · [Personal Sync (`docs/security/personal-sync.md`)](docs/security/personal-sync.md) | Current |
| **Research & RE Tools** | [Mosavi Technical Dossier (`docs/mosavi-reverse-engineering.md`)](docs/mosavi-reverse-engineering.md) · `research/` · `tools/apk_inspector.py` | Reference |

---

## Quick Start

```sh
# 1. Build & test pure-Rust backend (Blossom + Push + LiveKit Call Admission + Provisioning QR)
cargo test --manifest-path services/relaychatd/Cargo.toml --locked && \
  cargo build --manifest-path services/relaychatd/Cargo.toml --locked --release --bin relaychatd

# 2. Build & test Rust multi-plane engine (+ relaychat_bot)
cargo test --manifest-path native/relaychat_nostr/Cargo.toml --locked
./scripts/build_mobile_native.sh --linux

# 3. Verify Dart/Flutter packages and build standalone Linux desktop client
(cd packages/relaychat_core && dart analyze --fatal-infos && dart test)
(cd packages/relaychat_native && dart analyze --fatal-infos && dart test)
(cd packages/relaychat_ui && flutter analyze --fatal-infos && flutter test)
(cd apps/relaychat && flutter analyze --fatal-infos && flutter test && flutter build linux --release)

# 4. Launch optional local relaychatd + RelayChat desktop client
./services/relaychatd/target/release/relaychatd --listen 127.0.0.1:8787 &
./apps/relaychat/build/linux/x64/release/bundle/relaychat
```

For full toolchain prerequisites, Android/iOS/macOS/Windows cross-builds, and Docker Compose deployment (`deploy/docker-compose.yml`), see [Getting Started](docs/developer/getting-started.md), [Build & Release](docs/developer/build-and-release.md), and [Deployment Guide](docs/operations/deployment.md).

---

## Multi-Platform Release Artifacts

Automated releases are built by [`.github/workflows/release.yml`](.github/workflows/release.yml) whenever `dev` is merged into `main` (or on any `v*` tag / manual dispatch, `io.relaychat.app`):

| Platform | Standardized Filename (`<version>` = `vX.Y.Z`) | Format |
| :--- | :--- | :--- |
| Android (ARM64 — Recommended) | `relaychat-<version>-android-arm64-v8a.apk` | Lean R8-minified & compressed split APK (`arm64-v8a`, includes stripped `librelaychat_nostr.so` + `librelaychat_sherpa.so`) |
| Android (ARMv7 32-bit) | `relaychat-<version>-android-armeabi-v7a.apk` | Split ABI APK for legacy 32-bit ARM devices |
| Android (x86_64) | `relaychat-<version>-android-x86_64.apk` | Split ABI APK for x86_64 emulators / Chromebooks |
| Android (Google Play) | `relaychat-<version>-android.aab` | Signed Android App Bundle |
| iOS (ARM64) | `relaychat-<version>-ios-arm64-unsigned.ipa` | Unsigned IPA (re-sign ready) |
| Linux (x64) | `relaychat-<version>-linux-x64.tar.gz` | Portable tarball (`relaychat` + `librelaychat_nostr.so` + `librelaychat_sherpa.so`) |
| macOS (ARM64) | `relaychat-<version>-macos-arm64.zip` | `.app` bundle (`RelayChat.app` + `librelaychat_nostr.dylib` + `librelaychat_sherpa.dylib`) |
| Windows (x64) | `relaychat-<version>-windows-x64.zip` | Portable zip (`relaychat.exe` + `relaychat_nostr.dll` + `relaychat_sherpa.dll`) |
| Self-Host Services | `relaychatd-<version>-linux-x64`, `relaychat-bot-<version>-linux-x64` | Standalone Linux x64 Rust service binaries |
| Checksums | `SHA256SUMS.txt` | SHA-256 manifest covering every published artifact |

---

## License

**Proprietary — All Rights Reserved.** Copyright © 2026 huangyingting.
This software is not open-source software. See [`LICENSE`](LICENSE) for full terms.

