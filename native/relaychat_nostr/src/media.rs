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

use crate::crypto::{decrypt_attachment_aes256gcm, encrypt_attachment_aes256gcm, sha256_hex};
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

    let use_remote_proxy = account_proxy_url.is_some()
        && !crate::calls::is_loopback_http_host(host);
    let mut safe_addrs: Vec<SocketAddr> = Vec::new();
    let mut all_loopback = true;
    if use_remote_proxy {
        all_loopback = false;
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
    if (lower == "image/jpeg" || lower == "image/jpg") && bytes.len() >= 4 && bytes[0] == 0xFF && bytes[1] == 0xD8 {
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
        let chunk_len = u32::from_be_bytes([
            bytes[pos],
            bytes[pos + 1],
            bytes[pos + 2],
            bytes[pos + 3],
        ]) as usize;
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
    let raw_bytes = Zeroizing::new(fs::read(source_path).map_err(|_| EngineError::InvalidRequest)?);
    let mime_type = infer_mime_type(source_path, explicit_mime);
    let plaintext = match strip_image_metadata(&mime_type, &raw_bytes) {
        Some(cleaned) => Zeroizing::new(cleaned),
        None => raw_bytes,
    };
    let file_name = source_path
        .file_name()
        .and_then(|n| n.to_str())
        .map(sanitize_display_filename)
        .unwrap_or_else(|| "attachment.bin".into());
    let encrypted = encrypt_attachment_aes256gcm(&plaintext)?;

    let mirrors: Vec<&str> = blossom_url
        .split(',')
        .map(|s| s.trim().trim_end_matches('/'))
        .filter(|s| !s.is_empty())
        .take(8)
        .collect();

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
            // BUD-06 preflight HEAD /upload
            if let Ok(head_resp) = http
                .head(&upload_url)
                .header("Authorization", &auth)
                .header("X-SHA-256", &encrypted.ciphertext_sha256)
                .header("X-Content-Type", "application/octet-stream")
                .header("X-Content-Length", encrypted.ciphertext.len().to_string())
                .send()
                .await
                && ((head_resp.status().is_client_error()
                    && head_resp.status().as_u16() != 404
                    && head_resp.status().as_u16() != 405)
                    || head_resp.status().is_server_error())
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

    // Write local decrypted cache file ONLY after Blossom upload (or local staging) succeeds
    // so failed uploads never leave orphaned plaintext files on disk!
    let cache_dir = store.data_dir().join("attachments").join(account_id);
    let cached_plain_path = cache_dir.join(format!(
        "{}_{}",
        &encrypted.ciphertext_sha256[..16],
        sanitize_filename(&file_name)
    ));
    write_private_file(&cached_plain_path, &plaintext)?;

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
            key_hex: encrypted.key_hex.clone(),
            nonce_hex: encrypted.nonce_hex.clone(),
            ciphertext_sha256: encrypted.ciphertext_sha256.clone(),
            plaintext_sha256: encrypted.plaintext_sha256.clone(),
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
        let mut saw_ssrf_or_size_err: Option<EngineError> = None;
        for candidate in candidate_urls {
            let (parsed_url, http, is_trusted_origin) = match validate_and_build_pinned_blossom_client(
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
                loop {
                    match resp.chunk().await {
                        Ok(Some(chunk)) => {
                            if (body_buf.len() + chunk.len()) as u64 > MAX_ATTACHMENT_BYTES + 64 {
                                return Err(EngineError::PayloadTooLarge);
                            }
                            body_buf.extend_from_slice(&chunk);
                        }
                        Ok(None) => break,
                        Err(_) => {
                            stream_ok = false;
                            break;
                        }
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
    let plaintext = Zeroizing::new(decrypt_attachment_aes256gcm(
        &ciphertext,
        &desc.key_hex,
        &desc.nonce_hex,
        &desc.ciphertext_sha256,
        expected_plain,
    )?);

    let cache_dir = store.data_dir().join("attachments").join(account_id);
    let out_path = cache_dir.join(format!(
        "{}_{}",
        &desc.ciphertext_sha256[..16],
        sanitize_filename(&desc.file_name)
    ));
    write_private_file(&out_path, &plaintext)?;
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
/// Accepts raw 16-bit LE PCM samples (or an already-valid RIFF WAVE buffer) from the platform
/// microphone bridge, or synthesizes a clean 440Hz/660Hz acoustic chime when `pcm_or_wav` is empty.
pub fn write_voice_note_wav(
    out_path: &Path,
    pcm_or_wav: Option<&[u8]>,
    sample_rate_hz: u32,
    duration_ms: u64,
) -> Result<u64, EngineError> {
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
        write_private_file(out_path, raw)?;
        return Ok(raw.len() as u64);
    }
    let rate = sample_rate_hz.clamp(8_000, 48_000);
    let pcm_bytes: Vec<u8> = match pcm_or_wav.filter(|b| !b.is_empty()) {
        Some(raw_pcm) => {
            let even_len = raw_pcm.len() & !1;
            if even_len == 0 {
                return Err(EngineError::EmptyMessage);
            }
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
    if (44 + pcm_bytes.len()) as u64 > MAX_ATTACHMENT_BYTES {
        return Err(EngineError::PayloadTooLarge);
    }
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
    let mut channels = 1usize;
    let mut sample_rate = 0u32;
    let mut bits_per_sample = 16usize;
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
            channels = u16::from_le_bytes([fmt[2], fmt[3]]).clamp(1, 8) as usize;
            sample_rate = u32::from_le_bytes([fmt[4], fmt[5], fmt[6], fmt[7]]);
            bits_per_sample = u16::from_le_bytes([fmt[14], fmt[15]]).max(8) as usize;
            found_fmt = true;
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
        channels = u16::from_le_bytes([wav_bytes[22], wav_bytes[23]]).clamp(1, 8) as usize;
        sample_rate =
            u32::from_le_bytes([wav_bytes[24], wav_bytes[25], wav_bytes[26], wav_bytes[27]]);
        bits_per_sample = u16::from_le_bytes([wav_bytes[34], wav_bytes[35]]).max(8) as usize;
    }
    let pcm = pcm_slice.unwrap_or(&wav_bytes[44..]);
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
