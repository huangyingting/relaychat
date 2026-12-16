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
mod personal_sync;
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

pub fn ensure_crypto_provider() {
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

        let (token, code) = eng_a
            .mls
            .export_device_pairing_bundle_v2(&eng_a.store, &acct.account_id, true, None)
            .expect("export pairing");
        let eng_b = RelayChatEngine::open(None).expect("open B");
        let accepted = eng_b
            .accept_device_pairing(None, &token, &code)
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
        png.extend_from_slice(&[
            0, 0, 0, 3, b't', b'E', b'X', b't', b'G', b'P', b'S', 0, 0, 0, 0,
        ]);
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
        jpeg.extend_from_slice(&[
            0xFF, 0xEE, 0x00, 0x0E, b'A', b'd', b'o', b'b', b'e', 0, 100, 0, 0, 0, 0, 1,
        ]);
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
        assert!(
            crate::engine::parse_socks5_proxy_addr("")
                .expect("empty")
                .is_none()
        );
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
            .put_setting(
                &acct.account_id,
                "endpoint_proxy_url",
                "socks5h://127.0.0.1:9050",
            )
            .expect("put proxy");
        let (bundle, _) = eng_a
            .store
            .export_backup(&acct.account_id, "strong-backup-passphrase", None)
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

    #[tokio::test]
    async fn v05_adpcm_voice_safety_number_duress_pin_kek_proxy_test_sos_and_mls_commit_order() {
        // 1. Compact IMA-ADPCM voice compression (#2): 30s of 16 kHz PCM (960 KiB) shrinks < 130 KiB!
        let samples_30s = 16_000usize * 30;
        let mut pcm = Vec::with_capacity(samples_30s * 2);
        for i in 0..samples_30s {
            let s = ((i as f64 * 0.08).sin() * 14_000.0) as i16;
            pcm.extend_from_slice(&s.to_le_bytes());
        }
        let adpcm_wav = crate::media::encode_compact_adpcm_wav(&pcm, 16_000).expect("encode adpcm");
        assert!(adpcm_wav.len() < 130_000, "got {} bytes", adpcm_wav.len());
        let (dur_ms, wave) = crate::media::extract_wav_metadata(&adpcm_wav);
        assert!(dur_ms.unwrap_or(0) >= 29_000 && dur_ms.unwrap_or(0) <= 31_000);
        assert_eq!(wave.len(), 32);

        // 2. Deterministic order-independent 60-digit Safety Number (#4)
        let sn1 = crate::crypto::compute_safety_number(&"a".repeat(64), &"b".repeat(64));
        let sn2 = crate::crypto::compute_safety_number(&"b".repeat(64), &"a".repeat(64));
        assert_eq!(sn1, sn2);
        assert_eq!(sn1.split_whitespace().count(), 12);
        assert_eq!(sn1.replace(' ', "").len(), 60);

        // 3. OpenMLS deterministic concurrent commit tie-breaking (#9)
        assert_eq!(
            crate::mls::compare_commit_priority(3, "aaaa", 3, "ffff"),
            std::cmp::Ordering::Greater
        );
        assert_eq!(
            crate::mls::compare_commit_priority(4, "ffff", 3, "aaaa"),
            std::cmp::Ordering::Greater
        );

        // 4. Hardware KEK wrapping & transparent migration of legacy vault.key (#11)
        let dir = std::env::temp_dir().join(format!("relaychat-kek-test-{}", uuid::Uuid::new_v4()));
        {
            let e1 = RelayChatEngine::open(Some(&dir)).expect("legacy open");
            let a = e1
                .store
                .create_local_account(Some("VaultOwner"))
                .expect("acct");
            assert_eq!(a.display_name.as_deref(), Some("VaultOwner"));
            assert_eq!(std::fs::read(dir.join("vault.key")).unwrap().len(), 32);
        }
        let kek = [0x5Au8; 32];
        {
            let e2 =
                RelayChatEngine::open_with_kek(Some(&dir), Some(kek)).expect("migrated kek open");
            let list = e2.store.list_accounts().expect("list");
            assert_eq!(list.len(), 1);
            assert_eq!(list[0].display_name.as_deref(), Some("VaultOwner"));
            assert!(
                std::fs::read(dir.join("vault.key"))
                    .unwrap()
                    .starts_with(b"KEK1")
            );
        }
        // Wrong KEK must fail closed
        assert!(RelayChatEngine::open_with_kek(Some(&dir), Some([0x11u8; 32])).is_err());
        let _ = std::fs::remove_dir_all(&dir);

        // 5. Real local TCP SOCKS5 greeting self-test (#6)
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let socks_addr = listener.local_addr().unwrap();
        let srv = tokio::spawn(async move {
            use tokio::io::{AsyncReadExt, AsyncWriteExt};
            if let Ok((mut s, _)) = listener.accept().await {
                let mut buf = [0u8; 3];
                let _ = s.read_exact(&mut buf).await;
                if buf == [0x05, 0x01, 0x00] {
                    let _ = s.write_all(&[0x05, 0x00]).await;
                }
            }
        });
        let eng = RelayChatEngine::open(None).expect("open");
        let acct = eng
            .store
            .create_local_account(Some("FieldOp"))
            .expect("acct");
        let probe = eng
            .test_socks5_proxy(&acct.account_id, Some(&format!("socks5h://{socks_addr}")))
            .await
            .expect("probe");
        assert_eq!(probe["reachable"], true);
        let _ = srv.await;

        // 6. SOS Broadcast + 15s rate limit (#3) & Redacted Diagnostics (#4)
        let sos_msg = eng
            .send_mesh_sos(
                &acct.account_id,
                "Sprained ankle",
                Some(37.7749),
                Some(-122.4194),
                Some(10.0),
            )
            .await
            .expect("sos");
        assert!(
            sos_msg
                .decrypted_body
                .unwrap()
                .contains("[RELAYCHAT_SOS:37.77490,-122.41940")
        );
        assert!(
            eng.send_mesh_sos(&acct.account_id, "Spam", None, None, None)
                .await
                .is_err()
        );

        let diag = eng.run_diagnostics(&acct.account_id).await.expect("diag");
        assert_eq!(diag["vault_ok"], true);
        assert!(!diag.to_string().contains(&acct.mesh_fingerprint));

        // 7. Duress PIN silent wipe (#6)
        eng.set_account_pin(&acct.account_id, "1234")
            .expect("set pin");
        assert!(
            eng.set_account_duress_pin(&acct.account_id, "1234", "1234", "wipe")
                .is_err()
        );
        eng.set_account_duress_pin(&acct.account_id, "1234", "9999", "wipe")
            .expect("set duress");
        assert!(eng.store.has_account_duress_pin(&acct.account_id));
        let _ = eng.lock_account(&acct.account_id).await.expect("lock");
        let decoy = eng
            .unlock_account(&acct.account_id, "9999")
            .await
            .expect("duress unlock");
        assert_ne!(decoy.account_id, acct.account_id);
        // Original sensitive account was silently wiped!
        let remaining = eng.store.list_accounts().expect("list after wipe");
        assert_eq!(remaining.len(), 1);
        assert_eq!(remaining[0].account_id, decoy.account_id);

        // 8. NIP-13 Proof-of-Work leading zero bits (#4)
        assert_eq!(
            crate::nostr_ext::nip13_leading_zero_bits(&format!("0000{}", "f".repeat(60))),
            16
        );
        assert_eq!(
            crate::nostr_ext::nip13_leading_zero_bits(&format!("0001{}", "0".repeat(60))),
            15
        );
        assert_eq!(
            crate::nostr_ext::nip13_leading_zero_bits(&"f".repeat(64)),
            0
        );

        // 9. Inline encrypted thumbnail NIP-17 kind-15 metadata tag roundtrip (#2)
        use nostr_sdk::prelude::FinalizeUnsignedEvent;
        let dummy_pk = nostr_sdk::prelude::Keys::generate().public_key();
        let desc = crate::store::AttachmentDescriptor {
            url: "https://blossom.example/deadbeef".into(),
            mime_type: "image/jpeg".into(),
            file_name: "preview.jpg".into(),
            algorithm: "aes-gcm".into(),
            key_hex: "11".repeat(32),
            nonce_hex: "22".repeat(12),
            ciphertext_sha256: "aa".repeat(32),
            plaintext_sha256: "bb".repeat(32),
            bytes: 1234,
            duration_ms: None,
            waveform: Vec::new(),
            thumbnail_b64: Some("iVBORw0KGgoAAAANSUhEUg==".into()),
        };
        let tags = crate::media::build_nip17_kind15_tags(dummy_pk, &desc, None, None).unwrap();
        let rumor = nostr_sdk::prelude::EventBuilder::new(
            nostr_sdk::prelude::Kind::Custom(15),
            desc.url.clone(),
        )
        .tags(tags)
        .finalize_unsigned(dummy_pk);
        let parsed = crate::media::parse_nip17_kind15_rumor(&rumor).expect("parse kind 15");
        assert_eq!(
            parsed.thumbnail_b64.as_deref(),
            Some("iVBORw0KGgoAAAANSUhEUg==")
        );
        // Non-image garbage bytes in `thumb` tag must be rejected by magic-byte validation (Round-3 #4)
        let mut bad_desc = desc.clone();
        bad_desc.thumbnail_b64 = Some("AQIDBA==".into());
        let bad_tags =
            crate::media::build_nip17_kind15_tags(dummy_pk, &bad_desc, None, None).unwrap();
        let bad_rumor = nostr_sdk::prelude::EventBuilder::new(
            nostr_sdk::prelude::Kind::Custom(15),
            bad_desc.url.clone(),
        )
        .tags(bad_tags)
        .finalize_unsigned(dummy_pk);
        let bad_parsed = crate::media::parse_nip17_kind15_rumor(&bad_rumor).unwrap();
        assert!(bad_parsed.thumbnail_b64.is_none());
    }

    #[tokio::test]
    async fn review_fixes_mesh_call_signal_isolation_epoch_rekey_group_call_and_mls_meta() {
        // 1. RelayMesh call signal never leaks __relaychat_call_signal_v1__ into SQLite timeline!
        let eng_a = RelayChatEngine::open(None).expect("open A");
        let eng_b = RelayChatEngine::open(None).expect("open B");
        let a = eng_a.store.create_local_account(Some("Alice")).unwrap();
        let b = eng_b.store.create_local_account(Some("Bob")).unwrap();
        // Bob explicitly accepts Alice as a contact so Alice's call invite is permitted (Round-3 #4).
        eng_b
            .store
            .upsert_peer(
                &b.account_id,
                "relaymesh",
                &a.mesh_fingerprint,
                Some(&a.mesh_fingerprint),
                Some("Alice"),
                Some("pinned"),
            )
            .unwrap();
        let st_b = eng_b
            .start_mesh(&b.account_id, "balanced", &[])
            .await
            .unwrap();
        let b_udp = st_b.local_udp_addr.clone().unwrap();
        let _ = eng_a
            .start_mesh(&a.account_id, "balanced", std::slice::from_ref(&b_udp))
            .await
            .unwrap();
        tokio::time::sleep(std::time::Duration::from_millis(120)).await;
        let conv_a = eng_a
            .create_conversation(
                &a.account_id,
                "relaymesh",
                "noise",
                "direct",
                "Bob",
                std::slice::from_ref(&b.mesh_fingerprint),
            )
            .await
            .unwrap();
        let call = eng_a
            .start_call(&a.account_id, &conv_a.conversation_id, false)
            .await
            .unwrap();
        tokio::time::sleep(std::time::Duration::from_millis(250)).await;
        let tl_a = eng_a
            .timeline_page(&a.account_id, &conv_a.conversation_id, None, 20)
            .unwrap();
        assert!(
            tl_a.items.is_empty(),
            "sender timeline must never persist raw call_signal JSON"
        );
        let convs_b = eng_b.store.list_conversations(&b.account_id, true).unwrap();
        for cb in &convs_b {
            let tl_b = eng_b
                .timeline_page(&b.account_id, &cb.conversation_id, None, 20)
                .unwrap();
            assert!(
                tl_b.items.iter().all(|m| !m
                    .decrypted_body
                    .as_deref()
                    .unwrap_or("")
                    .contains("__relaychat_call_signal_v1__")),
                "receiver timeline must never persist raw call_signal JSON"
            );
        }
        assert!(
            eng_b
                .calls
                .list_active_calls_for_account(&b.account_id)
                .iter()
                .any(|c| c.call_id == call.call_id && c.state == "ringing")
        );

        // 2. join_call preserves installed media_secret epoch so epoch-2 E2EE rekey succeeds!
        let _ = eng_b
            .calls
            .join_call(
                &eng_b.store,
                &b.account_id,
                &call.call_id,
                &convs_b[0].conversation_id,
                None,
            )
            .await
            .unwrap();
        let _ = eng_a.calls.rotate_media_keys(&call.call_id).unwrap();
        let rekey_sig = eng_a
            .calls
            .build_call_signal(&call.call_id, "rekey", &a.mesh_fingerprint)
            .unwrap();
        let rekeyed_b = eng_b
            .calls
            .ingest_call_signal_for_account(
                Some(&b.account_id),
                &rekey_sig,
                Some(&convs_b[0].conversation_id),
            )
            .unwrap();
        assert_eq!(rekeyed_b.key_epoch, 2);
        let ct = eng_a
            .calls
            .encrypt_media_frame(&call.call_id, b"epoch2-pcm-frame")
            .unwrap();
        let pt = eng_b.calls.decrypt_media_frame(&call.call_id, &ct).unwrap();
        assert_eq!(pt, b"epoch2-pcm-frame");

        // 3. save_mls_group_meta updates mls_group_id_hex on conflict & delete_conversation cleans settings
        let gconv = eng_a
            .store
            .upsert_conversation(
                &a.account_id,
                "marmot",
                &"11".repeat(16),
                "marmot",
                "group",
                "private",
                "Squad",
            )
            .unwrap();
        eng_a
            .store
            .save_mls_group_meta(
                &a.account_id,
                &gconv.conversation_id,
                "aaaa",
                &"11".repeat(16),
                1,
                "member",
            )
            .unwrap();
        eng_a
            .store
            .save_mls_group_meta(
                &a.account_id,
                &gconv.conversation_id,
                "bbbb",
                &"11".repeat(16),
                3,
                "member",
            )
            .unwrap();
        let (gid, _, epoch, _) = eng_a
            .store
            .get_mls_group_meta(&a.account_id, &gconv.conversation_id)
            .unwrap()
            .unwrap();
        assert_eq!(gid, "bbbb");
        assert_eq!(epoch, 3);
        eng_a
            .store
            .put_setting(
                &a.account_id,
                &format!("pinned_msg:{}", gconv.conversation_id),
                "m1",
            )
            .unwrap();
        eng_a
            .store
            .delete_conversation(&a.account_id, &gconv.conversation_id)
            .unwrap();
        assert!(
            eng_a
                .store
                .get_setting(
                    &a.account_id,
                    &format!("pinned_msg:{}", gconv.conversation_id),
                )
                .unwrap()
                .is_none()
        );

        // 4. Backup/restore preserves privacy.dm_policy and privacy.nip13_min_pow
        eng_a
            .store
            .put_setting(&a.account_id, "privacy.dm_policy", "contacts_only")
            .unwrap();
        eng_a
            .store
            .put_setting(&a.account_id, "privacy.nip13_min_pow", "12")
            .unwrap();
        let (bundle, _) = eng_a
            .store
            .export_backup(&a.account_id, "backup-passphrase-123", None)
            .unwrap();
        let eng_c = RelayChatEngine::open(None).unwrap();
        let restored = eng_c
            .store
            .restore_backup("backup-passphrase-123", &bundle)
            .unwrap();
        assert_eq!(
            eng_c
                .store
                .get_setting(&restored.account_id, "privacy.dm_policy")
                .unwrap()
                .as_deref(),
            Some("contacts_only")
        );
        assert_eq!(
            eng_c
                .store
                .get_setting(&restored.account_id, "privacy.nip13_min_pow")
                .unwrap()
                .as_deref(),
            Some("12")
        );

        // 5. Persistent pairing bundle replay rejected even with existing_account_id = None
        let dir =
            std::env::temp_dir().join(format!("relaychat-pair-replay-{}", uuid::Uuid::new_v4()));
        let n_eng = RelayChatEngine::open(None).unwrap();
        let n_acct = n_eng
            .store
            .create_nostr_account(Some("Origin"), crate::store::EndpointConfig::default())
            .unwrap();
        let (pair_tok, pair_code) = n_eng
            .mls
            .export_device_pairing_bundle_v2(&n_eng.store, &n_acct.account_id, true, None)
            .unwrap();
        {
            let target1 = RelayChatEngine::open(Some(&dir)).unwrap();
            let _ = target1
                .mls
                .accept_device_pairing_bundle_v2(&target1.store, None, &pair_tok, &pair_code)
                .unwrap();
        }
        {
            let target2 = RelayChatEngine::open(Some(&dir)).unwrap();
            let replay_res = target2.mls.accept_device_pairing_bundle_v2(
                &target2.store,
                None,
                &pair_tok,
                &pair_code,
            );
            assert_eq!(replay_res, Err(EngineError::IdempotencyConflict));
        }
        let _ = std::fs::remove_dir_all(&dir);
        eng_a.shutdown().await;
        eng_b.shutdown().await;
        eng_c.shutdown().await;
        n_eng.shutdown().await;
    }

    #[tokio::test]
    async fn v11_v12_openmls_admin_roles_and_lora_220b_bridge_framing() {
        // 1. Issue #16: OpenMLS admin role enforcement & promote/demote
        let eng = RelayChatEngine::open(None).expect("open");
        let owner = eng
            .store
            .create_nostr_account(Some("Owner"), crate::store::EndpointConfig::default())
            .expect("owner acct");
        let owner_pk = owner.nostr_public_key.clone().unwrap();
        let peer_b = "b".repeat(64);
        let grp = eng
            .create_conversation(
                &owner.account_id,
                "marmot",
                "marmot",
                "group",
                "Admin Test Group",
                &[],
            )
            .await
            .expect("create grp");
        eng.store
            .upsert_participant(
                &owner.account_id,
                "marmot",
                &grp.conversation_id,
                &owner_pk,
                "join",
                "owner",
            )
            .unwrap();
        eng.store
            .upsert_participant(
                &owner.account_id,
                "marmot",
                &grp.conversation_id,
                &peer_b,
                "join",
                "member",
            )
            .unwrap();
        // Owner can promote & demote member
        eng.modify_marmot_membership(&owner.account_id, &grp.conversation_id, "promote", &peer_b)
            .await
            .expect("promote");
        let members = eng
            .store
            .list_participants(&owner.account_id, &grp.conversation_id)
            .unwrap();
        assert_eq!(
            members
                .iter()
                .find(|m| m.external_id == peer_b)
                .unwrap()
                .role,
            "moderator"
        );
        eng.modify_marmot_membership(&owner.account_id, &grp.conversation_id, "demote", &peer_b)
            .await
            .expect("demote");

        // Downgrading self to regular "member" while another peer is "owner" blocks remove & promote!
        eng.store
            .upsert_participant(
                &owner.account_id,
                "marmot",
                &grp.conversation_id,
                &owner_pk,
                "join",
                "member",
            )
            .unwrap();
        eng.store
            .upsert_participant(
                &owner.account_id,
                "marmot",
                &grp.conversation_id,
                &peer_b,
                "join",
                "owner",
            )
            .unwrap();
        let denied = eng
            .modify_marmot_membership(&owner.account_id, &grp.conversation_id, "remove", &peer_b)
            .await;
        assert_eq!(denied.unwrap_err(), EngineError::PermissionRequired);

        // 2. Issue #17: LoRa ≤220-byte frame encoding, strict MTU enforcement, ingest & dedup
        let frame = eng
            .encode_lora_frame_for_account(&owner.account_id, "SOS: Base Camp 31.23,121.47", 5)
            .expect("encode lora");
        assert!(frame.len() <= crate::mesh::LORA_MAX_FRAME_BYTES);
        let decoded = crate::mesh::decode_lora_frame(&frame).expect("decode lora");
        assert_eq!(decoded.hop_ttl, 5);
        assert_eq!(decoded.text, "SOS: Base Camp 31.23,121.47");

        // Oversized (>220B total) payload rejected deterministically with PayloadTooLarge
        let too_big = "X".repeat(205);
        assert_eq!(
            eng.encode_lora_frame_for_account(&owner.account_id, &too_big, 3),
            Err(EngineError::PayloadTooLarge)
        );

        // Receiver ingests LoRa frame into nearby conversation once and deduplicates replay
        let rx_eng = RelayChatEngine::open(None).expect("open rx");
        let rx_acct = rx_eng.store.create_local_account(Some("RxNode")).unwrap();
        let first = rx_eng
            .ingest_lora_frame_for_account(&rx_acct.account_id, &frame)
            .expect("ingest 1");
        assert!(first.is_some());
        assert_eq!(
            first.unwrap().decrypted_body.as_deref(),
            Some("SOS: Base Camp 31.23,121.47")
        );
        let replay = rx_eng
            .ingest_lora_frame_for_account(&rx_acct.account_id, &frame)
            .expect("ingest 2");
        assert!(replay.is_none());

        eng.shutdown().await;
        rx_eng.shutdown().await;
    }

    #[tokio::test]
    async fn v18_vault_encrypts_endpoints_names_titles_and_bodies_at_rest() {
        use crate::store::{EndpointConfig, MessageBodyEnvelope};

        let dir = std::env::temp_dir().join(format!("rc_v18_enc_{}", uuid::Uuid::new_v4()));
        std::fs::create_dir_all(&dir).unwrap();
        let kek = [0x5Au8; 32];
        let eng = RelayChatEngine::open_with_kek(Some(&dir), Some(kek)).expect("open");
        let private_ep = EndpointConfig {
            relays: vec!["wss://secret-corp-relay.internal.example/ws".into()],
            dm_relays: vec!["wss://secret-dm-relay.internal.example/ws".into()],
            blossom_url: "https://secret-blossom.internal.example".into(),
            service_url: "https://secret-aux.internal.example".into(),
            call_url: "wss://secret-sfu.internal.example/rtc".into(),
        };
        let acct = eng
            .store
            .create_nostr_account(Some("SecretDisplayName_Alice"), private_ep.clone())
            .unwrap();
        let read_back = eng.store.get_endpoints(&acct.account_id).unwrap();
        assert_eq!(read_back.relays, private_ep.relays);
        assert_eq!(read_back.blossom_url, private_ep.blossom_url);
        assert_eq!(read_back.call_url, private_ep.call_url);

        let peer_pk = "a".repeat(64);
        eng.store
            .upsert_peer(
                &acct.account_id,
                "nostr",
                &peer_pk,
                Some("fp-secret"),
                Some("SecretContact_Bob"),
                Some("verified"),
            )
            .unwrap();
        let conv = eng
            .store
            .upsert_conversation(
                &acct.account_id,
                "nostr",
                &peer_pk,
                "nip17",
                "direct",
                "private",
                "SecretRoomTitle_Summit",
            )
            .unwrap();
        let env = MessageBodyEnvelope {
            text: "UltraSensitiveSecretPayload_9981".into(),
            reply_to: None,
            reactions: Default::default(),
            edited: false,
        };
        eng.store
            .insert_or_get_message(
                &acct.account_id,
                "nostr",
                &conv.conversation_id,
                Some("evt-v18-1"),
                Some("cid-v18-1"),
                &acct.nostr_public_key.clone().unwrap(),
                "text",
                Some(&env),
                "available",
                None,
                1_700_000_000_000,
                None,
                "accepted",
            )
            .unwrap();
        eng.store
            .put_setting(
                &acct.account_id,
                "transcript:att-1",
                "SecretVoiceTranscript_4421",
            )
            .unwrap();
        eng.shutdown().await;

        // Scan every SQLite file on disk (vault.sqlite3 + any WAL/SHM) and verify
        // zero sensitive plaintext strings appear anywhere in raw bytes.
        let mut raw_bytes = Vec::new();
        for entry in std::fs::read_dir(&dir).unwrap().flatten() {
            if entry.path().is_file() {
                raw_bytes.extend(std::fs::read(entry.path()).unwrap_or_default());
            }
        }
        let lossy = String::from_utf8_lossy(&raw_bytes);
        for secret in [
            "SecretDisplayName_Alice",
            "SecretContact_Bob",
            "SecretRoomTitle_Summit",
            "UltraSensitiveSecretPayload_9981",
            "SecretVoiceTranscript_4421",
            "secret-corp-relay.internal.example",
            "secret-dm-relay.internal.example",
            "secret-blossom.internal.example",
            "secret-aux.internal.example",
            "secret-sfu.internal.example",
        ] {
            assert!(
                !lossy.contains(secret),
                "plaintext leaked in raw vault files: {secret}"
            );
        }
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[tokio::test]
    async fn round2_security_hardening_and_legacy_removal() {
        let dir = std::env::temp_dir().join(format!("rc_r2_sec_{}", uuid::Uuid::new_v4()));
        let kek = [0x42u8; 32];

        // 1. Mobile fail-closed KEK policy rejects raw unwrapped 32-byte vault.key (no legacy compat)
        std::fs::create_dir_all(&dir).unwrap();
        std::fs::write(dir.join("vault.key"), [0x99u8; 32]).unwrap();
        assert!(store::ClientStore::open_in_dir_with_kek_policy(&dir, Some(kek), true).is_err());
        let _ = std::fs::remove_dir_all(&dir);

        // Open cleanly with KEK
        let eng = RelayChatEngine::open_with_kek_policy(Some(&dir), Some(kek), true).unwrap();
        let acct = eng
            .store
            .create_nostr_account(Some("Alice"), store::EndpointConfig::default())
            .unwrap();
        eng.store
            .set_account_pin(&acct.account_id, "123456")
            .unwrap();

        // 2. Round-2 #1: export_backup requires primary PIN re-authentication
        assert!(
            eng.store
                .export_backup(&acct.account_id, "backup-pass", None)
                .is_err()
        );
        assert!(
            eng.store
                .export_backup(&acct.account_id, "backup-pass", Some("000000"))
                .is_err()
        );
        assert!(
            eng.store
                .export_backup(&acct.account_id, "backup-pass", Some("123456"))
                .is_ok()
        );

        // 3. Round-2 #3: send_voice_note never writes plaintext to voice_staging/
        let peer_pk = nostr_sdk::prelude::Keys::generate().public_key().to_hex();
        let conv = eng
            .store
            .upsert_conversation(
                &acct.account_id,
                "nostr",
                &peer_pk,
                "nip17",
                "direct",
                "private",
                "Bob",
            )
            .unwrap();
        let (_, voice_att) = eng
            .send_voice_note(
                &acct.account_id,
                &conv.conversation_id,
                "cid-voice-r2",
                None,
                16_000,
                500,
            )
            .await
            .unwrap();
        assert!(
            !dir.join("voice_staging").exists(),
            "voice_staging directory must never be created on disk"
        );
        let voice_cache = std::path::PathBuf::from(voice_att.local_cache_path.as_ref().unwrap());
        let raw_on_disk = std::fs::read(&voice_cache).unwrap();
        assert!(raw_on_disk.starts_with(store::ATTACHMENT_CACHE_MAGIC));
        let decrypted_wav = eng
            .store
            .read_cached_attachment_bytes(&acct.account_id, &voice_att.attachment_id)
            .unwrap();
        assert!(decrypted_wav.starts_with(b"RIFF"));

        // 4. Legacy plaintext attachment cache fallback removed: tampering to non-RCAT1 fails closed
        let mut tampered_path = voice_cache.clone();
        tampered_path.set_extension("plain");
        std::fs::write(&tampered_path, b"RIFF_UNENCRYPTED_PLAINTEXT").unwrap();
        eng.store
            .update_attachment_downloaded(
                &acct.account_id,
                &voice_att.attachment_id,
                tampered_path.to_str().unwrap(),
            )
            .unwrap();
        assert!(
            eng.store
                .read_cached_attachment_bytes(&acct.account_id, &voice_att.attachment_id)
                .is_err()
        );

        // 5. Round-2 #9: update_attachment_downloaded upserts engine_attachment_cleanup even when
        // no cleanup row existed, so sweep_expired unlinks the downloaded cache file on expiry.
        let (_, exp_att) = eng
            .send_voice_note_expiring(
                &acct.account_id,
                &conv.conversation_id,
                "cid-exp-r2",
                None,
                16_000,
                400,
                Some(1_000),
            )
            .await
            .unwrap();
        let exp_path = std::path::PathBuf::from(exp_att.local_cache_path.as_ref().unwrap());
        assert!(exp_path.exists());
        // Simulate missing cleanup row before download upsert
        eng.store
            .update_attachment_downloaded(
                &acct.account_id,
                &exp_att.attachment_id,
                exp_path.to_str().unwrap(),
            )
            .unwrap();
        tokio::time::sleep(std::time::Duration::from_millis(1_150)).await;
        let purged = eng.store.sweep_expired(&acct.account_id).unwrap();
        assert!(purged >= 1);
        assert!(
            !exp_path.exists(),
            "expired downloaded attachment must be unlinked from disk"
        );

        // 6. Round-2 #4: stop_udp_multicast_discovery aborts active UDP discovery cleanly
        let _ = eng
            .start_mesh(&acct.account_id, "balanced", &[])
            .await
            .unwrap();
        eng.stop_udp_multicast_discovery(&acct.account_id).await;

        // 7. Round-2 #8: Duress "decoy" concealment persists across engine close & cold reopen
        eng.store
            .set_account_duress_pin(&acct.account_id, "123456", "999999", "decoy")
            .unwrap();
        eng.lock_account(&acct.account_id).await.unwrap();
        let decoy = eng
            .unlock_account(&acct.account_id, "999999")
            .await
            .unwrap();
        assert_ne!(decoy.account_id, acct.account_id);
        let visible_before = eng.store.list_accounts().unwrap();
        assert_eq!(visible_before.len(), 1);
        assert_eq!(visible_before[0].account_id, decoy.account_id);
        eng.shutdown().await;

        // Reopen vault cold: decoy filter MUST survive restart so real account stays hidden!
        let eng2 = RelayChatEngine::open_with_kek_policy(Some(&dir), Some(kek), true).unwrap();
        let visible_after = eng2.store.list_accounts().unwrap();
        assert_eq!(visible_after.len(), 1);
        assert_eq!(visible_after[0].account_id, decoy.account_id);
        eng2.shutdown().await;
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[tokio::test]
    async fn round3_anti_social_engineering_and_zero_click_containment() {
        let dir_normal = std::env::temp_dir().join(format!("rc_r3_norm_{}", uuid::Uuid::new_v4()));
        let dir_decoy = std::env::temp_dir().join(format!("rc_r3_decoy_{}", uuid::Uuid::new_v4()));
        let kek = [0x77u8; 32];

        // 1. Round-3 #7: Normal vault and duress-decoy vault both store neutral `vault_state_v1`
        //    with identical row count & ciphertext length, and zero telltale `duress_decoy_account_id`.
        let eng_norm =
            RelayChatEngine::open_with_kek_policy(Some(&dir_normal), Some(kek), true).unwrap();
        let norm_acct = eng_norm
            .store
            .create_local_account(Some("NormalUser"))
            .unwrap();
        eng_norm
            .store
            .set_account_pin(&norm_acct.account_id, "123456")
            .unwrap();
        eng_norm.shutdown().await;

        let eng_decoy =
            RelayChatEngine::open_with_kek_policy(Some(&dir_decoy), Some(kek), true).unwrap();
        let real_acct = eng_decoy
            .store
            .create_local_account(Some("RealUser"))
            .unwrap();
        eng_decoy
            .store
            .set_account_pin(&real_acct.account_id, "123456")
            .unwrap();
        eng_decoy
            .store
            .set_account_duress_pin(&real_acct.account_id, "123456", "999999", "decoy")
            .unwrap();
        eng_decoy.lock_account(&real_acct.account_id).await.unwrap();
        let _ = eng_decoy
            .unlock_account(&real_acct.account_id, "999999")
            .await
            .unwrap();
        eng_decoy.shutdown().await;

        let read_meta = |d: &std::path::Path| -> Vec<(String, i64)> {
            let conn = rusqlite::Connection::open(d.join("relaychat_client.sqlite3")).unwrap();
            let mut stmt = conn
                .prepare("SELECT key, length(value_cipher) FROM engine_vault_meta ORDER BY key")
                .unwrap();
            stmt.query_map([], |r| Ok((r.get::<_, String>(0)?, r.get::<_, i64>(1)?)))
                .unwrap()
                .map(|r| r.unwrap())
                .collect()
        };
        let norm_meta = read_meta(&dir_normal);
        let decoy_meta = read_meta(&dir_decoy);
        assert_eq!(norm_meta.len(), 1);
        assert_eq!(norm_meta[0].0, "vault_state_v1");
        assert_eq!(
            norm_meta, decoy_meta,
            "normal and duress-decoy vaults must have identical engine_vault_meta key & ciphertext size"
        );
        let raw_decoy_db =
            std::fs::read(dir_decoy.join("relaychat_client.sqlite3")).unwrap_or_default();
        assert!(
            !String::from_utf8_lossy(&raw_decoy_db).contains("duress_decoy_account_id"),
            "telltale duress_decoy_account_id key must never appear in SQLite"
        );
        let _ = std::fs::remove_dir_all(&dir_normal);
        let _ = std::fs::remove_dir_all(&dir_decoy);

        // 2. Round-3 #1: Unsolicited discovered mesh peer defaults to `unknown` (NOT `pinned`)
        let eng_a = RelayChatEngine::open(None).unwrap();
        let eng_b = RelayChatEngine::open(None).unwrap();
        let a = eng_a.store.create_local_account(Some("Stranger")).unwrap();
        let b = eng_b.store.create_local_account(Some("Victim")).unwrap();
        let (peer_view, changed) = eng_b
            .store
            .upsert_mesh_peer_checked(
                &b.account_id,
                "relaymesh",
                &a.mesh_fingerprint,
                &a.mesh_fingerprint,
                Some("Stranger"),
            )
            .unwrap();
        assert!(!changed);
        assert_eq!(peer_view.trust, "unknown");
        assert!(!eng_b.store.is_peer_accepted_contact(
            &b.account_id,
            "relaymesh",
            &a.mesh_fingerprint
        ));

        // 3. Round-3 #4: Unverified nearby stranger cannot trigger CallKit / Telecom ringing!
        let st_b = eng_b
            .start_mesh(&b.account_id, "balanced", &[])
            .await
            .unwrap();
        let b_udp = st_b.local_udp_addr.clone().unwrap();
        let _ = eng_a
            .start_mesh(&a.account_id, "balanced", std::slice::from_ref(&b_udp))
            .await
            .unwrap();
        tokio::time::sleep(std::time::Duration::from_millis(120)).await;
        let conv_a = eng_a
            .create_conversation(
                &a.account_id,
                "relaymesh",
                "noise",
                "direct",
                "Victim",
                std::slice::from_ref(&b.mesh_fingerprint),
            )
            .await
            .unwrap();
        let _ = eng_a
            .start_call(&a.account_id, &conv_a.conversation_id, false)
            .await
            .unwrap();
        tokio::time::sleep(std::time::Duration::from_millis(220)).await;
        assert!(
            eng_b
                .calls
                .list_active_calls_for_account(&b.account_id)
                .is_empty(),
            "unverified stranger must never trigger incoming call ringing"
        );
        eng_a.shutdown().await;
        eng_b.shutdown().await;
    }
}
