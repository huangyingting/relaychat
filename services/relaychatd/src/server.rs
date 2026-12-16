use std::collections::{HashMap, HashSet};
use std::net::{IpAddr, SocketAddr};
use std::path::PathBuf;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use axum::Router;
use axum::body::Body;
use axum::extract::{ConnectInfo, Path, Query, State};
use axum::http::header::{self, HeaderName, HeaderValue};
use axum::http::{HeaderMap, Method, Request, StatusCode};
use axum::middleware::{self, Next};
use axum::response::{IntoResponse, Response};
use axum::routing::{get, head, post, put};
use base64::Engine;
use base64::engine::general_purpose::URL_SAFE_NO_PAD as B64_URL_NP;
use hmac::{Hmac, Mac};
use rand::RngCore;
use rusqlite::{OptionalExtension, params};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use sha2::Sha256;
use tokio::io::{AsyncReadExt, AsyncSeekExt, AsyncWriteExt};
use tokio_util::io::ReaderStream;
use url::Url;
use uuid::Uuid;
use zeroize::Zeroizing;

use crate::auth::{
    VerifiedNostrAuth, constant_time_eq, decode_ed25519_pubkey, format_rfc3339_utc,
    has_control_chars, is_hex64, mint_livekit_admin_jwt, mint_livekit_jwt, now_unix_secs, open_gcm,
    parse_rfc3339_utc, random_token_b64url, seal_gcm, sha256_bytes, sha256_hex, tls_client_config,
    verify_bud11, verify_device_proof_jws, verify_nip98,
};
use crate::db::Store;

pub const MAX_JSON_BODY_BYTES: usize = 64 * 1024;
pub const MAX_DIAGNOSTICS_BYTES: usize = 16 * 1024;
pub const MAX_BLOSSOM_BLOB_BYTES: usize = 64 * 1024 * 1024;
const UPLOAD_CHUNK: usize = 512 * 1024;
const PARTIAL_TTL: Duration = Duration::from_secs(24 * 3600);
pub const ACCESS_TOKEN_TTL_SECS: i64 = 900;
pub const REFRESH_TOKEN_TTL_SECS: i64 = 7 * 24 * 3600;
pub const CHALLENGE_TTL_SECS: i64 = 5 * 60;
const MAX_ACTIVE_CHALLENGES: i64 = 32;
const MAX_DEVICES_PER_USER: i64 = 32;
const MAX_FAMILIES_PER_DEVICE: usize = 16;
const MAX_ACTIVE_CALLS_PER_OWNER: i64 = 16;
const MAX_IP_BUCKETS: usize = 8192;

#[derive(Clone)]
pub struct Config {
    pub public_base_url: String,
    pub sfu_url: String,
    pub livekit_api_url: String,
    pub livekit_api_key: String,
    pub livekit_secret: String,
    pub fcm_endpoint: String,
    pub fcm_bearer_token: String,
    pub apns_endpoint: String,
    pub apns_auth_token: String,
    pub apns_topic: String,
    pub at_rest_master_key: [u8; 32],
    pub blob_dir: PathBuf,
    pub bootstrap_relays: Vec<String>,
    pub rate_limit_rps: f64,
    pub rate_limit_burst: i64,
    pub trust_forwarded_headers: bool,
    pub require_auth_for_blossom_list: bool,
    pub nip05_directory: HashMap<String, String>,
    pub android_package_cert_sha256: String,
    pub apple_app_id: String,
    /// Optional Bearer token granting access to `GET /metrics` from non-loopback
    /// Prometheus scrapers (loopback peers are always allowed).
    pub metrics_bearer_token: String,
    pub now_fn: Option<Arc<dyn Fn() -> i64 + Send + Sync>>,
    /// Test-only escape hatch allowing `http://127.0.0.1` UnifiedPush mock targets.
    /// Production deployments MUST keep this `false`.
    pub allow_insecure_unifiedpush_for_tests: bool,
}

impl Default for Config {
    fn default() -> Self {
        Self {
            public_base_url: String::new(),
            sfu_url: "wss://sfu.relaychat.example".to_owned(),
            livekit_api_url: String::new(),
            livekit_api_key: String::new(),
            livekit_secret: String::new(),
            fcm_endpoint: String::new(),
            fcm_bearer_token: String::new(),
            apns_endpoint: String::new(),
            apns_auth_token: String::new(),
            apns_topic: String::new(),
            at_rest_master_key: [0u8; 32],
            blob_dir: PathBuf::new(),
            bootstrap_relays: vec![
                "wss://relay.damus.io".to_owned(),
                "wss://nos.lol".to_owned(),
            ],
            rate_limit_rps: 200.0,
            rate_limit_burst: 400,
            trust_forwarded_headers: false,
            require_auth_for_blossom_list: false,
            nip05_directory: HashMap::new(),
            android_package_cert_sha256: String::new(),
            apple_app_id: String::new(),
            metrics_bearer_token: String::new(),
            now_fn: None,
            allow_insecure_unifiedpush_for_tests: false,
        }
    }
}

struct IpBucket {
    tokens: f64,
    last_seen_secs: f64,
}

#[derive(Default)]
struct MetricsCounters {
    http_requests_total: AtomicU64,
    http_2xx_total: AtomicU64,
    http_4xx_total: AtomicU64,
    http_5xx_total: AtomicU64,
    rate_limited_total: AtomicU64,
}

pub struct Server {
    store: Store,
    cfg: Config,
    http_client: reqwest::Client,
    rl_buckets: Mutex<HashMap<String, IpBucket>>,
    blob_mu: Mutex<()>,
    partial_mu: Mutex<()>,
    started_at: Instant,
    metrics: MetricsCounters,
}

/// Issue #41: Only honor `X-Forwarded-For` / `X-Forwarded-Proto` when the
/// underlying TCP peer is a loopback or private/link-local reverse proxy.
fn is_trusted_proxy_peer(ip: IpAddr) -> bool {
    match ip {
        IpAddr::V4(v4) => v4.is_loopback() || v4.is_private() || v4.is_link_local(),
        IpAddr::V6(v6) => {
            let segs = v6.segments();
            v6.is_loopback() || (segs[0] & 0xfe00) == 0xfc00 || (segs[0] & 0xffc0) == 0xfe80
        }
    }
}

fn validate_outbound_url(raw: &str, allow_ws: bool) -> Result<(), String> {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return Ok(());
    }
    if trimmed.len() > 512 || has_control_chars(trimmed) {
        return Err("invalid configured endpoint URL".to_owned());
    }
    let u = Url::parse(trimmed).map_err(|_| "invalid configured endpoint URL".to_owned())?;
    if u.host_str().unwrap_or("").is_empty()
        || !u.username().is_empty()
        || u.password().is_some()
        || u.fragment().is_some()
    {
        return Err("invalid configured endpoint URL".to_owned());
    }
    match u.scheme().to_ascii_lowercase().as_str() {
        "http" | "https" => Ok(()),
        "ws" | "wss" if allow_ws => Ok(()),
        _ => Err("unsupported configured endpoint URL scheme".to_owned()),
    }
}

fn validate_relay_url(raw: &str) -> Result<(), String> {
    let trimmed = raw.trim();
    if trimmed.is_empty() || trimmed.len() > 512 || has_control_chars(trimmed) {
        return Err("invalid bootstrap relay URL".to_owned());
    }
    let u = Url::parse(trimmed).map_err(|_| "invalid bootstrap relay URL".to_owned())?;
    if u.host_str().unwrap_or("").is_empty()
        || !u.username().is_empty()
        || u.password().is_some()
        || u.fragment().is_some()
    {
        return Err("invalid bootstrap relay URL".to_owned());
    }
    match u.scheme().to_ascii_lowercase().as_str() {
        "ws" | "wss" => Ok(()),
        _ => Err("bootstrap relay URL must use ws or wss scheme".to_owned()),
    }
}

fn is_base64url_token(s: &str, min_len: usize, max_len: usize) -> bool {
    s.len() >= min_len
        && s.len() <= max_len
        && s.bytes()
            .all(|b| b.is_ascii_alphanumeric() || b == b'-' || b == b'_')
}

fn is_forbidden_ssrf_ip(ip: IpAddr) -> bool {
    match ip {
        IpAddr::V4(v4) => {
            let [a, b, c, _] = v4.octets();
            v4.is_loopback()
                || v4.is_private()
                || v4.is_link_local()
                || v4.is_broadcast()
                || v4.is_documentation()
                || v4.is_unspecified()
                || v4.is_multicast()
                || (a == 100 && (64..=127).contains(&b)) // RFC 6598 CGNAT
                || (a == 192 && b == 0 && c == 0) // RFC 6890 IETF protocol assignments
                || (a == 198 && (b == 18 || b == 19)) // RFC 2544 benchmarking
                || a == 0
                || a >= 240
        }
        IpAddr::V6(v6) => {
            if let Some(mapped) = v6.to_ipv4_mapped() {
                return is_forbidden_ssrf_ip(IpAddr::V4(mapped));
            }
            let segs = v6.segments();
            // Block IPv4-compatible (::a.b.c.d), IPv4-translated (::ffff:0:a.b.c.d),
            // NAT64 (64:ff9b::/96 & 64:ff9b:1::/48), 6to4 (2002::/16), Teredo (2001::/32),
            // Discard (100::/64), Documentation (2001:db8::/32) (Round-2 #7).
            let is_v4_compat = segs[0..6] == [0, 0, 0, 0, 0, 0] && (segs[6] != 0 || segs[7] > 1);
            let is_v4_translated = segs[0..4] == [0, 0, 0, 0] && segs[4] == 0xffff && segs[5] == 0;
            let is_nat64 = segs[0] == 0x0064
                && segs[1] == 0xff9b
                && (segs[2..6] == [0, 0, 0, 0] || segs[2] == 0x0001);
            let is_6to4 = segs[0] == 0x2002;
            let is_teredo = segs[0] == 0x2001 && segs[1] == 0x0000;
            let is_discard = segs[0..4] == [0x0100, 0, 0, 0];
            let is_doc = segs[0] == 0x2001 && segs[1] == 0x0db8;
            let seg0 = segs[0];
            v6.is_loopback()
                || v6.is_unspecified()
                || v6.is_multicast()
                || is_v4_compat
                || is_v4_translated
                || is_nat64
                || is_6to4
                || is_teredo
                || is_discard
                || is_doc
                || (seg0 & 0xfe00) == 0xfc00 // ULA fc00::/7
                || (seg0 & 0xffc0) == 0xfe80 // link-local fe80::/10
                || (seg0 & 0xffc0) == 0xfec0 // deprecated site-local
        }
    }
}

fn is_valid_push_token(provider: &str, token: &str, allow_insecure_up: bool) -> bool {
    if token.len() < 16 || token.len() > 4096 || token.contains("..") || has_control_chars(token) {
        return false;
    }
    match provider {
        "apns" => token
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b == b'_' || b == b'-'),
        "fcm" => token
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'_' | b':' | b'.' | b'-')),
        "unifiedpush" => {
            let Ok(u) = Url::parse(token) else {
                return false;
            };
            if !u.username().is_empty() || u.password().is_some() || u.fragment().is_some() {
                return false;
            }
            let Some(host) = u.host_str() else {
                return false;
            };
            if host.is_empty() {
                return false;
            }
            if allow_insecure_up {
                return matches!(u.scheme(), "https" | "http");
            }
            // Enforce standard HTTPS port 443 to prevent SSRF port scanning via UnifiedPush (Round-2 #7).
            if u.scheme() != "https" || u.port().is_some_and(|p| p != 443) {
                return false;
            }
            let h_low = host.trim_end_matches('.').to_ascii_lowercase();
            if h_low == "localhost"
                || h_low.ends_with(".localhost")
                || h_low.ends_with(".local")
                || h_low.ends_with(".internal")
                || !h_low.contains('.')
            {
                return false;
            }
            let bare = h_low.trim_start_matches('[').trim_end_matches(']');
            if let Ok(ip) = bare.parse::<IpAddr>()
                && is_forbidden_ssrf_ip(ip)
            {
                return false;
            }
            true
        }
        _ => false,
    }
}

fn sanitize_request_host(raw: &str) -> String {
    let trimmed = raw.trim();
    if trimmed.is_empty()
        || trimmed.len() > 255
        || has_control_chars(trimmed)
        || trimmed.contains([' ', '\t', '/', '@', '\\', '?', '#'])
    {
        return "localhost".to_owned();
    }
    if let Some(rest) = trimmed.strip_prefix('[') {
        if let Some((ip_part, after)) = rest.split_once(']')
            && ip_part.parse::<IpAddr>().is_ok()
            && (after.is_empty()
                || after
                    .strip_prefix(':')
                    .is_some_and(|p| p.parse::<u16>().is_ok()))
        {
            return trimmed.to_owned();
        }
        return "localhost".to_owned();
    }
    if let Some((h, p)) = trimmed.split_once(':') {
        if !h.is_empty() && p.parse::<u16>().is_ok() && !h.contains(':') {
            return trimmed.to_owned();
        }
        return "localhost".to_owned();
    }
    trimmed.to_owned()
}

fn valid_consented_at(raw: &str, now_secs: i64) -> bool {
    let Some(ts) = parse_rfc3339_utc(raw) else {
        return false;
    };
    ts >= 1_577_836_800 && ts <= now_secs + 600
}

fn format_rfc3339_sec(unix_secs: i64) -> String {
    let full = format_rfc3339_utc(unix_secs);
    full.replace(".000000000Z", "Z")
}

fn html_escape(s: &str) -> String {
    let mut out = String::with_capacity(s.len());
    for c in s.chars() {
        match c {
            '&' => out.push_str("&amp;"),
            '<' => out.push_str("&lt;"),
            '>' => out.push_str("&gt;"),
            '"' => out.push_str("&quot;"),
            '\'' => out.push_str("&#39;"),
            _ => out.push(c),
        }
    }
    out
}

impl Server {
    pub fn new(store: Store, mut cfg: Config) -> Result<Arc<Self>, String> {
        if cfg.blob_dir.as_os_str().is_empty() {
            return Err("blob_dir required".to_owned());
        }
        std::fs::create_dir_all(&cfg.blob_dir).map_err(|e| e.to_string())?;
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            let _ = std::fs::set_permissions(&cfg.blob_dir, std::fs::Permissions::from_mode(0o700));
        }
        if cfg.sfu_url.trim().is_empty() {
            cfg.sfu_url = "wss://sfu.relaychat.example".to_owned();
        }
        validate_outbound_url(&cfg.public_base_url, false)?;
        validate_outbound_url(&cfg.sfu_url, true)?;
        validate_outbound_url(&cfg.livekit_api_url, false)?;
        validate_outbound_url(&cfg.fcm_endpoint, false)?;
        validate_outbound_url(&cfg.apns_endpoint, false)?;
        for (name, val) in [
            ("livekit_api_key", &cfg.livekit_api_key),
            ("livekit_secret", &cfg.livekit_secret),
            ("fcm_bearer_token", &cfg.fcm_bearer_token),
            ("apns_auth_token", &cfg.apns_auth_token),
            ("apns_topic", &cfg.apns_topic),
        ] {
            if has_control_chars(val) || val.len() > 4096 {
                return Err(format!("{name} contains invalid characters or length"));
            }
        }
        if cfg.livekit_api_key.trim().is_empty() {
            cfg.livekit_api_key = "relaychat-livekit".to_owned();
        }
        if cfg.livekit_secret.is_empty() {
            let mut rnd = [0u8; 32];
            rand::thread_rng().fill_bytes(&mut rnd);
            cfg.livekit_secret = hex::encode(rnd);
        } else if cfg.livekit_secret.len() < 16 {
            return Err("livekit_secret must be at least 16 characters".to_owned());
        }
        if cfg.at_rest_master_key == [0u8; 32] {
            // Persist a stable 0600 master key inside blob_dir so restarts never orphan stored push tokens.
            let key_path = cfg.blob_dir.join(".master_key");
            if let Ok(raw) = std::fs::read(&key_path)
                && raw.len() == 32
            {
                cfg.at_rest_master_key.copy_from_slice(&raw);
            } else {
                rand::thread_rng().fill_bytes(&mut cfg.at_rest_master_key);
                let mut opts = std::fs::OpenOptions::new();
                opts.write(true).create_new(true);
                #[cfg(unix)]
                {
                    use std::os::unix::fs::OpenOptionsExt;
                    opts.mode(0o600);
                }
                if let Ok(mut f) = opts.open(&key_path) {
                    let _ = std::io::Write::write_all(&mut f, &cfg.at_rest_master_key);
                } else if let Ok(raw) = std::fs::read(&key_path)
                    && raw.len() == 32
                {
                    cfg.at_rest_master_key.copy_from_slice(&raw);
                }
            }
        }
        if cfg.bootstrap_relays.is_empty() {
            cfg.bootstrap_relays = vec![
                "wss://relay.damus.io".to_owned(),
                "wss://nos.lol".to_owned(),
            ];
        }
        let mut clean_relays = Vec::with_capacity(cfg.bootstrap_relays.len());
        for r in &cfg.bootstrap_relays {
            validate_relay_url(r)?;
            clean_relays.push(r.trim().to_owned());
        }
        cfg.bootstrap_relays = clean_relays;
        if cfg.rate_limit_rps == 0.0 {
            cfg.rate_limit_rps = 200.0;
        }
        if cfg.rate_limit_burst == 0 {
            cfg.rate_limit_burst = 400;
        }

        let http_client = reqwest::Client::builder()
            .use_preconfigured_tls(tls_client_config())
            .redirect(reqwest::redirect::Policy::none())
            .timeout(Duration::from_secs(5))
            .build()
            .map_err(|e| e.to_string())?;

