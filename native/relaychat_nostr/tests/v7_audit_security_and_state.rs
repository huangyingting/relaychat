use std::fs;

use base64::Engine;
use base64::engine::general_purpose::STANDARD as BASE64_STD;
use relaychat_nostr::calls::CallSignalPayload;
use relaychat_nostr::crypto::sha256_hex;
use relaychat_nostr::engine::RelayChatEngine;
use relaychat_nostr::media::sanitize_display_filename;
use relaychat_nostr::mesh::{MeshIngestOutcome, MeshWireEnvelope};
use relaychat_nostr::mls::{MarmotApplicationPayload, ProcessedMarmotOutcome};
use relaychat_nostr::nostr_ext::is_safe_discovered_relay_url;
use relaychat_nostr::session::EngineError;
use relaychat_nostr::store::{
    AttachmentDescriptor, ClientStore, EndpointConfig, MessageBodyEnvelope, now_ms,
};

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
async fn v7_pass01_discovered_relay_ssrf_mls_multi_leaf_eviction_and_lock_scrub() {
    // 1. Peer-discovered `kind 10050` relay URLs must strictly enforce wss:// and block private/loopback/credentials
    for bad_relay in [
        "ws://relay.damus.io",
        "wss://127.0.0.1:7777",
        "wss://localhost:8080",
        "wss://169.254.169.254/nostr",
        "wss://10.0.0.5/ws",
        "wss://user:secret@relay.example.com",
        "https://relay.example.com",
    ] {
        assert!(
            !is_safe_discovered_relay_url(bad_relay, false).await,
            "unsafe discovered relay URL must be rejected: {bad_relay}"
        );
    }
    assert!(
        is_safe_discovered_relay_url("ws://127.0.0.1:19440", true).await,
        "test loopback override must permit local test relay when allow_loopback = true"
    );

    // 2. OpenMLS multi-device atomic eviction & self-eviction state cleanup:
    // Alice creates group and invites Bob's TWO paired devices (`bob_dev1` + `bob_dev2` sharing `bob_pk`).
    let engine_alice = RelayChatEngine::open(None).unwrap();
    let engine_bob1 = RelayChatEngine::open(None).unwrap();
    let engine_bob2 = RelayChatEngine::open(None).unwrap();

    let alice = engine_alice
        .store
        .create_nostr_account(Some("Alice"), empty_endpoints())
        .unwrap();
    let alice_pk = alice.nostr_public_key.clone().unwrap();

    let bob1 = engine_bob1
        .store
        .create_nostr_account(Some("Bob-Phone"), empty_endpoints())
        .unwrap();
    let bob_pk = bob1.nostr_public_key.clone().unwrap();
    let bob_nsec = engine_bob1
        .store
        .load_account_secrets(&bob1.account_id)
        .unwrap()
        .nostr_keys()
        .unwrap()
        .unwrap()
        .secret_key()
        .to_secret_hex();
    let bob2 = engine_bob2
        .store
        .import_nostr_account(&bob_nsec, None, Some("Bob-Desktop"), empty_endpoints())
        .unwrap();

    let (_, bob1_kp) = engine_bob1
        .mls
        .generate_key_package_b64(&engine_bob1.store, &bob1.account_id, &bob_pk)
        .unwrap();
    let (_, bob2_kp) = engine_bob2
        .mls
        .generate_key_package_b64(&engine_bob2.store, &bob2.account_id, &bob_pk)
        .unwrap();

    let (alice_conv, _, _, welcome_opt) = engine_alice
        .mls
        .create_group(
            &engine_alice.store,
            &alice.account_id,
            &alice_pk,
            "ZeroTrust Ops",
            &[bob1_kp, bob2_kp],
        )
        .unwrap();
    let (_invitee_pks, welcome) = welcome_opt.expect("Welcome for Bob's two leaves");

    let bob1_conv = engine_bob1
        .mls
        .join_from_welcome(&engine_bob1.store, &bob1.account_id, &bob_pk, &welcome)
        .unwrap();
    let bob2_conv = engine_bob2
        .mls
        .join_from_welcome(&engine_bob2.store, &bob2.account_id, &bob_pk, &welcome)
        .unwrap();
    assert_eq!(bob1_conv.external_id, alice_conv.external_id);
    assert_eq!(bob2_conv.external_id, alice_conv.external_id);

    // Alice removes `bob_pk` once -> BOTH of Bob's leaves must be evicted atomically!
    let (_new_epoch, commit_b64) = engine_alice
        .mls
        .remove_member_from_group(
            &engine_alice.store,
            &alice.account_id,
            &alice_pk,
            &alice_conv.conversation_id,
            &bob_pk,
        )
        .unwrap();

    // When Bob1 processes the eviction commit, local MLS state is cleaned up
    let _ = engine_bob1.mls.process_incoming_group_frame(
        &engine_bob1.store,
        &bob1.account_id,
        &bob_pk,
        &alice_conv.external_id,
        &commit_b64,
    );
    let _ = engine_bob2.mls.process_incoming_group_frame(
        &engine_bob2.store,
        &bob2.account_id,
        &bob_pk,
        &alice_conv.external_id,
        &commit_b64,
    );

    // Post-eviction PCS: Alice encrypts a new message in the post-removal epoch; NEITHER of Bob's devices can decrypt!
    let post_evict_msg = MarmotApplicationPayload {
        client_id: "cli-post-evict".into(),
        kind: "text".into(),
        text: "eyes-only-after-bob-evicted".into(),
        created_at_ms: now_ms(),
        reply_to: None,
        target_id: None,
        expires_at_ms: None,
        attachment: None,
    };
    let (routing_id, cipher_post_b64, _) = engine_alice
        .mls
        .encrypt_group_application(
            &engine_alice.store,
            &alice.account_id,
            &alice_pk,
            &alice_conv.conversation_id,
            &post_evict_msg,
        )
        .unwrap();

    for (label, eng, bid) in [
        ("bob1", &engine_bob1, &bob1.account_id),
        ("bob2", &engine_bob2, &bob2.account_id),
    ] {
        let res = eng.mls.process_incoming_group_frame(
            &eng.store,
            bid,
            &bob_pk,
            &routing_id,
            &cipher_post_b64,
        );
        assert!(
            !matches!(res, Ok(ProcessedMarmotOutcome::Application { .. })),
            "{label} must NOT decrypt post-eviction MLS ciphertext!"
        );
    }

    // 3. Locking account scrubs EventBus buffered events for that account, blocks store reads,
    //    and enforces PIN brute-force unlock rate-limiting after 5 failed attempts!
    engine_alice
        .store
        .set_account_pin(&alice.account_id, "7531")
        .unwrap();
    engine_alice.emit_bridge_event(
        &alice.account_id,
        alice.session_generation,
        "timelineChanged",
        serde_json::json!({"secret_preview": "must-be-scrubbed"}),
    );
    engine_alice.lock_account(&alice.account_id).await.unwrap();
    let drained = engine_alice
        .wait_events(Some(&alice.account_id), 0, 0)
        .await;
    assert!(
        drained.iter().all(|e| e.event_type != "timelineChanged"),
        "locking account must scrub prior timelineChanged events from EventBus ring!"
    );
    assert!(matches!(
        engine_alice
            .store
            .list_conversations(&alice.account_id, false),
        Err(EngineError::AccountLocked)
    ));
    for _ in 0..5 {
        let _ = engine_alice.unlock_account(&alice.account_id, "0000").await;
    }
    assert!(
        matches!(
            engine_alice.unlock_account(&alice.account_id, "7531").await,
            Err(EngineError::ResourceLimit)
        ),
        "after 5 failed PIN attempts, unlock_account must enforce exponential cooldown!"
    );
}

