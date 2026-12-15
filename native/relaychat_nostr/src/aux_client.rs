//! Full Auxiliary Services HTTP client implementing `api/relaychat-services.openapi.yaml`:
//! - `POST /v1/sessions/refresh` & `DELETE /v1/sessions/current`
//! - `GET /v1/devices`, `PATCH /v1/devices/{device_id}`, & `DELETE /v1/devices/{device_id}`
//! - `POST /v1/devices/{device_id}/push` & `DELETE /v1/devices/{device_id}/push`
//! - `GET /v1/preferences` & `PUT /v1/preferences` (`If-Match` CAS + local AEAD vault extension)
//! - `POST /v1/diagnostics` (consented allowlist counters + secret token rejection)

use base64::Engine;
use base64::engine::general_purpose::STANDARD as BASE64_STD;
use serde_json::{Value, json};
use uuid::Uuid;

use zeroize::Zeroizing;

use crate::calls::{
    build_nip98_authorization_for_signer, http_client_for_account, read_bounded_json,
    register_device_with_auxiliary,
};
use crate::crypto::{decrypt_field, derive_subkey, encrypt_field};
use crate::session::EngineError;
use crate::store::{ClientStore, now_ms};

const MAX_AUX_JSON_BYTES: usize = 256 * 1024;
const MAX_PREFERENCES_JSON_BYTES: usize = 64 * 1024;

fn rfc3339_now() -> String {
    let secs = (now_ms() / 1000) as i64;
    // Civil date conversion (Howard Hinnant algorithm) for zero-dependency UTC RFC3339 formatting
    let z = secs.div_euclid(86_400) + 719_468;
    let era = if z >= 0 { z } else { z - 146_096 } / 146_097;
    let doe = (z - era * 146_097) as u64;
    let yoe = (doe - doe / 1460 + doe / 36524 - doe / 146_096) / 365;
    let y = yoe as i64 + era * 400;
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    let mp = (5 * doy + 2) / 153;
    let d = doy - (153 * mp + 2) / 5 + 1;
    let m = if mp < 10 { mp + 3 } else { mp - 9 };
    let year = if m <= 2 { y + 1 } else { y };
    let sod = secs.rem_euclid(86_400);
    let hh = sod / 3600;
    let mm = (sod % 3600) / 60;
    let ss = sod % 60;
    format!("{year:04}-{m:02}-{d:02}T{hh:02}:{mm:02}:{ss:02}Z")
}

fn is_safe_path_segment(seg: &str) -> bool {
    let t = seg.trim();
    !t.is_empty()
        && t.len() <= 128
        && t != "."
        && t != ".."
        && t.bytes()
            .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'-' | b'_' | b'.'))
}

fn service_base(store: &ClientStore, account_id: &str) -> Result<String, EngineError> {
    let endpoints = store.get_endpoints(account_id)?;
    let base = endpoints
        .service_url
        .trim()
        .trim_end_matches('/')
        .to_owned();
    if base.is_empty() {
        return Err(EngineError::InvalidRelay);
    }
    Ok(base)
}

async fn bearer_access_token(
    store: &ClientStore,
    account_id: &str,
) -> Result<(Zeroizing<String>, String), EngineError> {
    let _base = service_base(store, account_id)?;
    if let Ok(Some(saved)) = store.get_setting(account_id, "aux.session") {
        let saved_z = Zeroizing::new(saved);
        if let Ok(val) = serde_json::from_str::<Value>(&saved_z)
            && let Some(tok) = val.get("access_token").and_then(|v| v.as_str())
            && !tok.is_empty()
        {
            let dev_id = val
                .get("device_id")
                .and_then(|v| v.as_str())
                .unwrap_or("")
                .to_owned();
            return Ok((Zeroizing::new(tok.to_owned()), dev_id));
        }
    }
    let fresh = register_device_with_auxiliary(store, account_id, std::env::consts::OS).await?;
    let tok = fresh
        .get("access_token")
        .and_then(|v| v.as_str())
        .ok_or(EngineError::RelayRejected)?
        .to_owned();
    let dev_id = fresh
        .get("device_id")
        .and_then(|v| v.as_str())
        .unwrap_or("")
        .to_owned();
    Ok((Zeroizing::new(tok), dev_id))
}