        Ok(Arc::new(Self {
            store,
            cfg,
            http_client,
            rl_buckets: Mutex::new(HashMap::new()),
            blob_mu: Mutex::new(()),
            partial_mu: Mutex::new(()),
            started_at: Instant::now(),
            metrics: MetricsCounters::default(),
        }))
    }

    pub fn now(&self) -> i64 {
        if let Some(f) = &self.cfg.now_fn {
            f()
        } else {
            now_unix_secs()
        }
    }

    pub fn provision_uri(&self, origin: &str) -> String {
        let mut u = Url::parse("relaychat://provision").expect("valid static uri");
        {
            let mut qp = u.query_pairs_mut();
            if !self.cfg.bootstrap_relays.is_empty() {
                qp.append_pair("relays", &self.cfg.bootstrap_relays.join(","));
            }
            let base = if !origin.trim().is_empty() {
                origin.trim().trim_end_matches('/')
            } else {
                self.cfg.public_base_url.trim().trim_end_matches('/')
            };
            if !base.is_empty() {
                qp.append_pair("service", base);
                qp.append_pair("blossom", base);
                qp.append_pair("call", base);
            }
        }
        u.to_string()
    }

    pub fn router(self: &Arc<Self>) -> Router {
        Router::new()
            // Public & Bootstrap
            .route("/health", get(handle_health))
            .route("/v1/healthz", get(handle_health))
            .route("/metrics", get(handle_metrics))
            .route("/v1/capabilities", get(handle_capabilities))
            .route("/v1/relays/bootstrap", get(handle_bootstrap_relays))
            .route("/v1/provision", get(handle_provision))
            .route("/.well-known/nostr.json", get(handle_nip05_directory))
            .route("/invite", get(handle_invite_landing))
            .route("/.well-known/assetlinks.json", get(handle_asset_links))
            .route(
                "/.well-known/apple-app-site-association",
                get(handle_apple_app_site_association),
            )
            // Auxiliary Services (api/relaychat-services.openapi.yaml)
            .route("/v1/sessions/challenges", post(handle_issue_challenge))
            .route("/v1/sessions", post(handle_establish_session))
            .route("/v1/sessions/refresh", post(handle_refresh_session))
            .route(
                "/v1/sessions/current",
                get(handle_current_session).delete(handle_revoke_current_session),
            )
            .route("/v1/devices", get(handle_list_devices))
            .route(
                "/v1/devices/{device_id}",
                axum::routing::patch(handle_rename_device).delete(handle_revoke_device),
            )
            .route(
                "/v1/devices/{device_id}/push",
                post(handle_register_push).delete(handle_delete_push),
            )
            .route(
                "/v1/preferences",
                get(handle_get_preferences).put(handle_put_preferences),
            )
            .route("/v1/diagnostics", post(handle_diagnostics))
            .route("/v1/diagnostics/summary", get(handle_diagnostics_summary))
            .route("/v1/push/wake", post(handle_wake_push))
            // Call Admission (api/relaychat-calls.openapi.yaml)
            .route("/v1/calls", post(handle_create_call))
            .route(
                "/v1/calls/{call_id}",
                get(handle_get_call)
                    .patch(handle_update_call)
                    .delete(handle_end_call),
            )
            .route("/v1/calls/{call_id}/join", post(handle_join_call))
            .route(
                "/v1/calls/{call_id}/participants/{participant_id}/leave",
                post(handle_leave_call),
            )
            // Blossom Ciphertext Media Server (BUD-01 / BUD-02 / BUD-06 / BUD-11)
            .route(
                "/upload",
                head(handle_blossom_preflight).put(handle_blossom_upload_root),
            )
            .route("/list/{pubkey}", get(handle_blossom_list))
            .route(
                "/{sha256}",
                put(handle_blossom_upload_sha)
                    .get(handle_blossom_get)
                    .delete(handle_blossom_delete),
            )
            .layer(middleware::from_fn_with_state(
                Arc::clone(self),
                security_and_rate_limit_middleware,
            ))
            .with_state(Arc::clone(self))
    }

    fn server_origin(&self, headers: &HeaderMap) -> String {
        if !self.cfg.public_base_url.trim().is_empty() {
            return self
                .cfg
                .public_base_url
                .trim()
                .trim_end_matches('/')
                .to_owned();
        }
        let scheme = if self.cfg.trust_forwarded_headers
            && header_str(headers, "x-forwarded-proto").eq_ignore_ascii_case("https")
        {
            "https"
        } else {
            "http"
        };
        let host = sanitize_request_host(header_str(headers, "host"));
        format!("{scheme}://{host}")
    }

    fn exact_url(&self, headers: &HeaderMap, uri: &axum::http::Uri) -> String {
        let pq = uri
            .path_and_query()
            .map(|p| p.as_str())
            .unwrap_or(uri.path());
        format!("{}{}", self.server_origin(headers), pq)
    }

    fn allow_request(&self, ip: &str) -> bool {
        if self.cfg.rate_limit_rps < 0.0 || self.cfg.rate_limit_burst < 0 {
            return true;
        }
        let now_f = self.now() as f64;
        let Ok(mut map) = self.rl_buckets.lock() else {
            return true;
        };
        if !map.contains_key(ip) && map.len() >= MAX_IP_BUCKETS {
            map.retain(|_, b| now_f - b.last_seen_secs < 600.0);
            while map.len() >= MAX_IP_BUCKETS {
                if let Some(k) = map.keys().next().cloned() {
                    map.remove(&k);
                } else {
                    break;
                }
            }
        }
        let burst = self.cfg.rate_limit_burst as f64;
        let bucket = map.entry(ip.to_owned()).or_insert(IpBucket {
            tokens: burst,
            last_seen_secs: now_f,
        });
        let elapsed = (now_f - bucket.last_seen_secs).max(0.0);
        bucket.tokens = (bucket.tokens + elapsed * self.cfg.rate_limit_rps).min(burst);
        bucket.last_seen_secs = now_f;
        if bucket.tokens < 1.0 {
            return false;
        }
        bucket.tokens -= 1.0;
        true
    }

    pub fn prune_expired(&self, now_secs: i64) -> Result<i64, String> {
        let now_str = format_rfc3339_utc(now_secs);
        let expired_active_calls: Vec<String>;
        let mut total = 0i64;
        {
            let conn = self.store.lock()?;
            let mut stmt = conn
                .prepare(
                    "SELECT call_id FROM call_sessions WHERE expires_at <= ?1 AND state <> 'ended'",
                )
                .map_err(|e| e.to_string())?;
            expired_active_calls = stmt
                .query_map(params![&now_str], |r| r.get::<_, String>(0))
                .map_err(|e| e.to_string())?
                .filter_map(Result::ok)
                .collect();
            let _ = conn.execute(
                "UPDATE service_sessions SET replaced_by = NULL WHERE replaced_by IN (SELECT session_id FROM service_sessions WHERE refresh_expires_at <= ?1)",
                params![&now_str],
            );
            for q in [
                "DELETE FROM service_auth_challenges WHERE expires_at <= ?1",
                "DELETE FROM service_auth_replays WHERE expires_at <= ?1",
                "DELETE FROM call_auth_replays WHERE expires_at <= ?1",
                "DELETE FROM service_idempotency WHERE expires_at <= ?1",
                "DELETE FROM call_idempotency WHERE expires_at <= ?1",
                "DELETE FROM service_sessions WHERE refresh_expires_at <= ?1",
                "DELETE FROM service_session_families WHERE expires_at <= ?1",
                "DELETE FROM service_diagnostics WHERE expires_at <= ?1",
                "DELETE FROM service_push_subscriptions WHERE expires_at <= ?1",
                "DELETE FROM call_sessions WHERE expires_at <= ?1",
            ] {
                let n = conn
                    .execute(q, params![&now_str])
                    .map_err(|e| e.to_string())?;
                total += n as i64;
            }
        }
        if !expired_active_calls.is_empty() && !self.cfg.livekit_api_url.trim().is_empty() {
            let client = self.http_client.clone();
            let base = self
                .cfg
                .livekit_api_url
                .trim()
                .trim_end_matches('/')
                .to_owned();
            let api_key = self.cfg.livekit_api_key.clone();
            let api_secret = self.cfg.livekit_secret.clone();
            let now = self.now();
            if let Ok(handle) = tokio::runtime::Handle::try_current() {
                for cid in expired_active_calls {
                    let c = client.clone();
                    let b = base.clone();
                    let k = api_key.clone();
                    let sec = api_secret.clone();
                    handle.spawn(async move {
                        invoke_livekit_room_service_raw(
                            &c,
                            &b,
                            &k,
                            &sec,
                            &cid,
                            "DeleteRoom",
                            json!({"room": cid}),
                            now,
                        )
                        .await;
                    });
                }
            }
        }
        if let Ok(entries) = std::fs::read_dir(&self.cfg.blob_dir) {
            let stale_cutoff = std::time::SystemTime::now()
                .checked_sub(Duration::from_secs(15 * 60))
                .unwrap_or(std::time::UNIX_EPOCH);
            for ent in entries.flatten() {
                if let Some(name) = ent.file_name().to_str()
                    && name.starts_with(".upload-")
                    && let Ok(meta) = ent.metadata()
                    && meta.modified().is_ok_and(|m| m < stale_cutoff)
                {
                    let _ = std::fs::remove_file(ent.path());
                }
            }
        }
        if let Ok(_guard) = self.partial_mu.try_lock() {
            let _ = self.prune_partials("");
        }
        Ok(total)
    }

    fn require_bearer_session(&self, headers: &HeaderMap) -> Result<AuthSession, ()> {
        let hdr = header_str(headers, "authorization").trim();
        if hdr.len() > 512 {
            return Err(());
        }
        let mut parts = hdr.splitn(2, ' ');
        let scheme = parts.next().ok_or(())?;
        let raw_tok = parts.next().ok_or(())?.trim();
        if !scheme.eq_ignore_ascii_case("Bearer") || !is_base64url_token(raw_tok, 32, 256) {
            return Err(());
        }
        let digest = sha256_bytes(raw_tok.as_bytes());
        let conn = self.store.lock().map_err(|_| ())?;
        let row = conn
            .query_row(
                "SELECT ss.session_id, ss.family_id, ss.user_id, ss.device_id, u.nostr_public_key,
                        ss.access_expires_at, ss.refresh_expires_at,
                        ss.revoked_at, sf.revoked_at, sd.revoked_at, u.disabled_at
                 FROM service_sessions ss
                 JOIN service_session_families sf ON sf.family_id = ss.family_id
                 JOIN service_devices sd ON sd.device_id = ss.device_id AND sd.user_id = ss.user_id
                 JOIN service_users u ON u.user_id = ss.user_id
                 WHERE ss.access_token_digest = ?1",
                params![digest.as_slice()],
                |r| {
                    Ok((
                        r.get::<_, String>(0)?,
                        r.get::<_, String>(1)?,
                        r.get::<_, String>(2)?,
                        r.get::<_, String>(3)?,
                        r.get::<_, String>(4)?,
                        r.get::<_, String>(5)?,
                        r.get::<_, String>(6)?,
                        r.get::<_, Option<String>>(7)?,
                        r.get::<_, Option<String>>(8)?,
                        r.get::<_, Option<String>>(9)?,
                        r.get::<_, Option<String>>(10)?,
                    ))
                },
            )
            .map_err(|_| ())?;
        if row.7.is_some() || row.8.is_some() || row.9.is_some() || row.10.is_some() {
            return Err(());
        }
        let access_exp = parse_rfc3339_utc(&row.5).ok_or(())?;
        if access_exp <= self.now() {
            return Err(());
        }
        Ok(AuthSession {
            session_id: row.0,
            family_id: row.1,
            user_id: row.2,
            device_id: row.3,
            nostr_public_key: row.4,
            access_expires_at: access_exp,
        })
    }

    fn is_user_disabled(&self, pubkey: &str) -> Result<bool, String> {
        let conn = self.store.lock()?;
        let cnt: i64 = conn
            .query_row(
                "SELECT COUNT(*) FROM service_users WHERE nostr_public_key = ?1 AND disabled_at IS NOT NULL",
                params![pubkey.trim().to_ascii_lowercase()],
                |r| r.get(0),
            )
            .map_err(|e| e.to_string())?;
        Ok(cnt > 0)
    }

    /// Returns `true` ONLY when `pubkey` is an active, registered, non-disabled user
    /// in `service_users` (prevents anonymous throwaway keypairs from enumerating or
    /// wake-spamming private `relaychatd` instances, Round-3 #9).
    fn is_active_registered_user(&self, pubkey: &str) -> Result<bool, String> {
        let conn = self.store.lock()?;
        let cnt: i64 = conn
            .query_row(
                "SELECT COUNT(*) FROM service_users WHERE nostr_public_key = ?1 AND disabled_at IS NULL",
                params![pubkey.trim().to_ascii_lowercase()],
                |r| r.get(0),
            )
            .map_err(|e| e.to_string())?;
        Ok(cnt > 0)
    }

    fn allow_wake_push_caller(&self, pubkey: &str) -> bool {
        let now_f = self.now() as f64;
        let Ok(mut map) = self.rl_buckets.lock() else {
            return false;
        };
        let key = format!("wake:{}", pubkey.trim().to_ascii_lowercase());
        if !map.contains_key(&key) && map.len() >= MAX_IP_BUCKETS {
            map.retain(|_, b| now_f - b.last_seen_secs < 600.0);
        }
        const WAKE_BURST: f64 = 12.0;
        const WAKE_RPS: f64 = 0.5;
        let bucket = map.entry(key).or_insert(IpBucket {
            tokens: WAKE_BURST,
            last_seen_secs: now_f,
        });
        let elapsed = (now_f - bucket.last_seen_secs).max(0.0);
        bucket.tokens = (bucket.tokens + elapsed * WAKE_RPS).min(WAKE_BURST);
        bucket.last_seen_secs = now_f;
        if bucket.tokens < 1.0 {
            return false;
        }
        bucket.tokens -= 1.0;
        true
    }

    fn check_service_idempotency(
        &self,
        user_id: &str,
        device_id: &str,
        op: &str,
        idem_key: &str,
        req_digest: &[u8; 32],
    ) -> Result<Option<(StatusCode, Vec<u8>)>, StatusCode> {
        let now_str = format_rfc3339_utc(self.now());
        let conn = self
            .store
            .lock()
            .map_err(|_| StatusCode::INTERNAL_SERVER_ERROR)?;
        let row = conn
            .query_row(
                "SELECT request_digest, response_cipher, response_status
                 FROM service_idempotency
                 WHERE user_id = ?1 AND device_id = ?2 AND operation = ?3 AND idempotency_key = ?4 AND expires_at > ?5",
                params![user_id, device_id, op, idem_key, now_str],
                |r| {
                    Ok((
                        r.get::<_, Vec<u8>>(0)?,
                        r.get::<_, Vec<u8>>(1)?,
                        r.get::<_, u16>(2)?,
                    ))
                },
            )
            .optional()
            .map_err(|_| StatusCode::INTERNAL_SERVER_ERROR)?;
        let Some((stored_digest, cipher, status)) = row else {
            return Ok(None);
        };
        if !constant_time_eq(&stored_digest, req_digest) {
            return Err(StatusCode::CONFLICT);
        }
        let aad = format!("svc-idem:{user_id}:{device_id}:{op}:{idem_key}");
        let plain = open_gcm(&self.cfg.at_rest_master_key, aad.as_bytes(), &cipher)
            .map_err(|_| StatusCode::INTERNAL_SERVER_ERROR)?;
        let code = StatusCode::from_u16(status).unwrap_or(StatusCode::OK);
        Ok(Some((code, plain)))
    }

    #[allow(clippy::too_many_arguments)]
    fn store_service_idempotency(
        &self,
        user_id: &str,
        device_id: &str,
        op: &str,
        idem_key: &str,
        req_digest: &[u8; 32],
        status: StatusCode,
        resp_json: &[u8],
    ) {
        let aad = format!("svc-idem:{user_id}:{device_id}:{op}:{idem_key}");
        let Ok(cipher) = seal_gcm(&self.cfg.at_rest_master_key, aad.as_bytes(), resp_json) else {
            return;
        };
        let now = self.now();
        if let Ok(conn) = self.store.lock() {
            let _ = conn.execute(
                "INSERT INTO service_idempotency(
                    user_id, device_id, operation, idempotency_key, request_digest,
                    response_cipher, response_status, created_at, expires_at
                 ) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9)
                 ON CONFLICT(user_id, device_id, operation, idempotency_key) DO UPDATE SET
                    request_digest = excluded.request_digest,
                    response_cipher = excluded.response_cipher,
                    response_status = excluded.response_status,
                    created_at = excluded.created_at,
                    expires_at = excluded.expires_at",
                params![
                    user_id,
                    device_id,
                    op,
                    idem_key,
                    req_digest.as_slice(),
                    cipher,
                    status.as_u16() as i64,
                    format_rfc3339_utc(now),
                    format_rfc3339_utc(now + 24 * 3600),
                ],
            );
        }
    }

    fn check_call_idempotency(
        &self,
        pubkey: &str,
        op: &str,
        idem_key: &str,
        req_digest: &[u8; 32],
    ) -> Result<Option<(StatusCode, Vec<u8>)>, StatusCode> {
        let now_str = format_rfc3339_utc(self.now());
        let conn = self
            .store
            .lock()
            .map_err(|_| StatusCode::INTERNAL_SERVER_ERROR)?;
        let row = conn
            .query_row(
                "SELECT request_digest, response_cipher, response_status
                 FROM call_idempotency
                 WHERE public_key = ?1 AND operation = ?2 AND idempotency_key = ?3 AND expires_at > ?4",
                params![pubkey, op, idem_key, now_str],
                |r| {
                    Ok((
                        r.get::<_, Vec<u8>>(0)?,
                        r.get::<_, Vec<u8>>(1)?,
                        r.get::<_, u16>(2)?,
                    ))
                },
            )
            .optional()
            .map_err(|_| StatusCode::INTERNAL_SERVER_ERROR)?;
        let Some((stored_digest, cipher, status)) = row else {
            return Ok(None);
        };
        if !constant_time_eq(&stored_digest, req_digest) {
            return Err(StatusCode::CONFLICT);
        }
        let aad = format!("call-idem:{pubkey}:{op}:{idem_key}");
        let plain = open_gcm(&self.cfg.at_rest_master_key, aad.as_bytes(), &cipher)
            .map_err(|_| StatusCode::INTERNAL_SERVER_ERROR)?;
        let code = StatusCode::from_u16(status).unwrap_or(StatusCode::OK);
        Ok(Some((code, plain)))
    }

    #[allow(clippy::too_many_arguments)]
    fn store_call_idempotency(
        &self,
        pubkey: &str,
        op: &str,
        idem_key: &str,
        req_digest: &[u8; 32],
        status: StatusCode,
        resp_json: &[u8],
        ttl_secs: i64,
    ) {
        let ttl = if ttl_secs > 0 && ttl_secs <= 8 * 3600 {
            ttl_secs
        } else {
            8 * 3600
        };
        let aad = format!("call-idem:{pubkey}:{op}:{idem_key}");
        let Ok(cipher) = seal_gcm(&self.cfg.at_rest_master_key, aad.as_bytes(), resp_json) else {
            return;
        };
        let now = self.now();
        if let Ok(conn) = self.store.lock() {
            let _ = conn.execute(
                "INSERT INTO call_idempotency(
                    public_key, operation, idempotency_key, request_digest,
                    response_cipher, response_status, created_at, expires_at
                 ) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8)
                 ON CONFLICT(public_key, operation, idempotency_key) DO UPDATE SET
                    request_digest = excluded.request_digest,
                    response_cipher = excluded.response_cipher,
                    response_status = excluded.response_status,
                    created_at = excluded.created_at,
                    expires_at = excluded.expires_at",
                params![
                    pubkey,
                    op,
                    idem_key,
                    req_digest.as_slice(),
                    cipher,
                    status.as_u16() as i64,
                    format_rfc3339_utc(now),
                    format_rfc3339_utc(now + ttl),
                ],
            );
        }
    }

    fn record_call_auth_replay(&self, ev: &VerifiedNostrAuth, op: &str) -> Result<(), ()> {
        let now = self.now();
        let conn = self.store.lock().map_err(|_| ())?;
        conn.execute(
            "INSERT INTO call_auth_replays(event_id, public_key, operation, applied_at, expires_at)
             VALUES (?1, ?2, ?3, ?4, ?5)",
            params![
                &ev.event_id,
                &ev.pubkey,
                op,
                format_rfc3339_utc(now),
                format_rfc3339_utc(now + 300),
            ],
        )
        .map_err(|_| ())?;
        Ok(())
    }

    fn revoke_session_family(&self, now_secs: i64, family_id: &str) -> Result<(), String> {
        let now_sql = format_rfc3339_utc(now_secs);
        let mut conn = self.store.lock()?;
        let tx = conn.transaction().map_err(|e| e.to_string())?;
        tx.execute(
            "UPDATE service_session_families SET revoked_at = COALESCE(revoked_at, ?1) WHERE family_id = ?2",
            params![&now_sql, family_id],
        )
        .map_err(|e| e.to_string())?;
        tx.execute(
            "UPDATE service_sessions SET revoked_at = COALESCE(revoked_at, ?1) WHERE family_id = ?2",
            params![&now_sql, family_id],
        )
        .map_err(|e| e.to_string())?;
        tx.commit().map_err(|e| e.to_string())
    }

    fn encode_device_cursor(&self, user_id: &str, created_at: &str, device_id: &str) -> String {
        type HmacSha256 = Hmac<Sha256>;
        let raw = json!({"created_at": created_at, "device_id": device_id}).to_string();
        let payload_b64 = B64_URL_NP.encode(raw.as_bytes());
        let mut mac =
            <HmacSha256 as Mac>::new_from_slice(&self.cfg.at_rest_master_key).expect("32-byte key");
        mac.update(b"devices_cursor:");
        mac.update(user_id.as_bytes());
        mac.update(b":");
        mac.update(payload_b64.as_bytes());
        let sig_b64 = B64_URL_NP.encode(mac.finalize().into_bytes());
        format!("{payload_b64}.{sig_b64}")
    }

    fn decode_device_cursor(&self, user_id: &str, cursor: &str) -> Result<(String, String), ()> {
        type HmacSha256 = Hmac<Sha256>;
        let (p_b64, s_b64) = cursor.trim().split_once('.').ok_or(())?;
        if p_b64.is_empty() || s_b64.is_empty() {
            return Err(());
        }
        let got_sig = B64_URL_NP.decode(s_b64).map_err(|_| ())?;
        let mut mac =
            <HmacSha256 as Mac>::new_from_slice(&self.cfg.at_rest_master_key).map_err(|_| ())?;
        mac.update(b"devices_cursor:");
        mac.update(user_id.as_bytes());
        mac.update(b":");
        mac.update(p_b64.as_bytes());
        if !constant_time_eq(&got_sig, &mac.finalize().into_bytes()) {
            return Err(());
        }
        let raw = B64_URL_NP.decode(p_b64).map_err(|_| ())?;
        let v: Value = serde_json::from_slice(&raw).map_err(|_| ())?;
        let created = v.get("created_at").and_then(Value::as_str).ok_or(())?;
        let dev_id = v.get("device_id").and_then(Value::as_str).ok_or(())?;
        if parse_rfc3339_utc(created).is_none() || Uuid::parse_str(dev_id).is_err() {
            return Err(());
        }
        Ok((created.to_owned(), dev_id.to_owned()))
    }

    fn load_call_response(&self, call_id: &str) -> Result<(Value, i64, String, Vec<u8>, i64), ()> {
        let conn = self.store.lock().map_err(|_| ())?;
        let (owner, state, rev, epoch, cap_digest, exp_str): (
            String,
            String,
            i64,
            i64,
            Vec<u8>,
            String,
        ) = conn
            .query_row(
                "SELECT owner_public_key, state, revision, key_epoch, join_capability_digest, expires_at
                 FROM call_sessions WHERE call_id = ?1",
                params![call_id],
                |r| {
                    Ok((
                        r.get(0)?,
                        r.get(1)?,
                        r.get(2)?,
                        r.get(3)?,
                        r.get(4)?,
                        r.get(5)?,
                    ))
                },
            )
            .map_err(|_| ())?;
        let exp_secs = parse_rfc3339_utc(&exp_str).ok_or(())?;
        let mut stmt = conn
            .prepare(
                "SELECT public_key FROM call_allowlist
                 WHERE call_id = ?1 AND revoked_at IS NULL AND public_key <> ?2
                 ORDER BY public_key ASC",
            )
            .map_err(|_| ())?;
        let mut invitees: Vec<String> = stmt
            .query_map(params![call_id, &owner], |r| r.get::<_, String>(0))
            .map_err(|_| ())?
            .filter_map(Result::ok)
            .collect();
        if invitees.is_empty() {
            invitees.push(owner.clone());
        }
        let body = json!({
            "call_id": call_id,
            "owner_public_key": owner,
            "invitees": invitees,
            "state": state,
            "revision": rev,
            "key_epoch": epoch,
            "expires_at": format_rfc3339_sec(exp_secs),
            "media_e2ee_required": true,
        });
        Ok((body, rev, owner, cap_digest, exp_secs))
    }

    async fn dispatch_wake_push_for_pubkeys(&self, pubkeys: &[String], reason: &str) -> usize {
        let wake_reason = if reason == "call" { "call" } else { "sync" };
        let now_str = format_rfc3339_utc(self.now());
        let mut subs: Vec<(String, String, String, Vec<u8>)> = Vec::new();
        {
            let Ok(conn) = self.store.lock() else {
                return 0;
            };
            let mut seen = HashSet::new();
            for raw_pk in pubkeys {
                let pk = raw_pk.trim().to_ascii_lowercase();
                if !is_hex64(&pk) || !seen.insert(pk.clone()) {
                    continue;
                }
                if let Ok(mut stmt) = conn.prepare(
                    "SELECT ps.user_id, ps.device_id, ps.provider, ps.token_cipher
                     FROM service_push_subscriptions ps
                     JOIN service_users u ON u.user_id = ps.user_id
                     JOIN service_devices d ON d.user_id = ps.user_id AND d.device_id = ps.device_id
                     WHERE u.nostr_public_key = ?1 AND u.disabled_at IS NULL AND d.revoked_at IS NULL AND ps.expires_at > ?2",
                ) && let Ok(rows) = stmt.query_map(params![&pk, &now_str], |r| {
                    Ok((
                        r.get::<_, String>(0)?,
                        r.get::<_, String>(1)?,
                        r.get::<_, String>(2)?,
                        r.get::<_, Vec<u8>>(3)?,
                    ))
                }) {
                    for row in rows.flatten() {
                        subs.push(row);
                    }
                }
            }
        }
        let allow_insecure_up = self.cfg.allow_insecure_unifiedpush_for_tests;
        let mut set = tokio::task::JoinSet::new();
        let sem = Arc::new(tokio::sync::Semaphore::new(8));
        let deadline = tokio::time::Instant::now() + Duration::from_millis(4500);
        for (uid, did, provider, cipher) in subs.into_iter().take(64) {
            let aad = format!("push:{uid}:{did}:{provider}");
            let Ok(raw_tok) = open_gcm(&self.cfg.at_rest_master_key, aad.as_bytes(), &cipher)
            else {
                continue;
            };
            let token = Zeroizing::new(String::from_utf8(raw_tok).unwrap_or_default());
            let client = self.http_client.clone();
            let fcm_endpoint = self.cfg.fcm_endpoint.clone();
            let fcm_bearer = self.cfg.fcm_bearer_token.clone();
            let apns_endpoint = self.cfg.apns_endpoint.clone();
            let apns_topic = self.cfg.apns_topic.clone();
            let apns_auth = self.cfg.apns_auth_token.clone();
            let reason_owned = wake_reason.to_owned();
            let sem_c = Arc::clone(&sem);
            set.spawn(async move {
                let Ok(_permit) = sem_c.acquire().await else {
                    return false;
                };
                match provider.as_str() {
                    "fcm"
                        if !fcm_endpoint.is_empty()
                            && is_valid_push_token("fcm", &token, allow_insecure_up) =>
                    {
                        let body = json!({
                            "message": {
                                "token": &*token,
                                "data": { "wake": "1", "reason": reason_owned },
                                "android": { "priority": "high" }
                            }
                        });
                        let mut req = client
                            .post(&fcm_endpoint)
                            .timeout(Duration::from_secs(3))
                            .json(&body);
                        if !fcm_bearer.is_empty() {
                            req = req.bearer_auth(&fcm_bearer);
                        }
                        req.send().await.is_ok_and(|r| r.status().is_success())
                    }
                    "apns"
                        if !apns_endpoint.is_empty()
                            && is_valid_push_token("apns", &token, allow_insecure_up) =>
                    {
                        let url = format!(
                            "{}/3/device/{}",
                            apns_endpoint.trim_end_matches('/'),
                            *token
                        );
                        let body = json!({
                            "aps": { "content-available": 1 },
                            "wake": 1,
                            "reason": reason_owned,
                        });
                        let mut req = client
                            .post(url)
                            .timeout(Duration::from_secs(3))
                            .header("apns-push-type", "background")
                            .header("apns-priority", "5")
                            .json(&body);
                        if !apns_topic.is_empty() {
                            req = req.header("apns-topic", &apns_topic);
                        }
                        if !apns_auth.is_empty() {
                            req = req.header("authorization", format!("bearer {apns_auth}"));
                        }
                        req.send().await.is_ok_and(|r| r.status().is_success())
                    }
                    "unifiedpush"
                        if is_valid_push_token("unifiedpush", &token, allow_insecure_up) =>
                    {
                        let Ok(parsed) = Url::parse(&token) else {
                            return false;
                        };
                        let Some(host) = parsed.host_str() else {
                            return false;
                        };
                        let port = parsed.port_or_known_default().unwrap_or(443);
                        let body = json!({ "wake": "1", "reason": reason_owned });
                        if allow_insecure_up {
                            return client
                                .post(&*token)
                                .timeout(Duration::from_secs(3))
                                .json(&body)
                                .send()
                                .await
                                .is_ok_and(|r| r.status().is_success());
                        }
                        let Ok(addrs) = tokio::net::lookup_host((host, port)).await else {
                            return false;
                        };
                        let resolved: Vec<SocketAddr> = addrs.collect();
                        if resolved.is_empty()
                            || resolved.iter().any(|sa| is_forbidden_ssrf_ip(sa.ip()))
                        {
                            return false;
                        }
                        let pinned = resolved[0];
                        let Ok(pinned_client) = reqwest::Client::builder()
                            .use_preconfigured_tls(tls_client_config())
                            .redirect(reqwest::redirect::Policy::none())
                            .resolve(host, pinned)
                            .timeout(Duration::from_secs(3))
                            .build()
                        else {
                            return false;
                        };
                        pinned_client
                            .post(&*token)
                            .json(&body)
                            .send()
                            .await
                            .is_ok_and(|r| r.status().is_success())
                    }
                    _ => false,
                }
            });
        }
        let mut dispatched = 0usize;
        while let Ok(Some(res)) = tokio::time::timeout_at(deadline, set.join_next()).await {
            if matches!(res, Ok(true)) {
                dispatched += 1;
            }
        }
        set.abort_all();
        dispatched
    }

    async fn kick_livekit_participant(&self, call_id: &str, participant_id: &str) {
        if self.cfg.livekit_api_url.trim().is_empty() {
            return;
        }
        invoke_livekit_room_service_raw(
            &self.http_client,
            self.cfg.livekit_api_url.trim().trim_end_matches('/'),
            &self.cfg.livekit_api_key,
            &self.cfg.livekit_secret,
            call_id,
            "RemoveParticipant",
            json!({"room": call_id, "identity": participant_id}),
            self.now(),
        )
        .await;
    }

    async fn delete_livekit_room(&self, call_id: &str) {
        if self.cfg.livekit_api_url.trim().is_empty() {
            return;
        }
        invoke_livekit_room_service_raw(
            &self.http_client,
            self.cfg.livekit_api_url.trim().trim_end_matches('/'),
            &self.cfg.livekit_api_key,
            &self.cfg.livekit_secret,
            call_id,
            "DeleteRoom",
            json!({"room": call_id}),
            self.now(),
        )
        .await;
    }

    fn blob_file_path(&self, sha_hex: &str) -> Result<PathBuf, ()> {
        if !is_hex64(sha_hex) {
            return Err(());
        }
        let full = self.cfg.blob_dir.join(sha_hex);
        if full.parent() != Some(self.cfg.blob_dir.as_path()) {
            return Err(());
        }
        Ok(full)
    }

    // Called under partial_mu. Reserve at most 16 blob slots (1 GiB), four per signer.
    fn prune_partials(&self, owner: &str) -> std::io::Result<bool> {
        let dir = self.cfg.blob_dir.join(".partials");
        std::fs::create_dir_all(&dir)?;
        let (mut count, mut owned) = (0, 0);
        for entry in std::fs::read_dir(dir)? {
            let entry = entry?;
            if entry
                .metadata()?
                .modified()?
                .elapsed()
                .is_ok_and(|age| age > PARTIAL_TTL)
            {
                std::fs::remove_file(entry.path())?;
                continue;
            }
            count += 1;
            if entry.file_name().to_string_lossy().starts_with(owner) {
                owned += 1;
            }
        }
        Ok(count < 16 && owned < 4)
    }

    fn partial_path(&self, owner: &str, sha: &str, total: usize) -> PathBuf {
        self.cfg
            .blob_dir
            .join(".partials")
            .join(format!("{owner}-{sha}-{total}"))
    }
}

