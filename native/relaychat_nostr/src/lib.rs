pub mod aux_client;
pub mod bitchat_wire;
pub mod calls;
pub mod crypto;
pub mod engine;
pub mod ffi;
pub mod media;
pub mod mesh;
pub mod mls;
pub mod nostr_ext;
pub mod session;
pub mod store;

pub use engine::RelayChatEngine;
pub use session::{EngineError, Message, Nip17Session, SessionConfig};

static ACTIVE_SOCKS5_PROXY: std::sync::RwLock<Option<(String, String, std::net::SocketAddr)>> =
    std::sync::RwLock::new(None);

pub(crate) fn set_active_socks5_proxy(
    account_id: Option<&str>,
    proxy_addr: Option<std::net::SocketAddr>,
) {
    if let Ok(mut guard) = ACTIVE_SOCKS5_PROXY.write() {
        *guard = match (account_id, proxy_addr) {
            // Canonicalize every SOCKS5 proxy to `socks5h://` so reqwest always
            // performs remote DNS resolution through the proxy (zero local DNS leak).
            (Some(aid), Some(addr)) => Some((aid.to_owned(), format!("socks5h://{addr}"), addr)),
            _ => None,
        };
    }
}

pub(crate) fn clear_active_socks5_proxy_for(account_id: &str) {
    if let Ok(mut guard) = ACTIVE_SOCKS5_PROXY.write()
        && guard.as_ref().is_some_and(|(aid, _, _)| aid == account_id)
    {
        *guard = None;
    }
}

pub(crate) fn active_socks5_proxy() -> Option<(String, std::net::SocketAddr)> {
    ACTIVE_SOCKS5_PROXY
        .read()
        .ok()
        .and_then(|g| g.as_ref().map(|(_, url, addr)| (url.clone(), *addr)))
}

pub(crate) fn ensure_crypto_provider() {
    let _ = rustls::crypto::ring::default_provider().install_default();
}

pub(crate) fn tls_client_config() -> rustls::ClientConfig {
    ensure_crypto_provider();
    let mut root_store = rustls::RootCertStore::empty();
    root_store.extend(webpki_roots::TLS_SERVER_ROOTS.iter().cloned());
    rustls::ClientConfig::builder()
        .with_root_certificates(root_store)
        .with_no_client_auth()
}

#[cfg(test)]
mod tls_tests {
    use super::*;

    #[test]
    fn rustls_ring_provider_and_reqwest_tls_build_cleanly() {
        ensure_crypto_provider();
        assert!(rustls::crypto::CryptoProvider::get_default().is_some());
        let client = reqwest::Client::builder()
            .tls_backend_preconfigured(tls_client_config())
            .build();
        assert!(client.is_ok());
    }

    #[tokio::test]
    async fn rename_conversation_snapshot_relay_health_and_device_pairing_backfill() {
        let eng_a = RelayChatEngine::open(None).expect("open A");
        let acct = eng_a
            .store
            .create_local_account(Some("Alice"))
            .expect("create local");
        let conv = eng_a
            .create_conversation(
                &acct.account_id,
                "relaymesh",
                "public",
                "channel",
                "old-name",
                &[],
            )
            .await
            .expect("create conv");
        let renamed = eng_a
            .rename_conversation(&acct.account_id, &conv.conversation_id, "New Squad")
            .await
            .expect("rename");
        assert_eq!(renamed.title, "New Squad");

        let _ = eng_a
            .send_text_in_conversation(
                &acct.account_id,
                &conv.conversation_id,
                "cid-backfill-1",
                "Hello paired sibling device!",
                None,
                None,
            )
            .await
            .expect("send text");
        // Disappearing message must NEVER be exported permanently into device-pairing backfill
        let _ = eng_a
            .send_text_in_conversation(
                &acct.account_id,
                &conv.conversation_id,
                "cid-ephemeral-1",
                "Burn after reading secret",
                None,
                Some(60),
            )
            .await
            .expect("send ephemeral");

        let snap = eng_a.snapshot(&acct.account_id).await.expect("snapshot");
        assert_eq!(snap["relay_health"]["status"], "offline");

        let token = eng_a
            .mls
            .export_device_pairing_bundle(&eng_a.store, &acct.account_id, true)
            .expect("export pairing");
        let eng_b = RelayChatEngine::open(None).expect("open B");
        let accepted = eng_b
            .accept_device_pairing(None, &token)
            .await
            .expect("accept pairing");
        assert_eq!(accepted["backfilled_messages"].as_u64(), Some(1));
    }

