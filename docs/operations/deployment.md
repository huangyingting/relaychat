# Self-Hosting & Operations Guide (`relaychatd`)

> **Back to Hub**: [Documentation Hub](../README.md) · **Related**: [Observability & Crash Diagnostics](observability.md) · [System Architecture](../architecture/system-architecture.md) · [Security Summary](../security/audit-summary.md)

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
| `--master-key` | `RELAYCHATD_MASTER_KEY_HEX` | *(auto-persisted 0600 `.master_key` in `blob_dir` if empty)* | 64-hex-char (32-byte) AES-256-GCM key for encrypting stored push tokens & idempotency cache at rest |
| `--relays` | `RELAYCHATD_RELAYS` | `wss://relay.damus.io,wss://nos.lol` | Comma-separated bootstrap Nostr relays |
| `--rate-limit-rps` | `RELAYCHATD_RATE_LIMIT_RPS` | `200` | Per-IP token-bucket requests/sec (`<0` disables) |
| `--rate-limit-burst` | `RELAYCHATD_RATE_LIMIT_BURST` | `400` | Per-IP token-bucket burst (`<0` disables) |
| `--trust-proxy` | `RELAYCHATD_TRUST_PROXY` | `false` (`true` in Docker image) | Trust rightmost `X-Forwarded-For` / `X-Forwarded-Proto` only from private/loopback proxy peers |
| `--blossom-require-list-auth` | `RELAYCHATD_BLOSSOM_REQUIRE_LIST_AUTH` | `false` | Require BUD-11 `t=list` auth on `GET /list/{pubkey}` |
| `--nip05-directory` | `RELAYCHATD_NIP05_DIRECTORY` | `""` | Team NIP-05 `name=pubkey,...` directory served at `/.well-known/nostr.json` |
| `--android-cert-sha256` | `RELAYCHATD_ANDROID_CERT_SHA256` | `""` | Android App Links SHA-256 cert fingerprint |
| `--apple-app-id` | `RELAYCHATD_APPLE_APP_ID` | `""` | Apple Universal Links TeamID.BundleID |
| `--metrics-token` | `RELAYCHATD_METRICS_TOKEN` | `""` | Optional Bearer token guarding remote `GET /metrics` and `GET /v1/diagnostics/summary` access |

---

## 4. Runtime Lifecycle & Maintenance

- **Health Check**: `GET /v1/healthz` and `GET /health` return `200 OK` when the daemon is serving.
- **Automatic Expiry Sweeper**: Runs once on startup and every **5 minutes** thereafter (`prune_expired`), cleaning expired auth challenges, NIP-98/call replay markers, idempotency entries, expired sessions/families, diagnostics, push subscriptions, expired call sessions (including LiveKit `DeleteRoom`), and stale `.upload-*` temp files.
- **Graceful Shutdown**: Handles `SIGINT` / `SIGTERM` gracefully (`stop_grace_period: 15s` in Docker Compose).
- **HTTP Hardening**: Strict body size limits (`64 KiB` JSON, `16 KiB` diagnostics, `64 MiB` Blossom ciphertext), per-IP token-bucket rate limiting, CSP / `nosniff` / `DENY` / HSTS security headers, and `0600` file permissions on SQLite WAL, `.master_key`, and Blossom blobs.

---

## 5. Production Hardening Checklist

- [ ] Set a persistent 64-hex-char (32-byte) random `RELAYCHATD_MASTER_KEY_HEX` (`openssl rand -hex 32`) in `deploy/.env` (or back up `<blob-dir>/.master_key` alongside the SQLite database).
- [ ] Replace the mandatory `RELAYCHATD_LIVEKIT_SECRET` placeholder in `deploy/.env` (`openssl rand -hex 32`, at least 16 characters).
- [ ] Terminate TLS 1.3 at a reverse proxy (such as the included Caddy container) and set `RELAYCHATD_PUBLIC_URL` to the exact HTTPS URL and `RELAYCHATD_TRUST_PROXY=true`.
- [ ] Enable `RELAYCHATD_BLOSSOM_REQUIRE_LIST_AUTH=true` if you want per-pubkey blob listings authenticated.
- [ ] Restrict `RELAYCHATD_BIND_IP=127.0.0.1` so `relaychatd` is only reachable via the reverse proxy.
- [ ] Back up the `relaychat_data` volume (SQLite WAL database + Blossom blobs + `.master_key`) on a regular schedule.

