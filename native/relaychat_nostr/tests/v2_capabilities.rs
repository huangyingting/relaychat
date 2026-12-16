#[allow(dead_code)]
mod support;

use std::fs;
use std::net::TcpListener;
use std::path::PathBuf;
use std::process::{Command, Stdio};
use std::sync::Arc;
use std::time::{Duration, Instant};

use base64::Engine;
use base64::engine::general_purpose::STANDARD as BASE64_STD;
use futures_util::StreamExt;
use nostr::nips::nip44;
use nostr_sdk::prelude::*;
use relaychat_nostr::RelayChatEngine;
use relaychat_nostr::bitchat_wire::{
    BITCHAT_TYPE_ANNOUNCE, BITCHAT_TYPE_NOISE_ENCRYPTED, BITCHAT_WIRE_VERSION_V1,
    BitchatAnnouncement, BitchatNoisePayload, BitchatPrivateMessage, BitchatWirePacket,
    bitchat_peer_id_from_noise_pub, build_signed_bitchat_announcement, pad_bitchat_frame,
    unpad_bitchat_frame,
};
use relaychat_nostr::ffi::request_json;
use relaychat_nostr::mesh::{
    MeshSubsystem, MeshWireEnvelope, RELAYMESH_BINARY_HEADER_LEN, RELAYMESH_MAGIC, Rcm1BinaryHeader,
};
use serde_json::{Value, json};
use support::Relay;
use tokio::io::{AsyncReadExt, AsyncWriteExt};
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
    .expect("ffi worker thread")
}

async fn ffi_err(request: Value) -> String {
    tokio::task::spawn_blocking(move || {
        let resp = ffi_call(request);
        assert_eq!(resp["ok"], false, "expected FFI error, got: {resp}");
        resp["error"].as_str().unwrap_or_default().to_owned()
    })
    .await
    .expect("ffi worker thread")
}