async fn recover_bearer_token_after_401(
    store: &ClientStore,
    account_id: &str,
) -> Result<(Zeroizing<String>, String), EngineError> {
    let refreshed = match aux_refresh_session(store, account_id).await {
        Ok(val) => val,
        Err(_) => register_device_with_auxiliary(store, account_id, std::env::consts::OS).await?,
    };
    let tok = refreshed
        .get("access_token")
        .and_then(|v| v.as_str())
        .ok_or(EngineError::RelayRejected)?
        .to_owned();
    let dev_id = refreshed
        .get("device_id")
        .and_then(|v| v.as_str())
        .unwrap_or("")
        .to_owned();
    Ok((Zeroizing::new(tok), dev_id))
}

pub async fn aux_refresh_session(
    store: &ClientStore,
    account_id: &str,
) -> Result<Value, EngineError> {
    let base = service_base(store, account_id)?;
    let saved_str = Zeroizing::new(
        store
            .get_setting(account_id, "aux.session")?
            .ok_or(EngineError::SessionClosed)?,
    );
    let saved: Value = serde_json::from_str(&saved_str).map_err(|_| EngineError::InvalidRequest)?;
    let refresh_token = Zeroizing::new(
        saved
            .get("refresh_token")
            .and_then(|v| v.as_str())
            .ok_or(EngineError::SessionClosed)?
            .to_owned(),
    );
    let prior_dev_id = saved
        .get("device_id")
        .and_then(|v| v.as_str())
        .unwrap_or("")
        .to_owned();
    let resp = http_client_for_account(store, account_id, &base)
        .await?
        .post(format!("{base}/v1/sessions/refresh"))
        .header("Idempotency-Key", Uuid::new_v4().to_string())
        .json(&json!({ "refresh_token": refresh_token.as_str() }))
        .send()
        .await
        .map_err(|_| EngineError::RelayRejected)?;
    if matches!(resp.status().as_u16(), 401 | 403 | 409) {
        let _ = store.put_setting(account_id, "aux.session", "");
        return Err(EngineError::SessionClosed);
    }
    if !resp.status().is_success() {
        return Err(EngineError::RelayRejected);
    }
    let mut tokens: Value = read_bounded_json(resp, MAX_AUX_JSON_BYTES).await?;
    let valid_access = tokens
        .get("access_token")
        .and_then(|v| v.as_str())
        .is_some_and(|t| !t.is_empty() && t.len() <= 4096 && !t.chars().any(char::is_control));
    if !valid_access {
        return Err(EngineError::RelayRejected);
    }
    if tokens
        .get("device_id")
        .and_then(|v| v.as_str())
        .unwrap_or("")
        .is_empty()
        && !prior_dev_id.is_empty()
        && let Some(obj) = tokens.as_object_mut()
    {
        obj.insert("device_id".into(), Value::String(prior_dev_id));
    }
    let serialized = Zeroizing::new(tokens.to_string());
    let _ = store.put_setting(account_id, "aux.session", &serialized);
    Ok(tokens)
}

pub async fn aux_revoke_current_session(
    store: &ClientStore,
    account_id: &str,
) -> Result<(), EngineError> {
    let base = service_base(store, account_id)?;
    let Some(saved) = store.get_setting(account_id, "aux.session")? else {
        return Ok(());
    };
    let saved_z = Zeroizing::new(saved);
    if saved_z.trim().is_empty() {
        return Ok(());
    }
    let Some(token) = serde_json::from_str::<Value>(&saved_z)
        .ok()
        .and_then(|v| {
            v.get("access_token")
                .and_then(|s| s.as_str())
                .map(|s| Zeroizing::new(s.to_owned()))
        })
        .filter(|s| !s.is_empty())
    else {
        let _ = store.put_setting(account_id, "aux.session", "");
        return Ok(());
    };
    let resp = http_client_for_account(store, account_id, &base)
        .await?
        .delete(format!("{base}/v1/sessions/current"))
        .bearer_auth(token.as_str())
        .send()
        .await
        .map_err(|_| EngineError::RelayRejected)?;
    if !resp.status().is_success() && resp.status().as_u16() != 401 {
        return Err(EngineError::RelayRejected);
    }
    let _ = store.put_setting(account_id, "aux.session", "");
    Ok(())
}

