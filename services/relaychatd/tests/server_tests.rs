use std::collections::HashMap;
use std::net::SocketAddr;
use std::sync::Arc;
use std::sync::atomic::{AtomicUsize, Ordering};

use axum::Router;
use axum::routing::post;
use base64::Engine;
use base64::engine::general_purpose::{STANDARD as B64_STD, URL_SAFE_NO_PAD as B64_URL_NP};
use ed25519_dalek::{Signer, SigningKey};
use nostr::event::FinalizeEvent;
use nostr::prelude::{EventBuilder, Keys, Kind, Tag, Timestamp};
use relaychatd::auth::{ensure_crypto_provider, now_unix_secs, sha256_hex};
use relaychatd::db::Store;
use relaychatd::qr;
use relaychatd::server::{Config, Server};
use serde_json::{Value, json};
use uuid::Uuid;

fn make_nip98(keys: &Keys, url: &str, method: &str, body: &[u8]) -> String {
    let mut tags = vec![
        Tag::parse(["u", url]).unwrap(),
        Tag::parse(["method", method]).unwrap(),
    ];
    if !body.is_empty() {
        let h = sha256_hex(body);
        tags.push(Tag::parse(["payload", &h]).unwrap());
    }
    let ev = EventBuilder::new(Kind::Custom(27235), "")
        .tags(tags)
        .custom_created_at(Timestamp::from(now_unix_secs() as u64))
        .finalize(keys)
        .unwrap();
    format!("Nostr {}", B64_STD.encode(serde_json::to_vec(&ev).unwrap()))
}

fn make_bud11(keys: &Keys, action: &str, origin: &str, sha256: Option<&str>) -> String {
    let exp = (now_unix_secs() + 300).to_string();
    let mut tags = vec![
        Tag::parse(["t", action]).unwrap(),
        Tag::parse(["expiration", &exp]).unwrap(),
        Tag::parse(["server", origin]).unwrap(),
    ];
    if let Some(x) = sha256 {
        tags.push(Tag::parse(["x", x]).unwrap());
    }
    let ev = EventBuilder::new(Kind::Custom(24242), "blossom")
        .tags(tags)
        .custom_created_at(Timestamp::from(now_unix_secs() as u64))
        .finalize(keys)
        .unwrap();
    format!("Nostr {}", B64_STD.encode(serde_json::to_vec(&ev).unwrap()))
}

fn make_device_jws(
    sk: &SigningKey,
    pub_b64: &str,
    challenge_id: &str,
    nonce: &str,
    audience: &str,
    nostr_pub: &str,
) -> String {
    let hdr = B64_URL_NP.encode(json!({"alg": "EdDSA", "typ": "JWT"}).to_string().as_bytes());
    let payload = B64_URL_NP.encode(
        json!({
            "challenge_id": challenge_id,
            "nonce": nonce,
            "aud": audience,
            "nostr_public_key": nostr_pub,
            "device_public_key": pub_b64,
            "exp": now_unix_secs() + 180,
        })
        .to_string()
        .as_bytes(),
    );
    let signing_input = format!("{hdr}.{payload}");
    let sig = sk.sign(signing_input.as_bytes());
    format!("{signing_input}.{}", B64_URL_NP.encode(sig.to_bytes()))
}

async fn spawn_test_server(mut cfg: Config) -> (String, Arc<Server>, std::path::PathBuf) {
    ensure_crypto_provider();
    let dir = std::env::temp_dir().join(format!("relaychatd_rs_test_{}", Uuid::new_v4()));
    std::fs::create_dir_all(&dir).unwrap();
    cfg.blob_dir = dir.join("blobs");
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let addr = listener.local_addr().unwrap();
    let base = format!("http://{addr}");
    if cfg.public_base_url.is_empty() {
        cfg.public_base_url = base.clone();
    }
    let store = Store::open(dir.join("relaychatd.sqlite3").to_str().unwrap()).unwrap();
    let srv = Server::new(store, cfg).unwrap();
    let app = srv
        .router()
        .into_make_service_with_connect_info::<SocketAddr>();
    tokio::spawn(async move {
        let _ = axum::serve(listener, app).await;
    });
    (base, srv, dir)
}

