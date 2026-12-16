#[allow(dead_code)]
mod support;

use std::collections::HashMap;
use std::fs;
use std::path::Path;
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use base64::Engine;
use base64::engine::general_purpose::STANDARD as BASE64_STD;
use nostr_sdk::prelude::*;
use relaychat_nostr::bitchat_wire::{
    BITCHAT_TYPE_FRAGMENT, BITCHAT_TYPE_PUBLIC_MESSAGE, BITCHAT_WIRE_VERSION_V1, BitchatWirePacket,
    bitchat_peer_id_from_noise_pub, build_signed_bitchat_announcement, lz4_compress_bitchat,
    lz4_decompress_bitchat,
};
use relaychat_nostr::ffi::request_json;
use relaychat_nostr::nostr_ext::spawn_nip46_bunker_daemon;
use serde_json::{Value, json};
use support::Relay;
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::TcpListener;
use uuid::Uuid;

fn temp_test_dir(tag: &str) -> std::path::PathBuf {
    let dir = std::env::temp_dir().join(format!("relaychat_{tag}_{}", Uuid::new_v4()));
    fs::create_dir_all(&dir).unwrap();
    dir
}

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

/// Minimal in-process Blossom HTTP server supporting `HEAD /upload`, `PUT /<sha>`, `GET /<sha>`, `DELETE /<sha>`.
async fn start_mock_blossom() -> String {
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let addr = listener.local_addr().unwrap();
    let base_url = format!("http://{addr}");
    let url_for_task = base_url.clone();
    let blobs: Arc<Mutex<HashMap<String, Vec<u8>>>> = Arc::new(Mutex::new(HashMap::new()));
    tokio::spawn(async move {
        while let Ok((mut stream, _)) = listener.accept().await {
            let store = blobs.clone();
            let base = url_for_task.clone();
            tokio::spawn(async move {
                let mut buf = Vec::new();
                let mut tmp = [0u8; 8192];
                let mut header_end = None;
                let mut content_len = 0usize;
                loop {
                    let Ok(n) = stream.read(&mut tmp).await else {
                        return;
                    };
                    if n == 0 {
                        break;
                    }
                    buf.extend_from_slice(&tmp[..n]);
                    if header_end.is_none()
                        && let Some(pos) = buf.windows(4).position(|w| w == b"\r\n\r\n")
                    {
                        header_end = Some(pos + 4);
                        let hdr_txt = String::from_utf8_lossy(&buf[..pos]);
                        for line in hdr_txt.lines() {
                            if let Some((k, v)) = line.split_once(':')
                                && k.trim().eq_ignore_ascii_case("content-length")
                            {
                                content_len = v.trim().parse::<usize>().unwrap_or(0);
                            }
                        }
                    }
                    if let Some(he) = header_end
                        && buf.len() >= he + content_len
                    {
                        break;
                    }
                }
                let Some(he) = header_end else {
                    return;
                };
                let req_line = String::from_utf8_lossy(&buf[..he])
                    .lines()
                    .next()
                    .unwrap_or_default()
                    .to_owned();
                let mut parts = req_line.split_whitespace();
                let method = parts.next().unwrap_or("GET");
                let path = parts.next().unwrap_or("/").trim_start_matches('/');
                let body = &buf[he..he + content_len];
                match method {
                    "HEAD" => {
                        let _ = stream
                            .write_all(
                                b"HTTP/1.1 200 OK\r\nContent-Length: 0\r\nConnection: close\r\n\r\n",
                            )
                            .await;
                    }
                    "PUT" => {
                        let sha = relaychat_nostr::crypto::sha256_hex(body);
                        store.lock().unwrap().insert(sha.clone(), body.to_vec());
                        let resp_json = json!({
                            "sha256": sha,
                            "size": body.len(),
                            "url": format!("{base}/{sha}"),
                        })
                        .to_string();
                        let hdr = format!(
                            "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
                            resp_json.len()
                        );
                        let _ = stream.write_all(hdr.as_bytes()).await;
                        let _ = stream.write_all(resp_json.as_bytes()).await;
                    }
                    "GET" => {
                        let maybe = store.lock().unwrap().get(path).cloned();
                        if let Some(data) = maybe {
                            let hdr = format!(
                                "HTTP/1.1 200 OK\r\nContent-Type: application/octet-stream\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
                                data.len()
                            );
                            let _ = stream.write_all(hdr.as_bytes()).await;
                            let _ = stream.write_all(&data).await;
                        } else {
                            let _ = stream
                                .write_all(b"HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
                                .await;
                        }
                    }
                    "DELETE" => {
                        store.lock().unwrap().remove(path);
                        let _ = stream
                            .write_all(
                                b"HTTP/1.1 200 OK\r\nContent-Length: 0\r\nConnection: close\r\n\r\n",
                            )
                            .await;
                    }
                    _ => {}
                }
                let _ = stream.shutdown().await;
            });
        }
    });
    base_url
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn pass1_and_pass6_large_voice_note_waveform_archive_delete_failover_and_expiry_wipe() {
    let blossom_live = start_mock_blossom().await;
    // Configure dead primary + live secondary mirror to prove Pass 6 BUD-03 Blossom failover!
    let blossom_mirrors = format!("http://127.0.0.1:1, {blossom_live}");

    let dir = temp_test_dir("p1p6");
    let engine = ffi_ok(json!({
        "command": "engine_open",
        "data_dir": dir.to_string_lossy(),
    }))
    .await["engine_handle"]
        .as_u64()
        .unwrap();

    let alice = ffi_ok(json!({
        "command": "accounts_create_nostr",
        "engine_handle": engine,
        "display_name": "Alice",
        "endpoints": {
            "relays": [],
            "dm_relays": [],
            "blossom_url": blossom_mirrors,
            "service_url": "",
            "call_url": "",
        },
    }))
    .await;
    let aid = alice["account_id"].as_str().unwrap().to_owned();

    let bob_keys = Keys::generate();
    let bob_hex = bob_keys.public_key().to_hex();
    let dm = ffi_ok(json!({
        "command": "conversations_create",
        "engine_handle": engine,
        "account_id": aid,
        "plane": "nostr",
        "crypto_suite": "nip17",
        "kind": "direct",
        "title": "Bob",
        "invitees": [bob_hex],
    }))
    .await;
    let cid = dm["conversation_id"].as_str().unwrap().to_owned();

    // Pass 1: Send a >64 KiB raw PCM voice note (96,000 bytes -> ~128 KiB base64 JSON request)
    // and verify 32-bucket RMS waveform + duration_ms extraction AND Blossom failover!
    let mut pcm_bytes = Vec::with_capacity(96_000);
    for i in 0..48_000usize {
        let sample = (((i as f64 * 0.08).sin()) * 18_000.0) as i16;
        pcm_bytes.extend_from_slice(&sample.to_le_bytes());
    }
    let sent = ffi_ok(json!({
        "command": "attachments_send_voice_note",
        "engine_handle": engine,
        "account_id": aid,
        "conversation_id": cid,
        "client_id": Uuid::new_v4().to_string(),
        "pcm_b64": BASE64_STD.encode(&pcm_bytes),
        "sample_rate_hz": 16_000,
        "duration_ms": 3_000,
        "expires_in_ms": 1_000,
    }))
    .await;
    let att = &sent["attachment"];
    assert!(att["url"].as_str().unwrap().starts_with(&blossom_live));
    assert_eq!(att["duration_ms"].as_u64().unwrap(), 3_000);
    assert_eq!(att["waveform"].as_array().unwrap().len(), 32);
    assert!(
        att["waveform"]
            .as_array()
            .unwrap()
            .iter()
            .any(|v| v.as_u64().unwrap_or(0) > 10)
    );
    let cache_path = att["local_cache_path"].as_str().unwrap().to_owned();
    assert!(Path::new(&cache_path).is_file());

    // Pass 6: Wait for disappearing attachment TTL to elapse, trigger sweep, and verify plaintext cache file is wiped!
    tokio::time::sleep(Duration::from_millis(1_150)).await;
    let swept = ffi_ok(json!({
        "command": "maintenance_sweep",
        "engine_handle": engine,
        "account_id": aid,
    }))
    .await;
    assert_eq!(swept["purged_messages"].as_u64().unwrap(), 1);
    assert!(
        !Path::new(&cache_path).exists(),
        "decrypted attachment cache file MUST be unlinked when disappearing message expires!"
    );

    // Pass 1: Archive + delete conversation + blocked peer guard
    let archived = ffi_ok(json!({
        "command": "conversations_set_archived",
        "engine_handle": engine,
        "account_id": aid,
        "conversation_id": cid,
        "archived": true,
    }))
    .await;
    assert_eq!(archived["archived"], true);

    let bob_peer = ffi_ok(json!({
        "command": "peers_upsert",
        "engine_handle": engine,
        "account_id": aid,
        "plane": "nostr",
        "external_id": bob_keys.public_key().to_hex(),
        "name": "Bob",
    }))
    .await;
    ffi_ok(json!({
        "command": "peers_set_trust",
        "engine_handle": engine,
        "account_id": aid,
        "peer_id": bob_peer["peer_id"],
        "trust": "blocked",
    }))
    .await;
    let blocked_err = ffi_err(json!({
        "command": "messages_send_text",
        "engine_handle": engine,
        "account_id": aid,
        "conversation_id": cid,
        "client_id": Uuid::new_v4().to_string(),
        "text": "should be rejected when peer is blocked",
    }))
    .await;
    assert_eq!(blocked_err, "invalid_recipient");

    ffi_ok(json!({
        "command": "conversations_delete",
        "engine_handle": engine,
        "account_id": aid,
        "conversation_id": cid,
    }))
    .await;
    let list_after = ffi_ok(json!({
        "command": "conversations_list",
        "engine_handle": engine,
        "account_id": aid,
        "include_archived": true,
    }))
    .await;
    assert!(list_after.as_array().unwrap().is_empty());

    let _ = ffi_ok(json!({"command": "engine_close", "engine_handle": engine})).await;
    let _ = fs::remove_dir_all(&dir);
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn pass2_nip46_bunker_zero_key_exposure_dm_and_pin_lockout() {
    let relay = Relay::start().await;
    let relay_url = relay.url.clone();

    // Spawn remote NIP-46 bunker holding Alice's real Nostr secret key
    let alice_remote_keys = Keys::generate();
    let alice_expected_pk = alice_remote_keys.public_key().to_hex();
    let (bunker_uri, bunker_task) =
        spawn_nip46_bunker_daemon(alice_remote_keys, &relay_url, Some("topsecret"))
            .await
            .expect("spawn bunker");

    let dir = temp_test_dir("p2");
    let engine = ffi_ok(json!({
        "command": "engine_open",
        "data_dir": dir.to_string_lossy(),
    }))
    .await["engine_handle"]
        .as_u64()
        .unwrap();

    // Create Bob (local Nostr account) and Alice (NIP-46 bunker account — NEVER receives nsec!)
    let bob = ffi_ok(json!({
        "command": "accounts_create_nostr",
        "engine_handle": engine,
        "display_name": "Bob",
        "endpoints": {
            "relays": [relay_url.clone()],
            "dm_relays": [relay_url.clone()],
            "blossom_url": "",
            "service_url": "",
            "call_url": "",
        },
    }))
    .await;
    let bob_aid = bob["account_id"].as_str().unwrap().to_owned();
    let bob_pk = bob["nostr_public_key"].as_str().unwrap().to_owned();

    let alice = ffi_ok(json!({
        "command": "accounts_connect_nip46",
        "engine_handle": engine,
        "bunker_uri": bunker_uri,
        "display_name": "Alice Bunker",
        "endpoints": {
            "relays": [relay_url.clone()],
            "dm_relays": [relay_url.clone()],
            "blossom_url": "",
            "service_url": "",
            "call_url": "",
        },
    }))
    .await;
    let alice_aid = alice["account_id"].as_str().unwrap().to_owned();
    assert_eq!(
        alice["nostr_public_key"].as_str().unwrap(),
        alice_expected_pk
    );

    ffi_ok(json!({
        "command": "accounts_set_pin",
        "engine_handle": engine,
        "account_id": alice_aid,
        "pin": "246810",
    }))
    .await;

    let dm = ffi_ok(json!({
        "command": "conversations_create",
        "engine_handle": engine,
        "account_id": alice_aid,
        "plane": "nostr",
        "crypto_suite": "nip17",
        "kind": "direct",
        "title": "Bob",
        "invitees": [bob_pk],
    }))
    .await;
    let alice_cid = dm["conversation_id"].as_str().unwrap().to_owned();

    let send_res = ffi_ok(json!({
        "command": "messages_send_text",
        "engine_handle": engine,
        "account_id": alice_aid,
        "conversation_id": alice_cid,
        "client_id": Uuid::new_v4().to_string(),
        "text": "Signed via NIP-46 remote bunker!",
    }))
    .await;
    assert_eq!(send_res["state"], "accepted");

    // Verify Bob receives and unwraps the GiftWrap and authenticates `sender_pubkey == alice_expected_pk`!
    let deadline = Instant::now() + Duration::from_secs(6);
    let mut verified_bob_rx = false;
    while Instant::now() < deadline {
        let convs = ffi_ok(json!({
            "command": "conversations_list",
            "engine_handle": engine,
            "account_id": bob_aid,
        }))
        .await;
        if let Some(first) = convs.as_array().and_then(|a| a.first()) {
            let page = ffi_ok(json!({
                "command": "timeline_page",
                "engine_handle": engine,
                "account_id": bob_aid,
                "conversation_id": first["conversation_id"],
            }))
            .await;
            if let Some(m) = page["items"].as_array().and_then(|a| a.first()) {
                assert_eq!(m["decrypted_body"], "Signed via NIP-46 remote bunker!");
                assert_eq!(m["sender_external_id"], alice_expected_pk);
                verified_bob_rx = true;
                break;
            }
        }
        tokio::time::sleep(Duration::from_millis(120)).await;
    }
    assert!(
        verified_bob_rx,
        "Bob did not receive NIP-46 signed GiftWrap DM"
    );

    // Verify Pass 2 exponential PIN brute-force lockout!
    let _ = ffi_ok(json!({
        "command": "accounts_lock",
        "engine_handle": engine,
        "account_id": alice_aid,
    }))
    .await;
    for _ in 0..5 {
        let err = ffi_err(json!({
            "command": "accounts_unlock",
            "engine_handle": engine,
            "account_id": alice_aid,
            "pin": "000000",
        }))
        .await;
        assert_eq!(err, "crypto_failure");
    }
    // Now even the CORRECT PIN must be rejected during active cooldown window!
    let locked_out_err = ffi_err(json!({
        "command": "accounts_unlock",
        "engine_handle": engine,
        "account_id": alice_aid,
        "pin": "246810",
    }))
    .await;
    assert_eq!(locked_out_err, "resource_limit");

    bunker_task.abort();
    let _ = ffi_ok(json!({"command": "engine_close", "engine_handle": engine})).await;
    let _ = fs::remove_dir_all(&dir);
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn pass3_marmot_mls_backup_restore_self_update_and_ephemeral_outer_445() {
    let relay = Relay::start().await;
    let relay_url = relay.url.clone();

    let dir_a = temp_test_dir("p3a");
    let dir_b = temp_test_dir("p3b");
    let dir_a_restored = temp_test_dir("p3a_restored");

    let eng_a = ffi_ok(json!({"command": "engine_open", "data_dir": dir_a.to_string_lossy()}))
        .await["engine_handle"]
        .as_u64()
        .unwrap();
    let eng_b = ffi_ok(json!({"command": "engine_open", "data_dir": dir_b.to_string_lossy()}))
        .await["engine_handle"]
        .as_u64()
        .unwrap();

    let alice = ffi_ok(json!({
        "command": "accounts_create_nostr",
        "engine_handle": eng_a,
        "display_name": "Alice",
        "endpoints": {
            "relays": [relay_url.clone()],
            "dm_relays": [relay_url.clone()],
            "blossom_url": "",
            "service_url": "",
            "call_url": "",
        },
    }))
    .await;
    let aid = alice["account_id"].as_str().unwrap().to_owned();
    let apk = alice["nostr_public_key"].as_str().unwrap().to_owned();

    let bob = ffi_ok(json!({
        "command": "accounts_create_nostr",
        "engine_handle": eng_b,
        "display_name": "Bob",
        "endpoints": {
            "relays": [relay_url.clone()],
            "dm_relays": [relay_url.clone()],
            "blossom_url": "",
            "service_url": "",
            "call_url": "",
        },
    }))
    .await;
    let bid = bob["account_id"].as_str().unwrap().to_owned();
    let bpk = bob["nostr_public_key"].as_str().unwrap().to_owned();

    let _ = ffi_ok(json!({
        "command": "conversations_create",
        "engine_handle": eng_b,
        "account_id": bid,
        "plane": "nostr",
        "crypto_suite": "nip17",
        "kind": "direct",
        "title": "Alice",
        "invitees": [apk.clone()],
    }))
    .await;
    let _ = ffi_ok(
        json!({"command": "mls_publish_key_package", "engine_handle": eng_b, "account_id": bid}),
    )
    .await;
    tokio::time::sleep(Duration::from_millis(250)).await;

    let grp = ffi_ok(json!({
        "command": "conversations_create",
        "engine_handle": eng_a,
        "account_id": aid,
        "plane": "marmot",
        "crypto_suite": "marmot",
        "kind": "group",
        "title": "PCS Group",
        "invitees": [bpk.clone()],
    }))
    .await;
    let gid = grp["conversation_id"].as_str().unwrap().to_owned();

    // Wait for Bob to ingest Welcome
    let deadline = Instant::now() + Duration::from_secs(5);
    let mut b_gid = String::new();
    while Instant::now() < deadline {
        let b_convs = ffi_ok(
            json!({"command": "conversations_list", "engine_handle": eng_b, "account_id": bid}),
        )
        .await;
        if let Some(marmot_conv) = b_convs
            .as_array()
            .and_then(|a| a.iter().find(|c| c["plane"] == "marmot"))
        {
            b_gid = marmot_conv["conversation_id"].as_str().unwrap().to_owned();
            break;
        }
        tokio::time::sleep(Duration::from_millis(100)).await;
    }
    assert!(!b_gid.is_empty(), "Bob must receive Marmot Welcome");

    // Alice performs RFC 9420 PCS `self_update` leaf key rotation -> epoch advances!
    let updated_op = ffi_ok(json!({
        "command": "conversations_modify_membership",
        "engine_handle": eng_a,
        "account_id": aid,
        "conversation_id": gid,
        "action": "self_update",
    }))
    .await;
    assert_eq!(updated_op["state"], "accepted");
    let a_convs_after = ffi_ok(json!({
        "command": "conversations_list",
        "engine_handle": eng_a,
        "account_id": aid,
    }))
    .await;
    assert!(a_convs_after[0]["mls_epoch"].as_u64().unwrap() >= 2);
    tokio::time::sleep(Duration::from_millis(300)).await;

    // Export Alice's encrypted backup (including OpenMLS provider + group epoch state!)
    let backup_b64 = ffi_ok(json!({
        "command": "accounts_backup",
        "engine_handle": eng_a,
        "account_id": aid,
        "passphrase": "horse-battery-staple",
    }))
    .await["encrypted_bundle"]
        .as_str()
        .unwrap()
        .to_owned();
    let _ = ffi_ok(json!({"command": "engine_close", "engine_handle": eng_a})).await;

    // Restore Alice onto a brand-new engine/directory and verify Bob's post-rotation MLS message decrypts!
    let eng_a2 =
        ffi_ok(json!({"command": "engine_open", "data_dir": dir_a_restored.to_string_lossy()}))
            .await["engine_handle"]
            .as_u64()
            .unwrap();
    let restored = ffi_ok(json!({
        "command": "accounts_restore",
        "engine_handle": eng_a2,
        "encrypted_bundle": backup_b64,
        "passphrase": "horse-battery-staple",
    }))
    .await;
    let aid2 = restored["account_id"].as_str().unwrap().to_owned();
    let a2_convs = ffi_ok(json!({
        "command": "conversations_list",
        "engine_handle": eng_a2,
        "account_id": aid2,
    }))
    .await;
    let a2_gid = a2_convs[0]["conversation_id"].as_str().unwrap().to_owned();
    tokio::time::sleep(Duration::from_millis(250)).await;

    let _ = ffi_ok(json!({
        "command": "messages_send_text",
        "engine_handle": eng_b,
        "account_id": bid,
        "conversation_id": b_gid,
        "client_id": Uuid::new_v4().to_string(),
        "text": "Post-restore OpenMLS epoch verified!",
    }))
    .await;

    let deadline = Instant::now() + Duration::from_secs(5);
    let mut got_post_restore = false;
    while Instant::now() < deadline {
        let page = ffi_ok(json!({
            "command": "timeline_page",
            "engine_handle": eng_a2,
            "account_id": aid2,
            "conversation_id": a2_gid,
        }))
        .await;
        if page["items"].as_array().is_some_and(|arr| {
            arr.iter()
                .any(|m| m["decrypted_body"] == "Post-restore OpenMLS epoch verified!")
        }) {
            got_post_restore = true;
            break;
        }
        tokio::time::sleep(Duration::from_millis(120)).await;
    }
    assert!(
        got_post_restore,
        "Restored OpenMLS device failed to decrypt post-rotation message!"
    );

    // Verify MIP-02 sender metadata privacy: outer kind 445 events on the relay MUST NOT expose Alice's or Bob's static pubkey!
    let probe = Client::default();
    probe.add_relay(&relay_url).and_connect().await.unwrap();
    probe.connect().and_wait(Duration::from_secs(2)).await;
    let evs = probe
        .fetch_events(Filter::new().kind(Kind::Custom(445)))
        .timeout(Duration::from_secs(2))
        .await
        .unwrap();
    assert!(!evs.is_empty());
    for ev in evs.iter() {
        let outer_pk = ev.pubkey.to_hex();
        assert_ne!(
            outer_pk, apk,
            "kind 445 leaked Alice's static Nostr pubkey!"
        );
        assert_ne!(outer_pk, bpk, "kind 445 leaked Bob's static Nostr pubkey!");
    }

    let _ = ffi_ok(json!({"command": "engine_close", "engine_handle": eng_a2})).await;
    let _ = ffi_ok(json!({"command": "engine_close", "engine_handle": eng_b})).await;
    let _ = fs::remove_dir_all(&dir_a);
    let _ = fs::remove_dir_all(&dir_b);
    let _ = fs::remove_dir_all(&dir_a_restored);
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn pass4_and_pass5_bitchat_lz4_fragment_courier_flush_and_offline_mesh_call_audio() {
    // 1. Unit-verify pure-Rust BitChat LZ4 compressor/decompressor roundtrip + zip-bomb rejection
    let repetitive = "RelayChat offline emergency mesh beacon — ".repeat(5);
    let compressed = lz4_compress_bitchat(repetitive.as_bytes()).expect("should shrink");
    assert!(compressed.len() < repetitive.len());
    let roundtrip = lz4_decompress_bitchat(&compressed).expect("decompress");
    assert_eq!(roundtrip, repetitive.as_bytes());
    // Oversized header (> 4096 bytes) must fail immediately with PayloadTooLarge
    assert!(lz4_decompress_bitchat(&[0x20, 0x00, 0x10, b'a']).is_err());

    // 2. Verify BitChat 0x20 fragmentation + LZ4 decompression end-to-end through `mesh_ingest_gatt_frame`
    let dir_a = temp_test_dir("p4a");
    let dir_b = temp_test_dir("p4b");
    let eng_a = ffi_ok(json!({"command": "engine_open", "data_dir": dir_a.to_string_lossy()}))
        .await["engine_handle"]
        .as_u64()
        .unwrap();
    let eng_b = ffi_ok(json!({"command": "engine_open", "data_dir": dir_b.to_string_lossy()}))
        .await["engine_handle"]
        .as_u64()
        .unwrap();

    let alice = ffi_ok(json!({
        "command": "accounts_create_local",
        "engine_handle": eng_a,
        "display_name": "Alice Mesh",
    }))
    .await;
    let aid = alice["account_id"].as_str().unwrap().to_owned();

    let bob = ffi_ok(json!({
        "command": "accounts_create_local",
        "engine_handle": eng_b,
        "display_name": "Bob Mesh",
    }))
    .await;
    let bid = bob["account_id"].as_str().unwrap().to_owned();

    // Inject a BitChat peer announce + fragmented LZ4 public message into Alice!
    let ext_sign = ed25519_dalek::SigningKey::from_bytes(&[0x55u8; 32]);
    let ext_noise_pub = [0x66u8; 32];
    let ann_pkt = build_signed_bitchat_announcement(
        "field-medic",
        &ext_noise_pub,
        &ext_sign.to_bytes(),
        1_710_000_000_000,
        5,
    )
    .unwrap();
    ffi_ok(json!({
        "command": "mesh_ingest_gatt_frame",
        "engine_handle": eng_a,
        "account_id": aid,
        "source_tag": 7,
        "frame_b64": BASE64_STD.encode(ann_pkt.encode(false).unwrap()),
    }))
    .await;

    let mut pub_pkt = BitchatWirePacket {
        version: BITCHAT_WIRE_VERSION_V1,
        msg_type: BITCHAT_TYPE_PUBLIC_MESSAGE,
        ttl: 5,
        timestamp_ms: 1_710_000_000_500,
        sender_id: bitchat_peer_id_from_noise_pub(&ext_noise_pub),
        recipient_id: None,
        payload: repetitive.as_bytes().to_vec(),
        signature: None,
        is_compressed: false,
    };
    pub_pkt.compress_payload_if_beneficial();
    assert!(pub_pkt.is_compressed);
    pub_pkt.sign(&ext_sign.to_bytes()).unwrap();
    let fragments = pub_pkt.fragment(55).unwrap();
    assert!(fragments.len() >= 2);
    for f in fragments {
        assert_eq!(f.msg_type, BITCHAT_TYPE_FRAGMENT);
        ffi_ok(json!({
            "command": "mesh_ingest_gatt_frame",
            "engine_handle": eng_a,
            "account_id": aid,
            "source_tag": 7,
            "frame_b64": BASE64_STD.encode(f.encode(false).unwrap()),
        }))
        .await;
    }
    let a_convs =
        ffi_ok(json!({"command": "conversations_list", "engine_handle": eng_a, "account_id": aid}))
            .await;
    let bc_conv = a_convs
        .as_array()
        .unwrap()
        .iter()
        .find(|c| c["plane"] == "bitchat")
        .expect("bitchat public channel created");
    let bc_page = ffi_ok(json!({
        "command": "timeline_page",
        "engine_handle": eng_a,
        "account_id": aid,
        "conversation_id": bc_conv["conversation_id"],
    }))
    .await;
    assert_eq!(
        bc_page["items"][0]["decrypted_body"].as_str().unwrap(),
        repetitive
    );

    // 3. Pass 5: Offline E2EE Call over RelayMesh GATT frames (`start_call` -> invite -> `join_call(None)` -> `calls_send_mesh_frame` -> `callMediaFrame`)
    let _ = ffi_ok(json!({"command": "mesh_start", "engine_handle": eng_a, "account_id": aid, "mode": "balanced"})).await;
    let _ = ffi_ok(json!({"command": "mesh_start", "engine_handle": eng_b, "account_id": bid, "mode": "balanced"})).await;

    // Exchange GATT announce frames between Alice and Bob
    for frame in ffi_ok(json!({"command": "mesh_drain_gatt_frames", "engine_handle": eng_a}))
        .await
        .as_array()
        .unwrap()
    {
        let _ = ffi_ok(json!({
            "command": "mesh_ingest_gatt_frame",
            "engine_handle": eng_b,
            "account_id": bid,
            "source_tag": 1,
            "frame_b64": frame,
        }))
        .await;
    }
    for frame in ffi_ok(json!({"command": "mesh_drain_gatt_frames", "engine_handle": eng_b}))
        .await
        .as_array()
        .unwrap()
    {
        let _ = ffi_ok(json!({
            "command": "mesh_ingest_gatt_frame",
            "engine_handle": eng_a,
            "account_id": aid,
            "source_tag": 2,
            "frame_b64": frame,
        }))
        .await;
    }

    let b_peers = ffi_ok(json!({"command": "peers_list", "engine_handle": eng_b, "account_id": bid, "plane": "relaymesh"})).await;
    let alice_mesh_ext = b_peers[0]["external_id"].as_str().unwrap().to_owned();
    let _ = ffi_ok(json!({
        "command": "conversations_create",
        "engine_handle": eng_b,
        "account_id": bid,
        "plane": "relaymesh",
        "crypto_suite": "noise",
        "kind": "direct",
        "title": "Alice Mesh",
        "invitees": [alice_mesh_ext],
    }))
    .await;
    let a_peers = ffi_ok(json!({"command": "peers_list", "engine_handle": eng_a, "account_id": aid, "plane": "relaymesh"})).await;
    let bob_ext = a_peers[0]["external_id"].as_str().unwrap().to_owned();
    let a_dm = ffi_ok(json!({
        "command": "conversations_create",
        "engine_handle": eng_a,
        "account_id": aid,
        "plane": "relaymesh",
        "crypto_suite": "noise",
        "kind": "direct",
        "title": "Bob Mesh",
        "invitees": [bob_ext],
    }))
    .await;
    let a_cid = a_dm["conversation_id"].as_str().unwrap().to_owned();

    // Alice starts a call over offline RelayMesh -> Noise handshake + E2EE call invite exchanged over GATT!
    let call = ffi_ok(json!({
        "command": "calls_start",
        "engine_handle": eng_a,
        "account_id": aid,
        "conversation_id": a_cid,
        "video": false,
    }))
    .await;
    let call_id = call["call_id"].as_str().unwrap().to_owned();

    // Pump 4 GATT half-duplex rounds to finish Noise IK/XX handshake + deliver E2EE call invite!
    for _ in 0..4 {
        for f in ffi_ok(json!({"command": "mesh_drain_gatt_frames", "engine_handle": eng_a}))
            .await
            .as_array()
            .unwrap()
        {
            let _ = ffi_ok(json!({
                "command": "mesh_ingest_gatt_frame",
                "engine_handle": eng_b,
                "account_id": bid,
                "source_tag": 1,
                "frame_b64": f,
            }))
            .await;
        }
        for f in ffi_ok(json!({"command": "mesh_drain_gatt_frames", "engine_handle": eng_b}))
            .await
            .as_array()
            .unwrap()
        {
            let _ = ffi_ok(json!({
                "command": "mesh_ingest_gatt_frame",
                "engine_handle": eng_a,
                "account_id": aid,
                "source_tag": 2,
                "frame_b64": f,
            }))
            .await;
        }
    }

    let b_convs =
        ffi_ok(json!({"command": "conversations_list", "engine_handle": eng_b, "account_id": bid}))
            .await;
    let b_cid = b_convs
        .as_array()
        .unwrap()
        .iter()
        .find(|c| c["plane"] == "relaymesh" && c["kind"] == "direct")
        .expect("Bob direct mesh conversation created")["conversation_id"]
        .as_str()
        .unwrap()
        .to_owned();

    // Bob joins call WITHOUT passing invitation_capability (proving Pass 5 auto-lookup!)
    let b_joined = ffi_ok(json!({
        "command": "calls_join",
        "engine_handle": eng_b,
        "account_id": bid,
        "call_id": call_id,
        "conversation_id": b_cid,
    }))
    .await;
    assert_eq!(b_joined["state"], "connected");
    assert_eq!(b_joined["key_fingerprint"], call["key_fingerprint"]);

    // Capture Bob's latest sequence before sending live encrypted audio frame
    let pre_events = ffi_ok(json!({"command": "events_wait", "engine_handle": eng_b, "after_sequence": 0, "timeout_ms": 20})).await;
    let after_seq = pre_events
        .as_array()
        .and_then(|arr| arr.last())
        .and_then(|ev| ev["sequence"].as_u64())
        .unwrap_or(0);

    // Alice transmits an encrypted Opus/PCM audio frame over RelayMesh!
    let sample_audio = b"OPUS_E2EE_OFFLINE_VOICE_FRAME_001";
    let sent_mesh = ffi_ok(json!({
        "command": "calls_send_mesh_frame",
        "engine_handle": eng_a,
        "account_id": aid,
        "call_id": call_id,
        "frame_b64": BASE64_STD.encode(sample_audio),
    }))
    .await;
    assert!(sent_mesh["sent_frames"].as_u64().unwrap() >= 1);

    for f in ffi_ok(json!({"command": "mesh_drain_gatt_frames", "engine_handle": eng_a}))
        .await
        .as_array()
        .unwrap()
    {
        let _ = ffi_ok(json!({
            "command": "mesh_ingest_gatt_frame",
            "engine_handle": eng_b,
            "account_id": bid,
            "source_tag": 1,
            "frame_b64": f,
        }))
        .await;
    }

    let b_events = ffi_ok(json!({"command": "events_wait", "engine_handle": eng_b, "after_sequence": after_seq, "timeout_ms": 500})).await;
    let media_ev = b_events
        .as_array()
        .unwrap()
        .iter()
        .find(|ev| ev["type"] == "callMediaFrame")
        .expect("Bob must emit callMediaFrame after decrypting offline mesh call audio!");
    let decoded_audio = BASE64_STD
        .decode(media_ev["payload"]["frame_b64"].as_str().unwrap())
        .unwrap();
    assert_eq!(decoded_audio, sample_audio);

    let _ = ffi_ok(json!({"command": "engine_close", "engine_handle": eng_a})).await;
    let _ = ffi_ok(json!({"command": "engine_close", "engine_handle": eng_b})).await;
    let _ = fs::remove_dir_all(&dir_a);
    let _ = fs::remove_dir_all(&dir_b);
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn pass15_cross_account_call_join_cannot_steal_stored_capability() {
    let dir = temp_test_dir("p15_call_iso");
    let eng = ffi_ok(json!({"command": "engine_open", "data_dir": dir.to_string_lossy()}))
        .await["engine_handle"]
        .as_u64()
        .unwrap();

    let alice = ffi_ok(json!({
        "command": "accounts_create_local",
        "engine_handle": eng,
        "display_name": "Alice",
    }))
    .await;
    let aid = alice["account_id"].as_str().unwrap().to_owned();

    let mallory = ffi_ok(json!({
        "command": "accounts_create_local",
        "engine_handle": eng,
        "display_name": "Mallory",
    }))
    .await;
    let mid = mallory["account_id"].as_str().unwrap().to_owned();

    let a_dm = ffi_ok(json!({
        "command": "conversations_create",
        "engine_handle": eng,
        "account_id": aid,
        "plane": "relaymesh",
        "crypto_suite": "noise",
        "kind": "direct",
        "title": "Peer",
        "invitees": ["a".repeat(64)],
    }))
    .await;
    let a_cid = a_dm["conversation_id"].as_str().unwrap().to_owned();

    let call = ffi_ok(json!({
        "command": "calls_start",
        "engine_handle": eng,
        "account_id": aid,
        "conversation_id": a_cid,
        "video": false,
    }))
    .await;
    let call_id = call["call_id"].as_str().unwrap().to_owned();

    let m_dm = ffi_ok(json!({
        "command": "conversations_create",
        "engine_handle": eng,
        "account_id": mid,
        "plane": "relaymesh",
        "crypto_suite": "noise",
        "kind": "direct",
        "title": "Peer",
        "invitees": ["b".repeat(64)],
    }))
    .await;
    let m_cid = m_dm["conversation_id"].as_str().unwrap().to_owned();

    // Mallory on the same engine must be rejected before touching Alice's call or capability.
    let err = ffi_err(json!({
        "command": "calls_join",
        "engine_handle": eng,
        "account_id": mid,
        "call_id": call_id,
        "conversation_id": m_cid,
    }))
    .await;
    assert_eq!(err, "invalid_request");

    let _ = ffi_ok(json!({"command": "engine_close", "engine_handle": eng})).await;
    let _ = fs::remove_dir_all(&dir);
}

#[test]
fn pass20_mesh_peer_block_and_key_swap_quarantine_by_fingerprint() {
    let dir = temp_test_dir("p20_mesh_fp");
    let store = relaychat_nostr::store::ClientStore::open_in_dir(&dir).unwrap();
    let acct = store.create_local_account(Some("Alice")).unwrap();
    let noise_pub = [0x11u8; 32];
    let sign_pub_1 = [0x22u8; 32];
    let sign_pub_2 = [0x33u8; 32];
    let fp = relaychat_nostr::crypto::sha256_hex(&noise_pub);
    let ext_1 = format!(
        "mesh:{}:{}",
        BASE64_STD.encode(noise_pub),
        BASE64_STD.encode(sign_pub_1)
    );
    let ext_2 = format!(
        "mesh:{}:{}",
        BASE64_STD.encode(noise_pub),
        BASE64_STD.encode(sign_pub_2)
    );

    let (peer_1, changed_1) = store
        .upsert_mesh_peer_checked(&acct.account_id, "relaymesh", &ext_1, &fp, Some("Bob"))
        .unwrap();
    assert!(!changed_1);
    assert!(!store.is_peer_blocked(&acct.account_id, "relaymesh", &fp));
    assert!(!store.is_peer_identity_changed(&acct.account_id, "relaymesh", &fp));

    // Blocking by peer_id must match lookups by mesh fingerprint (not only `mesh:<noise>:<sign>`).
    store
        .set_peer_trust(&acct.account_id, &peer_1.peer_id, "blocked")
        .unwrap();
    assert!(store.is_peer_blocked(&acct.account_id, "relaymesh", &fp));

    // Unblock and verify swapping the Ed25519 signing key under the same Noise fingerprint triggers quarantine.
    store
        .set_peer_trust(&acct.account_id, &peer_1.peer_id, "pinned")
        .unwrap();
    let (_, changed_2) = store
        .upsert_mesh_peer_checked(&acct.account_id, "relaymesh", &ext_2, &fp, Some("Bob"))
        .unwrap();
    assert!(
        changed_2,
        "swapping signing key under same Noise fingerprint must quarantine peer"
    );
    assert!(store.is_peer_identity_changed(&acct.account_id, "relaymesh", &fp));

    let _ = fs::remove_dir_all(&dir);
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn pass21_blocked_peer_cannot_start_call_and_edit_enforces_length_bounds() {
    let eng = relaychat_nostr::engine::RelayChatEngine::open(None).unwrap();
    let alice = eng.store.create_local_account(Some("Alice")).unwrap();
    let noise_pub = [0x44u8; 32];
    let fp = relaychat_nostr::crypto::sha256_hex(&noise_pub);
    let ext = format!(
        "mesh:{}:{}",
        BASE64_STD.encode(noise_pub),
        BASE64_STD.encode([0x55u8; 32])
    );
    let (peer, _) = eng
        .store
        .upsert_mesh_peer_checked(&alice.account_id, "relaymesh", &ext, &fp, Some("Peer"))
        .unwrap();
    let dm = eng
        .create_conversation(
            &alice.account_id,
            "relaymesh",
            "noise",
            "direct",
            "Peer",
            std::slice::from_ref(&fp),
        )
        .await
        .unwrap();

    // Oversized edit (> 4096B on relaymesh) must be rejected.
    let sent = eng
        .send_text_in_conversation(
            &alice.account_id,
            &dm.conversation_id,
            "p21-c1",
            "hello",
            None,
            None,
        )
        .await
        .unwrap();
    let mid = sent.message_id.unwrap();
    let edit_err = eng
        .edit_or_redact_message(
            &alice.account_id,
            &dm.conversation_id,
            &mid,
            Some(&"x".repeat(4097)),
        )
        .await
        .unwrap_err();
    assert_eq!(
        edit_err,
        relaychat_nostr::session::EngineError::PayloadTooLarge
    );

    // Block peer and verify start_call and send_encrypted_attachment are rejected.
    eng.store
        .set_peer_trust(&alice.account_id, &peer.peer_id, "blocked")
        .unwrap();
    let call_err = eng
        .start_call(&alice.account_id, &dm.conversation_id, false)
        .await
        .unwrap_err();
    assert_eq!(
        call_err,
        relaychat_nostr::session::EngineError::InvalidRecipient
    );

    let att_err = eng
        .send_encrypted_attachment(
            &alice.account_id,
            &dm.conversation_id,
            "p21-att",
            "/nonexistent",
            None,
        )
        .await
        .unwrap_err();
    assert_eq!(
        att_err,
        relaychat_nostr::session::EngineError::InvalidRecipient
    );

    eng.shutdown().await;
}
