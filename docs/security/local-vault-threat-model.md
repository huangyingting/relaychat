# RelayChat Local Vault Threat Model

> **Back to Hub**: [Documentation Hub](../README.md) · **Related**: [Security Policy](../../SECURITY.md) · [Hardening Audit Summary](audit-summary.md)

This document defines the cryptographic storage guarantees and explicit threat boundaries of the RelayChat local SQLite vault (`native/relaychat_nostr/src/store.rs`).

## 1. Key Hierarchy & OS Keychain Wrapping
- **Master Vault Key (`vault.key`)**: 256-bit random key generated per data directory with `0o700` directory and `0o600` file permissions.
- **Hardware / OS Keychain KEK (`KEK1` envelope across all 5 platforms, fail-closed on mobile)**:
  - **Android**: Dedicated AES-256-GCM StrongBox/TEE `UnlockedDeviceRequired` KEK (`io.relaychat.vault.kek.v3`), strictly separated from per-use `BiometricPrompt.CryptoObject` RSA-2048 OAEP biometric PIN storage (`io.relaychat.vault.biopin.v3`, invalidated by new biometric enrollment).
  - **iOS**: Class A Keychain KEK (`vault_kek_v2`, `kSecAttrAccessibleWhenPasscodeSetThisDeviceOnly`), Class A `FileProtectionType.complete` vault directory, and `SecAccessControl([.biometryCurrentSet])` biometric PIN enforced via `kSecUseAuthenticationContext`.
  - **macOS**: macOS Keychain (`MainFlutterWindow.swift`, `SecItemCopyMatching` / `SecItemAdd` / `SecRandomCopyBytes`).
  - **Windows**: Windows DPAPI user-credential-bound blob (`flutter_window.cpp`, `CryptProtectData` / `CryptUnprotectData` / `BCryptGenRandom`).
  - **Linux Desktop**: Secret Service (`linux_security_helpers.h` / `my_application.cc`, `secret-tool` backed by GNOME Keyring / KWallet, fail-closed with zero plaintext fallback).
  - On Android and iOS, opening the vault enforces `require_kek: true` (fail-closed if hardware KEK is unavailable — never writes an unwrapped `vault.key`).
- **Two-Factor PIN Key Wrapping (`PIN1` envelope)**:
  - When a Vault PIN is configured, `engine_account_secrets.secret_bundle_cipher` is cryptographically re-wrapped with `PIN1 || wrap_salt(16) || ChaCha20-Poly1305(HKDF(vault_subkey || Argon2id(PIN, wrap_salt)))`.
  - Unwrapped PIN keys are zeroized and evicted immediately on `lock_account()`, `list_accounts()` reads only non-secret `engine_account_meta` while locked, rotating a PIN requires verifying `current_pin`, and deleting `engine_account_locks` cannot decrypt `PIN1` secrets.
- **At-Rest Encrypted Attachment Cache (`RCAT1`)**:
  - Cached photos, voice notes, and files under `<data_dir>/attachments/<account_id>/` are encrypted on disk as `RCAT1 || ChaCha20-Poly1305(HKDF(projection_key, "attachment-cache-v1"))` and decrypted strictly in memory (`MemoryImage` / Android `MediaDataSource` / iOS `AVAudioPlayer(data:)`), purged on every lock/account switch/memory pressure.
- **Duress PIN & Cryptographic Shredding**:
  - Duress configuration is stored inside an encrypted constant-size 50-byte `duress_slot_cipher` (with random padding when unset — no plaintext `engine_account_duress_locks` table).
  - Duress `"wipe"` deletes all accounts, runs `PRAGMA wal_checkpoint(TRUNCATE); VACUUM;`, rotates `vault.key` (cryptographically shredding pre-wipe flash blocks), removes `attachments/`/`voice_staging/`/`blossom_staging/`/diagnostics logs, and clears all OS biometric PIN entries. Duress `"decoy"` hides real accounts from `list_accounts()`.
- **Domain-Separated HKDF Subkeys**:
  - `vault-account-secrets-v1`: account Nostr/Noise/MLS secret key bundles.
  - `vault-metadata-v1`: private self-hosted endpoint configurations (`engine_endpoints`: Relays, DM Relays, Blossom, Service, Call SFU).
  - Per-account `projection_key`: AEAD encryption of all user-facing columns with AAD bound to `(account_id, table, row_id)`.

## 2. Encrypted Columns at Rest
All sensitive content and user-identifiable labels in SQLite are AEAD-encrypted (`ChaCha20-Poly1305`) before hitting disk:
- **Account secrets & MLS ratchet state**: `engine_account_secrets.secret_bundle_cipher`, `engine_mls_storage.storage_cipher`.
- **Messages & Outbox**: `messages.body_cipher`, `outbox.payload_cipher`.
- **User-visible names & titles**: `accounts.display_name_cipher`, `peers.name_cipher`, `conversations.title_cipher`.
- **Attachments & Voice Transcripts**: `attachments.descriptor_cipher` (original filename, MIME, remote URL, decryption key), `attachments.cache_path_cipher`, `local_settings.value_cipher` (voice transcripts, starred message IDs, aliases, reminders, drafts, Tor proxy).
- **Private Infrastructure Endpoints**: `engine_endpoints` (`ENC1:`-prefixed AEAD ciphertext for relays, DM relays, Blossom, service, and SFU URLs).
- **Deletion Hygiene**: `PRAGMA secure_delete = ON`, `PRAGMA temp_store = MEMORY`, `PRAGMA trusted_schema = OFF`. Deleted, redacted, and expired rows are zero-overwritten by SQLite immediately.

## 3. Explicit Remaining Boundaries (Structural Metadata)
Because RelayChat uses standard bundled SQLite with per-field AEAD (to avoid cross-platform OpenSSL/SQLCipher ABI fragmentation across Android NDK/iOS/Linux/macOS/Windows), an attacker who acquires raw disk access to the SQLite file **without** the OS Keychain KEK can still observe structural metadata:
- Row counts, message timestamps (`created_at_ms`, `received_at_ms`), byte lengths (`attachments.bytes`), and delivery states.
- Public routing identifiers (`nostr_public_key`, `peers.external_id`, `conversations.external_id`).

Users who require full structural concealment against forensic disk capture should enable OS full-disk encryption (Android FBE, iOS Data Protection, Linux LUKS, macOS FileVault, Windows BitLocker) alongside RelayChat's Vault PIN and Duress PIN (`wipe` or `decoy` action).
