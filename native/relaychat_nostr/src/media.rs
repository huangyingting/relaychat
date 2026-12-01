use std::fs;
use std::net::IpAddr;
use std::path::{Path, PathBuf};
use std::time::Duration;

use ::url::Url;
use base64::Engine;
use base64::engine::general_purpose::URL_SAFE_NO_PAD as BASE64_URL;
use nostr_sdk::prelude::*;
use serde::{Deserialize, Serialize};

use crate::crypto::{decrypt_attachment_aes256gcm, encrypt_attachment_aes256gcm};
use crate::nostr_ext::AccountNostrSigner;
use crate::session::EngineError;
use crate::store::{AttachmentDescriptor, AttachmentView, ClientStore, now_ms};

pub async fn build_bud11_authorization_for_signer(
    signer: &AccountNostrSigner,
    server_origin: &str,
    action: &str,
    sha256_hex_digest: &str,
    ttl_secs: u64,
) -> Result<String, EngineError> {
    let now_secs = (now_ms() / 1000).max(1);
    let exp = now_secs + ttl_secs.clamp(30, 300);
    let tags = vec![
        Tag::parse(["t", action]).map_err(|_| EngineError::InvalidRequest)?,
        Tag::parse(["x", &sha256_hex_digest.to_ascii_lowercase()])
            .map_err(|_| EngineError::InvalidRequest)?,
        Tag::parse(["server", server_origin]).map_err(|_| EngineError::InvalidRequest)?,
        Tag::parse(["expiration", &exp.to_string()]).map_err(|_| EngineError::InvalidRequest)?,
    ];
    let builder = EventBuilder::new(Kind::Custom(24242), format!("Blossom {action}"))
        .tags(tags)
        .custom_created_at(Timestamp::from(now_secs));
    let ev = signer.sign_builder(builder).await?;
    Ok(format!("Nostr {}", BASE64_URL.encode(ev.as_json())))
}

fn is_publicly_routable_ip(ip: IpAddr) -> bool {
    match ip {
        IpAddr::V4(v4) => {
            let oct = v4.octets();
            let is_cgnat = oct[0] == 100 && (oct[1] & 0b1100_0000) == 0b0100_0000;
            let is_benchmark = oct[0] == 198 && (oct[1] == 18 || oct[1] == 19);
            !v4.is_private()
                && !v4.is_loopback()
                && !v4.is_link_local()
                && !v4.is_broadcast()
                && !v4.is_documentation()
                && !v4.is_unspecified()
                && !v4.is_multicast()
                && !is_cgnat
                && !is_benchmark
        }
        IpAddr::V6(v6) => {
            if let Some(mapped) = v6.to_ipv4_mapped() {
                return is_publicly_routable_ip(IpAddr::V4(mapped));
            }
            let seg0 = v6.segments()[0];
            let is_ula = (seg0 & 0xfe00) == 0xfc00;
            let is_link_local = (seg0 & 0xffc0) == 0xfe80;
            let is_doc = seg0 == 0x2001 && v6.segments()[1] == 0x0db8;
            !v6.is_loopback()
                && !v6.is_unspecified()
                && !v6.is_multicast()
                && !is_ula
                && !is_link_local
                && !is_doc
        }
    }
}

fn build_blossom_http_client(allow_loopback_no_proxy: bool) -> Result<reqwest::Client, EngineError> {
    let mut b = reqwest::Client::builder()
        .redirect(reqwest::redirect::Policy::none())
        .timeout(Duration::from_secs(25));
    if allow_loopback_no_proxy {
        b = b.no_proxy();
    }
    b.build().map_err(|_| EngineError::RelayRejected)
}

