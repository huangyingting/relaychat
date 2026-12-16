#[allow(dead_code)]
mod support;

use std::fs;
use std::net::TcpListener;
use std::path::PathBuf;
use std::process::{Command, Stdio};
use std::time::{Duration, Instant};

use base64::Engine;
use base64::engine::general_purpose::{STANDARD as B64_STD, URL_SAFE_NO_PAD as B64_URL_NP};
use futures_util::StreamExt;
use hmac::{Hmac, Mac};
use nostr_sdk::prelude::{Keys, ToBech32};
use relaychat_nostr::ffi::request_json;
use serde_json::{Value, json};
use sha2::Sha256;
use support::Relay;
use uuid::Uuid;

fn ffi_call(request: Value) -> Value {
    let raw = serde_json::to_vec(&request).expect("serialize ffi payload");
    let text = request_json(&raw);
    serde_json::from_str(&text).expect("json response")
}

async fn ffi_ok(request: Value) -> Value {
    tokio::task::spawn_blocking(move || {
        let resp = ffi_call(request.clone());
        assert_eq!(resp["ok"], true, "FFI call failed for {request}: {resp}");
        resp["result"].clone()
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

struct ChildGuard {
    child: std::process::Child,
    cleanup_paths: Vec<PathBuf>,
}

impl Drop for ChildGuard {
    fn drop(&mut self) {
        let _ = self.child.kill();
        let _ = self.child.wait();
        for p in &self.cleanup_paths {
            if p.is_dir() {
                let _ = fs::remove_dir_all(p);
            } else {
                let _ = fs::remove_file(p);
            }
        }
    }
}

fn ensure_rust_relaychatd_bin() -> PathBuf {
    let manifest_dir = PathBuf::from(env!("CARGO_MANIFEST_DIR"));
    let svc_dir = manifest_dir.join("../../services/relaychatd");
    let rel = svc_dir.join("target/release/relaychatd");
    if rel.is_file() {
        return rel;
    }
    let dbg = svc_dir.join("target/debug/relaychatd");
    if !dbg.is_file() {
        let st = Command::new("cargo")
            .current_dir(&svc_dir)
            .args(["build", "--bin", "relaychatd"])
            .status()
            .expect("build relaychatd");
        assert!(st.success());
    }
    dbg
}

fn ensure_relaychat_bot_bin() -> PathBuf {
    let manifest_dir = PathBuf::from(env!("CARGO_MANIFEST_DIR"));
    let rel = manifest_dir.join("target/release/relaychat_bot");
    if rel.is_file() {
        return rel;
    }
    let dbg = manifest_dir.join("target/debug/relaychat_bot");
    if !dbg.is_file() {
        let st = Command::new("cargo")
            .current_dir(&manifest_dir)
            .args(["build", "--bin", "relaychat_bot"])
            .status()
            .expect("build relaychat_bot");
        assert!(st.success());
    }
    dbg
}

async fn spawn_relaychatd(relay_url: &str) -> (String, ChildGuard) {
    let bin = ensure_rust_relaychatd_bin();
    let port = free_port();
    let url = format!("http://127.0.0.1:{port}");
    let dir = std::env::temp_dir().join(format!("rc_e2e_svc_{}", Uuid::new_v4()));
    fs::create_dir_all(&dir).unwrap();
    let child = Command::new(&bin)
        .args(["--listen", &format!("127.0.0.1:{port}")])
        .arg("--db")
        .arg(dir.join("relaychatd.sqlite3"))
        .arg("--blob-dir")
        .arg(dir.join("blobs"))
        .args(["--public-url", &url, "--relays", relay_url])
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .spawn()
        .expect("spawn relaychatd");
    let guard = ChildGuard {
        child,
        cleanup_paths: vec![dir],
    };
    let client = reqwest::Client::builder().no_proxy().build().unwrap();
    let start = Instant::now();
    while start.elapsed() < Duration::from_secs(10) {
        if let Ok(r) = client.get(format!("{url}/health")).send().await
            && r.status().is_success()
        {
            return (url, guard);
        }
        tokio::time::sleep(Duration::from_millis(50)).await;
    }
    panic!("relaychatd failed health check");
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn e2e_encrypted_inline_thumbnail_blossom_range_and_progress() {
    relaychat_nostr::ensure_crypto_provider();
    let relay = Relay::start().await;
    let (svc_url, _svc_guard) = spawn_relaychatd(&relay.url).await;

    let dir_a = std::env::temp_dir().join(format!("rc_e2e_thumb_a_{}", Uuid::new_v4()));
    let dir_b = std::env::temp_dir().join(format!("rc_e2e_thumb_b_{}", Uuid::new_v4()));
    fs::create_dir_all(&dir_a).unwrap();
    fs::create_dir_all(&dir_b).unwrap();

    let h_a = ffi_ok(json!({"command": "engine_open", "data_dir": dir_a.to_string_lossy()})).await
        ["engine_handle"]
        .as_u64()
        .unwrap();
    let h_b = ffi_ok(json!({"command": "engine_open", "data_dir": dir_b.to_string_lossy()})).await
        ["engine_handle"]
        .as_u64()
        .unwrap();

    let endpoints = json!({
        "relays": [relay.url],
        "dm_relays": [relay.url],
        "blossom_url": svc_url,
        "service_url": svc_url,
        "call_url": svc_url,
    });
    let alice = ffi_ok(json!({
        "command": "accounts_create_nostr",
        "engine_handle": h_a,
        "display_name": "Alice",
        "endpoints": endpoints,
    }))
    .await;
    let bob = ffi_ok(json!({
        "command": "accounts_create_nostr",
        "engine_handle": h_b,
        "display_name": "Bob",
        "endpoints": endpoints,
    }))
    .await;
    let a_id = alice["account_id"].as_str().unwrap().to_owned();
    let b_id = bob["account_id"].as_str().unwrap().to_owned();
    let b_pk = bob["nostr_public_key"].as_str().unwrap().to_owned();
    tokio::time::sleep(Duration::from_millis(300)).await;

    let conv = ffi_ok(json!({
        "command": "conversations_create",
        "engine_handle": h_a,
        "account_id": a_id,
        "plane": "nostr",
        "crypto_suite": "nip17",
        "kind": "direct",
        "title": "Bob",
        "invitees": [b_pk],
    }))
    .await;
    let cid = conv["conversation_id"].as_str().unwrap().to_owned();

    // Create a >4 KiB dummy JPEG-like payload + explicit 64px inline preview thumbnail
    let mut big_img = vec![0xFF, 0xD8, 0xFF, 0xDB];
    big_img.extend_from_slice(&vec![0x42u8; 8192]);
    big_img.extend_from_slice(&[0xFF, 0xD9]);
    let img_path = dir_a.join("photo.jpg");
    fs::write(&img_path, &big_img).unwrap();
    let thumb_b64 = B64_STD.encode(b"\xFF\xD8\xFF\xE0MINI-THUMB\xFF\xD9");

    let sent = ffi_ok(json!({
        "command": "attachments_send",
        "engine_handle": h_a,
        "account_id": a_id,
        "conversation_id": cid,
        "client_id": Uuid::new_v4().to_string(),
        "file_path": img_path.to_string_lossy(),
        "mime_type": "image/jpeg",
        "thumbnail_b64": thumb_b64,
    }))
    .await;
    let blob_url = sent["attachment"]["url"].as_str().unwrap().to_owned();
    assert_eq!(sent["attachment"]["thumbnail_b64"], thumb_b64);

    // Verify streaming Blossom HEAD & Range 206 on pure-Rust relaychatd!
    let http = reqwest::Client::builder().no_proxy().build().unwrap();
    let head_r = http.head(&blob_url).send().await.unwrap();
    assert_eq!(head_r.status().as_u16(), 200);
    assert_eq!(head_r.headers().get("accept-ranges").unwrap(), "bytes");
    let part_r = http
        .get(&blob_url)
        .header("Range", "bytes=0-15")
        .send()
        .await
        .unwrap();
    assert_eq!(part_r.status().as_u16(), 206);
    assert_eq!(part_r.bytes().await.unwrap().len(), 16);

    // Bob receives NIP-17 kind-15 with encrypted inline thumbnail BEFORE downloading full blob!
    let mut bob_att: Option<Value> = None;
    let start = Instant::now();
    while start.elapsed() < Duration::from_secs(6) {
        let snap =
            ffi_ok(json!({"command": "state_snapshot", "engine_handle": h_b, "account_id": b_id}))
                .await;
        if let Some(c0) = snap["conversations"].as_array().and_then(|a| a.first()) {
            let tl = ffi_ok(json!({
                "command": "timeline_page",
                "engine_handle": h_b,
                "account_id": b_id,
                "conversation_id": c0["conversation_id"],
            }))
            .await;
            if let Some(att) = tl["items"]
                .as_array()
                .and_then(|a| a.first())
                .and_then(|m| m["attachments"].as_array())
                .and_then(|a| a.first())
            {
                bob_att = Some(att.clone());
                break;
            }
        }
        tokio::time::sleep(Duration::from_millis(120)).await;
    }
    let bob_att = bob_att.expect("Bob did not receive kind-15 attachment");
    assert_eq!(
        bob_att["thumbnail_b64"], thumb_b64,
        "Inline encrypted thumbnail must arrive before full download"
    );
    assert!(bob_att["local_cache_path"].is_null());

    // Now Bob downloads & decrypts full ciphertext from Rust relaychatd Blossom
    let dl = ffi_ok(json!({
        "command": "attachments_download",
        "engine_handle": h_b,
        "account_id": b_id,
        "attachment_id": bob_att["attachment_id"],
    }))
    .await;
    let on_disk = fs::read(dl["local_cache_path"].as_str().unwrap()).unwrap();
    assert!(on_disk.starts_with(b"RCAT1"));
    assert_ne!(on_disk, big_img);
    let read_res = ffi_ok(json!({
        "command": "attachments_read_bytes",
        "engine_handle": h_b,
        "account_id": b_id,
        "attachment_id": bob_att["attachment_id"],
    }))
    .await;
    let decrypted = base64::engine::general_purpose::STANDARD
        .decode(read_res["bytes_b64"].as_str().unwrap())
        .unwrap();
    assert_eq!(decrypted, big_img);

    ffi_ok(json!({"command": "engine_close", "engine_handle": h_a})).await;
    ffi_ok(json!({"command": "engine_close", "engine_handle": h_b})).await;
    let _ = fs::remove_dir_all(&dir_a);
    let _ = fs::remove_dir_all(&dir_b);
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn e2e_nip13_pow_blocks_stranger_and_allows_trusted_sender() {
    relaychat_nostr::ensure_crypto_provider();
    let relay = Relay::start().await;

    let dirs: Vec<PathBuf> = (0..3)
        .map(|i| {
            let d = std::env::temp_dir().join(format!("rc_e2e_pow_{i}_{}", Uuid::new_v4()));
            fs::create_dir_all(&d).unwrap();
            d
        })
        .collect();
    let mut handles = Vec::new();
    for d in &dirs {
        handles.push(
            ffi_ok(json!({"command": "engine_open", "data_dir": d.to_string_lossy()})).await
                ["engine_handle"]
                .as_u64()
                .unwrap(),
        );
    }
    let ep = json!({
        "relays": [relay.url],
        "dm_relays": [relay.url],
        "blossom_url": "",
        "service_url": "",
        "call_url": "",
    });
    let bob = ffi_ok(json!({"command": "accounts_create_nostr", "engine_handle": handles[0], "display_name": "Bob", "endpoints": ep})).await;
    let alice = ffi_ok(json!({"command": "accounts_create_nostr", "engine_handle": handles[1], "display_name": "Alice", "endpoints": ep})).await;
    let charlie = ffi_ok(json!({"command": "accounts_create_nostr", "engine_handle": handles[2], "display_name": "Charlie", "endpoints": ep})).await;

    let b_id = bob["account_id"].as_str().unwrap().to_owned();
    let b_pk = bob["nostr_public_key"].as_str().unwrap().to_owned();
    let a_id = alice["account_id"].as_str().unwrap().to_owned();
    let a_pk = alice["nostr_public_key"].as_str().unwrap().to_owned();
    let c_id = charlie["account_id"].as_str().unwrap().to_owned();
    tokio::time::sleep(Duration::from_millis(300)).await;

    // Bob enables strict 20-bit NIP-13 PoW anti-spam for unknown senders, and trusts Alice!
    ffi_ok(json!({
        "command": "settings_put",
        "engine_handle": handles[0],
        "account_id": b_id,
        "name": "privacy.nip13_min_pow",
        "value": "20",
    }))
    .await;
    let bob_alice_conv = ffi_ok(json!({
        "command": "conversations_create",
        "engine_handle": handles[0],
        "account_id": b_id,
        "plane": "nostr",
        "crypto_suite": "nip17",
        "kind": "direct",
        "title": "Alice",
        "invitees": [a_pk],
    }))
    .await;
    let snap_b = ffi_ok(
        json!({"command": "state_snapshot", "engine_handle": handles[0], "account_id": b_id}),
    )
    .await;
    let alice_peer_id = snap_b["peers"]
        .as_array()
        .unwrap()
        .iter()
        .find(|p| p["external_id"] == a_pk)
        .unwrap()["peer_id"]
        .as_str()
        .unwrap()
        .to_owned();
    ffi_ok(json!({
        "command": "peers_set_trust",
        "engine_handle": handles[0],
        "account_id": b_id,
        "peer_id": alice_peer_id,
        "trust": "verified",
    }))
    .await;

    // Stranger Charlie sends 0-PoW spam DM
    let c_conv = ffi_ok(json!({
        "command": "conversations_create",
        "engine_handle": handles[2],
        "account_id": c_id,
        "plane": "nostr",
        "crypto_suite": "nip17",
        "kind": "direct",
        "title": "Bob",
        "invitees": [b_pk],
    }))
    .await;
    ffi_ok(json!({
        "command": "messages_send_text",
        "engine_handle": handles[2],
        "account_id": c_id,
        "conversation_id": c_conv["conversation_id"],
        "client_id": Uuid::new_v4().to_string(),
        "text": "BUY CRYPTO SPAM",
    }))
    .await;

    // Trusted Alice sends legitimate 0-PoW DM
    let a_conv = ffi_ok(json!({
        "command": "conversations_create",
        "engine_handle": handles[1],
        "account_id": a_id,
        "plane": "nostr",
        "crypto_suite": "nip17",
        "kind": "direct",
        "title": "Bob",
        "invitees": [b_pk],
    }))
    .await;
    ffi_ok(json!({
        "command": "messages_send_text",
        "engine_handle": handles[1],
        "account_id": a_id,
        "conversation_id": a_conv["conversation_id"],
        "client_id": Uuid::new_v4().to_string(),
        "text": "Hello from trusted Alice",
    }))
    .await;

    // Wait for Alice's message to arrive on Bob
    let mut alice_delivered = false;
    let start = Instant::now();
    while start.elapsed() < Duration::from_secs(6) {
        let tl = ffi_ok(json!({
            "command": "timeline_page",
            "engine_handle": handles[0],
            "account_id": b_id,
            "conversation_id": bob_alice_conv["conversation_id"],
        }))
        .await;
        if tl["items"].as_array().is_some_and(|a| {
            a.iter()
                .any(|m| m["decrypted_body"] == "Hello from trusted Alice")
        }) {
            alice_delivered = true;
            break;
        }
        tokio::time::sleep(Duration::from_millis(120)).await;
    }
    assert!(alice_delivered, "Trusted Alice DM must bypass NIP-13 PoW");

    // Verify Charlie's 0-PoW spam was dropped completely!
    let search_spam = ffi_ok(json!({
        "command": "messages_search",
        "engine_handle": handles[0],
        "account_id": b_id,
        "query": "BUY CRYPTO SPAM",
    }))
    .await;
    assert_eq!(
        search_spam.as_array().unwrap().len(),
        0,
        "0-PoW stranger DM must be blocked by NIP-13 PoW gate"
    );

    for h in handles {
        ffi_ok(json!({"command": "engine_close", "engine_handle": h})).await;
    }
    for d in dirs {
        let _ = fs::remove_dir_all(&d);
    }
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn e2e_multi_device_continuous_self_sync_and_openmls_auto_welcome_resync() {
    relaychat_nostr::ensure_crypto_provider();
    let relay = Relay::start().await;
    let ep = json!({
        "relays": [relay.url],
        "dm_relays": [relay.url],
        "blossom_url": "",
        "service_url": "",
        "call_url": "",
    });

    // --- Part A: Continuous self-addressed NIP-17 multi-device sync (#9) ---
    let shared_keys = Keys::generate();
    let shared_nsec = shared_keys.secret_key().to_bech32().unwrap();
    let dir_d1 = std::env::temp_dir().join(format!("rc_e2e_sync_d1_{}", Uuid::new_v4()));
    let dir_d2 = std::env::temp_dir().join(format!("rc_e2e_sync_d2_{}", Uuid::new_v4()));
    fs::create_dir_all(&dir_d1).unwrap();
    fs::create_dir_all(&dir_d2).unwrap();

    let h_d1 = ffi_ok(json!({"command": "engine_open", "data_dir": dir_d1.to_string_lossy()}))
        .await["engine_handle"]
        .as_u64()
        .unwrap();
    let h_d2 = ffi_ok(json!({"command": "engine_open", "data_dir": dir_d2.to_string_lossy()}))
        .await["engine_handle"]
        .as_u64()
        .unwrap();
    let d1 = ffi_ok(json!({
        "command": "accounts_import_nostr",
        "engine_handle": h_d1,
        "display_name": "Phone",
        "secret_input": shared_nsec,
        "endpoints": ep,
    }))
    .await;
    let d2 = ffi_ok(json!({
        "command": "accounts_import_nostr",
        "engine_handle": h_d2,
        "display_name": "Desktop",
        "secret_input": shared_nsec,
        "endpoints": ep,
    }))
    .await;
    let d1_id = d1["account_id"].as_str().unwrap().to_owned();
    let d2_id = d2["account_id"].as_str().unwrap().to_owned();
    tokio::time::sleep(Duration::from_millis(400)).await;

    // Phone updates DM policy + pinned message -> Desktop must auto-sync via self-addressed NIP-17!
    ffi_ok(json!({
        "command": "settings_put",
        "engine_handle": h_d1,
        "account_id": d1_id,
        "name": "privacy.dm_policy",
        "value": "contacts_only",
    }))
    .await;
    ffi_ok(json!({
        "command": "settings_put",
        "engine_handle": h_d1,
        "account_id": d1_id,
        "name": "pinned_msg:room-1",
        "value": "msg-999",
    }))
    .await;

    let mut synced = false;
    let start = Instant::now();
    while start.elapsed() < Duration::from_secs(6) {
        let pol = ffi_ok(json!({
            "command": "settings_get",
            "engine_handle": h_d2,
            "account_id": d2_id,
            "name": "privacy.dm_policy",
        }))
        .await;
        let pin = ffi_ok(json!({
            "command": "settings_get",
            "engine_handle": h_d2,
            "account_id": d2_id,
            "name": "pinned_msg:room-1",
        }))
        .await;
        if pol["value"] == "contacts_only" && pin["value"] == "msg-999" {
            synced = true;
            break;
        }
        tokio::time::sleep(Duration::from_millis(120)).await;
    }
    assert!(
        synced,
        "Device 2 did not receive self-addressed NIP-17 multi-device sync"
    );

    ffi_ok(json!({"command": "engine_close", "engine_handle": h_d1})).await;
    ffi_ok(json!({"command": "engine_close", "engine_handle": h_d2})).await;
    let _ = fs::remove_dir_all(&dir_d1);
    let _ = fs::remove_dir_all(&dir_d2);

    // --- Part B: OpenMLS stale-epoch automatic Welcome resync (#9) ---
    let dir_a = std::env::temp_dir().join(format!("rc_e2e_mls_a_{}", Uuid::new_v4()));
    let dir_b = std::env::temp_dir().join(format!("rc_e2e_mls_b_{}", Uuid::new_v4()));
    let dir_b_stale = std::env::temp_dir().join(format!("rc_e2e_mls_b_stale_{}", Uuid::new_v4()));
    fs::create_dir_all(&dir_a).unwrap();
    fs::create_dir_all(&dir_b).unwrap();

    let h_a = ffi_ok(json!({"command": "engine_open", "data_dir": dir_a.to_string_lossy()})).await
        ["engine_handle"]
        .as_u64()
        .unwrap();
    let h_b = ffi_ok(json!({"command": "engine_open", "data_dir": dir_b.to_string_lossy()})).await
        ["engine_handle"]
        .as_u64()
        .unwrap();
    let alice = ffi_ok(json!({"command": "accounts_create_nostr", "engine_handle": h_a, "display_name": "Alice", "endpoints": ep})).await;
    let bob = ffi_ok(json!({"command": "accounts_create_nostr", "engine_handle": h_b, "display_name": "Bob", "endpoints": ep})).await;
    let a_id = alice["account_id"].as_str().unwrap().to_owned();
    let a_pk = alice["nostr_public_key"].as_str().unwrap().to_owned();
    let b_id = bob["account_id"].as_str().unwrap().to_owned();
    let b_pk = bob["nostr_public_key"].as_str().unwrap().to_owned();
    tokio::time::sleep(Duration::from_millis(300)).await;

    // Bob explicitly accepts Alice as a contact so Alice's MLS Welcome is trusted (Round-3 #2).
    ffi_ok(json!({
        "command": "conversations_create",
        "engine_handle": h_b,
        "account_id": b_id,
        "plane": "nostr",
        "crypto_suite": "nip17",
        "kind": "direct",
        "title": "Alice",
        "invitees": [a_pk],
    }))
    .await;

    // Bob publishes KeyPackage -> Alice creates Marmot OpenMLS group with Bob!
    ffi_ok(json!({
        "command": "mls_publish_key_package",
        "engine_handle": h_b,
        "account_id": b_id,
    }))
    .await;
    tokio::time::sleep(Duration::from_millis(250)).await;
    let grp_a = ffi_ok(json!({
        "command": "conversations_create",
        "engine_handle": h_a,
        "account_id": a_id,
        "plane": "marmot",
        "crypto_suite": "marmot",
        "kind": "group",
        "title": "Resync Squad",
        "invitees": [b_pk],
    }))
    .await;
    let grp_a_id = grp_a["conversation_id"].as_str().unwrap().to_owned();

    // Wait for Bob to join via Welcome
    let mut grp_b_id = None;
    let start = Instant::now();
    while start.elapsed() < Duration::from_secs(6) {
        let snap =
            ffi_ok(json!({"command": "state_snapshot", "engine_handle": h_b, "account_id": b_id}))
                .await;
        if let Some(g) = snap["conversations"]
            .as_array()
            .and_then(|a| a.iter().find(|c| c["plane"] == "marmot"))
        {
            grp_b_id = g["conversation_id"].as_str().map(str::to_owned);
            break;
        }
        tokio::time::sleep(Duration::from_millis(120)).await;
    }
    let grp_b_id = grp_b_id.expect("Bob did not join OpenMLS group");

    // Close Bob and snapshot his Epoch-1 vault to simulate a stale/restored device!
    ffi_ok(json!({"command": "engine_close", "engine_handle": h_b})).await;
    fs::create_dir_all(&dir_b_stale).unwrap();
    for entry in fs::read_dir(&dir_b).unwrap() {
        let entry = entry.unwrap();
        if entry.file_type().unwrap().is_file() {
            fs::copy(entry.path(), dir_b_stale.join(entry.file_name())).unwrap();
        }
    }

    // While Bob is offline, Alice ratchets the group forward twice via mls_self_update!
    // Use a brand new relay so Bob won't replay the missed commits — forcing a genuine stale-epoch divergence!
    let relay2 = Relay::start().await;
    let ep2 = json!({
        "relays": [relay2.url],
        "dm_relays": [relay2.url],
        "blossom_url": "",
        "service_url": "",
        "call_url": "",
    });
    ffi_ok(json!({"command": "conversations_modify_membership", "engine_handle": h_a, "account_id": a_id, "conversation_id": grp_a_id, "action": "self_update"})).await;
    ffi_ok(json!({"command": "conversations_modify_membership", "engine_handle": h_a, "account_id": a_id, "conversation_id": grp_a_id, "action": "self_update"})).await;
    ffi_ok(json!({"command": "endpoints_configure", "engine_handle": h_a, "account_id": a_id, "endpoints": ep2})).await;

    // Reopen stale Bob directly on relay2 (he is stuck at Epoch 1, Alice is at Epoch 3!)
    let h_b2 = ffi_ok(json!({"command": "engine_open", "data_dir": dir_b_stale.to_string_lossy()}))
        .await["engine_handle"]
        .as_u64()
        .unwrap();
    ffi_ok(json!({"command": "endpoints_configure", "engine_handle": h_b2, "account_id": b_id, "endpoints": ep2})).await;
    tokio::time::sleep(Duration::from_millis(500)).await;

    // Alice sends a message at Epoch 3 -> Bob hits stale-epoch decryption error ->
    // Bob auto-requests __relaychat_mls_resync_v1__ -> Alice auto-heals via resync_member_in_group & sends Welcome ->
    // Bob auto-replaces his MLS state!
    ffi_ok(json!({
        "command": "messages_send_text",
        "engine_handle": h_a,
        "account_id": a_id,
        "conversation_id": grp_a_id,
        "client_id": Uuid::new_v4().to_string(),
        "text": "Trigger stale epoch detection",
    }))
    .await;

    // Wait for automatic resync Welcome roundtrip to complete, probing every 1.2s until Bob decrypts!
    let mut healed = false;
    let start = Instant::now();
    let mut last_probe = Instant::now() - Duration::from_secs(2);
    while start.elapsed() < Duration::from_secs(12) {
        if last_probe.elapsed() >= Duration::from_millis(1200) {
            last_probe = Instant::now();
            ffi_ok(json!({
                "command": "messages_send_text",
                "engine_handle": h_a,
                "account_id": a_id,
                "conversation_id": grp_a_id,
                "client_id": Uuid::new_v4().to_string(),
                "text": "Healed epoch message!",
            }))
            .await;
        }
        let tl = ffi_ok(json!({
            "command": "timeline_page",
            "engine_handle": h_b2,
            "account_id": b_id,
            "conversation_id": grp_b_id,
        }))
        .await;
        if tl["items"].as_array().is_some_and(|a| {
            a.iter()
                .any(|m| m["decrypted_body"] == "Healed epoch message!")
        }) {
            healed = true;
            break;
        }
        tokio::time::sleep(Duration::from_millis(150)).await;
    }
    if !healed {
        let b_snap =
            ffi_ok(json!({"command": "state_snapshot", "engine_handle": h_b2, "account_id": b_id}))
                .await;
        let a_snap =
            ffi_ok(json!({"command": "state_snapshot", "engine_handle": h_a, "account_id": a_id}))
                .await;
        let routing_id = b_snap["conversations"]
            .as_array()
            .and_then(|arr| arr.iter().find(|c| c["conversation_id"] == grp_b_id))
            .and_then(|c| c["external_id"].as_str())
            .unwrap_or("")
            .to_owned();
        let b_ts = ffi_ok(json!({
            "command": "settings_get",
            "engine_handle": h_b2,
            "account_id": b_id,
            "name": format!("mls_resync_ts:{routing_id}"),
        }))
        .await;
        let a_ts = ffi_ok(json!({
            "command": "settings_get",
            "engine_handle": h_a,
            "account_id": a_id,
            "name": format!("mls_heal_ts:{routing_id}:{b_pk}"),
        }))
        .await;
        let b_tl = ffi_ok(json!({
            "command": "timeline_page",
            "engine_handle": h_b2,
            "account_id": b_id,
            "conversation_id": grp_b_id,
        }))
        .await;
        let b_members = ffi_ok(json!({
            "command": "conversations_members",
            "engine_handle": h_b2,
            "account_id": b_id,
            "conversation_id": grp_b_id,
        }))
        .await;
        panic!(
            "Stale OpenMLS member did not auto-heal! routing={routing_id} b_resync_ts={b_ts} a_heal_ts={a_ts} b_convs={} b_members={b_members} b_tl={b_tl} a_convs={}",
            b_snap["conversations"], a_snap["conversations"]
        );
    }

    ffi_ok(json!({"command": "engine_close", "engine_handle": h_a})).await;
    ffi_ok(json!({"command": "engine_close", "engine_handle": h_b2})).await;
    let _ = fs::remove_dir_all(&dir_a);
    let _ = fs::remove_dir_all(&dir_b);
    let _ = fs::remove_dir_all(&dir_b_stale);
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn e2e_relaychat_bot_bidirectional_approval_and_blossom_image() {
    relaychat_nostr::ensure_crypto_provider();
    let relay = Relay::start().await;
    let (svc_url, _svc_guard) = spawn_relaychatd(&relay.url).await;

    let dir_bob = std::env::temp_dir().join(format!("rc_e2e_bot_bob_{}", Uuid::new_v4()));
    let dir_bot = std::env::temp_dir().join(format!("rc_e2e_bot_srv_{}", Uuid::new_v4()));
    fs::create_dir_all(&dir_bob).unwrap();
    fs::create_dir_all(&dir_bot).unwrap();

    let h_bob = ffi_ok(json!({"command": "engine_open", "data_dir": dir_bob.to_string_lossy()}))
        .await["engine_handle"]
        .as_u64()
        .unwrap();
    let ep = json!({
        "relays": [relay.url],
        "dm_relays": [relay.url],
        "blossom_url": svc_url,
        "service_url": svc_url,
        "call_url": svc_url,
    });
    let bob = ffi_ok(json!({
        "command": "accounts_create_nostr",
        "engine_handle": h_bob,
        "display_name": "Operator Bob",
        "endpoints": ep,
    }))
    .await;
    let b_id = bob["account_id"].as_str().unwrap().to_owned();
    let b_pk = bob["nostr_public_key"].as_str().unwrap().to_owned();
    tokio::time::sleep(Duration::from_millis(300)).await;

    // Launch REAL relaychat_bot binary wired to local relay + local Rust relaychatd Blossom!
    let bot_port = free_port();
    let bot_bin = ensure_relaychat_bot_bin();
    let bot_token = "e2e-bot-secret-token-123456";
    let bot_child = Command::new(&bot_bin)
        .env("RELAYCHAT_BOT_LISTEN", format!("127.0.0.1:{bot_port}"))
        .env("RELAYCHAT_BOT_DATA_DIR", &dir_bot)
        .env("RELAYCHAT_BOT_TOKEN", bot_token)
        .env("RELAYCHAT_BOT_RELAYS", &relay.url)
        .env("RELAYCHAT_BOT_BLOSSOM", &svc_url)
        .env("RELAYCHAT_BOT_RECIPIENT", &b_pk)
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .spawn()
        .expect("spawn relaychat_bot");
    let _bot_guard = ChildGuard {
        child: bot_child,
        cleanup_paths: vec![dir_bot],
    };

    let http = reqwest::Client::builder().no_proxy().build().unwrap();
    let start = Instant::now();
    let mut bot_ready = false;
    while start.elapsed() < Duration::from_secs(10) {
        if let Ok(r) = http
            .get(format!("http://127.0.0.1:{bot_port}/health"))
            .send()
            .await
            && r.status().is_success()
        {
            bot_ready = true;
            break;
        }
        tokio::time::sleep(Duration::from_millis(50)).await;
    }
    assert!(bot_ready, "relaychat_bot failed health check");

    // Fire POST /approval in background with image_base64 + action_card (empty request_id -> auto-generated!)
    let png_bytes = b"\x89PNG\r\n\x1a\nGrafana-CPU-Spike-99-Percent-E2EE-Snapshot";
    let png_b64 = B64_STD.encode(png_bytes);
    let http_req = http.clone();
    let approval_task = tokio::spawn(async move {
        http_req
            .post(format!("http://127.0.0.1:{bot_port}/approval"))
            .bearer_auth(bot_token)
            .json(&json!({
                "timeout_secs": 15,
                "image_base64": png_b64,
                "image_mime": "image/png",
                "file_name": "grafana.png",
                "action_card": {
                    "request_id": "",
                    "title": "Deploy v0.5 to prod",
                    "summary": "All CI checks green",
                }
            }))
            .send()
            .await
            .expect("POST /approval")
            .json::<Value>()
            .await
            .expect("json response")
    });

    // Wait for Operator Bob to receive BOTH the encrypted Blossom image AND the Action Card!
    let mut found_req_id: Option<String> = None;
    let mut found_att_id: Option<String> = None;
    let mut bot_conv_id: Option<String> = None;
    let wait_start = Instant::now();
    while wait_start.elapsed() < Duration::from_secs(10) {
        let snap = ffi_ok(
            json!({"command": "state_snapshot", "engine_handle": h_bob, "account_id": b_id}),
        )
        .await;
        if let Some(c0) = snap["conversations"].as_array().and_then(|a| a.first()) {
            let cid = c0["conversation_id"].as_str().unwrap().to_owned();
            bot_conv_id = Some(cid.clone());
            let tl = ffi_ok(json!({
                "command": "timeline_page",
                "engine_handle": h_bob,
                "account_id": b_id,
                "conversation_id": cid,
            }))
            .await;
            for m in tl["items"].as_array().into_iter().flatten() {
                if let Some(att) = m["attachments"].as_array().and_then(|a| a.first()) {
                    found_att_id = att["attachment_id"].as_str().map(str::to_owned);
                }
                if let Some(body) = m["decrypted_body"].as_str()
                    && let Some(inner) = body
                        .strip_prefix("[RELAYCHAT_ACTION_CARD:")
                        .and_then(|s| s.strip_suffix(']'))
                    && let Ok(card_v) = serde_json::from_str::<Value>(inner)
                    && let Some(rid) = card_v["request_id"].as_str()
                {
                    found_req_id = Some(rid.to_owned());
                }
            }
            if found_req_id.is_some() && found_att_id.is_some() {
                break;
            }
        }
        tokio::time::sleep(Duration::from_millis(120)).await;
    }
    let req_id = found_req_id.expect("Bob did not receive Action Card from relaychat_bot");
    let att_id = found_att_id.expect("Bob did not receive Blossom image from relaychat_bot");
    let conv_id = bot_conv_id.unwrap();

    // Verify Bob downloads & decrypts the exact PNG uploaded by relaychat_bot!
    let dl = ffi_ok(json!({
        "command": "attachments_download",
        "engine_handle": h_bob,
        "account_id": b_id,
        "attachment_id": att_id,
    }))
    .await;
    let on_disk_png = fs::read(dl["local_cache_path"].as_str().unwrap()).unwrap();
    assert!(on_disk_png.starts_with(b"RCAT1"));
    let read_png = ffi_ok(json!({
        "command": "attachments_read_bytes",
        "engine_handle": h_bob,
        "account_id": b_id,
        "attachment_id": att_id,
    }))
    .await;
    assert_eq!(
        base64::engine::general_purpose::STANDARD
            .decode(read_png["bytes_b64"].as_str().unwrap())
            .unwrap(),
        png_bytes
    );

    // Operator Bob taps Approve -> sends signed NIP-17 reply `APPROVE:<req_id>`!
    ffi_ok(json!({
        "command": "messages_send_text",
        "engine_handle": h_bob,
        "account_id": b_id,
        "conversation_id": conv_id,
        "client_id": Uuid::new_v4().to_string(),
        "text": format!("APPROVE:{req_id}"),
    }))
    .await;

    // POST /approval MUST unblock and return decision == "approved" with matching request_id!
    let approval_resp = approval_task.await.unwrap();
    assert_eq!(
        approval_resp["decision"], "approved",
        "unexpected /approval response: {approval_resp}"
    );
    assert_eq!(approval_resp["request_id"], req_id);
    assert!(approval_resp["attachment"].is_object());

    ffi_ok(json!({"command": "engine_close", "engine_handle": h_bob})).await;
    let _ = fs::remove_dir_all(&dir_bob);
}

fn mint_test_livekit_admin_jwt(api_key: &str, api_secret: &str, room_id: &str) -> String {
    type HmacSha256 = Hmac<Sha256>;
    let now = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .unwrap()
        .as_secs() as i64;
    let hdr = B64_URL_NP.encode(json!({"alg": "HS256", "typ": "JWT"}).to_string().as_bytes());
    let payload = B64_URL_NP.encode(
        json!({
            "iss": api_key,
            "jti": Uuid::new_v4().to_string(),
            "iat": now,
            "nbf": now,
            "exp": now + 60,
            "video": {
                "room": room_id,
                "roomAdmin": true,
                "roomCreate": true,
                "roomList": true,
            }
        })
        .to_string()
        .as_bytes(),
    );
    let input = format!("{hdr}.{payload}");
    let mut mac = <HmacSha256 as Mac>::new_from_slice(api_secret.as_bytes()).unwrap();
    mac.update(input.as_bytes());
    let sig = B64_URL_NP.encode(mac.finalize().into_bytes());
    format!("{input}.{sig}")
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn e2e_real_self_hosted_livekit_sfu_join_kick_and_delete_room() {
    let Some(lk_bin) = std::env::var_os("LIVEKIT_SERVER_BIN") else {
        eprintln!("Skipping real LiveKit SFU E2E (LIVEKIT_SERVER_BIN not set)");
        return;
    };
    relaychat_nostr::ensure_crypto_provider();

    let lk_port = free_port();
    let lk_tcp_port = free_port();
    let lk_key = "relaychat-livekit";
    let lk_secret = "0123456789abcdef0123456789abcdef0123456789abcdef";
    let lk_dir = std::env::temp_dir().join(format!("rc_e2e_lk_{}", Uuid::new_v4()));
    fs::create_dir_all(&lk_dir).unwrap();
    let lk_cfg_path = lk_dir.join("livekit.yaml");
    fs::write(
        &lk_cfg_path,
        format!(
            "port: {lk_port}\nbind_addresses:\n  - \"127.0.0.1\"\nrtc:\n  tcp_port: {lk_tcp_port}\n  port_range_start: 51000\n  port_range_end: 51050\n  use_external_ip: false\nroom:\n  auto_create: true\n  empty_timeout: 300\nlogging:\n  level: warn\n"
        ),
    )
    .unwrap();

    let lk_child = Command::new(&lk_bin)
        .args(["--config", lk_cfg_path.to_str().unwrap()])
        .env("LIVEKIT_KEYS", format!("{lk_key}: {lk_secret}"))
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .spawn()
        .expect("spawn livekit-server");
    let _lk_guard = ChildGuard {
        child: lk_child,
        cleanup_paths: vec![lk_dir],
    };

    let http = reqwest::Client::builder().no_proxy().build().unwrap();
    let lk_http_url = format!("http://127.0.0.1:{lk_port}");
    let lk_ws_url = format!("ws://127.0.0.1:{lk_port}");
    let start = Instant::now();
    let mut lk_ready = false;
    while start.elapsed() < Duration::from_secs(12) {
        if let Ok(r) = http.get(&lk_http_url).send().await
            && r.status().as_u16() < 500
        {
            lk_ready = true;
            break;
        }
        tokio::time::sleep(Duration::from_millis(80)).await;
    }
    assert!(lk_ready, "livekit-server failed to start on {lk_http_url}");

    // Launch real pure-Rust relaychatd wired to REAL livekit-server!
    let relay = Relay::start().await;
    let svc_port = free_port();
    let svc_url = format!("http://127.0.0.1:{svc_port}");
    let svc_dir = std::env::temp_dir().join(format!("rc_e2e_lk_svc_{}", Uuid::new_v4()));
    fs::create_dir_all(&svc_dir).unwrap();
    let svc_child = Command::new(ensure_rust_relaychatd_bin())
        .args([
            "--listen",
            &format!("127.0.0.1:{svc_port}"),
            "--public-url",
            &svc_url,
            "--sfu-url",
            &lk_ws_url,
            "--livekit-api-url",
            &lk_http_url,
            "--livekit-key",
            lk_key,
            "--livekit-secret",
            lk_secret,
            "--relays",
            &relay.url,
        ])
        .arg("--db")
        .arg(svc_dir.join("relaychatd.sqlite3"))
        .arg("--blob-dir")
        .arg(svc_dir.join("blobs"))
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .spawn()
        .expect("spawn relaychatd");
    let _svc_guard = ChildGuard {
        child: svc_child,
        cleanup_paths: vec![svc_dir],
    };
    let start = Instant::now();
    while start.elapsed() < Duration::from_secs(10) {
        if let Ok(r) = http.get(format!("{svc_url}/health")).send().await
            && r.status().is_success()
        {
            break;
        }
        tokio::time::sleep(Duration::from_millis(50)).await;
    }

    // Create Alice & Bob engines pointing to local relay + real relaychatd + real LiveKit!
    let dir_a = std::env::temp_dir().join(format!("rc_e2e_lk_a_{}", Uuid::new_v4()));
    let dir_b = std::env::temp_dir().join(format!("rc_e2e_lk_b_{}", Uuid::new_v4()));
    fs::create_dir_all(&dir_a).unwrap();
    fs::create_dir_all(&dir_b).unwrap();
    let h_a = ffi_ok(json!({"command": "engine_open", "data_dir": dir_a.to_string_lossy()})).await
        ["engine_handle"]
        .as_u64()
        .unwrap();
    let h_b = ffi_ok(json!({"command": "engine_open", "data_dir": dir_b.to_string_lossy()})).await
        ["engine_handle"]
        .as_u64()
        .unwrap();
    let ep = json!({
        "relays": [relay.url],
        "dm_relays": [relay.url],
        "blossom_url": svc_url,
        "service_url": svc_url,
        "call_url": svc_url,
    });
    let alice = ffi_ok(json!({"command": "accounts_create_nostr", "engine_handle": h_a, "display_name": "Alice", "endpoints": ep})).await;
    let bob = ffi_ok(json!({"command": "accounts_create_nostr", "engine_handle": h_b, "display_name": "Bob", "endpoints": ep})).await;
    let a_id = alice["account_id"].as_str().unwrap().to_owned();
    let b_id = bob["account_id"].as_str().unwrap().to_owned();
    let b_pk = bob["nostr_public_key"].as_str().unwrap().to_owned();
    tokio::time::sleep(Duration::from_millis(300)).await;

    let conv_a = ffi_ok(json!({
        "command": "conversations_create",
        "engine_handle": h_a,
        "account_id": a_id,
        "plane": "nostr",
        "crypto_suite": "nip17",
        "kind": "direct",
        "title": "Bob",
        "invitees": [b_pk],
    }))
    .await;
    let conv_a_id = conv_a["conversation_id"].as_str().unwrap().to_owned();

    // 1. Alice starts E2EE video call -> gets real LiveKit HS256 JWT from Rust relaychatd!
    let started = ffi_ok(json!({
        "command": "calls_start",
        "engine_handle": h_a,
        "account_id": a_id,
        "conversation_id": conv_a_id,
        "video": true,
    }))
    .await;
    let call_id = started["call_id"].as_str().unwrap().to_owned();
    let cap = started["invitation_capability"]
        .as_str()
        .unwrap()
        .to_owned();
    let alice_jwt = started["join_token"].as_str().unwrap().to_owned();
    let alice_pid = started["participant_id"].as_str().unwrap().to_owned();
    assert_eq!(started["sfu_url"], lk_ws_url);

    // 2. Validate Alice's JWT directly against REAL livekit-server `/rtc/validate` AND connect WebSocket `/rtc`!
    let val_resp = http
        .get(format!(
            "{lk_http_url}/rtc/validate?access_token={alice_jwt}&auto_subscribe=1&sdk=flutter&version=2.15.0&protocol=15"
        ))
        .send()
        .await
        .unwrap();
    assert_eq!(
        val_resp.status().as_u16(),
        200,
        "REAL livekit-server rejected Alice's Rust relaychatd JWT!"
    );
    let (mut alice_ws, _) = tokio_tungstenite::connect_async(format!(
        "{lk_ws_url}/rtc?access_token={alice_jwt}&auto_subscribe=1&sdk=flutter&version=2.15.0&protocol=15"
    ))
    .await
    .expect("Alice WebSocket connect to real livekit-server");
    let first_frame = tokio::time::timeout(Duration::from_secs(5), alice_ws.next())
        .await
        .expect("JoinResponse timeout")
        .expect("stream item")
        .expect("ws frame");
    assert!(
        !first_frame.into_data().is_empty(),
        "livekit-server must return JoinResponse protobuf"
    );

    // 3. Bob receives call invite over Nostr -> joins call -> connects REAL WebSocket to livekit-server!
    let mut bob_conv_id = None;
    let start = Instant::now();
    while start.elapsed() < Duration::from_secs(6) {
        let snap =
            ffi_ok(json!({"command": "state_snapshot", "engine_handle": h_b, "account_id": b_id}))
                .await;
        if let Some(c0) = snap["conversations"].as_array().and_then(|a| a.first()) {
            bob_conv_id = c0["conversation_id"].as_str().map(str::to_owned);
            break;
        }
        tokio::time::sleep(Duration::from_millis(100)).await;
    }
    let joined = ffi_ok(json!({
        "command": "calls_join",
        "engine_handle": h_b,
        "account_id": b_id,
        "call_id": call_id,
        "conversation_id": bob_conv_id.expect("Bob conv"),
        "invitation_capability": cap,
    }))
    .await;
    let bob_jwt = joined["join_token"].as_str().unwrap().to_owned();
    let bob_pid = joined["participant_id"].as_str().unwrap().to_owned();

    let (mut bob_ws, _) = tokio_tungstenite::connect_async(format!(
        "{lk_ws_url}/rtc?access_token={bob_jwt}&auto_subscribe=1&sdk=flutter&version=2.15.0&protocol=15"
    ))
    .await
    .expect("Bob WebSocket connect to real livekit-server");
    let _ = tokio::time::timeout(Duration::from_secs(5), bob_ws.next()).await;

    // 4. Query REAL livekit-server Twirp ListParticipants -> BOTH Alice & Bob must be in the room!
    let admin_jwt = mint_test_livekit_admin_jwt(lk_key, lk_secret, &call_id);
    let list_p: Value = http
        .post(format!(
            "{lk_http_url}/twirp/livekit.RoomService/ListParticipants"
        ))
        .bearer_auth(&admin_jwt)
        .json(&json!({"room": call_id}))
        .send()
        .await
        .unwrap()
        .json()
        .await
        .unwrap();
    let pids: Vec<&str> = list_p["participants"]
        .as_array()
        .unwrap()
        .iter()
        .filter_map(|p| p["identity"].as_str())
        .collect();
    assert!(
        pids.contains(&alice_pid.as_str()) && pids.contains(&bob_pid.as_str()),
        "Expected both Alice & Bob in real LiveKit room, got: {list_p}"
    );
    eprintln!("  [OK] REAL livekit-server room active with 2 participants: {pids:?}");

    // 5. Alice evicts Bob via calls_update_membership -> Rust relaychatd invokes REAL Twirp RemoveParticipant!
    ffi_ok(json!({
        "command": "calls_update_membership",
        "engine_handle": h_a,
        "account_id": a_id,
        "call_id": call_id,
        "remove_participants": [b_pk],
    }))
    .await;
    tokio::time::sleep(Duration::from_millis(400)).await;
    let list_after_kick: Value = http
        .post(format!(
            "{lk_http_url}/twirp/livekit.RoomService/ListParticipants"
        ))
        .bearer_auth(&admin_jwt)
        .json(&json!({"room": call_id}))
        .send()
        .await
        .unwrap()
        .json()
        .await
        .unwrap();
    let pids_after: Vec<&str> = list_after_kick["participants"]
        .as_array()
        .map(|a| a.iter().filter_map(|p| p["identity"].as_str()).collect())
        .unwrap_or_default();
    assert_eq!(
        pids_after,
        vec![alice_pid.as_str()],
        "Bob MUST be immediately evicted from REAL livekit-server! got: {list_after_kick}"
    );
    eprintln!(
        "  [OK] REAL livekit-server evicted Bob via Rust relaychatd Twirp RemoveParticipant!"
    );

    // 6. Alice ends call via calls_end(end_for_all=true) -> Rust relaychatd invokes REAL Twirp DeleteRoom!
    ffi_ok(json!({
        "command": "calls_end",
        "engine_handle": h_a,
        "account_id": a_id,
        "call_id": call_id,
        "end_for_all": true,
    }))
    .await;
    tokio::time::sleep(Duration::from_millis(400)).await;
    let rooms_after: Value = http
        .post(format!("{lk_http_url}/twirp/livekit.RoomService/ListRooms"))
        .bearer_auth(&admin_jwt)
        .json(&json!({"names": [call_id]}))
        .send()
        .await
        .unwrap()
        .json()
        .await
        .unwrap();
    let room_cnt = rooms_after["rooms"]
        .as_array()
        .map(|a| a.len())
        .unwrap_or(0);
    assert_eq!(
        room_cnt, 0,
        "Room MUST be deleted from REAL livekit-server! got: {rooms_after}"
    );
    eprintln!("  [OK] REAL livekit-server deleted room via Rust relaychatd Twirp DeleteRoom!");

    drop(alice_ws);
    drop(bob_ws);
    ffi_ok(json!({"command": "engine_close", "engine_handle": h_a})).await;
    ffi_ok(json!({"command": "engine_close", "engine_handle": h_b})).await;
    let _ = fs::remove_dir_all(&dir_a);
    let _ = fs::remove_dir_all(&dir_b);
}
