# RelayChat Security Policy & Threat Model

## 1. Cryptographic Architecture

| Subsystem | Primitive / Standard | Key Scope & Protection |
|---|---|---|
| Nostr 1:1 Direct Messages | NIP-17 / NIP-59 GiftWrap (`kind 1059` → `kind 13` Seal → `kind 14/15` Rumor) over NIP-44 v2 | Ephemeral GiftWrap keys + randomized outer timestamps (48h overlap sync) |
| Nostr Group Chats | Marmot over OpenMLS (RFC 9420, `MLS_128_DHKEMX25519_CHACHA20POLY1305_SHA256_Ed25519`) | Forward secrecy & post-compromise security on member join/eviction/self-update |
| Offline BLE / LAN Mesh | RelayMesh v1 Noise XX + Ed25519 signatures + BitChat v1 TLV interop | X25519 static identity pinned via face-to-face QR or 60-digit Safety Numbers |
| Media & Voice Attachments | Client-side AES-256-GCM per-blob random key + SHA-256 `x`/`ox` verification | Automatic JPEG/PNG EXIF/GPS stripping before encryption on both Nostr & Mesh; compact IMA-ADPCM voice on BLE |
| E2EE Audio / Video Calls | SFrame per-epoch AEAD (`HKDF-SHA256` ratchet + 64-frame replay window) | LiveKit SFU receives only short-lived admission JWTs — zero media keys |
| Local Vault at Rest | ChaCha20-Poly1305 length-prefixed AAD v2 + Argon2id (19 MiB, t=2, p=1) | Optional Hardware Keystore / Secret Service KEK (`KEK1`) wrapping `vault.key` + Duress PIN (`wipe`/`decoy`) |
| Network Anonymity | Canonical `socks5h://` per-account proxy across Nostr, Blossom, Calls, NIP-05, NIP-46 | Remote proxy DNS resolution (zero local DNS leaks); one-tap SOCKS5 self-test |

## 2. Threat Model & Explicit Boundaries

### Protected Against
- **Untrusted Nostr relays & Blossom servers**: Cannot read message bodies, group membership, voice notes, or attachments.
- **Compromised SFU (`relaychatd` / LiveKit)**: Cannot decrypt SFrame audio/video frames or derive past/future epochs.
- **Passive local network & DNS observers** (when `socks5h://` Tor proxy is enabled): Cannot observe destination relay/Blossom domains or IP traffic.
- **Malicious image/attachment parsers & phishing**: EXIF/GPS/vendor maker-notes (`APP1..APP13`, `APP15`, `COM`, PNG `eXIf`/`tEXt`/`iTXt`/`zTXt`/`tIME`) are stripped client-side; BiDi spoofing runes are scrubbed; unknown senders land in muted Message Requests with auto-download disabled; interactive Approval Action Cards render buttons **only** for verified/trusted contacts.
- **Physical device coercion**: Screen privacy (`FLAG_SECURE` / iOS resign blur), PIN progressive lockout, and Argon2id Duress PIN (`wipe` or `decoy`).

### Residual Assumptions / Out of Scope
- **Compromised OS kernel / rooted device with live memory access** while the vault is unlocked.
- **Timing correlation across public relays** if the user disables `socks5h://` Tor routing.
- **SQLite metadata rows** (schema/timestamps): field payloads and secrets are encrypted with ChaCha20-Poly1305; full page-level SQLCipher encryption is tracked for future hardening.

## 3. Continuous Parser Hardening & Fuzzing
All untrusted binary parsers (`bitchat_wire`, `lz4_decompress_bitchat`, `strip_image_metadata`, `extract_wav_metadata`, and `MeshSubsystem::push_gatt_frame`) are covered by:
- Deterministic 2,000+ input mutation tests in `native/relaychat_nostr/tests/fuzz_parsers_smoke.rs` (executed on every CI run).
- `cargo-fuzz` targets under `native/relaychat_nostr/fuzz/`.

## 4. Reporting a Vulnerability
Please report security issues privately via GitHub Security Advisories on `huangyingting/relaychat` rather than opening a public issue. Include reproduction steps, affected component (`native/relaychat_nostr`, `services/relaychatd`, `packages/*`, or `apps/relaychat`), and impact assessment.