async fn validate_blossom_url_ssrf(
    candidate_url: &str,
    configured_origins: &[String],
) -> Result<Url, EngineError> {
    let parsed = Url::parse(candidate_url.trim()).map_err(|_| EngineError::InvalidRequest)?;
    if !matches!(parsed.scheme(), "http" | "https")
        || !parsed.username().is_empty()
        || parsed.password().is_some()
    {
        return Err(EngineError::InvalidRelay);
    }
    let candidate_origin = parsed.origin().ascii_serialization();
    let explicitly_configured_origin = configured_origins
        .iter()
        .any(|o| o.eq_ignore_ascii_case(&candidate_origin));

    let host = parsed.host_str().ok_or(EngineError::InvalidRelay)?;
    let port = parsed.port_or_known_default().unwrap_or(443);
    let clean_host = host.trim_start_matches('[').trim_end_matches(']');
    if let Ok(ip) = clean_host.parse::<IpAddr>() {
        if is_publicly_routable_ip(ip) || (ip.is_loopback() && explicitly_configured_origin) {
            return Ok(parsed);
        }
        return Err(EngineError::InvalidRelay);
    }
    let addrs = tokio::net::lookup_host((clean_host, port))
        .await
        .map_err(|_| EngineError::RelayRejected)?;
    let mut resolved_any = false;
    for sock in addrs {
        resolved_any = true;
        let ip = sock.ip();
        if !(is_publicly_routable_ip(ip) || (ip.is_loopback() && explicitly_configured_origin)) {
            return Err(EngineError::InvalidRelay);
        }
    }
    if !resolved_any {
        return Err(EngineError::RelayRejected);
    }
    Ok(parsed)
}

fn validate_confined_staging_file(
    file_url_str: &str,
    expected_sha256: &str,
    require_own_dir: Option<&Path>,
) -> Result<PathBuf, EngineError> {
    if expected_sha256.len() != 64
        || !expected_sha256
            .bytes()
            .all(|b| b.is_ascii_hexdigit())
    {
        return Err(EngineError::InvalidRequest);
    }
    let file_url = Url::parse(file_url_str).map_err(|_| EngineError::InvalidRequest)?;
    if file_url.scheme() != "file" {
        return Err(EngineError::InvalidRequest);
    }
    let raw_path = file_url
        .to_file_path()
        .map_err(|_| EngineError::InvalidRequest)?;
    let canon = fs::canonicalize(&raw_path).map_err(|_| EngineError::InvalidRequest)?;
    let meta = fs::metadata(&canon).map_err(|_| EngineError::InvalidRequest)?;
    if !meta.is_file() || meta.len() > MAX_ATTACHMENT_BYTES + 64 {
        return Err(EngineError::PayloadTooLarge);
    }
    let fname = canon
        .file_name()
        .and_then(|s| s.to_str())
        .ok_or(EngineError::InvalidRequest)?;
    let parent_name = canon
        .parent()
        .and_then(|p| p.file_name())
        .and_then(|s| s.to_str())
        .ok_or(EngineError::InvalidRequest)?;
    if parent_name != "blossom_staging" || !fname.eq_ignore_ascii_case(expected_sha256) {
        return Err(EngineError::InvalidRequest);
    }
    if let Some(own_base) = require_own_dir {
        let canon_own = fs::canonicalize(own_base).map_err(|_| EngineError::InvalidRequest)?;
        if !canon.starts_with(&canon_own) {
            return Err(EngineError::InvalidRequest);
        }
    }
    Ok(canon)
}

pub const MAX_ATTACHMENT_BYTES: u64 = 64 * 1024 * 1024;

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct PreparedAttachment {
    pub descriptor: AttachmentDescriptor,
    pub local_cache_path: PathBuf,
}

pub fn infer_mime_type(path: &Path, explicit: Option<&str>) -> String {
    if let Some(m) = explicit.map(str::trim).filter(|s| !s.is_empty()) {
        return m.to_owned();
    }
    match path
        .extension()
        .and_then(|e| e.to_str())
        .map(|s| s.to_ascii_lowercase())
        .as_deref()
    {
        Some("png") => "image/png".into(),
        Some("jpg" | "jpeg") => "image/jpeg".into(),
        Some("webp") => "image/webp".into(),
        Some("gif") => "image/gif".into(),
        Some("svg") => "image/svg+xml".into(),
        Some("mp4") => "video/mp4".into(),
        Some("webm") => "video/webm".into(),
        Some("ogg" | "opus") => "audio/ogg".into(),
        Some("mp3") => "audio/mpeg".into(),
        Some("wav") => "audio/wav".into(),
        Some("pdf") => "application/pdf".into(),
        Some("txt" | "md") => "text/plain".into(),
        _ => "application/octet-stream".into(),
    }
}

pub fn message_kind_for_mime(mime_type: &str) -> &'static str {
    if mime_type.starts_with("image/") {
        "image"
    } else if mime_type.starts_with("video/") {
        "video"
    } else if mime_type.starts_with("audio/") {
        "audio"
    } else {
        "file"
    }
}

