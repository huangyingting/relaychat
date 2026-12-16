# Security Model & Full-Stack Hardening Audit Summary

> **Back to Hub**: [Documentation Hub](../README.md) · **Related**: [Security Policy](../../SECURITY.md) · [Local Vault Threat Model](local-vault-threat-model.md) · [System Architecture](../architecture/system-architecture.md) · [Developer Guide](../developer/getting-started.md)

This document summarizes RelayChat's threat model, enforced security invariants across all five engineering layers, and the cumulative hardening milestones completed through **`main` (`v0.5` Pure-Rust `relaychatd`, 5-Isolate Reactive UI, & WebStack Deployment)** .

---

## 1. Threat Model & Trust Boundaries

| Entity | Trust Level | Guarantees Enforced by RelayChat |
| :--- | :--- | :--- |
| **Nostr Relays** | **Untrusted** | Never see DM plaintext (`NIP-17`/`NIP-44`/`NIP-59` gift wraps with randomized timestamps) or group plaintext (`OpenMLS RFC 9420` with unlinkable `routing_id`). |
| **Blossom Media Hosts** | **Untrusted** | Store only client-encrypted `AES-256-GCM` ciphertext blobs verified by streaming `SHA-256`. |
| **LiveKit SFU & `relaychatd`** | **Untrusted for content** | Handle room admission (`HS256` JoinGrants, `Ed25519` capabilities) and wake-only push signals (`call`/`sync`); never possess message plaintext, private keys, or call `AES-256-GCM` SFrame media secrets. |
| **Nearby BLE / LAN Peers** | **Untrusted until verified** | `RelayMesh v1` requires `Noise XX` mutual authentication; key changes on a previously verified fingerprint trigger mandatory **quarantine** until user confirmation. |
| **Local Device Storage** | **Protected at rest** | Encrypted SQLite vault (`XChaCha20-Poly1305`), optional Argon2id PIN lock + OS biometric keystore (`noBackupFilesDir` / `NSURLIsExcludedFromBackupKey`), `FLAG_SECURE` / privacy cover, and clipboard auto-scrubbing. |

---

## 2. Core Security Invariants by Layer

