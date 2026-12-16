use std::collections::{HashMap, HashSet};
use std::fs;
use std::path::{Path, PathBuf};
use std::sync::Mutex;
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::{SystemTime, UNIX_EPOCH};

use base64::Engine;
use nostr_sdk::prelude::*;
use rusqlite::{Connection, OptionalExtension, params};
use serde::{Deserialize, Serialize};
use uuid::Uuid;
use zeroize::{Zeroize, Zeroizing};

use crate::crypto::{
    constant_time_eq_32, decrypt_field, decrypt_portable_backup, derive_pin_wrap_key,
    derive_subkey, ed25519_public_b64, encrypt_field, encrypt_portable_backup,
    export_nip49_ncryptsec, generate_ed25519_device_keypair, hash_pin_argon2id, parse_nostr_secret,
    random_bytes, sha256_hex,
};
use crate::session::{EngineError, ONLINE_MAX_TEXT_BYTES};

fn sanitize_http_or_ws_endpoint_url(raw: &str, allow_ws: bool) -> Result<String, EngineError> {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return Ok(String::new());
    }
    if trimmed.len() > 512 || trimmed.chars().any(char::is_control) {
        return Err(EngineError::InvalidRequest);
    }
    let parsed = Url::parse(trimmed).map_err(|_| EngineError::InvalidRequest)?;
    let valid_scheme = match parsed.scheme() {
        "http" | "https" => true,
        "ws" | "wss" => allow_ws,
        _ => false,
    };
    if !valid_scheme || !parsed.username().is_empty() || parsed.password().is_some() {
        return Err(EngineError::InvalidRequest);
    }
    let Some(host) = parsed.host_str() else {
        return Err(EngineError::InvalidRequest);
    };
    let clean_host = host.trim_matches(['[', ']']);
    if clean_host.is_empty() {
        return Err(EngineError::InvalidRequest);
    }
    if let Ok(ip) = clean_host.parse::<std::net::IpAddr>()
        && crate::nostr_ext::is_ssrf_blocked_ip(ip, true)
    {
        return Err(EngineError::InvalidRequest);
    }
    Ok(trimmed.to_owned())
}

pub fn sanitize_endpoint_config(cfg: &EndpointConfig) -> Result<EndpointConfig, EngineError> {
    let sanitize_relays = |items: &[String]| -> Result<Vec<String>, EngineError> {
        let mut out = Vec::new();
        let mut seen = HashSet::new();
        for item in items {
            let trimmed = item.trim();
            if trimmed.is_empty() {
                continue;
            }
            if !crate::nostr_ext::is_valid_nostr_relay_url(trimmed) {
                return Err(EngineError::InvalidRequest);
            }
            let dedup_key = trimmed.trim_end_matches('/').to_ascii_lowercase();
            if seen.insert(dedup_key) {
                out.push(trimmed.to_owned());
                if out.len() > 32 {
                    return Err(EngineError::InvalidRequest);
                }
            }
        }
        Ok(out)
    };
    let sanitize_blossom = |raw: &str| -> Result<String, EngineError> {
        let trimmed = raw.trim();
        if trimmed.is_empty() {
            return Ok(String::new());
        }
        let mut mirrors = Vec::new();
        let mut seen = HashSet::new();
        for part in trimmed.split(',') {
            let p = part.trim();
            if p.is_empty() {
                continue;
            }
            let clean = sanitize_http_or_ws_endpoint_url(p, false)?;
            let key = clean.trim_end_matches('/').to_ascii_lowercase();
            if seen.insert(key) {
                mirrors.push(clean);
                if mirrors.len() > 16 {
                    return Err(EngineError::InvalidRequest);
                }
            }
        }
        Ok(mirrors.join(","))
    };
    Ok(EndpointConfig {
        relays: sanitize_relays(&cfg.relays)?,
        dm_relays: sanitize_relays(&cfg.dm_relays)?,
        blossom_url: sanitize_blossom(&cfg.blossom_url)?,
        service_url: sanitize_http_or_ws_endpoint_url(&cfg.service_url, false)?,
        call_url: sanitize_http_or_ws_endpoint_url(&cfg.call_url, true)?,
    })
}

const CLIENT_SQL: &str = include_str!("../../../schema/client.sql");

const ENGINE_INTERNAL_SQL: &str = r#"
CREATE TABLE IF NOT EXISTS engine_account_secrets (
    account_id TEXT PRIMARY KEY REFERENCES accounts(account_id) ON DELETE CASCADE,
    secret_bundle_cipher BLOB NOT NULL
);

CREATE TABLE IF NOT EXISTS engine_endpoints (
    account_id TEXT PRIMARY KEY REFERENCES accounts(account_id) ON DELETE CASCADE,
    relays_json TEXT NOT NULL,
    dm_relays_json TEXT NOT NULL,
    blossom_url TEXT NOT NULL,
    service_url TEXT NOT NULL,
    call_url TEXT NOT NULL
);

CREATE TABLE IF NOT EXISTS engine_mls_storage (
    account_id TEXT PRIMARY KEY REFERENCES accounts(account_id) ON DELETE CASCADE,
    storage_cipher BLOB NOT NULL,
    updated_at_ms INTEGER NOT NULL
);

CREATE TABLE IF NOT EXISTS engine_mls_groups (
    account_id TEXT NOT NULL REFERENCES accounts(account_id) ON DELETE CASCADE,
    conversation_id TEXT NOT NULL,
    mls_group_id_hex TEXT NOT NULL,
    routing_id_hex TEXT NOT NULL,
    epoch INTEGER NOT NULL DEFAULT 0 CHECK (epoch >= 0),
    role TEXT NOT NULL DEFAULT 'member' CHECK (role IN ('member', 'moderator', 'owner')),
    PRIMARY KEY (account_id, conversation_id),
    UNIQUE (account_id, mls_group_id_hex),
    UNIQUE (account_id, routing_id_hex)
);

CREATE TABLE IF NOT EXISTS engine_account_locks (
    account_id TEXT PRIMARY KEY REFERENCES accounts(account_id) ON DELETE CASCADE,
    salt BLOB NOT NULL CHECK (length(salt) = 16),
    verifier BLOB NOT NULL CHECK (length(verifier) = 32),
    failed_attempts INTEGER NOT NULL DEFAULT 0 CHECK (failed_attempts >= 0),
    locked_until_ms INTEGER NOT NULL DEFAULT 0 CHECK (locked_until_ms >= 0),
    duress_slot_cipher BLOB
);

CREATE TABLE IF NOT EXISTS engine_account_meta (
    account_id TEXT PRIMARY KEY REFERENCES accounts(account_id) ON DELETE CASCADE,
    mesh_fingerprint TEXT NOT NULL,
    signer_mode TEXT
);

CREATE TABLE IF NOT EXISTS engine_attachment_cleanup (
    account_id TEXT NOT NULL REFERENCES accounts(account_id) ON DELETE CASCADE,
    attachment_id TEXT NOT NULL,
    message_id TEXT NOT NULL,
    path_cipher BLOB,
    staged_hash TEXT,
    PRIMARY KEY (account_id, attachment_id)
);

CREATE TABLE IF NOT EXISTS engine_vault_meta (
    key TEXT PRIMARY KEY,
    value_cipher BLOB NOT NULL
);

CREATE INDEX IF NOT EXISTS messages_expiry
    ON messages(account_id, expires_at_ms)
    WHERE expires_at_ms IS NOT NULL;

CREATE INDEX IF NOT EXISTS messages_search_order
    ON messages(account_id, created_at_ms DESC, message_id DESC)
    WHERE content_state = 'available';
CREATE INDEX IF NOT EXISTS attachments_by_message
    ON attachments(account_id, message_id);
"#;

pub fn now_ms() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_millis() as u64)
        .unwrap_or(0)
}

#[derive(Clone, Serialize, Deserialize)]
pub struct AccountSecrets {
    pub nostr_secret_hex: Option<String>,
    pub projection_key_hex: String,
    pub noise_static_secret_hex: String,
    pub mesh_sign_secret_hex: String,
    pub device_ed25519_secret_hex: String,
    pub device_id: String,
    #[serde(default)]
    pub bunker_uri: Option<String>,
    #[serde(default)]
    pub nip46_client_secret_hex: Option<String>,
}

impl Drop for AccountSecrets {
    fn drop(&mut self) {
        if let Some(ref mut s) = self.nostr_secret_hex {
            s.zeroize();
        }
        self.projection_key_hex.zeroize();
        self.noise_static_secret_hex.zeroize();
        self.mesh_sign_secret_hex.zeroize();
        self.device_ed25519_secret_hex.zeroize();
        if let Some(ref mut b) = self.bunker_uri {
            b.zeroize();
        }
        if let Some(ref mut c) = self.nip46_client_secret_hex {
            c.zeroize();
        }
    }
}

impl AccountSecrets {
    pub fn projection_key(&self) -> Result<Zeroizing<[u8; 32]>, EngineError> {
        let raw = hex::decode(&self.projection_key_hex).map_err(|_| EngineError::CryptoFailure)?;
        if raw.len() != 32 {
            return Err(EngineError::CryptoFailure);
        }
        let mut arr = Zeroizing::new([0u8; 32]);
        arr.copy_from_slice(&raw);
        Ok(arr)
    }

    pub fn nostr_keys(&self) -> Result<Option<Keys>, EngineError> {
        let Some(secret_hex) = &self.nostr_secret_hex else {
            return Ok(None);
        };
        let sk = SecretKey::from_hex(secret_hex).map_err(|_| EngineError::CryptoFailure)?;
        Ok(Some(Keys::new(sk)))
    }

    pub fn noise_static_secret(&self) -> Result<Zeroizing<[u8; 32]>, EngineError> {
        let raw =
            hex::decode(&self.noise_static_secret_hex).map_err(|_| EngineError::CryptoFailure)?;
        if raw.len() != 32 {
            return Err(EngineError::CryptoFailure);
        }
        let mut arr = Zeroizing::new([0u8; 32]);
        arr.copy_from_slice(&raw);
        Ok(arr)
    }

    pub fn mesh_sign_secret(&self) -> Result<Zeroizing<[u8; 32]>, EngineError> {
        let raw =
            hex::decode(&self.mesh_sign_secret_hex).map_err(|_| EngineError::CryptoFailure)?;
        if raw.len() != 32 {
            return Err(EngineError::CryptoFailure);
        }
        let mut arr = Zeroizing::new([0u8; 32]);
        arr.copy_from_slice(&raw);
        Ok(arr)
    }

