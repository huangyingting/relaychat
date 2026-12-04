# Security Model & Full-Stack Hardening Audit Summary

> **Back to Hub**: [Documentation Hub](../README.md) · **Related**: [System Architecture](../architecture/system-architecture.md) · [Developer Guide](../developer/getting-started.md)

This document summarizes RelayChat's threat model, enforced security invariants across all five engineering layers, and the cumulative hardening milestones completed through **`v0.2.1` / Passes 1–29 (`242d9cf3`)**.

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

### Layer 2 — Go Auxiliary, Blossom & Call Service (`services/relaychatd`)
- **Auth & Replay Protection**: Strict `NIP-98` validation (`±60s` window, exact method/URL, constant-time `payload` SHA-256 verification), `Ed25519` JWS Bearer tokens, single-use refresh token rotation with atomic transactional family revocation (`revokeSessionFamily`) on reuse, and per-`(pubkey, route, idempotency_key)` idempotency isolation.
- **Fail-Closed Access Control**: `isUserDisabled(pubKey)` fails closed on DB error and enforces `disabled_at` blocks across call creation/join, Blossom upload/delete, and wake push (`403 Forbidden`). All DB `Scan`, `Exec`, `rows.Err()`, and `rand.Read` errors are checked explicitly (no silent fail-open paths).
- **Blob & Call Safety**: Strict 64-hex SHA-256 blob validation + `filepath.Rel` path-escape guard, optimistic locking (`If-Match`) and bounded `key_epoch` jumps on call updates, atomic call-end transactions, and zeroized APNs push buffers.

### Layer 3 — Dart Core & 3-Isolate FFI Bridge (`packages/relaychat_core`, `packages/relaychat_native`)
- **UI-Thread Isolation**: `WorkerIsolateEngineGateway` runs commands (`relaychat-ffi-worker`), realtime queries/media (`relaychat-ffi-realtime`), and blocking event streaming (`relaychat-event-pump`) off the Flutter UI thread, with startup timeouts, crash-exit completer wakeups, and dev-mode mtime selection of the newest native library.
- **Lock & Spoofing Defenses**: `RelayChatController` immediately purges in-memory timelines and syncs `locked: true` across `_activeAccount` and `_accounts` on `accountLocked` events/failures (including inside coalesced refreshes); guards `verifyNip05Identifier` and `acceptMlsDevicePairing` against session/lock races; sanitizes Unicode BiDi/RTLO spoofing (`U+202A..U+202E`, `U+2066..U+2069`) while preserving valid Emoji ZWJ sequences.

### Layer 4 — Flutter UI (`packages/relaychat_ui`)
- **Lifecycle & State Safety**: Deterministic dialog resource disposal (`DialogResourceScope<T>`, zero `Future.delayed` timers), strict per-account state/draft/filter isolation across account switches, PIN-locked CallKit answer guards, progressive PIN unlock cooldowns, destructive wipe confirmations, and Linux native GTK picker cancellation handling without duplicate `zenity` fallback.

### Layer 5 — Platform Native Hosts & Release Pipeline (`apps/relaychat`, `scripts/`, `.github/workflows/`)
- **Android (`Kotlin`)**: Non-backup vault dir, hardware keystore biometrics, `FLAG_SECURE`, serialized GATT `addService` & synchronized CCCD queues, `try/catch` around `startActivityForResult` to avoid wedged `"busy"` channels, and off-UI-thread `ioExecutor` for URI-to-cache file copies.
- **iOS (`Swift`)**: `NSURLIsExcludedFromBackupKey`, `kSecAccessControlBiometryCurrentSet`, fail-closed `documentPicker` size checks, ASCII control-char sanitization in CallKit `reportIncomingCall`, and BLE cache clearing whenever Bluetooth leaves `.poweredOn`.
- **Release Pipeline**: `umask 022` in `scripts/build_mobile_native.sh` for readable packaged libraries, `umask 077` subshell decoding for Android release keystores, and multi-ABI APK verification (`arm64-v8a`, `armeabi-v7a`, `x86_64`).

---

## 3. Cumulative Audit & Verification Timeline

| Milestone | Scope | Summary |
| :--- | :--- | :--- |
| **v1–v2** | Full-stack multi-plane build | NIP-17, OpenMLS, RelayMesh, BitChat, Blossom, LiveKit E2EE Calls, PIN lock, and Go `relaychatd` |
| **v3–v7 (5 × 10 Passes)** | Iterative security hardening | Cryptography, concurrency, SSRF protection, FFI boundaries, and Flutter UI lifecycle |
| **v8–v9 (2 × 100 Passes)** | Deep 10-layer stress audits | Protocol wire framing, native Android/iOS/Desktop hosts, state isolation, and fuzz/edge cases |
| **Post-v0.2.1 Convergence (Passes 1–29)** | Cross-account & release hardening | Cross-account call isolation, fail-closed lock/disabled checks, atomic Go DB transactions, Android/iOS host concurrency & ANR fixes, Dart lock sync, Linux file picker fix, CLI response zeroization, and release verification (`77bf3504`..`242d9cf3`) |

---

## 4. Current Verified Baseline

| Layer | Verification Command | Result |
| :--- | :--- | :--- |
| **Rust Engine** | `cargo fmt --check`, `cargo clippy --all-targets --locked -- -D warnings`, `cargo test --locked` | **49 / 49 PASS** |
| **Go Backend** | `gofmt`, `go vet ./...`, `go test -race -count=1 ./...`, `CGO_ENABLED=0 go build` | **PASS** |
| **Dart Core** | `dart format`, `dart analyze --fatal-infos`, `dart test` | **9 / 9 PASS** |
| **Dart Native FFI** | `dart format`, `dart analyze --fatal-infos`, `dart test` | **2 / 2 PASS** |
| **Flutter UI** | `dart format`, `flutter analyze --fatal-infos`, `flutter test` | **16 / 16 PASS** |
| **Client App** | `dart format`, `flutter analyze --fatal-infos`, `flutter test` | **2 / 2 PASS** |
| **Design Contracts & RE Tools** | `python3 -m unittest discover -s tools/tests`, `tools/validate_design.py`, `bash -n scripts/build_mobile_native.sh` | **21 / 21 PASS** |
