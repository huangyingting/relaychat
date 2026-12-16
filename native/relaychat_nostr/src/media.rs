use std::fs;
use std::net::{IpAddr, SocketAddr};
use std::path::{Path, PathBuf};
use std::time::Duration;

use ::url::Url;
use base64::Engine;
use base64::engine::general_purpose::URL_SAFE_NO_PAD as BASE64_URL;
use nostr_sdk::prelude::*;
use serde::{Deserialize, Serialize};
use zeroize::Zeroizing;

use crate::crypto::{
    EncryptedBlobMaterial, decrypt_attachment_aes256gcm, derive_subkey,
    encrypt_attachment_aes256gcm, hmac_sha256, random_bytes, sha256_hex,
};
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
    if !matches!(action, "upload" | "get" | "delete" | "list") {
        return Err(EngineError::InvalidRequest);
    }
    let clean_sha = sha256_hex_digest.trim();
    if clean_sha.len() != 64 || !clean_sha.bytes().all(|b| b.is_ascii_hexdigit()) {
        return Err(EngineError::InvalidRequest);
    }
    let clean_origin = server_origin.trim();
    if clean_origin.is_empty() || clean_origin.len() > 512 || Url::parse(clean_origin).is_err() {
        return Err(EngineError::InvalidRequest);
    }
    let now_secs = (now_ms() / 1000).max(1);
    let exp = now_secs + ttl_secs.clamp(30, 300);
    let tags = vec![
        Tag::parse(["t", action]).map_err(|_| EngineError::InvalidRequest)?,
        Tag::parse(["x", &clean_sha.to_ascii_lowercase()])
            .map_err(|_| EngineError::InvalidRequest)?,
        Tag::parse(["server", clean_origin]).map_err(|_| EngineError::InvalidRequest)?,
        Tag::parse(["expiration", &exp.to_string()]).map_err(|_| EngineError::InvalidRequest)?,
    ];
    let builder = EventBuilder::new(Kind::Custom(24242), format!("Blossom {action}"))
        .tags(tags)
        .custom_created_at(Timestamp::from(now_secs));
    let ev = signer.sign_builder(builder).await?;
    Ok(format!("Nostr {}", BASE64_URL.encode(ev.as_json())))
}

fn is_publicly_routable_ip(ip: IpAddr) -> bool {
    !crate::nostr_ext::is_ssrf_blocked_ip(ip, false)
}

pub(crate) fn write_private_file(path: &Path, data: &[u8]) -> Result<(), EngineError> {
    let parent = path.parent().ok_or(EngineError::InvalidRequest)?;
    fs::create_dir_all(parent).map_err(|_| EngineError::CryptoFailure)?;
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let _ = fs::set_permissions(parent, fs::Permissions::from_mode(0o700));
    }
    let fname = path.file_name().and_then(|s| s.to_str()).unwrap_or("blob");
    let tmp_path = parent.join(format!(".{fname}.tmp.{}", uuid::Uuid::new_v4()));
    #[cfg(unix)]
    {
        use std::io::Write;
        use std::os::unix::fs::OpenOptionsExt;
        let write_res = (|| -> Result<(), EngineError> {
            let mut f = fs::OpenOptions::new()
                .write(true)
                .create_new(true)
                .mode(0o600)
                .open(&tmp_path)
                .map_err(|_| EngineError::CryptoFailure)?;
            f.write_all(data).map_err(|_| EngineError::CryptoFailure)?;
            f.flush().map_err(|_| EngineError::CryptoFailure)?;
            Ok(())
        })();
        if let Err(e) = write_res {
            let _ = fs::remove_file(&tmp_path);
            return Err(e);
        }
    }
    #[cfg(not(unix))]
    {
        if fs::write(&tmp_path, data).is_err() {
            let _ = fs::remove_file(&tmp_path);
            return Err(EngineError::CryptoFailure);
        }
    }
    if fs::rename(&tmp_path, path).is_err() {
        let _ = fs::remove_file(&tmp_path);
        return Err(EngineError::CryptoFailure);
    }
    Ok(())
}

async fn validate_and_build_pinned_blossom_client(
    candidate_url: &str,
    configured_origins: &[String],
    account_proxy_url: Option<&str>,
) -> Result<(Url, reqwest::Client, bool), EngineError> {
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
    let default_port = if parsed.scheme() == "https" { 443 } else { 80 };
    let port = parsed.port_or_known_default().unwrap_or(default_port);
    let clean_host = host.trim_start_matches('[').trim_end_matches(']');

    let use_remote_proxy =
        account_proxy_url.is_some() && !crate::calls::is_loopback_http_host(host);
    let mut safe_addrs: Vec<SocketAddr> = Vec::new();
    let mut all_loopback = true;
    if use_remote_proxy {
        all_loopback = false;
        let lower_host = clean_host.to_ascii_lowercase();
        if lower_host == "localhost"
            || lower_host.ends_with(".localhost")
            || lower_host.ends_with(".local")
            || lower_host.ends_with(".internal")
        {
            return Err(EngineError::InvalidRelay);
        }
        if let Ok(ip) = clean_host.parse::<IpAddr>()
            && !is_publicly_routable_ip(ip)
        {
            return Err(EngineError::InvalidRelay);
        }
    } else if let Ok(ip) = clean_host.parse::<IpAddr>() {
        if is_publicly_routable_ip(ip) {
            all_loopback = false;
            safe_addrs.push(SocketAddr::new(ip, port));
        } else if ip.is_loopback() && explicitly_configured_origin {
            safe_addrs.push(SocketAddr::new(ip, port));
        } else {
            return Err(EngineError::InvalidRelay);
        }
    } else {
        let addrs = tokio::time::timeout(
            Duration::from_secs(4),
            tokio::net::lookup_host((clean_host, port)),
        )
        .await
        .map_err(|_| EngineError::RelayRejected)?
        .map_err(|_| EngineError::RelayRejected)?;
        for sock in addrs {
            let ip = sock.ip();
            if is_publicly_routable_ip(ip) {
                all_loopback = false;
                safe_addrs.push(sock);
            } else if ip.is_loopback() && explicitly_configured_origin {
                safe_addrs.push(sock);
            } else {
                return Err(EngineError::InvalidRelay);
            }
        }
        if safe_addrs.is_empty() {
            return Err(EngineError::RelayRejected);
        }
    }

    // Disallow cleartext HTTP to non-loopback servers!
    if parsed.scheme() == "http" && (!all_loopback || !explicitly_configured_origin) {
        return Err(EngineError::InvalidRelay);
    }

    let mut builder = reqwest::Client::builder()
        .tls_backend_preconfigured(crate::tls_client_config())
        .redirect(reqwest::redirect::Policy::none())
        .connect_timeout(Duration::from_secs(8))
        .timeout(Duration::from_secs(25));
    if let Some(proxy_url) = account_proxy_url
        && use_remote_proxy
    {
        let proxy = reqwest::Proxy::all(proxy_url).map_err(|_| EngineError::InvalidRelay)?;
        builder = builder.proxy(proxy);
    } else {
        if all_loopback {
            builder = builder.no_proxy();
        }
        if clean_host.parse::<IpAddr>().is_err() {
            builder = builder.resolve_to_addrs(clean_host, &safe_addrs);
        }
    }
    let client = builder.build().map_err(|_| EngineError::RelayRejected)?;
    Ok((parsed, client, explicitly_configured_origin))
}

fn sanitize_uploaded_blob_url(
    returned_url: Option<&str>,
    fallback_base: &str,
    expected_sha256: &str,
    allow_loopback_http: bool,
) -> String {
    let fallback = format!("{fallback_base}/{expected_sha256}");
    let Some(raw) = returned_url
        .map(str::trim)
        .filter(|s| !s.is_empty() && s.len() <= 2048 && !s.chars().any(char::is_control))
    else {
        return fallback;
    };
    let Ok(mut parsed) = Url::parse(raw) else {
        return fallback;
    };
    if !parsed.username().is_empty() || parsed.password().is_some() || parsed.query().is_some() {
        return fallback;
    }
    parsed.set_fragment(None);
    let Some(host) = parsed.host_str().map(str::to_owned) else {
        return fallback;
    };
    let clean_host = host
        .trim_matches(|c| c == '[' || c == ']')
        .to_ascii_lowercase();
    let is_loopback_host =
        clean_host == "localhost" || clean_host == "127.0.0.1" || clean_host == "::1";
    if clean_host.ends_with(".local") || clean_host.ends_with(".internal") {
        return fallback;
    }
    if let Ok(ip) = clean_host.parse::<IpAddr>() {
        let allowed_ip = is_publicly_routable_ip(ip) || (ip.is_loopback() && allow_loopback_http);
        if !allowed_ip {
            return fallback;
        }
    } else if is_loopback_host && !allow_loopback_http {
        return fallback;
    }
    let valid_scheme = parsed.scheme() == "https"
        || (parsed.scheme() == "http" && allow_loopback_http && is_loopback_host);
    if !valid_scheme {
        return fallback;
    }
    let path_tail = parsed.path().rsplit('/').next().unwrap_or("");
    let tail_stem = path_tail.split('.').next().unwrap_or(path_tail);
    if !tail_stem.eq_ignore_ascii_case(expected_sha256) {
        return fallback;
    }
    parsed.to_string()
}

fn validate_confined_staging_file(
    file_url_str: &str,
    expected_sha256: &str,
    require_own_dir: Option<&Path>,
) -> Result<PathBuf, EngineError> {
    if expected_sha256.len() != 64 || !expected_sha256.bytes().all(|b| b.is_ascii_hexdigit()) {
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

pub(crate) fn is_safe_mime_type(mime: &str) -> bool {
    let Some((major, minor)) = mime.split_once('/') else {
        return false;
    };
    let ok_part = |s: &str| {
        !s.is_empty()
            && s.len() <= 64
            && s.bytes()
                .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'-' | b'+' | b'.' | b'_'))
    };
    mime.len() <= 127 && ok_part(major) && ok_part(minor)
}

pub fn sanitize_display_filename(raw: &str) -> String {
    let tail = raw.rsplit(['/', '\\']).next().unwrap_or(raw);
    let cleaned: String = tail
        .chars()
        .filter(|&c| {
            !c.is_control()
                && !matches!(
                    c,
                    '\u{202A}'..='\u{202E}' | '\u{2066}'..='\u{2069}' | '\0'
                )
        })
        .take(128)
        .collect();
    let trimmed = cleaned.trim().trim_matches('.');
    if trimmed.is_empty() {
        "attachment.bin".into()
    } else {
        trimmed.to_owned()
    }
}