#[test]
fn v7_pass02_crash_recovery_forged_receipt_guard_full_backup_and_locked_sweep() {
    let db_dir = std::env::temp_dir().join(format!("relaychat-v7-vault-{}", uuid::Uuid::new_v4()));
    fs::create_dir_all(&db_dir).unwrap();

    let (account_id, conv_id, msg_id, exp_cache_path, backup_bundle);
    {
        let store = ClientStore::open_in_dir(&db_dir).unwrap();
        let acct = store
            .create_nostr_account(Some("VaultOwner"), empty_endpoints())
            .unwrap();
        account_id = acct.account_id.clone();
        let my_pk = acct.nostr_public_key.unwrap();

        // Upsert peer + pinned/muted conversation + custom setting to verify full backup parity
        store
            .upsert_peer(
                &account_id,
                "nostr",
                &"cd".repeat(32),
                None,
                Some("TrustedAlly"),
                Some("verified"),
            )
            .unwrap();
        let conv = store
            .upsert_conversation(
                &account_id,
                "nostr",
                &"cd".repeat(32),
                "nip17",
                "direct",
                "private",
                "TrustedAlly Chat",
            )
            .unwrap();
        conv_id = conv.conversation_id.clone();
        store
            .set_conversation_pinned(&account_id, &conv_id, true)
            .unwrap();
        store
            .set_conversation_muted(&account_id, &conv_id, true)
            .unwrap();
        store
            .put_setting(&account_id, "profile.nip05", "alice@relaychat.org")
            .unwrap();
        store
            .put_setting(&account_id, "mesh.courier_enabled", "true")
            .unwrap();

        let (bundle, nc) = store
            .export_backup(&account_id, "vault-v7-strong-pass")
            .unwrap();
        assert!(nc.unwrap().starts_with("ncryptsec1"));
        backup_bundle = bundle;

        // Insert an outgoing message in transient `'sending'` state + outbox in `'sending'` state
        // to simulate a crash mid-publish!
        let msg = store
            .insert_or_get_message(
                &account_id,
                "nostr",
                &conv_id,
                Some("evt-crash-1"),
                Some("cli-crash-1"),
                &my_pk,
                "text",
                Some(&MessageBodyEnvelope {
                    text: "in-flight before crash".into(),
                    reply_to: None,
                    reactions: Default::default(),
                    edited: false,
                }),
                "available",
                None,
                now_ms(),
                None,
                "sending",
            )
            .unwrap();
        msg_id = msg.message_id.clone();
        let ob = store
            .enqueue_or_load_outbox(
                &account_id,
                "nostr",
                &conv_id,
                "idem-crash-1",
                r#"{"text":"in-flight"}"#,
                None,
            )
            .unwrap();
        store
            .record_outbox_attempt(
                &account_id,
                &ob.operation_id,
                "sending",
                "sending",
                None,
                None,
            )
            .unwrap();

        // Self-forged read receipt (`peer_external_id == my_pk`) MUST be rejected!
        let self_forged = store
            .record_receipt(&account_id, "nostr", &msg_id, &my_pk, "read", "nip59_seal")
            .unwrap();
        assert!(
            self_forged.is_none(),
            "sender must NOT be able to forge a read receipt on their own outgoing message"
        );

        // Create an expiring message with a local decrypted cache file, then PIN-lock the vault!
        exp_cache_path = db_dir.join("expiring_voice_cache.wav");
        fs::write(&exp_cache_path, b"DECRYPTED-VOICE-BYTES").unwrap();
        let exp_msg = store
            .insert_or_get_message(
                &account_id,
                "nostr",
                &conv_id,
                Some("evt-exp-file"),
                Some("cli-exp-file"),
                &"cd".repeat(32),
                "audio",
                Some(&MessageBodyEnvelope {
                    text: "voice".into(),
                    reply_to: None,
                    reactions: Default::default(),
                    edited: false,
                }),
                "available",
                None,
                now_ms(),
                Some(now_ms() + 15),
                "delivered",
            )
            .unwrap();
        let desc = AttachmentDescriptor {
            url: format!("https://example.com/{}", "aa".repeat(32)),
            mime_type: "audio/wav".into(),
            file_name: "voice.wav".into(),
            algorithm: "aes-gcm".into(),
            key_hex: "11".repeat(32),
            nonce_hex: "22".repeat(12),
            ciphertext_sha256: "aa".repeat(32),
            plaintext_sha256: sha256_hex(b"DECRYPTED-VOICE-BYTES"),
            bytes: 21,
            duration_ms: Some(1200),
            waveform: vec![40; 32],
            thumbnail_b64: None,
        };
        store
            .insert_attachment(
                &account_id,
                &exp_msg.message_id,
                &desc,
                Some(&exp_cache_path.to_string_lossy()),
                "available",
            )
            .unwrap();

        store.set_account_pin(&account_id, "2468").unwrap();
        store.lock_account(&account_id).unwrap();
        std::thread::sleep(std::time::Duration::from_millis(30));

        // Even while the vault is locked, `sweep_expired` MUST purge expired rows AND unlink plaintext cache files!
        let swept = store.sweep_expired(&account_id).unwrap();
        assert!(swept >= 1);
        assert!(
            !exp_cache_path.exists(),
            "sweep_expired must unlink decrypted cache files on disk even when account is locked!"
        );
    }

    // Reopen store after simulated crash: orphaned `'sending'` message & outbox must recover to `'uncertain'`!
    let reopened = ClientStore::open_in_dir(&db_dir).unwrap();
    reopened.unlock_account(&account_id, Some("2468")).unwrap();
    let recovered_msg = reopened.get_message(&account_id, &msg_id).unwrap();
    assert_eq!(
        recovered_msg.delivery_state, "uncertain",
        "crash-recovery on open must transition orphaned 'sending' messages to 'uncertain'"
    );
    let pending_ob = reopened.list_pending_outbox(&account_id, "nostr").unwrap();
    assert_eq!(pending_ob.len(), 1);
    assert_eq!(pending_ob[0].state, "uncertain");

    // Restore portable backup into a fresh vault and verify peers, pinned/muted conversation, and settings survive!
    let fresh_store = ClientStore::open_in_memory(db_dir.join("fresh_cache")).unwrap();
    let restored = fresh_store
        .restore_backup("vault-v7-strong-pass", &backup_bundle)
        .unwrap();
    let peers = fresh_store.list_peers(&restored.account_id, None).unwrap();
    assert!(
        peers
            .iter()
            .any(|p| p.name.as_deref() == Some("TrustedAlly") && p.trust == "verified"),
        "portable backup must preserve verified peers"
    );
    let convs = fresh_store
        .list_conversations(&restored.account_id, true)
        .unwrap();
    let rest_conv = convs
        .iter()
        .find(|c| c.title == "TrustedAlly Chat")
        .expect("restored conversation");
    assert!(rest_conv.pinned && rest_conv.muted);
    assert_eq!(restored.nip05.as_deref(), Some("alice@relaychat.org"));
    let courier_pref = fresh_store
        .get_setting(&restored.account_id, "mesh.courier_enabled")
        .unwrap();
    assert_eq!(courier_pref.as_deref(), Some("true"));
    let _ = fs::remove_dir_all(&db_dir);
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn v7_pass03_04_filename_bidi_sanitization_and_call_tombstone_single_active_and_legacy_reject()
 {
    // 1. Filename sanitization strips path traversal, control bytes, and BiDi RLO spoofing (`\u{202E}`)
    let spoofed = "../../evil/\u{202E}fdp.exe\r\n";
    let clean = sanitize_display_filename(spoofed);
    assert!(!clean.contains(".."));
    assert!(!clean.contains('/'));
    assert!(!clean.contains('\u{202E}'));
    assert!(!clean.contains('\r'));
    assert!(!clean.contains('\n'));
    assert_eq!(clean, "fdp.exe");

    // 2. Call coordinator: single-active-call guard, legacy un-sequenced media frame rejection,
    //    ended_calls tombstone anti-reinvite, and multi-device dismiss_answered_elsewhere!
    let engine = RelayChatEngine::open(None).unwrap();
    let alice = engine
        .store
        .create_nostr_account(Some("CallAlice"), empty_endpoints())
        .unwrap();
    let aid = &alice.account_id;
    let conv1 = engine
        .store
        .upsert_conversation(
            aid,
            "nostr",
            &"11".repeat(32),
            "nip17",
            "direct",
            "private",
            "Peer1",
        )
        .unwrap();
    let conv2 = engine
        .store
        .upsert_conversation(
            aid,
            "nostr",
            &"22".repeat(32),
            "nip17",
            "direct",
            "private",
            "Peer2",
        )
        .unwrap();

    let c1 = engine
        .calls
        .start_call(&engine.store, aid, &conv1.conversation_id, false)
        .await
        .unwrap();

    // Starting a second active call while `c1` is connected must be rejected!
    assert!(
        engine
            .calls
            .start_call(&engine.store, aid, &conv2.conversation_id, false)
            .await
            .is_err(),
        "single-active-call guard must block starting a second concurrent call"
    );

    // Legacy un-sequenced frame (first byte != 0xF2) must be strictly rejected!
    let legacy_forged_b64 = BASE64_STD.encode([0x01u8; 40]);
    assert!(
        engine
            .calls
            .decrypt_media_frame(&c1.call_id, &legacy_forged_b64)
            .is_err(),
        "legacy un-sequenced media frame without 0xF2 anti-replay header must fail"
    );

    // Ending `c1` records it in `ended_calls` tombstone ring; delayed/replayed invite for `c1.call_id` must stay ended!
    engine
        .calls
        .end_or_leave_call(&engine.store, aid, &c1.call_id, true)
        .await
        .unwrap();
    let replayed_invite = CallSignalPayload {
        mesh_adpcm: false,
        relaychat_call_signal: 1,
        call_id: c1.call_id.clone(),
        conversation_id: conv1.conversation_id.clone(),
        action: "invite".into(),
        video: false,
        sfu_url: None,
        invitation_capability: None,
        media_secret_b64: Some(BASE64_STD.encode([0x33u8; 32])),
        revision: 1,
        key_epoch: 1,
        sender_pubkey: "11".repeat(32),
    };
    let tombstone_view = engine
        .calls
        .ingest_call_signal_for_account(Some(aid), &replayed_invite, None)
        .unwrap();
    assert_eq!(
        tombstone_view.state, "ended",
        "ended_calls tombstone ring must return 'ended' without resurrecting a ringing call"
    );
    assert!(
        engine.calls.list_active_calls_for_account(aid).is_empty(),
        "replayed invite for an ended call must not be inserted into active calls"
    );

    // Ringing call answered on sibling device (`dismiss_answered_elsewhere`) clears local ringing session
    let mut fresh_invite = replayed_invite.clone();
    fresh_invite.call_id = "call-v7-ringing-2".into();
    let ringing = engine
        .calls
        .ingest_call_signal_for_account(Some(aid), &fresh_invite, None)
        .unwrap();
    assert_eq!(ringing.state, "ringing");
    assert!(
        engine
            .calls
            .dismiss_answered_elsewhere(aid, "call-v7-ringing-2", &conv1.conversation_id)
            .is_some()
    );
    assert!(
        engine
            .calls
            .list_active_calls_for_account(aid)
            .into_iter()
            .all(|c| c.call_id != "call-v7-ringing-2"),
        "dismiss_answered_elsewhere must remove local ringing state"
    );
}

#[test]
fn v7_pass06_noise_xx_msg1_session_clobber_defense_and_courier_announce_delivery() {
    let engine_alice = RelayChatEngine::open(None).unwrap();
    let engine_bob = RelayChatEngine::open(None).unwrap();
    let engine_charlie = RelayChatEngine::open(None).unwrap();

    let alice = engine_alice
        .store
        .create_nostr_account(Some("AliceMesh"), empty_endpoints())
        .unwrap();
    let bob = engine_bob
        .store
        .create_nostr_account(Some("BobMesh"), empty_endpoints())
        .unwrap();
    let charlie = engine_charlie
        .store
        .create_nostr_account(Some("CharlieCourier"), empty_endpoints())
        .unwrap();
    let aid = &alice.account_id;
    let bid = &bob.account_id;
    let cid = &charlie.account_id;

    // Exchange signed announces so Alice & Bob know each other's Noise static pubkeys
    let (alice_ann, _) = engine_alice
        .mesh
        .build_announce_beacon(&engine_alice.store, aid)
        .unwrap();
    let (bob_ann, _) = engine_bob
        .mesh
        .build_announce_beacon(&engine_bob.store, bid)
        .unwrap();
    engine_bob
        .mesh
        .ingest_packet(&engine_bob.store, bid, &alice_ann)
        .unwrap();
    engine_alice
        .mesh
        .ingest_packet(&engine_alice.store, aid, &bob_ann)
        .unwrap();

    // Complete full 3-step Noise XX handshake between Alice and Bob
    let (_m1_dto, out_a1) = engine_alice
        .mesh
        .send_private_direct_message(
            &engine_alice.store,
            aid,
            &bob.mesh_fingerprint,
            "cli-hs-1",
            "hello-over-noise-xx",
            None,
            None,
        )
        .unwrap();
    let mut b_reply: Vec<Vec<u8>> = Vec::new();
    for pkt in &out_a1 {
        if let MeshIngestOutcome::HandshakeProgress {
            outbound_frames, ..
        } = engine_bob
            .mesh
            .ingest_packet(&engine_bob.store, bid, pkt)
            .unwrap()
        {
            b_reply.extend(outbound_frames);
        }
    }
    let mut a_msg3_and_app: Vec<Vec<u8>> = Vec::new();
    for pkt in &b_reply {
        if let MeshIngestOutcome::HandshakeProgress {
            outbound_frames, ..
        } = engine_alice
            .mesh
            .ingest_packet(&engine_alice.store, aid, pkt)
            .unwrap()
        {
            a_msg3_and_app.extend(outbound_frames);
        }
    }
    let mut delivered_first = false;
    for pkt in &a_msg3_and_app {
        if let MeshIngestOutcome::MessageReceived { message, .. } = engine_bob
            .mesh
            .ingest_packet(&engine_bob.store, bid, pkt)
            .unwrap()
        {
            assert_eq!(
                message.decrypted_body.as_deref(),
                Some("hello-over-noise-xx")
            );
            delivered_first = true;
        }
    }
    assert!(
        delivered_first,
        "initial Noise XX handshake + message must succeed"
    );

    // 1. Forged `noise_xx_1` DoS attack!
    // Attacker crafts a valid Noise XX `msg1` (32-byte ephemeral pubkey) claiming Alice's real
    // `sender_fingerprint` + `sender_noise_pub_b64` + `sender_sign_pub_b64` (all public from her announce)
    // in an attempt to overwrite Bob's established `Transport` session with Alice!
    let alice_peer_on_bob = engine_bob
        .store
        .list_peers(bid, Some("relaymesh"))
        .unwrap()
        .into_iter()
        .find(|p| p.fingerprint.as_deref() == Some(alice.mesh_fingerprint.as_str()))
        .unwrap();
    let mut parts = alice_peer_on_bob
        .external_id
        .strip_prefix("mesh:")
        .unwrap()
        .split(':');
    let alice_noise_pub_b64 = parts.next().unwrap().to_owned();
    let alice_sign_pub_b64 = parts.next().unwrap().to_owned();

    let mut attacker_hs = snow::Builder::new(
        "Noise_XX_25519_ChaChaPoly_BLAKE2s"
            .parse()
            .expect("valid pattern"),
    )
    .local_private_key(&[0x99u8; 32])
    .unwrap()
    .build_initiator()
    .unwrap();
    let mut msg1_buf = [0u8; 128];
    let n = attacker_hs.write_message(&[], &mut msg1_buf).unwrap();
    let spoofed_msg1_env = MeshWireEnvelope {
        magic: "RCM1".into(),
        version: 1,
        plane: "relaymesh".into(),
        kind: "noise_xx_1".into(),
        envelope_id: "spoofed-msg1-attack".into(),
        sender_fingerprint: alice.mesh_fingerprint.clone(),
        sender_noise_pub_b64: alice_noise_pub_b64,
        sender_sign_pub_b64: alice_sign_pub_b64,
        sender_name: Some("Spoofer".into()),
        target_fingerprint: Some(bob.mesh_fingerprint.clone()),
        channel: "direct".into(),
        hop_ttl: 2,
        created_at_ms: now_ms(),
        payload_b64: BASE64_STD.encode(&msg1_buf[..n]),
        signature_b64: None,
    };
    let mut spoofed_cbor = Vec::new();
    ciborium::into_writer(&spoofed_msg1_env, &mut spoofed_cbor).unwrap();
    let spoofed_res = engine_bob
        .mesh
        .ingest_packet(&engine_bob.store, bid, &spoofed_cbor)
        .unwrap();
    assert!(
        matches!(spoofed_res, MeshIngestOutcome::HandshakeProgress { .. }),
        "spoofed noise_xx_1 reaches responder staging in pending_responders"
    );

    // Verify Alice's existing `Transport` session on Bob was NOT clobbered!
    let (_m2_dto, out_a2) = engine_alice
        .mesh
        .send_private_direct_message(
            &engine_alice.store,
            aid,
            &bob.mesh_fingerprint,
            "cli-hs-2",
            "transport-survived-msg1-attack",
            None,
            None,
        )
        .unwrap();
    assert_eq!(out_a2.len(), 1, "Alice should send single transport packet");
    match engine_bob
        .mesh
        .ingest_packet(&engine_bob.store, bid, &out_a2[0])
        .unwrap()
    {
        MeshIngestOutcome::MessageReceived { message, .. } => {
            assert_eq!(
                message.decrypted_body.as_deref(),
                Some("transport-survived-msg1-attack"),
                "established Noise XX Transport session must survive forged msg1 responder DoS!"
            );
        }
        other => panic!("expected MessageReceived, got {other:?}"),
    }

    // 2. Store-and-Forward Courier automatic delivery upon peer `"announce"`!
    engine_charlie
        .mesh
        .set_courier_enabled(&engine_charlie.store, cid, true)
        .unwrap();
    let bob_peer_on_alice = engine_alice
        .store
        .list_peers(aid, Some("relaymesh"))
        .unwrap()
        .into_iter()
        .find(|p| p.fingerprint.as_deref() == Some(bob.mesh_fingerprint.as_str()))
        .unwrap();
    let bob_noise_pub_b64 = bob_peer_on_alice
        .external_id
        .strip_prefix("mesh:")
        .unwrap()
        .split(':')
        .next()
        .unwrap();

    let courier_cleartext = serde_json::to_vec(&(
        "msg-courier-1",
        serde_json::json!({
            "client_id": "cli-courier-1",
            "kind": "text",
            "text": "delivered-by-charlie-courier-on-announce",
            "target_id": null,
            "reply_to": null,
            "expires_at_ms": null,
            "attachment": null
        }),
    ))
    .unwrap();
    let (_env_id, courier_pkt) = engine_alice
        .mesh
        .seal_courier_envelope(
            &engine_alice.store,
            aid,
            &bob.mesh_fingerprint,
            bob_noise_pub_b64,
            &courier_cleartext,
        )
        .unwrap();

    // Charlie ingests Alice's courier bundle while Bob is offline -> stored in Charlie's SQLite `mesh_couriers`
    match engine_charlie
        .mesh
        .ingest_packet(&engine_charlie.store, cid, &courier_pkt)
        .unwrap()
    {
        MeshIngestOutcome::ForwardedOnly { .. } => {}
        other => panic!("expected ForwardedOnly on Charlie, got {other:?}"),
    }
    let _ = engine_charlie.mesh.drain_outbound_gatt_frames();
    assert_eq!(
        engine_charlie
            .mesh
            .status(&engine_charlie.store, cid, None)
            .unwrap()
            .courier_queue_len,
        1
    );

    // Bob comes into BLE range and broadcasts a fresh signed `"announce"` to Charlie ->
    // Charlie automatically flushes the stored courier packet for Bob!
    let (bob_fresh_ann, _) = engine_bob
        .mesh
        .build_announce_beacon(&engine_bob.store, bid)
        .unwrap();
    let flushed_packets = match engine_charlie
        .mesh
        .ingest_packet(&engine_charlie.store, cid, &bob_fresh_ann)
        .unwrap()
    {
        MeshIngestOutcome::PeerDiscovered { relay_frames, .. } => relay_frames,
        other => panic!("expected PeerDiscovered with courier flush, got {other:?}"),
    };
    assert_eq!(
        flushed_packets.len(),
        1,
        "Charlie must automatically release queued courier bundle when Bob announces!"
    );
    // Courier bundles store `copies_remaining = 2` for RF loss resilience; a second fresh announce
    // from Bob drains the remaining retry copy and zeroes Charlie's courier queue!
    let (bob_second_ann, _) = engine_bob
        .mesh
        .build_announce_beacon(&engine_bob.store, bid)
        .unwrap();
    let _ = engine_charlie
        .mesh
        .ingest_packet(&engine_charlie.store, cid, &bob_second_ann)
        .unwrap();
    let _ = engine_charlie.mesh.drain_outbound_gatt_frames();
    assert_eq!(
        engine_charlie
            .mesh
            .status(&engine_charlie.store, cid, None)
            .unwrap()
            .courier_queue_len,
        0
    );

    // Bob ingests the flushed courier packet and decrypts Alice's offline message!
    match engine_bob
        .mesh
        .ingest_packet(&engine_bob.store, bid, &flushed_packets[0])
        .unwrap()
    {
        MeshIngestOutcome::MessageReceived { message, .. } => {
            assert_eq!(
                message.decrypted_body.as_deref(),
                Some("delivered-by-charlie-courier-on-announce")
            );
        }
        other => panic!("Bob must decrypt courier packet, got {other:?}"),
    }
}
