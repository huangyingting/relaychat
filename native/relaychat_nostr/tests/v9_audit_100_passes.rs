use std::net::IpAddr;

use base64::Engine as _;
use base64::engine::general_purpose::STANDARD as BASE64_STD;
use relaychat_nostr::bitchat_wire::{
    BITCHAT_FLAG_HAS_RECIPIENT, BITCHAT_HEADER_LEN_V1, BITCHAT_SENDER_ID_LEN,
    BITCHAT_TYPE_NOISE_ENCRYPTED, BITCHAT_WIRE_VERSION_V1, BitchatWirePacket,
    build_signed_bitchat_announcement,
};
use relaychat_nostr::calls::{CallSignalPayload, CallSubsystem};
use relaychat_nostr::crypto::parse_nostr_secret;
use relaychat_nostr::ffi::request_json;
use relaychat_nostr::nostr_ext::{is_ssrf_blocked_ip, parse_bunker_uri};
use serde_json::{Value, json};

#[test]
fn v9_audit_100_passes_core_crypto_wire_ssrf_and_ffi_hardening() {
    // 1. Pass 023: Expanded IPv6-mapped IPv4, NAT64 v2 (64:ff9b:1::/48), and RFC 2544 benchmark block
    for blocked in [
        "198.18.0.1",
        "198.19.255.254",
        "0000:0000:0000:0000:0000:ffff:127.0.0.1",
        "64:ff9b:1::a00:1",
    ] {
        let ip: IpAddr = blocked.parse().expect(blocked);
        assert!(
            is_ssrf_blocked_ip(ip, false),
            "v9 SSRF guard must block {blocked}"
        );
    }

    // 2. Pass 024: NIP-46 bunker URI rejects ws:// non-loopback / private relays
    assert!(
        parse_bunker_uri(&format!(
            "bunker://{}?relay=ws://10.0.0.5:7777&secret=supersecret",
            "a".repeat(64)
        ))
        .is_err()
    );
    let sanitized_bunker = parse_bunker_uri(&format!(
        "bunker://{}?relay=wss://relay.damus.io&secret=supersecret",
        "b".repeat(64)
    ))
    .expect("valid public wss bunker URI");
    assert_eq!(sanitized_bunker.secret.as_deref(), Some("supersecret"));

    // 3. Pass 026: NIP-49 scrypt log_n > 20 DoS bomb rejected before allocation
    let mut fake_payload = vec![0x02u8, 22u8]; // version=0x02, log_n=22 (> 20 cap)
    fake_payload.extend_from_slice(&[0u8; 89]);
    let encoded_ncrypt = nostr_bech32_helper::encode_ncryptsec(&fake_payload).unwrap();
    assert!(parse_nostr_secret(&encoded_ncrypt, Some("password")).is_err());

    // 4. Pass 020-021: BitChat recipient-flag trailing junk rejection + multibyte UTF-8 safe truncation
    let mut bad_recipient_pkt = vec![0u8; BITCHAT_HEADER_LEN_V1 + BITCHAT_SENDER_ID_LEN * 2 + 5];
    bad_recipient_pkt[0] = BITCHAT_WIRE_VERSION_V1;
    bad_recipient_pkt[1] = BITCHAT_TYPE_NOISE_ENCRYPTED;
    bad_recipient_pkt[11] = BITCHAT_FLAG_HAS_RECIPIENT;
    // payload_len is 0 at bytes 12..14, so trailing 5 bytes must be rejected!
    assert!(BitchatWirePacket::decode(&bad_recipient_pkt).is_err());

    let cjk_sender_pkt = build_signed_bitchat_announcement(
        "你好世界🙂RelayChatNodeWithLongMultibyteNickname",
        &[0x11; 32],
        &[0x22; 32],
        1_700_000_000_000,
        5,
    )
    .expect("encode multibyte nickname");
    let encoded_cjk = cjk_sender_pkt.encode(true).expect("encode packet");
    let decoded_cjk = BitchatWirePacket::decode(&encoded_cjk).expect("decode multibyte packet");
    assert!(!decoded_cjk.payload.is_empty());

    // 5. Pass 033-034: CallSubsystem anti-rollback epoch enforcement & unauthorized sender rejection
    let calls = CallSubsystem::new();
    let alice_pk = "1".repeat(64);
    let mallory_pk = "9".repeat(64);
    let invite_sig = CallSignalPayload {
        mesh_adpcm: false,
        relaychat_call_signal: 1,
        action: "invite".to_owned(),
        call_id: "call_v9_epoch_guard".to_owned(),
        conversation_id: "conv_v9".to_owned(),
        video: false,
        sfu_url: None,
        invitation_capability: None,
        media_secret_b64: Some(BASE64_STD.encode([0x55u8; 32])),
        revision: 1,
        key_epoch: 2,
        sender_pubkey: alice_pk.clone(),
    };
    let view = calls
        .ingest_call_signal_for_account(Some("acct_v9"), &invite_sig, None)
        .expect("valid invite ingested");
    assert_eq!(view.key_epoch, 2);

    // Rekey with equal/older epoch must be rejected (anti-rollback)
    let mut stale_rekey = invite_sig.clone();
    stale_rekey.action = "rekey".to_owned();
    stale_rekey.revision = 2;
    stale_rekey.key_epoch = 2;
    stale_rekey.media_secret_b64 = Some(BASE64_STD.encode([0x66u8; 32]));
    assert!(
        calls
            .ingest_call_signal_for_account(Some("acct_v9"), &stale_rekey, None)
            .is_err(),
        "rekey with non-monotonic epoch must be rejected"
    );
    // Unauthorized non-participant rekey must be rejected
    let mut mallory_rekey = invite_sig.clone();
    mallory_rekey.action = "rekey".to_owned();
    mallory_rekey.revision = 3;
    mallory_rekey.key_epoch = 3;
    mallory_rekey.sender_pubkey = mallory_pk;
    mallory_rekey.media_secret_b64 = Some(BASE64_STD.encode([0x77u8; 32]));
    assert!(
        calls
            .ingest_call_signal_for_account(Some("acct_v9"), &mallory_rekey, None)
            .is_err(),
        "unauthorized sender rekey must be rejected"
    );
    let enc_frame = calls
        .encrypt_media_frame("call_v9_epoch_guard", b"opus-v9-frame")
        .expect("encrypt call media frame");
    let dec_frame = calls
        .decrypt_media_frame("call_v9_epoch_guard", &enc_frame)
        .expect("decrypt call media frame");
    assert_eq!(dec_frame, b"opus-v9-frame");

    // 6. Pass 001, 005, 039: FFI >4 MiB payload cap + SQLite LIKE wildcard literal escaping in messages_search
    let oversized_req = format!(
        "{{\"command\":\"engine_open\",\"pad\":\"{}\"}}",
        "A".repeat(4 * 1024 * 1024 + 64)
    );
    let over_res: Value = serde_json::from_str(&request_json(oversized_req.as_bytes())).unwrap();
    assert_eq!(over_res["ok"], false);
    assert_eq!(over_res["error"], "payload_too_large");

    let open_res: Value = serde_json::from_str(&request_json(
        json!({"command": "engine_open"}).to_string().as_bytes(),
    ))
    .unwrap();
    let engine_handle = open_res["result"]["engine_handle"].as_u64().unwrap();
    let acct_res: Value = serde_json::from_str(&request_json(
        json!({
            "command": "accounts_create_local",
            "engine_handle": engine_handle,
            "display_name": "V9Vault"
        })
        .to_string()
        .as_bytes(),
    ))
    .unwrap();
    let account_id = acct_res["result"]["account_id"].as_str().unwrap();
    let session_gen = acct_res["result"]["session_generation"].as_u64().unwrap();

    let conv_res: Value = serde_json::from_str(&request_json(
        json!({
            "command": "conversations_create",
            "engine_handle": engine_handle,
            "account_id": account_id,
            "session_generation": session_gen,
            "plane": "relaymesh",
            "crypto_suite": "public",
            "kind": "channel",
            "title": "v9-search-room",
            "invitees": []
        })
        .to_string()
        .as_bytes(),
    ))
    .unwrap();
    let conv_id = conv_res["result"]["conversation_id"].as_str().unwrap();

    let send_res: Value = serde_json::from_str(&request_json(
        json!({
            "command": "messages_send_text",
            "engine_handle": engine_handle,
            "account_id": account_id,
            "session_generation": session_gen,
            "conversation_id": conv_id,
            "client_id": "v9-msg-1",
            "text": "Normal secret note without percent sign"
        })
        .to_string()
        .as_bytes(),
    ))
    .unwrap();
    assert_eq!(send_res["ok"], true);

    // Searching literal "%" MUST NOT match messages that lack a literal '%' character!
    let search_pct: Value = serde_json::from_str(&request_json(
        json!({
            "command": "messages_search",
            "engine_handle": engine_handle,
            "account_id": account_id,
            "session_generation": session_gen,
            "query": "%"
        })
        .to_string()
        .as_bytes(),
    ))
    .unwrap();
    assert_eq!(search_pct["ok"], true);
    assert_eq!(search_pct["result"].as_array().unwrap().len(), 0);

    let close_res: Value = serde_json::from_str(&request_json(
        json!({"command": "engine_close", "engine_handle": engine_handle})
            .to_string()
            .as_bytes(),
    ))
    .unwrap();
    assert_eq!(close_res["ok"], true);
}