fn is_dangerous_active_mime(lower: &str) -> bool {
    matches!(
        lower,
        "image/svg+xml"
            | "text/html"
            | "application/xhtml+xml"
            | "text/javascript"
            | "application/javascript"
            | "application/x-javascript"
            | "text/xml"
    )
}

pub fn infer_mime_type(path: &Path, explicit: Option<&str>) -> String {
    if let Some(m) = explicit.map(str::trim).filter(|s| is_safe_mime_type(s)) {
        let lower = m.to_ascii_lowercase();
        if is_dangerous_active_mime(&lower) {
            return "application/octet-stream".into();
        }
        return lower;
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

/// Strips privacy-sensitive metadata (EXIF, GPS coordinates, XMP, IPTC, comments)
/// from JPEG and PNG images before client-side encryption. Returns `Some(cleaned)`
/// when metadata chunks were removed, or `None` when the input has no removable
/// metadata or is not a well-formed JPEG/PNG (fail-safe: never corrupts images).
pub fn strip_image_metadata(mime_type: &str, bytes: &[u8]) -> Option<Vec<u8>> {
    let lower = mime_type.to_ascii_lowercase();
    if (lower == "image/jpeg" || lower == "image/jpg")
        && bytes.len() >= 4
        && bytes[0] == 0xFF
        && bytes[1] == 0xD8
    {
        return strip_jpeg_metadata(bytes);
    }
    if lower == "image/png" && bytes.len() >= 24 && bytes.starts_with(b"\x89PNG\r\n\x1a\n") {
        return strip_png_metadata(bytes);
    }
    None
}

fn strip_jpeg_metadata(bytes: &[u8]) -> Option<Vec<u8>> {
    let mut out = Vec::with_capacity(bytes.len());
    out.extend_from_slice(&bytes[0..2]); // SOI (FF D8)
    let mut pos = 2usize;
    let mut stripped_any = false;
    let mut emitted_orientation = false;
    while pos + 1 < bytes.len() {
        if bytes[pos] != 0xFF {
            return None;
        }
        while pos < bytes.len() && bytes[pos] == 0xFF {
            pos += 1;
        }
        if pos >= bytes.len() {
            return None;
        }
        let marker = bytes[pos];
        pos += 1;
        if marker == 0xD9 {
            // EOI
            out.push(0xFF);
            out.push(0xD9);
            break;
        }
        if marker == 0xDA {
            // SOS: copy remaining entropy-coded scan through EOF verbatim
            out.push(0xFF);
            out.push(0xDA);
            out.extend_from_slice(&bytes[pos..]);
            break;
        }
        // Standalone markers without length field (RST0..RST7, TEM)
        if matches!(marker, 0x01 | 0xD0..=0xD7) {
            out.push(0xFF);
            out.push(marker);
            continue;
        }
        if pos + 2 > bytes.len() {
            return None;
        }
        let seg_len = u16::from_be_bytes([bytes[pos], bytes[pos + 1]]) as usize;
        if seg_len < 2 || pos + seg_len > bytes.len() {
            return None;
        }
        // Preserve APP0 (0xE0 JFIF) and APP14 (0xEE Adobe color-transform) while dropping
        // EXIF/GPS/XMP/ICC/IPTC/vendor maker-notes (APP1..APP13, APP15) and COM (0xFE).
        // If EXIF APP1 carries a non-default Orientation (2..=8), emit a sterile minimal APP1 once.
        let drop_marker = matches!(marker, 0xE1..=0xED | 0xEF | 0xFE);
        if drop_marker {
            stripped_any = true;
            if marker == 0xE1
                && !emitted_orientation
                && let Some(orient) = extract_exif_orientation(&bytes[pos + 2..pos + seg_len])
                && (2..=8).contains(&orient)
            {
                let minimal = build_minimal_orientation_app1(orient);
                out.extend_from_slice(&minimal);
                emitted_orientation = true;
            }
        } else {
            out.push(0xFF);
            out.push(marker);
            out.extend_from_slice(&bytes[pos..pos + seg_len]);
        }
        pos += seg_len;
    }
    if stripped_any { Some(out) } else { None }
}

fn extract_exif_orientation(payload: &[u8]) -> Option<u16> {
    if payload.len() < 14 || &payload[0..6] != b"Exif\0\0" {
        return None;
    }
    let tiff = &payload[6..];
    let little = match &tiff[0..2] {
        b"II" => true,
        b"MM" => false,
        _ => return None,
    };
    let read_u16 = |b: &[u8]| -> Option<u16> {
        let arr: [u8; 2] = b.try_into().ok()?;
        Some(if little {
            u16::from_le_bytes(arr)
        } else {
            u16::from_be_bytes(arr)
        })
    };
    let read_u32 = |b: &[u8]| -> Option<u32> {
        let arr: [u8; 4] = b.try_into().ok()?;
        Some(if little {
            u32::from_le_bytes(arr)
        } else {
            u32::from_be_bytes(arr)
        })
    };
    if read_u16(tiff.get(2..4)?)? != 42 {
        return None;
    }
    let ifd_off = read_u32(tiff.get(4..8)?)? as usize;
    let count = read_u16(tiff.get(ifd_off..ifd_off.checked_add(2)?)?)? as usize;
    let max_entries = count.min(128);
    for idx in 0..max_entries {
        let e = ifd_off.checked_add(2)?.checked_add(idx.checked_mul(12)?)?;
        let entry = tiff.get(e..e.checked_add(12)?)?;
        let tag = read_u16(&entry[0..2])?;
        let typ = read_u16(&entry[2..4])?;
        let cnt = read_u32(&entry[4..8])?;
        if tag == 0x0112 && typ == 3 && cnt == 1 {
            return read_u16(&entry[8..10]);
        }
    }
    None
}

fn build_minimal_orientation_app1(orientation: u16) -> Vec<u8> {
    // Big-endian TIFF header + 1 IFD0 entry (tag 0x0112 Orientation = SHORT) + next-IFD=0.
    let mut tiff = Vec::with_capacity(26);
    tiff.extend_from_slice(b"MM");
    tiff.extend_from_slice(&42u16.to_be_bytes());
    tiff.extend_from_slice(&8u32.to_be_bytes()); // IFD0 offset
    tiff.extend_from_slice(&1u16.to_be_bytes()); // 1 entry
    tiff.extend_from_slice(&0x0112u16.to_be_bytes()); // Orientation tag
    tiff.extend_from_slice(&3u16.to_be_bytes()); // SHORT
    tiff.extend_from_slice(&1u32.to_be_bytes()); // count = 1
    tiff.extend_from_slice(&orientation.to_be_bytes());
    tiff.extend_from_slice(&0u16.to_be_bytes()); // padding
    tiff.extend_from_slice(&0u32.to_be_bytes()); // next IFD = 0

    let seg_len = (2 + 6 + tiff.len()) as u16;
    let mut app1 = Vec::with_capacity(2 + seg_len as usize);
    app1.push(0xFF);
    app1.push(0xE1);
    app1.extend_from_slice(&seg_len.to_be_bytes());
    app1.extend_from_slice(b"Exif\0\0");
    app1.extend_from_slice(&tiff);
    app1
}

fn strip_png_metadata(bytes: &[u8]) -> Option<Vec<u8>> {
    let mut out = Vec::with_capacity(bytes.len());
    out.extend_from_slice(&bytes[0..8]); // PNG signature
    let mut pos = 8usize;
    let mut stripped_any = false;
    while pos + 12 <= bytes.len() {
        let chunk_len =
            u32::from_be_bytes([bytes[pos], bytes[pos + 1], bytes[pos + 2], bytes[pos + 3]])
                as usize;
        let total = 12usize.checked_add(chunk_len)?;
        if pos.checked_add(total)? > bytes.len() {
            return None;
        }
        let ctype = &bytes[pos + 4..pos + 8];
        let drop_chunk = matches!(
            ctype,
            b"eXIf" | b"tEXt" | b"zTXt" | b"iTXt" | b"tIME" | b"pHYs"
        );
        if drop_chunk {
            stripped_any = true;
        } else {
            out.extend_from_slice(&bytes[pos..pos + total]);
        }
        pos += total;
        if ctype == b"IEND" {
            break;
        }
    }
    if stripped_any { Some(out) } else { None }
}

const UPLOAD_CHUNK: usize = 512 * 1024;

// The only persistent client state is a random salt. The account key, source
// digest and salt must all match to reproduce the same ciphertext on retry.
fn resumable_ciphertext(
    dir: &Path,
    projection: &[u8; 32],
    source: &Path,
    servers: &str,
    plaintext: &[u8],
) -> Result<(EncryptedBlobMaterial, PathBuf), EngineError> {
    use aes_gcm::{Aes256Gcm, KeyInit, Nonce, aead::Aead};
    let plaintext_sha256 = sha256_hex(plaintext);
    let scope = serde_json::to_vec(&(source, servers, &plaintext_sha256))
        .map_err(|_| EngineError::InvalidRequest)?;
    let root = derive_subkey(projection, b"relaychat:upload:v1")?;
    let id = hex::encode(hmac_sha256(root.as_ref(), &scope)?);
    let checkpoint = dir.join(&id);
    let mut saved = Vec::new();
    if let Ok(entries) = fs::read_dir(dir) {
        for entry in entries.flatten() {
            let Ok(meta) = entry.metadata() else { continue };
            let modified = meta.modified().unwrap_or(std::time::UNIX_EPOCH);
            if !meta.is_file()
                || meta.len() != 32
                || modified
                    .elapsed()
                    .is_ok_and(|d| d > Duration::from_secs(86400))
            {
                let _ = fs::remove_file(entry.path());
            } else if entry.path() != checkpoint {
                saved.push((modified, entry.path()));
            }
        }
    }
    saved.sort_unstable();
    for (_, path) in saved.iter().rev().skip(15) {
        let _ = fs::remove_file(path);
    }
    let salt = fs::symlink_metadata(&checkpoint)
        .ok()
        .filter(|m| m.is_file() && m.len() == 32)
        .and_then(|_| fs::read(&checkpoint).ok())
        .and_then(|b| <[u8; 32]>::try_from(b).ok())
        .unwrap_or_else(random_bytes);
    write_private_file(&checkpoint, &salt)?;
    let key = derive_subkey(&root, &[id.as_bytes(), &salt].concat())?;
    let nonce = &salt[..12];
    let ciphertext = Aes256Gcm::new_from_slice(key.as_ref())
        .map_err(|_| EngineError::CryptoFailure)?
        .encrypt(Nonce::from_slice(nonce), plaintext)
        .map_err(|_| EngineError::CryptoFailure)?;
    Ok((
        EncryptedBlobMaterial {
            ciphertext_sha256: sha256_hex(&ciphertext),
            ciphertext,
            key_hex: hex::encode(key.as_ref()),
            nonce_hex: hex::encode(nonce),
            plaintext_sha256,
        },
        checkpoint,
    ))
}

fn upload_offset(response: &reqwest::Response) -> Result<usize, EngineError> {
    response
        .headers()
        .get("upload-offset")
        .and_then(|h| h.to_str().ok()?.parse().ok())
        .ok_or(EngineError::RelayRejected)
}

// Negotiate via BUD-06; never send partial bodies to legacy Blossom servers.
// Re-probe after ambiguous failures: the peer may have committed a chunk even
// when its acknowledgement was lost.
async fn upload_chunks(
    http: &reqwest::Client,
    url: &str,
    signer: &AccountNostrSigner,
    origin: &str,
    encrypted: &EncryptedBlobMaterial,
    auth: &mut String,
) -> Result<bool, EngineError> {
    let total = encrypted.ciphertext.len();
    let sha = &encrypted.ciphertext_sha256;
    let mut signed = std::time::Instant::now();
    let mut negotiated = false;
    'probe: for attempt in 0..3 {
        if attempt > 0 {
            tokio::time::sleep(Duration::from_millis(250 * attempt)).await;
        }
        let head = match http
            .head(url)
            .header("Authorization", &*auth)
            .header("X-SHA-256", sha)
            .header("X-Content-Type", "application/octet-stream")
            .header("X-Content-Length", total)
            .send()
            .await
        {
            Ok(r) => r,
            Err(_) => continue,
        };
        if !negotiated
            && (matches!(head.status().as_u16(), 404 | 405)
                || (head.status().is_success()
                    && !head.headers().contains_key("x-relaychat-chunk-size")))
        {
            return Ok(false);
        }
        if !head.status().is_success()
            || head
                .headers()
                .get("x-relaychat-chunk-size")
                .and_then(|s| s.to_str().ok()?.parse().ok())
                != Some(UPLOAD_CHUNK)
        {
            return Err(EngineError::RelayRejected);
        }
        negotiated = true;
        let mut offset = upload_offset(&head)?;
        if offset == total
            && head
                .headers()
                .get("x-sha-256")
                .is_some_and(|v| v == sha.as_str())
        {
            return Ok(true);
        }
        if offset >= total || !offset.is_multiple_of(UPLOAD_CHUNK) {
            return Err(EngineError::RelayRejected);
        }
        while offset < total {
            if signed.elapsed() >= Duration::from_secs(90) {
                *auth = build_bud11_authorization_for_signer(signer, origin, "upload", sha, 120)
                    .await?;
                signed = std::time::Instant::now();
            }
            let end = total.min(offset + UPLOAD_CHUNK);
            let chunk = &encrypted.ciphertext[offset..end];
            let response = match http
                .put(url)
                .header("Authorization", &*auth)
                .header("Content-Type", "application/octet-stream")
                .header("X-SHA-256", sha)
                .header("X-Content-Length", total)
                .header("Upload-Offset", offset)
                .header("X-Chunk-SHA256", sha256_hex(chunk))
                .body(chunk.to_vec())
                .send()
                .await
            {
                Ok(r) => r,
                Err(_) => continue 'probe,
            };
            match response.status().as_u16() {
                204 if end < total && upload_offset(&response)? == end => offset = end,
                200 if end == total => {
                    let result = match crate::calls::read_bounded_json(response, 64 * 1024).await {
                        Err(EngineError::RelayRejected) => continue 'probe,
                        other => other?,
                    };
                    if result["sha256"] != *sha || result["size"] != total {
                        return Err(EngineError::CryptoFailure);
                    }
                    return Ok(true);
                }
                409 | 502..=504 => continue 'probe,
                422 => return Err(EngineError::CryptoFailure),
                _ => return Err(EngineError::RelayRejected),
            }
            tokio::task::yield_now().await;
        }
    }
    Err(EngineError::RelayRejected)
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
    static UPLOAD_SLOT: tokio::sync::Mutex<()> = tokio::sync::Mutex::const_new(());
    let _slot = UPLOAD_SLOT.lock().await;
    let mime_type = infer_mime_type(source_path, explicit_mime);
    let file_name = source_path
        .file_name()
        .and_then(|n| n.to_str())
        .map(sanitize_display_filename)
        .unwrap_or_else(|| "attachment.bin".into());
    let mirrors: Vec<&str> = blossom_url
        .split(',')
        .map(|s| s.trim().trim_end_matches('/'))
        .filter(|s| !s.is_empty())
        .take(8)
        .collect();

    let projection = if !mirrors.is_empty() && metadata.len() + 16 > UPLOAD_CHUNK as u64 {
        Some(store.load_account_secrets(account_id)?.projection_key()?)
    } else {
        None
    };
    let dir = store
        .data_dir()
        .join("attachments")
        .join(account_id)
        .join(".uploads");
    let path = source_path.to_owned();
    let servers = blossom_url.to_owned();
    let mime = mime_type.clone();
    let (plaintext, encrypted, checkpoint) = tokio::task::spawn_blocking(move || {
        use std::io::Read;
        let mut raw = Zeroizing::new(Vec::new());
        fs::File::open(&path)
            .and_then(|f| f.take(MAX_ATTACHMENT_BYTES + 1).read_to_end(&mut raw))
            .map_err(|_| EngineError::InvalidRequest)?;
        if raw.len() as u64 > MAX_ATTACHMENT_BYTES {
            return Err(EngineError::PayloadTooLarge);
        }
        let plaintext = strip_image_metadata(&mime, &raw)
            .map(Zeroizing::new)
            .unwrap_or(raw);
        if let Some(key) = projection
            && plaintext.len() + 16 > UPLOAD_CHUNK
        {
            let (encrypted, checkpoint) =
                resumable_ciphertext(&dir, &key, &path, &servers, &plaintext)?;
            Ok((plaintext, encrypted, Some(checkpoint)))
        } else {
            let encrypted = encrypt_attachment_aes256gcm(&plaintext)?;
            Ok((plaintext, encrypted, None))
        }
    })
    .await
    .map_err(|_| EngineError::CryptoFailure)??;

    upload_and_cache_prepared_attachment(
        store,
        account_id,
        nostr_signer,
        &mirrors,
        file_name,
        mime_type,
        plaintext,
        encrypted,
        checkpoint,
    )
    .await
}

/// Encrypts an in-memory buffer (such as a recorded voice note WAV) with AES-256-GCM,
/// uploads ciphertext to Blossom (or stages ciphertext locally), and writes ONLY an
/// `RCAT1`-encrypted local cache file — zero plaintext bytes ever touch disk (Round-2 #3).
pub async fn encrypt_and_upload_attachment_bytes(
    store: &ClientStore,
    account_id: &str,
    nostr_signer: Option<&AccountNostrSigner>,
    blossom_url: &str,
    file_name: &str,
    explicit_mime: &str,
    raw_bytes: Zeroizing<Vec<u8>>,
) -> Result<PreparedAttachment, EngineError> {
    if raw_bytes.is_empty() {
        return Err(EngineError::InvalidRequest);
    }
    if raw_bytes.len() as u64 > MAX_ATTACHMENT_BYTES {
        return Err(EngineError::PayloadTooLarge);
    }
    static MEM_UPLOAD_SLOT: tokio::sync::Mutex<()> = tokio::sync::Mutex::const_new(());
    let _slot = MEM_UPLOAD_SLOT.lock().await;
    let safe_name = sanitize_display_filename(file_name);
    let mime_type = infer_mime_type(Path::new(&safe_name), Some(explicit_mime));
    let mirrors: Vec<&str> = blossom_url
        .split(',')
        .map(|s| s.trim().trim_end_matches('/'))
        .filter(|s| !s.is_empty())
        .take(8)
        .collect();
    let mime_for_worker = mime_type.clone();
    let (plaintext, encrypted) = tokio::task::spawn_blocking(move || {
        let plaintext = strip_image_metadata(&mime_for_worker, &raw_bytes)
            .map(Zeroizing::new)
            .unwrap_or(raw_bytes);
        let encrypted = encrypt_attachment_aes256gcm(&plaintext)?;
        Ok::<_, EngineError>((plaintext, encrypted))
    })
    .await
    .map_err(|_| EngineError::CryptoFailure)??;

    upload_and_cache_prepared_attachment(
        store,
        account_id,
        nostr_signer,
        &mirrors,
        safe_name,
        mime_type,
        plaintext,
        encrypted,
        None,
    )
    .await
}

#[allow(clippy::too_many_arguments)]
async fn upload_and_cache_prepared_attachment(
    store: &ClientStore,
    account_id: &str,
    nostr_signer: Option<&AccountNostrSigner>,
    mirrors: &[&str],
    file_name: String,
    mime_type: String,
    plaintext: Zeroizing<Vec<u8>>,
    encrypted: EncryptedBlobMaterial,
    checkpoint: Option<PathBuf>,
) -> Result<PreparedAttachment, EngineError> {
    let blob_url = if mirrors.is_empty() {
        let local_blob_dir = store.data_dir().join("blossom_staging");
        let cipher_path = local_blob_dir.join(&encrypted.ciphertext_sha256);
        write_private_file(&cipher_path, &encrypted.ciphertext)?;
        Url::from_file_path(&cipher_path)
            .map(|u| u.to_string())
            .unwrap_or_else(|_| format!("file://{}", cipher_path.display()))
    } else {
        let signer = nostr_signer.ok_or(EngineError::InvalidRequest)?;
        let account_proxy = store
            .get_setting(account_id, "endpoint_proxy_url")
            .ok()
            .flatten()
            .and_then(|raw| crate::engine::parse_socks5_proxy_addr(&raw).ok().flatten())
            .map(|addr| format!("socks5h://{addr}"));
        let configured_origins: Vec<String> = mirrors
            .iter()
            .filter_map(|m| server_origin_string(m).ok())
            .collect();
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
            let upload_url = format!("{base}/upload");
            let (_, http, _) = match validate_and_build_pinned_blossom_client(
                &upload_url,
                &configured_origins,
                account_proxy.as_deref(),
            )
            .await
            {
                Ok(v) => v,
                Err(e) => {
                    last_err = e;
                    continue;
                }
            };
            let allow_loopback_http = Url::parse(&origin)
                .ok()
                .and_then(|u| u.host_str().map(crate::calls::is_loopback_http_host))
                .unwrap_or(false);
            let mut auth = match build_bud11_authorization_for_signer(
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
            let direct_url = format!("{base}/{}", encrypted.ciphertext_sha256);
            match upload_chunks(&http, &upload_url, signer, &origin, &encrypted, &mut auth).await {
                Ok(true) => {
                    uploaded_url = Some(direct_url);
                    break;
                }
                Ok(false) => {}
                Err(e) => {
                    last_err = e;
                    continue;
                }
            }
            // BUD-02 primary PUT /<sha256> with automatic PUT /upload fallback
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
            let body_json: serde_json::Value = crate::calls::read_bounded_json(put_resp, 64 * 1024)
                .await
                .unwrap_or_else(|_| serde_json::json!({}));
            if let Some(returned_sha) = body_json.get("sha256").and_then(|v| v.as_str())
                && !returned_sha.eq_ignore_ascii_case(&encrypted.ciphertext_sha256)
            {
                return Err(EngineError::CryptoFailure);
            }
            uploaded_url = Some(sanitize_uploaded_blob_url(
                body_json.get("url").and_then(|v| v.as_str()),
                base,
                &encrypted.ciphertext_sha256,
                allow_loopback_http,
            ));
            break;
        }
        uploaded_url.ok_or(last_err)?
    };

    // Write encrypted local cache file (`RCAT1`) ONLY after Blossom upload (or local staging)
    // succeeds so zero plaintext photos/voice/files ever touch flash storage (Alert #4).
    let cache_dir = store.data_dir().join("attachments").join(account_id);
    let cache_file_name = format!(
        "{}_{}",
        &encrypted.ciphertext_sha256[..16],
        sanitize_filename(&file_name)
    );
    let cached_enc_path = cache_dir.join(&cache_file_name);
    let cached_cipher =
        store.encrypt_cached_attachment_bytes(account_id, &cache_file_name, &plaintext)?;
    write_private_file(&cached_enc_path, &cached_cipher)?;
    if let Some(path) = checkpoint {
        let _ = fs::remove_file(path);
    }

    let (duration_ms, waveform) = if mime_type.starts_with("audio/") {
        extract_wav_metadata(&plaintext)
    } else {
        (None, Vec::new())
    };

    let thumbnail_b64 = if mime_type.starts_with("image/") && plaintext.len() <= 4096 {
        Some(base64::engine::general_purpose::STANDARD.encode(&*plaintext))
    } else {
        None
    };

    Ok(PreparedAttachment {
        descriptor: AttachmentDescriptor {
            url: blob_url,
            mime_type,
            file_name,
            algorithm: "aes-gcm".into(),
            key_hex: encrypted.key_hex.clone(),
            nonce_hex: encrypted.nonce_hex.clone(),
            ciphertext_sha256: encrypted.ciphertext_sha256.clone(),
            plaintext_sha256: encrypted.plaintext_sha256.clone(),
            bytes: encrypted.ciphertext.len() as u64,
            duration_ms,
            waveform,
            thumbnail_b64,
        },
        local_cache_path: cached_enc_path,
    })
}

#[tokio::test]
async fn cancelled_upload_reuses_ciphertext_and_sends_only_the_suffix() {
    use tokio::io::{AsyncBufReadExt, AsyncReadExt, AsyncWriteExt, BufReader};
    let _ = rustls::crypto::ring::default_provider().install_default();
    let dir = PathBuf::from("target").join(uuid::Uuid::new_v4().to_string());
    fs::create_dir_all(&dir).unwrap();
    let path = dir.join("attachment.bin");
    let plaintext = vec![42; UPLOAD_CHUNK + 7];
    fs::write(&path, &plaintext).unwrap();
    let store = ClientStore::open_in_dir(&dir).unwrap();
    let id = store
        .create_nostr_account(None, Default::default())
        .unwrap()
        .account_id;
    let signer = store.account_nostr_signer(&id).unwrap().unwrap();
    let server = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let base = format!("http://{}", server.local_addr().unwrap());
    let (cancel, cancelled) = tokio::sync::oneshot::channel();
    let receiver = tokio::spawn(async move {
        let mut cancel = Some(cancel);
        let mut bytes = Vec::new();
        let mut sha = String::new();
        for step in 0..4 {
            let (stream, _) = server.accept().await.unwrap();
            let mut stream = BufReader::new(stream);
            let mut headers = String::new();
            while !headers.ends_with("\r\n\r\n") {
                assert!(stream.read_line(&mut headers).await.unwrap() > 0);
            }
            let headers = headers.to_ascii_lowercase();
            let field = |name: &str| headers.lines().find_map(|l| l.strip_prefix(name)).unwrap();
            if step == 0 {
                sha = field("x-sha-256: ").to_owned();
            }
            assert_eq!(field("x-sha-256: "), sha);
            let response = if step % 2 == 0 {
                assert!(headers.starts_with("head /upload "));
                format!(
                    "X-RelayChat-Chunk-Size: {UPLOAD_CHUNK}\r\nUpload-Offset: {}\r\nContent-Length: 0\r\n\r\n",
                    bytes.len()
                )
            } else {
                assert!(headers.starts_with("put /upload "));
                assert_eq!(field("upload-offset: "), bytes.len().to_string());
                let mut body = vec![0; field("content-length: ").parse().unwrap()];
                stream.read_exact(&mut body).await.unwrap();
                assert_eq!(field("x-chunk-sha256: "), sha256_hex(&body));
                bytes.extend(body);
                if step == 1 {
                    assert_eq!(bytes.len(), UPLOAD_CHUNK);
                    cancel.take().unwrap().send(()).unwrap();
                    continue;
                }
                assert_eq!(sha256_hex(&bytes), sha);
                let json = serde_json::json!({"sha256":sha,"size":bytes.len()}).to_string();
                format!("Content-Length: {}\r\n\r\n{json}", json.len())
            };
            stream
                .get_mut()
                .write_all(format!("HTTP/1.1 200 OK\r\nConnection: close\r\n{response}").as_bytes())
                .await
                .unwrap();
        }
        bytes
    });
    tokio::select! {
        _ = cancelled => {}
        _ = encrypt_and_upload_attachment(&store, &id, Some(&signer), &base, &path, None) => panic!("upload completed before cancellation"),
    }
    drop(store);
    let store = ClientStore::open_in_dir(&dir).unwrap();
    let descriptor = encrypt_and_upload_attachment(&store, &id, Some(&signer), &base, &path, None)
        .await
        .unwrap()
        .descriptor;
    let bytes = receiver.await.unwrap();
    assert_eq!(
        decrypt_attachment_aes256gcm(
            &bytes,
            &descriptor.key_hex,
            &descriptor.nonce_hex,
            &descriptor.ciphertext_sha256,
            Some(&descriptor.plaintext_sha256),
        )
        .unwrap(),
        plaintext
    );
    assert_eq!(
        fs::read_dir(dir.join("attachments").join(id).join(".uploads"))
            .unwrap()
            .count(),
        0
    );
    drop(store);
    fs::remove_dir_all(dir).unwrap();
}

// Only ciphertext is checkpointed. The descriptor hash binds the complete
// download across retries, even if a different mirror supplies the suffix.
async fn fetch_ciphertext(
    mut request: reqwest::RequestBuilder,
    checkpoint: &Path,
    hash: &str,
) -> Result<Vec<u8>, EngineError> {
    const LIMIT: u64 = MAX_ATTACHMENT_BYTES + 64;
    let mut bytes = match fs::symlink_metadata(checkpoint) {
        Ok(m) if m.is_file() && m.len() <= LIMIT => fs::read(checkpoint).unwrap_or_default(),
        _ => Vec::new(),
    };
    if !bytes.is_empty() {
        request = request.header("Range", format!("bytes={}-", bytes.len()));
    }
    let mut response = request
        .send()
        .await
        .map_err(|_| EngineError::RelayRejected)?;
    let expected = match response.status().as_u16() {
        200 => {
            bytes.clear();
            response.content_length()
        }
        206 if !bytes.is_empty() => {
            let range = response
                .headers()
                .get("content-range")
                .and_then(|v| v.to_str().ok())
                .unwrap_or("");
            let total = range
                .split_once('/')
                .and_then(|(_, s)| s.parse::<u64>().ok())
                .unwrap_or(0);
            if total <= bytes.len() as u64
                || range != format!("bytes {}-{}/{total}", bytes.len(), total - 1)
            {
                let _ = fs::remove_file(checkpoint);
                return Err(EngineError::RelayRejected);
            }
            Some(total)
        }
        416 => {
            let _ = fs::remove_file(checkpoint);
            return Err(EngineError::RelayRejected);
        }
        _ => return Err(EngineError::RelayRejected),
    };
    if expected.is_some_and(|size| size > LIMIT) {
        return Err(EngineError::PayloadTooLarge);
    }
    loop {
        match response.chunk().await {
            Ok(Some(chunk)) => {
                if (bytes.len() + chunk.len()) as u64 > LIMIT {
                    return Err(EngineError::PayloadTooLarge);
                }
                bytes.extend_from_slice(&chunk);
            }
            Ok(None) if expected.is_none_or(|n| n == bytes.len() as u64) => break,
            _ => {
                if !bytes.is_empty() {
                    write_private_file(checkpoint, &bytes)?;
                }
                return Err(EngineError::RelayRejected);
            }
        }
    }
    let _ = fs::remove_file(checkpoint);
    if !sha256_hex(&bytes).eq_ignore_ascii_case(hash) {
        return Err(EngineError::CryptoFailure);
    }
    Ok(bytes)
}

#[tokio::test]
async fn interrupted_ciphertext_resumes_and_rejects_corruption() {
    use tokio::io::{AsyncReadExt, AsyncWriteExt};
    let _ = rustls::crypto::ring::default_provider().install_default();
    let dir = std::env::temp_dir().join(uuid::Uuid::new_v4().to_string());
    let checkpoint = dir.join("cipher.part");
    let server = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let url = format!("http://{}/blob", server.local_addr().unwrap());
    let sender = tokio::spawn(async move {
        for (i, body) in ["abc", "def", "xyz"].iter().enumerate() {
            let (mut stream, _) = server.accept().await.unwrap();
            let mut buf = [0_u8; 4096];
            let mut n = 0;
            while !buf[..n].ends_with(b"\r\n\r\n") {
                let size = stream.read(&mut buf[n..]).await.unwrap();
                assert!(size > 0);
                n += size;
            }
            let headers = String::from_utf8_lossy(&buf[..n]).to_ascii_lowercase();
            assert_eq!(headers.contains("range: bytes=3-"), i != 0);
            let status = if i == 0 {
                "200 OK\r\nContent-Length: 6"
            } else {
                "206 Partial Content\r\nContent-Range: bytes 3-5/6\r\nContent-Length: 3"
            };
            stream
                .write_all(
                    format!("HTTP/1.1 {status}\r\nConnection: close\r\n\r\n{body}").as_bytes(),
                )
                .await
                .unwrap();
            stream.shutdown().await.unwrap();
        }
    });
    let http = reqwest::Client::builder()
        .no_proxy()
        .timeout(Duration::from_secs(4))
        .build()
        .unwrap();
    let hash = sha256_hex(b"abcdef");
    assert!(
        fetch_ciphertext(http.get(&url), &checkpoint, &hash)
            .await
            .is_err()
    );
    assert_eq!(fs::read(&checkpoint).unwrap(), b"abc");
    assert_eq!(
        fetch_ciphertext(http.get(&url), &checkpoint, &hash)
            .await
            .unwrap(),
        b"abcdef"
    );
    assert!(!checkpoint.exists());
    write_private_file(&checkpoint, b"abc").unwrap();
    assert!(matches!(
        fetch_ciphertext(http.get(&url), &checkpoint, &hash).await,
        Err(EngineError::CryptoFailure)
    ));
    sender.await.unwrap();
    fs::remove_dir(dir).unwrap();
}

/// Downloads ciphertext from Blossom mirrors or local staging, authenticates
/// and decrypts it, and stores the verified plaintext in the attachment cache.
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
        let cache_intact = if desc.plaintext_sha256.is_empty() {
            true
        } else if let Ok(cached_bytes) = fs::read(path_str) {
            let cached_z = Zeroizing::new(cached_bytes);
            sha256_hex(&cached_z).eq_ignore_ascii_case(&desc.plaintext_sha256)
        } else {
            false
        };
        if cache_intact {
            return Ok(AttachmentView {
                attachment_id: attachment_id.to_owned(),
                message_id,
                file_name: desc.file_name.clone(),
                mime_type: desc.mime_type.clone(),
                url: desc.url.clone(),
                ciphertext_sha256: desc.ciphertext_sha256.clone(),
                bytes: desc.bytes,
                state: "available".into(),
                local_cache_path: Some(path_str.clone()),
                duration_ms: desc.duration_ms,
                waveform: desc.waveform.clone(),
                thumbnail_b64: desc.thumbnail_b64.clone(),
            });
        }
        store.safe_remove_cached_attachment(path_str);
    }

    if !desc.algorithm.eq_ignore_ascii_case("aes-gcm")
        || desc.ciphertext_sha256.len() != 64
        || !desc
            .ciphertext_sha256
            .bytes()
            .all(|b| b.is_ascii_hexdigit())
        || desc.key_hex.len() != 64
        || !desc.key_hex.bytes().all(|b| b.is_ascii_hexdigit())
        || desc.nonce_hex.len() != 24
        || !desc.nonce_hex.bytes().all(|b| b.is_ascii_hexdigit())
    {
        return Err(EngineError::CryptoFailure);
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
            .take(8)
            .collect();
        let configured_origins: Vec<String> = configured_mirrors
            .iter()
            .filter_map(|m| server_origin_string(m).ok())
            .collect();
        let mut candidate_urls = vec![desc.url.clone()];
        for mirror_base in configured_mirrors {
            let mirror_url = format!("{mirror_base}/{}", desc.ciphertext_sha256);
            if !candidate_urls.contains(&mirror_url) {
                candidate_urls.push(mirror_url);
            }
        }
        let account_proxy = store
            .get_setting(account_id, "endpoint_proxy_url")
            .ok()
            .flatten()
            .and_then(|raw| crate::engine::parse_socks5_proxy_addr(&raw).ok().flatten())
            .map(|addr| format!("socks5h://{addr}"));
        let mut fetched = None;
        let checkpoint = store
            .data_dir()
            .join("attachments")
            .join(account_id)
            .join(format!(".{}.part", desc.ciphertext_sha256));
        let mut saw_ssrf_or_size_err: Option<EngineError> = None;
        for candidate in candidate_urls {
            let (parsed_url, http, is_trusted_origin) =
                match validate_and_build_pinned_blossom_client(
                    &candidate,
                    &configured_origins,
                    account_proxy.as_deref(),
                )
                .await
                {
                    Ok(v) => v,
                    Err(e) => {
                        saw_ssrf_or_size_err.get_or_insert(e);
                        continue;
                    }
                };
            let mut req = http.get(parsed_url.as_str());
            // Only send signed BUD-11 Nostr authorization to user-configured trusted Blossom origins
            if is_trusted_origin
                && let (Some(signer), Ok(origin)) = (nostr_signer, server_origin_string(&candidate))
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
            match fetch_ciphertext(req, &checkpoint, &desc.ciphertext_sha256).await {
                Ok(bytes) => {
                    fetched = Some(bytes);
                    break;
                }
                Err(e) => {
                    saw_ssrf_or_size_err.get_or_insert(e);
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
    let plaintext = Zeroizing::new(decrypt_attachment_aes256gcm(
        &ciphertext,
        &desc.key_hex,
        &desc.nonce_hex,
        &desc.ciphertext_sha256,
        expected_plain,
    )?);

    let cache_dir = store.data_dir().join("attachments").join(account_id);
    let cache_file_name = format!(
        "{}_{}",
        &desc.ciphertext_sha256[..16],
        sanitize_filename(&desc.file_name)
    );
    let out_path = cache_dir.join(&cache_file_name);
    let cached_cipher =
        store.encrypt_cached_attachment_bytes(account_id, &cache_file_name, &plaintext)?;
    write_private_file(&out_path, &cached_cipher)?;
    let out_path_str = out_path.to_string_lossy().into_owned();
    store.update_attachment_downloaded(account_id, attachment_id, &out_path_str)?;

    Ok(AttachmentView {
        attachment_id: attachment_id.to_owned(),
        message_id,
        file_name: desc.file_name.clone(),
        mime_type: desc.mime_type.clone(),
        url: desc.url.clone(),
        ciphertext_sha256: desc.ciphertext_sha256.clone(),
        bytes: desc.bytes,
        state: "available".into(),
        local_cache_path: Some(out_path_str),
        duration_ms: desc.duration_ms,
        waveform: desc.waveform.clone(),
        thumbnail_b64: desc.thumbnail_b64.clone(),
    })
}

pub async fn delete_remote_blossom_blob(
    nostr_signer: &AccountNostrSigner,
    blossom_url: &str,
    ciphertext_sha256: &str,
) -> Result<(), EngineError> {
    let fallback_proxy = crate::active_socks5_proxy().map(|(u, _)| u);
    delete_remote_blossom_blob_with_proxy(
        nostr_signer,
        blossom_url,
        ciphertext_sha256,
        fallback_proxy.as_deref(),
    )
    .await
}

async fn delete_remote_blossom_blob_with_proxy(
    nostr_signer: &AccountNostrSigner,
    blossom_url: &str,
    ciphertext_sha256: &str,
    account_proxy_url: Option<&str>,
) -> Result<(), EngineError> {
    let clean_sha = ciphertext_sha256.trim();
    if clean_sha.len() != 64 || !clean_sha.bytes().all(|b| b.is_ascii_hexdigit()) {
        return Err(EngineError::InvalidRequest);
    }
    let mirrors: Vec<&str> = blossom_url
        .split(',')
        .map(|s| s.trim().trim_end_matches('/'))
        .filter(|s| !s.is_empty())
        .take(8)
        .collect();
    let configured_origins: Vec<String> = mirrors
        .iter()
        .filter_map(|m| server_origin_string(m).ok())
        .collect();
    for base in mirrors {
        let origin = server_origin_string(base)?;
        let delete_url = format!("{base}/{clean_sha}");
        let (parsed_url, http, _) = validate_and_build_pinned_blossom_client(
            &delete_url,
            &configured_origins,
            account_proxy_url,
        )
        .await?;
        let auth =
            build_bud11_authorization_for_signer(nostr_signer, &origin, "delete", clean_sha, 120)
                .await?;
        let resp = http
            .delete(parsed_url.as_str())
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
        store.safe_remove_cached_attachment(&cache_path);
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
        let account_proxy = store
            .get_setting(account_id, "endpoint_proxy_url")
            .ok()
            .flatten()
            .and_then(|raw| crate::engine::parse_socks5_proxy_addr(&raw).ok().flatten())
            .map(|addr| format!("socks5h://{addr}"));
        delete_remote_blossom_blob_with_proxy(
            signer,
            blossom_url,
            &desc.ciphertext_sha256,
            account_proxy.as_deref(),
        )
        .await?;
    }
    store.mark_attachment_deleted(account_id, attachment_id)
}

/// Encodes a standard 16-bit mono PCM RIFF/WAVE (`audio/wav`) voice note to `out_path`.
/// Builds a standard 16-bit LE PCM RIFF/WAVE voice note purely in RAM (Round-2 #3).
pub fn build_voice_note_wav_bytes(
    pcm_or_wav: Option<&[u8]>,
    sample_rate_hz: u32,
    duration_ms: u64,
) -> Result<Zeroizing<Vec<u8>>, EngineError> {
    if let Some(raw) = pcm_or_wav
        && raw.len() as u64 > MAX_ATTACHMENT_BYTES
    {
        return Err(EngineError::PayloadTooLarge);
    }
    if let Some(raw) = pcm_or_wav
        && raw.len() >= 44
        && &raw[0..4] == b"RIFF"
        && &raw[8..12] == b"WAVE"
    {
        if extract_wav_metadata(raw).0.unwrap_or(0) == 0 {
            return Err(EngineError::InvalidRequest);
        }
        return Ok(Zeroizing::new(raw.to_vec()));
    }
    let rate = sample_rate_hz.clamp(8_000, 48_000);
    let pcm_bytes: Zeroizing<Vec<u8>> = match pcm_or_wav.filter(|b| !b.is_empty()) {
        Some(raw_pcm) => {
            let even_len = raw_pcm.len() & !1;
            if even_len == 0 {
                return Err(EngineError::EmptyMessage);
            }
            Zeroizing::new(raw_pcm[..even_len].to_vec())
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
            Zeroizing::new(samples)
        }
    };
    if (44 + pcm_bytes.len()) as u64 > MAX_ATTACHMENT_BYTES {
        return Err(EngineError::PayloadTooLarge);
    }
    let data_len = pcm_bytes.len() as u32;
    let riff_chunk_size = 36u32.saturating_add(data_len);
    let byte_rate = rate * 2;
    let block_align = 2u16;
    let bits_per_sample = 16u16;

    let mut wav = Zeroizing::new(Vec::with_capacity(44 + pcm_bytes.len()));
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
    Ok(wav)
}

/// Accepts raw 16-bit LE PCM samples (or an already-valid RIFF WAVE buffer) from the platform
/// microphone bridge, or synthesizes a clean 440Hz/660Hz acoustic chime when `pcm_or_wav` is empty.
pub fn write_voice_note_wav(
    out_path: &Path,
    pcm_or_wav: Option<&[u8]>,
    sample_rate_hz: u32,
    duration_ms: u64,
) -> Result<u64, EngineError> {
    let wav = build_voice_note_wav_bytes(pcm_or_wav, sample_rate_hz, duration_ms)?;
    write_private_file(out_path, &wav)?;
    Ok(wav.len() as u64)
}

const IMA_INDEX_TABLE: [i32; 16] = [-1, -1, -1, -1, 2, 4, 6, 8, -1, -1, -1, -1, 2, 4, 6, 8];
const IMA_STEP_TABLE: [i32; 89] = [
    7, 8, 9, 10, 11, 12, 13, 14, 16, 17, 19, 21, 23, 25, 28, 31, 34, 37, 41, 45, 50, 55, 60, 66,
    73, 80, 88, 97, 107, 118, 130, 143, 157, 173, 190, 209, 230, 253, 279, 307, 337, 371, 408, 449,
    494, 544, 598, 658, 724, 796, 876, 963, 1060, 1166, 1282, 1411, 1552, 1707, 1878, 2066, 2272,
    2499, 2749, 3024, 3327, 3660, 4026, 4428, 4871, 5358, 5894, 6484, 7132, 7845, 8630, 9493,
    10442, 11487, 12635, 13899, 15289, 16818, 18500, 20350, 22385, 24623, 27086, 29794, 32767,
];

/// Encodes 16-bit mono LE PCM into a compact standard RIFF/WAVE IMA-ADPCM (`format_tag = 0x0011`)
/// buffer (~4 KiB/s at 8 kHz, ~8× smaller than 16 kHz PCM) so 60-second voice notes fit cleanly
/// inside low-bandwidth BLE GATT RelayMesh limits while remaining natively playable on Android,
/// Linux, iOS, macOS, and Windows.
pub fn encode_compact_adpcm_wav(
    pcm_16le: &[u8],
    sample_rate_hz: u32,
) -> Result<Vec<u8>, EngineError> {
    let even = pcm_16le.len() & !1;
    if even < 2 {
        return Err(EngineError::EmptyMessage);
    }
    let raw_samples: Vec<i16> = pcm_16le[..even]
        .as_chunks::<2>()
        .0
        .iter()
        .map(|c| i16::from_le_bytes(*c))
        .collect();
    // Downsample >= 16 kHz to 8 kHz mono for low-bandwidth voice clarity
    let (out_rate, samples): (u32, Vec<i16>) = if sample_rate_hz >= 16_000 {
        let factor = (sample_rate_hz / 8_000).clamp(2, 6) as usize;
        let ds: Vec<i16> = raw_samples
            .chunks(factor)
            .map(|ch| {
                let sum: i64 = ch.iter().map(|&s| i64::from(s)).sum();
                (sum / ch.len() as i64).clamp(i64::from(i16::MIN), i64::from(i16::MAX)) as i16
            })
            .collect();
        (sample_rate_hz / factor as u32, ds)
    } else {
        (sample_rate_hz.clamp(8_000, 15_999), raw_samples)
    };
    if samples.is_empty() {
        return Err(EngineError::EmptyMessage);
    }

    const BLOCK_ALIGN: usize = 256;
    const SAMPLES_PER_BLOCK: usize = (BLOCK_ALIGN - 4) * 2 + 1; // 505 samples/block
    let mut data_out = Vec::with_capacity(samples.len().div_ceil(SAMPLES_PER_BLOCK) * BLOCK_ALIGN);
    let mut step_index: i32 = 0;

    for block in samples.chunks(SAMPLES_PER_BLOCK) {
        let mut predictor = i32::from(block[0]);
        data_out.extend_from_slice(&(predictor as i16).to_le_bytes());
        data_out.push(step_index.clamp(0, 88) as u8);
        data_out.push(0); // reserved
        let mut byte_acc = 0u8;
        let mut high_nibble = false;
        let mut written_in_block = 4usize;

        for &sample in &block[1..] {
            let step = IMA_STEP_TABLE[step_index as usize];
            let mut diff = i32::from(sample) - predictor;
            let mut nibble: i32 = 0;
            if diff < 0 {
                nibble = 8;
                diff = -diff;
            }
            let mut vpdiff = step >> 3;
            if diff >= step {
                nibble |= 4;
                diff -= step;
                vpdiff += step;
            }
            if diff >= (step >> 1) {
                nibble |= 2;
                diff -= step >> 1;
                vpdiff += step >> 1;
            }
            if diff >= (step >> 2) {
                nibble |= 1;
                vpdiff += step >> 2;
            }
            if (nibble & 8) != 0 {
                predictor -= vpdiff;
            } else {
                predictor += vpdiff;
            }
            predictor = predictor.clamp(-32768, 32767);
            step_index = (step_index + IMA_INDEX_TABLE[nibble as usize]).clamp(0, 88);

            if !high_nibble {
                byte_acc = (nibble as u8) & 0x0F;
                high_nibble = true;
            } else {
                byte_acc |= ((nibble as u8) & 0x0F) << 4;
                data_out.push(byte_acc);
                written_in_block += 1;
                high_nibble = false;
            }
        }
        if high_nibble {
            data_out.push(byte_acc);
            written_in_block += 1;
        }
        while written_in_block < BLOCK_ALIGN {
            data_out.push(0);
            written_in_block += 1;
        }
    }

    let data_len = data_out.len() as u32;
    let total_samples_u32 = samples.len().min(u32::MAX as usize) as u32;
    let avg_bytes_per_sec =
        ((u64::from(out_rate) * BLOCK_ALIGN as u64) / SAMPLES_PER_BLOCK as u64).max(1) as u32;
    // RIFF header (12) + fmt chunk (28) + fact chunk (12) + data header (8) + data
    let riff_size = (4 + 28 + 12 + 8u32).saturating_add(data_len);
    let mut wav = Vec::with_capacity(60 + data_out.len());
    wav.extend_from_slice(b"RIFF");
    wav.extend_from_slice(&riff_size.to_le_bytes());
    wav.extend_from_slice(b"WAVE");
    // fmt chunk (20 bytes body: 16 base + 2 cbSize + 2 wSamplesPerBlock)
    wav.extend_from_slice(b"fmt ");
    wav.extend_from_slice(&20u32.to_le_bytes());
    wav.extend_from_slice(&0x0011u16.to_le_bytes()); // WAVE_FORMAT_DVI_ADPCM (IMA)
    wav.extend_from_slice(&1u16.to_le_bytes()); // mono
    wav.extend_from_slice(&out_rate.to_le_bytes());
    wav.extend_from_slice(&avg_bytes_per_sec.to_le_bytes());
    wav.extend_from_slice(&(BLOCK_ALIGN as u16).to_le_bytes());
    wav.extend_from_slice(&4u16.to_le_bytes()); // 4 bits per sample
    wav.extend_from_slice(&2u16.to_le_bytes()); // cbSize = 2
    wav.extend_from_slice(&(SAMPLES_PER_BLOCK as u16).to_le_bytes());
    // fact chunk (required by WAVE IMA-ADPCM spec for exact sample count)
    wav.extend_from_slice(b"fact");
    wav.extend_from_slice(&4u32.to_le_bytes());
    wav.extend_from_slice(&total_samples_u32.to_le_bytes());
    // data chunk
    wav.extend_from_slice(b"data");
    wav.extend_from_slice(&data_len.to_le_bytes());
    wav.extend_from_slice(&data_out);
    Ok(wav)
}

/// Decodes a mono IMA-ADPCM (`format_tag = 0x0011`) RIFF/WAVE payload into `(sample_rate, pcm16)`.
pub fn decode_ima_adpcm_to_pcm16(
    data: &[u8],
    block_align: usize,
    samples_per_block: usize,
    fact_samples: Option<usize>,
) -> Vec<i16> {
    if block_align < 4 || samples_per_block == 0 || data.len() < block_align {
        return Vec::new();
    }
    let max_blocks = (data.len() / block_align).min(4096);
    let mut out = Vec::with_capacity((max_blocks * samples_per_block).min(960_000));
    for blk in data.chunks_exact(block_align).take(max_blocks) {
        let mut predictor = i32::from(i16::from_le_bytes([blk[0], blk[1]]));
        let mut step_index = i32::from(blk[2]).clamp(0, 88);
        out.push(predictor as i16);
        let mut emitted = 1usize;
        for &byte in &blk[4..] {
            for shift in [0u8, 4u8] {
                if emitted >= samples_per_block {
                    break;
                }
                let nibble = i32::from((byte >> shift) & 0x0F);
                let step = IMA_STEP_TABLE[step_index as usize];
                let mut vpdiff = step >> 3;
                if (nibble & 4) != 0 {
                    vpdiff += step;
                }
                if (nibble & 2) != 0 {
                    vpdiff += step >> 1;
                }
                if (nibble & 1) != 0 {
                    vpdiff += step >> 2;
                }
                if (nibble & 8) != 0 {
                    predictor -= vpdiff;
                } else {
                    predictor += vpdiff;
                }
                predictor = predictor.clamp(-32768, 32767);
                step_index = (step_index + IMA_INDEX_TABLE[nibble as usize]).clamp(0, 88);
                out.push(predictor as i16);
                emitted += 1;
            }
        }
    }
    if let Some(limit) = fact_samples
        && limit > 0
        && limit < out.len()
    {
        out.truncate(limit);
    }
    out
}

// Independent blocks avoid predictor drift after packet loss. The first six
// bytes identify the format, decimation factor and original PCM sample count.
pub(crate) fn pack_voice_frame(pcm: &[u8], congested: bool) -> Result<Vec<u8>, EngineError> {
    if pcm.len() < 32 || pcm.len() > 32768 || !pcm.len().is_multiple_of(2) {
        return Err(EngineError::InvalidRequest);
    }
    let count = pcm.len() / 2;
    let stride = if congested { 2 } else { 1 };
    // The existing WAV encoder decimates 16 kHz input by two. For full
    // bandwidth retain all samples; no WAV metadata goes on the wire.
    let wav = Zeroizing::new(encode_compact_adpcm_wav(pcm, 8000 * stride)?);
    let samples = count.div_ceil(stride as usize);
    let size = (samples - 1) / 505 * 256 + 4 + ((samples - 1) % 505).div_ceil(2);
    let mut frame = Vec::with_capacity(size + 6);
    frame.extend_from_slice(b"RA1");
    frame.push(stride as u8);
    frame.extend_from_slice(&(count as u16).to_le_bytes());
    frame.extend_from_slice(&wav[60..60 + size]);
    Ok(frame)
}

pub(crate) fn unpack_voice_frame(frame: &[u8]) -> Option<Vec<u8>> {
    if frame.len() < 10 || !frame.starts_with(b"RA1") || !matches!(frame[3], 1 | 2) {
        return None;
    }
    let count = u16::from_le_bytes([frame[4], frame[5]]) as usize;
    if !(16..=16384).contains(&count) {
        return None;
    }
    let stride = usize::from(frame[3]);
    let samples = count.div_ceil(stride);
    let size = (samples - 1) / 505 * 256 + 4 + ((samples - 1) % 505).div_ceil(2);
    if frame.len() != size + 6 {
        return None;
    }
    let mut data = Zeroizing::new(frame[6..].to_vec());
    data.resize(samples.div_ceil(505) * 256, 0);
    let decoded = Zeroizing::new(decode_ima_adpcm_to_pcm16(&data, 256, 505, Some(samples)));
    Some(
        (0..count)
            .flat_map(|i| decoded[i / stride].to_le_bytes())
            .collect(),
    )
}

#[test]
fn voice_frames_adapt_and_recover_after_loss() {
    for n in [16, 320, 505, 506, 640, 1024, 16384] {
        let pcm: Vec<u8> = (0..n)
            .flat_map(|i| ((i * 31) as i16).to_le_bytes())
            .collect();
        let full = pack_voice_frame(&pcm, false).unwrap();
        let low = pack_voice_frame(&pcm, true).unwrap();
        assert!(low.len() < full.len() && full.len() < pcm.len());
        assert!(unpack_voice_frame(&full[0..full.len() - 1]).is_none());
        for frame in [full, low] {
            let out = unpack_voice_frame(&frame).unwrap();
            assert_eq!(out.len(), pcm.len());
            let first = if frame[3] == 2 { 15_i16 } else { 0 };
            assert_eq!(&out[..2], &first.to_le_bytes());
            assert!(out.iter().any(|v| *v != 0));
        }
    }
}

/// Extracts `(format_tag, channels, sample_rate, bits_per_sample, data_slice)` from a RIFF/WAVE
/// buffer by walking actual chunks (handling `LIST`/`JUNK`/`fact`/extended `fmt ` chunks safely).
fn parse_wav_chunks(wav: &[u8]) -> Option<(u16, usize, u32, usize, &[u8])> {
    if wav.len() < 44 || &wav[0..4] != b"RIFF" || &wav[8..12] != b"WAVE" {
        return None;
    }
    let mut format_tag = 0u16;
    let mut channels = 0usize;
    let mut sample_rate = 0u32;
    let mut bits_per_sample = 0usize;
    let mut found_fmt = false;
    let mut data_slice: Option<&[u8]> = None;
    let mut offset = 12usize;
    let mut steps = 0usize;
    while offset + 8 <= wav.len() && steps < 256 {
        steps += 1;
        let id = &wav[offset..offset + 4];
        let len = u32::from_le_bytes([
            wav[offset + 4],
            wav[offset + 5],
            wav[offset + 6],
            wav[offset + 7],
        ]) as usize;
        let start = offset + 8;
        let end = start.saturating_add(len).min(wav.len());
        if id == b"fmt " && end >= start + 16 {
            let f = &wav[start..end];
            format_tag = u16::from_le_bytes([f[0], f[1]]);
            channels = u16::from_le_bytes([f[2], f[3]]) as usize;
            sample_rate = u32::from_le_bytes([f[4], f[5], f[6], f[7]]);
            bits_per_sample = u16::from_le_bytes([f[14], f[15]]) as usize;
            found_fmt = true;
        } else if id == b"data" {
            data_slice = Some(&wav[start..end]);
            if found_fmt {
                break;
            }
        }
        let next = start.saturating_add(len.saturating_add(len & 1));
        if next <= offset {
            break;
        }
        offset = next;
    }
    if !found_fmt || channels == 0 || sample_rate == 0 {
        return None;
    }
    Some((
        format_tag,
        channels,
        sample_rate,
        bits_per_sample,
        data_slice?,
    ))
}

/// Builds a compact IMA-ADPCM voice note WAV purely in RAM (Round-2 #3).
pub fn build_compact_voice_note_wav_bytes(
    pcm_or_wav: Option<&[u8]>,
    sample_rate_hz: u32,
    duration_ms: u64,
) -> Result<Zeroizing<Vec<u8>>, EngineError> {
    if let Some(raw) = pcm_or_wav
        && raw.len() as u64 > MAX_ATTACHMENT_BYTES
    {
        return Err(EngineError::PayloadTooLarge);
    }
    let (rate, pcm_bytes): (u32, Zeroizing<Vec<u8>>) = match pcm_or_wav.filter(|b| !b.is_empty()) {
        Some(raw) if raw.len() >= 44 && &raw[0..4] == b"RIFF" && &raw[8..12] == b"WAVE" => {
            let (fmt_tag, channels, hdr_rate, bps, data) =
                parse_wav_chunks(raw).ok_or(EngineError::InvalidRequest)?;
            if fmt_tag == 0x0011 {
                if extract_wav_metadata(raw).0.unwrap_or(0) == 0 {
                    return Err(EngineError::InvalidRequest);
                }
                return Ok(Zeroizing::new(raw.to_vec()));
            }
            if fmt_tag != 1 || bps != 16 || data.len() < channels * 2 {
                return Err(EngineError::InvalidRequest);
            }
            if channels == 1 {
                (hdr_rate, Zeroizing::new(data[..(data.len() & !1)].to_vec()))
            } else {
                // Downmix multi-channel 16-bit LE PCM to mono before ADPCM compression.
                let frame_bytes = channels * 2;
                let mut mono = Vec::with_capacity((data.len() / frame_bytes) * 2);
                for frame in data.chunks_exact(frame_bytes) {
                    let mut sum: i64 = 0;
                    for ch in 0..channels {
                        sum += i64::from(i16::from_le_bytes([frame[ch * 2], frame[ch * 2 + 1]]));
                    }
                    let avg = (sum / channels as i64)
                        .clamp(i64::from(i16::MIN), i64::from(i16::MAX))
                        as i16;
                    mono.extend_from_slice(&avg.to_le_bytes());
                }
                (hdr_rate, Zeroizing::new(mono))
            }
        }
        Some(raw_pcm) => {
            let even_len = raw_pcm.len() & !1;
            if even_len == 0 {
                return Err(EngineError::EmptyMessage);
            }
            (
                sample_rate_hz.clamp(8_000, 48_000),
                Zeroizing::new(raw_pcm[..even_len].to_vec()),
            )
        }
        None => {
            let r = sample_rate_hz.clamp(8_000, 48_000);
            let clamped_ms = duration_ms.clamp(250, 30_000);
            let total_samples = ((u64::from(r) * clamped_ms) / 1000) as usize;
            let mut samples = Vec::with_capacity(total_samples * 2);
            for i in 0..total_samples {
                let t = (i as f64) / (r as f64);
                let env = (1.0 - (i as f64 / total_samples.max(1) as f64) * 0.4).clamp(0.1, 1.0);
                let wave = ((2.0 * std::f64::consts::PI * 440.0 * t).sin() * 0.65
                    + (2.0 * std::f64::consts::PI * 660.0 * t).sin() * 0.35)
                    * env;
                let sample = (wave * 12_000.0) as i16;
                samples.extend_from_slice(&sample.to_le_bytes());
            }
            (r, Zeroizing::new(samples))
        }
    };
    let wav = Zeroizing::new(encode_compact_adpcm_wav(&pcm_bytes, rate)?);
    if wav.len() as u64 > MAX_ATTACHMENT_BYTES {
        return Err(EngineError::PayloadTooLarge);
    }
    Ok(wav)
}

/// Writes a compact IMA-ADPCM voice note WAV (used automatically on low-bandwidth RelayMesh/BLE).
pub fn write_compact_voice_note_wav(
    out_path: &Path,
    pcm_or_wav: Option<&[u8]>,
    sample_rate_hz: u32,
    duration_ms: u64,
) -> Result<u64, EngineError> {
    let wav = build_compact_voice_note_wav_bytes(pcm_or_wav, sample_rate_hz, duration_ms)?;
    write_private_file(out_path, &wav)?;
    Ok(wav.len() as u64)
}

pub fn build_attachment_metadata_tags(
    desc: &AttachmentDescriptor,
) -> Result<Vec<Tag>, EngineError> {
    let mut tags = vec![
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
    if let Some(ref thumb) = desc.thumbnail_b64
        && !thumb.is_empty()
        && thumb.len() <= 6144
    {
        tags.push(Tag::parse(["thumb", thumb]).map_err(|_| EngineError::InvalidRequest)?);
    }
    Ok(tags)
}

/// Builds NIP-17 `kind 15` file rumor tags for standard encrypted attachment delivery.
pub fn build_nip17_kind15_tags(
    peer_pubkey: PublicKey,
    desc: &AttachmentDescriptor,
    reply_to_event: Option<&str>,
    expires_at_secs: Option<u64>,
) -> Result<Vec<Tag>, EngineError> {
    if desc.url.trim().is_empty() || desc.url.len() > 2048 {
        return Err(EngineError::InvalidRequest);
    }
    let mut tags = vec![Tag::public_key(peer_pubkey)];
    tags.extend(build_attachment_metadata_tags(desc)?);
    if let Some(reply) = reply_to_event {
        let clean_reply = reply.trim();
        if clean_reply.is_empty()
            || clean_reply.len() > 128
            || clean_reply.chars().any(char::is_control)
        {
            return Err(EngineError::InvalidRequest);
        }
        tags.push(Tag::parse(["e", clean_reply]).map_err(|_| EngineError::InvalidRequest)?);
    }
    if let Some(exp) = expires_at_secs {
        tags.push(
            Tag::parse(["expiration", &exp.to_string()])
                .map_err(|_| EngineError::InvalidRequest)?,
        );
    }
    Ok(tags)
}

pub fn parse_attachment_descriptor_from_tags(
    raw_url: &str,
    tags: &Tags,
) -> Option<AttachmentDescriptor> {
    let trimmed_url = raw_url.trim();
    if trimmed_url.is_empty()
        || trimmed_url.len() > 2048
        || trimmed_url.chars().any(char::is_control)
    {
        return None;
    }
    let mut parsed_url = Url::parse(trimmed_url).ok()?;
    if !matches!(parsed_url.scheme(), "https" | "http" | "file")
        || !parsed_url.username().is_empty()
        || parsed_url.password().is_some()
    {
        return None;
    }
    parsed_url.set_fragment(None);
    let url = parsed_url.to_string();
    let find_tag = |name: &str| -> Option<String> {
        tags.iter().find_map(|t| {
            let slice = t.as_slice();
            if slice.len() >= 2 && slice[0] == name {
                Some(slice[1].clone())
            } else {
                None
            }
        })
    };
    let raw_mime = find_tag("file-type").unwrap_or_else(|| "application/octet-stream".into());
    let mime_type = if is_safe_mime_type(raw_mime.trim()) {
        let lower = raw_mime.trim().to_ascii_lowercase();
        if is_dangerous_active_mime(&lower) {
            "application/octet-stream".into()
        } else {
            lower
        }
    } else {
        "application/octet-stream".into()
    };
    let algorithm = find_tag("encryption-algorithm")
        .unwrap_or_else(|| "aes-gcm".into())
        .to_ascii_lowercase();
    if algorithm != "aes-gcm" {
        return None;
    }
    let is_lower_hex_len = |s: &str, expected: usize| -> bool {
        s.len() == expected && s.bytes().all(|b| b.is_ascii_hexdigit())
    };
    let key_hex = find_tag("decryption-key")?.trim().to_ascii_lowercase();
    let nonce_hex = find_tag("decryption-nonce")?.trim().to_ascii_lowercase();
    let ciphertext_sha256 = find_tag("x")?.trim().to_ascii_lowercase();
    let plaintext_sha256 = find_tag("ox")
        .unwrap_or_default()
        .trim()
        .to_ascii_lowercase();
    if !is_lower_hex_len(&key_hex, 64)
        || !is_lower_hex_len(&nonce_hex, 24)
        || !is_lower_hex_len(&ciphertext_sha256, 64)
        || (!plaintext_sha256.is_empty() && !is_lower_hex_len(&plaintext_sha256, 64))
    {
        return None;
    }
    let bytes = find_tag("size")
        .and_then(|s| s.parse::<u64>().ok())
        .unwrap_or(0);
    if bytes > MAX_ATTACHMENT_BYTES + 64 {
        return None;
    }
    let file_name = find_tag("alt")
        .map(|s| sanitize_display_filename(&s))
        .unwrap_or_else(|| "attachment.bin".into());
    let duration_ms = find_tag("duration-ms")
        .and_then(|s| s.parse::<u64>().ok())
        .filter(|&d| d <= 86_400_000);
    let waveform = find_tag("waveform-hex")
        .and_then(|h| hex::decode(h).ok())
        .map(|mut v| {
            v.truncate(64);
            v
        })
        .unwrap_or_default();
    let thumbnail_b64 = find_tag("thumb").filter(|s| {
        !s.is_empty()
            && s.len() <= 6144
            && base64::engine::general_purpose::STANDARD
                .decode(s)
                .is_ok_and(|raw| is_valid_thumbnail_image_bytes(&raw))
    });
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
        thumbnail_b64,
    })
}

/// Validates that decoded inline thumbnail bytes have a safe raster image magic header
/// (JPEG, PNG, WebP, or GIF) before allowing Skia/OS image decoders to touch them (Round-3 #4).
pub(crate) fn is_valid_thumbnail_image_bytes(bytes: &[u8]) -> bool {
    if bytes.len() < 12 || bytes.len() > 4096 {
        return false;
    }
    let is_jpeg = bytes.starts_with(&[0xFF, 0xD8, 0xFF]);
    let is_png = bytes.starts_with(b"\x89PNG\r\n\x1a\n");
    let is_webp = bytes.starts_with(b"RIFF") && &bytes[8..12] == b"WEBP";
    let is_gif = bytes.starts_with(b"GIF87a") || bytes.starts_with(b"GIF89a");
    is_jpeg || is_png || is_webp || is_gif
}

/// Parses an incoming NIP-17 `kind 15` rumor into an `AttachmentDescriptor`.
pub fn parse_nip17_kind15_rumor(rumor: &UnsignedEvent) -> Option<AttachmentDescriptor> {
    parse_attachment_descriptor_from_tags(&rumor.content, &rumor.tags)
}

/// Extracts `(duration_ms, 32-bucket RMS waveform)` from a RIFF/WAVE PCM buffer,
/// walking RIFF chunks so preceding `JUNK`/`LIST`/`bext` or extensible `fmt ` chunks work reliably.
pub fn extract_wav_metadata(wav_bytes: &[u8]) -> (Option<u64>, Vec<u8>) {
    if wav_bytes.len() < 44 || &wav_bytes[0..4] != b"RIFF" || &wav_bytes[8..12] != b"WAVE" {
        return (None, Vec::new());
    }
    let mut format_tag = 1u16;
    let mut channels = 1usize;
    let mut sample_rate = 0u32;
    let mut block_align = 2usize;
    let mut bits_per_sample = 16usize;
    let mut samples_per_block = 0usize;
    let mut fact_samples: Option<usize> = None;
    let mut found_fmt = false;
    let mut pcm_slice: Option<&[u8]> = None;

    let mut offset = 12usize;
    let mut chunk_steps = 0usize;
    while offset + 8 <= wav_bytes.len() && chunk_steps < 256 {
        chunk_steps += 1;
        let chunk_id = &wav_bytes[offset..offset + 4];
        let chunk_len = u32::from_le_bytes([
            wav_bytes[offset + 4],
            wav_bytes[offset + 5],
            wav_bytes[offset + 6],
            wav_bytes[offset + 7],
        ]) as usize;
        let data_start = offset + 8;
        let clamped_end = data_start.saturating_add(chunk_len).min(wav_bytes.len());
        if chunk_id == b"fmt " && clamped_end >= data_start + 16 {
            let fmt = &wav_bytes[data_start..clamped_end];
            format_tag = u16::from_le_bytes([fmt[0], fmt[1]]);
            channels = u16::from_le_bytes([fmt[2], fmt[3]]).clamp(1, 8) as usize;
            sample_rate = u32::from_le_bytes([fmt[4], fmt[5], fmt[6], fmt[7]]);
            block_align = u16::from_le_bytes([fmt[12], fmt[13]]) as usize;
            bits_per_sample = u16::from_le_bytes([fmt[14], fmt[15]]).max(4) as usize;
            if fmt.len() >= 20 {
                samples_per_block = u16::from_le_bytes([fmt[18], fmt[19]]) as usize;
            }
            found_fmt = true;
        } else if chunk_id == b"fact" && clamped_end >= data_start + 4 {
            fact_samples = Some(u32::from_le_bytes([
                wav_bytes[data_start],
                wav_bytes[data_start + 1],
                wav_bytes[data_start + 2],
                wav_bytes[data_start + 3],
            ]) as usize);
        } else if chunk_id == b"data" {
            pcm_slice = Some(&wav_bytes[data_start..clamped_end]);
            if found_fmt {
                break;
            }
        }
        let next_offset = data_start.saturating_add(chunk_len.saturating_add(chunk_len & 1));
        if next_offset <= offset {
            break;
        }
        offset = next_offset;
    }

    if !found_fmt {
        format_tag = u16::from_le_bytes([wav_bytes[20], wav_bytes[21]]);
        channels = u16::from_le_bytes([wav_bytes[22], wav_bytes[23]]).clamp(1, 8) as usize;
        sample_rate =
            u32::from_le_bytes([wav_bytes[24], wav_bytes[25], wav_bytes[26], wav_bytes[27]]);
        block_align = u16::from_le_bytes([wav_bytes[32], wav_bytes[33]]) as usize;
        bits_per_sample = u16::from_le_bytes([wav_bytes[34], wav_bytes[35]]).max(4) as usize;
    }
    let pcm = pcm_slice.unwrap_or(&wav_bytes[44..]);
    if format_tag == 0x0011 && channels == 1 && sample_rate > 0 {
        let spb = if samples_per_block > 0 {
            samples_per_block
        } else if block_align >= 4 {
            (block_align - 4) * 2 + 1
        } else {
            0
        };
        let decoded = decode_ima_adpcm_to_pcm16(pcm, block_align, spb, fact_samples);
        if decoded.is_empty() {
            return (None, Vec::new());
        }
        let dur_ms = ((decoded.len() as u64).saturating_mul(1000)) / u64::from(sample_rate);
        let buckets = 32usize;
        let mut peaks = Vec::with_capacity(buckets);
        let mut max_peak = 1u32;
        for b in 0..buckets {
            let start = (b * decoded.len()) / buckets;
            let end = (((b + 1) * decoded.len()) / buckets)
                .max(start + 1)
                .min(decoded.len());
            let mut sum_sq: u64 = 0;
            let mut count: u64 = 0;
            for &s in &decoded[start..end] {
                let mag = s.unsigned_abs() as u64;
                sum_sq = sum_sq.saturating_add(mag * mag);
                count += 1;
            }
            let rms = sum_sq
                .checked_div(count)
                .map(|m| (m as f64).sqrt() as u32)
                .unwrap_or(0);
            if rms > max_peak {
                max_peak = rms;
            }
            peaks.push(rms);
        }
        let waveform = peaks
            .into_iter()
            .map(|p| (((u64::from(p) * 100) / u64::from(max_peak)).clamp(8, 100)) as u8)
            .collect();
        return (Some(dur_ms), waveform);
    }
    let bytes_per_frame = channels * (bits_per_sample / 8).max(1);

    let duration_ms = if sample_rate > 0 && bytes_per_frame > 0 {
        let frames = pcm.len() / bytes_per_frame;
        Some(((frames as u64).saturating_mul(1000)) / u64::from(sample_rate))
    } else {
        None
    };

    if bits_per_sample != 16 || pcm.len() < bytes_per_frame.max(2) {
        return (duration_ms, Vec::new());
    }
    let total_frames = pcm.len() / bytes_per_frame;
    if total_frames == 0 {
        return (duration_ms, Vec::new());
    }
    let buckets = 32usize;
    let mut peaks = Vec::with_capacity(buckets);
    let mut max_peak = 1u32;
    for b in 0..buckets {
        let start = (b * total_frames) / buckets;
        let end = (((b + 1) * total_frames) / buckets)
            .max(start + 1)
            .min(total_frames);
        let stride = ((end - start) / 4096).max(1);
        let mut sum_sq: u64 = 0;
        let mut count: u64 = 0;
        let mut frame_idx = start;
        while frame_idx < end {
            let base = frame_idx * bytes_per_frame;
            for ch in 0..channels {
                let off = base + ch * 2;
                if off + 1 < pcm.len() {
                    let sample = i16::from_le_bytes([pcm[off], pcm[off + 1]]).unsigned_abs() as u64;
                    sum_sq = sum_sq.saturating_add(sample * sample);
                    count += 1;
                }
            }
            frame_idx += stride;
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
    let trimmed = cleaned.trim_matches('.');
    if trimmed.is_empty() {
        "attachment.bin".into()
    } else {
        trimmed.to_owned()
    }
}