fn server_origin_string(blossom_url: &str) -> Result<String, EngineError> {
    let parsed = Url::parse(blossom_url.trim()).map_err(|_| EngineError::InvalidRelay)?;
    if !matches!(parsed.scheme(), "http" | "https") {
        return Err(EngineError::InvalidRelay);
    }
    Ok(parsed.origin().ascii_serialization())
}

/// Encrypts a local file with AES-256-GCM, uploads ciphertext to Blossom via BUD-06 + BUD-02 + BUD-11
/// with automatic comma-separated BUD-03 mirror failover (or stages ciphertext locally when
/// `blossom_url` is empty for offline/local media), and caches verified plaintext in the account
/// cache directory.
pub async fn encrypt_and_upload_attachment(
    store: &ClientStore,
    account_id: &str,
    nostr_signer: Option<&AccountNostrSigner>,
    blossom_url: &str,
    source_path: &Path,
    explicit_mime: Option<&str>,
) -> Result<PreparedAttachment, EngineError> {
    let metadata = fs::metadata(source_path).map_err(|_| EngineError::InvalidRequest)?;
    if !metadata.is_file() || metadata.len() == 0 {
        return Err(EngineError::InvalidRequest);
    }
    if metadata.len() > MAX_ATTACHMENT_BYTES {
        return Err(EngineError::PayloadTooLarge);
    }
    let plaintext = fs::read(source_path).map_err(|_| EngineError::InvalidRequest)?;
    let mime_type = infer_mime_type(source_path, explicit_mime);
    let file_name = source_path
        .file_name()
        .and_then(|n| n.to_str())
        .unwrap_or("attachment.bin")
        .to_owned();
    let encrypted = encrypt_attachment_aes256gcm(&plaintext)?;

    let cache_dir = store.data_dir().join("attachments").join(account_id);
    fs::create_dir_all(&cache_dir).map_err(|_| EngineError::CryptoFailure)?;
    let cached_plain_path = cache_dir.join(format!(
        "{}_{}",
        &encrypted.ciphertext_sha256[..16],
        sanitize_filename(&file_name)
    ));
    fs::write(&cached_plain_path, &plaintext).map_err(|_| EngineError::CryptoFailure)?;

    let mirrors: Vec<&str> = blossom_url
        .split(',')
        .map(|s| s.trim().trim_end_matches('/'))
        .filter(|s| !s.is_empty())
        .collect();

    let blob_url = if mirrors.is_empty() {
        let local_blob_dir = store.data_dir().join("blossom_staging");
        fs::create_dir_all(&local_blob_dir).map_err(|_| EngineError::CryptoFailure)?;
        let cipher_path = local_blob_dir.join(&encrypted.ciphertext_sha256);
        fs::write(&cipher_path, &encrypted.ciphertext).map_err(|_| EngineError::CryptoFailure)?;
        Url::from_file_path(&cipher_path)
            .map(|u| u.to_string())
            .unwrap_or_else(|_| format!("file://{}", cipher_path.display()))
    } else {
        let signer = nostr_signer.ok_or(EngineError::InvalidRequest)?;
        let has_local = mirrors.iter().any(|m| {
            m.contains("127.0.0.1") || m.contains("localhost") || m.contains("[::1]")
        });
        let http = build_blossom_http_client(has_local)?;
        let mut uploaded_url = None;
        let mut last_err = EngineError::RelayRejected;
        for base in mirrors {
            let origin = match server_origin_string(base) {
                Ok(o) => o,
                Err(e) => {
                    last_err = e;
                    continue;
                }
            };
            let auth = match build_bud11_authorization_for_signer(
                signer,
                &origin,
                "upload",
                &encrypted.ciphertext_sha256,
                120,
            )
            .await
            {
                Ok(a) => a,
                Err(e) => {
                    last_err = e;
                    continue;
                }
            };
            let upload_url = format!("{base}/upload");
            // BUD-06 preflight HEAD /upload
            if let Ok(head_resp) = http
                .head(&upload_url)
                .header("Authorization", &auth)
                .header("X-SHA-256", &encrypted.ciphertext_sha256)
                .header("X-Content-Type", "application/octet-stream")
                .header("X-Content-Length", encrypted.ciphertext.len().to_string())
                .send()
                .await
                && head_resp.status().is_client_error()
                && head_resp.status().as_u16() != 404
                && head_resp.status().as_u16() != 405
            {
                last_err = EngineError::RelayRejected;
                continue;
            }

            // BUD-02 primary PUT /<sha256> with automatic PUT /upload fallback
            let direct_url = format!("{base}/{}", encrypted.ciphertext_sha256);
            let mut put_resp = match http
                .put(&direct_url)
                .header("Authorization", &auth)
                .header("Content-Type", "application/octet-stream")
                .header("X-SHA-256", &encrypted.ciphertext_sha256)
                .body(encrypted.ciphertext.clone())
                .send()
                .await
            {
                Ok(r) => r,
                Err(_) => {
                    last_err = EngineError::RelayRejected;
                    continue;
                }
            };
            if matches!(put_resp.status().as_u16(), 404 | 405) {
                put_resp = match http
                    .put(&upload_url)
                    .header("Authorization", &auth)
                    .header("Content-Type", "application/octet-stream")
                    .header("X-SHA-256", &encrypted.ciphertext_sha256)
                    .body(encrypted.ciphertext.clone())
                    .send()
                    .await
                {
                    Ok(r) => r,
                    Err(_) => {
                        last_err = EngineError::RelayRejected;
                        continue;
                    }
                };
            }
            if !put_resp.status().is_success() {
                last_err = EngineError::RelayRejected;
                continue;
            }
            let body_json: serde_json::Value = put_resp
                .json()
                .await
                .unwrap_or_else(|_| serde_json::json!({}));
            if let Some(returned_sha) = body_json.get("sha256").and_then(|v| v.as_str())
                && !returned_sha.eq_ignore_ascii_case(&encrypted.ciphertext_sha256)
            {
                return Err(EngineError::CryptoFailure);
            }
            uploaded_url = Some(
                body_json
                    .get("url")
                    .and_then(|v| v.as_str())
                    .map(str::to_owned)
                    .unwrap_or_else(|| format!("{base}/{}", encrypted.ciphertext_sha256)),
            );
            break;
        }
        uploaded_url.ok_or(last_err)?
    };

    let (duration_ms, waveform) = if mime_type.starts_with("audio/") {
        extract_wav_metadata(&plaintext)
    } else {
        (None, Vec::new())
    };

    Ok(PreparedAttachment {
        descriptor: AttachmentDescriptor {
            url: blob_url,
            mime_type,
            file_name,
            algorithm: "aes-gcm".into(),
            key_hex: encrypted.key_hex,
            nonce_hex: encrypted.nonce_hex,
            ciphertext_sha256: encrypted.ciphertext_sha256,
            plaintext_sha256: encrypted.plaintext_sha256,
            bytes: encrypted.ciphertext.len() as u64,
            duration_ms,
            waveform,
        },
        local_cache_path: cached_plain_path,
    })
}