    pub fn device_ed25519_secret(&self) -> Result<Zeroizing<[u8; 32]>, EngineError> {
        let raw =
            hex::decode(&self.device_ed25519_secret_hex).map_err(|_| EngineError::CryptoFailure)?;
        if raw.len() != 32 {
            return Err(EngineError::CryptoFailure);
        }
        let mut arr = Zeroizing::new([0u8; 32]);
        arr.copy_from_slice(&raw);
        Ok(arr)
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct AccountView {
    pub account_id: String,
    pub kind: String,
    pub session_generation: u64,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub nostr_public_key: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub npub: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub display_name: Option<String>,
    pub mesh_fingerprint: String,
    #[serde(default)]
    pub locked: bool,
    #[serde(default)]
    pub has_pin: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub nip05: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub signer_mode: Option<String>,
}

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
pub struct EndpointConfig {
    pub relays: Vec<String>,
    pub dm_relays: Vec<String>,
    pub blossom_url: String,
    pub service_url: String,
    pub call_url: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ConversationView {
    pub conversation_id: String,
    pub plane: String,
    pub external_id: String,
    pub crypto_suite: String,
    pub kind: String,
    pub privacy: String,
    pub encryption_enabled: bool,
    pub title: String,
    pub archived: bool,
    #[serde(default)]
    pub pinned: bool,
    #[serde(default)]
    pub muted: bool,
    #[serde(default)]
    pub unread_count: u32,
    pub last_activity_ms: u64,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub mls_epoch: Option<u64>,
}

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
struct ConversationMetaState {
    #[serde(default)]
    pinned: bool,
    #[serde(default)]
    muted: bool,
    #[serde(default)]
    last_read_ms: u64,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct IdentityBindingViewDto {
    pub binding_id: String,
    pub peer_id: String,
    pub peer_plane: String,
    pub peer_external_id: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub peer_fingerprint: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub peer_name: Option<String>,
    pub linked_plane: String,
    pub linked_identity: String,
    pub proof_kind: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub consented_at_ms: Option<u64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub expires_at_ms: Option<u64>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct PeerView {
    pub peer_id: String,
    pub plane: String,
    pub external_id: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub fingerprint: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub name: Option<String>,
    pub trust: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub last_seen_ms: Option<u64>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ParticipantView {
    pub peer_id: String,
    pub external_id: String,
    pub membership: String,
    pub role: String,
    pub trust: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct AttachmentDescriptor {
    pub url: String,
    pub mime_type: String,
    pub file_name: String,
    pub algorithm: String,
    pub key_hex: String,
    pub nonce_hex: String,
    pub ciphertext_sha256: String,
    pub plaintext_sha256: String,
    pub bytes: u64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub duration_ms: Option<u64>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub waveform: Vec<u8>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub thumbnail_b64: Option<String>,
}

impl Drop for AttachmentDescriptor {
    fn drop(&mut self) {
        self.key_hex.zeroize();
        self.nonce_hex.zeroize();
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct AttachmentView {
    pub attachment_id: String,
    pub message_id: String,
    pub file_name: String,
    pub mime_type: String,
    pub url: String,
    pub ciphertext_sha256: String,
    pub bytes: u64,
    pub state: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub local_cache_path: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub duration_ms: Option<u64>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub waveform: Vec<u8>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub thumbnail_b64: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct MessageBodyEnvelope {
    pub text: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub reply_to: Option<String>,
    #[serde(default, skip_serializing_if = "std::collections::BTreeMap::is_empty")]
    pub reactions: std::collections::BTreeMap<String, Vec<String>>,
    #[serde(default)]
    pub edited: bool,
}

fn matches_search(body: &str, filenames: impl Iterator<Item = String>, tokens: &[String]) -> bool {
    let mut text = body.to_lowercase();
    for name in filenames {
        text.push(' ');
        text.push_str(&name.to_lowercase());
    }
    tokens.iter().all(|token| text.contains(token))
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct MessageViewDto {
    pub message_id: String,
    pub conversation_id: String,
    pub plane: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub provider_event_id: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub client_id: Option<String>,
    pub sender_external_id: String,
    pub kind: String,
    pub created_at_ms: u64,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub expires_at_ms: Option<u64>,
    pub content_state: String,
    pub delivery_state: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub decrypted_body: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub reply_to_id: Option<String>,
    #[serde(default, skip_serializing_if = "std::collections::BTreeMap::is_empty")]
    pub reactions: std::collections::BTreeMap<String, Vec<String>>,
    #[serde(default)]
    pub edited: bool,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub attachments: Vec<AttachmentView>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct TimelinePageDto {
    pub items: Vec<MessageViewDto>,
    pub has_more: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub next_cursor: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct OutboxRecord {
    pub operation_id: String,
    pub plane: String,
    pub conversation_id: String,
    pub client_id: String,
    pub provider_operation_id: Option<String>,
    pub payload_json: String,
    pub owner: String,
    pub state: String,
    pub created_at_ms: u64,
    pub expires_at_ms: Option<u64>,
    pub attempts: u32,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub next_attempt_at_ms: Option<u64>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct PortableMlsGroupEntry {
    pub routing_id_hex: String,
    pub mls_group_id_hex: String,
    pub title: String,
    pub epoch: u64,
    pub role: String,
    #[serde(default)]
    pub participants: Vec<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct PortablePeerEntry {
    pub plane: String,
    pub external_id: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub fingerprint: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub name: Option<String>,
    pub trust: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct PortableConversationEntry {
    pub plane: String,
    pub external_id: String,
    pub crypto_suite: String,
    pub kind: String,
    pub privacy: String,
    pub title: String,
    #[serde(default)]
    pub archived: bool,
    #[serde(default)]
    pub pinned: bool,
    #[serde(default)]
    pub muted: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct PortableAccountBackup {
    pub format: String,
    pub kind: String,
    pub display_name: Option<String>,
    pub ncryptsec: Option<String>,
    pub noise_static_secret_hex: String,
    pub mesh_sign_secret_hex: String,
    pub endpoints: EndpointConfig,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub remote_nostr_pubkey: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub bunker_uri: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub nip46_client_secret_hex: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub mls_storage_b64: Option<String>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub mls_groups: Vec<PortableMlsGroupEntry>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub peers: Vec<PortablePeerEntry>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub conversations: Vec<PortableConversationEntry>,
    #[serde(default, skip_serializing_if = "std::collections::BTreeMap::is_empty")]
    pub settings: std::collections::BTreeMap<String, String>,
}

impl Drop for PortableAccountBackup {
    fn drop(&mut self) {
        if let Some(ref mut nc) = self.ncryptsec {
            nc.zeroize();
        }
        self.noise_static_secret_hex.zeroize();
        self.mesh_sign_secret_hex.zeroize();
        if let Some(ref mut b) = self.bunker_uri {
            b.zeroize();
        }
        if let Some(ref mut c) = self.nip46_client_secret_hex {
            c.zeroize();
        }
        if let Some(ref mut mls) = self.mls_storage_b64 {
            mls.zeroize();
        }
    }
}

pub type CourierPayloadRecord = (String, Vec<u8>, Vec<u8>);

const PIN_WRAPPED_MAGIC: &[u8; 4] = b"PIN1";
pub const ATTACHMENT_CACHE_MAGIC: &[u8; 5] = b"RCAT1";
const VAULT_STATE_KEY: &str = "vault_state_v1";
const VAULT_STATE_PLAIN_LEN: usize = 80;

fn encode_vault_state_slot(
    decoy_account_id: Option<&str>,
) -> Zeroizing<[u8; VAULT_STATE_PLAIN_LEN]> {
    // Constant 80-byte padded payload so normal and duress-decoy vaults have
    // identical key name, row count, and ciphertext length (Round-3 #7).
    let mut slot = Zeroizing::new(random_bytes::<VAULT_STATE_PLAIN_LEN>());
    if let Some(id) = decoy_account_id {
        let bytes = id.as_bytes();
        if !bytes.is_empty() && bytes.len() <= 64 {
            slot[0] = 1;
            slot[1] = bytes.len() as u8;
            slot[2..2 + bytes.len()].copy_from_slice(bytes);
            return slot;
        }
    }
    slot[0] = 0;
    slot[1] = 0;
    slot
}

fn decode_vault_state_slot(plain: &[u8]) -> Option<String> {
    if plain.len() != VAULT_STATE_PLAIN_LEN || plain[0] != 1 {
        return None;
    }
    let len = plain[1] as usize;
    if len == 0 || len > 64 {
        return None;
    }
    String::from_utf8(plain[2..2 + len].to_vec())
        .ok()
        .filter(|s| !s.is_empty())
}

pub struct ClientStore {
    conn: Mutex<Connection>,
    vault_master_key: Mutex<Zeroizing<[u8; 32]>>,
    vault_kek: Mutex<Option<Zeroizing<[u8; 32]>>>,
    data_dir: PathBuf,
    locked_accounts: Mutex<HashSet<String>>,
    /// Per-account two-factor PIN wrap keys held strictly in RAM while unlocked
    /// and zeroized immediately on `lock_account()` / drop (Alert #1).
    unlocked_pin_keys: Mutex<HashMap<String, Zeroizing<[u8; 32]>>>,
    /// When a Duress `"decoy"` PIN is entered, hides all real accounts from
    /// `list_accounts()` so only the decoy account is visible (Alert #5).
    decoy_visible_account_id: Mutex<Option<String>>,
    in_memory_only: AtomicBool,
}

impl ClientStore {
    pub fn open_in_dir(data_dir: &Path) -> Result<Self, EngineError> {
        let env_kek = std::env::var("RELAYCHAT_VAULT_KEK_HEX")
            .ok()
            .and_then(|s| hex::decode(s.trim()).ok())
            .and_then(|v| {
                if v.len() == 32 {
                    let mut arr = Zeroizing::new([0u8; 32]);
                    arr.copy_from_slice(&v);
                    Some(arr)
                } else {
                    None
                }
            });
        Self::open_in_dir_with_kek_policy(data_dir, env_kek.as_deref().copied(), false)
    }

    /// Opens the encrypted SQLite vault with optional 32-byte hardware Keystore/Keyring KEK
    /// wrapping `vault.key` at rest (`KEK1 || ChaCha20-Poly1305(master)`). Legacy raw 32-byte
    /// `vault.key` files are transparently migrated in-place when a KEK is supplied.
    pub fn open_in_dir_with_kek(
        data_dir: &Path,
        vault_kek: Option<[u8; 32]>,
    ) -> Result<Self, EngineError> {
        Self::open_in_dir_with_kek_policy(data_dir, vault_kek, false)
    }

    /// Fail-closed mobile vault opener (Alert #10): when `require_kek` is `true`
    /// (enforced on Android and iOS), refuses to open or create an unwrapped `vault.key`
    /// if the OS hardware Keystore/Keychain KEK is unavailable.
    pub fn open_in_dir_with_kek_policy(
        data_dir: &Path,
        vault_kek: Option<[u8; 32]>,
        require_kek: bool,
    ) -> Result<Self, EngineError> {
        if require_kek && vault_kek.is_none() {
            return Err(EngineError::CryptoFailure);
        }
        const KEK_MAGIC: &[u8; 4] = b"KEK1";
        let kek_z = vault_kek.map(Zeroizing::new);
        fs::create_dir_all(data_dir).map_err(|_| EngineError::InvalidRequest)?;
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            let _ = fs::set_permissions(data_dir, fs::Permissions::from_mode(0o700));
        }
        let key_path = data_dir.join("vault.key");
        let write_vault_key = |master: &[u8; 32]| -> Result<(), EngineError> {
            let disk_bytes: Zeroizing<Vec<u8>> = if let Some(ref kek) = kek_z {
                let enc = encrypt_field(kek, "vault", "master", "v1", master)?;
                let mut out = Vec::with_capacity(4 + enc.len());
                out.extend_from_slice(KEK_MAGIC);
                out.extend_from_slice(&enc);
                Zeroizing::new(out)
            } else {
                Zeroizing::new(master.to_vec())
            };
            let tmp_path = data_dir.join(format!(".vault.key.tmp.{}", Uuid::new_v4()));
            #[cfg(unix)]
            {
                use std::io::Write;
                use std::os::unix::fs::OpenOptionsExt;
                let mut f = fs::OpenOptions::new()
                    .write(true)
                    .create_new(true)
                    .mode(0o600)
                    .open(&tmp_path)
                    .map_err(|_| EngineError::CryptoFailure)?;
                f.write_all(&disk_bytes)
                    .map_err(|_| EngineError::CryptoFailure)?;
                f.sync_all().map_err(|_| EngineError::CryptoFailure)?;
            }
            #[cfg(not(unix))]
            {
                fs::write(&tmp_path, &*disk_bytes).map_err(|_| EngineError::CryptoFailure)?;
            }
            fs::rename(&tmp_path, &key_path).map_err(|_| {
                let _ = fs::remove_file(&tmp_path);
                EngineError::CryptoFailure
            })?;
            Ok(())
        };

        let master = if key_path.exists() {
            let bytes =
                Zeroizing::new(fs::read(&key_path).map_err(|_| EngineError::CryptoFailure)?);
            #[cfg(unix)]
            {
                use std::os::unix::fs::PermissionsExt;
                let _ = fs::set_permissions(&key_path, fs::Permissions::from_mode(0o600));
            }
            if bytes.len() > 4 && &bytes[0..4] == KEK_MAGIC {
                let kek = kek_z.as_ref().ok_or(EngineError::CryptoFailure)?;
                let plain =
                    Zeroizing::new(decrypt_field(kek, "vault", "master", "v1", &bytes[4..])?);
                if plain.len() != 32 {
                    return Err(EngineError::CryptoFailure);
                }
                let mut k = Zeroizing::new([0u8; 32]);
                k.copy_from_slice(&plain);
                k
            } else if bytes.len() == 32 {
                if require_kek {
                    // Fail closed on mobile: never accept an unwrapped raw `vault.key`.
                    return Err(EngineError::CryptoFailure);
                }
                let mut k = Zeroizing::new([0u8; 32]);
                k.copy_from_slice(&bytes);
                if kek_z.is_some() {
                    write_vault_key(&k)?;
                }
                k
            } else {
                return Err(EngineError::CryptoFailure);
            }
        } else {
            let k = Zeroizing::new(random_bytes::<32>());
            write_vault_key(&k)?;
            k
        };
        let db_path = data_dir.join("relaychat_client.sqlite3");
        let conn = Connection::open(&db_path).map_err(|_| EngineError::InvalidRequest)?;
        let store = Self::init_connection(conn, master, kek_z, data_dir.to_path_buf(), false)?;
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            for suffix in ["", "-wal", "-shm"] {
                let p = data_dir.join(format!("relaychat_client.sqlite3{suffix}"));
                if p.exists() {
                    let _ = fs::set_permissions(&p, fs::Permissions::from_mode(0o600));
                }
            }
        }
        Ok(store)
    }

    pub fn open_in_memory(cache_dir: PathBuf) -> Result<Self, EngineError> {
        let _ = fs::create_dir_all(&cache_dir);
        let conn = Connection::open_in_memory().map_err(|_| EngineError::InvalidRequest)?;
        let master = Zeroizing::new(random_bytes::<32>());
        Self::init_connection(conn, master, None, cache_dir, true)
    }

    fn init_connection(
        conn: Connection,
        vault_master_key: Zeroizing<[u8; 32]>,
        vault_kek: Option<Zeroizing<[u8; 32]>>,
        data_dir: PathBuf,
        in_memory_only: bool,
    ) -> Result<Self, EngineError> {
        // Mobile-optimal WAL PRAGMAs:
        // - synchronous = NORMAL is crash-safe in WAL mode and eliminates 2x fdatasync()
        //   NAND flash writes per transaction.
        // - journal_size_limit caps -wal growth at 4 MiB; cache_size bounds RAM to 4 MiB.
        // - mmap_size = 0 avoids inflating Android/iOS PSS with memory-mapped DB pages.
        conn.execute_batch(
            "PRAGMA foreign_keys = ON;
             PRAGMA journal_mode = WAL;
             PRAGMA synchronous = NORMAL;
             PRAGMA wal_autocheckpoint = 500;
             PRAGMA journal_size_limit = 4194304;
             PRAGMA cache_size = -4096;
             PRAGMA mmap_size = 0;
             PRAGMA busy_timeout = 5000;
             PRAGMA secure_delete = ON;
             PRAGMA temp_store = MEMORY;
             PRAGMA trusted_schema = OFF;",
        )
        .map_err(|_| EngineError::CryptoFailure)?;
        let initialized: bool = conn
            .query_row(
                "SELECT EXISTS(SELECT 1 FROM sqlite_master WHERE type='table' AND name='schema_migrations')",
                [],
                |row| row.get(0),
            )
            .map_err(|_| EngineError::CryptoFailure)?;
        if !initialized {
            conn.execute_batch(CLIENT_SQL)
                .map_err(|_| EngineError::CryptoFailure)?;
        }
        conn.execute_batch(ENGINE_INTERNAL_SQL)
            .map_err(|_| EngineError::CryptoFailure)?;
        let _ = conn.execute(
            "INSERT OR IGNORE INTO schema_migrations(version, applied_at_ms) VALUES (1, ?1), (2, ?1)",
            params![now_ms() as i64],
        );
        // Crash recovery: transition any orphaned in-flight 'sending' outbox & message states
        // back to 'uncertain' on cold boot so outbox retry loops can safely re-attempt them.
        let _ = conn.execute(
            "UPDATE outbox SET state = 'uncertain' WHERE state = 'sending'",
            [],
        );
        let _ = conn.execute(
            "UPDATE messages SET delivery_state = 'uncertain' WHERE delivery_state = 'sending'",
            [],
        );
        // Any account with a configured PIN OR PIN1-wrapped secret bundle starts locked on cold boot
        // (so deleting `engine_account_locks` in SQLite can never auto-unlock a PIN-wrapped vault, Alert #1).
        let mut initial_locked = HashSet::new();
        if let Ok(mut stmt) = conn.prepare("SELECT account_id FROM engine_account_locks")
            && let Ok(rows) = stmt.query_map([], |r| r.get::<_, String>(0))
        {
            for id in rows.flatten() {
                initial_locked.insert(id);
            }
        }
        if let Ok(mut stmt) = conn.prepare(
            "SELECT account_id FROM engine_account_secrets WHERE substr(secret_bundle_cipher, 1, 4) = X'50494E31'",
        ) && let Ok(rows) = stmt.query_map([], |r| r.get::<_, String>(0))
        {
            for id in rows.flatten() {
                initial_locked.insert(id);
            }
        }
        // Restore or initialize constant-size neutral `vault_state_v1` row so normal and
        // duress-decoy vaults have identical schema, key name, row count, and ciphertext size (Round-3 #7).
        let persisted_decoy: Option<String> =
            derive_subkey(&vault_master_key, b"vault-metadata-v1")
                .ok()
                .and_then(|mk| {
                    let existing: Option<Vec<u8>> = conn
                        .query_row(
                            "SELECT value_cipher FROM engine_vault_meta WHERE key = ?1",
                            params![VAULT_STATE_KEY],
                            |r| r.get(0),
                        )
                        .optional()
                        .ok()?;
                    match existing {
                        Some(blob) => {
                            let plain = decrypt_field(
                                &mk,
                                "vault",
                                "engine_vault_meta",
                                VAULT_STATE_KEY,
                                &blob,
                            )
                            .ok()?;
                            decode_vault_state_slot(&plain)
                        }
                        None => {
                            let slot = encode_vault_state_slot(None);
                            if let Ok(cipher) = encrypt_field(
                                &mk,
                                "vault",
                                "engine_vault_meta",
                                VAULT_STATE_KEY,
                                slot.as_ref(),
                            ) {
                                let _ = conn.execute(
                                    "INSERT OR REPLACE INTO engine_vault_meta(key, value_cipher) VALUES (?1, ?2)",
                                    params![VAULT_STATE_KEY, cipher],
                                );
                            }
                            None
                        }
                    }
                });
        Ok(Self {
            conn: Mutex::new(conn),
            vault_master_key: Mutex::new(vault_master_key),
            vault_kek: Mutex::new(vault_kek),
            data_dir,
            locked_accounts: Mutex::new(initial_locked),
            unlocked_pin_keys: Mutex::new(HashMap::new()),
            decoy_visible_account_id: Mutex::new(persisted_decoy),
            in_memory_only: AtomicBool::new(in_memory_only),
        })
    }

    pub fn data_dir(&self) -> &Path {
        &self.data_dir
    }

    fn vault_subkey(&self) -> Result<Zeroizing<[u8; 32]>, EngineError> {
        let mk = self
            .vault_master_key
            .lock()
            .map_err(|_| EngineError::SessionClosed)?;
        derive_subkey(&mk, b"vault-account-secrets-v1")
    }

    fn metadata_subkey(&self) -> Result<Zeroizing<[u8; 32]>, EngineError> {
        let mk = self
            .vault_master_key
            .lock()
            .map_err(|_| EngineError::SessionClosed)?;
        derive_subkey(&mk, b"vault-metadata-v1")
    }

    /// Cryptographically shreds any unrecoverable pre-wipe SQLite/WAL flash pages by
    /// generating a fresh 32-byte `vault_master_key` and rewriting `vault.key` (Alert #5).
    /// Only safe when zero surviving real accounts remain encrypted under the old master key.
    pub fn rotate_vault_master_key_for_wipe(&self) -> Result<(), EngineError> {
        if self.in_memory_only.load(Ordering::SeqCst) {
            let mut mk = self
                .vault_master_key
                .lock()
                .map_err(|_| EngineError::SessionClosed)?;
            *mk = Zeroizing::new(random_bytes::<32>());
            return Ok(());
        }
        const KEK_MAGIC: &[u8; 4] = b"KEK1";
        let fresh = Zeroizing::new(random_bytes::<32>());
        let kek_opt = self
            .vault_kek
            .lock()
            .map_err(|_| EngineError::SessionClosed)?
            .clone();
        let disk_bytes: Zeroizing<Vec<u8>> = if let Some(ref kek) = kek_opt {
            let enc = encrypt_field(kek, "vault", "master", "v1", fresh.as_ref())?;
            let mut out = Vec::with_capacity(4 + enc.len());
            out.extend_from_slice(KEK_MAGIC);
            out.extend_from_slice(&enc);
            Zeroizing::new(out)
        } else {
            Zeroizing::new(fresh.to_vec())
        };
        let key_path = self.data_dir.join("vault.key");
        let tmp_path = self
            .data_dir
            .join(format!(".vault.key.rot.{}", Uuid::new_v4()));
        #[cfg(unix)]
        {
            use std::io::Write;
            use std::os::unix::fs::OpenOptionsExt;
            let mut f = fs::OpenOptions::new()
                .write(true)
                .create_new(true)
                .mode(0o600)
                .open(&tmp_path)
                .map_err(|_| EngineError::CryptoFailure)?;
            f.write_all(&disk_bytes)
                .map_err(|_| EngineError::CryptoFailure)?;
            f.sync_all().map_err(|_| EngineError::CryptoFailure)?;
        }
        #[cfg(not(unix))]
        {
            fs::write(&tmp_path, &*disk_bytes).map_err(|_| EngineError::CryptoFailure)?;
        }
        fs::rename(&tmp_path, &key_path).map_err(|_| {
            let _ = fs::remove_file(&tmp_path);
            EngineError::CryptoFailure
        })?;
        let mut mk = self
            .vault_master_key
            .lock()
            .map_err(|_| EngineError::SessionClosed)?;
        *mk = fresh;
        drop(mk);
        if let Ok(mut decoy) = self.decoy_visible_account_id.lock() {
            *decoy = None;
        }
        // Rewrite neutral constant-size `vault_state_v1` under the rotated master key (Round-3 #7).
        if let Ok(meta_key) = self.metadata_subkey() {
            let slot = encode_vault_state_slot(None);
            if let Ok(cipher) = encrypt_field(
                &meta_key,
                "vault",
                "engine_vault_meta",
                VAULT_STATE_KEY,
                slot.as_ref(),
            ) && let Ok(conn) = self.conn.lock()
            {
                let _ = conn.execute("DELETE FROM engine_vault_meta", []);
                let _ = conn.execute(
                    "INSERT OR REPLACE INTO engine_vault_meta(key, value_cipher) VALUES (?1, ?2)",
                    params![VAULT_STATE_KEY, cipher],
                );
            }
        }
        Ok(())
    }

    /// Persists the duress `"decoy"` visibility filter inside the constant-size neutral
    /// `vault_state_v1` slot so normal and decoy vaults are forensically indistinguishable (Round-3 #7).
    pub fn set_decoy_visible_account(&self, decoy_account_id: Option<String>) {
        if let Ok(mut guard) = self.decoy_visible_account_id.lock() {
            *guard = decoy_account_id.clone();
        }
        if let Ok(mk) = self.metadata_subkey() {
            let slot = encode_vault_state_slot(decoy_account_id.as_deref());
            if let Ok(cipher) = encrypt_field(
                &mk,
                "vault",
                "engine_vault_meta",
                VAULT_STATE_KEY,
                slot.as_ref(),
            ) && let Ok(conn) = self.conn.lock()
            {
                let _ = conn.execute(
                    "INSERT OR REPLACE INTO engine_vault_meta(key, value_cipher) VALUES (?1, ?2)",
                    params![VAULT_STATE_KEY, cipher],
                );
            }
        }
    }

    fn build_duress_slot_cipher(
        &self,
        account_id: &str,
        duress: Option<(&[u8; 16], &[u8; 32], &str)>,
    ) -> Result<Vec<u8>, EngineError> {
        let mk = self.metadata_subkey()?;
        // Constant 50-byte plaintext slot whether duress is enabled or disabled
        // so forensic inspection of SQLite cannot tell if a Duress PIN exists (Alert #5).
        let mut slot = Zeroizing::new(random_bytes::<50>());
        if let Some((salt, verifier, action)) = duress {
            slot[0] = 1;
            slot[1] = if action == "decoy" { 2 } else { 1 };
            slot[2..18].copy_from_slice(salt);
            slot[18..50].copy_from_slice(verifier);
        } else {
            slot[0] = 0;
        }
        encrypt_field(&mk, account_id, "duress_slot", account_id, slot.as_ref())
    }

    fn read_duress_slot(&self, account_id: &str) -> Option<([u8; 16], [u8; 32], String)> {
        let blob: Vec<u8> = {
            let conn = self.conn.lock().ok()?;
            conn.query_row(
                "SELECT duress_slot_cipher FROM engine_account_locks WHERE account_id = ?1",
                params![account_id],
                |r| r.get::<_, Option<Vec<u8>>>(0),
            )
            .optional()
            .ok()?
            .flatten()?
        };
        let mk = self.metadata_subkey().ok()?;
        let plain =
            Zeroizing::new(decrypt_field(&mk, account_id, "duress_slot", account_id, &blob).ok()?);
        if plain.len() != 50 || plain[0] != 1 {
            return None;
        }
        let action = if plain[1] == 2 {
            "decoy".to_owned()
        } else {
            "wipe".to_owned()
        };
        let mut salt = [0u8; 16];
        salt.copy_from_slice(&plain[2..18]);
        let mut verifier = [0u8; 32];
        verifier.copy_from_slice(&plain[18..50]);
        Some((salt, verifier, action))
    }

    fn encrypt_endpoint_text(
        &self,
        account_id: &str,
        field_name: &str,
        plain: &str,
    ) -> Result<String, EngineError> {
        let key = self.metadata_subkey()?;
        let blob = encrypt_field(
            &key,
            account_id,
            "engine_endpoints",
            field_name,
            plain.as_bytes(),
        )?;
        Ok(format!(
            "ENC1:{}",
            base64::engine::general_purpose::STANDARD.encode(blob)
        ))
    }

    fn decrypt_endpoint_text(
        &self,
        account_id: &str,
        field_name: &str,
        stored: &str,
    ) -> Result<String, EngineError> {
        let b64 = stored
            .strip_prefix("ENC1:")
            .ok_or(EngineError::CryptoFailure)?;
        let key = self.metadata_subkey()?;
        let blob = base64::engine::general_purpose::STANDARD
            .decode(b64)
            .map_err(|_| EngineError::CryptoFailure)?;
        let plain = decrypt_field(&key, account_id, "engine_endpoints", field_name, &blob)?;
        String::from_utf8(plain).map_err(|_| EngineError::CryptoFailure)
    }

    pub fn mesh_fingerprint_for(noise_secret: &[u8; 32]) -> String {
        let secret = x25519_dalek::StaticSecret::from(*noise_secret);
        let public = x25519_dalek::PublicKey::from(&secret);
        sha256_hex(public.as_bytes())
    }

    pub fn is_account_locked(&self, account_id: &str) -> bool {
        self.locked_accounts
            .lock()
            .map(|set| set.contains(account_id))
            .unwrap_or(true)
    }

    pub fn ensure_unlocked(&self, account_id: &str) -> Result<(), EngineError> {
        if self.is_account_locked(account_id) {
            return Err(EngineError::AccountLocked);
        }
        Ok(())
    }

    pub fn has_account_pin(&self, account_id: &str) -> bool {
        let Ok(conn) = self.conn.lock() else {
            return false;
        };
        let has_lock_row = conn
            .query_row(
                "SELECT EXISTS(SELECT 1 FROM engine_account_locks WHERE account_id = ?1)",
                params![account_id],
                |r| r.get::<_, bool>(0),
            )
            .unwrap_or(false);
        if has_lock_row {
            return true;
        }
        conn.query_row(
            "SELECT EXISTS(SELECT 1 FROM engine_account_secrets WHERE account_id = ?1 AND substr(secret_bundle_cipher, 1, 4) = X'50494E31')",
            params![account_id],
            |r| r.get::<_, bool>(0),
        )
        .unwrap_or(false)
    }

    fn decrypt_secret_bundle(
        &self,
        account_id: &str,
        blob: &[u8],
        explicit_pin_key: Option<&[u8; 32]>,
    ) -> Result<AccountSecrets, EngineError> {
        let plain = if blob.len() > 20 && &blob[0..4] == PIN_WRAPPED_MAGIC {
            let k_owned: Zeroizing<[u8; 32]> = if let Some(k) = explicit_pin_key {
                Zeroizing::new(*k)
            } else {
                let guard = self
                    .unlocked_pin_keys
                    .lock()
                    .map_err(|_| EngineError::SessionClosed)?;
                guard
                    .get(account_id)
                    .cloned()
                    .ok_or(EngineError::AccountLocked)?
            };
            Zeroizing::new(decrypt_field(
                &k_owned,
                account_id,
                "engine_account_secrets_pin1",
                account_id,
                &blob[20..],
            )?)
        } else {
            let vk = self.vault_subkey()?;
            Zeroizing::new(decrypt_field(
                &vk,
                account_id,
                "engine_account_secrets",
                account_id,
                blob,
            )?)
        };
        serde_json::from_slice(&plain).map_err(|_| EngineError::CryptoFailure)
    }

    fn wrap_secrets_with_pin(
        &self,
        account_id: &str,
        secrets: &AccountSecrets,
        pin: &str,
    ) -> Result<(Vec<u8>, Zeroizing<[u8; 32]>), EngineError> {
        let vk = self.vault_subkey()?;
        let wrap_salt = random_bytes::<16>();
        let wrap_key = derive_pin_wrap_key(&vk, pin, &wrap_salt)?;
        let secrets_json =
            Zeroizing::new(serde_json::to_vec(secrets).map_err(|_| EngineError::CryptoFailure)?);
        let cipher = encrypt_field(
            &wrap_key,
            account_id,
            "engine_account_secrets_pin1",
            account_id,
            &secrets_json,
        )?;
        let mut blob = Vec::with_capacity(4 + 16 + cipher.len());
        blob.extend_from_slice(PIN_WRAPPED_MAGIC);
        blob.extend_from_slice(&wrap_salt);
        blob.extend_from_slice(&cipher);
        Ok((blob, wrap_key))
    }

    pub fn load_account_secrets(&self, account_id: &str) -> Result<AccountSecrets, EngineError> {
        if self.is_account_locked(account_id) {
            return Err(EngineError::AccountLocked);
        }
        let blob: Vec<u8> = {
            let conn = self.conn.lock().map_err(|_| EngineError::SessionClosed)?;
            conn.query_row(
                "SELECT secret_bundle_cipher FROM engine_account_secrets WHERE account_id = ?1",
                params![account_id],
                |row| row.get(0),
            )
            .optional()
            .map_err(|_| EngineError::CryptoFailure)?
            .ok_or(EngineError::SessionClosed)?
        };
        self.decrypt_secret_bundle(account_id, &blob, None)
    }

    #[allow(clippy::too_many_arguments)]
    fn insert_account_internal(
        &self,
        kind: &str,
        nostr_keys: Option<Keys>,
        remote_nostr_pubkey_hex: Option<String>,
        bunker_uri: Option<String>,
        nip46_client_secret_hex: Option<String>,
        display_name: Option<&str>,
        noise_secret: Option<[u8; 32]>,
        mesh_sign_secret: Option<[u8; 32]>,
        endpoints: EndpointConfig,
    ) -> Result<AccountView, EngineError> {
        let clean_endpoints = sanitize_endpoint_config(&endpoints)?;
        let account_id = Uuid::new_v4().to_string();
        let projection_key = Zeroizing::new(random_bytes::<32>());
        let noise_static = Zeroizing::new(noise_secret.unwrap_or_else(random_bytes::<32>));
        let mesh_sign = Zeroizing::new(mesh_sign_secret.unwrap_or_else(random_bytes::<32>));
        let (device_secret, device_pub_b64) = generate_ed25519_device_keypair();
        let device_id = Uuid::new_v4().to_string();
        let nostr_pub_hex = nostr_keys
            .as_ref()
            .map(|k| k.public_key().to_hex())
            .or(remote_nostr_pubkey_hex);
        let npub = nostr_pub_hex
            .as_deref()
            .and_then(|h| PublicKey::from_hex(h).ok())
            .and_then(|p| p.to_bech32().ok());
        let signer_mode = if bunker_uri.is_some() {
            Some("nip46_bunker".to_owned())
        } else if nostr_keys.is_some() {
            Some("local_keys".to_owned())
        } else {
            None
        };
        let secrets = AccountSecrets {
            nostr_secret_hex: nostr_keys.as_ref().map(|k| k.secret_key().to_secret_hex()),
            projection_key_hex: hex::encode(projection_key.as_ref()),
            noise_static_secret_hex: hex::encode(noise_static.as_ref()),
            mesh_sign_secret_hex: hex::encode(mesh_sign.as_ref()),
            device_ed25519_secret_hex: hex::encode(device_secret.as_ref()),
            device_id: device_id.clone(),
            bunker_uri,
            nip46_client_secret_hex,
        };
        let vk = self.vault_subkey()?;
        let secrets_json =
            Zeroizing::new(serde_json::to_vec(&secrets).map_err(|_| EngineError::CryptoFailure)?);
        let secret_cipher = encrypt_field(
            &vk,
            &account_id,
            "engine_account_secrets",
            &account_id,
            &secrets_json,
        )?;
        let clean_name: Option<String> = display_name
            .map(|raw| {
                raw.trim()
                    .chars()
                    .filter(|c| !c.is_control())
                    .take(128)
                    .collect::<String>()
            })
            .filter(|s| !s.is_empty());
        let display_cipher = match &clean_name {
            Some(name) => Some(encrypt_field(
                &projection_key,
                &account_id,
                "accounts",
                &account_id,
                name.as_bytes(),
            )?),
            None => None,
        };
        let key_ref = format!("vault:account:{account_id}");
        let device_key_ref = format!("vault:device:{device_id}");
        let created_at_ms = now_ms();
        let conn = self.conn.lock().map_err(|_| EngineError::SessionClosed)?;
        let tx = conn
            .unchecked_transaction()
            .map_err(|_| EngineError::CryptoFailure)?;
        tx.execute(
            "INSERT INTO accounts(account_id, kind, nostr_public_key, display_name_cipher, key_ref, session_generation, created_at_ms)
             VALUES (?1, ?2, ?3, ?4, ?5, 1, ?6)",
            params![account_id, kind, nostr_pub_hex, display_cipher, key_ref, created_at_ms as i64],
        )
        .map_err(|_| EngineError::IdempotencyConflict)?;
        let mesh_fp = Self::mesh_fingerprint_for(&noise_static);
        tx.execute(
            "INSERT INTO engine_account_secrets(account_id, secret_bundle_cipher) VALUES (?1, ?2)",
            params![account_id, secret_cipher],
        )
        .map_err(|_| EngineError::CryptoFailure)?;
        tx.execute(
            "INSERT OR REPLACE INTO engine_account_meta(account_id, mesh_fingerprint, signer_mode)
             VALUES (?1, ?2, ?3)",
            params![account_id, mesh_fp, signer_mode],
        )
        .map_err(|_| EngineError::CryptoFailure)?;
        tx.execute(
            "INSERT INTO devices(account_id, device_id, mdk_device_ref, public_key, key_ref, verified)
             VALUES (?1, ?2, ?3, ?4, ?5, 1)",
            params![
                account_id,
                device_id,
                format!("openmls:{device_id}"),
                device_pub_b64.as_bytes(),
                device_key_ref
            ],
        )
        .map_err(|_| EngineError::CryptoFailure)?;
        let relays_enc = self.encrypt_endpoint_text(
            &account_id,
            "relays_json",
            &serde_json::to_string(&clean_endpoints.relays).unwrap_or_else(|_| "[]".into()),
        )?;
        let dm_relays_enc = self.encrypt_endpoint_text(
            &account_id,
            "dm_relays_json",
            &serde_json::to_string(&clean_endpoints.dm_relays).unwrap_or_else(|_| "[]".into()),
        )?;
        let blossom_enc =
            self.encrypt_endpoint_text(&account_id, "blossom_url", &clean_endpoints.blossom_url)?;
        let service_enc =
            self.encrypt_endpoint_text(&account_id, "service_url", &clean_endpoints.service_url)?;
        let call_enc =
            self.encrypt_endpoint_text(&account_id, "call_url", &clean_endpoints.call_url)?;
        tx.execute(
            "INSERT INTO engine_endpoints(account_id, relays_json, dm_relays_json, blossom_url, service_url, call_url)
             VALUES (?1, ?2, ?3, ?4, ?5, ?6)",
            params![
                account_id,
                relays_enc,
                dm_relays_enc,
                blossom_enc,
                service_enc,
                call_enc,
            ],
        )
        .map_err(|_| EngineError::CryptoFailure)?;
        tx.commit().map_err(|_| EngineError::CryptoFailure)?;
        Ok(AccountView {
            account_id,
            kind: kind.to_owned(),
            session_generation: 1,
            nostr_public_key: nostr_pub_hex,
            npub,
            display_name: clean_name,
            mesh_fingerprint: Self::mesh_fingerprint_for(&noise_static),
            locked: false,
            has_pin: false,
            nip05: None,
            signer_mode,
        })
    }

    pub fn create_nostr_account(
        &self,
        display_name: Option<&str>,
        endpoints: EndpointConfig,
    ) -> Result<AccountView, EngineError> {
        self.insert_account_internal(
            "nostr",
            Some(Keys::generate()),
            None,
            None,
            None,
            display_name,
            None,
            None,
            endpoints,
        )
    }

    pub fn import_nostr_account(
        &self,
        secret_input: &str,
        password: Option<&str>,
        display_name: Option<&str>,
        endpoints: EndpointConfig,
    ) -> Result<AccountView, EngineError> {
        let keys = parse_nostr_secret(secret_input, password)?;
        self.insert_account_internal(
            "nostr",
            Some(keys),
            None,
            None,
            None,
            display_name,
            None,
            None,
            endpoints,
        )
    }

    pub fn import_nip46_bunker_account(
        &self,
        remote_pubkey_hex: &str,
        bunker_uri: &str,
        client_secret_hex: &str,
        display_name: Option<&str>,
        endpoints: EndpointConfig,
    ) -> Result<AccountView, EngineError> {
        let pk = PublicKey::from_hex(remote_pubkey_hex.trim())
            .map_err(|_| EngineError::InvalidRequest)?;
        let _ = crate::nostr_ext::parse_bunker_uri(bunker_uri.trim())?;
        let csec = SecretKey::from_hex(client_secret_hex.trim())
            .map_err(|_| EngineError::InvalidRequest)?;
        self.insert_account_internal(
            "nostr",
            None,
            Some(pk.to_hex()),
            Some(bunker_uri.trim().to_owned()),
            Some(csec.to_secret_hex()),
            display_name,
            None,
            None,
            endpoints,
        )
    }

    pub fn create_local_account(
        &self,
        display_name: Option<&str>,
    ) -> Result<AccountView, EngineError> {
        self.insert_account_internal(
            "local",
            None,
            None,
            None,
            None,
            display_name,
            None,
            None,
            EndpointConfig::default(),
        )
    }

    /// Configures or rotates the Vault PIN for `account_id`, cryptographically re-wrapping
    /// `engine_account_secrets.secret_bundle_cipher` with `PIN1 || wrap_salt || AEAD(HKDF(vk || Argon2id(pin)))`
    /// so locked secrets cannot be decrypted without the PIN (Alert #1).
    /// When a PIN is already configured, `current_pin` MUST match the existing PIN (Alert #9).
    pub fn set_account_pin(&self, account_id: &str, pin: &str) -> Result<(), EngineError> {
        self.set_account_pin_with_current(account_id, pin, None)
    }

    pub fn set_account_pin_with_current(
        &self,
        account_id: &str,
        pin: &str,
        current_pin: Option<&str>,
    ) -> Result<(), EngineError> {
        if self.has_account_pin(account_id) {
            self.verify_account_pin(account_id, current_pin)?;
        }
        let secrets = self.load_account_secrets(account_id)?;
        if self.check_duress_pin(account_id, pin).is_some() {
            return Err(EngineError::InvalidRequest);
        }
        let existing_duress = self.read_duress_slot(account_id);
        let duress_cipher = match existing_duress {
            Some((ref ds, ref dv, ref act)) => {
                self.build_duress_slot_cipher(account_id, Some((ds, dv, act.as_str())))?
            }
            None => self.build_duress_slot_cipher(account_id, None)?,
        };
        let salt = random_bytes::<16>();
        let verifier = hash_pin_argon2id(pin, &salt)?;
        let (wrapped_blob, wrap_key) = self.wrap_secrets_with_pin(account_id, &secrets, pin)?;
        let noise_sk = secrets.noise_static_secret()?;
        let mesh_fp = Self::mesh_fingerprint_for(&noise_sk);
        let signer_mode = if secrets.bunker_uri.is_some() {
            Some("nip46_bunker")
        } else if secrets.nostr_secret_hex.is_some() {
            Some("local_keys")
        } else {
            None
        };
        {
            let conn = self.conn.lock().map_err(|_| EngineError::SessionClosed)?;
            let tx = conn
                .unchecked_transaction()
                .map_err(|_| EngineError::CryptoFailure)?;
            tx.execute(
                "UPDATE engine_account_secrets SET secret_bundle_cipher = ?1 WHERE account_id = ?2",
                params![wrapped_blob, account_id],
            )
            .map_err(|_| EngineError::CryptoFailure)?;
            tx.execute(
                "INSERT OR REPLACE INTO engine_account_meta(account_id, mesh_fingerprint, signer_mode)
                 VALUES (?1, ?2, ?3)",
                params![account_id, mesh_fp, signer_mode],
            )
            .map_err(|_| EngineError::CryptoFailure)?;
            tx.execute(
                "INSERT INTO engine_account_locks(account_id, salt, verifier, failed_attempts, locked_until_ms, duress_slot_cipher)
                 VALUES (?1, ?2, ?3, 0, 0, ?4)
                 ON CONFLICT(account_id) DO UPDATE SET
                   salt = excluded.salt,
                   verifier = excluded.verifier,
                   failed_attempts = 0,
                   locked_until_ms = 0,
                   duress_slot_cipher = excluded.duress_slot_cipher",
                params![account_id, salt.as_slice(), verifier.as_slice(), duress_cipher],
            )
            .map_err(|_| EngineError::CryptoFailure)?;
            tx.commit().map_err(|_| EngineError::CryptoFailure)?;
        }
        self.unlocked_pin_keys
            .lock()
            .map_err(|_| EngineError::SessionClosed)?
            .insert(account_id.to_owned(), wrap_key);
        Ok(())
    }

    pub fn clear_account_pin(&self, account_id: &str, pin: &str) -> Result<(), EngineError> {
        self.verify_account_pin(account_id, Some(pin))?;
        let secrets = self.load_account_secrets(account_id)?;
        let vk = self.vault_subkey()?;
        let secrets_json =
            Zeroizing::new(serde_json::to_vec(&secrets).map_err(|_| EngineError::CryptoFailure)?);
        let unwrapped_cipher = encrypt_field(
            &vk,
            account_id,
            "engine_account_secrets",
            account_id,
            &secrets_json,
        )?;
        {
            let conn = self.conn.lock().map_err(|_| EngineError::SessionClosed)?;
            let tx = conn
                .unchecked_transaction()
                .map_err(|_| EngineError::CryptoFailure)?;
            tx.execute(
                "UPDATE engine_account_secrets SET secret_bundle_cipher = ?1 WHERE account_id = ?2",
                params![unwrapped_cipher, account_id],
            )
            .map_err(|_| EngineError::CryptoFailure)?;
            tx.execute(
                "DELETE FROM engine_account_locks WHERE account_id = ?1",
                params![account_id],
            )
            .map_err(|_| EngineError::CryptoFailure)?;
            tx.commit().map_err(|_| EngineError::CryptoFailure)?;
        }
        if let Ok(mut guard) = self.unlocked_pin_keys.lock() {
            guard.remove(account_id);
        }
        Ok(())
    }

    /// Configures an optional secondary Argon2id Duress PIN (`action`: `"wipe"` or `"decoy"`)
    /// inside an encrypted constant-size slot (`duress_slot_cipher`) with no telltale table (Alert #5).
    /// Requires the primary PIN to already be set and strictly rejects `duress_pin == primary_pin`.
    pub fn set_account_duress_pin(
        &self,
        account_id: &str,
        primary_pin: &str,
        duress_pin: &str,
        action: &str,
    ) -> Result<(), EngineError> {
        if !self.has_account_pin(account_id) || !matches!(action, "wipe" | "decoy") {
            return Err(EngineError::InvalidRequest);
        }
        if primary_pin.trim() == duress_pin.trim() {
            return Err(EngineError::InvalidRequest);
        }
        self.verify_account_pin(account_id, Some(primary_pin))?;
        let salt = random_bytes::<16>();
        let verifier = hash_pin_argon2id(duress_pin, &salt)?;
        let slot_cipher =
            self.build_duress_slot_cipher(account_id, Some((&salt, &verifier, action)))?;
        let conn = self.conn.lock().map_err(|_| EngineError::SessionClosed)?;
        conn.execute(
            "UPDATE engine_account_locks SET duress_slot_cipher = ?1 WHERE account_id = ?2",
            params![slot_cipher, account_id],
        )
        .map_err(|_| EngineError::CryptoFailure)?;
        Ok(())
    }

    pub fn clear_account_duress_pin(
        &self,
        account_id: &str,
        primary_pin: &str,
    ) -> Result<(), EngineError> {
        self.verify_account_pin(account_id, Some(primary_pin))?;
        let dummy_slot = self.build_duress_slot_cipher(account_id, None)?;
        let conn = self.conn.lock().map_err(|_| EngineError::SessionClosed)?;
        conn.execute(
            "UPDATE engine_account_locks SET duress_slot_cipher = ?1 WHERE account_id = ?2",
            params![dummy_slot, account_id],
        )
        .map_err(|_| EngineError::CryptoFailure)?;
        Ok(())
    }

    pub fn has_account_duress_pin(&self, account_id: &str) -> bool {
        self.read_duress_slot(account_id).is_some()
    }

    /// Checks whether `pin` matches the configured Duress PIN for `account_id`, returning
    /// `Some("wipe" | "decoy")` on constant-time match.
    pub fn check_duress_pin(&self, account_id: &str, pin: &str) -> Option<String> {
        let (salt, expected, action) = self.read_duress_slot(account_id)?;
        let computed = hash_pin_argon2id(pin, &salt).ok()?;
        if constant_time_eq_32(&computed, &expected) {
            Some(action)
        } else {
            None
        }
    }

    /// Verifies the account's primary PIN before allowing sensitive actions such as
    /// exporting device pairing keys or backups (Alerts #8 & #9).
    pub fn verify_pin_for_sensitive_action(
        &self,
        account_id: &str,
        pin: Option<&str>,
    ) -> Result<(), EngineError> {
        self.verify_account_pin(account_id, pin)
    }

    fn verify_account_pin(&self, account_id: &str, pin: Option<&str>) -> Result<(), EngineError> {
        let now = now_ms();
        let lock_row: Option<(Vec<u8>, Vec<u8>, i64, i64)> = {
            let conn = self.conn.lock().map_err(|_| EngineError::SessionClosed)?;
            conn.query_row(
                "SELECT salt, verifier, failed_attempts, locked_until_ms
                 FROM engine_account_locks WHERE account_id = ?1",
                params![account_id],
                |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?)),
            )
            .optional()
            .map_err(|_| EngineError::CryptoFailure)?
        };
        if let Some((salt_vec, verifier_vec, failed_attempts, locked_until_ms)) = lock_row {
            if locked_until_ms > 0 && (now as i64) < locked_until_ms {
                return Err(EngineError::ResourceLimit);
            }
            let provided = pin.ok_or(EngineError::AccountLocked)?;
            if salt_vec.len() != 16 || verifier_vec.len() != 32 {
                return Err(EngineError::CryptoFailure);
            }
            let mut salt = Zeroizing::new([0u8; 16]);
            salt.copy_from_slice(&salt_vec);
            let mut expected = Zeroizing::new([0u8; 32]);
            expected.copy_from_slice(&verifier_vec);
            let computed = hash_pin_argon2id(provided, &salt)?;
            if !constant_time_eq_32(&computed, &expected) {
                if let Ok(conn) = self.conn.lock() {
                    let _ = conn.execute(
                        "UPDATE engine_account_locks
                         SET failed_attempts = failed_attempts + 1
                         WHERE account_id = ?1",
                        params![account_id],
                    );
                    let actual_fails: i64 = conn
                        .query_row(
                            "SELECT failed_attempts FROM engine_account_locks WHERE account_id = ?1",
                            params![account_id],
                            |r| r.get(0),
                        )
                        .unwrap_or(failed_attempts.saturating_add(1));
                    let cooldown_ms: u64 = match actual_fails {
                        0..=4 => 0,
                        5 => 5_000,
                        6 => 15_000,
                        7 => 60_000,
                        _ => 300_000,
                    };
                    if cooldown_ms > 0 {
                        let next_until = now_ms().saturating_add(cooldown_ms) as i64;
                        let _ = conn.execute(
                            "UPDATE engine_account_locks
                             SET locked_until_ms = MAX(locked_until_ms, ?1)
                             WHERE account_id = ?2",
                            params![next_until, account_id],
                        );
                    }
                }
                return Err(EngineError::CryptoFailure);
            }
            if (failed_attempts > 0 || locked_until_ms > 0)
                && let Ok(conn) = self.conn.lock()
            {
                let _ = conn.execute(
                    "UPDATE engine_account_locks
                     SET failed_attempts = 0, locked_until_ms = 0
                     WHERE account_id = ?1",
                    params![account_id],
                );
            }
        }
        Ok(())
    }

    pub fn account_nostr_signer(
        &self,
        account_id: &str,
    ) -> Result<Option<crate::nostr_ext::AccountNostrSigner>, EngineError> {
        let acct = self.get_account(account_id)?;
        let secrets = self.load_account_secrets(account_id)?;
        if let Some(keys) = secrets.nostr_keys()? {
            return Ok(Some(crate::nostr_ext::AccountNostrSigner::Local(keys)));
        }
        if let (Some(pk_hex), Some(buri), Some(csec)) = (
            acct.nostr_public_key.as_deref(),
            secrets.bunker_uri.as_deref(),
            secrets.nip46_client_secret_hex.as_deref(),
        ) {
            let user_pubkey =
                PublicKey::from_hex(pk_hex).map_err(|_| EngineError::CryptoFailure)?;
            let client_keys =
                Keys::new(SecretKey::from_hex(csec).map_err(|_| EngineError::CryptoFailure)?);
            let bunker = crate::nostr_ext::parse_bunker_uri(buri)?;
            let proxy_addr = self
                .get_setting(account_id, "endpoint_proxy_url")
                .ok()
                .flatten()
                .and_then(|raw| crate::engine::parse_socks5_proxy_addr(&raw).ok().flatten());
            return Ok(Some(crate::nostr_ext::AccountNostrSigner::Nip46 {
                user_pubkey,
                client_keys,
                bunker,
                proxy_addr,
            }));
        }
        Ok(None)
    }

    pub fn lock_account(&self, account_id: &str) -> Result<AccountView, EngineError> {
        {
            let conn = self.conn.lock().map_err(|_| EngineError::SessionClosed)?;
            let changed = conn
                .execute(
                    "UPDATE accounts SET session_generation = session_generation + 1 WHERE account_id = ?1",
                    params![account_id],
                )
                .map_err(|_| EngineError::CryptoFailure)?;
            if changed == 0 {
                return Err(EngineError::SessionClosed);
            }
        }
        // Immediately drop and zeroize the unwrapped PIN wrap key from RAM (Alert #1).
        if let Ok(mut keys) = self.unlocked_pin_keys.lock() {
            keys.remove(account_id);
        }
        self.locked_accounts
            .lock()
            .map_err(|_| EngineError::SessionClosed)?
            .insert(account_id.to_owned());
        self.get_account(account_id)
    }

    pub fn unlock_account(
        &self,
        account_id: &str,
        pin: Option<&str>,
    ) -> Result<AccountView, EngineError> {
        self.verify_account_pin(account_id, pin)?;
        let blob: Vec<u8> = {
            let conn = self.conn.lock().map_err(|_| EngineError::SessionClosed)?;
            conn.query_row(
                "SELECT secret_bundle_cipher FROM engine_account_secrets WHERE account_id = ?1",
                params![account_id],
                |row| row.get(0),
            )
            .optional()
            .map_err(|_| EngineError::CryptoFailure)?
            .ok_or(EngineError::SessionClosed)?
        };
        if blob.len() > 20 && &blob[0..4] == PIN_WRAPPED_MAGIC {
            let provided = pin.ok_or(EngineError::AccountLocked)?;
            let vk = self.vault_subkey()?;
            let mut wrap_salt = [0u8; 16];
            wrap_salt.copy_from_slice(&blob[4..20]);
            let wrap_key = derive_pin_wrap_key(&vk, provided, &wrap_salt)?;
            // Cryptographically verify PIN unwraps `secret_bundle_cipher` even if
            // `engine_account_locks` was tampered with.
            let _ = self.decrypt_secret_bundle(account_id, &blob, Some(&wrap_key))?;
            self.unlocked_pin_keys
                .lock()
                .map_err(|_| EngineError::SessionClosed)?
                .insert(account_id.to_owned(), wrap_key);
        } else if self.has_account_pin(account_id) {
            // Fail closed: any pinned account must use PIN1 two-factor wrapping.
            return Err(EngineError::CryptoFailure);
        }
        self.locked_accounts
            .lock()
            .map_err(|_| EngineError::SessionClosed)?
            .remove(account_id);
        self.bump_session_generation(account_id)
    }

    pub fn update_account_display_name(
        &self,
        account_id: &str,
        display_name: &str,
    ) -> Result<AccountView, EngineError> {
        let secrets = self.load_account_secrets(account_id)?;
        let pk = secrets.projection_key()?;
        let clean: String = display_name
            .trim()
            .chars()
            .filter(|c| !c.is_control())
            .take(128)
            .collect();
        let cipher = if clean.is_empty() {
            None
        } else {
            Some(encrypt_field(
                &pk,
                account_id,
                "accounts",
                account_id,
                clean.as_bytes(),
            )?)
        };
        {
            let conn = self.conn.lock().map_err(|_| EngineError::SessionClosed)?;
            conn.execute(
                "UPDATE accounts SET display_name_cipher = ?1 WHERE account_id = ?2",
                params![cipher, account_id],
            )
            .map_err(|_| EngineError::CryptoFailure)?;
        }
        self.get_account(account_id)
    }

    pub fn list_accounts(&self) -> Result<Vec<AccountView>, EngineError> {
        let decoy_filter = self
            .decoy_visible_account_id
            .lock()
            .ok()
            .and_then(|g| g.clone());
        type AccountRow = (
            String,
            String,
            Option<String>,
            Option<Vec<u8>>,
            i64,
            Option<String>,
            Option<String>,
        );
        let rows: Vec<AccountRow> = {
            let conn = self.conn.lock().map_err(|_| EngineError::SessionClosed)?;
            let mut stmt = conn
                .prepare(
                    "SELECT a.account_id, a.kind, a.nostr_public_key, a.display_name_cipher, a.session_generation,
                            m.mesh_fingerprint, m.signer_mode
                     FROM accounts a
                     LEFT JOIN engine_account_meta m ON a.account_id = m.account_id
                     ORDER BY a.created_at_ms ASC, a.account_id ASC",
                )
                .map_err(|_| EngineError::CryptoFailure)?;
            let mapped = stmt
                .query_map([], |row| {
                    Ok((
                        row.get(0)?,
                        row.get(1)?,
                        row.get(2)?,
                        row.get(3)?,
                        row.get(4)?,
                        row.get(5)?,
                        row.get(6)?,
                    ))
                })
                .map_err(|_| EngineError::CryptoFailure)?;
            let mut out = Vec::new();
            for item in mapped {
                out.push(item.map_err(|_| EngineError::CryptoFailure)?);
            }
            out
        };
        let mut views = Vec::with_capacity(rows.len());
        for (account_id, kind, nostr_pub, name_cipher, generation, meta_fp, meta_signer) in rows {
            if let Some(ref only_decoy) = decoy_filter
                && &account_id != only_decoy
            {
                continue;
            }
            let is_locked = self.is_account_locked(&account_id);
            let has_pin = self.has_account_pin(&account_id);
            let npub = nostr_pub
                .as_deref()
                .and_then(|h| PublicKey::from_hex(h).ok())
                .and_then(|p| p.to_bech32().ok());
            if is_locked {
                // Never decrypt `engine_account_secrets` for a locked account (Alert #1).
                views.push(AccountView {
                    account_id,
                    kind,
                    session_generation: generation as u64,
                    nostr_public_key: nostr_pub,
                    npub,
                    display_name: None,
                    mesh_fingerprint: meta_fp.unwrap_or_default(),
                    locked: true,
                    has_pin,
                    nip05: None,
                    signer_mode: meta_signer,
                });
                continue;
            }
            let secrets = self.load_account_secrets(&account_id)?;
            let pk = secrets.projection_key()?;
            let display_name = match name_cipher {
                Some(blob) => String::from_utf8(decrypt_field(
                    &pk,
                    &account_id,
                    "accounts",
                    &account_id,
                    &blob,
                )?)
                .ok(),
                None => None,
            };
            let nip05 = self
                .get_setting(&account_id, "profile.nip05")
                .ok()
                .flatten()
                .filter(|s| !s.is_empty());
            let signer_mode = if secrets.bunker_uri.is_some() {
                Some("nip46_bunker".to_owned())
            } else if secrets.nostr_secret_hex.is_some() {
                Some("local_keys".to_owned())
            } else {
                None
            };
            let noise_sk = secrets.noise_static_secret()?;
            views.push(AccountView {
                account_id,
                kind,
                session_generation: generation as u64,
                nostr_public_key: nostr_pub,
                npub,
                display_name,
                mesh_fingerprint: Self::mesh_fingerprint_for(&noise_sk),
                locked: false,
                has_pin,
                nip05,
                signer_mode,
            });
        }
        Ok(views)
    }

    pub fn get_account(&self, account_id: &str) -> Result<AccountView, EngineError> {
        self.list_accounts()?
            .into_iter()
            .find(|a| a.account_id == account_id)
            .ok_or(EngineError::SessionClosed)
    }

    pub fn bump_session_generation(&self, account_id: &str) -> Result<AccountView, EngineError> {
        {
            let conn = self.conn.lock().map_err(|_| EngineError::SessionClosed)?;
            let changed = conn
                .execute(
                    "UPDATE accounts SET session_generation = session_generation + 1 WHERE account_id = ?1",
                    params![account_id],
                )
                .map_err(|_| EngineError::CryptoFailure)?;
            if changed == 0 {
                return Err(EngineError::SessionClosed);
            }
        }
        self.get_account(account_id)
    }

    pub fn safe_remove_cached_attachment(&self, raw_path: &str) {
        let candidate = Path::new(raw_path);
        if candidate
            .components()
            .any(|c| matches!(c, std::path::Component::ParentDir))
        {
            return;
        }
        if let Some(fname) = candidate.file_name().and_then(|s| s.to_str())
            && (fname.starts_with("relaychat_client.sqlite3")
                || fname == "vault.key"
                || fname == "vault_master.key")
        {
            return;
        }
        let Ok(meta) = fs::symlink_metadata(candidate) else {
            return;
        };
        if !meta.file_type().is_file() {
            return;
        }
        let attachments_root = self.data_dir.join("attachments");
        let canon_attachments = attachments_root.canonicalize().unwrap_or(attachments_root);
        let temp_root = std::env::temp_dir();
        let canon_temp = temp_root.canonicalize().unwrap_or(temp_root);
        if let Ok(canon) = candidate.canonicalize()
            && ((canon.starts_with(&canon_attachments) && canon != canon_attachments)
                || (canon.starts_with(&canon_temp) && canon != canon_temp))
        {
            let _ = fs::remove_file(canon);
        }
    }

    pub fn delete_account(&self, account_id: &str) -> Result<(), EngineError> {
        let meta_key = self.metadata_subkey().ok();
        let (cache_paths, staged_hashes): (Vec<String>, Vec<String>) = {
            let conn = self.conn.lock().map_err(|_| EngineError::SessionClosed)?;
            let mut paths = Vec::new();
            let mut hashes = Vec::new();
            if let Ok(mut stmt) = conn.prepare(
                "SELECT attachment_id, path_cipher, staged_hash
                 FROM engine_attachment_cleanup WHERE account_id = ?1",
            ) && let Ok(rows) = stmt.query_map(params![account_id], |r| {
                Ok((
                    r.get::<_, String>(0)?,
                    r.get::<_, Option<Vec<u8>>>(1)?,
                    r.get::<_, Option<String>>(2)?,
                ))
            }) {
                for (aid, pb_opt, hash_opt) in rows.flatten() {
                    if let (Some(mk), Some(pb)) = (&meta_key, pb_opt)
                        && let Ok(raw) =
                            decrypt_field(mk, account_id, "attachment_cleanup_path", &aid, &pb)
                        && let Ok(p) = String::from_utf8(raw)
                    {
                        paths.push(p);
                    }
                    if let Some(h) = hash_opt
                        && h.len() == 64
                        && h.bytes().all(|b| b.is_ascii_hexdigit())
                    {
                        hashes.push(h);
                    }
                }
            }
            if let Ok(mut stmt) =
                conn.prepare("SELECT ciphertext_sha256 FROM attachments WHERE account_id = ?1")
                && let Ok(rows) = stmt.query_map(params![account_id], |r| r.get::<_, String>(0))
            {
                for h in rows.flatten() {
                    if h.len() == 64 && h.bytes().all(|b| b.is_ascii_hexdigit()) {
                        hashes.push(h);
                    }
                }
            }
            conn.execute(
                "DELETE FROM accounts WHERE account_id = ?1",
                params![account_id],
            )
            .map_err(|_| EngineError::CryptoFailure)?;
            // Flush WAL and rewrite database pages so deleted B-tree pages and WAL frames
            // cannot be forensically recovered from flash (Alert #5).
            let _ = conn.execute_batch("PRAGMA wal_checkpoint(TRUNCATE); VACUUM;");
            (paths, hashes)
        };
        if let Ok(mut guard) = self.locked_accounts.lock() {
            guard.remove(account_id);
        }
        if let Ok(mut guard) = self.unlocked_pin_keys.lock() {
            guard.remove(account_id);
        }
        for p in cache_paths {
            self.safe_remove_cached_attachment(&p);
        }
        for hash in staged_hashes {
            let _ = fs::remove_file(self.data_dir.join("blossom_staging").join(hash));
        }
        for sub in ["attachments", "voice_staging", "blossom_staging"] {
            let dir = self.data_dir.join(sub).join(account_id);
            let _ = fs::remove_dir_all(dir);
        }
        // Issue #46: Purge local diagnostic/crash logs whenever an account is
        // wiped (including Duress PIN wipe) so zero timeline traces remain.
        for name in ["diagnostics.log", "diagnostics.log.1", "last_crash.json"] {
            let p = self.data_dir.join(name);
            if p.is_file() {
                let _ = fs::remove_file(p);
            }
        }
        Ok(())
    }

    pub fn export_backup(
        &self,
        account_id: &str,
        passphrase: &str,
        current_pin: Option<&str>,
    ) -> Result<(String, Option<String>), EngineError> {
        // Require primary PIN re-authentication whenever a Vault PIN is configured (Round-2 #1).
        self.verify_pin_for_sensitive_action(account_id, current_pin)?;
        let account = self.get_account(account_id)?;
        let secrets = self.load_account_secrets(account_id)?;
        let endpoints = self.get_endpoints(account_id)?;
        let ncryptsec = match secrets.nostr_keys()? {
            Some(keys) => Some(export_nip49_ncryptsec(&keys, passphrase)?),
            None => None,
        };
        let remote_nostr_pubkey = if ncryptsec.is_none() {
            account.nostr_public_key.clone()
        } else {
            None
        };
        let mls_storage_b64 = self
            .load_mls_storage(account_id)?
            .map(|raw| base64::engine::general_purpose::STANDARD.encode(raw));
        let mls_groups = self.list_mls_groups_for_backup(account_id)?;
        let peers = self
            .list_peers(account_id, None)?
            .into_iter()
            .map(|p| PortablePeerEntry {
                plane: p.plane,
                external_id: p.external_id,
                fingerprint: p.fingerprint,
                name: p.name,
                trust: p.trust,
            })
            .collect();
        let conversations = self
            .list_conversations(account_id, true)?
            .into_iter()
            .filter(|c| c.plane != "marmot")
            .map(|c| PortableConversationEntry {
                plane: c.plane,
                external_id: c.external_id,
                crypto_suite: c.crypto_suite,
                kind: c.kind,
                privacy: c.privacy,
                title: c.title,
                archived: c.archived,
                pinned: c.pinned,
                muted: c.muted,
            })
            .collect();
        let mut settings = std::collections::BTreeMap::new();
        for key in [
            "profile.nip05",
            "profile.about",
            "profile.picture",
            "mesh.courier_enabled",
            "endpoint_proxy_url",
            "privacy.dm_policy",
            "privacy.nip13_min_pow",
        ] {
            if let Ok(Some(val)) = self.get_setting(account_id, key)
                && !val.is_empty()
            {
                settings.insert(key.to_owned(), val);
            }
        }
        let bundle = PortableAccountBackup {
            format: "relaychat-backup-v1".into(),
            kind: account.kind,
            display_name: account.display_name,
            ncryptsec: ncryptsec.clone(),
            noise_static_secret_hex: secrets.noise_static_secret_hex.clone(),
            mesh_sign_secret_hex: secrets.mesh_sign_secret_hex.clone(),
            endpoints,
            remote_nostr_pubkey,
            bunker_uri: secrets.bunker_uri.clone(),
            nip46_client_secret_hex: secrets.nip46_client_secret_hex.clone(),
            mls_storage_b64,
            mls_groups,
            peers,
            conversations,
            settings,
        };
        let payload =
            Zeroizing::new(serde_json::to_vec(&bundle).map_err(|_| EngineError::CryptoFailure)?);
        let encrypted = encrypt_portable_backup(passphrase, &payload)?;
        Ok((encrypted, ncryptsec))
    }

    pub fn restore_backup(
        &self,
        passphrase: &str,
        encrypted_bundle: &str,
    ) -> Result<AccountView, EngineError> {
        let plain = decrypt_portable_backup(passphrase, encrypted_bundle)?;
        let bundle: PortableAccountBackup =
            serde_json::from_slice(&plain).map_err(|_| EngineError::InvalidRequest)?;
        if bundle.format != "relaychat-backup-v1"
            || !matches!(bundle.kind.as_str(), "nostr" | "local")
        {
            return Err(EngineError::InvalidRequest);
        }
        let nostr_keys = match &bundle.ncryptsec {
            Some(nc) => Some(parse_nostr_secret(nc, Some(passphrase))?),
            None => None,
        };
        let norm_remote_pk = match &bundle.remote_nostr_pubkey {
            Some(rpk) => Some(
                PublicKey::from_hex(rpk.trim())
                    .map_err(|_| EngineError::InvalidRequest)?
                    .to_hex(),
            ),
            None => None,
        };
        if bundle.kind == "nostr" && nostr_keys.is_none() && norm_remote_pk.is_none() {
            return Err(EngineError::InvalidRequest);
        }
        if let Some(ref buri) = bundle.bunker_uri {
            let _ = crate::nostr_ext::parse_bunker_uri(buri)?;
        }
        if let Some(ref csec) = bundle.nip46_client_secret_hex {
            let _ = SecretKey::from_hex(csec.trim()).map_err(|_| EngineError::InvalidRequest)?;
        }
        let mut noise = Zeroizing::new([0u8; 32]);
        let noise_vec = Zeroizing::new(
            hex::decode(&bundle.noise_static_secret_hex).map_err(|_| EngineError::CryptoFailure)?,
        );
        if noise_vec.len() != 32 {
            return Err(EngineError::CryptoFailure);
        }
        noise.copy_from_slice(&noise_vec);
        let mut sign = Zeroizing::new([0u8; 32]);
        let sign_vec = Zeroizing::new(
            hex::decode(&bundle.mesh_sign_secret_hex).map_err(|_| EngineError::CryptoFailure)?,
        );
        if sign_vec.len() != 32 {
            return Err(EngineError::CryptoFailure);
        }
        sign.copy_from_slice(&sign_vec);
        let decoded_mls_raw = match bundle.mls_storage_b64 {
            Some(ref mls_b64) => {
                if mls_b64.len() > 16 * 1024 * 1024 {
                    return Err(EngineError::PayloadTooLarge);
                }
                Some(Zeroizing::new(
                    base64::engine::general_purpose::STANDARD
                        .decode(mls_b64)
                        .map_err(|_| EngineError::CryptoFailure)?,
                ))
            }
            None => None,
        };
        let restored = self.insert_account_internal(
            &bundle.kind,
            nostr_keys,
            norm_remote_pk,
            bundle.bunker_uri.clone(),
            bundle.nip46_client_secret_hex.clone(),
            bundle.display_name.as_deref(),
            Some(*noise),
            Some(*sign),
            bundle.endpoints.clone(),
        )?;
        let hydrate_res = (|| -> Result<(), EngineError> {
            if let Some(ref mls_raw) = decoded_mls_raw {
                self.save_mls_storage(&restored.account_id, mls_raw)?;
            }
            for g in bundle.mls_groups.iter().take(512) {
                if !(32..=64).contains(&g.routing_id_hex.len())
                    || !g.routing_id_hex.bytes().all(|b| b.is_ascii_hexdigit())
                    || g.mls_group_id_hex.is_empty()
                    || g.mls_group_id_hex.len() > 128
                    || !g.mls_group_id_hex.bytes().all(|b| b.is_ascii_hexdigit())
                {
                    continue;
                }
                let clean_role = match g.role.as_str() {
                    "owner" | "moderator" | "member" => g.role.as_str(),
                    _ => "member",
                };
                let conv = self.upsert_conversation(
                    &restored.account_id,
                    "marmot",
                    &g.routing_id_hex.to_ascii_lowercase(),
                    "marmot",
                    "group",
                    "private",
                    &g.title,
                )?;
                self.save_mls_group_meta(
                    &restored.account_id,
                    &conv.conversation_id,
                    &g.mls_group_id_hex.to_ascii_lowercase(),
                    &g.routing_id_hex.to_ascii_lowercase(),
                    g.epoch,
                    clean_role,
                )?;
                for pk in g.participants.iter().take(512) {
                    let _ = self.upsert_participant(
                        &restored.account_id,
                        "marmot",
                        &conv.conversation_id,
                        pk,
                        "join",
                        if Some(pk.as_str()) == restored.nostr_public_key.as_deref() {
                            clean_role
                        } else {
                            "member"
                        },
                    );
                }
            }
            for p in bundle.peers.iter().take(4096) {
                let _ = self.upsert_peer(
                    &restored.account_id,
                    &p.plane,
                    &p.external_id,
                    p.fingerprint.as_deref(),
                    p.name.as_deref(),
                    Some(&p.trust),
                );
            }
            for c in bundle.conversations.iter().take(4096) {
                if let Ok(conv) = self.upsert_conversation(
                    &restored.account_id,
                    &c.plane,
                    &c.external_id,
                    &c.crypto_suite,
                    &c.kind,
                    &c.privacy,
                    &c.title,
                ) {
                    if c.archived {
                        let _ = self.set_conversation_archived(
                            &restored.account_id,
                            &conv.conversation_id,
                            true,
                        );
                    }
                    if c.pinned {
                        let _ = self.set_conversation_pinned(
                            &restored.account_id,
                            &conv.conversation_id,
                            true,
                        );
                    }
                    if c.muted {
                        let _ = self.set_conversation_muted(
                            &restored.account_id,
                            &conv.conversation_id,
                            true,
                        );
                    }
                }
            }
            for (k, v) in &bundle.settings {
                if v.len() <= 4096
                    && matches!(
                        k.as_str(),
                        "profile.nip05"
                            | "profile.about"
                            | "profile.picture"
                            | "mesh.courier_enabled"
                            | "endpoint_proxy_url"
                            | "privacy.dm_policy"
                            | "privacy.nip13_min_pow"
                    )
                {
                    if k == "endpoint_proxy_url"
                        && crate::engine::parse_socks5_proxy_addr(v).is_err()
                    {
                        continue;
                    }
                    let _ = self.put_setting(&restored.account_id, k, v);
                }
            }
            Ok(())
        })();
        if let Err(err) = hydrate_res {
            let _ = self.delete_account(&restored.account_id);
            return Err(err);
        }
        self.get_account(&restored.account_id)
    }

    pub fn get_endpoints(&self, account_id: &str) -> Result<EndpointConfig, EngineError> {
        self.ensure_unlocked(account_id)?;
        let conn = self.conn.lock().map_err(|_| EngineError::SessionClosed)?;
        let row: Option<(String, String, String, String, String)> = conn
            .query_row(
                "SELECT relays_json, dm_relays_json, blossom_url, service_url, call_url
                 FROM engine_endpoints WHERE account_id = ?1",
                params![account_id],
                |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?, r.get(4)?)),
            )
            .optional()
            .map_err(|_| EngineError::CryptoFailure)?;
        let Some((relays_raw, dm_raw, blossom_raw, service_raw, call_raw)) = row else {
            return Ok(EndpointConfig::default());
        };
        let relays_s = self.decrypt_endpoint_text(account_id, "relays_json", &relays_raw)?;
        let dm_s = self.decrypt_endpoint_text(account_id, "dm_relays_json", &dm_raw)?;
        let blossom_url = self.decrypt_endpoint_text(account_id, "blossom_url", &blossom_raw)?;
        let service_url = self.decrypt_endpoint_text(account_id, "service_url", &service_raw)?;
        let call_url = self.decrypt_endpoint_text(account_id, "call_url", &call_raw)?;
        Ok(EndpointConfig {
            relays: serde_json::from_str(&relays_s).unwrap_or_default(),
            dm_relays: serde_json::from_str(&dm_s).unwrap_or_default(),
            blossom_url,
            service_url,
            call_url,
        })
    }

    pub fn set_endpoints(
        &self,
        account_id: &str,
        config: &EndpointConfig,
    ) -> Result<(), EngineError> {
        self.ensure_unlocked(account_id)?;
        let clean = sanitize_endpoint_config(config)?;
        let relays_enc = self.encrypt_endpoint_text(
            account_id,
            "relays_json",
            &serde_json::to_string(&clean.relays).unwrap_or_else(|_| "[]".into()),
        )?;
        let dm_relays_enc = self.encrypt_endpoint_text(
            account_id,
            "dm_relays_json",
            &serde_json::to_string(&clean.dm_relays).unwrap_or_else(|_| "[]".into()),
        )?;
        let blossom_enc =
            self.encrypt_endpoint_text(account_id, "blossom_url", &clean.blossom_url)?;
        let service_enc =
            self.encrypt_endpoint_text(account_id, "service_url", &clean.service_url)?;
        let call_enc = self.encrypt_endpoint_text(account_id, "call_url", &clean.call_url)?;
        let conn = self.conn.lock().map_err(|_| EngineError::SessionClosed)?;
        conn.execute(
            "INSERT INTO engine_endpoints(account_id, relays_json, dm_relays_json, blossom_url, service_url, call_url)
             VALUES (?1, ?2, ?3, ?4, ?5, ?6)
             ON CONFLICT(account_id) DO UPDATE SET
               relays_json = excluded.relays_json,
               dm_relays_json = excluded.dm_relays_json,
               blossom_url = excluded.blossom_url,
               service_url = excluded.service_url,
               call_url = excluded.call_url",
            params![
                account_id,
                relays_enc,
                dm_relays_enc,
                blossom_enc,
                service_enc,
                call_enc,
            ],
        )
        .map_err(|_| EngineError::CryptoFailure)?;
        Ok(())
    }

    pub fn upsert_peer(
        &self,
        account_id: &str,
        plane: &str,
        external_id: &str,
        fingerprint: Option<&str>,
        name: Option<&str>,
        trust: Option<&str>,
    ) -> Result<PeerView, EngineError> {
        let secrets = self.load_account_secrets(account_id)?;
        let pk = secrets.projection_key()?;
        let now = now_ms();
        let conn = self.conn.lock().map_err(|_| EngineError::SessionClosed)?;
        type ExistingPeerRow = (String, Option<String>, Option<Vec<u8>>, String, Option<i64>);
        let existing: Option<ExistingPeerRow> = conn
            .query_row(
                "SELECT peer_id, fingerprint, name_cipher, trust, last_seen_ms
                 FROM peers WHERE account_id = ?1 AND plane = ?2 AND external_id = ?3",
                params![account_id, plane, external_id],
                |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?, r.get(4)?)),
            )
            .optional()
            .map_err(|_| EngineError::CryptoFailure)?;
        let (peer_id, final_fp, final_name_cipher, final_trust) = match existing {
            Some((pid, old_fp, old_name_cipher, old_trust, _)) => {
                let fp = match (&old_fp, fingerprint) {
                    (Some(prev), Some(next)) if prev != next => Some(next.to_owned()),
                    (_, Some(next)) => Some(next.to_owned()),
                    (prev, None) => prev.clone(),
                };
                let next_trust = match (&old_fp, fingerprint, trust) {
                    (_, _, Some(explicit)) => explicit.to_owned(),
                    (Some(prev), Some(next), None) if prev != next && old_trust != "blocked" => {
                        "changed".to_owned()
                    }
                    _ => old_trust,
                };
                let nc = match name.map(str::trim).filter(|s| !s.is_empty()) {
                    Some(n) => Some(encrypt_field(&pk, account_id, "peers", &pid, n.as_bytes())?),
                    None => old_name_cipher,
                };
                conn.execute(
                    "UPDATE peers SET fingerprint = ?1, name_cipher = ?2, trust = ?3, last_seen_ms = ?4
                     WHERE account_id = ?5 AND peer_id = ?6",
                    params![fp, nc, next_trust, now as i64, account_id, pid],
                )
                .map_err(|_| EngineError::CryptoFailure)?;
                (pid, fp, nc, next_trust)
            }
            None => {
                let pid = Uuid::new_v4().to_string();
                let fp = fingerprint.map(str::to_owned);
                // Always start unsolicited discovered peers as `unknown` (never auto-`pinned`)
                // so nearby BLE/LAN/BitChat strangers stay in the Message Request sandbox (Round-3 #1).
                let initial_trust = trust.unwrap_or("unknown").to_owned();
                let nc = match name.map(str::trim).filter(|s| !s.is_empty()) {
                    Some(n) => Some(encrypt_field(&pk, account_id, "peers", &pid, n.as_bytes())?),
                    None => None,
                };
                conn.execute(
                    "INSERT INTO peers(account_id, peer_id, plane, external_id, fingerprint, name_cipher, trust, last_seen_ms)
                     VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8)",
                    params![account_id, pid, plane, external_id, fp, nc, initial_trust, now as i64],
                )
                .map_err(|_| EngineError::CryptoFailure)?;
                (pid, fp, nc, initial_trust)
            }
        };
        let decoded_name = match final_name_cipher {
            Some(blob) => {
                String::from_utf8(decrypt_field(&pk, account_id, "peers", &peer_id, &blob)?).ok()
            }
            None => None,
        };
        Ok(PeerView {
            peer_id,
            plane: plane.to_owned(),
            external_id: external_id.to_owned(),
            fingerprint: final_fp,
            name: decoded_name,
            trust: final_trust,
            last_seen_ms: Some(now),
        })
    }

    pub fn set_peer_trust(
        &self,
        account_id: &str,
        peer_id: &str,
        trust: &str,
    ) -> Result<PeerView, EngineError> {
        self.ensure_unlocked(account_id)?;
        if !matches!(
            trust,
            "unknown" | "pinned" | "verified" | "changed" | "blocked"
        ) {
            return Err(EngineError::InvalidRequest);
        }
        {
            let conn = self.conn.lock().map_err(|_| EngineError::SessionClosed)?;
            let updated = conn
                .execute(
                    "UPDATE peers SET trust = ?1 WHERE account_id = ?2 AND peer_id = ?3",
                    params![trust, account_id, peer_id],
                )
                .map_err(|_| EngineError::CryptoFailure)?;
            if updated == 0 {
                return Err(EngineError::InvalidRecipient);
            }
        }
        self.list_peers(account_id, None)?
            .into_iter()
            .find(|p| p.peer_id == peer_id)
            .ok_or(EngineError::InvalidRecipient)
    }

    pub fn is_peer_blocked(&self, account_id: &str, plane: &str, external_id: &str) -> bool {
        let Ok(conn) = self.conn.lock() else {
            return true;
        };
        conn.query_row(
            "SELECT EXISTS(
                 SELECT 1 FROM peers
                 WHERE account_id = ?1 AND plane = ?2
                   AND (external_id = ?3 OR fingerprint = ?3)
                   AND trust = 'blocked'
             )",
            params![account_id, plane, external_id],
            |r| r.get::<_, bool>(0),
        )
        .unwrap_or(true)
    }

    /// Returns `true` ONLY when `external_id` (or its fingerprint) is an explicitly
    /// accepted (`pinned`) or cryptographically verified (`verified`) contact (Round-3 #1/#2/#4).
    pub fn is_peer_accepted_contact(
        &self,
        account_id: &str,
        plane: &str,
        external_id: &str,
    ) -> bool {
        let Ok(conn) = self.conn.lock() else {
            return false;
        };
        conn.query_row(
            "SELECT EXISTS(
                 SELECT 1 FROM peers
                 WHERE account_id = ?1 AND plane = ?2
                   AND (lower(external_id) = lower(?3) OR lower(COALESCE(fingerprint, '')) = lower(?3))
                   AND trust IN ('pinned', 'verified')
             )",
            params![account_id, plane, external_id],
            |r| r.get::<_, bool>(0),
        )
        .unwrap_or(false)
    }

    /// Marks a peer as user-accepted (`pinned`) when the local user explicitly initiates a
    /// direct chat, while preserving existing `verified`, `changed`, or `blocked` states.
    pub fn mark_peer_accepted_if_untrusted(
        &self,
        account_id: &str,
        plane: &str,
        external_id: &str,
        fingerprint: Option<&str>,
        name: Option<&str>,
    ) -> Result<PeerView, EngineError> {
        let existing_trust: Option<String> = {
            let conn = self.conn.lock().map_err(|_| EngineError::SessionClosed)?;
            conn.query_row(
                "SELECT trust FROM peers WHERE account_id = ?1 AND plane = ?2 AND external_id = ?3",
                params![account_id, plane, external_id],
                |r| r.get(0),
            )
            .optional()
            .map_err(|_| EngineError::CryptoFailure)?
        };
        let next_trust = match existing_trust.as_deref() {
            None | Some("unknown") => Some("pinned"),
            _ => None,
        };
        self.upsert_peer(
            account_id,
            plane,
            external_id,
            fingerprint,
            name,
            next_trust,
        )
    }

    pub fn is_peer_identity_changed(
        &self,
        account_id: &str,
        plane: &str,
        external_id: &str,
    ) -> bool {
        let Ok(conn) = self.conn.lock() else {
            return true;
        };
        conn.query_row(
            "SELECT EXISTS(
                 SELECT 1 FROM peers
                 WHERE account_id = ?1 AND plane = ?2
                   AND (external_id = ?3 OR fingerprint = ?3)
                   AND trust = 'changed'
             )",
            params![account_id, plane, external_id],
            |r| r.get::<_, bool>(0),
        )
        .unwrap_or(true)
    }

    pub fn upsert_mesh_peer_checked(
        &self,
        account_id: &str,
        plane: &str,
        external_id: &str,
        fingerprint: &str,
        name: Option<&str>,
    ) -> Result<(PeerView, bool), EngineError> {
        // Also detect if an existing non-blocked peer on this plane shares the 8-byte route prefix
        // (16 hex chars) with a different full key fingerprint, or swaps its signing key for the
        // same Noise fingerprint, or already has trust = 'changed'.
        let route_prefix = &fingerprint[..fingerprint.len().min(16)];
        let conflicting_peers: Vec<String> = {
            let conn = self.conn.lock().map_err(|_| EngineError::SessionClosed)?;
            let mut stmt = conn
                .prepare(
                    "SELECT peer_id, external_id, fingerprint, trust FROM peers
                     WHERE account_id = ?1 AND plane = ?2 AND trust != 'blocked'",
                )
                .map_err(|_| EngineError::CryptoFailure)?;
            let rows = stmt
                .query_map(params![account_id, plane], |r| {
                    Ok((
                        r.get::<_, String>(0)?,
                        r.get::<_, String>(1)?,
                        r.get::<_, Option<String>>(2)?,
                        r.get::<_, String>(3)?,
                    ))
                })
                .map_err(|_| EngineError::CryptoFailure)?;
            let mut conflicts = Vec::new();
            for item in rows.flatten() {
                let (pid, ext, fp_opt, _trust) = item;
                if let Some(prev_fp) = fp_opt {
                    let same_ext_diff_fp = ext == external_id && prev_fp != fingerprint;
                    let same_route_diff_fp = route_prefix.len() == 16
                        && prev_fp.starts_with(route_prefix)
                        && prev_fp != fingerprint;
                    let same_fp_diff_keys = prev_fp == fingerprint
                        && ext != external_id
                        && (ext.starts_with("mesh:") || ext.starts_with("bitchat:"));
                    if same_ext_diff_fp || same_route_diff_fp || same_fp_diff_keys {
                        conflicts.push(pid);
                    }
                }
            }
            conflicts
        };
        if !conflicting_peers.is_empty() {
            let conn = self.conn.lock().map_err(|_| EngineError::SessionClosed)?;
            for pid in &conflicting_peers {
                let _ = conn.execute(
                    "UPDATE peers SET trust = 'changed' WHERE account_id = ?1 AND peer_id = ?2",
                    params![account_id, pid],
                );
            }
        }
        let explicit_trust = if conflicting_peers.is_empty() {
            None
        } else {
            Some("changed")
        };
        let peer = self.upsert_peer(
            account_id,
            plane,
            external_id,
            Some(fingerprint),
            name,
            explicit_trust,
        )?;
        let changed = peer.trust == "changed";
        Ok((peer, changed))
    }

    pub fn list_peers(
        &self,
        account_id: &str,
        plane_filter: Option<&str>,
    ) -> Result<Vec<PeerView>, EngineError> {
        let secrets = self.load_account_secrets(account_id)?;
        let pk = secrets.projection_key()?;
        let conn = self.conn.lock().map_err(|_| EngineError::SessionClosed)?;
        let mut stmt = conn
            .prepare(
                "SELECT peer_id, plane, external_id, fingerprint, name_cipher, trust, last_seen_ms
                 FROM peers WHERE account_id = ?1 AND (?2 IS NULL OR plane = ?2)
                 ORDER BY COALESCE(last_seen_ms, 0) DESC, peer_id ASC",
            )
            .map_err(|_| EngineError::CryptoFailure)?;
        let rows = stmt
            .query_map(params![account_id, plane_filter], |r| {
                Ok((
                    r.get::<_, String>(0)?,
                    r.get::<_, String>(1)?,
                    r.get::<_, String>(2)?,
                    r.get::<_, Option<String>>(3)?,
                    r.get::<_, Option<Vec<u8>>>(4)?,
                    r.get::<_, String>(5)?,
                    r.get::<_, Option<i64>>(6)?,
                ))
            })
            .map_err(|_| EngineError::CryptoFailure)?;
        let mut out = Vec::new();
        for row in rows {
            let (peer_id, plane, external_id, fingerprint, name_cipher, trust, last_seen) =
                row.map_err(|_| EngineError::CryptoFailure)?;
            let name = match name_cipher {
                Some(blob) => {
                    String::from_utf8(decrypt_field(&pk, account_id, "peers", &peer_id, &blob)?)
                        .ok()
                }
                None => None,
            };
            out.push(PeerView {
                peer_id,
                plane,
                external_id,
                fingerprint,
                name,
                trust,
                last_seen_ms: last_seen.map(|v| v as u64),
            });
        }
        Ok(out)
    }

    #[allow(clippy::too_many_arguments)]
    pub fn upsert_conversation(
        &self,
        account_id: &str,
        plane: &str,
        external_id: &str,
        crypto_suite: &str,
        kind: &str,
        privacy: &str,
        title: &str,
    ) -> Result<ConversationView, EngineError> {
        let secrets = self.load_account_secrets(account_id)?;
        let pk = secrets.projection_key()?;
        let encryption_enabled = if privacy == "private" { 1 } else { 0 };
        let now = now_ms();
        let conn = self.conn.lock().map_err(|_| EngineError::SessionClosed)?;
        let existing: Option<(String, Option<Vec<u8>>, i64, i64)> = conn
            .query_row(
                "SELECT conversation_id, title_cipher, archived, last_activity_ms
                 FROM conversations WHERE account_id = ?1 AND plane = ?2 AND external_id = ?3",
                params![account_id, plane, external_id],
                |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?)),
            )
            .optional()
            .map_err(|_| EngineError::CryptoFailure)?;
        let sanitized_title: String = title
            .trim()
            .chars()
            .filter(|c| !c.is_control())
            .take(256)
            .collect();
        let (conversation_id, title_cipher, archived, last_activity_ms) = match existing {
            Some((cid, old_tc, arch, last_ms)) => {
                let tc = if !sanitized_title.is_empty() {
                    Some(encrypt_field(
                        &pk,
                        account_id,
                        "conversations",
                        &cid,
                        sanitized_title.as_bytes(),
                    )?)
                } else {
                    old_tc
                };
                conn.execute(
                    "UPDATE conversations SET title_cipher = ?1 WHERE account_id = ?2 AND conversation_id = ?3",
                    params![tc, account_id, cid],
                )
                .map_err(|_| EngineError::CryptoFailure)?;
                (cid, tc, arch != 0, last_ms as u64)
            }
            None => {
                let cid = Uuid::new_v4().to_string();
                let clean_title = if sanitized_title.is_empty() {
                    external_id.chars().take(16).collect::<String>()
                } else {
                    sanitized_title
                };
                let tc = Some(encrypt_field(
                    &pk,
                    account_id,
                    "conversations",
                    &cid,
                    clean_title.as_bytes(),
                )?);
                conn.execute(
                    "INSERT INTO conversations(account_id, conversation_id, plane, external_id, crypto_suite, kind, privacy, encryption_enabled, title_cipher, archived, last_activity_ms)
                     VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, 0, ?10)",
                    params![
                        account_id,
                        cid,
                        plane,
                        external_id,
                        crypto_suite,
                        kind,
                        privacy,
                        encryption_enabled,
                        tc,
                        now as i64
                    ],
                )
                .map_err(|_| EngineError::InvalidRequest)?;
                (cid, tc, false, now)
            }
        };
        let mls_epoch: Option<u64> = conn
            .query_row(
                "SELECT epoch FROM engine_mls_groups WHERE account_id = ?1 AND conversation_id = ?2",
                params![account_id, conversation_id],
                |r| r.get::<_, i64>(0),
            )
            .optional()
            .ok()
            .flatten()
            .map(|e| e as u64);
        let decoded_title = match title_cipher {
            Some(blob) => String::from_utf8(decrypt_field(
                &pk,
                account_id,
                "conversations",
                &conversation_id,
                &blob,
            )?)
            .unwrap_or_else(|_| external_id.to_owned()),
            None => external_id.to_owned(),
        };
        let meta_key = format!("conv_meta:{conversation_id}");
        let meta = conn
            .query_row(
                "SELECT value_cipher FROM settings WHERE account_id = ?1 AND name = ?2",
                params![account_id, meta_key],
                |r| r.get::<_, Vec<u8>>(0),
            )
            .optional()
            .ok()
            .flatten()
            .and_then(|blob| decrypt_field(&pk, account_id, "settings", &meta_key, &blob).ok())
            .and_then(|raw| serde_json::from_slice::<ConversationMetaState>(&raw).ok())
            .unwrap_or_default();
        Ok(ConversationView {
            conversation_id,
            plane: plane.to_owned(),
            external_id: external_id.to_owned(),
            crypto_suite: crypto_suite.to_owned(),
            kind: kind.to_owned(),
            privacy: privacy.to_owned(),
            encryption_enabled: encryption_enabled != 0,
            title: decoded_title,
            archived,
            pinned: meta.pinned,
            muted: meta.muted,
            unread_count: 0,
            last_activity_ms,
            mls_epoch,
        })
    }

    fn load_conversation_meta_inner(
        &self,
        account_id: &str,
        conversation_id: &str,
    ) -> Result<ConversationMetaState, EngineError> {
        let key = format!("conv_meta:{conversation_id}");
        Ok(self
            .get_setting(account_id, &key)?
            .and_then(|raw| serde_json::from_str::<ConversationMetaState>(&raw).ok())
            .unwrap_or_default())
    }

    fn save_conversation_meta_inner(
        &self,
        account_id: &str,
        conversation_id: &str,
        meta: &ConversationMetaState,
    ) -> Result<(), EngineError> {
        let key = format!("conv_meta:{conversation_id}");
        let json_str = serde_json::to_string(meta).map_err(|_| EngineError::CryptoFailure)?;
        self.put_setting(account_id, &key, &json_str)?;
        Ok(())
    }

    pub fn set_conversation_pinned(
        &self,
        account_id: &str,
        conversation_id: &str,
        pinned: bool,
    ) -> Result<ConversationView, EngineError> {
        let _ = self.get_conversation(account_id, conversation_id)?;
        let mut meta = self.load_conversation_meta_inner(account_id, conversation_id)?;
        meta.pinned = pinned;
        self.save_conversation_meta_inner(account_id, conversation_id, &meta)?;
        self.get_conversation(account_id, conversation_id)
    }

    pub fn set_conversation_muted(
        &self,
        account_id: &str,
        conversation_id: &str,
        muted: bool,
    ) -> Result<ConversationView, EngineError> {
        let _ = self.get_conversation(account_id, conversation_id)?;
        let mut meta = self.load_conversation_meta_inner(account_id, conversation_id)?;
        meta.muted = muted;
        self.save_conversation_meta_inner(account_id, conversation_id, &meta)?;
        self.get_conversation(account_id, conversation_id)
    }

    pub fn mark_conversation_read_up_to(
        &self,
        account_id: &str,
        conversation_id: &str,
        read_at_ms: u64,
    ) -> Result<(), EngineError> {
        let mut meta = self.load_conversation_meta_inner(account_id, conversation_id)?;
        let target_ts = if read_at_ms == 0 {
            let max_msg_ts: u64 = self
                .conn
                .lock()
                .ok()
                .and_then(|conn| {
                    conn.query_row(
                        "SELECT COALESCE(MAX(created_at_ms), 0) FROM messages
                         WHERE account_id = ?1 AND conversation_id = ?2",
                        params![account_id, conversation_id],
                        |r| r.get::<_, i64>(0),
                    )
                    .ok()
                })
                .unwrap_or(0)
                .max(0) as u64;
            now_ms().max(max_msg_ts)
        } else {
            read_at_ms
        };
        let next_ts = target_ts.max(meta.last_read_ms);
        if next_ts != meta.last_read_ms {
            meta.last_read_ms = next_ts;
            self.save_conversation_meta_inner(account_id, conversation_id, &meta)?;
        }
        Ok(())
    }

    pub fn get_conversation(
        &self,
        account_id: &str,
        conversation_id: &str,
    ) -> Result<ConversationView, EngineError> {
        self.list_conversations(account_id, true)?
            .into_iter()
            .find(|c| c.conversation_id == conversation_id)
            .ok_or(EngineError::InvalidRequest)
    }

    pub fn set_conversation_archived(
        &self,
        account_id: &str,
        conversation_id: &str,
        archived: bool,
    ) -> Result<ConversationView, EngineError> {
        self.ensure_unlocked(account_id)?;
        {
            let conn = self.conn.lock().map_err(|_| EngineError::SessionClosed)?;
            let changed = conn
                .execute(
                    "UPDATE conversations SET archived = ?1 WHERE account_id = ?2 AND conversation_id = ?3",
                    params![i32::from(archived), account_id, conversation_id],
                )
                .map_err(|_| EngineError::CryptoFailure)?;
            if changed == 0 {
                return Err(EngineError::InvalidRequest);
            }
        }
        self.get_conversation(account_id, conversation_id)
    }

    pub fn delete_conversation(
        &self,
        account_id: &str,
        conversation_id: &str,
    ) -> Result<(), EngineError> {
        let secrets = self.load_account_secrets(account_id)?;
        let pk = secrets.projection_key()?;
        let (cache_paths, staged_hashes): (Vec<String>, Vec<String>) = {
            let conn = self.conn.lock().map_err(|_| EngineError::SessionClosed)?;
            let tx = conn
                .unchecked_transaction()
                .map_err(|_| EngineError::CryptoFailure)?;
            let mut stmt = tx
                .prepare(
                    "SELECT a.attachment_id, a.descriptor_cipher, a.cache_path_cipher
                     FROM attachments a
                     JOIN messages m ON m.account_id = a.account_id AND m.message_id = a.message_id
                     WHERE m.account_id = ?1 AND m.conversation_id = ?2",
                )
                .map_err(|_| EngineError::CryptoFailure)?;
            let rows = stmt
                .query_map(params![account_id, conversation_id], |r| {
                    Ok((
                        r.get::<_, String>(0)?,
                        r.get::<_, Vec<u8>>(1)?,
                        r.get::<_, Option<Vec<u8>>>(2)?,
                    ))
                })
                .map_err(|_| EngineError::CryptoFailure)?;
            let mut paths = Vec::new();
            let mut hashes = Vec::new();
            for row in rows.flatten() {
                let (aid, desc_blob, path_blob) = row;
                if let Some(blob) = path_blob
                    && let Ok(raw) = decrypt_field(&pk, account_id, "attachments_path", &aid, &blob)
                    && let Ok(p) = String::from_utf8(raw)
                {
                    paths.push(p);
                }
                if let Ok(raw) = decrypt_field(&pk, account_id, "attachments", &aid, &desc_blob)
                    && let Ok(desc) = serde_json::from_slice::<AttachmentDescriptor>(&raw)
                    && desc.ciphertext_sha256.len() == 64
                    && desc
                        .ciphertext_sha256
                        .bytes()
                        .all(|b| b.is_ascii_hexdigit())
                {
                    hashes.push(desc.ciphertext_sha256.clone());
                }
            }
            drop(stmt);
            let deleted = tx
                .execute(
                    "DELETE FROM conversations WHERE account_id = ?1 AND conversation_id = ?2",
                    params![account_id, conversation_id],
                )
                .map_err(|_| EngineError::CryptoFailure)?;
            if deleted == 0 {
                return Err(EngineError::InvalidRequest);
            }
            let _ = tx.execute(
                "DELETE FROM engine_mls_groups WHERE account_id = ?1 AND conversation_id = ?2",
                params![account_id, conversation_id],
            );
            let _ = tx.execute(
                "DELETE FROM settings WHERE account_id = ?1 AND name IN (?2, ?3, ?4, ?5)",
                params![
                    account_id,
                    format!("conv_meta:{conversation_id}"),
                    format!("pinned_msg:{conversation_id}"),
                    format!("group_announcement:{conversation_id}"),
                    format!("draft:{conversation_id}"),
                ],
            );
            tx.commit().map_err(|_| EngineError::CryptoFailure)?;
            (paths, hashes)
        };
        for p in cache_paths {
            self.safe_remove_cached_attachment(&p);
        }
        for h in staged_hashes {
            let _ = fs::remove_file(self.data_dir.join("blossom_staging").join(h));
        }
        Ok(())
    }

    pub fn list_conversations(
        &self,
        account_id: &str,
        include_archived: bool,
    ) -> Result<Vec<ConversationView>, EngineError> {
        let acct = self.get_account(account_id)?;
        let my_nostr = acct.nostr_public_key.unwrap_or_default();
        let my_mesh = acct.mesh_fingerprint;
        let secrets = self.load_account_secrets(account_id)?;
        let pk = secrets.projection_key()?;
        let conn = self.conn.lock().map_err(|_| EngineError::SessionClosed)?;

        let mut meta_map: std::collections::HashMap<String, ConversationMetaState> =
            std::collections::HashMap::new();
        if let Ok(mut mstmt) = conn.prepare(
            "SELECT name, value_cipher FROM settings WHERE account_id = ?1 AND name LIKE 'conv_meta:%'",
        ) && let Ok(mrows) = mstmt.query_map(params![account_id], |r| {
            Ok((r.get::<_, String>(0)?, r.get::<_, Vec<u8>>(1)?))
        }) {
            for mr in mrows.flatten() {
                if let Some(cid) = mr.0.strip_prefix("conv_meta:")
                    && let Ok(raw) = decrypt_field(&pk, account_id, "settings", &mr.0, &mr.1)
                    && let Ok(parsed) = serde_json::from_slice::<ConversationMetaState>(&raw)
                {
                    meta_map.insert(cid.to_owned(), parsed);
                }
            }
        }

        let mut stmt = conn
            .prepare(
                "SELECT c.conversation_id, c.plane, c.external_id, c.crypto_suite, c.kind, c.privacy,
                        c.encryption_enabled, c.title_cipher, c.archived, c.last_activity_ms, g.epoch
                 FROM conversations c
                 LEFT JOIN engine_mls_groups g
                   ON g.account_id = c.account_id AND g.conversation_id = c.conversation_id
                 WHERE c.account_id = ?1 AND (?2 = 1 OR c.archived = 0)
                 ORDER BY c.last_activity_ms DESC, c.conversation_id ASC",
            )
            .map_err(|_| EngineError::CryptoFailure)?;
        let rows = stmt
            .query_map(params![account_id, i32::from(include_archived)], |r| {
                Ok((
                    r.get::<_, String>(0)?,
                    r.get::<_, String>(1)?,
                    r.get::<_, String>(2)?,
                    r.get::<_, String>(3)?,
                    r.get::<_, String>(4)?,
                    r.get::<_, String>(5)?,
                    r.get::<_, i64>(6)?,
                    r.get::<_, Option<Vec<u8>>>(7)?,
                    r.get::<_, i64>(8)?,
                    r.get::<_, i64>(9)?,
                    r.get::<_, Option<i64>>(10)?,
                ))
            })
            .map_err(|_| EngineError::CryptoFailure)?;
        let mut out = Vec::new();
        for row in rows {
            let (cid, plane, ext, suite, kind, privacy, enc, tc, arch, last_ms, epoch) =
                row.map_err(|_| EngineError::CryptoFailure)?;
            let title = match tc {
                Some(blob) => String::from_utf8(decrypt_field(
                    &pk,
                    account_id,
                    "conversations",
                    &cid,
                    &blob,
                )?)
                .unwrap_or_else(|_| ext.clone()),
                None => ext.clone(),
            };
            let meta = meta_map.get(&cid).cloned().unwrap_or_default();
            let my_self_id = if matches!(plane.as_str(), "relaymesh" | "bitchat") {
                my_mesh.as_str()
            } else {
                my_nostr.as_str()
            };
            let now_ts = now_ms() as i64;
            let unread_count: i64 = conn
                .query_row(
                    "SELECT COUNT(*)
                     FROM messages m
                     WHERE m.account_id = ?1
                       AND m.conversation_id = ?2
                       AND m.content_state = 'available'
                       AND (m.expires_at_ms IS NULL OR m.expires_at_ms > ?7)
                       AND m.created_at_ms > ?3
                       AND m.sender_external_id != ?4
                       AND m.sender_external_id != ?5
                       AND NOT EXISTS (
                           SELECT 1 FROM receipts r
                           WHERE r.account_id = m.account_id
                             AND r.message_id = m.message_id
                             AND r.peer_external_id = ?6
                             AND r.kind = 'read'
                       )",
                    params![
                        account_id,
                        cid,
                        meta.last_read_ms as i64,
                        my_nostr,
                        my_mesh,
                        my_self_id,
                        now_ts,
                    ],
                    |r| r.get(0),
                )
                .unwrap_or(0);
            out.push(ConversationView {
                conversation_id: cid,
                plane,
                external_id: ext,
                crypto_suite: suite,
                kind,
                privacy,
                encryption_enabled: enc != 0,
                title,
                archived: arch != 0,
                pinned: meta.pinned,
                muted: meta.muted,
                unread_count: unread_count.max(0) as u32,
                last_activity_ms: last_ms as u64,
                mls_epoch: epoch.map(|e| e as u64),
            });
        }
        out.sort_by(|a, b| {
            b.pinned
                .cmp(&a.pinned)
                .then_with(|| b.last_activity_ms.cmp(&a.last_activity_ms))
                .then_with(|| a.conversation_id.cmp(&b.conversation_id))
        });
        Ok(out)
    }

    pub fn upsert_participant(
        &self,
        account_id: &str,
        plane: &str,
        conversation_id: &str,
        peer_external_id: &str,
        membership: &str,
        role: &str,
    ) -> Result<(), EngineError> {
        let peer = self.upsert_peer(account_id, plane, peer_external_id, None, None, None)?;
        let conn = self.conn.lock().map_err(|_| EngineError::SessionClosed)?;
        conn.execute(
            "INSERT INTO participants(account_id, plane, conversation_id, peer_id, membership, role)
             VALUES (?1, ?2, ?3, ?4, ?5, ?6)
             ON CONFLICT(account_id, conversation_id, peer_id) DO UPDATE SET
               membership = excluded.membership,
               role = excluded.role",
            params![account_id, plane, conversation_id, peer.peer_id, membership, role],
        )
        .map_err(|_| EngineError::CryptoFailure)?;
        Ok(())
    }

    pub fn list_participants(
        &self,
        account_id: &str,
        conversation_id: &str,
    ) -> Result<Vec<ParticipantView>, EngineError> {
        self.ensure_unlocked(account_id)?;
        let conn = self.conn.lock().map_err(|_| EngineError::SessionClosed)?;
        let mut stmt = conn
            .prepare(
                "SELECT pa.peer_id, pe.external_id, pa.membership, pa.role, pe.trust
                 FROM participants pa
                 JOIN peers pe ON pe.account_id = pa.account_id AND pe.peer_id = pa.peer_id
                 WHERE pa.account_id = ?1 AND pa.conversation_id = ?2
                 ORDER BY pa.role DESC, pe.external_id ASC",
            )
            .map_err(|_| EngineError::CryptoFailure)?;
        let rows = stmt
            .query_map(params![account_id, conversation_id], |r| {
                Ok(ParticipantView {
                    peer_id: r.get(0)?,
                    external_id: r.get(1)?,
                    membership: r.get(2)?,
                    role: r.get(3)?,
                    trust: r.get(4)?,
                })
            })
            .map_err(|_| EngineError::CryptoFailure)?;
        let mut out = Vec::new();
        for item in rows {
            out.push(item.map_err(|_| EngineError::CryptoFailure)?);
        }
        Ok(out)
    }

    #[allow(clippy::too_many_arguments)]
    pub fn insert_or_get_message(
        &self,
        account_id: &str,
        plane: &str,
        conversation_id: &str,
        provider_event_id: Option<&str>,
        client_id: Option<&str>,
        sender_external_id: &str,
        kind: &str,
        body: Option<&MessageBodyEnvelope>,
        content_state: &str,
        relation_target: Option<&str>,
        created_at_ms: u64,
        expires_at_ms: Option<u64>,
        delivery_state: &str,
    ) -> Result<MessageViewDto, EngineError> {
        let secrets = self.load_account_secrets(account_id)?;
        let pk = secrets.projection_key()?;
        let received_ms = now_ms();
        {
            let conn = self.conn.lock().map_err(|_| EngineError::SessionClosed)?;
            if let Some(ev_id) = provider_event_id {
                let existing: Option<String> = conn
                    .query_row(
                        "SELECT message_id FROM messages
                         WHERE account_id = ?1 AND plane = ?2 AND conversation_id = ?3 AND provider_event_id = ?4",
                        params![account_id, plane, conversation_id, ev_id],
                        |r| r.get(0),
                    )
                    .optional()
                    .map_err(|_| EngineError::CryptoFailure)?;
                if let Some(mid) = existing {
                    drop(conn);
                    return self.get_message(account_id, &mid);
                }
            }
            if let Some(cid) = client_id {
                let existing: Option<String> = conn
                    .query_row(
                        "SELECT message_id FROM messages
                         WHERE account_id = ?1 AND plane = ?2 AND conversation_id = ?3
                           AND sender_external_id = ?4 AND client_id = ?5",
                        params![account_id, plane, conversation_id, sender_external_id, cid],
                        |r| r.get(0),
                    )
                    .optional()
                    .map_err(|_| EngineError::CryptoFailure)?;
                if let Some(mid) = existing {
                    if let Some(ev_id) = provider_event_id {
                        let _ = conn.execute(
                            "UPDATE messages SET provider_event_id = COALESCE(provider_event_id, ?1)
                             WHERE account_id = ?2 AND message_id = ?3",
                            params![ev_id, account_id, mid],
                        );
                    }
                    drop(conn);
                    return self.get_message(account_id, &mid);
                }
            }
            let message_id = Uuid::new_v4().to_string();
            let body_cipher = match (content_state, body) {
                ("available", Some(b)) => {
                    let encoded = serde_json::to_vec(b).map_err(|_| EngineError::CryptoFailure)?;
                    Some(encrypt_field(
                        &pk,
                        account_id,
                        "messages",
                        &message_id,
                        &encoded,
                    )?)
                }
                _ => None,
            };
            let valid_expiry = expires_at_ms.filter(|&exp| exp > created_at_ms);
            conn.execute(
                "INSERT INTO messages(account_id, message_id, plane, conversation_id, provider_event_id, client_id,
                                      sender_external_id, kind, body_cipher, content_state, relation_target_external_id,
                                      created_at_ms, received_at_ms, expires_at_ms, delivery_state)
                 VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12, ?13, ?14, ?15)",
                params![
                    account_id,
                    message_id,
                    plane,
                    conversation_id,
                    provider_event_id,
                    client_id,
                    sender_external_id,
                    kind,
                    body_cipher,
                    content_state,
                    relation_target,
                    created_at_ms as i64,
                    received_ms as i64,
                    valid_expiry.map(|v| v as i64),
                    delivery_state,
                ],
            )
            .map_err(|_| EngineError::InvalidRequest)?;
            if valid_expiry.is_none_or(|exp| exp > received_ms) {
                conn.execute(
                    "UPDATE conversations SET last_activity_ms = MAX(last_activity_ms, ?1)
                     WHERE account_id = ?2 AND conversation_id = ?3",
                    params![created_at_ms as i64, account_id, conversation_id],
                )
                .map_err(|_| EngineError::CryptoFailure)?;
            }
            drop(conn);
            self.get_message_internal(account_id, &message_id, false)
        }
    }

