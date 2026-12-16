use std::collections::HashMap;
use std::fs;
use std::sync::Mutex;

use base64::Engine;
use base64::engine::general_purpose::STANDARD as BASE64_STD;
use ed25519_dalek::{SigningKey, VerifyingKey};
use serde::{Deserialize, Serialize};
use snow::{HandshakeState, TransportState};
use uuid::Uuid;
use zeroize::Zeroizing;

use crate::bitchat_wire::{
    BITCHAT_MAX_CONTENT_UTF8_BYTES, BITCHAT_TYPE_ANNOUNCE, BITCHAT_TYPE_FRAGMENT,
    BITCHAT_TYPE_LEAVE, BITCHAT_TYPE_NOISE_ENCRYPTED, BITCHAT_TYPE_NOISE_HANDSHAKE,
    BITCHAT_TYPE_PUBLIC_MESSAGE, BITCHAT_WIRE_VERSION_V1, BitchatAnnouncement,
    BitchatFragmentFrame, BitchatNoisePayload, BitchatPrivateMessage, BitchatWirePacket,
    bitchat_peer_id_from_noise_pub, build_signed_bitchat_announcement,
};
use crate::crypto::{
    decrypt_field, derive_subkey, encrypt_attachment_aes256gcm, encrypt_field, random_bytes,
    sha256_bytes, sha256_hex, sign_ed25519_detached, verify_ed25519_detached,
};
use crate::media::message_kind_for_mime;
use crate::session::EngineError;
use crate::store::{
    AttachmentDescriptor, ClientStore, MessageBodyEnvelope, MessageViewDto, PeerView, now_ms,
};

pub const RELAYMESH_MAGIC: &[u8; 4] = b"RCM1";
pub const RELAYMESH_BINARY_HEADER_LEN: usize = 100;
pub const RELAYMESH_GATT_STREAM_PREFIX: &[u8; 2] = b"RF";
pub const BITCHAT_MAGIC: &[u8; 4] = b"BCM1";
pub const NOISE_PATTERN: &str = "Noise_XX_25519_ChaChaPoly_SHA256";
pub const DEFAULT_GATT_MTU_PAYLOAD: usize = 180;
pub const BITCHAT_MAX_FRAME_BYTES: usize = 255;
pub const DEFAULT_MESH_HOPS: u8 = 3;
pub const MAX_MESH_HOPS: u8 = 7;
pub const MAX_GATT_FRAGMENTS: usize = 512;
pub const MAX_REASSEMBLED_PACKET_BYTES: usize = 65_536;
pub const MAX_STREAMS_PER_SOURCE: usize = 32;
pub const MAX_OFFLINE_ATTACHMENT_BYTES: usize = 49_152;
pub const MAX_OUTBOUND_GATT_QUEUE_FRAMES: usize = 2048;
pub const HANDSHAKE_TIMEOUT_MS: u64 = 15_000;
pub const MAX_PENDING_CLEARTEXT_PER_PEER: usize = 32;
pub const MAX_NOISE_SESSIONS: usize = 256;
pub const MAX_PENDING_RESPONDERS: usize = 128;
pub const MAX_MESH_FUTURE_SKEW_MS: u64 = 300_000;

fn push_bounded_peer_queue<T>(queue: &mut Vec<T>, item: T) {
    if queue.len() >= MAX_PENDING_CLEARTEXT_PER_PEER {
        let drop_count = queue.len() + 1 - MAX_PENDING_CLEARTEXT_PER_PEER;
        queue.drain(0..drop_count);
    }
    queue.push(item);
}

fn clamp_mesh_message_timestamp(ts_ms: u64, now: u64) -> u64 {
    if ts_ms == 0 || ts_ms > now.saturating_add(MAX_MESH_FUTURE_SKEW_MS) {
        now
    } else {
        ts_ms
    }
}

/// Validates live mesh beacon/call timestamps without breaking NTP-less offline disaster radios
/// whose clocks lag behind wall time: rejects `0` and future-skew (`> now + 5m`) while relying on
/// `mesh_seen` + AEAD sequence counters for replay defense.
fn is_fresh_live_mesh_timestamp(ts_ms: u64, now: u64) -> bool {
    ts_ms > 0 && ts_ms <= now.saturating_add(MAX_MESH_FUTURE_SKEW_MS)
}

fn sanitize_mesh_channel_name(raw: &str) -> Result<&str, EngineError> {
    let trimmed = raw.trim();
    if trimmed.is_empty() || trimmed.len() > 64 || trimmed.chars().any(char::is_control) {
        return Err(EngineError::InvalidRequest);
    }
    Ok(trimmed)
}

fn validate_mesh_peer_hex(raw: &str) -> Result<String, EngineError> {
    let trimmed = raw.trim();
    if trimmed.len() < 16
        || trimmed.len() > 64
        || !trimmed.len().is_multiple_of(2)
        || !trimmed.bytes().all(|b| b.is_ascii_hexdigit())
    {
        return Err(EngineError::InvalidRecipient);
    }
    Ok(trimmed.to_ascii_lowercase())
}

fn validate_mesh_wire_envelope(env: &mut MeshWireEnvelope) -> Result<(), EngineError> {
    if env.magic != "RCM1" || env.version != 1 {
        return Err(EngineError::InvalidRequest);
    }
    if env.envelope_id.trim().is_empty()
        || env.envelope_id.len() > 128
        || env.envelope_id.chars().any(char::is_control)
    {
        return Err(EngineError::InvalidRequest);
    }
    if env.sender_fingerprint.len() != 64
        || !env
            .sender_fingerprint
            .bytes()
            .all(|b| b.is_ascii_hexdigit())
    {
        return Err(EngineError::InvalidRequest);
    }
    env.sender_fingerprint.make_ascii_lowercase();
    if let Some(ref mut tfp) = env.target_fingerprint {
        if tfp.len() != 64 || !tfp.bytes().all(|b| b.is_ascii_hexdigit()) {
            return Err(EngineError::InvalidRequest);
        }
        tfp.make_ascii_lowercase();
    }
    if let Some(ref name) = env.sender_name {
        let clean: String = name
            .trim()
            .chars()
            .filter(|c| !c.is_control())
            .take(128)
            .collect();
        env.sender_name = (!clean.is_empty()).then_some(clean);
    }
    if env.channel.trim().is_empty()
        || env.channel.len() > 128
        || env.channel.chars().any(char::is_control)
    {
        return Err(EngineError::InvalidRequest);
    }
    if env.payload_b64.len() > 96 * 1024 {
        return Err(EngineError::PayloadTooLarge);
    }
    if env.signature_b64.as_ref().is_some_and(|s| s.len() > 256) {
        return Err(EngineError::InvalidRequest);
    }
    Ok(())
}

fn validate_mesh_application_cleartext(
    clear: &MeshApplicationCleartext,
) -> Result<(), EngineError> {
    if clear.client_id.trim().is_empty()
        || clear.client_id.len() > 128
        || clear.client_id.chars().any(char::is_control)
    {
        return Err(EngineError::InvalidRequest);
    }
    if !matches!(
        clear.kind.as_str(),
        "text"
            | "image"
            | "file"
            | "audio"
            | "video"
            | "notice"
            | "unknown"
            | "reaction"
            | "edit"
            | "redact"
            | "call_signal"
    ) {
        return Err(EngineError::InvalidRequest);
    }
    if clear.text.len() > crate::session::MAX_TEXT_BYTES {
        return Err(EngineError::PayloadTooLarge);
    }
    if clear.kind == "text" && clear.attachment.is_none() && clear.text.trim().is_empty() {
        return Err(EngineError::EmptyMessage);
    }
    if clear.kind == "reaction" {
        let r = clear.text.trim();
        if r.is_empty() || r.len() > 64 || r.chars().count() > 16 || r.chars().any(char::is_control)
        {
            return Err(EngineError::InvalidRequest);
        }
    }
    if clear
        .reply_to
        .as_ref()
        .is_some_and(|r| r.len() > 128 || r.chars().any(char::is_control))
        || clear
            .target_id
            .as_ref()
            .is_some_and(|t| t.len() > 128 || t.chars().any(char::is_control))
    {
        return Err(EngineError::InvalidRequest);
    }
    Ok(())
}

fn push_bounded_gatt_queue(queue: &mut Vec<Vec<u8>>, frame: Vec<u8>) {
    if queue.len() >= MAX_OUTBOUND_GATT_QUEUE_FRAMES {
        let drop_count = queue.len() + 1 - MAX_OUTBOUND_GATT_QUEUE_FRAMES;
        queue.drain(0..drop_count);
    }
    queue.push(frame);
}

