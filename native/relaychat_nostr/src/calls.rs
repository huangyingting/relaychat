use std::collections::{HashMap, VecDeque};
use std::sync::Mutex;
use std::time::Duration;

use base64::Engine;
use base64::engine::general_purpose::{STANDARD as BASE64_STD, URL_SAFE_NO_PAD as BASE64_URL};
use hkdf::Hkdf;
use serde::{Deserialize, Serialize};
use sha2::Sha256;
use uuid::Uuid;
use zeroize::{Zeroize, Zeroizing};

use crate::crypto::{
    decrypt_field, encrypt_field, random_bytes, sha256_hex, sign_device_proof_jws,
};
use crate::nostr_ext::AccountNostrSigner;
use crate::session::EngineError;
use crate::store::{ClientStore, now_ms};
use nostr_sdk::prelude::{EventBuilder, Kind, Tag, Timestamp};

const MEDIA_FRAME_V2_MAGIC: u8 = 0xF2;
const MAX_MEDIA_FRAME_PLAIN_BYTES: usize = 512 * 1024;
const MAX_ACTIVE_CALLS: usize = 64;
const MAX_HTTP_JSON_BYTES: usize = 256 * 1024;
const RING_TIMEOUT_MS: u64 = 90_000;
const ENDED_TOMBSTONE_TTL_MS: u64 = 600_000;
const MAX_ENDED_TOMBSTONES: usize = 256;

fn sanitize_join_token(raw: Option<&str>) -> Option<String> {
    let s = raw?.trim();
    if s.is_empty() || s.len() > 8192 || s.chars().any(char::is_control) {
        return None;
    }
    Some(s.to_owned())
}

pub(crate) async fn read_bounded_json(
    mut resp: reqwest::Response,
    max_bytes: usize,
) -> Result<serde_json::Value, EngineError> {
    if let Some(cl) = resp.content_length()
        && cl > max_bytes as u64
    {
        return Err(EngineError::PayloadTooLarge);
    }
    let mut buf = Vec::new();
    while let Some(chunk) = resp.chunk().await.map_err(|_| EngineError::RelayRejected)? {
        if buf.len().saturating_add(chunk.len()) > max_bytes {
            return Err(EngineError::PayloadTooLarge);
        }
        buf.extend_from_slice(&chunk);
    }
    serde_json::from_slice(&buf).map_err(|_| EngineError::RelayRejected)
}

fn is_safe_call_path_id(seg: &str) -> bool {
    let s = seg.trim();
    !s.is_empty()
        && s.len() <= 128
        && s != "."
        && s != ".."
        && s.bytes()
            .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'-' | b'_' | b'.'))
}

fn sanitize_sfu_url(raw: Option<&str>) -> Option<String> {
    let s = raw?.trim();
    if s.is_empty() || s.len() > 512 || s.bytes().any(|b| b < 0x20 || b == 0x7f) {
        return None;
    }
    let mut parsed = reqwest::Url::parse(s).ok()?;
    if !parsed.username().is_empty() || parsed.password().is_some() {
        return None;
    }
    parsed.set_fragment(None);
    let host = parsed.host_str()?.to_owned();
    let ip_host = host.trim_matches(|c| c == '[' || c == ']');
    if let Ok(ip) = ip_host.parse::<std::net::IpAddr>()
        && crate::nostr_ext::is_ssrf_blocked_ip(ip, true)
    {
        return None;
    }
    let allowed = match parsed.scheme() {
        "wss" | "https" => true,
        "ws" | "http" => is_loopback_http_host(&host),
        _ => false,
    };
    if !allowed {
        return None;
    }
    let mut out = parsed.to_string();
    if !s.ends_with('/') && parsed.path() == "/" && parsed.query().is_none() {
        out = out.trim_end_matches('/').to_owned();
    }
    Some(out)
}

pub(crate) fn is_loopback_http_host(host: &str) -> bool {
    let h = host.trim_matches(|c| c == '[' || c == ']');
    h.eq_ignore_ascii_case("localhost") || h == "127.0.0.1" || h == "::1"
}

pub(crate) async fn http_client_for(base: &str) -> Result<reqwest::Client, EngineError> {
    let fallback = crate::active_socks5_proxy().map(|(u, _)| u);
    http_client_for_with_proxy(base, fallback.as_deref()).await
}

pub(crate) async fn http_client_for_account(
    store: &ClientStore,
    account_id: &str,
    base: &str,
) -> Result<reqwest::Client, EngineError> {
    let account_proxy = store
        .get_setting(account_id, "endpoint_proxy_url")
        .ok()
        .flatten()
        .and_then(|raw| crate::engine::parse_socks5_proxy_addr(&raw).ok().flatten())
        .map(|addr| format!("socks5h://{addr}"));
    http_client_for_with_proxy(base, account_proxy.as_deref()).await
}

async fn http_client_for_with_proxy(
    base: &str,
    proxy_url_opt: Option<&str>,
) -> Result<reqwest::Client, EngineError> {
    let trimmed = base.trim();
    if trimmed.is_empty() || trimmed.len() > 1024 || trimmed.chars().any(char::is_control) {
        return Err(EngineError::InvalidRelay);
    }
    let parsed = reqwest::Url::parse(trimmed).map_err(|_| EngineError::InvalidRelay)?;
    if !parsed.username().is_empty() || parsed.password().is_some() || parsed.fragment().is_some() {
        return Err(EngineError::InvalidRelay);
    }
    let host = parsed.host_str().ok_or(EngineError::InvalidRelay)?;
    let clean_host = host.trim_matches(|c| c == '[' || c == ']');
    let ip_host = clean_host.to_ascii_lowercase();
    if ip_host.ends_with(".local") || ip_host.ends_with(".internal") {
        return Err(EngineError::InvalidRelay);
    }
    let is_loopback = is_loopback_http_host(host);
    match parsed.scheme() {
        "https" => {}
        "http" if is_loopback => {}
        _ => return Err(EngineError::InvalidRelay),
    }
    let default_port = if parsed.scheme() == "https" { 443 } else { 80 };
    let port = parsed.port_or_known_default().unwrap_or(default_port);

    let use_remote_proxy = proxy_url_opt.is_some() && !is_loopback;
    let mut safe_addrs: Vec<std::net::SocketAddr> = Vec::new();
    let is_ip_literal = clean_host.parse::<std::net::IpAddr>().is_ok();
    if use_remote_proxy {
        if let Ok(ip) = clean_host.parse::<std::net::IpAddr>()
            && crate::nostr_ext::is_ssrf_blocked_ip(ip, false)
        {
            return Err(EngineError::InvalidRelay);
        }
    } else if let Ok(ip) = clean_host.parse::<std::net::IpAddr>() {
        if crate::nostr_ext::is_ssrf_blocked_ip(ip, is_loopback) {
            return Err(EngineError::InvalidRelay);
        }
        safe_addrs.push(std::net::SocketAddr::new(ip, port));
    } else {
        let addrs = tokio::time::timeout(
            Duration::from_secs(4),
            tokio::net::lookup_host((clean_host, port)),
        )
        .await
        .map_err(|_| EngineError::RelayRejected)?
        .map_err(|_| EngineError::RelayRejected)?;
        for sock in addrs {
            if crate::nostr_ext::is_ssrf_blocked_ip(sock.ip(), is_loopback) {
                return Err(EngineError::InvalidRelay);
            }
            safe_addrs.push(sock);
        }
        if safe_addrs.is_empty() {
            return Err(EngineError::RelayRejected);
        }
    }

    let mut b = reqwest::Client::builder()
        .tls_backend_preconfigured(crate::tls_client_config())
        .redirect(reqwest::redirect::Policy::none())
        .connect_timeout(Duration::from_secs(10))
        .timeout(Duration::from_secs(20));
    if let Some(proxy_url) = proxy_url_opt
        && use_remote_proxy
    {
        let proxy = reqwest::Proxy::all(proxy_url).map_err(|_| EngineError::InvalidRelay)?;
        b = b.proxy(proxy);
    } else {
        if is_loopback {
            b = b.no_proxy();
        }
        if !is_ip_literal {
            b = b.resolve_to_addrs(clean_host, &safe_addrs);
        }
    }
    b.build().map_err(|_| EngineError::RelayRejected)
}

