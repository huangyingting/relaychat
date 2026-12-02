package db

import (
	"context"
	"database/sql"
	"fmt"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"time"

	_ "github.com/jackc/pgx/v5/stdlib"
	_ "modernc.org/sqlite"
)

type Dialect string

const (
	DialectSQLite   Dialect = "sqlite"
	DialectPostgres Dialect = "postgres"
)

const sqliteSchema = `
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
    provider TEXT NOT NULL CHECK (provider IN ('apns', 'fcm')),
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
`

const postgresSchema = `
CREATE TABLE IF NOT EXISTS service_schema_migrations (
    version BIGINT PRIMARY KEY CHECK (version > 0),
    applied_at TEXT NOT NULL
);

CREATE TABLE IF NOT EXISTS service_users (
    user_id TEXT PRIMARY KEY,
    nostr_public_key TEXT NOT NULL UNIQUE CHECK (char_length(nostr_public_key) = 64),
    created_at TEXT NOT NULL,
    disabled_at TEXT
);

CREATE TABLE IF NOT EXISTS service_devices (
    device_id TEXT PRIMARY KEY,
    user_id TEXT NOT NULL REFERENCES service_users(user_id) ON DELETE CASCADE,
    public_key BYTEA NOT NULL CHECK (octet_length(public_key) = 32),
    label TEXT NOT NULL CHECK (char_length(label) BETWEEN 1 AND 80),
    revision BIGINT NOT NULL DEFAULT 1 CHECK (revision > 0),
    created_at TEXT NOT NULL,
    revoked_at TEXT,
    UNIQUE (user_id, device_id),
    UNIQUE (user_id, public_key)
);

CREATE TABLE IF NOT EXISTS service_auth_challenges (
    challenge_id TEXT PRIMARY KEY,
    claimed_nostr_public_key TEXT NOT NULL CHECK (char_length(claimed_nostr_public_key) = 64),
    device_public_key BYTEA NOT NULL CHECK (octet_length(device_public_key) = 32),
    nonce_digest BYTEA NOT NULL CHECK (octet_length(nonce_digest) = 32),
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
    access_token_digest BYTEA NOT NULL UNIQUE CHECK (octet_length(access_token_digest) = 32),
    refresh_token_digest BYTEA NOT NULL UNIQUE CHECK (octet_length(refresh_token_digest) = 32),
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
    revision BIGINT NOT NULL DEFAULT 1 CHECK (revision > 0),
    updated_at TEXT NOT NULL
);

CREATE TABLE IF NOT EXISTS service_idempotency (
    user_id TEXT NOT NULL,
    device_id TEXT NOT NULL,
    operation TEXT NOT NULL CHECK (char_length(operation) BETWEEN 1 AND 128),
    idempotency_key TEXT NOT NULL CHECK (char_length(idempotency_key) BETWEEN 16 AND 128),
    request_digest BYTEA NOT NULL CHECK (octet_length(request_digest) = 32),
    response_cipher BYTEA,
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
    app_version TEXT NOT NULL CHECK (char_length(app_version) BETWEEN 1 AND 40),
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
    provider TEXT NOT NULL CHECK (provider IN ('apns', 'fcm')),
    token_cipher BYTEA NOT NULL CHECK (octet_length(token_cipher) >= 16),
    consented_at TEXT NOT NULL,
    created_at TEXT NOT NULL,
    expires_at TEXT NOT NULL,
    UNIQUE (user_id, device_id, provider),
    FOREIGN KEY (user_id, device_id) REFERENCES service_devices(user_id, device_id) ON DELETE CASCADE
);

CREATE TABLE IF NOT EXISTS service_auth_replays (
    event_id TEXT PRIMARY KEY CHECK (char_length(event_id) = 64),
    public_key TEXT NOT NULL CHECK (char_length(public_key) = 64),
    operation TEXT NOT NULL CHECK (char_length(operation) BETWEEN 1 AND 128),
    applied_at TEXT NOT NULL,
    expires_at TEXT NOT NULL
);

CREATE TABLE IF NOT EXISTS call_schema_migrations (
    version BIGINT PRIMARY KEY CHECK (version > 0),
    applied_at TEXT NOT NULL
);

CREATE TABLE IF NOT EXISTS call_sessions (
    call_id TEXT PRIMARY KEY,
    owner_public_key TEXT NOT NULL CHECK (char_length(owner_public_key) = 64),
    client_call_id TEXT NOT NULL,
    join_capability_digest BYTEA NOT NULL CHECK (octet_length(join_capability_digest) = 32),
    video INTEGER NOT NULL CHECK (video IN (0, 1)),
    media_e2ee_required INTEGER NOT NULL DEFAULT 1 CHECK (media_e2ee_required = 1),
    state TEXT NOT NULL CHECK (state IN ('inviting', 'active', 'ended')),
    revision BIGINT NOT NULL DEFAULT 1 CHECK (revision > 0),
    key_epoch BIGINT NOT NULL DEFAULT 1 CHECK (key_epoch > 0),
    created_at TEXT NOT NULL,
    expires_at TEXT NOT NULL,
    UNIQUE (owner_public_key, client_call_id)
);

CREATE TABLE IF NOT EXISTS call_allowlist (
    call_id TEXT NOT NULL REFERENCES call_sessions(call_id) ON DELETE CASCADE,
    public_key TEXT NOT NULL CHECK (char_length(public_key) = 64),
    revoked_at TEXT,
    PRIMARY KEY (call_id, public_key)
);

CREATE TABLE IF NOT EXISTS call_participants (
    call_id TEXT NOT NULL,
    participant_id TEXT NOT NULL,
    public_key TEXT NOT NULL CHECK (char_length(public_key) = 64),
    joined_at TEXT NOT NULL,
    disconnected_at TEXT,
    PRIMARY KEY (call_id, participant_id),
    FOREIGN KEY (call_id, public_key) REFERENCES call_allowlist(call_id, public_key) ON DELETE CASCADE,
    CHECK (disconnected_at IS NULL OR disconnected_at >= joined_at)
);

CREATE TABLE IF NOT EXISTS call_idempotency (
    public_key TEXT NOT NULL CHECK (char_length(public_key) = 64),
    operation TEXT NOT NULL CHECK (char_length(operation) BETWEEN 1 AND 128),
    idempotency_key TEXT NOT NULL CHECK (char_length(idempotency_key) BETWEEN 16 AND 128),
    request_digest BYTEA NOT NULL CHECK (octet_length(request_digest) = 32),
    response_cipher BYTEA,
    response_status INTEGER CHECK (response_status BETWEEN 100 AND 599),
    created_at TEXT NOT NULL,
    expires_at TEXT NOT NULL,
    PRIMARY KEY (public_key, operation, idempotency_key)
);

CREATE TABLE IF NOT EXISTS call_auth_replays (
    event_id TEXT PRIMARY KEY CHECK (char_length(event_id) = 64),
    public_key TEXT NOT NULL CHECK (char_length(public_key) = 64),
    operation TEXT NOT NULL CHECK (char_length(operation) BETWEEN 1 AND 128),
    applied_at TEXT NOT NULL,
    expires_at TEXT NOT NULL
);

CREATE TABLE IF NOT EXISTS blossom_blobs (
    sha256 TEXT PRIMARY KEY CHECK (char_length(sha256) = 64),
    uploader_pubkey TEXT NOT NULL CHECK (char_length(uploader_pubkey) = 64),
    size_bytes BIGINT NOT NULL CHECK (size_bytes > 0),
    mime_type TEXT NOT NULL,
    uploaded_unix BIGINT NOT NULL CHECK (uploaded_unix >= 0)
);

CREATE TABLE IF NOT EXISTS blossom_blob_owners (
    sha256 TEXT NOT NULL REFERENCES blossom_blobs(sha256) ON DELETE CASCADE,
    uploader_pubkey TEXT NOT NULL CHECK (char_length(uploader_pubkey) = 64),
    uploaded_unix BIGINT NOT NULL CHECK (uploaded_unix >= 0),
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
`