pub async fn aux_list_devices(store: &ClientStore, account_id: &str) -> Result<Value, EngineError> {
    let base = service_base(store, account_id)?;
    let client = http_client_for_account(store, account_id, &base).await?;
    let (mut token, _) = bearer_access_token(store, account_id).await?;
    let mut resp = client
        .get(format!("{base}/v1/devices"))
        .bearer_auth(&*token)
        .send()
        .await
        .map_err(|_| EngineError::RelayRejected)?;
    if resp.status().as_u16() == 401 {
        (token, _) = recover_bearer_token_after_401(store, account_id).await?;
        resp = client
            .get(format!("{base}/v1/devices"))
            .bearer_auth(&*token)
            .send()
            .await
            .map_err(|_| EngineError::RelayRejected)?;
    }
    if !resp.status().is_success() {
        return Err(EngineError::RelayRejected);
    }
    read_bounded_json(resp, MAX_AUX_JSON_BYTES).await
}

pub async fn aux_rename_device(
    store: &ClientStore,
    account_id: &str,
    device_id: &str,
    label: &str,
    expected_revision: u64,
) -> Result<Value, EngineError> {
    if !is_safe_path_segment(device_id)
        || label.trim().is_empty()
        || label.trim().len() > 128
        || label.trim().chars().any(char::is_control)
    {
        return Err(EngineError::InvalidRequest);
    }
    let base = service_base(store, account_id)?;
    let client = http_client_for_account(store, account_id, &base).await?;
    let (mut token, _) = bearer_access_token(store, account_id).await?;
    let url = format!("{base}/v1/devices/{}", device_id.trim());
    let body = json!({ "label": label.trim() });
    let mut resp = client
        .patch(&url)
        .bearer_auth(&*token)
        .header("If-Match", format!("\"{expected_revision}\""))
        .json(&body)
        .send()
        .await
        .map_err(|_| EngineError::RelayRejected)?;
    if resp.status().as_u16() == 401 {
        (token, _) = recover_bearer_token_after_401(store, account_id).await?;
        resp = client
            .patch(&url)
            .bearer_auth(&*token)
            .header("If-Match", format!("\"{expected_revision}\""))
            .json(&body)
            .send()
            .await
            .map_err(|_| EngineError::RelayRejected)?;
    }
    if resp.status().as_u16() == 412 || resp.status().as_u16() == 409 {
        return Err(EngineError::IdempotencyConflict);
    }
    if !resp.status().is_success() {
        return Err(EngineError::RelayRejected);
    }
    read_bounded_json(resp, MAX_AUX_JSON_BYTES).await
}

pub async fn aux_revoke_device(
    store: &ClientStore,
    account_id: &str,
    device_id: &str,
) -> Result<(), EngineError> {
    if !is_safe_path_segment(device_id) {
        return Err(EngineError::InvalidRequest);
    }
    let base = service_base(store, account_id)?;
    let client = http_client_for_account(store, account_id, &base).await?;
    let (mut token, _) = bearer_access_token(store, account_id).await?;
    let url = format!("{base}/v1/devices/{}", device_id.trim());
    let mut resp = client
        .delete(&url)
        .bearer_auth(&*token)
        .send()
        .await
        .map_err(|_| EngineError::RelayRejected)?;
    if resp.status().as_u16() == 401 {
        (token, _) = recover_bearer_token_after_401(store, account_id).await?;
        resp = client
            .delete(&url)
            .bearer_auth(&*token)
            .send()
            .await
            .map_err(|_| EngineError::RelayRejected)?;
    }
    if !resp.status().is_success() {
        return Err(EngineError::RelayRejected);
    }
    Ok(())
}