    pub fn apply_reaction(
        &self,
        account_id: &str,
        conversation_id: &str,
        target_id_or_event: &str,
        sender_external_id: &str,
        emoji: &str,
    ) -> Result<Option<MessageViewDto>, EngineError> {
        let clean_emoji = emoji.trim();
        if clean_emoji.is_empty()
            || clean_emoji.len() > 64
            || clean_emoji.chars().count() > 16
            || clean_emoji.chars().any(char::is_control)
        {
            return Err(EngineError::InvalidRequest);
        }
        let secrets = self.load_account_secrets(account_id)?;
        let pk = secrets.projection_key()?;
        let target: Option<(String, Option<Vec<u8>>)> = {
            let conn = self.conn.lock().map_err(|_| EngineError::SessionClosed)?;
            conn.query_row(
                "SELECT message_id, body_cipher FROM messages
                 WHERE account_id = ?1 AND conversation_id = ?2
                   AND content_state = 'available'
                   AND (message_id = ?3 OR provider_event_id = ?3 OR client_id = ?3)
                 LIMIT 1",
                params![account_id, conversation_id, target_id_or_event],
                |r| Ok((r.get(0)?, r.get(1)?)),
            )
            .optional()
            .map_err(|_| EngineError::CryptoFailure)?
        };
        let Some((message_id, Some(blob))) = target else {
            return Ok(None);
        };
        let plain = Zeroizing::new(decrypt_field(
            &pk,
            account_id,
            "messages",
            &message_id,
            &blob,
        )?);
        let mut env: MessageBodyEnvelope =
            serde_json::from_slice(&plain).map_err(|_| EngineError::CryptoFailure)?;
        if !env.reactions.contains_key(clean_emoji) && env.reactions.len() >= 32 {
            return Ok(None);
        }
        let senders = env.reactions.entry(clean_emoji.to_owned()).or_default();
        if !senders.iter().any(|s| s == sender_external_id) {
            if senders.len() >= 256 {
                return Ok(None);
            }
            senders.push(sender_external_id.to_owned());
        }
        let encoded =
            Zeroizing::new(serde_json::to_vec(&env).map_err(|_| EngineError::CryptoFailure)?);
        let updated_blob = encrypt_field(&pk, account_id, "messages", &message_id, &encoded)?;
        {
            let conn = self.conn.lock().map_err(|_| EngineError::SessionClosed)?;
            conn.execute(
                "UPDATE messages SET body_cipher = ?1 WHERE account_id = ?2 AND message_id = ?3",
                params![updated_blob, account_id, message_id],
            )
            .map_err(|_| EngineError::CryptoFailure)?;
        }
        self.get_message(account_id, &message_id).map(Some)
    }