func PostgresSchema() string {
	return postgresSchema
}

func IsPostgresDSN(dsn string) bool {
	trimmed := strings.ToLower(strings.TrimSpace(dsn))
	return strings.HasPrefix(trimmed, "postgres://") || strings.HasPrefix(trimmed, "postgresql://")
}

// RebindForDialect rewrites SQLite '?' bind placeholders outside single-quoted string literals
// and SQL line/block comments into PostgreSQL '$1, $2, ...' positional bind parameters.
func RebindForDialect(dialect Dialect, query string) string {
	if dialect != DialectPostgres {
		return query
	}
	var b strings.Builder
	b.Grow(len(query) + 16)
	inSingleQuote := false
	inDoubleQuote := false
	paramIdx := 1
	for i := 0; i < len(query); i++ {
		ch := query[i]
		if !inSingleQuote && !inDoubleQuote && ch == '-' && i+1 < len(query) && query[i+1] == '-' {
			for i < len(query) && query[i] != '\n' {
				b.WriteByte(query[i])
				i++
			}
			if i < len(query) {
				b.WriteByte('\n')
			}
			continue
		}
		if !inSingleQuote && !inDoubleQuote && ch == '/' && i+1 < len(query) && query[i+1] == '*' {
			b.WriteByte('/')
			b.WriteByte('*')
			i += 2
			for i < len(query) {
				if query[i] == '*' && i+1 < len(query) && query[i+1] == '/' {
					b.WriteByte('*')
					b.WriteByte('/')
					i++
					break
				}
				b.WriteByte(query[i])
				i++
			}
			continue
		}
		if ch == '\'' && !inDoubleQuote {
			b.WriteByte(ch)
			if inSingleQuote && i+1 < len(query) && query[i+1] == '\'' {
				b.WriteByte('\'')
				i++
				continue
			}
			inSingleQuote = !inSingleQuote
			continue
		}
		if ch == '"' && !inSingleQuote {
			b.WriteByte(ch)
			if inDoubleQuote && i+1 < len(query) && query[i+1] == '"' {
				b.WriteByte('"')
				i++
				continue
			}
			inDoubleQuote = !inDoubleQuote
			continue
		}
		if ch == '?' && !inSingleQuote && !inDoubleQuote {
			b.WriteByte('$')
			b.WriteString(strconv.Itoa(paramIdx))
			paramIdx++
			continue
		}
		b.WriteByte(ch)
	}
	return b.String()
}

