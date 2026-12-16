#[allow(dead_code)]
mod support;

use std::sync::Arc;
use std::sync::atomic::{AtomicUsize, Ordering};
use std::time::Duration;

use nostr_sdk::prelude::*;
use relaychat_nostr::RelayChatEngine;
use relaychat_nostr::calls::fetch_bootstrap_relays;
use relaychat_nostr::ffi::request_json;
use relaychat_nostr::nostr_ext::verify_nip05_identifier;
use relaychat_nostr::session::EngineError;
use relaychat_nostr::store::EndpointConfig;
use serde_json::{Value, json};
use support::Relay;
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::TcpListener;
use uuid::Uuid;

fn ffi_call(request: Value) -> Value {
    let raw = serde_json::to_vec(&request).expect("serialize ffi payload");
    let text = request_json(&raw);
    serde_json::from_str(&text).expect("json response")
}

async fn ffi_ok(request: Value) -> Value {
    tokio::task::spawn_blocking(move || {
        let cmd = request["command"].as_str().unwrap_or("?").to_owned();
        let resp = ffi_call(request);
        assert_eq!(resp["ok"], true, "FFI call '{cmd}' failed: {resp}");
        resp["result"].clone()
    })
    .await
    .expect("ffi worker")
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn v4_nip28_public_channel_metadata_replies_reactions_and_deletion() {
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
        .create_nostr_account(Some("Bob"), cfg.clone())
        .unwrap();
    alice_engine
        .activate_account(&alice.account_id)
        .await
        .unwrap();
    bob_engine.activate_account(&bob.account_id).await.unwrap();
    tokio::time::sleep(Duration::from_millis(80)).await;

    // 1. Alice creates a real NIP-28 channel (`kind 40` on relay -> external_id is 64-hex event id)
    let chan = alice_engine
        .create_conversation(
            &alice.account_id,
            "nostr",
            "public",
            "channel",
            "#rust-v4",
            &[],
        )
        .await
        .unwrap();
    assert_eq!(chan.external_id.len(), 64);

    // 2. Alice posts root message + threaded reply referencing local message_id
    let root_op = alice_engine
        .send_text_in_conversation(
            &alice.account_id,
            &chan.conversation_id,
            "pub-root-1",
            "Welcome to #rust-v4!",
            None,
            None,
        )
        .await
        .unwrap();
    let root_local_id = root_op.message_id.clone().unwrap();

    let _reply_op = alice_engine
        .send_text_in_conversation(
            &alice.account_id,
            &chan.conversation_id,
            "pub-reply-1",
            "First threaded reply!",
            Some(&root_local_id),
            None,
        )
        .await
        .unwrap();

    // Bob explicitly joins Alice's NIP-28 public channel (unjoined global channels never auto-create, Round-3 #2)
    bob_engine
        .create_conversation(
            &bob.account_id,
            "nostr",
            "public",
            "channel",
            "#rust-v4",
            std::slice::from_ref(&chan.external_id),
        )
        .await
        .unwrap();

    // 3. Bob receives both messages, resolves reply_to to Bob's local root message_id!
    let bob_conv_id = tokio::time::timeout(Duration::from_secs(6), async {
        loop {
            let convs = bob_engine
                .store
                .list_conversations(&bob.account_id, false)
                .unwrap();
            if let Some(c) = convs.iter().find(|c| c.external_id == chan.external_id) {
                let page = bob_engine
                    .timeline_page(&bob.account_id, &c.conversation_id, None, 20)
                    .unwrap();
                if page.items.len() >= 2 {
                    let b_root = page
                        .items
                        .iter()
                        .find(|m| m.decrypted_body.as_deref() == Some("Welcome to #rust-v4!"))
                        .unwrap();
                    let b_reply = page
                        .items
                        .iter()
                        .find(|m| m.decrypted_body.as_deref() == Some("First threaded reply!"))
                        .unwrap();
                    assert_eq!(
                        b_reply.reply_to_id.as_deref(),
                        Some(b_root.message_id.as_str()),
                        "inbound NIP-28 reply tag must resolve to Bob's local root message_id"
                    );
                    break c.conversation_id.clone();
                }
            }
            tokio::time::sleep(Duration::from_millis(40)).await;
        }
    })
    .await
    .expect("Bob receives NIP-28 root + reply");

    // 4. Inject NIP-28 ChannelMetadata (`kind 41`) -> Bob's conversation title updates live
    let alice_signer = alice_engine
        .store
        .account_nostr_signer(&alice.account_id)
        .unwrap()
        .unwrap();
    let kind41 = alice_signer
        .sign_builder(
            EventBuilder::new(
                Kind::ChannelMetadata,
                json!({"name": "Rust Sovereign Dev", "about": "NIP-28 v4"}).to_string(),
            )
            .tag(Tag::parse(["e", &chan.external_id, "", "root"]).unwrap()),
        )
        .await
        .unwrap();
    relay.inject(kind41).await;

    tokio::time::timeout(Duration::from_secs(5), async {
        loop {
            let c = bob_engine
                .store
                .get_conversation(&bob.account_id, &bob_conv_id)
                .unwrap();
            if c.title == "Rust Sovereign Dev" {
                break;
            }
            tokio::time::sleep(Duration::from_millis(40)).await;
        }
    })
    .await
    .expect("Bob applies Kind::ChannelMetadata rename");

    // 5. Bob reacts (`kind 7`) on public channel -> Alice receives reaction!
    let bob_page = bob_engine
        .timeline_page(&bob.account_id, &bob_conv_id, None, 20)
        .unwrap();
    let bob_root = bob_page
        .items
        .iter()
        .find(|m| m.decrypted_body.as_deref() == Some("Welcome to #rust-v4!"))
        .unwrap();
    bob_engine
        .react_to_message(&bob.account_id, &bob_conv_id, &bob_root.message_id, "🔥")
        .await
        .unwrap();

    tokio::time::timeout(Duration::from_secs(5), async {
        loop {
            let m = alice_engine
                .store
                .get_message(&alice.account_id, &root_local_id)
                .unwrap();
            if m.reactions.contains_key("🔥") {
                break;
            }
            tokio::time::sleep(Duration::from_millis(40)).await;
        }
    })
    .await
    .expect("Alice receives public Kind::Reaction");

    // 6. Alice deletes her own root message (`kind 5` NIP-09) -> Bob redacts it!
    alice_engine
        .edit_or_redact_message(
            &alice.account_id,
            &chan.conversation_id,
            &root_local_id,
            None,
        )
        .await
        .unwrap();

    tokio::time::timeout(Duration::from_secs(5), async {
        loop {
            let m = bob_engine
                .store
                .get_message(&bob.account_id, &bob_root.message_id)
                .unwrap();
            if m.content_state == "redacted" {
                break;
            }
            tokio::time::sleep(Duration::from_millis(40)).await;
        }
    })
    .await
    .expect("Bob applies NIP-09 Kind::EventDeletion from author");
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn v4_nip17_mutations_receipts_and_outbox_flush_recovery() {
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
        .create_nostr_account(Some("Bob"), cfg.clone())
        .unwrap();
    let bob_pk = bob.nostr_public_key.clone().unwrap();

    alice_engine
        .activate_account(&alice.account_id)
        .await
        .unwrap();
    bob_engine.activate_account(&bob.account_id).await.unwrap();
    tokio::time::sleep(Duration::from_millis(80)).await;

    let dm = alice_engine
        .create_conversation(
            &alice.account_id,
            "nostr",
            "nip17",
            "direct",
            "Bob",
            &[bob_pk],
        )
        .await
        .unwrap();

    // 1. Simulate relay rejecting GiftWraps -> transport_attempts records 'uncertain' without SQLite CHECK failure!
    relay.reject_gifts(true);
    let err = alice_engine
        .send_text_in_conversation(
            &alice.account_id,
            &dm.conversation_id,
            "dm-retry-1",
            "Resilient outbox DM",
            None,
            None,
        )
        .await
        .unwrap_err();
    assert_eq!(err, EngineError::RelayRejected);

    // Reusing same client_id with different body must trigger IdempotencyConflict
    let conflict = alice_engine
        .send_text_in_conversation(
            &alice.account_id,
            &dm.conversation_id,
            "dm-retry-1",
            "Tampered text",
            None,
            None,
        )
        .await
        .unwrap_err();
    assert_eq!(conflict, EngineError::IdempotencyConflict);

    // 2. Restore relay and invoke flush_outbox -> delivers queued/uncertain DM to Bob!
    relay.reject_gifts(false);
    let flush_res = alice_engine.flush_outbox(&alice.account_id).await.unwrap();
    assert_eq!(flush_res["flushed"], 1);
    assert_eq!(flush_res["remaining"], 0);

    let (bob_dm_id, bob_msg_id) = tokio::time::timeout(Duration::from_secs(6), async {
        loop {
            let convs = bob_engine
                .store
                .list_conversations(&bob.account_id, false)
                .unwrap();
            if let Some(c) = convs.first() {
                let page = bob_engine
                    .timeline_page(&bob.account_id, &c.conversation_id, None, 20)
                    .unwrap();
                if let Some(m) = page
                    .items
                    .iter()
                    .find(|m| m.decrypted_body.as_deref() == Some("Resilient outbox DM"))
                {
                    break (c.conversation_id.clone(), m.message_id.clone());
                }
            }
            tokio::time::sleep(Duration::from_millis(40)).await;
        }
    })
    .await
    .expect("Bob receives flushed NIP-17 DM");

    // 3. Self-read receipt suppression on Alice's own outbound message
    let alice_page = alice_engine
        .timeline_page(&alice.account_id, &dm.conversation_id, None, 20)
        .unwrap();
    let alice_msg_id = alice_page.items[0].message_id.clone();
    alice_engine
        .mark_message_read(&alice.account_id, &dm.conversation_id, &alice_msg_id)
        .await
        .unwrap();
    assert_eq!(
        alice_engine
            .store
            .get_message(&alice.account_id, &alice_msg_id)
            .unwrap()
            .delivery_state,
        "accepted",
        "Alice marking her own message read must not synthesize a self read receipt"
    );

    // 4. Bob marks message read -> Alice receives NIP-17 kind-15 read receipt & updates delivery_state == 'read'
    bob_engine
        .mark_message_read(&bob.account_id, &bob_dm_id, &bob_msg_id)
        .await
        .unwrap();

    tokio::time::timeout(Duration::from_secs(6), async {
        loop {
            let m = alice_engine
                .store
                .get_message(&alice.account_id, &alice_msg_id)
                .unwrap();
            if m.delivery_state == "read" {
                break;
            }
            tokio::time::sleep(Duration::from_millis(40)).await;
        }
    })
    .await
    .expect("Alice updates delivery_state to read");

    // 5. Alice edits DM over NIP-17 -> Bob sees updated text + edited=true!
    alice_engine
        .edit_or_redact_message(
            &alice.account_id,
            &dm.conversation_id,
            &alice_msg_id,
            Some("Edited resilient DM"),
        )
        .await
        .unwrap();

    tokio::time::timeout(Duration::from_secs(6), async {
        loop {
            let m = bob_engine
                .store
                .get_message(&bob.account_id, &bob_msg_id)
                .unwrap();
            if m.edited && m.decrypted_body.as_deref() == Some("Edited resilient DM") {
                break;
            }
            tokio::time::sleep(Duration::from_millis(40)).await;
        }
    })
    .await
    .expect("Bob receives NIP-17 edit");
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn v4_mesh_cross_plane_sender_id_mutations_and_attachment_wipe() {
    let alice_engine = RelayChatEngine::open(None).unwrap();
    let bob_engine = RelayChatEngine::open(None).unwrap();

    // Create accounts with BOTH Nostr AND Mesh keys enabled to test the cross-plane sender_id fix!
    let alice = alice_engine
        .store
        .create_nostr_account(Some("AliceDual"), EndpointConfig::default())
        .unwrap();
    let bob = bob_engine
        .store
        .create_nostr_account(Some("BobDual"), EndpointConfig::default())
        .unwrap();
    let alice_fp = alice.mesh_fingerprint.clone();
    let bob_fp = bob.mesh_fingerprint.clone();

    // Exchange RelayMesh announcements
    let (ann_a_pkt, _) = alice_engine
        .mesh
        .build_announce_beacon(&alice_engine.store, &alice.account_id)
        .unwrap();
    let (ann_b_pkt, _) = bob_engine
        .mesh
        .build_announce_beacon(&bob_engine.store, &bob.account_id)
        .unwrap();
    alice_engine
        .mesh
        .ingest_packet(&alice_engine.store, &alice.account_id, &ann_b_pkt)
        .unwrap();
    bob_engine
        .mesh
        .ingest_packet(&bob_engine.store, &bob.account_id, &ann_a_pkt)
        .unwrap();

    // Send private Noise DM from Alice -> Bob (auto-initiates Noise_XX msg1 -> msg2 -> msg3 + ciphertext)
    let (alice_dm_msg, frames1) = alice_engine
        .mesh
        .send_private_direct_message(
            &alice_engine.store,
            &alice.account_id,
            &bob_fp,
            "mesh-dm-1",
            "Secret Mesh Plan",
            None,
            None,
        )
        .unwrap();
    for f1 in &frames1 {
        let out = bob_engine
            .mesh
            .ingest_packet(&bob_engine.store, &bob.account_id, f1)
            .unwrap();
        if let relaychat_nostr::mesh::MeshIngestOutcome::HandshakeProgress {
            outbound_frames: bob_reply_frames,
            ..
        } = out
        {
            for f2 in &bob_reply_frames {
                let alice_out = alice_engine
                    .mesh
                    .ingest_packet(&alice_engine.store, &alice.account_id, f2)
                    .unwrap();
                if let relaychat_nostr::mesh::MeshIngestOutcome::HandshakeProgress {
                    outbound_frames: alice_fin_frames,
                    ..
                } = alice_out
                {
                    for f3 in &alice_fin_frames {
                        bob_engine
                            .mesh
                            .ingest_packet(&bob_engine.store, &bob.account_id, f3)
                            .unwrap();
                    }
                }
            }
        }
    }

    let bob_convs = bob_engine
        .store
        .list_conversations(&bob.account_id, false)
        .unwrap();
    let bob_dm = bob_convs
        .iter()
        .find(|c| c.plane == "relaymesh" && c.external_id == alice_fp)
        .unwrap();
    let bob_msgs = bob_engine
        .timeline_page(&bob.account_id, &bob_dm.conversation_id, None, 20)
        .unwrap()
        .items;
    let bob_dm_msg = &bob_msgs[0];
    assert_eq!(bob_dm_msg.sender_external_id, alice_fp);

    // Clear any earlier GATT queue frames before testing engine.edit_or_redact_message -> BLE GATT frames -> Bob!
    let _ = alice_engine.mesh.drain_outbound_gatt_frames();

    // Alice edits her Mesh DM via engine.edit_or_redact_message (previously failed because acct had nostr_public_key!)
    let _edited_op = alice_engine
        .edit_or_redact_message(
            &alice.account_id,
            &alice_dm_msg.conversation_id,
            &alice_dm_msg.message_id,
            Some("Updated Secret Mesh Plan"),
        )
        .await
        .unwrap();
    let edited_alice = alice_engine
        .store
        .get_message(&alice.account_id, &alice_dm_msg.message_id)
        .unwrap();
    assert!(edited_alice.edited);

    // Deliver the exact BLE GATT frames emitted by engine.edit_or_redact_message into Bob's engine!
    let edit_gatt_frames = alice_engine.mesh.drain_outbound_gatt_frames();
    assert!(
        !edit_gatt_frames.is_empty(),
        "edit_or_redact_message on relaymesh must enqueue outbound BLE GATT frames"
    );
    for gf in &edit_gatt_frames {
        bob_engine
            .ingest_mesh_frame(&bob.account_id, 1, gf)
            .await
            .unwrap();
    }
    let refreshed_bob = bob_engine
        .store
        .get_message(&bob.account_id, &bob_dm_msg.message_id)
        .unwrap();
    assert!(refreshed_bob.edited);
    assert_eq!(
        refreshed_bob.decrypted_body.as_deref(),
        Some("Updated Secret Mesh Plan")
    );

    // Verify attachment redaction wipes decrypted local cache file on disk
    let (_voice_op, att) = alice_engine
        .send_voice_note(
            &alice.account_id,
            &alice_dm_msg.conversation_id,
            "mesh-voice-1",
            Some(vec![0u8; 640]),
            16_000,
            20,
        )
        .await
        .unwrap();
    let cache_file = std::env::temp_dir().join(format!("relaychat_wipe_{}.wav", Uuid::new_v4()));
    std::fs::write(&cache_file, b"decrypted-audio").unwrap();
    alice_engine
        .store
        .update_attachment_downloaded(
            &alice.account_id,
            &att.attachment_id,
            cache_file.to_str().unwrap(),
        )
        .unwrap();
    assert!(cache_file.exists());

    let page_after_voice = alice_engine
        .timeline_page(&alice.account_id, &alice_dm_msg.conversation_id, None, 20)
        .unwrap();
    let voice_msg = page_after_voice
        .items
        .iter()
        .find(|m| m.client_id.as_deref() == Some("mesh-voice-1"))
        .unwrap();
    alice_engine
        .edit_or_redact_message(
            &alice.account_id,
            &alice_dm_msg.conversation_id,
            &voice_msg.message_id,
            None,
        )
        .await
        .unwrap();
    assert!(
        !cache_file.exists(),
        "redacting an attachment message must unlink its local decrypted cache file"
    );
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn v4_aux_401_auto_refresh_locale_normalization_wake_push_and_nip05_ssrf() {
    // 1. NIP-05 SSRF & path-injection rejections
    for bad in [
        "alice@169.254.169.254",
        "alice@10.0.0.1",
        "alice@192.168.1.1",
        "alice@evil.example/admin?x=1",
        "alice@localhost",
    ] {
        let err = verify_nip05_identifier(bad, None, false).await.unwrap_err();
        assert_eq!(err, EngineError::InvalidRequest, "must block {bad}");
    }

    // 2. Mock Auxiliary HTTP server testing:
    //    - GET /v1/relays/bootstrap
    //    - 401 -> POST /v1/sessions/refresh preserving device_id -> retry PUT /v1/preferences with normalized locale ("zh-Hans" -> "zh-CN")
    //    - POST /v1/push/wake with NIP-98 Authorization header
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let addr = listener.local_addr().unwrap();
    let base_url = format!("http://{addr}");
    let put_attempts = Arc::new(AtomicUsize::new(0));
    let put_counter = put_attempts.clone();

    let server_task = tokio::spawn(async move {
        loop {
            let Ok((mut stream, _)) = listener.accept().await else {
                break;
            };
            let counter = put_counter.clone();
            tokio::spawn(async move {
                let mut buf = vec![0u8; 16384];
                let Ok(n) = stream.read(&mut buf).await else {
                    return;
                };
                if n == 0 {
                    return;
                }
                let req = String::from_utf8_lossy(&buf[..n]);
                let first_line = req.lines().next().unwrap_or("");
                let body_part = req.split("\r\n\r\n").nth(1).unwrap_or("");

                let (status, resp_json) = if first_line.starts_with("GET /v1/relays/bootstrap ") {
                    ("200 OK", json!({"relays": ["wss://bootstrap.v4.example"]}))
                } else if first_line.starts_with("POST /v1/sessions/refresh ") {
                    // Deliberately omit device_id to verify client preserves prior device_id!
                    (
                        "200 OK",
                        json!({
                            "session_id": "sess-new",
                            "access_token": "fresh-access-token",
                            "refresh_token": "fresh-refresh-token",
                            "token_type": "Bearer",
                            "expires_in": 900,
                            "refresh_expires_in": 86400
                        }),
                    )
                } else if first_line.starts_with("PUT /v1/preferences ") {
                    let attempt = counter.fetch_add(1, Ordering::SeqCst);
                    if attempt == 0 {
                        (
                            "401 Unauthorized",
                            json!({"error": {"code": "unauthorized"}}),
                        )
                    } else {
                        assert!(
                            req.contains("Bearer fresh-access-token"),
                            "retry must use refreshed token"
                        );
                        let parsed: Value = serde_json::from_str(body_part).unwrap();
                        assert_eq!(
                            parsed["locale"], "zh-CN",
                            "zh-Hans must normalize to zh-CN for server allowlist"
                        );
                        (
                            "200 OK",
                            json!({
                                "revision": 2,
                                "updated_at": "2026-04-20T00:00:00Z",
                                "preferences": parsed
                            }),
                        )
                    }
                } else if first_line.starts_with("POST /v1/push/wake ") {
                    assert!(
                        req.to_ascii_lowercase().contains("authorization: nostr "),
                        "wake push must carry NIP-98 header"
                    );
                    ("202 Accepted", json!({"accepted": true, "queued": 1}))
                } else {
                    ("404 Not Found", json!({"error": "not_found"}))
                };

                let body_str = resp_json.to_string();
                let http_resp = format!(
                    "HTTP/1.1 {status}\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body_str}",
                    body_str.len()
                );
                let _ = stream.write_all(http_resp.as_bytes()).await;
            });
        }
    });

    let boot = fetch_bootstrap_relays(&base_url).await.unwrap();
    assert_eq!(boot["relays"][0], "wss://bootstrap.v4.example");

    let data_dir = std::env::temp_dir().join(format!("rc-aux-v4-{}", Uuid::new_v4()));
    std::fs::create_dir_all(&data_dir).unwrap();
    let open_res = ffi_ok(json!({
        "command": "engine_open",
        "data_dir": data_dir.to_string_lossy(),
    }))
    .await;
    let handle = open_res["engine_handle"].as_u64().unwrap();

    let acct = ffi_ok(json!({
        "command": "accounts_create_nostr",
        "engine_handle": handle,
        "display_name": "AuxUser",
        "endpoints": {
            "relays": [],
            "dm_relays": [],
            "blossom_url": "",
            "service_url": base_url,
            "call_url": ""
        }
    }))
    .await;
    let account_id = acct["account_id"].as_str().unwrap().to_owned();
    let generation = acct["session_generation"].as_u64().unwrap();

    // Test FFI outbox_flush & services_wake_push directly through FFI bridge!
    let f_out = ffi_ok(json!({
        "command": "outbox_flush",
        "engine_handle": handle,
        "account_id": account_id,
        "session_generation": generation,
    }))
    .await;
    assert_eq!(f_out["flushed"], 0);

    let peer_pk = Keys::generate().public_key().to_hex();
    let w_out = ffi_ok(json!({
        "command": "services_wake_push",
        "engine_handle": handle,
        "account_id": account_id,
        "session_generation": generation,
        "recipients": [peer_pk],
        "reason": "call",
    }))
    .await;
    assert_eq!(w_out["accepted"], true);

    ffi_ok(json!({
        "command": "engine_close",
        "engine_handle": handle,
    }))
    .await;

    let eng = RelayChatEngine::open(Some(&data_dir)).unwrap();
    eng.store
        .put_setting(
            &account_id,
            "aux.session",
            &json!({
                "session_id": "sess-stale",
                "device_id": "dev-preserved-123",
                "access_token": "expired-token",
                "refresh_token": "valid-refresh-token-0123456789abcdef0123456789abcdef"
            })
            .to_string(),
        )
        .unwrap();

    let put_res = eng
        .aux_put_preferences(
            &account_id,
            1,
            &json!({"locale": "zh-Hans", "theme": "dark", "push_preview": "count", "custom_flag": true}),
        )
        .await
        .unwrap();
    assert_eq!(put_res["revision"], 2);
    assert_eq!(put_attempts.load(Ordering::SeqCst), 2);

    let saved_sess: Value = serde_json::from_str(
        &eng.store
            .get_setting(&account_id, "aux.session")
            .unwrap()
            .unwrap(),
    )
    .unwrap();
    assert_eq!(saved_sess["device_id"], "dev-preserved-123");
    assert_eq!(saved_sess["access_token"], "fresh-access-token");

    server_task.abort();
}
