BEGIN;

CREATE TABLE call_schema_migrations (
    version integer PRIMARY KEY CHECK (version > 0),
    applied_at timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE call_sessions (
    call_id uuid PRIMARY KEY,
    owner_public_key text NOT NULL CHECK (owner_public_key ~ '^[0-9a-f]{64}$'),
    client_call_id uuid NOT NULL,
    join_capability_digest bytea NOT NULL
        CHECK (octet_length(join_capability_digest) = 32),
    video boolean NOT NULL,
    media_e2ee_required boolean NOT NULL DEFAULT true CHECK (media_e2ee_required),
    state text NOT NULL CHECK (state IN ('inviting', 'active', 'ended')),
    revision bigint NOT NULL DEFAULT 1 CHECK (revision > 0),
    key_epoch bigint NOT NULL DEFAULT 1 CHECK (key_epoch > 0),
    created_at timestamptz NOT NULL DEFAULT now(),
    expires_at timestamptz NOT NULL,
    UNIQUE (owner_public_key, client_call_id),
    CHECK (expires_at > created_at),
    CHECK (expires_at <= created_at + interval '8 hours')
);
CREATE INDEX call_sessions_expiry ON call_sessions(expires_at);

CREATE TABLE call_allowlist (
    call_id uuid NOT NULL REFERENCES call_sessions(call_id) ON DELETE CASCADE,
    public_key text NOT NULL CHECK (public_key ~ '^[0-9a-f]{64}$'),
    revoked_at timestamptz,
    PRIMARY KEY (call_id, public_key)
);

CREATE TABLE call_participants (
    call_id uuid NOT NULL,
    participant_id uuid NOT NULL,
    public_key text NOT NULL CHECK (public_key ~ '^[0-9a-f]{64}$'),
    joined_at timestamptz NOT NULL DEFAULT now(),
    disconnected_at timestamptz,
    PRIMARY KEY (call_id, participant_id),
    FOREIGN KEY (call_id, public_key)
        REFERENCES call_allowlist(call_id, public_key) ON DELETE CASCADE,
    CHECK (disconnected_at IS NULL OR disconnected_at >= joined_at)
);
CREATE INDEX call_participants_active ON call_participants(call_id, disconnected_at);

CREATE TABLE call_idempotency (
    public_key text NOT NULL CHECK (public_key ~ '^[0-9a-f]{64}$'),
    operation text NOT NULL CHECK (char_length(operation) BETWEEN 1 AND 128),
    idempotency_key text NOT NULL CHECK (char_length(idempotency_key) BETWEEN 16 AND 128),
    request_digest bytea NOT NULL CHECK (octet_length(request_digest) = 32),
    response_cipher bytea,
    response_status integer CHECK (response_status BETWEEN 100 AND 599),
    created_at timestamptz NOT NULL DEFAULT now(),
    expires_at timestamptz NOT NULL,
    PRIMARY KEY (public_key, operation, idempotency_key),
    CHECK (expires_at > created_at)
);
CREATE INDEX call_idempotency_expiry ON call_idempotency(expires_at);

CREATE TABLE call_auth_replays (
    event_id text PRIMARY KEY CHECK (event_id ~ '^[0-9a-f]{64}$'),
    public_key text NOT NULL CHECK (public_key ~ '^[0-9a-f]{64}$'),
    operation text NOT NULL CHECK (char_length(operation) BETWEEN 1 AND 128),
    applied_at timestamptz NOT NULL DEFAULT now(),
    expires_at timestamptz NOT NULL,
    CHECK (expires_at > applied_at)
);
CREATE INDEX call_auth_replays_expiry ON call_auth_replays(expires_at);

INSERT INTO call_schema_migrations(version) VALUES (1);
COMMIT;
