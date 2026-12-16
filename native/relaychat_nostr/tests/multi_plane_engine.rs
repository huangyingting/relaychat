#[allow(dead_code)]
mod support;

use std::fs;
use std::time::Duration;

use base64::Engine;
use base64::engine::general_purpose::STANDARD as BASE64_STD;
use relaychat_nostr::RelayChatEngine;
use relaychat_nostr::ffi::request_json;
use relaychat_nostr::mesh::MeshSubsystem;
use relaychat_nostr::store::EndpointConfig;
use serde_json::{Value, json};
use support::Relay;
use uuid::Uuid;

fn ffi_call(payload: Value) -> Value {
    let raw = serde_json::to_vec(&payload).expect("serialize ffi payload");
    let out_str = request_json(&raw);
    serde_json::from_str(&out_str).expect("parse ffi response")
}

#[test]
fn encrypted_sqlite_vault_backup_restore_ttl_search_and_generation_guard() {
    let dir_a = std::env::temp_dir().join(format!("rc-vault-a-{}", Uuid::new_v4()));
    let dir_b = std::env::temp_dir().join(format!("rc-vault-b-{}", Uuid::new_v4()));
    fs::create_dir_all(&dir_a).unwrap();
    fs::create_dir_all(&dir_b).unwrap();

    // 1. Open engine via FFI and create a Nostr account + nearby channel message
    let open_res = ffi_call(json!({
        "command": "engine_open",
        "data_dir": dir_a.to_string_lossy()
    }));
    assert_eq!(open_res["ok"], true, "open failed: {open_res}");
    let handle_a = open_res["result"]["engine_handle"].as_u64().unwrap();

    let acct_res = ffi_call(json!({
        "command": "accounts_create_nostr",
        "engine_handle": handle_a,
        "display_name": "TopSecretAliceName",
        "endpoints": {
            "relays": [],
            "dm_relays": [],
            "blossom_url": "",
            "service_url": "",
            "call_url": ""
        }
    }));
    assert_eq!(acct_res["ok"], true);
    let account_id = acct_res["result"]["account_id"]
        .as_str()
        .unwrap()
        .to_owned();
    let npub = acct_res["result"]["npub"].as_str().unwrap().to_owned();
    let mesh_fp = acct_res["result"]["mesh_fingerprint"]
        .as_str()
        .unwrap()
        .to_owned();
    let session_gen = acct_res["result"]["session_generation"].as_u64().unwrap();

    // Create a NIP-17 DM conversation (queued offline without relays) with secret text
    let peer_acct = ffi_call(json!({
        "command": "accounts_create_nostr",
        "engine_handle": handle_a,
        "display_name": "PeerTemp"
    }));
    let peer_pk = peer_acct["result"]["nostr_public_key"]
        .as_str()
        .unwrap()
        .to_owned();

    let conv_res = ffi_call(json!({
        "command": "conversations_create",
        "engine_handle": handle_a,
        "account_id": account_id,
        "session_generation": session_gen,
        "plane": "nostr",
        "crypto_suite": "nip17",
        "kind": "direct",
        "title": "ClassifiedOperationTitle",
        "invitees": [peer_pk]
    }));
    assert_eq!(conv_res["ok"], true, "conv create: {conv_res}");
    let conv_id = conv_res["result"]["conversation_id"]
        .as_str()
        .unwrap()
        .to_owned();

    // Reject legacy NIP-04 strictly!
    let nip04_res = ffi_call(json!({
        "command": "conversations_create",
        "engine_handle": handle_a,
        "account_id": account_id,
        "plane": "nostr",
        "crypto_suite": "legacy_nip04",
        "kind": "direct",
        "title": "Legacy",
        "invitees": [peer_pk]
    }));
    assert_eq!(nip04_res["ok"], false);

    let secret_body = "UltraClassifiedPlaintextPayload_99182736";
    let send_res = ffi_call(json!({
        "command": "messages_send_text",
        "engine_handle": handle_a,
        "account_id": account_id,
        "session_generation": session_gen,
        "conversation_id": conv_id,
        "client_id": "cid-vault-1",
        "text": secret_body
    }));
    assert_eq!(send_res["ok"], true);

    // 2. Inspect ALL files in `dir_a` on disk (SQLite + WAL + SHM): ZERO plaintext leakage!
    let mut found_db = false;
    for entry in fs::read_dir(&dir_a).unwrap() {
        let path = entry.unwrap().path();
        if path.is_file() {
            if path
                .file_name()
                .is_some_and(|n| n == "relaychat_client.sqlite3")
            {
                found_db = true;
            }
            let raw_bytes = fs::read(&path).unwrap();
            let lossy = String::from_utf8_lossy(&raw_bytes);
            assert!(
                !lossy.contains(secret_body),
                "File {:?} leaked message plaintext!",
                path
            );
            assert!(
                !lossy.contains("TopSecretAliceName"),
                "File {:?} leaked display name!",
                path
            );
            assert!(
                !lossy.contains("ClassifiedOperationTitle"),
                "File {:?} leaked conversation title!",
                path
            );
        }
    }
    assert!(found_db, "relaychat_client.sqlite3 must exist on disk");

    // 3. Verify decrypted in-memory search works
    let search_res = ffi_call(json!({
        "command": "messages_search",
        "engine_handle": handle_a,
        "account_id": account_id,
        "query": "UltraClassifiedPlaintextPayload",
        "limit": 10
    }));
    assert_eq!(search_res["ok"], true);
    assert_eq!(search_res["result"].as_array().unwrap().len(), 1);

    // 4. Verify disappearing message TTL sweep purges expired ciphertext
    let engine_direct = RelayChatEngine::open(Some(&dir_a)).unwrap();
    let expired_msg = engine_direct
        .store
        .insert_or_get_message(
            &account_id,
            "nostr",
            &conv_id,
            None,
            Some("cid-expired"),
            acct_res["result"]["nostr_public_key"].as_str().unwrap(),
            "text",
            Some(&relaychat_nostr::store::MessageBodyEnvelope {
                text: "Ephemeral burn-after-reading secret".into(),
                reply_to: None,
                reactions: Default::default(),
                edited: false,
            }),
            "available",
            None,
            1_000,
            Some(2_000),
            "delivered",
        )
        .unwrap();
    let purged = engine_direct.store.sweep_expired(&account_id).unwrap();
    assert_eq!(purged, 1);
    assert!(
        engine_direct
            .store
            .get_message(&account_id, &expired_msg.message_id)
            .is_err(),
        "Expired message must be completely deleted from SQLite"
    );
    drop(engine_direct);

    // 5. Export Argon2id + NIP-49 backup & restore in fresh directory `dir_b`
    let backup_res = ffi_call(json!({
        "command": "accounts_backup",
        "engine_handle": handle_a,
        "account_id": account_id,
        "passphrase": "correct-horse-battery-staple"
    }));
    assert_eq!(backup_res["ok"], true);
    let bundle = backup_res["result"]["encrypted_bundle"]
        .as_str()
        .unwrap()
        .to_owned();
    let ncryptsec = backup_res["result"]["ncryptsec"]
        .as_str()
        .unwrap()
        .to_owned();
    assert!(ncryptsec.starts_with("ncryptsec1"));

    // Logout without erase bumps `session_generation` and invalidates stale generation!
    let logout_res = ffi_call(json!({
        "command": "accounts_logout",
        "engine_handle": handle_a,
        "account_id": account_id,
        "erase_local_data": false
    }));
    assert_eq!(logout_res["ok"], true);
    let stale_call = ffi_call(json!({
        "command": "conversations_list",
        "engine_handle": handle_a,
        "account_id": account_id,
        "session_generation": session_gen
    }));
    assert_eq!(stale_call["ok"], false);
    assert_eq!(stale_call["error"], "session_closed");

    let _ = ffi_call(json!({"command": "engine_close", "engine_handle": handle_a}));

    // Restore into clean `dir_b`
    let open_b = ffi_call(json!({
        "command": "engine_open",
        "data_dir": dir_b.to_string_lossy()
    }));
    let handle_b = open_b["result"]["engine_handle"].as_u64().unwrap();

    // Wrong passphrase must fail
    let wrong_restore = ffi_call(json!({
        "command": "accounts_restore",
        "engine_handle": handle_b,
        "passphrase": "wrong-password!!",
        "encrypted_bundle": bundle
    }));
    assert_eq!(wrong_restore["ok"], false);

    let ok_restore = ffi_call(json!({
        "command": "accounts_restore",
        "engine_handle": handle_b,
        "passphrase": "correct-horse-battery-staple",
        "encrypted_bundle": bundle
    }));
    assert_eq!(ok_restore["ok"], true);
    assert_eq!(ok_restore["result"]["npub"], npub);
    assert_eq!(ok_restore["result"]["mesh_fingerprint"], mesh_fp);

    let _ = ffi_call(json!({"command": "engine_close", "engine_handle": handle_b}));
    let _ = fs::remove_dir_all(&dir_a);
    let _ = fs::remove_dir_all(&dir_b);
}

