use std::path::Path;
use std::sync::{Mutex, MutexGuard};

use rusqlite::Connection;

const SQLITE_SCHEMA: &str = r#"
PRAGMA foreign_keys = ON;
PRAGMA journal_mode = WAL;
PRAGMA busy_timeout = 5000;
PRAGMA secure_delete = ON;
PRAGMA temp_store = MEMORY;
PRAGMA trusted_schema = OFF;

CREATE TABLE IF NOT EXISTS service_schema_migrations (
    version INTEGER PRIMARY KEY CHECK (version > 0),
    applied_at TEXT NOT NULL
);

CREATE TABLE IF NOT EXISTS service_users (
    user_id TEXT PRIMARY KEY,
    nostr_public_key TEXT NOT NULL UNIQUE CHECK (length(nostr_public_key) = 64),
    created_at TEXT NOT NULL,
    disabled_at TEXT
);

CREATE TABLE IF NOT EXISTS service_devices (
    device_id TEXT PRIMARY KEY,
    user_id TEXT NOT NULL REFERENCES service_users(user_id) ON DELETE CASCADE,
    public_key BLOB NOT NULL CHECK (length(public_key) = 32),
    label TEXT NOT NULL CHECK (length(label) BETWEEN 1 AND 80),
    revision INTEGER NOT NULL DEFAULT 1 CHECK (revision > 0),
    created_at TEXT NOT NULL,
    revoked_at TEXT,
    UNIQUE (user_id, device_id),
    UNIQUE (user_id, public_key)
);

CREATE TABLE IF NOT EXISTS service_auth_challenges (
    challenge_id TEXT PRIMARY KEY,
    claimed_nostr_public_key TEXT NOT NULL CHECK (length(claimed_nostr_public_key) = 64),
    device_public_key BLOB NOT NULL CHECK (length(device_public_key) = 32),
    nonce_digest BLOB NOT NULL CHECK (length(nonce_digest) = 32),
    audience TEXT NOT NULL,
    created_at TEXT NOT NULL,
    expires_at TEXT NOT NULL,
    consumed_at TEXT
);

CREATE TABLE IF NOT EXISTS service_session_families (
    family_id TEXT PRIMARY KEY,
    user_id TEXT NOT NULL,
    device_id TEXT NOT NULL,
    created_at TEXT NOT NULL,
    expires_at TEXT NOT NULL,
    revoked_at TEXT,
    UNIQUE (user_id, device_id, family_id),
    FOREIGN KEY (user_id, device_id) REFERENCES service_devices(user_id, device_id) ON DELETE CASCADE
);

CREATE TABLE IF NOT EXISTS service_sessions (
    session_id TEXT PRIMARY KEY,
    family_id TEXT NOT NULL,
    user_id TEXT NOT NULL,
    device_id TEXT NOT NULL,
    access_token_digest BLOB NOT NULL UNIQUE CHECK (length(access_token_digest) = 32),
    refresh_token_digest BLOB NOT NULL UNIQUE CHECK (length(refresh_token_digest) = 32),
    created_at TEXT NOT NULL,
    access_expires_at TEXT NOT NULL,
    refresh_expires_at TEXT NOT NULL,
    revoked_at TEXT,
    replaced_by TEXT REFERENCES service_sessions(session_id) ON DELETE SET NULL,
    FOREIGN KEY (user_id, device_id) REFERENCES service_devices(user_id, device_id) ON DELETE CASCADE,
    FOREIGN KEY (user_id, device_id, family_id) REFERENCES service_session_families(user_id, device_id, family_id) ON DELETE CASCADE
);

CREATE TABLE IF NOT EXISTS service_preferences (
    user_id TEXT PRIMARY KEY REFERENCES service_users(user_id) ON DELETE CASCADE,
    value_json TEXT NOT NULL,
    revision INTEGER NOT NULL DEFAULT 1 CHECK (revision > 0),
    updated_at TEXT NOT NULL
);

CREATE TABLE IF NOT EXISTS service_idempotency (
    user_id TEXT NOT NULL,
    device_id TEXT NOT NULL,
    operation TEXT NOT NULL CHECK (length(operation) BETWEEN 1 AND 128),
    idempotency_key TEXT NOT NULL CHECK (length(idempotency_key) BETWEEN 16 AND 128),
    request_digest BLOB NOT NULL CHECK (length(request_digest) = 32),
    response_cipher BLOB,
    response_status INTEGER CHECK (response_status BETWEEN 100 AND 599),
    created_at TEXT NOT NULL,
    expires_at TEXT NOT NULL,
    PRIMARY KEY (user_id, device_id, operation, idempotency_key),
    FOREIGN KEY (user_id, device_id) REFERENCES service_devices(user_id, device_id) ON DELETE CASCADE
);