/// Downloads ciphertext from Blossom (with automatic BUD-03 mirror failover across configured
/// Blossom bases) or `file://` local staging, verifies `SHA256(ciphertext) == x` BEFORE decryption,
/// decrypts AES-256-GCM, verifies `ox`, and stores decrypted file in cache.
pub async fn download_and_decrypt_attachment(
    store: &ClientStore,
    account_id: &str,
    nostr_signer: Option<&AccountNostrSigner>,
    blossom_url: &str,
    attachment_id: &str,
) -> Result<AttachmentView, EngineError> {
    let (message_id, desc, _state, existing_cache) =
        store.get_attachment_descriptor(account_id, attachment_id)?;
    if let Some(ref path_str) = existing_cache
        && Path::new(path_str).is_file()
    {
        return Ok(AttachmentView {
            attachment_id: attachment_id.to_owned(),
            message_id,
            file_name: desc.file_name,
            mime_type: desc.mime_type,
            url: desc.url,
            ciphertext_sha256: desc.ciphertext_sha256,
            bytes: desc.bytes,
            state: "available".into(),
            local_cache_path: Some(path_str.clone()),
            duration_ms: desc.duration_ms,
            waveform: desc.waveform,
        });
    }

    let ciphertext = if desc.url.starts_with("file://") {
        if !blossom_url.trim().is_empty() {
            return Err(EngineError::InvalidRelay);
        }
        let confined_path =
            validate_confined_staging_file(&desc.url, &desc.ciphertext_sha256, None)?;
        fs::read(confined_path).map_err(|_| EngineError::RelayRejected)?
    } else {
        let configured_mirrors: Vec<&str> = blossom_url
            .split(',')
            .map(|s| s.trim().trim_end_matches('/'))
            .filter(|s| !s.is_empty())
            .collect();
        let configured_origins: Vec<String> = configured_mirrors
            .iter()
            .filter_map(|m| server_origin_string(m).ok())
            .collect();
        let has_local_mirror = configured_origins.iter().any(|o| {
            o.contains("127.0.0.1") || o.contains("localhost") || o.contains("[::1]")
        });
        let http = build_blossom_http_client(has_local_mirror)?;
        let mut candidate_urls = vec![desc.url.clone()];
        for mirror_base in configured_mirrors {
            let mirror_url = format!("{mirror_base}/{}", desc.ciphertext_sha256);
            if !candidate_urls.contains(&mirror_url) {
                candidate_urls.push(mirror_url);
            }
        }
        let mut fetched = None;
        let mut saw_ssrf_or_size_err: Option<EngineError> = None;
        for candidate in candidate_urls {
            if let Err(e) = validate_blossom_url_ssrf(&candidate, &configured_origins).await {
                saw_ssrf_or_size_err.get_or_insert(e);
                continue;
            }
            let mut req = http.get(&candidate);
            if let (Some(signer), Ok(origin)) = (nostr_signer, server_origin_string(&candidate))
                && let Ok(auth) = build_bud11_authorization_for_signer(
                    signer,
                    &origin,
                    "get",
                    &desc.ciphertext_sha256,
                    120,
                )
                .await
            {
                req = req.header("Authorization", auth);
            }
            if let Ok(mut resp) = req.send().await
                && resp.status().is_success()
            {
                if let Some(cl) = resp.content_length()
                    && cl > MAX_ATTACHMENT_BYTES + 64
                {
                    return Err(EngineError::PayloadTooLarge);
                }
                let mut body_buf = Vec::new();
                let mut stream_ok = true;
                while let Ok(Some(chunk)) = resp.chunk().await {
                    if (body_buf.len() + chunk.len()) as u64 > MAX_ATTACHMENT_BYTES + 64 {
                        return Err(EngineError::PayloadTooLarge);
                    }
                    body_buf.extend_from_slice(&chunk);
                    if body_buf.len() as u64 > MAX_ATTACHMENT_BYTES + 64 {
                        stream_ok = false;
                        break;
                    }
                }
                if stream_ok {
                    fetched = Some(body_buf);
                    break;
                }
            }
        }
        match fetched {
            Some(bytes) => bytes,
            None => return Err(saw_ssrf_or_size_err.unwrap_or(EngineError::RelayRejected)),
        }
    };

    let expected_plain =
        (!desc.plaintext_sha256.is_empty()).then_some(desc.plaintext_sha256.as_str());
    let plaintext = decrypt_attachment_aes256gcm(
        &ciphertext,
        &desc.key_hex,
        &desc.nonce_hex,
        &desc.ciphertext_sha256,
        expected_plain,
    )?;

    let cache_dir = store.data_dir().join("attachments").join(account_id);
    fs::create_dir_all(&cache_dir).map_err(|_| EngineError::CryptoFailure)?;
    let out_path = cache_dir.join(format!(
        "{}_{}",
        &desc.ciphertext_sha256[..16],
        sanitize_filename(&desc.file_name)
    ));
    fs::write(&out_path, &plaintext).map_err(|_| EngineError::CryptoFailure)?;
    let out_path_str = out_path.to_string_lossy().into_owned();
    store.update_attachment_downloaded(account_id, attachment_id, &out_path_str)?;

    Ok(AttachmentView {
        attachment_id: attachment_id.to_owned(),
        message_id,
        file_name: desc.file_name,
        mime_type: desc.mime_type,
        url: desc.url,
        ciphertext_sha256: desc.ciphertext_sha256,
        bytes: desc.bytes,
        state: "available".into(),
        local_cache_path: Some(out_path_str),
        duration_ms: desc.duration_ms,
        waveform: desc.waveform,
    })
}

