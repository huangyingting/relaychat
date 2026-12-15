# RelayChat System Architecture & Detailed Design Specification

> **Documentation Hub**: [All Docs](../README.md) · **Languages**: **English** | [简体中文](system-architecture.zh-CN.md)  
> **Related Docs**: [Client Reactive Architecture & Design Considerations](client-reactive-and-design-considerations.md) · [End-User Guide](../user-guide/README.md) · [Developer Guide](../developer/getting-started.md) · [Deployment Guide](../operations/deployment.md) · [Security Audit Summary](../security/audit-summary.md)

---

## 1. Architectural Vision & Design Goals

**RelayChat** is a production-grade, sovereign, multi-plane encrypted communication platform engineered from first principles to unify global Nostr & OpenMLS messaging with offline BLE/LAN mesh networking (`RelayMesh v1` & `BitChat v1`).

### Core Architectural Tenets

1. **Zero-Knowledge Sovereignty**: Identity is anchored exclusively in client-held cryptographic keys (**secp256k1** for Nostr/OpenMLS credentials and **Ed25519 / X25519** for offline `RelayMesh`). No phone number, central directory, or trusted key server exists.
2. **Online + Offline Continuity**: Users communicate globally over **Nostr Relays** (`NIP-17/44/59`, `OpenMLS RFC 9420`, `NIP-28`) when connected to the internet and seamlessly fall back to **zero-internet local radios** (`BLE GATT`, `Wi-Fi Direct`, `MultipeerConnectivity`, `LAN UDP`) via **`RelayMesh v1`** and **`BitChat v1`**.
3. **Single Memory-Safe Cryptographic Core**: 100% of cryptography, wire framing, key wrapping, replay protection, OpenMLS state transitions, and SQLite persistence live inside a single **Rust** engine (`native/relaychat_nostr`), eliminating cross-platform protocol drift.
4. **Non-Blocking 5-Isolate / 4-Lane Client Concurrency & Fine-Grained Reactive UI**: Flutter's Main UI Isolate never performs synchronous disk I/O, base64 thumbnail decoding, KDFs, or blocking FFI calls. `WorkerIsolateEngineGateway` isolates work across **four concurrent FFI worker lanes** (`Command`, `Media`, `Sync`, `Realtime`) plus a blocking **Event-Pump Isolate**, while `RelayChatController` applies **in-memory delta patches** and **optimistic messaging** feeding fine-grained `ValueNotifier` slices on `RelayChatStore` (see [Client Reactive Architecture & Design Considerations](client-reactive-and-design-considerations.md)).
5. **Untrusted Relays & Optional Pure-Rust Auxiliary Daemon**: Nostr relays, Blossom media stores, LiveKit SFUs, and the optional pure-Rust **`relaychatd`** daemon (`services/relaychatd`, `axum` + bundled SQLite WAL) never possess message plaintext or private keys.

![RelayChat Full-Stack Sovereign Architecture](system-architecture.svg)

---

## 2. Repository & Monorepo Topology