#[tokio::test]
async fn nostr_nip17_dm_reactions_edit_redact_attachments_and_nip28_channels() {
    let relay = Relay::start().await;
    let endpoints = EndpointConfig {
        relays: vec![relay.url.clone()],
        dm_relays: vec![relay.url.clone()],
        blossom_url: String::new(), // uses local file:// encrypted staging when blossom_url is empty
        service_url: String::new(),
        call_url: String::new(),
    };

    let alice_engine = RelayChatEngine::open(None).unwrap();
    let bob_engine = RelayChatEngine::open(None).unwrap();

    let alice = alice_engine
        .store
        .create_nostr_account(Some("Alice"), endpoints.clone())
        .unwrap();
    let bob = bob_engine
        .store
        .create_nostr_account(Some("Bob"), endpoints.clone())
        .unwrap();

    alice_engine
        .activate_account(&alice.account_id)
        .await
        .unwrap();
    bob_engine.activate_account(&bob.account_id).await.unwrap();
    tokio::time::sleep(Duration::from_millis(80)).await;

    let alice_pk = alice.nostr_public_key.clone().unwrap();
    let bob_pk = bob.nostr_public_key.clone().unwrap();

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

    // 1. Send NIP-17 private DM
    let sent = alice_engine
        .send_text_in_conversation(
            &alice.account_id,
            &dm_conv.conversation_id,
            "dm-1",
            "Hello Bob over NIP-17!",
            None,
            None,
        )
        .await
        .unwrap();
    assert_eq!(sent.state, "accepted");

    // Wait for Bob's reactive BridgeEvent stream!
    let bob_conv_id = tokio::time::timeout(Duration::from_secs(5), async {
        loop {
            let convs = bob_engine
                .store
                .list_conversations(&bob.account_id, false)
                .unwrap();
            if let Some(c) = convs.iter().find(|c| c.external_id == alice_pk) {
                let page = bob_engine
                    .timeline_page(&bob.account_id, &c.conversation_id, None, 20)
                    .unwrap();
                if page
                    .items
                    .iter()
                    .any(|m| m.decrypted_body.as_deref() == Some("Hello Bob over NIP-17!"))
                {
                    return c.conversation_id.clone();
                }
            }
            let _ = bob_engine.wait_events(Some(&bob.account_id), 0, 100).await;
        }
    })
    .await
    .expect("Bob receives NIP-17 DM");

    // 2. Alice reacts (`🔥`), edits, and sends an AES-256-GCM encrypted kind-15 attachment!
    let alice_msg_id = sent.message_id.clone().unwrap();
    alice_engine
        .react_to_message(
            &alice.account_id,
            &dm_conv.conversation_id,
            &alice_msg_id,
            "🔥",
        )
        .await
        .unwrap();

    tokio::time::timeout(Duration::from_secs(5), async {
        loop {
            let page = bob_engine
                .timeline_page(&bob.account_id, &bob_conv_id, None, 20)
                .unwrap();
            if page.items.iter().any(|m| m.reactions.contains_key("🔥")) {
                break;
            }
            tokio::time::sleep(Duration::from_millis(40)).await;
        }
    })
    .await
    .expect("Bob receives NIP-17 reaction");

    alice_engine
        .edit_or_redact_message(
            &alice.account_id,
            &dm_conv.conversation_id,
            &alice_msg_id,
            Some("Edited NIP-17 text!"),
        )
        .await
        .unwrap();

    tokio::time::timeout(Duration::from_secs(5), async {
        loop {
            let page = bob_engine
                .timeline_page(&bob.account_id, &bob_conv_id, None, 20)
                .unwrap();
            if page
                .items
                .iter()
                .any(|m| m.edited && m.decrypted_body.as_deref() == Some("Edited NIP-17 text!"))
            {
                break;
            }
            tokio::time::sleep(Duration::from_millis(40)).await;
        }
    })
    .await
    .expect("Bob receives NIP-17 edit");

    // Send encrypted kind-15 file attachment
    let sample_file = std::env::temp_dir().join(format!("rc-att-{}.txt", Uuid::new_v4()));
    let plain_attachment = b"Confidential architectural blueprint payload v1";
    fs::write(&sample_file, plain_attachment).unwrap();

    let (att_op, _att_view) = alice_engine
        .send_encrypted_attachment(
            &alice.account_id,
            &dm_conv.conversation_id,
            "att-cid-1",
            &sample_file.to_string_lossy(),
            Some("text/plain"),
        )
        .await
        .unwrap();
    assert_eq!(att_op.state, "accepted");

    let bob_att_id = tokio::time::timeout(Duration::from_secs(5), async {
        loop {
            let page = bob_engine
                .timeline_page(&bob.account_id, &bob_conv_id, None, 20)
                .unwrap();
            if let Some(m) = page.items.iter().find(|m| !m.attachments.is_empty()) {
                return m.attachments[0].attachment_id.clone();
            }
            tokio::time::sleep(Duration::from_millis(40)).await;
        }
    })
    .await
    .expect("Bob receives kind-15 attachment rumor");

    let decrypted_att = bob_engine
        .download_attachment(&bob.account_id, &bob_att_id)
        .await
        .unwrap();
    assert_eq!(decrypted_att.state, "available");
    let on_disk = fs::read(decrypted_att.local_cache_path.unwrap()).unwrap();
    assert!(
        on_disk.starts_with(b"RCAT1"),
        "Cached attachments on disk must be encrypted with RCAT1 (Alert #4)"
    );
    assert_ne!(on_disk, plain_attachment);
    let downloaded_bytes = bob_engine
        .store
        .read_cached_attachment_bytes(&bob.account_id, &bob_att_id)
        .unwrap();
    assert_eq!(&*downloaded_bytes, plain_attachment);
    let _ = fs::remove_file(&sample_file);

    // 3. NIP-28 Public Channel (`kind 40` + `kind 42`)
    let chan = alice_engine
        .create_conversation(
            &alice.account_id,
            "nostr",
            "public",
            "channel",
            "#nostr-dev",
            &[],
        )
        .await
        .unwrap();
    alice_engine
        .send_text_in_conversation(
            &alice.account_id,
            &chan.conversation_id,
            "pub-1",
            "Public NIP-28 announcement!",
            None,
            None,
        )
        .await
        .unwrap();

    // Bob explicitly joins Alice's NIP-28 public channel (unjoined channels never auto-pollute Inbox, Round-3 #2)
    bob_engine
        .create_conversation(
            &bob.account_id,
            "nostr",
            "public",
            "channel",
            "#nostr-dev",
            std::slice::from_ref(&chan.external_id),
        )
        .await
        .unwrap();

    tokio::time::timeout(Duration::from_secs(5), async {
        loop {
            let convs = bob_engine
                .store
                .list_conversations(&bob.account_id, false)
                .unwrap();
            if let Some(c) = convs.iter().find(|c| c.external_id == chan.external_id) {
                let page = bob_engine
                    .timeline_page(&bob.account_id, &c.conversation_id, None, 20)
                    .unwrap();
                if page
                    .items
                    .iter()
                    .any(|m| m.decrypted_body.as_deref() == Some("Public NIP-28 announcement!"))
                {
                    break;
                }
            }
            tokio::time::sleep(Duration::from_millis(40)).await;
        }
    })
    .await
    .expect("Bob receives NIP-28 channel message");

    alice_engine.shutdown().await;
    bob_engine.shutdown().await;
}