#[allow(clippy::too_many_arguments)]
async fn invoke_livekit_room_service_raw(
    client: &reqwest::Client,
    base: &str,
    api_key: &str,
    api_secret: &str,
    room_id: &str,
    method: &str,
    payload: Value,
    now_secs: i64,
) {
    let Ok(jwt) = mint_livekit_admin_jwt(api_key, api_secret, room_id, 30, now_secs) else {
        return;
    };
    let _ = client
        .post(format!("{base}/twirp/livekit.RoomService/{method}"))
        .timeout(Duration::from_secs(4))
        .bearer_auth(jwt)
        .json(&payload)
        .send()
        .await;
}

struct AuthSession {
    session_id: String,
    family_id: String,
    user_id: String,
    device_id: String,
    nostr_public_key: String,
    access_expires_at: i64,
}

fn header_str<'a>(headers: &'a HeaderMap, name: &str) -> &'a str {
    headers
        .get(name)
        .and_then(|v| v.to_str().ok())
        .unwrap_or("")
}

fn api_error(status: StatusCode, code: &str, msg: &str, retryable: bool) -> Response {
    let req_id = Uuid::new_v4().to_string();
    let body = json!({
        "code": code,
        "message": msg,
        "request_id": req_id,
        "retryable": retryable,
    })
    .to_string();
    let mut resp = Response::builder()
        .status(status)
        .header(header::CONTENT_TYPE, "application/json")
        .header("x-request-id", req_id)
        .body(Body::from(body))
        .unwrap_or_else(|_| StatusCode::INTERNAL_SERVER_ERROR.into_response());
    resp.headers_mut()
        .insert(header::CACHE_CONTROL, HeaderValue::from_static("no-store"));
    resp
}

fn json_response(status: StatusCode, body: Value) -> Response {
    Response::builder()
        .status(status)
        .header(header::CONTENT_TYPE, "application/json")
        .body(Body::from(body.to_string()))
        .unwrap_or_else(|_| StatusCode::INTERNAL_SERVER_ERROR.into_response())
}

fn json_bytes_response(status: StatusCode, bytes: Vec<u8>, etag: Option<&str>) -> Response {
    let mut b = Response::builder()
        .status(status)
        .header(header::CONTENT_TYPE, "application/json")
        .header(header::CACHE_CONTROL, "no-store");
    if let Some(tag) = etag {
        b = b.header(header::ETAG, tag);
    }
    b.body(Body::from(bytes))
        .unwrap_or_else(|_| StatusCode::INTERNAL_SERVER_ERROR.into_response())
}

async fn read_bounded_body(body: Body, limit: usize) -> Result<Vec<u8>, Response> {
    match axum::body::to_bytes(body, limit).await {
        Ok(b) => Ok(b.to_vec()),
        Err(_) => Err(api_error(
            StatusCode::PAYLOAD_TOO_LARGE,
            "payload_too_large",
            "body exceeds limit",
            false,
        )),
    }
}

fn require_idempotency_key(headers: &HeaderMap) -> Result<String, Response> {
    let k = header_str(headers, "idempotency-key").trim();
    if k.len() < 16 || k.len() > 128 || k.bytes().any(|b| b <= 0x20 || b >= 0x7f) {
        return Err(api_error(
            StatusCode::BAD_REQUEST,
            "invalid_request",
            "missing or invalid Idempotency-Key",
            false,
        ));
    }
    Ok(k.to_owned())
}

fn parse_if_match_revision(headers: &HeaderMap) -> Result<i64, Response> {
    let raw = header_str(headers, "if-match").trim();
    if let Some(inner) = raw.strip_prefix('"').and_then(|s| s.strip_suffix('"'))
        && !inner.starts_with('0')
        && let Ok(rev) = inner.parse::<i64>()
        && rev >= 1
    {
        return Ok(rev);
    }
    Err(api_error(
        StatusCode::BAD_REQUEST,
        "invalid_request",
        "invalid If-Match header",
        false,
    ))
}

async fn handle_metrics(State(srv): State<Arc<Server>>, req: Request<Body>) -> Response {
    let peer_ip = req
        .extensions()
        .get::<ConnectInfo<SocketAddr>>()
        .map(|ci| ci.0.ip())
        .unwrap_or(IpAddr::V4(std::net::Ipv4Addr::LOCALHOST));
    let expected_token = srv.cfg.metrics_bearer_token.trim();
    let bearer_ok = !expected_token.is_empty()
        && req
            .headers()
            .get(header::AUTHORIZATION)
            .and_then(|v| v.to_str().ok())
            .and_then(|s| s.strip_prefix("Bearer "))
            .is_some_and(|tok| constant_time_eq(tok.trim().as_bytes(), expected_token.as_bytes()));
    let trusted_local = peer_ip.is_loopback()
        && (!srv.cfg.trust_forwarded_headers
            || header_str(req.headers(), "x-forwarded-for").is_empty());
    if !trusted_local && !bearer_ok {
        return api_error(
            StatusCode::FORBIDDEN,
            "forbidden",
            "metrics restricted to loopback or metrics bearer token",
            false,
        );
    }

    let (active_calls, blob_count, blob_bytes, diag_count) = match srv.store.lock() {
        Ok(conn) => {
            let calls: i64 = conn
                .query_row(
                    "SELECT COUNT(*) FROM call_rooms WHERE ended_at IS NULL",
                    [],
                    |r| r.get(0),
                )
                .unwrap_or(0);
            let blobs: (i64, i64) = conn
                .query_row(
                    "SELECT COUNT(*), COALESCE(SUM(size_bytes), 0) FROM blossom_blobs",
                    [],
                    |r| Ok((r.get(0)?, r.get(1)?)),
                )
                .unwrap_or((0, 0));
            let diags: i64 = conn
                .query_row("SELECT COUNT(*) FROM service_diagnostics", [], |r| r.get(0))
                .unwrap_or(0);
            (calls, blobs.0, blobs.1, diags)
        }
        Err(_) => (0, 0, 0, 0),
    };

    let uptime = srv.started_at.elapsed().as_secs();
    let total = srv.metrics.http_requests_total.load(Ordering::Relaxed);
    let r2xx = srv.metrics.http_2xx_total.load(Ordering::Relaxed);
    let r4xx = srv.metrics.http_4xx_total.load(Ordering::Relaxed);
    let r5xx = srv.metrics.http_5xx_total.load(Ordering::Relaxed);
    let rl = srv.metrics.rate_limited_total.load(Ordering::Relaxed);

    let body = format!(
        "# TYPE relaychatd_uptime_seconds gauge\n\
         relaychatd_uptime_seconds {uptime}\n\
         # TYPE relaychatd_http_requests_total counter\n\
         relaychatd_http_requests_total {total}\n\
         # TYPE relaychatd_http_requests_2xx_total counter\n\
         relaychatd_http_requests_2xx_total {r2xx}\n\
         # TYPE relaychatd_http_requests_4xx_total counter\n\
         relaychatd_http_requests_4xx_total {r4xx}\n\
         # TYPE relaychatd_http_requests_5xx_total counter\n\
         relaychatd_http_requests_5xx_total {r5xx}\n\
         # TYPE relaychatd_rate_limited_total counter\n\
         relaychatd_rate_limited_total {rl}\n\
         # TYPE relaychatd_active_calls gauge\n\
         relaychatd_active_calls {active_calls}\n\
         # TYPE relaychatd_blossom_blobs_total gauge\n\
         relaychatd_blossom_blobs_total {blob_count}\n\
         # TYPE relaychatd_blossom_bytes_total gauge\n\
         relaychatd_blossom_bytes_total {blob_bytes}\n\
         # TYPE relaychatd_diagnostics_stored_total gauge\n\
         relaychatd_diagnostics_stored_total {diag_count}\n"
    );
    (
        StatusCode::OK,
        [(
            header::CONTENT_TYPE,
            HeaderValue::from_static("text/plain; version=0.0.4; charset=utf-8"),
        )],
        body,
    )
        .into_response()
}

async fn security_and_rate_limit_middleware(
    State(srv): State<Arc<Server>>,
    req: Request<Body>,
    next: Next,
) -> Response {
    let started = Instant::now();
    let req_id = Uuid::new_v4().simple().to_string();
    let method = req.method().clone();
    let path = req.uri().path().to_owned();
    let peer_ip = req
        .extensions()
        .get::<ConnectInfo<SocketAddr>>()
        .map(|ci| ci.0.ip())
        .unwrap_or(IpAddr::V4(std::net::Ipv4Addr::LOCALHOST));
    let trust_proxy_here = srv.cfg.trust_forwarded_headers && is_trusted_proxy_peer(peer_ip);
    let is_https = trust_proxy_here
        && header_str(req.headers(), "x-forwarded-proto").eq_ignore_ascii_case("https");
    let client_ip = {
        let xff_ip = if trust_proxy_here {
            header_str(req.headers(), "x-forwarded-for")
                .split(',')
                .rev()
                .map(str::trim)
                .find_map(|s| s.parse::<IpAddr>().ok())
                .map(|ip| ip.to_string())
        } else {
            None
        };
        xff_ip.unwrap_or_else(|| peer_ip.to_string())
    };

    let mut resp = if method == Method::OPTIONS {
        StatusCode::NO_CONTENT.into_response()
    } else {
        let is_health = (method == Method::GET || method == Method::HEAD)
            && (path == "/health" || path == "/v1/healthz" || path == "/metrics");
        if !is_health && !srv.allow_request(&client_ip) {
            srv.metrics
                .rate_limited_total
                .fetch_add(1, Ordering::Relaxed);
            let mut r = api_error(
                StatusCode::TOO_MANY_REQUESTS,
                "rate_limited",
                "per-IP request rate exceeded",
                true,
            );
            r.headers_mut()
                .insert(header::RETRY_AFTER, HeaderValue::from_static("1"));
            r
        } else {
            next.run(req).await
        }
    };

    let status_code = resp.status().as_u16();
    srv.metrics
        .http_requests_total
        .fetch_add(1, Ordering::Relaxed);
    match status_code {
        200..=299 => {
            srv.metrics.http_2xx_total.fetch_add(1, Ordering::Relaxed);
        }
        400..=499 => {
            srv.metrics.http_4xx_total.fetch_add(1, Ordering::Relaxed);
        }
        500..=599 => {
            srv.metrics.http_5xx_total.fetch_add(1, Ordering::Relaxed);
        }
        _ => {}
    }

    // Issue #42: Emit zero-PII structured JSON request log for non-health calls
    // (never logs IP, auth headers, pubkeys, or request bodies).
    if path != "/health" && path != "/v1/healthz" && path != "/metrics" {
        let route_bucket = if path.len() == 65 && path.starts_with('/') {
            "/{sha256}"
        } else if path.starts_with("/list/") {
            "/list/{pubkey}"
        } else if path.starts_with("/v1/calls/") {
            "/v1/calls/{id}"
        } else if path.starts_with("/v1/devices/") {
            "/v1/devices/{id}"
        } else {
            path.as_str()
        };
        let dur_ms = started.elapsed().as_millis();
        eprintln!(
            "{}",
            json!({
                "ts": srv.now(),
                "level": if status_code >= 500 { "error" } else if status_code >= 400 { "warn" } else { "info" },
                "req_id": req_id,
                "method": method.as_str(),
                "route": route_bucket,
                "status": status_code,
                "duration_ms": dur_ms,
            })
        );
    }

    let h = resp.headers_mut();
    if let Ok(val) = HeaderValue::from_str(&req_id) {
        h.insert(HeaderName::from_static("x-request-id"), val);
    }
    h.entry(header::X_CONTENT_TYPE_OPTIONS)
        .or_insert(HeaderValue::from_static("nosniff"));
    h.entry(header::X_FRAME_OPTIONS)
        .or_insert(HeaderValue::from_static("DENY"));
    h.entry(header::REFERRER_POLICY)
        .or_insert(HeaderValue::from_static("no-referrer"));
    h.entry(header::CONTENT_SECURITY_POLICY)
        .or_insert(HeaderValue::from_static(
            "default-src 'none'; frame-ancestors 'none'; sandbox",
        ));
    h.entry(HeaderName::from_static("cross-origin-resource-policy"))
        .or_insert(HeaderValue::from_static("cross-origin"));
    if is_https {
        h.insert(
            header::STRICT_TRANSPORT_SECURITY,
            HeaderValue::from_static("max-age=63072000; includeSubDomains"),
        );
    }
    h.insert(
        header::ACCESS_CONTROL_ALLOW_ORIGIN,
        HeaderValue::from_static("*"),
    );
    h.insert(
        header::ACCESS_CONTROL_ALLOW_METHODS,
        HeaderValue::from_static("GET, HEAD, POST, PUT, PATCH, DELETE, OPTIONS"),
    );
    h.insert(
        header::ACCESS_CONTROL_ALLOW_HEADERS,
        HeaderValue::from_static(
            "Authorization, Content-Type, X-SHA-256, X-Content-Length, X-Content-Type, Upload-Offset, X-Chunk-SHA256, Idempotency-Key, If-Match",
        ),
    );
    h.insert(
        header::ACCESS_CONTROL_EXPOSE_HEADERS,
        HeaderValue::from_static(
            "ETag, X-Reason, X-Request-Id, Retry-After, Upload-Offset, X-RelayChat-Chunk-Size",
        ),
    );
    h.insert(
        header::ACCESS_CONTROL_MAX_AGE,
        HeaderValue::from_static("86400"),
    );
    h.insert(
        header::VARY,
        HeaderValue::from_static("Origin, Authorization"),
    );
    resp
}

// === Public & Bootstrap ===

async fn handle_health() -> Response {
    json_response(StatusCode::OK, json!({"status": "ok"}))
}

async fn handle_capabilities() -> Response {
    json_response(
        StatusCode::OK,
        json!({
            "api_version": "v1",
            "optional_services": ["preferences", "device_labels", "diagnostics", "push"],
            "max_body_bytes": MAX_JSON_BODY_BYTES,
        }),
    )
}

async fn handle_bootstrap_relays(State(srv): State<Arc<Server>>, headers: HeaderMap) -> Response {
    let origin = srv.server_origin(&headers);
    json_response(
        StatusCode::OK,
        json!({
            "relays": srv.cfg.bootstrap_relays,
            "blossom_url": origin,
            "call_url": origin,
            "service_url": origin,
        }),
    )
}

async fn handle_provision(State(srv): State<Arc<Server>>, headers: HeaderMap) -> Response {
    let origin = srv.server_origin(&headers);
    let mut r = json_response(
        StatusCode::OK,
        json!({
            "provision_uri": srv.provision_uri(&origin),
            "relays": srv.cfg.bootstrap_relays,
            "service_url": origin,
            "sfu_url": srv.cfg.sfu_url.trim(),
        }),
    );
    r.headers_mut()
        .insert(header::CACHE_CONTROL, HeaderValue::from_static("no-store"));
    r
}

async fn handle_nip05_directory(
    State(srv): State<Arc<Server>>,
    Query(q): Query<HashMap<String, String>>,
) -> Response {
    let query_name = q
        .get("name")
        .map(|s| s.trim().to_ascii_lowercase())
        .unwrap_or_default();
    let mut names = serde_json::Map::new();
    let mut relays = serde_json::Map::new();
    for (member, raw_pub) in &srv.cfg.nip05_directory {
        let norm_name = member.trim().to_ascii_lowercase();
        let norm_pub = raw_pub.trim().to_ascii_lowercase();
        if norm_name.is_empty() || !is_hex64(&norm_pub) {
            continue;
        }
        if !query_name.is_empty() && query_name != norm_name {
            continue;
        }
        names.insert(norm_name, Value::String(norm_pub.clone()));
        if !srv.cfg.bootstrap_relays.is_empty() {
            relays.insert(norm_pub, json!(srv.cfg.bootstrap_relays));
        }
    }
    let mut r = json_response(StatusCode::OK, json!({"names": names, "relays": relays}));
    r.headers_mut().insert(
        header::CACHE_CONTROL,
        HeaderValue::from_static("public, max-age=60"),
    );
    r
}

async fn handle_invite_landing(
    State(srv): State<Arc<Server>>,
    headers: HeaderMap,
    Query(q): Query<HashMap<String, String>>,
) -> Response {
    let origin = srv.server_origin(&headers);
    let sanitize_param = |key: &str, max_len: usize| -> String {
        q.get(key)
            .map(|s| s.trim())
            .filter(|s| !s.is_empty() && s.len() <= max_len && !has_control_chars(s))
            .unwrap_or("")
            .to_owned()
    };
    let legacy_id = sanitize_param("id", 160);
    let peer = sanitize_param("peer", 160);
    let channel = sanitize_param("channel", 160);
    let group = sanitize_param("group", 80);
    let name = sanitize_param("name", 80);

    let build_combined_invite = |target_peer: &str, target_channel: &str, target_group: &str| {
        let mut u = Url::parse("relaychat://invite").expect("valid static uri");
        {
            let mut qp = u.query_pairs_mut();
            if !srv.cfg.bootstrap_relays.is_empty() {
                qp.append_pair("relays", &srv.cfg.bootstrap_relays.join(","));
            }
            if !origin.is_empty() {
                qp.append_pair("service", &origin);
                qp.append_pair("blossom", &origin);
                qp.append_pair("call", &origin);
            }
            if !target_peer.is_empty() {
                qp.append_pair("peer", target_peer);
            }
            if !target_channel.is_empty() {
                qp.append_pair("channel", target_channel);
            }
            if !target_group.is_empty() {
                qp.append_pair("group", target_group);
            }
            if !name.is_empty() {
                qp.append_pair("name", &name);
            }
        }
        u.to_string()
    };

    let (deep_link, secondary_link, badge_label, heading, subtitle) = if !peer.is_empty() {
        let combined = build_combined_invite(&peer, "", "");
        let h = if !name.is_empty() {
            format!("{} invites you on RelayChat", html_escape(&name))
        } else {
            "Connect on RelayChat".to_owned()
        };
        (
            combined,
            None,
            "PRIVATE E2EE INVITE".to_owned(),
            h,
            "One tap configures this server and adds your friend — zero phone number or email required.",
        )
    } else if !channel.is_empty() || !group.is_empty() {
        let combined = build_combined_invite("", &channel, &group);
        let label = if !group.is_empty() {
            &group
        } else if !name.is_empty() {
            &name
        } else {
            &channel
        };
        (
            combined,
            None,
            "GROUP / CHANNEL INVITE".to_owned(),
            format!("Join {} on RelayChat", html_escape(label)),
            "One tap configures private relays and opens this encrypted channel or group.",
        )
    } else if !legacy_id.is_empty() {
        let mut u = Url::parse("relaychat://add").expect("valid static uri");
        {
            let mut qp = u.query_pairs_mut();
            qp.append_pair("id", &legacy_id);
            if !name.is_empty() {
                qp.append_pair("name", &name);
            }
        }
        let h = if !name.is_empty() {
            format!("Connect with {}", html_escape(&name))
        } else {
            "Add Contact on RelayChat".to_owned()
        };
        (
            u.to_string(),
            Some(build_combined_invite(&legacy_id, "", "")),
            "DIRECT CONTACT INVITE".to_owned(),
            h,
            "End-to-end encrypted messaging with zero phone number required.",
        )
    } else {
        (
            srv.provision_uri(&origin),
            None,
            "SOVEREIGN SERVER PROVISIONING".to_owned(),
            "Join Private RelayChat Server".to_owned(),
            "One tap configures private relays, encrypted media storage, and calling.",
        )
    };

    let escaped_link = html_escape(&deep_link);
    let escaped_origin = html_escape(&origin);
    let secondary_html = match secondary_link {
        Some(sec) => {
            let esc = html_escape(&sec);
            format!(
                "<p class=\"sub\">New to this server? <a class=\"alt\" href=\"{esc}\">Configure server &amp; add contact</a></p>"
            )
        }
        None => String::new(),
    };
    let page = format!(
        "<!doctype html><html lang=\"en\"><head><meta charset=\"utf-8\">\
         <meta name=\"viewport\" content=\"width=device-width,initial-scale=1\">\
         <title>RelayChat Invite</title>\
         <style>body{{font-family:Inter,system-ui,-apple-system,sans-serif;background:#F6F6F4;color:#171A19;display:flex;align-items:center;justify-content:center;min-height:100vh;margin:0;padding:24px}}\
         @media (prefers-color-scheme:dark){{body{{background:#111313;color:#E9ECEB}}.card{{background:#1B1E1E;border-color:#2E3434}}p,.meta{{color:#8F9997}}code{{background:#111313;color:#5EEAD4;border-color:#272C2C}}.dl{{color:#5EEAD4}}}}\
         .card{{max-width:440px;width:100%;background:#FFFFFF;border:1px solid #E4E3DD;border-radius:12px;padding:28px;text-align:center}}\
         .badge{{display:inline-block;font-size:11px;font-weight:600;letter-spacing:0.6px;color:#0F766E;background:#DDF2EE;padding:4px 10px;border-radius:6px;margin-bottom:14px}}\
         h1{{font-size:21px;font-weight:600;margin:0 0 8px;letter-spacing:-0.3px}}p{{color:#676D6B;font-size:14px;line-height:1.5;margin:0 0 20px}}\
         .btn{{display:inline-block;background:#0F766E;color:#fff;text-decoration:none;font-weight:600;padding:12px 24px;border-radius:8px}}\
         .sub{{margin:14px 0 0;font-size:12.5px}}.alt,.dl{{color:#0F766E;text-decoration:none;font-weight:500}}\
         code{{display:block;margin-top:16px;padding:10px 12px;background:#F6F6F4;border:1px solid #E6E5E0;border-radius:8px;font-family:ui-monospace,monospace;font-size:11px;word-break:break-all;color:#0B5D57;text-align:left}}\
         .meta{{margin-top:16px;font-size:12px;color:#676D6B}}</style>\
         </head><body><div class=\"card\"><div class=\"badge\">{badge_label}</div>\
         <h1>{heading}</h1><p>{subtitle}</p>\
         <a class=\"btn\" href=\"{escaped_link}\">Open in RelayChat</a>\
         {secondary_html}\
         <code>{escaped_link}</code>\
         <div class=\"meta\">Server: {escaped_origin} · <a class=\"dl\" href=\"https://github.com/huangyingting/relaychat/releases\">Download RelayChat</a></div>\
         </div></body></html>"
    );
    Response::builder()
        .status(StatusCode::OK)
        .header(header::CONTENT_TYPE, "text/html; charset=utf-8")
        .header(header::CACHE_CONTROL, "no-store")
        .header(
            header::CONTENT_SECURITY_POLICY,
            "default-src 'none'; style-src 'unsafe-inline'; frame-ancestors 'none'",
        )
        .body(Body::from(page))
        .unwrap_or_else(|_| StatusCode::INTERNAL_SERVER_ERROR.into_response())
}

