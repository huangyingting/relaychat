//! Byte-for-byte wire implementation of the public-domain `permissionlesstech/bitchat` v1
//! BLE binary framing & TLV inner payloads (`BitchatPacket`, `AnnouncementPacket`,
//! `PrivateMessagePacket`, and `NoisePayloadType`).

use ed25519_dalek::{SigningKey, VerifyingKey};

use crate::crypto::{sha256_bytes, sign_ed25519_detached, verify_ed25519_detached};
use crate::session::EngineError;

pub const BITCHAT_WIRE_VERSION_V1: u8 = 1;
pub const BITCHAT_HEADER_LEN_V1: usize = 14;
pub const BITCHAT_SENDER_ID_LEN: usize = 8;
pub const BITCHAT_RECIPIENT_ID_LEN: usize = 8;
pub const BITCHAT_SIGNATURE_LEN: usize = 64;
pub const BITCHAT_MAX_CONTENT_UTF8_BYTES: usize = 255;

pub const BITCHAT_FLAG_HAS_RECIPIENT: u8 = 0x01;
pub const BITCHAT_FLAG_HAS_SIGNATURE: u8 = 0x02;
pub const BITCHAT_FLAG_IS_COMPRESSED: u8 = 0x04;

pub const BITCHAT_TYPE_ANNOUNCE: u8 = 0x01;
pub const BITCHAT_TYPE_PUBLIC_MESSAGE: u8 = 0x02;
pub const BITCHAT_TYPE_LEAVE: u8 = 0x03;
pub const BITCHAT_TYPE_COURIER_ENVELOPE: u8 = 0x04;
pub const BITCHAT_TYPE_NOISE_HANDSHAKE: u8 = 0x10;
pub const BITCHAT_TYPE_NOISE_ENCRYPTED: u8 = 0x11;
pub const BITCHAT_TYPE_FRAGMENT: u8 = 0x20;
pub const BITCHAT_TYPE_FILE_TRANSFER: u8 = 0x22;
pub const BITCHAT_TYPE_VOICE_FRAME: u8 = 0x29;

pub const BITCHAT_NOISE_PAYLOAD_PRIVATE_MESSAGE: u8 = 0x01;
pub const BITCHAT_NOISE_PAYLOAD_READ_RECEIPT: u8 = 0x02;
pub const BITCHAT_NOISE_PAYLOAD_DELIVERED: u8 = 0x03;

const PADDING_BLOCK_SIZES: [usize; 4] = [256, 512, 1024, 2048];

/// Derives the 8-byte `PeerID` (`senderID` / `recipientID`) as the first 8 bytes of
/// `SHA256(noise_static_public_key)`.
pub fn bitchat_peer_id_from_noise_pub(noise_pub: &[u8; 32]) -> [u8; 8] {
    let digest = sha256_bytes(noise_pub);
    let mut id = [0u8; 8];
    id.copy_from_slice(&digest[..8]);
    id
}

/// Applies PKCS#7-style block padding to standard `[256, 512, 1024, 2048]` privacy buckets
/// matching `MessagePadding.pad` in `permissionlesstech/bitchat`.
pub fn pad_bitchat_frame(unpadded: &[u8]) -> Vec<u8> {
    let Some(&target) = PADDING_BLOCK_SIZES
        .iter()
        .find(|&&sz| sz > unpadded.len() && sz - unpadded.len() <= 255)
    else {
        return unpadded.to_vec();
    };
    let pad_len = target - unpadded.len();
    let mut out = Vec::with_capacity(target);
    out.extend_from_slice(unpadded);
    out.resize(target, pad_len as u8);
    out
}

