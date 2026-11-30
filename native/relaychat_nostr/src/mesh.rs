use std::collections::HashMap;
use std::sync::Mutex;

use base64::Engine;
use base64::engine::general_purpose::STANDARD as BASE64_STD;
use ed25519_dalek::{SigningKey, VerifyingKey};
use serde::{Deserialize, Serialize};
use snow::{HandshakeState, TransportState};
use uuid::Uuid;

use crate::crypto::{
    decrypt_field, derive_subkey, encrypt_field, random_bytes, sha256_bytes, sha256_hex,
    sign_ed25519_detached, verify_ed25519_detached,
};
use crate::session::EngineError;
use crate::store::{ClientStore, MessageBodyEnvelope, MessageViewDto, PeerView, now_ms};

pub const RELAYMESH_MAGIC: &[u8; 4] = b"RCM1";
pub const BITCHAT_MAGIC: &[u8; 4] = b"BCM1";
pub const NOISE_PATTERN: &str = "Noise_XX_25519_ChaChaPoly_SHA256";
pub const DEFAULT_GATT_MTU_PAYLOAD: usize = 180;
pub const BITCHAT_MAX_FRAME_BYTES: usize = 255;
pub const DEFAULT_MESH_HOPS: u8 = 3;

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct MeshStatusDto {
    pub enabled: bool,
    pub mode: String,
    pub bluetooth_state: String,
    pub nearby_peer_count: usize,
    pub courier_queue_len: usize,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub local_udp_addr: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct MeshWireEnvelope {
    pub magic: String,
    pub version: u8,
    pub plane: String,
    pub kind: String,
    pub envelope_id: String,
    pub sender_fingerprint: String,
    pub sender_noise_pub_b64: String,
    pub sender_sign_pub_b64: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub sender_name: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub target_fingerprint: Option<String>,
    pub channel: String,
    pub hop_ttl: u8,
    pub created_at_ms: u64,
    pub payload_b64: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub signature_b64: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
struct MeshApplicationCleartext {
    pub client_id: String,
    pub kind: String,
    pub text: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub reply_to: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub expires_at_ms: Option<u64>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct QrIdentityProof {
    pub mesh_fingerprint: String,
    pub noise_pub_b64: String,
    pub sign_pub_b64: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub nostr_public_key: Option<String>,
    pub issued_at_ms: u64,
    pub signature_b64: String,
}

struct ReassemblySlot {
    total_chunks: u8,
    chunks: HashMap<u8, Vec<u8>>,
    started_at_ms: u64,
}

enum PeerNoiseState {
    InitiatorStage1(Box<HandshakeState>),
    Transport(Box<TransportState>),
}

#[derive(Debug, Clone)]
#[allow(clippy::large_enum_variant)]
pub enum MeshIngestOutcome {
    PeerDiscovered(PeerView),
    HandshakeProgress {
        peer_fingerprint: String,
        outbound_frames: Vec<Vec<u8>>,
    },
    MessageReceived {
        message: MessageViewDto,
        relay_frames: Vec<Vec<u8>>,
    },
    AckReceived {
        message_id: String,
        peer_fingerprint: String,
    },
    ForwardedOnly {
        relay_frames: Vec<Vec<u8>>,
    },
    DuplicateOrIgnored,
}

type LocalMeshIdentity = ([u8; 32], String, String, [u8; 32], String, Option<String>);
pub type PublicMeshSendOutput = (MessageViewDto, Vec<u8>, Vec<Vec<u8>>);

pub struct MeshSubsystem {
    state: Mutex<MeshRuntimeState>,
}

struct MeshRuntimeState {
    enabled: bool,
    mode: String,
    bluetooth_state: String,
    reassembly: HashMap<(u16, u16), ReassemblySlot>,
    sessions: HashMap<(String, String), PeerNoiseState>,
    pending_private_cleartext: HashMap<(String, String), Vec<(String, MeshApplicationCleartext)>>,
    outbound_gatt_queue: Vec<Vec<u8>>,
    next_msg_seq: u16,
}

impl Default for MeshSubsystem {
    fn default() -> Self {
        Self::new()
    }
}

impl MeshSubsystem {
    pub fn new() -> Self {
        Self {
            state: Mutex::new(MeshRuntimeState {
                enabled: false,
                mode: "balanced".into(),
                bluetooth_state: "ready".into(),
                reassembly: HashMap::new(),
                sessions: HashMap::new(),
                pending_private_cleartext: HashMap::new(),
                outbound_gatt_queue: Vec::new(),
                next_msg_seq: 1,
            }),
        }
    }

    /// Splits an arbitrary `RelayMesh v1` wire packet into GATT MTU-bounded frames with an
    /// 8-byte reassembly header: `[b"RCM1"(4) || seq_be(2) || idx(1) || total(1) || chunk]`.
    pub fn fragment_gatt_packet(
        packet: &[u8],
        seq: u16,
        mtu_payload: usize,
    ) -> Result<Vec<Vec<u8>>, EngineError> {
        let chunk_cap = mtu_payload.clamp(32, 504).saturating_sub(8).max(24);
        let total = packet.len().div_ceil(chunk_cap);
        if total == 0 || total > usize::from(u8::MAX) {
            return Err(EngineError::PayloadTooLarge);
        }
        let mut frames = Vec::with_capacity(total);
        for (idx, slice) in packet.chunks(chunk_cap).enumerate() {
            let mut frame = Vec::with_capacity(8 + slice.len());
            frame.extend_from_slice(RELAYMESH_MAGIC);
            frame.extend_from_slice(&seq.to_be_bytes());
            frame.push(idx as u8);
            frame.push(total as u8);
            frame.extend_from_slice(slice);
            frames.push(frame);
        }
        Ok(frames)
    }

    /// Reassembles incoming 8-byte-header GATT frames or accepts a complete CBOR/BitChat packet.
    pub fn push_gatt_frame(
        &self,
        source_tag: u16,
        frame: &[u8],
    ) -> Result<Option<Vec<u8>>, EngineError> {
        if frame.len() >= 8 && &frame[0..4] == RELAYMESH_MAGIC {
            let seq = u16::from_be_bytes([frame[4], frame[5]]);
            let idx = frame[6];
            let total = frame[7];
            if total == 0 || idx >= total {
                return Err(EngineError::InvalidRequest);
            }
            if total == 1 {
                return Ok(Some(frame[8..].to_vec()));
            }
            let mut guard = self.state.lock().map_err(|_| EngineError::SessionClosed)?;
            let now = now_ms();
            guard
                .reassembly
                .retain(|_, slot| now.saturating_sub(slot.started_at_ms) < 30_000);
            let slot = guard
                .reassembly
                .entry((source_tag, seq))
                .or_insert_with(|| ReassemblySlot {
                    total_chunks: total,
                    chunks: HashMap::new(),
                    started_at_ms: now,
                });
            if slot.total_chunks != total {
                return Err(EngineError::InvalidRequest);
            }
            slot.chunks.insert(idx, frame[8..].to_vec());
            if slot.chunks.len() == usize::from(total) {
                let completed = guard.reassembly.remove(&(source_tag, seq)).unwrap();
                let mut joined = Vec::new();
                for i in 0..total {
                    if let Some(part) = completed.chunks.get(&i) {
                        joined.extend_from_slice(part);
                    } else {
                        return Err(EngineError::InvalidRequest);
                    }
                }
                return Ok(Some(joined));
            }
            return Ok(None);
        }
        Ok(Some(frame.to_vec()))
    }

    pub fn set_mode(&self, enabled: bool, mode: Option<&str>) -> Result<(), EngineError> {
        let mut guard = self.state.lock().map_err(|_| EngineError::SessionClosed)?;
        guard.enabled = enabled;
        if let Some(m) = mode {
            if !matches!(m, "off" | "foreground" | "balanced" | "emergency") {
                return Err(EngineError::InvalidRequest);
            }
            guard.mode = m.to_owned();
        } else if !enabled {
            guard.mode = "off".into();
        } else if guard.mode == "off" {
            guard.mode = "balanced".into();
        }
        Ok(())
    }

    pub fn status(
        &self,
        store: &ClientStore,
        account_id: &str,
        local_udp_addr: Option<String>,
    ) -> Result<MeshStatusDto, EngineError> {
        let peers = store
            .list_peers(account_id, Some("relaymesh"))
            .unwrap_or_default();
        let bitchat_peers = store
            .list_peers(account_id, Some("bitchat"))
            .unwrap_or_default();
        let guard = self.state.lock().map_err(|_| EngineError::SessionClosed)?;
        Ok(MeshStatusDto {
            enabled: guard.enabled,
            mode: guard.mode.clone(),
            bluetooth_state: guard.bluetooth_state.clone(),
            nearby_peer_count: peers.len() + bitchat_peers.len(),
            courier_queue_len: guard.outbound_gatt_queue.len(),
            local_udp_addr,
        })
    }

    pub fn drain_outbound_gatt_frames(&self) -> Vec<Vec<u8>> {
        let Ok(mut guard) = self.state.lock() else {
            return Vec::new();
        };
        std::mem::take(&mut guard.outbound_gatt_queue)
    }

    fn next_seq(&self) -> u16 {
        let Ok(mut guard) = self.state.lock() else {
            return 1;
        };
        let s = guard.next_msg_seq;
        guard.next_msg_seq = guard.next_msg_seq.wrapping_add(1).max(1);
        s
    }

    fn encode_and_fragment(
        &self,
        env: &MeshWireEnvelope,
    ) -> Result<(Vec<u8>, Vec<Vec<u8>>), EngineError> {
        let mut cbor = Vec::new();
        ciborium::into_writer(env, &mut cbor).map_err(|_| EngineError::CryptoFailure)?;
        let seq = self.next_seq();
        let frames = Self::fragment_gatt_packet(&cbor, seq, DEFAULT_GATT_MTU_PAYLOAD)?;
        if let Ok(mut guard) = self.state.lock() {
            guard.outbound_gatt_queue.extend(frames.clone());
        }
        Ok((cbor, frames))
    }

    fn local_identity_material(
        store: &ClientStore,
        account_id: &str,
    ) -> Result<LocalMeshIdentity, EngineError> {
        let account = store.get_account(account_id)?;
        let secrets = store.load_account_secrets(account_id)?;
        let noise_sk = secrets.noise_static_secret()?;
        let noise_static = x25519_dalek::StaticSecret::from(*noise_sk);
        let noise_pub = x25519_dalek::PublicKey::from(&noise_static);
        let fingerprint = sha256_hex(noise_pub.as_bytes());
        let noise_pub_b64 = BASE64_STD.encode(noise_pub.as_bytes());
        let sign_sk = secrets.mesh_sign_secret()?;
        let signing = SigningKey::from_bytes(&sign_sk);
        let sign_pub_b64 = BASE64_STD.encode(signing.verifying_key().as_bytes());
        Ok((
            *noise_sk,
            fingerprint,
            noise_pub_b64,
            *sign_sk,
            sign_pub_b64,
            account.display_name,
        ))
    }

    /// Generates an announcement beacon (`RCM1` CBOR + GATT fragments) advertising our local
    /// pseudonymous Noise static public key and Ed25519 signing key (never leaking Nostr `npub`).
    pub fn build_announce_beacon(
        &self,
        store: &ClientStore,
        account_id: &str,
    ) -> Result<(Vec<u8>, Vec<Vec<u8>>), EngineError> {
        let (_, fp, noise_pub_b64, sign_sk, sign_pub_b64, name) =
            Self::local_identity_material(store, account_id)?;
        let env_id = Uuid::new_v4().to_string();
        let ts = now_ms();
        let sig_input = format!("announce:{env_id}:{fp}:{noise_pub_b64}:{ts}");
        let sig = sign_ed25519_detached(&sign_sk, sig_input.as_bytes());
        let env = MeshWireEnvelope {
            magic: "RCM1".into(),
            version: 1,
            plane: "relaymesh".into(),
            kind: "announce".into(),
            envelope_id: env_id,
            sender_fingerprint: fp,
            sender_noise_pub_b64: noise_pub_b64,
            sender_sign_pub_b64: sign_pub_b64,
            sender_name: name,
            target_fingerprint: None,
            channel: "discovery".into(),
            hop_ttl: 1,
            created_at_ms: ts,
            payload_b64: String::new(),
            signature_b64: Some(BASE64_STD.encode(sig)),
        };
        self.encode_and_fragment(&env)
    }

    /// Generates a signed QR verification payload (optionally binding our Nostr pubkey when the
    /// user explicitly opts in).
    pub fn generate_qr_proof(
        &self,
        store: &ClientStore,
        account_id: &str,
        include_nostr_binding: bool,
    ) -> Result<String, EngineError> {
        let account = store.get_account(account_id)?;
        let (_, fp, noise_pub_b64, sign_sk, sign_pub_b64, _) =
            Self::local_identity_material(store, account_id)?;
        let nostr_pk = if include_nostr_binding {
            account.nostr_public_key
        } else {
            None
        };
        let ts = now_ms();
        let canonical = format!(
            "qr-v1:{fp}:{noise_pub_b64}:{}:{ts}",
            nostr_pk.as_deref().unwrap_or("")
        );
        let sig = sign_ed25519_detached(&sign_sk, canonical.as_bytes());
        let proof = QrIdentityProof {
            mesh_fingerprint: fp,
            noise_pub_b64,
            sign_pub_b64,
            nostr_public_key: nostr_pk,
            issued_at_ms: ts,
            signature_b64: BASE64_STD.encode(sig),
        };
        serde_json::to_string(&proof).map_err(|_| EngineError::CryptoFailure)
    }

    /// Verifies a scanned `QrIdentityProof`, marks the `relaymesh` peer as `verified`, and if a
    /// Nostr key was included + consented, stores a verified `identity_bindings` record.
    pub fn verify_qr_proof(
        &self,
        store: &ClientStore,
        account_id: &str,
        qr_json: &str,
        consent_nostr_binding: bool,
    ) -> Result<PeerView, EngineError> {
        let proof: QrIdentityProof =
            serde_json::from_str(qr_json.trim()).map_err(|_| EngineError::InvalidRequest)?;
        let noise_pub = BASE64_STD
            .decode(&proof.noise_pub_b64)
            .map_err(|_| EngineError::InvalidRequest)?;
        let sign_pub = BASE64_STD
            .decode(&proof.sign_pub_b64)
            .map_err(|_| EngineError::InvalidRequest)?;
        let sig = BASE64_STD
            .decode(&proof.signature_b64)
            .map_err(|_| EngineError::InvalidRequest)?;
        if noise_pub.len() != 32 || sign_pub.len() != 32 {
            return Err(EngineError::InvalidRequest);
        }
        if sha256_hex(&noise_pub) != proof.mesh_fingerprint {
            return Err(EngineError::CryptoFailure);
        }
        let mut sign_arr = [0u8; 32];
        sign_arr.copy_from_slice(&sign_pub);
        let canonical = format!(
            "qr-v1:{}:{}:{}:{}",
            proof.mesh_fingerprint,
            proof.noise_pub_b64,
            proof.nostr_public_key.as_deref().unwrap_or(""),
            proof.issued_at_ms
        );
        verify_ed25519_detached(&sign_arr, canonical.as_bytes(), &sig)?;

        let peer_ext = format!("mesh:{}:{}", proof.noise_pub_b64, proof.sign_pub_b64);
        let peer = store.upsert_peer(
            account_id,
            "relaymesh",
            &peer_ext,
            Some(&proof.mesh_fingerprint),
            None,
            Some("verified"),
        )?;
        if consent_nostr_binding && let Some(ref npk) = proof.nostr_public_key {
            let _ = store.bind_peer_identity(
                account_id,
                &peer.peer_id,
                "nostr",
                npk,
                "qr_verified",
                Some(qr_json.as_bytes()),
                true,
            );
        }
        Ok(peer)
    }

    /// Sends a public signed `RelayMesh v1` channel message (`crypto_suite = 'public'`, Ed25519
    /// sender-authenticated, multi-hop up to 3 hops).
    #[allow(clippy::too_many_arguments)]
    pub fn send_public_channel_message(
        &self,
        store: &ClientStore,
        account_id: &str,
        channel_name: &str,
        client_id: &str,
        text: &str,
        reply_to: Option<&str>,
        expires_at_ms: Option<u64>,
    ) -> Result<PublicMeshSendOutput, EngineError> {
        let (_, fp, noise_pub_b64, sign_sk, sign_pub_b64, name) =
            Self::local_identity_material(store, account_id)?;
        let channel = if channel_name.trim().is_empty() {
            "nearby-general"
        } else {
            channel_name.trim()
        };
        let conv = store.upsert_conversation(
            account_id,
            "relaymesh",
            &format!("channel:{channel}"),
            "public",
            "channel",
            "public",
            &format!("#{channel}"),
        )?;
        let cleartext = MeshApplicationCleartext {
            client_id: client_id.to_owned(),
            kind: "text".into(),
            text: text.to_owned(),
            reply_to: reply_to.map(str::to_owned),
            expires_at_ms,
        };
        let payload_bytes =
            serde_json::to_vec(&cleartext).map_err(|_| EngineError::CryptoFailure)?;
        let payload_b64 = BASE64_STD.encode(&payload_bytes);
        let env_id = Uuid::new_v4().to_string();
        let ts = now_ms();
        let sig_input = format!("public:{env_id}:{fp}:{channel}:{ts}:{payload_b64}");
        let sig = sign_ed25519_detached(&sign_sk, sig_input.as_bytes());

        let _ = store.mark_mesh_seen(account_id, "relaymesh", &fp, &env_id, 600_000);
        let msg = store.insert_or_get_message(
            account_id,
            "relaymesh",
            &conv.conversation_id,
            Some(&env_id),
            Some(client_id),
            &fp,
            "text",
            Some(&MessageBodyEnvelope {
                text: text.to_owned(),
                reply_to: reply_to.map(str::to_owned),
                reactions: Default::default(),
                edited: false,
            }),
            "available",
            reply_to,
            ts,
            expires_at_ms,
            "carried",
        )?;
        let env = MeshWireEnvelope {
            magic: "RCM1".into(),
            version: 1,
            plane: "relaymesh".into(),
            kind: "public_msg".into(),
            envelope_id: env_id,
            sender_fingerprint: fp,
            sender_noise_pub_b64: noise_pub_b64,
            sender_sign_pub_b64: sign_pub_b64,
            sender_name: name,
            target_fingerprint: None,
            channel: channel.to_owned(),
            hop_ttl: DEFAULT_MESH_HOPS,
            created_at_ms: ts,
            payload_b64,
            signature_b64: Some(BASE64_STD.encode(sig)),
        };
        let (cbor, frames) = self.encode_and_fragment(&env)?;
        Ok((msg, cbor, frames))
    }

    /// Sends a `BitChat` compatibility frame (`<= 255` bytes strict budget, isolated `bitchat` plane).
    pub fn send_bitchat_compat_message(
        &self,
        store: &ClientStore,
        account_id: &str,
        client_id: &str,
        text: &str,
    ) -> Result<(MessageViewDto, Vec<u8>), EngineError> {
        let trimmed = text.trim();
        if trimmed.is_empty() {
            return Err(EngineError::EmptyMessage);
        }
        let (_, fp, _, sign_sk, sign_pub_b64, _) =
            Self::local_identity_material(store, account_id)?;
        let sign_pub = BASE64_STD
            .decode(&sign_pub_b64)
            .map_err(|_| EngineError::CryptoFailure)?;
        // Compact binary BitChat frame:
        // [b"BCM1"(4) || ttl(1) || msg_id(16) || ed25519_pub(32) || ed25519_sig(64) || utf8_body(<=138)]
        let body_bytes = trimmed.as_bytes();
        if 4 + 1 + 16 + 32 + 64 + body_bytes.len() > BITCHAT_MAX_FRAME_BYTES {
            return Err(EngineError::PayloadTooLarge);
        }
        let msg_uuid = *Uuid::new_v4().as_bytes();
        let mut sign_data = Vec::with_capacity(16 + body_bytes.len());
        sign_data.extend_from_slice(&msg_uuid);
        sign_data.extend_from_slice(body_bytes);
        let sig = sign_ed25519_detached(&sign_sk, &sign_data);

        let mut raw = Vec::with_capacity(117 + body_bytes.len());
        raw.extend_from_slice(BITCHAT_MAGIC);
        raw.push(DEFAULT_MESH_HOPS);
        raw.extend_from_slice(&msg_uuid);
        raw.extend_from_slice(&sign_pub);
        raw.extend_from_slice(&sig);
        raw.extend_from_slice(body_bytes);

        let env_id = hex::encode(msg_uuid);
        let sender_fp = sha256_hex(&sign_pub);
        let _ = store.mark_mesh_seen(account_id, "bitchat", &sender_fp, &env_id, 600_000);
        let conv = store.upsert_conversation(
            account_id,
            "bitchat",
            "bitchat:broadcast",
            "public",
            "channel",
            "public",
            "BitChat Public Mesh",
        )?;
        let ts = now_ms();
        let msg = store.insert_or_get_message(
            account_id,
            "bitchat",
            &conv.conversation_id,
            Some(&env_id),
            Some(client_id),
            &fp,
            "text",
            Some(&MessageBodyEnvelope {
                text: trimmed.to_owned(),
                reply_to: None,
                reactions: Default::default(),
                edited: false,
            }),
            "available",
            None,
            ts,
            None,
            "carried",
        )?;
        if let Ok(mut guard) = self.state.lock() {
            guard.outbound_gatt_queue.push(raw.clone());
        }
        Ok((msg, raw))
    }

    /// Sends a private E2EE `RelayMesh v1` direct message over `Noise_XX_25519_ChaChaPoly_SHA256`
    /// (initiating Noise XX handshake automatically if no transport session is active, plus sealed
    /// X25519 courier fallback when the peer has a pinned Noise static public key).
    #[allow(clippy::too_many_arguments)]
    pub fn send_private_direct_message(
        &self,
        store: &ClientStore,
        account_id: &str,
        peer_fingerprint: &str,
        client_id: &str,
        text: &str,
        reply_to: Option<&str>,
        expires_at_ms: Option<u64>,
    ) -> Result<(MessageViewDto, Vec<Vec<u8>>), EngineError> {
        let (noise_sk, fp, noise_pub_b64, _, sign_pub_b64, name) =
            Self::local_identity_material(store, account_id)?;
        let peer_record = store
            .list_peers(account_id, Some("relaymesh"))?
            .into_iter()
            .find(|p| {
                p.fingerprint.as_deref() == Some(peer_fingerprint)
                    || p.external_id == peer_fingerprint
            });
        if peer_record.as_ref().is_some_and(|p| p.trust == "blocked") {
            return Err(EngineError::InvalidRecipient);
        }
        let title = peer_record
            .as_ref()
            .and_then(|p| p.name.clone())
            .unwrap_or_else(|| {
                format!(
                    "Mesh {}",
                    &peer_fingerprint[..12.min(peer_fingerprint.len())]
                )
            });
        let conv = store.upsert_conversation(
            account_id,
            "relaymesh",
            peer_fingerprint,
            "noise",
            "direct",
            "private",
            &title,
        )?;
        let ts = now_ms();
        let cleartext = MeshApplicationCleartext {
            client_id: client_id.to_owned(),
            kind: "text".into(),
            text: text.to_owned(),
            reply_to: reply_to.map(str::to_owned),
            expires_at_ms,
        };
        let msg = store.insert_or_get_message(
            account_id,
            "relaymesh",
            &conv.conversation_id,
            None,
            Some(client_id),
            &fp,
            "text",
            Some(&MessageBodyEnvelope {
                text: text.to_owned(),
                reply_to: reply_to.map(str::to_owned),
                reactions: Default::default(),
                edited: false,
            }),
            "available",
            reply_to,
            ts,
            expires_at_ms,
            "carried",
        )?;

        let mut packets_out = Vec::new();
        let session_key = (account_id.to_owned(), peer_fingerprint.to_owned());
        let maybe_transport_cipher: Option<Vec<u8>> = {
            let mut guard = self.state.lock().map_err(|_| EngineError::SessionClosed)?;
            if let Some(PeerNoiseState::Transport(transport)) = guard.sessions.get_mut(&session_key)
            {
                let plain = serde_json::to_vec(&(msg.message_id.clone(), cleartext.clone()))
                    .map_err(|_| EngineError::CryptoFailure)?;
                let mut out_buf = vec![0u8; plain.len() + 64];
                let len = transport
                    .write_message(&plain, &mut out_buf)
                    .map_err(|_| EngineError::CryptoFailure)?;
                out_buf.truncate(len);
                Some(out_buf)
            } else {
                guard
                    .pending_private_cleartext
                    .entry(session_key.clone())
                    .or_default()
                    .push((msg.message_id.clone(), cleartext.clone()));
                None
            }
        };

        if let Some(noise_cipher) = maybe_transport_cipher {
            let env_id = msg.message_id.clone();
            let _ = store.mark_mesh_seen(account_id, "relaymesh", &fp, &env_id, 600_000);
            let env = MeshWireEnvelope {
                magic: "RCM1".into(),
                version: 1,
                plane: "relaymesh".into(),
                kind: "noise_msg".into(),
                envelope_id: env_id,
                sender_fingerprint: fp,
                sender_noise_pub_b64: noise_pub_b64,
                sender_sign_pub_b64: sign_pub_b64,
                sender_name: name,
                target_fingerprint: Some(peer_fingerprint.to_owned()),
                channel: "direct".into(),
                hop_ttl: DEFAULT_MESH_HOPS,
                created_at_ms: ts,
                payload_b64: BASE64_STD.encode(noise_cipher),
                signature_b64: None,
            };
            let (cbor, _) = self.encode_and_fragment(&env)?;
            packets_out.push(cbor);
        } else {
            // Start Noise XX handshake (`-> e`)
            let builder = snow::Builder::new(
                NOISE_PATTERN
                    .parse()
                    .map_err(|_| EngineError::CryptoFailure)?,
            );
            let mut initiator = builder
                .local_private_key(&noise_sk)
                .map_err(|_| EngineError::CryptoFailure)?
                .build_initiator()
                .map_err(|_| EngineError::CryptoFailure)?;
            let mut msg1 = vec![0u8; 128];
            let len = initiator
                .write_message(&[], &mut msg1)
                .map_err(|_| EngineError::CryptoFailure)?;
            msg1.truncate(len);
            {
                let mut guard = self.state.lock().map_err(|_| EngineError::SessionClosed)?;
                guard.sessions.insert(
                    session_key,
                    PeerNoiseState::InitiatorStage1(Box::new(initiator)),
                );
            }
            let hs_id = Uuid::new_v4().to_string();
            let _ = store.mark_mesh_seen(account_id, "relaymesh", &fp, &hs_id, 60_000);
            let env = MeshWireEnvelope {
                magic: "RCM1".into(),
                version: 1,
                plane: "relaymesh".into(),
                kind: "noise_xx_1".into(),
                envelope_id: hs_id,
                sender_fingerprint: fp.clone(),
                sender_noise_pub_b64: noise_pub_b64.clone(),
                sender_sign_pub_b64: sign_pub_b64.clone(),
                sender_name: name.clone(),
                target_fingerprint: Some(peer_fingerprint.to_owned()),
                channel: "direct".into(),
                hop_ttl: DEFAULT_MESH_HOPS,
                created_at_ms: ts,
                payload_b64: BASE64_STD.encode(msg1),
                signature_b64: None,
            };
            let (cbor, _) = self.encode_and_fragment(&env)?;
            packets_out.push(cbor);

            // Also enqueue an encrypted store-and-forward courier if we already know peer's X25519 key!
            if let Some(ref peer) = peer_record
                && let Some(peer_noise_pub) = parse_peer_noise_pub(&peer.external_id)
            {
                let sealed = seal_courier_box(
                    &noise_sk,
                    &peer_noise_pub,
                    peer_fingerprint,
                    &serde_json::to_vec(&(msg.message_id.clone(), cleartext))
                        .map_err(|_| EngineError::CryptoFailure)?,
                )?;
                let courier_env = MeshWireEnvelope {
                    magic: "RCM1".into(),
                    version: 1,
                    plane: "relaymesh".into(),
                    kind: "courier".into(),
                    envelope_id: msg.message_id.clone(),
                    sender_fingerprint: fp,
                    sender_noise_pub_b64: noise_pub_b64,
                    sender_sign_pub_b64: sign_pub_b64,
                    sender_name: name,
                    target_fingerprint: Some(peer_fingerprint.to_owned()),
                    channel: "courier".into(),
                    hop_ttl: DEFAULT_MESH_HOPS,
                    created_at_ms: ts,
                    payload_b64: BASE64_STD.encode(&sealed),
                    signature_b64: None,
                };
                let (courier_cbor, _) = self.encode_and_fragment(&courier_env)?;
                let routing_tag = &sha256_bytes(peer_fingerprint.as_bytes())[..8];
                let _ = store.store_mesh_courier(
                    account_id,
                    "relaymesh",
                    &msg.message_id,
                    routing_tag,
                    &courier_cbor,
                    4,
                    3_600_000,
                );
                packets_out.push(courier_cbor);
            }
        }
        Ok((msg, packets_out))
    }

    /// Processes a complete reassembled packet (`RCM1` CBOR or `BCM1` BitChat <= 255B frame).
    pub fn ingest_packet(
        &self,
        store: &ClientStore,
        account_id: &str,
        packet: &[u8],
    ) -> Result<MeshIngestOutcome, EngineError> {
        if packet.len() >= 117
            && packet.len() <= BITCHAT_MAX_FRAME_BYTES
            && &packet[0..4] == BITCHAT_MAGIC
        {
            return self.ingest_bitchat_packet(store, account_id, packet);
        }
        let mut env: MeshWireEnvelope =
            ciborium::from_reader(packet).map_err(|_| EngineError::InvalidRequest)?;
        if env.magic != "RCM1" || env.version != 1 {
            return Err(EngineError::InvalidRequest);
        }
        let (noise_sk, our_fp, our_noise_pub_b64, _, our_sign_pub_b64, our_name) =
            Self::local_identity_material(store, account_id)?;
        if env.sender_fingerprint == our_fp {
            return Ok(MeshIngestOutcome::DuplicateOrIgnored);
        }

        // Verify sender's claimed Noise static public key hashes to `sender_fingerprint`
        let sender_noise_pub = BASE64_STD
            .decode(&env.sender_noise_pub_b64)
            .map_err(|_| EngineError::InvalidRequest)?;
        if sender_noise_pub.len() != 32 || sha256_hex(&sender_noise_pub) != env.sender_fingerprint {
            return Err(EngineError::CryptoFailure);
        }
        let peer_ext = format!(
            "mesh:{}:{}",
            env.sender_noise_pub_b64, env.sender_sign_pub_b64
        );
        if store.is_peer_blocked(account_id, "relaymesh", &peer_ext)
            || store.is_peer_blocked(account_id, "relaymesh", &env.sender_fingerprint)
        {
            return Ok(MeshIngestOutcome::DuplicateOrIgnored);
        }

        // Dedup check in `mesh_seen`
        if !store.mark_mesh_seen(
            account_id,
            "relaymesh",
            &env.sender_fingerprint,
            &env.envelope_id,
            600_000,
        )? {
            return Ok(MeshIngestOutcome::DuplicateOrIgnored);
        }

        let peer = store.upsert_peer(
            account_id,
            "relaymesh",
            &peer_ext,
            Some(&env.sender_fingerprint),
            env.sender_name.as_deref(),
            None,
        )?;

        // Prepare bounded multi-hop relay packet if TTL > 1 and not addressed solely to us
        let mut relay_packets = Vec::new();
        let addressed_to_us = env.target_fingerprint.as_deref() == Some(our_fp.as_str());
        if env.hop_ttl > 1 && !addressed_to_us && env.kind != "announce" {
            env.hop_ttl -= 1;
            let (forwarded_cbor, _) = self.encode_and_fragment(&env)?;
            relay_packets.push(forwarded_cbor);
        }

        if let Some(ref target_fp) = env.target_fingerprint
            && target_fp != &our_fp
        {
            if env.kind == "courier" && packet.len() <= 16_384 {
                let routing_tag = &sha256_bytes(target_fp.as_bytes())[..8];
                let _ = store.store_mesh_courier(
                    account_id,
                    "relaymesh",
                    &env.envelope_id,
                    routing_tag,
                    packet,
                    2,
                    1_800_000,
                );
            }
            return Ok(MeshIngestOutcome::ForwardedOnly {
                relay_frames: relay_packets,
            });
        }

        match env.kind.as_str() {
            "announce" => {
                if let Some(ref sig_b64) = env.signature_b64 {
                    let sign_pub = BASE64_STD
                        .decode(&env.sender_sign_pub_b64)
                        .map_err(|_| EngineError::InvalidRequest)?;
                    let sig = BASE64_STD
                        .decode(sig_b64)
                        .map_err(|_| EngineError::InvalidRequest)?;
                    if sign_pub.len() == 32 {
                        let mut pk = [0u8; 32];
                        pk.copy_from_slice(&sign_pub);
                        let sig_input = format!(
                            "announce:{}:{}:{}:{}",
                            env.envelope_id,
                            env.sender_fingerprint,
                            env.sender_noise_pub_b64,
                            env.created_at_ms
                        );
                        verify_ed25519_detached(&pk, sig_input.as_bytes(), &sig)?;
                    }
                }
                Ok(MeshIngestOutcome::PeerDiscovered(peer))
            }
            "public_msg" => {
                let sig_b64 = env
                    .signature_b64
                    .as_ref()
                    .ok_or(EngineError::CryptoFailure)?;
                let sign_pub = BASE64_STD
                    .decode(&env.sender_sign_pub_b64)
                    .map_err(|_| EngineError::InvalidRequest)?;
                if sign_pub.len() != 32 {
                    return Err(EngineError::InvalidRequest);
                }
                let mut pk = [0u8; 32];
                pk.copy_from_slice(&sign_pub);
                let sig = BASE64_STD
                    .decode(sig_b64)
                    .map_err(|_| EngineError::InvalidRequest)?;
                let sig_input = format!(
                    "public:{}:{}:{}:{}:{}",
                    env.envelope_id,
                    env.sender_fingerprint,
                    env.channel,
                    env.created_at_ms,
                    env.payload_b64
                );
                verify_ed25519_detached(&pk, sig_input.as_bytes(), &sig)?;
                let raw = BASE64_STD
                    .decode(&env.payload_b64)
                    .map_err(|_| EngineError::InvalidRequest)?;
                let cleartext: MeshApplicationCleartext =
                    serde_json::from_slice(&raw).map_err(|_| EngineError::InvalidRequest)?;
                let conv = store.upsert_conversation(
                    account_id,
                    "relaymesh",
                    &format!("channel:{}", env.channel),
                    "public",
                    "channel",
                    "public",
                    &format!("#{}", env.channel),
                )?;
                let msg = store.insert_or_get_message(
                    account_id,
                    "relaymesh",
                    &conv.conversation_id,
                    Some(&env.envelope_id),
                    Some(&cleartext.client_id),
                    &env.sender_fingerprint,
                    "text",
                    Some(&MessageBodyEnvelope {
                        text: cleartext.text,
                        reply_to: cleartext.reply_to.clone(),
                        reactions: Default::default(),
                        edited: false,
                    }),
                    "available",
                    cleartext.reply_to.as_deref(),
                    env.created_at_ms,
                    cleartext.expires_at_ms,
                    "delivered",
                )?;
                Ok(MeshIngestOutcome::MessageReceived {
                    message: msg,
                    relay_frames: relay_packets,
                })
            }
            "noise_xx_1" => {
                let msg1 = BASE64_STD
                    .decode(&env.payload_b64)
                    .map_err(|_| EngineError::InvalidRequest)?;
                let builder = snow::Builder::new(
                    NOISE_PATTERN
                        .parse()
                        .map_err(|_| EngineError::CryptoFailure)?,
                );
                let mut responder = builder
                    .local_private_key(&noise_sk)
                    .map_err(|_| EngineError::CryptoFailure)?
                    .build_responder()
                    .map_err(|_| EngineError::CryptoFailure)?;
                let mut tmp = [0u8; 128];
                responder
                    .read_message(&msg1, &mut tmp)
                    .map_err(|_| EngineError::CryptoFailure)?;
                let mut msg2 = vec![0u8; 256];
                let len = responder
                    .write_message(&[], &mut msg2)
                    .map_err(|_| EngineError::CryptoFailure)?;
                msg2.truncate(len);
                {
                    let mut guard = self.state.lock().map_err(|_| EngineError::SessionClosed)?;
                    guard.sessions.insert(
                        (account_id.to_owned(), env.sender_fingerprint.clone()),
                        PeerNoiseState::InitiatorStage1(Box::new(responder)),
                    );
                }
                let reply_env = MeshWireEnvelope {
                    magic: "RCM1".into(),
                    version: 1,
                    plane: "relaymesh".into(),
                    kind: "noise_xx_2".into(),
                    envelope_id: Uuid::new_v4().to_string(),
                    sender_fingerprint: our_fp,
                    sender_noise_pub_b64: our_noise_pub_b64,
                    sender_sign_pub_b64: our_sign_pub_b64,
                    sender_name: our_name,
                    target_fingerprint: Some(env.sender_fingerprint.clone()),
                    channel: "direct".into(),
                    hop_ttl: DEFAULT_MESH_HOPS,
                    created_at_ms: now_ms(),
                    payload_b64: BASE64_STD.encode(msg2),
                    signature_b64: None,
                };
                let (cbor, _) = self.encode_and_fragment(&reply_env)?;
                Ok(MeshIngestOutcome::HandshakeProgress {
                    peer_fingerprint: env.sender_fingerprint,
                    outbound_frames: vec![cbor],
                })
            }
            "noise_xx_2" => {
                let msg2 = BASE64_STD
                    .decode(&env.payload_b64)
                    .map_err(|_| EngineError::InvalidRequest)?;
                let session_key = (account_id.to_owned(), env.sender_fingerprint.clone());
                let mut outbound = Vec::new();
                let queued: Vec<(String, MeshApplicationCleartext)>;
                let msg3 = {
                    let mut guard = self.state.lock().map_err(|_| EngineError::SessionClosed)?;
                    let Some(PeerNoiseState::InitiatorStage1(mut hs)) =
                        guard.sessions.remove(&session_key)
                    else {
                        return Err(EngineError::CryptoFailure);
                    };
                    let mut tmp = [0u8; 256];
                    hs.read_message(&msg2, &mut tmp)
                        .map_err(|_| EngineError::CryptoFailure)?;
                    let mut m3 = vec![0u8; 256];
                    let len = hs
                        .write_message(&[], &mut m3)
                        .map_err(|_| EngineError::CryptoFailure)?;
                    m3.truncate(len);
                    // Verify remote static key matches `sender_fingerprint`!
                    let remote_s = hs.get_remote_static().ok_or(EngineError::CryptoFailure)?;
                    if sha256_hex(remote_s) != env.sender_fingerprint {
                        return Err(EngineError::CryptoFailure);
                    }
                    let transport = hs
                        .into_transport_mode()
                        .map_err(|_| EngineError::CryptoFailure)?;
                    guard.sessions.insert(
                        session_key.clone(),
                        PeerNoiseState::Transport(Box::new(transport)),
                    );
                    queued = guard
                        .pending_private_cleartext
                        .remove(&session_key)
                        .unwrap_or_default();
                    m3
                };
                let hs3_env = MeshWireEnvelope {
                    magic: "RCM1".into(),
                    version: 1,
                    plane: "relaymesh".into(),
                    kind: "noise_xx_3".into(),
                    envelope_id: Uuid::new_v4().to_string(),
                    sender_fingerprint: our_fp.clone(),
                    sender_noise_pub_b64: our_noise_pub_b64.clone(),
                    sender_sign_pub_b64: our_sign_pub_b64.clone(),
                    sender_name: our_name.clone(),
                    target_fingerprint: Some(env.sender_fingerprint.clone()),
                    channel: "direct".into(),
                    hop_ttl: DEFAULT_MESH_HOPS,
                    created_at_ms: now_ms(),
                    payload_b64: BASE64_STD.encode(msg3),
                    signature_b64: None,
                };
                let (cbor3, _) = self.encode_and_fragment(&hs3_env)?;
                outbound.push(cbor3);

                // Flush queued private messages immediately over the new Noise XX transport!
                for (mid, clear) in queued {
                    let cipher = {
                        let mut guard =
                            self.state.lock().map_err(|_| EngineError::SessionClosed)?;
                        if let Some(PeerNoiseState::Transport(tp)) =
                            guard.sessions.get_mut(&session_key)
                        {
                            let plain = serde_json::to_vec(&(mid.clone(), clear))
                                .map_err(|_| EngineError::CryptoFailure)?;
                            let mut buf = vec![0u8; plain.len() + 64];
                            let n = tp
                                .write_message(&plain, &mut buf)
                                .map_err(|_| EngineError::CryptoFailure)?;
                            buf.truncate(n);
                            Some(buf)
                        } else {
                            None
                        }
                    };
                    if let Some(c) = cipher {
                        let app_env = MeshWireEnvelope {
                            magic: "RCM1".into(),
                            version: 1,
                            plane: "relaymesh".into(),
                            kind: "noise_msg".into(),
                            envelope_id: mid,
                            sender_fingerprint: our_fp.clone(),
                            sender_noise_pub_b64: our_noise_pub_b64.clone(),
                            sender_sign_pub_b64: our_sign_pub_b64.clone(),
                            sender_name: our_name.clone(),
                            target_fingerprint: Some(env.sender_fingerprint.clone()),
                            channel: "direct".into(),
                            hop_ttl: DEFAULT_MESH_HOPS,
                            created_at_ms: now_ms(),
                            payload_b64: BASE64_STD.encode(c),
                            signature_b64: None,
                        };
                        let (app_cbor, _) = self.encode_and_fragment(&app_env)?;
                        outbound.push(app_cbor);
                    }
                }
                Ok(MeshIngestOutcome::HandshakeProgress {
                    peer_fingerprint: env.sender_fingerprint,
                    outbound_frames: outbound,
                })
            }
            "noise_xx_3" => {
                let msg3 = BASE64_STD
                    .decode(&env.payload_b64)
                    .map_err(|_| EngineError::InvalidRequest)?;
                let session_key = (account_id.to_owned(), env.sender_fingerprint.clone());
                {
                    let mut guard = self.state.lock().map_err(|_| EngineError::SessionClosed)?;
                    let Some(PeerNoiseState::InitiatorStage1(mut responder)) =
                        guard.sessions.remove(&session_key)
                    else {
                        return Err(EngineError::CryptoFailure);
                    };
                    let mut tmp = [0u8; 256];
                    responder
                        .read_message(&msg3, &mut tmp)
                        .map_err(|_| EngineError::CryptoFailure)?;
                    let remote_s = responder
                        .get_remote_static()
                        .ok_or(EngineError::CryptoFailure)?;
                    if sha256_hex(remote_s) != env.sender_fingerprint {
                        return Err(EngineError::CryptoFailure);
                    }
                    let transport = responder
                        .into_transport_mode()
                        .map_err(|_| EngineError::CryptoFailure)?;
                    guard
                        .sessions
                        .insert(session_key, PeerNoiseState::Transport(Box::new(transport)));
                }
                Ok(MeshIngestOutcome::HandshakeProgress {
                    peer_fingerprint: env.sender_fingerprint,
                    outbound_frames: Vec::new(),
                })
            }
            "noise_msg" => {
                let cipher = BASE64_STD
                    .decode(&env.payload_b64)
                    .map_err(|_| EngineError::InvalidRequest)?;
                let session_key = (account_id.to_owned(), env.sender_fingerprint.clone());
                let plain = {
                    let mut guard = self.state.lock().map_err(|_| EngineError::SessionClosed)?;
                    let Some(PeerNoiseState::Transport(tp)) = guard.sessions.get_mut(&session_key)
                    else {
                        return Err(EngineError::CryptoFailure);
                    };
                    let mut out = vec![0u8; cipher.len() + 64];
                    let n = tp
                        .read_message(&cipher, &mut out)
                        .map_err(|_| EngineError::CryptoFailure)?;
                    out.truncate(n);
                    out
                };
                let (remote_msg_id, clear): (String, MeshApplicationCleartext) =
                    serde_json::from_slice(&plain).map_err(|_| EngineError::InvalidRequest)?;
                let title = peer
                    .name
                    .unwrap_or_else(|| format!("Mesh {}", &env.sender_fingerprint[..12]));
                let conv = store.upsert_conversation(
                    account_id,
                    "relaymesh",
                    &env.sender_fingerprint,
                    "noise",
                    "direct",
                    "private",
                    &title,
                )?;
                let msg = store.insert_or_get_message(
                    account_id,
                    "relaymesh",
                    &conv.conversation_id,
                    Some(&remote_msg_id),
                    Some(&clear.client_id),
                    &env.sender_fingerprint,
                    "text",
                    Some(&MessageBodyEnvelope {
                        text: clear.text,
                        reply_to: clear.reply_to.clone(),
                        reactions: Default::default(),
                        edited: false,
                    }),
                    "available",
                    clear.reply_to.as_deref(),
                    env.created_at_ms,
                    clear.expires_at_ms,
                    "delivered",
                )?;
                // Emit authenticated Noise delivery receipt back to sender!
                let ack_cipher = {
                    let mut guard = self.state.lock().map_err(|_| EngineError::SessionClosed)?;
                    if let Some(PeerNoiseState::Transport(tp)) =
                        guard.sessions.get_mut(&session_key)
                    {
                        let mut buf = vec![0u8; remote_msg_id.len() + 64];
                        let n = tp
                            .write_message(remote_msg_id.as_bytes(), &mut buf)
                            .map_err(|_| EngineError::CryptoFailure)?;
                        buf.truncate(n);
                        Some(buf)
                    } else {
                        None
                    }
                };
                if let Some(ack_bytes) = ack_cipher {
                    let ack_env = MeshWireEnvelope {
                        magic: "RCM1".into(),
                        version: 1,
                        plane: "relaymesh".into(),
                        kind: "noise_ack".into(),
                        envelope_id: Uuid::new_v4().to_string(),
                        sender_fingerprint: our_fp,
                        sender_noise_pub_b64: our_noise_pub_b64,
                        sender_sign_pub_b64: our_sign_pub_b64,
                        sender_name: our_name,
                        target_fingerprint: Some(env.sender_fingerprint),
                        channel: "direct".into(),
                        hop_ttl: DEFAULT_MESH_HOPS,
                        created_at_ms: now_ms(),
                        payload_b64: BASE64_STD.encode(ack_bytes),
                        signature_b64: None,
                    };
                    let (ack_cbor, _) = self.encode_and_fragment(&ack_env)?;
                    relay_packets.push(ack_cbor);
                }
                Ok(MeshIngestOutcome::MessageReceived {
                    message: msg,
                    relay_frames: relay_packets,
                })
            }
            "noise_ack" => {
                let cipher = BASE64_STD
                    .decode(&env.payload_b64)
                    .map_err(|_| EngineError::InvalidRequest)?;
                let session_key = (account_id.to_owned(), env.sender_fingerprint.clone());
                let acked_id = {
                    let mut guard = self.state.lock().map_err(|_| EngineError::SessionClosed)?;
                    let Some(PeerNoiseState::Transport(tp)) = guard.sessions.get_mut(&session_key)
                    else {
                        return Err(EngineError::CryptoFailure);
                    };
                    let mut out = vec![0u8; cipher.len() + 64];
                    let n = tp
                        .read_message(&cipher, &mut out)
                        .map_err(|_| EngineError::CryptoFailure)?;
                    out.truncate(n);
                    String::from_utf8(out).map_err(|_| EngineError::InvalidRequest)?
                };
                let _ = store.record_receipt(
                    account_id,
                    "relaymesh",
                    &acked_id,
                    &env.sender_fingerprint,
                    "delivered",
                    "noise",
                );
                Ok(MeshIngestOutcome::AckReceived {
                    message_id: acked_id,
                    peer_fingerprint: env.sender_fingerprint,
                })
            }
            "courier" => {
                let sealed = BASE64_STD
                    .decode(&env.payload_b64)
                    .map_err(|_| EngineError::InvalidRequest)?;
                let mut peer_pk = [0u8; 32];
                peer_pk.copy_from_slice(&sender_noise_pub);
                let plain = open_courier_box(&noise_sk, &peer_pk, &our_fp, &sealed)?;
                let (remote_msg_id, clear): (String, MeshApplicationCleartext) =
                    serde_json::from_slice(&plain).map_err(|_| EngineError::InvalidRequest)?;
                let title = peer
                    .name
                    .unwrap_or_else(|| format!("Mesh {}", &env.sender_fingerprint[..12]));
                let conv = store.upsert_conversation(
                    account_id,
                    "relaymesh",
                    &env.sender_fingerprint,
                    "noise",
                    "direct",
                    "private",
                    &title,
                )?;
                let msg = store.insert_or_get_message(
                    account_id,
                    "relaymesh",
                    &conv.conversation_id,
                    Some(&remote_msg_id),
                    Some(&clear.client_id),
                    &env.sender_fingerprint,
                    "text",
                    Some(&MessageBodyEnvelope {
                        text: clear.text,
                        reply_to: clear.reply_to.clone(),
                        reactions: Default::default(),
                        edited: false,
                    }),
                    "available",
                    clear.reply_to.as_deref(),
                    env.created_at_ms,
                    clear.expires_at_ms,
                    "delivered",
                )?;
                Ok(MeshIngestOutcome::MessageReceived {
                    message: msg,
                    relay_frames: Vec::new(),
                })
            }
            _ => Ok(MeshIngestOutcome::DuplicateOrIgnored),
        }
    }

    fn ingest_bitchat_packet(
        &self,
        store: &ClientStore,
        account_id: &str,
        packet: &[u8],
    ) -> Result<MeshIngestOutcome, EngineError> {
        let ttl = packet[4];
        let msg_uuid = &packet[5..21];
        let sign_pub = &packet[21..53];
        let sig = &packet[53..117];
        let body = &packet[117..];

        let mut pk_arr = [0u8; 32];
        pk_arr.copy_from_slice(sign_pub);
        let _ = VerifyingKey::from_bytes(&pk_arr).map_err(|_| EngineError::CryptoFailure)?;
        let mut signed = Vec::with_capacity(16 + body.len());
        signed.extend_from_slice(msg_uuid);
        signed.extend_from_slice(body);
        verify_ed25519_detached(&pk_arr, &signed, sig)?;

        let (_, _, _, our_sign_sk, _, _) = Self::local_identity_material(store, account_id)?;
        let our_sign_pub = SigningKey::from_bytes(&our_sign_sk).verifying_key();
        if our_sign_pub.as_bytes() == sign_pub {
            return Ok(MeshIngestOutcome::DuplicateOrIgnored);
        }

        let sender_fp = sha256_hex(sign_pub);
        let env_id = hex::encode(msg_uuid);
        if !store.mark_mesh_seen(account_id, "bitchat", &sender_fp, &env_id, 600_000)? {
            return Ok(MeshIngestOutcome::DuplicateOrIgnored);
        }
        let text = std::str::from_utf8(body).map_err(|_| EngineError::InvalidRequest)?;
        let _ = store.upsert_peer(
            account_id,
            "bitchat",
            &sender_fp,
            Some(&sender_fp),
            None,
            None,
        )?;
        let conv = store.upsert_conversation(
            account_id,
            "bitchat",
            "bitchat:broadcast",
            "public",
            "channel",
            "public",
            "BitChat Public Mesh",
        )?;
        let msg = store.insert_or_get_message(
            account_id,
            "bitchat",
            &conv.conversation_id,
            Some(&env_id),
            Some(&env_id),
            &sender_fp,
            "text",
            Some(&MessageBodyEnvelope {
                text: text.to_owned(),
                reply_to: None,
                reactions: Default::default(),
                edited: false,
            }),
            "available",
            None,
            now_ms(),
            None,
            "delivered",
        )?;
        let mut relay_frames = Vec::new();
        if ttl > 1 {
            let mut next = packet.to_vec();
            next[4] = ttl - 1;
            if let Ok(mut guard) = self.state.lock() {
                guard.outbound_gatt_queue.push(next.clone());
            }
            relay_frames.push(next);
        }
        Ok(MeshIngestOutcome::MessageReceived {
            message: msg,
            relay_frames,
        })
    }
}

fn parse_peer_noise_pub(external_id: &str) -> Option<[u8; 32]> {
    let rest = external_id.strip_prefix("mesh:")?;
    let (noise_b64, _) = rest.split_once(':')?;
    let bytes = BASE64_STD.decode(noise_b64).ok()?;
    if bytes.len() != 32 {
        return None;
    }
    let mut out = [0u8; 32];
    out.copy_from_slice(&bytes);
    Some(out)
}

fn seal_courier_box(
    sender_static_sk: &[u8; 32],
    recipient_static_pk: &[u8; 32],
    recipient_fp: &str,
    plaintext: &[u8],
) -> Result<Vec<u8>, EngineError> {
    let eph_raw = random_bytes::<32>();
    let eph_sk = x25519_dalek::StaticSecret::from(eph_raw);
    let eph_pk = x25519_dalek::PublicKey::from(&eph_sk);
    let sender_sk = x25519_dalek::StaticSecret::from(*sender_static_sk);
    let recipient_pk = x25519_dalek::PublicKey::from(*recipient_static_pk);

    let dh_es = eph_sk.diffie_hellman(&recipient_pk);
    let dh_ss = sender_sk.diffie_hellman(&recipient_pk);
    let mut ikm = [0u8; 32];
    let mut combined = Vec::with_capacity(64);
    combined.extend_from_slice(dh_es.as_bytes());
    combined.extend_from_slice(dh_ss.as_bytes());
    ikm.copy_from_slice(&sha256_bytes(&combined));
    let key = derive_subkey(&ikm, b"relaymesh-courier-seal-v1")?;
    let cipher = encrypt_field(&key, recipient_fp, "courier", "v1", plaintext)?;
    let mut out = Vec::with_capacity(32 + cipher.len());
    out.extend_from_slice(eph_pk.as_bytes());
    out.extend_from_slice(&cipher);
    Ok(out)
}

fn open_courier_box(
    recipient_static_sk: &[u8; 32],
    sender_static_pk: &[u8; 32],
    recipient_fp: &str,
    sealed: &[u8],
) -> Result<Vec<u8>, EngineError> {
    if sealed.len() < 32 + 29 {
        return Err(EngineError::InvalidRequest);
    }
    let mut eph_arr = [0u8; 32];
    eph_arr.copy_from_slice(&sealed[..32]);
    let eph_pk = x25519_dalek::PublicKey::from(eph_arr);
    let sender_pk = x25519_dalek::PublicKey::from(*sender_static_pk);
    let recip_sk = x25519_dalek::StaticSecret::from(*recipient_static_sk);

    let dh_es = recip_sk.diffie_hellman(&eph_pk);
    let dh_ss = recip_sk.diffie_hellman(&sender_pk);
    let mut ikm = [0u8; 32];
    let mut combined = Vec::with_capacity(64);
    combined.extend_from_slice(dh_es.as_bytes());
    combined.extend_from_slice(dh_ss.as_bytes());
    ikm.copy_from_slice(&sha256_bytes(&combined));
    let key = derive_subkey(&ikm, b"relaymesh-courier-seal-v1")?;
    decrypt_field(&key, recipient_fp, "courier", "v1", &sealed[32..])
}
