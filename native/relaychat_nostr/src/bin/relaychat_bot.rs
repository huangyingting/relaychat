//! `relaychat-bot`: Self-hosted Homelab, NAS, CI/CD, and AI Agent Webhook-to-NIP17 Daemon (#10).
//!
//! Exposes a lightweight authenticated local HTTP webhook endpoint (`POST /webhook`) that converts
//! Prometheus Alertmanager, Home Assistant, GitHub, generic JSON alerts, or structured AI Agent
//! approval requests (`action_card`) into end-to-end encrypted NIP-17 DMs delivered via
//! `RelayChatEngine` without exposing sensitive logs to Telegram or Slack.
//!
//! Environment variables:
//! - `RELAYCHAT_BOT_LISTEN`    : Bind address (default: `127.0.0.1:8790`)
//! - `RELAYCHAT_BOT_TOKEN`     : Required Bearer token (>= 16 chars)
//! - `RELAYCHAT_BOT_RELAYS`    : Comma-separated Nostr relay URLs (e.g. `wss://relay.example.org`)
//! - `RELAYCHAT_BOT_RECIPIENT` : Default target `npub1...` or 64-hex Nostr pubkey
//! - `RELAYCHAT_BOT_SECRET`    : Optional bot `nsec` / 64-hex secret (auto-persisted in data dir if unset)
//! - `RELAYCHAT_BOT_DATA_DIR`  : Vault directory (default: `./relaychat_bot_vault`)
//! - `RELAYCHAT_BOT_NAME`      : Display name (default: `RelayChat Bot`)

use std::path::PathBuf;
use std::sync::Arc;
use std::time::Duration;

use relaychat_nostr::RelayChatEngine;
use relaychat_nostr::session::parse_peer;
use relaychat_nostr::store::EndpointConfig;
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::{TcpListener, TcpStream};
use uuid::Uuid;

const MAX_HTTP_REQUEST_BYTES: usize = 128 * 1024;