type Store struct {
	SQL     *sql.DB
	Dialect Dialect
}

type Tx struct {
	raw     *sql.Tx
	dialect Dialect
}

func Open(dsn string) (*Store, error) {
	if IsPostgresDSN(dsn) {
		return OpenPostgres(dsn)
	}
	return OpenSQLite(dsn)
}

func withSQLitePragmas(dsn string) string {
	const pragmas = "_pragma=foreign_keys(1)&_pragma=busy_timeout(5000)&_pragma=secure_delete(1)&_pragma=temp_store(2)"
	if strings.Contains(dsn, "_pragma=foreign_keys") {
		return dsn
	}
	if strings.Contains(dsn, "?") {
		return dsn + "&" + pragmas
	}
	return dsn + "?" + pragmas
}

func OpenSQLite(dsn string) (*Store, error) {
	trimmed := strings.TrimSpace(dsn)
	if trimmed != "" && trimmed != ":memory:" && !strings.HasPrefix(trimmed, "file:") {
		if dir := filepath.Dir(trimmed); dir != "" && dir != "." {
			_ = os.MkdirAll(dir, 0o700)
		}
		if f, err := os.OpenFile(trimmed, os.O_RDWR|os.O_CREATE, 0o600); err == nil {
			_ = f.Chmod(0o600)
			_ = f.Close()
		}
	}
	openDSN := dsn
	if trimmed != "" && trimmed != ":memory:" {
		openDSN = withSQLitePragmas(dsn)
	}
	conn, err := sql.Open("sqlite", openDSN)
	if err != nil {
		return nil, err
	}
	conn.SetMaxOpenConns(1)
	if _, err := conn.Exec(sqliteSchema); err != nil {
		_ = conn.Close()
		return nil, fmt.Errorf("apply sqlite schema: %w", err)
	}
	if trimmed != "" && trimmed != ":memory:" && !strings.HasPrefix(trimmed, "file:") {
		for _, suffix := range []string{"-wal", "-shm"} {
			if _, stErr := os.Stat(trimmed + suffix); stErr == nil {
				_ = os.Chmod(trimmed+suffix, 0o600)
			}
		}
	}
	st := &Store{SQL: conn, Dialect: DialectSQLite}
	now := time.Now().UTC().Format("2006-01-02T15:04:05.000000000Z")
	_, _ = st.Exec(`INSERT INTO blossom_blob_owners(sha256, uploader_pubkey, uploaded_unix) SELECT sha256, uploader_pubkey, uploaded_unix FROM blossom_blobs ON CONFLICT(sha256, uploader_pubkey) DO NOTHING`)
	_, _ = st.Exec(`INSERT INTO service_schema_migrations(version, applied_at) VALUES (1, ?) ON CONFLICT(version) DO NOTHING`, now)
	_, _ = st.Exec(`INSERT INTO call_schema_migrations(version, applied_at) VALUES (1, ?) ON CONFLICT(version) DO NOTHING`, now)
	return st, nil
}