mod nostr_bech32_helper {
    pub fn encode_ncryptsec(data: &[u8]) -> Option<String> {
        const CHARSET: &[u8] = b"qpzry9x8gf2tvdw0s3jn54khce6mua7l";
        let mut five_bit = Vec::with_capacity((data.len() * 8).div_ceil(5));
        let mut acc: u32 = 0;
        let mut bits: u32 = 0;
        for &b in data {
            acc = (acc << 8) | u32::from(b);
            bits += 8;
            while bits >= 5 {
                bits -= 5;
                five_bit.push(((acc >> bits) & 31) as u8);
            }
        }
        if bits > 0 {
            five_bit.push(((acc << (5 - bits)) & 31) as u8);
        }
        let hrp = b"ncryptsec";
        let polymod = |values: &[u8]| -> u32 {
            let mut chk: u32 = 1;
            let generator = [
                0x3b6a_57b2u32,
                0x2650_8e6d,
                0x1ea1_19fa,
                0x3d42_33dd,
                0x2a14_62b3,
            ];
            for &v in values {
                let top = chk >> 25;
                chk = ((chk & 0x01ff_ffff) << 5) ^ u32::from(v);
                for (i, &g) in generator.iter().enumerate() {
                    if ((top >> i) & 1) != 0 {
                        chk ^= g;
                    }
                }
            }
            chk
        };
        let mut chk_in = Vec::new();
        for &c in hrp {
            chk_in.push(c >> 5);
        }
        chk_in.push(0);
        for &c in hrp {
            chk_in.push(c & 31);
        }
        chk_in.extend_from_slice(&five_bit);
        chk_in.extend_from_slice(&[0u8; 6]);
        let m = polymod(&chk_in) ^ 0x2bc8_30a3; // Bech32m constant
        let mut out = String::from("ncryptsec1");
        for &u in &five_bit {
            out.push(CHARSET[usize::from(u)] as char);
        }
        for i in 0..6 {
            let d = ((m >> (5 * (5 - i))) & 31) as usize;
            out.push(CHARSET[d] as char);
        }
        Some(out)
    }
}
