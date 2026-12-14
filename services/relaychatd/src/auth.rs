#![allow(clippy::result_unit_err)]

use std::collections::HashSet;
use std::sync::Once;
use std::time::{SystemTime, UNIX_EPOCH};

use aes_gcm::aead::{Aead, KeyInit, Payload};
use aes_gcm::{Aes256Gcm, Nonce};
use base64::Engine;
use base64::engine::general_purpose::{
    STANDARD as B64_STD, STANDARD_NO_PAD as B64_STD_NP, URL_SAFE as B64_URL,
    URL_SAFE_NO_PAD as B64_URL_NP,
};
use ed25519_dalek::{Signature, VerifyingKey};
use hmac::{Hmac, Mac};
use nostr::prelude::Event;
use rand::RngCore;
use serde::Deserialize;
use serde_json::{Value, json};
use sha2::{Digest, Sha256};

pub const MAX_AUTH_HEADER_BYTES: usize = 16 * 1024;
pub const MAX_EVENT_TAGS: usize = 64;

static CRYPTO_INIT: Once = Once::new();

#[allow(deprecated)]
pub fn ensure_crypto_provider() {
    CRYPTO_INIT.call_once(|| {
        let _ = rustls::crypto::ring::default_provider().install_default();
    });
}

#[allow(deprecated)]
pub fn tls_client_config() -> rustls::ClientConfig {
    ensure_crypto_provider();
    let mut roots = rustls::RootCertStore::empty();
    roots.extend(webpki_roots::TLS_SERVER_ROOTS.iter().cloned());
    let mut cfg = rustls::ClientConfig::builder_with_provider(std::sync::Arc::new(
        rustls::crypto::ring::default_provider(),
    ))
    .with_safe_default_protocol_versions()
    .expect("valid TLS versions")
    .with_root_certificates(roots)
    .with_no_client_auth();
    cfg.alpn_protocols = vec![b"h2".to_vec(), b"http/1.1".to_vec()];
    cfg
}

pub fn now_unix_secs() -> i64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_secs() as i64)
        .unwrap_or(0)
}

pub fn format_rfc3339_utc(unix_secs: i64) -> String {
    let z = unix_secs.div_euclid(86_400) + 719_468;
    let era = if z >= 0 { z } else { z - 146_096 } / 146_097;
    let doe = (z - era * 146_097) as u64;
    let yoe = (doe - doe / 1460 + doe / 36524 - doe / 146_096) / 365;
    let y = yoe as i64 + era * 400;
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    let mp = (5 * doy + 2) / 153;
    let d = doy - (153 * mp + 2) / 5 + 1;
    let m = if mp < 10 { mp + 3 } else { mp - 9 };
    let year = if m <= 2 { y + 1 } else { y };
    let sod = unix_secs.rem_euclid(86_400);
    let hh = sod / 3600;
    let mm = (sod % 3600) / 60;
    let ss = sod % 60;
    format!("{year:04}-{m:02}-{d:02}T{hh:02}:{mm:02}:{ss:02}.000000000Z")
}