| Path | Language / Tech | Responsibility |
| :--- | :--- | :--- |
| `native/relaychat_nostr/` | **Rust `1.100+` (`edition = "2024"`, `cdylib` + `staticlib`)** | Sovereign cryptographic engine: Nostr (`NIP-00/02/05/17/28/42/44/46/49/59/65/98`), Marmot (`openmls 0.9.2` RFC 9420, `kind 443/444/445`), `RelayMesh v1` (`Noise XX` + CBOR + up to 512 GATT chunks + Courier), `BitChat v1` (`13B/14B` + `LZ4`), Blossom `AES-256-GCM` (`BUD-01/02/06/11`), Call `AES-256-GCM` SFrame media ratchets, encrypted SQLite vault, C-ABI FFI. |
| `packages/relaychat_core/` | **Dart `3.14+`** | Pure domain models, ISO 18004 QR encoder (`QrCodeMatrix`), error taxonomy, `RelayChatEngineGateway` interface, delta-patching + optimistic `RelayChatController` with `ControllerChangeTopics` revision counters, and `InMemoryMultiPlaneGateway` test double. |
| `packages/relaychat_native/` | **Dart `dart:ffi` + 5 `Isolate`s** | Dynamic library loader, C-ABI bindings (`relaychat_engine_*`), and `WorkerIsolateEngineGateway` spawning 4 parallel FFI worker lanes (`relaychat-ffi-command`, `relaychat-ffi-media`, `relaychat-ffi-sync`, `relaychat-ffi-realtime`) plus zero-polling `relaychat-event-pump` with `session_generation` fencing. |
| `packages/relaychat_ui/` | **Flutter `3.50+` (WeChat 4.0 Flat UI)** | Shadow-free WeChat (`微联`) consumer UX with fine-grained `ValueNotifier` slices (`RelayChatShellSlice`, `timeline`, `calls`, `transfers`, etc.), zero-sync-I/O `UiAssetCache`, `RepaintBoundary` isolation, lightweight SIL OFL 1.1 typography (`Inter` + `JetBrainsMono`, ~1.5 MB + OS-native CJK), neutral Light/Dark themes & bilingual ZH/EN, and host plugin coordinator. |
| `apps/relaychat/` | **Flutter + Kotlin + Swift + C++** | Deployable multi-platform host application (`io.relaychat.app`) covering Android (`RelayMeshBlePlugin.kt`, `RelayChatHostPlugin.kt`, `RelayChatConnectionService.kt`), iOS (`RelayMeshBlePlugin.swift`, `RelayChatHostPlugin.swift`), Linux, macOS, and Windows desktop targets. |
| `services/relaychatd/` | **Rust (`axum` + bundled `rusqlite` WAL)** | Optional self-hostable single-binary zero-plaintext daemon: `NIP-98` HTTP auth, `Ed25519` JWS Bearer + atomic rotating refresh tokens, blind push wakeups (`POST /v1/push/wake` via FCM v1 / APNs / UnifiedPush), Blossom Ciphertext Store (`BUD-01/02/06/11`), LiveKit `HS256` JoinGrant + Twirp `RoomService` kick/delete enforcement, Team NIP-05, `/invite` landing page, and 1-scan provisioning QR. |
| `api/` | **OpenAPI 3.1 & JSON Schema** | Machine-validated contracts: `api/native-bridge.json`, `api/native-types.schema.json`, `api/nostr-surface.json`, `api/relaychat-services.openapi.yaml`, `api/relaychat-calls.openapi.yaml`. |
| `schema/` | **SQL DDL** | Canonical relational schemas: `schema/client.sql` (local encrypted vault), `schema/services.sql` (`relaychatd`), `schema/calls.sql` (call signaling & room broker). |
| `tools/` | **Python 3** | Contract & architecture validator (`tools/validate_design.py`) and clean-room APK protocol surface inspector. |

---

## 3. Client Concurrency & C-ABI FFI Architecture

### 3.1 Five-Isolate Non-Blocking Client Concurrency Model