fn extend_bounded_gatt_queue(queue: &mut Vec<Vec<u8>>, frames: &[Vec<u8>]) {
    for frame in frames {
        push_bounded_gatt_queue(queue, frame.clone());
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Rcm1BinaryHeader {
    pub version: u8,
    pub frame_type: u8,
    pub flags: u8,
    pub hops_remaining: u8,
    pub network_id: [u8; 16],
    pub sender_route_id: [u8; 8],
    pub recipient_route_id: [u8; 8],
    pub message_id: [u8; 16],
    pub created_at_ms: u64,
    pub expires_at_ms: u64,
    pub session_id: [u8; 16],
    pub sequence: u64,
    pub payload_len: u32,
}

impl Rcm1BinaryHeader {
    pub fn from_envelope(env: &MeshWireEnvelope, sequence: u64, payload_len: usize) -> Self {
        let frame_type = match env.kind.as_str() {
            "announce" => 0x01,
            "noise_xx_1" => 0x02,
            "noise_xx_2" => 0x03,
            "noise_xx_3" => 0x04,
            "noise_msg" => 0x05,
            "public_msg" => 0x06,
            "noise_ack" => 0x07,
            "courier" => 0x08,
            "noise_read" => 0x09,
            "call_frame" => 0x0a,
            _ => 0x7f,
        };
        let mut flags = 0u8;
        if env.target_fingerprint.is_some() {
            flags |= 0x01;
        }
        if env.signature_b64.is_some() {
            flags |= 0x02;
        }
        if env.kind == "courier" {
            flags |= 0x04;
        }
        let mut network_id = [0u8; 16];
        network_id.copy_from_slice(&sha256_bytes(b"relaymesh-v1-mainnet")[..16]);
        let sender_route_id = route_id_from_hex(&env.sender_fingerprint);
        let recipient_route_id = env
            .target_fingerprint
            .as_deref()
            .map(route_id_from_hex)
            .unwrap_or([0u8; 8]);
        let message_id = Uuid::parse_str(&env.envelope_id)
            .map(|u| *u.as_bytes())
            .unwrap_or_else(|_| {
                let mut arr = [0u8; 16];
                arr.copy_from_slice(&sha256_bytes(env.envelope_id.as_bytes())[..16]);
                arr
            });
        let mut session_id = [0u8; 16];
        session_id.copy_from_slice(&sha256_bytes(env.channel.as_bytes())[..16]);
        Self {
            version: 1,
            frame_type,
            flags,
            hops_remaining: env.hop_ttl.min(MAX_MESH_HOPS),
            network_id,
            sender_route_id,
            recipient_route_id,
            message_id,
            created_at_ms: env.created_at_ms,
            expires_at_ms: env.created_at_ms.saturating_add(3_600_000),
            session_id,
            sequence,
            payload_len: payload_len as u32,
        }
    }

    pub fn encode_with_payload(&self, payload: &[u8]) -> Result<Vec<u8>, EngineError> {
        if payload.len() > MAX_REASSEMBLED_PACKET_BYTES.saturating_sub(RELAYMESH_BINARY_HEADER_LEN)
        {
            return Err(EngineError::PayloadTooLarge);
        }
        let mut out = Vec::with_capacity(RELAYMESH_BINARY_HEADER_LEN + payload.len());
        out.extend_from_slice(RELAYMESH_MAGIC);
        out.push(self.version);
        out.push(self.frame_type);
        out.push(self.flags);
        out.push(self.hops_remaining.min(MAX_MESH_HOPS));
        out.extend_from_slice(&self.network_id);
        out.extend_from_slice(&self.sender_route_id);
        out.extend_from_slice(&self.recipient_route_id);
        out.extend_from_slice(&self.message_id);
        out.extend_from_slice(&self.created_at_ms.to_be_bytes());
        out.extend_from_slice(&self.expires_at_ms.to_be_bytes());
        out.extend_from_slice(&self.session_id);
        out.extend_from_slice(&self.sequence.to_be_bytes());
        out.extend_from_slice(&(payload.len() as u32).to_be_bytes());
        out.extend_from_slice(payload);
        Ok(out)
    }

    pub fn decode_with_payload(packet: &[u8]) -> Result<(Self, &[u8]), EngineError> {
        if packet.len() < RELAYMESH_BINARY_HEADER_LEN || &packet[0..4] != RELAYMESH_MAGIC {
            return Err(EngineError::InvalidRequest);
        }
        let version = packet[4];
        if version != 1 {
            return Err(EngineError::InvalidRequest);
        }
        let frame_type = packet[5];
        let flags = packet[6];
        let hops_remaining = packet[7];
        if !matches!(frame_type, 0x01..=0x0a)
            || (flags & !0x07) != 0
            || hops_remaining > MAX_MESH_HOPS
        {
            return Err(EngineError::InvalidRequest);
        }
        let mut network_id = [0u8; 16];
        network_id.copy_from_slice(&packet[8..24]);
        if network_id != sha256_bytes(b"relaymesh-v1-mainnet")[..16] {
            return Err(EngineError::InvalidRequest);
        }
        let mut sender_route_id = [0u8; 8];
        sender_route_id.copy_from_slice(&packet[24..32]);
        let mut recipient_route_id = [0u8; 8];
        recipient_route_id.copy_from_slice(&packet[32..40]);
        let mut message_id = [0u8; 16];
        message_id.copy_from_slice(&packet[40..56]);
        let mut created_arr = [0u8; 8];
        created_arr.copy_from_slice(&packet[56..64]);
        let mut expires_arr = [0u8; 8];
        expires_arr.copy_from_slice(&packet[64..72]);
        let mut session_id = [0u8; 16];
        session_id.copy_from_slice(&packet[72..88]);
        let mut seq_arr = [0u8; 8];
        seq_arr.copy_from_slice(&packet[88..96]);
        let mut len_arr = [0u8; 4];
        len_arr.copy_from_slice(&packet[96..100]);
        let payload_len = u32::from_be_bytes(len_arr) as usize;
        if RELAYMESH_BINARY_HEADER_LEN + payload_len != packet.len() {
            return Err(EngineError::InvalidRequest);
        }
        Ok((
            Self {
                version,
                frame_type,
                flags,
                hops_remaining,
                network_id,
                sender_route_id,
                recipient_route_id,
                message_id,
                created_at_ms: u64::from_be_bytes(created_arr),
                expires_at_ms: u64::from_be_bytes(expires_arr),
                session_id,
                sequence: u64::from_be_bytes(seq_arr),
                payload_len: payload_len as u32,
            },
            &packet[RELAYMESH_BINARY_HEADER_LEN..],
        ))
    }
}

fn route_id_from_hex(fp_hex: &str) -> [u8; 8] {
    let mut out = [0u8; 8];
    if fp_hex.len() >= 16
        && let Ok(bytes) = hex::decode(&fp_hex[..16])
        && bytes.len() == 8
    {
        out.copy_from_slice(&bytes);
        return out;
    }
    out.copy_from_slice(&sha256_bytes(fp_hex.as_bytes())[..8]);
    out
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct MeshStatusDto {
    pub enabled: bool,
    pub mode: String,
    pub bluetooth_state: String,
    pub nearby_peer_count: usize,
    pub courier_queue_len: usize,
    #[serde(default)]
    pub courier_enabled: bool,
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
pub struct MeshInlineAttachment {
    pub file_name: String,
    pub mime_type: String,
    pub sha256_hex: String,
    pub data_b64: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub duration_ms: Option<u64>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
struct MeshApplicationCleartext {
    pub client_id: String,
    pub kind: String,
    pub text: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub target_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub reply_to: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub expires_at_ms: Option<u64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub attachment: Option<MeshInlineAttachment>,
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
    total_chunks: u16,
    chunks: HashMap<u16, Vec<u8>>,
    accumulated_bytes: usize,
    started_at_ms: u64,
}

const MAX_NOISE_SESSION_MESSAGES: u64 = u32::MAX as u64;

enum PeerNoiseState {
    InitiatorStage1 {
        state: Box<HandshakeState>,
        started_at_ms: u64,
    },
    Transport {
        tp: Box<TransportState>,
        msg_count: u64,
    },
}

impl PeerNoiseState {
    fn new_transport(tp: TransportState) -> Self {
        Self::Transport {
            tp: Box::new(tp),
            msg_count: 0,
        }
    }
}

#[derive(Debug, Clone)]
#[allow(clippy::large_enum_variant)]
pub enum MeshIngestOutcome {
    PeerDiscovered {
        peer: PeerView,
        identity_changed: bool,
        relay_frames: Vec<Vec<u8>>,
    },
    HandshakeProgress {
        peer_fingerprint: String,
        outbound_frames: Vec<Vec<u8>>,
    },
    MessageReceived {
        message: MessageViewDto,
        relay_frames: Vec<Vec<u8>>,
    },
    MutationApplied {
        message: MessageViewDto,
        relay_frames: Vec<Vec<u8>>,
    },
    AckReceived {
        message_id: String,
        peer_fingerprint: String,
        kind: String,
    },
    CallFrameReceived {
        call_id: String,
        sender_fingerprint: String,
        cipher_b64: String,
        relay_frames: Vec<Vec<u8>>,
    },
    CallSignalReceived {
        conversation_id: String,
        sender_fingerprint: String,
        signal_text: String,
        relay_frames: Vec<Vec<u8>>,
    },
    ForwardedOnly {
        relay_frames: Vec<Vec<u8>>,
    },
    DuplicateOrIgnored,
}

type LocalMeshIdentity = (
    Zeroizing<[u8; 32]>,
    String,
    String,
    Zeroizing<[u8; 32]>,
    String,
    Option<String>,
);
pub type PublicMeshSendOutput = (MessageViewDto, Vec<u8>, Vec<Vec<u8>>);

pub struct MeshSubsystem {
    state: Mutex<MeshRuntimeState>,
}

type BitchatPendingQueue = HashMap<(String, [u8; 8]), Vec<(String, String)>>;
type RelayMeshPendingQueue = HashMap<(String, String), Vec<(String, MeshApplicationCleartext)>>;
type PendingResponderMap<K> = HashMap<K, (Box<HandshakeState>, u64)>;

struct MeshRuntimeState {
    enabled: bool,
    mode: String,
    bluetooth_state: String,
    reassembly: HashMap<(u16, u32), ReassemblySlot>,
    bitchat_fragments: HashMap<(String, [u8; 8], [u8; 8]), ReassemblySlot>,
    sessions: HashMap<(String, String), PeerNoiseState>,
    pending_responders: PendingResponderMap<(String, String)>,
    bitchat_sessions: HashMap<(String, [u8; 8]), PeerNoiseState>,
    bitchat_responders: PendingResponderMap<(String, [u8; 8])>,
    bitchat_pending: BitchatPendingQueue,
    pending_private_cleartext: RelayMeshPendingQueue,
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
                bitchat_fragments: HashMap::new(),
                sessions: HashMap::new(),
                pending_responders: HashMap::new(),
                bitchat_sessions: HashMap::new(),
                bitchat_responders: HashMap::new(),
                bitchat_pending: HashMap::new(),
                pending_private_cleartext: HashMap::new(),
                outbound_gatt_queue: Vec::new(),
                next_msg_seq: 1,
            }),
        }
    }

    /// Splits a `RelayMesh v1` wire packet (`<= 64 KiB`) into up to `512` GATT MTU-bounded frames
    /// with an 8-byte reassembly header:
    /// `[stream_id: u32 (0x5246_0000 | seq) || index: u16 || count: u16 || chunk]`.
    pub fn fragment_gatt_packet(
        packet: &[u8],
        seq: u16,
        mtu_payload: usize,
    ) -> Result<Vec<Vec<u8>>, EngineError> {
        if packet.is_empty() || packet.len() > MAX_REASSEMBLED_PACKET_BYTES {
            return Err(EngineError::PayloadTooLarge);
        }
        let chunk_cap = mtu_payload.clamp(32, 504).saturating_sub(8).max(24);
        let total = packet.len().div_ceil(chunk_cap);
        if total == 0 || total > MAX_GATT_FRAGMENTS {
            return Err(EngineError::PayloadTooLarge);
        }
        let stream_id: u32 = 0x5246_0000 | u32::from(seq);
        let total_u16 = total as u16;
        let mut frames = Vec::with_capacity(total);
        for (idx, slice) in packet.chunks(chunk_cap).enumerate() {
            let mut frame = Vec::with_capacity(8 + slice.len());
            frame.extend_from_slice(&stream_id.to_be_bytes());
            frame.extend_from_slice(&(idx as u16).to_be_bytes());
            frame.extend_from_slice(&total_u16.to_be_bytes());
            frame.extend_from_slice(slice);
            frames.push(frame);
        }
        Ok(frames)
    }

    /// Reassembles incoming 8-byte-header GATT frames (`<= 512` chunks, `<= 64 KiB`, `<= 32`
    /// streams per `source_tag`, `30s` timeout) or accepts a single-frame `RCM1` / `BitChat` packet.
    pub fn push_gatt_frame(
        &self,
        source_tag: u16,
        frame: &[u8],
    ) -> Result<Option<Vec<u8>>, EngineError> {
        if frame.len() >= 8 && &frame[0..2] == RELAYMESH_GATT_STREAM_PREFIX {
            let stream_id = u32::from_be_bytes([frame[0], frame[1], frame[2], frame[3]]);
            let idx = u16::from_be_bytes([frame[4], frame[5]]);
            let total = u16::from_be_bytes([frame[6], frame[7]]);
            if total == 0 || usize::from(total) > MAX_GATT_FRAGMENTS || idx >= total {
                return Err(EngineError::InvalidRequest);
            }
            let chunk = &frame[8..];
            if total == 1 {
                if chunk.len() > MAX_REASSEMBLED_PACKET_BYTES {
                    return Err(EngineError::PayloadTooLarge);
                }
                return Ok(Some(chunk.to_vec()));
            }
            if chunk.len() > 1024 {
                return Err(EngineError::PayloadTooLarge);
            }
            let mut guard = self.state.lock().map_err(|_| EngineError::SessionClosed)?;
            let now = now_ms();
            guard
                .reassembly
                .retain(|_, slot| now.saturating_sub(slot.started_at_ms) < 30_000);
            if !guard.reassembly.contains_key(&(source_tag, stream_id)) {
                let active_for_source = guard
                    .reassembly
                    .keys()
                    .filter(|(src, _)| *src == source_tag)
                    .count();
                if active_for_source >= MAX_STREAMS_PER_SOURCE
                    && let Some(oldest_key) = guard
                        .reassembly
                        .iter()
                        .filter(|((src, _), _)| *src == source_tag)
                        .min_by_key(|(_, s)| s.started_at_ms)
                        .map(|(k, _)| *k)
                {
                    guard.reassembly.remove(&oldest_key);
                }
                if guard.reassembly.len() >= 256
                    && let Some(oldest_global) = guard
                        .reassembly
                        .iter()
                        .min_by_key(|(_, s)| s.started_at_ms)
                        .map(|(k, _)| *k)
                {
                    guard.reassembly.remove(&oldest_global);
                }
            }
            let slot = guard
                .reassembly
                .entry((source_tag, stream_id))
                .or_insert_with(|| ReassemblySlot {
                    total_chunks: total,
                    chunks: HashMap::new(),
                    accumulated_bytes: 0,
                    started_at_ms: now,
                });
            if slot.total_chunks != total {
                return Err(EngineError::InvalidRequest);
            }
            let prev_len = slot.chunks.get(&idx).map_or(0, Vec::len);
            let next_acc = slot
                .accumulated_bytes
                .saturating_sub(prev_len)
                .saturating_add(chunk.len());
            if next_acc > MAX_REASSEMBLED_PACKET_BYTES {
                guard.reassembly.remove(&(source_tag, stream_id));
                return Err(EngineError::PayloadTooLarge);
            }
            slot.accumulated_bytes = next_acc;
            slot.chunks.insert(idx, chunk.to_vec());
            if slot.chunks.len() == usize::from(total) {
                let Some(completed) = guard.reassembly.remove(&(source_tag, stream_id)) else {
                    return Err(EngineError::InvalidRequest);
                };
                let mut joined = Vec::new();
                for i in 0..total {
                    if let Some(part) = completed.chunks.get(&i) {
                        joined.extend_from_slice(part);
                        if joined.len() > MAX_REASSEMBLED_PACKET_BYTES {
                            return Err(EngineError::PayloadTooLarge);
                        }
                    } else {
                        return Err(EngineError::InvalidRequest);
                    }
                }
                return Ok(Some(joined));
            }
            return Ok(None);
        }
        if frame.len() > MAX_REASSEMBLED_PACKET_BYTES {
            return Err(EngineError::PayloadTooLarge);
        }
        Ok(Some(frame.to_vec()))
    }

    pub fn set_mode(&self, enabled: bool, mode: Option<&str>) -> Result<(), EngineError> {
        let mut guard = self.state.lock().map_err(|_| EngineError::SessionClosed)?;
        guard.enabled = enabled;
        if let Some(m) = mode {
            if !matches!(
                m,
                "off" | "foreground" | "balanced" | "emergency" | "long_range"
            ) {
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

    pub fn set_courier_enabled(
        &self,
        store: &ClientStore,
        account_id: &str,
        enabled: bool,
    ) -> Result<(), EngineError> {
        let _ = store.put_setting(
            account_id,
            "mesh.courier_enabled",
            if enabled { "true" } else { "false" },
        )?;
        Ok(())
    }

    pub fn is_courier_enabled(&self, store: &ClientStore, account_id: &str) -> bool {
        store
            .get_setting(account_id, "mesh.courier_enabled")
            .ok()
            .flatten()
            .is_some_and(|v| v == "true")
    }

    /// Seals an opaque store-and-forward courier packet addressed to `target_fingerprint`
    /// using ephemeral+static X25519 DH (`seal_courier_box`) so intermediate courier nodes
    /// cannot read plaintext or forge authorship.
    pub fn seal_courier_envelope(
        &self,
        store: &ClientStore,
        account_id: &str,
        target_fingerprint: &str,
        target_noise_pub_b64: &str,
        plaintext: &[u8],
    ) -> Result<(String, Vec<u8>), EngineError> {
        let target_fp = validate_mesh_peer_hex(target_fingerprint)?;
        if plaintext.is_empty() || plaintext.len() > MAX_OFFLINE_ATTACHMENT_BYTES + 4096 {
            return Err(EngineError::PayloadTooLarge);
        }
        let (noise_sk, fp, noise_pub_b64, _, sign_pub_b64, name) =
            Self::local_identity_material(store, account_id)?;
        let raw_pk = BASE64_STD
            .decode(target_noise_pub_b64.trim())
            .map_err(|_| EngineError::InvalidRequest)?;
        if raw_pk.len() != 32 {
            return Err(EngineError::InvalidRequest);
        }
        let mut recip_pk = [0u8; 32];
        recip_pk.copy_from_slice(&raw_pk);
        let sealed = seal_courier_box(&noise_sk, &recip_pk, &target_fp, plaintext)?;
        let env_id = Uuid::new_v4().to_string();
        let env = MeshWireEnvelope {
            magic: "RCM1".into(),
            version: 1,
            plane: "relaymesh".into(),
            kind: "courier".into(),
            envelope_id: env_id.clone(),
            sender_fingerprint: fp,
            sender_noise_pub_b64: noise_pub_b64,
            sender_sign_pub_b64: sign_pub_b64,
            sender_name: name,
            target_fingerprint: Some(target_fp),
            channel: "courier".into(),
            hop_ttl: DEFAULT_MESH_HOPS,
            created_at_ms: now_ms(),
            payload_b64: BASE64_STD.encode(&sealed),
            signature_b64: None,
        };
        let (pkt, _) = self.encode_and_fragment(&env)?;
        Ok((env_id, pkt))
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
        let courier_enabled = self.is_courier_enabled(store, account_id);
        let stored_couriers = store.count_active_couriers(account_id);
        let guard = self.state.lock().map_err(|_| EngineError::SessionClosed)?;
        Ok(MeshStatusDto {
            enabled: guard.enabled,
            mode: guard.mode.clone(),
            bluetooth_state: guard.bluetooth_state.clone(),
            nearby_peer_count: peers.len() + bitchat_peers.len(),
            courier_queue_len: guard.outbound_gatt_queue.len() + stored_couriers,
            courier_enabled,
            local_udp_addr,
        })
    }

    pub fn voice_congested(&self) -> bool {
        self.state
            .lock()
            .is_ok_and(|s| s.outbound_gatt_queue.len() >= 8)
    }

    pub fn drain_outbound_gatt_frames(&self) -> Vec<Vec<u8>> {
        let Ok(mut guard) = self.state.lock() else {
            return Vec::new();
        };
        std::mem::take(&mut guard.outbound_gatt_queue)
    }

    pub fn enqueue_outbound_gatt_frames(&self, frames: &[Vec<u8>]) {
        if let Ok(mut guard) = self.state.lock() {
            extend_bounded_gatt_queue(&mut guard.outbound_gatt_queue, frames);
        }
    }

    pub fn purge_account_state(&self, account_id: &str) {
        if let Ok(mut guard) = self.state.lock() {
            guard.sessions.retain(|(acc, _), _| acc != account_id);
            guard
                .pending_responders
                .retain(|(acc, _), _| acc != account_id);
            guard
                .bitchat_sessions
                .retain(|(acc, _), _| acc != account_id);
            guard
                .bitchat_responders
                .retain(|(acc, _), _| acc != account_id);
            guard
                .pending_private_cleartext
                .retain(|(acc, _), _| acc != account_id);
            guard
                .bitchat_pending
                .retain(|(acc, _), _| acc != account_id);
            guard
                .bitchat_fragments
                .retain(|(acc, _, _), _| acc != account_id);
            guard.outbound_gatt_queue.clear();
            if guard.sessions.is_empty() && guard.bitchat_sessions.is_empty() {
                guard.reassembly.clear();
            }
        }
    }

    pub fn next_seq(&self) -> u16 {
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
        let header = Rcm1BinaryHeader::from_envelope(env, u64::from(seq), cbor.len());
        let binary_packet = header.encode_with_payload(&cbor)?;
        let frames = Self::fragment_gatt_packet(&binary_packet, seq, DEFAULT_GATT_MTU_PAYLOAD)?;
        if let Ok(mut guard) = self.state.lock() {
            extend_bounded_gatt_queue(&mut guard.outbound_gatt_queue, &frames);
        }
        Ok((binary_packet, frames))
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
            noise_sk,
            fingerprint,
            noise_pub_b64,
            sign_sk,
            sign_pub_b64,
            account.display_name,
        ))
    }

    /// Generates an announcement beacon (`RCM1` 100-byte binary frame + GATT fragments) advertising
    /// our local pseudonymous Noise static public key and Ed25519 signing key (never leaking `npub`).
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

    /// Builds an authentic `permissionlesstech/bitchat` v1 `AnnouncementPacket` (`type = 0x01`)
    /// with TLV `0x01` nickname, `0x02` X25519 Noise key, and `0x03` Ed25519 signing key.
    pub fn build_bitchat_announce_packet(
        &self,
        store: &ClientStore,
        account_id: &str,
    ) -> Result<Vec<u8>, EngineError> {
        let (noise_sk, fp, _, sign_sk, _, name) = Self::local_identity_material(store, account_id)?;
        let noise_static = x25519_dalek::StaticSecret::from(*noise_sk);
        let noise_pub = *x25519_dalek::PublicKey::from(&noise_static).as_bytes();
        let nick = name.unwrap_or_else(|| format!("anon-{}", &fp[..6]));
        let pkt = build_signed_bitchat_announcement(
            &nick,
            &noise_pub,
            &sign_sk,
            now_ms(),
            DEFAULT_MESH_HOPS,
        )?;
        pkt.encode(false)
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

    /// Verifies a scanned `QrIdentityProof`, marks the `relaymesh` peer as `verified` (clearing any
    /// `changed` quarantine), and if a Nostr key was included + consented, stores `identity_bindings`.
    pub fn verify_qr_proof(
        &self,
        store: &ClientStore,
        account_id: &str,
        qr_json: &str,
        consent_nostr_binding: bool,
    ) -> Result<PeerView, EngineError> {
        const MAX_QR_FUTURE_SKEW_MS: u64 = 300_000;
        const MAX_QR_AGE_MS: u64 = 86_400_000;
        let (_, our_fp, _, _, _, _) = Self::local_identity_material(store, account_id)?;
        let proof: QrIdentityProof =
            serde_json::from_str(qr_json.trim()).map_err(|_| EngineError::InvalidRequest)?;
        let now = now_ms();
        if proof.issued_at_ms == 0
            || proof.issued_at_ms > now.saturating_add(MAX_QR_FUTURE_SKEW_MS)
            || now.saturating_sub(proof.issued_at_ms) > MAX_QR_AGE_MS
        {
            return Err(EngineError::InvalidRequest);
        }
        let noise_pub = BASE64_STD
            .decode(&proof.noise_pub_b64)
            .map_err(|_| EngineError::InvalidRequest)?;
        let sign_pub = BASE64_STD
            .decode(&proof.sign_pub_b64)
            .map_err(|_| EngineError::InvalidRequest)?;
        let sig = BASE64_STD
            .decode(&proof.signature_b64)
            .map_err(|_| EngineError::InvalidRequest)?;
        if noise_pub.len() != 32 || sign_pub.len() != 32 || noise_pub.iter().all(|&b| b == 0) {
            return Err(EngineError::InvalidRequest);
        }
        if sha256_hex(&noise_pub) != proof.mesh_fingerprint {
            return Err(EngineError::CryptoFailure);
        }
        if proof.mesh_fingerprint == our_fp {
            return Err(EngineError::InvalidRecipient);
        }
        if let Some(ref npk) = proof.nostr_public_key {
            if npk.len() != 64 || !npk.chars().all(|c| matches!(c, '0'..='9' | 'a'..='f')) {
                return Err(EngineError::InvalidRecipient);
            }
            let _ = nostr_sdk::prelude::PublicKey::from_hex(npk)
                .map_err(|_| EngineError::InvalidRecipient)?;
        }
        let mut sign_arr = [0u8; 32];
        sign_arr.copy_from_slice(&sign_pub);
        let _ = VerifyingKey::from_bytes(&sign_arr).map_err(|_| EngineError::CryptoFailure)?;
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
        let bc_ext = format!("bitchat:{}:{}", proof.noise_pub_b64, proof.sign_pub_b64);
        if store
            .list_peers(account_id, Some("bitchat"))
            .unwrap_or_default()
            .iter()
            .any(|p| p.fingerprint.as_deref() == Some(proof.mesh_fingerprint.as_str()))
        {
            let _ = store.upsert_peer(
                account_id,
                "bitchat",
                &bc_ext,
                Some(&proof.mesh_fingerprint),
                None,
                Some("verified"),
            );
        }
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
        if text.trim().is_empty() {
            return Err(EngineError::EmptyMessage);
        }
        if text.len() > crate::session::MAX_TEXT_BYTES {
            return Err(EngineError::PayloadTooLarge);
        }
        let (_, fp, noise_pub_b64, sign_sk, sign_pub_b64, name) =
            Self::local_identity_material(store, account_id)?;
        let channel = if channel_name.trim().is_empty() {
            "nearby-general"
        } else {
            sanitize_mesh_channel_name(channel_name)?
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
            target_id: None,
            reply_to: reply_to.map(str::to_owned),
            expires_at_ms,
            attachment: None,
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
        let (packet, frames) = self.encode_and_fragment(&env)?;
        Ok((msg, packet, frames))
    }

    /// Sends a `BitChat` v1 public compatibility message (`<= 255` UTF-8 content bytes, isolated
    /// `bitchat` plane), emitting the authentic `permissionlesstech/bitchat` v1 binary packets
    /// (`0x01` `AnnouncementPacket` TLV + `0x02` `PublicMessage` signed with `ttl = 0`).
    pub fn send_bitchat_compat_message(
        &self,
        store: &ClientStore,
        account_id: &str,
        client_id: &str,
        text: &str,
    ) -> Result<(MessageViewDto, Vec<Vec<u8>>), EngineError> {
        let trimmed = text.trim();
        if trimmed.is_empty() {
            return Err(EngineError::EmptyMessage);
        }
        let body_bytes = trimmed.as_bytes();
        if body_bytes.len() > BITCHAT_MAX_CONTENT_UTF8_BYTES {
            return Err(EngineError::PayloadTooLarge);
        }
        let (noise_sk, fp, _, sign_sk, sign_pub_b64, name) =
            Self::local_identity_material(store, account_id)?;
        let noise_static = x25519_dalek::StaticSecret::from(*noise_sk);
        let noise_pub = *x25519_dalek::PublicKey::from(&noise_static).as_bytes();
        let sign_pub = BASE64_STD
            .decode(&sign_pub_b64)
            .map_err(|_| EngineError::CryptoFailure)?;
        let ts = now_ms();

        // 1. Authentic BitChat v1 `AnnouncementPacket` (`0x01`) + `BitchatWirePacket` (`0x02`)
        let nick = name.unwrap_or_else(|| format!("anon-{}", &fp[..6]));
        let ann_pkt =
            build_signed_bitchat_announcement(&nick, &noise_pub, &sign_sk, ts, DEFAULT_MESH_HOPS)?;
        let ann_raw = ann_pkt.encode(false)?;

        let mut msg_pkt = BitchatWirePacket {
            version: BITCHAT_WIRE_VERSION_V1,
            msg_type: BITCHAT_TYPE_PUBLIC_MESSAGE,
            ttl: DEFAULT_MESH_HOPS,
            timestamp_ms: ts,
            sender_id: bitchat_peer_id_from_noise_pub(&noise_pub),
            recipient_id: None,
            payload: body_bytes.to_vec(),
            signature: None,
            is_compressed: false,
        };
        msg_pkt.compress_payload_if_beneficial();
        msg_pkt.sign(&sign_sk)?;
        let v1_signing_bytes = msg_pkt.to_binary_for_signing()?;
        let env_id = sha256_hex(&v1_signing_bytes);
        let msg_raw = msg_pkt.encode(false)?;

        let _ = store.mark_mesh_seen(account_id, "bitchat", &fp, &env_id, 600_000);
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
            push_bounded_gatt_queue(&mut guard.outbound_gatt_queue, ann_raw.clone());
            push_bounded_gatt_queue(&mut guard.outbound_gatt_queue, msg_raw.clone());
            // Also queue compact <=255B `BCM1` compatibility frame when body fits single-MTU budget
            if 117 + body_bytes.len() <= BITCHAT_MAX_FRAME_BYTES {
                let mut msg_uuid = [0u8; 16];
                msg_uuid.copy_from_slice(&sha256_bytes(&v1_signing_bytes)[..16]);
                let mut sign_data = Vec::with_capacity(16 + body_bytes.len());
                sign_data.extend_from_slice(&msg_uuid);
                sign_data.extend_from_slice(body_bytes);
                let sig = sign_ed25519_detached(&sign_sk, &sign_data);
                let mut bcm = Vec::with_capacity(117 + body_bytes.len());
                bcm.extend_from_slice(BITCHAT_MAGIC);
                bcm.push(DEFAULT_MESH_HOPS);
                bcm.extend_from_slice(&msg_uuid);
                bcm.extend_from_slice(&sign_pub);
                bcm.extend_from_slice(&sig);
                bcm.extend_from_slice(body_bytes);
                let sender_fp = sha256_hex(&sign_pub);
                let _ = store.mark_mesh_seen(
                    account_id,
                    "bitchat",
                    &sender_fp,
                    &hex::encode(msg_uuid),
                    600_000,
                );
                push_bounded_gatt_queue(&mut guard.outbound_gatt_queue, bcm);
            }
        }
        Ok((msg, vec![ann_raw, msg_raw]))
    }

    /// Sends an authentic `BitChat v1` private Noise-encrypted message (`type = 0x11`,
    /// `PrivateMessagePacket` TLV `0x00`/`0x01`, `maxContentUTF8Bytes = 255`).
    pub fn send_bitchat_private_message(
        &self,
        store: &ClientStore,
        account_id: &str,
        peer_fingerprint: &str,
        client_id: &str,
        text: &str,
    ) -> Result<(MessageViewDto, Vec<Vec<u8>>), EngineError> {
        let trimmed = text.trim();
        if trimmed.is_empty() {
            return Err(EngineError::EmptyMessage);
        }
        if trimmed.len() > BITCHAT_MAX_CONTENT_UTF8_BYTES {
            return Err(EngineError::PayloadTooLarge);
        }
        let norm_peer = validate_mesh_peer_hex(peer_fingerprint)?;
        let peer_fingerprint = norm_peer.as_str();
        if store.is_peer_blocked(account_id, "bitchat", peer_fingerprint) {
            return Err(EngineError::InvalidRecipient);
        }
        if store.is_peer_identity_changed(account_id, "bitchat", peer_fingerprint) {
            return Err(EngineError::IdentityChanged);
        }
        let (noise_sk, fp, _, sign_sk, _, name) = Self::local_identity_material(store, account_id)?;
        let noise_static = x25519_dalek::StaticSecret::from(*noise_sk);
        let noise_pub = *x25519_dalek::PublicKey::from(&noise_static).as_bytes();
        let sender_id = bitchat_peer_id_from_noise_pub(&noise_pub);
        let recip_id = route_id_from_hex(peer_fingerprint);
        let ts = now_ms();

        let conv = store.upsert_conversation(
            account_id,
            "bitchat",
            peer_fingerprint,
            "bitchat",
            "direct",
            "private",
            &format!(
                "BitChat {}",
                &peer_fingerprint[..12.min(peer_fingerprint.len())]
            ),
        )?;
        let msg = store.insert_or_get_message(
            account_id,
            "bitchat",
            &conv.conversation_id,
            None,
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

        let mut packets = Vec::new();
        let nick = name.unwrap_or_else(|| format!("anon-{}", &fp[..6]));
        let ann =
            build_signed_bitchat_announcement(&nick, &noise_pub, &sign_sk, ts, DEFAULT_MESH_HOPS)?;
        packets.push(ann.encode(false)?);

        let key = (account_id.to_owned(), recip_id);
        let (maybe_cipher, already_handshaking) = {
            let mut guard = self.state.lock().map_err(|_| EngineError::SessionClosed)?;
            let exhausted = matches!(
                guard.bitchat_sessions.get(&key),
                Some(PeerNoiseState::Transport { msg_count, .. })
                    if *msg_count >= MAX_NOISE_SESSION_MESSAGES
            );
            if exhausted {
                guard.bitchat_sessions.remove(&key);
            }
            match guard.bitchat_sessions.get_mut(&key) {
                Some(PeerNoiseState::Transport { tp, msg_count }) => {
                    let inner = BitchatNoisePayload::PrivateMessage(BitchatPrivateMessage {
                        message_id: msg.message_id.clone(),
                        content: trimmed.to_owned(),
                    })
                    .encode()?;
                    let mut buf = vec![0u8; inner.len() + 64];
                    let n = tp
                        .write_message(&inner, &mut buf)
                        .map_err(|_| EngineError::CryptoFailure)?;
                    *msg_count = msg_count.saturating_add(1);
                    buf.truncate(n);
                    (Some(buf), false)
                }
                Some(PeerNoiseState::InitiatorStage1 { started_at_ms, .. }) => {
                    let fresh = ts.saturating_sub(*started_at_ms) < HANDSHAKE_TIMEOUT_MS;
                    push_bounded_peer_queue(
                        guard.bitchat_pending.entry(key.clone()).or_default(),
                        (msg.message_id.clone(), trimmed.to_owned()),
                    );
                    (None, fresh)
                }
                None => {
                    push_bounded_peer_queue(
                        guard.bitchat_pending.entry(key.clone()).or_default(),
                        (msg.message_id.clone(), trimmed.to_owned()),
                    );
                    (None, false)
                }
            }
        };

        if let Some(cipher) = maybe_cipher {
            let pkt = BitchatWirePacket {
                version: BITCHAT_WIRE_VERSION_V1,
                msg_type: BITCHAT_TYPE_NOISE_ENCRYPTED,
                ttl: DEFAULT_MESH_HOPS,
                timestamp_ms: ts,
                sender_id,
                recipient_id: Some(recip_id),
                payload: cipher,
                signature: None,
                is_compressed: false,
            };
            let raw = pkt.encode(true)?;
            if let Ok(mut guard) = self.state.lock() {
                extend_bounded_gatt_queue(&mut guard.outbound_gatt_queue, &packets);
                push_bounded_gatt_queue(&mut guard.outbound_gatt_queue, raw.clone());
            }
            packets.push(raw);
        } else if !already_handshaking {
            let builder = snow::Builder::new(
                NOISE_PATTERN
                    .parse()
                    .map_err(|_| EngineError::CryptoFailure)?,
            );
            let mut initiator = builder
                .local_private_key(noise_sk.as_ref())
                .map_err(|_| EngineError::CryptoFailure)?
                .build_initiator()
                .map_err(|_| EngineError::CryptoFailure)?;
            let mut msg1 = vec![0u8; 128];
            let n = initiator
                .write_message(&[], &mut msg1)
                .map_err(|_| EngineError::CryptoFailure)?;
            msg1.truncate(n);
            {
                let mut guard = self.state.lock().map_err(|_| EngineError::SessionClosed)?;
                if guard.bitchat_sessions.len() >= MAX_NOISE_SESSIONS
                    && !guard.bitchat_sessions.contains_key(&key)
                    && let Some(evict_k) = guard.bitchat_sessions.keys().next().cloned()
                {
                    guard.bitchat_sessions.remove(&evict_k);
                }
                guard.bitchat_sessions.insert(
                    key,
                    PeerNoiseState::InitiatorStage1 {
                        state: Box::new(initiator),
                        started_at_ms: ts,
                    },
                );
            }
            let hs_pkt = BitchatWirePacket {
                version: BITCHAT_WIRE_VERSION_V1,
                msg_type: BITCHAT_TYPE_NOISE_HANDSHAKE,
                ttl: DEFAULT_MESH_HOPS,
                timestamp_ms: ts,
                sender_id,
                recipient_id: Some(recip_id),
                payload: msg1,
                signature: None,
                is_compressed: false,
            };
            let raw = hs_pkt.encode(true)?;
            if let Ok(mut guard) = self.state.lock() {
                extend_bounded_gatt_queue(&mut guard.outbound_gatt_queue, &packets);
                push_bounded_gatt_queue(&mut guard.outbound_gatt_queue, raw.clone());
            }
            packets.push(raw);
        }
        Ok((msg, packets))
    }

    fn ensure_peer_not_quarantined_or_blocked(
        store: &ClientStore,
        account_id: &str,
        peer_fingerprint: &str,
    ) -> Result<Option<PeerView>, EngineError> {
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
        if peer_record.as_ref().is_some_and(|p| p.trust == "changed")
            || store.is_peer_identity_changed(account_id, "relaymesh", peer_fingerprint)
        {
            return Err(EngineError::IdentityChanged);
        }
        Ok(peer_record)
    }

    /// Sends a private E2EE `RelayMesh v1` direct message over `Noise_XX_25519_ChaChaPoly_SHA256`
    /// (initiating Noise XX handshake automatically if no transport session is active, plus sealed
    /// X25519 courier fallback when courier consent is opted-in or mode is `emergency`).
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
        if text.trim().is_empty() {
            return Err(EngineError::EmptyMessage);
        }
        if text.len() > crate::session::MAX_TEXT_BYTES {
            return Err(EngineError::PayloadTooLarge);
        }
        let norm_peer = validate_mesh_peer_hex(peer_fingerprint)?;
        self.send_private_cleartext_internal(
            store,
            account_id,
            &norm_peer,
            MeshApplicationCleartext {
                client_id: client_id.to_owned(),
                kind: "text".into(),
                text: text.to_owned(),
                target_id: None,
                reply_to: reply_to.map(str::to_owned),
                expires_at_ms,
                attachment: None,
            },
            None,
        )
    }

    /// Sends an authenticated control mutation (`reaction`, `edit`, `redact`, or ephemeral
    /// `call_signal`) over a private `RelayMesh v1` `Noise_XX` session without writing a visible
    /// chat message to SQLite.
    pub fn send_private_mutation(
        &self,
        store: &ClientStore,
        account_id: &str,
        peer_fingerprint: &str,
        kind: &str,
        target_id: &str,
        text: &str,
    ) -> Result<Vec<Vec<u8>>, EngineError> {
        let norm_peer = validate_mesh_peer_hex(peer_fingerprint)?;
        let peer_fingerprint = norm_peer.as_str();
        let (noise_sk, fp, noise_pub_b64, _, sign_pub_b64, name) =
            Self::local_identity_material(store, account_id)?;
        let peer_record =
            Self::ensure_peer_not_quarantined_or_blocked(store, account_id, peer_fingerprint)?;
        let mut_id = Uuid::new_v4().to_string();
        let cleartext = MeshApplicationCleartext {
            client_id: mut_id.clone(),
            kind: kind.to_owned(),
            text: text.to_owned(),
            target_id: (!target_id.is_empty()).then(|| target_id.to_owned()),
            reply_to: None,
            expires_at_ms: None,
            attachment: None,
        };
        validate_mesh_application_cleartext(&cleartext)?;
        let ts = now_ms();
        let mut packets_out = Vec::new();
        let session_key = (account_id.to_owned(), peer_fingerprint.to_owned());
        let (maybe_transport_cipher, already_handshaking): (Option<Vec<u8>>, bool) = {
            let mut guard = self.state.lock().map_err(|_| EngineError::SessionClosed)?;
            let exhausted = matches!(
                guard.sessions.get(&session_key),
                Some(PeerNoiseState::Transport { msg_count, .. })
                    if *msg_count >= MAX_NOISE_SESSION_MESSAGES
            );
            if exhausted {
                guard.sessions.remove(&session_key);
            }
            match guard.sessions.get_mut(&session_key) {
                Some(PeerNoiseState::Transport {
                    tp: transport,
                    msg_count,
                }) => {
                    let plain = Zeroizing::new(
                        serde_json::to_vec(&(mut_id.clone(), cleartext.clone()))
                            .map_err(|_| EngineError::CryptoFailure)?,
                    );
                    let mut out_buf = vec![0u8; plain.len() + 64];
                    let len = transport
                        .write_message(&plain, &mut out_buf)
                        .map_err(|_| EngineError::CryptoFailure)?;
                    *msg_count = msg_count.saturating_add(1);
                    out_buf.truncate(len);
                    (Some(out_buf), false)
                }
                Some(PeerNoiseState::InitiatorStage1 { started_at_ms, .. }) => {
                    let fresh = ts.saturating_sub(*started_at_ms) < HANDSHAKE_TIMEOUT_MS;
                    push_bounded_peer_queue(
                        guard
                            .pending_private_cleartext
                            .entry(session_key.clone())
                            .or_default(),
                        (mut_id.clone(), cleartext.clone()),
                    );
                    (None, fresh)
                }
                None => {
                    push_bounded_peer_queue(
                        guard
                            .pending_private_cleartext
                            .entry(session_key.clone())
                            .or_default(),
                        (mut_id.clone(), cleartext.clone()),
                    );
                    (None, false)
                }
            }
        };
        if let Some(noise_cipher) = maybe_transport_cipher {
            let _ = store.mark_mesh_seen(account_id, "relaymesh", &fp, &mut_id, 600_000);
            let env = MeshWireEnvelope {
                magic: "RCM1".into(),
                version: 1,
                plane: "relaymesh".into(),
                kind: "noise_msg".into(),
                envelope_id: mut_id,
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
            let (pkt, _) = self.encode_and_fragment(&env)?;
            packets_out.push(pkt);
        } else {
            if !already_handshaking {
                let builder = snow::Builder::new(
                    NOISE_PATTERN
                        .parse()
                        .map_err(|_| EngineError::CryptoFailure)?,
                );
                let mut initiator = builder
                    .local_private_key(noise_sk.as_ref())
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
                    if guard.sessions.len() >= MAX_NOISE_SESSIONS
                        && !guard.sessions.contains_key(&session_key)
                        && let Some(evict_k) = guard.sessions.keys().next().cloned()
                    {
                        guard.sessions.remove(&evict_k);
                    }
                    guard.sessions.insert(
                        session_key,
                        PeerNoiseState::InitiatorStage1 {
                            state: Box::new(initiator),
                            started_at_ms: ts,
                        },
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
                let (pkt, _) = self.encode_and_fragment(&env)?;
                packets_out.push(pkt);
            }
            if self.is_courier_enabled(store, account_id)
                && let Some(ref peer) = peer_record
                && let Some(peer_noise_pub) = parse_peer_noise_pub(&peer.external_id)
            {
                let courier_plain = Zeroizing::new(
                    serde_json::to_vec(&(mut_id.clone(), cleartext))
                        .map_err(|_| EngineError::CryptoFailure)?,
                );
                let sealed =
                    seal_courier_box(&noise_sk, &peer_noise_pub, peer_fingerprint, &courier_plain)?;
                let courier_env = MeshWireEnvelope {
                    magic: "RCM1".into(),
                    version: 1,
                    plane: "relaymesh".into(),
                    kind: "courier".into(),
                    envelope_id: mut_id.clone(),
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
                let (courier_pkt, _) = self.encode_and_fragment(&courier_env)?;
                let routing_tag = &sha256_bytes(peer_fingerprint.as_bytes())[..8];
                let _ = store.store_mesh_courier(
                    account_id,
                    "relaymesh",
                    &mut_id,
                    routing_tag,
                    &courier_pkt,
                    4,
                    3_600_000,
                );
                packets_out.push(courier_pkt);
            }
        }
        Ok(packets_out)
    }

    /// Sends an Ed25519-signed control mutation (`reaction`, `edit`, or `redact`) to a public
    /// `RelayMesh v1` channel (`channel:<name>`).
    pub fn send_public_mutation(
        &self,
        store: &ClientStore,
        account_id: &str,
        channel: &str,
        kind: &str,
        target_id: &str,
        text: &str,
    ) -> Result<(Vec<u8>, Vec<Vec<u8>>), EngineError> {
        let channel = sanitize_mesh_channel_name(channel)?;
        let (_, fp, noise_pub_b64, sign_sk, sign_pub_b64, name) =
            Self::local_identity_material(store, account_id)?;
        let env_id = Uuid::new_v4().to_string();
        let cleartext = MeshApplicationCleartext {
            client_id: env_id.clone(),
            kind: kind.to_owned(),
            text: text.to_owned(),
            target_id: Some(target_id.to_owned()),
            reply_to: None,
            expires_at_ms: None,
            attachment: None,
        };
        validate_mesh_application_cleartext(&cleartext)?;
        let payload_bytes =
            serde_json::to_vec(&cleartext).map_err(|_| EngineError::CryptoFailure)?;
        let payload_b64 = BASE64_STD.encode(&payload_bytes);
        let ts = now_ms();
        let sig_input = format!("public:{env_id}:{fp}:{channel}:{ts}:{payload_b64}");
        let sig = sign_ed25519_detached(&sign_sk, sig_input.as_bytes());
        let _ = store.mark_mesh_seen(account_id, "relaymesh", &fp, &env_id, 600_000);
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
        self.encode_and_fragment(&env)
    }

    /// Sends an offline small file or push-to-talk voice note (`<= 48 KiB`) encrypted end-to-end
    /// over `Noise_XX_25519_ChaChaPoly_SHA256` and fragmented across up to 512 GATT frames.
    #[allow(clippy::too_many_arguments)]
    pub fn send_private_attachment(
        &self,
        store: &ClientStore,
        account_id: &str,
        peer_fingerprint: &str,
        client_id: &str,
        caption: Option<&str>,
        file_name: &str,
        mime_type: &str,
        plaintext_bytes: &[u8],
        duration_ms: Option<u64>,
        reply_to: Option<&str>,
        expires_at_ms: Option<u64>,
    ) -> Result<(MessageViewDto, Vec<Vec<u8>>), EngineError> {
        if plaintext_bytes.is_empty() || plaintext_bytes.len() > MAX_OFFLINE_ATTACHMENT_BYTES {
            return Err(EngineError::PayloadTooLarge);
        }
        let norm_peer = validate_mesh_peer_hex(peer_fingerprint)?;
        let sha_hex = sha256_hex(plaintext_bytes);
        let safe_mime =
            crate::media::infer_mime_type(std::path::Path::new(file_name), Some(mime_type));
        let msg_kind = message_kind_for_mime(&safe_mime);
        let inline = MeshInlineAttachment {
            file_name: file_name.to_owned(),
            mime_type: safe_mime,
            sha256_hex: sha_hex,
            data_b64: BASE64_STD.encode(plaintext_bytes),
            duration_ms,
        };
        let display_text = caption
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .unwrap_or(file_name)
            .to_owned();
        self.send_private_cleartext_internal(
            store,
            account_id,
            &norm_peer,
            MeshApplicationCleartext {
                client_id: client_id.to_owned(),
                kind: msg_kind.to_owned(),
                text: display_text,
                target_id: None,
                reply_to: reply_to.map(str::to_owned),
                expires_at_ms,
                attachment: Some(inline),
            },
            Some(plaintext_bytes),
        )
    }

    /// Builds an E2EE live audio/video call frame (`RCM1` `0x0A` `call_frame`) addressed to
    /// `target_fingerprint` for zero-internet offline `RelayMesh` voice calls.
    pub fn build_encrypted_call_frame(
        &self,
        store: &ClientStore,
        account_id: &str,
        target_fingerprint: &str,
        call_id: &str,
        cipher_b64: &str,
    ) -> Result<(Vec<u8>, Vec<Vec<u8>>), EngineError> {
        let target_fp = validate_mesh_peer_hex(target_fingerprint)?;
        if call_id.trim().is_empty()
            || call_id.len() > 128
            || call_id.chars().any(char::is_control)
            || cipher_b64.trim().is_empty()
            || cipher_b64.len() > 96 * 1024
        {
            return Err(EngineError::InvalidRequest);
        }
        let (_, fp, noise_pub_b64, sign_sk, sign_pub_b64, name) =
            Self::local_identity_material(store, account_id)?;
        let env_id = Uuid::new_v4().to_string();
        let ts = now_ms();
        let sig_input = format!("call_frame:{env_id}:{fp}:{call_id}:{ts}:{cipher_b64}");
        let sig = sign_ed25519_detached(&sign_sk, sig_input.as_bytes());
        let env = MeshWireEnvelope {
            magic: "RCM1".into(),
            version: 1,
            plane: "relaymesh".into(),
            kind: "call_frame".into(),
            envelope_id: env_id,
            sender_fingerprint: fp,
            sender_noise_pub_b64: noise_pub_b64,
            sender_sign_pub_b64: sign_pub_b64,
            sender_name: name,
            target_fingerprint: Some(target_fp),
            channel: call_id.to_owned(),
            hop_ttl: DEFAULT_MESH_HOPS,
            created_at_ms: ts,
            payload_b64: cipher_b64.to_owned(),
            signature_b64: Some(BASE64_STD.encode(sig)),
        };
        self.encode_and_fragment(&env)
    }

    /// Sends an authenticated Noise `read` receipt for a message received over `relaymesh`.
    pub fn send_read_receipt(
        &self,
        store: &ClientStore,
        account_id: &str,
        peer_fingerprint: &str,
        message_id: &str,
    ) -> Result<Option<Vec<u8>>, EngineError> {
        let norm_peer = validate_mesh_peer_hex(peer_fingerprint)?;
        if message_id.trim().is_empty()
            || message_id.len() > 128
            || message_id.chars().any(char::is_control)
        {
            return Err(EngineError::InvalidRequest);
        }
        let (_, fp, noise_pub_b64, _, sign_pub_b64, name) =
            Self::local_identity_material(store, account_id)?;
        let session_key = (account_id.to_owned(), norm_peer.clone());
        let maybe_cipher = {
            let mut guard = self.state.lock().map_err(|_| EngineError::SessionClosed)?;
            if let Some(PeerNoiseState::Transport { tp, msg_count }) =
                guard.sessions.get_mut(&session_key)
                && *msg_count < MAX_NOISE_SESSION_MESSAGES
            {
                let mut buf = vec![0u8; message_id.len() + 64];
                let n = tp
                    .write_message(message_id.as_bytes(), &mut buf)
                    .map_err(|_| EngineError::CryptoFailure)?;
                *msg_count = msg_count.saturating_add(1);
                buf.truncate(n);
                Some(buf)
            } else {
                None
            }
        };
        let Some(cipher) = maybe_cipher else {
            return Ok(None);
        };
        let env = MeshWireEnvelope {
            magic: "RCM1".into(),
            version: 1,
            plane: "relaymesh".into(),
            kind: "noise_read".into(),
            envelope_id: Uuid::new_v4().to_string(),
            sender_fingerprint: fp,
            sender_noise_pub_b64: noise_pub_b64,
            sender_sign_pub_b64: sign_pub_b64,
            sender_name: name,
            target_fingerprint: Some(norm_peer),
            channel: "direct".into(),
            hop_ttl: DEFAULT_MESH_HOPS,
            created_at_ms: now_ms(),
            payload_b64: BASE64_STD.encode(cipher),
            signature_b64: None,
        };
        let (raw, _) = self.encode_and_fragment(&env)?;
        Ok(Some(raw))
    }

    fn send_private_cleartext_internal(
        &self,
        store: &ClientStore,
        account_id: &str,
        peer_fingerprint: &str,
        cleartext: MeshApplicationCleartext,
        raw_attachment_bytes: Option<&[u8]>,
    ) -> Result<(MessageViewDto, Vec<Vec<u8>>), EngineError> {
        let (noise_sk, fp, noise_pub_b64, _, sign_pub_b64, name) =
            Self::local_identity_material(store, account_id)?;
        // Self-conversation ("Saved Messages" / File Transfer Assistant) on local-only
        // accounts: preserve the conversation title and persist locally without queuing
        // or broadcasting Noise handshakes to ourselves over BLE/UDP.
        if peer_fingerprint == fp {
            let existing_title = store
                .list_conversations(account_id, true)
                .ok()
                .and_then(|list| {
                    list.into_iter()
                        .find(|c| c.plane == "relaymesh" && c.external_id == peer_fingerprint)
                        .map(|c| c.title)
                })
                .filter(|t| !t.trim().is_empty())
                .unwrap_or_else(|| "Saved Messages".into());
            let conv = store.upsert_conversation(
                account_id,
                "relaymesh",
                peer_fingerprint,
                "noise",
                "direct",
                "private",
                &existing_title,
            )?;
            let ts = now_ms();
            let mut msg = store.insert_or_get_message(
                account_id,
                "relaymesh",
                &conv.conversation_id,
                None,
                Some(&cleartext.client_id),
                &fp,
                &cleartext.kind,
                Some(&MessageBodyEnvelope {
                    text: cleartext.text.clone(),
                    reply_to: cleartext.reply_to.clone(),
                    reactions: Default::default(),
                    edited: false,
                }),
                "available",
                cleartext.reply_to.as_deref(),
                ts,
                cleartext.expires_at_ms,
                "delivered",
            )?;
            if let (Some(inline), Some(raw_bytes)) = (&cleartext.attachment, raw_attachment_bytes)
                && msg.attachments.is_empty()
            {
                persist_mesh_inline_attachment(
                    store,
                    account_id,
                    &msg.message_id,
                    inline,
                    raw_bytes,
                )?;
                msg = store.get_message(account_id, &msg.message_id)?;
            }
            return Ok((msg, Vec::new()));
        }

        let peer_record =
            Self::ensure_peer_not_quarantined_or_blocked(store, account_id, peer_fingerprint)?;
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
        let mut msg = store.insert_or_get_message(
            account_id,
            "relaymesh",
            &conv.conversation_id,
            None,
            Some(&cleartext.client_id),
            &fp,
            &cleartext.kind,
            Some(&MessageBodyEnvelope {
                text: cleartext.text.clone(),
                reply_to: cleartext.reply_to.clone(),
                reactions: Default::default(),
                edited: false,
            }),
            "available",
            cleartext.reply_to.as_deref(),
            ts,
            cleartext.expires_at_ms,
            "carried",
        )?;
        if let (Some(inline), Some(raw_bytes)) = (&cleartext.attachment, raw_attachment_bytes)
            && msg.attachments.is_empty()
        {
            persist_mesh_inline_attachment(store, account_id, &msg.message_id, inline, raw_bytes)?;
            msg = store.get_message(account_id, &msg.message_id)?;
        }

        let mut packets_out = Vec::new();
        let session_key = (account_id.to_owned(), peer_fingerprint.to_owned());
        let (maybe_transport_cipher, already_handshaking): (Option<Vec<u8>>, bool) = {
            let mut guard = self.state.lock().map_err(|_| EngineError::SessionClosed)?;
            let exhausted = matches!(
                guard.sessions.get(&session_key),
                Some(PeerNoiseState::Transport { msg_count, .. })
                    if *msg_count >= MAX_NOISE_SESSION_MESSAGES
            );
            if exhausted {
                guard.sessions.remove(&session_key);
            }
            match guard.sessions.get_mut(&session_key) {
                Some(PeerNoiseState::Transport {
                    tp: transport,
                    msg_count,
                }) => {
                    let plain = Zeroizing::new(
                        serde_json::to_vec(&(msg.message_id.clone(), cleartext.clone()))
                            .map_err(|_| EngineError::CryptoFailure)?,
                    );
                    let mut out_buf = vec![0u8; plain.len() + 64];
                    let len = transport
                        .write_message(&plain, &mut out_buf)
                        .map_err(|_| EngineError::CryptoFailure)?;
                    *msg_count = msg_count.saturating_add(1);
                    out_buf.truncate(len);
                    (Some(out_buf), false)
                }
                Some(PeerNoiseState::InitiatorStage1 { started_at_ms, .. }) => {
                    let fresh = ts.saturating_sub(*started_at_ms) < HANDSHAKE_TIMEOUT_MS;
                    push_bounded_peer_queue(
                        guard
                            .pending_private_cleartext
                            .entry(session_key.clone())
                            .or_default(),
                        (msg.message_id.clone(), cleartext.clone()),
                    );
                    (None, fresh)
                }
                None => {
                    push_bounded_peer_queue(
                        guard
                            .pending_private_cleartext
                            .entry(session_key.clone())
                            .or_default(),
                        (msg.message_id.clone(), cleartext.clone()),
                    );
                    (None, false)
                }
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
            let (pkt, _) = self.encode_and_fragment(&env)?;
            packets_out.push(pkt);
        } else {
            if !already_handshaking {
                let builder = snow::Builder::new(
                    NOISE_PATTERN
                        .parse()
                        .map_err(|_| EngineError::CryptoFailure)?,
                );
                let mut initiator = builder
                    .local_private_key(noise_sk.as_ref())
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
                    if guard.sessions.len() >= MAX_NOISE_SESSIONS
                        && !guard.sessions.contains_key(&session_key)
                        && let Some(evict_k) = guard.sessions.keys().next().cloned()
                    {
                        guard.sessions.remove(&evict_k);
                    }
                    guard.sessions.insert(
                        session_key,
                        PeerNoiseState::InitiatorStage1 {
                            state: Box::new(initiator),
                            started_at_ms: ts,
                        },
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
                let (pkt, _) = self.encode_and_fragment(&env)?;
                packets_out.push(pkt);
            }

            // Enqueue encrypted store-and-forward courier only when peer key is known and courier is opted in!
            if self.is_courier_enabled(store, account_id)
                && let Some(ref peer) = peer_record
                && let Some(peer_noise_pub) = parse_peer_noise_pub(&peer.external_id)
            {
                let courier_plain = Zeroizing::new(
                    serde_json::to_vec(&(msg.message_id.clone(), cleartext))
                        .map_err(|_| EngineError::CryptoFailure)?,
                );
                let sealed =
                    seal_courier_box(&noise_sk, &peer_noise_pub, peer_fingerprint, &courier_plain)?;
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
                let (courier_pkt, _) = self.encode_and_fragment(&courier_env)?;
                let routing_tag = &sha256_bytes(peer_fingerprint.as_bytes())[..8];
                let _ = store.store_mesh_courier(
                    account_id,
                    "relaymesh",
                    &msg.message_id,
                    routing_tag,
                    &courier_pkt,
                    4,
                    3_600_000,
                );
                packets_out.push(courier_pkt);
            }
        }
        Ok((msg, packets_out))
    }

    /// Processes a complete reassembled packet (`RCM1` 100-byte binary + CBOR, raw CBOR,
    /// authentic `BitChat v1` binary TLV packet, or compact `BCM1` frame).
    pub fn ingest_packet(
        &self,
        store: &ClientStore,
        account_id: &str,
        packet: &[u8],
    ) -> Result<MeshIngestOutcome, EngineError> {
        if packet.is_empty() || packet.len() > MAX_REASSEMBLED_PACKET_BYTES {
            return Err(EngineError::PayloadTooLarge);
        }
        if packet.first() == Some(&BITCHAT_WIRE_VERSION_V1)
            && let Ok(bc_pkt) = BitchatWirePacket::decode(packet)
        {
            return self.ingest_bitchat_v1_packet(store, account_id, bc_pkt);
        }
        if packet.len() >= 117
            && packet.len() <= BITCHAT_MAX_FRAME_BYTES
            && &packet[0..4] == BITCHAT_MAGIC
        {
            return self.ingest_bitchat_bcm1_packet(store, account_id, packet);
        }
        let (mut env, cbor_slice) =
            if packet.len() >= RELAYMESH_BINARY_HEADER_LEN && &packet[0..4] == RELAYMESH_MAGIC {
                let (hdr, inner_cbor) = Rcm1BinaryHeader::decode_with_payload(packet)?;
                if hdr.expires_at_ms > 0 && hdr.expires_at_ms < now_ms() {
                    return Ok(MeshIngestOutcome::DuplicateOrIgnored);
                }
                let mut decoded: MeshWireEnvelope =
                    ciborium::from_reader(inner_cbor).map_err(|_| EngineError::InvalidRequest)?;
                decoded.hop_ttl = hdr.hops_remaining.min(MAX_MESH_HOPS);
                (decoded, inner_cbor)
            } else {
                let mut decoded: MeshWireEnvelope =
                    ciborium::from_reader(packet).map_err(|_| EngineError::InvalidRequest)?;
                decoded.hop_ttl = decoded.hop_ttl.min(MAX_MESH_HOPS);
                (decoded, packet)
            };
        let _ = cbor_slice;
        validate_mesh_wire_envelope(&mut env)?;
        let (noise_sk, our_fp, our_noise_pub_b64, _, our_sign_pub_b64, our_name) =
            Self::local_identity_material(store, account_id)?;
        if env.sender_fingerprint == our_fp {
            return Ok(MeshIngestOutcome::DuplicateOrIgnored);
        }

        // Verify sender's claimed Noise static public key hashes to `sender_fingerprint`
        let sender_noise_pub = BASE64_STD
            .decode(&env.sender_noise_pub_b64)
            .map_err(|_| EngineError::InvalidRequest)?;
        if sender_noise_pub.len() != 32
            || sender_noise_pub.iter().all(|&b| b == 0)
            || sha256_hex(&sender_noise_pub) != env.sender_fingerprint
        {
            return Err(EngineError::CryptoFailure);
        }
        let sender_sign_pub = BASE64_STD
            .decode(&env.sender_sign_pub_b64)
            .map_err(|_| EngineError::InvalidRequest)?;
        if sender_sign_pub.len() != 32 {
            return Err(EngineError::InvalidRequest);
        }
        let mut sender_sign_pk = [0u8; 32];
        sender_sign_pk.copy_from_slice(&sender_sign_pub);
        let _ =
            VerifyingKey::from_bytes(&sender_sign_pk).map_err(|_| EngineError::CryptoFailure)?;

        let peer_ext = format!(
            "mesh:{}:{}",
            env.sender_noise_pub_b64, env.sender_sign_pub_b64
        );
        if store.is_peer_blocked(account_id, "relaymesh", &peer_ext)
            || store.is_peer_blocked(account_id, "relaymesh", &env.sender_fingerprint)
        {
            return Ok(MeshIngestOutcome::DuplicateOrIgnored);
        }

        // Fast read-only dedup check BEFORE mutating `mesh_seen` or `peers`
        if store.has_mesh_seen(
            account_id,
            "relaymesh",
            &env.sender_fingerprint,
            &env.envelope_id,
        ) {
            return Ok(MeshIngestOutcome::DuplicateOrIgnored);
        }

        if let Some(ref target_fp) = env.target_fingerprint
            && target_fp != &our_fp
        {
            if !store.mark_mesh_seen(
                account_id,
                "relaymesh",
                &env.sender_fingerprint,
                &env.envelope_id,
                600_000,
            )? {
                return Ok(MeshIngestOutcome::DuplicateOrIgnored);
            }
            let mut relay_packets = Vec::new();
            if env.hop_ttl > 1 && env.kind != "announce" {
                env.hop_ttl -= 1;
                let (forwarded_pkt, _) = self.encode_and_fragment(&env)?;
                relay_packets.push(forwarded_pkt);
            }
            if env.kind == "courier"
                && packet.len() <= 16_384
                && self.is_courier_enabled(store, account_id)
            {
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
                let now = now_ms();
                if !is_fresh_live_mesh_timestamp(env.created_at_ms, now) {
                    return Err(EngineError::InvalidRequest);
                }
                let sig_b64 = env
                    .signature_b64
                    .as_ref()
                    .ok_or(EngineError::CryptoFailure)?;
                let sig = BASE64_STD
                    .decode(sig_b64)
                    .map_err(|_| EngineError::InvalidRequest)?;
                let sig_input = format!(
                    "announce:{}:{}:{}:{}",
                    env.envelope_id,
                    env.sender_fingerprint,
                    env.sender_noise_pub_b64,
                    env.created_at_ms
                );
                verify_ed25519_detached(&sender_sign_pk, sig_input.as_bytes(), &sig)?;
                if !store.mark_mesh_seen(
                    account_id,
                    "relaymesh",
                    &env.sender_fingerprint,
                    &env.envelope_id,
                    600_000,
                )? {
                    return Ok(MeshIngestOutcome::DuplicateOrIgnored);
                }
                let (peer, identity_changed) = store.upsert_mesh_peer_checked(
                    account_id,
                    "relaymesh",
                    &peer_ext,
                    &env.sender_fingerprint,
                    env.sender_name.as_deref(),
                )?;
                let mut relay_frames = Vec::new();
                if !identity_changed {
                    let routing_tag = &sha256_bytes(env.sender_fingerprint.as_bytes())[..8];
                    if let Ok(due_couriers) = store.take_courier_payloads_for_routing_tag(
                        account_id,
                        "relaymesh",
                        routing_tag,
                    ) {
                        for c_pkt in due_couriers {
                            let seq = self.next_seq();
                            if let Ok(frames) =
                                Self::fragment_gatt_packet(&c_pkt, seq, DEFAULT_GATT_MTU_PAYLOAD)
                                && let Ok(mut guard) = self.state.lock()
                            {
                                extend_bounded_gatt_queue(&mut guard.outbound_gatt_queue, &frames);
                            }
                            relay_frames.push(c_pkt);
                        }
                    }
                }
                Ok(MeshIngestOutcome::PeerDiscovered {
                    peer,
                    identity_changed,
                    relay_frames,
                })
            }
            "public_msg" => {
                let safe_channel = sanitize_mesh_channel_name(&env.channel)?.to_owned();
                let sig_b64 = env
                    .signature_b64
                    .as_ref()
                    .ok_or(EngineError::CryptoFailure)?;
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
                verify_ed25519_detached(&sender_sign_pk, sig_input.as_bytes(), &sig)?;
                if store.is_peer_identity_changed(account_id, "relaymesh", &env.sender_fingerprint)
                {
                    return Err(EngineError::IdentityChanged);
                }
                let (_, identity_changed) = store.upsert_mesh_peer_checked(
                    account_id,
                    "relaymesh",
                    &peer_ext,
                    &env.sender_fingerprint,
                    env.sender_name.as_deref(),
                )?;
                if identity_changed {
                    return Err(EngineError::IdentityChanged);
                }
                if !store.mark_mesh_seen(
                    account_id,
                    "relaymesh",
                    &env.sender_fingerprint,
                    &env.envelope_id,
                    600_000,
                )? {
                    return Ok(MeshIngestOutcome::DuplicateOrIgnored);
                }
                let mut relay_packets = Vec::new();
                if env.hop_ttl > 1 {
                    let mut fwd = env.clone();
                    fwd.hop_ttl -= 1;
                    let (forwarded_pkt, _) = self.encode_and_fragment(&fwd)?;
                    relay_packets.push(forwarded_pkt);
                }
                let raw = BASE64_STD
                    .decode(&env.payload_b64)
                    .map_err(|_| EngineError::InvalidRequest)?;
                let cleartext: MeshApplicationCleartext =
                    serde_json::from_slice(&raw).map_err(|_| EngineError::InvalidRequest)?;
                validate_mesh_application_cleartext(&cleartext)?;
                let conv = store.upsert_conversation(
                    account_id,
                    "relaymesh",
                    &format!("channel:{safe_channel}"),
                    "public",
                    "channel",
                    "public",
                    &format!("#{safe_channel}"),
                )?;
                if matches!(cleartext.kind.as_str(), "reaction" | "edit" | "redact") {
                    let target = cleartext
                        .target_id
                        .as_deref()
                        .or(cleartext.reply_to.as_deref())
                        .unwrap_or("");
                    let mutated = match cleartext.kind.as_str() {
                        "reaction" if !target.is_empty() && !cleartext.text.is_empty() => store
                            .apply_reaction(
                                account_id,
                                &conv.conversation_id,
                                target,
                                &env.sender_fingerprint,
                                &cleartext.text,
                            )?,
                        "edit" if !target.is_empty() => store
                            .edit_message(
                                account_id,
                                &conv.conversation_id,
                                target,
                                &env.sender_fingerprint,
                                &cleartext.text,
                            )
                            .ok(),
                        "redact" if !target.is_empty() => store
                            .redact_message(
                                account_id,
                                &conv.conversation_id,
                                target,
                                &env.sender_fingerprint,
                            )
                            .ok(),
                        _ => None,
                    };
                    return match mutated {
                        Some(message) => Ok(MeshIngestOutcome::MutationApplied {
                            message,
                            relay_frames: relay_packets,
                        }),
                        None => Ok(MeshIngestOutcome::ForwardedOnly {
                            relay_frames: relay_packets,
                        }),
                    };
                }
                let msg = store.insert_or_get_message(
                    account_id,
                    "relaymesh",
                    &conv.conversation_id,
                    Some(&env.envelope_id),
                    Some(&cleartext.client_id),
                    &env.sender_fingerprint,
                    &cleartext.kind,
                    Some(&MessageBodyEnvelope {
                        text: cleartext.text,
                        reply_to: cleartext.reply_to.clone(),
                        reactions: Default::default(),
                        edited: false,
                    }),
                    "available",
                    cleartext.reply_to.as_deref(),
                    clamp_mesh_message_timestamp(env.created_at_ms, now_ms()),
                    cleartext.expires_at_ms,
                    "delivered",
                )?;
                Ok(MeshIngestOutcome::MessageReceived {
                    message: msg,
                    relay_frames: relay_packets,
                })
            }
            "noise_xx_1" => {
                if store.is_peer_identity_changed(account_id, "relaymesh", &env.sender_fingerprint)
                {
                    return Err(EngineError::IdentityChanged);
                }
                let msg1 = BASE64_STD
                    .decode(&env.payload_b64)
                    .map_err(|_| EngineError::InvalidRequest)?;
                let builder = snow::Builder::new(
                    NOISE_PATTERN
                        .parse()
                        .map_err(|_| EngineError::CryptoFailure)?,
                );
                let mut responder = builder
                    .local_private_key(noise_sk.as_ref())
                    .map_err(|_| EngineError::CryptoFailure)?
                    .build_responder()
                    .map_err(|_| EngineError::CryptoFailure)?;
                let mut tmp = [0u8; 128];
                responder
                    .read_message(&msg1, &mut tmp)
                    .map_err(|_| EngineError::CryptoFailure)?;
                if !store.mark_mesh_seen(
                    account_id,
                    "relaymesh",
                    &env.sender_fingerprint,
                    &env.envelope_id,
                    600_000,
                )? {
                    return Ok(MeshIngestOutcome::DuplicateOrIgnored);
                }
                let mut msg2 = vec![0u8; 256];
                let len = responder
                    .write_message(&[], &mut msg2)
                    .map_err(|_| EngineError::CryptoFailure)?;
                msg2.truncate(len);
                {
                    let now = now_ms();
                    let mut guard = self.state.lock().map_err(|_| EngineError::SessionClosed)?;
                    guard
                        .pending_responders
                        .retain(|_, (_, ts)| now.saturating_sub(*ts) < HANDSHAKE_TIMEOUT_MS);
                    let rkey = (account_id.to_owned(), env.sender_fingerprint.clone());
                    if guard.pending_responders.len() >= MAX_PENDING_RESPONDERS
                        && !guard.pending_responders.contains_key(&rkey)
                        && let Some(oldest_k) = guard
                            .pending_responders
                            .iter()
                            .min_by_key(|(_, (_, ts))| *ts)
                            .map(|(k, _)| k.clone())
                    {
                        guard.pending_responders.remove(&oldest_k);
                    }
                    // Stage in `pending_responders` so an unauthenticated `noise_xx_1` can NEVER
                    // clobber an active authenticated `Transport` session or simultaneous outbound
                    // `InitiatorStage1` ("glare")!
                    guard
                        .pending_responders
                        .insert(rkey, (Box::new(responder), now));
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
                let (pkt, _) = self.encode_and_fragment(&reply_env)?;
                Ok(MeshIngestOutcome::HandshakeProgress {
                    peer_fingerprint: env.sender_fingerprint,
                    outbound_frames: vec![pkt],
                })
            }
            "noise_xx_2" => {
                if store.is_peer_identity_changed(account_id, "relaymesh", &env.sender_fingerprint)
                {
                    return Err(EngineError::IdentityChanged);
                }
                let msg2 = BASE64_STD
                    .decode(&env.payload_b64)
                    .map_err(|_| EngineError::InvalidRequest)?;
                if !(96..=256).contains(&msg2.len()) {
                    return Err(EngineError::InvalidRequest);
                }
                let session_key = (account_id.to_owned(), env.sender_fingerprint.clone());
                let mut outbound = Vec::new();
                let queued: Vec<(String, MeshApplicationCleartext)>;
                let msg3 = {
                    let mut guard = self.state.lock().map_err(|_| EngineError::SessionClosed)?;
                    let Some(PeerNoiseState::InitiatorStage1 { state: mut hs, .. }) =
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
                    let remote_s = hs.get_remote_static().ok_or(EngineError::CryptoFailure)?;
                    if sha256_hex(remote_s) != env.sender_fingerprint {
                        return Err(EngineError::CryptoFailure);
                    }
                    let transport = hs
                        .into_transport_mode()
                        .map_err(|_| EngineError::CryptoFailure)?;
                    guard.pending_responders.remove(&session_key);
                    guard.sessions.insert(
                        session_key.clone(),
                        PeerNoiseState::new_transport(transport),
                    );
                    queued = guard
                        .pending_private_cleartext
                        .remove(&session_key)
                        .unwrap_or_default();
                    m3
                };
                let _ = store.mark_mesh_seen(
                    account_id,
                    "relaymesh",
                    &env.sender_fingerprint,
                    &env.envelope_id,
                    600_000,
                );
                let (_, identity_changed) = store.upsert_mesh_peer_checked(
                    account_id,
                    "relaymesh",
                    &peer_ext,
                    &env.sender_fingerprint,
                    env.sender_name.as_deref(),
                )?;
                if identity_changed {
                    if let Ok(mut guard) = self.state.lock() {
                        guard.sessions.remove(&session_key);
                    }
                    return Err(EngineError::IdentityChanged);
                }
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
                let (pkt3, _) = self.encode_and_fragment(&hs3_env)?;
                outbound.push(pkt3);

                for (mid, clear) in queued {
                    let cipher = {
                        let mut guard =
                            self.state.lock().map_err(|_| EngineError::SessionClosed)?;
                        if let Some(PeerNoiseState::Transport { tp, msg_count }) =
                            guard.sessions.get_mut(&session_key)
                        {
                            let plain = Zeroizing::new(
                                serde_json::to_vec(&(mid.clone(), clear))
                                    .map_err(|_| EngineError::CryptoFailure)?,
                            );
                            let mut buf = vec![0u8; plain.len() + 64];
                            let n = tp
                                .write_message(&plain, &mut buf)
                                .map_err(|_| EngineError::CryptoFailure)?;
                            *msg_count = msg_count.saturating_add(1);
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
                        let (app_pkt, _) = self.encode_and_fragment(&app_env)?;
                        outbound.push(app_pkt);
                    }
                }
                Ok(MeshIngestOutcome::HandshakeProgress {
                    peer_fingerprint: env.sender_fingerprint,
                    outbound_frames: outbound,
                })
            }
            "noise_xx_3" => {
                if store.is_peer_identity_changed(account_id, "relaymesh", &env.sender_fingerprint)
                {
                    return Err(EngineError::IdentityChanged);
                }
                let msg3 = BASE64_STD
                    .decode(&env.payload_b64)
                    .map_err(|_| EngineError::InvalidRequest)?;
                if !(64..=256).contains(&msg3.len()) {
                    return Err(EngineError::InvalidRequest);
                }
                let session_key = (account_id.to_owned(), env.sender_fingerprint.clone());
                let mut outbound = Vec::new();
                let queued: Vec<(String, MeshApplicationCleartext)>;
                {
                    let mut guard = self.state.lock().map_err(|_| EngineError::SessionClosed)?;
                    let Some((mut responder, _)) = guard.pending_responders.remove(&session_key)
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
                    if guard.sessions.len() >= MAX_NOISE_SESSIONS
                        && !guard.sessions.contains_key(&session_key)
                        && let Some(evict_k) = guard.sessions.keys().next().cloned()
                    {
                        guard.sessions.remove(&evict_k);
                    }
                    guard.sessions.insert(
                        session_key.clone(),
                        PeerNoiseState::new_transport(transport),
                    );
                    queued = guard
                        .pending_private_cleartext
                        .remove(&session_key)
                        .unwrap_or_default();
                }
                let _ = store.mark_mesh_seen(
                    account_id,
                    "relaymesh",
                    &env.sender_fingerprint,
                    &env.envelope_id,
                    600_000,
                );
                let (_, identity_changed) = store.upsert_mesh_peer_checked(
                    account_id,
                    "relaymesh",
                    &peer_ext,
                    &env.sender_fingerprint,
                    env.sender_name.as_deref(),
                )?;
                if identity_changed {
                    if let Ok(mut guard) = self.state.lock() {
                        guard.sessions.remove(&session_key);
                    }
                    return Err(EngineError::IdentityChanged);
                }
                for (mid, clear) in queued {
                    let cipher = {
                        let mut guard =
                            self.state.lock().map_err(|_| EngineError::SessionClosed)?;
                        if let Some(PeerNoiseState::Transport { tp, msg_count }) =
                            guard.sessions.get_mut(&session_key)
                        {
                            let plain = Zeroizing::new(
                                serde_json::to_vec(&(mid.clone(), clear))
                                    .map_err(|_| EngineError::CryptoFailure)?,
                            );
                            let mut buf = vec![0u8; plain.len() + 64];
                            let n = tp
                                .write_message(&plain, &mut buf)
                                .map_err(|_| EngineError::CryptoFailure)?;
                            *msg_count = msg_count.saturating_add(1);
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
                        let (app_pkt, _) = self.encode_and_fragment(&app_env)?;
                        outbound.push(app_pkt);
                    }
                }
                Ok(MeshIngestOutcome::HandshakeProgress {
                    peer_fingerprint: env.sender_fingerprint,
                    outbound_frames: outbound,
                })
            }
            "noise_msg" => {
                if store.is_peer_identity_changed(account_id, "relaymesh", &env.sender_fingerprint)
                {
                    return Err(EngineError::IdentityChanged);
                }
                let cipher = BASE64_STD
                    .decode(&env.payload_b64)
                    .map_err(|_| EngineError::InvalidRequest)?;
                let session_key = (account_id.to_owned(), env.sender_fingerprint.clone());
                let plain = {
                    let mut guard = self.state.lock().map_err(|_| EngineError::SessionClosed)?;
                    if matches!(
                        guard.sessions.get(&session_key),
                        Some(PeerNoiseState::Transport { msg_count, .. })
                            if *msg_count >= MAX_NOISE_SESSION_MESSAGES
                    ) {
                        guard.sessions.remove(&session_key);
                        return Err(EngineError::CryptoFailure);
                    }
                    let Some(PeerNoiseState::Transport { tp, msg_count }) =
                        guard.sessions.get_mut(&session_key)
                    else {
                        return Err(EngineError::CryptoFailure);
                    };
                    let mut out = Zeroizing::new(vec![0u8; cipher.len() + 64]);
                    let n = tp
                        .read_message(&cipher, &mut out)
                        .map_err(|_| EngineError::CryptoFailure)?;
                    *msg_count = msg_count.saturating_add(1);
                    out.truncate(n);
                    out
                };
                if !store.mark_mesh_seen(
                    account_id,
                    "relaymesh",
                    &env.sender_fingerprint,
                    &env.envelope_id,
                    600_000,
                )? {
                    return Ok(MeshIngestOutcome::DuplicateOrIgnored);
                }
                let (peer, identity_changed) = store.upsert_mesh_peer_checked(
                    account_id,
                    "relaymesh",
                    &peer_ext,
                    &env.sender_fingerprint,
                    env.sender_name.as_deref(),
                )?;
                if identity_changed {
                    return Err(EngineError::IdentityChanged);
                }
                let mut relay_packets = Vec::new();
                let (remote_msg_id, clear): (String, MeshApplicationCleartext) =
                    serde_json::from_slice(&plain).map_err(|_| EngineError::InvalidRequest)?;
                if remote_msg_id.trim().is_empty()
                    || remote_msg_id.len() > 128
                    || remote_msg_id.chars().any(char::is_control)
                {
                    return Err(EngineError::InvalidRequest);
                }
                validate_mesh_application_cleartext(&clear)?;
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
                if clear.kind == "call_signal"
                    || clear
                        .text
                        .trim()
                        .starts_with("__relaychat_call_signal_v1__:")
                {
                    return Ok(MeshIngestOutcome::CallSignalReceived {
                        conversation_id: conv.conversation_id,
                        sender_fingerprint: env.sender_fingerprint,
                        signal_text: clear.text,
                        relay_frames: relay_packets,
                    });
                }
                if matches!(clear.kind.as_str(), "reaction" | "edit" | "redact") {
                    let target = clear
                        .target_id
                        .as_deref()
                        .or(clear.reply_to.as_deref())
                        .unwrap_or("");
                    let mutated = match clear.kind.as_str() {
                        "reaction" if !target.is_empty() && !clear.text.is_empty() => store
                            .apply_reaction(
                                account_id,
                                &conv.conversation_id,
                                target,
                                &env.sender_fingerprint,
                                &clear.text,
                            )?,
                        "edit" if !target.is_empty() => store
                            .edit_message(
                                account_id,
                                &conv.conversation_id,
                                target,
                                &env.sender_fingerprint,
                                &clear.text,
                            )
                            .ok(),
                        "redact" if !target.is_empty() => store
                            .redact_message(
                                account_id,
                                &conv.conversation_id,
                                target,
                                &env.sender_fingerprint,
                            )
                            .ok(),
                        _ => None,
                    };
                    return match mutated {
                        Some(message) => Ok(MeshIngestOutcome::MutationApplied {
                            message,
                            relay_frames: relay_packets,
                        }),
                        None => Ok(MeshIngestOutcome::ForwardedOnly {
                            relay_frames: relay_packets,
                        }),
                    };
                }
                let mut msg = store.insert_or_get_message(
                    account_id,
                    "relaymesh",
                    &conv.conversation_id,
                    Some(&remote_msg_id),
                    Some(&clear.client_id),
                    &env.sender_fingerprint,
                    &clear.kind,
                    Some(&MessageBodyEnvelope {
                        text: clear.text,
                        reply_to: clear.reply_to.clone(),
                        reactions: Default::default(),
                        edited: false,
                    }),
                    "available",
                    clear.reply_to.as_deref(),
                    clamp_mesh_message_timestamp(env.created_at_ms, now_ms()),
                    clear.expires_at_ms,
                    "delivered",
                )?;
                if let Some(ref inline) = clear.attachment
                    && msg.attachments.is_empty()
                {
                    let raw_bytes = Zeroizing::new(
                        BASE64_STD
                            .decode(&inline.data_b64)
                            .map_err(|_| EngineError::InvalidRequest)?,
                    );
                    if raw_bytes.is_empty() || raw_bytes.len() > MAX_OFFLINE_ATTACHMENT_BYTES {
                        return Err(EngineError::PayloadTooLarge);
                    }
                    if sha256_hex(&raw_bytes) != inline.sha256_hex.to_ascii_lowercase() {
                        return Err(EngineError::CryptoFailure);
                    }
                    // Gate automatic inline attachment caching to accepted/verified peers
                    // so unverified nearby strangers cannot auto-trigger Skia/speaker playback (Round-3 #1).
                    if store.is_peer_accepted_contact(
                        account_id,
                        "relaymesh",
                        &env.sender_fingerprint,
                    ) {
                        persist_mesh_inline_attachment(
                            store,
                            account_id,
                            &msg.message_id,
                            inline,
                            &raw_bytes,
                        )?;
                        msg = store.get_message(account_id, &msg.message_id)?;
                    }
                }

                // Emit authenticated Noise delivery receipt back to sender!
                let ack_cipher = {
                    let mut guard = self.state.lock().map_err(|_| EngineError::SessionClosed)?;
                    if let Some(PeerNoiseState::Transport { tp, msg_count }) =
                        guard.sessions.get_mut(&session_key)
                        && *msg_count < MAX_NOISE_SESSION_MESSAGES
                    {
                        let mut buf = vec![0u8; remote_msg_id.len() + 64];
                        let n = tp
                            .write_message(remote_msg_id.as_bytes(), &mut buf)
                            .map_err(|_| EngineError::CryptoFailure)?;
                        *msg_count = msg_count.saturating_add(1);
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
                    let (ack_pkt, _) = self.encode_and_fragment(&ack_env)?;
                    relay_packets.push(ack_pkt);
                }
                Ok(MeshIngestOutcome::MessageReceived {
                    message: msg,
                    relay_frames: relay_packets,
                })
            }
            "noise_ack" | "noise_read" => {
                if store.is_peer_identity_changed(account_id, "relaymesh", &env.sender_fingerprint)
                {
                    return Err(EngineError::IdentityChanged);
                }
                let receipt_kind = if env.kind == "noise_read" {
                    "read"
                } else {
                    "delivered"
                };
                let cipher = BASE64_STD
                    .decode(&env.payload_b64)
                    .map_err(|_| EngineError::InvalidRequest)?;
                let session_key = (account_id.to_owned(), env.sender_fingerprint.clone());
                let acked_id = {
                    let mut guard = self.state.lock().map_err(|_| EngineError::SessionClosed)?;
                    if matches!(
                        guard.sessions.get(&session_key),
                        Some(PeerNoiseState::Transport { msg_count, .. })
                            if *msg_count >= MAX_NOISE_SESSION_MESSAGES
                    ) {
                        guard.sessions.remove(&session_key);
                        return Err(EngineError::CryptoFailure);
                    }
                    let Some(PeerNoiseState::Transport { tp, msg_count }) =
                        guard.sessions.get_mut(&session_key)
                    else {
                        return Err(EngineError::CryptoFailure);
                    };
                    let mut out = Zeroizing::new(vec![0u8; cipher.len() + 64]);
                    let n = tp
                        .read_message(&cipher, &mut out)
                        .map_err(|_| EngineError::CryptoFailure)?;
                    *msg_count = msg_count.saturating_add(1);
                    out.truncate(n);
                    std::str::from_utf8(&out)
                        .map_err(|_| EngineError::InvalidRequest)?
                        .to_owned()
                };
                if acked_id.trim().is_empty()
                    || acked_id.len() > 128
                    || acked_id.chars().any(char::is_control)
                {
                    return Err(EngineError::InvalidRequest);
                }
                if !store.mark_mesh_seen(
                    account_id,
                    "relaymesh",
                    &env.sender_fingerprint,
                    &env.envelope_id,
                    600_000,
                )? {
                    return Ok(MeshIngestOutcome::DuplicateOrIgnored);
                }
                let resolved_id = store
                    .record_receipt(
                        account_id,
                        "relaymesh",
                        &acked_id,
                        &env.sender_fingerprint,
                        receipt_kind,
                        "noise",
                    )?
                    .unwrap_or(acked_id);
                Ok(MeshIngestOutcome::AckReceived {
                    message_id: resolved_id,
                    peer_fingerprint: env.sender_fingerprint,
                    kind: receipt_kind.to_owned(),
                })
            }
            "courier" => {
                if store.is_peer_identity_changed(account_id, "relaymesh", &env.sender_fingerprint)
                {
                    return Err(EngineError::IdentityChanged);
                }
                let sealed = BASE64_STD
                    .decode(&env.payload_b64)
                    .map_err(|_| EngineError::InvalidRequest)?;
                let mut peer_pk = [0u8; 32];
                peer_pk.copy_from_slice(&sender_noise_pub);
                let plain =
                    Zeroizing::new(open_courier_box(&noise_sk, &peer_pk, &our_fp, &sealed)?);
                if !store.mark_mesh_seen(
                    account_id,
                    "relaymesh",
                    &env.sender_fingerprint,
                    &env.envelope_id,
                    600_000,
                )? {
                    return Ok(MeshIngestOutcome::DuplicateOrIgnored);
                }
                let (peer, identity_changed) = store.upsert_mesh_peer_checked(
                    account_id,
                    "relaymesh",
                    &peer_ext,
                    &env.sender_fingerprint,
                    env.sender_name.as_deref(),
                )?;
                if identity_changed {
                    return Err(EngineError::IdentityChanged);
                }
                let (remote_msg_id, clear): (String, MeshApplicationCleartext) =
                    serde_json::from_slice(&plain).map_err(|_| EngineError::InvalidRequest)?;
                if remote_msg_id.trim().is_empty()
                    || remote_msg_id.len() > 128
                    || remote_msg_id.chars().any(char::is_control)
                {
                    return Err(EngineError::InvalidRequest);
                }
                validate_mesh_application_cleartext(&clear)?;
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
                if clear.kind == "call_signal"
                    || clear
                        .text
                        .trim()
                        .starts_with("__relaychat_call_signal_v1__:")
                {
                    return Ok(MeshIngestOutcome::CallSignalReceived {
                        conversation_id: conv.conversation_id,
                        sender_fingerprint: env.sender_fingerprint,
                        signal_text: clear.text,
                        relay_frames: Vec::new(),
                    });
                }
                if matches!(clear.kind.as_str(), "reaction" | "edit" | "redact") {
                    let target = clear
                        .target_id
                        .as_deref()
                        .or(clear.reply_to.as_deref())
                        .unwrap_or("");
                    let mutated = match clear.kind.as_str() {
                        "reaction" if !target.is_empty() && !clear.text.is_empty() => store
                            .apply_reaction(
                                account_id,
                                &conv.conversation_id,
                                target,
                                &env.sender_fingerprint,
                                &clear.text,
                            )?,
                        "edit" if !target.is_empty() => store
                            .edit_message(
                                account_id,
                                &conv.conversation_id,
                                target,
                                &env.sender_fingerprint,
                                &clear.text,
                            )
                            .ok(),
                        "redact" if !target.is_empty() => store
                            .redact_message(
                                account_id,
                                &conv.conversation_id,
                                target,
                                &env.sender_fingerprint,
                            )
                            .ok(),
                        _ => None,
                    };
                    return match mutated {
                        Some(message) => Ok(MeshIngestOutcome::MutationApplied {
                            message,
                            relay_frames: Vec::new(),
                        }),
                        None => Ok(MeshIngestOutcome::DuplicateOrIgnored),
                    };
                }
                let mut msg = store.insert_or_get_message(
                    account_id,
                    "relaymesh",
                    &conv.conversation_id,
                    Some(&remote_msg_id),
                    Some(&clear.client_id),
                    &env.sender_fingerprint,
                    &clear.kind,
                    Some(&MessageBodyEnvelope {
                        text: clear.text,
                        reply_to: clear.reply_to.clone(),
                        reactions: Default::default(),
                        edited: false,
                    }),
                    "available",
                    clear.reply_to.as_deref(),
                    clamp_mesh_message_timestamp(env.created_at_ms, now_ms()),
                    clear.expires_at_ms,
                    "delivered",
                )?;
                if let Some(ref inline) = clear.attachment
                    && msg.attachments.is_empty()
                {
                    let raw_bytes = Zeroizing::new(
                        BASE64_STD
                            .decode(&inline.data_b64)
                            .map_err(|_| EngineError::InvalidRequest)?,
                    );
                    if raw_bytes.is_empty() || raw_bytes.len() > MAX_OFFLINE_ATTACHMENT_BYTES {
                        return Err(EngineError::PayloadTooLarge);
                    }
                    if sha256_hex(&raw_bytes) != inline.sha256_hex.to_ascii_lowercase() {
                        return Err(EngineError::CryptoFailure);
                    }
                    if store.is_peer_accepted_contact(
                        account_id,
                        "relaymesh",
                        &env.sender_fingerprint,
                    ) {
                        persist_mesh_inline_attachment(
                            store,
                            account_id,
                            &msg.message_id,
                            inline,
                            &raw_bytes,
                        )?;
                        msg = store.get_message(account_id, &msg.message_id)?;
                    }
                }
                Ok(MeshIngestOutcome::MessageReceived {
                    message: msg,
                    relay_frames: Vec::new(),
                })
            }
            "call_frame" => {
                if !is_fresh_live_mesh_timestamp(env.created_at_ms, now_ms()) {
                    return Err(EngineError::InvalidRequest);
                }
                let sig_b64 = env
                    .signature_b64
                    .as_ref()
                    .ok_or(EngineError::CryptoFailure)?;
                let sig = BASE64_STD
                    .decode(sig_b64)
                    .map_err(|_| EngineError::InvalidRequest)?;
                let sig_input = format!(
                    "call_frame:{}:{}:{}:{}:{}",
                    env.envelope_id,
                    env.sender_fingerprint,
                    env.channel,
                    env.created_at_ms,
                    env.payload_b64
                );
                verify_ed25519_detached(&sender_sign_pk, sig_input.as_bytes(), &sig)?;
                if store.is_peer_identity_changed(account_id, "relaymesh", &env.sender_fingerprint)
                {
                    return Err(EngineError::IdentityChanged);
                }
                let (_, identity_changed) = store.upsert_mesh_peer_checked(
                    account_id,
                    "relaymesh",
                    &peer_ext,
                    &env.sender_fingerprint,
                    env.sender_name.as_deref(),
                )?;
                if identity_changed {
                    return Err(EngineError::IdentityChanged);
                }
                if !store.mark_mesh_seen(
                    account_id,
                    "relaymesh",
                    &env.sender_fingerprint,
                    &env.envelope_id,
                    600_000,
                )? {
                    return Ok(MeshIngestOutcome::DuplicateOrIgnored);
                }
                let mut relay_packets = Vec::new();
                if env.target_fingerprint.is_none() && env.hop_ttl > 1 {
                    let mut fwd = env.clone();
                    fwd.hop_ttl -= 1;
                    let (forwarded_pkt, _) = self.encode_and_fragment(&fwd)?;
                    relay_packets.push(forwarded_pkt);
                }
                Ok(MeshIngestOutcome::CallFrameReceived {
                    call_id: env.channel,
                    sender_fingerprint: env.sender_fingerprint,
                    cipher_b64: env.payload_b64,
                    relay_frames: relay_packets,
                })
            }
            _ => Ok(MeshIngestOutcome::DuplicateOrIgnored),
        }
    }

    fn ingest_bitchat_v1_packet(
        &self,
        store: &ClientStore,
        account_id: &str,
        mut pkt: BitchatWirePacket,
    ) -> Result<MeshIngestOutcome, EngineError> {
        let (noise_sk, our_fp, _, _, _, _) = Self::local_identity_material(store, account_id)?;
        let our_noise_static = x25519_dalek::StaticSecret::from(*noise_sk);
        let our_noise_pub = *x25519_dalek::PublicKey::from(&our_noise_static).as_bytes();
        let our_sender_id = bitchat_peer_id_from_noise_pub(&our_noise_pub);
        if pkt.sender_id == our_sender_id {
            return Ok(MeshIngestOutcome::DuplicateOrIgnored);
        }
        pkt.ttl = pkt.ttl.min(MAX_MESH_HOPS);

        let env_id = sha256_hex(&pkt.to_binary_for_signing()?);
        let sender_route_hex = hex::encode(pkt.sender_id);
        let sender_seen_key = sha256_hex(&pkt.sender_id);
        if store.is_peer_blocked(account_id, "bitchat", &sender_route_hex) {
            return Ok(MeshIngestOutcome::DuplicateOrIgnored);
        }
        if let Ok(peers) = store.list_peers(account_id, Some("bitchat"))
            && peers.iter().any(|p| {
                p.trust == "blocked"
                    && p.fingerprint
                        .as_deref()
                        .is_some_and(|f| f.starts_with(&sender_route_hex))
            })
        {
            return Ok(MeshIngestOutcome::DuplicateOrIgnored);
        }
        if store.has_mesh_seen(account_id, "bitchat", &sender_seen_key, &env_id) {
            return Ok(MeshIngestOutcome::DuplicateOrIgnored);
        }

        let addressed_to_other = pkt
            .recipient_id
            .is_some_and(|recip| recip != our_sender_id && recip != [0xff; 8]);
        if addressed_to_other {
            if !store.mark_mesh_seen(account_id, "bitchat", &sender_seen_key, &env_id, 600_000)? {
                return Ok(MeshIngestOutcome::DuplicateOrIgnored);
            }
            let mut relay_frames = Vec::new();
            if pkt.ttl > 1 {
                pkt.ttl -= 1;
                let forwarded = pkt.encode(pkt.recipient_id.is_some())?;
                if let Ok(mut guard) = self.state.lock() {
                    push_bounded_gatt_queue(&mut guard.outbound_gatt_queue, forwarded.clone());
                }
                relay_frames.push(forwarded);
            }
            return Ok(MeshIngestOutcome::ForwardedOnly { relay_frames });
        }

        let mut relay_frames = Vec::new();
        let make_broadcast_relay =
            |src: &BitchatWirePacket| -> Result<Option<Vec<u8>>, EngineError> {
                if src.ttl > 1 && src.recipient_id.is_none() {
                    let mut next = src.clone();
                    next.ttl -= 1;
                    Ok(Some(next.encode(false)?))
                } else {
                    Ok(None)
                }
            };

        if pkt.msg_type == BITCHAT_TYPE_FRAGMENT {
            if !store.mark_mesh_seen(account_id, "bitchat", &sender_seen_key, &env_id, 600_000)? {
                return Ok(MeshIngestOutcome::DuplicateOrIgnored);
            }
            if let Some(forwarded) = make_broadcast_relay(&pkt)? {
                if let Ok(mut guard) = self.state.lock() {
                    push_bounded_gatt_queue(&mut guard.outbound_gatt_queue, forwarded.clone());
                }
                relay_frames.push(forwarded);
            }
            let frag_raw = pkt.decompressed_payload()?;
            let frag = BitchatFragmentFrame::decode(&frag_raw)?;
            if frag.chunk.len() > 1024 {
                return Err(EngineError::PayloadTooLarge);
            }
            let frag_key = (account_id.to_owned(), pkt.sender_id, frag.fragment_id);
            let completed_bytes = {
                let mut guard = self.state.lock().map_err(|_| EngineError::SessionClosed)?;
                let now = now_ms();
                guard
                    .bitchat_fragments
                    .retain(|_, s| now.saturating_sub(s.started_at_ms) < 30_000);
                if !guard.bitchat_fragments.contains_key(&frag_key) {
                    let active_for_sender = guard
                        .bitchat_fragments
                        .keys()
                        .filter(|(acc, sid, _)| acc == account_id && *sid == pkt.sender_id)
                        .count();
                    if active_for_sender >= MAX_STREAMS_PER_SOURCE
                        && let Some(oldest_k) = guard
                            .bitchat_fragments
                            .iter()
                            .filter(|((acc, sid, _), _)| acc == account_id && *sid == pkt.sender_id)
                            .min_by_key(|(_, s)| s.started_at_ms)
                            .map(|(k, _)| k.clone())
                    {
                        guard.bitchat_fragments.remove(&oldest_k);
                    }
                    if guard.bitchat_fragments.len() >= 256
                        && let Some(oldest_global) = guard
                            .bitchat_fragments
                            .iter()
                            .min_by_key(|(_, s)| s.started_at_ms)
                            .map(|(k, _)| k.clone())
                    {
                        guard.bitchat_fragments.remove(&oldest_global);
                    }
                }
                let slot = guard
                    .bitchat_fragments
                    .entry(frag_key.clone())
                    .or_insert_with(|| ReassemblySlot {
                        total_chunks: frag.total,
                        chunks: HashMap::new(),
                        accumulated_bytes: 0,
                        started_at_ms: now,
                    });
                if slot.total_chunks != frag.total {
                    return Err(EngineError::InvalidRequest);
                }
                let prev_len = slot.chunks.get(&frag.index).map_or(0, Vec::len);
                let next_acc = slot
                    .accumulated_bytes
                    .saturating_sub(prev_len)
                    .saturating_add(frag.chunk.len());
                if next_acc > 8192 {
                    guard.bitchat_fragments.remove(&frag_key);
                    return Err(EngineError::PayloadTooLarge);
                }
                slot.accumulated_bytes = next_acc;
                slot.chunks.insert(frag.index, frag.chunk);
                if slot.chunks.len() == usize::from(frag.total) {
                    let Some(done) = guard.bitchat_fragments.remove(&frag_key) else {
                        return Err(EngineError::InvalidRequest);
                    };
                    let mut joined = Vec::new();
                    for idx in 0..frag.total {
                        let part = done.chunks.get(&idx).ok_or(EngineError::InvalidRequest)?;
                        joined.extend_from_slice(part);
                        if joined.len() > 8192 {
                            return Err(EngineError::PayloadTooLarge);
                        }
                    }
                    Some(joined)
                } else {
                    None
                }
            };
            if let Some(full_raw) = completed_bytes {
                let reassembled = BitchatWirePacket::decode(&full_raw)?;
                if reassembled.msg_type == BITCHAT_TYPE_FRAGMENT {
                    return Err(EngineError::InvalidRequest);
                }
                return self.ingest_bitchat_v1_packet(store, account_id, reassembled);
            }
            return Ok(MeshIngestOutcome::ForwardedOnly { relay_frames });
        }

        match pkt.msg_type {
            BITCHAT_TYPE_ANNOUNCE => {
                if !is_fresh_live_mesh_timestamp(pkt.timestamp_ms, now_ms()) {
                    return Err(EngineError::InvalidRequest);
                }
                let raw_tlv = pkt.decompressed_payload()?;
                let ann = BitchatAnnouncement::decode_tlv(&raw_tlv)?;
                if bitchat_peer_id_from_noise_pub(&ann.noise_public_key) != pkt.sender_id {
                    return Err(EngineError::CryptoFailure);
                }
                pkt.verify_signature(&ann.signing_public_key)?;
                if !store.mark_mesh_seen(
                    account_id,
                    "bitchat",
                    &sender_seen_key,
                    &env_id,
                    600_000,
                )? {
                    return Ok(MeshIngestOutcome::DuplicateOrIgnored);
                }
                if let Some(forwarded) = make_broadcast_relay(&pkt)? {
                    if let Ok(mut guard) = self.state.lock() {
                        push_bounded_gatt_queue(&mut guard.outbound_gatt_queue, forwarded.clone());
                    }
                    relay_frames.push(forwarded);
                }
                let fp = sha256_hex(&ann.noise_public_key);
                let ext = format!(
                    "bitchat:{}:{}",
                    BASE64_STD.encode(ann.noise_public_key),
                    BASE64_STD.encode(ann.signing_public_key)
                );
                let (peer, identity_changed) = store.upsert_mesh_peer_checked(
                    account_id,
                    "bitchat",
                    &ext,
                    &fp,
                    if ann.nickname.is_empty() {
                        None
                    } else {
                        Some(ann.nickname.as_str())
                    },
                )?;
                Ok(MeshIngestOutcome::PeerDiscovered {
                    peer,
                    identity_changed,
                    relay_frames,
                })
            }
            BITCHAT_TYPE_PUBLIC_MESSAGE => {
                // Verify Ed25519 signature against an announced peer key BEFORE decompressing or marking seen
                let known_peer = store
                    .list_peers(account_id, Some("bitchat"))?
                    .into_iter()
                    .find(|p| {
                        p.fingerprint
                            .as_deref()
                            .is_some_and(|f| f.starts_with(&sender_route_hex))
                    })
                    .ok_or(EngineError::CryptoFailure)?;
                if known_peer.trust == "changed" {
                    return Err(EngineError::IdentityChanged);
                }
                let sign_pk = parse_bitchat_peer_sign_pub(&known_peer.external_id)
                    .ok_or(EngineError::CryptoFailure)?;
                pkt.verify_signature(&sign_pk)?;
                let sender_fp = known_peer.fingerprint.unwrap_or(sender_route_hex);
                let body_bytes = pkt.decompressed_payload()?;
                if body_bytes.is_empty() || body_bytes.len() > BITCHAT_MAX_CONTENT_UTF8_BYTES {
                    return Err(EngineError::PayloadTooLarge);
                }
                let text =
                    std::str::from_utf8(&body_bytes).map_err(|_| EngineError::InvalidRequest)?;
                if text.trim().is_empty()
                    || text
                        .chars()
                        .any(|c| c.is_control() && !matches!(c, '\n' | '\r' | '\t'))
                {
                    return Err(EngineError::InvalidRequest);
                }
                if !store.mark_mesh_seen(
                    account_id,
                    "bitchat",
                    &sender_seen_key,
                    &env_id,
                    600_000,
                )? {
                    return Ok(MeshIngestOutcome::DuplicateOrIgnored);
                }
                if let Some(forwarded) = make_broadcast_relay(&pkt)? {
                    if let Ok(mut guard) = self.state.lock() {
                        push_bounded_gatt_queue(&mut guard.outbound_gatt_queue, forwarded.clone());
                    }
                    relay_frames.push(forwarded);
                }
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
                    clamp_mesh_message_timestamp(pkt.timestamp_ms, now_ms()),
                    None,
                    "delivered",
                )?;
                Ok(MeshIngestOutcome::MessageReceived {
                    message: msg,
                    relay_frames,
                })
            }
            BITCHAT_TYPE_NOISE_HANDSHAKE => {
                let existing_peer = store
                    .list_peers(account_id, Some("bitchat"))?
                    .into_iter()
                    .find(|p| {
                        p.fingerprint
                            .as_deref()
                            .is_some_and(|f| f.starts_with(&sender_route_hex))
                    });
                if existing_peer.as_ref().is_some_and(|p| p.trust == "changed") {
                    return Err(EngineError::IdentityChanged);
                }
                let key = (account_id.to_owned(), pkt.sender_id);
                let mut outbound = Vec::new();
                let now = now_ms();
                let mut guard = self.state.lock().map_err(|_| EngineError::SessionClosed)?;
                guard
                    .bitchat_responders
                    .retain(|_, (_, ts)| now.saturating_sub(*ts) < HANDSHAKE_TIMEOUT_MS);

                // 1. If we have an active outbound `InitiatorStage1`, try reading `msg2` first!
                let mut handled = false;
                if let Some(PeerNoiseState::InitiatorStage1 {
                    state: mut hs,
                    started_at_ms,
                }) = guard.bitchat_sessions.remove(&key)
                {
                    let mut tmp = [0u8; 256];
                    if hs.read_message(&pkt.payload, &mut tmp).is_ok() {
                        let remote_s = hs.get_remote_static().ok_or(EngineError::CryptoFailure)?;
                        if remote_s.len() != 32 {
                            return Err(EngineError::CryptoFailure);
                        }
                        let mut remote_arr = [0u8; 32];
                        remote_arr.copy_from_slice(remote_s);
                        if bitchat_peer_id_from_noise_pub(&remote_arr) != pkt.sender_id {
                            return Err(EngineError::CryptoFailure);
                        }
                        if let Some(ref p) = existing_peer
                            && let Some(ref known_fp) = p.fingerprint
                            && known_fp.len() == 64
                            && sha256_hex(&remote_arr) != *known_fp
                        {
                            return Err(EngineError::IdentityChanged);
                        }
                        let mut msg3 = vec![0u8; 256];
                        let n = hs
                            .write_message(&[], &mut msg3)
                            .map_err(|_| EngineError::CryptoFailure)?;
                        msg3.truncate(n);
                        let mut tp = hs
                            .into_transport_mode()
                            .map_err(|_| EngineError::CryptoFailure)?;
                        let hs3_raw = BitchatWirePacket {
                            version: BITCHAT_WIRE_VERSION_V1,
                            msg_type: BITCHAT_TYPE_NOISE_HANDSHAKE,
                            ttl: DEFAULT_MESH_HOPS,
                            timestamp_ms: now,
                            sender_id: our_sender_id,
                            recipient_id: Some(pkt.sender_id),
                            payload: msg3,
                            signature: None,
                            is_compressed: false,
                        }
                        .encode(true)?;
                        push_bounded_gatt_queue(&mut guard.outbound_gatt_queue, hs3_raw.clone());
                        outbound.push(hs3_raw);

                        let pending = guard.bitchat_pending.remove(&key).unwrap_or_default();
                        for (mid, content) in pending {
                            let inner =
                                BitchatNoisePayload::PrivateMessage(BitchatPrivateMessage {
                                    message_id: mid,
                                    content,
                                })
                                .encode()?;
                            let mut buf = vec![0u8; inner.len() + 64];
                            let len = tp
                                .write_message(&inner, &mut buf)
                                .map_err(|_| EngineError::CryptoFailure)?;
                            buf.truncate(len);
                            let enc_raw = BitchatWirePacket {
                                version: BITCHAT_WIRE_VERSION_V1,
                                msg_type: BITCHAT_TYPE_NOISE_ENCRYPTED,
                                ttl: DEFAULT_MESH_HOPS,
                                timestamp_ms: now,
                                sender_id: our_sender_id,
                                recipient_id: Some(pkt.sender_id),
                                payload: buf,
                                signature: None,
                                is_compressed: false,
                            }
                            .encode(true)?;
                            push_bounded_gatt_queue(
                                &mut guard.outbound_gatt_queue,
                                enc_raw.clone(),
                            );
                            outbound.push(enc_raw);
                        }
                        guard.bitchat_responders.remove(&key);
                        if guard.bitchat_sessions.len() >= MAX_NOISE_SESSIONS
                            && !guard.bitchat_sessions.contains_key(&key)
                            && let Some(evict_k) = guard.bitchat_sessions.keys().next().cloned()
                        {
                            guard.bitchat_sessions.remove(&evict_k);
                        }
                        guard
                            .bitchat_sessions
                            .insert(key.clone(), PeerNoiseState::new_transport(tp));
                        handled = true;
                    } else if now.saturating_sub(started_at_ms) < HANDSHAKE_TIMEOUT_MS {
                        // Keep our outbound initiator alive in case incoming packet was simultaneous `msg1` ("glare")!
                        guard.bitchat_sessions.insert(
                            key.clone(),
                            PeerNoiseState::InitiatorStage1 {
                                state: hs,
                                started_at_ms,
                            },
                        );
                    }
                }

                // 2. If not `msg2` for an active initiator, check if it completes `msg3` on a staged responder!
                if !handled
                    && let Some((mut responder, r_started)) = guard.bitchat_responders.remove(&key)
                {
                    let mut tmp = [0u8; 256];
                    if responder.read_message(&pkt.payload, &mut tmp).is_ok() {
                        let remote_s = responder
                            .get_remote_static()
                            .ok_or(EngineError::CryptoFailure)?;
                        if remote_s.len() != 32 {
                            return Err(EngineError::CryptoFailure);
                        }
                        let mut remote_arr = [0u8; 32];
                        remote_arr.copy_from_slice(remote_s);
                        if bitchat_peer_id_from_noise_pub(&remote_arr) != pkt.sender_id {
                            return Err(EngineError::CryptoFailure);
                        }
                        if let Some(ref p) = existing_peer
                            && let Some(ref known_fp) = p.fingerprint
                            && known_fp.len() == 64
                            && sha256_hex(&remote_arr) != *known_fp
                        {
                            return Err(EngineError::IdentityChanged);
                        }
                        let mut tp = responder
                            .into_transport_mode()
                            .map_err(|_| EngineError::CryptoFailure)?;
                        let pending = guard.bitchat_pending.remove(&key).unwrap_or_default();
                        for (mid, content) in pending {
                            let inner =
                                BitchatNoisePayload::PrivateMessage(BitchatPrivateMessage {
                                    message_id: mid,
                                    content,
                                })
                                .encode()?;
                            let mut buf = vec![0u8; inner.len() + 64];
                            let len = tp
                                .write_message(&inner, &mut buf)
                                .map_err(|_| EngineError::CryptoFailure)?;
                            buf.truncate(len);
                            let enc_raw = BitchatWirePacket {
                                version: BITCHAT_WIRE_VERSION_V1,
                                msg_type: BITCHAT_TYPE_NOISE_ENCRYPTED,
                                ttl: DEFAULT_MESH_HOPS,
                                timestamp_ms: now,
                                sender_id: our_sender_id,
                                recipient_id: Some(pkt.sender_id),
                                payload: buf,
                                signature: None,
                                is_compressed: false,
                            }
                            .encode(true)?;
                            push_bounded_gatt_queue(
                                &mut guard.outbound_gatt_queue,
                                enc_raw.clone(),
                            );
                            outbound.push(enc_raw);
                        }
                        if guard.bitchat_sessions.len() >= MAX_NOISE_SESSIONS
                            && !guard.bitchat_sessions.contains_key(&key)
                            && let Some(evict_k) = guard.bitchat_sessions.keys().next().cloned()
                        {
                            guard.bitchat_sessions.remove(&evict_k);
                        }
                        guard
                            .bitchat_sessions
                            .insert(key.clone(), PeerNoiseState::new_transport(tp));
                        handled = true;
                    } else {
                        guard
                            .bitchat_responders
                            .insert(key.clone(), (responder, r_started));
                    }
                }

                // 3. Otherwise treat as fresh `msg1` in `bitchat_responders` without clobbering `bitchat_sessions`!
                if !handled {
                    let builder = snow::Builder::new(
                        NOISE_PATTERN
                            .parse()
                            .map_err(|_| EngineError::CryptoFailure)?,
                    );
                    let mut responder = builder
                        .local_private_key(noise_sk.as_ref())
                        .map_err(|_| EngineError::CryptoFailure)?
                        .build_responder()
                        .map_err(|_| EngineError::CryptoFailure)?;
                    let mut tmp = [0u8; 128];
                    responder
                        .read_message(&pkt.payload, &mut tmp)
                        .map_err(|_| EngineError::CryptoFailure)?;
                    let mut msg2 = vec![0u8; 256];
                    let n = responder
                        .write_message(&[], &mut msg2)
                        .map_err(|_| EngineError::CryptoFailure)?;
                    msg2.truncate(n);
                    if guard.bitchat_responders.len() >= MAX_PENDING_RESPONDERS
                        && !guard.bitchat_responders.contains_key(&key)
                        && let Some(oldest_k) = guard
                            .bitchat_responders
                            .iter()
                            .min_by_key(|(_, (_, ts))| *ts)
                            .map(|(k, _)| k.clone())
                    {
                        guard.bitchat_responders.remove(&oldest_k);
                    }
                    guard
                        .bitchat_responders
                        .insert(key, (Box::new(responder), now));
                    let reply = BitchatWirePacket {
                        version: BITCHAT_WIRE_VERSION_V1,
                        msg_type: BITCHAT_TYPE_NOISE_HANDSHAKE,
                        ttl: DEFAULT_MESH_HOPS,
                        timestamp_ms: now,
                        sender_id: our_sender_id,
                        recipient_id: Some(pkt.sender_id),
                        payload: msg2,
                        signature: None,
                        is_compressed: false,
                    }
                    .encode(true)?;
                    push_bounded_gatt_queue(&mut guard.outbound_gatt_queue, reply.clone());
                    outbound.push(reply);
                }
                drop(guard);
                let _ =
                    store.mark_mesh_seen(account_id, "bitchat", &sender_seen_key, &env_id, 600_000);
                let _ = our_fp;
                Ok(MeshIngestOutcome::HandshakeProgress {
                    peer_fingerprint: sender_route_hex,
                    outbound_frames: outbound,
                })
            }
            BITCHAT_TYPE_NOISE_ENCRYPTED => {
                let cipher_payload = pkt.decompressed_payload()?;
                let key = (account_id.to_owned(), pkt.sender_id);
                let plain = {
                    let mut guard = self.state.lock().map_err(|_| EngineError::SessionClosed)?;
                    if matches!(
                        guard.bitchat_sessions.get(&key),
                        Some(PeerNoiseState::Transport { msg_count, .. })
                            if *msg_count >= MAX_NOISE_SESSION_MESSAGES
                    ) {
                        guard.bitchat_sessions.remove(&key);
                        return Err(EngineError::CryptoFailure);
                    }
                    let Some(PeerNoiseState::Transport { tp, msg_count }) =
                        guard.bitchat_sessions.get_mut(&key)
                    else {
                        return Err(EngineError::CryptoFailure);
                    };
                    let mut buf = Zeroizing::new(vec![0u8; cipher_payload.len() + 64]);
                    let n = tp
                        .read_message(&cipher_payload, &mut buf)
                        .map_err(|_| EngineError::CryptoFailure)?;
                    *msg_count = msg_count.saturating_add(1);
                    buf.truncate(n);
                    buf
                };
                if !store.mark_mesh_seen(
                    account_id,
                    "bitchat",
                    &sender_seen_key,
                    &env_id,
                    600_000,
                )? {
                    return Ok(MeshIngestOutcome::DuplicateOrIgnored);
                }
                match BitchatNoisePayload::decode(&plain)? {
                    BitchatNoisePayload::PrivateMessage(pm) => {
                        let peer_fp = store
                            .list_peers(account_id, Some("bitchat"))?
                            .into_iter()
                            .find_map(|p| {
                                p.fingerprint.filter(|f| f.starts_with(&sender_route_hex))
                            })
                            .unwrap_or_else(|| sender_route_hex.clone());
                        let conv = store.upsert_conversation(
                            account_id,
                            "bitchat",
                            &peer_fp,
                            "bitchat",
                            "direct",
                            "private",
                            &format!("BitChat {}", &peer_fp[..12.min(peer_fp.len())]),
                        )?;
                        let msg = store.insert_or_get_message(
                            account_id,
                            "bitchat",
                            &conv.conversation_id,
                            Some(&pm.message_id),
                            Some(&pm.message_id),
                            &peer_fp,
                            "text",
                            Some(&MessageBodyEnvelope {
                                text: pm.content,
                                reply_to: None,
                                reactions: Default::default(),
                                edited: false,
                            }),
                            "available",
                            None,
                            clamp_mesh_message_timestamp(pkt.timestamp_ms, now_ms()),
                            None,
                            "delivered",
                        )?;
                        // Reply with `Delivered` (`0x03`) over Noise
                        let ack_raw = {
                            let mut guard =
                                self.state.lock().map_err(|_| EngineError::SessionClosed)?;
                            if let Some(PeerNoiseState::Transport { tp, msg_count }) =
                                guard.bitchat_sessions.get_mut(&key)
                                && *msg_count < MAX_NOISE_SESSION_MESSAGES
                            {
                                let ack_plain =
                                    BitchatNoisePayload::Delivered(pm.message_id).encode()?;
                                let mut buf = vec![0u8; ack_plain.len() + 64];
                                let n = tp
                                    .write_message(&ack_plain, &mut buf)
                                    .map_err(|_| EngineError::CryptoFailure)?;
                                *msg_count = msg_count.saturating_add(1);
                                buf.truncate(n);
                                let raw = BitchatWirePacket {
                                    version: BITCHAT_WIRE_VERSION_V1,
                                    msg_type: BITCHAT_TYPE_NOISE_ENCRYPTED,
                                    ttl: DEFAULT_MESH_HOPS,
                                    timestamp_ms: now_ms(),
                                    sender_id: our_sender_id,
                                    recipient_id: Some(pkt.sender_id),
                                    payload: buf,
                                    signature: None,
                                    is_compressed: false,
                                }
                                .encode(true)?;
                                push_bounded_gatt_queue(
                                    &mut guard.outbound_gatt_queue,
                                    raw.clone(),
                                );
                                Some(raw)
                            } else {
                                None
                            }
                        };
                        if let Some(r) = ack_raw {
                            relay_frames.push(r);
                        }
                        Ok(MeshIngestOutcome::MessageReceived {
                            message: msg,
                            relay_frames,
                        })
                    }
                    BitchatNoisePayload::Delivered(mid) => {
                        let peer_fp = store
                            .list_peers(account_id, Some("bitchat"))?
                            .into_iter()
                            .find_map(|p| {
                                p.fingerprint.filter(|f| f.starts_with(&sender_route_hex))
                            })
                            .unwrap_or_else(|| sender_route_hex.clone());
                        let resolved = store
                            .record_receipt(
                                account_id,
                                "bitchat",
                                &mid,
                                &peer_fp,
                                "delivered",
                                "noise",
                            )
                            .ok()
                            .flatten()
                            .unwrap_or(mid);
                        Ok(MeshIngestOutcome::AckReceived {
                            message_id: resolved,
                            peer_fingerprint: peer_fp,
                            kind: "delivered".into(),
                        })
                    }
                    BitchatNoisePayload::ReadReceipt(mid) => {
                        let peer_fp = store
                            .list_peers(account_id, Some("bitchat"))?
                            .into_iter()
                            .find_map(|p| {
                                p.fingerprint.filter(|f| f.starts_with(&sender_route_hex))
                            })
                            .unwrap_or_else(|| sender_route_hex.clone());
                        let resolved = store
                            .record_receipt(account_id, "bitchat", &mid, &peer_fp, "read", "noise")
                            .ok()
                            .flatten()
                            .unwrap_or(mid);
                        Ok(MeshIngestOutcome::AckReceived {
                            message_id: resolved,
                            peer_fingerprint: peer_fp,
                            kind: "read".into(),
                        })
                    }
                }
            }
            BITCHAT_TYPE_LEAVE => {
                if is_fresh_live_mesh_timestamp(pkt.timestamp_ms, now_ms())
                    && let Ok(peers) = store.list_peers(account_id, Some("bitchat"))
                    && let Some(known_peer) = peers.into_iter().find(|p| {
                        p.fingerprint
                            .as_deref()
                            .is_some_and(|f| f.starts_with(&sender_route_hex))
                    })
                    && let Some(sign_pk) = parse_bitchat_peer_sign_pub(&known_peer.external_id)
                    && pkt.verify_signature(&sign_pk).is_ok()
                    && store
                        .mark_mesh_seen(account_id, "bitchat", &sender_seen_key, &env_id, 600_000)
                        .unwrap_or(false)
                    && let Ok(mut guard) = self.state.lock()
                {
                    let key = (account_id.to_owned(), pkt.sender_id);
                    guard.bitchat_sessions.remove(&key);
                    guard.bitchat_responders.remove(&key);
                }
                Ok(MeshIngestOutcome::DuplicateOrIgnored)
            }
            _ => Ok(MeshIngestOutcome::DuplicateOrIgnored),
        }
    }

    fn ingest_bitchat_bcm1_packet(
        &self,
        store: &ClientStore,
        account_id: &str,
        packet: &[u8],
    ) -> Result<MeshIngestOutcome, EngineError> {
        let ttl = packet[4].min(MAX_MESH_HOPS);
        let msg_uuid = &packet[5..21];
        let sign_pub = &packet[21..53];
        let sig = &packet[53..117];
        let body = &packet[117..];
        if body.is_empty() {
            return Err(EngineError::EmptyMessage);
        }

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
        if store.is_peer_blocked(account_id, "bitchat", &sender_fp) {
            return Ok(MeshIngestOutcome::DuplicateOrIgnored);
        }
        let env_id = hex::encode(msg_uuid);
        if !store.mark_mesh_seen(account_id, "bitchat", &sender_fp, &env_id, 600_000)? {
            return Ok(MeshIngestOutcome::DuplicateOrIgnored);
        }
        let text = std::str::from_utf8(body).map_err(|_| EngineError::InvalidRequest)?;
        if text.trim().is_empty() {
            return Err(EngineError::EmptyMessage);
        }
        if text
            .chars()
            .any(|c| c.is_control() && !matches!(c, '\n' | '\r' | '\t'))
        {
            return Err(EngineError::InvalidRequest);
        }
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
                push_bounded_gatt_queue(&mut guard.outbound_gatt_queue, next.clone());
            }
            relay_frames.push(next);
        }
        Ok(MeshIngestOutcome::MessageReceived {
            message: msg,
            relay_frames,
        })
    }
}

/// Maximum LoRa / Meshtastic on-air frame budget (strict airtime & MTU cap).
pub const LORA_MAX_FRAME_BYTES: usize = 220;
/// Authenticated LoRa v2 header:
/// `[magic(2) | ver=2(1) | ttl(1) | pkt_id(8) | sender_sign_pub(32) | ed25519_sig(64)] = 108 bytes`
/// Leaves up to 112 bytes of UTF-8 text per 220-byte LoRa frame (Alert #13).
const LORA_V2_HEADER_BYTES: usize = 108;
const LORA_MAGIC: [u8; 2] = *b"RL";
const LORA_VERSION_V2: u8 = 2;

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct DecodedLoraFrame {
    pub hop_ttl: u8,
    pub packet_id_hex: String,
    pub sender_fingerprint_hex: String,
    pub sender_short_hex: String,
    pub text: String,
}

/// Encodes an Ed25519-authenticated ≤220-byte RelayMesh LoRa v2 tunnel frame
/// suitable for Meshtastic / BLE-serial LoRa bridges (Alert #13).
pub fn encode_lora_frame_signed(
    mesh_sign_secret: &[u8; 32],
    text: &str,
    hop_ttl: u8,
) -> Result<Vec<u8>, EngineError> {
    let clean = text.trim();
    if clean.is_empty() {
        return Err(EngineError::EmptyMessage);
    }
    if clean
        .chars()
        .any(|c| c.is_control() && !matches!(c, '\n' | '\r' | '\t'))
    {
        return Err(EngineError::InvalidRequest);
    }
    let body = clean.as_bytes();
    if LORA_V2_HEADER_BYTES + body.len() > LORA_MAX_FRAME_BYTES {
        return Err(EngineError::PayloadTooLarge);
    }
    use rand::RngCore;
    let mut pkt_id = [0u8; 8];
    rand::rngs::OsRng.fill_bytes(&mut pkt_id);
    let ttl = hop_ttl.clamp(1, MAX_MESH_HOPS);

    use ed25519_dalek::Signer;
    let signing_key = SigningKey::from_bytes(mesh_sign_secret);
    let pub_bytes = signing_key.verifying_key().to_bytes();

    let mut sign_input = Vec::with_capacity(44 + body.len());
    sign_input.extend_from_slice(&LORA_MAGIC);
    sign_input.push(LORA_VERSION_V2);
    sign_input.push(ttl);
    sign_input.extend_from_slice(&pkt_id);
    sign_input.extend_from_slice(&pub_bytes);
    sign_input.extend_from_slice(body);
    let sig = signing_key.sign(&sign_input).to_bytes();

    let mut out = Vec::with_capacity(LORA_V2_HEADER_BYTES + body.len());
    out.extend_from_slice(&LORA_MAGIC);
    out.push(LORA_VERSION_V2);
    out.push(ttl);
    out.extend_from_slice(&pkt_id);
    out.extend_from_slice(&pub_bytes);
    out.extend_from_slice(&sig);
    out.extend_from_slice(body);
    Ok(out)
}

/// Decodes and cryptographically verifies an Ed25519-signed ≤220-byte LoRa v2 frame,
/// strictly rejecting unauthenticated v1 or forged frames (Alert #13).
pub fn decode_lora_frame(raw: &[u8]) -> Result<DecodedLoraFrame, EngineError> {
    if raw.len() <= LORA_V2_HEADER_BYTES {
        return Err(EngineError::InvalidRequest);
    }
    if raw.len() > LORA_MAX_FRAME_BYTES {
        return Err(EngineError::PayloadTooLarge);
    }
    if raw[0..2] != LORA_MAGIC || raw[2] != LORA_VERSION_V2 {
        return Err(EngineError::InvalidRequest);
    }
    let hop_ttl = raw[3];
    if hop_ttl == 0 || hop_ttl > MAX_MESH_HOPS {
        return Err(EngineError::InvalidRequest);
    }
    let packet_id_hex = hex::encode(&raw[4..12]);
    let mut pub_arr = [0u8; 32];
    pub_arr.copy_from_slice(&raw[12..44]);
    let sig_bytes = &raw[44..108];
    let body = &raw[LORA_V2_HEADER_BYTES..];

    let mut sign_input = Vec::with_capacity(44 + body.len());
    sign_input.extend_from_slice(&raw[0..44]);
    sign_input.extend_from_slice(body);
    crate::crypto::verify_ed25519_detached(&pub_arr, &sign_input, sig_bytes)?;

    let text = std::str::from_utf8(body).map_err(|_| EngineError::InvalidRequest)?;
    if text.trim().is_empty()
        || text
            .chars()
            .any(|c| c.is_control() && !matches!(c, '\n' | '\r' | '\t'))
    {
        return Err(EngineError::InvalidRequest);
    }
    let sender_fingerprint_hex = sha256_hex(&pub_arr);
    let sender_short_hex = sender_fingerprint_hex[..16].to_owned();
    Ok(DecodedLoraFrame {
        hop_ttl,
        packet_id_hex,
        sender_fingerprint_hex,
        sender_short_hex,
        text: text.to_owned(),
    })
}

fn persist_mesh_inline_attachment(
    store: &ClientStore,
    account_id: &str,
    message_id: &str,
    inline: &MeshInlineAttachment,
    raw_bytes: &[u8],
) -> Result<(), EngineError> {
    if account_id.is_empty()
        || account_id.len() > 128
        || !account_id
            .chars()
            .all(|c| c.is_ascii_alphanumeric() || matches!(c, '-' | '_'))
    {
        return Err(EngineError::InvalidRequest);
    }
    if raw_bytes.is_empty() || raw_bytes.len() > MAX_OFFLINE_ATTACHMENT_BYTES {
        return Err(EngineError::PayloadTooLarge);
    }
    let sha_lower = inline.sha256_hex.to_ascii_lowercase();
    if sha_lower.len() != 64 || !sha_lower.chars().all(|c| c.is_ascii_hexdigit()) {
        return Err(EngineError::InvalidRequest);
    }
    let encrypted = encrypt_attachment_aes256gcm(raw_bytes)?;
    if encrypted.plaintext_sha256 != sha_lower {
        return Err(EngineError::CryptoFailure);
    }
    let cache_dir = store.data_dir().join("attachments").join(account_id);
    fs::create_dir_all(&cache_dir).map_err(|_| EngineError::CryptoFailure)?;
    let sanitized: String = inline
        .file_name
        .chars()
        .map(|c| {
            if c.is_ascii_alphanumeric() || matches!(c, '.' | '-' | '_') {
                c
            } else {
                '_'
            }
        })
        .take(64)
        .collect();
    let trimmed_dots = sanitized.trim_matches('.');
    let safe_name = if trimmed_dots.is_empty() {
        "attachment.bin"
    } else {
        trimmed_dots
    };
    let cache_file_name = format!("{}_{}", &sha_lower[..16], safe_name);
    let cached_enc_path = cache_dir.join(&cache_file_name);
    let cached_cipher =
        store.encrypt_cached_attachment_bytes(account_id, &cache_file_name, raw_bytes)?;
    crate::media::write_private_file(&cached_enc_path, &cached_cipher)?;
    let cache_str = cached_enc_path.to_string_lossy().into_owned();
    let safe_display_name = crate::media::sanitize_display_filename(&inline.file_name);
    let safe_mime = crate::media::infer_mime_type(
        std::path::Path::new(&safe_display_name),
        Some(&inline.mime_type),
    );
    let (duration_ms, waveform) = if safe_mime.starts_with("audio/") {
        let (dur, wave) = crate::media::extract_wav_metadata(raw_bytes);
        (dur.or(inline.duration_ms), wave)
    } else {
        (inline.duration_ms, Vec::new())
    };
    let inline_thumb = if safe_mime.starts_with("image/") && raw_bytes.len() <= 4096 {
        Some(BASE64_STD.encode(raw_bytes))
    } else {
        None
    };
    let desc = AttachmentDescriptor {
        url: format!("mesh://inline/{sha_lower}"),
        mime_type: safe_mime,
        file_name: safe_display_name,
        algorithm: "aes-gcm".into(),
        key_hex: encrypted.key_hex.clone(),
        nonce_hex: encrypted.nonce_hex.clone(),
        ciphertext_sha256: encrypted.ciphertext_sha256.clone(),
        plaintext_sha256: encrypted.plaintext_sha256.clone(),
        bytes: raw_bytes.len() as u64,
        duration_ms,
        waveform,
        thumbnail_b64: inline_thumb,
    };
    let _ =
        store.insert_attachment(account_id, message_id, &desc, Some(&cache_str), "available")?;
    Ok(())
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

fn parse_bitchat_peer_sign_pub(external_id: &str) -> Option<[u8; 32]> {
    let rest = external_id.strip_prefix("bitchat:")?;
    let (_, sign_b64) = rest.split_once(':')?;
    let bytes = BASE64_STD.decode(sign_b64).ok()?;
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
    let eph_raw = Zeroizing::new(random_bytes::<32>());
    let eph_sk = x25519_dalek::StaticSecret::from(*eph_raw);
    let eph_pk = x25519_dalek::PublicKey::from(&eph_sk);
    let sender_sk = x25519_dalek::StaticSecret::from(*sender_static_sk);
    let recipient_pk = x25519_dalek::PublicKey::from(*recipient_static_pk);

    let dh_es = eph_sk.diffie_hellman(&recipient_pk);
    let dh_ss = sender_sk.diffie_hellman(&recipient_pk);
    if dh_es.as_bytes().iter().all(|&b| b == 0) || dh_ss.as_bytes().iter().all(|&b| b == 0) {
        return Err(EngineError::CryptoFailure);
    }
    let mut combined = Zeroizing::new(Vec::with_capacity(64));
    combined.extend_from_slice(dh_es.as_bytes());
    combined.extend_from_slice(dh_ss.as_bytes());
    let mut ikm = Zeroizing::new([0u8; 32]);
    ikm.copy_from_slice(&sha256_bytes(&combined));
    let key = Zeroizing::new(derive_subkey(&ikm, b"relaymesh-courier-seal-v1")?);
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
    if sealed.len() < 32 + 29 || sealed.len() > MAX_REASSEMBLED_PACKET_BYTES {
        return Err(EngineError::InvalidRequest);
    }
    let mut eph_arr = [0u8; 32];
    eph_arr.copy_from_slice(&sealed[..32]);
    let eph_pk = x25519_dalek::PublicKey::from(eph_arr);
    let sender_pk = x25519_dalek::PublicKey::from(*sender_static_pk);
    let recip_sk = x25519_dalek::StaticSecret::from(*recipient_static_sk);

    let dh_es = recip_sk.diffie_hellman(&eph_pk);
    let dh_ss = recip_sk.diffie_hellman(&sender_pk);
    if dh_es.as_bytes().iter().all(|&b| b == 0) || dh_ss.as_bytes().iter().all(|&b| b == 0) {
        return Err(EngineError::CryptoFailure);
    }
    let mut combined = Zeroizing::new(Vec::with_capacity(64));
    combined.extend_from_slice(dh_es.as_bytes());
    combined.extend_from_slice(dh_ss.as_bytes());
    let mut ikm = Zeroizing::new([0u8; 32]);
    ikm.copy_from_slice(&sha256_bytes(&combined));
    let key = Zeroizing::new(derive_subkey(&ikm, b"relaymesh-courier-seal-v1")?);
    decrypt_field(&key, recipient_fp, "courier", "v1", &sealed[32..])
}