pub async fn aux_upsert_push_registration(
    store: &ClientStore,
    account_id: &str,
    device_id: Option<&str>,
    provider: &str,
    push_token: &str,
    wake_only: bool,
    _relay_hints: &[String],
) -> Result<Value, EngineError> {
    let clean_push_token = push_token.trim();
    if !wake_only
        || clean_push_token.is_empty()
        || clean_push_token.len() > 4096
        || clean_push_token
            .chars()
            .any(|c| c.is_control() || c.is_whitespace())
    {
        return Err(EngineError::InvalidRequest);
    }
    let raw_prov = provider.trim().to_ascii_lowercase();
    let norm_provider = match raw_prov.as_str() {
        "apns" | "ios" => "apns",
        "fcm" | "android" | "desktop" | "linux" => "fcm",
        "unifiedpush" => "unifiedpush",
        _ => return Err(EngineError::InvalidRequest),
    };
    let base = service_base(store, account_id)?;
    let client = http_client_for_account(store, account_id, &base).await?;
    let (mut bearer, mut current_dev_id) = bearer_access_token(store, account_id).await?;
    let mut target_dev = device_id
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(str::to_owned)
        .unwrap_or_else(|| current_dev_id.clone());
    if !is_safe_path_segment(&target_dev) {
        return Err(EngineError::InvalidRequest);
    }
    let idem = Uuid::new_v4().to_string();
    let body = json!({
        "provider": norm_provider,
        "token": clean_push_token,
        "consent": true,
        "consented_at": rfc3339_now(),
    });
    let mut resp = client
        .post(format!("{base}/v1/devices/{target_dev}/push"))
        .bearer_auth(&*bearer)
        .header("Idempotency-Key", &idem)
        .json(&body)
        .send()
        .await
        .map_err(|_| EngineError::RelayRejected)?;
    if resp.status().as_u16() == 401 {
        (bearer, current_dev_id) = recover_bearer_token_after_401(store, account_id).await?;
        if device_id.map(str::trim).unwrap_or("").is_empty() && !current_dev_id.is_empty() {
            if !is_safe_path_segment(&current_dev_id) {
                return Err(EngineError::InvalidRequest);
            }
            target_dev = current_dev_id;
        }
        resp = client
            .post(format!("{base}/v1/devices/{target_dev}/push"))
            .bearer_auth(&*bearer)
            .header("Idempotency-Key", &idem)
            .json(&body)
            .send()
            .await
            .map_err(|_| EngineError::RelayRejected)?;
    }
    if !resp.status().is_success() {
        return Err(EngineError::RelayRejected);
    }
    read_bounded_json(resp, MAX_AUX_JSON_BYTES).await
}

pub async fn aux_delete_push_registration(
    store: &ClientStore,
    account_id: &str,
    device_id: Option<&str>,
) -> Result<(), EngineError> {
    let base = service_base(store, account_id)?;
    let client = http_client_for_account(store, account_id, &base).await?;
    let (mut bearer, mut current_dev_id) = bearer_access_token(store, account_id).await?;
    let mut target_dev = device_id
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(str::to_owned)
        .unwrap_or_else(|| current_dev_id.clone());
    if !is_safe_path_segment(&target_dev) {
        return Err(EngineError::InvalidRequest);
    }
    let mut resp = client
        .delete(format!("{base}/v1/devices/{target_dev}/push"))
        .bearer_auth(&*bearer)
        .send()
        .await
        .map_err(|_| EngineError::RelayRejected)?;
    if resp.status().as_u16() == 401 {
        (bearer, current_dev_id) = recover_bearer_token_after_401(store, account_id).await?;
        if device_id.map(str::trim).unwrap_or("").is_empty() && !current_dev_id.is_empty() {
            if !is_safe_path_segment(&current_dev_id) {
                return Err(EngineError::InvalidRequest);
            }
            target_dev = current_dev_id;
        }
        resp = client
            .delete(format!("{base}/v1/devices/{target_dev}/push"))
            .bearer_auth(&*bearer)
            .send()
            .await
            .map_err(|_| EngineError::RelayRejected)?;
    }
    if !resp.status().is_success() {
        return Err(EngineError::RelayRejected);
    }
    Ok(())
}