#[tokio::test]
async fn blossom_upload_checkpoints_are_private_and_integrity_checked() {
    let (base, _srv, dir) = spawn_test_server(Config::default()).await;
    let http = reqwest::Client::builder().no_proxy().build().unwrap();
    let owner = Keys::generate();
    let other = Keys::generate();
    let chunk = 512 * 1024;
    let bytes = vec![7u8; chunk + 5];
    let sha = sha256_hex(&bytes);
    let request = |method, signer: &Keys| {
        http.request(method, format!("{base}/upload"))
            .header(
                "Authorization",
                make_bud11(signer, "upload", &base, Some(&sha)),
            )
            .header("X-SHA-256", &sha)
            .header("X-Content-Length", bytes.len())
    };
    let put = |offset: usize, body: &[u8], digest: String| {
        request(reqwest::Method::PUT, &owner)
            .header("Upload-Offset", offset)
            .header("X-Chunk-SHA256", digest)
            .body(body.to_vec())
            .send()
    };
    let prefix = &bytes[..chunk];
    let suffix = &bytes[chunk..];
    assert_eq!(
        put(0, prefix, sha256_hex(prefix)).await.unwrap().status(),
        204
    );
    assert!(!dir.join("blobs").join(&sha).exists());
    for (signer, offset) in [(&owner, chunk), (&other, 0)] {
        let head = request(reqwest::Method::HEAD, signer).send().await.unwrap();
        assert_eq!(head.headers()["upload-offset"], offset.to_string());
        assert_eq!(head.headers()["x-relaychat-chunk-size"], chunk.to_string());
    }
    assert_eq!(
        put(0, prefix, sha256_hex(prefix)).await.unwrap().status(),
        409
    );
    assert_eq!(
        put(chunk, suffix, sha256_hex(b"wrong"))
            .await
            .unwrap()
            .status(),
        422
    );
    assert_eq!(
        put(chunk, b"wrong", sha256_hex(b"wrong"))
            .await
            .unwrap()
            .status(),
        422
    );
    assert!(!dir.join("blobs").join(&sha).exists());
    assert_eq!(
        put(0, prefix, sha256_hex(prefix)).await.unwrap().status(),
        204
    );
    assert_eq!(
        put(chunk, suffix, sha256_hex(suffix))
            .await
            .unwrap()
            .status(),
        200
    );
    assert_eq!(std::fs::read(dir.join("blobs").join(&sha)).unwrap(), bytes);
    for (signer, offset) in [(&owner, bytes.len()), (&other, 0)] {
        let head = request(reqwest::Method::HEAD, signer).send().await.unwrap();
        assert_eq!(head.headers()["upload-offset"], offset.to_string());
        assert_eq!(head.headers()["x-sha-256"], sha);
    }
    assert_eq!(
        std::fs::read_dir(dir.join("blobs/.partials"))
            .unwrap()
            .count(),
        0
    );
    std::fs::remove_dir_all(dir).unwrap();
}

#[tokio::test]
async fn blossom_partial_slots_are_bounded_per_signer() {
    let (base, _srv, dir) = spawn_test_server(Config::default()).await;
    let http = reqwest::Client::builder().no_proxy().build().unwrap();
    let owner = Keys::generate();
    let prefix = vec![42u8; 512 * 1024];
    for n in 1..=5 {
        let sha = sha256_hex(&[n]);
        let resp = http
            .put(format!("{base}/upload"))
            .header(
                "Authorization",
                make_bud11(&owner, "upload", &base, Some(&sha)),
            )
            .header("X-SHA-256", &sha)
            .header("X-Content-Length", prefix.len() + 1)
            .header("Upload-Offset", 0)
            .header("X-Chunk-SHA256", sha256_hex(&prefix))
            .body(prefix.clone())
            .send()
            .await
            .unwrap();
        assert_eq!(resp.status(), if n < 5 { 204 } else { 507 });
    }
    std::fs::remove_dir_all(dir).unwrap();
}