```text
┌──────────────────────────────────────────────────────────────────────────────┐
│ 1. Flutter Main UI Isolate (60/120 Hz Render Loop)                           │
│    Scoped ValueListenableBuilders -> RelayChatStore (Slices + UiAssetCache)  │
│    -> RelayChatController (Delta-Patch Engine + Optimistic UI)               │
│    • Zero synchronous disk I/O, base64Decode, or blocking FFI calls          │
│    • MaterialApp & Shell isolated from message, call-frame & upload ticks    │
│    • Drops stale async responses/events via (account_id, session_generation) │
└───────────────────────────────┬──────────────────────────────┬───────────────┘
                 SendPort/ReceivePort                 MethodChannel/EventChannel
                                ▼                              ▼
┌───────────────────────────────────────────┐  ┌───────────────────────────────┐
│ 2. Dedicated 5-Isolate / 4-Lane FFI Bridge│  │ 3. Native OS Host Bridges     │
│    (WorkerIsolateEngineGateway)           │  │    Android Kotlin / iOS Swift │
│    • relaychat-ffi-command (chat/calls)   │  │    / Linux C++ GTK            │
│    • relaychat-ffi-media (Blossom/backup) │  │    • Hardware Keystore/Biom.  │
│    • relaychat-ffi-sync (NIP-46/outbox)   │  │    • BLE GATT Central+Server  │
│    • relaychat-ffi-realtime (reads/SFrame)│  │    • 16kHz Mono PCM Audio     │
│    • relaychat-event-pump (blocking push) │  │    • LiveKit WebRTC & Privacy │
└─────────────────────┬─────────────────────┘  └───────────────────────────────┘
                      │ C-ABI (UTF-8 Ptr)
                      ▼
┌──────────────────────────────────────────────────────────────────────────────┐
│ 4. Rust Native Engine (librelaychat_nostr.so / .dylib / .a / .dll)           │
│    Tokio Async Runtime + OpenMLS + secp256k1 + Snow Noise XX + rusqlite WAL  │
└──────────────────────────────────────────────────────────────────────────────┘
```

For full details on lane routing, zero-refetch delta patching, optimistic reconciliation, `ValueNotifier` slice isolation, `UiAssetCache`, and bundled SIL OFL typography, see [**Client Reactive Architecture & Design Considerations**](client-reactive-and-design-considerations.md).

### 3.2 Narrow C-ABI Surface (`native/relaychat_nostr/src/ffi.rs`)

Instead of exposing dozens of brittle struct-by-value C functions, the FFI boundary exposes **four memory-safe symbols** formally specified in `api/native-bridge.json`:

- `relaychat_engine_new(config_json: *const c_char) -> *mut RelayChatEngineHandle`
- `relaychat_engine_invoke(handle, request_json: *const c_char) -> *mut c_char`
- `relaychat_engine_poll_events(handle, max_events: u32) -> *mut c_char`
- `relaychat_string_free(ptr: *mut c_char)` & `relaychat_engine_free(handle)`

**FFI Hardening Guarantees**:
- **8 MiB Hard Payload Ceiling**: Requests exceeding `MAX_FFI_REQUEST_BYTES` (`8 * 1024 * 1024`) are rejected before heap deserialization with structured error code `payload_too_large`.
- **Panic Containment**: Every `extern "C"` entrypoint wraps execution in `std::panic::catch_unwind`, guaranteeing no Rust panic ever unwinds across the C/Dart ABI boundary.
- **Session Generation Fencing**: Every mutating or sensitive method requires `(account_id, session_generation)`. Locking, logging out, or wiping an account atomically increments `session_generation` and zeroizes unlocked key material, immediately invalidating in-flight background operations.

---

## 4. Multi-Plane Cryptographic & Wire Protocol Design

### 4.1 Plane 1 — Nostr Metadata-Protected DMs & Public Channels (`nostr`)

| Feature | NIP / Standard | Cryptographic Construction |
| :--- | :--- | :--- |
| **Identity & Signatures** | `NIP-01`, `BIP-340`, `NIP-19` | `secp256k1` Schnorr signatures; Bech32 `npub1` / `nsec1` encoding. |
| **Private 1:1 Messaging** | `NIP-17` + `NIP-44 v2` + `NIP-59` | Unsigned `kind 14` rumor → `NIP-44 v2` (`secp256k1` ECDH + HKDF-SHA256 + padded `XChaCha20-Poly1305` + HMAC-SHA256) `kind 13` seal → ephemeral-key `kind 1059` gift-wrap with randomized timestamps (`±48h`) to defeat traffic correlation. |
| **Public Channels** | `NIP-28` (`kind 40–44`) | Signed public channel creation, metadata, messages, hide/mute moderation, and mandatory UI broadcast-consent guardrails. |
| **Relay Auth & Routing** | `NIP-42`, `NIP-65` (`kind 10002`) | Challenge-bound relay authentication (`AUTH`) with URL host verification; Outbox-model read/write relay policy discovery. |
| **Remote & Portable Keys** | `NIP-46` (`kind 24133`), `NIP-49` | `bunker://` NIP-44 encrypted remote signing RPC; `ncryptsec1` scrypt/Argon2 + `XChaCha20-Poly1305` key encryption. |