pub fn parse_rfc3339_utc(raw: &str) -> Option<i64> {
    let s = raw.trim();
    if s.len() < 20 {
        return None;
    }
    let year: i64 = s.get(0..4)?.parse().ok()?;
    if s.as_bytes().get(4) != Some(&b'-')
        || s.as_bytes().get(7) != Some(&b'-')
        || !matches!(s.as_bytes().get(10), Some(b'T' | b't'))
        || s.as_bytes().get(13) != Some(&b':')
        || s.as_bytes().get(16) != Some(&b':')
    {
        return None;
    }
    let month: u32 = s.get(5..7)?.parse().ok()?;
    let day: u32 = s.get(8..10)?.parse().ok()?;
    let hh: i64 = s.get(11..13)?.parse().ok()?;
    let mm: i64 = s.get(14..16)?.parse().ok()?;
    let ss: i64 = s.get(17..19)?.parse().ok()?;
    if !(1..=12).contains(&month)
        || !(0..=23).contains(&hh)
        || !(0..=59).contains(&mm)
        || !(0..=59).contains(&ss)
    {
        return None;
    }
    let is_leap = (year % 4 == 0 && year % 100 != 0) || (year % 400 == 0);
    let max_day = match month {
        1 | 3 | 5 | 7 | 8 | 10 | 12 => 31,
        4 | 6 | 9 | 11 => 30,
        2 => {
            if is_leap {
                29
            } else {
                28
            }
        }
        _ => return None,
    };
    if !(1..=max_day).contains(&day) {
        return None;
    }
    let y = if month <= 2 { year - 1 } else { year };
    let era = if y >= 0 { y } else { y - 399 } / 400;
    let yoe = (y - era * 400) as u64;
    let m_adj = if month > 2 {
        (month - 3) as u64
    } else {
        (month + 9) as u64
    };
    let doy = (153 * m_adj + 2) / 5 + (day as u64) - 1;
    let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy;
    let days = era * 146_097 + (doe as i64) - 719_468;
    let mut ts = days * 86_400 + hh * 3600 + mm * 60 + ss;
    // Parse optional fractional seconds and mandatory UTC 'Z' or [+-]HH:MM timezone offset.
    let mut rest = &s[19..];
    if let Some(after_dot) = rest.strip_prefix('.') {
        let frac_len = after_dot.bytes().take_while(|b| b.is_ascii_digit()).count();
        if frac_len == 0 {
            return None;
        }
        rest = &after_dot[frac_len..];
    }
    if rest.eq_ignore_ascii_case("Z") {
        Some(ts)
    } else if rest.len() == 6
        && matches!(rest.as_bytes()[0], b'+' | b'-')
        && rest.as_bytes()[3] == b':'
    {
        let oh: i64 = rest.get(1..3)?.parse().ok()?;
        let om: i64 = rest.get(4..6)?.parse().ok()?;
        if !(0..=23).contains(&oh) || !(0..=59).contains(&om) {
            return None;
        }
        let offset_secs = oh * 3600 + om * 60;
        if rest.as_bytes()[0] == b'+' {
            ts -= offset_secs;
        } else {
            ts += offset_secs;
        }
        Some(ts)
    } else {
        None
    }
}

pub fn sha256_bytes(data: &[u8]) -> [u8; 32] {
    let mut h = Sha256::new();
    h.update(data);
    h.finalize().into()
}

pub fn sha256_hex(data: &[u8]) -> String {
    hex::encode(sha256_bytes(data))
}

pub fn random_token_b64url(num_bytes: usize) -> (String, [u8; 32]) {
    let mut buf = vec![0u8; num_bytes];
    rand::thread_rng().fill_bytes(&mut buf);
    let tok = B64_URL_NP.encode(&buf);
    let digest = sha256_bytes(tok.as_bytes());
    (tok, digest)
}

pub fn has_control_chars(s: &str) -> bool {
    s.chars()
        .any(|c| (c as u32) < 0x20 || ((c as u32) >= 0x7f && (c as u32) <= 0x9f))
}

pub fn is_hex64(s: &str) -> bool {
    s.len() == 64 && s.bytes().all(|b| b.is_ascii_hexdigit())
}

pub fn constant_time_eq(a: &[u8], b: &[u8]) -> bool {
    if a.len() != b.len() {
        return false;
    }
    let mut diff = 0u8;
    for (&x, &y) in a.iter().zip(b.iter()) {
        diff |= x ^ y;
    }
    diff == 0
}

fn decode_b64_flexible(s: &str) -> Result<Vec<u8>, ()> {
    let t = s.trim();
    B64_STD
        .decode(t)
        .or_else(|_| B64_STD_NP.decode(t))
        .or_else(|_| B64_URL.decode(t))
        .or_else(|_| B64_URL_NP.decode(t))
        .map_err(|_| ())
}

#[derive(Debug, Clone)]
pub struct VerifiedNostrAuth {
    pub event_id: String,
    pub pubkey: String,
    pub created_at: i64,
    pub kind: u16,
    pub tags: Vec<Vec<String>>,
}