/// Fetches non-secret allowlisted preferences from `/v1/preferences` (`value`, `revision`)
/// and merges any locally AEAD-encrypted extended preference keys.
pub async fn aux_get_preferences(
    store: &ClientStore,
    account_id: &str,
) -> Result<Value, EngineError> {
    let base = service_base(store, account_id)?;
    let client = http_client_for_account(store, account_id, &base).await?;
    let (mut bearer, _) = bearer_access_token(store, account_id).await?;
    let mut resp = client
        .get(format!("{base}/v1/preferences"))
        .bearer_auth(&*bearer)
        .send()
        .await
        .map_err(|_| EngineError::RelayRejected)?;
    if resp.status().as_u16() == 401 {
        (bearer, _) = recover_bearer_token_after_401(store, account_id).await?;
        resp = client
            .get(format!("{base}/v1/preferences"))
            .bearer_auth(&*bearer)
            .send()
            .await
            .map_err(|_| EngineError::RelayRejected)?;
    }
    if !resp.status().is_success() {
        return Err(EngineError::RelayRejected);
    }
    let env: Value = read_bounded_json(resp, MAX_AUX_JSON_BYTES).await?;
    let revision = env.get("revision").and_then(|v| v.as_u64()).unwrap_or(1);
    let server_val = env.get("value").cloned().unwrap_or_else(|| json!({}));

    let mut merged = server_val.clone();
    if let Ok(Some(cipher_b64)) = store.get_setting(account_id, "aux.preferences.cipher")
        && !cipher_b64.is_empty()
        && let Ok(secrets) = store.load_account_secrets(account_id)
        && let Ok(pk) = secrets.projection_key()
        && let Ok(pref_key) = derive_subkey(&pk, b"aux-prefs-v1")
        && let Ok(raw) = BASE64_STD.decode(cipher_b64)
        && let Ok(plain) = decrypt_field(&pref_key, account_id, "aux_preferences", "v1", &raw)
    {
        let plain_z = Zeroizing::new(plain);
        if let Ok(Value::Object(extra_map)) = serde_json::from_slice::<Value>(&plain_z)
            && let Some(obj) = merged.as_object_mut()
        {
            for (k, v) in extra_map {
                obj.entry(k).or_insert(v);
            }
        }
    }
    Ok(json!({
        "revision": revision,
        "value": server_val,
        "preferences": merged,
        "updated_at": env.get("updated_at").cloned().unwrap_or(Value::Null),
    }))
}

/// Persists `preferences` to `PUT /v1/preferences` with `If-Match` optimistic concurrency control
/// while encrypting any extended client-only fields locally with `ChaCha20-Poly1305`.
pub async fn aux_put_preferences(
    store: &ClientStore,
    account_id: &str,
    expected_revision: u64,
    preferences: &Value,
) -> Result<Value, EngineError> {
    if !preferences.is_object() {
        return Err(EngineError::InvalidRequest);
    }
    let plain =
        Zeroizing::new(serde_json::to_vec(preferences).map_err(|_| EngineError::InvalidRequest)?);
    if plain.len() > MAX_PREFERENCES_JSON_BYTES {
        return Err(EngineError::PayloadTooLarge);
    }
    let base = service_base(store, account_id)?;
    let client = http_client_for_account(store, account_id, &base).await?;
    let (mut bearer, _) = bearer_access_token(store, account_id).await?;
    // Persist local AEAD-encrypted extended preference keys only AFTER server CAS succeeds!
    let secrets = store.load_account_secrets(account_id)?;
    let pk = secrets.projection_key()?;
    let pref_key = derive_subkey(&pk, b"aux-prefs-v1")?;
    let cipher = encrypt_field(&pref_key, account_id, "aux_preferences", "v1", &plain)?;

    let raw_locale = preferences
        .get("locale")
        .and_then(|v| v.as_str())
        .unwrap_or("en")
        .trim();
    let locale = if raw_locale.to_ascii_lowercase().starts_with("zh") {
        "zh-CN"
    } else {
        "en"
    };
    let theme = match preferences
        .get("theme")
        .and_then(|v| v.as_str())
        .unwrap_or("system")
        .trim()
    {
        "light" => "light",
        "dark" => "dark",
        _ => "system",
    };
    let push_preview = match preferences
        .get("push_preview")
        .and_then(|v| v.as_str())
        .unwrap_or("none")
        .trim()
    {
        "count" => "count",
        _ => "none",
    };
    let server_body = json!({
        "locale": locale,
        "theme": theme,
        "push_preview": push_preview,
    });
    let mut resp = client
        .put(format!("{base}/v1/preferences"))
        .bearer_auth(&*bearer)
        .header("If-Match", format!("\"{expected_revision}\""))
        .json(&server_body)
        .send()
        .await
        .map_err(|_| EngineError::RelayRejected)?;
    if resp.status().as_u16() == 401 {
        (bearer, _) = recover_bearer_token_after_401(store, account_id).await?;
        resp = client
            .put(format!("{base}/v1/preferences"))
            .bearer_auth(&*bearer)
            .header("If-Match", format!("\"{expected_revision}\""))
            .json(&server_body)
            .send()
            .await
            .map_err(|_| EngineError::RelayRejected)?;
    }
    if resp.status().as_u16() == 412 || resp.status().as_u16() == 409 {
        return Err(EngineError::IdempotencyConflict);
    }
    if !resp.status().is_success() {
        return Err(EngineError::RelayRejected);
    }
    let env: Value = read_bounded_json(resp, MAX_AUX_JSON_BYTES).await?;
    let _ = store.put_setting(
        account_id,
        "aux.preferences.cipher",
        &BASE64_STD.encode(cipher),
    );
    let server_val = env.get("value").cloned().unwrap_or_else(|| {
        json!({
            "locale": locale,
            "theme": theme,
            "push_preview": push_preview,
        })
    });
    Ok(json!({
        "revision": env.get("revision").and_then(|v| v.as_u64()).unwrap_or(expected_revision + 1),
        "value": server_val,
        "preferences": preferences,
        "updated_at": env.get("updated_at").cloned().unwrap_or(Value::Null),
    }))
}