CREATE TABLE IF NOT EXISTS service_diagnostics (
    diagnostic_id TEXT PRIMARY KEY,
    user_id TEXT NOT NULL REFERENCES service_users(user_id) ON DELETE CASCADE,
    device_id TEXT NOT NULL,
    platform TEXT NOT NULL CHECK (platform IN ('ios', 'android', 'web', 'desktop')),
    app_version TEXT NOT NULL CHECK (length(app_version) BETWEEN 1 AND 40),
    counters_json TEXT NOT NULL,
    consented_at TEXT NOT NULL,
    received_at TEXT NOT NULL,
    expires_at TEXT NOT NULL,
    FOREIGN KEY (user_id, device_id) REFERENCES service_devices(user_id, device_id) ON DELETE CASCADE
);

CREATE TABLE IF NOT EXISTS service_push_subscriptions (
    subscription_id TEXT PRIMARY KEY,
    user_id TEXT NOT NULL,
    device_id TEXT NOT NULL,
    provider TEXT NOT NULL CHECK (provider IN ('apns', 'fcm', 'unifiedpush')),
    token_cipher BLOB NOT NULL CHECK (length(token_cipher) >= 16),
    consented_at TEXT NOT NULL,
    created_at TEXT NOT NULL,
    expires_at TEXT NOT NULL,
    UNIQUE (user_id, device_id, provider),
    FOREIGN KEY (user_id, device_id) REFERENCES service_devices(user_id, device_id) ON DELETE CASCADE
);

CREATE TABLE IF NOT EXISTS service_auth_replays (
    event_id TEXT PRIMARY KEY CHECK (length(event_id) = 64),
    public_key TEXT NOT NULL CHECK (length(public_key) = 64),
    operation TEXT NOT NULL CHECK (length(operation) BETWEEN 1 AND 128),
    applied_at TEXT NOT NULL,
    expires_at TEXT NOT NULL
);

CREATE TABLE IF NOT EXISTS call_schema_migrations (
    version INTEGER PRIMARY KEY CHECK (version > 0),
    applied_at TEXT NOT NULL
);

CREATE TABLE IF NOT EXISTS call_sessions (
    call_id TEXT PRIMARY KEY,
    owner_public_key TEXT NOT NULL CHECK (length(owner_public_key) = 64),
    client_call_id TEXT NOT NULL,
    join_capability_digest BLOB NOT NULL CHECK (length(join_capability_digest) = 32),
    video INTEGER NOT NULL CHECK (video IN (0, 1)),
    media_e2ee_required INTEGER NOT NULL DEFAULT 1 CHECK (media_e2ee_required = 1),
    state TEXT NOT NULL CHECK (state IN ('inviting', 'active', 'ended')),
    revision INTEGER NOT NULL DEFAULT 1 CHECK (revision > 0),
    key_epoch INTEGER NOT NULL DEFAULT 1 CHECK (key_epoch > 0),
    created_at TEXT NOT NULL,
    expires_at TEXT NOT NULL,
    UNIQUE (owner_public_key, client_call_id)
);

CREATE TABLE IF NOT EXISTS call_allowlist (
    call_id TEXT NOT NULL REFERENCES call_sessions(call_id) ON DELETE CASCADE,
    public_key TEXT NOT NULL CHECK (length(public_key) = 64),
    revoked_at TEXT,
    PRIMARY KEY (call_id, public_key)
);

CREATE TABLE IF NOT EXISTS call_participants (
    call_id TEXT NOT NULL,
    participant_id TEXT NOT NULL,
    public_key TEXT NOT NULL CHECK (length(public_key) = 64),
    joined_at TEXT NOT NULL,
    disconnected_at TEXT,
    PRIMARY KEY (call_id, participant_id),
    FOREIGN KEY (call_id, public_key) REFERENCES call_allowlist(call_id, public_key) ON DELETE CASCADE,
    CHECK (disconnected_at IS NULL OR disconnected_at >= joined_at)
);

