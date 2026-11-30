use std::collections::HashMap;
use std::sync::Mutex;

use base64::Engine;
use base64::engine::general_purpose::{STANDARD as BASE64_STD, URL_SAFE_NO_PAD as BASE64_URL};
use serde::{Deserialize, Serialize};
use uuid::Uuid;

use crate::crypto::{
    build_nip98_authorization, decrypt_field, derive_subkey, encrypt_field, random_bytes,
    sha256_hex, sign_device_proof_jws,
};
use crate::session::EngineError;
use crate::store::{ClientStore, now_ms};

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct CallSessionViewDto {
    pub call_id: String,
    pub conversation_id: String,
    pub state: String,
    pub media_e2ee: bool,
    pub muted: bool,
    pub camera_enabled: bool,
    pub revision: u64,
    pub key_epoch: u64,
    pub key_fingerprint: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub participant_id: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub invitation_capability: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub sfu_url: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub join_token: Option<String>,
}

struct ActiveCallState {
    view: CallSessionViewDto,
    media_secret: [u8; 32],
}

pub struct CallSubsystem {
    calls: Mutex<HashMap<String, ActiveCallState>>,
}

impl Default for CallSubsystem {
    fn default() -> Self {
        Self::new()
    }
}

impl CallSubsystem {
    pub fn new() -> Self {
        Self {
            calls: Mutex::new(HashMap::new()),
        }
    }

    pub async fn start_call(
        &self,
        store: &ClientStore,
        account_id: &str,
        conversation_id: &str,
        video: bool,
    ) -> Result<CallSessionViewDto, EngineError> {
        let conv = store.get_conversation(account_id, conversation_id)?;
        let secrets = store.load_account_secrets(account_id)?;
        let endpoints = store.get_endpoints(account_id)?;
        let participants = store.list_participants(account_id, conversation_id)?;
        let media_secret = random_bytes::<32>();
        let key_fp = sha256_hex(&media_secret);
        let invitation_capability = BASE64_URL.encode(random_bytes::<32>());
        let join_capability_digest = sha256_hex(invitation_capability.as_bytes());
        let client_call_id = Uuid::new_v4().to_string();
        let owner_participant_id = Uuid::new_v4().to_string();

        let mut call_id = Uuid::new_v4().to_string();
        let mut revision = 1u64;
        let mut sfu_url = None;
        let mut join_token = None;

        if !endpoints.call_url.trim().is_empty() {
            let keys = secrets.nostr_keys()?.ok_or(EngineError::InvalidRequest)?;
            let base = endpoints.call_url.trim().trim_end_matches('/');
            let my_pk = keys.public_key().to_hex();

            let mut invitees: Vec<String> = participants
                .into_iter()
                .map(|p| p.external_id)
                .filter(|pk| pk.len() == 64 && pk != &my_pk)
                .collect();
            if conv.external_id.len() == 64
                && conv.external_id != my_pk
                && !invitees.iter().any(|p| p == &conv.external_id)
            {
                invitees.push(conv.external_id.clone());
            }
            if invitees.is_empty() {
                invitees.push(my_pk);
            }
            invitees.sort();
            invitees.dedup();
            invitees.truncate(31);

            let create_url = format!("{base}/v1/calls");
            let create_body = serde_json::to_vec(&serde_json::json!({
                "client_call_id": client_call_id,
                "invitees": invitees,
                "join_capability_digest": join_capability_digest,
                "video": video,
                "media_e2ee_required": true,
                "expires_in": 3600,
            }))
            .map_err(|_| EngineError::CryptoFailure)?;
            let create_auth = build_nip98_authorization(&keys, &create_url, "POST", &create_body)?;
            let http = reqwest::Client::new();
            let create_resp = http
                .post(&create_url)
                .header("Authorization", create_auth)
                .header("Idempotency-Key", Uuid::new_v4().to_string())
                .header("Content-Type", "application/json")
                .body(create_body)
                .send()
                .await
                .map_err(|_| EngineError::RelayRejected)?;
            if !create_resp.status().is_success() {
                return Err(EngineError::RelayRejected);
            }
            let created_json: serde_json::Value = create_resp
                .json()
                .await
                .map_err(|_| EngineError::RelayRejected)?;
            call_id = created_json
                .get("call_id")
                .and_then(|v| v.as_str())
                .ok_or(EngineError::RelayRejected)?
                .to_owned();
            revision = created_json
                .get("revision")
                .and_then(|v| v.as_u64())
                .unwrap_or(1);

            // Owner also acquires scoped SFU JoinGrant immediately.
            let join_url = format!("{base}/v1/calls/{call_id}/join");
            let join_body = serde_json::to_vec(&serde_json::json!({
                "participant_id": owner_participant_id,
                "invitation_capability": invitation_capability,
                "expected_revision": revision,
                "media_e2ee_supported": true,
            }))
            .map_err(|_| EngineError::CryptoFailure)?;
            let join_auth = build_nip98_authorization(&keys, &join_url, "POST", &join_body)?;
            let join_resp = http
                .post(&join_url)
                .header("Authorization", join_auth)
                .header("Idempotency-Key", Uuid::new_v4().to_string())
                .header("Content-Type", "application/json")
                .body(join_body)
                .send()
                .await
                .map_err(|_| EngineError::RelayRejected)?;
            if !join_resp.status().is_success() {
                return Err(EngineError::RelayRejected);
            }
            let grant_json: serde_json::Value = join_resp
                .json()
                .await
                .map_err(|_| EngineError::RelayRejected)?;
            sfu_url = grant_json
                .get("sfu_url")
                .and_then(|v| v.as_str())
                .map(str::to_owned);
            join_token = grant_json
                .get("jwt")
                .and_then(|v| v.as_str())
                .map(str::to_owned);
        }

        let view = CallSessionViewDto {
            call_id: call_id.clone(),
            conversation_id: conversation_id.to_owned(),
            state: "ringing".into(),
            media_e2ee: true,
            muted: false,
            camera_enabled: video,
            revision,
            key_epoch: 1,
            key_fingerprint: key_fp,
            participant_id: Some(owner_participant_id),
            invitation_capability: Some(invitation_capability),
            sfu_url,
            join_token,
        };
        let mut guard = self.calls.lock().map_err(|_| EngineError::SessionClosed)?;
        guard.insert(
            call_id,
            ActiveCallState {
                view: view.clone(),
                media_secret,
            },
        );
        Ok(view)
    }