pub fn parse_and_verify_nostr_event(auth_header: &str) -> Result<VerifiedNostrAuth, ()> {
    if auth_header.is_empty() || auth_header.len() > MAX_AUTH_HEADER_BYTES {
        return Err(());
    }
    let mut parts = auth_header.trim().splitn(2, ' ');
    let scheme = parts.next().ok_or(())?;
    let token = parts.next().ok_or(())?;
    if !scheme.eq_ignore_ascii_case("Nostr") {
        return Err(());
    }
    let raw_json = decode_b64_flexible(token)?;
    if raw_json.is_empty() || raw_json.len() > MAX_AUTH_HEADER_BYTES {
        return Err(());
    }
    let ev: Event = serde_json::from_slice(&raw_json).map_err(|_| ())?;
    if ev.content.len() > 4096 || ev.tags.len() > MAX_EVENT_TAGS {
        return Err(());
    }
    for tag in ev.tags.iter() {
        let s = tag.as_slice();
        if s.len() > 16 || s.iter().any(|e| e.len() > 4096) {
            return Err(());
        }
    }
    ev.verify().map_err(|_| ())?;
    Ok(VerifiedNostrAuth {
        event_id: ev.id.to_hex(),
        pubkey: ev.pubkey.to_hex(),
        created_at: ev.created_at.as_secs() as i64,
        kind: ev.kind.as_u16(),
        tags: ev.tags.iter().map(|t| t.as_slice().to_vec()).collect(),
    })
}

fn unique_tag_value<'a>(tags: &'a [Vec<String>], key: &str) -> Result<Option<&'a str>, ()> {
    let mut found: Option<&'a str> = None;
    for t in tags {
        if t.first().map(String::as_str) == Some(key) {
            if t.len() < 2 || found.is_some() {
                return Err(());
            }
            found = Some(t[1].as_str());
        }
    }
    Ok(found)
}

/// Verifies NIP-98 (`kind 27235`) with exact URL, method, ±60s freshness,
/// duplicate-tag rejection, and mandatory SHA-256 payload binding on non-empty bodies.
pub fn verify_nip98(
    auth_header: &str,
    exact_url: &str,
    method: &str,
    body: &[u8],
    now_secs: i64,
) -> Result<VerifiedNostrAuth, ()> {
    let ev = parse_and_verify_nostr_event(auth_header)?;
    if ev.kind != 27235 {
        return Err(());
    }
    let diff = now_secs - ev.created_at;
    if !(-60..=60).contains(&diff) {
        return Err(());
    }
    if unique_tag_value(&ev.tags, "u")? != Some(exact_url) {
        return Err(());
    }
    let m = unique_tag_value(&ev.tags, "method")?.ok_or(())?;
    if !m.eq_ignore_ascii_case(method) {
        return Err(());
    }
    let p_opt = unique_tag_value(&ev.tags, "payload")?;
    let expected_hash = sha256_hex(body);
    if let Some(p) = p_opt {
        if !is_hex64(p) || !p.eq_ignore_ascii_case(&expected_hash) {
            return Err(());
        }
    } else if !body.is_empty() {
        return Err(());
    }
    Ok(ev)
}

/// Verifies Blossom BUD-11 (`kind 24242`) scoped to action, origin, expiration, and optional SHA-256.
pub fn verify_bud11(
    auth_header: &str,
    expected_action: &str,
    expected_origin: &str,
    expected_sha256: &str,
    now_secs: i64,
) -> Result<VerifiedNostrAuth, ()> {
    let ev = parse_and_verify_nostr_event(auth_header)?;
    if ev.kind != 24242 {
        return Err(());
    }
    if ev.created_at > now_secs + 300 || ev.created_at < now_secs - 86_400 {
        return Err(());
    }
    if unique_tag_value(&ev.tags, "t")? != Some(expected_action) {
        return Err(());
    }
    let exp_str = unique_tag_value(&ev.tags, "expiration")?.ok_or(())?;
    let exp_unix: i64 = exp_str.trim().parse().map_err(|_| ())?;
    if exp_unix <= now_secs || exp_unix > now_secs + 86_400 {
        return Err(());
    }
    if let Some(srv) = unique_tag_value(&ev.tags, "server")? {
        let clean = srv.trim();
        if clean.is_empty() {
            return Err(());
        }
        if !expected_origin.is_empty()
            && !clean
                .trim_end_matches('/')
                .eq_ignore_ascii_case(expected_origin.trim_end_matches('/'))
        {
            return Err(());
        }
    }
    let mut seen_x = HashSet::new();
    let mut x_matched = false;
    for t in &ev.tags {
        if t.first().map(String::as_str) == Some("x") {
            let raw_x = t.get(1).ok_or(())?.trim().to_ascii_lowercase();
            if !is_hex64(&raw_x) || !seen_x.insert(raw_x.clone()) {
                return Err(());
            }
            if !expected_sha256.is_empty() && raw_x.eq_ignore_ascii_case(expected_sha256) {
                x_matched = true;
            }
        }
    }
    if !expected_sha256.is_empty() && !x_matched {
        return Err(());
    }
    Ok(ev)
}