async fn handle_asset_links(State(srv): State<Arc<Server>>) -> Response {
    let fp = srv.cfg.android_package_cert_sha256.trim();
    if fp.is_empty() {
        return json_response(StatusCode::OK, json!([]));
    }
    json_response(
        StatusCode::OK,
        json!([{
            "relation": ["delegate_permission/common.handle_all_urls"],
            "target": {
                "namespace": "android_app",
                "package_name": "io.relaychat.app",
                "sha256_cert_fingerprints": [fp]
            }
        }]),
    )
}

async fn handle_apple_app_site_association(State(srv): State<Arc<Server>>) -> Response {
    let mut apps = Vec::new();
    let id = srv.cfg.apple_app_id.trim();
    if !id.is_empty() {
        apps.push(id);
    }
    json_response(
        StatusCode::OK,
        json!({
            "applinks": {
                "details": [{
                    "appIDs": apps,
                    "components": [{ "/": "/invite*" }]
                }]
            }
        }),
    )
}

// === Auxiliary Services ===

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct ChallengeReq {
    nostr_public_key: String,
    device_public_key: String,
}

async fn handle_issue_challenge(
    State(srv): State<Arc<Server>>,
    headers: HeaderMap,
    body: Body,
) -> Response {
    let raw = match read_bounded_body(body, MAX_JSON_BODY_BYTES).await {
        Ok(b) => b,
        Err(r) => return r,
    };
    let req: ChallengeReq = match serde_json::from_slice(&raw) {
        Ok(v) => v,
        Err(_) => {
            return api_error(
                StatusCode::BAD_REQUEST,
                "invalid_request",
                "malformed challenge request",
                false,
            );
        }
    };
    let nostr_pk = req.nostr_public_key.trim().to_ascii_lowercase();
    if !is_hex64(&nostr_pk) {
        return api_error(
            StatusCode::BAD_REQUEST,
            "invalid_request",
            "invalid nostr_public_key",
            false,
        );
    }
    let Ok(dev_vk) = decode_ed25519_pubkey(&req.device_public_key) else {
        return api_error(
            StatusCode::BAD_REQUEST,
            "invalid_request",
            "invalid device_public_key",
            false,
        );
    };
    let now = srv.now();
    let now_sql = format_rfc3339_utc(now);
    let exp = now + CHALLENGE_TTL_SECS;
    let challenge_id = Uuid::new_v4().to_string();
    let (nonce, nonce_digest) = random_token_b64url(32);
    let audience = format!("{}/v1/sessions", srv.server_origin(&headers));

    let Ok(conn) = srv.store.lock() else {
        return api_error(
            StatusCode::INTERNAL_SERVER_ERROR,
            "internal_error",
            "db lock",
            true,
        );
    };
    let pending: i64 = conn
        .query_row(
            "SELECT COUNT(*) FROM service_auth_challenges
             WHERE claimed_nostr_public_key = ?1 AND consumed_at IS NULL AND expires_at > ?2",
            params![&nostr_pk, &now_sql],
            |r| r.get(0),
        )
        .unwrap_or(0);
    if pending >= MAX_ACTIVE_CHALLENGES {
        let mut r = api_error(
            StatusCode::TOO_MANY_REQUESTS,
            "rate_limited",
            "too many pending auth challenges for identity",
            true,
        );
        r.headers_mut()
            .insert(header::RETRY_AFTER, HeaderValue::from_static("5"));
        return r;
    }
    if conn
        .execute(
            "INSERT INTO service_auth_challenges(
                challenge_id, claimed_nostr_public_key, device_public_key, nonce_digest, audience, created_at, expires_at
             ) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7)",
            params![
                &challenge_id,
                &nostr_pk,
                dev_vk.as_bytes().as_slice(),
                nonce_digest.as_slice(),
                &audience,
                &now_sql,
                format_rfc3339_utc(exp),
            ],
        )
        .is_err()
    {
        return api_error(
            StatusCode::INTERNAL_SERVER_ERROR,
            "internal_error",
            "persist challenge failed",
            true,
        );
    }

    let mut r = json_response(
        StatusCode::CREATED,
        json!({
            "challenge_id": challenge_id,
            "nonce": nonce,
            "audience": audience,
            "expires_at": format_rfc3339_sec(exp),
        }),
    );
    r.headers_mut()
        .insert(header::CACHE_CONTROL, HeaderValue::from_static("no-store"));
    r
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct EstablishSessionReq {
    challenge_id: String,
    nostr_public_key: String,
    device_public_key: String,
    device_label: String,
    device_proof_jws: String,
}

async fn handle_establish_session(State(srv): State<Arc<Server>>, req: Request<Body>) -> Response {
    let headers = req.headers().clone();
    let uri = req.uri().clone();
    let method = req.method().as_str().to_owned();
    let idem_key = match require_idempotency_key(&headers) {
        Ok(k) => k,
        Err(r) => return r,
    };
    let raw = match read_bounded_body(req.into_body(), MAX_JSON_BODY_BYTES).await {
        Ok(b) => b,
        Err(r) => return r,
    };
    let now = srv.now();
    let Ok(ev) = verify_nip98(
        header_str(&headers, "authorization"),
        &srv.exact_url(&headers, &uri),
        &method,
        &raw,
        now,
    ) else {
        return api_error(
            StatusCode::UNAUTHORIZED,
            "unauthorized",
            "invalid NIP-98 authorization",
            false,
        );
    };
    let payload: EstablishSessionReq = match serde_json::from_slice(&raw) {
        Ok(v) => v,
        Err(_) => {
            return api_error(
                StatusCode::BAD_REQUEST,
                "invalid_request",
                "malformed session request",
                false,
            );
        }
    };
    let nostr_pk = payload.nostr_public_key.trim().to_ascii_lowercase();
    if nostr_pk != ev.pubkey {
        return api_error(
            StatusCode::UNAUTHORIZED,
            "unauthorized",
            "NIP-98 pubkey mismatch",
            false,
        );
    }
    let challenge_id = payload.challenge_id.trim();
    if Uuid::parse_str(challenge_id).is_err() {
        return api_error(
            StatusCode::UNAUTHORIZED,
            "unauthorized",
            "unknown challenge",
            false,
        );
    }
    let clean_label = payload.device_label.trim();
    if clean_label.is_empty() || clean_label.len() > 80 || has_control_chars(&payload.device_label)
    {
        return api_error(
            StatusCode::BAD_REQUEST,
            "invalid_request",
            "invalid device_label",
            false,
        );
    }
    let Ok(dev_vk) = decode_ed25519_pubkey(&payload.device_public_key) else {
        return api_error(
            StatusCode::BAD_REQUEST,
            "invalid_request",
            "invalid device_public_key",
            false,
        );
    };
    let req_digest = sha256_bytes(&raw);

    let existing_pair: Option<(String, String)> = srv.store.lock().ok().and_then(|c| {
        c.query_row(
            "SELECT u.user_id, d.device_id
                 FROM service_users u
                 JOIN service_devices d ON d.user_id = u.user_id
                 WHERE u.nostr_public_key = ?1 AND d.public_key = ?2",
            params![&nostr_pk, dev_vk.as_bytes().as_slice()],
            |r| Ok((r.get(0)?, r.get(1)?)),
        )
        .optional()
        .ok()
        .flatten()
    });
    if let Some((uid, did)) = existing_pair {
        match srv.check_service_idempotency(&uid, &did, "establishSession", &idem_key, &req_digest)
        {
            Ok(Some((st, cached))) => return json_bytes_response(st, cached, None),
            Err(StatusCode::CONFLICT) => {
                return api_error(
                    StatusCode::CONFLICT,
                    "idempotency_conflict",
                    "idempotency key conflict",
                    false,
                );
            }
            _ => {}
        }
    }

    let now_sql = format_rfc3339_utc(now);
    let access_exp = now + ACCESS_TOKEN_TTL_SECS;
    let refresh_exp = now + REFRESH_TOKEN_TTL_SECS;
    let (access_token, access_digest) = random_token_b64url(32);
    let (refresh_token, refresh_digest) = random_token_b64url(32);
    let family_id = Uuid::new_v4().to_string();
    let session_id = Uuid::new_v4().to_string();

    let resp_bytes = {
        let Ok(mut conn) = srv.store.lock() else {
            return api_error(
                StatusCode::INTERNAL_SERVER_ERROR,
                "internal_error",
                "db lock",
                true,
            );
        };
        let replay: Option<i64> = conn
            .query_row(
                "SELECT 1 FROM service_auth_replays WHERE event_id = ?1",
                params![&ev.event_id],
                |r| r.get(0),
            )
            .optional()
            .unwrap_or(None);
        if replay.is_some() {
            return api_error(
                StatusCode::CONFLICT,
                "replay_detected",
                "NIP-98 proof already used",
                false,
            );
        }
        type ChallengeRow = (String, Vec<u8>, Vec<u8>, String, String, Option<String>);
        let ch: Option<ChallengeRow> = conn
            .query_row(
                "SELECT claimed_nostr_public_key, device_public_key, nonce_digest, audience, expires_at, consumed_at
                 FROM service_auth_challenges WHERE challenge_id = ?1",
                params![challenge_id],
                |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?, r.get(4)?, r.get(5)?)),
            )
            .optional()
            .unwrap_or(None);
        let Some((claimed_nostr, stored_dev_pub, nonce_digest_vec, audience, exp_str, consumed_at)) =
            ch
        else {
            return api_error(
                StatusCode::UNAUTHORIZED,
                "unauthorized",
                "unknown challenge",
                false,
            );
        };
        if consumed_at.is_some() {
            return api_error(
                StatusCode::CONFLICT,
                "replay_detected",
                "challenge already consumed",
                false,
            );
        }
        if parse_rfc3339_utc(&exp_str).is_none_or(|t| t <= now) {
            return api_error(
                StatusCode::UNAUTHORIZED,
                "unauthorized",
                "challenge expired",
                false,
            );
        }
        if claimed_nostr != nostr_pk || stored_dev_pub.as_slice() != dev_vk.as_bytes() {
            return api_error(
                StatusCode::UNAUTHORIZED,
                "unauthorized",
                "challenge binding mismatch",
                false,
            );
        }
        let Ok(nonce_arr): Result<[u8; 32], _> = nonce_digest_vec.try_into() else {
            return api_error(
                StatusCode::INTERNAL_SERVER_ERROR,
                "internal_error",
                "bad nonce",
                false,
            );
        };
        if verify_device_proof_jws(
            &payload.device_proof_jws,
            &payload.device_public_key,
            challenge_id,
            &nonce_arr,
            &audience,
            &nostr_pk,
            now,
        )
        .is_err()
        {
            return api_error(
                StatusCode::UNAUTHORIZED,
                "unauthorized",
                "invalid EdDSA device proof JWS",
                false,
            );
        }

        let Ok(tx) = conn.transaction() else {
            return api_error(
                StatusCode::INTERNAL_SERVER_ERROR,
                "internal_error",
                "tx",
                true,
            );
        };
        let n = tx
            .execute(
                "UPDATE service_auth_challenges SET consumed_at = ?1 WHERE challenge_id = ?2 AND consumed_at IS NULL",
                params![&now_sql, challenge_id],
            )
            .unwrap_or(0);
        if n != 1 {
            return api_error(
                StatusCode::CONFLICT,
                "replay_detected",
                "challenge concurrently consumed",
                false,
            );
        }
        if tx
            .execute(
                "INSERT INTO service_auth_replays(event_id, public_key, operation, applied_at, expires_at)
                 VALUES (?1, ?2, 'establishSession', ?3, ?4)",
                params![&ev.event_id, &ev.pubkey, &now_sql, format_rfc3339_utc(now + 300)],
            )
            .is_err()
        {
            return api_error(
                StatusCode::CONFLICT,
                "replay_detected",
                "NIP-98 proof already used",
                false,
            );
        }
        let user_row: Option<(String, Option<String>)> = tx
            .query_row(
                "SELECT user_id, disabled_at FROM service_users WHERE nostr_public_key = ?1",
                params![&nostr_pk],
                |r| Ok((r.get(0)?, r.get(1)?)),
            )
            .optional()
            .unwrap_or(None);
        let user_id = match user_row {
            Some((_, Some(_))) => {
                return api_error(
                    StatusCode::FORBIDDEN,
                    "forbidden",
                    "user account has been disabled",
                    false,
                );
            }
            Some((uid, None)) => uid,
            None => {
                let uid = Uuid::new_v4().to_string();
                if tx
                    .execute(
                        "INSERT INTO service_users(user_id, nostr_public_key, created_at) VALUES (?1, ?2, ?3)",
                        params![&uid, &nostr_pk, &now_sql],
                    )
                    .is_err()
                {
                    return api_error(StatusCode::INTERNAL_SERVER_ERROR, "internal_error", "insert user", true);
                }
                uid
            }
        };
        let dev_row: Option<(String, Option<String>)> = tx
            .query_row(
                "SELECT device_id, revoked_at FROM service_devices WHERE user_id = ?1 AND public_key = ?2",
                params![&user_id, dev_vk.as_bytes().as_slice()],
                |r| Ok((r.get(0)?, r.get(1)?)),
            )
            .optional()
            .unwrap_or(None);
        let device_id = match dev_row {
            Some((_, Some(_))) => {
                return api_error(
                    StatusCode::FORBIDDEN,
                    "forbidden",
                    "device has been revoked",
                    false,
                );
            }
            Some((did, None)) => did,
            None => {
                let active: i64 = tx
                    .query_row(
                        "SELECT COUNT(*) FROM service_devices WHERE user_id = ?1 AND revoked_at IS NULL",
                        params![&user_id],
                        |r| r.get(0),
                    )
                    .unwrap_or(0);
                if active >= MAX_DEVICES_PER_USER {
                    return api_error(
                        StatusCode::CONFLICT,
                        "capacity_exceeded",
                        "maximum active devices per user reached",
                        false,
                    );
                }
                let did = Uuid::new_v4().to_string();
                if tx
                    .execute(
                        "INSERT INTO service_devices(device_id, user_id, public_key, label, revision, created_at)
                         VALUES (?1, ?2, ?3, ?4, 1, ?5)",
                        params![&did, &user_id, dev_vk.as_bytes().as_slice(), clean_label, &now_sql],
                    )
                    .is_err()
                {
                    return api_error(StatusCode::INTERNAL_SERVER_ERROR, "internal_error", "insert device", true);
                }
                did
            }
        };

        let excess_fams: Vec<String> = tx
            .prepare(
                "SELECT family_id FROM service_session_families
                 WHERE user_id = ?1 AND device_id = ?2 AND revoked_at IS NULL AND expires_at > ?3
                 ORDER BY created_at DESC",
            )
            .ok()
            .and_then(|mut s| {
                s.query_map(params![&user_id, &device_id, &now_sql], |r| {
                    r.get::<_, String>(0)
                })
                .ok()
                .map(|it| {
                    it.filter_map(Result::ok)
                        .skip(MAX_FAMILIES_PER_DEVICE - 1)
                        .collect()
                })
            })
            .unwrap_or_default();
        for fid in excess_fams {
            if tx
                .execute(
                    "UPDATE service_session_families SET revoked_at = ?1 WHERE family_id = ?2",
                    params![&now_sql, &fid],
                )
                .is_err()
                || tx
                    .execute(
                        "UPDATE service_sessions SET revoked_at = ?1 WHERE family_id = ?2",
                        params![&now_sql, &fid],
                    )
                    .is_err()
            {
                return api_error(
                    StatusCode::INTERNAL_SERVER_ERROR,
                    "internal_error",
                    "evict excess session family failed",
                    true,
                );
            }
        }

        let resp_bytes = json!({
            "session_id": session_id,
            "device_id": device_id,
            "access_token": access_token,
            "refresh_token": refresh_token,
            "token_type": "Bearer",
            "expires_in": ACCESS_TOKEN_TTL_SECS,
            "refresh_expires_in": REFRESH_TOKEN_TTL_SECS,
        })
        .to_string()
        .into_bytes();
        let idem_aad = format!("svc-idem:{user_id}:{device_id}:establishSession:{idem_key}");
        let Ok(idem_cipher) = seal_gcm(
            &srv.cfg.at_rest_master_key,
            idem_aad.as_bytes(),
            &resp_bytes,
        ) else {
            return api_error(
                StatusCode::INTERNAL_SERVER_ERROR,
                "internal_error",
                "seal idempotency",
                true,
            );
        };

        if tx
            .execute(
                "INSERT INTO service_session_families(family_id, user_id, device_id, created_at, expires_at)
                 VALUES (?1, ?2, ?3, ?4, ?5)",
                params![&family_id, &user_id, &device_id, &now_sql, format_rfc3339_utc(refresh_exp)],
            )
            .is_err()
            || tx
                .execute(
                    "INSERT INTO service_sessions(
                        session_id, family_id, user_id, device_id, access_token_digest, refresh_token_digest,
                        created_at, access_expires_at, refresh_expires_at
                     ) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9)",
                    params![
                        &session_id,
                        &family_id,
                        &user_id,
                        &device_id,
                        access_digest.as_slice(),
                        refresh_digest.as_slice(),
                        &now_sql,
                        format_rfc3339_utc(access_exp),
                        format_rfc3339_utc(refresh_exp),
                    ],
                )
                .is_err()
            || tx
                .execute(
                    "INSERT INTO service_idempotency(
                        user_id, device_id, operation, idempotency_key, request_digest,
                        response_cipher, response_status, created_at, expires_at
                     ) VALUES (?1, ?2, 'establishSession', ?3, ?4, ?5, 201, ?6, ?7)
                     ON CONFLICT(user_id, device_id, operation, idempotency_key) DO UPDATE SET
                        request_digest = excluded.request_digest,
                        response_cipher = excluded.response_cipher,
                        response_status = excluded.response_status,
                        created_at = excluded.created_at,
                        expires_at = excluded.expires_at",
                    params![
                        &user_id,
                        &device_id,
                        &idem_key,
                        req_digest.as_slice(),
                        &idem_cipher,
                        &now_sql,
                        format_rfc3339_utc(now + 24 * 3600),
                    ],
                )
                .is_err()
            || tx.commit().is_err()
        {
            return api_error(StatusCode::INTERNAL_SERVER_ERROR, "internal_error", "commit failed", true);
        }
        resp_bytes
    };

    json_bytes_response(StatusCode::CREATED, resp_bytes, None)
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct RefreshReq {
    refresh_token: String,
}

async fn handle_refresh_session(
    State(srv): State<Arc<Server>>,
    headers: HeaderMap,
    body: Body,
) -> Response {
    let idem_key = match require_idempotency_key(&headers) {
        Ok(k) => k,
        Err(r) => return r,
    };
    let raw = match read_bounded_body(body, MAX_JSON_BODY_BYTES).await {
        Ok(b) => b,
        Err(r) => return r,
    };
    let req = match serde_json::from_slice::<RefreshReq>(&raw) {
        Ok(v) if is_base64url_token(&v.refresh_token, 32, 256) => v,
        _ => {
            return api_error(
                StatusCode::BAD_REQUEST,
                "invalid_request",
                "invalid refresh request",
                false,
            );
        }
    };
    let ref_digest = sha256_bytes(req.refresh_token.as_bytes());
    let req_digest = sha256_bytes(&raw);
    let now = srv.now();

    let found = {
        let Ok(conn) = srv.store.lock() else {
            return api_error(
                StatusCode::INTERNAL_SERVER_ERROR,
                "internal_error",
                "db lock",
                true,
            );
        };
        conn.query_row(
            "SELECT ss.session_id, ss.family_id, ss.user_id, ss.device_id, sf.expires_at, ss.refresh_expires_at,
                    ss.revoked_at, sf.revoked_at, sd.revoked_at, su.disabled_at, ss.replaced_by
             FROM service_sessions ss
             JOIN service_session_families sf ON sf.family_id = ss.family_id
             JOIN service_devices sd ON sd.user_id = ss.user_id AND sd.device_id = ss.device_id
             JOIN service_users su ON su.user_id = ss.user_id
             WHERE ss.refresh_token_digest = ?1",
            params![ref_digest.as_slice()],
            |r| {
                Ok((
                    r.get::<_, String>(0)?,
                    r.get::<_, String>(1)?,
                    r.get::<_, String>(2)?,
                    r.get::<_, String>(3)?,
                    r.get::<_, String>(4)?,
                    r.get::<_, String>(5)?,
                    r.get::<_, Option<String>>(6)?,
                    r.get::<_, Option<String>>(7)?,
                    r.get::<_, Option<String>>(8)?,
                    r.get::<_, Option<String>>(9)?,
                    r.get::<_, Option<String>>(10)?,
                ))
            },
        )
        .optional()
        .unwrap_or(None)
    };
    let Some((
        old_sess_id,
        family_id,
        user_id,
        device_id,
        fam_exp_str,
        ref_exp_str,
        sess_rev,
        fam_rev,
        dev_rev,
        user_dis,
        replaced_by,
    )) = found
    else {
        return api_error(
            StatusCode::UNAUTHORIZED,
            "unauthorized",
            "unknown refresh token",
            false,
        );
    };
    if dev_rev.is_some() || user_dis.is_some() {
        return api_error(
            StatusCode::UNAUTHORIZED,
            "unauthorized",
            "device or user revoked",
            false,
        );
    }

    match srv.check_service_idempotency(
        &user_id,
        &device_id,
        "refreshSession",
        &idem_key,
        &req_digest,
    ) {
        Ok(Some((st, cached))) => return json_bytes_response(st, cached, None),
        Err(StatusCode::CONFLICT) => {
            return api_error(
                StatusCode::CONFLICT,
                "idempotency_conflict",
                "idempotency conflict",
                false,
            );
        }
        _ => {}
    }

    if replaced_by.is_some() || sess_rev.is_some() || fam_rev.is_some() {
        let _ = srv.revoke_session_family(now, &family_id);
        return api_error(
            StatusCode::CONFLICT,
            "replay_detected",
            "refresh token replay revoked session family",
            false,
        );
    }
    let Some(fam_exp) = parse_rfc3339_utc(&fam_exp_str) else {
        return api_error(
            StatusCode::UNAUTHORIZED,
            "unauthorized",
            "session family expired",
            false,
        );
    };
    if fam_exp <= now || parse_rfc3339_utc(&ref_exp_str).is_none_or(|t| t <= now) {
        return api_error(
            StatusCode::UNAUTHORIZED,
            "unauthorized",
            "refresh token expired",
            false,
        );
    }

    let new_sess_id = Uuid::new_v4().to_string();
    let (access_token, access_digest) = random_token_b64url(32);
    let (new_refresh, new_refresh_digest) = random_token_b64url(32);
    let access_exp = (now + ACCESS_TOKEN_TTL_SECS).min(fam_exp);
    let now_sql = format_rfc3339_utc(now);
    let resp_bytes = json!({
        "session_id": new_sess_id,
        "device_id": device_id,
        "access_token": access_token,
        "refresh_token": new_refresh,
        "token_type": "Bearer",
        "expires_in": (access_exp - now).max(1),
        "refresh_expires_in": (fam_exp - now).max(1),
    })
    .to_string()
    .into_bytes();
    let idem_aad = format!("svc-idem:{user_id}:{device_id}:refreshSession:{idem_key}");
    let Ok(idem_cipher) = seal_gcm(
        &srv.cfg.at_rest_master_key,
        idem_aad.as_bytes(),
        &resp_bytes,
    ) else {
        return api_error(
            StatusCode::INTERNAL_SERVER_ERROR,
            "internal_error",
            "seal idempotency",
            true,
        );
    };
    {
        let Ok(mut conn) = srv.store.lock() else {
            return api_error(
                StatusCode::INTERNAL_SERVER_ERROR,
                "internal_error",
                "db lock",
                true,
            );
        };
        let Ok(tx) = conn.transaction() else {
            return api_error(
                StatusCode::INTERNAL_SERVER_ERROR,
                "internal_error",
                "tx",
                true,
            );
        };
        if tx
            .execute(
                "INSERT INTO service_sessions(
                    session_id, family_id, user_id, device_id, access_token_digest, refresh_token_digest,
                    created_at, access_expires_at, refresh_expires_at
                 ) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9)",
                params![
                    &new_sess_id,
                    &family_id,
                    &user_id,
                    &device_id,
                    access_digest.as_slice(),
                    new_refresh_digest.as_slice(),
                    &now_sql,
                    format_rfc3339_utc(access_exp),
                    format_rfc3339_utc(fam_exp),
                ],
            )
            .is_err()
        {
            return api_error(StatusCode::INTERNAL_SERVER_ERROR, "internal_error", "rotate", true);
        }
        let n = tx
            .execute(
                "UPDATE service_sessions SET replaced_by = ?1, revoked_at = ?2
                 WHERE session_id = ?3 AND replaced_by IS NULL AND revoked_at IS NULL",
                params![&new_sess_id, &now_sql, &old_sess_id],
            )
            .unwrap_or(0);
        if n != 1 {
            // Re-check idempotency transactionally before treating concurrent rotation as a replay!
            let idem_row: Option<(Vec<u8>, Vec<u8>, u16)> = tx
                .query_row(
                    "SELECT request_digest, response_cipher, response_status
                     FROM service_idempotency
                     WHERE user_id = ?1 AND device_id = ?2 AND operation = 'refreshSession'
                       AND idempotency_key = ?3 AND expires_at > ?4",
                    params![&user_id, &device_id, &idem_key, &now_sql],
                    |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)),
                )
                .optional()
                .unwrap_or(None);
            drop(tx);
            drop(conn);
            if let Some((stored_digest, cipher, status)) = idem_row {
                if !constant_time_eq(&stored_digest, &req_digest) {
                    return api_error(
                        StatusCode::CONFLICT,
                        "idempotency_conflict",
                        "idempotency conflict",
                        false,
                    );
                }
                if let Ok(plain) =
                    open_gcm(&srv.cfg.at_rest_master_key, idem_aad.as_bytes(), &cipher)
                {
                    let code = StatusCode::from_u16(status).unwrap_or(StatusCode::OK);
                    return json_bytes_response(code, plain, None);
                }
            }
            let _ = srv.revoke_session_family(now, &family_id);
            return api_error(
                StatusCode::CONFLICT,
                "replay_detected",
                "refresh token replay revoked session family",
                false,
            );
        }
        if tx
            .execute(
                "INSERT INTO service_idempotency(
                    user_id, device_id, operation, idempotency_key, request_digest,
                    response_cipher, response_status, created_at, expires_at
                 ) VALUES (?1, ?2, 'refreshSession', ?3, ?4, ?5, 200, ?6, ?7)
                 ON CONFLICT(user_id, device_id, operation, idempotency_key) DO UPDATE SET
                    request_digest = excluded.request_digest,
                    response_cipher = excluded.response_cipher,
                    response_status = excluded.response_status,
                    created_at = excluded.created_at,
                    expires_at = excluded.expires_at",
                params![
                    &user_id,
                    &device_id,
                    &idem_key,
                    req_digest.as_slice(),
                    &idem_cipher,
                    &now_sql,
                    format_rfc3339_utc(now + 24 * 3600),
                ],
            )
            .is_err()
            || tx.commit().is_err()
        {
            return api_error(
                StatusCode::INTERNAL_SERVER_ERROR,
                "internal_error",
                "commit",
                true,
            );
        }
    }

    json_bytes_response(StatusCode::OK, resp_bytes, None)
}