#[tokio::test]
async fn auxiliary_sessions_devices_prefs_unifiedpush_and_replay_revocation() {
    let up_hits = Arc::new(AtomicUsize::new(0));
    let up_hits_clone = Arc::clone(&up_hits);
    let up_listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let up_addr = up_listener.local_addr().unwrap();
    let up_app = Router::new().route(
        "/up/abc1234567890",
        post(move || {
            let hits = Arc::clone(&up_hits_clone);
            async move {
                hits.fetch_add(1, Ordering::SeqCst);
                axum::http::StatusCode::ACCEPTED
            }
        }),
    );
    tokio::spawn(async move {
        let _ = axum::serve(up_listener, up_app).await;
    });

    let (base, srv, dir) = spawn_test_server(Config {
        allow_insecure_unifiedpush_for_tests: true,
        ..Config::default()
    })
    .await;
    let client = reqwest::Client::new();
    let alice = Keys::generate();
    let alice_pk = alice.public_key().to_hex();
    let dev_sk = SigningKey::from_bytes(&[7u8; 32]);
    let dev_pub_b64 = B64_URL_NP.encode(dev_sk.verifying_key().as_bytes());

    // 1. Challenge
    let ch: Value = client
        .post(format!("{base}/v1/sessions/challenges"))
        .json(&json!({
            "nostr_public_key": alice_pk,
            "device_public_key": dev_pub_b64,
        }))
        .send()
        .await
        .unwrap()
        .json()
        .await
        .unwrap();
    let cid = ch["challenge_id"].as_str().unwrap();
    let nonce = ch["nonce"].as_str().unwrap();
    let aud = ch["audience"].as_str().unwrap();

    // 2. Establish session
    let jws = make_device_jws(&dev_sk, &dev_pub_b64, cid, nonce, aud, &alice_pk);
    let body = serde_json::to_vec(&json!({
        "challenge_id": cid,
        "nostr_public_key": alice_pk,
        "device_public_key": dev_pub_b64,
        "device_label": "Rust Phone",
        "device_proof_jws": jws,
    }))
    .unwrap();
    let sess_url = format!("{base}/v1/sessions");
    let auth = make_nip98(&alice, &sess_url, "POST", &body);
    let resp = client
        .post(&sess_url)
        .header("Authorization", auth)
        .header("Idempotency-Key", "idem-establish-0001")
        .header("Content-Type", "application/json")
        .body(body)
        .send()
        .await
        .unwrap();
    assert_eq!(resp.status().as_u16(), 201);
    let tok: Value = resp.json().await.unwrap();
    let access1 = tok["access_token"].as_str().unwrap().to_owned();
    let refresh1 = tok["refresh_token"].as_str().unwrap().to_owned();
    let device_id = tok["device_id"].as_str().unwrap().to_owned();

    // 3. Rename device with CAS ETag
    let bad_cas = client
        .patch(format!("{base}/v1/devices/{device_id}"))
        .bearer_auth(&access1)
        .header("If-Match", "\"99\"")
        .json(&json!({"label": "Wrong"}))
        .send()
        .await
        .unwrap();
    assert_eq!(bad_cas.status().as_u16(), 412);

    let ok_cas = client
        .patch(format!("{base}/v1/devices/{device_id}"))
        .bearer_auth(&access1)
        .header("If-Match", "\"1\"")
        .json(&json!({"label": "Primary Rust Phone"}))
        .send()
        .await
        .unwrap();
    assert_eq!(ok_cas.status().as_u16(), 200);
    assert_eq!(ok_cas.headers().get("etag").unwrap(), "\"2\"");

    // 4. Register UnifiedPush endpoint (with RFC 3339 +08:00 timezone offset) & dispatch wake push
    let up_url = format!("http://{up_addr}/up/abc1234567890");
    let reg = client
        .post(format!("{base}/v1/devices/{device_id}/push"))
        .bearer_auth(&access1)
        .header("Idempotency-Key", "idem-up-register-0001")
        .json(&json!({
            "provider": "unifiedpush",
            "token": up_url,
            "consent": true,
            "consented_at": "2026-04-15T08:00:00+08:00",
        }))
        .send()
        .await
        .unwrap();
    assert_eq!(reg.status().as_u16(), 201);

    let wake_body =
        serde_json::to_vec(&json!({"recipients": [alice_pk], "reason": "sync"})).unwrap();
    let wake_url = format!("{base}/v1/push/wake");
    let wake_resp = client
        .post(&wake_url)
        .header(
            "Authorization",
            make_nip98(&alice, &wake_url, "POST", &wake_body),
        )
        .header("Content-Type", "application/json")
        .body(wake_body)
        .send()
        .await
        .unwrap();
    assert_eq!(wake_resp.status().as_u16(), 202);
    let wake_json: Value = wake_resp.json().await.unwrap();
    assert_eq!(wake_json["accepted"], true);
    assert!(
        wake_json.get("dispatched").is_none(),
        "wake push response must not leak device dispatch count"
    );
    assert_eq!(up_hits.load(Ordering::SeqCst), 1);

    // Unregistered throwaway Nostr pubkeys must be rejected from /v1/push/wake (Round-3 #9)
    let stranger = Keys::generate();
    let stranger_body =
        serde_json::to_vec(&json!({"recipients": [alice_pk], "reason": "sync"})).unwrap();
    let stranger_resp = client
        .post(&wake_url)
        .header(
            "Authorization",
            make_nip98(&stranger, &wake_url, "POST", &stranger_body),
        )
        .header("Content-Type", "application/json")
        .body(stranger_body)
        .send()
        .await
        .unwrap();
    assert_eq!(stranger_resp.status().as_u16(), 403);
    assert_eq!(up_hits.load(Ordering::SeqCst), 1);

    // 5. Refresh rotation + replay revokes entire session family!
    let r1 = client
        .post(format!("{base}/v1/sessions/refresh"))
        .header("Idempotency-Key", "idem-refresh-rot-0001")
        .json(&json!({"refresh_token": refresh1}))
        .send()
        .await
        .unwrap();
    assert_eq!(r1.status().as_u16(), 200);
    let r1_json: Value = r1.json().await.unwrap();
    let access2 = r1_json["access_token"].as_str().unwrap().to_owned();

    // Replaying refresh1 with a new Idempotency-Key MUST revoke family (including access2)!
    let replay = client
        .post(format!("{base}/v1/sessions/refresh"))
        .header("Idempotency-Key", "idem-refresh-replay-02")
        .json(&json!({"refresh_token": refresh1}))
        .send()
        .await
        .unwrap();
    assert_eq!(replay.status().as_u16(), 409);

    let after_revoke = client
        .get(format!("{base}/v1/sessions/current"))
        .bearer_auth(&access2)
        .send()
        .await
        .unwrap();
    assert_eq!(after_revoke.status().as_u16(), 401);

    assert!(srv.prune_expired(now_unix_secs() + 100_000_000).unwrap() >= 1);
    let _ = std::fs::remove_dir_all(&dir);
}