fn ratchet_media_secret(current: &[u8; 32]) -> Result<Zeroizing<[u8; 32]>, EngineError> {
    let fresh_salt = Zeroizing::new(random_bytes::<32>());
    let hk = Hkdf::<Sha256>::new(Some(fresh_salt.as_ref()), current);
    let mut next = Zeroizing::new([0u8; 32]);
    hk.expand(b"relaychat-media-ratchet-v2", next.as_mut())
        .map_err(|_| EngineError::CryptoFailure)?;
    Ok(next)
}

fn check_replay_window(max_seq: u64, bitmap: u64, seq: u64) -> Result<(u64, u64), EngineError> {
    if seq == 0 {
        return Err(EngineError::InvalidRequest);
    }
    if seq > max_seq {
        let shift = seq - max_seq;
        let next_bitmap = if shift >= 64 {
            1u64
        } else {
            (bitmap << shift) | 1u64
        };
        Ok((seq, next_bitmap))
    } else {
        let diff = max_seq - seq;
        if diff >= 64 {
            return Err(EngineError::IdempotencyConflict);
        }
        let mask = 1u64 << diff;
        if (bitmap & mask) != 0 {
            return Err(EngineError::IdempotencyConflict);
        }
        Ok((max_seq, bitmap | mask))
    }
}

pub(crate) async fn build_nip98_authorization_for_signer(
    signer: &AccountNostrSigner,
    url: &str,
    method: &str,
    body: &[u8],
) -> Result<String, EngineError> {
    let tags = vec![
        Tag::parse(["u", url]).map_err(|_| EngineError::InvalidRequest)?,
        Tag::parse(["method", &method.to_ascii_uppercase()])
            .map_err(|_| EngineError::InvalidRequest)?,
        Tag::parse(["payload", &sha256_hex(body)]).map_err(|_| EngineError::InvalidRequest)?,
    ];
    let builder = EventBuilder::new(Kind::Custom(27235), "")
        .tags(tags)
        .custom_created_at(Timestamp::from((now_ms() / 1000).max(1)));
    let ev = signer.sign_builder(builder).await?;
    Ok(format!("Nostr {}", BASE64_STD.encode(ev.as_json())))
}