async fn handle_current_session(State(srv): State<Arc<Server>>, headers: HeaderMap) -> Response {
    let Ok(sess) = srv.require_bearer_session(&headers) else {
        return api_error(
            StatusCode::UNAUTHORIZED,
            "unauthorized",
            "invalid session",
            false,
        );
    };
    let mut r = json_response(
        StatusCode::OK,
        json!({
            "session_id": sess.session_id,
            "device_id": sess.device_id,
            "nostr_public_key": sess.nostr_public_key,
            "access_expires_at": format_rfc3339_sec(sess.access_expires_at),
        }),
    );
    r.headers_mut()
        .insert(header::CACHE_CONTROL, HeaderValue::from_static("no-store"));
    r
}

async fn handle_revoke_current_session(
    State(srv): State<Arc<Server>>,
    headers: HeaderMap,
) -> Response {
    let Ok(sess) = srv.require_bearer_session(&headers) else {
        return api_error(
            StatusCode::UNAUTHORIZED,
            "unauthorized",
            "invalid session",
            false,
        );
    };
    if srv
        .revoke_session_family(srv.now(), &sess.family_id)
        .is_err()
    {
        return api_error(
            StatusCode::INTERNAL_SERVER_ERROR,
            "internal_error",
            "revoke failed",
            true,
        );
    }
    StatusCode::NO_CONTENT.into_response()
}

async fn handle_list_devices(
    State(srv): State<Arc<Server>>,
    headers: HeaderMap,
    Query(q): Query<HashMap<String, String>>,
) -> Response {
    let Ok(sess) = srv.require_bearer_session(&headers) else {
        return api_error(
            StatusCode::UNAUTHORIZED,
            "unauthorized",
            "invalid session",
            false,
        );
    };
    let limit: usize = match q.get("limit").map(|s| s.trim()).filter(|s| !s.is_empty()) {
        None => 50,
        Some(raw) => match raw.parse::<usize>() {
            Ok(v) if (1..=100).contains(&v) => v,
            _ => {
                return api_error(
                    StatusCode::BAD_REQUEST,
                    "invalid_request",
                    "limit must be 1..100",
                    false,
                );
            }
        },
    };
    let cursor = match q.get("cursor").map(|s| s.trim()).filter(|s| !s.is_empty()) {
        None => None,
        Some(c) => match srv.decode_device_cursor(&sess.user_id, c) {
            Ok(pair) => Some(pair),
            Err(()) => {
                return api_error(
                    StatusCode::BAD_REQUEST,
                    "invalid_request",
                    "invalid or foreign pagination cursor",
                    false,
                );
            }
        },
    };

    let rows: Vec<(String, String, i64, String, Option<String>)> = {
        let Ok(conn) = srv.store.lock() else {
            return api_error(
                StatusCode::INTERNAL_SERVER_ERROR,
                "internal_error",
                "db lock",
                true,
            );
        };
        let lim = (limit + 1) as i64;
        if let Some((c_created, c_id)) = cursor {
            let Ok(mut stmt) = conn.prepare(
                "SELECT device_id, label, revision, created_at, revoked_at
                 FROM service_devices
                 WHERE user_id = ?1 AND (created_at > ?2 OR (created_at = ?2 AND device_id > ?3))
                 ORDER BY created_at ASC, device_id ASC LIMIT ?4",
            ) else {
                return api_error(
                    StatusCode::INTERNAL_SERVER_ERROR,
                    "internal_error",
                    "query",
                    true,
                );
            };
            stmt.query_map(params![&sess.user_id, &c_created, &c_id, lim], |r| {
                Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?, r.get(4)?))
            })
            .ok()
            .map(|it| it.filter_map(Result::ok).collect())
            .unwrap_or_default()
        } else {
            let Ok(mut stmt) = conn.prepare(
                "SELECT device_id, label, revision, created_at, revoked_at
                 FROM service_devices WHERE user_id = ?1
                 ORDER BY created_at ASC, device_id ASC LIMIT ?2",
            ) else {
                return api_error(
                    StatusCode::INTERNAL_SERVER_ERROR,
                    "internal_error",
                    "query",
                    true,
                );
            };
            stmt.query_map(params![&sess.user_id, lim], |r| {
                Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?, r.get(4)?))
            })
            .ok()
            .map(|it| it.filter_map(Result::ok).collect())
            .unwrap_or_default()
        }
    };

    let has_more = rows.len() > limit;
    let take_rows = if has_more { &rows[..limit] } else { &rows[..] };
    let next_cursor = if has_more {
        let last = &take_rows[limit - 1];
        Value::String(srv.encode_device_cursor(&sess.user_id, &last.3, &last.0))
    } else {
        Value::Null
    };
    let items: Vec<Value> = take_rows
        .iter()
        .map(|(id, label, rev, created, revoked)| {
            let c_fmt = parse_rfc3339_utc(created)
                .map(format_rfc3339_sec)
                .unwrap_or_else(|| created.clone());
            let r_val = revoked
                .as_deref()
                .and_then(parse_rfc3339_utc)
                .map(|t| Value::String(format_rfc3339_sec(t)))
                .unwrap_or(Value::Null);
            json!({
                "device_id": id,
                "label": label,
                "revision": rev,
                "created_at": c_fmt,
                "revoked_at": r_val,
            })
        })
        .collect();
    let mut r = json_response(
        StatusCode::OK,
        json!({"items": items, "next_cursor": next_cursor}),
    );
    r.headers_mut()
        .insert(header::CACHE_CONTROL, HeaderValue::from_static("no-store"));
    r
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct RenameDeviceReq {
    label: String,
}

async fn handle_rename_device(
    State(srv): State<Arc<Server>>,
    Path(target_id): Path<String>,
    headers: HeaderMap,
    body: Body,
) -> Response {
    let Ok(sess) = srv.require_bearer_session(&headers) else {
        return api_error(
            StatusCode::UNAUTHORIZED,
            "unauthorized",
            "invalid session",
            false,
        );
    };
    let expected_rev = match parse_if_match_revision(&headers) {
        Ok(r) => r,
        Err(resp) => return resp,
    };
    let raw = match read_bounded_body(body, MAX_JSON_BODY_BYTES).await {
        Ok(b) => b,
        Err(r) => return r,
    };
    let req = match serde_json::from_slice::<RenameDeviceReq>(&raw) {
        Ok(v)
            if !v.label.trim().is_empty()
                && v.label.len() <= 80
                && !has_control_chars(&v.label) =>
        {
            v
        }
        _ => {
            return api_error(
                StatusCode::BAD_REQUEST,
                "invalid_request",
                "invalid label",
                false,
            );
        }
    };
    if Uuid::parse_str(&target_id).is_err() {
        return api_error(
            StatusCode::NOT_FOUND,
            "not_found",
            "device not found",
            false,
        );
    }
    let clean_label = req.label.trim();
    let Ok(conn) = srv.store.lock() else {
        return api_error(
            StatusCode::INTERNAL_SERVER_ERROR,
            "internal_error",
            "db lock",
            true,
        );
    };
    let row: Option<(i64, String, Option<String>)> = conn
        .query_row(
            "SELECT revision, created_at, revoked_at FROM service_devices WHERE user_id = ?1 AND device_id = ?2",
            params![&sess.user_id, &target_id],
            |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)),
        )
        .optional()
        .unwrap_or(None);
    let Some((cur_rev, created, revoked)) = row else {
        return api_error(
            StatusCode::NOT_FOUND,
            "not_found",
            "device not found",
            false,
        );
    };
    if revoked.is_some() {
        return api_error(
            StatusCode::CONFLICT,
            "device_revoked",
            "cannot rename revoked device",
            false,
        );
    }
    if cur_rev != expected_rev {
        return api_error(
            StatusCode::PRECONDITION_FAILED,
            "stale_revision",
            "ETag revision mismatch",
            false,
        );
    }
    let new_rev = cur_rev + 1;
    let n = conn
        .execute(
            "UPDATE service_devices SET label = ?1, revision = ?2
             WHERE user_id = ?3 AND device_id = ?4 AND revision = ?5 AND revoked_at IS NULL",
            params![
                clean_label,
                new_rev,
                &sess.user_id,
                &target_id,
                expected_rev
            ],
        )
        .unwrap_or(0);
    if n != 1 {
        return api_error(
            StatusCode::PRECONDITION_FAILED,
            "stale_revision",
            "ETag revision mismatch",
            false,
        );
    }
    let c_fmt = parse_rfc3339_utc(&created)
        .map(format_rfc3339_sec)
        .unwrap_or(created);
    let bytes = json!({
        "device_id": target_id,
        "label": clean_label,
        "revision": new_rev,
        "created_at": c_fmt,
        "revoked_at": Value::Null,
    })
    .to_string()
    .into_bytes();
    json_bytes_response(StatusCode::OK, bytes, Some(&format!("\"{new_rev}\"")))
}

async fn handle_revoke_device(
    State(srv): State<Arc<Server>>,
    Path(target_id): Path<String>,
    headers: HeaderMap,
) -> Response {
    let Ok(sess) = srv.require_bearer_session(&headers) else {
        return api_error(
            StatusCode::UNAUTHORIZED,
            "unauthorized",
            "invalid session",
            false,
        );
    };
    if Uuid::parse_str(&target_id).is_err() {
        return api_error(
            StatusCode::NOT_FOUND,
            "not_found",
            "device not found",
            false,
        );
    }
    let now_sql = format_rfc3339_utc(srv.now());
    let Ok(mut conn) = srv.store.lock() else {
        return api_error(
            StatusCode::INTERNAL_SERVER_ERROR,
            "internal_error",
            "db lock",
            true,
        );
    };
    let Ok(tx) = conn.transaction() else {
        return api_error(
            StatusCode::INTERNAL_SERVER_ERROR,
            "internal_error",
            "tx",
            true,
        );
    };
    let n = tx
        .execute(
            "UPDATE service_devices SET revoked_at = COALESCE(revoked_at, ?1)
             WHERE user_id = ?2 AND device_id = ?3",
            params![&now_sql, &sess.user_id, &target_id],
        )
        .unwrap_or(0);
    if n == 0 {
        return api_error(
            StatusCode::NOT_FOUND,
            "not_found",
            "device not found",
            false,
        );
    }
    if tx
        .execute(
            "UPDATE service_session_families SET revoked_at = COALESCE(revoked_at, ?1) WHERE user_id = ?2 AND device_id = ?3",
            params![&now_sql, &sess.user_id, &target_id],
        )
        .is_err()
        || tx
            .execute(
                "UPDATE service_sessions SET revoked_at = COALESCE(revoked_at, ?1) WHERE user_id = ?2 AND device_id = ?3",
                params![&now_sql, &sess.user_id, &target_id],
            )
            .is_err()
        || tx
            .execute(
                "DELETE FROM service_push_subscriptions WHERE user_id = ?1 AND device_id = ?2",
                params![&sess.user_id, &target_id],
            )
            .is_err()
        || tx.commit().is_err()
    {
        return api_error(
            StatusCode::INTERNAL_SERVER_ERROR,
            "internal_error",
            "commit",
            true,
        );
    }
    StatusCode::NO_CONTENT.into_response()
}

#[derive(Deserialize, Serialize, Clone)]
#[serde(deny_unknown_fields)]
struct PrefPayload {
    locale: String,
    theme: String,
    push_preview: String,
}

impl PrefPayload {
    fn is_valid(&self) -> bool {
        matches!(self.locale.as_str(), "zh-CN" | "en")
            && matches!(self.theme.as_str(), "system" | "light" | "dark")
            && matches!(self.push_preview.as_str(), "none" | "count")
    }
}

async fn handle_get_preferences(State(srv): State<Arc<Server>>, headers: HeaderMap) -> Response {
    let Ok(sess) = srv.require_bearer_session(&headers) else {
        return api_error(
            StatusCode::UNAUTHORIZED,
            "unauthorized",
            "invalid session",
            false,
        );
    };
    let Ok(conn) = srv.store.lock() else {
        return api_error(
            StatusCode::INTERNAL_SERVER_ERROR,
            "internal_error",
            "db lock",
            true,
        );
    };
    let row: Option<(String, i64, String)> = conn
        .query_row(
            "SELECT value_json, revision, updated_at FROM service_preferences WHERE user_id = ?1",
            params![&sess.user_id],
            |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)),
        )
        .optional()
        .unwrap_or(None);
    let (val, rev, updated_fmt) = match row {
        None => {
            let def = PrefPayload {
                locale: "zh-CN".to_owned(),
                theme: "system".to_owned(),
                push_preview: "none".to_owned(),
            };
            let now = srv.now();
            let _ = conn.execute(
                "INSERT INTO service_preferences(user_id, value_json, revision, updated_at)
                 VALUES (?1, ?2, 1, ?3) ON CONFLICT(user_id) DO NOTHING",
                params![
                    &sess.user_id,
                    serde_json::to_string(&def).unwrap_or_default(),
                    format_rfc3339_utc(now)
                ],
            );
            (def, 1, format_rfc3339_sec(now))
        }
        Some((vjson, rev, upd)) => {
            let Ok(parsed) = serde_json::from_str::<PrefPayload>(&vjson) else {
                return api_error(
                    StatusCode::INTERNAL_SERVER_ERROR,
                    "internal_error",
                    "decode prefs",
                    false,
                );
            };
            let fmt = parse_rfc3339_utc(&upd)
                .map(format_rfc3339_sec)
                .unwrap_or(upd);
            (parsed, rev, fmt)
        }
    };
    let bytes = json!({
        "value": val,
        "revision": rev,
        "updated_at": updated_fmt,
    })
    .to_string()
    .into_bytes();
    json_bytes_response(StatusCode::OK, bytes, Some(&format!("\"{rev}\"")))
}

async fn handle_put_preferences(
    State(srv): State<Arc<Server>>,
    headers: HeaderMap,
    body: Body,
) -> Response {
    let Ok(sess) = srv.require_bearer_session(&headers) else {
        return api_error(
            StatusCode::UNAUTHORIZED,
            "unauthorized",
            "invalid session",
            false,
        );
    };
    let expected_rev = match parse_if_match_revision(&headers) {
        Ok(r) => r,
        Err(resp) => return resp,
    };
    let raw = match read_bounded_body(body, MAX_JSON_BODY_BYTES).await {
        Ok(b) => b,
        Err(r) => return r,
    };
    let req = match serde_json::from_slice::<PrefPayload>(&raw) {
        Ok(v) if v.is_valid() => v,
        _ => {
            return api_error(
                StatusCode::BAD_REQUEST,
                "invalid_request",
                "invalid preferences",
                false,
            );
        }
    };
    let now = srv.now();
    let val_str = serde_json::to_string(&req).unwrap_or_default();
    let Ok(conn) = srv.store.lock() else {
        return api_error(
            StatusCode::INTERNAL_SERVER_ERROR,
            "internal_error",
            "db lock",
            true,
        );
    };
    let cur: Option<i64> = conn
        .query_row(
            "SELECT revision FROM service_preferences WHERE user_id = ?1",
            params![&sess.user_id],
            |r| r.get(0),
        )
        .optional()
        .unwrap_or(None);
    let new_rev =
        match cur {
            None => {
                if expected_rev != 1 {
                    return api_error(
                        StatusCode::PRECONDITION_FAILED,
                        "stale_revision",
                        "revision mismatch",
                        false,
                    );
                }
                let n = conn
                    .execute(
                        "INSERT INTO service_preferences(user_id, value_json, revision, updated_at)
                     VALUES (?1, ?2, 2, ?3) ON CONFLICT(user_id) DO NOTHING",
                        params![&sess.user_id, &val_str, format_rfc3339_utc(now)],
                    )
                    .unwrap_or(0);
                if n != 1 {
                    return api_error(
                        StatusCode::PRECONDITION_FAILED,
                        "stale_revision",
                        "revision mismatch",
                        false,
                    );
                }
                2
            }
            Some(cur_rev) => {
                if cur_rev != expected_rev {
                    return api_error(
                        StatusCode::PRECONDITION_FAILED,
                        "stale_revision",
                        "revision mismatch",
                        false,
                    );
                }
                let nr = cur_rev + 1;
                let n = conn
                .execute(
                    "UPDATE service_preferences SET value_json = ?1, revision = ?2, updated_at = ?3
                     WHERE user_id = ?4 AND revision = ?5",
                    params![&val_str, nr, format_rfc3339_utc(now), &sess.user_id, expected_rev],
                )
                .unwrap_or(0);
                if n != 1 {
                    return api_error(
                        StatusCode::PRECONDITION_FAILED,
                        "stale_revision",
                        "revision mismatch",
                        false,
                    );
                }
                nr
            }
        };
    let bytes = json!({
        "value": req,
        "revision": new_rev,
        "updated_at": format_rfc3339_sec(now),
    })
    .to_string()
    .into_bytes();
    json_bytes_response(StatusCode::OK, bytes, Some(&format!("\"{new_rev}\"")))
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct RegisterPushReq {
    provider: String,
    token: String,
    consent: bool,
    consented_at: String,
}

async fn handle_register_push(
    State(srv): State<Arc<Server>>,
    Path(target_device): Path<String>,
    headers: HeaderMap,
    body: Body,
) -> Response {
    let Ok(sess) = srv.require_bearer_session(&headers) else {
        return api_error(
            StatusCode::UNAUTHORIZED,
            "unauthorized",
            "invalid session",
            false,
        );
    };
    let idem_key = match require_idempotency_key(&headers) {
        Ok(k) => k,
        Err(r) => return r,
    };
    if target_device != sess.device_id {
        return api_error(
            StatusCode::FORBIDDEN,
            "forbidden",
            "push registration restricted to current owned device",
            false,
        );
    }
    let raw = match read_bounded_body(body, MAX_JSON_BODY_BYTES).await {
        Ok(b) => b,
        Err(r) => return r,
    };
    let now = srv.now();
    let req = match serde_json::from_slice::<RegisterPushReq>(&raw) {
        Ok(v)
            if v.consent
                && is_valid_push_token(
                    &v.provider,
                    &v.token,
                    srv.cfg.allow_insecure_unifiedpush_for_tests,
                )
                && valid_consented_at(&v.consented_at, now) =>
        {
            v
        }
        _ => {
            return api_error(
                StatusCode::BAD_REQUEST,
                "invalid_request",
                "invalid push registration",
                false,
            );
        }
    };
    let req_digest = sha256_bytes(&raw);
    match srv.check_service_idempotency(
        &sess.user_id,
        &sess.device_id,
        "registerPush",
        &idem_key,
        &req_digest,
    ) {
        Ok(Some((st, cached))) => return json_bytes_response(st, cached, None),
        Err(StatusCode::CONFLICT) => {
            return api_error(
                StatusCode::CONFLICT,
                "idempotency_conflict",
                "idempotency conflict",
                false,
            );
        }
        _ => {}
    }

    let sub_id = Uuid::new_v4().to_string();
    let exp = now + 30 * 24 * 3600;
    let aad = format!("push:{}:{}:{}", sess.user_id, sess.device_id, req.provider);
    let Ok(token_cipher) = seal_gcm(
        &srv.cfg.at_rest_master_key,
        aad.as_bytes(),
        req.token.as_bytes(),
    ) else {
        return api_error(
            StatusCode::INTERNAL_SERVER_ERROR,
            "internal_error",
            "encrypt failed",
            true,
        );
    };
    {
        let Ok(conn) = srv.store.lock() else {
            return api_error(
                StatusCode::INTERNAL_SERVER_ERROR,
                "internal_error",
                "db lock",
                true,
            );
        };
        if conn
            .execute(
                "INSERT INTO service_push_subscriptions(
                    subscription_id, user_id, device_id, provider, token_cipher, consented_at, created_at, expires_at
                 ) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8)
                 ON CONFLICT(user_id, device_id, provider) DO UPDATE SET
                    subscription_id = excluded.subscription_id,
                    token_cipher = excluded.token_cipher,
                    consented_at = excluded.consented_at,
                    created_at = excluded.created_at,
                    expires_at = excluded.expires_at",
                params![
                    &sub_id,
                    &sess.user_id,
                    &sess.device_id,
                    &req.provider,
                    token_cipher,
                    &req.consented_at,
                    format_rfc3339_utc(now),
                    format_rfc3339_utc(exp),
                ],
            )
            .is_err()
        {
            return api_error(StatusCode::INTERNAL_SERVER_ERROR, "internal_error", "persist push", true);
        }
    }
    let bytes = json!({
        "subscription_id": sub_id,
        "expires_at": format_rfc3339_sec(exp),
    })
    .to_string()
    .into_bytes();
    srv.store_service_idempotency(
        &sess.user_id,
        &sess.device_id,
        "registerPush",
        &idem_key,
        &req_digest,
        StatusCode::CREATED,
        &bytes,
    );
    json_bytes_response(StatusCode::CREATED, bytes, None)
}