### 4.2 Plane 2 — Marmot Scalable Encrypted Groups (`marmot` / OpenMLS)

 NIP-04/NIP-17 pairwise fan-out scales poorly ($O(N)$ ciphertexts per message) and lacks post-compromise healing for large groups. RelayChat implements **Marmot** over **IETF MLS (`RFC 9420`)** using `openmls`:

- **Cipher Suite**: `MLS_128_DHKEMX25519_CHACHA20POLY1305_SHA256_Ed25519`.
- **Asynchronous Invites**: Devices publish signed one-time `KeyPackage`s to Nostr relays; group admins construct `Welcome` + `Commit` messages without requiring invitees to be online simultaneously.
- **Epoch Security (FS & PCS)**:
  - **Forward Secrecy (FS)**: Per-sender secret-tree ratchets delete message keys immediately after decryption.
  - **Post-Compromise Security (PCS)**: `SelfUpdate`, `Add`, and `Remove` commits rotate leaf X25519 keys and advance `mls_epoch`, healing the group tree against past state compromise.
- **Metadata-Hidden Relay Routing**: Application messages carry an unlinkable `routing_id` tag on Nostr relays rather than exposing the true internal OpenMLS `GroupID` or member list.

### 4.3 Plane 3 — Offline `RelayMesh v1` (`relaymesh`)

Designed for zero-internet operation over BLE GATT, Wi-Fi Direct, Apple MultipeerConnectivity, and LAN UDP multicast:

```text
RelayMesh v1 Wire Header (Fixed 100 Bytes) + Deterministic CBOR Payload
┌──────────┬─────────┬──────────┬─────────┬────────────┬────────────────────┬────────────────────┬────────────┐
│ Magic 4B │ Ver 1B  │ Kind 1B  │ TTL 1B  │ Flags 1B   │ Packet ID 16B      │ Sender Fp 32B      │ Dest Fp 32B│
│ "RMSH"   │ 0x01    │ Beacon/  │ Max 7   │ Courier /  │ Random / Content   │ SHA-256(Ed25519Pk) │ All-0 Bcast│
│          │         │ Noise/App│ Hops    │ Frag       │ Dedup ID           │                    │ or Peer Fp │
├──────────┴─────────┴──────────┴─────────┴────────────┴────────────────────┴────────────────────┴────────────┤
│ Chunk Index 2B (u16 BE) │ Chunk Total 2B (u16 BE) │ Payload Len 4B (u32 BE) │ Header CRC32C 4B              │
└─────────────────────────┴─────────────────────────┴─────────────────────────┴───────────────────────────────┘
```

- **Direct Session Handshake**: Mutual-authentication **`Noise_XX_25519_ChaChaPoly_BLAKE2s`** (via `snow`), hiding static identities from passive eavesdroppers and binding Ed25519 identity proofs inside handshake payloads.
- **Out-of-Band QR Pinning & Dual-Plane Binding**: Face-to-face ISO 18004 QR exchange (`relaychat.mesh.id.v1`) verifies the peer's Ed25519 static key and optionally verifies a mutual Schnorr + Ed25519 signature binding their online Nostr `pubkey` to their offline `mesh_fingerprint`.
- **Automatic Key-Rotation Quarantine**: If a `verified` peer presents a new static key, the engine transitions trust to `quarantined` and rejects outbound `send_text` / `send_attachment` with `MessagingFailure.identityChanged` until explicitly re-verified.
- **Store-and-Forward Courier ("Data Mule")**: Intermediate nodes optionally buffer up to **256 encrypted Noise XX packets (capped at 8 MiB total)** with bounded TTL and replay-bloom deduplication, delivering them opportunistically when encountering offline recipients.