#[tokio::test]
async fn marmot_openmls_three_party_group_chat_and_eviction_forward_secrecy() {
    let relay = Relay::start().await;
    let endpoints = EndpointConfig {
        relays: vec![relay.url.clone()],
        dm_relays: vec![relay.url.clone()],
        blossom_url: String::new(),
        service_url: String::new(),
        call_url: String::new(),
    };

    let alice_eng = RelayChatEngine::open(None).unwrap();
    let bob_eng = RelayChatEngine::open(None).unwrap();
    let charlie_eng = RelayChatEngine::open(None).unwrap();

    let alice = alice_eng
        .store
        .create_nostr_account(Some("Alice"), endpoints.clone())
        .unwrap();
    let bob = bob_eng
        .store
        .create_nostr_account(Some("Bob"), endpoints.clone())
        .unwrap();
    let charlie = charlie_eng
        .store
        .create_nostr_account(Some("Charlie"), endpoints.clone())
        .unwrap();

    alice_eng.activate_account(&alice.account_id).await.unwrap();
    bob_eng.activate_account(&bob.account_id).await.unwrap();
    charlie_eng
        .activate_account(&charlie.account_id)
        .await
        .unwrap();
    tokio::time::sleep(Duration::from_millis(80)).await;

    // Bob and Charlie publish OpenMLS KeyPackages (`kind 30443`)
    let (_, bob_kp) = bob_eng
        .publish_mls_key_package(&bob.account_id)
        .await
        .unwrap();
    let (_, charlie_kp) = charlie_eng
        .publish_mls_key_package(&charlie.account_id)
        .await
        .unwrap();

    // Bob and Charlie explicitly accept Alice as a contact before receiving MLS Welcomes (Round-3 #2)
    let alice_pk = alice.nostr_public_key.as_deref().unwrap();
    bob_eng
        .store
        .upsert_peer(
            &bob.account_id,
            "nostr",
            alice_pk,
            None,
            Some("Alice"),
            Some("pinned"),
        )
        .unwrap();
    charlie_eng
        .store
        .upsert_peer(
            &charlie.account_id,
            "nostr",
            alice_pk,
            None,
            Some("Alice"),
            Some("pinned"),
        )
        .unwrap();

    // Alice creates a 3-party Marmot OpenMLS group inviting Bob and Charlie!
    let group_conv = alice_eng
        .create_conversation(
            &alice.account_id,
            "marmot",
            "marmot",
            "group",
            "Core Security Team",
            &[bob_kp, charlie_kp],
        )
        .await
        .unwrap();
    assert_eq!(group_conv.plane, "marmot");
    assert_eq!(group_conv.mls_epoch, Some(1));

    // Wait for Bob and Charlie to automatically join via NIP-59 `kind 444` Welcome!
    let (bob_group_id, charlie_group_id) = tokio::time::timeout(Duration::from_secs(5), async {
        loop {
            let bc = bob_eng
                .store
                .list_conversations(&bob.account_id, false)
                .unwrap();
            let cc = charlie_eng
                .store
                .list_conversations(&charlie.account_id, false)
                .unwrap();
            if let (Some(b), Some(c)) = (
                bc.iter().find(|x| x.plane == "marmot"),
                cc.iter().find(|x| x.plane == "marmot"),
            ) {
                return (b.conversation_id.clone(), c.conversation_id.clone());
            }
            tokio::time::sleep(Duration::from_millis(40)).await;
        }
    })
    .await
    .expect("Bob and Charlie joined Marmot group via Welcome");

    // Alice sends encrypted group message in Epoch 1
    alice_eng
        .send_text_in_conversation(
            &alice.account_id,
            &group_conv.conversation_id,
            "mls-msg-1",
            "Epoch 1 hello to Bob and Charlie!",
            None,
            None,
        )
        .await
        .unwrap();

    tokio::time::timeout(Duration::from_secs(5), async {
        loop {
            let bp = bob_eng
                .timeline_page(&bob.account_id, &bob_group_id, None, 20)
                .unwrap();
            let cp = charlie_eng
                .timeline_page(&charlie.account_id, &charlie_group_id, None, 20)
                .unwrap();
            if bp
                .items
                .iter()
                .any(|m| m.decrypted_body.as_deref() == Some("Epoch 1 hello to Bob and Charlie!"))
                && cp.items.iter().any(|m| {
                    m.decrypted_body.as_deref() == Some("Epoch 1 hello to Bob and Charlie!")
                })
            {
                break;
            }
            tokio::time::sleep(Duration::from_millis(40)).await;
        }
    })
    .await
    .expect("Both Bob and Charlie decrypted Epoch 1 message");

    // Now Alice removes Charlie! Group ratchets to Epoch 2 (`StagedCommit` published over `kind 445`)
    let charlie_pk = charlie.nostr_public_key.clone().unwrap();
    alice_eng
        .modify_marmot_membership(
            &alice.account_id,
            &group_conv.conversation_id,
            "remove",
            &charlie_pk,
        )
        .await
        .unwrap();

    // Wait for Bob to merge the Commit and advance to Epoch 2
    tokio::time::timeout(Duration::from_secs(5), async {
        loop {
            let b_conv = bob_eng
                .store
                .get_conversation(&bob.account_id, &bob_group_id)
                .unwrap();
            if b_conv.mls_epoch.unwrap_or(0) >= 2 {
                break;
            }
            tokio::time::sleep(Duration::from_millis(40)).await;
        }
    })
    .await
    .expect("Bob ratcheted to Epoch 2");

    // Alice sends post-eviction secret in Epoch 2: Bob MUST decrypt it, Charlie MUST NOT!
    let post_removal_secret = "Epoch 2 secret AFTER Charlie eviction";
    alice_eng
        .send_text_in_conversation(
            &alice.account_id,
            &group_conv.conversation_id,
            "mls-msg-2",
            post_removal_secret,
            None,
            None,
        )
        .await
        .unwrap();

    tokio::time::timeout(Duration::from_secs(5), async {
        loop {
            let bp = bob_eng
                .timeline_page(&bob.account_id, &bob_group_id, None, 20)
                .unwrap();
            if bp
                .items
                .iter()
                .any(|m| m.decrypted_body.as_deref() == Some(post_removal_secret))
            {
                break;
            }
            tokio::time::sleep(Duration::from_millis(40)).await;
        }
    })
    .await
    .expect("Bob decrypted Epoch 2 secret");

    tokio::time::sleep(Duration::from_millis(200)).await;
    let charlie_after = charlie_eng
        .timeline_page(&charlie.account_id, &charlie_group_id, None, 20)
        .unwrap();
    assert!(
        !charlie_after
            .items
            .iter()
            .any(|m| m.decrypted_body.as_deref() == Some(post_removal_secret)),
        "Evicted member Charlie must NOT decrypt post-removal MLS messages!"
    );

    alice_eng.shutdown().await;
    bob_eng.shutdown().await;
    charlie_eng.shutdown().await;
}