pub async fn delete_remote_blossom_blob(
    nostr_signer: &AccountNostrSigner,
    blossom_url: &str,
    ciphertext_sha256: &str,
) -> Result<(), EngineError> {
    let mirrors: Vec<&str> = blossom_url
        .split(',')
        .map(|s| s.trim().trim_end_matches('/'))
        .filter(|s| !s.is_empty())
        .collect();
    for base in mirrors {
        let origin = server_origin_string(base)?;
        let auth = build_bud11_authorization_for_signer(
            nostr_signer,
            &origin,
            "delete",
            ciphertext_sha256,
            120,
        )
        .await?;
        let is_local = origin.contains("127.0.0.1")
            || origin.contains("localhost")
            || origin.contains("[::1]");
        let resp = build_blossom_http_client(is_local)?
            .delete(format!("{base}/{ciphertext_sha256}"))
            .header("Authorization", auth)
            .send()
            .await
            .map_err(|_| EngineError::RelayRejected)?;
        if !resp.status().is_success() && resp.status().as_u16() != 404 {
            return Err(EngineError::RelayRejected);
        }
    }
    Ok(())
}

/// Deletes an attachment from remote Blossom (`BUD-12` `DELETE /<sha256>`), wipes any local
/// decrypted cache file or `file://` staging blob, and marks the SQLite row `deleted`.
pub async fn delete_attachment_everywhere(
    store: &ClientStore,
    account_id: &str,
    nostr_signer: Option<&AccountNostrSigner>,
    blossom_url: &str,
    attachment_id: &str,
) -> Result<(), EngineError> {
    let (_msg_id, desc, _state, local_cache) =
        store.get_attachment_descriptor(account_id, attachment_id)?;
    if let Some(cache_path) = local_cache {
        let _ = fs::remove_file(cache_path);
    }
    if desc.url.starts_with("file://") {
        let own_staging = store.data_dir().join("blossom_staging");
        if let Ok(confined) =
            validate_confined_staging_file(&desc.url, &desc.ciphertext_sha256, Some(&own_staging))
        {
            let _ = fs::remove_file(confined);
        }
    } else if !blossom_url.trim().is_empty()
        && let Some(signer) = nostr_signer
    {
        delete_remote_blossom_blob(signer, blossom_url, &desc.ciphertext_sha256).await?;
    }
    store.mark_attachment_deleted(account_id, attachment_id)
}