    pub async fn join_call(
        &self,
        store: &ClientStore,
        account_id: &str,
        call_id: &str,
        conversation_id: &str,
        invitation_capability: Option<&str>,
    ) -> Result<CallSessionViewDto, EngineError> {
        let secrets = store.load_account_secrets(account_id)?;
        let endpoints = store.get_endpoints(account_id)?;
        let participant_id = Uuid::new_v4().to_string();
        let mut sfu_url = None;
        let mut join_token = None;
        let mut revision = 1u64;
        let mut key_epoch = 1u64;

        if !endpoints.call_url.trim().is_empty() {
            let keys = secrets.nostr_keys()?.ok_or(EngineError::InvalidRequest)?;
            let capability = invitation_capability
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .ok_or(EngineError::InvalidRequest)?;
            let base = endpoints.call_url.trim().trim_end_matches('/');
            let http = reqwest::Client::new();

            // Fetch current call state/revision first.
            let get_url = format!("{base}/v1/calls/{call_id}");
            let get_auth = build_nip98_authorization(&keys, &get_url, "GET", b"")?;
            let get_resp = http
                .get(&get_url)
                .header("Authorization", get_auth)
                .send()
                .await
                .map_err(|_| EngineError::RelayRejected)?;
            if !get_resp.status().is_success() {
                return Err(EngineError::RelayRejected);
            }
            let call_json: serde_json::Value = get_resp
                .json()
                .await
                .map_err(|_| EngineError::RelayRejected)?;
            revision = call_json
                .get("revision")
                .and_then(|v| v.as_u64())
                .unwrap_or(1);

            let join_url = format!("{base}/v1/calls/{call_id}/join");
            let req_body = serde_json::to_vec(&serde_json::json!({
                "participant_id": participant_id,
                "invitation_capability": capability,
                "expected_revision": revision,
                "media_e2ee_supported": true,
            }))
            .map_err(|_| EngineError::CryptoFailure)?;
            let auth = build_nip98_authorization(&keys, &join_url, "POST", &req_body)?;
            let resp = http
                .post(&join_url)
                .header("Authorization", auth)
                .header("Idempotency-Key", Uuid::new_v4().to_string())
                .header("Content-Type", "application/json")
                .body(req_body)
                .send()
                .await
                .map_err(|_| EngineError::RelayRejected)?;
            if !resp.status().is_success() {
                return Err(EngineError::RelayRejected);
            }
            let json: serde_json::Value =
                resp.json().await.map_err(|_| EngineError::RelayRejected)?;
            sfu_url = json
                .get("sfu_url")
                .and_then(|v| v.as_str())
                .map(str::to_owned);
            join_token = json.get("jwt").and_then(|v| v.as_str()).map(str::to_owned);
            key_epoch = json.get("key_epoch").and_then(|v| v.as_u64()).unwrap_or(1);
        }

        let mut guard = self.calls.lock().map_err(|_| EngineError::SessionClosed)?;
        if let Some(existing) = guard.get_mut(call_id) {
            existing.view.state = "connected".into();
            existing.view.revision = revision;
            if sfu_url.is_some() {
                existing.view.sfu_url = sfu_url;
            }
            if join_token.is_some() {
                existing.view.join_token = join_token;
            }
            return Ok(existing.view.clone());
        }
        let media_secret = random_bytes::<32>();
        let view = CallSessionViewDto {
            call_id: call_id.to_owned(),
            conversation_id: conversation_id.to_owned(),
            state: "connected".into(),
            media_e2ee: true,
            muted: false,
            camera_enabled: false,
            revision,
            key_epoch,
            key_fingerprint: sha256_hex(&media_secret),
            participant_id: Some(participant_id),
            invitation_capability: invitation_capability.map(str::to_owned),
            sfu_url,
            join_token,
        };
        guard.insert(
            call_id.to_owned(),
            ActiveCallState {
                view: view.clone(),
                media_secret,
            },
        );
        Ok(view)
    }

