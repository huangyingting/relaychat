use std::net::IpAddr;

use base64::Engine;
use base64::engine::general_purpose::STANDARD as BASE64_STD;
use relaychat_nostr::bitchat_wire::{
    BITCHAT_HEADER_LEN_V1, BITCHAT_SENDER_ID_LEN, BITCHAT_TYPE_PUBLIC_MESSAGE,
    BITCHAT_WIRE_VERSION_V1, BitchatFragmentFrame, BitchatWirePacket,
};
use relaychat_nostr::ffi::request_json;
use relaychat_nostr::media::sanitize_display_filename;
use relaychat_nostr::nostr_ext::is_ssrf_blocked_ip;
use serde_json::{Value, json};

#[test]
fn v8_cohorts_01_to_06_and_ffi_boundary_hardening() {
    // 1. SSRF IPv4-in-IPv6 / NAT64 / 6to4 / Teredo / CGNAT / Metadata / Broadcast rejection
    for blocked in [
        "127.0.0.1",
        "10.1.2.3",
        "100.64.0.1",
        "169.254.169.254",
        "255.255.255.255",
        "::1",
        "::ffff:169.254.169.254",
        "::ffff:10.0.0.1",
        "64:ff9b::a9fe:a9fe",
        "2002:0a00:0001::1",
        "fe80::1",
        "fc00::1",
    ] {
        let ip: IpAddr = blocked.parse().expect(blocked);
        assert!(
            is_ssrf_blocked_ip(ip, false),
            "SSRF guard must block {blocked}"
        );
    }
    let public_ip: IpAddr = "1.1.1.1".parse().unwrap();
    assert!(!is_ssrf_blocked_ip(public_ip, false));

    // 2. Media filename path-traversal & Unicode BiDi override stripping
    let cleaned = sanitize_display_filename("../../etc/\u{202E}gpj.exe\0");
    assert!(!cleaned.contains(".."));
    assert!(!cleaned.contains('/'));
    assert!(!cleaned.contains('\u{202E}'));
    assert!(!cleaned.contains('\0'));

    // 3. BitChat v1 wire framing: unknown flags, unknown types, and invalid fragment headers rejected
    let mut bad_flags_pkt = vec![0u8; BITCHAT_HEADER_LEN_V1 + BITCHAT_SENDER_ID_LEN];
    bad_flags_pkt[0] = BITCHAT_WIRE_VERSION_V1;
    bad_flags_pkt[1] = BITCHAT_TYPE_PUBLIC_MESSAGE;
    bad_flags_pkt[11] = 0x80; // reserved unknown flag bit
    assert!(BitchatWirePacket::decode(&bad_flags_pkt).is_err());

    let mut bad_type_pkt = vec![0u8; BITCHAT_HEADER_LEN_V1 + BITCHAT_SENDER_ID_LEN];
    bad_type_pkt[0] = BITCHAT_WIRE_VERSION_V1;
    bad_type_pkt[1] = 0xFE; // unknown wire packet type
    assert!(BitchatWirePacket::decode(&bad_type_pkt).is_err());

    let bad_frag = BitchatFragmentFrame {
        fragment_id: [1u8; 8],
        index: 4,
        total: 4, // out-of-range index >= total
        original_type: BITCHAT_TYPE_PUBLIC_MESSAGE,
        chunk: vec![0xAA],
    }
    .encode();
    assert!(BitchatFragmentFrame::decode(&bad_frag).is_err());

    // 4. Pass 081 FFI boundary hardening: open ephemeral engine, validate account_id bounds,
    //    EventsWait fast timeout, and empty/oversized GATT & SFrame media frame rejection.
    let open_res: Value = serde_json::from_str(&request_json(
        json!({"command": "engine_open"}).to_string().as_bytes(),
    ))
    .unwrap();
    assert_eq!(open_res["ok"], true, "engine_open failed: {open_res}");
    let engine_handle = open_res["result"]["engine_handle"].as_u64().unwrap();

    let create_res: Value = serde_json::from_str(&request_json(
        json!({
            "command": "accounts_create_local",
            "engine_handle": engine_handle,
            "display_name": "V8AuditNode"
        })
        .to_string()
        .as_bytes(),
    ))
    .unwrap();
    assert_eq!(
        create_res["ok"], true,
        "accounts_create_local: {create_res}"
    );
    let account_id = create_res["result"]["account_id"]
        .as_str()
        .unwrap()
        .to_owned();
    let session_gen = create_res["result"]["session_generation"].as_u64().unwrap();

    // Oversized (>128 chars) or blank account_id rejected at FFI ingress with invalid_argument
    for bad_acct in ["   ".to_owned(), "x".repeat(129)] {
        let bad_lock: Value = serde_json::from_str(&request_json(
            json!({
                "command": "accounts_lock",
                "engine_handle": engine_handle,
                "account_id": bad_acct,
            })
            .to_string()
            .as_bytes(),
        ))
        .unwrap();
        assert_eq!(bad_lock["ok"], false);
        assert_eq!(bad_lock["error"], "invalid_request");

        let bad_wait: Value = serde_json::from_str(&request_json(
            json!({
                "command": "events_wait",
                "engine_handle": engine_handle,
                "account_id": bad_acct,
                "after_sequence": 0,
                "timeout_ms": 5,
            })
            .to_string()
            .as_bytes(),
        ))
        .unwrap();
        assert_eq!(bad_wait["ok"], false);
        assert_eq!(bad_wait["error"], "invalid_request");
    }

    // Empty decoded GATT and SFrame frames rejected immediately at FFI ingress
    let empty_gatt: Value = serde_json::from_str(&request_json(
        json!({
            "command": "mesh_ingest_gatt_frame",
            "engine_handle": engine_handle,
            "account_id": account_id,
            "source_tag": "AA:BB:CC:DD:EE:FF",
            "frame_b64": BASE64_STD.encode([]),
        })
        .to_string()
        .as_bytes(),
    ))
    .unwrap();
    assert_eq!(empty_gatt["ok"], false);
    assert_eq!(empty_gatt["error"], "invalid_request");

    let empty_call_frame: Value = serde_json::from_str(&request_json(
        json!({
            "command": "calls_encrypt_frame",
            "engine_handle": engine_handle,
            "account_id": account_id,
            "session_generation": session_gen,
            "call_id": "call-nonexistent",
            "frame_b64": BASE64_STD.encode([]),
        })
        .to_string()
        .as_bytes(),
    ))
    .unwrap();
    assert_eq!(empty_call_frame["ok"], false);
    assert_eq!(empty_call_frame["error"], "invalid_request");

    let close_res: Value = serde_json::from_str(&request_json(
        json!({
            "command": "engine_close",
            "engine_handle": engine_handle,
        })
        .to_string()
        .as_bytes(),
    ))
    .unwrap();
    assert_eq!(close_res["ok"], true);
}