#[tokio::test]
async fn relaymesh_v1_multihop_noise_xx_dm_qr_verification_couriers_and_bitchat() {
    let node_a = RelayChatEngine::open(None).unwrap();
    let node_b = RelayChatEngine::open(None).unwrap();
    let node_c = RelayChatEngine::open(None).unwrap();

    let acct_a = node_a
        .store
        .create_local_account(Some("MeshNodeA"))
        .unwrap();
    let acct_b = node_b
        .store
        .create_local_account(Some("MeshNodeB"))
        .unwrap();
    let acct_c = node_c
        .store
        .create_local_account(Some("MeshNodeC"))
        .unwrap();

    // Start B first, then connect A <-> B and C <-> B (so A and C are 2 hops apart via B!)
    let status_b = node_b
        .start_mesh(&acct_b.account_id, "emergency", &[])
        .await
        .unwrap();
    let addr_b = status_b.local_udp_addr.unwrap();

    let status_a = node_a
        .start_mesh(
            &acct_a.account_id,
            "balanced",
            std::slice::from_ref(&addr_b),
        )
        .await
        .unwrap();
    let status_c = node_c
        .start_mesh(
            &acct_c.account_id,
            "balanced",
            std::slice::from_ref(&addr_b),
        )
        .await
        .unwrap();
    assert!(status_a.enabled && status_c.enabled);
    tokio::time::sleep(Duration::from_millis(120)).await;

    // 1. Multi-hop Ed25519-signed `RelayMesh v1` public channel (`A -> B -> C`)
    let chan_a = node_a
        .create_conversation(
            &acct_a.account_id,
            "relaymesh",
            "public",
            "channel",
            "#camp-emergency",
            &[],
        )
        .await
        .unwrap();
    node_a
        .send_text_in_conversation(
            &acct_a.account_id,
            &chan_a.conversation_id,
            "mesh-pub-1",
            "Multi-hop beacon from Node A to Node C!",
            None,
            None,
        )
        .await
        .unwrap();

    tokio::time::timeout(Duration::from_secs(5), async {
        loop {
            let convs_c = node_c
                .store
                .list_conversations(&acct_c.account_id, false)
                .unwrap();
            if let Some(cc) = convs_c
                .iter()
                .find(|c| c.external_id == "channel:camp-emergency")
            {
                let page = node_c
                    .timeline_page(&acct_c.account_id, &cc.conversation_id, None, 20)
                    .unwrap();
                if page.items.iter().any(|m| {
                    m.decrypted_body.as_deref() == Some("Multi-hop beacon from Node A to Node C!")
                }) {
                    break;
                }
            }
            tokio::time::sleep(Duration::from_millis(40)).await;
        }
    })
    .await
    .expect("Node C received 2-hop Ed25519-authenticated RelayMesh channel message via Node B");

    // 2. Private E2EE 1:1 DM over Snow `Noise_XX_25519_ChaChaPoly_SHA256` (`A <-> B`) + Noise ACK!
    let dm_ab = node_a
        .create_conversation(
            &acct_a.account_id,
            "relaymesh",
            "noise",
            "direct",
            "MeshNodeB",
            std::slice::from_ref(&acct_b.mesh_fingerprint),
        )
        .await
        .unwrap();
    let dm_op = node_a
        .send_text_in_conversation(
            &acct_a.account_id,
            &dm_ab.conversation_id,
            "noise-dm-1",
            "Private Noise XX offline message!",
            None,
            None,
        )
        .await
        .unwrap();
    let dm_msg_id = dm_op.message_id.unwrap();

    // Wait for B to complete the 3-step Noise XX handshake, decrypt the message, AND send back an authenticated Noise ACK so A's message becomes `delivered`!
    tokio::time::timeout(Duration::from_secs(5), async {
        loop {
            let convs_b = node_b
                .store
                .list_conversations(&acct_b.account_id, false)
                .unwrap();
            let b_got = convs_b
                .iter()
                .find(|c| c.plane == "relaymesh" && c.crypto_suite == "noise")
                .is_some_and(|c| {
                    node_b
                        .timeline_page(&acct_b.account_id, &c.conversation_id, None, 20)
                        .unwrap()
                        .items
                        .iter()
                        .any(|m| {
                            m.decrypted_body.as_deref() == Some("Private Noise XX offline message!")
                        })
                });
            let a_msg = node_a
                .store
                .get_message(&acct_a.account_id, &dm_msg_id)
                .unwrap();
            if b_got && a_msg.delivery_state == "delivered" {
                break;
            }
            tokio::time::sleep(Duration::from_millis(40)).await;
        }
    })
    .await
    .expect("Noise XX handshake + E2EE private message + Noise delivery ACK succeeded");

    // 3. QR Out-of-Band Verification (`verified` trust upgrade)
    let qr_b = node_b
        .mesh
        .generate_qr_proof(&node_b.store, &acct_b.account_id, false)
        .unwrap();
    let verified_peer = node_a
        .mesh
        .verify_qr_proof(&node_a.store, &acct_a.account_id, &qr_b, false)
        .unwrap();
    assert_eq!(verified_peer.trust, "verified");

    // 4. GATT 8-byte MTU Fragmentation & Reassembly Stress Test (4KB payload across 244-byte GATT slices)
    let large_payload = vec![0x5Au8; 3200];
    let gatt_frames = MeshSubsystem::fragment_gatt_packet(&large_payload, 42, 180).unwrap();
    assert!(gatt_frames.len() >= 18);
    // Feed out-of-order into `MeshSubsystem::push_gatt_frame`!
    let mut reassembled = None;
    for frame in gatt_frames.into_iter().rev() {
        assert!(frame.len() <= 180);
        if let Some(full) = node_a.mesh.push_gatt_frame(777, &frame).unwrap() {
            reassembled = Some(full);
        }
    }
    assert_eq!(reassembled.unwrap(), large_payload);

    // 5. `BitChat` (`<= 255` byte `BCM1` frame) Public Compatibility Plane
    let bc_conv = node_a
        .create_conversation(
            &acct_a.account_id,
            "bitchat",
            "public",
            "channel",
            "BitChat Public Mesh",
            &[],
        )
        .await
        .unwrap();
    node_a
        .send_text_in_conversation(
            &acct_a.account_id,
            &bc_conv.conversation_id,
            "bc-1",
            "Hello BitChat 255B!",
            None,
            None,
        )
        .await
        .unwrap();

    // Verify GATT outbound queue has a <= 255-byte BCM1 frame
    let drained_b64 = node_a.drain_gatt_frames_b64();
    let bcm_frame = drained_b64
        .iter()
        .map(|b| BASE64_STD.decode(b).unwrap())
        .find(|raw| raw.starts_with(b"BCM1"))
        .expect("BCM1 frame queued");
    assert!(bcm_frame.len() <= 255);

    tokio::time::timeout(Duration::from_secs(5), async {
        loop {
            let convs_b = node_b
                .store
                .list_conversations(&acct_b.account_id, false)
                .unwrap();
            if let Some(bc) = convs_b.iter().find(|c| c.plane == "bitchat") {
                let page = node_b
                    .timeline_page(&acct_b.account_id, &bc.conversation_id, None, 20)
                    .unwrap();
                if page
                    .items
                    .iter()
                    .any(|m| m.decrypted_body.as_deref() == Some("Hello BitChat 255B!"))
                {
                    break;
                }
            }
            tokio::time::sleep(Duration::from_millis(40)).await;
        }
    })
    .await
    .expect("Node B received BitChat compatibility broadcast");

    // Oversized BitChat text (>255B frame) MUST be rejected with PayloadTooLarge
    let huge = "X".repeat(300);
    let err = node_a
        .send_text_in_conversation(
            &acct_a.account_id,
            &bc_conv.conversation_id,
            "bc-huge",
            &huge,
            None,
            None,
        )
        .await
        .unwrap_err();
    assert_eq!(err, relaychat_nostr::EngineError::PayloadTooLarge);

    node_a.shutdown().await;
    node_b.shutdown().await;
    node_c.shutdown().await;
}

