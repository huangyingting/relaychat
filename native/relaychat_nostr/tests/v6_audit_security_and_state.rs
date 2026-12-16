use std::fs;

use base64::Engine;
use base64::engine::general_purpose::STANDARD as BASE64_STD;
use nostr_sdk::prelude::*;
use relaychat_nostr::bitchat_wire::{
    BITCHAT_TYPE_NOISE_HANDSHAKE, BITCHAT_TYPE_PUBLIC_MESSAGE, BITCHAT_WIRE_VERSION_V1,
    BitchatWirePacket, bitchat_peer_id_from_noise_pub, build_signed_bitchat_announcement,
};
use relaychat_nostr::calls::CallSignalPayload;
use relaychat_nostr::crypto::sha256_hex;
use relaychat_nostr::engine::RelayChatEngine;
use relaychat_nostr::media::extract_wav_metadata;
use relaychat_nostr::mesh::{MeshIngestOutcome, MeshWireEnvelope, QrIdentityProof};
use relaychat_nostr::mls::{MarmotApplicationPayload, ProcessedMarmotOutcome};
use relaychat_nostr::nostr_ext::{AccountNostrSigner, verify_nip05_identifier};
use relaychat_nostr::session::EngineError;
use relaychat_nostr::store::{AttachmentDescriptor, EndpointConfig, MessageBodyEnvelope, now_ms};
use serde_json::json;