async fn handle_delete_push(
    State(srv): State<Arc<Server>>,
    Path(target_device): Path<String>,
    headers: HeaderMap,
) -> Response {
    let Ok(sess) = srv.require_bearer_session(&headers) else {
        return api_error(
            StatusCode::UNAUTHORIZED,
            "unauthorized",
            "invalid session",
            false,
        );
    };
    if target_device != sess.device_id {
        return api_error(StatusCode::FORBIDDEN, "forbidden", "device mismatch", false);
    }
    if let Ok(conn) = srv.store.lock() {
        let _ = conn.execute(
            "DELETE FROM service_push_subscriptions WHERE user_id = ?1 AND device_id = ?2",
            params![&sess.user_id, &target_device],
        );
    }
    StatusCode::NO_CONTENT.into_response()
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct WakePushReq {
    recipients: Vec<String>,
    #[serde(default)]
    reason: String,
}

async fn handle_wake_push(State(srv): State<Arc<Server>>, req: Request<Body>) -> Response {
    let headers = req.headers().clone();
    let uri = req.uri().clone();
    let method = req.method().as_str().to_owned();
    let raw = match read_bounded_body(req.into_body(), MAX_JSON_BODY_BYTES).await {
        Ok(b) => b,
        Err(r) => return r,
    };
    let Ok(ev) = verify_nip98(
        header_str(&headers, "authorization"),
        &srv.exact_url(&headers, &uri),
        &method,
        &raw,
        srv.now(),
    ) else {
        return api_error(
            StatusCode::UNAUTHORIZED,
            "unauthorized",
            "invalid NIP-98 proof",
            false,
        );
    };
    if srv.record_call_auth_replay(&ev, "wakePush").is_err() {
        return api_error(
            StatusCode::CONFLICT,
            "replay_detected",
            "replayed NIP-98 event",
            false,
        );
    }
    // Require an active registered user (not arbitrary throwaway pubkeys) and enforce
    // per-caller wake quota + constant response to prevent account/device enumeration (Round-3 #9).
    if !srv.is_active_registered_user(&ev.pubkey).unwrap_or(false) {
        return api_error(
            StatusCode::FORBIDDEN,
            "forbidden",
            "active registered account required",
            false,
        );
    }
    if !srv.allow_wake_push_caller(&ev.pubkey) {
        return api_error(
            StatusCode::TOO_MANY_REQUESTS,
            "rate_limited",
            "wake push rate limit exceeded",
            true,
        );
    }
    let payload = match serde_json::from_slice::<WakePushReq>(&raw) {
        Ok(v)
            if !v.recipients.is_empty()
                && v.recipients.len() <= 32
                && matches!(v.reason.trim(), "" | "sync" | "call")
                && v.recipients.iter().all(|pk| is_hex64(pk.trim())) =>
        {
            v
        }
        _ => {
            return api_error(
                StatusCode::BAD_REQUEST,
                "invalid_request",
                "invalid wake push payload",
                false,
            );
        }
    };
    let _ = srv
        .dispatch_wake_push_for_pubkeys(&payload.recipients, payload.reason.trim())
        .await;
    let mut r = json_response(StatusCode::ACCEPTED, json!({"accepted": true}));
    r.headers_mut()
        .insert(header::CACHE_CONTROL, HeaderValue::from_static("no-store"));
    r
}

#[derive(Deserialize, Serialize)]
#[serde(deny_unknown_fields)]
struct DiagCounters {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    sync_failures: Option<i64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    mesh_disconnects: Option<i64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    outbox_expirations: Option<i64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    call_reconnects: Option<i64>,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct DiagnosticsReq {
    consent: bool,
    consented_at: String,
    platform: String,
    app_version: String,
    counters: DiagCounters,
    #[serde(default)]
    error_code: Option<String>,
    #[serde(default)]
    crash_fingerprint: Option<String>,
}

fn valid_diag_error_code(s: &str) -> bool {
    !s.is_empty()
        && s.len() <= 64
        && s.bytes().all(|b| {
            b.is_ascii_lowercase() || b.is_ascii_digit() || matches!(b, b'_' | b'.' | b'-')
        })
}

fn valid_diag_fingerprint(s: &str) -> bool {
    (16..=64).contains(&s.len())
        && s.bytes()
            .all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b))
}

async fn handle_diagnostics_summary(
    State(srv): State<Arc<Server>>,
    req: Request<Body>,
) -> Response {
    let peer_ip = req
        .extensions()
        .get::<ConnectInfo<SocketAddr>>()
        .map(|ci| ci.0.ip())
        .unwrap_or(IpAddr::V4(std::net::Ipv4Addr::LOCALHOST));
    let expected_token = srv.cfg.metrics_bearer_token.trim();
    let bearer_ok = !expected_token.is_empty()
        && req
            .headers()
            .get(header::AUTHORIZATION)
            .and_then(|v| v.to_str().ok())
            .and_then(|s| s.strip_prefix("Bearer "))
            .is_some_and(|tok| constant_time_eq(tok.trim().as_bytes(), expected_token.as_bytes()));
    let trusted_local = peer_ip.is_loopback()
        && (!srv.cfg.trust_forwarded_headers
            || header_str(req.headers(), "x-forwarded-for").is_empty());
    if !trusted_local && !bearer_ok {
        return api_error(
            StatusCode::FORBIDDEN,
            "forbidden",
            "diagnostics summary restricted to loopback or metrics bearer token",
            false,
        );
    }
    let now = srv.now();
    let mut by_platform: HashMap<String, u64> = HashMap::new();
    let mut by_version: HashMap<String, u64> = HashMap::new();
    let mut by_error_code: HashMap<String, u64> = HashMap::new();
    let mut total: u64 = 0;
    if let Ok(conn) = srv.store.lock()
        && let Ok(mut stmt) = conn.prepare(
            "SELECT platform, app_version, counters_json FROM service_diagnostics WHERE expires_at > ?1",
        )
        && let Ok(rows) = stmt.query_map(params![now], |r| {
            Ok((
                r.get::<_, String>(0)?,
                r.get::<_, String>(1)?,
                r.get::<_, String>(2)?,
            ))
        })
    {
        for (platform, version, raw_json) in rows.flatten() {
            total += 1;
            *by_platform.entry(platform).or_insert(0) += 1;
            *by_version.entry(version).or_insert(0) += 1;
            if let Ok(v) = serde_json::from_str::<Value>(&raw_json)
                && let Some(code) = v.get("error_code").and_then(|c| c.as_str())
            {
                *by_error_code.entry(code.to_owned()).or_insert(0) += 1;
            }
        }
    }
    json_response(
        StatusCode::OK,
        json!({
            "total": total,
            "by_platform": by_platform,
            "by_version": by_version,
            "by_error_code": by_error_code,
        }),
    )
}

async fn handle_diagnostics(
    State(srv): State<Arc<Server>>,
    headers: HeaderMap,
    body: Body,
) -> Response {
    let Ok(sess) = srv.require_bearer_session(&headers) else {
        return api_error(
            StatusCode::UNAUTHORIZED,
            "unauthorized",
            "invalid session",
            false,
        );
    };
    let idem_key = match require_idempotency_key(&headers) {
        Ok(k) => k,
        Err(r) => return r,
    };
    let raw = match read_bounded_body(body, MAX_DIAGNOSTICS_BYTES).await {
        Ok(b) => b,
        Err(r) => return r,
    };
    let now = srv.now();
    let req = match serde_json::from_slice::<DiagnosticsReq>(&raw) {
        Ok(v)
            if v.consent
                && valid_consented_at(&v.consented_at, now)
                && matches!(v.platform.as_str(), "ios" | "android" | "web" | "desktop")
                && !v.app_version.trim().is_empty()
                && v.app_version.len() <= 40
                && !has_control_chars(&v.app_version)
                && v.error_code.as_deref().is_none_or(valid_diag_error_code)
                && v.crash_fingerprint
                    .as_deref()
                    .is_none_or(valid_diag_fingerprint)
                && [
                    v.counters.sync_failures,
                    v.counters.mesh_disconnects,
                    v.counters.outbox_expirations,
                    v.counters.call_reconnects,
                ]
                .into_iter()
                .flatten()
                .all(|c| (0..=1_000_000).contains(&c)) =>
        {
            v
        }
        _ => {
            return api_error(
                StatusCode::BAD_REQUEST,
                "invalid_request",
                "diagnostics rejected (strict allowlist)",
                false,
            );
        }
    };
    let req_digest = sha256_bytes(&raw);
    match srv.check_service_idempotency(
        &sess.user_id,
        &sess.device_id,
        "submitDiagnostics",
        &idem_key,
        &req_digest,
    ) {
        Ok(Some((st, cached))) => return json_bytes_response(st, cached, None),
        Err(StatusCode::CONFLICT) => {
            return api_error(
                StatusCode::CONFLICT,
                "idempotency_conflict",
                "idempotency conflict",
                false,
            );
        }
        _ => {}
    }

    let diag_id = Uuid::new_v4().to_string();
    let mut stored_meta = serde_json::to_value(&req.counters).unwrap_or_else(|_| json!({}));
    if let Some(obj) = stored_meta.as_object_mut() {
        if let Some(code) = &req.error_code {
            obj.insert("error_code".to_owned(), json!(code));
        }
        if let Some(fp) = &req.crash_fingerprint {
            obj.insert("crash_fingerprint".to_owned(), json!(fp));
        }
    }
    let counters_json = stored_meta.to_string();
    {
        let Ok(conn) = srv.store.lock() else {
            return api_error(
                StatusCode::INTERNAL_SERVER_ERROR,
                "internal_error",
                "db lock",
                true,
            );
        };
        if conn
            .execute(
                "INSERT INTO service_diagnostics(
                    diagnostic_id, user_id, device_id, platform, app_version, counters_json, consented_at, received_at, expires_at
                 ) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9)",
                params![
                    &diag_id,
                    &sess.user_id,
                    &sess.device_id,
                    &req.platform,
                    req.app_version.trim(),
                    counters_json,
                    &req.consented_at,
                    format_rfc3339_utc(now),
                    format_rfc3339_utc(now + 7 * 24 * 3600),
                ],
            )
            .is_err()
        {
            return api_error(StatusCode::INTERNAL_SERVER_ERROR, "internal_error", "persist diag", true);
        }
    }
    let bytes = json!({"diagnostic_id": diag_id}).to_string().into_bytes();
    srv.store_service_idempotency(
        &sess.user_id,
        &sess.device_id,
        "submitDiagnostics",
        &idem_key,
        &req_digest,
        StatusCode::CREATED,
        &bytes,
    );
    json_bytes_response(StatusCode::CREATED, bytes, None)
}

// === Call Admission Endpoints ===

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct CreateCallReq {
    client_call_id: String,
    invitees: Vec<String>,
    join_capability_digest: String,
    video: bool,
    media_e2ee_required: bool,
    #[serde(default)]
    expires_in: Option<i64>,
}

async fn handle_create_call(State(srv): State<Arc<Server>>, req: Request<Body>) -> Response {
    let headers = req.headers().clone();
    let uri = req.uri().clone();
    let method = req.method().as_str().to_owned();
    let idem_key = match require_idempotency_key(&headers) {
        Ok(k) => k,
        Err(r) => return r,
    };
    let raw = match read_bounded_body(req.into_body(), MAX_JSON_BODY_BYTES).await {
        Ok(b) => b,
        Err(r) => return r,
    };
    let now = srv.now();
    let Ok(ev) = verify_nip98(
        header_str(&headers, "authorization"),
        &srv.exact_url(&headers, &uri),
        &method,
        &raw,
        now,
    ) else {
        return api_error(
            StatusCode::UNAUTHORIZED,
            "unauthorized",
            "invalid NIP-98 proof",
            false,
        );
    };
    let req_digest = sha256_bytes(&raw);
    match srv.check_call_idempotency(&ev.pubkey, "createCall", &idem_key, &req_digest) {
        Ok(Some((st, cached))) => return json_bytes_response(st, cached, Some("\"1\"")),
        Err(StatusCode::CONFLICT) => {
            return api_error(
                StatusCode::CONFLICT,
                "idempotency_conflict",
                "idempotency conflict",
                false,
            );
        }
        _ => {}
    }
    if srv.record_call_auth_replay(&ev, "createCall").is_err() {
        return api_error(
            StatusCode::CONFLICT,
            "replay_detected",
            "replayed NIP-98 event",
            false,
        );
    }
    if srv.is_user_disabled(&ev.pubkey).unwrap_or(true) {
        return api_error(
            StatusCode::FORBIDDEN,
            "forbidden",
            "account is disabled",
            false,
        );
    }
    let payload = match serde_json::from_slice::<CreateCallReq>(&raw) {
        Ok(v) if v.media_e2ee_required && Uuid::parse_str(&v.client_call_id).is_ok() => v,
        _ => {
            return api_error(
                StatusCode::BAD_REQUEST,
                "invalid_request",
                "invalid create call payload",
                false,
            );
        }
    };
    if payload.invitees.is_empty() || payload.invitees.len() > 31 {
        return api_error(
            StatusCode::BAD_REQUEST,
            "invalid_request",
            "invitees must be 1..31",
            false,
        );
    }
    let Ok(cap_digest) = hex::decode(payload.join_capability_digest.trim().to_ascii_lowercase())
    else {
        return api_error(
            StatusCode::BAD_REQUEST,
            "invalid_request",
            "invalid join_capability_digest",
            false,
        );
    };
    if cap_digest.len() != 32 {
        return api_error(
            StatusCode::BAD_REQUEST,
            "invalid_request",
            "invalid join_capability_digest",
            false,
        );
    }
    let ttl_secs = match payload.expires_in {
        None => 3600,
        Some(v) if (60..=28800).contains(&v) => v,
        Some(_) => {
            return api_error(
                StatusCode::BAD_REQUEST,
                "invalid_request",
                "expires_in out of range",
                false,
            );
        }
    };
    let mut seen = HashSet::new();
    let mut clean_invitees = Vec::with_capacity(payload.invitees.len());
    for inv in &payload.invitees {
        let norm = inv.trim().to_ascii_lowercase();
        if !is_hex64(&norm) || !seen.insert(norm.clone()) {
            return api_error(
                StatusCode::BAD_REQUEST,
                "invalid_request",
                "invalid or duplicate invitee",
                false,
            );
        }
        clean_invitees.push(norm);
    }

    let call_id = Uuid::new_v4().to_string();
    let exp = now + ttl_secs;
    let now_sql = format_rfc3339_utc(now);
    let mut resp_invitees: Vec<String> = clean_invitees
        .iter()
        .filter(|pk| **pk != ev.pubkey)
        .cloned()
        .collect();
    resp_invitees.sort();
    if resp_invitees.is_empty() {
        resp_invitees.push(ev.pubkey.clone());
    }
    let resp_bytes = json!({
        "call_id": call_id,
        "owner_public_key": ev.pubkey,
        "invitees": resp_invitees,
        "state": "inviting",
        "revision": 1,
        "key_epoch": 1,
        "expires_at": format_rfc3339_sec(exp),
        "media_e2ee_required": true,
    })
    .to_string()
    .into_bytes();
    let idem_aad = format!("call-idem:{}:createCall:{idem_key}", ev.pubkey);
    let Ok(idem_cipher) = seal_gcm(
        &srv.cfg.at_rest_master_key,
        idem_aad.as_bytes(),
        &resp_bytes,
    ) else {
        return api_error(
            StatusCode::INTERNAL_SERVER_ERROR,
            "internal_error",
            "seal idempotency",
            true,
        );
    };
    {
        let Ok(mut conn) = srv.store.lock() else {
            return api_error(
                StatusCode::INTERNAL_SERVER_ERROR,
                "internal_error",
                "db lock",
                true,
            );
        };
        let Ok(tx) = conn.transaction() else {
            return api_error(
                StatusCode::INTERNAL_SERVER_ERROR,
                "internal_error",
                "tx",
                true,
            );
        };
        let active: i64 = tx
            .query_row(
                "SELECT COUNT(*) FROM call_sessions WHERE owner_public_key = ?1 AND state <> 'ended' AND expires_at > ?2",
                params![&ev.pubkey, &now_sql],
                |r| r.get(0),
            )
            .unwrap_or(0);
        if active >= MAX_ACTIVE_CALLS_PER_OWNER {
            return api_error(
                StatusCode::CONFLICT,
                "capacity_exceeded",
                "maximum active calls per owner reached",
                false,
            );
        }
        if tx
            .execute(
                "INSERT INTO call_sessions(
                    call_id, owner_public_key, client_call_id, join_capability_digest, video,
                    media_e2ee_required, state, revision, key_epoch, created_at, expires_at
                 ) VALUES (?1, ?2, ?3, ?4, ?5, 1, 'inviting', 1, 1, ?6, ?7)",
                params![
                    &call_id,
                    &ev.pubkey,
                    &payload.client_call_id,
                    &cap_digest,
                    i64::from(payload.video),
                    &now_sql,
                    format_rfc3339_utc(exp),
                ],
            )
            .is_err()
        {
            return api_error(
                StatusCode::CONFLICT,
                "idempotency_conflict",
                "duplicate client_call_id",
                false,
            );
        }
        if tx
            .execute(
                "INSERT INTO call_allowlist(call_id, public_key) VALUES (?1, ?2) ON CONFLICT(call_id, public_key) DO NOTHING",
                params![&call_id, &ev.pubkey],
            )
            .is_err()
        {
            return api_error(
                StatusCode::INTERNAL_SERVER_ERROR,
                "internal_error",
                "insert owner allowlist",
                true,
            );
        }
        for inv in &clean_invitees {
            if tx
                .execute(
                    "INSERT INTO call_allowlist(call_id, public_key) VALUES (?1, ?2) ON CONFLICT(call_id, public_key) DO NOTHING",
                    params![&call_id, inv],
                )
                .is_err()
            {
                return api_error(
                    StatusCode::INTERNAL_SERVER_ERROR,
                    "internal_error",
                    "insert invitee allowlist",
                    true,
                );
            }
        }
        let idem_ttl = if ttl_secs > 0 && ttl_secs <= 8 * 3600 {
            ttl_secs
        } else {
            8 * 3600
        };
        if tx
            .execute(
                "INSERT INTO call_idempotency(
                    public_key, operation, idempotency_key, request_digest,
                    response_cipher, response_status, created_at, expires_at
                 ) VALUES (?1, 'createCall', ?2, ?3, ?4, 201, ?5, ?6)
                 ON CONFLICT(public_key, operation, idempotency_key) DO UPDATE SET
                    request_digest = excluded.request_digest,
                    response_cipher = excluded.response_cipher,
                    response_status = excluded.response_status,
                    created_at = excluded.created_at,
                    expires_at = excluded.expires_at",
                params![
                    &ev.pubkey,
                    &idem_key,
                    req_digest.as_slice(),
                    &idem_cipher,
                    &now_sql,
                    format_rfc3339_utc(now + idem_ttl),
                ],
            )
            .is_err()
            || tx.commit().is_err()
        {
            return api_error(
                StatusCode::INTERNAL_SERVER_ERROR,
                "internal_error",
                "commit",
                true,
            );
        }
    }

    let _ = srv
        .dispatch_wake_push_for_pubkeys(&clean_invitees, "call")
        .await;
    json_bytes_response(StatusCode::CREATED, resp_bytes, Some("\"1\""))
}

async fn handle_get_call(
    State(srv): State<Arc<Server>>,
    Path(call_id): Path<String>,
    req: Request<Body>,
) -> Response {
    let headers = req.headers().clone();
    let uri = req.uri().clone();
    let method = req.method().as_str().to_owned();
    let Ok(ev) = verify_nip98(
        header_str(&headers, "authorization"),
        &srv.exact_url(&headers, &uri),
        &method,
        &[],
        srv.now(),
    ) else {
        return api_error(
            StatusCode::UNAUTHORIZED,
            "unauthorized",
            "invalid NIP-98 proof",
            false,
        );
    };
    if srv.is_user_disabled(&ev.pubkey).unwrap_or(true) {
        return api_error(
            StatusCode::FORBIDDEN,
            "forbidden",
            "account is disabled",
            false,
        );
    }
    if Uuid::parse_str(&call_id).is_err() {
        return api_error(
            StatusCode::NOT_FOUND,
            "not_found",
            "call unavailable",
            false,
        );
    }
    let Ok((resp_obj, rev, owner, _, exp_secs)) = srv.load_call_response(&call_id) else {
        return api_error(
            StatusCode::NOT_FOUND,
            "not_found",
            "call unavailable",
            false,
        );
    };
    if exp_secs <= srv.now() {
        return api_error(
            StatusCode::NOT_FOUND,
            "not_found",
            "call unavailable",
            false,
        );
    }
    if ev.pubkey != owner {
        let allowed: bool = srv
            .store
            .lock()
            .ok()
            .and_then(|c| {
                c.query_row(
                    "SELECT 1 FROM call_allowlist WHERE call_id = ?1 AND public_key = ?2 AND revoked_at IS NULL",
                    params![&call_id, &ev.pubkey],
                    |r| r.get::<_, i64>(0),
                )
                .optional()
                .ok()
                .flatten()
            })
            .is_some();
        if !allowed {
            return api_error(
                StatusCode::NOT_FOUND,
                "not_found",
                "call unavailable",
                false,
            );
        }
    }
    json_bytes_response(
        StatusCode::OK,
        resp_obj.to_string().into_bytes(),
        Some(&format!("\"{rev}\"")),
    )
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct UpdateCallReq {
    invitees: Vec<String>,
    join_capability_digest: String,
    key_epoch: i64,
}

async fn handle_update_call(
    State(srv): State<Arc<Server>>,
    Path(call_id): Path<String>,
    req: Request<Body>,
) -> Response {
    let headers = req.headers().clone();
    let uri = req.uri().clone();
    let method = req.method().as_str().to_owned();
    let expected_rev = match parse_if_match_revision(&headers) {
        Ok(r) => r,
        Err(resp) => return resp,
    };
    let raw = match read_bounded_body(req.into_body(), MAX_JSON_BODY_BYTES).await {
        Ok(b) => b,
        Err(r) => return r,
    };
    let now = srv.now();
    let Ok(ev) = verify_nip98(
        header_str(&headers, "authorization"),
        &srv.exact_url(&headers, &uri),
        &method,
        &raw,
        now,
    ) else {
        return api_error(
            StatusCode::UNAUTHORIZED,
            "unauthorized",
            "invalid NIP-98 proof",
            false,
        );
    };
    if srv.record_call_auth_replay(&ev, "updateCall").is_err() {
        return api_error(
            StatusCode::CONFLICT,
            "replay_detected",
            "replayed NIP-98 event",
            false,
        );
    }
    if srv.is_user_disabled(&ev.pubkey).unwrap_or(true) {
        return api_error(
            StatusCode::FORBIDDEN,
            "forbidden",
            "account is disabled",
            false,
        );
    }
    let payload = match serde_json::from_slice::<UpdateCallReq>(&raw) {
        Ok(v) if !v.invitees.is_empty() && v.invitees.len() <= 31 && v.key_epoch >= 2 => v,
        _ => {
            return api_error(
                StatusCode::BAD_REQUEST,
                "invalid_request",
                "invalid update call payload",
                false,
            );
        }
    };
    let Ok(cap_digest) = hex::decode(payload.join_capability_digest.trim().to_ascii_lowercase())
    else {
        return api_error(
            StatusCode::BAD_REQUEST,
            "invalid_request",
            "invalid join_capability_digest",
            false,
        );
    };
    if cap_digest.len() != 32 {
        return api_error(
            StatusCode::BAD_REQUEST,
            "invalid_request",
            "invalid join_capability_digest",
            false,
        );
    }
    if Uuid::parse_str(&call_id).is_err() {
        return api_error(StatusCode::NOT_FOUND, "not_found", "call not found", false);
    }

    let (new_rev, evicted, newly_invited) = {
        let Ok(mut conn) = srv.store.lock() else {
            return api_error(
                StatusCode::INTERNAL_SERVER_ERROR,
                "internal_error",
                "db lock",
                true,
            );
        };
        let row: Option<(String, String, i64, i64, String)> = conn
            .query_row(
                "SELECT owner_public_key, state, revision, key_epoch, expires_at FROM call_sessions WHERE call_id = ?1",
                params![&call_id],
                |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?, r.get(4)?)),
            )
            .optional()
            .unwrap_or(None);
        let Some((owner, state, cur_rev, cur_epoch, exp_str)) = row else {
            return api_error(StatusCode::NOT_FOUND, "not_found", "call not found", false);
        };
        if parse_rfc3339_utc(&exp_str).is_none_or(|t| t <= now) {
            return api_error(StatusCode::NOT_FOUND, "not_found", "call expired", false);
        }
        if ev.pubkey != owner {
            return api_error(
                StatusCode::FORBIDDEN,
                "forbidden",
                "only call owner can update membership",
                false,
            );
        }
        if state == "ended" {
            return api_error(
                StatusCode::CONFLICT,
                "invalid_request",
                "call already ended",
                false,
            );
        }
        if cur_rev != expected_rev {
            return api_error(
                StatusCode::PRECONDITION_FAILED,
                "stale_revision",
                "revision mismatch",
                false,
            );
        }
        if payload.key_epoch <= cur_epoch || payload.key_epoch > cur_epoch + 1024 {
            return api_error(
                StatusCode::BAD_REQUEST,
                "invalid_request",
                "key_epoch must strictly increase within bounded window",
                false,
            );
        }
        let mut seen = HashSet::new();
        let mut new_set = HashSet::from([owner.clone()]);
        for inv in &payload.invitees {
            let norm = inv.trim().to_ascii_lowercase();
            if !is_hex64(&norm) || !seen.insert(norm.clone()) {
                return api_error(
                    StatusCode::BAD_REQUEST,
                    "invalid_request",
                    "invalid or duplicate invitee",
                    false,
                );
            }
            new_set.insert(norm);
        }
        let existing_active: HashSet<String> = conn
            .prepare(
                "SELECT public_key FROM call_allowlist WHERE call_id = ?1 AND revoked_at IS NULL",
            )
            .ok()
            .and_then(|mut s| {
                s.query_map(params![&call_id], |r| r.get::<_, String>(0))
                    .ok()
                    .map(|it| {
                        it.filter_map(Result::ok)
                            .map(|p| p.to_ascii_lowercase())
                            .collect()
                    })
            })
            .unwrap_or_default();
        let newly_invited: Vec<String> = seen
            .iter()
            .filter(|pk| **pk != owner && !existing_active.contains(*pk))
            .cloned()
            .collect();
        let evicted: Vec<String> = conn
            .prepare("SELECT participant_id, public_key FROM call_participants WHERE call_id = ?1 AND disconnected_at IS NULL")
            .ok()
            .and_then(|mut s| {
                s.query_map(params![&call_id], |r| Ok((r.get::<_, String>(0)?, r.get::<_, String>(1)?)))
                    .ok()
                    .map(|it| {
                        it.filter_map(Result::ok)
                            .filter(|(_, pk)| !new_set.contains(&pk.to_ascii_lowercase()))
                            .map(|(pid, _)| pid)
                            .collect::<Vec<String>>()
                    })
            })
            .unwrap_or_default();

        let now_sql = format_rfc3339_utc(now);
        let new_rev = cur_rev + 1;
        let Ok(tx) = conn.transaction() else {
            return api_error(
                StatusCode::INTERNAL_SERVER_ERROR,
                "internal_error",
                "tx",
                true,
            );
        };
        let n = tx
            .execute(
                "UPDATE call_sessions SET join_capability_digest = ?1, key_epoch = ?2, revision = ?3
                 WHERE call_id = ?4 AND revision = ?5 AND state <> 'ended'",
                params![&cap_digest, payload.key_epoch, new_rev, &call_id, expected_rev],
            )
            .unwrap_or(0);
        if n != 1 {
            return api_error(
                StatusCode::PRECONDITION_FAILED,
                "stale_revision",
                "revision mismatch",
                false,
            );
        }
        if tx
            .execute(
                "UPDATE call_allowlist SET revoked_at = ?1 WHERE call_id = ?2 AND public_key <> ?3",
                params![&now_sql, &call_id, &owner],
            )
            .is_err()
        {
            return api_error(
                StatusCode::INTERNAL_SERVER_ERROR,
                "internal_error",
                "revoke allowlist",
                true,
            );
        }
        for pk in &new_set {
            if tx
                .execute(
                    "INSERT INTO call_allowlist(call_id, public_key, revoked_at) VALUES (?1, ?2, NULL)
                     ON CONFLICT(call_id, public_key) DO UPDATE SET revoked_at = NULL",
                    params![&call_id, pk],
                )
                .is_err()
            {
                return api_error(
                    StatusCode::INTERNAL_SERVER_ERROR,
                    "internal_error",
                    "upsert allowlist",
                    true,
                );
            }
        }
        if tx
            .execute(
                "UPDATE call_participants SET disconnected_at = COALESCE(disconnected_at, ?1)
                 WHERE call_id = ?2 AND public_key IN (SELECT public_key FROM call_allowlist WHERE call_id = ?2 AND revoked_at IS NOT NULL)",
                params![&now_sql, &call_id],
            )
            .is_err()
            || tx.commit().is_err()
        {
            return api_error(
                StatusCode::INTERNAL_SERVER_ERROR,
                "internal_error",
                "commit",
                true,
            );
        }
        (new_rev, evicted, newly_invited)
    };

    for pid in evicted {
        srv.kick_livekit_participant(&call_id, &pid).await;
    }
    if !newly_invited.is_empty() {
        let _ = srv
            .dispatch_wake_push_for_pubkeys(&newly_invited, "call")
            .await;
    }
    let Ok((resp_obj, _, _, _, _)) = srv.load_call_response(&call_id) else {
        return api_error(
            StatusCode::INTERNAL_SERVER_ERROR,
            "internal_error",
            "load call",
            true,
        );
    };
    json_bytes_response(
        StatusCode::OK,
        resp_obj.to_string().into_bytes(),
        Some(&format!("\"{new_rev}\"")),
    )
}