    pub fn edit_message(
        &self,
        account_id: &str,
        conversation_id: &str,
        target_id_or_event: &str,
        sender_external_id: &str,
        replacement_text: &str,
    ) -> Result<MessageViewDto, EngineError> {
        if replacement_text.trim().is_empty() {
            return Err(EngineError::InvalidRequest);
        }
        if replacement_text.len() > ONLINE_MAX_TEXT_BYTES {
            return Err(EngineError::PayloadTooLarge);
        }
        let secrets = self.load_account_secrets(account_id)?;
        let pk = secrets.projection_key()?;
        let (message_id, blob): (String, Vec<u8>) = {
            let conn = self.conn.lock().map_err(|_| EngineError::SessionClosed)?;
            conn.query_row(
                "SELECT message_id, body_cipher FROM messages
                 WHERE account_id = ?1 AND conversation_id = ?2
                   AND sender_external_id = ?3 AND content_state = 'available'
                   AND (message_id = ?4 OR provider_event_id = ?4 OR client_id = ?4)
                 LIMIT 1",
                params![
                    account_id,
                    conversation_id,
                    sender_external_id,
                    target_id_or_event
                ],
                |r| Ok((r.get(0)?, r.get(1)?)),
            )
            .optional()
            .map_err(|_| EngineError::CryptoFailure)?
            .ok_or(EngineError::InvalidRequest)?
        };
        let plain = Zeroizing::new(decrypt_field(
            &pk,
            account_id,
            "messages",
            &message_id,
            &blob,
        )?);
        let mut env: MessageBodyEnvelope =
            serde_json::from_slice(&plain).map_err(|_| EngineError::CryptoFailure)?;
        env.text = replacement_text.to_owned();
        env.edited = true;
        let encoded =
            Zeroizing::new(serde_json::to_vec(&env).map_err(|_| EngineError::CryptoFailure)?);
        let updated_blob = encrypt_field(&pk, account_id, "messages", &message_id, &encoded)?;
        {
            let conn = self.conn.lock().map_err(|_| EngineError::SessionClosed)?;
            conn.execute(
                "UPDATE messages SET body_cipher = ?1 WHERE account_id = ?2 AND message_id = ?3",
                params![updated_blob, account_id, message_id],
            )
            .map_err(|_| EngineError::CryptoFailure)?;
        }
        self.get_message(account_id, &message_id)
    }