### 4.4 Plane 4 — `BitChat v1` Binary Compatibility (`bitchat`)

To interoperate directly with community **BitChat** BLE mesh nodes over raw 255-byte BLE MTU frames:

- **Compact Header**: `13-byte` (broadcast) or `14-byte` (TTL-hopped) binary header + payload capped strictly at **`≤ 255 bytes`** on air.
- **Transparent LZ4 Compression**: Payloads up to `460 UTF-8 bytes` that compress within the frame budget set the `LZ4` flag bit automatically; strict decompression output bounds prevent LZ4 zip-bomb memory amplification.

### 4.5 Client-Side Encrypted Media (`Blossom`) & Real-Time Call E2EE

- **Blossom Encrypted Attachments & Voice Notes**:
  1. Generate fresh 256-bit random key $K \leftarrow \text{CSPRNG}(32)$ and 96-bit nonce $N \leftarrow \text{CSPRNG}(12)$.
  2. Compute $C = \text{AES-256-GCM-Encrypt}(K, N, \text{Plaintext})$ and $H = \text{SHA-256}(C)$.
  3. Upload opaque ciphertext $C$ to Blossom (`PUT /upload` with signed Nostr `kind 24242` auth header); server stores by content hash $H$.
  4. Transmit $(url, H, K, N, mime, size)$ inside the NIP-17 / OpenMLS encrypted message JSON.
  5. Recipient verifies $\text{SHA-256}(C_{\text{downloaded}}) \stackrel{?}{=} H$ in constant time before AES-256-GCM decryption, preventing server-side ciphertext substitution.
- **Real-Time Audio/Video Call E2EE (`native/relaychat_nostr/src/calls.rs`)**:
  - Signaling (`offer`, `invite`, `answer`, `rekey`, `hangup`) rides inside encrypted NIP-17 or OpenMLS messages.
  - Media frames are encrypted end-to-end with per-epoch **AES-256-GCM SFrame media ratchets** (`encrypt_call_frame` / `decrypt_call_frame`) and monotonic 64-bit frame counters + replay window checks before passing through WebRTC / LiveKit SFU or offline Mesh audio frames.
  - **Caller-Owner Rekey Authorization**: `ActiveCallState` binds `owner_pubkey` at call creation/invitation; unauthorized participants attempting to inject forged `rekey` signals are cryptographically rejected.

---

## 5. Local Encrypted Vault Schema (`schema/client.sql`)

All client state resides in a single WAL-mode SQLite database (`relaychat.db`) whose master encryption key is wrapped via **Argon2id** (`m=19456 KiB, t=2, p=1` for interactive unlock; portable backups use hardened Argon2id + `XChaCha20-Poly1305`) and optionally sealed inside the OS hardware keystore:

| Table Group | Core Tables in `schema/client.sql` | Purpose |
| :--- | :--- | :--- |
| **Accounts & Key Vault** | `accounts`, `key_envelopes`, `paired_devices`, `settings` | Multi-account isolation, wrapped `secp256k1` / `Ed25519` / `OpenMLS` secrets, PIN Argon2id verifiers, paired leaf device states. |
| **Conversations & MLS** | `conversations`, `participants`, `mls_group_states` | Multi-plane conversation metadata, hidden routing IDs, `mls_epoch`, serialized OpenMLS key-store & ratchet tree state. |
| **Messages & Media** | `messages`, `message_reactions`, `attachments`, `outbox_queue` | Idempotent `(account_id, client_id)` outbox, decrypted message index, burn-after-reading `expires_at_ms`, Blossom AES-GCM metadata. |
| **Trust & Mesh State** | `peers`, `identity_bindings`, `courier_packets`, `seen_packets` | TOFU / QR-verified / quarantined trust state machine, dual-signed Nostr↔Mesh bindings, bounded courier buffer, replay dedup cache. |
| **Calls** | `call_sessions` | Active/historical call state, `owner_pubkey`, `key_epoch`, safety fingerprint, and participant capabilities. |