### Layer 1 — Rust Sovereign Engine (`native/relaychat_nostr`)
- **FFI Safety**: 8 MiB request ceiling (`payload_too_large`), `std::panic::catch_unwind` on all `extern "C"` entrypoints, zeroized secret buffers (`Zeroizing<String>` / `zeroize()`), including stdout response buffers in the `relaychat-nostr` CLI.
- **Session Generation Fencing**: Locking, logging out, or erasing an account atomically increments `session_generation`, zeroizes in-memory secrets, fails closed on mutex poisoning (`is_account_locked().unwrap_or(true)`), and rejects stale in-flight operations.
- **Cross-Account & Cross-Plane Isolation**: Call joins verify `account_id` before reading stored capabilities (`calls.rs::join_call`); mesh call-frame decryption checks `call_belongs_to_account`; blocked peers cannot initiate calls; edits enforce length bounds; mesh peer blocks and key-swap quarantine bind by cryptographic fingerprint.
- **SSRF & Wire Hardening**: Strict parsed URL host checks (`is_loopback_http_host`) + DNS-pinned IP filtering blocking loopback, RFC 1918, CGNAT, link-local, multicast, benchmark, NAT64, 6to4, and Teredo ranges across NIP-05, Blossom, Auxiliary HTTP, and discovered relays; NIP-49 rejects `log_n > 20` Scrypt OOM bombs; BitChat rejects trailing garbage bytes, malformed known TLV lengths, and LZ4 bombs; SQLite search escapes `LIKE` wildcards (`%`, `_`, `\`).

### Layer 2 — Pure-Rust Auxiliary, Blossom & Call Service (`services/relaychatd`)
- **Auth & Replay Protection**: Strict `NIP-98` validation (`±60s` window, exact method/URL, constant-time `payload` SHA-256 verification), strict `Ed25519` JWS Bearer verification (`verify_strict`), single-use refresh token rotation with atomic SQLite transactional family revocation on reuse, and atomic per-`(pubkey, route, idempotency_key)` idempotency isolation for session creation and calls.
- **Fail-Closed Access Control**: `is_user_disabled(pubkey)` fails closed on DB error and enforces `disabled_at` blocks across call creation/join/patch, Blossom upload/delete, and wake push (`403 Forbidden`). All SQLite transaction errors are checked explicitly, and `livekit_secret.len() >= 16` is enforced at startup.
- **Blob & Call Safety**: Strict 64-hex SHA-256 blob validation, `X-Content-Length` enforcement, async `0o600` `tokio::fs` temp file writes, AES-256-GCM at-rest encryption for stored push tokens & idempotency entries, optimistic locking (`If-Match`) and bounded `key_epoch` jumps on call updates, and LiveKit Twirp `RemoveParticipant`/`DeleteRoom` enforcement.

### Layer 3 — Dart Core & 5-Isolate / 4-Lane FFI Bridge (`packages/relaychat_core`, `packages/relaychat_native`)
- **Non-Blocking 4-Lane Isolation**: `WorkerIsolateEngineGateway` partitions FFI calls across four concurrent worker lanes (`command`, `media`, `sync`, `realtime`) plus a blocking `relaychat-event-pump` isolate, preventing heavy Blossom uploads, Argon2id backups, or NIP-46 RPCs from head-of-line blocking chat sends or realtime call frames.
- **Delta-Patch & Lock Defenses**: `RelayChatController` applies in-memory delta patches with `Future.wait` parallel error safety, immediately purges in-memory timelines and syncs `locked: true` across `_activeAccount` and `_accounts` on `accountLocked` events/failures, drops optimistic bubbles on permanent security rejections (`invalidRecipient` / `identityChanged`), enforces ISO/IEC 18004 Copy 1/2 QR format-bit parity, and sanitizes Unicode BiDi/RTLO spoofing while preserving valid Emoji ZWJ sequences.

### Layer 4 — Flutter UI (`packages/relaychat_ui`)
- **Reactive Slice Isolation & Zero-Sync-I/O Rendering**: Fine-grained `ValueNotifier` slices (`themeMode`, value-equality `RelayChatShellSlice`, `conversations`, `timeline`, `calls`, `meshPeers`, `transfers`, `status`) isolate root/shell rebuilds; bounded `UiAssetCache` and `QrCodeView` LRU remove all synchronous disk I/O and repeated `base64Decode` / QR encoding from UI paths; bundled SIL OFL 1.1 fonts eliminate external runtime font downloads.
- **Lifecycle & State Safety**: Deterministic dialog resource disposal (`DialogResourceScope<T>`), strict per-account state/draft/filter isolation across account switches, trust-gated `ApprovalActionCard` anti-phishing locks, PIN-locked CallKit answer guards, progressive PIN unlock cooldowns, Duress PIN lock/wipe support, and destructive wipe confirmations.

### Layer 5 — Platform Native Hosts & Release Pipeline (`apps/relaychat`, `scripts/`, `.github/workflows/`)
- **Android (`Kotlin`)**: Non-backup vault dir, separated StrongBox/TEE `UnlockedDeviceRequired` KEK key (`io.relaychat.vault.kek.v3`) and per-use `BiometricPrompt.CryptoObject` RSA-OAEP biometric PIN key (`io.relaychat.vault.biopin.v3` invalidated on new biometric enrollment), `FLAG_SECURE`, Android 13+ `EXTRA_IS_SENSITIVE` clipboard, explicit user-pinned UnifiedPush distributor with signing cert SHA-256 + IPv6/decimal anti-SSRF parser, private-LAN-only NSD, mutual HMAC-SHA256 Wi-Fi Direct handshake, root/debugger/Frida posture detection, tightened manifest-only R8 `proguard-rules.pro`, serialized GATT `addService` & synchronized CCCD queues, and immediate zero-overwrite scrubbing of `cacheDir/relaychat_pick_*` temp files.
- **iOS (`Swift`)**: `NSURLIsExcludedFromBackupKey`, Class A `FileProtectionType.complete` vault dir, Class A `kSecAttrAccessibleWhenPasscodeSetThisDeviceOnly` KEK (`vault_kek_v2`), hardware `SecAccessControl` (`[.biometryCurrentSet]`) enforced atomically via `kSecUseAuthenticationContext`, `.localOnly` + `.expirationDate` pasteboard, in-memory `AVAudioPlayer(data:)` playback, external `relaychat://open` deep-link blocking, redacted CallKit Recents handles, jailbreak/debugger/dyld posture detection, and BLE cache clearing whenever Bluetooth leaves `.poweredOn`.
- **Release Pipeline**: `umask 022` in `scripts/build_mobile_native.sh` for readable packaged libraries, `umask 077` subshell decoding for Android release keystores, and multi-ABI APK verification (`arm64-v8a`, `armeabi-v7a`, `x86_64`).

---

## 3. Cumulative Audit & Verification Timeline

| Milestone | Scope | Summary |
| :--- | :--- | :--- |
| **v1–v2** | Full-stack multi-plane build | NIP-17, OpenMLS, RelayMesh, BitChat, Blossom, LiveKit E2EE Calls, PIN lock, and Go `relaychatd` |
| **v3–v7 (5 × 10 Passes)** | Iterative security hardening | Cryptography, concurrency, SSRF protection, FFI boundaries, and Flutter UI lifecycle |
| **v8–v9 (2 × 100 Passes)** | Deep 10-layer stress audits | Protocol wire framing, native Android/iOS/Desktop hosts, state isolation, and fuzz/edge cases |
| **Post-v0.2.1 Convergence (Passes 1–29)** | Cross-account & release hardening | Cross-account call isolation, fail-closed lock/disabled checks, Android/iOS host concurrency & ANR fixes, Dart lock sync, Linux file picker fix, CLI response zeroization, and release verification |
| **Pure-Rust `relaychatd` & Full-Stack Review (`23dfedcc`)** | 31 cross-layer fixes across 30 files | Pure-Rust `relaychatd` (`axum` + SQLite WAL), atomic SQLite idempotency, strict Ed25519 verification, Marmot buffered `kind 445` sort fix, NIP-42 re-subscribe, ISO 18004 Copy 1 QR format-bit fix, SSRF `.local`/`.internal` proxy guard, LiveKit SFrame fallback, and Linux/iOS host hardening |
| **Reactive UI, 4-Lane FFI, Flat WeChat 4.0 Style, Slim Typography & WebStack** | Architecture & production polish | 5-Isolate / 4-Lane FFI gateway, zero-refetch delta-patch event engine, optimistic concurrent messaging, fine-grained `ValueNotifier` slices, zero-sync-I/O `UiAssetCache`, shadow-free WeChat 4.0 flat design, ~1.5 MB bundled `Inter`+`JetBrainsMono` + OS-native CJK, and automated WebStack VM CI/CD |
| **v1.7–v1.9 (`#37`–`#49`)** | First-party ASR, 5-platform KEK, closed-loop observability & bilingual UX | First-party `native/relaychat_asr` (`librelaychat_sherpa`/`librelaychat_crispasr`), SenseVoice Small offline ASR, non-blocking model downloads & voice queue, 5-platform KEK (`Keystore`/`Keychain`/`DPAPI`/`Secret Service`), Android R8 + `network_security_config.xml` + nonce-isolated notification routing, encrypted `engine_endpoints` (`ENC1:`), opt-in GlitchTip `sentry_flutter` + `/metrics` + `/v1/diagnostics/summary`, 100% bilingual parity static guard |
| **v2.0 (`#50`–`#54`)** | Multi-platform CI/CD & full-stack testing completeness | 7-job parallel CI across Linux/Android/macOS/Windows, blocking `cargo-audit` (patched `snow` & `serde_json`), live PostgreSQL 16 DDL validation, C ASR ASan/UBSan CTest, Android Kotlin security JUnit, Linux C++/GTK tests, macOS Swift `RunnerTests`, real-engine FFI + UI E2E suites, `relaychatd` concurrency stress tests, Trivy + live smoke CD, and `librelaychat_sherpa` bundled in multi-platform releases |
| **v2.1 Mobile & Anti-Social-Engineering Hardening (Rounds 1–3)** | Zero-legacy mobile, backend & UX deception hardening | Eliminated all legacy Keystore/Keychain/plaintext/v1 fallbacks; enforced `PIN1` two-factor wrapping + backup/provisioning PIN re-auth, StrongBox/TEE KEK (`kek.v3`) + per-use `BiometricPrompt.CryptoObject` (`biopin.v3`), recursive iOS APFS Class A `FileProtectionType.complete` + `SecAccessControl([.biometryCurrentSet])`, `RCAT1`-only encrypted attachment cache + encrypted `vault-b64:` avatars + in-memory voice upload + private `0700` temp scrubbing + wipe sweep, runtime Tor/SOCKS5 Sentry close + UDP multicast abort + ASR download cancel, mandatory >=8-char Wi-Fi Direct HMAC pairing secret, unified provisioning diff + PIN + canonical loopback dialog, constant-size neutral `vault_state_v1` duress decoy slot, `engine_attachment_cleanup` upsert, full RFC IPv6 transition SSRF + port 443 + registered-caller `/v1/push/wake` constant response in `relaychatd`, strict `unknown -> pinned -> verified` trust ladder, `ApprovalActionCard` fixed verbs + payload confirmation, Rust-enforced `dm_policy` + stranger OpenMLS Welcome/NIP-28/CallKit containment + thumb magic bytes + Android Telecom handle redaction, key-change MITM fingerprint/safety-number dialog, plaintext broadcast banners + per-channel consent, and Message Request media/link sandboxing with IDN/userInfo anti-phishing checks |

---

## 4. Current Verified Baseline

| Layer | Verification Command | Result |
| :--- | :--- | :--- |
| **Rust Engine (`relaychat_nostr`)** | `cargo fmt --check`, `cargo clippy --all-targets --locked -- -D warnings`, `cargo test --locked` | **18 Suites PASS** |
| **Pure-Rust Backend (`relaychatd`)** | `cargo fmt --check`, `cargo clippy --all-targets --locked -- -D warnings`, `cargo test --locked`, `cargo llvm-cov` | **8 / 8 PASS (incl. concurrency stress) + LCOV** |
| **C ASR & Linux Native** | `ctest` (Stub ABI + Mock Sherpa/CrispASR ASan/UBSan), `linux_security_helpers_test`, `xvfb-run system_tray_test` | **PASS** |
| **Android / macOS Native** | `./gradlew testDebugUnitTest` (`RelayChatSecurityGuardsTest`, `RelayMeshPeerLinkTest`), `xcodebuild test -only-testing:RunnerTests` | **PASS** |
| **Dart Core (`relaychat_core`)** | `dart format`, `dart analyze`, `dart test` | **17 / 17 PASS** |
| **Dart Native FFI + Real Stack E2E** | `dart format`, `dart analyze`, `dart test` (live `librelaychat_nostr` + `relaychatd` + `local_relay`) | **5 / 5 PASS** |
| **Flutter UI (`relaychat_ui`)** | `dart format`, `flutter analyze`, `flutter test --coverage` | **52 / 52 PASS (~71.7% line coverage)** |
| **Client App + Real UI E2E** | `dart format`, `flutter analyze`, `flutter test`, `flutter build linux --release` | **3 / 3 PASS + Release Bundle** |
| **Contracts, Supply Chain & Live PG16** | `gitleaks`, blocking `cargo-audit`, `tools/validate_design.py`, `psql` PG16 DDL, `Trivy` image scan | **PASS** |
