#[allow(dead_code)]
mod support;

use std::time::Duration;

use relaychat_nostr::RelayChatEngine;
use relaychat_nostr::bitchat_wire::{
    BITCHAT_TYPE_PUBLIC_MESSAGE, BITCHAT_WIRE_VERSION_V1, BitchatWirePacket,
    bitchat_peer_id_from_noise_pub, build_signed_bitchat_announcement,
};
use relaychat_nostr::calls::CallSignalPayload;
use relaychat_nostr::ffi::request_json;
use relaychat_nostr::media::build_bud11_authorization_for_signer;
use relaychat_nostr::mesh::{MeshIngestOutcome, MeshWireEnvelope, Rcm1BinaryHeader};
use relaychat_nostr::session::EngineError;
use relaychat_nostr::store::{AttachmentDescriptor, EndpointConfig, MessageBodyEnvelope, now_ms};
use serde_json::{Value, json};
use support::Relay;
use uuid::Uuid;

fn ffi_call(request: Value) -> Value {
    let raw = serde_json::to_vec(&request).expect("serialize ffi payload");
    let text = request_json(&raw);
    serde_json::from_str(&text).expect("json response")
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn v5_outbox_persists_exact_envelopes_and_routes_kind10050_dm_relays() {
    let general_relay = Relay::start().await;
    let bob_dm_relay = Relay::start().await;

    let alice_engine = RelayChatEngine::open(None).unwrap();
    let bob_engine = RelayChatEngine::open(None).unwrap();

    // Start Alice pointing at a dead local port so initial sends queue into outbox with exact wire envelopes
    let dead_cfg = EndpointConfig {
        relays: vec!["ws://127.0.0.1:9".into()],
        dm_relays: vec!["ws://127.0.0.1:9".into()],
        blossom_url: String::new(),
        service_url: String::new(),
        call_url: String::new(),
    };
    let bob_cfg = EndpointConfig {
        relays: vec![general_relay.url.clone()],
        dm_relays: vec![bob_dm_relay.url.clone()],
        blossom_url: String::new(),
        service_url: String::new(),
        call_url: String::new(),
    };
    let alice = alice_engine
        .store
        .create_nostr_account(Some("Alice"), dead_cfg)
        .unwrap();
    let bob = bob_engine
        .store
        .create_nostr_account(Some("Bob"), bob_cfg)
        .unwrap();
    let bob_pk = bob.nostr_public_key.clone().unwrap();

    // Bob activates on general_relay -> automatically publishes NIP-17 kind 10050 advertising ONLY bob_dm_relay!
    bob_engine.activate_account(&bob.account_id).await.unwrap();

    // Also subscribe Bob on bob_dm_relay directly via configure_endpoints so Bob listens on both
    bob_engine
        .configure_endpoints(
            &bob.account_id,
            EndpointConfig {
                relays: vec![general_relay.url.clone(), bob_dm_relay.url.clone()],
                dm_relays: vec![bob_dm_relay.url.clone()],
                blossom_url: String::new(),
                service_url: String::new(),
                call_url: String::new(),
            },
        )
        .await
        .unwrap();
    tokio::time::sleep(Duration::from_millis(80)).await;

    // Alice queues a NIP-17 DM while offline/dead-relay -> must persist `nip17_wraps` in outbox
    let dm_conv = alice_engine
        .create_conversation(
            &alice.account_id,
            "nostr",
            "nip17",
            "direct",
            "Bob",
            std::slice::from_ref(&bob_pk),
        )
        .await
        .unwrap();
    // Alice sends a NIP-17 DM while pointing at dead-relay -> returns RelayRejected AND persists exact `nip17_wraps` in outbox!
    let send_err = alice_engine
        .send_text_in_conversation(
            &alice.account_id,
            &dm_conv.conversation_id,
            "v5-offline-dm-1",
            "Exact persisted NIP-59 gift wrap + kind 10050 routing!",
            None,
            None,
        )
        .await
        .expect_err("dead relay should fail initial network send and leave exact wraps in outbox");
    assert!(matches!(send_err, EngineError::RelayRejected));
    let due = alice_engine
        .store
        .list_pending_outbox(&alice.account_id, "nostr")
        .unwrap();
    assert_eq!(due.len(), 1);
    let outbox_json: Value = serde_json::from_str(&due[0].payload_json).unwrap();
    assert_eq!(outbox_json["prepared_kind"], "nip17_wraps");
    let persisted_rumor_id = outbox_json["rumor_id"].as_str().unwrap().to_owned();
    assert_eq!(persisted_rumor_id.len(), 64);
    assert!(outbox_json["peer_wrap_json"].as_str().is_some());
    assert!(outbox_json["self_wrap_json"].as_str().is_some());

    // Update Alice's stored endpoints ONLY to `general_relay` (Alice does NOT have `bob_dm_relay` in her static config!),
    // drop the dead runtime, and invoke `flush_outbox` directly -> Alice discovers Bob's kind 10050 on general_relay
    // and routes Bob's persisted gift-wrap (with exact same rumor_id) to bob_dm_relay!
    alice_engine
        .configure_endpoints(
            &alice.account_id,
            EndpointConfig {
                relays: Vec::new(),
                dm_relays: Vec::new(),
                blossom_url: String::new(),
                service_url: String::new(),
                call_url: String::new(),
            },
        )
        .await
        .unwrap();
    alice_engine
        .store
        .set_endpoints(
            &alice.account_id,
            &EndpointConfig {
                relays: vec![general_relay.url.clone()],
                dm_relays: vec![general_relay.url.clone()],
                blossom_url: String::new(),
                service_url: String::new(),
                call_url: String::new(),
            },
        )
        .unwrap();

    let flushed = alice_engine.flush_outbox(&alice.account_id).await.unwrap();
    assert_eq!(flushed["flushed"], 1);
    assert!(
        alice_engine
            .store
            .list_pending_outbox(&alice.account_id, "nostr")
            .unwrap()
            .is_empty()
    );

    // Verify Bob receives the exact message!
    tokio::time::timeout(Duration::from_secs(6), async {
        loop {
            let convs = bob_engine
                .store
                .list_conversations(&bob.account_id, false)
                .unwrap();
            for c in convs {
                let page = bob_engine
                    .timeline_page(&bob.account_id, &c.conversation_id, None, 20)
                    .unwrap();
                if page.items.iter().any(|m| {
                    m.decrypted_body.as_deref()
                        == Some("Exact persisted NIP-59 gift wrap + kind 10050 routing!")
                        && m.provider_event_id.as_deref() == Some(persisted_rumor_id.as_str())
                }) {
                    return;
                }
            }
            tokio::time::sleep(Duration::from_millis(60)).await;
        }
    })
    .await
    .expect("Bob must receive persisted NIP-17 DM via kind 10050 DM relay");
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn v5_blossom_ssrf_file_url_confinement_and_bud11_base64url() {
    let engine = RelayChatEngine::open(None).unwrap();
    let cfg = EndpointConfig {
        relays: Vec::new(),
        dm_relays: Vec::new(),
        blossom_url: "https://blossom.example.org".into(),
        service_url: String::new(),
        call_url: String::new(),
    };
    let alice = engine
        .store
        .create_nostr_account(Some("Alice"), cfg)
        .unwrap();

    // 1. BUD-11 header must be strict base64url unpadded (zero '+', '/', or '=')
    let signer = engine
        .store
        .account_nostr_signer(&alice.account_id)
        .unwrap()
        .unwrap();
    let bud11 = build_bud11_authorization_for_signer(
        &signer,
        "https://blossom.example.org",
        "upload",
        &"ab".repeat(32),
        120,
    )
    .await
    .unwrap();
    let token_part = bud11.strip_prefix("Nostr ").expect("Nostr prefix");
    assert!(
        !token_part.contains('+') && !token_part.contains('/') && !token_part.contains('='),
        "BUD-11 token must be strict URL_SAFE_NO_PAD base64url: {token_part}"
    );

    // 2. Arbitrary local file:// exfiltration (`/etc/hosts`) MUST be blocked!
    let conv = engine
        .store
        .upsert_conversation(
            &alice.account_id,
            "nostr",
            &"11".repeat(32),
            "nip17",
            "direct",
            "private",
            "Peer",
        )
        .unwrap();
    let msg = engine
        .store
        .insert_or_get_message(
            &alice.account_id,
            "nostr",
            &conv.conversation_id,
            Some("evt-evil-file"),
            Some("cli-evil-file"),
            &"11".repeat(32),
            "file",
            Some(&MessageBodyEnvelope {
                text: "attachment".into(),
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
    let evil_file_desc = AttachmentDescriptor {
        url: "file:///etc/hosts".into(),
        mime_type: "text/plain".into(),
        file_name: "hosts".into(),
        algorithm: "aes-gcm".into(),
        key_hex: "22".repeat(32),
        nonce_hex: "33".repeat(12),
        ciphertext_sha256: "44".repeat(32),
        plaintext_sha256: "55".repeat(32),
        bytes: 128,
        duration_ms: None,
        waveform: Vec::new(),
        thumbnail_b64: None,
    };
    let evil_att = engine
        .store
        .insert_attachment(
            &alice.account_id,
            &msg.message_id,
            &evil_file_desc,
            None,
            "pending",
        )
        .unwrap();
    let file_err = engine
        .download_attachment(&alice.account_id, &evil_att.attachment_id)
        .await
        .expect_err("file:///etc/hosts must be rejected");
    assert!(matches!(
        file_err,
        EngineError::InvalidRelay | EngineError::RelayRejected
    ));

    // 3. Private / link-local IP SSRF (`http://169.254.169.254/latest/meta-data`) MUST be blocked!
    let ssrf_desc = AttachmentDescriptor {
        url: format!("http://169.254.169.254/{}", "66".repeat(32)),
        mime_type: "application/octet-stream".into(),
        file_name: "meta.bin".into(),
        algorithm: "aes-gcm".into(),
        key_hex: "22".repeat(32),
        nonce_hex: "33".repeat(12),
        ciphertext_sha256: "66".repeat(32),
        plaintext_sha256: "77".repeat(32),
        bytes: 64,
        duration_ms: None,
        waveform: Vec::new(),
        thumbnail_b64: None,
    };
    let ssrf_att = engine
        .store
        .insert_attachment(
            &alice.account_id,
            &msg.message_id,
            &ssrf_desc,
            None,
            "pending",
        )
        .unwrap();
    let ssrf_err = engine
        .download_attachment(&alice.account_id, &ssrf_att.attachment_id)
        .await
        .expect_err("link-local SSRF URL must be rejected");
    assert!(matches!(
        ssrf_err,
        EngineError::InvalidRelay | EngineError::RelayRejected
    ));
}

#[test]
fn v5_ffi_pin_mute_unread_identity_bindings_and_cross_plane_guard() {
    let opened = ffi_call(json!({
        "command": "engine_open"
    }));
    assert_eq!(opened["ok"], true, "engine_open failed: {opened}");
    let handle = opened["result"]["engine_handle"].as_u64().unwrap();

    let created = ffi_call(json!({
        "command": "accounts_create_nostr",
        "engine_handle": handle,
        "display_name": "Carol"
    }));
    assert_eq!(
        created["ok"], true,
        "accounts_create_nostr failed: {created}"
    );
    let acc_id = created["result"]["account_id"].as_str().unwrap().to_owned();

    let created_peer = ffi_call(json!({
        "command": "accounts_create_nostr",
        "engine_handle": handle,
        "display_name": "MeshBob"
    }));
    let bob_id = created_peer["result"]["account_id"]
        .as_str()
        .unwrap()
        .to_owned();
    let qr = ffi_call(json!({
        "command": "mesh_generate_qr",
        "engine_handle": handle,
        "account_id": bob_id,
        "include_nostr_binding": true
    }))["result"]["qr_json"]
        .as_str()
        .unwrap()
        .to_owned();

    // Bind QR identity (with Nostr cross-plane binding consent) and verify list + revoke via FFI
    let bound = ffi_call(json!({
        "command": "mesh_verify_qr",
        "engine_handle": handle,
        "account_id": acc_id,
        "qr_json": qr,
        "consent_nostr_binding": true
    }));
    assert_eq!(bound["ok"], true, "mesh_verify_qr failed: {bound}");
    let listed = ffi_call(json!({
        "command": "mesh.listBindings",
        "engine_handle": handle,
        "account_id": acc_id
    }));
    assert_eq!(listed["ok"], true, "mesh.listBindings failed: {listed}");
    let bindings = listed["result"].as_array().unwrap();
    assert_eq!(bindings.len(), 1);
    let binding_id = bindings[0]["binding_id"].as_str().unwrap().to_owned();

    let revoked = ffi_call(json!({
        "command": "mesh.revokeBinding",
        "engine_handle": handle,
        "account_id": acc_id,
        "binding_id": binding_id
    }));
    assert_eq!(revoked["ok"], true);
    assert_eq!(revoked["result"]["revoked"], true);
    let listed_after = ffi_call(json!({
        "command": "mesh.listBindings",
        "engine_handle": handle,
        "account_id": acc_id
    }));
    assert_eq!(listed_after["result"].as_array().unwrap().len(), 0);

    // Pin / Mute + Cross-plane share guard
    let conv_a = ffi_call(json!({
        "command": "conversations_create",
        "engine_handle": handle,
        "account_id": acc_id,
        "plane": "relaymesh",
        "crypto_suite": "public",
        "kind": "channel",
        "title": "nearby-alpha"
    }))["result"]["conversation_id"]
        .as_str()
        .unwrap()
        .to_owned();
    let conv_b = ffi_call(json!({
        "command": "conversations_create",
        "engine_handle": handle,
        "account_id": acc_id,
        "plane": "nostr",
        "crypto_suite": "public",
        "kind": "channel",
        "title": "nostr-beta"
    }))["result"]["conversation_id"]
        .as_str()
        .unwrap()
        .to_owned();

    // Pin conv_b -> must sort first in conversations_list!
    let pinned = ffi_call(json!({
        "command": "conversations.pin",
        "engine_handle": handle,
        "account_id": acc_id,
        "conversation_id": conv_b,
        "pinned": true
    }));
    assert_eq!(pinned["ok"], true, "conversations.pin failed: {pinned}");
    assert_eq!(pinned["result"]["pinned"], true);

    let muted = ffi_call(json!({
        "command": "conversations.mute",
        "engine_handle": handle,
        "account_id": acc_id,
        "conversation_id": conv_b,
        "muted": true
    }));
    assert_eq!(muted["ok"], true);
    assert_eq!(muted["result"]["muted"], true);

    let conv_list = ffi_call(json!({
        "command": "conversations_list",
        "engine_handle": handle,
        "account_id": acc_id
    }))["result"]
        .as_array()
        .unwrap()
        .clone();
    assert_eq!(conv_list[0]["conversation_id"].as_str().unwrap(), conv_b);

    // Send a message in conv_a (relaymesh), then try cross-plane share to conv_b (nostr)
    let sent = ffi_call(json!({
        "command": "messages_send_text",
        "engine_handle": handle,
        "account_id": acc_id,
        "conversation_id": conv_a,
        "client_id": "mesh-msg-1",
        "text": "Offline field report"
    }));
    assert_eq!(sent["ok"], true, "messages_send_text failed: {sent}");
    let msg_id = sent["result"]["message_id"].as_str().unwrap().to_owned();

    // Without audience_confirmed = true -> MUST fail with permission_required!
    let denied = ffi_call(json!({
        "command": "messages.shareCrossPlane",
        "engine_handle": handle,
        "account_id": acc_id,
        "source_message_id": msg_id,
        "target_conversation_id": conv_b,
        "client_id": "share-denied",
        "audience_confirmed": false
    }));
    assert_eq!(denied["ok"], false);
    assert_eq!(denied["error"], "permission_required");

    // With audience_confirmed = true -> succeeds cleanly!
    let allowed = ffi_call(json!({
        "command": "messages.shareCrossPlane",
        "engine_handle": handle,
        "account_id": acc_id,
        "source_message_id": msg_id,
        "target_conversation_id": conv_b,
        "client_id": "share-allowed",
        "audience_confirmed": true
    }));
    assert_eq!(
        allowed["ok"], true,
        "messages.shareCrossPlane failed: {allowed}"
    );

    let _ = ffi_call(json!({
        "command": "engine_close",
        "engine_handle": handle
    }));
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn v5_call_signal_isolation_rekey_replay_and_mls_removal_auto_kick() {
    let relay = Relay::start().await;
    let alice_engine = RelayChatEngine::open(None).unwrap();
    let bob_engine = RelayChatEngine::open(None).unwrap();

    let cfg = EndpointConfig {
        relays: vec![relay.url.clone()],
        dm_relays: vec![relay.url.clone()],
        blossom_url: String::new(),
        service_url: String::new(),
        call_url: String::new(),
    };
    let alice = alice_engine
        .store
        .create_nostr_account(Some("Alice"), cfg.clone())
        .unwrap();
    let bob = bob_engine
        .store
        .create_nostr_account(Some("Bob"), cfg)
        .unwrap();
    let bob_pk = bob.nostr_public_key.clone().unwrap();

    alice_engine
        .activate_account(&alice.account_id)
        .await
        .unwrap();
    bob_engine.activate_account(&bob.account_id).await.unwrap();
    tokio::time::sleep(Duration::from_millis(80)).await;

    let (_kp_ref, kp_b64) = bob_engine
        .publish_mls_key_package(&bob.account_id)
        .await
        .unwrap();

    // Bob accepts Alice as a contact before receiving MLS Welcome (Round-3 #2)
    bob_engine
        .store
        .upsert_peer(
            &bob.account_id,
            "nostr",
            alice.nostr_public_key.as_deref().unwrap(),
            None,
            Some("Alice"),
            Some("pinned"),
        )
        .unwrap();

    // Alice creates Marmot OpenMLS group with Bob
    let group_conv = alice_engine
        .create_conversation(
            &alice.account_id,
            "marmot",
            "marmot",
            "group",
            "Ops Call Group",
            &[kp_b64],
        )
        .await
        .unwrap();

    // Wait for Bob to join the MLS group via Welcome gift wrap
    let bob_group_conv_id = tokio::time::timeout(Duration::from_secs(6), async {
        loop {
            let convs = bob_engine
                .store
                .list_conversations(&bob.account_id, false)
                .unwrap();
            if let Some(c) = convs.iter().find(|c| c.plane == "marmot") {
                return c.conversation_id.clone();
            }
            tokio::time::sleep(Duration::from_millis(60)).await;
        }
    })
    .await
    .expect("Bob receives MLS Welcome");

    // Alice starts an E2EE call inside the Marmot group
    let alice_call = alice_engine
        .start_call(&alice.account_id, &group_conv.conversation_id, false)
        .await
        .unwrap();
    assert_eq!(alice_call.key_epoch, 1);

    // Wait for Bob to receive the call invite inside the Marmot group
    tokio::time::timeout(Duration::from_secs(6), async {
        loop {
            if let Ok(c) = bob_engine.calls.get_call(&alice_call.call_id)
                && c.conversation_id == bob_group_conv_id
            {
                return;
            }
            tokio::time::sleep(Duration::from_millis(60)).await;
        }
    })
    .await
    .expect("Bob receives Marmot call invite");

    // 1. Cross-conversation hangup spoofing MUST fail!
    let spoof_hangup = CallSignalPayload {
        mesh_adpcm: false,
        relaychat_call_signal: 1,
        action: "hangup".into(),
        call_id: alice_call.call_id.clone(),
        conversation_id: "conv_unrelated_attacker".into(),
        video: false,
        sfu_url: None,
        invitation_capability: None,
        media_secret_b64: None,
        revision: 99,
        key_epoch: 99,
        sender_pubkey: "ff".repeat(32),
    };
    assert!(
        bob_engine
            .calls
            .ingest_call_signal(&spoof_hangup, Some("conv_unrelated_attacker"))
            .is_err(),
        "cross-conversation hangup signal must be rejected"
    );
    assert!(bob_engine.calls.get_call(&alice_call.call_id).is_ok());

    // 2. Rekey includes fresh invitation_capability and rejects stale key_epoch replay!
    let ratcheted = alice_engine
        .calls
        .update_call_membership(
            &alice_engine.store,
            &alice.account_id,
            &alice_call.call_id,
            &[],
            &[],
        )
        .await
        .unwrap();
    assert_eq!(ratcheted.key_epoch, 2);
    let rekey_sig = alice_engine
        .calls
        .build_call_signal(
            &alice_call.call_id,
            "rekey",
            alice.nostr_public_key.as_deref().unwrap(),
        )
        .unwrap();
    assert!(
        rekey_sig.invitation_capability.is_some(),
        "rekey signal must carry rotated invitation_capability"
    );
    let bob_after_rekey = bob_engine
        .calls
        .ingest_call_signal(&rekey_sig, Some(&bob_group_conv_id))
        .unwrap();
    assert_eq!(bob_after_rekey.key_epoch, 2);
    assert_eq!(
        bob_after_rekey.invitation_capability,
        rekey_sig.invitation_capability
    );
    // Replaying exact same epoch-2 rekey signal MUST fail with IdempotencyConflict!
    assert!(matches!(
        bob_engine
            .calls
            .ingest_call_signal(&rekey_sig, Some(&bob_group_conv_id)),
        Err(EngineError::IdempotencyConflict)
    ));

    // 3. Alice removes Bob from the Marmot MLS group -> Alice's call auto-ratchets to epoch 3,
    // AND Bob's active local call is automatically terminated upon merging the removal Commit!
    alice_engine
        .modify_marmot_membership(
            &alice.account_id,
            &group_conv.conversation_id,
            "remove",
            &bob_pk,
        )
        .await
        .unwrap();
    let alice_post_remove = alice_engine.calls.get_call(&alice_call.call_id).unwrap();
    assert_eq!(
        alice_post_remove.key_epoch, 3,
        "MLS member removal must automatically ratchet active call key_epoch"
    );

    tokio::time::timeout(Duration::from_secs(6), async {
        loop {
            if bob_engine.calls.get_call(&alice_call.call_id).is_err() {
                return;
            }
            tokio::time::sleep(Duration::from_millis(60)).await;
        }
    })
    .await
    .expect("Bob's active call must auto-terminate when removed from MLS group");
}

#[test]
fn v5_mesh_fragment_stream_caps_sender_isolation_and_expired_rcm1_drop() {
    let engine = RelayChatEngine::open(None).unwrap();
    let bob = engine.store.create_local_account(Some("Bob")).unwrap();

    // 1. Flood 40 incomplete BitChat fragment streams from attacker sender [0xAA; 8]
    for i in 0..40u8 {
        let mut fake_frag_payload = vec![i; 8]; // fragment_id
        fake_frag_payload.extend_from_slice(&0u16.to_be_bytes()); // index = 0
        fake_frag_payload.extend_from_slice(&4u16.to_be_bytes()); // total = 4
        fake_frag_payload.push(BITCHAT_TYPE_PUBLIC_MESSAGE);
        fake_frag_payload.extend_from_slice(b"incomplete-flood-chunk");

        let pkt = BitchatWirePacket {
            version: BITCHAT_WIRE_VERSION_V1,
            msg_type: relaychat_nostr::bitchat_wire::BITCHAT_TYPE_FRAGMENT,
            ttl: 3,
            timestamp_ms: now_ms(),
            sender_id: [0xAA; 8],
            recipient_id: None,
            payload: fake_frag_payload,
            signature: None,
            is_compressed: false,
        };
        let raw = pkt.encode(false).unwrap();
        let _ = engine
            .mesh
            .ingest_packet(&engine.store, &bob.account_id, &raw);
    }

    // 2. Legitimate peer sends Announcement + fragmented PublicMessage with SAME fragment_id [0u8; 8] ->
    // sender-isolated reassembly succeeds cleanly!
    let peer_noise_sk = [0x42u8; 32];
    let peer_sign_sk = [0x24u8; 32];
    let peer_noise_pub =
        *x25519_dalek::PublicKey::from(&x25519_dalek::StaticSecret::from(peer_noise_sk)).as_bytes();
    let ann =
        build_signed_bitchat_announcement("MeshAlice", &peer_noise_pub, &peer_sign_sk, now_ms(), 3)
            .unwrap();
    engine
        .mesh
        .ingest_packet(&engine.store, &bob.account_id, &ann.encode(false).unwrap())
        .unwrap();

    let mut msg_pkt = BitchatWirePacket {
        version: BITCHAT_WIRE_VERSION_V1,
        msg_type: BITCHAT_TYPE_PUBLIC_MESSAGE,
        ttl: 3,
        timestamp_ms: now_ms(),
        sender_id: bitchat_peer_id_from_noise_pub(&peer_noise_pub),
        recipient_id: None,
        payload: b"Fragmented legitimate BitChat message across tiny MTU chunks!".to_vec(),
        signature: None,
        is_compressed: false,
    };
    msg_pkt.sign(&peer_sign_sk).unwrap();
    let frags = msg_pkt.fragment(48).unwrap();
    assert!(frags.len() >= 2);
    let mut delivered = false;
    for f in frags {
        if let Ok(MeshIngestOutcome::MessageReceived { message, .. }) =
            engine
                .mesh
                .ingest_packet(&engine.store, &bob.account_id, &f.encode(false).unwrap())
        {
            assert_eq!(
                message.decrypted_body.as_deref(),
                Some("Fragmented legitimate BitChat message across tiny MTU chunks!")
            );
            delivered = true;
        }
    }
    assert!(
        delivered,
        "legitimate fragmented BitChat packet must reassemble cleanly"
    );

    // 3. Expired RCM1 binary header (`expires_at_ms` in the past) MUST be ignored immediately
    let expired_env = MeshWireEnvelope {
        magic: "RCM1".into(),
        version: 1,
        plane: "relaymesh".into(),
        kind: "public_msg".into(),
        envelope_id: Uuid::new_v4().to_string(),
        sender_fingerprint: "99".repeat(32),
        sender_noise_pub_b64: "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=".into(),
        sender_sign_pub_b64: "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=".into(),
        sender_name: None,
        target_fingerprint: None,
        channel: "general".into(),
        hop_ttl: 3,
        created_at_ms: 1_000,
        payload_b64: String::new(),
        signature_b64: None,
    };
    let mut cbor = Vec::new();
    ciborium::into_writer(&expired_env, &mut cbor).unwrap();
    let mut hdr = Rcm1BinaryHeader::from_envelope(&expired_env, 1, cbor.len());
    hdr.expires_at_ms = 2_000; // long expired
    let expired_pkt = hdr.encode_with_payload(&cbor).unwrap();
    let outcome = engine
        .mesh
        .ingest_packet(&engine.store, &bob.account_id, &expired_pkt)
        .unwrap();
    assert!(matches!(outcome, MeshIngestOutcome::DuplicateOrIgnored));
}
