# RelayChat Self-Hosted Observability & Crash Diagnostics

> **Back to Hub**: [Documentation Hub](../README.md) · **Related**: [Deployment & Operations](deployment.md) · [Security Summary](../security/audit-summary.md)

RelayChat follows a **zero-tracking, data-sovereign observability model**: no third-party analytics SDKs (no Firebase, GA4, Mixpanel, or device fingerprinting) ever ship in the app.

## 1. Client Crash Capture & Sanitized Ring-Buffer
- **Global Error Hooks**: `runRelayChatApp()` captures uncaught Flutter framework errors (`FlutterError.onError`), platform/async errors (`PlatformDispatcher.instance.onError`), zoned errors (`runZonedGuarded`), and Rust FFI panics (`std::panic::set_hook`).
- **Strict PII Scrubbing**: Every local log entry passes through `RelayChatDiagnosticsLog.sanitize(...)` which redacts `nsec1*`, `npub1*`, 64-character hex keys/hashes, `Bearer` tokens, email addresses, and user file paths before writing to the capped 512-entry local ring buffer.
- **Opt-In Crash Submission**: Nothing is ever uploaded automatically. After an uncaught crash, the next launch prompts the user to inspect or submit a sanitized summary to their configured `relaychatd /v1/diagnostics` endpoint (or an optional user-configured self-hosted **GlitchTip / Sentry** DSN).

## 2. Server Metrics (`GET /metrics`) & Structured JSON Logs
`relaychatd` emits zero-PII structured JSON request logs (`ts`, `level`, `req_id`, `method`, `route`, `status`, `duration_ms`) with a matching `x-request-id` response header and serves Prometheus metrics at `GET /metrics`:
- Access is restricted to **loopback peers** (without `X-Forwarded-For`) or requests carrying `Authorization: Bearer <RELAYCHATD_METRICS_TOKEN>`.
- Exposed metrics:
  - `relaychatd_uptime_seconds`
  - `relaychatd_http_requests_total`, `relaychatd_http_requests_{2xx,4xx,5xx}_total`
  - `relaychatd_rate_limited_total`
  - `relaychatd_active_calls`
  - `relaychatd_blossom_blobs_total`, `relaychatd_blossom_bytes_total`
  - `relaychatd_diagnostics_stored_total`

### Prometheus Scrape Config Example
```yaml
scrape_configs:
  - job_name: relaychatd
    scheme: https
    authorization:
      credentials: "<RELAYCHATD_METRICS_TOKEN>"
    static_configs:
      - targets: ["relaychat.example.org"]
```

## 3. Recommended Self-Hosted Crash Aggregation (GlitchTip) & Observability Stack
For team crash aggregation with Android NDK / ANR / OOM native crash capture, stack-trace grouping, and release crash-rate alerts:
1. Start the optional self-hosted observability stack alongside `relaychatd`:
   ```bash
   docker compose --profile selfhost --profile observability up -d
   ```
   This starts **Prometheus** (`127.0.0.1:9090`, scraping `relaychatd:8787/metrics` via `deploy/prometheus.yml`) and **Uptime Kuma** (`127.0.0.1:3001`, monitoring `/v1/healthz`).
2. Query aggregated zero-PII client diagnostics & crash fingerprints from `relaychatd`:
   ```bash
   curl -H "Authorization: Bearer $RELAYCHATD_METRICS_TOKEN" \
     https://relaychat.example.org/v1/diagnostics/summary
   ```
3. Optionally deploy **GlitchTip** (open-source, Sentry-protocol-compatible, `<200 MB` RAM) on your own VM and configure its HTTPS DSN in **Me → Network & Relays → Diagnostics** (`Enable Native Crash Reporting` is strictly **off by default**; when opted in, `sentry_flutter` enforces `sendDefaultPii = false` and scrubs every event through `RelayChatDiagnosticsLog.sanitize`).