/// Encodes a standard 16-bit mono PCM RIFF/WAVE (`audio/wav`) voice note to `out_path`.
/// Accepts raw 16-bit LE PCM samples (or an already-valid RIFF WAVE buffer) from the platform
/// microphone bridge, or synthesizes a clean 440Hz/660Hz acoustic chime when `pcm_or_wav` is empty.
pub fn write_voice_note_wav(
    out_path: &Path,
    pcm_or_wav: Option<&[u8]>,
    sample_rate_hz: u32,
    duration_ms: u64,
) -> Result<u64, EngineError> {
    if let Some(parent) = out_path.parent() {
        fs::create_dir_all(parent).map_err(|_| EngineError::CryptoFailure)?;
    }
    if let Some(raw) = pcm_or_wav
        && raw.len() >= 44
        && &raw[0..4] == b"RIFF"
        && &raw[8..12] == b"WAVE"
    {
        fs::write(out_path, raw).map_err(|_| EngineError::CryptoFailure)?;
        return Ok(raw.len() as u64);
    }
    let rate = sample_rate_hz.clamp(8_000, 48_000);
    let pcm_bytes: Vec<u8> = match pcm_or_wav.filter(|b| !b.is_empty()) {
        Some(raw_pcm) => {
            let even_len = raw_pcm.len() & !1;
            raw_pcm[..even_len].to_vec()
        }
        None => {
            let clamped_ms = duration_ms.clamp(250, 30_000);
            let total_samples = ((u64::from(rate) * clamped_ms) / 1000) as usize;
            let mut samples = Vec::with_capacity(total_samples * 2);
            for i in 0..total_samples {
                let t = (i as f64) / (rate as f64);
                let env = (1.0 - (i as f64 / total_samples.max(1) as f64) * 0.4).clamp(0.1, 1.0);
                let wave = ((2.0 * std::f64::consts::PI * 440.0 * t).sin() * 0.65
                    + (2.0 * std::f64::consts::PI * 660.0 * t).sin() * 0.35)
                    * env;
                let sample = (wave * 12_000.0) as i16;
                samples.extend_from_slice(&sample.to_le_bytes());
            }
            samples
        }
    };
    let data_len = pcm_bytes.len() as u32;
    let riff_chunk_size = 36u32.saturating_add(data_len);
    let byte_rate = rate * 2;
    let block_align = 2u16;
    let bits_per_sample = 16u16;

    let mut wav = Vec::with_capacity(44 + pcm_bytes.len());
    wav.extend_from_slice(b"RIFF");
    wav.extend_from_slice(&riff_chunk_size.to_le_bytes());
    wav.extend_from_slice(b"WAVE");
    wav.extend_from_slice(b"fmt ");
    wav.extend_from_slice(&16u32.to_le_bytes());
    wav.extend_from_slice(&1u16.to_le_bytes()); // PCM = 1
    wav.extend_from_slice(&1u16.to_le_bytes()); // Mono = 1
    wav.extend_from_slice(&rate.to_le_bytes());
    wav.extend_from_slice(&byte_rate.to_le_bytes());
    wav.extend_from_slice(&block_align.to_le_bytes());
    wav.extend_from_slice(&bits_per_sample.to_le_bytes());
    wav.extend_from_slice(b"data");
    wav.extend_from_slice(&data_len.to_le_bytes());
    wav.extend_from_slice(&pcm_bytes);

    fs::write(out_path, &wav).map_err(|_| EngineError::CryptoFailure)?;
    Ok(wav.len() as u64)
}

