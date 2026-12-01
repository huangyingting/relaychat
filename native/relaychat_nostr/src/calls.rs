use std::collections::HashMap;
use std::sync::Mutex;

use base64::Engine;
use base64::engine::general_purpose::{STANDARD as BASE64_STD, URL_SAFE_NO_PAD as BASE64_URL};
use serde::{Deserialize, Serialize};
use uuid::Uuid;

use crate::crypto::{
    decrypt_field, derive_subkey, encrypt_field, random_bytes, sha256_hex, sign_device_proof_jws,
};
use crate::nostr_ext::AccountNostrSigner;
use crate::session::EngineError;
use crate::store::{ClientStore, now_ms};
use nostr_sdk::prelude::{EventBuilder, Kind, Tag, Timestamp};

fn http_client_for(base: &str) -> Result<reqwest::Client, EngineError> {
    let mut b = reqwest::Client::builder();
    if base.contains("127.0.0.1") || base.contains("localhost") || base.contains("[::1]") {
        b = b.no_proxy();
    }
    b.build().map_err(|_| EngineError::RelayRejected)
}

pub(crate) async fn build_nip98_authorization_for_signer(
    signer: &AccountNostrSigner,
    url: &str,
    method: &str,
    body: &[u8],
) -> Result<String, EngineError> {
    let tags = vec![
        Tag::parse(["u", url]).map_err(|_| EngineError::InvalidRequest)?,
        Tag::parse(["method", &method.to_ascii_uppercase()])
            .map_err(|_| EngineError::InvalidRequest)?,
        Tag::parse(["payload", &sha256_hex(body)]).map_err(|_| EngineError::InvalidRequest)?,
    ];
    let builder = EventBuilder::new(Kind::Custom(27235), "")
        .tags(tags)
        .custom_created_at(Timestamp::from((now_ms() / 1000).max(1)));
    let ev = signer.sign_builder(builder).await?;
    Ok(format!("Nostr {}", BASE64_STD.encode(ev.as_json())))
}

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

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct CallSignalPayload {
    pub relaychat_call_signal: u8,
    pub action: String,
    pub call_id: String,
    pub conversation_id: String,
    pub video: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub sfu_url: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub invitation_capability: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub media_secret_b64: Option<String>,
    pub revision: u64,
    pub key_epoch: u64,
    pub sender_pubkey: String,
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
            let signer = store
                .account_nostr_signer(account_id)?
                .ok_or(EngineError::InvalidRequest)?;
            let base = endpoints.call_url.trim().trim_end_matches('/');
            let my_pk = signer.public_key().to_hex();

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
            let create_auth =
                build_nip98_authorization_for_signer(&signer, &create_url, "POST", &create_body)
                    .await?;
            let http = http_client_for(base)?;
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
            let join_auth =
                build_nip98_authorization_for_signer(&signer, &join_url, "POST", &join_body)
                    .await?;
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
        let endpoints = store.get_endpoints(account_id)?;
        let participant_id = Uuid::new_v4().to_string();
        let mut sfu_url = None;
        let mut join_token = None;
        let mut revision = 1u64;
        let mut key_epoch = 1u64;
        let stored_cap = self.calls.lock().ok().and_then(|g| {
            g.get(call_id)
                .and_then(|s| s.view.invitation_capability.clone())
        });
        let resolved_capability = invitation_capability
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(str::to_owned)
            .or(stored_cap);

        if !endpoints.call_url.trim().is_empty() {
            let signer = store
                .account_nostr_signer(account_id)?
                .ok_or(EngineError::InvalidRequest)?;
            let capability = resolved_capability
                .as_deref()
                .ok_or(EngineError::InvalidRequest)?;
            let base = endpoints.call_url.trim().trim_end_matches('/');
            let http = http_client_for(base)?;

            // Fetch current call state/revision first.
            let get_url = format!("{base}/v1/calls/{call_id}");
            let get_auth =
                build_nip98_authorization_for_signer(&signer, &get_url, "GET", b"").await?;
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
            let auth =
                build_nip98_authorization_for_signer(&signer, &join_url, "POST", &req_body).await?;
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
            invitation_capability: resolved_capability,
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

        let endpoints = store.get_endpoints(account_id)?;
        if !endpoints.call_url.trim().is_empty()
            && let Ok(Some(signer)) = store.account_nostr_signer(account_id)
        {
            let base = endpoints.call_url.trim().trim_end_matches('/');
            let http = http_client_for(base)?;
            if end_for_all {
                let url = format!("{base}/v1/calls/{call_id}");
                let auth =
                    build_nip98_authorization_for_signer(&signer, &url, "DELETE", b"").await?;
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
                let auth = build_nip98_authorization_for_signer(&signer, &url, "POST", b"").await?;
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

    pub fn get_call(&self, call_id: &str) -> Result<CallSessionViewDto, EngineError> {
        let guard = self.calls.lock().map_err(|_| EngineError::SessionClosed)?;
        guard
            .get(call_id)
            .map(|s| s.view.clone())
            .ok_or(EngineError::InvalidRequest)
    }

    pub fn active_call_ids_for_conversation(&self, conversation_id: &str) -> Vec<String> {
        let Ok(guard) = self.calls.lock() else {
            return Vec::new();
        };
        guard
            .values()
            .filter(|s| {
                s.view.conversation_id == conversation_id
                    && !matches!(s.view.state.as_str(), "ended" | "rejected" | "busy")
            })
            .map(|s| s.view.call_id.clone())
            .collect()
    }

    /// Builds an E2EE call signaling payload (`invite` / `ringing` / `accept` / `reject` / `busy` / `hangup` / `rekey`)
    /// to be delivered inside NIP-17 Gift Wrap, OpenMLS `kind 445`, or Mesh Noise ciphertext.
    pub fn build_call_signal(
        &self,
        call_id: &str,
        action: &str,
        sender_pubkey: &str,
    ) -> Result<CallSignalPayload, EngineError> {
        let guard = self.calls.lock().map_err(|_| EngineError::SessionClosed)?;
        let st = guard.get(call_id).ok_or(EngineError::InvalidRequest)?;
        let include_secret = matches!(action, "invite" | "rekey");
        Ok(CallSignalPayload {
            relaychat_call_signal: 1,
            action: action.to_owned(),
            call_id: st.view.call_id.clone(),
            conversation_id: st.view.conversation_id.clone(),
            video: st.view.camera_enabled,
            sfu_url: st.view.sfu_url.clone(),
            invitation_capability: if include_secret {
                st.view.invitation_capability.clone()
            } else {
                None
            },
            media_secret_b64: include_secret.then(|| BASE64_STD.encode(st.media_secret)),
            revision: st.view.revision,
            key_epoch: st.view.key_epoch,
            sender_pubkey: sender_pubkey.to_owned(),
        })
    }

    /// Processes an authenticated inbound E2EE call signal (`invite`, `ringing`, `accept`, `reject`, `busy`, `hangup`, `rekey`).
    pub fn ingest_call_signal(
        &self,
        signal: &CallSignalPayload,
        override_conversation_id: Option<&str>,
    ) -> Result<CallSessionViewDto, EngineError> {
        if signal.relaychat_call_signal != 1 {
            return Err(EngineError::InvalidRequest);
        }
        let mut guard = self.calls.lock().map_err(|_| EngineError::SessionClosed)?;
        let conv_id = override_conversation_id
            .unwrap_or(&signal.conversation_id)
            .to_owned();

        match signal.action.as_str() {
            "invite" => {
                // If another call is already connected or dialing, keep existing call untouched and report busy view
                let already_busy = guard.values().any(|c| {
                    c.view.call_id != signal.call_id
                        && matches!(c.view.state.as_str(), "connected" | "dialing")
                });
                let mut media_secret = random_bytes::<32>();
                if let Some(ref sec_b64) = signal.media_secret_b64
                    && let Ok(decoded) = BASE64_STD.decode(sec_b64.trim())
                    && decoded.len() == 32
                {
                    media_secret.copy_from_slice(&decoded);
                }
                let initial_state = if already_busy { "busy" } else { "ringing" };
                let view = CallSessionViewDto {
                    call_id: signal.call_id.clone(),
                    conversation_id: conv_id,
                    state: initial_state.into(),
                    media_e2ee: true,
                    muted: false,
                    camera_enabled: signal.video,
                    revision: signal.revision.max(1),
                    key_epoch: signal.key_epoch.max(1),
                    key_fingerprint: sha256_hex(&media_secret),
                    participant_id: None,
                    invitation_capability: signal.invitation_capability.clone(),
                    sfu_url: signal.sfu_url.clone(),
                    join_token: None,
                };
                if !already_busy {
                    guard.insert(
                        signal.call_id.clone(),
                        ActiveCallState {
                            view: view.clone(),
                            media_secret,
                        },
                    );
                }
                Ok(view)
            }
            "ringing" => {
                let st = guard
                    .get_mut(&signal.call_id)
                    .ok_or(EngineError::InvalidRequest)?;
                if st.view.conversation_id != conv_id {
                    return Err(EngineError::InvalidRequest);
                }
                if st.view.state == "dialing" {
                    st.view.state = "ringing".into();
                }
                Ok(st.view.clone())
            }
            "accept" => {
                let st = guard
                    .get_mut(&signal.call_id)
                    .ok_or(EngineError::InvalidRequest)?;
                if st.view.conversation_id != conv_id {
                    return Err(EngineError::InvalidRequest);
                }
                st.view.state = "connected".into();
                st.view.revision = st.view.revision.max(signal.revision);
                Ok(st.view.clone())
            }
            "reject" | "busy" | "hangup" => {
                if let Some(existing) = guard.get(&signal.call_id)
                    && existing.view.conversation_id != conv_id
                {
                    return Err(EngineError::InvalidRequest);
                }
                if let Some(mut st) = guard.remove(&signal.call_id) {
                    st.view.state = match signal.action.as_str() {
                        "reject" => "rejected".into(),
                        "busy" => "busy".into(),
                        _ => "ended".into(),
                    };
                    Ok(st.view)
                } else {
                    Ok(CallSessionViewDto {
                        call_id: signal.call_id.clone(),
                        conversation_id: conv_id,
                        state: "ended".into(),
                        media_e2ee: true,
                        muted: false,
                        camera_enabled: false,
                        revision: signal.revision,
                        key_epoch: signal.key_epoch,
                        key_fingerprint: String::new(),
                        participant_id: None,
                        invitation_capability: None,
                        sfu_url: None,
                        join_token: None,
                    })
                }
            }
            "rekey" => {
                let st = guard
                    .get_mut(&signal.call_id)
                    .ok_or(EngineError::InvalidRequest)?;
                if st.view.conversation_id != conv_id {
                    return Err(EngineError::InvalidRequest);
                }
                if signal.key_epoch <= st.view.key_epoch {
                    return Err(EngineError::IdempotencyConflict);
                }
                let sec_b64 = signal
                    .media_secret_b64
                    .as_deref()
                    .ok_or(EngineError::InvalidRequest)?;
                let decoded = BASE64_STD
                    .decode(sec_b64.trim())
                    .map_err(|_| EngineError::InvalidRequest)?;
                if decoded.len() != 32 {
                    return Err(EngineError::InvalidRequest);
                }
                st.media_secret.copy_from_slice(&decoded);
                st.view.key_epoch = signal.key_epoch;
                st.view.revision = signal.revision.max(st.view.revision);
                st.view.key_fingerprint = sha256_hex(&st.media_secret);
                if let Some(ref cap) = signal.invitation_capability {
                    st.view.invitation_capability = Some(cap.clone());
                }
                Ok(st.view.clone())
            }
            _ => Err(EngineError::InvalidRequest),
        }
    }

    pub fn reject_or_busy_call(
        &self,
        call_id: &str,
        busy: bool,
    ) -> Result<CallSessionViewDto, EngineError> {
        let mut guard = self.calls.lock().map_err(|_| EngineError::SessionClosed)?;
        let mut st = guard.remove(call_id).ok_or(EngineError::InvalidRequest)?;
        st.view.state = if busy {
            "busy".into()
        } else {
            "rejected".into()
        };
        Ok(st.view)
    }

    /// Updates call membership via `PATCH /v1/calls/{call_id}` (optimistic revision CAS)
    /// and automatically ratchets the client-held E2EE media key epoch.
    pub async fn update_call_membership(
        &self,
        store: &ClientStore,
        account_id: &str,
        call_id: &str,
        add_participants: &[String],
        remove_participants: &[String],
    ) -> Result<CallSessionViewDto, EngineError> {
        let (current_rev, current_epoch) = {
            let guard = self.calls.lock().map_err(|_| EngineError::SessionClosed)?;
            let st = guard.get(call_id).ok_or(EngineError::InvalidRequest)?;
            (st.view.revision, st.view.key_epoch)
        };
        let endpoints = store.get_endpoints(account_id)?;
        let mut new_rev = current_rev + 1;
        let next_epoch = current_epoch.max(1) + 1;
        let fresh_cap = BASE64_URL.encode(random_bytes::<32>());
        let fresh_cap_digest = sha256_hex(fresh_cap.as_bytes());
        let mut new_cap: Option<String> = Some(fresh_cap);

        if !endpoints.call_url.trim().is_empty()
            && let Ok(Some(signer)) = store.account_nostr_signer(account_id)
        {
            let base = endpoints.call_url.trim().trim_end_matches('/');
            let mut http_builder = reqwest::Client::builder();
            if base.contains("127.0.0.1") || base.contains("localhost") {
                http_builder = http_builder.no_proxy();
            }
            let http = http_builder
                .build()
                .map_err(|_| EngineError::RelayRejected)?;

            // Fetch current call state (`invitees`, `revision`) first.
            let get_url = format!("{base}/v1/calls/{call_id}");
            let get_auth =
                build_nip98_authorization_for_signer(&signer, &get_url, "GET", b"").await?;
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
            let server_rev = call_json
                .get("revision")
                .and_then(|v| v.as_u64())
                .unwrap_or(current_rev);

            let mut invitees: Vec<String> = call_json
                .get("invitees")
                .and_then(|v| v.as_array())
                .map(|arr| {
                    arr.iter()
                        .filter_map(|x| x.as_str().map(str::to_owned))
                        .collect()
                })
                .unwrap_or_default();
            for p in add_participants {
                let norm = p.trim().to_ascii_lowercase();
                if norm.len() == 64
                    && norm.chars().all(|c| c.is_ascii_hexdigit())
                    && !invitees.contains(&norm)
                {
                    invitees.push(norm);
                }
            }
            for rem in remove_participants {
                let norm = rem.trim().to_ascii_lowercase();
                invitees.retain(|x| x != &norm);
            }
            if invitees.is_empty() {
                invitees.push(signer.public_key().to_hex());
            }
            invitees.sort();
            invitees.dedup();
            invitees.truncate(31);

            let patch_url = format!("{base}/v1/calls/{call_id}");
            let body = serde_json::to_vec(&serde_json::json!({
                "invitees": invitees,
                "join_capability_digest": fresh_cap_digest,
                "key_epoch": next_epoch,
            }))
            .map_err(|_| EngineError::CryptoFailure)?;
            let auth =
                build_nip98_authorization_for_signer(&signer, &patch_url, "PATCH", &body).await?;
            let resp = http
                .patch(&patch_url)
                .header("Authorization", auth)
                .header("If-Match", format!("\"{server_rev}\""))
                .header("Content-Type", "application/json")
                .body(body)
                .send()
                .await
                .map_err(|_| EngineError::RelayRejected)?;
            if resp.status().as_u16() == 412 {
                return Err(EngineError::IdempotencyConflict);
            }
            if !resp.status().is_success() {
                return Err(EngineError::RelayRejected);
            }
            let json: serde_json::Value =
                resp.json().await.map_err(|_| EngineError::RelayRejected)?;
            new_rev = json
                .get("revision")
                .and_then(|v| v.as_u64())
                .unwrap_or(server_rev + 1);
            if let Some(cap) = json.get("invitation_capability").and_then(|v| v.as_str()) {
                new_cap = Some(cap.to_owned());
            }
        }

        let mut guard = self.calls.lock().map_err(|_| EngineError::SessionClosed)?;
        let st = guard.get_mut(call_id).ok_or(EngineError::InvalidRequest)?;
        let next = derive_subkey(&st.media_secret, b"relaychat-media-ratchet-v1")?;
        st.media_secret.copy_from_slice(next.as_ref());
        st.view.revision = new_rev;
        st.view.key_epoch = next_epoch;
        st.view.key_fingerprint = sha256_hex(&st.media_secret);
        if let Some(cap) = new_cap {
            st.view.invitation_capability = Some(cap);
        }
        Ok(st.view.clone())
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
    let signer = store
        .account_nostr_signer(account_id)?
        .ok_or(EngineError::InvalidRequest)?;
    let base = endpoints.service_url.trim().trim_end_matches('/');
    if base.is_empty() {
        return Err(EngineError::InvalidRelay);
    }
    let nostr_pk_hex = signer.public_key().to_hex();
    let device_pub_b64 = store.device_public_b64(account_id)?;
    let device_sk = secrets.device_ed25519_secret()?;
    let http = http_client_for(base)?;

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
    let s_auth =
        build_nip98_authorization_for_signer(&signer, &sessions_url, "POST", &s_body).await?;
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

/// Fetches bootstrap relays and service capabilities from `/v1/relays/bootstrap`
/// (with backward-compatible fallback to `/v1/bootstrap/relays`).
pub async fn fetch_bootstrap_relays(service_url: &str) -> Result<serde_json::Value, EngineError> {
    let base = service_url.trim().trim_end_matches('/');
    if base.is_empty() {
        return Err(EngineError::InvalidRelay);
    }
    let mut http_builder = reqwest::Client::builder();
    if base.contains("127.0.0.1") || base.contains("localhost") || base.contains("[::1]") {
        http_builder = http_builder.no_proxy();
    }
    let http = http_builder
        .build()
        .map_err(|_| EngineError::RelayRejected)?;
    let primary = http
        .get(format!("{base}/v1/relays/bootstrap"))
        .send()
        .await
        .map_err(|_| EngineError::RelayRejected)?;
    if primary.status().is_success() {
        return primary.json().await.map_err(|_| EngineError::RelayRejected);
    }
    let fallback = http
        .get(format!("{base}/v1/bootstrap/relays"))
        .send()
        .await
        .map_err(|_| EngineError::RelayRejected)?;
    if !fallback.status().is_success() {
        return Err(EngineError::RelayRejected);
    }
    fallback
        .json()
        .await
        .map_err(|_| EngineError::RelayRejected)
}