---

## 6. Zero-Plaintext Pure-Rust Auxiliary Backend (`services/relaychatd`)

While RelayChat operates completely serverless over public Nostr relays and BLE mesh, organizations and self-hosters who desire background push wakeups (`APNs` / `FCM` / `UnifiedPush`), Blossom ciphertext storage, multi-device encrypted preference sync, Team NIP-05, HTTPS `/invite` pages, or LiveKit SFU room tokens can self-host **`relaychatd`** — a single-binary pure-Rust daemon (`axum` + bundled `rusqlite` WAL, ~12 MiB runtime RSS).

Defined by `api/relaychat-services.openapi.yaml`, `api/relaychat-calls.openapi.yaml`, `schema/services.sql`, and `schema/calls.sql`:

1. **Authentication (`NIP-98` + Strict `Ed25519` JWS Sessions)**:
   - Clients prove ownership of their Nostr pubkey via `NIP-98` (`kind 27235`) Schnorr-signed HTTP requests bound to exact HTTP method, canonical public URL, timestamp window (`±60s`), payload SHA-256, and SQLite replay cache; Bearer tokens use strict Ed25519 verification (`verify_strict`), and refresh token rotation executes atomically in a single SQLite transaction with family-wide replay revocation.
2. **Blossom Ciphertext Store (`BUD-01 / BUD-02 / BUD-06 / BUD-11`)**:
   - Content-addressed (`SHA-256`) streaming ciphertext storage (`PUT /upload`, `GET/HEAD /{sha256}`, `DELETE /{sha256}`, `GET /list/{pubkey}`) with HTTP `Range` support, `X-Content-Length` enforcement, and async `0600` temp-file writes.
3. **Blind Push Wakeup (`/v1/push/*`)**:
   - Push tokens and idempotency caches are encrypted at rest with AES-256-GCM (`RELAYCHATD_MASTER_KEY_HEX` or auto-persisted `0600 .master_key`). Wake triggers deliver a **zero-plaintext wakeup ping** (`call` or `sync` only) over FCM HTTP v1, APNs, or SSRF-hardened UnifiedPush.
4. **Encrypted Preference, Device Registry & Team Provisioning (`/v1/sync/preferences`, `/v1/devices`, `/v1/provision`, `/invite`, `/.well-known/nostr.json`)**:
   - Synchronizes client-encrypted preference blobs with optimistic concurrency (`revision` CAS), manages device revocation, serves Team NIP-05 directories, XSS-safe `/invite` pages, and 1-scan `relaychat://provision?...` QR onboarding.
5. **Call Room Capability Broker (`/v1/calls/*`)**:
   - Mints short-lived LiveKit `HS256` JoinGrant JWTs (`livekit_secret.len() >= 16` enforced at startup) with `If-Match` optimistic locking and LiveKit Twirp `RoomService` (`RemoveParticipant` / `DeleteRoom`) active enforcement while all media keys remain strictly end-to-end inside Rust.
6. **Turnkey & WebStack Production Deployment**:
   - Ships with `deploy/docker-compose.yml` (`relaychatd` + `nostr-rs-relay` + `livekit` + `caddy`) and automated WebStack VM CI/CD in `.github/workflows/deploy-vm.yml` (see [Deployment Guide](../operations/deployment.md)).

---

## 7. Security Threat Model & Mitigations