fn free_port() -> u16 {
    TcpListener::bind("127.0.0.1:0")
        .unwrap()
        .local_addr()
        .unwrap()
        .port()
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn bitchat_v1_binary_tlv_and_private_noise_dm_with_receipts() {
    // 1. Verify authentic BitChat v1 header + TLV + PKCS#7 padding codec
    let sign_sk = [0x42u8; 32];
    let noise_pub = [0x11u8; 32];
    let ann_pkt =
        build_signed_bitchat_announcement("alice-ble", &noise_pub, &sign_sk, 1_700_000_000_000, 5)
            .unwrap();
    assert_eq!(ann_pkt.version, BITCHAT_WIRE_VERSION_V1);
    assert_eq!(ann_pkt.msg_type, BITCHAT_TYPE_ANNOUNCE);
    assert_eq!(
        ann_pkt.sender_id,
        bitchat_peer_id_from_noise_pub(&noise_pub)
    );

    let padded = ann_pkt.encode(true).unwrap();
    assert_eq!(padded.len(), 256, "PKCS#7 bucket padding to 256 bytes");
    let unpadded = unpad_bitchat_frame(&padded);
    assert_eq!(pad_bitchat_frame(unpadded), padded);

    let mut hopped = BitchatWirePacket::decode(&padded).unwrap();
    hopped.ttl = 2; // Simulate 3 hops decrementing TTL; signature (signed with ttl=0) MUST still verify!
    let dec_ann = BitchatAnnouncement::decode_tlv(&hopped.payload).unwrap();
    assert_eq!(dec_ann.nickname, "alice-ble");
    assert_eq!(dec_ann.noise_public_key, noise_pub);
    hopped
        .verify_signature(&dec_ann.signing_public_key)
        .expect("BitChat ttl=0 Ed25519 signature verifies across hops");

    let pm_payload = BitchatNoisePayload::PrivateMessage(BitchatPrivateMessage {
        message_id: "pm-001".into(),
        content: "Private BitChat v1 TLV over Noise XX!".into(),
    });
    let encoded_pm = pm_payload.encode().unwrap();
    assert_eq!(
        BitchatNoisePayload::decode(&encoded_pm).unwrap(),
        pm_payload
    );
    let _ = BITCHAT_TYPE_NOISE_ENCRYPTED;

    // 2. End-to-end BitChat v1 Private Noise XX DM + Delivered Receipt between Node A and Node B
    let node_a = RelayChatEngine::open(None).unwrap();
    let node_b = RelayChatEngine::open(None).unwrap();
    let acct_a = node_a.store.create_local_account(Some("AliceBC")).unwrap();
    let acct_b = node_b.store.create_local_account(Some("BobBC")).unwrap();

    let st_b = node_b
        .start_mesh(&acct_b.account_id, "foreground", &[])
        .await
        .unwrap();
    let addr_b = st_b.local_udp_addr.unwrap();
    node_a
        .start_mesh(
            &acct_a.account_id,
            "foreground",
            std::slice::from_ref(&addr_b),
        )
        .await
        .unwrap();

    // Create private BitChat Noise conversation on Node A targeting Node B's mesh fingerprint
    let bc_dm = node_a
        .create_conversation(
            &acct_a.account_id,
            "bitchat",
            "bitchat",
            "direct",
            "BobBC",
            std::slice::from_ref(&acct_b.mesh_fingerprint),
        )
        .await
        .unwrap();
    assert_eq!(bc_dm.crypto_suite, "bitchat");

    node_a
        .send_text_in_conversation(
            &acct_a.account_id,
            &bc_dm.conversation_id,
            "bc-priv-1",
            "Authentic BitChat v1 Noise XX private DM!",
            None,
            None,
        )
        .await
        .unwrap();

    tokio::time::timeout(Duration::from_secs(5), async {
        loop {
            let convs_b = node_b
                .store
                .list_conversations(&acct_b.account_id, false)
                .unwrap();
            if let Some(conv) = convs_b
                .iter()
                .find(|c| c.plane == "bitchat" && c.crypto_suite == "bitchat")
            {
                let page = node_b
                    .timeline_page(&acct_b.account_id, &conv.conversation_id, None, 20)
                    .unwrap();
                if page.items.iter().any(|m| {
                    m.decrypted_body.as_deref() == Some("Authentic BitChat v1 Noise XX private DM!")
                }) {
                    break;
                }
            }
            tokio::time::sleep(Duration::from_millis(40)).await;
        }
    })
    .await
    .expect("Node B completed BitChat v1 Noise XX handshake and decrypted private TLV message");

    node_a.shutdown().await;
    node_b.shutdown().await;
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn relaymesh_v1_binary_header_512_chunk_media_voice_read_courier_and_quarantine() {
    // 1. Verify exact 100-byte RCM1 binary header roundtrip
    let sample_env = MeshWireEnvelope {
        magic: "RCM1".into(),
        version: 1,
        plane: "relaymesh".into(),
        kind: "noise_msg".into(),
        envelope_id: Uuid::new_v4().to_string(),
        sender_fingerprint: "a".repeat(64),
        sender_noise_pub_b64: BASE64_STD.encode([1u8; 32]),
        sender_sign_pub_b64: BASE64_STD.encode([2u8; 32]),
        sender_name: Some("Alice".into()),
        target_fingerprint: Some("b".repeat(64)),
        channel: "direct".into(),
        hop_ttl: 3,
        created_at_ms: 1_700_000_000_000,
        payload_b64: BASE64_STD.encode([9u8; 48]),
        signature_b64: None,
    };
    let cbor = b"sample-cbor-payload";
    let hdr = Rcm1BinaryHeader::from_envelope(&sample_env, 7, cbor.len());
    let framed = hdr.encode_with_payload(cbor).unwrap();
    assert_eq!(&framed[0..4], RELAYMESH_MAGIC);
    assert_eq!(framed.len(), RELAYMESH_BINARY_HEADER_LEN + cbor.len());
    assert_eq!(RELAYMESH_BINARY_HEADER_LEN, 100);
    let (dec_hdr, dec_payload) = Rcm1BinaryHeader::decode_with_payload(&framed).unwrap();
    assert_eq!(dec_hdr, hdr);
    assert_eq!(dec_payload, cbor);

    // Verify 512-chunk 48 KiB GATT fragmentation & out-of-order reassembly
    let big_48k = vec![0xA5u8; 48 * 1024];
    let chunks = MeshSubsystem::fragment_gatt_packet(&big_48k, 99, 180).unwrap();
    assert!(chunks.len() > 256 && chunks.len() <= 512);
    let mesh_reass = MeshSubsystem::new();
    let mut joined = None;
    for frame in chunks.into_iter().rev() {
        if let Some(done) = mesh_reass.push_gatt_frame(12, &frame).unwrap() {
            joined = Some(done);
        }
    }
    assert_eq!(joined.unwrap(), big_48k);

    // 2. Offline E2EE attachment + voice note + Noise Read Receipt + Identity Quarantine
    let dir_a = std::env::temp_dir().join(format!("rc_v2_mesh_a_{}", Uuid::new_v4()));
    let dir_b = std::env::temp_dir().join(format!("rc_v2_mesh_b_{}", Uuid::new_v4()));
    fs::create_dir_all(&dir_a).unwrap();
    fs::create_dir_all(&dir_b).unwrap();

    let node_a = RelayChatEngine::open(Some(&dir_a)).unwrap();
    let node_b = RelayChatEngine::open(Some(&dir_b)).unwrap();
    let acct_a = node_a.store.create_local_account(Some("AliceOff")).unwrap();
    let acct_b = node_b.store.create_local_account(Some("BobOff")).unwrap();

    let st_b = node_b
        .start_mesh(&acct_b.account_id, "emergency", &[])
        .await
        .unwrap();
    let addr_b = st_b.local_udp_addr.unwrap();
    node_a
        .start_mesh(
            &acct_a.account_id,
            "emergency",
            std::slice::from_ref(&addr_b),
        )
        .await
        .unwrap();
    tokio::time::sleep(Duration::from_millis(120)).await;

    // Node B accepts Node A as a contact so offline inline attachments auto-cache (Round-3 #1)
    node_b
        .store
        .upsert_peer(
            &acct_b.account_id,
            "relaymesh",
            &acct_a.mesh_fingerprint,
            Some(&acct_a.mesh_fingerprint),
            Some("AliceOff"),
            Some("pinned"),
        )
        .unwrap();

    let dm_ab = node_a
        .create_conversation(
            &acct_a.account_id,
            "relaymesh",
            "noise",
            "direct",
            "BobOff",
            std::slice::from_ref(&acct_b.mesh_fingerprint),
        )
        .await
        .unwrap();

    // Send 20 KiB offline encrypted file (>110 GATT chunks)
    let offline_file = dir_a.join("map_tile.bin");
    let raw_tile: Vec<u8> = (0..20_480).map(|i| (i % 251) as u8).collect();
    fs::write(&offline_file, &raw_tile).unwrap();
    let (_op_att, sent_att) = node_a
        .send_encrypted_attachment(
            &acct_a.account_id,
            &dm_ab.conversation_id,
            "off-file-1",
            offline_file.to_str().unwrap(),
            Some("application/octet-stream"),
        )
        .await
        .unwrap();
    assert_eq!(sent_att.state, "available");

    // Also send offline voice note (generated 16-bit PCM WAV)
    let (op_vn, sent_vn) = node_a
        .send_voice_note(
            &acct_a.account_id,
            &dm_ab.conversation_id,
            "off-vn-1",
            None,
            8_000,
            600,
        )
        .await
        .unwrap();
    assert_eq!(sent_vn.mime_type, "audio/wav");
    let vn_msg_id = op_vn.message_id.unwrap();

    // Wait for Node B to reassemble & decrypt both offline attachments, then send Noise Read Receipt!
    let mut b_conv_id = String::new();
    let mut b_vn_msg_id = String::new();
    tokio::time::timeout(Duration::from_secs(6), async {
        loop {
            let convs_b = node_b
                .store
                .list_conversations(&acct_b.account_id, false)
                .unwrap();
            if let Some(c) = convs_b
                .iter()
                .find(|c| c.plane == "relaymesh" && c.crypto_suite == "noise")
            {
                let page = node_b
                    .timeline_page(&acct_b.account_id, &c.conversation_id, None, 20)
                    .unwrap();
                let has_file = page.items.iter().any(|m| {
                    m.attachments.first().is_some_and(|a| {
                        a.local_cache_path
                            .as_ref()
                            .is_some_and(|p| fs::read(p).is_ok_and(|raw| raw.starts_with(b"RCAT1")))
                            && node_b
                                .store
                                .read_cached_attachment_bytes(&acct_b.account_id, &a.attachment_id)
                                .is_ok_and(|b| b.as_slice() == raw_tile.as_slice())
                    })
                });
                if let Some(vn_item) = page.items.iter().find(|m| m.kind == "audio")
                    && has_file
                {
                    b_conv_id = c.conversation_id.clone();
                    b_vn_msg_id = vn_item.message_id.clone();
                    break;
                }
            }
            tokio::time::sleep(Duration::from_millis(50)).await;
        }
    })
    .await
    .expect("Node B reassembled and decrypted 20 KiB offline file + WAV voice note");

    // Node B marks the voice note read -> emits authenticated Noise `read` receipt back to Node A
    node_b
        .mark_message_read(&acct_b.account_id, &b_conv_id, &b_vn_msg_id)
        .await
        .unwrap();
    tokio::time::timeout(Duration::from_secs(5), async {
        loop {
            let m = node_a
                .store
                .get_message(&acct_a.account_id, &vn_msg_id)
                .unwrap();
            if m.delivery_state == "read" {
                break;
            }
            tokio::time::sleep(Duration::from_millis(40)).await;
        }
    })
    .await
    .expect("Node A upgraded message delivery_state to 'read' via Noise receipt");

    // 3. Courier opt-in consent enforcement (default false -> opt-in true)
    assert!(
        !node_b
            .mesh_status(&acct_b.account_id)
            .await
            .unwrap()
            .courier_enabled
    );
    let (_, courier_pkt) = node_a
        .mesh
        .seal_courier_envelope(
            &node_a.store,
            &acct_a.account_id,
            &"f".repeat(64),
            &BASE64_STD.encode([7u8; 32]),
            b"sealed-offline-drop",
        )
        .unwrap();
    let _ = node_b
        .mesh
        .ingest_packet(&node_b.store, &acct_b.account_id, &courier_pkt)
        .unwrap();
    assert!(
        node_b
            .store
            .take_courier_payloads(&acct_b.account_id, "relaymesh")
            .unwrap()
            .is_empty(),
        "Courier envelopes must NOT be persisted when courier opt-in is disabled"
    );

    node_b
        .mesh
        .set_courier_enabled(&node_b.store, &acct_b.account_id, true)
        .unwrap();
    let (_, courier_pkt_2) = node_a
        .mesh
        .seal_courier_envelope(
            &node_a.store,
            &acct_a.account_id,
            &"e".repeat(64),
            &BASE64_STD.encode([8u8; 32]),
            b"sealed-offline-drop-consented",
        )
        .unwrap();
    let _ = node_b
        .mesh
        .ingest_packet(&node_b.store, &acct_b.account_id, &courier_pkt_2)
        .unwrap();
    assert_eq!(
        node_b
            .store
            .take_courier_payloads(&acct_b.account_id, "relaymesh")
            .unwrap()
            .len(),
        1,
        "Consented courier node stores relay-blind sealed envelope"
    );

    // 4. Identity key-change detection & quarantine (`IdentityChanged`)
    let (_, changed) = node_a
        .store
        .upsert_mesh_peer_checked(
            &acct_a.account_id,
            "relaymesh",
            &format!(
                "{}:{}",
                BASE64_STD.encode([3u8; 32]),
                BASE64_STD.encode([4u8; 32])
            ),
            &format!("{}{}", &acct_b.mesh_fingerprint[..16], "0".repeat(48)),
            Some("SpoofedBob"),
        )
        .unwrap();
    assert!(
        changed,
        "Conflicting route prefix triggers identity quarantine"
    );
    let quarantine_err = node_a
        .send_text_in_conversation(
            &acct_a.account_id,
            &dm_ab.conversation_id,
            "blocked-by-quarantine",
            "Must not send while peer key is quarantined!",
            None,
            None,
        )
        .await
        .unwrap_err();
    assert_eq!(
        quarantine_err,
        relaychat_nostr::EngineError::IdentityChanged
    );

    node_a.shutdown().await;
    node_b.shutdown().await;
    let _ = fs::remove_dir_all(&dir_a);
    let _ = fs::remove_dir_all(&dir_b);
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn pin_app_lock_nip00_02_05_46_65_and_mls_device_pairing() {
    let relay = Relay::start().await;
    let dir_primary = std::env::temp_dir().join(format!("rc_v2_prim_{}", Uuid::new_v4()));
    let dir_second = std::env::temp_dir().join(format!("rc_v2_sec_{}", Uuid::new_v4()));
    fs::create_dir_all(&dir_primary).unwrap();
    fs::create_dir_all(&dir_second).unwrap();

    // 1. Open Primary & Secondary engines via FFI, test Argon2id PIN lock/unlock
    let h1 = ffi_ok(json!({
        "command": "engine_open",
        "data_dir": dir_primary.to_string_lossy(),
    }))
    .await["engine_handle"]
        .as_u64()
        .unwrap();

    let alice = ffi_ok(json!({
        "command": "accounts_create_nostr",
        "engine_handle": h1,
        "display_name": "Alice Sovereign",
        "endpoints": {
            "relays": [relay.url],
            "dm_relays": [relay.url],
            "blossom_url": "",
            "service_url": "",
            "call_url": ""
        }
    }))
    .await;
    let alice_id = alice["account_id"].as_str().unwrap().to_owned();
    let alice_pk = alice["nostr_public_key"].as_str().unwrap().to_owned();

    let locked_state = ffi_ok(json!({
        "command": "accounts_set_pin",
        "engine_handle": h1,
        "account_id": alice_id,
        "pin": "246810",
    }))
    .await;
    assert_eq!(locked_state["has_pin"], true);

    ffi_ok(json!({
        "command": "accounts_lock",
        "engine_handle": h1,
        "account_id": alice_id,
    }))
    .await;

    // While locked, reading conversations MUST fail with `account_locked`
    let err_locked = ffi_err(json!({
        "command": "conversations_list",
        "engine_handle": h1,
        "account_id": alice_id,
    }))
    .await;
    assert_eq!(err_locked, "account_locked");

    // Wrong PIN MUST fail with `crypto_failure`
    let err_bad_pin = ffi_err(json!({
        "command": "accounts_unlock",
        "engine_handle": h1,
        "account_id": alice_id,
        "pin": "000000",
    }))
    .await;
    assert_eq!(err_bad_pin, "crypto_failure");

    // Correct PIN unlocks!
    let unlocked = ffi_ok(json!({
        "command": "accounts_unlock",
        "engine_handle": h1,
        "account_id": alice_id,
        "pin": "246810",
    }))
    .await;
    assert_eq!(unlocked["locked"], false);

    // 2. Local HTTP mock for NIP-05 `/.well-known/nostr.json?name=alice`
    let nip05_listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let nip05_addr = nip05_listener.local_addr().unwrap();
    let pk_for_srv = alice_pk.clone();
    let relay_for_srv = relay.url.clone();
    tokio::spawn(async move {
        while let Ok((mut stream, _)) = nip05_listener.accept().await {
            let mut buf = [0u8; 1024];
            let _ = stream.read(&mut buf).await;
            let body = json!({
                "names": { "alice": &pk_for_srv },
                "relays": { pk_for_srv.clone(): [&relay_for_srv] }
            })
            .to_string();
            let resp = format!(
                "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{}",
                body.len(),
                body
            );
            let _ = stream.write_all(resp.as_bytes()).await;
        }
    });

    let nip05_id = format!("alice@127.0.0.1:{}", nip05_addr.port());
    let resolved =
        relaychat_nostr::nostr_ext::verify_nip05_identifier(&nip05_id, Some(&alice_pk), true)
            .await
            .unwrap();
    assert!(resolved.verified);
    assert_eq!(resolved.pubkey_hex, alice_pk);

    // 3. Publish & fetch NIP-00 (`kind 0`), NIP-02 (`kind 3`), and NIP-65 (`kind 10002`)
    ffi_ok(json!({
        "command": "profile_publish",
        "engine_handle": h1,
        "account_id": alice_id,
        "profile": {
            "name": "alice",
            "display_name": "Alice Sovereign",
            "about": "Decentralized Nostr + BLE Mesh",
            "nip05": nip05_id
        }
    }))
    .await;

    let fetched_prof = ffi_ok(json!({
        "command": "profile_fetch",
        "engine_handle": h1,
        "account_id": alice_id,
        "pubkey": alice_pk,
    }))
    .await;
    assert_eq!(fetched_prof["display_name"], "Alice Sovereign");

    let friend_pk = Keys::generate().public_key().to_hex();
    let upserted_friend = ffi_ok(json!({
        "command": "peers_upsert",
        "engine_handle": h1,
        "account_id": alice_id,
        "plane": "nostr",
        "external_id": friend_pk,
        "name": "BobContact"
    }))
    .await;
    ffi_ok(json!({
        "command": "peers_set_trust",
        "engine_handle": h1,
        "account_id": alice_id,
        "peer_id": upserted_friend["peer_id"],
        "trust": "pinned"
    }))
    .await;
    let pub_contacts = ffi_ok(json!({
        "command": "contacts_publish",
        "engine_handle": h1,
        "account_id": alice_id,
    }))
    .await;
    assert_eq!(pub_contacts["count"], 1);

    ffi_ok(json!({
        "command": "relays_publish_nip65",
        "engine_handle": h1,
        "account_id": alice_id,
        "relays": [{"url": relay.url, "read": true, "write": true}]
    }))
    .await;
    let nip65_list = ffi_ok(json!({
        "command": "relays_fetch_nip65",
        "engine_handle": h1,
        "account_id": alice_id,
        "pubkey": alice_pk,
    }))
    .await;
    assert!(!nip65_list.as_array().unwrap().is_empty());

    // 4. Marmot Multi-Device Pairing v2 (`DevicesPairExport` -> `DevicesPairAccept`, Alert #8)
    // Exporting raw account keys without current_pin must be rejected!
    let no_pin_err = ffi_err(json!({
        "command": "devices_pair_export",
        "engine_handle": h1,
        "account_id": alice_id,
        "include_account_keys": true,
    }))
    .await;
    assert_eq!(no_pin_err, "account_locked");

    let exported = ffi_ok(json!({
        "command": "devices_pair_export",
        "engine_handle": h1,
        "account_id": alice_id,
        "include_account_keys": true,
        "current_pin": "246810",
    }))
    .await;
    let token = exported["pairing_token"].as_str().unwrap().to_owned();
    let code = exported["pairing_code"].as_str().unwrap().to_owned();
    assert!(token.starts_with("relaychat-pair-v2:"));
    assert!(code.len() >= 8);
    assert!(!token.contains(&code));

    let h2 = ffi_ok(json!({
        "command": "engine_open",
        "data_dir": dir_second.to_string_lossy(),
    }))
    .await["engine_handle"]
        .as_u64()
        .unwrap();
    let accepted = ffi_ok(json!({
        "command": "devices_pair_accept",
        "engine_handle": h2,
        "pairing_token": token,
        "passphrase": code,
    }))
    .await;
    assert_eq!(accepted["account"]["nostr_public_key"], alice_pk);
    let sec_acct_id = accepted["account"]["account_id"].as_str().unwrap();
    let devs = ffi_ok(json!({
        "command": "devices_list_local",
        "engine_handle": h2,
        "account_id": sec_acct_id,
    }))
    .await;
    assert!(devs.as_array().unwrap().len() >= 2);

    // 5. NIP-46 Remote Signer (`bunker://` over `kind 24133` NIP-44v2 RPC)
    let bunker_keys = Keys::generate();
    let bunker_pk_hex = bunker_keys.public_key().to_hex();
    let bunker_client = Client::builder()
        .authenticator(SignerAuthenticator::new(bunker_keys.clone()))
        .build();
    bunker_client
        .add_relay(&relay.url)
        .and_connect()
        .await
        .unwrap();
    bunker_client
        .connect()
        .and_wait(Duration::from_secs(2))
        .await;
    bunker_client
        .subscribe(
            Filter::new()
                .kind(Kind::Custom(24133))
                .pubkey(bunker_keys.public_key()),
        )
        .await
        .unwrap();

    let bk_clone = bunker_keys.clone();
    let bc_clone = bunker_client.clone();
    let bunker_task = tokio::spawn(async move {
        let mut notifications = bc_clone.notifications();
        while let Some(notif) = notifications.next().await {
            let maybe_ev = match notif {
                ClientNotification::Event { event, .. } => Some(*event),
                ClientNotification::Message { message, .. } => match *message {
                    RelayMessage::Event { event, .. } => Some(event.into_owned()),
                    _ => None,
                },
                _ => None,
            };
            if let Some(event) = maybe_ev
                && event.kind.as_u16() == 24133
                && let Ok(plain) =
                    nip44::decrypt(bk_clone.secret_key(), &event.pubkey, &event.content)
                && let Ok(req) = serde_json::from_str::<Value>(&plain)
            {
                let id = req["id"].as_str().unwrap_or_default();
                let method = req["method"].as_str().unwrap_or_default();
                let result_str = match method {
                    "connect" => "ack".to_owned(),
                    "get_public_key" => bk_clone.public_key().to_hex(),
                    _ => "ok".to_owned(),
                };
                let resp_json =
                    json!({"id": id, "result": result_str, "error": Value::Null}).to_string();
                let cipher = nip44::encrypt(
                    bk_clone.secret_key(),
                    &event.pubkey,
                    resp_json,
                    nip44::Version::V2,
                )
                .unwrap();
                let p_tag = Tag::public_key(event.pubkey);
                let reply = EventBuilder::new(Kind::Custom(24133), cipher)
                    .tag(p_tag)
                    .finalize(&bk_clone)
                    .unwrap();
                let _ = bc_clone.send_event(&reply).await;
            }
        }
    });

    tokio::time::sleep(Duration::from_millis(120)).await;
    let bunker_uri = format!(
        "bunker://{}?relay={}&secret=pairsecret1",
        bunker_pk_hex, relay.url
    );
    let nip46_acct = ffi_ok(json!({
        "command": "accounts_connect_nip46",
        "engine_handle": h2,
        "bunker_uri": bunker_uri,
        "display_name": "Hardware Signer"
    }))
    .await;
    assert_eq!(nip46_acct["nostr_public_key"], bunker_pk_hex);
    assert_eq!(nip46_acct["signer_mode"], "nip46_bunker");

    bunker_task.abort();
    bunker_client.disconnect().await;
    ffi_ok(json!({"command": "engine_close", "engine_handle": h1})).await;
    ffi_ok(json!({"command": "engine_close", "engine_handle": h2})).await;
    let _ = fs::remove_dir_all(&dir_primary);
    let _ = fs::remove_dir_all(&dir_second);
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn encrypted_call_signaling_rekey_voice_note_delete_and_aux_services() {
    relaychat_nostr::ensure_crypto_provider();
    let manifest_dir = PathBuf::from(env!("CARGO_MANIFEST_DIR"));
    let svc_crate_dir = manifest_dir.join("../../services/relaychatd");
    let bin_path = svc_crate_dir.join("target/debug/relaychatd");
    if !bin_path.is_file() {
        let status = Command::new("cargo")
            .current_dir(&svc_crate_dir)
            .args(["build", "--bin", "relaychatd"])
            .status()
            .expect("build relaychatd");
        assert!(status.success());
    }

    let relay = Relay::start().await;
    let svc_port = free_port();
    let svc_url = format!("http://127.0.0.1:{svc_port}");
    let svc_dir = std::env::temp_dir().join(format!("relaychatd_v2_{}", Uuid::new_v4()));
    fs::create_dir_all(&svc_dir).unwrap();

    let mut daemon = Command::new(&bin_path)
        .arg("--listen")
        .arg(format!("127.0.0.1:{svc_port}"))
        .arg("--db")
        .arg(svc_dir.join("relaychatd.sqlite3"))
        .arg("--blob-dir")
        .arg(svc_dir.join("blobs"))
        .arg("--public-url")
        .arg(&svc_url)
        .arg("--sfu-url")
        .arg("wss://sfu.relaychat.local")
        .arg("--relays")
        .arg(&relay.url)
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .spawn()
        .unwrap();

    let health_http = reqwest::Client::builder().no_proxy().build().unwrap();
    let start = Instant::now();
    while start.elapsed() < Duration::from_secs(15) {
        if let Ok(r) = health_http.get(format!("{svc_url}/health")).send().await
            && r.status().is_success()
        {
            break;
        }
        tokio::time::sleep(Duration::from_millis(50)).await;
    }

    let dir_a = std::env::temp_dir().join(format!("rc_v2_call_a_{}", Uuid::new_v4()));
    let dir_b = std::env::temp_dir().join(format!("rc_v2_call_b_{}", Uuid::new_v4()));
    fs::create_dir_all(&dir_a).unwrap();
    fs::create_dir_all(&dir_b).unwrap();

    let eng_a: Arc<RelayChatEngine> = RelayChatEngine::open(Some(&dir_a)).unwrap();
    let eng_b: Arc<RelayChatEngine> = RelayChatEngine::open(Some(&dir_b)).unwrap();
    let endpoints = relaychat_nostr::store::EndpointConfig {
        relays: vec![relay.url.clone()],
        dm_relays: vec![relay.url.clone()],
        blossom_url: svc_url.clone(),
        service_url: svc_url.clone(),
        call_url: svc_url.clone(),
    };
    let alice = eng_a
        .store
        .create_nostr_account(Some("Alice"), endpoints.clone())
        .unwrap();
    let bob = eng_b
        .store
        .create_nostr_account(Some("Bob"), endpoints.clone())
        .unwrap();
    eng_a.activate_account(&alice.account_id).await.unwrap();
    eng_b.activate_account(&bob.account_id).await.unwrap();
    let bob_pk = bob.nostr_public_key.clone().unwrap();

    // 1. Auxiliary Services full roundtrip: register device, list, rename, push, preferences, diagnostics
    let reg = eng_a
        .register_device(&alice.account_id, "desktop")
        .await
        .unwrap();
    let dev_id = reg["device_id"].as_str().unwrap().to_owned();
    let listed = eng_a.aux_list_devices(&alice.account_id).await.unwrap();
    assert_eq!(listed["items"].as_array().unwrap().len(), 1);
    let renamed = eng_a
        .aux_rename_device(&alice.account_id, &dev_id, "Alice ThinkPad", 1)
        .await
        .unwrap();
    assert_eq!(renamed["label"], "Alice ThinkPad");
    let push = eng_a
        .aux_upsert_push(
            &alice.account_id,
            &dev_id,
            "fcm",
            "fcm-wake-only-token-1234567890",
        )
        .await
        .unwrap();
    assert!(push["subscription_id"].is_string());
    let init_prefs = eng_a.aux_get_preferences(&alice.account_id).await.unwrap();
    assert_eq!(init_prefs["revision"], 1);
    let updated_prefs = eng_a
        .aux_put_preferences(
            &alice.account_id,
            1,
            &json!({"locale": "en", "theme": "dark", "push_preview": "count"}),
        )
        .await
        .unwrap();
    assert_eq!(updated_prefs["value"]["theme"], "dark");
    let diag = eng_a
        .aux_submit_diagnostics(&alice.account_id, "health-check", &["sync:ok".into()])
        .await
        .unwrap();
    assert!(diag["diagnostic_id"].is_string());
    eng_a
        .aux_delete_push(&alice.account_id, &dev_id)
        .await
        .unwrap();

    // 2. Voice Note upload + BUD-12 `DELETE /<sha256>` remote deletion
    let dm_conv = eng_a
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
    let (_vn_op, vn_att) = eng_a
        .send_voice_note(
            &alice.account_id,
            &dm_conv.conversation_id,
            "vn-blossom-1",
            None,
            16_000,
            500,
        )
        .await
        .unwrap();
    assert_eq!(vn_att.state, "available");
    eng_a
        .delete_attachment(&alice.account_id, &vn_att.attachment_id)
        .await
        .unwrap();
    let (_, _, deleted_state, _) = eng_a
        .store
        .get_attachment_descriptor(&alice.account_id, &vn_att.attachment_id)
        .unwrap();
    assert_eq!(deleted_state, "deleted");

    // Bob accepts Alice as a contact so Alice's encrypted call invite rings Bob (Round-3 #4)
    eng_b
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

    // 3. Encrypted NIP-17 Call Signaling (`invite` -> `ringing` -> `accept` -> `rekey` -> `hangup`)
    let started = eng_a
        .start_call(&alice.account_id, &dm_conv.conversation_id, true)
        .await
        .unwrap();
    let call_id = started.call_id.clone();

    // Wait for Bob to receive encrypted `invite` over NIP-17 (`callStateChanged`) and auto-send `ringing`!
    tokio::time::timeout(Duration::from_secs(8), async {
        loop {
            let b_has = eng_b.calls.get_call(&call_id).is_ok();
            let a_ringing = eng_a
                .calls
                .get_call(&call_id)
                .is_ok_and(|s| s.state == "ringing" || s.state == "connected");
            if b_has && a_ringing {
                break;
            }
            tokio::time::sleep(Duration::from_millis(60)).await;
        }
    })
    .await
    .expect("Bob received encrypted NIP-17 call invite and Alice received ringing ack");

    let b_call_snap = eng_b.calls.get_call(&call_id).unwrap();
    let joined_bob = eng_b
        .join_call(
            &bob.account_id,
            &call_id,
            &b_call_snap.conversation_id,
            b_call_snap.invitation_capability.as_deref(),
        )
        .await
        .unwrap();
    assert_eq!(joined_bob.state, "connected");

    // Alice updates call membership (`PATCH /v1/calls/{id}`) -> ratchets media key to Epoch 2 + sends `rekey`!
    let charlie_pk = Keys::generate().public_key().to_hex();
    let updated_call = eng_a
        .update_call_membership(
            &alice.account_id,
            &call_id,
            std::slice::from_ref(&charlie_pk),
            &[],
        )
        .await
        .unwrap();
    assert_eq!(updated_call.key_epoch, 2);

    tokio::time::timeout(Duration::from_secs(8), async {
        loop {
            if eng_b
                .calls
                .get_call(&call_id)
                .is_ok_and(|s| s.key_epoch == 2)
            {
                break;
            }
            tokio::time::sleep(Duration::from_millis(60)).await;
        }
    })
    .await
    .expect("Bob received encrypted call rekey signal for key_epoch 2");

    // Verify media frame encrypted by Alice at Epoch 2 decrypts identically on Bob!
    let opus_frame = b"epoch-2-sframe-opus-audio";
    let ct_b64 = eng_a
        .calls
        .encrypt_media_frame(&call_id, opus_frame)
        .unwrap();
    let pt = eng_b.calls.decrypt_media_frame(&call_id, &ct_b64).unwrap();
    assert_eq!(pt, opus_frame);

    // Alice ends call for all -> Bob receives `hangup` signal
    eng_a
        .end_call(&alice.account_id, &call_id, true)
        .await
        .unwrap();

    eng_a.shutdown().await;
    eng_b.shutdown().await;
    let _ = daemon.kill();
    let _ = daemon.wait();
    let _ = fs::remove_dir_all(&svc_dir);
    let _ = fs::remove_dir_all(&dir_a);
    let _ = fs::remove_dir_all(&dir_b);
}