---

## 6. WebStack Single-Host VM & GitHub Actions Deployment (`.github/workflows/deploy-vm.yml`)

For hosts managed by [WebStack](https://github.com/huangyingting/webstack) (native host Caddy with `/etc/caddy/sites/*.caddy` + `/data/apps/<app>` Docker Compose + Azure OIDC `webstack-deploy.yml@v1.0.0`):

1. **Provision the VM app slot** (loopback ports only; host Caddy terminates HTTPS on `:443`):
   ```sh
   sudo /usr/local/sbin/webstack-create-app relaychat relaychat.genisisiq.com \
     --container-port 8787 --host-port 10007
   ```
   Configure `/data/apps/relaychat/compose.yml` with a persistent `relaychat_data:/var/lib/relaychatd` volume, `/v1/healthz` healthcheck, and optional companion `nostr-rs-relay` container on `127.0.0.1:10008 -> 8080`, then route `/relay* -> 127.0.0.1:10008` and `/* -> 127.0.0.1:10007` in `/etc/caddy/sites/relaychat.caddy` (with `request_body { max_size 64MB }`).
2. **Store runtime secrets in root-only `/data/apps/relaychat/app.env`** (`chmod 600`): set `RELAYCHATD_PUBLIC_URL`, `RELAYCHATD_RELAYS`, `RELAYCHATD_SFU_URL`, `RELAYCHATD_TRUST_PROXY=true`, and CSPRNG `RELAYCHATD_LIVEKIT_SECRET` + `RELAYCHATD_MASTER_KEY_HEX` (`openssl rand -hex 32`).
3. **Enable automated GitHub Actions deploys**:
   - Point DNS `A` record `relaychat.genisisiq.com` to the VM public IP.
   - Add `huangyingting/relaychat` to the WebStack Terraform OIDC identity list and copy its `AZURE_CLIENT_ID` into the repository's GitHub `production` environment variables alongside `AZURE_TENANT_ID`, `AZURE_SUBSCRIPTION_ID`, `AZURE_RESOURCE_GROUP`, and `AZURE_VM_NAME`.
   - Set repository variable `VM_DEPLOY_ENABLED=true` (and optional `VM_APP_NAME=relaychat`, `VM_APP_DOMAIN=relaychat.genisisiq.com`).
   - Merging `dev -> main` runs `ci.yml` and automatically triggers `release.yml`, which calls `deploy-vm.yml` in parallel with client builds (or run `deploy-vm.yml` standalone via `workflow_dispatch` for 2-minute server hotfixes): builds `deploy/Dockerfile.relaychatd`, pushes `ghcr.io/<owner>/relaychat:<commit_sha>`, scans with **Trivy** (`CRITICAL`, fixable CVEs), invokes `webstack-deploy`, and runs **`verify-live`** (`/v1/healthz`, `x-request-id`, `/v1/capabilities`, and `403` access checks on `/v1/diagnostics/summary` & `/metrics`).
   - **Instant Rollback**: To re-deploy a previously verified GHCR image without rebuilding, run:
     ```sh
     gh workflow run deploy-vm.yml --ref main -f rollback_image=ghcr.io/huangyingting/relaychat:<previous_commit_sha>
     ```
   - For Prometheus scraping, Uptime Kuma (`--profile observability`), and opt-in self-hosted GlitchTip crash reporting, see [Observability & Crash Diagnostics](observability.md).