/// Strips PKCS#7 privacy block padding if present.
pub fn unpad_bitchat_frame(raw: &[u8]) -> &[u8] {
    if PADDING_BLOCK_SIZES.contains(&raw.len())
        && let Some(&pad_byte) = raw.last()
    {
        let pad_len = usize::from(pad_byte);
        if pad_len > 0
            && pad_len < raw.len()
            && raw[raw.len() - pad_len..].iter().all(|&b| b == pad_byte)
        {
            return &raw[..raw.len() - pad_len];
        }
    }
    raw
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct BitchatWirePacket {
    pub version: u8,
    pub msg_type: u8,
    pub ttl: u8,
    pub timestamp_ms: u64,
    pub sender_id: [u8; 8],
    pub recipient_id: Option<[u8; 8]>,
    pub payload: Vec<u8>,
    pub signature: Option<[u8; 64]>,
    pub is_compressed: bool,
}

impl BitchatWirePacket {
    /// Encodes canonical unsigned bytes with `ttl = 0` and `signature = None` (matching
    /// `BitchatPacket.toBinaryDataForSigning()` in `permissionlesstech/bitchat`).
    pub fn to_binary_for_signing(&self) -> Result<Vec<u8>, EngineError> {
        let mut clone = self.clone();
        clone.ttl = 0;
        clone.signature = None;
        clone.encode(false)
    }

    pub fn sign(&mut self, ed25519_secret: &[u8; 32]) -> Result<(), EngineError> {
        let signing_bytes = self.to_binary_for_signing()?;
        let sig_vec = sign_ed25519_detached(ed25519_secret, &signing_bytes);
        let mut sig = [0u8; 64];
        sig.copy_from_slice(&sig_vec);
        self.signature = Some(sig);
        Ok(())
    }

    pub fn verify_signature(&self, ed25519_public: &[u8; 32]) -> Result<(), EngineError> {
        let _ = VerifyingKey::from_bytes(ed25519_public).map_err(|_| EngineError::CryptoFailure)?;
        let sig = self.signature.as_ref().ok_or(EngineError::CryptoFailure)?;
        let signing_bytes = self.to_binary_for_signing()?;
        verify_ed25519_detached(ed25519_public, &signing_bytes, sig)
    }

    pub fn encode(&self, apply_padding: bool) -> Result<Vec<u8>, EngineError> {
        if self.version != BITCHAT_WIRE_VERSION_V1 {
            return Err(EngineError::InvalidRequest);
        }
        if self.payload.len() > usize::from(u16::MAX) {
            return Err(EngineError::PayloadTooLarge);
        }
        let mut flags = 0u8;
        if self.recipient_id.is_some() {
            flags |= BITCHAT_FLAG_HAS_RECIPIENT;
        }
        if self.signature.is_some() {
            flags |= BITCHAT_FLAG_HAS_SIGNATURE;
        }
        if self.is_compressed {
            flags |= BITCHAT_FLAG_IS_COMPRESSED;
        }
        let capacity = BITCHAT_HEADER_LEN_V1
            + BITCHAT_SENDER_ID_LEN
            + if self.recipient_id.is_some() {
                BITCHAT_RECIPIENT_ID_LEN
            } else {
                0
            }
            + self.payload.len()
            + if self.signature.is_some() {
                BITCHAT_SIGNATURE_LEN
            } else {
                0
            };
        let mut buf = Vec::with_capacity(capacity);
        buf.push(self.version);
        buf.push(self.msg_type);
        buf.push(self.ttl);
        buf.extend_from_slice(&self.timestamp_ms.to_be_bytes());
        buf.push(flags);
        buf.extend_from_slice(&(self.payload.len() as u16).to_be_bytes());
        buf.extend_from_slice(&self.sender_id);
        if let Some(recip) = &self.recipient_id {
            buf.extend_from_slice(recip);
        }
        buf.extend_from_slice(&self.payload);
        if let Some(sig) = &self.signature {
            buf.extend_from_slice(sig);
        }
        if apply_padding {
            Ok(pad_bitchat_frame(&buf))
        } else {
            Ok(buf)
        }
    }

    pub fn decode(raw: &[u8]) -> Result<Self, EngineError> {
        Self::decode_exact(raw).or_else(|_| Self::decode_exact(unpad_bitchat_frame(raw)))
    }

    fn decode_exact(data: &[u8]) -> Result<Self, EngineError> {
        if data.len() < BITCHAT_HEADER_LEN_V1 + BITCHAT_SENDER_ID_LEN {
            return Err(EngineError::InvalidRequest);
        }
        let version = data[0];
        if version != BITCHAT_WIRE_VERSION_V1 {
            return Err(EngineError::InvalidRequest);
        }
        let msg_type = data[1];
        if !matches!(
            msg_type,
            BITCHAT_TYPE_ANNOUNCE
                | BITCHAT_TYPE_PUBLIC_MESSAGE
                | BITCHAT_TYPE_LEAVE
                | BITCHAT_TYPE_COURIER_ENVELOPE
                | BITCHAT_TYPE_NOISE_HANDSHAKE
                | BITCHAT_TYPE_NOISE_ENCRYPTED
                | BITCHAT_TYPE_FRAGMENT
                | BITCHAT_TYPE_FILE_TRANSFER
                | BITCHAT_TYPE_VOICE_FRAME
        ) {
            return Err(EngineError::InvalidRequest);
        }
        let ttl = data[2];
        let mut ts_bytes = [0u8; 8];
        ts_bytes.copy_from_slice(&data[3..11]);
        let timestamp_ms = u64::from_be_bytes(ts_bytes);
        let flags = data[11];
        let payload_len = usize::from(u16::from_be_bytes([data[12], data[13]]));

        let has_recipient = (flags & BITCHAT_FLAG_HAS_RECIPIENT) != 0;
        let has_signature = (flags & BITCHAT_FLAG_HAS_SIGNATURE) != 0;
        let is_compressed = (flags & BITCHAT_FLAG_IS_COMPRESSED) != 0;

        let expected_len = BITCHAT_HEADER_LEN_V1
            + BITCHAT_SENDER_ID_LEN
            + if has_recipient {
                BITCHAT_RECIPIENT_ID_LEN
            } else {
                0
            }
            + payload_len
            + if has_signature {
                BITCHAT_SIGNATURE_LEN
            } else {
                0
            };
        if data.len() != expected_len {
            return Err(EngineError::InvalidRequest);
        }

        let mut offset = BITCHAT_HEADER_LEN_V1;
        let mut sender_id = [0u8; 8];
        sender_id.copy_from_slice(&data[offset..offset + 8]);
        offset += 8;

        let recipient_id = if has_recipient {
            let mut r = [0u8; 8];
            r.copy_from_slice(&data[offset..offset + 8]);
            offset += 8;
            Some(r)
        } else {
            None
        };

        let payload = data[offset..offset + payload_len].to_vec();
        offset += payload_len;

        let signature = if has_signature {
            let mut s = [0u8; 64];
            s.copy_from_slice(&data[offset..offset + 64]);
            Some(s)
        } else {
            None
        };

        Ok(Self {
            version,
            msg_type,
            ttl,
            timestamp_ms,
            sender_id,
            recipient_id,
            payload,
            signature,
            is_compressed,
        })
    }
}

/// `AnnouncementPacket` (`type = 0x01`) TLV layout:
/// - `0x01`: nickname UTF-8 (`<= 255` bytes)
/// - `0x02`: 32-byte X25519 `noisePublicKey`
/// - `0x03`: 32-byte Ed25519 `signingPublicKey`
/// - `0x04`: optional `directNeighbors` (`N * 8` bytes)
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct BitchatAnnouncement {
    pub nickname: String,
    pub noise_public_key: [u8; 32],
    pub signing_public_key: [u8; 32],
    pub direct_neighbors: Vec<[u8; 8]>,
}

impl BitchatAnnouncement {
    pub fn encode_tlv(&self) -> Result<Vec<u8>, EngineError> {
        let nick_bytes = self.nickname.as_bytes();
        if nick_bytes.len() > 255 {
            return Err(EngineError::PayloadTooLarge);
        }
        let neighbors_len = self.direct_neighbors.len() * 8;
        if neighbors_len > 255 {
            return Err(EngineError::PayloadTooLarge);
        }
        let mut out = Vec::with_capacity(2 + nick_bytes.len() + 34 + 34 + 2 + neighbors_len);
        out.push(0x01);
        out.push(nick_bytes.len() as u8);
        out.extend_from_slice(nick_bytes);

        out.push(0x02);
        out.push(32);
        out.extend_from_slice(&self.noise_public_key);

        out.push(0x03);
        out.push(32);
        out.extend_from_slice(&self.signing_public_key);

        if !self.direct_neighbors.is_empty() {
            out.push(0x04);
            out.push(neighbors_len as u8);
            for peer in &self.direct_neighbors {
                out.extend_from_slice(peer);
            }
        }
        Ok(out)
    }

    pub fn decode_tlv(data: &[u8]) -> Result<Self, EngineError> {
        let mut offset = 0usize;
        let mut nickname: Option<String> = None;
        let mut noise_pk: Option<[u8; 32]> = None;
        let mut sign_pk: Option<[u8; 32]> = None;
        let mut neighbors = Vec::new();

        while offset + 2 <= data.len() {
            let tag = data[offset];
            let len = usize::from(data[offset + 1]);
            offset += 2;
            if offset + len > data.len() {
                return Err(EngineError::InvalidRequest);
            }
            let val = &data[offset..offset + len];
            offset += len;
            match tag {
                0x01 => {
                    nickname = Some(
                        std::str::from_utf8(val)
                            .map_err(|_| EngineError::InvalidRequest)?
                            .to_owned(),
                    );
                }
                0x02 if len == 32 => {
                    let mut arr = [0u8; 32];
                    arr.copy_from_slice(val);
                    noise_pk = Some(arr);
                }
                0x03 if len == 32 => {
                    let mut arr = [0u8; 32];
                    arr.copy_from_slice(val);
                    sign_pk = Some(arr);
                }
                0x04 if len % 8 == 0 => {
                    for &id in val.as_chunks::<8>().0 {
                        neighbors.push(id);
                    }
                }
                _ => {}
            }
        }

        Ok(Self {
            nickname: nickname.unwrap_or_default(),
            noise_public_key: noise_pk.ok_or(EngineError::InvalidRequest)?,
            signing_public_key: sign_pk.ok_or(EngineError::InvalidRequest)?,
            direct_neighbors: neighbors,
        })
    }
}

/// `PrivateMessagePacket` (`NoisePayloadType::privateMessage = 0x01`) TLV layout:
/// - `0x00`: `messageID` UTF-8 (`<= 255` bytes)
/// - `0x01`: `content` UTF-8 (`<= 255` bytes, `maxContentUTF8Bytes = 255`)
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct BitchatPrivateMessage {
    pub message_id: String,
    pub content: String,
}

impl BitchatPrivateMessage {
    pub fn encode_tlv(&self) -> Result<Vec<u8>, EngineError> {
        let id_bytes = self.message_id.as_bytes();
        let content_bytes = self.content.as_bytes();
        if id_bytes.is_empty()
            || id_bytes.len() > 255
            || content_bytes.is_empty()
            || content_bytes.len() > BITCHAT_MAX_CONTENT_UTF8_BYTES
        {
            return Err(EngineError::PayloadTooLarge);
        }
        let mut out = Vec::with_capacity(4 + id_bytes.len() + content_bytes.len());
        out.push(0x00);
        out.push(id_bytes.len() as u8);
        out.extend_from_slice(id_bytes);
        out.push(0x01);
        out.push(content_bytes.len() as u8);
        out.extend_from_slice(content_bytes);
        Ok(out)
    }

    pub fn decode_tlv(data: &[u8]) -> Result<Self, EngineError> {
        let mut offset = 0usize;
        let mut msg_id: Option<String> = None;
        let mut content: Option<String> = None;
        while offset + 2 <= data.len() {
            let tag = data[offset];
            let len = usize::from(data[offset + 1]);
            offset += 2;
            if offset + len > data.len() {
                return Err(EngineError::InvalidRequest);
            }
            let val = &data[offset..offset + len];
            offset += len;
            match tag {
                0x00 => {
                    msg_id = Some(
                        std::str::from_utf8(val)
                            .map_err(|_| EngineError::InvalidRequest)?
                            .to_owned(),
                    );
                }
                0x01 => {
                    if len > BITCHAT_MAX_CONTENT_UTF8_BYTES {
                        return Err(EngineError::PayloadTooLarge);
                    }
                    content = Some(
                        std::str::from_utf8(val)
                            .map_err(|_| EngineError::InvalidRequest)?
                            .to_owned(),
                    );
                }
                _ => {}
            }
        }
        Ok(Self {
            message_id: msg_id.ok_or(EngineError::InvalidRequest)?,
            content: content.ok_or(EngineError::InvalidRequest)?,
        })
    }
}

/// Decrypted inner payload inside `BitchatWirePacket` when `msg_type == 0x11` (`noiseEncrypted`).
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum BitchatNoisePayload {
    PrivateMessage(BitchatPrivateMessage),
    ReadReceipt(String),
    Delivered(String),
}

impl BitchatNoisePayload {
    pub fn encode(&self) -> Result<Vec<u8>, EngineError> {
        match self {
            Self::PrivateMessage(pm) => {
                let tlv = pm.encode_tlv()?;
                let mut out = Vec::with_capacity(1 + tlv.len());
                out.push(BITCHAT_NOISE_PAYLOAD_PRIVATE_MESSAGE);
                out.extend_from_slice(&tlv);
                Ok(out)
            }
            Self::ReadReceipt(mid) => {
                let mut out = Vec::with_capacity(1 + mid.len());
                out.push(BITCHAT_NOISE_PAYLOAD_READ_RECEIPT);
                out.extend_from_slice(mid.as_bytes());
                Ok(out)
            }
            Self::Delivered(mid) => {
                let mut out = Vec::with_capacity(1 + mid.len());
                out.push(BITCHAT_NOISE_PAYLOAD_DELIVERED);
                out.extend_from_slice(mid.as_bytes());
                Ok(out)
            }
        }
    }

    pub fn decode(data: &[u8]) -> Result<Self, EngineError> {
        let (&kind, rest) = data.split_first().ok_or(EngineError::InvalidRequest)?;
        match kind {
            BITCHAT_NOISE_PAYLOAD_PRIVATE_MESSAGE => Ok(Self::PrivateMessage(
                BitchatPrivateMessage::decode_tlv(rest)?,
            )),
            BITCHAT_NOISE_PAYLOAD_READ_RECEIPT => Ok(Self::ReadReceipt(
                std::str::from_utf8(rest)
                    .map_err(|_| EngineError::InvalidRequest)?
                    .to_owned(),
            )),
            BITCHAT_NOISE_PAYLOAD_DELIVERED => Ok(Self::Delivered(
                std::str::from_utf8(rest)
                    .map_err(|_| EngineError::InvalidRequest)?
                    .to_owned(),
            )),
            _ => Err(EngineError::InvalidRequest),
        }
    }
}

/// Builds a signed `AnnouncementPacket` (`type = 0x01`) for the local identity.
pub fn build_signed_bitchat_announcement(
    nickname: &str,
    noise_pub: &[u8; 32],
    ed25519_secret: &[u8; 32],
    timestamp_ms: u64,
    ttl: u8,
) -> Result<BitchatWirePacket, EngineError> {
    let signing_key = SigningKey::from_bytes(ed25519_secret);
    let sign_pub = signing_key.verifying_key().to_bytes();
    let ann = BitchatAnnouncement {
        nickname: nickname.to_owned(),
        noise_public_key: *noise_pub,
        signing_public_key: sign_pub,
        direct_neighbors: Vec::new(),
    };
    let mut pkt = BitchatWirePacket {
        version: BITCHAT_WIRE_VERSION_V1,
        msg_type: BITCHAT_TYPE_ANNOUNCE,
        ttl,
        timestamp_ms,
        sender_id: bitchat_peer_id_from_noise_pub(noise_pub),
        recipient_id: None,
        payload: ann.encode_tlv()?,
        signature: None,
        is_compressed: false,
    };
    pkt.sign(ed25519_secret)?;
    Ok(pkt)
}