CREATE TABLE IF NOT EXISTS call_idempotency (
    public_key TEXT NOT NULL CHECK (length(public_key) = 64),
    operation TEXT NOT NULL CHECK (length(operation) BETWEEN 1 AND 128),
    idempotency_key TEXT NOT NULL CHECK (length(idempotency_key) BETWEEN 16 AND 128),
    request_digest BLOB NOT NULL CHECK (length(request_digest) = 32),
    response_cipher BLOB,
    response_status INTEGER CHECK (response_status BETWEEN 100 AND 599),
    created_at TEXT NOT NULL,
    expires_at TEXT NOT NULL,
    PRIMARY KEY (public_key, operation, idempotency_key)
);

CREATE TABLE IF NOT EXISTS call_auth_replays (
    event_id TEXT PRIMARY KEY CHECK (length(event_id) = 64),
    public_key TEXT NOT NULL CHECK (length(public_key) = 64),
    operation TEXT NOT NULL CHECK (length(operation) BETWEEN 1 AND 128),
    applied_at TEXT NOT NULL,
    expires_at TEXT NOT NULL
);

CREATE TABLE IF NOT EXISTS blossom_blobs (
    sha256 TEXT PRIMARY KEY CHECK (length(sha256) = 64),
    uploader_pubkey TEXT NOT NULL CHECK (length(uploader_pubkey) = 64),
    size_bytes INTEGER NOT NULL CHECK (size_bytes > 0),
    mime_type TEXT NOT NULL,
    uploaded_unix INTEGER NOT NULL CHECK (uploaded_unix >= 0)
);

CREATE TABLE IF NOT EXISTS blossom_blob_owners (
    sha256 TEXT NOT NULL REFERENCES blossom_blobs(sha256) ON DELETE CASCADE,
    uploader_pubkey TEXT NOT NULL CHECK (length(uploader_pubkey) = 64),
    uploaded_unix INTEGER NOT NULL CHECK (uploaded_unix >= 0),
    PRIMARY KEY (sha256, uploader_pubkey)
);

CREATE INDEX IF NOT EXISTS service_auth_challenges_expiry ON service_auth_challenges(expires_at);
CREATE INDEX IF NOT EXISTS service_sessions_family ON service_sessions(family_id);
CREATE INDEX IF NOT EXISTS service_sessions_expiry ON service_sessions(refresh_expires_at);
CREATE INDEX IF NOT EXISTS service_idempotency_expiry ON service_idempotency(expires_at);
CREATE INDEX IF NOT EXISTS service_diagnostics_expiry ON service_diagnostics(expires_at);
CREATE INDEX IF NOT EXISTS service_push_expiry ON service_push_subscriptions(expires_at);
CREATE INDEX IF NOT EXISTS service_auth_replays_expiry ON service_auth_replays(expires_at);
CREATE INDEX IF NOT EXISTS call_sessions_expiry ON call_sessions(expires_at);
CREATE INDEX IF NOT EXISTS call_participants_active ON call_participants(call_id, disconnected_at);
CREATE INDEX IF NOT EXISTS call_idempotency_expiry ON call_idempotency(expires_at);
CREATE INDEX IF NOT EXISTS call_auth_replays_expiry ON call_auth_replays(expires_at);
CREATE INDEX IF NOT EXISTS blossom_blobs_uploader ON blossom_blobs(uploader_pubkey, uploaded_unix DESC);
CREATE INDEX IF NOT EXISTS blossom_blob_owners_uploader ON blossom_blob_owners(uploader_pubkey, uploaded_unix DESC);
"#;

pub struct Store {
    conn: Mutex<Connection>,
}

impl Store {
    pub fn open(path: &str) -> Result<Self, String> {
        let conn = if path == ":memory:" {
            Connection::open_in_memory().map_err(|e| e.to_string())?
        } else {
            let p = Path::new(path);
            if let Some(parent) = p.parent()
                && !parent.as_os_str().is_empty()
            {
                std::fs::create_dir_all(parent).map_err(|e| e.to_string())?;
            }
            let c = Connection::open(p).map_err(|e| e.to_string())?;
            #[cfg(unix)]
            {
                use std::os::unix::fs::PermissionsExt;
                let _ = std::fs::set_permissions(p, std::fs::Permissions::from_mode(0o600));
            }
            c
        };
        conn.execute_batch(SQLITE_SCHEMA)
            .map_err(|e| e.to_string())?;
        Ok(Self {
            conn: Mutex::new(conn),
        })
    }

    pub fn lock(&self) -> Result<MutexGuard<'_, Connection>, String> {
        self.conn.lock().map_err(|_| "db mutex poisoned".to_owned())
    }
}