/// Derives a domain-separated LiveKit SFrame E2EE key strictly from `media_secret`
/// (independent of the displayed `key_fingerprint` and never shared with `relaychatd`, Alert #15).
fn derive_livekit_sframe_key_b64(
    media_secret: &[u8; 32],
    call_id: &str,
    key_epoch: u64,
) -> Option<String> {
    let ctx = format!("relaychat-livekit-sframe-v1:{call_id}:{key_epoch}");
    crate::crypto::derive_subkey(media_secret, ctx.as_bytes())
        .ok()
        .map(|k| BASE64_STD.encode(k.as_ref()))
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct CallSessionViewDto {
    pub call_id: String,
    pub conversation_id: String,
    pub state: String,
    pub media_e2ee: bool,
    pub muted: bool,
    pub camera_enabled: bool,
    pub revision: u64,
    pub key_epoch: u64,
    pub key_fingerprint: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub sframe_key_b64: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub participant_id: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub invitation_capability: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub sfu_url: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub join_token: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct CallSignalPayload {
    #[serde(default)]
    pub mesh_adpcm: bool,
    pub relaychat_call_signal: u8,
    pub action: String,
    pub call_id: String,
    pub conversation_id: String,
    pub video: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub sfu_url: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub invitation_capability: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub media_secret_b64: Option<String>,
    pub revision: u64,
    pub key_epoch: u64,
    pub sender_pubkey: String,
}

impl Drop for CallSignalPayload {
    fn drop(&mut self) {
        if let Some(ref mut cap) = self.invitation_capability {
            cap.zeroize();
        }
        if let Some(ref mut sec) = self.media_secret_b64 {
            sec.zeroize();
        }
    }
}

struct ActiveCallState {
    mesh_adpcm: bool,
    account_id: Option<String>,
    owner_pubkey: Option<String>,
    created_at_ms: u64,
    view: CallSessionViewDto,
    media_secret: [u8; 32],
    prev_media_secret: Option<(u64, [u8; 32])>,
    tx_frame_seq: u64,
    rx_max_seq: u64,
    rx_window_bitmap: u64,
    prev_rx_max_seq: u64,
    prev_rx_bitmap: u64,
}

impl Drop for ActiveCallState {
    fn drop(&mut self) {
        self.media_secret.zeroize();
        if let Some((_, ref mut prev)) = self.prev_media_secret {
            prev.zeroize();
        }
        if let Some(ref mut cap) = self.view.invitation_capability {
            cap.zeroize();
        }
        if let Some(ref mut tok) = self.view.join_token {
            tok.zeroize();
        }
    }
}

pub struct CallSubsystem {
    calls: Mutex<HashMap<String, ActiveCallState>>,
    ended_calls: Mutex<VecDeque<(String, u64)>>,
}

impl Default for CallSubsystem {
    fn default() -> Self {
        Self::new()
    }
}

impl CallSubsystem {
    pub fn new() -> Self {
        Self {
            calls: Mutex::new(HashMap::new()),
            ended_calls: Mutex::new(VecDeque::new()),
        }
    }

    fn sweep_stale_calls_locked(guard: &mut HashMap<String, ActiveCallState>, now: u64) {
        guard.retain(|_, st| {
            if matches!(st.view.state.as_str(), "ringing" | "dialing") {
                now.saturating_sub(st.created_at_ms) <= RING_TIMEOUT_MS
            } else {
                true
            }
        });
    }

    fn record_ended_tombstone(&self, call_id: &str) {
        if let Ok(mut ended) = self.ended_calls.lock() {
            let now = now_ms();
            ended.retain(|(cid, ts)| {
                cid != call_id && now.saturating_sub(*ts) <= ENDED_TOMBSTONE_TTL_MS
            });
            if ended.len() >= MAX_ENDED_TOMBSTONES {
                ended.pop_front();
            }
            ended.push_back((call_id.to_owned(), now));
        }
    }

    fn is_ended_tombstone(&self, call_id: &str) -> bool {
        let Ok(mut ended) = self.ended_calls.lock() else {
            return false;
        };
        let now = now_ms();
        ended.retain(|(_, ts)| now.saturating_sub(*ts) <= ENDED_TOMBSTONE_TTL_MS);
        ended.iter().any(|(cid, _)| cid == call_id)
    }

    pub async fn start_call(
        &self,
        store: &ClientStore,
        account_id: &str,
        conversation_id: &str,
        video: bool,
    ) -> Result<CallSessionViewDto, EngineError> {
        {
            let mut guard = self.calls.lock().map_err(|_| EngineError::SessionClosed)?;
            Self::sweep_stale_calls_locked(&mut guard, now_ms());
            if guard.len() >= MAX_ACTIVE_CALLS {
                return Err(EngineError::ResourceLimit);
            }
            if guard.values().any(|c| {
                c.account_id.as_deref() == Some(account_id)
                    && matches!(c.view.state.as_str(), "connected" | "dialing" | "ringing")
            }) {
                return Err(EngineError::IdempotencyConflict);
            }
        }
        let conv = store.get_conversation(account_id, conversation_id)?;
        let endpoints = store.get_endpoints(account_id)?;
        let participants = store.list_participants(account_id, conversation_id)?;
        if conv.kind == "direct"
            && let Ok(peers) = store.list_peers(account_id, None)
            && let Some(peer) = peers.iter().find(|p| {
                p.external_id.eq_ignore_ascii_case(&conv.external_id)
                    || p.fingerprint
                        .as_deref()
                        .is_some_and(|fp| fp.eq_ignore_ascii_case(&conv.external_id))
                    || p.peer_id == conv.external_id
            })
        {
            if peer.trust == "blocked" {
                return Err(EngineError::InvalidRecipient);
            }
            if peer.trust == "changed" {
                return Err(EngineError::IdentityChanged);
            }
        }
        let media_secret = Zeroizing::new(random_bytes::<32>());
        let key_fp = sha256_hex(media_secret.as_ref());
        let invitation_capability = BASE64_URL.encode(random_bytes::<32>());
        let join_capability_digest = sha256_hex(invitation_capability.as_bytes());
        let client_call_id = Uuid::new_v4().to_string();
        let owner_participant_id = Uuid::new_v4().to_string();

        let mut call_id = Uuid::new_v4().to_string();
        let mut revision = 1u64;
        let mut sfu_url = None;
        let mut join_token = None;

        if !endpoints.call_url.trim().is_empty() {
            let signer = store
                .account_nostr_signer(account_id)?
                .ok_or(EngineError::InvalidRequest)?;
            let base = endpoints.call_url.trim().trim_end_matches('/');
            let my_pk = signer.public_key().to_hex();

            let mut invitees: Vec<String> = participants
                .into_iter()
                .filter(|p| p.membership == "join" && p.trust != "blocked")
                .map(|p| p.external_id)
                .filter(|pk| pk.len() == 64 && pk != &my_pk)
                .collect();
            if conv.external_id.len() == 64
                && conv.external_id != my_pk
                && !invitees.iter().any(|p| p == &conv.external_id)
            {
                invitees.push(conv.external_id.clone());
            }
            if invitees.is_empty() {
                invitees.push(my_pk);
            }
            invitees.sort();
            invitees.dedup();
            invitees.truncate(31);

            let create_url = format!("{base}/v1/calls");
            let create_body = serde_json::to_vec(&serde_json::json!({
                "client_call_id": client_call_id,
                "invitees": invitees,
                "join_capability_digest": join_capability_digest,
                "video": video,
                "media_e2ee_required": true,
                "expires_in": 3600,
            }))
            .map_err(|_| EngineError::CryptoFailure)?;
            let create_auth =
                build_nip98_authorization_for_signer(&signer, &create_url, "POST", &create_body)
                    .await?;
            let http = http_client_for_account(store, account_id, base).await?;
            let create_resp = http
                .post(&create_url)
                .header("Authorization", create_auth)
                .header("Idempotency-Key", Uuid::new_v4().to_string())
                .header("Content-Type", "application/json")
                .body(create_body)
                .send()
                .await
                .map_err(|_| EngineError::RelayRejected)?;
            if !create_resp.status().is_success() {
                return Err(EngineError::RelayRejected);
            }
            let created_json: serde_json::Value =
                read_bounded_json(create_resp, MAX_HTTP_JSON_BYTES).await?;
            call_id = created_json
                .get("call_id")
                .and_then(|v| v.as_str())
                .filter(|id| is_safe_call_path_id(id))
                .ok_or(EngineError::RelayRejected)?
                .to_owned();
            revision = created_json
                .get("revision")
                .and_then(|v| v.as_u64())
                .unwrap_or(1);

            // Owner also acquires scoped SFU JoinGrant immediately.
            let join_url = format!("{base}/v1/calls/{call_id}/join");
            let join_body = serde_json::to_vec(&serde_json::json!({
                "participant_id": owner_participant_id,
                "invitation_capability": invitation_capability,
                "expected_revision": revision,
                "media_e2ee_supported": true,
            }))
            .map_err(|_| EngineError::CryptoFailure)?;
            let join_auth =
                build_nip98_authorization_for_signer(&signer, &join_url, "POST", &join_body)
                    .await?;
            let join_resp = http
                .post(&join_url)
                .header("Authorization", join_auth)
                .header("Idempotency-Key", Uuid::new_v4().to_string())
                .header("Content-Type", "application/json")
                .body(join_body)
                .send()
                .await
                .map_err(|_| EngineError::RelayRejected)?;
            if !join_resp.status().is_success() {
                return Err(EngineError::RelayRejected);
            }
            let grant_json: serde_json::Value =
                read_bounded_json(join_resp, MAX_HTTP_JSON_BYTES).await?;
            sfu_url = sanitize_sfu_url(grant_json.get("sfu_url").and_then(|v| v.as_str()));
            join_token = sanitize_join_token(grant_json.get("jwt").and_then(|v| v.as_str()));
        }

        let view = CallSessionViewDto {
            call_id: call_id.clone(),
            conversation_id: conversation_id.to_owned(),
            state: "ringing".into(),
            media_e2ee: true,
            muted: false,
            camera_enabled: video,
            revision,
            key_epoch: 1,
            key_fingerprint: key_fp,
            sframe_key_b64: derive_livekit_sframe_key_b64(&media_secret, &call_id, 1),
            participant_id: Some(owner_participant_id),
            invitation_capability: Some(invitation_capability),
            sfu_url,
            join_token,
        };
        let local_owner_pk = store
            .account_nostr_signer(account_id)
            .ok()
            .flatten()
            .map(|s| s.public_key().to_hex());
        let mut guard = self.calls.lock().map_err(|_| EngineError::SessionClosed)?;
        Self::sweep_stale_calls_locked(&mut guard, now_ms());
        if guard.len() >= MAX_ACTIVE_CALLS {
            return Err(EngineError::ResourceLimit);
        }
        if guard.values().any(|c| {
            c.account_id.as_deref() == Some(account_id)
                && matches!(c.view.state.as_str(), "connected" | "dialing" | "ringing")
        }) {
            return Err(EngineError::IdempotencyConflict);
        }
        guard.insert(
            call_id,
            ActiveCallState {
                mesh_adpcm: false,
                account_id: Some(account_id.to_owned()),
                owner_pubkey: local_owner_pk,
                created_at_ms: now_ms(),
                view: view.clone(),
                media_secret: *media_secret,
                prev_media_secret: None,
                tx_frame_seq: 0,
                rx_max_seq: 0,
                rx_window_bitmap: 0,
                prev_rx_max_seq: 0,
                prev_rx_bitmap: 0,
            },
        );
        Ok(view)
    }

    pub async fn join_call(
        &self,
        store: &ClientStore,
        account_id: &str,
        call_id: &str,
        conversation_id: &str,
        invitation_capability: Option<&str>,
    ) -> Result<CallSessionViewDto, EngineError> {
        if !is_safe_call_path_id(call_id) {
            return Err(EngineError::InvalidRequest);
        }
        let endpoints = store.get_endpoints(account_id)?;
        let participant_id = Uuid::new_v4().to_string();
        let mut sfu_url = None;
        let mut join_token = None;
        let mut revision = 1u64;
        let mut key_epoch = 1u64;
        let stored_cap = {
            let guard = self.calls.lock().map_err(|_| EngineError::SessionClosed)?;
            if let Some(existing) = guard.get(call_id) {
                if let Some(ref existing_aid) = existing.account_id
                    && existing_aid != account_id
                {
                    return Err(EngineError::InvalidRequest);
                }
                existing.view.invitation_capability.clone()
            } else {
                None
            }
        };
        let resolved_capability = invitation_capability
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(str::to_owned)
            .or(stored_cap);

        if !endpoints.call_url.trim().is_empty() {
            let signer = store
                .account_nostr_signer(account_id)?
                .ok_or(EngineError::InvalidRequest)?;
            let capability = resolved_capability
                .as_deref()
                .ok_or(EngineError::InvalidRequest)?;
            let base = endpoints.call_url.trim().trim_end_matches('/');
            let http = http_client_for_account(store, account_id, base).await?;

            // Fetch current call state/revision first.
            let get_url = format!("{base}/v1/calls/{call_id}");
            let get_auth =
                build_nip98_authorization_for_signer(&signer, &get_url, "GET", b"").await?;
            let get_resp = http
                .get(&get_url)
                .header("Authorization", get_auth)
                .send()
                .await
                .map_err(|_| EngineError::RelayRejected)?;
            if !get_resp.status().is_success() {
                return Err(EngineError::RelayRejected);
            }
            let call_json: serde_json::Value =
                read_bounded_json(get_resp, MAX_HTTP_JSON_BYTES).await?;
            revision = call_json
                .get("revision")
                .and_then(|v| v.as_u64())
                .unwrap_or(1);

            let join_url = format!("{base}/v1/calls/{call_id}/join");
            let req_body = serde_json::to_vec(&serde_json::json!({
                "participant_id": participant_id,
                "invitation_capability": capability,
                "expected_revision": revision,
                "media_e2ee_supported": true,
            }))
            .map_err(|_| EngineError::CryptoFailure)?;
            let auth =
                build_nip98_authorization_for_signer(&signer, &join_url, "POST", &req_body).await?;
            let resp = http
                .post(&join_url)
                .header("Authorization", auth)
                .header("Idempotency-Key", Uuid::new_v4().to_string())
                .header("Content-Type", "application/json")
                .body(req_body)
                .send()
                .await
                .map_err(|_| EngineError::RelayRejected)?;
            if !resp.status().is_success() {
                return Err(EngineError::RelayRejected);
            }
            let json: serde_json::Value = read_bounded_json(resp, MAX_HTTP_JSON_BYTES).await?;
            sfu_url = sanitize_sfu_url(json.get("sfu_url").and_then(|v| v.as_str()));
            join_token = sanitize_join_token(json.get("jwt").and_then(|v| v.as_str()));
            key_epoch = json.get("key_epoch").and_then(|v| v.as_u64()).unwrap_or(1);
        }

        let mut guard = self.calls.lock().map_err(|_| EngineError::SessionClosed)?;
        Self::sweep_stale_calls_locked(&mut guard, now_ms());
        if let Some(existing) = guard.get_mut(call_id) {
            if let Some(ref existing_aid) = existing.account_id
                && existing_aid != account_id
            {
                return Err(EngineError::InvalidRequest);
            }
            existing.account_id = Some(account_id.to_owned());
            existing.view.state = "connected".into();
            existing.view.revision = revision.max(existing.view.revision);
            // Keep `existing.view.key_epoch` strictly bound to the installed E2EE `media_secret`;
            // never advance it from an out-of-band HTTP grant before the E2EE `rekey` signal arrives.
            existing.view.participant_id = Some(participant_id);
            if sfu_url.is_some() {
                existing.view.sfu_url = sfu_url;
            }
            if join_token.is_some() {
                existing.view.join_token = join_token;
            }
            return Ok(existing.view.clone());
        }
        if guard.len() >= MAX_ACTIVE_CALLS {
            return Err(EngineError::ResourceLimit);
        }
        let media_secret = Zeroizing::new(random_bytes::<32>());
        let view = CallSessionViewDto {
            call_id: call_id.to_owned(),
            conversation_id: conversation_id.to_owned(),
            state: "connected".into(),
            media_e2ee: true,
            muted: false,
            camera_enabled: false,
            revision,
            key_epoch,
            key_fingerprint: sha256_hex(media_secret.as_ref()),
            sframe_key_b64: derive_livekit_sframe_key_b64(&media_secret, call_id, key_epoch),
            participant_id: Some(participant_id),
            invitation_capability: resolved_capability,
            sfu_url,
            join_token,
        };
        guard.insert(
            call_id.to_owned(),
            ActiveCallState {
                mesh_adpcm: false,
                account_id: Some(account_id.to_owned()),
                owner_pubkey: None,
                created_at_ms: now_ms(),
                view: view.clone(),
                media_secret: *media_secret,
                prev_media_secret: None,
                tx_frame_seq: 0,
                rx_max_seq: 0,
                rx_window_bitmap: 0,
                prev_rx_max_seq: 0,
                prev_rx_bitmap: 0,
            },
        );
        Ok(view)
    }

    pub fn set_mute(&self, call_id: &str, muted: bool) -> Result<CallSessionViewDto, EngineError> {
        let mut guard = self.calls.lock().map_err(|_| EngineError::SessionClosed)?;
        let st = guard.get_mut(call_id).ok_or(EngineError::InvalidRequest)?;
        st.view.muted = muted;
        Ok(st.view.clone())
    }

    pub fn set_camera(
        &self,
        call_id: &str,
        camera_enabled: bool,
    ) -> Result<CallSessionViewDto, EngineError> {
        let mut guard = self.calls.lock().map_err(|_| EngineError::SessionClosed)?;
        let st = guard.get_mut(call_id).ok_or(EngineError::InvalidRequest)?;
        st.view.camera_enabled = camera_enabled;
        Ok(st.view.clone())
    }

    /// Ratchets the client-held E2EE media frame key (required on participant join/leave).
    /// Mixes fresh CSPRNG entropy so removed participants cannot derive subsequent epoch keys.
    pub fn rotate_media_keys(&self, call_id: &str) -> Result<CallSessionViewDto, EngineError> {
        let mut guard = self.calls.lock().map_err(|_| EngineError::SessionClosed)?;
        let st = guard.get_mut(call_id).ok_or(EngineError::InvalidRequest)?;
        let next = ratchet_media_secret(&st.media_secret)?;
        let prev_epoch = st.view.key_epoch;
        let prev_secret = st.media_secret;
        if let Some((_, ref mut old_prev)) = st.prev_media_secret {
            old_prev.zeroize();
        }
        st.prev_media_secret = Some((prev_epoch, prev_secret));
        st.prev_rx_max_seq = st.rx_max_seq;
        st.prev_rx_bitmap = st.rx_window_bitmap;
        st.media_secret.copy_from_slice(next.as_ref());
        st.tx_frame_seq = 0;
        st.rx_max_seq = 0;
        st.rx_window_bitmap = 0;
        st.view.key_epoch += 1;
        st.view.key_fingerprint = sha256_hex(&st.media_secret);
        st.view.sframe_key_b64 =
            derive_livekit_sframe_key_b64(&st.media_secret, call_id, st.view.key_epoch);
        Ok(st.view.clone())
    }

    pub fn mesh_adpcm(&self, call_id: &str) -> bool {
        self.calls
            .lock()
            .is_ok_and(|calls| calls.get(call_id).is_some_and(|call| call.mesh_adpcm))
    }

    /// Encrypts an encoded audio/video frame with the current E2EE media key and monotonic
    /// sequence counter so an SFU only forwards replay-protected AEAD ciphertext.
    pub fn encrypt_media_frame(&self, call_id: &str, frame: &[u8]) -> Result<String, EngineError> {
        if frame.len() > MAX_MEDIA_FRAME_PLAIN_BYTES {
            return Err(EngineError::PayloadTooLarge);
        }
        let mut guard = self.calls.lock().map_err(|_| EngineError::SessionClosed)?;
        let st = guard.get_mut(call_id).ok_or(EngineError::InvalidRequest)?;
        if matches!(st.view.state.as_str(), "ended" | "rejected" | "busy") {
            return Err(EngineError::SessionClosed);
        }
        if st.tx_frame_seq >= u64::from(u32::MAX) {
            return Err(EngineError::CryptoFailure);
        }
        st.tx_frame_seq = st
            .tx_frame_seq
            .checked_add(1)
            .ok_or(EngineError::CryptoFailure)?;
        let seq = st.tx_frame_seq;
        let aad_field = format!("{}:{seq}", st.view.key_epoch);
        let cipher = encrypt_field(
            &st.media_secret,
            call_id,
            "media_frame_v2",
            &aad_field,
            frame,
        )?;
        let mut framed = Vec::with_capacity(1 + 8 + cipher.len());
        framed.push(MEDIA_FRAME_V2_MAGIC);
        framed.extend_from_slice(&seq.to_be_bytes());
        framed.extend_from_slice(&cipher);
        Ok(BASE64_STD.encode(framed))
    }

    /// Decrypts an E2EE media frame encrypted under the active epoch (or immediately preceding
    /// non-revoked epoch during live key rotation) and enforces a 64-packet anti-replay window.
    /// Rejects un-sequenced legacy frames so an untrusted SFU cannot downgrade replay protection.
    pub fn decrypt_media_frame(
        &self,
        call_id: &str,
        cipher_b64: &str,
    ) -> Result<Vec<u8>, EngineError> {
        let trimmed = cipher_b64.trim();
        if trimmed.len() > (MAX_MEDIA_FRAME_PLAIN_BYTES * 4 / 3) + 256 {
            return Err(EngineError::PayloadTooLarge);
        }
        let mut guard = self.calls.lock().map_err(|_| EngineError::SessionClosed)?;
        let st = guard.get_mut(call_id).ok_or(EngineError::InvalidRequest)?;
        if matches!(st.view.state.as_str(), "ended" | "rejected" | "busy") {
            return Err(EngineError::SessionClosed);
        }
        let raw = BASE64_STD
            .decode(trimmed)
            .map_err(|_| EngineError::InvalidRequest)?;
        if raw.first() != Some(&MEDIA_FRAME_V2_MAGIC) || raw.len() < 1 + 8 + 29 {
            return Err(EngineError::InvalidRequest);
        }
        if raw.len() > MAX_MEDIA_FRAME_PLAIN_BYTES + 128 {
            return Err(EngineError::PayloadTooLarge);
        }
        let seq = u64::from_be_bytes(
            raw[1..9]
                .try_into()
                .map_err(|_| EngineError::InvalidRequest)?,
        );
        let aead = &raw[9..];
        let cur_aad = format!("{}:{seq}", st.view.key_epoch);
        if let Ok(plain) =
            decrypt_field(&st.media_secret, call_id, "media_frame_v2", &cur_aad, aead)
        {
            let (next_max, next_bmap) =
                check_replay_window(st.rx_max_seq, st.rx_window_bitmap, seq)?;
            st.rx_max_seq = next_max;
            st.rx_window_bitmap = next_bmap;
            return Ok(plain);
        }
        if let Some((prev_epoch, ref prev_secret)) = st.prev_media_secret {
            let prev_aad = format!("{prev_epoch}:{seq}");
            if let Ok(plain) =
                decrypt_field(prev_secret, call_id, "media_frame_v2", &prev_aad, aead)
            {
                let (next_max, next_bmap) =
                    check_replay_window(st.prev_rx_max_seq, st.prev_rx_bitmap, seq)?;
                st.prev_rx_max_seq = next_max;
                st.prev_rx_bitmap = next_bmap;
                return Ok(plain);
            }
        }
        Err(EngineError::CryptoFailure)
    }

    pub async fn end_or_leave_call(
        &self,
        store: &ClientStore,
        account_id: &str,
        call_id: &str,
        end_for_all: bool,
    ) -> Result<CallSessionViewDto, EngineError> {
        if !is_safe_call_path_id(call_id) {
            return Err(EngineError::InvalidRequest);
        }
        let maybe_pid = {
            let guard = self.calls.lock().map_err(|_| EngineError::SessionClosed)?;
            let st = guard.get(call_id).ok_or(EngineError::InvalidRequest)?;
            if st
                .account_id
                .as_deref()
                .is_some_and(|aid| aid != account_id)
            {
                return Err(EngineError::InvalidRequest);
            }
            st.view.participant_id.clone()
        };

        let endpoints = store.get_endpoints(account_id)?;
        if !endpoints.call_url.trim().is_empty()
            && let Ok(Some(signer)) = store.account_nostr_signer(account_id)
        {
            let base = endpoints.call_url.trim().trim_end_matches('/');
            let http = http_client_for_account(store, account_id, base).await?;
            if end_for_all {
                let url = format!("{base}/v1/calls/{call_id}");
                let auth =
                    build_nip98_authorization_for_signer(&signer, &url, "DELETE", b"").await?;
                let resp = http
                    .delete(&url)
                    .header("Authorization", auth)
                    .send()
                    .await
                    .map_err(|_| EngineError::RelayRejected)?;
                if !resp.status().is_success() && !matches!(resp.status().as_u16(), 404 | 410) {
                    return Err(EngineError::RelayRejected);
                }
            } else if let Some(pid) = maybe_pid {
                if !is_safe_call_path_id(&pid) {
                    return Err(EngineError::InvalidRequest);
                }
                let url = format!("{base}/v1/calls/{call_id}/participants/{pid}/leave");
                let auth = build_nip98_authorization_for_signer(&signer, &url, "POST", b"").await?;
                let resp = http
                    .post(&url)
                    .header("Authorization", auth)
                    .send()
                    .await
                    .map_err(|_| EngineError::RelayRejected)?;
                if !resp.status().is_success() && !matches!(resp.status().as_u16(), 404 | 410) {
                    return Err(EngineError::RelayRejected);
                }
            }
        }
        let mut guard = self.calls.lock().map_err(|_| EngineError::SessionClosed)?;
        if guard
            .get(call_id)
            .and_then(|st| st.account_id.as_deref())
            .is_some_and(|aid| aid != account_id)
        {
            return Err(EngineError::InvalidRequest);
        }
        let st = guard.remove(call_id).ok_or(EngineError::InvalidRequest)?;
        drop(guard);
        self.record_ended_tombstone(call_id);
        let mut view = st.view.clone();
        view.state = "ended".into();
        Ok(view)
    }

    pub fn list_active_calls(&self) -> Vec<CallSessionViewDto> {
        let Ok(mut guard) = self.calls.lock() else {
            return Vec::new();
        };
        Self::sweep_stale_calls_locked(&mut guard, now_ms());
        guard.values().map(|s| s.view.clone()).collect()
    }

    pub fn list_active_calls_for_account(&self, account_id: &str) -> Vec<CallSessionViewDto> {
        let Ok(mut guard) = self.calls.lock() else {
            return Vec::new();
        };
        Self::sweep_stale_calls_locked(&mut guard, now_ms());
        guard
            .values()
            .filter(|s| s.account_id.as_deref().is_none_or(|aid| aid == account_id))
            .map(|s| s.view.clone())
            .collect()
    }

    pub fn call_belongs_to_account(&self, call_id: &str, account_id: &str) -> bool {
        let Ok(guard) = self.calls.lock() else {
            return false;
        };
        guard
            .get(call_id)
            .is_some_and(|s| s.account_id.as_deref().is_none_or(|aid| aid == account_id))
    }

    pub fn terminate_calls_for_account(&self, account_id: &str) -> Vec<CallSessionViewDto> {
        let Ok(mut guard) = self.calls.lock() else {
            return Vec::new();
        };
        let ids: Vec<String> = guard
            .iter()
            .filter(|(_, s)| s.account_id.as_deref() == Some(account_id))
            .map(|(k, _)| k.clone())
            .collect();
        let mut ended = Vec::with_capacity(ids.len());
        for cid in ids {
            if let Some(st) = guard.remove(&cid) {
                let mut v = st.view.clone();
                v.state = "ended".into();
                ended.push(v);
            }
        }
        ended
    }

    pub fn get_call(&self, call_id: &str) -> Result<CallSessionViewDto, EngineError> {
        let guard = self.calls.lock().map_err(|_| EngineError::SessionClosed)?;
        guard
            .get(call_id)
            .map(|s| s.view.clone())
            .ok_or(EngineError::InvalidRequest)
    }

    pub fn call_owner_pubkey(&self, call_id: &str) -> Option<String> {
        self.calls
            .lock()
            .ok()
            .and_then(|g| g.get(call_id).and_then(|s| s.owner_pubkey.clone()))
    }

    pub fn active_call_ids_for_conversation(&self, conversation_id: &str) -> Vec<String> {
        let Ok(mut guard) = self.calls.lock() else {
            return Vec::new();
        };
        Self::sweep_stale_calls_locked(&mut guard, now_ms());
        guard
            .values()
            .filter(|s| {
                s.view.conversation_id == conversation_id
                    && !matches!(s.view.state.as_str(), "ended" | "rejected" | "busy")
            })
            .map(|s| s.view.call_id.clone())
            .collect()
    }

    /// Builds an E2EE call signaling payload (`invite` / `ringing` / `accept` / `reject` / `busy` / `hangup` / `rekey`)
    /// to be delivered inside NIP-17 Gift Wrap, OpenMLS `kind 445`, or Mesh Noise ciphertext.
    pub fn build_call_signal(
        &self,
        call_id: &str,
        action: &str,
        sender_pubkey: &str,
    ) -> Result<CallSignalPayload, EngineError> {
        let guard = self.calls.lock().map_err(|_| EngineError::SessionClosed)?;
        let st = guard.get(call_id).ok_or(EngineError::InvalidRequest)?;
        let include_secret = matches!(action, "invite" | "rekey");
        Ok(CallSignalPayload {
            mesh_adpcm: true,
            relaychat_call_signal: 1,
            action: action.to_owned(),
            call_id: st.view.call_id.clone(),
            conversation_id: st.view.conversation_id.clone(),
            video: st.view.camera_enabled,
            sfu_url: st.view.sfu_url.clone(),
            invitation_capability: if include_secret {
                st.view.invitation_capability.clone()
            } else {
                None
            },
            media_secret_b64: include_secret.then(|| BASE64_STD.encode(st.media_secret)),
            revision: st.view.revision,
            key_epoch: st.view.key_epoch,
            sender_pubkey: sender_pubkey.to_owned(),
        })
    }

    /// Processes an authenticated inbound E2EE call signal (`invite`, `ringing`, `accept`, `reject`, `busy`, `hangup`, `rekey`).
    pub fn ingest_call_signal(
        &self,
        signal: &CallSignalPayload,
        override_conversation_id: Option<&str>,
    ) -> Result<CallSessionViewDto, EngineError> {
        self.ingest_call_signal_for_account(None, signal, override_conversation_id)
    }

    pub fn ingest_call_signal_for_account(
        &self,
        account_id: Option<&str>,
        signal: &CallSignalPayload,
        override_conversation_id: Option<&str>,
    ) -> Result<CallSessionViewDto, EngineError> {
        if signal.relaychat_call_signal != 1 || !is_safe_call_path_id(&signal.call_id) {
            return Err(EngineError::InvalidRequest);
        }
        let conv_id = override_conversation_id
            .unwrap_or(&signal.conversation_id)
            .to_owned();
        if conv_id.trim().is_empty() || conv_id.len() > 256 {
            return Err(EngineError::InvalidRequest);
        }
        if signal.action == "invite" && self.is_ended_tombstone(&signal.call_id) {
            return Ok(CallSessionViewDto {
                call_id: signal.call_id.clone(),
                conversation_id: conv_id,
                state: "ended".into(),
                media_e2ee: true,
                muted: false,
                camera_enabled: false,
                revision: signal.revision.max(1),
                key_epoch: signal.key_epoch.max(1),
                key_fingerprint: String::new(),
                sframe_key_b64: None,
                participant_id: None,
                invitation_capability: None,
                sfu_url: None,
                join_token: None,
            });
        }
        let now = now_ms();
        let mut guard = self.calls.lock().map_err(|_| EngineError::SessionClosed)?;
        Self::sweep_stale_calls_locked(&mut guard, now);

        match signal.action.as_str() {
            "invite" => {
                // Idempotent duplicate invite delivery: never clobber an active ringing/connected session.
                if let Some(existing) = guard.get(&signal.call_id) {
                    if let (Some(aid), Some(ex_aid)) = (account_id, existing.account_id.as_deref())
                        && aid != ex_aid
                    {
                        return Err(EngineError::InvalidRequest);
                    }
                    if existing.view.conversation_id != conv_id {
                        return Err(EngineError::InvalidRequest);
                    }
                    return Ok(existing.view.clone());
                }
                if guard.len() >= MAX_ACTIVE_CALLS {
                    return Err(EngineError::ResourceLimit);
                }
                let sec_b64 = signal
                    .media_secret_b64
                    .as_deref()
                    .ok_or(EngineError::InvalidRequest)?;
                let decoded = Zeroizing::new(
                    BASE64_STD
                        .decode(sec_b64.trim())
                        .map_err(|_| EngineError::InvalidRequest)?,
                );
                if decoded.len() != 32 {
                    return Err(EngineError::InvalidRequest);
                }
                let mut media_secret = Zeroizing::new([0u8; 32]);
                media_secret.copy_from_slice(&decoded);

                // Busy if this account (or shared engine when unscoped) already has another ringing/dialing/connected call.
                let already_busy = guard.values().any(|c| {
                    c.view.call_id != signal.call_id
                        && match (account_id, c.account_id.as_deref()) {
                            (Some(a), Some(b)) => a == b,
                            _ => true,
                        }
                        && matches!(c.view.state.as_str(), "connected" | "dialing" | "ringing")
                });
                let initial_state = if already_busy { "busy" } else { "ringing" };
                let view = CallSessionViewDto {
                    call_id: signal.call_id.clone(),
                    conversation_id: conv_id,
                    state: initial_state.into(),
                    media_e2ee: true,
                    muted: false,
                    camera_enabled: signal.video,
                    revision: signal.revision.max(1),
                    key_epoch: signal.key_epoch.max(1),
                    key_fingerprint: sha256_hex(media_secret.as_ref()),
                    sframe_key_b64: derive_livekit_sframe_key_b64(
                        &media_secret,
                        &signal.call_id,
                        signal.key_epoch.max(1),
                    ),
                    participant_id: None,
                    invitation_capability: signal
                        .invitation_capability
                        .as_deref()
                        .map(str::trim)
                        .filter(|s| {
                            !s.is_empty() && s.len() <= 256 && !s.chars().any(char::is_control)
                        })
                        .map(str::to_owned),
                    sfu_url: sanitize_sfu_url(signal.sfu_url.as_deref()),
                    join_token: None,
                };
                if !already_busy {
                    let owner_pubkey = {
                        let trimmed = signal.sender_pubkey.trim();
                        (!trimmed.is_empty()).then(|| trimmed.to_ascii_lowercase())
                    };
                    guard.insert(
                        signal.call_id.clone(),
                        ActiveCallState {
                            mesh_adpcm: signal.mesh_adpcm,
                            account_id: account_id.map(str::to_owned),
                            owner_pubkey,
                            created_at_ms: now,
                            view: view.clone(),
                            media_secret: *media_secret,
                            prev_media_secret: None,
                            tx_frame_seq: 0,
                            rx_max_seq: 0,
                            rx_window_bitmap: 0,
                            prev_rx_max_seq: 0,
                            prev_rx_bitmap: 0,
                        },
                    );
                }
                Ok(view)
            }
            "ringing" => {
                let st = guard
                    .get_mut(&signal.call_id)
                    .ok_or(EngineError::InvalidRequest)?;
                if let (Some(aid), Some(ex_aid)) = (account_id, st.account_id.as_deref())
                    && aid != ex_aid
                {
                    return Err(EngineError::InvalidRequest);
                }
                if st.view.conversation_id != conv_id {
                    return Err(EngineError::InvalidRequest);
                }
                if st.view.state == "dialing" {
                    st.view.state = "ringing".into();
                }
                Ok(st.view.clone())
            }
            "accept" => {
                let st = guard
                    .get_mut(&signal.call_id)
                    .ok_or(EngineError::InvalidRequest)?;
                if let (Some(aid), Some(ex_aid)) = (account_id, st.account_id.as_deref())
                    && aid != ex_aid
                {
                    return Err(EngineError::InvalidRequest);
                }
                if st.view.conversation_id != conv_id {
                    return Err(EngineError::InvalidRequest);
                }
                st.mesh_adpcm = signal.mesh_adpcm;
                st.view.state = "connected".into();
                st.view.revision = st.view.revision.max(signal.revision);
                Ok(st.view.clone())
            }
            "reject" | "busy" | "hangup" => {
                if let Some(existing) = guard.get(&signal.call_id) {
                    if let (Some(aid), Some(ex_aid)) = (account_id, existing.account_id.as_deref())
                        && aid != ex_aid
                    {
                        return Err(EngineError::InvalidRequest);
                    }
                    if existing.view.conversation_id != conv_id {
                        return Err(EngineError::InvalidRequest);
                    }
                }
                let removed = guard.remove(&signal.call_id);
                drop(guard);
                self.record_ended_tombstone(&signal.call_id);
                if let Some(st) = removed {
                    let mut view = st.view.clone();
                    view.state = match signal.action.as_str() {
                        "reject" => "rejected".into(),
                        "busy" => "busy".into(),
                        _ => "ended".into(),
                    };
                    Ok(view)
                } else {
                    Ok(CallSessionViewDto {
                        call_id: signal.call_id.clone(),
                        conversation_id: conv_id,
                        state: "ended".into(),
                        media_e2ee: true,
                        muted: false,
                        camera_enabled: false,
                        revision: signal.revision,
                        key_epoch: signal.key_epoch,
                        key_fingerprint: String::new(),
                        sframe_key_b64: None,
                        participant_id: None,
                        invitation_capability: None,
                        sfu_url: None,
                        join_token: None,
                    })
                }
            }
            "rekey" => {
                let st = guard
                    .get_mut(&signal.call_id)
                    .ok_or(EngineError::InvalidRequest)?;
                if let (Some(aid), Some(ex_aid)) = (account_id, st.account_id.as_deref())
                    && aid != ex_aid
                {
                    return Err(EngineError::InvalidRequest);
                }
                if st.view.conversation_id != conv_id {
                    return Err(EngineError::InvalidRequest);
                }
                if let Some(ref owner_pk) = st.owner_pubkey
                    && !signal.sender_pubkey.trim().eq_ignore_ascii_case(owner_pk)
                {
                    return Err(EngineError::InvalidRequest);
                }
                if signal.key_epoch <= st.view.key_epoch {
                    return Err(EngineError::IdempotencyConflict);
                }
                let sec_b64 = signal
                    .media_secret_b64
                    .as_deref()
                    .ok_or(EngineError::InvalidRequest)?;
                let decoded = Zeroizing::new(
                    BASE64_STD
                        .decode(sec_b64.trim())
                        .map_err(|_| EngineError::InvalidRequest)?,
                );
                if decoded.len() != 32 {
                    return Err(EngineError::InvalidRequest);
                }
                let prev_epoch = st.view.key_epoch;
                let prev_secret = st.media_secret;
                if let Some((_, ref mut old_prev)) = st.prev_media_secret {
                    old_prev.zeroize();
                }
                st.prev_media_secret = Some((prev_epoch, prev_secret));
                st.prev_rx_max_seq = st.rx_max_seq;
                st.prev_rx_bitmap = st.rx_window_bitmap;
                st.media_secret.copy_from_slice(&decoded);
                st.tx_frame_seq = 0;
                st.rx_max_seq = 0;
                st.rx_window_bitmap = 0;
                st.view.key_epoch = signal.key_epoch;
                st.view.revision = signal.revision.max(st.view.revision);
                st.view.key_fingerprint = sha256_hex(&st.media_secret);
                st.view.sframe_key_b64 = derive_livekit_sframe_key_b64(
                    &st.media_secret,
                    &signal.call_id,
                    st.view.key_epoch,
                );
                if let Some(cap) = signal
                    .invitation_capability
                    .as_deref()
                    .map(str::trim)
                    .filter(|s| !s.is_empty() && s.len() <= 256 && !s.chars().any(char::is_control))
                {
                    st.view.invitation_capability = Some(cap.to_owned());
                }
                Ok(st.view.clone())
            }
            _ => Err(EngineError::InvalidRequest),
        }
    }

    pub fn reject_or_busy_call(
        &self,
        call_id: &str,
        busy: bool,
    ) -> Result<CallSessionViewDto, EngineError> {
        let mut guard = self.calls.lock().map_err(|_| EngineError::SessionClosed)?;
        let st = guard.remove(call_id).ok_or(EngineError::InvalidRequest)?;
        drop(guard);
        self.record_ended_tombstone(call_id);
        let mut view = st.view.clone();
        view.state = if busy {
            "busy".into()
        } else {
            "rejected".into()
        };
        Ok(view)
    }

    /// Dismisses a locally ringing incoming call when a sibling device of the same account
    /// has already answered (`accept`) it elsewhere.
    pub fn dismiss_answered_elsewhere(
        &self,
        account_id: &str,
        call_id: &str,
        conversation_id: &str,
    ) -> Option<CallSessionViewDto> {
        let mut guard = self.calls.lock().ok()?;
        let should_dismiss = guard.get(call_id).is_some_and(|st| {
            st.account_id.as_deref().is_none_or(|aid| aid == account_id)
                && st.view.conversation_id == conversation_id
                && st.view.state == "ringing"
                && st.view.participant_id.is_none()
        });
        if !should_dismiss {
            return None;
        }
        let st = guard.remove(call_id)?;
        drop(guard);
        self.record_ended_tombstone(call_id);
        let mut view = st.view.clone();
        view.state = "ended".into();
        Some(view)
    }

    /// Updates call membership via `PATCH /v1/calls/{call_id}` (optimistic revision CAS)
    /// and automatically ratchets the client-held E2EE media key epoch.
    pub async fn update_call_membership(
        &self,
        store: &ClientStore,
        account_id: &str,
        call_id: &str,
        add_participants: &[String],
        remove_participants: &[String],
    ) -> Result<CallSessionViewDto, EngineError> {
        if !is_safe_call_path_id(call_id) {
            return Err(EngineError::InvalidRequest);
        }
        let (current_rev, current_epoch) = {
            let guard = self.calls.lock().map_err(|_| EngineError::SessionClosed)?;
            let st = guard.get(call_id).ok_or(EngineError::InvalidRequest)?;
            if st
                .account_id
                .as_deref()
                .is_some_and(|aid| aid != account_id)
            {
                return Err(EngineError::InvalidRequest);
            }
            (st.view.revision, st.view.key_epoch)
        };
        let endpoints = store.get_endpoints(account_id)?;
        let mut new_rev = current_rev + 1;
        let next_epoch = current_epoch.max(1) + 1;
        let fresh_cap = BASE64_URL.encode(random_bytes::<32>());
        let fresh_cap_digest = sha256_hex(fresh_cap.as_bytes());
        let mut new_cap: Option<String> = Some(fresh_cap);

        if !endpoints.call_url.trim().is_empty()
            && let Ok(Some(signer)) = store.account_nostr_signer(account_id)
        {
            let base = endpoints.call_url.trim().trim_end_matches('/');
            let http = http_client_for_account(store, account_id, base).await?;

            // Fetch current call state (`invitees`, `revision`) first.
            let get_url = format!("{base}/v1/calls/{call_id}");
            let get_auth =
                build_nip98_authorization_for_signer(&signer, &get_url, "GET", b"").await?;
            let get_resp = http
                .get(&get_url)
                .header("Authorization", get_auth)
                .send()
                .await
                .map_err(|_| EngineError::RelayRejected)?;
            if !get_resp.status().is_success() {
                return Err(EngineError::RelayRejected);
            }
            let call_json: serde_json::Value =
                read_bounded_json(get_resp, MAX_HTTP_JSON_BYTES).await?;
            let server_rev = call_json
                .get("revision")
                .and_then(|v| v.as_u64())
                .unwrap_or(current_rev);

            let mut invitees: Vec<String> = call_json
                .get("invitees")
                .and_then(|v| v.as_array())
                .map(|arr| {
                    arr.iter()
                        .filter_map(|x| x.as_str().map(str::to_owned))
                        .collect()
                })
                .unwrap_or_default();
            for p in add_participants {
                let norm = p.trim().to_ascii_lowercase();
                if norm.len() == 64
                    && norm.chars().all(|c| c.is_ascii_hexdigit())
                    && !invitees.contains(&norm)
                {
                    invitees.push(norm);
                }
            }
            for rem in remove_participants {
                let norm = rem.trim().to_ascii_lowercase();
                invitees.retain(|x| x != &norm);
            }
            if invitees.is_empty() {
                invitees.push(signer.public_key().to_hex());
            }
            invitees.sort();
            invitees.dedup();
            invitees.truncate(31);

            let patch_url = format!("{base}/v1/calls/{call_id}");
            let body = serde_json::to_vec(&serde_json::json!({
                "invitees": invitees,
                "join_capability_digest": fresh_cap_digest,
                "key_epoch": next_epoch,
            }))
            .map_err(|_| EngineError::CryptoFailure)?;
            let auth =
                build_nip98_authorization_for_signer(&signer, &patch_url, "PATCH", &body).await?;
            let resp = http
                .patch(&patch_url)
                .header("Authorization", auth)
                .header("If-Match", format!("\"{server_rev}\""))
                .header("Content-Type", "application/json")
                .body(body)
                .send()
                .await
                .map_err(|_| EngineError::RelayRejected)?;
            if resp.status().as_u16() == 412 {
                return Err(EngineError::IdempotencyConflict);
            }
            if !resp.status().is_success() {
                return Err(EngineError::RelayRejected);
            }
            let json: serde_json::Value = read_bounded_json(resp, MAX_HTTP_JSON_BYTES).await?;
            new_rev = json
                .get("revision")
                .and_then(|v| v.as_u64())
                .unwrap_or(server_rev + 1);
            if let Some(cap) = json
                .get("invitation_capability")
                .and_then(|v| v.as_str())
                .map(str::trim)
                .filter(|s| !s.is_empty() && s.len() <= 256 && !s.chars().any(char::is_control))
            {
                new_cap = Some(cap.to_owned());
            }
        }

        let mut guard = self.calls.lock().map_err(|_| EngineError::SessionClosed)?;
        let st = guard.get_mut(call_id).ok_or(EngineError::InvalidRequest)?;
        if st
            .account_id
            .as_deref()
            .is_some_and(|aid| aid != account_id)
        {
            return Err(EngineError::InvalidRequest);
        }
        let next = ratchet_media_secret(&st.media_secret)?;
        if !remove_participants.is_empty() {
            if let Some((_, ref mut prev)) = st.prev_media_secret {
                prev.zeroize();
            }
            st.prev_media_secret = None;
            st.prev_rx_max_seq = 0;
            st.prev_rx_bitmap = 0;
        } else {
            let prev_epoch = st.view.key_epoch;
            let prev_secret = st.media_secret;
            if let Some((_, ref mut old_prev)) = st.prev_media_secret {
                old_prev.zeroize();
            }
            st.prev_media_secret = Some((prev_epoch, prev_secret));
            st.prev_rx_max_seq = st.rx_max_seq;
            st.prev_rx_bitmap = st.rx_window_bitmap;
        }
        st.media_secret.copy_from_slice(next.as_ref());
        st.tx_frame_seq = 0;
        st.rx_max_seq = 0;
        st.rx_window_bitmap = 0;
        st.view.revision = new_rev;
        st.view.key_epoch = next_epoch;
        st.view.key_fingerprint = sha256_hex(&st.media_secret);
        st.view.sframe_key_b64 =
            derive_livekit_sframe_key_b64(&st.media_secret, call_id, next_epoch);
        if let Some(cap) = new_cap {
            st.view.invitation_capability = Some(cap);
        }
        Ok(st.view.clone())
    }
}

/// Establishes an Auxiliary Service session per `api/relaychat-services.openapi.yaml`
/// (`POST /v1/sessions/challenges` -> EdDSA JWS -> `POST /v1/sessions` with NIP-98 + `Idempotency-Key`).
pub async fn register_device_with_auxiliary(
    store: &ClientStore,
    account_id: &str,
    platform: &str,
) -> Result<serde_json::Value, EngineError> {
    let secrets = store.load_account_secrets(account_id)?;
    let endpoints = store.get_endpoints(account_id)?;
    let signer = store
        .account_nostr_signer(account_id)?
        .ok_or(EngineError::InvalidRequest)?;
    let base = endpoints.service_url.trim().trim_end_matches('/');
    if base.is_empty() {
        return Err(EngineError::InvalidRelay);
    }
    let nostr_pk_hex = signer.public_key().to_hex();
    let device_pub_b64 = store.device_public_b64(account_id)?;
    let device_sk = secrets.device_ed25519_secret()?;
    let http = http_client_for_account(store, account_id, base).await?;

    // Step 1: Anonymous rate-limited challenge (`POST /v1/sessions/challenges`)
    let challenge_url = format!("{base}/v1/sessions/challenges");
    let c_body = serde_json::to_vec(&serde_json::json!({
        "nostr_public_key": nostr_pk_hex,
        "device_public_key": device_pub_b64,
    }))
    .map_err(|_| EngineError::CryptoFailure)?;
    let c_resp = http
        .post(&challenge_url)
        .header("Content-Type", "application/json")
        .body(c_body)
        .send()
        .await
        .map_err(|_| EngineError::RelayRejected)?;
    if !c_resp.status().is_success() {
        return Err(EngineError::RelayRejected);
    }
    let c_json: serde_json::Value = read_bounded_json(c_resp, MAX_HTTP_JSON_BYTES).await?;
    let challenge_id = c_json
        .get("challenge_id")
        .and_then(|v| v.as_str())
        .ok_or(EngineError::RelayRejected)?;
    let nonce = c_json
        .get("nonce")
        .and_then(|v| v.as_str())
        .ok_or(EngineError::RelayRejected)?;
    let audience = c_json
        .get("audience")
        .and_then(|v| v.as_str())
        .ok_or(EngineError::RelayRejected)?;

    // Step 2: EdDSA JWS proof + NIP-98 session establishment (`POST /v1/sessions`)
    let sessions_url = format!("{base}/v1/sessions");
    let exp_secs = (now_ms() / 1000) + 120;
    let proof_jws = sign_device_proof_jws(
        &device_sk,
        challenge_id,
        nonce,
        audience,
        &nostr_pk_hex,
        exp_secs,
    )?;
    let clean_platform: String = platform
        .trim()
        .chars()
        .filter(|c| !c.is_control())
        .take(32)
        .collect();
    let label = format!(
        "RelayChat ({})",
        if clean_platform.is_empty() {
            "client"
        } else {
            &clean_platform
        }
    );
    let s_body = serde_json::to_vec(&serde_json::json!({
        "challenge_id": challenge_id,
        "nostr_public_key": nostr_pk_hex,
        "device_public_key": device_pub_b64,
        "device_label": label,
        "device_proof_jws": proof_jws,
    }))
    .map_err(|_| EngineError::CryptoFailure)?;
    let s_auth =
        build_nip98_authorization_for_signer(&signer, &sessions_url, "POST", &s_body).await?;
    let s_resp = http
        .post(&sessions_url)
        .header("Authorization", s_auth)
        .header("Idempotency-Key", Uuid::new_v4().to_string())
        .header("Content-Type", "application/json")
        .body(s_body)
        .send()
        .await
        .map_err(|_| EngineError::RelayRejected)?;
    if !s_resp.status().is_success() {
        return Err(EngineError::RelayRejected);
    }
    let tokens: serde_json::Value = read_bounded_json(s_resp, MAX_HTTP_JSON_BYTES).await?;
    let valid_access = tokens
        .get("access_token")
        .and_then(|v| v.as_str())
        .is_some_and(|t| !t.is_empty() && t.len() <= 4096 && !t.chars().any(char::is_control));
    if !valid_access {
        return Err(EngineError::RelayRejected);
    }
    let serialized = Zeroizing::new(tokens.to_string());
    let _ = store.put_setting(account_id, "aux.session", &serialized);
    Ok(tokens)
}

/// Fetches bootstrap relays and service capabilities from `/v1/relays/bootstrap`.
pub async fn fetch_bootstrap_relays(service_url: &str) -> Result<serde_json::Value, EngineError> {
    let base = service_url.trim().trim_end_matches('/');
    if base.is_empty() {
        return Err(EngineError::InvalidRelay);
    }
    let http = http_client_for(base).await?;
    let resp = http
        .get(format!("{base}/v1/relays/bootstrap"))
        .send()
        .await
        .map_err(|_| EngineError::RelayRejected)?;
    if !resp.status().is_success() {
        return Err(EngineError::RelayRejected);
    }
    read_bounded_json(resp, MAX_HTTP_JSON_BYTES).await
}