    pub fn redact_message(
        &self,
        account_id: &str,
        conversation_id: &str,
        target_id_or_event: &str,
        sender_external_id: &str,
    ) -> Result<MessageViewDto, EngineError> {
        let secrets = self.load_account_secrets(account_id)?;
        let pk = secrets.projection_key()?;
        let (message_id, cache_paths, staged_hashes): (String, Vec<String>, Vec<String>) = {
            let conn = self.conn.lock().map_err(|_| EngineError::SessionClosed)?;
            let mid: String = conn
                .query_row(
                    "SELECT message_id FROM messages
                     WHERE account_id = ?1 AND conversation_id = ?2
                       AND sender_external_id = ?3
                       AND (message_id = ?4 OR provider_event_id = ?4 OR client_id = ?4)
                     LIMIT 1",
                    params![
                        account_id,
                        conversation_id,
                        sender_external_id,
                        target_id_or_event
                    ],
                    |r| r.get(0),
                )
                .optional()
                .map_err(|_| EngineError::CryptoFailure)?
                .ok_or(EngineError::InvalidRequest)?;
            let mut paths = Vec::new();
            let mut hashes = Vec::new();
            if let Ok(mut stmt) = conn.prepare(
                "SELECT attachment_id, descriptor_cipher, cache_path_cipher FROM attachments
                 WHERE account_id = ?1 AND message_id = ?2",
            ) && let Ok(rows) = stmt.query_map(params![account_id, mid], |r| {
                Ok((
                    r.get::<_, String>(0)?,
                    r.get::<_, Vec<u8>>(1)?,
                    r.get::<_, Option<Vec<u8>>>(2)?,
                ))
            }) {
                for (aid, desc_blob, path_blob) in rows.flatten() {
                    if let Some(pb) = path_blob
                        && let Ok(plain) =
                            decrypt_field(&pk, account_id, "attachments_path", &aid, &pb)
                        && let Ok(p) = String::from_utf8(plain)
                    {
                        paths.push(p);
                    }
                    if let Ok(raw) = decrypt_field(&pk, account_id, "attachments", &aid, &desc_blob)
                        && let Ok(desc) = serde_json::from_slice::<AttachmentDescriptor>(&raw)
                        && desc.ciphertext_sha256.len() == 64
                        && desc
                            .ciphertext_sha256
                            .bytes()
                            .all(|b| b.is_ascii_hexdigit())
                    {
                        hashes.push(desc.ciphertext_sha256.clone());
                    }
                }
            }
            conn.execute(
                "UPDATE attachments
                 SET cache_path_cipher = NULL, state = 'deleted'
                 WHERE account_id = ?1 AND message_id = ?2",
                params![account_id, mid],
            )
            .map_err(|_| EngineError::CryptoFailure)?;
            conn.execute(
                "UPDATE messages SET body_cipher = NULL, content_state = 'redacted'
                 WHERE account_id = ?1 AND message_id = ?2",
                params![account_id, mid],
            )
            .map_err(|_| EngineError::CryptoFailure)?;
            (mid, paths, hashes)
        };
        for p in cache_paths {
            self.safe_remove_cached_attachment(&p);
        }
        for h in staged_hashes {
            let _ = std::fs::remove_file(self.data_dir.join("blossom_staging").join(h));
        }
        self.get_message(account_id, &message_id)
    }

    pub fn apply_reaction_by_event_id(
        &self,
        account_id: &str,
        plane: &str,
        target_event_id: &str,
        sender_external_id: &str,
        emoji: &str,
    ) -> Result<Option<MessageViewDto>, EngineError> {
        let cid: Option<String> = {
            let conn = self.conn.lock().map_err(|_| EngineError::SessionClosed)?;
            conn.query_row(
                "SELECT conversation_id FROM messages
                 WHERE account_id = ?1 AND plane = ?2
                   AND content_state = 'available'
                   AND (provider_event_id = ?3 OR message_id = ?3)
                 LIMIT 1",
                params![account_id, plane, target_event_id],
                |r| r.get(0),
            )
            .optional()
            .map_err(|_| EngineError::CryptoFailure)?
        };
        let Some(conversation_id) = cid else {
            return Ok(None);
        };
        self.apply_reaction(
            account_id,
            &conversation_id,
            target_event_id,
            sender_external_id,
            emoji,
        )
    }

    pub fn redact_message_by_event_id(
        &self,
        account_id: &str,
        plane: &str,
        target_event_id: &str,
        sender_external_id: &str,
    ) -> Result<Option<MessageViewDto>, EngineError> {
        let cid: Option<String> = {
            let conn = self.conn.lock().map_err(|_| EngineError::SessionClosed)?;
            conn.query_row(
                "SELECT conversation_id FROM messages
                 WHERE account_id = ?1 AND plane = ?2
                   AND sender_external_id = ?3
                   AND (provider_event_id = ?4 OR message_id = ?4)
                 LIMIT 1",
                params![account_id, plane, sender_external_id, target_event_id],
                |r| r.get(0),
            )
            .optional()
            .map_err(|_| EngineError::CryptoFailure)?
        };
        let Some(conversation_id) = cid else {
            return Ok(None);
        };
        self.redact_message(
            account_id,
            &conversation_id,
            target_event_id,
            sender_external_id,
        )
        .map(Some)
    }