    #[test]
    fn strip_image_metadata_removes_jpeg_exif_and_png_text_chunks() {
        // Synthetic minimal JPEG: SOI + APP1(EXIF GPS) + DQT + SOS + EOI
        let mut jpeg = vec![0xFF, 0xD8];
        jpeg.extend_from_slice(&[0xFF, 0xE1, 0x00, 0x0A, b'E', b'x', b'i', b'f', 0, 0, 1, 2]);
        jpeg.extend_from_slice(&[0xFF, 0xDB, 0x00, 0x04, 0x11, 0x22]);
        jpeg.extend_from_slice(&[0xFF, 0xDA, 0x00, 0x02, 0xAA, 0xBB, 0xFF, 0xD9]);
        let cleaned = crate::media::strip_image_metadata("image/jpeg", &jpeg).expect("stripped");
        assert!(!cleaned.windows(4).any(|w| w == b"Exif"));
        assert!(cleaned.starts_with(&[0xFF, 0xD8]));
        assert!(cleaned.ends_with(&[0xFF, 0xD9]));

        // Synthetic minimal PNG: signature + IHDR + tEXt(GPS) + IEND
        let mut png = b"\x89PNG\r\n\x1a\n".to_vec();
        png.extend_from_slice(&[0, 0, 0, 1, b'I', b'H', b'D', b'R', 0, 0, 0, 0, 0]);
        png.extend_from_slice(&[0, 0, 0, 3, b't', b'E', b'X', b't', b'G', b'P', b'S', 0, 0, 0, 0]);
        png.extend_from_slice(&[0, 0, 0, 0, b'I', b'E', b'N', b'D', 0, 0, 0, 0]);
        let cleaned_png =
            crate::media::strip_image_metadata("image/png", &png).expect("stripped png");
        assert!(!cleaned_png.windows(4).any(|w| w == b"tEXt"));
        assert!(cleaned_png.windows(4).any(|w| w == b"IHDR"));
        assert!(cleaned_png.windows(4).any(|w| w == b"IEND"));
    }

    #[test]
    fn strip_image_metadata_preserves_app14_and_exif_orientation_while_dropping_gps() {
        // JPEG with EXIF APP1 (Orientation=6 + GPS string), APP14 Adobe color transform, DQT, SOS, EOI.
        let mut exif = b"Exif\0\0MM".to_vec();
        exif.extend_from_slice(&42u16.to_be_bytes());
        exif.extend_from_slice(&8u32.to_be_bytes());
        exif.extend_from_slice(&1u16.to_be_bytes());
        exif.extend_from_slice(&0x0112u16.to_be_bytes());
        exif.extend_from_slice(&3u16.to_be_bytes());
        exif.extend_from_slice(&1u32.to_be_bytes());
        exif.extend_from_slice(&6u16.to_be_bytes());
        exif.extend_from_slice(&0u16.to_be_bytes());
        exif.extend_from_slice(&0u32.to_be_bytes());
        exif.extend_from_slice(b"SECRET_GPS_LAT_37_7749");
        let app1_len = (exif.len() + 2) as u16;

        let mut jpeg = vec![0xFF, 0xD8];
        jpeg.push(0xFF);
        jpeg.push(0xE1);
        jpeg.extend_from_slice(&app1_len.to_be_bytes());
        jpeg.extend_from_slice(&exif);
        // APP14 Adobe marker (must be preserved for YCCK/CMYK color decoding)
        jpeg.extend_from_slice(&[0xFF, 0xEE, 0x00, 0x0E, b'A', b'd', b'o', b'b', b'e', 0, 100, 0, 0, 0, 0, 1]);
        jpeg.extend_from_slice(&[0xFF, 0xDB, 0x00, 0x04, 0x11, 0x22]);
        jpeg.extend_from_slice(&[0xFF, 0xDA, 0x00, 0x02, 0xAA, 0xBB, 0xFF, 0xD9]);

        let cleaned = crate::media::strip_image_metadata("image/jpeg", &jpeg).expect("stripped");
        assert!(!cleaned.windows(10).any(|w| w == b"SECRET_GPS"));
        assert!(cleaned.windows(5).any(|w| w == b"Adobe"));
        // Minimal sterile EXIF APP1 preserves Orientation=6 (tag 0x0112)
        assert!(cleaned.windows(4).any(|w| w == [0x01, 0x12, 0x00, 0x03]));
    }