func OpenPostgres(dsn string) (*Store, error) {
	conn, err := sql.Open("pgx", dsn)
	if err != nil {
		return nil, err
	}
	conn.SetMaxOpenConns(25)
	conn.SetMaxIdleConns(5)
	conn.SetConnMaxIdleTime(5 * time.Minute)
	conn.SetConnMaxLifetime(30 * time.Minute)
	pingCtx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()
	if err := conn.PingContext(pingCtx); err != nil {
		_ = conn.Close()
		return nil, fmt.Errorf("connect postgres: %w", err)
	}
	if _, err := conn.Exec(postgresSchema); err != nil {
		_ = conn.Close()
		return nil, fmt.Errorf("apply postgres schema: %w", err)
	}
	st := &Store{SQL: conn, Dialect: DialectPostgres}
	now := time.Now().UTC().Format("2006-01-02T15:04:05.000000000Z")
	_, _ = st.Exec(`INSERT INTO blossom_blob_owners(sha256, uploader_pubkey, uploaded_unix) SELECT sha256, uploader_pubkey, uploaded_unix FROM blossom_blobs ON CONFLICT(sha256, uploader_pubkey) DO NOTHING`)
	_, _ = st.Exec(`INSERT INTO service_schema_migrations(version, applied_at) VALUES (1, ?) ON CONFLICT(version) DO NOTHING`, now)
	_, _ = st.Exec(`INSERT INTO call_schema_migrations(version, applied_at) VALUES (1, ?) ON CONFLICT(version) DO NOTHING`, now)
	return st, nil
}

func (s *Store) Rebind(query string) string {
	return RebindForDialect(s.Dialect, query)
}

func (s *Store) Exec(query string, args ...any) (sql.Result, error) {
	return s.SQL.Exec(s.Rebind(query), args...)
}

func (s *Store) Query(query string, args ...any) (*sql.Rows, error) {
	return s.SQL.Query(s.Rebind(query), args...)
}

func (s *Store) QueryRow(query string, args ...any) *sql.Row {
	return s.SQL.QueryRow(s.Rebind(query), args...)
}

func (s *Store) Begin() (*Tx, error) {
	tx, err := s.SQL.Begin()
	if err != nil {
		return nil, err
	}
	return &Tx{raw: tx, dialect: s.Dialect}, nil
}

func (t *Tx) Exec(query string, args ...any) (sql.Result, error) {
	return t.raw.Exec(RebindForDialect(t.dialect, query), args...)
}

func (t *Tx) Query(query string, args ...any) (*sql.Rows, error) {
	return t.raw.Query(RebindForDialect(t.dialect, query), args...)
}

func (t *Tx) QueryRow(query string, args ...any) *sql.Row {
	return t.raw.QueryRow(RebindForDialect(t.dialect, query), args...)
}

func (t *Tx) Commit() error {
	return t.raw.Commit()
}

func (t *Tx) Rollback() error {
	return t.raw.Rollback()
}

func (s *Store) Close() error {
	return s.SQL.Close()
}
