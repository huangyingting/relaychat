PRAGMA foreign_keys = ON;

CREATE TABLE schema_migrations (
    version INTEGER PRIMARY KEY CHECK (version > 0),
    applied_at_ms INTEGER NOT NULL CHECK (applied_at_ms >= 0)
);

CREATE TABLE accounts (
    account_id TEXT PRIMARY KEY,
    kind TEXT NOT NULL CHECK (kind IN ('nostr', 'local')),
    nostr_public_key TEXT CHECK (nostr_public_key IS NULL OR
        (length(nostr_public_key) = 64 AND nostr_public_key NOT GLOB '*[^0-9a-f]*')),
    display_name_cipher BLOB,
    key_ref TEXT NOT NULL,
    session_generation INTEGER NOT NULL DEFAULT 1 CHECK (session_generation > 0),
    created_at_ms INTEGER NOT NULL CHECK (created_at_ms >= 0),
    CHECK (kind <> 'nostr' OR nostr_public_key IS NOT NULL)
);

CREATE UNIQUE INDEX accounts_network_identity
    ON accounts(nostr_public_key)
    WHERE nostr_public_key IS NOT NULL;

CREATE TABLE devices (
    account_id TEXT NOT NULL REFERENCES accounts(account_id) ON DELETE CASCADE,
    device_id TEXT NOT NULL,
    mdk_device_ref TEXT,
    public_key BLOB,
    key_ref TEXT NOT NULL,
    verified INTEGER NOT NULL DEFAULT 0 CHECK (verified IN (0, 1)),
    revoked_at_ms INTEGER,
    PRIMARY KEY (account_id, device_id)
);

CREATE TABLE conversations (
    account_id TEXT NOT NULL REFERENCES accounts(account_id) ON DELETE CASCADE,
    conversation_id TEXT NOT NULL,
    plane TEXT NOT NULL CHECK (plane IN ('nostr', 'marmot', 'relaymesh', 'bitchat')),
    external_id TEXT NOT NULL,
    crypto_suite TEXT NOT NULL CHECK (crypto_suite IN
        ('nip17', 'marmot', 'noise', 'bitchat', 'public', 'legacy_nip04')),
    kind TEXT NOT NULL CHECK (kind IN ('direct', 'group', 'channel')),
    privacy TEXT NOT NULL CHECK (privacy IN ('private', 'public')),
    encryption_enabled INTEGER NOT NULL CHECK (encryption_enabled IN (0, 1)),
    title_cipher BLOB,
    archived INTEGER NOT NULL DEFAULT 0 CHECK (archived IN (0, 1)),
    last_activity_ms INTEGER NOT NULL DEFAULT 0 CHECK (last_activity_ms >= 0),
    PRIMARY KEY (account_id, conversation_id),
    UNIQUE (account_id, plane, conversation_id),
    UNIQUE (account_id, plane, external_id),
    CHECK (privacy <> 'private' OR
           (encryption_enabled = 1 AND crypto_suite <> 'public')),
    CHECK ((plane = 'nostr' AND crypto_suite IN ('nip17', 'public', 'legacy_nip04')) OR
           (plane = 'marmot' AND crypto_suite = 'marmot') OR
           (plane = 'relaymesh' AND crypto_suite IN ('noise', 'public')) OR
           (plane = 'bitchat' AND crypto_suite IN ('bitchat', 'public')))
);

CREATE INDEX conversations_inbox
    ON conversations(account_id, archived, last_activity_ms DESC, conversation_id);

CREATE TABLE peers (
    account_id TEXT NOT NULL REFERENCES accounts(account_id) ON DELETE CASCADE,
    peer_id TEXT NOT NULL,
    plane TEXT NOT NULL CHECK (plane IN ('nostr', 'marmot', 'relaymesh', 'bitchat')),
    external_id TEXT NOT NULL,
    fingerprint TEXT,
    name_cipher BLOB,
    trust TEXT NOT NULL DEFAULT 'unknown'
        CHECK (trust IN ('unknown', 'pinned', 'verified', 'changed', 'blocked')),
    last_seen_ms INTEGER,
    PRIMARY KEY (account_id, peer_id),
    UNIQUE (account_id, plane, peer_id),
    UNIQUE (account_id, plane, external_id)
);

CREATE TABLE participants (
    account_id TEXT NOT NULL,
    plane TEXT NOT NULL,
    conversation_id TEXT NOT NULL,
    peer_id TEXT NOT NULL,
    membership TEXT NOT NULL CHECK (membership IN ('invite', 'join', 'leave', 'ban')),
    role TEXT NOT NULL CHECK (role IN ('member', 'moderator', 'owner')),
    version_external_id TEXT,
    PRIMARY KEY (account_id, conversation_id, peer_id),
    FOREIGN KEY (account_id, plane, conversation_id)
        REFERENCES conversations(account_id, plane, conversation_id) ON DELETE CASCADE,
    FOREIGN KEY (account_id, plane, peer_id)
        REFERENCES peers(account_id, plane, peer_id) ON DELETE CASCADE
);