    pub fn set_mute(&self, call_id: &str, muted: bool) -> Result<CallSessionViewDto, EngineError> {
        let mut guard = self.calls.lock().map_err(|_| EngineError::SessionClosed)?;
        let st = guard.get_mut(call_id).ok_or(EngineError::InvalidRequest)?;
        st.view.muted = muted;
        Ok(st.view.clone())
    }

    pub fn set_camera(
        &self,
        call_id: &str,
        camera_enabled: bool,
    ) -> Result<CallSessionViewDto, EngineError> {
        let mut guard = self.calls.lock().map_err(|_| EngineError::SessionClosed)?;
        let st = guard.get_mut(call_id).ok_or(EngineError::InvalidRequest)?;
        st.view.camera_enabled = camera_enabled;
        Ok(st.view.clone())
    }

    /// Ratchets the client-held E2EE media frame key (required on participant join/leave).
    /// Media keys NEVER leave the client or touch the SFU / Go call-admission service.
    pub fn rotate_media_keys(&self, call_id: &str) -> Result<CallSessionViewDto, EngineError> {
        let mut guard = self.calls.lock().map_err(|_| EngineError::SessionClosed)?;
        let st = guard.get_mut(call_id).ok_or(EngineError::InvalidRequest)?;
        let next = derive_subkey(&st.media_secret, b"relaychat-media-ratchet-v1")?;
        st.media_secret.copy_from_slice(next.as_ref());
        st.view.key_epoch += 1;
        st.view.key_fingerprint = sha256_hex(&st.media_secret);
        Ok(st.view.clone())
    }