async fn handle_end_call(
    State(srv): State<Arc<Server>>,
    Path(call_id): Path<String>,
    req: Request<Body>,
) -> Response {
    let headers = req.headers().clone();
    let uri = req.uri().clone();
    let method = req.method().as_str().to_owned();
    let now = srv.now();
    let Ok(ev) = verify_nip98(
        header_str(&headers, "authorization"),
        &srv.exact_url(&headers, &uri),
        &method,
        &[],
        now,
    ) else {
        return api_error(
            StatusCode::UNAUTHORIZED,
            "unauthorized",
            "invalid NIP-98 proof",
            false,
        );
    };
    if srv.record_call_auth_replay(&ev, "endCall").is_err() {
        return api_error(
            StatusCode::CONFLICT,
            "replay_detected",
            "replayed NIP-98 event",
            false,
        );
    }
    if srv.is_user_disabled(&ev.pubkey).unwrap_or(true) {
        return api_error(
            StatusCode::FORBIDDEN,
            "forbidden",
            "account is disabled",
            false,
        );
    }
    if Uuid::parse_str(&call_id).is_err() {
        return api_error(StatusCode::NOT_FOUND, "not_found", "call not found", false);
    }
    {
        let Ok(mut conn) = srv.store.lock() else {
            return api_error(
                StatusCode::INTERNAL_SERVER_ERROR,
                "internal_error",
                "db lock",
                true,
            );
        };
        let owner: Option<String> = conn
            .query_row(
                "SELECT owner_public_key FROM call_sessions WHERE call_id = ?1",
                params![&call_id],
                |r| r.get(0),
            )
            .optional()
            .unwrap_or(None);
        let Some(owner) = owner else {
            return api_error(StatusCode::NOT_FOUND, "not_found", "call not found", false);
        };
        if ev.pubkey != owner {
            return api_error(StatusCode::FORBIDDEN, "forbidden", "owner only", false);
        }
        let now_sql = format_rfc3339_utc(now);
        let Ok(tx) = conn.transaction() else {
            return api_error(
                StatusCode::INTERNAL_SERVER_ERROR,
                "internal_error",
                "tx",
                true,
            );
        };
        if tx
            .execute(
                "UPDATE call_sessions SET state = 'ended', revision = revision + 1 WHERE call_id = ?1 AND state <> 'ended'",
                params![&call_id],
            )
            .is_err()
            || tx
                .execute(
                    "UPDATE call_participants SET disconnected_at = COALESCE(disconnected_at, ?1) WHERE call_id = ?2",
                    params![&now_sql, &call_id],
                )
                .is_err()
            || tx.commit().is_err()
        {
            return api_error(
                StatusCode::INTERNAL_SERVER_ERROR,
                "internal_error",
                "commit",
                true,
            );
        }
    }
    srv.delete_livekit_room(&call_id).await;
    StatusCode::NO_CONTENT.into_response()
}

#[cfg(test)]
mod ssrf_tests {
    use super::*;

    #[test]
    fn unifiedpush_ssrf_blocks_ipv6_transition_ranges_and_non_443_ports() {
        let blocked_ips = [
            "127.0.0.1",
            "10.0.0.1",
            "100.64.0.1",
            "169.254.169.254",
            "192.0.0.1",
            "198.18.0.1",
            "198.19.255.254",
            "::1",
            "::",
            "::ffff:127.0.0.1",
            "::127.0.0.1",
            "::ffff:0:127.0.0.1",
            "64:ff9b::127.0.0.1",
            "64:ff9b:1::10.0.0.1",
            "2002:7f00:0001::1",
            "2001:0000:4136:e378::1",
            "2001:db8::1",
            "100::1",
            "fc00::1",
            "fe80::1",
        ];
        for raw in blocked_ips {
            let ip: IpAddr = raw.parse().unwrap();
            assert!(
                is_forbidden_ssrf_ip(ip),
                "expected {raw} to be blocked as SSRF target"
            );
        }
        assert!(!is_forbidden_ssrf_ip("93.184.216.34".parse().unwrap()));
        assert!(!is_forbidden_ssrf_ip(
            "2606:2800:220:1:248:1893:25c8:1946".parse().unwrap()
        ));

        assert!(!is_valid_push_token(
            "unifiedpush",
            "https://ntfy.example.org:8443/up_topic_123456",
            false
        ));
        assert!(!is_valid_push_token(
            "unifiedpush",
            "https://[64:ff9b::127.0.0.1]/up_topic_123456",
            false
        ));
        assert!(is_valid_push_token(
            "unifiedpush",
            "https://ntfy.example.org/up_topic_123456",
            false
        ));
        assert!(is_valid_push_token(
            "unifiedpush",
            "https://ntfy.example.org:443/up_topic_123456",
            false
        ));
    }
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct JoinCallReq {
    participant_id: String,
    invitation_capability: String,
    expected_revision: i64,
    media_e2ee_supported: bool,
}

async fn handle_join_call(
    State(srv): State<Arc<Server>>,
    Path(call_id): Path<String>,
    req: Request<Body>,
) -> Response {
    let headers = req.headers().clone();
    let uri = req.uri().clone();
    let method = req.method().as_str().to_owned();
    let idem_key = match require_idempotency_key(&headers) {
        Ok(k) => k,
        Err(r) => return r,
    };
    let raw = match read_bounded_body(req.into_body(), MAX_JSON_BODY_BYTES).await {
        Ok(b) => b,
        Err(r) => return r,
    };
    let now = srv.now();
    let Ok(ev) = verify_nip98(
        header_str(&headers, "authorization"),
        &srv.exact_url(&headers, &uri),
        &method,
        &raw,
        now,
    ) else {
        return api_error(
            StatusCode::UNAUTHORIZED,
            "unauthorized",
            "invalid NIP-98 proof",
            false,
        );
    };
    if Uuid::parse_str(&call_id).is_err() {
        return api_error(StatusCode::NOT_FOUND, "not_found", "call not found", false);
    }
    let Ok((resp_obj, cur_rev, owner, cap_digest, exp_secs)) = srv.load_call_response(&call_id)
    else {
        return api_error(StatusCode::NOT_FOUND, "not_found", "call not found", false);
    };
    if resp_obj["state"] == "ended" || exp_secs <= now {
        return api_error(
            StatusCode::NOT_FOUND,
            "not_found",
            "call ended or expired",
            false,
        );
    }
    if ev.pubkey != owner {
        let allowed = srv
            .store
            .lock()
            .ok()
            .and_then(|c| {
                c.query_row(
                    "SELECT 1 FROM call_allowlist WHERE call_id = ?1 AND public_key = ?2 AND revoked_at IS NULL",
                    params![&call_id, &ev.pubkey],
                    |r| r.get::<_, i64>(0),
                )
                .optional()
                .ok()
                .flatten()
            })
            .is_some();
        if !allowed {
            return api_error(
                StatusCode::FORBIDDEN,
                "forbidden",
                "pubkey not admitted to call",
                false,
            );
        }
    }
    let req_digest = sha256_bytes(&raw);
    let join_op = format!("joinCall:{call_id}:{cur_rev}");
    match srv.check_call_idempotency(&ev.pubkey, &join_op, &idem_key, &req_digest) {
        Ok(Some((st, cached))) => return json_bytes_response(st, cached, None),
        Err(StatusCode::CONFLICT) => {
            return api_error(
                StatusCode::CONFLICT,
                "idempotency_conflict",
                "idempotency conflict",
                false,
            );
        }
        _ => {}
    }
    if srv.record_call_auth_replay(&ev, "joinCall").is_err() {
        return api_error(
            StatusCode::CONFLICT,
            "replay_detected",
            "replayed NIP-98 event",
            false,
        );
    }
    if srv.is_user_disabled(&ev.pubkey).unwrap_or(true) {
        return api_error(
            StatusCode::FORBIDDEN,
            "forbidden",
            "account is disabled",
            false,
        );
    }
    let payload = match serde_json::from_slice::<JoinCallReq>(&raw) {
        Ok(v)
            if v.media_e2ee_supported
                && is_base64url_token(&v.invitation_capability, 43, 43)
                && Uuid::parse_str(&v.participant_id).is_ok() =>
        {
            v
        }
        _ => {
            return api_error(
                StatusCode::BAD_REQUEST,
                "invalid_request",
                "invalid join request",
                false,
            );
        }
    };
    let provided = sha256_bytes(payload.invitation_capability.as_bytes());
    if !constant_time_eq(&provided, &cap_digest) {
        return api_error(
            StatusCode::FORBIDDEN,
            "forbidden",
            "invalid invitation_capability",
            false,
        );
    }
    if payload.expected_revision != cur_rev {
        return api_error(
            StatusCode::PRECONDITION_FAILED,
            "stale_revision",
            "expected_revision mismatch",
            false,
        );
    }
    let key_epoch: i64 = {
        let Ok(mut conn) = srv.store.lock() else {
            return api_error(
                StatusCode::INTERNAL_SERVER_ERROR,
                "internal_error",
                "db lock",
                true,
            );
        };
        let Ok(tx) = conn.transaction() else {
            return api_error(
                StatusCode::INTERNAL_SERVER_ERROR,
                "internal_error",
                "tx",
                true,
            );
        };
        // Re-validate session state, expiry, revision, capability, and allowlist atomically inside tx.
        let sess_row: Option<(String, String, i64, i64, Vec<u8>, String)> = tx
            .query_row(
                "SELECT owner_public_key, state, revision, key_epoch, join_capability_digest, expires_at
                 FROM call_sessions WHERE call_id = ?1",
                params![&call_id],
                |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?, r.get(4)?, r.get(5)?)),
            )
            .optional()
            .unwrap_or(None);
        let Some((tx_owner, tx_state, tx_rev, tx_epoch, tx_cap, tx_exp_str)) = sess_row else {
            return api_error(StatusCode::NOT_FOUND, "not_found", "call not found", false);
        };
        if tx_state == "ended" || parse_rfc3339_utc(&tx_exp_str).is_none_or(|t| t <= now) {
            return api_error(
                StatusCode::NOT_FOUND,
                "not_found",
                "call ended or expired",
                false,
            );
        }
        if tx_rev != payload.expected_revision {
            return api_error(
                StatusCode::PRECONDITION_FAILED,
                "stale_revision",
                "expected_revision mismatch",
                false,
            );
        }
        if !constant_time_eq(&provided, &tx_cap) {
            return api_error(
                StatusCode::FORBIDDEN,
                "forbidden",
                "invalid invitation_capability",
                false,
            );
        }
        if ev.pubkey != tx_owner {
            let allowed: Option<i64> = tx
                .query_row(
                    "SELECT 1 FROM call_allowlist WHERE call_id = ?1 AND public_key = ?2 AND revoked_at IS NULL",
                    params![&call_id, &ev.pubkey],
                    |r| r.get(0),
                )
                .optional()
                .unwrap_or(None);
            if allowed.is_none() {
                return api_error(
                    StatusCode::FORBIDDEN,
                    "forbidden",
                    "pubkey not admitted to call",
                    false,
                );
            }
        }
        let existing_pub: Option<String> = tx
            .query_row(
                "SELECT public_key FROM call_participants WHERE call_id = ?1 AND participant_id = ?2",
                params![&call_id, &payload.participant_id],
                |r| r.get(0),
            )
            .optional()
            .unwrap_or(None);
        if existing_pub.as_deref().is_some_and(|p| p != ev.pubkey) {
            return api_error(
                StatusCode::FORBIDDEN,
                "forbidden",
                "participant_id already bound to another identity",
                false,
            );
        }
        let active_cnt: i64 = tx
            .query_row(
                "SELECT COUNT(*) FROM call_participants WHERE call_id = ?1 AND disconnected_at IS NULL AND participant_id <> ?2",
                params![&call_id, &payload.participant_id],
                |r| r.get(0),
            )
            .unwrap_or(0);
        if active_cnt >= 32 {
            return api_error(
                StatusCode::CONFLICT,
                "capacity_exceeded",
                "maximum 32 active call participants",
                false,
            );
        }
        if tx
            .execute(
                "INSERT INTO call_participants(call_id, participant_id, public_key, joined_at, disconnected_at)
                 VALUES (?1, ?2, ?3, ?4, NULL)
                 ON CONFLICT(call_id, participant_id) DO UPDATE SET disconnected_at = NULL",
                params![&call_id, &payload.participant_id, &ev.pubkey, format_rfc3339_utc(now)],
            )
            .is_err()
            || tx
                .execute(
                    "UPDATE call_sessions SET state = 'active' WHERE call_id = ?1 AND state = 'inviting'",
                    params![&call_id],
                )
                .is_err()
            || tx.commit().is_err()
        {
            return api_error(
                StatusCode::INTERNAL_SERVER_ERROR,
                "internal_error",
                "commit",
                true,
            );
        }
        tx_epoch
    };
    let Ok(jwt) = mint_livekit_jwt(
        &srv.cfg.livekit_api_key,
        &srv.cfg.livekit_secret,
        &call_id,
        &payload.participant_id,
        60,
        now,
    ) else {
        return api_error(
            StatusCode::SERVICE_UNAVAILABLE,
            "unavailable",
            "mint SFU grant failed",
            true,
        );
    };
    let grant_bytes = json!({
        "participant_id": payload.participant_id,
        "sfu_url": srv.cfg.sfu_url,
        "jwt": jwt,
        "expires_in": 60,
        "key_epoch": key_epoch,
        "media_e2ee_required": true,
    })
    .to_string()
    .into_bytes();
    srv.store_call_idempotency(
        &ev.pubkey,
        &join_op,
        &idem_key,
        &req_digest,
        StatusCode::OK,
        &grant_bytes,
        55,
    );
    json_bytes_response(StatusCode::OK, grant_bytes, None)
}

async fn handle_leave_call(
    State(srv): State<Arc<Server>>,
    Path((call_id, part_id)): Path<(String, String)>,
    req: Request<Body>,
) -> Response {
    let headers = req.headers().clone();
    let uri = req.uri().clone();
    let method = req.method().as_str().to_owned();
    let now = srv.now();
    let Ok(ev) = verify_nip98(
        header_str(&headers, "authorization"),
        &srv.exact_url(&headers, &uri),
        &method,
        &[],
        now,
    ) else {
        return api_error(
            StatusCode::UNAUTHORIZED,
            "unauthorized",
            "invalid NIP-98 proof",
            false,
        );
    };
    if srv.record_call_auth_replay(&ev, "leaveCall").is_err() {
        return api_error(
            StatusCode::CONFLICT,
            "replay_detected",
            "replayed NIP-98 event",
            false,
        );
    }
    if srv.is_user_disabled(&ev.pubkey).unwrap_or(true) {
        return api_error(
            StatusCode::FORBIDDEN,
            "forbidden",
            "account is disabled",
            false,
        );
    }
    if Uuid::parse_str(&call_id).is_err() || Uuid::parse_str(&part_id).is_err() {
        return api_error(
            StatusCode::NOT_FOUND,
            "not_found",
            "participant not found",
            false,
        );
    }
    {
        let Ok(conn) = srv.store.lock() else {
            return api_error(
                StatusCode::INTERNAL_SERVER_ERROR,
                "internal_error",
                "db lock",
                true,
            );
        };
        let bound: Option<String> = conn
            .query_row(
                "SELECT public_key FROM call_participants WHERE call_id = ?1 AND participant_id = ?2",
                params![&call_id, &part_id],
                |r| r.get(0),
            )
            .optional()
            .unwrap_or(None);
        let Some(bound) = bound else {
            return api_error(
                StatusCode::NOT_FOUND,
                "not_found",
                "participant not found",
                false,
            );
        };
        if bound != ev.pubkey {
            return api_error(
                StatusCode::FORBIDDEN,
                "forbidden",
                "identity mismatch",
                false,
            );
        }
        if conn
            .execute(
                "UPDATE call_participants SET disconnected_at = COALESCE(disconnected_at, ?1)
                 WHERE call_id = ?2 AND participant_id = ?3",
                params![format_rfc3339_utc(now), &call_id, &part_id],
            )
            .is_err()
        {
            return api_error(
                StatusCode::INTERNAL_SERVER_ERROR,
                "internal_error",
                "leave update failed",
                true,
            );
        }
    }
    srv.kick_livekit_participant(&call_id, &part_id).await;
    StatusCode::NO_CONTENT.into_response()
}

// === Blossom Ciphertext Media Endpoints (BUD-01 / BUD-02 / BUD-06 / BUD-11) ===

// RelayChat's optional BUD-06 extension: HEAD /upload with the full ciphertext
// X-SHA-256 and X-Content-Length advertises X-RelayChat-Chunk-Size and the next
// Upload-Offset. PUT /upload repeats both full-object headers and includes
// Upload-Offset + X-Chunk-SHA256. A 204 acknowledges the next offset; only 200
// with a blob descriptor commits a completed upload. Ordinary PUT is unchanged.
async fn handle_blossom_preflight(State(srv): State<Arc<Server>>, headers: HeaderMap) -> Response {
    let x_sha = header_str(&headers, "x-sha-256")
        .trim()
        .to_ascii_lowercase();
    if !is_hex64(&x_sha) {
        return Response::builder()
            .status(StatusCode::BAD_REQUEST)
            .header("x-reason", "Missing or invalid X-SHA-256")
            .body(Body::empty())
            .unwrap();
    }
    let cl_str = header_str(&headers, "x-content-length").trim();
    if !cl_str.is_empty() {
        match cl_str.parse::<usize>() {
            Ok(cl) if cl > 0 && cl <= MAX_BLOSSOM_BLOB_BYTES => {}
            Ok(cl) if cl > MAX_BLOSSOM_BLOB_BYTES => {
                return Response::builder()
                    .status(StatusCode::PAYLOAD_TOO_LARGE)
                    .header("x-reason", "Oversized X-Content-Length")
                    .body(Body::empty())
                    .unwrap();
            }
            _ => {
                return Response::builder()
                    .status(StatusCode::BAD_REQUEST)
                    .header("x-reason", "Invalid X-Content-Length")
                    .body(Body::empty())
                    .unwrap();
            }
        }
    }
    let Ok(ev) = verify_bud11(
        header_str(&headers, "authorization"),
        "upload",
        &srv.server_origin(&headers),
        &x_sha,
        srv.now(),
    ) else {
        return Response::builder()
            .status(StatusCode::UNAUTHORIZED)
            .header("x-reason", "Unauthorized BUD-11 proof")
            .body(Body::empty())
            .unwrap();
    };
    if srv.is_user_disabled(&ev.pubkey).unwrap_or(true) {
        return Response::builder()
            .status(StatusCode::FORBIDDEN)
            .header("x-reason", "Account is disabled")
            .body(Body::empty())
            .unwrap();
    }
    if let Ok(total) = cl_str.parse::<usize>()
        && total > UPLOAD_CHUNK
    {
        // A dropped final response must not require a second complete PUT.
        // Do not reveal a matching blob belonging only to another uploader.
        let committed = tokio::fs::symlink_metadata(srv.cfg.blob_dir.join(&x_sha))
            .await
            .is_ok_and(|m| m.is_file() && m.len() == total as u64)
            && srv.store.lock().is_ok_and(|conn| {
                conn.query_row(
                    "SELECT 1 FROM blossom_blob_owners WHERE sha256 = ?1 AND uploader_pubkey = ?2",
                    params![&x_sha, &ev.pubkey],
                    |_| Ok(()),
                )
                .is_ok()
            });
        let offset = if committed {
            total
        } else {
            let path = srv.partial_path(&ev.pubkey, &x_sha, total);
            tokio::fs::symlink_metadata(path)
                .await
                .ok()
                .filter(|m| m.is_file() && m.len() < total as u64)
                .map_or(0, |m| m.len() as usize / UPLOAD_CHUNK * UPLOAD_CHUNK)
        };
        return Response::builder()
            .header("x-relaychat-chunk-size", UPLOAD_CHUNK)
            .header("upload-offset", offset)
            .header("x-sha-256", x_sha)
            .header(header::CACHE_CONTROL, "private, no-store")
            .body(Body::empty())
            .unwrap();
    }
    StatusCode::OK.into_response()
}