/// Builds NIP-17 `kind 15` file rumor tags for standard encrypted attachment delivery.
pub fn build_nip17_kind15_tags(
    peer_pubkey: PublicKey,
    desc: &AttachmentDescriptor,
    reply_to_event: Option<&str>,
    expires_at_secs: Option<u64>,
) -> Result<Vec<Tag>, EngineError> {
    let mut tags = vec![
        Tag::public_key(peer_pubkey),
        Tag::parse(["file-type", &desc.mime_type]).map_err(|_| EngineError::InvalidRequest)?,
        Tag::parse(["encryption-algorithm", &desc.algorithm])
            .map_err(|_| EngineError::InvalidRequest)?,
        Tag::parse(["decryption-key", &desc.key_hex]).map_err(|_| EngineError::InvalidRequest)?,
        Tag::parse(["decryption-nonce", &desc.nonce_hex])
            .map_err(|_| EngineError::InvalidRequest)?,
        Tag::parse(["x", &desc.ciphertext_sha256]).map_err(|_| EngineError::InvalidRequest)?,
        Tag::parse(["ox", &desc.plaintext_sha256]).map_err(|_| EngineError::InvalidRequest)?,
        Tag::parse(["size", &desc.bytes.to_string()]).map_err(|_| EngineError::InvalidRequest)?,
        Tag::parse(["alt", &desc.file_name]).map_err(|_| EngineError::InvalidRequest)?,
    ];
    if let Some(dur_ms) = desc.duration_ms {
        tags.push(
            Tag::parse(["duration-ms", &dur_ms.to_string()])
                .map_err(|_| EngineError::InvalidRequest)?,
        );
    }
    if !desc.waveform.is_empty() {
        tags.push(
            Tag::parse(["waveform-hex", &hex::encode(&desc.waveform)])
                .map_err(|_| EngineError::InvalidRequest)?,
        );
    }
    if let Some(reply) = reply_to_event {
        tags.push(Tag::parse(["e", reply]).map_err(|_| EngineError::InvalidRequest)?);
    }
    if let Some(exp) = expires_at_secs {
        tags.push(
            Tag::parse(["expiration", &exp.to_string()])
                .map_err(|_| EngineError::InvalidRequest)?,
        );
    }
    Ok(tags)
}

/// Parses an incoming NIP-17 `kind 15` rumor into an `AttachmentDescriptor`.
pub fn parse_nip17_kind15_rumor(rumor: &UnsignedEvent) -> Option<AttachmentDescriptor> {
    let url = rumor.content.trim().to_owned();
    if url.is_empty() {
        return None;
    }
    let find_tag = |name: &str| -> Option<String> {
        rumor.tags.iter().find_map(|t| {
            let slice = t.as_slice();
            if slice.len() >= 2 && slice[0] == name {
                Some(slice[1].clone())
            } else {
                None
            }
        })
    };
    let mime_type = find_tag("file-type").unwrap_or_else(|| "application/octet-stream".into());
    let algorithm = find_tag("encryption-algorithm").unwrap_or_else(|| "aes-gcm".into());
    let key_hex = find_tag("decryption-key")?;
    let nonce_hex = find_tag("decryption-nonce")?;
    let ciphertext_sha256 = find_tag("x")?;
    let plaintext_sha256 = find_tag("ox").unwrap_or_default();
    let bytes = find_tag("size")
        .and_then(|s| s.parse::<u64>().ok())
        .unwrap_or(0);
    let file_name = find_tag("alt").unwrap_or_else(|| "attachment.bin".into());
    let duration_ms = find_tag("duration-ms").and_then(|s| s.parse::<u64>().ok());
    let waveform = find_tag("waveform-hex")
        .and_then(|h| hex::decode(h).ok())
        .map(|mut v| {
            v.truncate(64);
            v
        })
        .unwrap_or_default();
    Some(AttachmentDescriptor {
        url,
        mime_type,
        file_name,
        algorithm,
        key_hex,
        nonce_hex,
        ciphertext_sha256,
        plaintext_sha256,
        bytes,
        duration_ms,
        waveform,
    })
}