/// Submits a redacted diagnostic report to `POST /v1/diagnostics`, rejecting any accidental
/// secret tokens (`nsec1`, `ncryptsec1`) on the client side before transmitting allowlisted counters.
pub async fn aux_submit_diagnostics(
    store: &ClientStore,
    account_id: &str,
    client_version: &str,
    platform: &str,
    summary: &str,
    metrics: &Value,
) -> Result<Value, EngineError> {
    let clean_ver = client_version.trim();
    if clean_ver.is_empty() || clean_ver.len() > 64 || clean_ver.chars().any(char::is_control) {
        return Err(EngineError::InvalidRequest);
    }
    if summary.len() > 1024 {
        return Err(EngineError::PayloadTooLarge);
    }
    let contains_secret = |s: &str| {
        let lower = s.to_ascii_lowercase();
        lower.contains("nsec1")
            || lower.contains("ncryptsec1")
            || lower.contains("bunker://")
            || lower.contains("nostrconnect://")
            || lower.contains("nostr+walletconnect://")
            || lower.contains("rcpair1:")
            || lower.contains("rcbackup1")
            || lower.contains("bearer ")
            || lower.contains("nostr_secret_hex")
            || lower.contains("refresh_token")
            || lower.contains("access_token")
            || lower.contains("pairing_token")
            || lower.contains("media_secret_b64")
            || lower.contains("decryption-key")
            || lower.contains("eyjhbgci")
    };
    if contains_secret(summary) {
        return Err(EngineError::InvalidRequest);
    }
    let metrics_str = metrics.to_string();
    if metrics_str.len() > 16 * 1024 {
        return Err(EngineError::PayloadTooLarge);
    }
    if contains_secret(&metrics_str) {
        return Err(EngineError::InvalidRequest);
    }
    let norm_platform = match platform.trim().to_ascii_lowercase().as_str() {
        "ios" => "ios",
        "android" => "android",
        "web" => "web",
        _ => "desktop",
    };
    let counters_src = metrics.get("counters").unwrap_or(metrics);
    let u64_field = |name: &str| counters_src.get(name).and_then(|v| v.as_u64()).unwrap_or(0);
    // Issue #47: Derive strictly allowlisted zero-PII error_code and SHA-256
    // crash_fingerprint so server diagnostics aggregate crashes without PII.
    let lower_summary = summary.to_ascii_lowercase();
    let error_code = if lower_summary.contains("flutter_error") {
        "flutter_error"
    } else if lower_summary.contains("platform_dispatcher") {
        "platform_dispatcher"
    } else if lower_summary.contains("run_zoned") {
        "run_zoned"
    } else if lower_summary.contains("rust_panic") {
        "rust_panic"
    } else if lower_summary.contains("crash") {
        "client_crash"
    } else {
        "health_check"
    };
    let fp_hex = {
        use sha2::Digest;
        let mut h = sha2::Sha256::new();
        h.update(error_code.as_bytes());
        h.update(b"|");
        h.update(summary.as_bytes());
        h.update(b"|");
        h.update(metrics_str.as_bytes());
        hex::encode(&h.finalize()[..16])
    };
    let base = service_base(store, account_id)?;
    let client = http_client_for_account(store, account_id, &base).await?;
    let (mut bearer, _) = bearer_access_token(store, account_id).await?;
    let idem = Uuid::new_v4().to_string();
    let body = json!({
        "consent": true,
        "consented_at": rfc3339_now(),
        "platform": norm_platform,
        "app_version": client_version.trim(),
        "error_code": error_code,
        "crash_fingerprint": fp_hex,
        "counters": {
            "sync_failures": u64_field("sync_failures"),
            "mesh_disconnects": u64_field("mesh_disconnects"),
            "outbox_expirations": u64_field("outbox_expirations"),
            "call_reconnects": u64_field("call_reconnects"),
        },
    });
    let mut resp = client
        .post(format!("{base}/v1/diagnostics"))
        .bearer_auth(&*bearer)
        .header("Idempotency-Key", &idem)
        .json(&body)
        .send()
        .await
        .map_err(|_| EngineError::RelayRejected)?;
    if resp.status().as_u16() == 401 {
        (bearer, _) = recover_bearer_token_after_401(store, account_id).await?;
        resp = client
            .post(format!("{base}/v1/diagnostics"))
            .bearer_auth(&*bearer)
            .header("Idempotency-Key", &idem)
            .json(&body)
            .send()
            .await
            .map_err(|_| EngineError::RelayRejected)?;
    }
    if !resp.status().is_success() {
        return Err(EngineError::RelayRejected);
    }
    read_bounded_json(resp, MAX_AUX_JSON_BYTES).await
}