pub fn decode_ed25519_pubkey(pub_b64url: &str) -> Result<VerifyingKey, ()> {
    let raw = B64_URL_NP.decode(pub_b64url.trim()).map_err(|_| ())?;
    if raw.len() != 32
        || raw.iter().all(|&b| b == 0)
        || (raw[0] == 1 && raw[1..].iter().all(|&b| b == 0))
    {
        return Err(());
    }
    let arr: [u8; 32] = raw.try_into().map_err(|_| ())?;
    VerifyingKey::from_bytes(&arr).map_err(|_| ())
}

#[derive(Deserialize)]
struct JwsHeader {
    alg: String,
    #[serde(default)]
    typ: String,
    #[serde(default)]
    crit: Vec<String>,
}

#[derive(Deserialize)]
struct DeviceJwsClaims {
    challenge_id: String,
    nonce: String,
    aud: String,
    nostr_public_key: String,
    device_public_key: String,
    exp: i64,
}

pub fn verify_device_proof_jws(
    jws_compact: &str,
    expected_pub_b64: &str,
    expected_challenge_id: &str,
    expected_nonce_digest: &[u8; 32],
    expected_audience: &str,
    expected_nostr_pub_hex: &str,
    now_secs: i64,
) -> Result<(), ()> {
    let trimmed = jws_compact.trim();
    if trimmed.is_empty() || trimmed.len() > 4096 {
        return Err(());
    }
    let vk = decode_ed25519_pubkey(expected_pub_b64)?;
    let parts: Vec<&str> = trimmed.split('.').collect();
    if parts.len() != 3 {
        return Err(());
    }
    let hdr_bytes = B64_URL_NP.decode(parts[0]).map_err(|_| ())?;
    let hdr: JwsHeader = serde_json::from_slice(&hdr_bytes).map_err(|_| ())?;
    if hdr.alg != "EdDSA" || !hdr.crit.is_empty() {
        return Err(());
    }
    if !hdr.typ.is_empty() {
        let up = hdr.typ.trim().to_ascii_uppercase();
        if !matches!(up.as_str(), "JWT" | "JWS" | "DEVICE-PROOF+JWT") {
            return Err(());
        }
    }
    let sig_bytes = B64_URL_NP.decode(parts[2]).map_err(|_| ())?;
    let sig = Signature::from_slice(&sig_bytes).map_err(|_| ())?;
    let signing_input = format!("{}.{}", parts[0], parts[1]);
    vk.verify_strict(signing_input.as_bytes(), &sig)
        .map_err(|_| ())?;

    let payload_bytes = B64_URL_NP.decode(parts[1]).map_err(|_| ())?;
    let claims: DeviceJwsClaims = serde_json::from_slice(&payload_bytes).map_err(|_| ())?;
    if claims.challenge_id != expected_challenge_id
        || !(16..=256).contains(&claims.nonce.len())
        || !constant_time_eq(
            &sha256_bytes(claims.nonce.as_bytes()),
            expected_nonce_digest,
        )
        || claims.aud != expected_audience
        || !claims
            .nostr_public_key
            .eq_ignore_ascii_case(expected_nostr_pub_hex)
        || claims.device_public_key != expected_pub_b64
        || claims.exp <= now_secs
        || claims.exp > now_secs + 600
    {
        return Err(());
    }
    Ok(())
}