/// Extracts `(duration_ms, 32-bucket RMS waveform)` from a RIFF/WAVE 16-bit mono PCM buffer.
pub fn extract_wav_metadata(wav_bytes: &[u8]) -> (Option<u64>, Vec<u8>) {
    if wav_bytes.len() < 44 || &wav_bytes[0..4] != b"RIFF" || &wav_bytes[8..12] != b"WAVE" {
        return (None, Vec::new());
    }
    let sample_rate =
        u32::from_le_bytes([wav_bytes[24], wav_bytes[25], wav_bytes[26], wav_bytes[27]]);
    let channels = u16::from_le_bytes([wav_bytes[22], wav_bytes[23]]).max(1) as usize;
    let bits_per_sample = u16::from_le_bytes([wav_bytes[34], wav_bytes[35]]).max(8) as usize;
    let bytes_per_frame = channels * (bits_per_sample / 8).max(1);

    // Locate `data` chunk starting at offset 12.
    let mut offset = 12usize;
    let mut pcm_slice: &[u8] = &wav_bytes[44..];
    while offset + 8 <= wav_bytes.len() {
        let chunk_id = &wav_bytes[offset..offset + 4];
        let chunk_len = u32::from_le_bytes([
            wav_bytes[offset + 4],
            wav_bytes[offset + 5],
            wav_bytes[offset + 6],
            wav_bytes[offset + 7],
        ]) as usize;
        let data_start = offset + 8;
        if chunk_id == b"data" {
            let end = data_start.saturating_add(chunk_len).min(wav_bytes.len());
            pcm_slice = &wav_bytes[data_start..end];
            break;
        }
        offset = data_start.saturating_add(chunk_len + (chunk_len & 1));
    }

    let duration_ms = if sample_rate > 0 && bytes_per_frame > 0 {
        let frames = pcm_slice.len() / bytes_per_frame;
        Some(((frames as u64).saturating_mul(1000)) / u64::from(sample_rate))
    } else {
        None
    };

    if bits_per_sample != 16 || pcm_slice.len() < 2 {
        return (duration_ms, Vec::new());
    }
    let total_samples = pcm_slice.len() / 2;
    let buckets = 32usize;
    let mut peaks = Vec::with_capacity(buckets);
    let mut max_peak = 1u32;
    for b in 0..buckets {
        let start = (b * total_samples) / buckets;
        let end = (((b + 1) * total_samples) / buckets)
            .max(start + 1)
            .min(total_samples);
        let mut sum_sq: u64 = 0;
        let mut count: u64 = 0;
        for idx in start..end {
            let lo = pcm_slice[idx * 2];
            let hi = pcm_slice[idx * 2 + 1];
            let sample = i16::from_le_bytes([lo, hi]).unsigned_abs() as u64;
            sum_sq = sum_sq.saturating_add(sample * sample);
            count += 1;
        }
        let rms = sum_sq
            .checked_div(count)
            .map(|mean_sq| (mean_sq as f64).sqrt() as u32)
            .unwrap_or(0);
        if rms > max_peak {
            max_peak = rms;
        }
        peaks.push(rms);
    }
    let waveform: Vec<u8> = peaks
        .into_iter()
        .map(|p| ((p.saturating_mul(255)) / max_peak).clamp(8, 255) as u8)
        .collect();
    (duration_ms, waveform)
}

fn sanitize_filename(name: &str) -> String {
    let cleaned: String = name
        .chars()
        .map(|c| {
            if c.is_ascii_alphanumeric() || matches!(c, '.' | '-' | '_') {
                c
            } else {
                '_'
            }
        })
        .take(64)
        .collect();
    if cleaned.is_empty() {
        "attachment.bin".into()
    } else {
        cleaned
    }
}