#[derive(Debug, Deserialize)]
struct WebhookPayload {
    #[serde(default)]
    recipient: Option<String>,
    #[serde(default)]
    title: Option<String>,
    #[serde(default)]
    message: Option<String>,
    #[serde(default)]
    alerts: Option<Vec<Value>>,
    #[serde(default)]
    action_card: Option<ActionCardRequest>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
struct ActionCardRequest {
    #[serde(default)]
    request_id: String,
    title: String,
    summary: String,
    #[serde(default = "default_approve_label")]
    approve_label: String,
    #[serde(default = "default_reject_label")]
    reject_label: String,
}

fn default_approve_label() -> String {
    "Approve".into()
}

fn default_reject_label() -> String {
    "Reject".into()
}

fn constant_time_eq(a: &[u8], b: &[u8]) -> bool {
    if a.len() != b.len() {
        return false;
    }
    let mut diff = 0u8;
    for (&x, &y) in a.iter().zip(b.iter()) {
        diff |= x ^ y;
    }
    diff == 0
}

fn format_webhook_message(payload: &WebhookPayload) -> Option<String> {
    if let Some(ref card) = payload.action_card {
        let req_id = if card.request_id.trim().is_empty() {
            Uuid::new_v4().to_string()
        } else {
            card.request_id
                .trim()
                .chars()
                .filter(|c| !c.is_control())
                .take(64)
                .collect()
        };
        let clean_title: String = card
            .title
            .trim()
            .chars()
            .filter(|c| !c.is_control())
            .take(120)
            .collect();
        let clean_summary: String = card
            .summary
            .trim()
            .chars()
            .filter(|c| *c == '\n' || !c.is_control())
            .take(800)
            .collect();
        if clean_title.is_empty() {
            return None;
        }
        let wire = json!({
            "request_id": req_id,
            "title": clean_title,
            "summary": clean_summary,
            "approve_label": card.approve_label.trim().chars().take(32).collect::<String>(),
            "reject_label": card.reject_label.trim().chars().take(32).collect::<String>(),
        });
        return Some(format!("[RELAYCHAT_ACTION_CARD:{wire}]"));
    }

    if let Some(ref alerts) = payload.alerts
        && !alerts.is_empty()
    {
        let mut lines = Vec::new();
        for a in alerts.iter().take(8) {
            let status = a
                .get("status")
                .and_then(|v| v.as_str())
                .unwrap_or("firing")
                .to_ascii_uppercase();
            let name = a
                .get("labels")
                .and_then(|l| l.get("alertname"))
                .and_then(|v| v.as_str())
                .unwrap_or("Alert");
            let summary = a
                .get("annotations")
                .and_then(|n| n.get("summary").or_else(|| n.get("description")))
                .and_then(|v| v.as_str())
                .unwrap_or("");
            if summary.is_empty() {
                lines.push(format!("**[{status}] {name}**"));
            } else {
                lines.push(format!("**[{status}] {name}** — {summary}"));
            }
        }
        return Some(lines.join("\n"));
    }

    let title = payload.title.as_deref().unwrap_or("").trim();
    let msg = payload.message.as_deref().unwrap_or("").trim();
    if title.is_empty() && msg.is_empty() {
        return None;
    }
    if title.is_empty() {
        Some(msg.to_owned())
    } else if msg.is_empty() {
        Some(format!("**{title}**"))
    } else {
        Some(format!("**{title}**\n{msg}"))
    }
}

async fn write_http_json(stream: &mut TcpStream, status: u16, reason: &str, body: &Value) {
    let payload = body.to_string();
    let resp = format!(
        "HTTP/1.1 {status} {reason}\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\nX-Content-Type-Options: nosniff\r\n\r\n{}",
        payload.len(),
        payload
    );
    let _ = stream.write_all(resp.as_bytes()).await;
}

async fn handle_conn(
    mut stream: TcpStream,
    engine: Arc<RelayChatEngine>,
    account_id: String,
    bot_pubkey: String,
    auth_token: String,
    default_recipient: Option<String>,
) {
    let mut buf = Vec::with_capacity(4096);
    let mut tmp = [0u8; 4096];
    let read_res = tokio::time::timeout(Duration::from_secs(5), async {
        let mut header_end: Option<usize> = None;
        let mut content_len: usize = 0;
        loop {
            let n = stream.read(&mut tmp).await?;
            if n == 0 {
                break;
            }
            if buf.len() + n > MAX_HTTP_REQUEST_BYTES {
                return Err(std::io::Error::new(
                    std::io::ErrorKind::InvalidData,
                    "request too large",
                ));
            }
            buf.extend_from_slice(&tmp[..n]);
            if header_end.is_none()
                && let Some(pos) = buf.windows(4).position(|w| w == b"\r\n\r\n")
            {
                header_end = Some(pos + 4);
                let hdr_str = std::str::from_utf8(&buf[..pos]).unwrap_or("");
                for line in hdr_str.lines().skip(1) {
                    if let Some((k, v)) = line.split_once(':')
                        && k.trim().eq_ignore_ascii_case("content-length")
                    {
                        let parsed = v.trim().parse::<usize>().map_err(|_| {
                            std::io::Error::new(
                                std::io::ErrorKind::InvalidData,
                                "invalid content-length",
                            )
                        })?;
                        if parsed > MAX_HTTP_REQUEST_BYTES {
                            return Err(std::io::Error::new(
                                std::io::ErrorKind::InvalidData,
                                "content-length too large",
                            ));
                        }
                        content_len = parsed;
                    }
                }
            }
            if let Some(hend) = header_end
                && buf.len() >= hend.saturating_add(content_len)
            {
                break;
            }
        }
        Ok::<(), std::io::Error>(())
    })
    .await;

    if !matches!(read_res, Ok(Ok(()))) {
        write_http_json(
            &mut stream,
            400,
            "Bad Request",
            &json!({"error": "invalid_or_oversized_request"}),
        )
        .await;
        return;
    }

    let Some(hdr_pos) = buf.windows(4).position(|w| w == b"\r\n\r\n") else {
        write_http_json(&mut stream, 400, "Bad Request", &json!({"error": "malformed_http"})).await;
        return;
    };
    let Ok(hdr_text) = std::str::from_utf8(&buf[..hdr_pos]) else {
        write_http_json(&mut stream, 400, "Bad Request", &json!({"error": "invalid_utf8"})).await;
        return;
    };
    let mut lines = hdr_text.lines();
    let req_line = lines.next().unwrap_or("");
    let mut parts = req_line.split_whitespace();
    let method = parts.next().unwrap_or("");
    let path = parts.next().unwrap_or("");

    if method == "GET" && (path == "/health" || path == "/v1/healthz") {
        write_http_json(
            &mut stream,
            200,
            "OK",
            &json!({"status": "ok", "bot_pubkey": bot_pubkey}),
        )
        .await;
        return;
    }

    let mut provided_bearer = "";
    for line in lines {
        if let Some((k, v)) = line.split_once(':')
            && k.trim().eq_ignore_ascii_case("authorization")
            && let Some(tok) = v.trim().strip_prefix("Bearer ")
        {
            provided_bearer = tok.trim();
        }
    }
    if !constant_time_eq(provided_bearer.as_bytes(), auth_token.as_bytes()) {
        write_http_json(&mut stream, 401, "Unauthorized", &json!({"error": "unauthorized"})).await;
        return;
    }

    if method != "POST" || (path != "/webhook" && path != "/v1/webhook") {
        write_http_json(&mut stream, 404, "Not Found", &json!({"error": "not_found"})).await;
        return;
    }

    let body = &buf[hdr_pos + 4..];
    let payload: WebhookPayload = match serde_json::from_slice(body) {
        Ok(p) => p,
        Err(_) => {
            write_http_json(&mut stream, 400, "Bad Request", &json!({"error": "invalid_json"})).await;
            return;
        }
    };

    let Some(recipient_raw) = payload
        .recipient
        .as_deref()
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .or(default_recipient.as_deref())
    else {
        write_http_json(
            &mut stream,
            400,
            "Bad Request",
            &json!({"error": "recipient_required"}),
        )
        .await;
        return;
    };
    let peer_pk = match parse_peer(recipient_raw) {
        Ok(pk) => pk.to_hex(),
        Err(_) => {
            write_http_json(
                &mut stream,
                400,
                "Bad Request",
                &json!({"error": "invalid_recipient"}),
            )
            .await;
            return;
        }
    };
    let Some(text) = format_webhook_message(&payload) else {
        write_http_json(
            &mut stream,
            400,
            "Bad Request",
            &json!({"error": "empty_message"}),
        )
        .await;
        return;
    };

    let conv = match engine
        .create_conversation(
            &account_id,
            "nostr",
            "nip17",
            "direct",
            "Webhook Recipient",
            &[peer_pk],
        )
        .await
    {
        Ok(c) => c,
        Err(_) => {
            write_http_json(
                &mut stream,
                500,
                "Internal Server Error",
                &json!({"error": "conversation_init_failed"}),
            )
            .await;
            return;
        }
    };
    let cid = format!("bot-{}", Uuid::new_v4());
    match engine
        .send_text_in_conversation(&account_id, &conv.conversation_id, &cid, &text, None, None)
        .await
    {
        Ok(op) => {
            write_http_json(
                &mut stream,
                200,
                "OK",
                &json!({"delivered": true, "operation": op}),
            )
            .await;
        }
        Err(_) => {
            write_http_json(
                &mut stream,
                502,
                "Bad Gateway",
                &json!({"error": "relay_delivery_failed"}),
            )
            .await;
        }
    }
}

#[tokio::main]
async fn main() {
    let listen = std::env::var("RELAYCHAT_BOT_LISTEN").unwrap_or_else(|_| "127.0.0.1:8790".into());
    let auth_token = std::env::var("RELAYCHAT_BOT_TOKEN").unwrap_or_default();
    if auth_token.len() < 16 {
        eprintln!("ERROR: RELAYCHAT_BOT_TOKEN must be set (>= 16 characters)");
        std::process::exit(2);
    }
    let relays: Vec<String> = std::env::var("RELAYCHAT_BOT_RELAYS")
        .unwrap_or_default()
        .split(',')
        .map(|s| s.trim().to_owned())
        .filter(|s| !s.is_empty())
        .collect();
    let default_recipient = std::env::var("RELAYCHAT_BOT_RECIPIENT")
        .ok()
        .map(|s| s.trim().to_owned())
        .filter(|s| !s.is_empty());
    let data_dir = PathBuf::from(
        std::env::var("RELAYCHAT_BOT_DATA_DIR").unwrap_or_else(|_| "./relaychat_bot_vault".into()),
    );
    let display_name =
        std::env::var("RELAYCHAT_BOT_NAME").unwrap_or_else(|_| "RelayChat Bot".into());

    let engine = RelayChatEngine::open(Some(&data_dir)).expect("open bot vault");
    let endpoints = EndpointConfig {
        relays: relays.clone(),
        dm_relays: relays,
        blossom_url: String::new(),
        service_url: String::new(),
        call_url: String::new(),
    };

    let existing = engine.store.list_accounts().unwrap_or_default();
    let acct = if let Some(first) = existing.into_iter().find(|a| a.kind == "nostr") {
        let _ = engine
            .configure_endpoints(&first.account_id, endpoints)
            .await;
        first
    } else if let Ok(secret) = std::env::var("RELAYCHAT_BOT_SECRET")
        && !secret.trim().is_empty()
    {
        engine
            .store
            .import_nostr_account(&secret, None, Some(&display_name), endpoints)
            .expect("import bot key")
    } else {
        engine
            .store
            .create_nostr_account(Some(&display_name), endpoints)
            .expect("create bot account")
    };
    let _ = engine.activate_account(&acct.account_id).await;
    let bot_pubkey = acct.nostr_public_key.clone().unwrap_or_default();
    let account_id = acct.account_id.clone();

    let listener = TcpListener::bind(&listen)
        .await
        .expect("bind relaychat-bot HTTP listener");
    eprintln!(
        "relaychat-bot listening on http://{listen} (bot pubkey: {bot_pubkey})"
    );
    loop {
        if let Ok((stream, _)) = listener.accept().await {
            let eng = engine.clone();
            let aid = account_id.clone();
            let bpk = bot_pubkey.clone();
            let tok = auth_token.clone();
            let rec = default_recipient.clone();
            tokio::spawn(handle_conn(stream, eng, aid, bpk, tok, rec));
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn formats_alertmanager_and_action_card_webhooks() {
        let am = WebhookPayload {
            recipient: None,
            title: None,
            message: None,
            alerts: Some(vec![json!({
                "status": "firing",
                "labels": {"alertname": "DiskFull"},
                "annotations": {"summary": "/data at 96%"}
            })]),
            action_card: None,
        };
        let rendered = format_webhook_message(&am).expect("formatted");
        assert!(rendered.contains("[FIRING] DiskFull"));
        assert!(rendered.contains("/data at 96%"));

        let card = WebhookPayload {
            recipient: None,
            title: None,
            message: None,
            alerts: None,
            action_card: Some(ActionCardRequest {
                request_id: "req-42".into(),
                title: "Deploy prod v0.5?".into(),
                summary: "AI agent requests permission to push tag v0.5.0".into(),
                approve_label: "Approve".into(),
                reject_label: "Deny".into(),
            }),
        };
        let wire = format_webhook_message(&card).expect("card wire");
        assert!(wire.starts_with("[RELAYCHAT_ACTION_CARD:"));
        assert!(wire.contains("\"request_id\":\"req-42\""));
    }
}