    pub fn update_conversation_title(
        &self,
        account_id: &str,
        plane: &str,
        external_id: &str,
        new_title: &str,
    ) -> Result<Option<ConversationView>, EngineError> {
        let trimmed: String = new_title
            .trim()
            .chars()
            .filter(|c| !c.is_control())
            .take(256)
            .collect();
        if trimmed.is_empty() {
            return Ok(None);
        }
        let secrets = self.load_account_secrets(account_id)?;
        let pk = secrets.projection_key()?;
        let cid: Option<String> = {
            let conn = self.conn.lock().map_err(|_| EngineError::SessionClosed)?;
            conn.query_row(
                "SELECT conversation_id FROM conversations
                 WHERE account_id = ?1 AND plane = ?2 AND external_id = ?3
                 LIMIT 1",
                params![account_id, plane, external_id],
                |r| r.get(0),
            )
            .optional()
            .map_err(|_| EngineError::CryptoFailure)?
        };
        let Some(conversation_id) = cid else {
            return Ok(None);
        };
        let cipher = encrypt_field(
            &pk,
            account_id,
            "conversations",
            &conversation_id,
            trimmed.as_bytes(),
        )?;
        {
            let conn = self.conn.lock().map_err(|_| EngineError::SessionClosed)?;
            conn.execute(
                "UPDATE conversations SET title_cipher = ?1 WHERE account_id = ?2 AND conversation_id = ?3",
                params![cipher, account_id, conversation_id],
            )
            .map_err(|_| EngineError::CryptoFailure)?;
        }
        self.get_conversation(account_id, &conversation_id)
            .map(Some)
    }

    pub fn update_message_delivery(
        &self,
        account_id: &str,
        message_id: &str,
        next_state: &str,
        provider_event_id: Option<&str>,
    ) -> Result<(), EngineError> {
        if !matches!(
            next_state,
            "queued"
                | "sending"
                | "accepted"
                | "carried"
                | "delivered"
                | "read"
                | "uncertain"
                | "failed"
                | "expired"
        ) {
            return Err(EngineError::InvalidRequest);
        }
        let rank = |s: &str| match s {
            "read" => 6,
            "delivered" => 5,
            "accepted" => 4,
            "carried" => 3,
            "sending" => 2,
            "queued" => 1,
            _ => 0,
        };
        let conn = self.conn.lock().map_err(|_| EngineError::SessionClosed)?;
        let current: Option<String> = conn
            .query_row(
                "SELECT delivery_state FROM messages WHERE account_id = ?1 AND message_id = ?2",
                params![account_id, message_id],
                |r| r.get(0),
            )
            .optional()
            .map_err(|_| EngineError::CryptoFailure)?;
        let Some(cur) = current else {
            return Ok(());
        };
        let keep_current = (cur == "expired" && rank(next_state) < 5)
            || (rank(&cur) >= 3 && rank(&cur) > rank(next_state) && next_state != "expired");
        let effective = if keep_current {
            cur.as_str()
        } else {
            next_state
        };
        conn.execute(
            "UPDATE messages
             SET delivery_state = ?1,
                 provider_event_id = COALESCE(provider_event_id, ?2)
             WHERE account_id = ?3 AND message_id = ?4",
            params![effective, provider_event_id, account_id, message_id],
        )
        .map_err(|_| EngineError::CryptoFailure)?;
        Ok(())
    }

