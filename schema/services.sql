BEGIN;

CREATE TABLE service_schema_migrations (
    version integer PRIMARY KEY CHECK (version > 0),
    applied_at timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE service_users (
    user_id uuid PRIMARY KEY,
    nostr_public_key text NOT NULL UNIQUE
        CHECK (nostr_public_key ~ '^[0-9a-f]{64}$'),
    created_at timestamptz NOT NULL DEFAULT now(),
    disabled_at timestamptz
);

CREATE TABLE service_devices (
    device_id uuid PRIMARY KEY,
    user_id uuid NOT NULL REFERENCES service_users(user_id) ON DELETE CASCADE,
    public_key bytea NOT NULL CHECK (octet_length(public_key) = 32),
    label text NOT NULL CHECK (char_length(label) BETWEEN 1 AND 80),
    revision bigint NOT NULL DEFAULT 1 CHECK (revision > 0),
    created_at timestamptz NOT NULL DEFAULT now(),
    revoked_at timestamptz,
    UNIQUE (user_id, device_id),
    UNIQUE (user_id, public_key)
);

CREATE TABLE service_auth_challenges (
    challenge_id uuid PRIMARY KEY,
    claimed_nostr_public_key text NOT NULL
        CHECK (claimed_nostr_public_key ~ '^[0-9a-f]{64}$'),
    device_public_key bytea NOT NULL CHECK (octet_length(device_public_key) = 32),
    nonce_digest bytea NOT NULL CHECK (octet_length(nonce_digest) = 32),
    audience text NOT NULL,
    created_at timestamptz NOT NULL DEFAULT now(),
    expires_at timestamptz NOT NULL,
    consumed_at timestamptz,
    CHECK (expires_at > created_at),
    CHECK (expires_at <= created_at + interval '5 minutes')
);
CREATE INDEX service_auth_challenges_expiry ON service_auth_challenges(expires_at);

CREATE TABLE service_session_families (
    family_id uuid PRIMARY KEY,
    user_id uuid NOT NULL,
    device_id uuid NOT NULL,
    created_at timestamptz NOT NULL DEFAULT now(),
    expires_at timestamptz NOT NULL,
    revoked_at timestamptz,
    UNIQUE (user_id, device_id, family_id),
    FOREIGN KEY (user_id, device_id)
        REFERENCES service_devices(user_id, device_id) ON DELETE CASCADE,
    CHECK (expires_at > created_at),
    CHECK (expires_at <= created_at + interval '7 days')
);

CREATE TABLE service_sessions (
    session_id uuid PRIMARY KEY,
    family_id uuid NOT NULL,
    user_id uuid NOT NULL,
    device_id uuid NOT NULL,
    access_token_digest bytea NOT NULL UNIQUE
        CHECK (octet_length(access_token_digest) = 32),
    refresh_token_digest bytea NOT NULL UNIQUE
        CHECK (octet_length(refresh_token_digest) = 32),
    created_at timestamptz NOT NULL DEFAULT now(),
    access_expires_at timestamptz NOT NULL,
    refresh_expires_at timestamptz NOT NULL,
    revoked_at timestamptz,
    replaced_by uuid REFERENCES service_sessions(session_id) ON DELETE SET NULL,
    FOREIGN KEY (user_id, device_id)
        REFERENCES service_devices(user_id, device_id) ON DELETE CASCADE,
    FOREIGN KEY (user_id, device_id, family_id)
        REFERENCES service_session_families(user_id, device_id, family_id) ON DELETE CASCADE,
    CHECK (access_expires_at > created_at),
    CHECK (access_expires_at <= created_at + interval '15 minutes'),
    CHECK (refresh_expires_at >= access_expires_at),
    CHECK (refresh_expires_at <= created_at + interval '7 days')
);
CREATE INDEX service_sessions_family ON service_sessions(family_id);
CREATE INDEX service_sessions_expiry ON service_sessions(refresh_expires_at);

CREATE TABLE service_preferences (
    user_id uuid PRIMARY KEY REFERENCES service_users(user_id) ON DELETE CASCADE,
    value jsonb NOT NULL CHECK (jsonb_typeof(value) = 'object'),
    revision bigint NOT NULL DEFAULT 1 CHECK (revision > 0),
    updated_at timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE service_idempotency (
    user_id uuid NOT NULL,
    device_id uuid NOT NULL,
    operation text NOT NULL CHECK (char_length(operation) BETWEEN 1 AND 128),
    idempotency_key text NOT NULL CHECK (char_length(idempotency_key) BETWEEN 16 AND 128),
    request_digest bytea NOT NULL CHECK (octet_length(request_digest) = 32),
    response_cipher bytea,
    response_status integer CHECK (response_status BETWEEN 100 AND 599),
    created_at timestamptz NOT NULL DEFAULT now(),
    expires_at timestamptz NOT NULL,
    PRIMARY KEY (user_id, device_id, operation, idempotency_key),
    FOREIGN KEY (user_id, device_id)
        REFERENCES service_devices(user_id, device_id) ON DELETE CASCADE,
    CHECK (expires_at > created_at)
);
CREATE INDEX service_idempotency_expiry ON service_idempotency(expires_at);

CREATE TABLE service_diagnostics (
    diagnostic_id uuid PRIMARY KEY,
    user_id uuid NOT NULL REFERENCES service_users(user_id) ON DELETE CASCADE,
    device_id uuid NOT NULL,
    platform text NOT NULL CHECK (platform IN ('ios', 'android', 'web', 'desktop')),
    app_version text NOT NULL CHECK (char_length(app_version) BETWEEN 1 AND 40),
    counters jsonb NOT NULL CHECK (jsonb_typeof(counters) = 'object'),
    consented_at timestamptz NOT NULL,
    received_at timestamptz NOT NULL DEFAULT now(),
    expires_at timestamptz NOT NULL,
    FOREIGN KEY (user_id, device_id)
        REFERENCES service_devices(user_id, device_id) ON DELETE CASCADE,
    CHECK (expires_at > received_at)
);
CREATE INDEX service_diagnostics_expiry ON service_diagnostics(expires_at);

CREATE TABLE service_push_subscriptions (
    subscription_id uuid PRIMARY KEY,
    user_id uuid NOT NULL,
    device_id uuid NOT NULL,
    provider text NOT NULL CHECK (provider IN ('apns', 'fcm', 'unifiedpush')),
    token_cipher bytea NOT NULL CHECK (octet_length(token_cipher) >= 16),
    consented_at timestamptz NOT NULL,
    created_at timestamptz NOT NULL DEFAULT now(),
    expires_at timestamptz NOT NULL,
    UNIQUE (user_id, device_id, provider),
    FOREIGN KEY (user_id, device_id)
        REFERENCES service_devices(user_id, device_id) ON DELETE CASCADE,
    CHECK (expires_at > created_at),
    CHECK (expires_at <= created_at + interval '30 days')
);
CREATE INDEX service_push_expiry ON service_push_subscriptions(expires_at);

CREATE TABLE service_auth_replays (
    event_id text PRIMARY KEY CHECK (event_id ~ '^[0-9a-f]{64}$'),
    public_key text NOT NULL CHECK (public_key ~ '^[0-9a-f]{64}$'),
    operation text NOT NULL CHECK (char_length(operation) BETWEEN 1 AND 128),
    applied_at timestamptz NOT NULL DEFAULT now(),
    expires_at timestamptz NOT NULL,
    CHECK (expires_at > applied_at)
);
CREATE INDEX service_auth_replays_expiry ON service_auth_replays(expires_at);

CREATE TABLE blossom_blobs (
    sha256 text PRIMARY KEY CHECK (sha256 ~ '^[0-9a-f]{64}$'),
    uploader_pubkey text NOT NULL CHECK (uploader_pubkey ~ '^[0-9a-f]{64}$'),
    size_bytes bigint NOT NULL CHECK (size_bytes > 0),
    mime_type text NOT NULL,
    uploaded_unix bigint NOT NULL CHECK (uploaded_unix >= 0)
);
CREATE INDEX blossom_blobs_uploader ON blossom_blobs(uploader_pubkey, uploaded_unix DESC);

CREATE TABLE blossom_blob_owners (
    sha256 text NOT NULL REFERENCES blossom_blobs(sha256) ON DELETE CASCADE,
    uploader_pubkey text NOT NULL CHECK (uploader_pubkey ~ '^[0-9a-f]{64}$'),
    uploaded_unix bigint NOT NULL CHECK (uploaded_unix >= 0),
    PRIMARY KEY (sha256, uploader_pubkey)
);
CREATE INDEX blossom_blob_owners_uploader ON blossom_blob_owners(uploader_pubkey, uploaded_unix DESC);

INSERT INTO service_schema_migrations(version) VALUES (1);
COMMIT;
