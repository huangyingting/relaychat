#[allow(dead_code)]
mod support;

use std::fs;
use std::net::TcpListener;
use std::path::PathBuf;
use std::process::{Command, Stdio};
use std::time::{Duration, Instant};

use relaychat_nostr::ffi::request_json;
use serde_json::{Value, json};
use support::Relay;
use uuid::Uuid;

fn ffi_call(request: Value) -> Value {
    let raw = serde_json::to_vec(&request).expect("serialize ffi payload");
    let text = request_json(&raw);
    serde_json::from_str(&text).expect("json response")
}

async fn ffi_ok(request: Value) -> Value {
    tokio::task::spawn_blocking(move || {
        let resp = ffi_call(request);
        assert_eq!(resp["ok"], true, "FFI call failed: {resp}");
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

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn rust_engine_interoperates_with_go_relaychatd_services_blossom_and_calls() {
    relaychat_nostr::ensure_crypto_provider();
    let manifest_dir = PathBuf::from(env!("CARGO_MANIFEST_DIR"));
    let svc_crate_dir = manifest_dir.join("../../services/relaychatd");
    let bin_path = match std::env::var_os("RELAYCHATD_BIN") {
        Some(custom) => PathBuf::from(custom),
        None => {
            let status = Command::new("cargo")
                .current_dir(&svc_crate_dir)
                .args(["build", "--bin", "relaychatd"])
                .status()
                .expect("failed to invoke `cargo build` for relaychatd");
            assert!(status.success(), "`cargo build --bin relaychatd` failed");
            svc_crate_dir.join("target/debug/relaychatd")
        }
    };

    let relay = Relay::start().await;
    let svc_port = free_port();
    let svc_url = format!("http://127.0.0.1:{svc_port}");
    let svc_dir = std::env::temp_dir().join(format!("relaychatd_e2e_{}", Uuid::new_v4()));
    fs::create_dir_all(&svc_dir).unwrap();
    let dir_alice = std::env::temp_dir().join(format!("rc_go_alice_{}", Uuid::new_v4()));
    let dir_bob = std::env::temp_dir().join(format!("rc_go_bob_{}", Uuid::new_v4()));
    fs::create_dir_all(&dir_alice).unwrap();
    fs::create_dir_all(&dir_bob).unwrap();

    let child = Command::new(&bin_path)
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
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
        .expect("spawn relaychatd");

    let cleanup_paths = vec![svc_dir.clone(), dir_alice.clone(), dir_bob.clone()];
    let mut guard = ChildGuard {
        child,
        cleanup_paths,
    };

    // Wait for /health
    let health_http = reqwest::Client::builder()
        .no_proxy()
        .timeout(Duration::from_secs(2))
        .build()
        .unwrap();
    let start = Instant::now();
    let mut ready = false;
    let mut last_err = String::new();
    while start.elapsed() < Duration::from_secs(25) {
        if let Ok(Some(status)) = guard.child.try_wait() {
            let mut stderr_buf = String::new();
            if let Some(mut se) = guard.child.stderr.take() {
                use std::io::Read;
                let _ = se.read_to_string(&mut stderr_buf);
            }
            panic!("relaychatd exited early ({status}): stderr={stderr_buf}");
        }
        match health_http.get(format!("{svc_url}/health")).send().await {
            Ok(resp) if resp.status().is_success() => {
                ready = true;
                break;
            }
            Ok(resp) => {
                last_err = format!("HTTP {}", resp.status());
            }
            Err(err) => {
                last_err = err.to_string();
            }
        }
        tokio::time::sleep(Duration::from_millis(50)).await;
    }
    assert!(ready, "relaychatd failed to become healthy: {last_err}");

    // 1. Bootstrap relays discovery from Go service
    let boot = ffi_ok(json!({
        "command": "services_bootstrap_relays",
        "service_url": svc_url,
    }))
    .await;
    assert_eq!(boot["relays"][0], relay.url);

    // 2. Open Alice & Bob engines and configure Go Blossom + Call + Auxiliary URLs
    let h_alice = ffi_ok(json!({
        "command": "engine_open",
        "data_dir": dir_alice.to_string_lossy(),
    }))
    .await["engine_handle"]
        .as_u64()
        .unwrap();
    let h_bob = ffi_ok(json!({
        "command": "engine_open",
        "data_dir": dir_bob.to_string_lossy(),
    }))
    .await["engine_handle"]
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
        "engine_handle": h_alice,
        "display_name": "Alice",
        "endpoints": endpoints,
    }))
    .await;
    let bob = ffi_ok(json!({
        "command": "accounts_create_nostr",
        "engine_handle": h_bob,
        "display_name": "Bob",
        "endpoints": endpoints,
    }))
    .await;
    let alice_id = alice["account_id"].as_str().unwrap().to_owned();
    let bob_id = bob["account_id"].as_str().unwrap().to_owned();
    let bob_pk = bob["nostr_public_key"].as_str().unwrap().to_owned();

    for (h, aid) in [(h_alice, &alice_id), (h_bob, &bob_id)] {
        ffi_ok(json!({
            "command": "endpoints_configure",
            "engine_handle": h,
            "account_id": aid,
            "endpoints": endpoints,
        }))
        .await;
    }
    tokio::time::sleep(Duration::from_millis(300)).await;

    // 3. Register Alice's device via NIP-98 + Ed25519 JWS against Go Auxiliary API
    let session_tokens = ffi_ok(json!({
        "command": "services_register_device",
        "engine_handle": h_alice,
        "account_id": alice_id,
        "platform": "desktop",
    }))
    .await;
    assert_eq!(session_tokens["token_type"], "Bearer");
    assert!(session_tokens["access_token"].as_str().unwrap().len() >= 32);

    // 4. Send AES-256-GCM encrypted attachment via Go Blossom server (BUD-06 + BUD-02 + BUD-11)
    let conv_alice = ffi_ok(json!({
        "command": "conversations_create",
        "engine_handle": h_alice,
        "account_id": alice_id,
        "plane": "nostr",
        "crypto_suite": "nip17",
        "kind": "direct",
        "title": "Bob",
        "invitees": [bob_pk],
    }))
    .await;
    let conv_alice_id = conv_alice["conversation_id"].as_str().unwrap().to_owned();

    let src_file = dir_alice.join("architecture_diagram.png");
    let raw_image = b"\x89PNG\r\n\x1a\nRelayChat-Blossom-AES256GCM-Ciphertext-E2EE-Test";
    fs::write(&src_file, raw_image).unwrap();

    let sent_att = ffi_ok(json!({
        "command": "attachments_send",
        "engine_handle": h_alice,
        "account_id": alice_id,
        "conversation_id": conv_alice_id,
        "client_id": Uuid::new_v4().to_string(),
        "file_path": src_file.to_string_lossy(),
        "mime_type": "image/png",
    }))
    .await;
    let blob_url = sent_att["attachment"]["url"].as_str().unwrap().to_owned();
    assert!(
        blob_url.starts_with(&svc_url),
        "Attachment must be uploaded to Go Blossom server: {blob_url}"
    );
    // Verify Go Blossom server stored ONLY ciphertext, never plaintext!
    let raw_blossom_bytes = reqwest::get(&blob_url)
        .await
        .unwrap()
        .bytes()
        .await
        .unwrap();
    assert!(
        !raw_blossom_bytes
            .windows(8)
            .any(|w| w == b"\x89PNG\r\n\x1a\n")
    );

    // Bob receives kind 15 gift-wrap and downloads + decrypts from Go Blossom server!
    let mut bob_att_id = None;
    let wait_start = Instant::now();
    while wait_start.elapsed() < Duration::from_secs(6) {
        let snap = ffi_ok(json!({
            "command": "state_snapshot",
            "engine_handle": h_bob,
            "account_id": bob_id,
        }))
        .await;
        if let Some(convs) = snap["conversations"].as_array()
            && let Some(c0) = convs.first()
        {
            let tl = ffi_ok(json!({
                "command": "timeline_page",
                "engine_handle": h_bob,
                "account_id": bob_id,
                "conversation_id": c0["conversation_id"],
            }))
            .await;
            if let Some(m) = tl["items"].as_array().and_then(|a| a.first())
                && let Some(att) = m["attachments"].as_array().and_then(|a| a.first())
            {
                bob_att_id = att["attachment_id"].as_str().map(str::to_owned);
                break;
            }
        }
        tokio::time::sleep(Duration::from_millis(120)).await;
    }
    let bob_att_id = bob_att_id.expect("Bob did not receive Blossom attachment over NIP-17");
    let dl = ffi_ok(json!({
        "command": "attachments_download",
        "engine_handle": h_bob,
        "account_id": bob_id,
        "attachment_id": bob_att_id,
    }))
    .await;
    let bob_cached = dl["local_cache_path"].as_str().unwrap();
    assert!(fs::read(bob_cached).unwrap().starts_with(b"RCAT1"));
    let bob_plain = ffi_ok(json!({
        "command": "attachments_read_bytes",
        "engine_handle": h_bob,
        "account_id": bob_id,
        "attachment_id": bob_att_id,
    }))
    .await;
    use base64::Engine;
    assert_eq!(
        base64::engine::general_purpose::STANDARD
            .decode(bob_plain["bytes_b64"].as_str().unwrap())
            .unwrap(),
        raw_image
    );
    let evicted = ffi_ok(json!({
        "command": "attachments_evict_cache", "engine_handle": h_bob,
        "account_id": bob_id, "attachment_id": bob_att_id,
    }))
    .await;
    assert_eq!(evicted["evicted"], true);
    assert!(!std::path::Path::new(bob_cached).exists());
    let again = ffi_ok(json!({
        "command": "attachments_download", "engine_handle": h_bob,
        "account_id": bob_id, "attachment_id": bob_att_id,
    }))
    .await;
    assert!(
        fs::read(again["local_cache_path"].as_str().unwrap())
            .unwrap()
            .starts_with(b"RCAT1")
    );
    let again_plain = ffi_ok(json!({
        "command": "attachments_read_bytes",
        "engine_handle": h_bob,
        "account_id": bob_id,
        "attachment_id": bob_att_id,
    }))
    .await;
    assert_eq!(
        base64::engine::general_purpose::STANDARD
            .decode(again_plain["bytes_b64"].as_str().unwrap())
            .unwrap(),
        raw_image
    );

    // 5. E2EE Call Admission: Alice creates call -> Bob joins with invitation_capability -> media ratchet -> end
    let started = ffi_ok(json!({
        "command": "calls_start",
        "engine_handle": h_alice,
        "account_id": alice_id,
        "conversation_id": conv_alice_id,
        "video": true,
    }))
    .await;
    let call_id = started["call_id"].as_str().unwrap().to_owned();
    let cap = started["invitation_capability"]
        .as_str()
        .unwrap()
        .to_owned();
    assert_eq!(started["sfu_url"], "wss://sfu.relaychat.local");
    assert!(started["join_token"].as_str().unwrap().contains('.'));

    let bob_snap = ffi_ok(json!({
        "command": "state_snapshot",
        "engine_handle": h_bob,
        "account_id": bob_id,
    }))
    .await;
    let bob_conv_id = bob_snap["conversations"][0]["conversation_id"]
        .as_str()
        .unwrap()
        .to_owned();

    let joined = ffi_ok(json!({
        "command": "calls_join",
        "engine_handle": h_bob,
        "account_id": bob_id,
        "call_id": call_id,
        "conversation_id": bob_conv_id,
        "invitation_capability": cap,
    }))
    .await;
    assert_eq!(joined["state"], "connected");
    assert_eq!(joined["sfu_url"], "wss://sfu.relaychat.local");
    assert!(joined["join_token"].as_str().unwrap().contains('.'));

    let rotated = ffi_ok(json!({
        "command": "calls_rotate_keys",
        "engine_handle": h_alice,
        "account_id": alice_id,
        "call_id": call_id,
    }))
    .await;
    assert_eq!(rotated["key_epoch"], 2);

    let enc_frame = ffi_ok(json!({
        "command": "calls_encrypt_frame",
        "engine_handle": h_alice,
        "account_id": alice_id,
        "call_id": call_id,
        "frame_b64": "b3B1cy1mcmFtZS1ieXRlcw==",
    }))
    .await;
    assert!(!enc_frame["ciphertext_b64"].as_str().unwrap().is_empty());

    let ended = ffi_ok(json!({
        "command": "calls_end",
        "engine_handle": h_alice,
        "account_id": alice_id,
        "call_id": call_id,
        "end_for_all": true,
    }))
    .await;
    assert_eq!(ended["state"], "ended");

    ffi_ok(json!({"command": "engine_close", "engine_handle": h_alice})).await;
    ffi_ok(json!({"command": "engine_close", "engine_handle": h_bob})).await;
    drop(guard);
}