/// Triggers a wake-only push notification (`POST /v1/push/wake`) authenticated via NIP-98
/// containing zero message plaintext and zero sender metadata on APNs/FCM wire payloads.
pub async fn aux_trigger_wake_push(
    store: &ClientStore,
    account_id: &str,
    recipients: &[String],
    reason: Option<&str>,
) -> Result<Value, EngineError> {
    if recipients.is_empty() || recipients.len() > 32 {
        return Err(EngineError::InvalidRequest);
    }
    let mut clean = Vec::with_capacity(recipients.len());
    for raw in recipients {
        let pk = raw.trim().to_ascii_lowercase();
        if pk.len() != 64 || !pk.chars().all(|c| c.is_ascii_hexdigit()) {
            return Err(EngineError::InvalidRecipient);
        }
        clean.push(pk);
    }
    let base = service_base(store, account_id)?;
    let signer = store
        .account_nostr_signer(account_id)?
        .ok_or(EngineError::InvalidRequest)?;
    let url = format!("{base}/v1/push/wake");
    let wake_reason = match reason.map(str::trim) {
        Some("call" | "incoming_video_call" | "incoming_audio_call") => "call",
        _ => "sync",
    };
    let body = serde_json::to_vec(&json!({
        "recipients": clean,
        "reason": wake_reason,
    }))
    .map_err(|_| EngineError::CryptoFailure)?;
    let auth = build_nip98_authorization_for_signer(&signer, &url, "POST", &body).await?;
    let resp = http_client_for_account(store, account_id, &base)
        .await?
        .post(&url)
        .header("Authorization", auth)
        .header("Content-Type", "application/json")
        .body(body)
        .send()
        .await
        .map_err(|_| EngineError::RelayRejected)?;
    if !resp.status().is_success() {
        return Err(EngineError::RelayRejected);
    }
    read_bounded_json(resp, MAX_AUX_JSON_BYTES).await
}