    pub fn record_receipt(
        &self,
        account_id: &str,
        plane: &str,
        message_id_or_event: &str,
        peer_external_id: &str,
        kind: &str,
        proof_level: &str,
    ) -> Result<Option<String>, EngineError> {
        self.ensure_unlocked(account_id)?;
        let found: Option<(String, String)> = {
            let conn = self.conn.lock().map_err(|_| EngineError::SessionClosed)?;
            let row: Option<(String, String)> = conn
                .query_row(
                    "SELECT message_id, sender_external_id FROM messages
                     WHERE account_id = ?1 AND plane = ?2
                       AND (message_id = ?3 OR provider_event_id = ?3 OR client_id = ?3)
                     LIMIT 1",
                    params![account_id, plane, message_id_or_event],
                    |r| Ok((r.get(0)?, r.get(1)?)),
                )
                .optional()
                .map_err(|_| EngineError::CryptoFailure)?;
            if let Some((ref m, ref sender)) = row {
                if sender == peer_external_id {
                    return Ok(None);
                }
                conn.execute(
                    "INSERT OR REPLACE INTO receipts(account_id, plane, message_id, peer_external_id, kind, proof_level, received_at_ms)
                     VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7)",
                    params![account_id, plane, m, peer_external_id, kind, proof_level, now_ms() as i64],
                )
                .map_err(|_| EngineError::InvalidRequest)?;
            }
            row
        };
        if let Some((ref m, _)) = found {
            self.update_message_delivery(account_id, m, kind, None)?;
            return Ok(Some(m.clone()));
        }
        Ok(None)
    }

    pub fn insert_attachment(
        &self,
        account_id: &str,
        message_id: &str,
        descriptor: &AttachmentDescriptor,
        local_cache_path: Option<&str>,
        state: &str,
    ) -> Result<AttachmentView, EngineError> {
        let secrets = self.load_account_secrets(account_id)?;
        let pk = secrets.projection_key()?;
        let attachment_id = Uuid::new_v4().to_string();
        let desc_cipher = encrypt_field(
            &pk,
            account_id,
            "attachments",
            &attachment_id,
            &serde_json::to_vec(descriptor).map_err(|_| EngineError::CryptoFailure)?,
        )?;
        let path_cipher = match local_cache_path {
            Some(p) => Some(encrypt_field(
                &pk,
                account_id,
                "attachments_path",
                &attachment_id,
                p.as_bytes(),
            )?),
            None => None,
        };
        let meta_key = self.metadata_subkey()?;
        let cleanup_path_cipher = match local_cache_path {
            Some(p) => Some(encrypt_field(
                &meta_key,
                account_id,
                "attachment_cleanup_path",
                &attachment_id,
                p.as_bytes(),
            )?),
            None => None,
        };
        let conn = self.conn.lock().map_err(|_| EngineError::SessionClosed)?;
        conn.execute(
            "INSERT INTO attachments(account_id, attachment_id, message_id, descriptor_cipher, cache_path_cipher, key_ref, ciphertext_sha256, bytes, state)
             VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9)",
            params![
                account_id,
                attachment_id,
                message_id,
                desc_cipher,
                path_cipher,
                format!("msg:{message_id}"),
                descriptor.ciphertext_sha256,
                descriptor.bytes as i64,
                state,
            ],
        )
        .map_err(|_| EngineError::InvalidRequest)?;
        let _ = conn.execute(
            "INSERT OR REPLACE INTO engine_attachment_cleanup(account_id, attachment_id, message_id, path_cipher, staged_hash)
             VALUES (?1, ?2, ?3, ?4, ?5)",
            params![
                account_id,
                attachment_id,
                message_id,
                cleanup_path_cipher,
                descriptor.ciphertext_sha256,
            ],
        );
        Ok(AttachmentView {
            attachment_id,
            message_id: message_id.to_owned(),
            file_name: descriptor.file_name.clone(),
            mime_type: descriptor.mime_type.clone(),
            url: descriptor.url.clone(),
            ciphertext_sha256: descriptor.ciphertext_sha256.clone(),
            bytes: descriptor.bytes,
            state: state.to_owned(),
            local_cache_path: local_cache_path.map(str::to_owned),
            duration_ms: descriptor.duration_ms,
            waveform: descriptor.waveform.clone(),
            thumbnail_b64: descriptor.thumbnail_b64.clone(),
        })
    }

    pub fn get_attachment_descriptor(
        &self,
        account_id: &str,
        attachment_id: &str,
    ) -> Result<(String, AttachmentDescriptor, String, Option<String>), EngineError> {
        let secrets = self.load_account_secrets(account_id)?;
        let pk = secrets.projection_key()?;
        let conn = self.conn.lock().map_err(|_| EngineError::SessionClosed)?;
        let (message_id, desc_blob, path_blob, state): (String, Vec<u8>, Option<Vec<u8>>, String) =
            conn.query_row(
                "SELECT message_id, descriptor_cipher, cache_path_cipher, state
                 FROM attachments WHERE account_id = ?1 AND attachment_id = ?2",
                params![account_id, attachment_id],
                |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?)),
            )
            .optional()
            .map_err(|_| EngineError::CryptoFailure)?
            .ok_or(EngineError::InvalidRequest)?;
        let desc: AttachmentDescriptor = serde_json::from_slice(&decrypt_field(
            &pk,
            account_id,
            "attachments",
            attachment_id,
            &desc_blob,
        )?)
        .map_err(|_| EngineError::CryptoFailure)?;
        let cache_path = match path_blob {
            Some(b) => String::from_utf8(decrypt_field(
                &pk,
                account_id,
                "attachments_path",
                attachment_id,
                &b,
            )?)
            .ok(),
            None => None,
        };
        Ok((message_id, desc, state, cache_path))
    }

    pub fn evict_attachment_cache(
        &self,
        account_id: &str,
        attachment_id: &str,
    ) -> Result<bool, EngineError> {
        let (_, desc, state, cached) = self.get_attachment_descriptor(account_id, attachment_id)?;
        let Some(path) = cached else {
            return Ok(false);
        };
        let hash = &desc.ciphertext_sha256;
        let dir = self.data_dir.join("attachments").join(account_id);
        let path = Path::new(&path);
        if state != "available"
            || !matches!(
                url::Url::parse(&desc.url).ok().as_ref().map(|u| u.scheme()),
                Some("http" | "https")
            )
            || hash.len() != 64
            || !hash.bytes().all(|b| b.is_ascii_hexdigit())
            || path.parent() != Some(dir.as_path())
            || !path
                .file_name()
                .and_then(|s| s.to_str())
                .is_some_and(|s| s.starts_with(&format!("{}_", &hash[..16])))
            || !dir.canonicalize().is_ok_and(|parent| {
                self.data_dir
                    .canonicalize()
                    .is_ok_and(|root| parent == root.join("attachments").join(account_id))
            })
        {
            return Err(EngineError::InvalidRequest);
        }
        let conn = self.conn.lock().map_err(|_| EngineError::SessionClosed)?;
        // The same cached object can belong to multiple messages. Never break a second reference.
        let shared: bool = conn.query_row(
            "SELECT EXISTS(SELECT 1 FROM attachments WHERE account_id=?1 AND attachment_id<>?2 AND ciphertext_sha256=?3 AND cache_path_cipher IS NOT NULL)",
            params![account_id,attachment_id,hash], |row| row.get(0)).map_err(|_| EngineError::CryptoFailure)?;
        if shared {
            return Ok(false);
        }
        match fs::symlink_metadata(path) {
            Ok(m) if m.is_file() => {
                fs::remove_file(path).map_err(|_| EngineError::CryptoFailure)?
            }
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => {}
            _ => return Err(EngineError::InvalidRequest),
        }
        conn.execute("UPDATE attachments SET cache_path_cipher=NULL, state='pending' WHERE account_id=?1 AND attachment_id=?2 AND state='available'",
            params![account_id,attachment_id]).map_err(|_| EngineError::CryptoFailure)?;
        Ok(true)
    }

    /// Encrypts attachment plaintext bytes for at-rest storage on disk (`RCAT1 || ChaCha20-Poly1305`)
    /// using a dedicated subkey derived from the account's PIN-wrapped `projection_key` (Alert #4).
    pub fn encrypt_cached_attachment_bytes(
        &self,
        account_id: &str,
        file_tag: &str,
        plaintext: &[u8],
    ) -> Result<Vec<u8>, EngineError> {
        let secrets = self.load_account_secrets(account_id)?;
        let pk = secrets.projection_key()?;
        let cache_key = derive_subkey(&pk, b"attachment-cache-v1")?;
        let enc = encrypt_field(
            &cache_key,
            account_id,
            "attachment_cache_v1",
            file_tag,
            plaintext,
        )?;
        let mut out = Vec::with_capacity(ATTACHMENT_CACHE_MAGIC.len() + enc.len());
        out.extend_from_slice(ATTACHMENT_CACHE_MAGIC);
        out.extend_from_slice(&enc);
        Ok(out)
    }

    /// Reads and decrypts a cached attachment file in RAM without ever exposing plaintext
    /// on flash storage (Alert #4). Transparently supports legacy pre-upgrade files.
    pub fn read_cached_attachment_bytes(
        &self,
        account_id: &str,
        attachment_id: &str,
    ) -> Result<Zeroizing<Vec<u8>>, EngineError> {
        let (_, desc, _, maybe_path) = self.get_attachment_descriptor(account_id, attachment_id)?;
        let path_str = maybe_path.ok_or(EngineError::InvalidRequest)?;
        let path = Path::new(&path_str);
        if path
            .components()
            .any(|c| matches!(c, std::path::Component::ParentDir))
        {
            return Err(EngineError::InvalidRequest);
        }
        let meta = fs::symlink_metadata(path).map_err(|_| EngineError::InvalidRequest)?;
        if !meta.file_type().is_file() || meta.len() > 26 * 1024 * 1024 {
            return Err(EngineError::PayloadTooLarge);
        }
        let raw = Zeroizing::new(fs::read(path).map_err(|_| EngineError::InvalidRequest)?);
        if raw.len() <= ATTACHMENT_CACHE_MAGIC.len()
            || &raw[..ATTACHMENT_CACHE_MAGIC.len()] != ATTACHMENT_CACHE_MAGIC
        {
            // Fail closed: never read unencrypted plaintext attachment cache files.
            return Err(EngineError::CryptoFailure);
        }
        let secrets = self.load_account_secrets(account_id)?;
        let pk = secrets.projection_key()?;
        let cache_key = derive_subkey(&pk, b"attachment-cache-v1")?;
        let file_tag = path
            .file_name()
            .and_then(|s| s.to_str())
            .unwrap_or(&desc.ciphertext_sha256);
        let plain = decrypt_field(
            &cache_key,
            account_id,
            "attachment_cache_v1",
            file_tag,
            &raw[ATTACHMENT_CACHE_MAGIC.len()..],
        )?;
        Ok(Zeroizing::new(plain))
    }

    pub fn update_attachment_downloaded(
        &self,
        account_id: &str,
        attachment_id: &str,
        local_cache_path: &str,
    ) -> Result<(), EngineError> {
        let secrets = self.load_account_secrets(account_id)?;
        let pk = secrets.projection_key()?;
        let path_cipher = encrypt_field(
            &pk,
            account_id,
            "attachments_path",
            attachment_id,
            local_cache_path.as_bytes(),
        )?;
        let meta_key = self.metadata_subkey()?;
        let cleanup_path_cipher = encrypt_field(
            &meta_key,
            account_id,
            "attachment_cleanup_path",
            attachment_id,
            local_cache_path.as_bytes(),
        )?;
        let conn = self.conn.lock().map_err(|_| EngineError::SessionClosed)?;
        conn.execute(
            "UPDATE attachments SET cache_path_cipher = ?1, state = 'available'
             WHERE account_id = ?2 AND attachment_id = ?3",
            params![path_cipher, account_id, attachment_id],
        )
        .map_err(|_| EngineError::CryptoFailure)?;
        // Always upsert into `engine_attachment_cleanup` so disappearing message sweeps
        // never orphan downloaded cache files (Round-2 #9).
        let att_meta: Option<(String, String)> = conn
            .query_row(
                "SELECT message_id, ciphertext_sha256 FROM attachments
                 WHERE account_id = ?1 AND attachment_id = ?2",
                params![account_id, attachment_id],
                |r| Ok((r.get(0)?, r.get(1)?)),
            )
            .optional()
            .map_err(|_| EngineError::CryptoFailure)?;
        if let Some((message_id, staged_hash)) = att_meta {
            let _ = conn.execute(
                "INSERT INTO engine_attachment_cleanup(account_id, attachment_id, message_id, path_cipher, staged_hash)
                 VALUES (?1, ?2, ?3, ?4, ?5)
                 ON CONFLICT(account_id, attachment_id) DO UPDATE SET
                   path_cipher = excluded.path_cipher,
                   staged_hash = COALESCE(engine_attachment_cleanup.staged_hash, excluded.staged_hash)",
                params![
                    account_id,
                    attachment_id,
                    message_id,
                    cleanup_path_cipher,
                    staged_hash,
                ],
            );
        }
        Ok(())
    }

    pub fn list_attachments_for_message(
        &self,
        account_id: &str,
        pk: &[u8; 32],
        conn: &Connection,
        message_id: &str,
    ) -> Result<Vec<AttachmentView>, EngineError> {
        let mut stmt = conn
            .prepare(
                "SELECT attachment_id, descriptor_cipher, cache_path_cipher, state
                 FROM attachments WHERE account_id = ?1 AND message_id = ?2",
            )
            .map_err(|_| EngineError::CryptoFailure)?;
        let rows = stmt
            .query_map(params![account_id, message_id], |r| {
                Ok((
                    r.get::<_, String>(0)?,
                    r.get::<_, Vec<u8>>(1)?,
                    r.get::<_, Option<Vec<u8>>>(2)?,
                    r.get::<_, String>(3)?,
                ))
            })
            .map_err(|_| EngineError::CryptoFailure)?;
        let mut out = Vec::new();
        for row in rows {
            let (aid, desc_blob, path_blob, state) = row.map_err(|_| EngineError::CryptoFailure)?;
            let desc: AttachmentDescriptor = serde_json::from_slice(&decrypt_field(
                pk,
                account_id,
                "attachments",
                &aid,
                &desc_blob,
            )?)
            .map_err(|_| EngineError::CryptoFailure)?;
            let cache_path = match path_blob {
                Some(b) => {
                    String::from_utf8(decrypt_field(pk, account_id, "attachments_path", &aid, &b)?)
                        .ok()
                }
                None => None,
            };
            out.push(AttachmentView {
                attachment_id: aid,
                message_id: message_id.to_owned(),
                file_name: desc.file_name.clone(),
                mime_type: desc.mime_type.clone(),
                url: desc.url.clone(),
                ciphertext_sha256: desc.ciphertext_sha256.clone(),
                bytes: desc.bytes,
                state,
                local_cache_path: cache_path,
                duration_ms: desc.duration_ms,
                waveform: desc.waveform.clone(),
                thumbnail_b64: desc.thumbnail_b64.clone(),
            });
        }
        Ok(out)
    }

    pub fn get_message(
        &self,
        account_id: &str,
        message_id: &str,
    ) -> Result<MessageViewDto, EngineError> {
        self.get_message_internal(account_id, message_id, true)
    }

    pub(crate) fn personal_star_target(
        &self,
        account_id: &str,
        conversation_id: &str,
        event_id: &str,
    ) -> Result<Option<String>, EngineError> {
        self.ensure_unlocked(account_id)?;
        self.conn.lock().map_err(|_| EngineError::SessionClosed)?
            .query_row(
                "SELECT message_id FROM messages WHERE account_id = ?1 AND conversation_id = ?2
                 AND provider_event_id = ?3 AND content_state = 'available' AND expires_at_ms IS NULL",
                params![account_id, conversation_id, event_id],
                |r| r.get(0),
            )
            .optional()
            .map_err(|_| EngineError::CryptoFailure)
    }

    pub fn find_message_by_client_id(
        &self,
        account_id: &str,
        plane: &str,
        conversation_id: &str,
        sender_external_id: &str,
        client_id: &str,
    ) -> Result<Option<MessageViewDto>, EngineError> {
        self.ensure_unlocked(account_id)?;
        let mid: Option<String> = {
            let conn = self.conn.lock().map_err(|_| EngineError::SessionClosed)?;
            conn.query_row(
                "SELECT message_id FROM messages
                 WHERE account_id = ?1 AND plane = ?2 AND conversation_id = ?3
                   AND sender_external_id = ?4 AND client_id = ?5",
                params![
                    account_id,
                    plane,
                    conversation_id,
                    sender_external_id,
                    client_id
                ],
                |r| r.get(0),
            )
            .optional()
            .map_err(|_| EngineError::CryptoFailure)?
        };
        match mid {
            Some(id) => self.get_message(account_id, &id).map(Some),
            None => Ok(None),
        }
    }

    fn get_message_internal(
        &self,
        account_id: &str,
        message_id: &str,
        enforce_expiry: bool,
    ) -> Result<MessageViewDto, EngineError> {
        let secrets = self.load_account_secrets(account_id)?;
        let pk = secrets.projection_key()?;
        let min_expiry_ts = if enforce_expiry {
            now_ms() as i64
        } else {
            i64::MIN
        };
        let conn = self.conn.lock().map_err(|_| EngineError::SessionClosed)?;
        let row = conn
            .query_row(
                "SELECT message_id, conversation_id, plane, provider_event_id, client_id,
                        sender_external_id, kind, body_cipher, content_state,
                        relation_target_external_id, created_at_ms, expires_at_ms, delivery_state
                 FROM messages
                 WHERE account_id = ?1 AND message_id = ?2
                   AND (expires_at_ms IS NULL OR expires_at_ms > ?3)",
                params![account_id, message_id, min_expiry_ts],
                |r| {
                    Ok((
                        r.get::<_, String>(0)?,
                        r.get::<_, String>(1)?,
                        r.get::<_, String>(2)?,
                        r.get::<_, Option<String>>(3)?,
                        r.get::<_, Option<String>>(4)?,
                        r.get::<_, String>(5)?,
                        r.get::<_, String>(6)?,
                        r.get::<_, Option<Vec<u8>>>(7)?,
                        r.get::<_, String>(8)?,
                        r.get::<_, Option<String>>(9)?,
                        r.get::<_, i64>(10)?,
                        r.get::<_, Option<i64>>(11)?,
                        r.get::<_, String>(12)?,
                    ))
                },
            )
            .optional()
            .map_err(|_| EngineError::CryptoFailure)?
            .ok_or(EngineError::InvalidRequest)?;
        self.decode_message_row(account_id, &pk, &conn, row)
    }

    #[allow(clippy::type_complexity)]
    fn decode_message_row(
        &self,
        account_id: &str,
        pk: &[u8; 32],
        conn: &Connection,
        row: (
            String,
            String,
            String,
            Option<String>,
            Option<String>,
            String,
            String,
            Option<Vec<u8>>,
            String,
            Option<String>,
            i64,
            Option<i64>,
            String,
        ),
    ) -> Result<MessageViewDto, EngineError> {
        let (
            mid,
            cid,
            plane,
            ev_id,
            client_id,
            sender,
            kind,
            body_blob,
            cstate,
            rel,
            created,
            exp,
            dstate,
        ) = row;
        let (decrypted_body, raw_reply_to, reactions, edited, effective_state) =
            if cstate == "available" {
                match body_blob {
                    Some(blob) => match decrypt_field(pk, account_id, "messages", &mid, &blob)
                        .and_then(|p| {
                            serde_json::from_slice::<MessageBodyEnvelope>(&p)
                                .map_err(|_| EngineError::CryptoFailure)
                        }) {
                        Ok(env) => (
                            Some(env.text),
                            env.reply_to.or(rel),
                            env.reactions,
                            env.edited,
                            cstate,
                        ),
                        Err(_) => (
                            None,
                            rel,
                            std::collections::BTreeMap::new(),
                            false,
                            "undecryptable".to_owned(),
                        ),
                    },
                    None => (
                        None,
                        rel,
                        std::collections::BTreeMap::new(),
                        false,
                        "undecryptable".to_owned(),
                    ),
                }
            } else {
                (None, rel, std::collections::BTreeMap::new(), false, cstate)
            };
        let reply_to_id = match raw_reply_to {
            Some(ref target) if !target.is_empty() => conn
                .query_row(
                    "SELECT message_id FROM messages
                     WHERE account_id = ?1 AND conversation_id = ?2
                       AND (message_id = ?3 OR provider_event_id = ?3 OR client_id = ?3)
                     LIMIT 1",
                    params![account_id, &cid, target],
                    |r| r.get::<_, String>(0),
                )
                .optional()
                .ok()
                .flatten()
                .or(raw_reply_to),
            _ => raw_reply_to,
        };
        let attachments = self.list_attachments_for_message(account_id, pk, conn, &mid)?;
        Ok(MessageViewDto {
            message_id: mid,
            conversation_id: cid,
            plane,
            provider_event_id: ev_id,
            client_id,
            sender_external_id: sender,
            kind,
            created_at_ms: created as u64,
            expires_at_ms: exp.map(|v| v as u64),
            content_state: effective_state,
            delivery_state: dstate,
            decrypted_body,
            reply_to_id,
            reactions,
            edited,
            attachments,
        })
    }

    pub fn timeline_page(
        &self,
        account_id: &str,
        conversation_id: &str,
        cursor: Option<&str>,
        limit: usize,
    ) -> Result<TimelinePageDto, EngineError> {
        if !(1..=100).contains(&limit) {
            return Err(EngineError::InvalidRequest);
        }
        self.sweep_expired(account_id)?;
        let secrets = self.load_account_secrets(account_id)?;
        let pk = secrets.projection_key()?;
        let cursor_parts: Option<(i64, String)> = match cursor {
            Some(c) if !c.is_empty() => {
                let (ts_s, mid) = c.split_once(':').ok_or(EngineError::InvalidRequest)?;
                let ts = ts_s
                    .parse::<i64>()
                    .map_err(|_| EngineError::InvalidRequest)?;
                Some((ts, mid.to_owned()))
            }
            _ => None,
        };
        let conn = self.conn.lock().map_err(|_| EngineError::SessionClosed)?;
        let now_ts = now_ms() as i64;
        let fetch_limit = (limit + 1) as i64;
        let mut raw_rows = Vec::new();
        if let Some((before_ts, before_id)) = cursor_parts {
            let mut stmt = conn
                .prepare(
                    "SELECT message_id, conversation_id, plane, provider_event_id, client_id,
                            sender_external_id, kind, body_cipher, content_state,
                            relation_target_external_id, created_at_ms, expires_at_ms, delivery_state
                     FROM messages
                     WHERE account_id = ?1 AND conversation_id = ?2
                       AND (expires_at_ms IS NULL OR expires_at_ms > ?6)
                       AND (created_at_ms < ?3 OR (created_at_ms = ?3 AND message_id < ?4))
                     ORDER BY created_at_ms DESC, message_id DESC
                     LIMIT ?5",
                )
                .map_err(|_| EngineError::CryptoFailure)?;
            let mapped = stmt
                .query_map(
                    params![
                        account_id,
                        conversation_id,
                        before_ts,
                        before_id,
                        fetch_limit,
                        now_ts,
                    ],
                    |r| {
                        Ok((
                            r.get(0)?,
                            r.get(1)?,
                            r.get(2)?,
                            r.get(3)?,
                            r.get(4)?,
                            r.get(5)?,
                            r.get(6)?,
                            r.get(7)?,
                            r.get(8)?,
                            r.get(9)?,
                            r.get(10)?,
                            r.get(11)?,
                            r.get(12)?,
                        ))
                    },
                )
                .map_err(|_| EngineError::CryptoFailure)?;
            for item in mapped {
                raw_rows.push(item.map_err(|_| EngineError::CryptoFailure)?);
            }
        } else {
            let mut stmt = conn
                .prepare(
                    "SELECT message_id, conversation_id, plane, provider_event_id, client_id,
                            sender_external_id, kind, body_cipher, content_state,
                            relation_target_external_id, created_at_ms, expires_at_ms, delivery_state
                     FROM messages
                     WHERE account_id = ?1 AND conversation_id = ?2
                       AND (expires_at_ms IS NULL OR expires_at_ms > ?4)
                     ORDER BY created_at_ms DESC, message_id DESC
                     LIMIT ?3",
                )
                .map_err(|_| EngineError::CryptoFailure)?;
            let mapped = stmt
                .query_map(
                    params![account_id, conversation_id, fetch_limit, now_ts],
                    |r| {
                        Ok((
                            r.get(0)?,
                            r.get(1)?,
                            r.get(2)?,
                            r.get(3)?,
                            r.get(4)?,
                            r.get(5)?,
                            r.get(6)?,
                            r.get(7)?,
                            r.get(8)?,
                            r.get(9)?,
                            r.get(10)?,
                            r.get(11)?,
                            r.get(12)?,
                        ))
                    },
                )
                .map_err(|_| EngineError::CryptoFailure)?;
            for item in mapped {
                raw_rows.push(item.map_err(|_| EngineError::CryptoFailure)?);
            }
        }
        let has_more = raw_rows.len() > limit;
        if has_more {
            raw_rows.truncate(limit);
        }
        let next_cursor = if has_more {
            raw_rows.last().map(|r| format!("{}:{}", r.10, r.0))
        } else {
            None
        };
        raw_rows.reverse();
        let mut items = Vec::with_capacity(raw_rows.len());
        for row in raw_rows {
            items.push(self.decode_message_row(account_id, &pk, &conn, row)?);
        }
        Ok(TimelinePageDto {
            items,
            has_more,
            next_cursor,
        })
    }

    /// Keyset-scan ciphertext in bounded pages; only matching messages need full DTOs.
    /// No text, filenames or search terms are sent to SQLite.
    pub fn search_messages(
        &self,
        account_id: &str,
        query: &str,
        limit: usize,
    ) -> Result<Vec<MessageViewDto>, EngineError> {
        let trimmed = query.trim();
        if trimmed.is_empty() {
            return Ok(Vec::new());
        }
        if trimmed.len() > 512 {
            return Err(EngineError::PayloadTooLarge);
        }
        let mut tokens = Vec::new();
        let mut sender = None;
        let mut day = None;
        for token in trimmed.split_whitespace() {
            if let Some(id) = token.strip_prefix("from:").filter(|id| !id.is_empty()) {
                sender = Some(id.to_lowercase());
            } else if let Some(date) = token.strip_prefix("on:").filter(|date| date.len() == 10) {
                day = Some(date);
            } else {
                tokens.push(token.to_lowercase());
            }
        }
        let cap = limit.clamp(1, 100);
        let pk = self.load_account_secrets(account_id)?.projection_key()?;
        self.sweep_expired(account_id)?;
        let mut cursor = (i64::MAX, None::<String>);
        let mut ids = Vec::with_capacity(cap);
        const PAGE_SIZE: usize = 128;
        while ids.len() < cap {
            self.ensure_unlocked(account_id)?;
            let page = {
                let conn = self.conn.lock().map_err(|_| EngineError::SessionClosed)?;
                // A BLOB sorts after every TEXT id, including at the maximum timestamp.
                let mut stmt = conn
                    .prepare_cached(
                        "SELECT m.created_at_ms, m.message_id, m.body_cipher,
                            EXISTS(SELECT 1 FROM attachments a
                                   WHERE a.account_id = m.account_id AND a.message_id = m.message_id
                                     AND a.state <> 'deleted'), m.sender_external_id,
                            COALESCE(date(m.created_at_ms / 1000, 'unixepoch'), '')
                     FROM messages m
                     WHERE m.account_id = ?1 AND m.content_state = 'available'
                       AND (m.expires_at_ms IS NULL OR m.expires_at_ms > ?2)
                       AND (m.created_at_ms, m.message_id) < (?3, COALESCE(?4, x''))
                     ORDER BY m.created_at_ms DESC, m.message_id DESC LIMIT ?5",
                    )
                    .map_err(|_| EngineError::CryptoFailure)?;
                let mut attachments = conn
                    .prepare_cached(
                        "SELECT a.attachment_id, a.descriptor_cipher, s.value_cipher FROM attachments a
                     LEFT JOIN settings s ON s.account_id=a.account_id AND s.name='voice_transcript:' || a.attachment_id
                     WHERE a.account_id = ?1 AND a.message_id = ?2 AND a.state <> 'deleted'",
                    )
                    .map_err(|_| EngineError::CryptoFailure)?;
                stmt.query_map(
                    params![
                        account_id,
                        now_ms() as i64,
                        cursor.0,
                        cursor.1,
                        PAGE_SIZE as i64
                    ],
                    |r| {
                        let mid: String = r.get(1)?;
                        let files = if r.get::<_, bool>(3)? {
                            attachments
                                .query_map(params![account_id, mid], |a| {
                                    Ok((
                                        a.get::<_, String>(0)?,
                                        a.get::<_, Vec<u8>>(1)?,
                                        a.get::<_, Option<Vec<u8>>>(2)?,
                                    ))
                                })?
                                .collect::<rusqlite::Result<Vec<_>>>()?
                        } else {
                            Vec::new()
                        };
                        Ok((
                            r.get::<_, i64>(0)?,
                            mid,
                            r.get::<_, Option<Vec<u8>>>(2)?,
                            files,
                            r.get::<_, String>(4)?,
                            r.get::<_, String>(5)?,
                        ))
                    },
                )
                .and_then(|rows| rows.collect::<rusqlite::Result<Vec<_>>>())
                .map_err(|_| EngineError::CryptoFailure)?
            };
            let last_page = page.len() < PAGE_SIZE;
            if let Some((created, mid, ..)) = page.last() {
                cursor = (*created, Some(mid.clone()));
            }
            for (_, mid, cipher, files, peer, date) in page {
                if day.is_some_and(|d| d != date)
                    || sender
                        .as_ref()
                        .is_some_and(|s| !peer.to_lowercase().starts_with(s))
                {
                    continue;
                }
                let Some(cipher) = cipher else { continue };
                let Some(body) = decrypt_field(&pk, account_id, "messages", &mid, &cipher)
                    .ok()
                    .and_then(|raw| serde_json::from_slice::<MessageBodyEnvelope>(&raw).ok())
                else {
                    continue;
                };
                let names = files
                    .into_iter()
                    .filter_map(|(aid, descriptor, transcript)| {
                        #[derive(Deserialize)]
                        struct Filename {
                            file_name: String,
                        }
                        let raw = decrypt_field(&pk, account_id, "attachments", &aid, &descriptor)
                            .ok()?;
                        let mut name = serde_json::from_slice::<Filename>(&raw).ok()?.file_name;
                        if let Some(blob) = transcript
                            && let Ok(value) = decrypt_field(
                                &pk,
                                account_id,
                                "settings",
                                &format!("voice_transcript:{aid}"),
                                &blob,
                            )
                        {
                            name.push(' ');
                            name.push_str(&String::from_utf8_lossy(&value));
                        }
                        Some(name)
                    });
                if matches_search(&body.text, names, &tokens) {
                    ids.push(mid);
                    if ids.len() == cap {
                        break;
                    }
                }
            }
            if last_page {
                break;
            }
        }
        // History may have been edited, redacted or expired during a long scan.
        let mut matches = Vec::with_capacity(ids.len());
        for mid in ids {
            let dto = match self.get_message(account_id, &mid) {
                Ok(dto) => dto,
                Err(EngineError::InvalidRequest) => continue,
                Err(err) => return Err(err),
            };
            if let Some(body) = &dto.decrypted_body
                && matches_search(
                    body,
                    dto.attachments
                        .iter()
                        .filter(|a| a.state != "deleted")
                        .map(|a| {
                            let transcript = self
                                .get_setting(
                                    account_id,
                                    &format!("voice_transcript:{}", a.attachment_id),
                                )
                                .ok()
                                .flatten()
                                .unwrap_or_default();
                            format!("{} {transcript}", a.file_name)
                        }),
                    &tokens,
                )
            {
                matches.push(dto);
            }
        }
        self.ensure_unlocked(account_id)?;
        let now = now_ms();
        matches.retain(|m| m.expires_at_ms.is_none_or(|exp| exp > now));
        Ok(matches)
    }

    pub fn enqueue_or_load_outbox(
        &self,
        account_id: &str,
        plane: &str,
        conversation_id: &str,
        client_id: &str,
        payload_json: &str,
        expires_at_ms: Option<u64>,
    ) -> Result<OutboxRecord, EngineError> {
        let owner = match plane {
            "nostr" => "nostr",
            "marmot" => "mdk",
            "relaymesh" | "bitchat" => "mesh",
            _ => return Err(EngineError::InvalidRequest),
        };
        let secrets = self.load_account_secrets(account_id)?;
        let pk = secrets.projection_key()?;
        let conn = self.conn.lock().map_err(|_| EngineError::SessionClosed)?;
        type ExistingOutboxRow = (
            String,
            Option<String>,
            Vec<u8>,
            String,
            i64,
            Option<i64>,
            i64,
            Option<i64>,
        );
        let existing: Option<ExistingOutboxRow> = conn
            .query_row(
                "SELECT operation_id, provider_operation_id, payload_cipher, state, created_at_ms,
                        expires_at_ms, attempts, next_attempt_at_ms
                 FROM outbox
                 WHERE account_id = ?1 AND plane = ?2 AND conversation_id = ?3 AND client_id = ?4",
                params![account_id, plane, conversation_id, client_id],
                |r| {
                    Ok((
                        r.get(0)?,
                        r.get(1)?,
                        r.get(2)?,
                        r.get(3)?,
                        r.get(4)?,
                        r.get(5)?,
                        r.get(6)?,
                        r.get(7)?,
                    ))
                },
            )
            .optional()
            .map_err(|_| EngineError::CryptoFailure)?;
        if let Some((op_id, prov_id, blob, state, created, exp, attempts, next_at)) = existing {
            let decoded =
                String::from_utf8(decrypt_field(&pk, account_id, "outbox", &op_id, &blob)?)
                    .map_err(|_| EngineError::CryptoFailure)?;
            let payloads_match = match (
                serde_json::from_str::<serde_json::Value>(&decoded),
                serde_json::from_str::<serde_json::Value>(payload_json),
            ) {
                (Ok(existing_v), Ok(incoming_v)) => {
                    if existing_v == incoming_v {
                        true
                    } else if existing_v.get("prepared_kind").is_some()
                        && incoming_v.get("prepared_kind").is_none()
                    {
                        // Existing entry was upgraded with prepared wire wraps; compare semantic core fields
                        existing_v.get("text") == incoming_v.get("text")
                            && existing_v.get("reply_to") == incoming_v.get("reply_to")
                            && existing_v.get("attachment") == incoming_v.get("attachment")
                            && existing_v.get("target_id") == incoming_v.get("target_id")
                    } else {
                        false
                    }
                }
                _ => decoded == payload_json,
            };
            if !payloads_match {
                return Err(EngineError::IdempotencyConflict);
            }
            return Ok(OutboxRecord {
                operation_id: op_id,
                plane: plane.to_owned(),
                conversation_id: conversation_id.to_owned(),
                client_id: client_id.to_owned(),
                provider_operation_id: prov_id,
                payload_json: decoded,
                owner: owner.to_owned(),
                state,
                created_at_ms: created as u64,
                expires_at_ms: exp.map(|v| v as u64),
                attempts: attempts as u32,
                next_attempt_at_ms: next_at.map(|v| v as u64),
            });
        }
        let op_id = Uuid::new_v4().to_string();
        let created_ms = now_ms();
        let valid_exp = expires_at_ms.filter(|&e| e > created_ms);
        let cipher = encrypt_field(&pk, account_id, "outbox", &op_id, payload_json.as_bytes())?;
        conn.execute(
            "INSERT INTO outbox(account_id, operation_id, plane, conversation_id, client_id, payload_cipher, owner, state, created_at_ms, expires_at_ms, attempts)
             VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, 'queued', ?8, ?9, 0)",
            params![
                account_id,
                op_id,
                plane,
                conversation_id,
                client_id,
                cipher,
                owner,
                created_ms as i64,
                valid_exp.map(|v| v as i64),
            ],
        )
        .map_err(|_| EngineError::InvalidRequest)?;
        Ok(OutboxRecord {
            operation_id: op_id,
            plane: plane.to_owned(),
            conversation_id: conversation_id.to_owned(),
            client_id: client_id.to_owned(),
            provider_operation_id: None,
            payload_json: payload_json.to_owned(),
            owner: owner.to_owned(),
            state: "queued".into(),
            created_at_ms: created_ms,
            expires_at_ms: valid_exp,
            attempts: 0,
            next_attempt_at_ms: None,
        })
    }

    pub fn update_outbox_payload_json(
        &self,
        account_id: &str,
        operation_id: &str,
        payload_json: &str,
        provider_operation_id: Option<&str>,
    ) -> Result<(), EngineError> {
        let secrets = self.load_account_secrets(account_id)?;
        let pk = secrets.projection_key()?;
        let cipher = encrypt_field(
            &pk,
            account_id,
            "outbox",
            operation_id,
            payload_json.as_bytes(),
        )?;
        let conn = self.conn.lock().map_err(|_| EngineError::SessionClosed)?;
        conn.execute(
            "UPDATE outbox
             SET payload_cipher = ?1,
                 provider_operation_id = COALESCE(provider_operation_id, ?2)
             WHERE account_id = ?3 AND operation_id = ?4",
            params![cipher, provider_operation_id, account_id, operation_id],
        )
        .map_err(|_| EngineError::CryptoFailure)?;
        Ok(())
    }

    pub fn record_outbox_attempt(
        &self,
        account_id: &str,
        operation_id: &str,
        next_state: &str,
        outcome: &str,
        provider_operation_id: Option<&str>,
        error_code: Option<&str>,
    ) -> Result<(), EngineError> {
        let norm_state = match next_state {
            "queued" | "sending" | "accepted" | "carried" | "delivered" | "read" | "uncertain"
            | "failed" | "expired" => next_state,
            _ => "uncertain",
        };
        let norm_outcome = match outcome {
            "pending" | "accepted" | "rejected" | "uncertain" | "carried" => outcome,
            "failed" => "rejected",
            _ => "uncertain",
        };
        let ts = now_ms();
        let attempt_id = Uuid::new_v4().to_string();
        let conn = self.conn.lock().map_err(|_| EngineError::SessionClosed)?;
        let prev_row: Option<(i64, String, String)> = conn
            .query_row(
                "SELECT attempts, conversation_id, client_id
                 FROM outbox WHERE account_id = ?1 AND operation_id = ?2",
                params![account_id, operation_id],
                |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)),
            )
            .optional()
            .map_err(|_| EngineError::CryptoFailure)?;
        let prev_attempts = prev_row.as_ref().map(|r| r.0.max(0) as u32).unwrap_or(0);
        let next_attempts = (prev_attempts + 1).min(8);
        let exhausted = next_attempts >= 8
            && matches!(norm_state, "queued" | "sending" | "uncertain" | "failed");
        let effective_state = if exhausted { "failed" } else { norm_state };
        let next_attempt_at: Option<i64> =
            if !exhausted && matches!(effective_state, "queued" | "uncertain" | "failed") {
                let shift = prev_attempts.min(6);
                let backoff_ms = 500u64.saturating_mul(1u64 << shift);
                Some(ts.saturating_add(backoff_ms) as i64)
            } else {
                None
            };
        conn.execute(
            "UPDATE outbox
             SET state = ?1,
                 provider_operation_id = COALESCE(provider_operation_id, ?2),
                 attempts = ?3,
                 next_attempt_at_ms = ?4
             WHERE account_id = ?5 AND operation_id = ?6",
            params![
                effective_state,
                provider_operation_id,
                next_attempts as i64,
                next_attempt_at,
                account_id,
                operation_id
            ],
        )
        .map_err(|_| EngineError::CryptoFailure)?;
        if exhausted && let Some((_, conv_id, cli_id)) = prev_row {
            let _ = conn.execute(
                "UPDATE messages
                 SET delivery_state = 'failed'
                 WHERE account_id = ?1 AND conversation_id = ?2 AND client_id = ?3
                   AND delivery_state IN ('queued', 'sending', 'uncertain')",
                params![account_id, conv_id, cli_id],
            );
        }
        conn.execute(
            "INSERT INTO transport_attempts(account_id, attempt_id, operation_id, started_at_ms, completed_at_ms, outcome, error_code)
             VALUES (?1, ?2, ?3, ?4, ?4, ?5, ?6)",
            params![
                account_id,
                attempt_id,
                operation_id,
                ts as i64,
                norm_outcome,
                error_code
            ],
        )
        .map_err(|_| EngineError::CryptoFailure)?;
        Ok(())
    }

    pub fn list_pending_outbox(
        &self,
        account_id: &str,
        owner: &str,
    ) -> Result<Vec<OutboxRecord>, EngineError> {
        self.query_outbox_internal(account_id, owner, false)
    }

    /// Returns retryable outbox records whose exponential backoff window (`next_attempt_at_ms`) is due.
    pub fn list_due_outbox(
        &self,
        account_id: &str,
        owner: &str,
    ) -> Result<Vec<OutboxRecord>, EngineError> {
        self.query_outbox_internal(account_id, owner, true)
    }

    fn query_outbox_internal(
        &self,
        account_id: &str,
        owner: &str,
        respect_backoff: bool,
    ) -> Result<Vec<OutboxRecord>, EngineError> {
        let secrets = self.load_account_secrets(account_id)?;
        let pk = secrets.projection_key()?;
        let now_ts = now_ms() as i64;
        let conn = self.conn.lock().map_err(|_| EngineError::SessionClosed)?;
        let mut stmt = conn
            .prepare(
                "SELECT operation_id, plane, conversation_id, client_id, provider_operation_id,
                        payload_cipher, state, created_at_ms, expires_at_ms, attempts, next_attempt_at_ms
                 FROM outbox
                 WHERE account_id = ?1 AND owner = ?2 AND state IN ('queued', 'uncertain', 'failed')
                   AND attempts < 8
                   AND (expires_at_ms IS NULL OR expires_at_ms > ?3)
                   AND (?4 = 0 OR next_attempt_at_ms IS NULL OR next_attempt_at_ms <= ?3)
                 ORDER BY created_at_ms ASC",
            )
            .map_err(|_| EngineError::CryptoFailure)?;
        let rows = stmt
            .query_map(
                params![account_id, owner, now_ts, i32::from(respect_backoff)],
                |r| {
                    Ok((
                        r.get::<_, String>(0)?,
                        r.get::<_, String>(1)?,
                        r.get::<_, String>(2)?,
                        r.get::<_, String>(3)?,
                        r.get::<_, Option<String>>(4)?,
                        r.get::<_, Vec<u8>>(5)?,
                        r.get::<_, String>(6)?,
                        r.get::<_, i64>(7)?,
                        r.get::<_, Option<i64>>(8)?,
                        r.get::<_, i64>(9)?,
                        r.get::<_, Option<i64>>(10)?,
                    ))
                },
            )
            .map_err(|_| EngineError::CryptoFailure)?;
        let mut out = Vec::new();
        for row in rows {
            let (
                op_id,
                plane,
                cid,
                client_id,
                prov_id,
                blob,
                state,
                created,
                exp,
                attempts,
                next_at,
            ) = row.map_err(|_| EngineError::CryptoFailure)?;
            let payload_json =
                String::from_utf8(decrypt_field(&pk, account_id, "outbox", &op_id, &blob)?)
                    .map_err(|_| EngineError::CryptoFailure)?;
            out.push(OutboxRecord {
                operation_id: op_id,
                plane,
                conversation_id: cid,
                client_id,
                provider_operation_id: prov_id,
                payload_json,
                owner: owner.to_owned(),
                state,
                created_at_ms: created as u64,
                expires_at_ms: exp.map(|v| v as u64),
                attempts: attempts as u32,
                next_attempt_at_ms: next_at.map(|v| v as u64),
            });
        }
        Ok(out)
    }

    #[allow(clippy::too_many_arguments)]
    pub fn bind_peer_identity(
        &self,
        account_id: &str,
        peer_id: &str,
        linked_plane: &str,
        linked_identity: &str,
        proof_kind: &str,
        proof_bytes: Option<&[u8]>,
        explicit_consent: bool,
    ) -> Result<String, EngineError> {
        let clean_linked = linked_identity.trim();
        if clean_linked.is_empty()
            || clean_linked.len() > 512
            || clean_linked.chars().any(char::is_control)
            || proof_bytes.is_some_and(|b| b.is_empty() || b.len() > 16_384)
        {
            return Err(EngineError::InvalidRequest);
        }
        if proof_kind != "self_claimed" && (!explicit_consent || proof_bytes.is_none()) {
            return Err(EngineError::InvalidRequest);
        }
        let secrets = self.load_account_secrets(account_id)?;
        let pk = secrets.projection_key()?;
        let binding_id = Uuid::new_v4().to_string();
        let id_cipher = encrypt_field(
            &pk,
            account_id,
            "identity_bindings",
            &binding_id,
            clean_linked.as_bytes(),
        )?;
        let proof_cipher = match proof_bytes {
            Some(p) => Some(encrypt_field(
                &pk,
                account_id,
                "identity_bindings_proof",
                &binding_id,
                p,
            )?),
            None => None,
        };
        let consented_ms = explicit_consent.then(|| now_ms() as i64);
        let conn = self.conn.lock().map_err(|_| EngineError::SessionClosed)?;
        conn.execute(
            "INSERT INTO identity_bindings(account_id, binding_id, peer_id, linked_plane, linked_identity_cipher, proof_cipher, proof_kind, consented_at_ms)
             VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8)",
            params![account_id, binding_id, peer_id, linked_plane, id_cipher, proof_cipher, proof_kind, consented_ms],
        )
        .map_err(|_| EngineError::InvalidRequest)?;
        Ok(binding_id)
    }

    pub fn list_identity_bindings(
        &self,
        account_id: &str,
    ) -> Result<Vec<IdentityBindingViewDto>, EngineError> {
        let now = now_ms() as i64;
        let secrets = self.load_account_secrets(account_id)?;
        let pk = secrets.projection_key()?;
        let conn = self.conn.lock().map_err(|_| EngineError::SessionClosed)?;
        let mut stmt = conn
            .prepare(
                "SELECT b.binding_id, b.peer_id, p.plane, p.external_id, p.fingerprint, p.name_cipher,
                        b.linked_plane, b.linked_identity_cipher, b.proof_kind,
                        b.consented_at_ms, b.expires_at_ms
                 FROM identity_bindings b
                 JOIN peers p ON p.account_id = b.account_id AND p.peer_id = b.peer_id
                 WHERE b.account_id = ?1
                   AND (b.expires_at_ms IS NULL OR b.expires_at_ms > ?2)
                 ORDER BY COALESCE(b.consented_at_ms, 0) DESC, b.binding_id ASC",
            )
            .map_err(|_| EngineError::CryptoFailure)?;
        let rows = stmt
            .query_map(params![account_id, now], |r| {
                Ok((
                    r.get::<_, String>(0)?,
                    r.get::<_, String>(1)?,
                    r.get::<_, String>(2)?,
                    r.get::<_, String>(3)?,
                    r.get::<_, Option<String>>(4)?,
                    r.get::<_, Option<Vec<u8>>>(5)?,
                    r.get::<_, String>(6)?,
                    r.get::<_, Vec<u8>>(7)?,
                    r.get::<_, String>(8)?,
                    r.get::<_, Option<i64>>(9)?,
                    r.get::<_, Option<i64>>(10)?,
                ))
            })
            .map_err(|_| EngineError::CryptoFailure)?;
        let mut out = Vec::new();
        for row in rows {
            let (
                binding_id,
                peer_id,
                peer_plane,
                peer_ext,
                peer_fingerprint,
                name_blob,
                linked_plane,
                linked_blob,
                proof_kind,
                consented,
                expires,
            ) = row.map_err(|_| EngineError::CryptoFailure)?;
            let linked_identity = String::from_utf8(decrypt_field(
                &pk,
                account_id,
                "identity_bindings",
                &binding_id,
                &linked_blob,
            )?)
            .map_err(|_| EngineError::CryptoFailure)?;
            let peer_name = name_blob.and_then(|b| {
                decrypt_field(&pk, account_id, "peers", &peer_id, &b)
                    .ok()
                    .and_then(|raw| String::from_utf8(raw).ok())
            });
            out.push(IdentityBindingViewDto {
                binding_id,
                peer_id,
                peer_plane,
                peer_external_id: peer_ext,
                peer_fingerprint,
                peer_name,
                linked_plane,
                linked_identity,
                proof_kind,
                consented_at_ms: consented.map(|v| v as u64),
                expires_at_ms: expires.map(|v| v as u64),
            });
        }
        Ok(out)
    }

    pub fn revoke_identity_binding(
        &self,
        account_id: &str,
        binding_id: &str,
    ) -> Result<bool, EngineError> {
        self.ensure_unlocked(account_id)?;
        let conn = self.conn.lock().map_err(|_| EngineError::SessionClosed)?;
        let deleted = conn
            .execute(
                "DELETE FROM identity_bindings WHERE account_id = ?1 AND binding_id = ?2",
                params![account_id, binding_id],
            )
            .map_err(|_| EngineError::CryptoFailure)?;
        Ok(deleted > 0)
    }

    pub fn has_mesh_seen(
        &self,
        account_id: &str,
        plane: &str,
        sender_fingerprint: &str,
        message_id: &str,
    ) -> bool {
        let now = now_ms() as i64;
        let Ok(conn) = self.conn.lock() else {
            return false;
        };
        conn.query_row(
            "SELECT 1 FROM mesh_seen
             WHERE account_id = ?1 AND plane = ?2 AND sender_fingerprint = ?3
               AND message_id = ?4 AND expires_at_ms > ?5",
            params![account_id, plane, sender_fingerprint, message_id, now],
            |_| Ok(()),
        )
        .is_ok()
    }

    pub fn mark_mesh_seen(
        &self,
        account_id: &str,
        plane: &str,
        sender_fingerprint: &str,
        message_id: &str,
        ttl_ms: u64,
    ) -> Result<bool, EngineError> {
        let now = now_ms();
        let expires = now.saturating_add(ttl_ms);
        let conn = self.conn.lock().map_err(|_| EngineError::SessionClosed)?;
        let _ = conn.execute(
            "DELETE FROM mesh_seen
             WHERE account_id = ?1 AND plane = ?2 AND sender_fingerprint = ?3
               AND message_id = ?4 AND expires_at_ms <= ?5",
            params![
                account_id,
                plane,
                sender_fingerprint,
                message_id,
                now as i64
            ],
        );
        let inserted = conn
            .execute(
                "INSERT OR IGNORE INTO mesh_seen(account_id, plane, sender_fingerprint, message_id, expires_at_ms)
                 VALUES (?1, ?2, ?3, ?4, ?5)",
                params![account_id, plane, sender_fingerprint, message_id, expires as i64],
            )
            .map_err(|_| EngineError::InvalidRequest)?;
        Ok(inserted > 0)
    }

    #[allow(clippy::too_many_arguments)]
    pub fn store_mesh_courier(
        &self,
        account_id: &str,
        plane: &str,
        envelope_id: &str,
        routing_tag: &[u8],
        sealed_payload: &[u8],
        copies: u8,
        ttl_ms: u64,
    ) -> Result<(), EngineError> {
        const MAX_COURIER_ITEMS_PER_ACCOUNT: i64 = 256;
        const MAX_COURIER_BYTES_PER_ACCOUNT: i64 = 4 * 1024 * 1024;
        if !(16..=16_384).contains(&sealed_payload.len()) || !(1..=8).contains(&copies) {
            return Err(EngineError::PayloadTooLarge);
        }
        let created = now_ms();
        let bounded_ttl = ttl_ms.clamp(1000, 86_400_000);
        let expires = created.saturating_add(bounded_ttl);
        let conn = self.conn.lock().map_err(|_| EngineError::SessionClosed)?;
        let _ = conn.execute(
            "DELETE FROM mesh_couriers WHERE account_id = ?1 AND expires_at_ms <= ?2",
            params![account_id, created as i64],
        );
        conn.execute(
            "INSERT OR IGNORE INTO mesh_couriers(account_id, envelope_id, plane, routing_tag, sealed_payload, copies_remaining, created_at_ms, expires_at_ms)
             VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8)",
            params![
                account_id,
                envelope_id,
                plane,
                routing_tag,
                sealed_payload,
                i64::from(copies),
                created as i64,
                expires as i64
            ],
        )
        .map_err(|_| EngineError::InvalidRequest)?;

        loop {
            let (count, total_bytes): (i64, i64) = conn
                .query_row(
                    "SELECT COUNT(*), COALESCE(SUM(LENGTH(sealed_payload)), 0)
                     FROM mesh_couriers WHERE account_id = ?1",
                    params![account_id],
                    |r| Ok((r.get(0)?, r.get(1)?)),
                )
                .unwrap_or((0, 0));
            if count <= MAX_COURIER_ITEMS_PER_ACCOUNT
                && total_bytes <= MAX_COURIER_BYTES_PER_ACCOUNT
            {
                break;
            }
            let evicted = conn
                .execute(
                    "DELETE FROM mesh_couriers
                     WHERE rowid IN (
                         SELECT rowid FROM mesh_couriers
                         WHERE account_id = ?1
                         ORDER BY created_at_ms ASC
                         LIMIT 16
                     )",
                    params![account_id],
                )
                .unwrap_or(0);
            if evicted == 0 {
                break;
            }
        }
        Ok(())
    }

    pub fn take_courier_payloads(
        &self,
        account_id: &str,
        plane: &str,
    ) -> Result<Vec<CourierPayloadRecord>, EngineError> {
        let now = now_ms() as i64;
        let conn = self.conn.lock().map_err(|_| EngineError::SessionClosed)?;
        let mut stmt = conn
            .prepare(
                "SELECT envelope_id, routing_tag, sealed_payload, copies_remaining
                 FROM mesh_couriers
                 WHERE account_id = ?1 AND plane = ?2 AND expires_at_ms > ?3 AND copies_remaining > 0
                 ORDER BY created_at_ms ASC LIMIT 32",
            )
            .map_err(|_| EngineError::CryptoFailure)?;
        let rows = stmt
            .query_map(params![account_id, plane, now], |r| {
                Ok((
                    r.get::<_, String>(0)?,
                    r.get::<_, Vec<u8>>(1)?,
                    r.get::<_, Vec<u8>>(2)?,
                    r.get::<_, i64>(3)?,
                ))
            })
            .map_err(|_| EngineError::CryptoFailure)?;
        let mut items = Vec::new();
        for row in rows {
            items.push(row.map_err(|_| EngineError::CryptoFailure)?);
        }
        drop(stmt);
        let mut out = Vec::new();
        for (env_id, tag, payload, rem) in items {
            if rem <= 1 {
                let _ = conn.execute(
                    "DELETE FROM mesh_couriers WHERE account_id = ?1 AND envelope_id = ?2 AND plane = ?3",
                    params![account_id, env_id, plane],
                );
            } else {
                let _ = conn.execute(
                    "UPDATE mesh_couriers SET copies_remaining = copies_remaining - 1
                     WHERE account_id = ?1 AND envelope_id = ?2 AND plane = ?3",
                    params![account_id, env_id, plane],
                );
            }
            out.push((env_id, tag, payload));
        }
        Ok(out)
    }

    pub fn take_courier_payloads_for_routing_tag(
        &self,
        account_id: &str,
        plane: &str,
        routing_tag: &[u8],
    ) -> Result<Vec<Vec<u8>>, EngineError> {
        let now = now_ms() as i64;
        let conn = self.conn.lock().map_err(|_| EngineError::SessionClosed)?;
        let mut stmt = conn
            .prepare(
                "SELECT envelope_id, sealed_payload, copies_remaining
                 FROM mesh_couriers
                 WHERE account_id = ?1 AND plane = ?2 AND routing_tag = ?3
                   AND expires_at_ms > ?4 AND copies_remaining > 0
                 ORDER BY created_at_ms ASC LIMIT 16",
            )
            .map_err(|_| EngineError::CryptoFailure)?;
        let rows = stmt
            .query_map(params![account_id, plane, routing_tag, now], |r| {
                Ok((
                    r.get::<_, String>(0)?,
                    r.get::<_, Vec<u8>>(1)?,
                    r.get::<_, i64>(2)?,
                ))
            })
            .map_err(|_| EngineError::CryptoFailure)?;
        let mut items = Vec::new();
        for row in rows {
            items.push(row.map_err(|_| EngineError::CryptoFailure)?);
        }
        drop(stmt);
        let mut out = Vec::new();
        for (env_id, payload, rem) in items {
            if rem <= 1 {
                let _ = conn.execute(
                    "DELETE FROM mesh_couriers WHERE account_id = ?1 AND envelope_id = ?2 AND plane = ?3",
                    params![account_id, env_id, plane],
                );
            } else {
                let _ = conn.execute(
                    "UPDATE mesh_couriers SET copies_remaining = copies_remaining - 1
                     WHERE account_id = ?1 AND envelope_id = ?2 AND plane = ?3",
                    params![account_id, env_id, plane],
                );
            }
            out.push(payload);
        }
        Ok(out)
    }

    pub fn count_active_couriers(&self, account_id: &str) -> usize {
        let now = now_ms() as i64;
        let Ok(conn) = self.conn.lock() else {
            return 0;
        };
        conn.query_row(
            "SELECT COUNT(*) FROM mesh_couriers WHERE account_id = ?1 AND expires_at_ms > ?2 AND copies_remaining > 0",
            params![account_id, now],
            |r| r.get::<_, i64>(0),
        )
        .unwrap_or(0)
        .max(0) as usize
    }

    /// Reclaims transient SQLite page cache and checkpoints WAL frames cleanly
    /// when the mobile app enters background or receives OS memory pressure.
    pub fn compact_for_background(&self) -> Result<(), EngineError> {
        let conn = self.conn.lock().map_err(|_| EngineError::SessionClosed)?;
        conn.execute_batch(
            "PRAGMA wal_checkpoint(PASSIVE);
             PRAGMA shrink_memory;
             PRAGMA optimize;",
        )
        .map_err(|_| EngineError::CryptoFailure)?;
        Ok(())
    }

    /// Returns the earliest pending expiry timestamp (epoch ms) across messages,
    /// outbox entries, and mesh couriers for [account_id], allowing the background
    /// sweeper to sleep up to 60 s instead of polling SQLite every 5 s (#56).
    pub fn next_expiry_ms(&self, account_id: &str) -> Option<i64> {
        let Ok(conn) = self.conn.lock() else {
            return None;
        };
        let min_msg: Option<i64> = conn
            .query_row(
                "SELECT MIN(expires_at_ms) FROM messages WHERE account_id = ?1 AND expires_at_ms IS NOT NULL",
                params![account_id],
                |r| r.get(0),
            )
            .ok()
            .flatten();
        let min_out: Option<i64> = conn
            .query_row(
                "SELECT MIN(expires_at_ms) FROM outbox WHERE account_id = ?1 AND expires_at_ms IS NOT NULL",
                params![account_id],
                |r| r.get(0),
            )
            .ok()
            .flatten();
        let min_courier: Option<i64> = conn
            .query_row(
                "SELECT MIN(expires_at_ms) FROM mesh_couriers WHERE account_id = ?1",
                params![account_id],
                |r| r.get(0),
            )
            .ok()
            .flatten();
        [min_msg, min_out, min_courier].into_iter().flatten().min()
    }

    /// Sweeps expired disappearing messages (and unlinks their attachment cache files
    /// from disk before cascading SQLite row deletion, even while PIN-locked, without
    /// ever decrypting `engine_account_secrets`!), expired outbox, mesh_seen, and mesh_couriers.
    pub fn sweep_expired(&self, account_id: &str) -> Result<usize, EngineError> {
        let now = now_ms() as i64;
        let meta_key = self.metadata_subkey().ok();
        let (purged_messages, cache_paths, staged_hashes) = {
            let conn = self.conn.lock().map_err(|_| EngineError::SessionClosed)?;
            let mut paths = Vec::new();
            let mut hashes = Vec::new();
            type CleanupRow = (String, Option<Vec<u8>>, Option<String>);
            let mut rows_vec: Vec<CleanupRow> = Vec::new();
            if let Ok(mut stmt) = conn.prepare(
                "SELECT c.attachment_id, c.path_cipher, c.staged_hash
                 FROM engine_attachment_cleanup c
                 JOIN messages m ON c.message_id = m.message_id AND c.account_id = m.account_id
                 WHERE m.account_id = ?1 AND m.expires_at_ms IS NOT NULL AND m.expires_at_ms <= ?2",
            ) && let Ok(rows) = stmt.query_map(params![account_id, now], |r| {
                Ok((
                    r.get::<_, String>(0)?,
                    r.get::<_, Option<Vec<u8>>>(1)?,
                    r.get::<_, Option<String>>(2)?,
                ))
            }) {
                for r in rows.flatten() {
                    rows_vec.push(r);
                }
            }
            for (aid, path_blob, hash_opt) in rows_vec {
                if let (Some(mk), Some(pb)) = (&meta_key, path_blob)
                    && let Ok(raw) =
                        decrypt_field(mk, account_id, "attachment_cleanup_path", &aid, &pb)
                    && let Ok(path_str) = String::from_utf8(raw)
                {
                    paths.push(path_str);
                }
                if let Some(h) = hash_opt
                    && h.len() == 64
                    && h.bytes().all(|b| b.is_ascii_hexdigit())
                {
                    hashes.push(h);
                }
                let _ = conn.execute(
                    "DELETE FROM engine_attachment_cleanup WHERE account_id = ?1 AND attachment_id = ?2",
                    params![account_id, aid],
                );
            }
            let purged = conn
                .execute(
                    "DELETE FROM messages
                     WHERE account_id = ?1 AND expires_at_ms IS NOT NULL AND expires_at_ms <= ?2",
                    params![account_id, now],
                )
                .map_err(|_| EngineError::CryptoFailure)?;
            conn.execute(
                "UPDATE outbox SET state = 'expired'
                 WHERE account_id = ?1 AND expires_at_ms IS NOT NULL AND expires_at_ms <= ?2
                   AND state IN ('queued', 'sending', 'carried', 'uncertain')",
                params![account_id, now],
            )
            .map_err(|_| EngineError::CryptoFailure)?;
            let outbox_retention_cutoff = now.saturating_sub(30 * 86_400_000);
            let _ = conn.execute(
                "DELETE FROM outbox
                 WHERE account_id = ?1
                   AND state IN ('accepted', 'delivered', 'read', 'expired')
                   AND created_at_ms <= ?2",
                params![account_id, outbox_retention_cutoff],
            );
            conn.execute(
                "DELETE FROM identity_bindings WHERE account_id = ?1 AND expires_at_ms IS NOT NULL AND expires_at_ms <= ?2",
                params![account_id, now],
            )
            .map_err(|_| EngineError::CryptoFailure)?;
            conn.execute(
                "DELETE FROM mesh_seen WHERE account_id = ?1 AND expires_at_ms <= ?2",
                params![account_id, now],
            )
            .map_err(|_| EngineError::CryptoFailure)?;
            conn.execute(
                "DELETE FROM mesh_couriers WHERE account_id = ?1 AND expires_at_ms <= ?2",
                params![account_id, now],
            )
            .map_err(|_| EngineError::CryptoFailure)?;
            (purged, paths, hashes)
        };
        for p in cache_paths {
            self.safe_remove_cached_attachment(&p);
        }
        for h in staged_hashes {
            let _ = fs::remove_file(self.data_dir.join("blossom_staging").join(h));
        }
        Ok(purged_messages)
    }

    pub fn put_setting(
        &self,
        account_id: &str,
        name: &str,
        value: &str,
    ) -> Result<u64, EngineError> {
        let secrets = self.load_account_secrets(account_id)?;
        let pk = secrets.projection_key()?;
        let cipher = encrypt_field(&pk, account_id, "settings", name, value.as_bytes())?;
        let conn = self.conn.lock().map_err(|_| EngineError::SessionClosed)?;
        conn.execute(
            "INSERT INTO settings(account_id, name, value_cipher, revision)
             VALUES (?1, ?2, ?3, 1)
             ON CONFLICT(account_id, name) DO UPDATE SET
               value_cipher = excluded.value_cipher,
               revision = settings.revision + 1",
            params![account_id, name, cipher],
        )
        .map_err(|_| EngineError::CryptoFailure)?;
        let rev: i64 = conn
            .query_row(
                "SELECT revision FROM settings WHERE account_id = ?1 AND name = ?2",
                params![account_id, name],
                |r| r.get(0),
            )
            .map_err(|_| EngineError::CryptoFailure)?;
        Ok(rev as u64)
    }

    pub fn get_setting(&self, account_id: &str, name: &str) -> Result<Option<String>, EngineError> {
        let secrets = self.load_account_secrets(account_id)?;
        let pk = secrets.projection_key()?;
        let conn = self.conn.lock().map_err(|_| EngineError::SessionClosed)?;
        let blob: Option<Vec<u8>> = conn
            .query_row(
                "SELECT value_cipher FROM settings WHERE account_id = ?1 AND name = ?2",
                params![account_id, name],
                |r| r.get(0),
            )
            .optional()
            .map_err(|_| EngineError::CryptoFailure)?;
        match blob {
            Some(b) => Ok(Some(
                String::from_utf8(decrypt_field(&pk, account_id, "settings", name, &b)?)
                    .map_err(|_| EngineError::CryptoFailure)?,
            )),
            None => Ok(None),
        }
    }

    pub fn save_mls_storage(&self, account_id: &str, raw_json: &[u8]) -> Result<(), EngineError> {
        let secrets = self.load_account_secrets(account_id)?;
        let pk = secrets.projection_key()?;
        let cipher = encrypt_field(&pk, account_id, "engine_mls_storage", account_id, raw_json)?;
        let conn = self.conn.lock().map_err(|_| EngineError::SessionClosed)?;
        conn.execute(
            "INSERT INTO engine_mls_storage(account_id, storage_cipher, updated_at_ms)
             VALUES (?1, ?2, ?3)
             ON CONFLICT(account_id) DO UPDATE SET
               storage_cipher = excluded.storage_cipher,
               updated_at_ms = excluded.updated_at_ms",
            params![account_id, cipher, now_ms() as i64],
        )
        .map_err(|_| EngineError::CryptoFailure)?;
        Ok(())
    }

    pub fn load_mls_storage(&self, account_id: &str) -> Result<Option<Vec<u8>>, EngineError> {
        let secrets = self.load_account_secrets(account_id)?;
        let pk = secrets.projection_key()?;
        let conn = self.conn.lock().map_err(|_| EngineError::SessionClosed)?;
        let blob: Option<Vec<u8>> = conn
            .query_row(
                "SELECT storage_cipher FROM engine_mls_storage WHERE account_id = ?1",
                params![account_id],
                |r| r.get(0),
            )
            .optional()
            .map_err(|_| EngineError::CryptoFailure)?;
        match blob {
            Some(b) => Ok(Some(decrypt_field(
                &pk,
                account_id,
                "engine_mls_storage",
                account_id,
                &b,
            )?)),
            None => Ok(None),
        }
    }

    pub fn save_mls_group_meta(
        &self,
        account_id: &str,
        conversation_id: &str,
        mls_group_id_hex: &str,
        routing_id_hex: &str,
        epoch: u64,
        role: &str,
    ) -> Result<(), EngineError> {
        let conn = self.conn.lock().map_err(|_| EngineError::SessionClosed)?;
        conn.execute(
            "INSERT INTO engine_mls_groups(account_id, conversation_id, mls_group_id_hex, routing_id_hex, epoch, role)
             VALUES (?1, ?2, ?3, ?4, ?5, ?6)
             ON CONFLICT(account_id, conversation_id) DO UPDATE SET
               mls_group_id_hex = excluded.mls_group_id_hex,
               routing_id_hex = excluded.routing_id_hex,
               epoch = excluded.epoch,
               role = excluded.role",
            params![
                account_id,
                conversation_id,
                mls_group_id_hex,
                routing_id_hex,
                epoch as i64,
                role
            ],
        )
        .map_err(|_| EngineError::CryptoFailure)?;
        Ok(())
    }

    pub fn lookup_mls_group_by_routing(
        &self,
        account_id: &str,
        routing_id_hex: &str,
    ) -> Result<Option<(String, String, u64)>, EngineError> {
        let conn = self.conn.lock().map_err(|_| EngineError::SessionClosed)?;
        conn.query_row(
            "SELECT conversation_id, mls_group_id_hex, epoch
             FROM engine_mls_groups WHERE account_id = ?1 AND routing_id_hex = ?2",
            params![account_id, routing_id_hex],
            |r| Ok((r.get(0)?, r.get(1)?, r.get::<_, i64>(2)? as u64)),
        )
        .optional()
        .map_err(|_| EngineError::CryptoFailure)
    }

    pub fn get_mls_group_meta(
        &self,
        account_id: &str,
        conversation_id: &str,
    ) -> Result<Option<(String, String, u64, String)>, EngineError> {
        let conn = self.conn.lock().map_err(|_| EngineError::SessionClosed)?;
        conn.query_row(
            "SELECT mls_group_id_hex, routing_id_hex, epoch, role
             FROM engine_mls_groups WHERE account_id = ?1 AND conversation_id = ?2",
            params![account_id, conversation_id],
            |r| Ok((r.get(0)?, r.get(1)?, r.get::<_, i64>(2)? as u64, r.get(3)?)),
        )
        .optional()
        .map_err(|_| EngineError::CryptoFailure)
    }

    pub fn delete_mls_group_meta(
        &self,
        account_id: &str,
        conversation_id: &str,
    ) -> Result<(), EngineError> {
        let conn = self.conn.lock().map_err(|_| EngineError::SessionClosed)?;
        conn.execute(
            "DELETE FROM engine_mls_groups WHERE account_id = ?1 AND conversation_id = ?2",
            params![account_id, conversation_id],
        )
        .map_err(|_| EngineError::CryptoFailure)?;
        Ok(())
    }

    pub fn list_mls_groups_for_backup(
        &self,
        account_id: &str,
    ) -> Result<Vec<PortableMlsGroupEntry>, EngineError> {
        let raw_rows: Vec<(String, String, String, u64, String)> = {
            let conn = self.conn.lock().map_err(|_| EngineError::SessionClosed)?;
            let mut stmt = conn
                .prepare(
                    "SELECT conversation_id, mls_group_id_hex, routing_id_hex, epoch, role
                     FROM engine_mls_groups WHERE account_id = ?1",
                )
                .map_err(|_| EngineError::CryptoFailure)?;
            let mapped = stmt
                .query_map(params![account_id], |r| {
                    Ok((
                        r.get::<_, String>(0)?,
                        r.get::<_, String>(1)?,
                        r.get::<_, String>(2)?,
                        r.get::<_, i64>(3)? as u64,
                        r.get::<_, String>(4)?,
                    ))
                })
                .map_err(|_| EngineError::CryptoFailure)?;
            let mut out = Vec::new();
            for item in mapped {
                out.push(item.map_err(|_| EngineError::CryptoFailure)?);
            }
            out
        };
        let mut entries = Vec::with_capacity(raw_rows.len());
        for (cid, mls_gid, routing_id, epoch, role) in raw_rows {
            let title = self
                .get_conversation(account_id, &cid)
                .map(|c| c.title)
                .unwrap_or_else(|_| "Marmot Group".into());
            let participants = self
                .list_participants(account_id, &cid)
                .unwrap_or_default()
                .into_iter()
                .filter(|p| p.membership == "join")
                .map(|p| p.external_id)
                .collect();
            entries.push(PortableMlsGroupEntry {
                routing_id_hex: routing_id,
                mls_group_id_hex: mls_gid,
                title,
                epoch,
                role,
                participants,
            });
        }
        Ok(entries)
    }

    pub fn device_public_b64(&self, account_id: &str) -> Result<String, EngineError> {
        let secrets = self.load_account_secrets(account_id)?;
        let sk = secrets.device_ed25519_secret()?;
        Ok(ed25519_public_b64(&sk))
    }

    pub fn mark_attachment_deleted(
        &self,
        account_id: &str,
        attachment_id: &str,
    ) -> Result<(), EngineError> {
        self.ensure_unlocked(account_id)?;
        let conn = self.conn.lock().map_err(|_| EngineError::SessionClosed)?;
        conn.execute(
            "UPDATE attachments SET state = 'deleted', cache_path_cipher = NULL
             WHERE account_id = ?1 AND attachment_id = ?2",
            params![account_id, attachment_id],
        )
        .map_err(|_| EngineError::CryptoFailure)?;
        Ok(())
    }

    pub fn record_paired_device(
        &self,
        account_id: &str,
        device_id: &str,
        mdk_device_ref: &str,
        public_key_b64: &str,
    ) -> Result<serde_json::Value, EngineError> {
        self.ensure_unlocked(account_id)?;
        let clean_dev = device_id.trim();
        let clean_pk = public_key_b64.trim();
        let clean_ref = mdk_device_ref.trim();
        if clean_dev.is_empty()
            || clean_dev.len() > 64
            || clean_dev.chars().any(char::is_control)
            || clean_pk.is_empty()
            || clean_pk.len() > 128
            || clean_pk.chars().any(char::is_control)
            || clean_ref.is_empty()
            || clean_ref.len() > 128
            || clean_ref.chars().any(char::is_control)
        {
            return Err(EngineError::InvalidRequest);
        }
        let conn = self.conn.lock().map_err(|_| EngineError::SessionClosed)?;
        let was_revoked: bool = conn
            .query_row(
                "SELECT revoked_at_ms IS NOT NULL FROM devices WHERE account_id = ?1 AND device_id = ?2",
                params![account_id, clean_dev],
                |r| r.get(0),
            )
            .optional()
            .map_err(|_| EngineError::CryptoFailure)?
            .unwrap_or(false);
        if was_revoked {
            return Err(EngineError::PermissionRequired);
        }
        conn.execute(
            "INSERT INTO devices(account_id, device_id, mdk_device_ref, public_key, key_ref, verified)
             VALUES (?1, ?2, ?3, ?4, ?5, 1)
             ON CONFLICT(account_id, device_id) DO UPDATE SET
               mdk_device_ref = excluded.mdk_device_ref,
               public_key = excluded.public_key,
               verified = 1",
            params![
                account_id,
                clean_dev,
                clean_ref,
                clean_pk.as_bytes(),
                format!("paired:{clean_dev}"),
            ],
        )
        .map_err(|_| EngineError::CryptoFailure)?;
        Ok(serde_json::json!({
            "account_id": account_id,
            "device_id": clean_dev,
            "mdk_device_ref": clean_ref,
            "public_key": clean_pk,
            "verified": true,
        }))
    }

    pub fn list_local_devices(
        &self,
        account_id: &str,
    ) -> Result<Vec<serde_json::Value>, EngineError> {
        let secrets = self.load_account_secrets(account_id)?;
        let current_device_id = Some(secrets.device_id.clone());
        let conn = self.conn.lock().map_err(|_| EngineError::SessionClosed)?;
        let mut stmt = conn
            .prepare(
                "SELECT device_id, mdk_device_ref, public_key, verified, revoked_at_ms
                 FROM devices WHERE account_id = ?1 ORDER BY device_id ASC",
            )
            .map_err(|_| EngineError::CryptoFailure)?;
        let rows = stmt
            .query_map(params![account_id], |r| {
                let dev_id: String = r.get(0)?;
                let pk_bytes: Vec<u8> = r.get(2)?;
                let revoked_at: Option<i64> = r.get(4)?;
                let is_current = current_device_id.as_deref() == Some(dev_id.as_str());
                Ok(serde_json::json!({
                    "device_id": dev_id,
                    "mdk_device_ref": r.get::<_, String>(1)?,
                    "public_key": String::from_utf8_lossy(&pk_bytes).to_string(),
                    "verified": r.get::<_, i64>(3)? != 0,
                    "revoked": revoked_at.is_some(),
                    "revoked_at_ms": revoked_at.map(|v| v as u64),
                    "current": is_current,
                }))
            })
            .map_err(|_| EngineError::CryptoFailure)?;
        let mut out = Vec::new();
        for item in rows {
            out.push(item.map_err(|_| EngineError::CryptoFailure)?);
        }
        Ok(out)
    }

    pub fn revoke_local_device(
        &self,
        account_id: &str,
        device_id: &str,
    ) -> Result<serde_json::Value, EngineError> {
        let secrets = self.load_account_secrets(account_id)?;
        if secrets.device_id == device_id {
            return Err(EngineError::InvalidRequest);
        }
        let revoked_ms = now_ms();
        let conn = self.conn.lock().map_err(|_| EngineError::SessionClosed)?;
        let changed = conn
            .execute(
                "UPDATE devices SET revoked_at_ms = ?1, verified = 0
                 WHERE account_id = ?2 AND device_id = ?3",
                params![revoked_ms as i64, account_id, device_id],
            )
            .map_err(|_| EngineError::CryptoFailure)?;
        if changed == 0 {
            return Err(EngineError::InvalidRequest);
        }
        Ok(serde_json::json!({
            "account_id": account_id,
            "device_id": device_id,
            "revoked_at_ms": revoked_ms,
        }))
    }

    pub fn raw_cipher_bytes_for_test(&self, account_id: &str, message_id: &str) -> Option<Vec<u8>> {
        let conn = self.conn.lock().ok()?;
        conn.query_row(
            "SELECT body_cipher FROM messages WHERE account_id = ?1 AND message_id = ?2",
            params![account_id, message_id],
            |r| r.get(0),
        )
        .optional()
        .ok()
        .flatten()
    }
}