pub fn seal_gcm(key: &[u8; 32], aad: &[u8], plaintext: &[u8]) -> Result<Vec<u8>, ()> {
    let cipher = Aes256Gcm::new_from_slice(key).map_err(|_| ())?;
    let mut nonce_bytes = [0u8; 12];
    rand::thread_rng().fill_bytes(&mut nonce_bytes);
    let ct = cipher
        .encrypt(
            Nonce::from_slice(&nonce_bytes),
            Payload {
                msg: plaintext,
                aad,
            },
        )
        .map_err(|_| ())?;
    let mut out = Vec::with_capacity(12 + ct.len());
    out.extend_from_slice(&nonce_bytes);
    out.extend_from_slice(&ct);
    Ok(out)
}

pub fn open_gcm(key: &[u8; 32], aad: &[u8], blob: &[u8]) -> Result<Vec<u8>, ()> {
    if blob.len() < 12 + 16 {
        return Err(());
    }
    let cipher = Aes256Gcm::new_from_slice(key).map_err(|_| ())?;
    cipher
        .decrypt(
            Nonce::from_slice(&blob[..12]),
            Payload {
                msg: &blob[12..],
                aad,
            },
        )
        .map_err(|_| ())
}

fn sign_hs256_jwt(api_secret: &str, claims: &Value) -> Result<String, ()> {
    type HmacSha256 = Hmac<Sha256>;
    let hdr = json!({"alg": "HS256", "typ": "JWT"}).to_string();
    let payload = claims.to_string();
    let input = format!(
        "{}.{}",
        B64_URL_NP.encode(hdr.as_bytes()),
        B64_URL_NP.encode(payload.as_bytes())
    );
    let mut mac = <HmacSha256 as Mac>::new_from_slice(api_secret.as_bytes()).map_err(|_| ())?;
    mac.update(input.as_bytes());
    let sig = B64_URL_NP.encode(mac.finalize().into_bytes());
    Ok(format!("{input}.{sig}"))
}

pub fn mint_livekit_jwt(
    api_key: &str,
    api_secret: &str,
    room_id: &str,
    participant_id: &str,
    ttl_secs: i64,
    now_secs: i64,
) -> Result<String, ()> {
    let ck = api_key.trim();
    let cr = room_id.trim();
    let cp = participant_id.trim();
    if ck.is_empty()
        || ck.len() > 128
        || has_control_chars(ck)
        || api_secret.len() < 16
        || has_control_chars(api_secret)
        || cr.is_empty()
        || cr.len() > 128
        || has_control_chars(cr)
        || cp.is_empty()
        || cp.len() > 128
        || has_control_chars(cp)
    {
        return Err(());
    }
    let ttl = if (1..=60).contains(&ttl_secs) {
        ttl_secs
    } else {
        60
    };
    let (jti, _) = random_token_b64url(16);
    sign_hs256_jwt(
        api_secret,
        &json!({
            "iss": ck,
            "sub": cp,
            "jti": jti,
            "iat": now_secs,
            "nbf": now_secs,
            "exp": now_secs + ttl,
            "video": {
                "room": cr,
                "roomJoin": true,
                "roomAdmin": false,
                "canPublish": true,
                "canSubscribe": true,
                "canUpdateOwnMetadata": false
            }
        }),
    )
}

pub fn mint_livekit_admin_jwt(
    api_key: &str,
    api_secret: &str,
    room_id: &str,
    ttl_secs: i64,
    now_secs: i64,
) -> Result<String, ()> {
    let ck = api_key.trim();
    let cr = room_id.trim();
    if ck.is_empty()
        || ck.len() > 128
        || has_control_chars(ck)
        || api_secret.len() < 16
        || has_control_chars(api_secret)
        || cr.is_empty()
        || cr.len() > 128
        || has_control_chars(cr)
    {
        return Err(());
    }
    let ttl = if (1..=60).contains(&ttl_secs) {
        ttl_secs
    } else {
        30
    };
    let (jti, _) = random_token_b64url(16);
    sign_hs256_jwt(
        api_secret,
        &json!({
            "iss": ck,
            "jti": jti,
            "iat": now_secs,
            "nbf": now_secs,
            "exp": now_secs + ttl,
            "video": {
                "room": cr,
                "roomAdmin": true,
                "roomCreate": true
            }
        }),
    )
}