fn empty_endpoints() -> EndpointConfig {
    EndpointConfig {
        relays: Vec::new(),
        dm_relays: Vec::new(),
        blossom_url: String::new(),
        service_url: String::new(),
        call_url: String::new(),
    }
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn v6_nip59_invariants_nip05_ssrf_and_mls_multi_device_replay_guards() {
    // 1. NIP-05 SSRF blocking on private/loopback/link-local hosts
    for blocked_addr in [
        "alice@127.0.0.1",
        "alice@localhost",
        "alice@169.254.169.254",
        "alice@[::1]",
    ] {
        let err = verify_nip05_identifier(blocked_addr, None, false)
            .await
            .expect_err("SSRF NIP-05 domain must be blocked");
        assert!(matches!(
            err,
            EngineError::InvalidRequest | EngineError::InvalidRelay
        ));
    }

    // 2. NIP-59 GiftWrap missing recipient "p" tag or already expired must be rejected
    let sender = Keys::generate();
    let bob = Keys::generate();
    let charlie = Keys::generate();
    let sender_signer = AccountNostrSigner::Local(sender.clone());
    let bob_signer = AccountNostrSigner::Local(bob.clone());
    let rumor = EventBuilder::new(Kind::PrivateDirectMessage, "secret hello")
        .tag(Tag::public_key(bob.public_key()))
        .finalize_unsigned(sender.public_key());

    // Wrapped for Charlie (`p = charlie`), unwrapped by Bob -> rejected!
    let wrong_target_wrap = sender_signer
        .wrap_nip59_gift(charlie.public_key(), rumor.clone())
        .await
        .unwrap();
    assert!(
        bob_signer
            .unwrap_nip59_gift(&wrong_target_wrap)
            .await
            .is_err()
    );

    // GiftWrap carrying an expired NIP-40 `expiration` tag -> rejected!
    let ephem = Keys::generate();
    let expired_tag = Tag::parse(["expiration", "1700000000"]).unwrap();
    let expired_wrap = EventBuilder::new(Kind::GiftWrap, "ciphertext")
        .tag(Tag::public_key(bob.public_key()))
        .tag(expired_tag)
        .finalize(&ephem)
        .unwrap();
    assert!(bob_signer.unwrap_nip59_gift(&expired_wrap).await.is_err());

    // 3. OpenMLS multi-device pairing: one-time replay guard + sibling leaf decryption!
    let engine_dev1 = RelayChatEngine::open(None).unwrap();
    let engine_dev2 = RelayChatEngine::open(None).unwrap();
    let acct1 = engine_dev1
        .store
        .create_nostr_account(Some("Alice-Phone"), empty_endpoints())
        .unwrap();
    let pk_hex = acct1.nostr_public_key.clone().unwrap();

    // Import same Nostr nsec onto second device (`engine_dev2`) so both leaves share `nostr_pubkey`!
    let secrets1 = engine_dev1
        .store
        .load_account_secrets(&acct1.account_id)
        .unwrap();
    let nsec_hex = secrets1
        .nostr_keys()
        .unwrap()
        .unwrap()
        .secret_key()
        .to_secret_hex();
    let acct2 = engine_dev2
        .store
        .import_nostr_account(&nsec_hex, None, Some("Alice-Laptop"), empty_endpoints())
        .unwrap();

    let (conv1, _, _, _) = engine_dev1
        .mls
        .create_group(
            &engine_dev1.store,
            &acct1.account_id,
            &pk_hex,
            "Multi-Device Vault",
            &[],
        )
        .unwrap();

    let (bundle_token, bundle_code) = engine_dev2
        .mls
        .export_device_pairing_bundle_v2(&engine_dev2.store, &acct2.account_id, false, None)
        .unwrap();
    let paired_info = engine_dev1
        .mls
        .accept_device_pairing_bundle_v2(
            &engine_dev1.store,
            Some(&acct1.account_id),
            &bundle_token,
            &bundle_code,
        )
        .unwrap();
    let dev2_kp_b64 = paired_info["mls_keypackage_b64"]
        .as_str()
        .expect("sibling device KeyPackage")
        .to_owned();

    // Replay of the exact same pairing bundle MUST be rejected!
    let replay_err = engine_dev1
        .mls
        .accept_device_pairing_bundle_v2(
            &engine_dev1.store,
            Some(&acct1.account_id),
            &bundle_token,
            &bundle_code,
        )
        .expect_err("replayed device pairing bundle must be rejected");
    assert!(matches!(replay_err, EngineError::IdempotencyConflict));

    // Add sibling leaf (same `nostr_pubkey`, distinct OpenMLS leaf!) to the group!
    let (_epoch, _commit_b64, _added, welcome_env) = engine_dev1
        .mls
        .add_members_to_group(
            &engine_dev1.store,
            &acct1.account_id,
            &pk_hex,
            &conv1.conversation_id,
            &[dev2_kp_b64],
        )
        .unwrap();

    // Device 2 joins via Welcome, then Device 1 encrypts an application message;
    // Device 2 (same Nostr pubkey, different MLS leaf index!) MUST receive it rather than dropping as own-echo!
    let conv2 = engine_dev2
        .mls
        .join_from_welcome(&engine_dev2.store, &acct2.account_id, &pk_hex, &welcome_env)
        .unwrap();
    assert_eq!(conv2.external_id, conv1.external_id);

    let app_payload = MarmotApplicationPayload {
        client_id: "cli-sibling-sync".into(),
        kind: "text".into(),
        text: "sync-across-sibling-devices".into(),
        created_at_ms: now_ms(),
        reply_to: None,
        target_id: None,
        expires_at_ms: None,
        attachment: None,
    };
    let (routing_id_hex, cipher_b64, _ep) = engine_dev1
        .mls
        .encrypt_group_application(
            &engine_dev1.store,
            &acct1.account_id,
            &pk_hex,
            &conv1.conversation_id,
            &app_payload,
        )
        .unwrap();

    let processed = engine_dev2
        .mls
        .process_incoming_group_frame(
            &engine_dev2.store,
            &acct2.account_id,
            &pk_hex,
            &routing_id_hex,
            &cipher_b64,
        )
        .unwrap();
    match processed {
        ProcessedMarmotOutcome::Application {
            sender_nostr_pubkey,
            payload,
            ..
        } => {
            assert_eq!(sender_nostr_pubkey, pk_hex);
            assert_eq!(payload.text, "sync-across-sibling-devices");
        }
        other => {
            panic!("sibling device leaf must receive message from same Nostr pubkey, got {other:?}")
        }
    }
}

#[test]
fn v6_store_outbox_backoff_disappearing_visibility_and_watermark_read() {
    let engine = RelayChatEngine::open(None).unwrap();
    let alice = engine
        .store
        .create_nostr_account(Some("Alice"), empty_endpoints())
        .unwrap();
    let aid = &alice.account_id;

    // 1. Outbox semantic JSON idempotency + conflict detection + 8-retry exhaustion
    let conv = engine
        .store
        .upsert_conversation(
            aid,
            "nostr",
            &"ab".repeat(32),
            "nip17",
            "direct",
            "private",
            "Bob",
        )
        .unwrap();
    let rec1 = engine
        .store
        .enqueue_or_load_outbox(
            aid,
            "nostr",
            &conv.conversation_id,
            "idem-1",
            r#"{"b":2,"a":1}"#,
            None,
        )
        .unwrap();
    let rec2 = engine
        .store
        .enqueue_or_load_outbox(
            aid,
            "nostr",
            &conv.conversation_id,
            "idem-1",
            r#"{"a": 1, "b": 2}"#,
            None,
        )
        .unwrap();
    assert_eq!(rec1.operation_id, rec2.operation_id);
    let conflict = engine
        .store
        .enqueue_or_load_outbox(
            aid,
            "nostr",
            &conv.conversation_id,
            "idem-1",
            r#"{"a": 999, "b": 2}"#,
            None,
        )
        .expect_err("conflicting payload on same idempotency_key must fail");
    assert!(matches!(conflict, EngineError::IdempotencyConflict));

    for attempt in 1..=8 {
        engine
            .store
            .record_outbox_attempt(
                aid,
                &rec1.operation_id,
                "uncertain",
                "uncertain",
                None,
                Some("relay_timeout"),
            )
            .unwrap();
        let due = engine.store.list_due_outbox(aid, "nostr").unwrap();
        assert!(
            due.iter().all(|r| r.operation_id != rec1.operation_id),
            "backed-off or exhausted outbox entry must not appear immediately in list_due_outbox (attempt {attempt})"
        );
    }
    let pending_after_8 = engine.store.list_pending_outbox(aid, "nostr").unwrap();
    assert!(
        pending_after_8
            .iter()
            .all(|r| r.operation_id != rec1.operation_id),
        "after 8 failed attempts outbox state must transition to terminal 'failed'"
    );

    // 2. Expired disappearing messages hidden BEFORE sweep, and watermark read leaves newer messages unread!
    let now = now_ms();
    let expired_msg = engine
        .store
        .insert_or_get_message(
            aid,
            "nostr",
            &conv.conversation_id,
            Some("evt-exp"),
            Some("cli-exp"),
            &"ab".repeat(32),
            "text",
            Some(&MessageBodyEnvelope {
                text: "top secret".into(),
                reply_to: None,
                reactions: Default::default(),
                edited: false,
            }),
            "available",
            None,
            now.saturating_sub(5_000),
            Some(now.saturating_sub(100)),
            "delivered",
        )
        .unwrap();
    assert!(
        engine
            .store
            .get_message(aid, &expired_msg.message_id)
            .is_err(),
        "already-expired message must not be returned by get_message"
    );
    assert!(
        engine
            .store
            .search_messages(aid, "top secret", 10)
            .unwrap()
            .is_empty(),
        "already-expired message must not leak via search_messages"
    );

    let m1 = engine
        .store
        .insert_or_get_message(
            aid,
            "nostr",
            &conv.conversation_id,
            Some("evt-m1"),
            Some("cli-m1"),
            &"ab".repeat(32),
            "text",
            Some(&MessageBodyEnvelope {
                text: "first unread".into(),
                reply_to: None,
                reactions: Default::default(),
                edited: false,
            }),
            "available",
            None,
            now + 10,
            None,
            "delivered",
        )
        .unwrap();
    let _m2 = engine
        .store
        .insert_or_get_message(
            aid,
            "nostr",
            &conv.conversation_id,
            Some("evt-m2"),
            Some("cli-m2"),
            &"ab".repeat(32),
            "text",
            Some(&MessageBodyEnvelope {
                text: "second unread".into(),
                reply_to: None,
                reactions: Default::default(),
                edited: false,
            }),
            "available",
            None,
            now + 20,
            None,
            "delivered",
        )
        .unwrap();

    // Before read: unread_count == 2 (expired_msg excluded!)
    let convs_before = engine.store.list_conversations(aid, false).unwrap();
    assert_eq!(convs_before[0].unread_count, 2);

    // Mark read up to m1.created_at_ms -> m2 MUST remain unread (unread_count == 1)!
    engine
        .store
        .mark_conversation_read_up_to(aid, &conv.conversation_id, m1.created_at_ms)
        .unwrap();
    let convs_after = engine.store.list_conversations(aid, false).unwrap();
    assert_eq!(convs_after[0].unread_count, 1);
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn v6_media_cache_integrity_wav_chunks_and_call_e2ee_replay_and_eviction_pcs() {
    let engine = RelayChatEngine::open(None).unwrap();
    let alice = engine
        .store
        .create_nostr_account(Some("Alice"), empty_endpoints())
        .unwrap();
    let aid = &alice.account_id;

    // 1. Multi-chunk RIFF/WAVE parser (`JUNK` chunk + `fmt ` + `data`)
    let mut wav = Vec::new();
    let pcm_samples = vec![1200i16; 8000]; // 1.0 second @ 8kHz mono 16-bit PCM = 16000 bytes
    let data_bytes: Vec<u8> = pcm_samples.iter().flat_map(|s| s.to_le_bytes()).collect();
    let riff_size = (4 + 8 + 12 + 8 + 16 + 8 + data_bytes.len()) as u32;
    wav.extend_from_slice(b"RIFF");
    wav.extend_from_slice(&riff_size.to_le_bytes());
    wav.extend_from_slice(b"WAVE");
    wav.extend_from_slice(b"JUNK");
    wav.extend_from_slice(&12u32.to_le_bytes());
    wav.extend_from_slice(&[0u8; 12]);
    wav.extend_from_slice(b"fmt ");
    wav.extend_from_slice(&16u32.to_le_bytes());
    wav.extend_from_slice(&1u16.to_le_bytes()); // PCM
    wav.extend_from_slice(&1u16.to_le_bytes()); // 1 channel
    wav.extend_from_slice(&8000u32.to_le_bytes()); // 8000 Hz
    wav.extend_from_slice(&16000u32.to_le_bytes()); // byte_rate = 16000
    wav.extend_from_slice(&2u16.to_le_bytes()); // block_align
    wav.extend_from_slice(&16u16.to_le_bytes()); // bits_per_sample
    wav.extend_from_slice(b"data");
    wav.extend_from_slice(&(data_bytes.len() as u32).to_le_bytes());
    wav.extend_from_slice(&data_bytes);

    let (dur_ms, bars) = extract_wav_metadata(&wav);
    assert_eq!(dur_ms, Some(1000));
    assert_eq!(bars.len(), 32);

    // 2. Tampered local cache file fails `ox` SHA-256 verification and is NOT returned!
    let conv = engine
        .store
        .upsert_conversation(
            aid,
            "nostr",
            &"cd".repeat(32),
            "nip17",
            "direct",
            "private",
            "Bob",
        )
        .unwrap();
    let msg = engine
        .store
        .insert_or_get_message(
            aid,
            "nostr",
            &conv.conversation_id,
            Some("evt-att"),
            Some("cli-att"),
            &"cd".repeat(32),
            "file",
            Some(&MessageBodyEnvelope {
                text: "doc".into(),
                reply_to: None,
                reactions: Default::default(),
                edited: false,
            }),
            "available",
            None,
            now_ms(),
            None,
            "delivered",
        )
        .unwrap();
    let cache_file = engine.store.data_dir().join("tampered_cache.bin");
    fs::write(&cache_file, b"CORRUPTED-DISK-BYTES").unwrap();
    let desc = AttachmentDescriptor {
        url: format!("https://127.0.0.1:9/{}", "11".repeat(32)),
        mime_type: "application/octet-stream".into(),
        file_name: "doc.bin".into(),
        algorithm: "aes-gcm".into(),
        key_hex: "22".repeat(32),
        nonce_hex: "33".repeat(12),
        ciphertext_sha256: "11".repeat(32),
        plaintext_sha256: sha256_hex(b"GENUINE-PLAINTEXT"),
        bytes: 17,
        duration_ms: None,
        waveform: Vec::new(),
        thumbnail_b64: None,
    };
    let att = engine
        .store
        .insert_attachment(
            aid,
            &msg.message_id,
            &desc,
            Some(&cache_file.to_string_lossy()),
            "available",
        )
        .unwrap();
    assert!(
        engine
            .download_attachment(aid, &att.attachment_id)
            .await
            .is_err(),
        "tampered local cache file with mismatched plaintext_sha256 must not be returned"
    );
    assert!(
        !cache_file.exists(),
        "corrupted cache file must be unlinked"
    );

    // 3. Call E2EE: anti-replay window + duplicate invite idempotency + post-eviction PCS!
    let missing_secret_invite = CallSignalPayload {
        mesh_adpcm: false,
        relaychat_call_signal: 1,
        call_id: "call-bad".into(),
        conversation_id: conv.conversation_id.clone(),
        action: "invite".into(),
        video: false,
        sfu_url: None,
        invitation_capability: None,
        media_secret_b64: None,
        revision: 1,
        key_epoch: 1,
        sender_pubkey: "cd".repeat(32),
    };
    assert!(
        engine
            .calls
            .ingest_call_signal_for_account(Some(aid), &missing_secret_invite, None)
            .is_err(),
        "invite without 32-byte media_secret_b64 must fail"
    );

    let secret_b64 = BASE64_STD.encode([0x5au8; 32]);
    let valid_invite = CallSignalPayload {
        mesh_adpcm: false,
        relaychat_call_signal: 1,
        call_id: "call-live-1".into(),
        conversation_id: conv.conversation_id.clone(),
        action: "invite".into(),
        video: false,
        sfu_url: None,
        invitation_capability: Some("cap-test-1".into()),
        media_secret_b64: Some(secret_b64),
        revision: 1,
        key_epoch: 1,
        sender_pubkey: "cd".repeat(32),
    };
    let st1 = engine
        .calls
        .ingest_call_signal_for_account(Some(aid), &valid_invite, None)
        .unwrap();
    assert_eq!(st1.state, "ringing");

    let accepted = engine
        .calls
        .join_call(
            &engine.store,
            aid,
            "call-live-1",
            &conv.conversation_id,
            None,
        )
        .await
        .unwrap();
    assert_eq!(accepted.state, "connected");

    // Duplicate invite must NOT reset "connected" back to "ringing"!
    let dup_after_connect = engine
        .calls
        .ingest_call_signal_for_account(Some(aid), &valid_invite, None)
        .unwrap();
    assert_eq!(dup_after_connect.state, "connected");

    // Encrypt two frames at epoch 1; out-of-order decrypt succeeds once, replay fails!
    let f1 = engine
        .calls
        .encrypt_media_frame("call-live-1", b"opus-1")
        .unwrap();
    let f2 = engine
        .calls
        .encrypt_media_frame("call-live-1", b"opus-2")
        .unwrap();
    assert_eq!(
        engine
            .calls
            .decrypt_media_frame("call-live-1", &f2)
            .unwrap(),
        b"opus-2"
    );
    assert_eq!(
        engine
            .calls
            .decrypt_media_frame("call-live-1", &f1)
            .unwrap(),
        b"opus-1"
    );
    assert!(
        engine
            .calls
            .decrypt_media_frame("call-live-1", &f2)
            .is_err(),
        "replayed call media frame must be rejected"
    );

    // Normal rotation preserves 1-epoch grace transition for in-flight frame f3
    let f3_inflight = engine
        .calls
        .encrypt_media_frame("call-live-1", b"opus-3-inflight")
        .unwrap();
    let _rot_view = engine.calls.rotate_media_keys("call-live-1").unwrap();
    assert_eq!(
        engine
            .calls
            .decrypt_media_frame("call-live-1", &f3_inflight)
            .unwrap(),
        b"opus-3-inflight"
    );

    // Evicting a participant purges `prev_media_secret` immediately so previous-epoch frames fail!
    let f4_pre_evict = engine
        .calls
        .encrypt_media_frame("call-live-1", b"opus-4-before-eviction")
        .unwrap();
    let peer_evict = "ef".repeat(32);
    let _ = engine
        .calls
        .update_call_membership(
            &engine.store,
            aid,
            "call-live-1",
            std::slice::from_ref(&peer_evict),
            &[],
        )
        .await
        .unwrap();
    let _ = engine
        .calls
        .update_call_membership(&engine.store, aid, "call-live-1", &[], &[peer_evict])
        .await
        .unwrap();
    assert!(
        engine
            .calls
            .decrypt_media_frame("call-live-1", &f4_pre_evict)
            .is_err(),
        "post-eviction call state must purge previous epoch secret immediately"
    );
}

#[test]
fn v6_mesh_preauth_dos_bitchat_mitm_qr_expiry_and_courier_quota() {
    let engine_a = RelayChatEngine::open(None).unwrap();
    let engine_b = RelayChatEngine::open(None).unwrap();
    let alice = engine_a
        .store
        .create_nostr_account(Some("MeshAlice"), empty_endpoints())
        .unwrap();
    let bob = engine_b
        .store
        .create_nostr_account(Some("MeshBob"), empty_endpoints())
        .unwrap();
    let aid = &alice.account_id;
    let bid = &bob.account_id;

    // 1. Legitimate Alice announces to Bob
    let (alice_ann_pkt, _) = engine_a
        .mesh
        .build_announce_beacon(&engine_a.store, aid)
        .unwrap();
    match engine_b
        .mesh
        .ingest_packet(&engine_b.store, bid, &alice_ann_pkt)
        .unwrap()
    {
        MeshIngestOutcome::PeerDiscovered {
            identity_changed, ..
        } => {
            assert!(!identity_changed);
        }
        other => panic!("expected PeerDiscovered, got {other:?}"),
    }

    // 2. Attacker attempts TOFU quarantine DoS by sending unsigned / bad-sig `announce` claiming Alice's
    // `sender_noise_pub_b64` + a forged `sender_sign_pub_b64`!
    let alice_peers_on_bob = engine_b.store.list_peers(bid, Some("relaymesh")).unwrap();
    let alice_fp = alice_peers_on_bob[0].fingerprint.clone().unwrap();
    let alice_noise_b64 = alice_peers_on_bob[0]
        .external_id
        .strip_prefix("mesh:")
        .unwrap()
        .split(':')
        .next()
        .unwrap()
        .to_owned();
    let fake_sign_pub_b64 = BASE64_STD.encode(
        ed25519_dalek::SigningKey::from_bytes(&[0x77u8; 32])
            .verifying_key()
            .as_bytes(),
    );
    let forged_env = MeshWireEnvelope {
        magic: "RCM1".into(),
        version: 1,
        plane: "relaymesh".into(),
        kind: "announce".into(),
        envelope_id: "target-env-id-1".into(),
        sender_fingerprint: alice_fp.clone(),
        sender_noise_pub_b64: alice_noise_b64,
        sender_sign_pub_b64: fake_sign_pub_b64,
        sender_name: Some("Attacker".into()),
        target_fingerprint: None,
        channel: "discovery".into(),
        hop_ttl: 1,
        created_at_ms: now_ms(),
        payload_b64: String::new(),
        signature_b64: None,
    };
    let mut forged_cbor = Vec::new();
    ciborium::into_writer(&forged_env, &mut forged_cbor).unwrap();
    assert!(
        engine_b
            .mesh
            .ingest_packet(&engine_b.store, bid, &forged_cbor)
            .is_err(),
        "unsigned announce must be rejected"
    );
    assert!(
        !engine_b
            .store
            .is_peer_identity_changed(bid, "relaymesh", &alice_fp),
        "unauthenticated forged announce must NOT trigger TOFU identity_changed quarantine!"
    );
    assert!(
        !engine_b
            .store
            .has_mesh_seen(bid, "relaymesh", &alice_fp, "target-env-id-1"),
        "failed pre-auth packet must NOT poison mesh_seen!"
    );

    // 3. BitChat v1: flipping 1 bit in signature MUST fail without poisoning `mesh_seen` so real packet succeeds!
    let bc_noise_sk = [0x31u8; 32];
    let bc_sign_sk = [0x32u8; 32];
    let bc_noise_pub =
        *x25519_dalek::PublicKey::from(&x25519_dalek::StaticSecret::from(bc_noise_sk)).as_bytes();
    let bc_ann =
        build_signed_bitchat_announcement("BitAlice", &bc_noise_pub, &bc_sign_sk, now_ms(), 3)
            .unwrap();
    engine_b
        .mesh
        .ingest_packet(&engine_b.store, bid, &bc_ann.encode(false).unwrap())
        .unwrap();

    let mut bc_msg = BitchatWirePacket {
        version: BITCHAT_WIRE_VERSION_V1,
        msg_type: BITCHAT_TYPE_PUBLIC_MESSAGE,
        ttl: 3,
        timestamp_ms: now_ms(),
        sender_id: bitchat_peer_id_from_noise_pub(&bc_noise_pub),
        recipient_id: None,
        payload: b"Authentic BitChat broadcast".to_vec(),
        signature: None,
        is_compressed: false,
    };
    bc_msg.sign(&bc_sign_sk).unwrap();
    let mut corrupted_bc = bc_msg.clone();
    corrupted_bc.signature.as_mut().unwrap()[0] ^= 0xff;
    assert!(
        engine_b
            .mesh
            .ingest_packet(&engine_b.store, bid, &corrupted_bc.encode(false).unwrap())
            .is_err(),
        "corrupted BitChat signature must fail"
    );
    // Now deliver the authentic packet with the exact same `to_binary_for_signing()` `env_id` -> MUST succeed!
    match engine_b
        .mesh
        .ingest_packet(&engine_b.store, bid, &bc_msg.encode(false).unwrap())
        .unwrap()
    {
        MeshIngestOutcome::MessageReceived { message, .. } => {
            assert_eq!(
                message.decrypted_body.as_deref(),
                Some("Authentic BitChat broadcast")
            );
        }
        other => {
            panic!("authentic BitChat packet after bad-sig DoS attempt must succeed, got {other:?}")
        }
    }

    // 4. BitChat v1 Noise XX MITM spoofing `sender_id` with attacker's static key MUST be rejected!
    let bc_peer_fp = sha256_hex(&bc_noise_pub);
    let (_pending_msg, bob_init_pkts) = engine_b
        .mesh
        .send_bitchat_private_message(&engine_b.store, bid, &bc_peer_fp, "cli-bc-dm", "hi")
        .unwrap();
    let hs1_pkt = BitchatWirePacket::decode(bob_init_pkts.last().unwrap()).unwrap();
    assert_eq!(hs1_pkt.msg_type, BITCHAT_TYPE_NOISE_HANDSHAKE);

    // Attacker intercepts `hs1_pkt` and responds with `msg2` signed by ATTACKER'S static X25519 key `[0x99; 32]`,
    // while spoofing `sender_id = bitchat_peer_id_from_noise_pub(&bc_noise_pub)`!
    let attacker_sk = [0x99u8; 32];
    let mut mitm_resp = snow::Builder::new("Noise_XX_25519_ChaChaPoly_SHA256".parse().unwrap())
        .local_private_key(&attacker_sk)
        .unwrap()
        .build_responder()
        .unwrap();
    let mut tmp = [0u8; 128];
    mitm_resp.read_message(&hs1_pkt.payload, &mut tmp).unwrap();
    let mut mitm_msg2 = vec![0u8; 256];
    let n = mitm_resp.write_message(&[], &mut mitm_msg2).unwrap();
    mitm_msg2.truncate(n);
    let spoofed_hs2 = BitchatWirePacket {
        version: BITCHAT_WIRE_VERSION_V1,
        msg_type: BITCHAT_TYPE_NOISE_HANDSHAKE,
        ttl: 3,
        timestamp_ms: now_ms(),
        sender_id: bitchat_peer_id_from_noise_pub(&bc_noise_pub),
        recipient_id: hs1_pkt.sender_id.into(),
        payload: mitm_msg2,
        signature: None,
        is_compressed: false,
    };
    assert!(
        engine_b
            .mesh
            .ingest_packet(&engine_b.store, bid, &spoofed_hs2.encode(true).unwrap())
            .is_err(),
        "BitChat Noise XX MITM with mismatched remote static key MUST be rejected!"
    );

    // 5. QR proof freshness & self-QR checks + bounded courier quota (`<= 256` items)
    let self_qr = engine_a
        .mesh
        .generate_qr_proof(&engine_a.store, aid, true)
        .unwrap();
    assert!(
        engine_a
            .mesh
            .verify_qr_proof(&engine_a.store, aid, &self_qr, true)
            .is_err(),
        "verifying own QR proof as remote peer must fail"
    );

    let mut stale_proof: QrIdentityProof = serde_json::from_str(&self_qr).unwrap();
    stale_proof.issued_at_ms = now_ms().saturating_sub(90_000_000); // > 24h old
    let stale_json = serde_json::to_string(&stale_proof).unwrap();
    assert!(
        engine_b
            .mesh
            .verify_qr_proof(&engine_b.store, bid, &stale_json, true)
            .is_err(),
        "expired >24h QR proof must be rejected"
    );

    for i in 0..300 {
        engine_b
            .store
            .store_mesh_courier(
                bid,
                "relaymesh",
                &format!("env-quota-{i}"),
                &[0x11u8; 8],
                &[0x42u8; 64],
                2,
                600_000,
            )
            .unwrap();
    }
    let mut drained_total = 0usize;
    loop {
        let batch = engine_b
            .store
            .take_courier_payloads(bid, "relaymesh")
            .unwrap();
        if batch.is_empty() {
            break;
        }
        drained_total += batch.len();
        if drained_total > 600 {
            break;
        }
    }
    // 256 items * 2 copies each = 512 maximum takes (whereas 300 * 2 = 600 without quota!)
    assert!(
        drained_total <= 512,
        "courier quota must cap stored envelopes at <= 256 items (got {drained_total} total copy takes)"
    );
    let _ = json!(true);
}

#[test]
fn v6_ffi_large_payload_command_header_and_cross_account_call_isolation() {
    use relaychat_nostr::ffi::request_json;

    // 1. >64 KiB control request whose body contains the substring "accounts_restore" MUST still be rejected
    // as `payload_too_large` because `command` is NOT one of the large-payload commands!
    let spoofed_body = format!(
        r#"{{"command":"nip05_resolve","identifier":"accounts_restore_{}@example.com"}}"#,
        "a".repeat(70_000)
    );
    let spoofed_res: serde_json::Value =
        serde_json::from_str(&request_json(spoofed_body.as_bytes())).unwrap();
    assert_eq!(spoofed_res["ok"], false);
    assert_eq!(spoofed_res["error"], "payload_too_large");

    // 2. Open an FFI engine, create Account A & Account B, start a call on Account A, and verify
    // Account B CANNOT mute/rotate/encrypt/decrypt Account A's call, and locked accounts reject GATT ingest!
    let open_res: serde_json::Value =
        serde_json::from_str(&request_json(br#"{"command":"engine_open"}"#)).unwrap();
    assert_eq!(open_res["ok"], true);
    let handle = open_res["result"]["engine_handle"].as_u64().unwrap();

    let acct_a: serde_json::Value = serde_json::from_str(&request_json(
        json!({"command": "accounts_create_local", "engine_handle": handle, "display_name": "AcctA"})
            .to_string()
            .as_bytes(),
    ))
    .unwrap();
    let aid = acct_a["result"]["account_id"].as_str().unwrap().to_owned();
    let agen = acct_a["result"]["session_generation"].as_u64().unwrap();

    let conv_a: serde_json::Value = serde_json::from_str(&request_json(
        json!({
            "command": "conversations_create",
            "engine_handle": handle,
            "account_id": aid,
            "session_generation": agen,
            "plane": "relaymesh",
            "crypto_suite": "noise",
            "kind": "direct",
            "title": "MeshPeer",
            "invitees": ["ab".repeat(32)]
        })
        .to_string()
        .as_bytes(),
    ))
    .unwrap();
    let cid = conv_a["result"]["conversation_id"]
        .as_str()
        .unwrap()
        .to_owned();

    let call_a: serde_json::Value = serde_json::from_str(&request_json(
        json!({
            "command": "calls_start",
            "engine_handle": handle,
            "account_id": aid,
            "session_generation": agen,
            "conversation_id": cid,
            "video": false
        })
        .to_string()
        .as_bytes(),
    ))
    .unwrap();
    assert_eq!(call_a["ok"], true);
    let call_id = call_a["result"]["call_id"].as_str().unwrap().to_owned();

    let acct_b: serde_json::Value = serde_json::from_str(&request_json(
        json!({"command": "accounts_create_local", "engine_handle": handle, "display_name": "AcctB"})
            .to_string()
            .as_bytes(),
    ))
    .unwrap();
    let bid = acct_b["result"]["account_id"].as_str().unwrap().to_owned();
    let bgen = acct_b["result"]["session_generation"].as_u64().unwrap();

    // Account B tries to rotate Account A's call media keys -> MUST be rejected!
    let cross_rot: serde_json::Value = serde_json::from_str(&request_json(
        json!({
            "command": "calls_rotate_keys",
            "engine_handle": handle,
            "account_id": bid,
            "session_generation": bgen,
            "call_id": call_id
        })
        .to_string()
        .as_bytes(),
    ))
    .unwrap();
    assert_eq!(cross_rot["ok"], false);
    assert_eq!(cross_rot["error"], "invalid_request");

    // Lock Account B with PIN and verify `mesh_ingest_gatt_frame` returns `account_locked`!
    let _ = request_json(
        json!({
            "command": "accounts_set_pin",
            "engine_handle": handle,
            "account_id": bid,
            "session_generation": bgen,
            "pin": "1357"
        })
        .to_string()
        .as_bytes(),
    );
    let _ = request_json(
        json!({"command": "accounts_lock", "engine_handle": handle, "account_id": bid})
            .to_string()
            .as_bytes(),
    );
    let locked_gatt: serde_json::Value = serde_json::from_str(&request_json(
        json!({
            "command": "mesh_ingest_gatt_frame",
            "engine_handle": handle,
            "account_id": bid,
            "source_tag": 1,
            "frame_b64": BASE64_STD.encode(b"locked-frame")
        })
        .to_string()
        .as_bytes(),
    ))
    .unwrap();
    assert_eq!(locked_gatt["ok"], false);
    assert_eq!(locked_gatt["error"], "account_locked");

    let _ = request_json(
        json!({"command": "engine_close", "engine_handle": handle})
            .to_string()
            .as_bytes(),
    );
}