#[tokio::test]
async fn blossom_range_multi_owner_delete_and_call_eviction() {
    let lk_kicks = Arc::new(AtomicUsize::new(0));
    let lk_deletes = Arc::new(AtomicUsize::new(0));
    let k1 = Arc::clone(&lk_kicks);
    let d1 = Arc::clone(&lk_deletes);
    let lk_listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let lk_addr = lk_listener.local_addr().unwrap();
    let lk_app = Router::new()
        .route(
            "/twirp/livekit.RoomService/RemoveParticipant",
            post(move || {
                let c = Arc::clone(&k1);
                async move {
                    c.fetch_add(1, Ordering::SeqCst);
                    "{}"
                }
            }),
        )
        .route(
            "/twirp/livekit.RoomService/DeleteRoom",
            post(move || {
                let c = Arc::clone(&d1);
                async move {
                    c.fetch_add(1, Ordering::SeqCst);
                    "{}"
                }
            }),
        );
    tokio::spawn(async move {
        let _ = axum::serve(lk_listener, lk_app).await;
    });

    let cfg = Config {
        livekit_api_url: format!("http://{lk_addr}"),
        sfu_url: "wss://sfu.test.local".to_owned(),
        ..Config::default()
    };
    let (base, _srv, dir) = spawn_test_server(cfg).await;
    let client = reqwest::Client::new();
    let alice = Keys::generate();
    let bob = Keys::generate();

    // Blossom upload by BOTH Alice and Bob (same ciphertext)
    let blob = b"0123456789abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ";
    let sha = sha256_hex(blob);
    for uploader in [&alice, &bob] {
        let resp = client
            .put(format!("{base}/upload"))
            .header(
                "Authorization",
                make_bud11(uploader, "upload", &base, Some(&sha)),
            )
            .header("X-SHA-256", &sha)
            .body(blob.to_vec())
            .send()
            .await
            .unwrap();
        assert_eq!(resp.status().as_u16(), 200);
    }

    // HTTP Range partial fetch (206)
    let partial = client
        .get(format!("{base}/{sha}"))
        .header("Range", "bytes=10-19")
        .send()
        .await
        .unwrap();
    assert_eq!(partial.status().as_u16(), 206);
    assert_eq!(partial.bytes().await.unwrap().as_ref(), b"abcdefghij");

    // Alice deletes -> blob MUST stay alive for Bob!
    let del_a = client
        .delete(format!("{base}/{sha}"))
        .header(
            "Authorization",
            make_bud11(&alice, "delete", &base, Some(&sha)),
        )
        .send()
        .await
        .unwrap();
    assert_eq!(del_a.status().as_u16(), 204);
    assert_eq!(
        client
            .get(format!("{base}/{sha}"))
            .send()
            .await
            .unwrap()
            .status()
            .as_u16(),
        200
    );

    // Bob deletes -> blob now unlinked (404)!
    let del_b = client
        .delete(format!("{base}/{sha}"))
        .header(
            "Authorization",
            make_bud11(&bob, "delete", &base, Some(&sha)),
        )
        .send()
        .await
        .unwrap();
    assert_eq!(del_b.status().as_u16(), 204);
    assert_eq!(
        client
            .get(format!("{base}/{sha}"))
            .send()
            .await
            .unwrap()
            .status()
            .as_u16(),
        404
    );

    // Call Admission + LiveKit eviction + room delete
    let cap = "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA";
    let cap_digest = sha256_hex(cap.as_bytes());
    let create_body = serde_json::to_vec(&json!({
        "client_call_id": Uuid::new_v4().to_string(),
        "invitees": [bob.public_key().to_hex()],
        "join_capability_digest": cap_digest,
        "video": true,
        "media_e2ee_required": true,
    }))
    .unwrap();
    let create_url = format!("{base}/v1/calls");
    let c_resp = client
        .post(&create_url)
        .header(
            "Authorization",
            make_nip98(&alice, &create_url, "POST", &create_body),
        )
        .header("Idempotency-Key", "idem-call-create-0001")
        .header("Content-Type", "application/json")
        .body(create_body)
        .send()
        .await
        .unwrap();
    assert_eq!(c_resp.status().as_u16(), 201);
    let call_id = c_resp.json::<Value>().await.unwrap()["call_id"]
        .as_str()
        .unwrap()
        .to_owned();

    let bob_pid = Uuid::new_v4().to_string();
    let join_body = serde_json::to_vec(&json!({
        "participant_id": bob_pid,
        "invitation_capability": cap,
        "expected_revision": 1,
        "media_e2ee_supported": true,
    }))
    .unwrap();
    let join_url = format!("{base}/v1/calls/{call_id}/join");
    let j_resp = client
        .post(&join_url)
        .header(
            "Authorization",
            make_nip98(&bob, &join_url, "POST", &join_body),
        )
        .header("Idempotency-Key", "idem-call-join-bob-001")
        .header("Content-Type", "application/json")
        .body(join_body)
        .send()
        .await
        .unwrap();
    assert_eq!(j_resp.status().as_u16(), 200);
    let j_json: Value = j_resp.json().await.unwrap();
    assert_eq!(j_json["sfu_url"], "wss://sfu.test.local");
    assert_eq!(j_json["jwt"].as_str().unwrap().split('.').count(), 3);

    // Alice evicts Bob -> LiveKit RemoveParticipant called!
    let cap2 = "BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB";
    let upd_body = serde_json::to_vec(&json!({
        "invitees": [alice.public_key().to_hex()],
        "join_capability_digest": sha256_hex(cap2.as_bytes()),
        "key_epoch": 2,
    }))
    .unwrap();
    let upd_url = format!("{base}/v1/calls/{call_id}");
    let u_resp = client
        .patch(&upd_url)
        .header(
            "Authorization",
            make_nip98(&alice, &upd_url, "PATCH", &upd_body),
        )
        .header("If-Match", "\"1\"")
        .header("Content-Type", "application/json")
        .body(upd_body)
        .send()
        .await
        .unwrap();
    assert_eq!(u_resp.status().as_u16(), 200);
    assert_eq!(lk_kicks.load(Ordering::SeqCst), 1);

    // Alice ends call -> LiveKit DeleteRoom called!
    let end_resp = client
        .delete(&upd_url)
        .header("Authorization", make_nip98(&alice, &upd_url, "DELETE", &[]))
        .send()
        .await
        .unwrap();
    assert_eq!(end_resp.status().as_u16(), 204);
    assert_eq!(lk_deletes.load(Ordering::SeqCst), 1);

    let _ = std::fs::remove_dir_all(&dir);
}