CREATE TABLE messages (
    account_id TEXT NOT NULL,
    message_id TEXT NOT NULL,
    plane TEXT NOT NULL,
    conversation_id TEXT NOT NULL,
    provider_event_id TEXT,
    client_id TEXT,
    sender_external_id TEXT NOT NULL,
    kind TEXT NOT NULL CHECK (kind IN
        ('text', 'image', 'file', 'audio', 'video', 'reaction', 'notice', 'unknown')),
    body_cipher BLOB,
    content_state TEXT NOT NULL CHECK (content_state IN
        ('available', 'undecryptable', 'redacted')),
    relation_target_external_id TEXT,
    created_at_ms INTEGER NOT NULL CHECK (created_at_ms >= 0),
    received_at_ms INTEGER NOT NULL CHECK (received_at_ms >= 0),
    expires_at_ms INTEGER,
    delivery_state TEXT NOT NULL CHECK (delivery_state IN
        ('queued', 'sending', 'accepted', 'carried', 'delivered', 'read',
         'uncertain', 'failed', 'expired')),
    PRIMARY KEY (account_id, message_id),
    UNIQUE (account_id, plane, message_id),
    UNIQUE (account_id, plane, conversation_id, provider_event_id),
    FOREIGN KEY (account_id, plane, conversation_id)
        REFERENCES conversations(account_id, plane, conversation_id) ON DELETE CASCADE,
    CHECK (content_state <> 'available' OR
           (body_cipher IS NOT NULL AND length(body_cipher) >= 16)),
    CHECK (expires_at_ms IS NULL OR expires_at_ms > created_at_ms)
);

CREATE UNIQUE INDEX messages_client_dedup
    ON messages(account_id, plane, conversation_id, sender_external_id, client_id)
    WHERE client_id IS NOT NULL;
CREATE INDEX messages_timeline
    ON messages(account_id, conversation_id, created_at_ms, message_id);
CREATE INDEX messages_expiry
    ON messages(account_id, expires_at_ms)
    WHERE expires_at_ms IS NOT NULL;

CREATE TABLE attachments (
    account_id TEXT NOT NULL,
    attachment_id TEXT NOT NULL,
    message_id TEXT NOT NULL,
    descriptor_cipher BLOB NOT NULL,
    cache_path_cipher BLOB,
    key_ref TEXT,
    ciphertext_sha256 TEXT,
    bytes INTEGER NOT NULL CHECK (bytes >= 0),
    state TEXT NOT NULL CHECK (state IN
        ('pending', 'uploading', 'available', 'downloading', 'failed', 'deleted')),
    PRIMARY KEY (account_id, attachment_id),
    FOREIGN KEY (account_id, message_id)
        REFERENCES messages(account_id, message_id) ON DELETE CASCADE,
    CHECK (ciphertext_sha256 IS NULL OR
           (length(ciphertext_sha256) = 64 AND
            ciphertext_sha256 NOT GLOB '*[^0-9a-f]*'))
);

CREATE TABLE receipts (
    account_id TEXT NOT NULL,
    plane TEXT NOT NULL,
    message_id TEXT NOT NULL,
    peer_external_id TEXT NOT NULL,
    kind TEXT NOT NULL CHECK (kind IN ('delivered', 'read')),
    proof_level TEXT NOT NULL CHECK (proof_level IN ('noise', 'nip59_seal', 'mls')),
    received_at_ms INTEGER NOT NULL CHECK (received_at_ms >= 0),
    PRIMARY KEY (account_id, message_id, peer_external_id, kind),
    FOREIGN KEY (account_id, plane, message_id)
        REFERENCES messages(account_id, plane, message_id) ON DELETE CASCADE,
    CHECK ((plane = 'nostr' AND proof_level = 'nip59_seal') OR
           (plane = 'marmot' AND proof_level = 'mls') OR
           (plane IN ('relaymesh', 'bitchat') AND proof_level = 'noise'))
);