async fn handle_blossom_upload_root(
    State(srv): State<Arc<Server>>,
    headers: HeaderMap,
    body: Body,
) -> Response {
    blossom_upload_inner(srv, String::new(), headers, body).await
}

async fn handle_blossom_upload_sha(
    State(srv): State<Arc<Server>>,
    Path(sha): Path<String>,
    headers: HeaderMap,
    body: Body,
) -> Response {
    blossom_upload_inner(srv, sha, headers, body).await
}

async fn blossom_upload_inner(
    srv: Arc<Server>,
    raw_path_sha: String,
    headers: HeaderMap,
    body: Body,
) -> Response {
    let mut path_sha = raw_path_sha.trim().to_ascii_lowercase();
    if let Some((head, _)) = path_sha.split_once('.') {
        path_sha = head.to_owned();
    }
    if !path_sha.is_empty() && !is_hex64(&path_sha) {
        return api_error(
            StatusCode::BAD_REQUEST,
            "invalid_request",
            "invalid sha256 path parameter",
            false,
        );
    }
    let x_header = header_str(&headers, "x-sha-256")
        .trim()
        .to_ascii_lowercase();
    if !path_sha.is_empty() && !x_header.is_empty() && path_sha != x_header {
        return api_error(
            StatusCode::BAD_REQUEST,
            "invalid_request",
            "path sha256 does not match X-SHA-256",
            false,
        );
    }
    let expected_sha = if !x_header.is_empty() {
        x_header.as_str()
    } else {
        path_sha.as_str()
    };
    let x_cl = header_str(&headers, "x-content-length").trim();
    let expected_cl: Option<usize> = if !x_cl.is_empty() {
        match x_cl.parse::<usize>() {
            Ok(cl) if cl > 0 && cl <= MAX_BLOSSOM_BLOB_BYTES => Some(cl),
            Ok(cl) if cl > MAX_BLOSSOM_BLOB_BYTES => {
                return api_error(
                    StatusCode::PAYLOAD_TOO_LARGE,
                    "payload_too_large",
                    "X-Content-Length exceeds maximum blob size",
                    false,
                );
            }
            _ => {
                return api_error(
                    StatusCode::BAD_REQUEST,
                    "invalid_request",
                    "invalid X-Content-Length",
                    false,
                );
            }
        }
    } else {
        None
    };
    let origin = srv.server_origin(&headers);
    let now = srv.now();
    let Ok(ev) = verify_bud11(
        header_str(&headers, "authorization"),
        "upload",
        &origin,
        expected_sha,
        now,
    ) else {
        return api_error(
            StatusCode::UNAUTHORIZED,
            "unauthorized",
            "invalid BUD-11 upload authorization",
            false,
        );
    };
    if srv.is_user_disabled(&ev.pubkey).unwrap_or(true) {
        return api_error(
            StatusCode::FORBIDDEN,
            "forbidden",
            "account is disabled",
            false,
        );
    }
    if headers.contains_key("upload-offset") || headers.contains_key("x-chunk-sha256") {
        let (Some(total), Ok(offset)) = (
            expected_cl,
            header_str(&headers, "upload-offset").parse::<usize>(),
        ) else {
            return StatusCode::BAD_REQUEST.into_response();
        };
        if !is_hex64(expected_sha)
            || total <= UPLOAD_CHUNK
            || offset >= total
            || !offset.is_multiple_of(UPLOAD_CHUNK)
        {
            return StatusCode::BAD_REQUEST.into_response();
        }
        let length = UPLOAD_CHUNK.min(total - offset);
        let chunk = match read_bounded_body(body, length).await {
            Ok(bytes) if bytes.len() == length => bytes,
            Ok(_) => return StatusCode::BAD_REQUEST.into_response(),
            Err(r) => return r,
        };
        if sha256_hex(&chunk) != header_str(&headers, "x-chunk-sha256") {
            return StatusCode::UNPROCESSABLE_ENTITY.into_response();
        }
        let sha = expected_sha.to_owned();
        return tokio::task::spawn_blocking(move || {
            append_chunk(&srv, &ev.pubkey, &sha, total, offset, &chunk, &headers)
                .unwrap_or_else(|_| StatusCode::INTERNAL_SERVER_ERROR.into_response())
        })
        .await
        .unwrap_or_else(|_| StatusCode::INTERNAL_SERVER_ERROR.into_response());
    }
    let raw = match read_bounded_body(body, MAX_BLOSSOM_BLOB_BYTES).await {
        Ok(b) => b,
        Err(r) => return r,
    };
    if raw.is_empty() {
        return api_error(
            StatusCode::BAD_REQUEST,
            "invalid_request",
            "empty blob",
            false,
        );
    }
    if let Some(cl) = expected_cl
        && raw.len() != cl
    {
        return api_error(
            StatusCode::BAD_REQUEST,
            "invalid_request",
            "X-Content-Length does not match uploaded body size",
            false,
        );
    }
    let actual_sha = sha256_hex(&raw);
    if (!x_header.is_empty() && actual_sha != x_header)
        || (!path_sha.is_empty() && actual_sha != path_sha)
    {
        return api_error(
            StatusCode::BAD_REQUEST,
            "invalid_request",
            "SHA-256 mismatch with uploaded ciphertext",
            false,
        );
    }
    if verify_bud11(
        header_str(&headers, "authorization"),
        "upload",
        &origin,
        &actual_sha,
        now,
    )
    .is_err()
    {
        return api_error(
            StatusCode::UNAUTHORIZED,
            "unauthorized",
            "BUD-11 x tag does not match uploaded blob SHA-256",
            false,
        );
    }
    let tmp_path = srv.cfg.blob_dir.join(format!(".upload-{}", Uuid::new_v4()));
    let write_res: std::io::Result<()> = async {
        let mut opts = tokio::fs::OpenOptions::new();
        opts.write(true).create_new(true);
        #[cfg(unix)]
        opts.mode(0o600);
        let mut f = opts.open(&tmp_path).await?;
        f.write_all(&raw).await?;
        f.flush().await
    }
    .await;
    if write_res.is_err() {
        let _ = tokio::fs::remove_file(&tmp_path).await;
        return api_error(
            StatusCode::INTERNAL_SERVER_ERROR,
            "internal_error",
            "write blob failed",
            true,
        );
    }
    commit_blob(&srv, &ev.pubkey, &actual_sha, raw.len(), tmp_path, &headers)
}

fn append_chunk(
    srv: &Server,
    owner: &str,
    sha: &str,
    total: usize,
    offset: usize,
    chunk: &[u8],
    headers: &HeaderMap,
) -> std::io::Result<Response> {
    use sha2::Digest;
    use std::io::{Seek, Write};

    let _guard = srv
        .partial_mu
        .lock()
        .map_err(|_| std::io::Error::other("partial lock"))?;
    let path = srv.partial_path(owner, sha, total);
    let mut opts = std::fs::OpenOptions::new();
    opts.read(true).write(true);
    if offset == 0 {
        if !srv.prune_partials(owner)? && !path.try_exists()? {
            return Ok(StatusCode::INSUFFICIENT_STORAGE.into_response());
        }
        opts.create(true);
        #[cfg(unix)]
        {
            use std::os::unix::fs::OpenOptionsExt;
            opts.mode(0o600);
        }
    }
    let mut f = match opts.open(&path) {
        Ok(f) => f,
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => {
            return Ok(StatusCode::CONFLICT.into_response());
        }
        Err(e) => return Err(e),
    };
    // A crash may leave a torn chunk or a full but uncommitted blob.
    let len = f.metadata()?.len() as usize;
    let confirmed = if len >= total {
        0
    } else {
        len / UPLOAD_CHUNK * UPLOAD_CHUNK
    };
    if offset != confirmed {
        return Ok(StatusCode::CONFLICT.into_response());
    }
    f.set_len(offset as u64)?;
    f.seek(std::io::SeekFrom::End(0))?;
    f.write_all(chunk)?;
    f.sync_data()?;
    let next = offset + chunk.len();
    if next < total {
        return Ok(Response::builder()
            .status(StatusCode::NO_CONTENT)
            .header("upload-offset", next)
            .body(Body::empty())
            .unwrap());
    }
    f.rewind()?;
    let mut hash = Sha256::new();
    let size = std::io::copy(&mut f, &mut hash)?;
    drop(f);
    if size != total as u64 || hex::encode(hash.finalize()) != sha {
        std::fs::remove_file(path)?;
        return Ok(StatusCode::UNPROCESSABLE_ENTITY.into_response());
    }
    Ok(commit_blob(srv, owner, sha, total, path, headers))
}

fn commit_blob(
    srv: &Server,
    owner: &str,
    actual_sha: &str,
    size: usize,
    tmp_path: PathBuf,
    headers: &HeaderMap,
) -> Response {
    let Ok(dest) = srv.blob_file_path(actual_sha) else {
        return StatusCode::BAD_REQUEST.into_response();
    };
    let now = srv.now();
    let origin = srv.server_origin(headers);
    let raw_mime = header_str(headers, "content-type").trim();
    let mime = if raw_mime.is_empty() || raw_mime.len() > 128 || has_control_chars(raw_mime) {
        "application/octet-stream"
    } else {
        raw_mime
    };

    {
        let Ok(_guard) = srv.blob_mu.lock() else {
            let _ = std::fs::remove_file(&tmp_path);
            return api_error(
                StatusCode::INTERNAL_SERVER_ERROR,
                "internal_error",
                "blob lock",
                true,
            );
        };
        let existed_before = std::fs::symlink_metadata(&dest).is_ok();
        if std::fs::rename(&tmp_path, &dest).is_err() {
            let _ = std::fs::remove_file(&tmp_path);
            return api_error(
                StatusCode::INTERNAL_SERVER_ERROR,
                "internal_error",
                "commit blob failed",
                true,
            );
        }
        let db_res: Result<(), ()> = (|| {
            let mut conn = srv.store.lock().map_err(|_| ())?;
            let tx = conn.transaction().map_err(|_| ())?;
            tx.execute(
                "INSERT INTO blossom_blobs(sha256, uploader_pubkey, size_bytes, mime_type, uploaded_unix)
                 VALUES (?1, ?2, ?3, ?4, ?5) ON CONFLICT(sha256) DO NOTHING",
                params![actual_sha, owner, size as i64, mime, now],
            )
            .map_err(|_| ())?;
            tx.execute(
                "INSERT INTO blossom_blob_owners(sha256, uploader_pubkey, uploaded_unix)
                 VALUES (?1, ?2, ?3)
                 ON CONFLICT(sha256, uploader_pubkey) DO UPDATE SET uploaded_unix = excluded.uploaded_unix",
                params![actual_sha, owner, now],
            )
            .map_err(|_| ())?;
            tx.commit().map_err(|_| ())
        })();
        if db_res.is_err() {
            if !existed_before {
                let _ = std::fs::remove_file(&dest);
            }
            return api_error(
                StatusCode::INTERNAL_SERVER_ERROR,
                "internal_error",
                "record blob failed",
                true,
            );
        }
    }

    json_response(
        StatusCode::OK,
        json!({
            "url": format!("{origin}/{actual_sha}"),
            "sha256": actual_sha,
            "size": size,
            "type": "application/octet-stream",
            "uploaded": now,
        }),
    )
}

fn parse_single_byte_range(hdr: &str, total: usize) -> Option<(usize, usize)> {
    let spec = hdr.trim().strip_prefix("bytes=")?;
    if spec.contains(',') || total == 0 {
        return None;
    }
    let (s, e) = spec.split_once('-')?;
    if s.is_empty() {
        let suffix: usize = e.parse().ok()?;
        if suffix == 0 {
            return None;
        }
        let start = total.saturating_sub(suffix);
        return Some((start, total - 1));
    }
    let start: usize = s.parse().ok()?;
    if start >= total {
        return None;
    }
    let end = if e.is_empty() {
        total - 1
    } else {
        e.parse::<usize>().ok()?.min(total - 1)
    };
    if end < start {
        return None;
    }
    Some((start, end))
}

async fn handle_blossom_get(
    State(srv): State<Arc<Server>>,
    Path(raw_param): Path<String>,
    method: Method,
    headers: HeaderMap,
) -> Response {
    let mut sha = raw_param.trim().to_ascii_lowercase();
    if let Some((head, _)) = sha.split_once('.') {
        sha = head.to_owned();
    }
    if !is_hex64(&sha) {
        return api_error(StatusCode::NOT_FOUND, "not_found", "not found", false);
    }
    let auth = header_str(&headers, "authorization").trim();
    if !auth.is_empty()
        && verify_bud11(auth, "get", &srv.server_origin(&headers), &sha, srv.now()).is_err()
    {
        return api_error(
            StatusCode::UNAUTHORIZED,
            "unauthorized",
            "invalid BUD-11 get proof",
            false,
        );
    }
    let Ok(p) = srv.blob_file_path(&sha) else {
        return api_error(StatusCode::NOT_FOUND, "not_found", "blob not found", false);
    };
    let Ok(meta) = tokio::fs::symlink_metadata(&p).await else {
        return api_error(StatusCode::NOT_FOUND, "not_found", "blob not found", false);
    };
    if !meta.file_type().is_file() {
        return api_error(StatusCode::NOT_FOUND, "not_found", "blob not found", false);
    }
    let total = meta.len() as usize;
    let cache = if !auth.is_empty() {
        "private, no-store"
    } else {
        "public, max-age=31536000, immutable"
    };
    let range_hdr = header_str(&headers, "range");
    if !range_hdr.is_empty() {
        let Some((start, end)) = parse_single_byte_range(range_hdr, total) else {
            return Response::builder()
                .status(StatusCode::RANGE_NOT_SATISFIABLE)
                .header(header::CONTENT_RANGE, format!("bytes */{total}"))
                .body(Body::empty())
                .unwrap();
        };
        let len = end - start + 1;
        let body = if method == Method::HEAD {
            Body::empty()
        } else {
            let Ok(mut f) = tokio::fs::File::open(&p).await else {
                return api_error(StatusCode::NOT_FOUND, "not_found", "blob not found", false);
            };
            if f.seek(std::io::SeekFrom::Start(start as u64))
                .await
                .is_err()
            {
                return api_error(
                    StatusCode::INTERNAL_SERVER_ERROR,
                    "internal_error",
                    "seek failed",
                    true,
                );
            }
            Body::from_stream(ReaderStream::new(f.take(len as u64)))
        };
        return Response::builder()
            .status(StatusCode::PARTIAL_CONTENT)
            .header(header::CONTENT_TYPE, "application/octet-stream")
            .header(
                header::CONTENT_DISPOSITION,
                format!("attachment; filename=\"{sha}.bin\""),
            )
            .header(header::ACCEPT_RANGES, "bytes")
            .header(
                header::CONTENT_RANGE,
                format!("bytes {start}-{end}/{total}"),
            )
            .header(header::CONTENT_LENGTH, len.to_string())
            .header(header::CACHE_CONTROL, cache)
            .header(header::ETAG, format!("\"{sha}\""))
            .body(body)
            .unwrap();
    }
    let body = if method == Method::HEAD {
        Body::empty()
    } else {
        let Ok(f) = tokio::fs::File::open(&p).await else {
            return api_error(StatusCode::NOT_FOUND, "not_found", "blob not found", false);
        };
        Body::from_stream(ReaderStream::new(f))
    };
    Response::builder()
        .status(StatusCode::OK)
        .header(header::CONTENT_TYPE, "application/octet-stream")
        .header(
            header::CONTENT_DISPOSITION,
            format!("attachment; filename=\"{sha}.bin\""),
        )
        .header(header::ACCEPT_RANGES, "bytes")
        .header(header::CONTENT_LENGTH, total.to_string())
        .header(header::CACHE_CONTROL, cache)
        .header(header::ETAG, format!("\"{sha}\""))
        .body(body)
        .unwrap()
}

async fn handle_blossom_list(
    State(srv): State<Arc<Server>>,
    Path(raw_pub): Path<String>,
    headers: HeaderMap,
    Query(q): Query<HashMap<String, String>>,
) -> Response {
    let pub_param = raw_pub.trim().to_ascii_lowercase();
    if !is_hex64(&pub_param) {
        return api_error(
            StatusCode::BAD_REQUEST,
            "invalid_request",
            "invalid pubkey",
            false,
        );
    }
    let auth = header_str(&headers, "authorization").trim();
    if srv.cfg.require_auth_for_blossom_list && auth.is_empty() {
        return api_error(
            StatusCode::UNAUTHORIZED,
            "unauthorized",
            "BUD-11 list authorization required",
            false,
        );
    }
    if !auth.is_empty() {
        let Ok(ev) = verify_bud11(auth, "list", &srv.server_origin(&headers), "", srv.now()) else {
            return api_error(
                StatusCode::UNAUTHORIZED,
                "unauthorized",
                "invalid BUD-11 list proof",
                false,
            );
        };
        if ev.pubkey != pub_param {
            return api_error(
                StatusCode::FORBIDDEN,
                "forbidden",
                "BUD-11 list pubkey mismatch",
                false,
            );
        }
    }
    let since_unix: i64 = match q.get("since").map(|s| s.trim()).filter(|s| !s.is_empty()) {
        None => 0,
        Some(v) => match v.parse::<i64>() {
            Ok(n) if n >= 0 => n,
            _ => {
                return api_error(
                    StatusCode::BAD_REQUEST,
                    "invalid_request",
                    "invalid since",
                    false,
                );
            }
        },
    };
    let until_unix: i64 = match q.get("until").map(|s| s.trim()).filter(|s| !s.is_empty()) {
        None => i64::MAX / 2,
        Some(v) => match v.parse::<i64>() {
            Ok(n) if n >= 0 => n,
            _ => {
                return api_error(
                    StatusCode::BAD_REQUEST,
                    "invalid_request",
                    "invalid until",
                    false,
                );
            }
        },
    };
    if since_unix > until_unix {
        return api_error(
            StatusCode::BAD_REQUEST,
            "invalid_request",
            "since must not exceed until",
            false,
        );
    }
    let limit: i64 = match q.get("limit").map(|s| s.trim()).filter(|s| !s.is_empty()) {
        None => 200,
        Some(v) => match v.parse::<i64>() {
            Ok(n) if (1..=1000).contains(&n) => n,
            _ => {
                return api_error(
                    StatusCode::BAD_REQUEST,
                    "invalid_request",
                    "limit must be 1..1000",
                    false,
                );
            }
        },
    };

    let origin = srv.server_origin(&headers);
    let Ok(conn) = srv.store.lock() else {
        return api_error(
            StatusCode::INTERNAL_SERVER_ERROR,
            "internal_error",
            "db lock",
            true,
        );
    };
    let Ok(mut stmt) = conn.prepare(
        "SELECT b.sha256, b.size_bytes, o.uploaded_unix
         FROM blossom_blob_owners o
         JOIN blossom_blobs b ON b.sha256 = o.sha256
         WHERE o.uploader_pubkey = ?1 AND o.uploaded_unix >= ?2 AND o.uploaded_unix <= ?3
         ORDER BY o.uploaded_unix DESC, b.sha256 ASC
         LIMIT ?4",
    ) else {
        return api_error(
            StatusCode::INTERNAL_SERVER_ERROR,
            "internal_error",
            "query blobs",
            true,
        );
    };
    let items: Vec<Value> = stmt
        .query_map(params![&pub_param, since_unix, until_unix, limit], |r| {
            let sha: String = r.get(0)?;
            let size: i64 = r.get(1)?;
            let uploaded: i64 = r.get(2)?;
            Ok(json!({
                "url": format!("{origin}/{sha}"),
                "sha256": sha,
                "size": size,
                "type": "application/octet-stream",
                "uploaded": uploaded,
            }))
        })
        .ok()
        .map(|it| it.filter_map(Result::ok).collect())
        .unwrap_or_default();
    json_response(StatusCode::OK, Value::Array(items))
}

async fn handle_blossom_delete(
    State(srv): State<Arc<Server>>,
    Path(raw_param): Path<String>,
    headers: HeaderMap,
) -> Response {
    let mut sha = raw_param.trim().to_ascii_lowercase();
    if let Some((head, _)) = sha.split_once('.') {
        sha = head.to_owned();
    }
    if !is_hex64(&sha) {
        return api_error(StatusCode::NOT_FOUND, "not_found", "not found", false);
    }
    let now = srv.now();
    let Ok(ev) = verify_bud11(
        header_str(&headers, "authorization"),
        "delete",
        &srv.server_origin(&headers),
        &sha,
        now,
    ) else {
        return api_error(
            StatusCode::UNAUTHORIZED,
            "unauthorized",
            "invalid BUD-11 delete proof",
            false,
        );
    };
    if srv.is_user_disabled(&ev.pubkey).unwrap_or(true) {
        return api_error(
            StatusCode::FORBIDDEN,
            "forbidden",
            "account is disabled",
            false,
        );
    }
    let Ok(blob_path) = srv.blob_file_path(&sha) else {
        return api_error(StatusCode::NOT_FOUND, "not_found", "not found", false);
    };
    let Ok(_guard) = srv.blob_mu.lock() else {
        return api_error(
            StatusCode::INTERNAL_SERVER_ERROR,
            "internal_error",
            "blob lock",
            true,
        );
    };
    let remaining = {
        let Ok(mut conn) = srv.store.lock() else {
            return api_error(
                StatusCode::INTERNAL_SERVER_ERROR,
                "internal_error",
                "db lock",
                true,
            );
        };
        let replay: Option<i64> = conn
            .query_row(
                "SELECT 1 FROM service_auth_replays WHERE event_id = ?1",
                params![&ev.event_id],
                |r| r.get(0),
            )
            .optional()
            .unwrap_or(None);
        if replay.is_some() {
            return api_error(
                StatusCode::CONFLICT,
                "replay_detected",
                "replayed BUD-11 delete event",
                false,
            );
        }
        let exists: Option<i64> = conn
            .query_row(
                "SELECT 1 FROM blossom_blobs WHERE sha256 = ?1",
                params![&sha],
                |r| r.get(0),
            )
            .optional()
            .unwrap_or(None);
        if exists.is_none() {
            return api_error(StatusCode::NOT_FOUND, "not_found", "blob not found", false);
        }
        let is_owner: Option<i64> = conn
            .query_row(
                "SELECT 1 FROM blossom_blob_owners WHERE sha256 = ?1 AND uploader_pubkey = ?2",
                params![&sha, &ev.pubkey],
                |r| r.get(0),
            )
            .optional()
            .unwrap_or(None);
        if is_owner.is_none() {
            return api_error(
                StatusCode::FORBIDDEN,
                "forbidden",
                "only an uploader of this blob can delete it",
                false,
            );
        }
        let Ok(tx) = conn.transaction() else {
            return api_error(
                StatusCode::INTERNAL_SERVER_ERROR,
                "internal_error",
                "tx",
                true,
            );
        };
        if tx
            .execute(
                "INSERT INTO service_auth_replays(event_id, public_key, operation, applied_at, expires_at)
                 VALUES (?1, ?2, 'blossomDelete', ?3, ?4)",
                params![&ev.event_id, &ev.pubkey, format_rfc3339_utc(now), format_rfc3339_utc(now + 24 * 3600)],
            )
            .is_err()
        {
            return api_error(StatusCode::CONFLICT, "replay_detected", "replayed BUD-11 delete event", false);
        }
        if tx
            .execute(
                "DELETE FROM blossom_blob_owners WHERE sha256 = ?1 AND uploader_pubkey = ?2",
                params![&sha, &ev.pubkey],
            )
            .is_err()
        {
            return api_error(
                StatusCode::INTERNAL_SERVER_ERROR,
                "internal_error",
                "delete owner failed",
                true,
            );
        }
        let rem: i64 = match tx.query_row(
            "SELECT COUNT(*) FROM blossom_blob_owners WHERE sha256 = ?1",
            params![&sha],
            |r| r.get(0),
        ) {
            Ok(v) => v,
            Err(_) => {
                return api_error(
                    StatusCode::INTERNAL_SERVER_ERROR,
                    "internal_error",
                    "count owners failed",
                    true,
                );
            }
        };
        if rem == 0
            && tx
                .execute("DELETE FROM blossom_blobs WHERE sha256 = ?1", params![&sha])
                .is_err()
        {
            return api_error(
                StatusCode::INTERNAL_SERVER_ERROR,
                "internal_error",
                "delete blob record failed",
                true,
            );
        }
        if tx.commit().is_err() {
            return api_error(
                StatusCode::INTERNAL_SERVER_ERROR,
                "internal_error",
                "commit",
                true,
            );
        }
        rem
    };
    if remaining == 0 {
        let _ = std::fs::remove_file(blob_path);
    }
    StatusCode::NO_CONTENT.into_response()
}