#[tokio::test]
async fn self_host_provision_nip05_invite_app_links_and_terminal_qr() {
    let alice_pk = "a".repeat(64);
    let bob_pk = "b".repeat(64);
    let mut dir_map = HashMap::new();
    dir_map.insert("alice".to_owned(), alice_pk.clone());
    dir_map.insert("bob".to_owned(), bob_pk.clone());
    let cfg = Config {
        bootstrap_relays: vec!["wss://relay.acme.example".to_owned()],
        nip05_directory: dir_map,
        android_package_cert_sha256: "AA:BB:CC:DD".to_owned(),
        apple_app_id: "TEAMID1234.io.relaychat.app".to_owned(),
        ..Config::default()
    };
    let (base, _srv, dir) = spawn_test_server(cfg).await;
    let client = reqwest::Client::new();

    let prov: Value = client
        .get(format!("{base}/v1/provision"))
        .send()
        .await
        .unwrap()
        .json()
        .await
        .unwrap();
    let uri = prov["provision_uri"].as_str().unwrap();
    assert!(uri.starts_with("relaychat://provision?"));

    let mat = qr::encode_matrix(uri).unwrap();
    assert!(mat.len() >= 21 && mat.len() == mat[0].len());
    let art = qr::render_terminal(uri).unwrap();
    assert!(art.contains('█') && art.lines().count() >= 12);

    let n5: Value = client
        .get(format!("{base}/.well-known/nostr.json?name=alice"))
        .send()
        .await
        .unwrap()
        .json()
        .await
        .unwrap();
    assert_eq!(n5["names"]["alice"], alice_pk);
    assert!(n5["names"].get("bob").is_none());

    let inv_html = client
        .get(format!(
            "{base}/invite?id={alice_pk}&name=%3Cscript%3Ealert(1)%3C/script%3E"
        ))
        .send()
        .await
        .unwrap()
        .text()
        .await
        .unwrap();
    assert!(!inv_html.contains("<script>"));
    assert!(inv_html.contains("relaychat://add?"));

    let asset: Value = client
        .get(format!("{base}/.well-known/assetlinks.json"))
        .send()
        .await
        .unwrap()
        .json()
        .await
        .unwrap();
    assert_eq!(asset[0]["target"]["package_name"], "io.relaychat.app");

    let aasa: Value = client
        .get(format!("{base}/.well-known/apple-app-site-association"))
        .send()
        .await
        .unwrap()
        .json()
        .await
        .unwrap();
    assert_eq!(
        aasa["applinks"]["details"][0]["appIDs"][0],
        "TEAMID1234.io.relaychat.app"
    );

    let _ = std::fs::remove_dir_all(&dir);
}

#[tokio::test]
async fn hardening_rfc3339_dates_short_secret_blossom_length_and_call_idempotency() {
    // 1. Calendar validation in parse_rfc3339_utc
    assert!(relaychatd::auth::parse_rfc3339_utc("2026-02-30T00:00:00Z").is_none());
    assert!(relaychatd::auth::parse_rfc3339_utc("2026-04-31T00:00:00Z").is_none());
    assert!(relaychatd::auth::parse_rfc3339_utc("2026-02-29T00:00:00Z").is_none());
    assert!(relaychatd::auth::parse_rfc3339_utc("2028-02-29T00:00:00Z").is_some());

    // 2. Fail fast on short livekit_secret (< 16 chars)
    let tmp_dir = std::env::temp_dir().join(format!("relaychatd-short-sec-{}", Uuid::new_v4()));
    let store = Store::open(":memory:").unwrap();
    let short_res = Server::new(
        store,
        Config {
            blob_dir: tmp_dir.clone(),
            livekit_secret: "too-short".to_owned(),
            ..Config::default()
        },
    );
    assert!(short_res.is_err());
    let _ = std::fs::remove_dir_all(&tmp_dir);

    let (base, _srv, dir) = spawn_test_server(Config::default()).await;
    let client = reqwest::Client::new();
    let alice = Keys::generate();
    let bob = Keys::generate();

    // 3. Blossom PUT /upload rejects mismatched X-Content-Length
    let blob = b"ciphertext-payload-bytes";
    let sha = sha256_hex(blob);
    let bad_len = client
        .put(format!("{base}/upload"))
        .header(
            "Authorization",
            make_bud11(&alice, "upload", &base, Some(&sha)),
        )
        .header("X-SHA-256", &sha)
        .header("X-Content-Length", "999")
        .body(blob.to_vec())
        .send()
        .await
        .unwrap();
    assert_eq!(bad_len.status().as_u16(), 400);

    // 4. Call create atomic idempotency replay returns identical 201 call_id
    let cap = "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA";
    let create_body = serde_json::to_vec(&json!({
        "client_call_id": Uuid::new_v4().to_string(),
        "invitees": [bob.public_key().to_hex()],
        "join_capability_digest": sha256_hex(cap.as_bytes()),
        "video": false,
        "media_e2ee_required": true,
    }))
    .unwrap();
    let create_url = format!("{base}/v1/calls");
    let c1 = client
        .post(&create_url)
        .header(
            "Authorization",
            make_nip98(&alice, &create_url, "POST", &create_body),
        )
        .header("Idempotency-Key", "idem-atomic-call-0001")
        .header("Content-Type", "application/json")
        .body(create_body.clone())
        .send()
        .await
        .unwrap();
    assert_eq!(c1.status().as_u16(), 201);
    let cid1 = c1.json::<Value>().await.unwrap()["call_id"]
        .as_str()
        .unwrap()
        .to_owned();

    let c2 = client
        .post(&create_url)
        .header(
            "Authorization",
            make_nip98(&alice, &create_url, "POST", &create_body),
        )
        .header("Idempotency-Key", "idem-atomic-call-0001")
        .header("Content-Type", "application/json")
        .body(create_body)
        .send()
        .await
        .unwrap();
    assert_eq!(c2.status().as_u16(), 201);
    let cid2 = c2.json::<Value>().await.unwrap()["call_id"]
        .as_str()
        .unwrap()
        .to_owned();
    assert_eq!(cid1, cid2);

    // 5. PATCH /v1/calls/{id} returns 400 (not 404) for invalid join_capability_digest length
    let bad_upd = serde_json::to_vec(&json!({
        "invitees": [bob.public_key().to_hex()],
        "join_capability_digest": "abcd",
        "key_epoch": 2,
    }))
    .unwrap();
    let upd_url = format!("{base}/v1/calls/{cid1}");
    let u_resp = client
        .patch(&upd_url)
        .header(
            "Authorization",
            make_nip98(&alice, &upd_url, "PATCH", &bad_upd),
        )
        .header("If-Match", "\"1\"")
        .header("Content-Type", "application/json")
        .body(bad_upd)
        .send()
        .await
        .unwrap();
    assert_eq!(u_resp.status().as_u16(), 400);

    // 6. Issue #14: Personalized /invite?peer=... and /invite?group=... emit combined
    //    auto-provisioning relaychat://invite?... URIs with strict XSS escaping.
    let peer_pk = alice.public_key().to_hex();
    let peer_inv = client
        .get(format!(
            "{base}/invite?peer={peer_pk}&name=Alice+%3Cb%3EXSS%3C/b%3E"
        ))
        .send()
        .await
        .unwrap()
        .text()
        .await
        .unwrap();
    assert!(peer_inv.contains("relaychat://invite?"));
    assert!(peer_inv.contains(&format!("peer={peer_pk}")));
    assert!(peer_inv.contains("service="));
    assert!(!peer_inv.contains("<b>XSS</b>"));
    assert!(peer_inv.contains("&lt;b&gt;XSS&lt;/b&gt;"));

    let group_inv = client
        .get(format!("{base}/invite?channel=chan-123&group=OutdoorSquad"))
        .send()
        .await
        .unwrap()
        .text()
        .await
        .unwrap();
    assert!(group_inv.contains("relaychat://invite?"));
    assert!(group_inv.contains("channel=chan-123"));
    assert!(group_inv.contains("Join OutdoorSquad on RelayChat"));

    let _ = std::fs::remove_dir_all(&dir);
}