| Threat / Attack Vector | Architectural Mitigation in RelayChat |
| :--- | :--- |
| **Malicious or Compromised Nostr Relay** | Sees only NIP-59 gift-wrapped `kind 1059` envelopes (random ephemeral sender + fuzzed timestamp) or unlinkable OpenMLS ciphertexts; cannot read plaintext, sender identity, or true group membership. |
| **Malicious Blossom or LiveKit SFU Server** | Blossom receives only `AES-256-GCM` ciphertext verified by client-side `SHA-256` before decryption; SFU forwards only `ChaCha20-Poly1305` encrypted media frames and cannot forge caller-owned `rekey` epochs. |
| **Nearby BLE / Wi-Fi Active MITM Impersonation** | Mutual `Noise XX` authentication + ISO 18004 signed QR pinning (`relaychat.mesh.id.v1`); any unexpected static key rotation triggers automatic **Quarantine** and hard-blocks outbound DMs. |
| **SSRF / Localhost Relay Redirection** | Endpoint validators block private/loopback/link-local IPs (`127.0.0.0/8`, `10.0.0.0/8`, `169.254.0.0/16`, `::1`, IPv4-mapped IPv6) on untrusted discovery/NIP-05/Blossom fetches unless explicitly permitted in local test config. |
| **Device Seizure / Background Shoulder-Surfing** | Argon2id-wrapped vault master key + hardware biometric sealing (`Keystore` / `Keychain` / `libsecret`), progressive PIN brute-force cooldown, `ZeroizeOnDrop` memory scrubbing, Android `FLAG_SECURE`, and iOS app-switcher blur. |
| **Cross-Account Race / Stale Async Event Injection** | Monotonic `(account_id, session_generation)` enforced across Rust engine, Worker Isolate, and `RelayChatController`; stale events from locked or logged-out sessions are deterministically dropped. |
| **Frame Flooding / Zip-Bomb / Oversized FFI DoS** | 8 MiB FFI cap, 255-byte BitChat wire cap with bounded LZ4 output buffer, 256-packet / 8 MiB Courier quota, and SQLite replay-dedup windows. |

---

## 8. End-to-End Verification & Quality Matrix

RelayChat is continuously verified across all layers by automated CI suites (`.github/workflows/relaychat.yml`, `.github/workflows/deploy-vm.yml`, `.github/workflows/relaychat-release.yml`):

- **Design & Contract Validation**: `python3 tools/validate_design.py` & `python3 -m unittest discover -s tools/tests` — validates OpenAPI 3.1 specs, JSON Schemas, SQLite/PostgreSQL DDL, Rust route parity, Markdown link & screenshot integrity, and safe XML/SVG diagrams.
- **Rust Sovereign Engine (`native/relaychat_nostr`)**: `cargo fmt --check`, `cargo clippy --all-targets --locked -- -D warnings`, & `cargo test --locked` — 18 integration and regression suites covering NIP-17/44/59, OpenMLS buffered epochs, Noise XX handshakes, BitChat LZ4 framing, Blossom AEAD, Call rekey authorization, NIP-42 re-subscribe, proxy SSRF hardening, `relaychat_bot`, zero-plaintext SQLite encryption, and PIN/Duress lockouts.
- **Pure-Rust Auxiliary Daemon (`services/relaychatd`)**: `cargo fmt --check`, `cargo clippy --all-targets --locked -- -D warnings`, & `cargo test --locked` — atomic SQLite transaction idempotency, strict Ed25519 JWS, NIP-98 replay defense, Blossom streaming SHA-256, disabled-user fail-closed enforcement, and LiveKit admission.
- **Dart & Flutter Full-Stack (`relaychat_core`, `relaychat_native`, `relaychat_ui`, `apps/relaychat`)**: `dart format`, `dart/flutter analyze`, & tests — 12 core tests (delta-patch zero-refetch, optimistic concurrent sends & retry, ISO 18004 QR), 3 native FFI tests (including real 4-lane concurrent Media+Sync+Command+Realtime execution), 23 UI widget tests (slice rebuild isolation, `UiAssetCache`, bundled typography, U01–U15 journeys), 2 host-app tests, and standalone Linux x64 release builds (`flutter build linux --release`).
