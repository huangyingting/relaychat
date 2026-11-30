use std::io::Write;
use std::process::{Command, Stdio};

use nostr_sdk::prelude::*;
use relaychat_nostr::ffi::request_json;
use serde_json::{Value, json};

#[test]
fn rejects_unknown_commands_fields_invalid_utf8_and_oversized_requests() {
    for request in [
        br#"{"command":"export_secret"}"#.as_slice(),
        br#"{"command":"resolve_peer","input":"bad","unexpected":true}"#.as_slice(),
        &[0xff],
    ] {
        let response: Value = serde_json::from_str(&request_json(request)).unwrap();
        assert_eq!(response["error"], "invalid_request");
    }
    let response: Value = serde_json::from_str(&request_json(&vec![b' '; 65_537])).unwrap();
    assert_eq!(response["error"], "payload_too_large");
}

#[test]
fn cli_recovers_after_invalid_utf8_and_oversized_lines() {
    let mut child = Command::new(env!("CARGO_BIN_EXE_relaychat-nostr"))
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .spawn()
        .unwrap();
    let key = Keys::generate().public_key().to_hex();
    let mut input = child.stdin.take().unwrap();
    input.write_all(&[0xff, b'\n']).unwrap();
    input.write_all("界".repeat(60_000).as_bytes()).unwrap();
    writeln!(input).unwrap();
    writeln!(input, "{}", json!({"command":"resolve_peer","input":key})).unwrap();
    drop(input);
    let output = child.wait_with_output().unwrap();
    assert!(output.status.success());
    let responses: Vec<Value> = String::from_utf8(output.stdout)
        .unwrap()
        .lines()
        .map(|line| serde_json::from_str(line).unwrap())
        .collect();
    assert_eq!(responses[0]["error"], "invalid_request");
    assert_eq!(responses[1]["error"], "payload_too_large");
    assert_eq!(responses[2]["result"]["public_key"], key);
}