#[tokio::test]
async fn v18_metrics_auth_request_id_and_trusted_proxy_rate_limit() {
    let (base, _srv, dir) = spawn_test_server(Config {
        trust_forwarded_headers: true,
        metrics_bearer_token: "secret-scrape-token-123".to_owned(),
        rate_limit_rps: 1.0,
        rate_limit_burst: 2,
        ..Config::default()
    })
    .await;
    let client = reqwest::Client::new();

    // 1. x-request-id is emitted on responses
    let cap = client
        .get(format!("{base}/v1/capabilities"))
        .header("X-Forwarded-For", "198.51.100.10")
        .send()
        .await
        .unwrap();
    assert_eq!(cap.status().as_u16(), 200);
    assert!(cap.headers().get("x-request-id").is_some());

    // 2. Trusted loopback proxy isolates per-client rate limits via X-Forwarded-For
    let r2 = client
        .get(format!("{base}/v1/capabilities"))
        .header("X-Forwarded-For", "198.51.100.10")
        .send()
        .await
        .unwrap();
    assert_eq!(r2.status().as_u16(), 200);
    let r3 = client
        .get(format!("{base}/v1/capabilities"))
        .header("X-Forwarded-For", "198.51.100.10")
        .send()
        .await
        .unwrap();
    assert_eq!(r3.status().as_u16(), 429);
    // Different client IP behind same proxy is NOT rate-limited!
    let other_client = client
        .get(format!("{base}/v1/capabilities"))
        .header("X-Forwarded-For", "203.0.113.42")
        .send()
        .await
        .unwrap();
    assert_eq!(other_client.status().as_u16(), 200);

    // 3. /metrics allows direct loopback without XFF, denies proxied XFF without token,
    //    and allows proxied scrape with valid Bearer token.
    let direct_metrics = client.get(format!("{base}/metrics")).send().await.unwrap();
    assert_eq!(direct_metrics.status().as_u16(), 200);
    let text = direct_metrics.text().await.unwrap();
    assert!(text.contains("relaychatd_http_requests_total"));
    assert!(text.contains("relaychatd_rate_limited_total 1"));

    let proxied_unauth = client
        .get(format!("{base}/metrics"))
        .header("X-Forwarded-For", "203.0.113.99")
        .send()
        .await
        .unwrap();
    assert_eq!(proxied_unauth.status().as_u16(), 403);

    let proxied_auth = client
        .get(format!("{base}/metrics"))
        .header("X-Forwarded-For", "203.0.113.99")
        .header("Authorization", "Bearer secret-scrape-token-123")
        .send()
        .await
        .unwrap();
    assert_eq!(proxied_auth.status().as_u16(), 200);

    // 4. Issue #47: POST /v1/diagnostics with error_code + crash_fingerprint -> GET /v1/diagnostics/summary
    let alice = Keys::generate();
    let alice_pk = alice.public_key().to_hex();
    let dev_sk = SigningKey::from_bytes(&[7u8; 32]);
    let dev_pub_b64 = B64_URL_NP.encode(dev_sk.verifying_key().as_bytes());
    let ch_resp: Value = client
        .post(format!("{base}/v1/sessions/challenges"))
        .header("X-Forwarded-For", "198.51.100.77")
        .json(&json!({
            "nostr_public_key": alice_pk,
            "device_public_key": dev_pub_b64,
        }))
        .send()
        .await
        .unwrap()
        .json()
        .await
        .unwrap();
    let cid = ch_resp["challenge_id"].as_str().unwrap();
    let nonce = ch_resp["nonce"].as_str().unwrap();
    let aud = ch_resp["audience"].as_str().unwrap();
    let jws = make_device_jws(&dev_sk, &dev_pub_b64, cid, nonce, aud, &alice_pk);
    let sess_url = format!("{base}/v1/sessions");
    let sess_body = serde_json::to_vec(&json!({
        "challenge_id": cid,
        "nostr_public_key": alice_pk,
        "device_public_key": dev_pub_b64,
        "device_label": "Diag Phone",
        "device_proof_jws": jws,
    }))
    .unwrap();
    let sess_resp: Value = client
        .post(&sess_url)
        .header("X-Forwarded-For", "198.51.100.78")
        .header(
            "Authorization",
            make_nip98(&alice, &sess_url, "POST", &sess_body),
        )
        .header("Idempotency-Key", "diag-00000000001")
        .header("Content-Type", "application/json")
        .body(sess_body)
        .send()
        .await
        .unwrap()
        .json()
        .await
        .unwrap();
    let bearer = sess_resp["access_token"].as_str().unwrap();

    let diag_ok = client
        .post(format!("{base}/v1/diagnostics"))
        .header("X-Forwarded-For", "198.51.100.79")
        .header("Authorization", format!("Bearer {bearer}"))
        .header("Idempotency-Key", "diag-00000000002")
        .json(&json!({
            "consent": true,
            "consented_at": relaychatd::auth::format_rfc3339_utc(relaychatd::auth::now_unix_secs()),
            "platform": "android",
            "app_version": "v0.2.1",
            "error_code": "flutter_error",
            "crash_fingerprint": "0123456789abcdef0123456789abcdef",
            "counters": {"sync_failures": 1},
        }))
        .send()
        .await
        .unwrap();
    assert_eq!(diag_ok.status().as_u16(), 201);

    let diag_bad_code = client
        .post(format!("{base}/v1/diagnostics"))
        .header("X-Forwarded-For", "198.51.100.80")
        .header("Authorization", format!("Bearer {bearer}"))
        .header("Idempotency-Key", "diag-00000000003")
        .json(&json!({
            "consent": true,
            "consented_at": relaychatd::auth::format_rfc3339_utc(relaychatd::auth::now_unix_secs()),
            "platform": "android",
            "app_version": "v0.2.1",
            "error_code": "INVALID SPACE!",
            "counters": {},
        }))
        .send()
        .await
        .unwrap();
    assert_eq!(diag_bad_code.status().as_u16(), 400);

    let sum_denied = client
        .get(format!("{base}/v1/diagnostics/summary"))
        .header("X-Forwarded-For", "203.0.113.99")
        .send()
        .await
        .unwrap();
    assert_eq!(sum_denied.status().as_u16(), 403);

    let sum_ok = client
        .get(format!("{base}/v1/diagnostics/summary"))
        .header("X-Forwarded-For", "203.0.113.100")
        .header("Authorization", "Bearer secret-scrape-token-123")
        .send()
        .await
        .unwrap();
    assert_eq!(sum_ok.status().as_u16(), 200);
    let summary_json = sum_ok.json::<Value>().await.unwrap();
    assert_eq!(summary_json["total"].as_u64(), Some(1));
    assert_eq!(
        summary_json["by_error_code"]["flutter_error"].as_u64(),
        Some(1)
    );
    assert_eq!(summary_json["by_version"]["v0.2.1"].as_u64(), Some(1));

    let _ = std::fs::remove_dir_all(&dir);
}