    #[test]
    fn socks5_proxy_parser_validates_tor_and_rejects_bad_schemes() {
        let tor = crate::engine::parse_socks5_proxy_addr("socks5h://127.0.0.1:9050")
            .expect("valid tor")
            .expect("some");
        assert_eq!(tor.port(), 9050);
        assert!(crate::engine::parse_socks5_proxy_addr("").expect("empty").is_none());
        assert!(crate::engine::parse_socks5_proxy_addr("http://127.0.0.1:8080").is_err());
        assert!(crate::engine::parse_socks5_proxy_addr("socks5h://u:p@127.0.0.1:9050").is_err());
        assert!(crate::engine::parse_socks5_proxy_addr("socks5h://127.0.0.1:9050/path").is_err());
        assert!(crate::engine::parse_socks5_proxy_addr("socks5h://127.0.0.1:9050?a=1").is_err());

        // Canonicalization: even `socks5://` is always stored as `socks5h://` so reqwest
        // resolves hostnames remotely through the proxy with zero local DNS leaks.
        let bare = crate::engine::parse_socks5_proxy_addr("socks5://127.0.0.1:9050")
            .expect("socks5")
            .expect("addr");
        crate::set_active_socks5_proxy(Some("acct-tor"), Some(bare));
        let (canonical, addr) = crate::active_socks5_proxy().expect("active proxy");
        assert_eq!(canonical, "socks5h://127.0.0.1:9050");
        assert_eq!(addr.port(), 9050);
        // Stopping another account never clears acct-tor's active proxy
        crate::clear_active_socks5_proxy_for("acct-other");
        assert!(crate::active_socks5_proxy().is_some());
        crate::clear_active_socks5_proxy_for("acct-tor");
        assert!(crate::active_socks5_proxy().is_none());
    }

    #[tokio::test]
    async fn local_mesh_saved_messages_preserves_title_and_emits_no_self_handshake() {
        let eng = RelayChatEngine::open(None).expect("open");
        let acct = eng
            .store
            .create_local_account(Some("Solo"))
            .expect("create local");
        let conv = eng
            .store
            .upsert_conversation(
                &acct.account_id,
                "relaymesh",
                &acct.mesh_fingerprint,
                "noise",
                "direct",
                "private",
                "Saved Messages",
            )
            .expect("upsert self conv");
        let (msg, packets) = eng
            .mesh
            .send_private_direct_message(
                &eng.store,
                &acct.account_id,
                &acct.mesh_fingerprint,
                "self-cid-1",
                "Private local note",
                None,
                None,
            )
            .expect("send self text");
        assert!(packets.is_empty());
        assert_eq!(msg.delivery_state, "delivered");
        let convs = eng
            .store
            .list_conversations(&acct.account_id, true)
            .expect("list");
        let saved = convs
            .into_iter()
            .find(|c| c.conversation_id == conv.conversation_id)
            .expect("saved conv");
        assert!(saved.title == "Saved Messages");
    }

    #[test]
    fn backup_restore_preserves_tor_proxy_setting() {
        let eng_a = RelayChatEngine::open(None).expect("open A");
        let acct = eng_a
            .store
            .create_local_account(Some("TorUser"))
            .expect("create");
        eng_a
            .store
            .put_setting(&acct.account_id, "endpoint_proxy_url", "socks5h://127.0.0.1:9050")
            .expect("put proxy");
        let (bundle, _) = eng_a
            .store
            .export_backup(&acct.account_id, "strong-backup-passphrase")
            .expect("export");
        let eng_b = RelayChatEngine::open(None).expect("open B");
        let restored = eng_b
            .store
            .restore_backup("strong-backup-passphrase", &bundle)
            .expect("restore");
        let proxy = eng_b
            .store
            .get_setting(&restored.account_id, "endpoint_proxy_url")
            .expect("get proxy");
        assert_eq!(proxy.as_deref(), Some("socks5h://127.0.0.1:9050"));
    }

    #[test]
    fn round2_jpeg_drops_vendor_app5_dedups_orientation_and_bunker_rejects_ssrf() {
        // Vendor APP5 maker note (0xE5) must be stripped while APP0 JFIF (0xE0) stays
        let mut jpeg = vec![0xFF, 0xD8];
        jpeg.extend_from_slice(&[0xFF, 0xE0, 0x00, 0x07, b'J', b'F', b'I', b'F', 0]);
        jpeg.extend_from_slice(&[0xFF, 0xE5, 0x00, 0x08, b'M', b'A', b'K', b'E', b'R', b'!']);
        jpeg.extend_from_slice(&[0xFF, 0xDB, 0x00, 0x04, 0x11, 0x22]);
        jpeg.extend_from_slice(&[0xFF, 0xDA, 0x00, 0x02, 0xAA, 0xBB, 0xFF, 0xD9]);
        let cleaned = crate::media::strip_image_metadata("image/jpeg", &jpeg).expect("stripped");
        assert!(cleaned.windows(4).any(|w| w == b"JFIF"));
        assert!(!cleaned.windows(5).any(|w| w == b"MAKER"));

        // Bunker URI SSRF guard rejects cloud metadata & private RFC1918 IPs
        let pk = "a".repeat(64);
        assert!(
            crate::nostr_ext::parse_bunker_uri(&format!(
                "bunker://{pk}?relay=wss://169.254.169.254/relay"
            ))
            .is_err()
        );
        assert!(
            crate::nostr_ext::parse_bunker_uri(&format!(
                "bunker://{pk}?relay=wss://10.0.0.5/relay"
            ))
            .is_err()
        );
    }
}