#[tokio::test]
async fn mobile_power_event_bus_close_wakes_immediately_and_adaptive_expiry_query() {
    let engine = RelayChatEngine::open(None).unwrap();
    let acct = engine
        .store
        .create_local_account(Some("PowerNode"))
        .unwrap();

    // No expiring items -> adaptive sweeper can sleep the full 60s interval.
    assert_eq!(engine.store.next_expiry_ms(&acct.account_id), None);

    let conv = engine
        .create_conversation(
            &acct.account_id,
            "relaymesh",
            "public",
            "channel",
            "#power-ttl",
            &[],
        )
        .await
        .unwrap();
    engine
        .send_text_in_conversation(
            &acct.account_id,
            &conv.conversation_id,
            "ttl-probe-1",
            "Disappearing message",
            None,
            Some(30_000),
        )
        .await
        .unwrap();
    assert!(
        engine.store.next_expiry_ms(&acct.account_id).is_some(),
        "Adaptive sweeper must detect pending disappearing message expiry"
    );

    // Verify Nostr runtime background suspend & resume (#56).
    let relay = Relay::start().await;
    let nostr_acct = engine
        .store
        .create_nostr_account(
            Some("PowerNostr"),
            EndpointConfig {
                relays: vec![relay.url.clone()],
                dm_relays: vec![relay.url.clone()],
                blossom_url: String::new(),
                service_url: String::new(),
                call_url: String::new(),
            },
        )
        .unwrap();
    engine
        .activate_account(&nostr_acct.account_id)
        .await
        .unwrap();
    assert_eq!(engine.active_nostr_runtime_count().await, 1);
    assert_eq!(engine.set_power_state(true).await, 1);
    assert_eq!(engine.active_nostr_runtime_count().await, 0);
    // Background SQLite WAL compaction & memory shrink must succeed cleanly.
    engine.store.compact_for_background().unwrap();
    assert_eq!(engine.set_power_state(false).await, 1);
    assert_eq!(engine.active_nostr_runtime_count().await, 1);

    // A 25s background wait_events call must wake immediately (<500ms) on shutdown().
    let waiter_engine = engine.clone();
    let aid = acct.account_id.clone();
    let start = std::time::Instant::now();
    let waiter =
        tokio::spawn(async move { waiter_engine.wait_events(Some(&aid), 999_999, 25_000).await });
    tokio::time::sleep(Duration::from_millis(40)).await;
    engine.shutdown().await;
    let _ = waiter.await.unwrap();
    assert!(
        start.elapsed() < Duration::from_millis(500),
        "shutdown() must wake long-sleeping event waiters immediately, took {:?}",
        start.elapsed()
    );
}