#[tokio::test]
async fn v20_concurrency_idempotency_blossom_and_diagnostics_stress() {
    let cfg = Config {
        rate_limit_rps: 500.0,
        rate_limit_burst: 500,
        metrics_bearer_token: "stress-tok-000001".to_owned(),
        ..Config::default()
    };
    let (base, _srv, dir) = spawn_test_server(cfg).await;
    let client = reqwest::Client::new();

    // Establish authenticated session for Alice
    let alice = Keys::generate();
    let alice_pk = alice.public_key().to_hex();
    let dev_sk = SigningKey::from_bytes(&[9u8; 32]);
    let dev_pub_b64 = B64_URL_NP.encode(dev_sk.verifying_key().as_bytes());
    let ch_resp: Value = client
        .post(format!("{base}/v1/sessions/challenges"))
        .json(&json!({
            "nostr_public_key": alice_pk,
            "device_public_key": dev_pub_b64,
        }))
        .send()
        .await
        .unwrap()
        .json()
        .await
        .unwrap();
    let jws = make_device_jws(
        &dev_sk,
        &dev_pub_b64,
        ch_resp["challenge_id"].as_str().unwrap(),
        ch_resp["nonce"].as_str().unwrap(),
        ch_resp["audience"].as_str().unwrap(),
        &alice_pk,
    );
    let sess_url = format!("{base}/v1/sessions");
    let sess_body = serde_json::to_vec(&json!({
        "challenge_id": ch_resp["challenge_id"],
        "nostr_public_key": alice_pk,
        "device_public_key": dev_pub_b64,
        "device_label": "Stress Runner",
        "device_proof_jws": jws,
    }))
    .unwrap();
    let sess_resp: Value = client
        .post(&sess_url)
        .header(
            "Authorization",
            make_nip98(&alice, &sess_url, "POST", &sess_body),
        )
        .header("Idempotency-Key", "stress-000000000")
        .header("Content-Type", "application/json")
        .body(sess_body)
        .send()
        .await
        .unwrap()
        .json()
        .await
        .unwrap();
    let bearer = sess_resp["access_token"].as_str().unwrap().to_owned();
    let consented_at = relaychatd::auth::format_rfc3339_utc(relaychatd::auth::now_unix_secs());

    // 1. 12 concurrent identical POST /v1/diagnostics with the SAME Idempotency-Key
    // must never duplicate rows under SQLite lock contention.
    let mut same_key_tasks = Vec::new();
    for _ in 0..12 {
        let c = client.clone();
        let u = format!("{base}/v1/diagnostics");
        let b = bearer.clone();
        let ts = consented_at.clone();
        same_key_tasks.push(tokio::spawn(async move {
            let res = c
                .post(&u)
                .header("Authorization", format!("Bearer {b}"))
                .header("Idempotency-Key", "stress-000000001")
                .json(&json!({
                    "consent": true,
                    "consented_at": ts,
                    "platform": "desktop",
                    "app_version": "v0.2.1",
                    "error_code": "race_dedup_probe",
                    "crash_fingerprint": "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
                    "counters": {"sync_failures": 1},
                }))
                .send()
                .await
                .unwrap();
            let status = res.status().as_u16();
            let body: Value = res.json().await.unwrap();
            (
                status,
                body["diagnostic_id"].as_str().unwrap_or("").to_owned(),
            )
        }));
    }
    let mut ids = Vec::new();
    for t in same_key_tasks {
        let (status, diag_id) = t.await.unwrap();
        assert_eq!(status, 201);
        assert!(!diag_id.is_empty());
        ids.push(diag_id);
    }
    let first_id = ids[0].clone();
    assert!(ids.iter().all(|id| id == &first_id));

    // 2. 16 concurrent distinct diagnostics writes + concurrent /v1/diagnostics/summary & /metrics reads.
    let mut mixed_tasks = Vec::new();
    for i in 0..16usize {
        let c = client.clone();
        let u = format!("{base}/v1/diagnostics");
        let b = bearer.clone();
        let ts = consented_at.clone();
        let idem = format!("stress-0000001{:02}", i);
        let code = if i % 2 == 0 {
            "sync_timeout"
        } else {
            "ffi_panic"
        };
        mixed_tasks.push(tokio::spawn(async move {
            let res = c
                .post(&u)
                .header("Authorization", format!("Bearer {b}"))
                .header("Idempotency-Key", idem)
                .json(&json!({
                    "consent": true,
                    "consented_at": ts,
                    "platform": "android",
                    "app_version": "v0.2.1",
                    "error_code": code,
                    "counters": {"sync_failures": i},
                }))
                .send()
                .await
                .unwrap();
            assert_eq!(res.status().as_u16(), 201);
        }));
    }
    for _ in 0..6 {
        let c = client.clone();
        let sum_u = format!("{base}/v1/diagnostics/summary");
        let met_u = format!("{base}/metrics");
        mixed_tasks.push(tokio::spawn(async move {
            let r1 = c.get(&sum_u).send().await.unwrap();
            assert_eq!(r1.status().as_u16(), 200);
            let r2 = c.get(&met_u).send().await.unwrap();
            assert_eq!(r2.status().as_u16(), 200);
        }));
    }
    for t in mixed_tasks {
        t.await.unwrap();
    }

    let final_sum: Value = client
        .get(format!("{base}/v1/diagnostics/summary"))
        .send()
        .await
        .unwrap()
        .json()
        .await
        .unwrap();
    assert_eq!(final_sum["total"].as_u64(), Some(17));
    assert_eq!(
        final_sum["by_error_code"]["race_dedup_probe"].as_u64(),
        Some(1)
    );
    assert_eq!(final_sum["by_error_code"]["sync_timeout"].as_u64(), Some(8));
    assert_eq!(final_sum["by_error_code"]["ffi_panic"].as_u64(), Some(8));

    // 3. 8 concurrent Blossom blob uploads & verified GET reads.
    let mut blob_tasks = Vec::new();
    for i in 0..8usize {
        let c = client.clone();
        let base_c = base.clone();
        let keys = alice.clone();
        blob_tasks.push(tokio::spawn(async move {
            let payload = format!(
                "concurrent-blossom-blob-payload-{i:04}-{}",
                "Z".repeat(256 + i)
            )
            .into_bytes();
            use sha2::Digest;
            let sha = hex::encode(sha2::Sha256::digest(&payload));
            let auth = make_bud11(&keys, "upload", &base_c, Some(&sha));
            let up = c
                .put(format!("{base_c}/upload"))
                .header("Authorization", auth)
                .header("Content-Type", "application/octet-stream")
                .body(payload.clone())
                .send()
                .await
                .unwrap();
            assert_eq!(up.status().as_u16(), 200);
            let got = c.get(format!("{base_c}/{sha}")).send().await.unwrap();
            assert_eq!(got.status().as_u16(), 200);
            assert_eq!(got.bytes().await.unwrap().as_ref(), payload.as_slice());
        }));
    }
    for t in blob_tasks {
        t.await.unwrap();
    }

    let _ = std::fs::remove_dir_all(&dir);
}