    /// Encrypts an encoded audio/video frame with the current E2EE media key so an SFU only
    /// forwards opaque AEAD ciphertext.
    pub fn encrypt_media_frame(&self, call_id: &str, frame: &[u8]) -> Result<String, EngineError> {
        let guard = self.calls.lock().map_err(|_| EngineError::SessionClosed)?;
        let st = guard.get(call_id).ok_or(EngineError::InvalidRequest)?;
        let cipher = encrypt_field(
            &st.media_secret,
            call_id,
            "media_frame",
            &st.view.key_epoch.to_string(),
            frame,
        )?;
        Ok(BASE64_STD.encode(cipher))
    }

    /// Decrypts an E2EE media frame encrypted under the same epoch and call_id.
    pub fn decrypt_media_frame(
        &self,
        call_id: &str,
        cipher_b64: &str,
    ) -> Result<Vec<u8>, EngineError> {
        let guard = self.calls.lock().map_err(|_| EngineError::SessionClosed)?;
        let st = guard.get(call_id).ok_or(EngineError::InvalidRequest)?;
        let cipher = BASE64_STD
            .decode(cipher_b64.trim())
            .map_err(|_| EngineError::InvalidRequest)?;
        decrypt_field(
            &st.media_secret,
            call_id,
            "media_frame",
            &st.view.key_epoch.to_string(),
            &cipher,
        )
    }

    pub async fn end_or_leave_call(
        &self,
        store: &ClientStore,
        account_id: &str,
        call_id: &str,
        end_for_all: bool,
    ) -> Result<CallSessionViewDto, EngineError> {
        let maybe_pid = {
            let guard = self.calls.lock().map_err(|_| EngineError::SessionClosed)?;
            guard
                .get(call_id)
                .and_then(|s| s.view.participant_id.clone())
        };

        let secrets = store.load_account_secrets(account_id)?;
        let endpoints = store.get_endpoints(account_id)?;
        if !endpoints.call_url.trim().is_empty()
            && let Some(keys) = secrets.nostr_keys()?
        {
            let base = endpoints.call_url.trim().trim_end_matches('/');
            let http = reqwest::Client::new();
            if end_for_all {
                let url = format!("{base}/v1/calls/{call_id}");
                let auth = build_nip98_authorization(&keys, &url, "DELETE", b"")?;
                let resp = http
                    .delete(&url)
                    .header("Authorization", auth)
                    .send()
                    .await
                    .map_err(|_| EngineError::RelayRejected)?;
                if !resp.status().is_success() {
                    return Err(EngineError::RelayRejected);
                }
            } else if let Some(pid) = maybe_pid {
                let url = format!("{base}/v1/calls/{call_id}/participants/{pid}/leave");
                let auth = build_nip98_authorization(&keys, &url, "POST", b"")?;
                let resp = http
                    .post(&url)
                    .header("Authorization", auth)
                    .send()
                    .await
                    .map_err(|_| EngineError::RelayRejected)?;
                if !resp.status().is_success() {
                    return Err(EngineError::RelayRejected);
                }
            }
        }
        let mut guard = self.calls.lock().map_err(|_| EngineError::SessionClosed)?;
        let mut st = guard.remove(call_id).ok_or(EngineError::InvalidRequest)?;
        st.view.state = "ended".into();
        Ok(st.view)
    }

    pub fn list_active_calls(&self) -> Vec<CallSessionViewDto> {
        let Ok(guard) = self.calls.lock() else {
            return Vec::new();
        };
        guard.values().map(|s| s.view.clone()).collect()
    }
}

