# Self-Hosting & Operations Guide (`relaychatd`)

> **Back to Hub**: [Documentation Hub](../README.md) · **Related**: [System Architecture](../architecture/system-architecture.md) · [Security Summary](../security/audit-summary.md)

`services/relaychatd` is RelayChat's optional, single-binary **Rust** zero-plaintext auxiliary daemon (`axum` + bundled SQLite WAL). RelayChat clients work directly against public or private Nostr relays and offline Bluetooth mesh without it; deploying `relaychatd` adds:

1. **Auxiliary Session & Sync API** (`api/relaychat-services.openapi.yaml`) — NIP-98 authentication, Ed25519 JWS Bearer access tokens, rotating refresh tokens with family-wide replay revocation, device registry, synced preferences, relay bootstrap, Team NIP-05, XSS-safe `/invite`, 1-scan provisioning QR, and redacted diagnostics.
2. **Blossom Ciphertext Store** (`BUD-01 / BUD-02 / BUD-06 / BUD-11`) — Content-addressed (`SHA-256`) streaming encrypted attachment and voice-note storage with HTTP `Range` support.
3. **Call Admission Broker** (`api/relaychat-calls.openapi.yaml`) — Self-hosted LiveKit `HS256` JoinGrant JWT issuance, optimistic locking (`If-Match`), and LiveKit Twirp `RoomService` kick/delete enforcement (`RemoveParticipant` / `DeleteRoom`).
4. **Wake-Only Push Dispatcher** (`POST /v1/push/wake`) — Zero-plaintext FCM HTTP v1 / APNs / SSRF-hardened UnifiedPush wake signals (`call` or `sync` only; no sender identity or message body).

---

## 1. Turnkey Deployment with Docker Compose (Pure-Rust `relaychatd` + Private Nostr Relay + Self-Hosted LiveKit SFU + Automatic HTTPS)

The repository ships a complete zero-external-cloud stack in `deploy/docker-compose.yml` (`relaychatd`, `livekit/livekit-server:v1.14.0`, `nostr-rs-relay`, and `caddy` automatic HTTPS):

```sh
# 1. Copy template and generate strong secrets (never commit deploy/.env)
cp deploy/.env.example deploy/.env
chmod 600 deploy/.env
# Edit deploy/.env: set RELAYCHAT_DOMAIN, RELAYCHATD_PUBLIC_URL, RELAYCHATD_RELAYS,
# RELAYCHATD_SFU_URL, RELAYCHATD_LIVEKIT_SECRET, and RELAYCHATD_MASTER_KEY_HEX (`openssl rand -hex 32`)

# 2. Launch the full self-hosted stack (relaychatd + LiveKit SFU + Nostr relay + Caddy HTTPS)
docker compose --env-file deploy/.env -f deploy/docker-compose.yml --profile selfhost up -d --build

# 3. Verify health and view the 1-scan provisioning QR code
curl -fsS http://127.0.0.1:8787/v1/healthz
docker compose -f deploy/docker-compose.yml logs relaychatd | tail -n 40
```

Firewall ports for self-hosted LiveKit WebRTC calls: `80/tcp`, `443/tcp` (HTTPS + `/relay` + `/sfu`), `7881/tcp` (WebRTC TCP fallback), `3478/udp` (built-in TURN), `30000-30100/udp` (TURN relay), and `50000-50100/udp` (WebRTC media).

---

## 2. Standalone Binary Deployment (SQLite WAL)

```sh
cargo build --manifest-path services/relaychatd/Cargo.toml --locked --release --bin relaychatd

RELAYCHATD_PUBLIC_URL="https://api.relaychat.example" \
RELAYCHATD_SFU_URL="wss://api.relaychat.example/sfu" \
RELAYCHATD_LIVEKIT_API_URL="http://127.0.0.1:7880" \
RELAYCHATD_MASTER_KEY_HEX="$(openssl rand -hex 32)" \
RELAYCHATD_LIVEKIT_SECRET="$(openssl rand -hex 32)" \
./services/relaychatd/target/release/relaychatd \
  --listen 127.0.0.1:8787 \
  --db /var/lib/relaychatd/relaychatd.sqlite3 \
  --blob-dir /var/lib/relaychatd/blobs
```

---

## 3. Configuration Reference (CLI Flags & Environment Variables)

All flags in `services/relaychatd/src/main.rs` support environment-variable defaults:

| CLI Flag | Environment Variable | Default | Description |
| :--- | :--- | :--- | :--- |
| `--listen` | `RELAYCHATD_LISTEN` | `127.0.0.1:8787` | HTTP bind address |
| `--db` | `RELAYCHATD_DB` | `./relaychatd.sqlite3` | SQLite WAL file path |
| `--blob-dir` | `RELAYCHATD_BLOBS` | `./blobs` | Directory for Blossom ciphertext objects |
| `--public-url` | `RELAYCHATD_PUBLIC_URL` | `""` | Canonical public base URL for NIP-98 `u` tag checks |
| `--sfu-url` | `RELAYCHATD_SFU_URL` | `wss://sfu.relaychat.example` | Self-hosted LiveKit SFU WebSocket URL returned to call clients |
| `--livekit-api-url` | `RELAYCHATD_LIVEKIT_API_URL` | `""` | LiveKit Twirp `RoomService` HTTP URL for active kick/end enforcement |
| `--livekit-key` | `RELAYCHATD_LIVEKIT_KEY` | `relaychat-livekit` | LiveKit API key ID |
| `--livekit-secret` | `RELAYCHATD_LIVEKIT_SECRET` | *(random CSPRNG if empty)* | LiveKit HMAC secret for `HS256` JoinGrants |
| `--fcm-endpoint` | `RELAYCHATD_FCM_ENDPOINT` | `""` | Optional FCM HTTP v1 endpoint for Android wake push |
| `--fcm-token` | `RELAYCHATD_FCM_TOKEN` | `""` | Optional FCM bearer token |
| `--apns-endpoint` | `RELAYCHATD_APNS_ENDPOINT` | `""` | Optional APNs HTTP/2 base URL for iOS wake push |
| `--apns-token` | `RELAYCHATD_APNS_TOKEN` | `""` | Optional APNs provider JWT bearer token |
| `--apns-topic` | `RELAYCHATD_APNS_TOPIC` | `""` | Optional APNs bundle topic (`io.relaychat.app`) |
| `--master-key` | `RELAYCHATD_MASTER_KEY_HEX` | *(ephemeral CSPRNG if empty)* | 64-hex-char (32-byte) AES-256-GCM key for encrypting stored push tokens at rest |
| `--relays` | `RELAYCHATD_RELAYS` | `wss://relay.damus.io,wss://nos.lol` | Comma-separated bootstrap Nostr relays |
| `--rate-limit-rps` | `RELAYCHATD_RATE_LIMIT_RPS` | `200` | Per-IP token-bucket requests/sec (`<0` disables) |
| `--rate-limit-burst` | `RELAYCHATD_RATE_LIMIT_BURST` | `400` | Per-IP token-bucket burst (`<0` disables) |
| `--trust-proxy` | `RELAYCHATD_TRUST_PROXY` | `false` | Trust rightmost `X-Forwarded-For` / `X-Forwarded-Proto` from reverse proxy |
| `--blossom-require-list-auth` | `RELAYCHATD_BLOSSOM_REQUIRE_LIST_AUTH` | `false` | Require BUD-11 `t=list` auth on `GET /list/{pubkey}` |
| `--nip05-directory` | `RELAYCHATD_NIP05_DIRECTORY` | `""` | Team NIP-05 `name=pubkey,...` directory served at `/.well-known/nostr.json` |
| `--android-cert-sha256` | `RELAYCHATD_ANDROID_CERT_SHA256` | `""` | Android App Links SHA-256 cert fingerprint |
| `--apple-app-id` | `RELAYCHATD_APPLE_APP_ID` | `""` | Apple Universal Links TeamID.BundleID |

---

## 4. Runtime Lifecycle & Maintenance

- **Health Check**: `GET /v1/healthz` returns `200 OK` when the daemon is serving.
- **Automatic Expiry Sweeper**: Runs once on startup and every **5 minutes** thereafter (`PruneExpired`), cleaning expired auth challenges, NIP-98/call replay markers, idempotency entries, expired sessions/families, diagnostics, push subscriptions, and expired call sessions.
- **Graceful Shutdown**: Handles `SIGINT` / `SIGTERM` with a 10-second HTTP drain timeout (`stop_grace_period: 15s` in Docker Compose).
- **HTTP Hardening**: Built-in `MaxHeaderBytes: 64 KiB`, `ReadHeaderTimeout: 10s`, `ReadTimeout: 60s`, `WriteTimeout: 60s`, and `IdleTimeout: 120s`.

---

## 5. Production Hardening Checklist

- [ ] Set a persistent, ≥32-byte random `RELAYCHATD_MASTER_KEY` (otherwise stored push tokens cannot be decrypted after a restart).
- [ ] Replace placeholder `POSTGRES_PASSWORD` and `RELAYCHATD_LIVEKIT_SECRET` defaults in `deploy/.env`.
- [ ] Terminate TLS 1.3 at a reverse proxy and set `RELAYCHATD_PUBLIC_URL` to the exact HTTPS URL and `RELAYCHATD_TRUST_PROXY=true`.
- [ ] Enable `RELAYCHATD_BLOSSOM_REQUIRE_LIST_AUTH=true` if you want per-pubkey blob listings authenticated.
- [ ] Restrict `RELAYCHATD_BIND_IP=127.0.0.1` so `relaychatd` is only reachable via the reverse proxy.
- [ ] Back up the PostgreSQL database (`pg_dump`) and Blossom blob volume (`relaychat_blobs`) on a regular schedule.