CREATE TABLE outbox (
    account_id TEXT NOT NULL,
    operation_id TEXT NOT NULL,
    plane TEXT NOT NULL CHECK (plane IN ('nostr', 'marmot', 'relaymesh', 'bitchat')),
    conversation_id TEXT NOT NULL,
    client_id TEXT NOT NULL,
    provider_operation_id TEXT,
    payload_cipher BLOB NOT NULL,
    owner TEXT NOT NULL CHECK (owner IN ('nostr', 'mdk', 'mesh')),
    state TEXT NOT NULL CHECK (state IN
        ('queued', 'sending', 'accepted', 'carried', 'delivered', 'read',
         'uncertain', 'failed', 'expired')),
    created_at_ms INTEGER NOT NULL CHECK (created_at_ms >= 0),
    expires_at_ms INTEGER,
    attempts INTEGER NOT NULL DEFAULT 0 CHECK (attempts BETWEEN 0 AND 8),
    next_attempt_at_ms INTEGER,
    PRIMARY KEY (account_id, operation_id),
    UNIQUE (account_id, plane, conversation_id, client_id),
    FOREIGN KEY (account_id, plane, conversation_id)
        REFERENCES conversations(account_id, plane, conversation_id) ON DELETE CASCADE,
    CHECK ((plane = 'nostr' AND owner = 'nostr') OR
           (plane = 'marmot' AND owner = 'mdk') OR
           (plane IN ('relaymesh', 'bitchat') AND owner = 'mesh')),
    CHECK (expires_at_ms IS NULL OR expires_at_ms > created_at_ms)
);

CREATE INDEX outbox_work
    ON outbox(account_id, owner, state, next_attempt_at_ms);

CREATE TABLE transport_attempts (
    account_id TEXT NOT NULL,
    attempt_id TEXT NOT NULL,
    operation_id TEXT NOT NULL,
    started_at_ms INTEGER NOT NULL CHECK (started_at_ms >= 0),
    completed_at_ms INTEGER,
    outcome TEXT NOT NULL CHECK (outcome IN
        ('pending', 'accepted', 'rejected', 'uncertain', 'carried')),
    error_code TEXT,
    PRIMARY KEY (account_id, attempt_id),
    FOREIGN KEY (account_id, operation_id)
        REFERENCES outbox(account_id, operation_id) ON DELETE CASCADE,
    CHECK (completed_at_ms IS NULL OR completed_at_ms >= started_at_ms)
);

CREATE TABLE identity_bindings (
    account_id TEXT NOT NULL,
    binding_id TEXT NOT NULL,
    peer_id TEXT NOT NULL,
    linked_plane TEXT NOT NULL CHECK (linked_plane IN ('nostr', 'marmot', 'relaymesh', 'bitchat')),
    linked_identity_cipher BLOB NOT NULL,
    proof_cipher BLOB,
    proof_kind TEXT NOT NULL CHECK (proof_kind IN
        ('self_claimed', 'qr_verified', 'nostr_key_verified')),
    consented_at_ms INTEGER,
    expires_at_ms INTEGER,
    PRIMARY KEY (account_id, binding_id),
    FOREIGN KEY (account_id, peer_id)
        REFERENCES peers(account_id, peer_id) ON DELETE CASCADE,
    CHECK (proof_kind = 'self_claimed' OR
           (proof_cipher IS NOT NULL AND consented_at_ms IS NOT NULL))
);

CREATE TABLE mesh_seen (
    account_id TEXT NOT NULL REFERENCES accounts(account_id) ON DELETE CASCADE,
    plane TEXT NOT NULL CHECK (plane IN ('relaymesh', 'bitchat')),
    sender_fingerprint TEXT NOT NULL
        CHECK (length(sender_fingerprint) = 64 AND
               sender_fingerprint NOT GLOB '*[^0-9a-f]*'),
    message_id TEXT NOT NULL,
    expires_at_ms INTEGER NOT NULL CHECK (expires_at_ms >= 0),
    PRIMARY KEY (account_id, plane, sender_fingerprint, message_id)
);
CREATE INDEX mesh_seen_expiry ON mesh_seen(expires_at_ms);

CREATE TABLE mesh_couriers (
    account_id TEXT NOT NULL REFERENCES accounts(account_id) ON DELETE CASCADE,
    envelope_id TEXT NOT NULL,
    plane TEXT NOT NULL CHECK (plane IN ('relaymesh', 'bitchat')),
    routing_tag BLOB NOT NULL,
    sealed_payload BLOB NOT NULL CHECK (length(sealed_payload) BETWEEN 16 AND 16384),
    copies_remaining INTEGER NOT NULL CHECK (copies_remaining BETWEEN 1 AND 8),
    created_at_ms INTEGER NOT NULL CHECK (created_at_ms >= 0),
    expires_at_ms INTEGER NOT NULL,
    PRIMARY KEY (account_id, envelope_id),
    CHECK (expires_at_ms > created_at_ms)
);
CREATE INDEX mesh_couriers_expiry ON mesh_couriers(expires_at_ms);

CREATE TABLE settings (
    account_id TEXT NOT NULL REFERENCES accounts(account_id) ON DELETE CASCADE,
    name TEXT NOT NULL,
    value_cipher BLOB NOT NULL,
    revision INTEGER NOT NULL CHECK (revision > 0),
    PRIMARY KEY (account_id, name)
);

INSERT INTO schema_migrations VALUES (1, 0);