/// Establishes an Auxiliary Service session per `api/relaychat-services.openapi.yaml`
/// (`POST /v1/sessions/challenges` -> EdDSA JWS -> `POST /v1/sessions` with NIP-98 + `Idempotency-Key`).
pub async fn register_device_with_auxiliary(
    store: &ClientStore,
    account_id: &str,
    platform: &str,
) -> Result<serde_json::Value, EngineError> {
    let secrets = store.load_account_secrets(account_id)?;
    let endpoints = store.get_endpoints(account_id)?;
    let keys = secrets.nostr_keys()?.ok_or(EngineError::InvalidRequest)?;
    let base = endpoints.service_url.trim().trim_end_matches('/');
    if base.is_empty() {
        return Err(EngineError::InvalidRelay);
    }
    let nostr_pk_hex = keys.public_key().to_hex();
    let device_pub_b64 = store.device_public_b64(account_id)?;
    let device_sk = secrets.device_ed25519_secret()?;
    let http = reqwest::Client::new();

    // Step 1: Anonymous rate-limited challenge (`POST /v1/sessions/challenges`)
    let challenge_url = format!("{base}/v1/sessions/challenges");
    let c_body = serde_json::to_vec(&serde_json::json!({
        "nostr_public_key": nostr_pk_hex,
        "device_public_key": device_pub_b64,
    }))
    .map_err(|_| EngineError::CryptoFailure)?;
    let c_resp = http
        .post(&challenge_url)
        .header("Content-Type", "application/json")
        .body(c_body)
        .send()
        .await
        .map_err(|_| EngineError::RelayRejected)?;
    if !c_resp.status().is_success() {
        return Err(EngineError::RelayRejected);
    }
    let c_json: serde_json::Value = c_resp
        .json()
        .await
        .map_err(|_| EngineError::RelayRejected)?;
    let challenge_id = c_json
        .get("challenge_id")
        .and_then(|v| v.as_str())
        .ok_or(EngineError::RelayRejected)?;
    let nonce = c_json
        .get("nonce")
        .and_then(|v| v.as_str())
        .ok_or(EngineError::RelayRejected)?;
    let audience = c_json
        .get("audience")
        .and_then(|v| v.as_str())
        .ok_or(EngineError::RelayRejected)?;

    // Step 2: EdDSA JWS proof + NIP-98 session establishment (`POST /v1/sessions`)
    let sessions_url = format!("{base}/v1/sessions");
    let exp_secs = (now_ms() / 1000) + 120;
    let proof_jws = sign_device_proof_jws(
        &device_sk,
        challenge_id,
        nonce,
        audience,
        &nostr_pk_hex,
        exp_secs,
    )?;
    let label = format!("RelayChat ({})", platform.trim());
    let s_body = serde_json::to_vec(&serde_json::json!({
        "challenge_id": challenge_id,
        "nostr_public_key": nostr_pk_hex,
        "device_public_key": device_pub_b64,
        "device_label": label,
        "device_proof_jws": proof_jws,
    }))
    .map_err(|_| EngineError::CryptoFailure)?;
    let s_auth = build_nip98_authorization(&keys, &sessions_url, "POST", &s_body)?;
    let s_resp = http
        .post(&sessions_url)
        .header("Authorization", s_auth)
        .header("Idempotency-Key", Uuid::new_v4().to_string())
        .header("Content-Type", "application/json")
        .body(s_body)
        .send()
        .await
        .map_err(|_| EngineError::RelayRejected)?;
    if !s_resp.status().is_success() {
        return Err(EngineError::RelayRejected);
    }
    let tokens: serde_json::Value = s_resp
        .json()
        .await
        .map_err(|_| EngineError::RelayRejected)?;
    let _ = store.put_setting(account_id, "aux.session", &tokens.to_string());
    Ok(tokens)
}

/// Fetches bootstrap relays and service capabilities from `/v1/bootstrap/relays`.
pub async fn fetch_bootstrap_relays(service_url: &str) -> Result<serde_json::Value, EngineError> {
    let base = service_url.trim().trim_end_matches('/');
    if base.is_empty() {
        return Err(EngineError::InvalidRelay);
    }
    let resp = reqwest::Client::new()
        .get(format!("{base}/v1/bootstrap/relays"))
        .send()
        .await
        .map_err(|_| EngineError::RelayRejected)?;
    if !resp.status().is_success() {
        return Err(EngineError::RelayRejected);
    }
    resp.json().await.map_err(|_| EngineError::RelayRejected)
}
