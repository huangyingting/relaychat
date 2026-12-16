use aes_gcm::aead::{Aead, KeyInit, Payload};
use aes_gcm::{Aes256Gcm, Nonce as AesNonce};
use argon2::{Algorithm, Argon2, Params, Version};
use base64::Engine;
use base64::engine::general_purpose::{STANDARD as BASE64_STD, URL_SAFE_NO_PAD as BASE64_URL};
use chacha20poly1305::{ChaCha20Poly1305, Key as ChaChaKey, Nonce as ChaChaNonce};
use ed25519_dalek::{Signer, SigningKey, VerifyingKey};
use hkdf::Hkdf;
use hmac::{Hmac, Mac};
use nostr::nips::nip49::{EncryptedSecretKey, KeySecurity};
use nostr_sdk::prelude::*;
use rand::RngCore;
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use zeroize::{Zeroize, Zeroizing};

use crate::session::EngineError;

const FIELD_ENVELOPE_V2: u8 = 0x02;
const BACKUP_ENVELOPE_V1: u8 = 0xB1;

pub fn random_bytes<const N: usize>() -> [u8; N] {
    let mut out = [0u8; N];
    rand::thread_rng().fill_bytes(&mut out);
    out
}

pub fn sha256_bytes(data: &[u8]) -> [u8; 32] {
    let mut hasher = Sha256::new();
    hasher.update(data);
    hasher.finalize().into()
}

pub fn sha256_hex(data: &[u8]) -> String {
    hex::encode(sha256_bytes(data))
}

pub fn hmac_sha256(key: &[u8], data: &[u8]) -> Result<[u8; 32], EngineError> {
    type HmacSha256 = Hmac<Sha256>;
    let mut mac =
        <HmacSha256 as Mac>::new_from_slice(key).map_err(|_| EngineError::CryptoFailure)?;
    mac.update(data);
    Ok(mac.finalize().into_bytes().into())
}

pub fn derive_subkey(
    master: &[u8; 32],
    context: &[u8],
) -> Result<Zeroizing<[u8; 32]>, EngineError> {
    let hk = Hkdf::<Sha256>::new(Some(b"relaychat-hkdf-v1"), master);
    let mut okm = Zeroizing::new([0u8; 32]);
    hk.expand(context, okm.as_mut())
        .map_err(|_| EngineError::CryptoFailure)?;
    Ok(okm)
}

fn field_aad_v2(account_id: &str, table: &str, row_id: &str) -> String {
    format!(
        "relaychat:v2:{}:{account_id}:{}:{table}:{}:{row_id}",
        account_id.len(),
        table.len(),
        row_id.len()
    )
}

/// Versioned ChaCha20-Poly1305 envelope: `[0x02 || 12B nonce || ciphertext+16B tag]`
/// with length-prefixed AAD (`field_aad_v2`).
/// Output is always >= 29 bytes, satisfying `schema/client.sql` >= 16-byte cipher checks.
pub fn encrypt_field(
    projection_key: &[u8; 32],
    account_id: &str,
    table: &str,
    row_id: &str,
    plaintext: &[u8],
) -> Result<Vec<u8>, EngineError> {
    let cipher = ChaCha20Poly1305::new(ChaChaKey::from_slice(projection_key));
    let nonce_bytes = random_bytes::<12>();
    let aad = field_aad_v2(account_id, table, row_id);
    let ciphertext = cipher
        .encrypt(
            ChaChaNonce::from_slice(&nonce_bytes),
            Payload {
                msg: plaintext,
                aad: aad.as_bytes(),
            },
        )
        .map_err(|_| EngineError::CryptoFailure)?;
    let mut envelope = Vec::with_capacity(1 + 12 + ciphertext.len());
    envelope.push(FIELD_ENVELOPE_V2);
    envelope.extend_from_slice(&nonce_bytes);
    envelope.extend_from_slice(&ciphertext);
    Ok(envelope)
}

pub fn decrypt_field(
    projection_key: &[u8; 32],
    account_id: &str,
    table: &str,
    row_id: &str,
    envelope: &[u8],
) -> Result<Vec<u8>, EngineError> {
    if envelope.len() < 1 + 12 + 16 || envelope[0] != FIELD_ENVELOPE_V2 {
        return Err(EngineError::CryptoFailure);
    }
    let aad = field_aad_v2(account_id, table, row_id);
    let cipher = ChaCha20Poly1305::new(ChaChaKey::from_slice(projection_key));
    let nonce = ChaChaNonce::from_slice(&envelope[1..13]);
    cipher
        .decrypt(
            nonce,
            Payload {
                msg: &envelope[13..],
                aad: aad.as_bytes(),
            },
        )
        .map_err(|_| EngineError::CryptoFailure)
}

fn explicit_argon2id() -> Result<Argon2<'static>, EngineError> {
    // Explicit OWASP minimum Argon2id parameters (19 MiB, t=2, p=1, 32-byte output)
    let params = Params::new(19_456, 2, 1, Some(32)).map_err(|_| EngineError::CryptoFailure)?;
    Ok(Argon2::new(Algorithm::Argon2id, Version::V0x13, params))
}

pub fn derive_passphrase_key(
    passphrase: &str,
    salt: &[u8; 16],
) -> Result<Zeroizing<[u8; 32]>, EngineError> {
    if passphrase.len() < 8 || passphrase.len() > 512 {
        return Err(EngineError::InvalidRequest);
    }
    let mut out = Zeroizing::new([0u8; 32]);
    explicit_argon2id()?
        .hash_password_into(passphrase.as_bytes(), salt, out.as_mut())
        .map_err(|_| EngineError::CryptoFailure)?;
    Ok(out)
}

pub fn hash_pin_argon2id(pin: &str, salt: &[u8; 16]) -> Result<Zeroizing<[u8; 32]>, EngineError> {
    let trimmed = pin.trim();
    if trimmed.len() < 4 || trimmed.len() > 64 || trimmed.chars().any(char::is_control) {
        return Err(EngineError::InvalidRequest);
    }
    let mut out = Zeroizing::new([0u8; 32]);
    explicit_argon2id()?
        .hash_password_into(trimmed.as_bytes(), salt, out.as_mut())
        .map_err(|_| EngineError::CryptoFailure)?;
    Ok(out)
}

/// Derives a two-factor AEAD wrap key combining the hardware-backed OS vault subkey
/// AND the user's Vault PIN via Argon2id(pin, wrap_salt) + HKDF-SHA256.
/// `wrap_salt` MUST be independent of the verifier salt stored in `engine_account_locks`
/// so the stored verifier hash can never derive the wrap key (Alert #1).
pub fn derive_pin_wrap_key(
    vault_subkey: &[u8; 32],
    pin: &str,
    wrap_salt: &[u8; 16],
) -> Result<Zeroizing<[u8; 32]>, EngineError> {
    let pin_ikm = hash_pin_argon2id(pin, wrap_salt)?;
    let mut combined = Zeroizing::new([0u8; 64]);
    combined[..32].copy_from_slice(vault_subkey);
    combined[32..].copy_from_slice(pin_ikm.as_ref());
    let hk = Hkdf::<Sha256>::new(Some(b"relaychat-pin-wrap-v1"), combined.as_ref());
    let mut okm = Zeroizing::new([0u8; 32]);
    hk.expand(b"account-secrets-pin1", okm.as_mut())
        .map_err(|_| EngineError::CryptoFailure)?;
    Ok(okm)
}

pub fn constant_time_eq_32(a: &[u8; 32], b: &[u8; 32]) -> bool {
    let mut diff = 0u8;
    for i in 0..32 {
        diff |= a[i] ^ b[i];
    }
    diff == 0
}

pub fn encrypt_portable_backup(
    passphrase: &str,
    payload_json: &[u8],
) -> Result<String, EngineError> {
    if payload_json.is_empty() || payload_json.len() > 24 * 1024 * 1024 {
        return Err(EngineError::PayloadTooLarge);
    }
    let salt = random_bytes::<16>();
    let key = derive_passphrase_key(passphrase, &salt)?;
    let cipher = ChaCha20Poly1305::new(ChaChaKey::from_slice(key.as_ref()));
    let nonce = random_bytes::<12>();
    let ciphertext = cipher
        .encrypt(
            ChaChaNonce::from_slice(&nonce),
            Payload {
                msg: payload_json,
                aad: b"relaychat:backup:v1",
            },
        )
        .map_err(|_| EngineError::CryptoFailure)?;
    let mut raw = Zeroizing::new(Vec::with_capacity(1 + 16 + 12 + ciphertext.len()));
    raw.push(BACKUP_ENVELOPE_V1);
    raw.extend_from_slice(&salt);
    raw.extend_from_slice(&nonce);
    raw.extend_from_slice(&ciphertext);
    Ok(BASE64_URL.encode(&*raw))
}

pub fn decrypt_portable_backup(
    passphrase: &str,
    encoded: &str,
) -> Result<Zeroizing<Vec<u8>>, EngineError> {
    let trimmed = encoded.trim();
    if trimmed.is_empty() || trimmed.len() > 33_554_432 {
        return Err(EngineError::PayloadTooLarge);
    }
    let raw = BASE64_URL
        .decode(trimmed)
        .map_err(|_| EngineError::InvalidRequest)?;
    if raw.len() < 1 + 16 + 12 + 16 || raw[0] != BACKUP_ENVELOPE_V1 {
        return Err(EngineError::CryptoFailure);
    }
    let mut salt = Zeroizing::new([0u8; 16]);
    salt.copy_from_slice(&raw[1..17]);
    let key = derive_passphrase_key(passphrase, &salt)?;
    let cipher = ChaCha20Poly1305::new(ChaChaKey::from_slice(key.as_ref()));
    let plaintext = cipher
        .decrypt(
            ChaChaNonce::from_slice(&raw[17..29]),
            Payload {
                msg: &raw[29..],
                aad: b"relaychat:backup:v1",
            },
        )
        .map_err(|_| EngineError::CryptoFailure)?;
    Ok(Zeroizing::new(plaintext))
}

/// NIP-49 encrypted secret key (`ncryptsec1...`) export/import for standard Nostr backup interop.
pub fn export_nip49_ncryptsec(keys: &Keys, password: &str) -> Result<String, EngineError> {
    if password.len() < 8 || password.len() > 512 {
        return Err(EngineError::InvalidRequest);
    }
    let encrypted = EncryptedSecretKey::new(keys.secret_key(), password, 16, KeySecurity::Medium)
        .map_err(|_| EngineError::CryptoFailure)?;
    encrypted
        .to_bech32()
        .map_err(|_| EngineError::CryptoFailure)
}

pub fn parse_nostr_secret(input: &str, password: Option<&str>) -> Result<Keys, EngineError> {
    let trimmed = input.trim();
    if trimmed.is_empty() || trimmed.len() > 512 {
        return Err(EngineError::InvalidRequest);
    }
    if trimmed.starts_with("ncryptsec1") {
        let pass = password
            .filter(|p| !p.is_empty() && p.len() <= 512)
            .ok_or(EngineError::InvalidRequest)?;
        let encrypted =
            EncryptedSecretKey::from_bech32(trimmed).map_err(|_| EngineError::InvalidRequest)?;
        let secret = encrypted
            .decrypt(pass)
            .map_err(|_| EngineError::CryptoFailure)?;
        return Ok(Keys::new(secret));
    }
    SecretKey::parse(trimmed)
        .map(Keys::new)
        .map_err(|_| EngineError::InvalidRequest)
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct EncryptedBlobMaterial {
    pub ciphertext: Vec<u8>,
    pub key_hex: String,
    pub nonce_hex: String,
    pub ciphertext_sha256: String,
    pub plaintext_sha256: String,
}

impl Drop for EncryptedBlobMaterial {
    fn drop(&mut self) {
        self.key_hex.zeroize();
        self.nonce_hex.zeroize();
    }
}

/// NIP-17 kind-15 AES-256-GCM attachment encryption with fresh per-blob key and 12-byte nonce.
pub fn encrypt_attachment_aes256gcm(
    plaintext: &[u8],
) -> Result<EncryptedBlobMaterial, EngineError> {
    if plaintext.is_empty() {
        return Err(EngineError::EmptyMessage);
    }
    let key = Zeroizing::new(random_bytes::<32>());
    let nonce = random_bytes::<12>();
    let cipher = Aes256Gcm::new_from_slice(key.as_ref()).map_err(|_| EngineError::CryptoFailure)?;
    let ciphertext = cipher
        .encrypt(AesNonce::from_slice(&nonce), plaintext)
        .map_err(|_| EngineError::CryptoFailure)?;
    let ciphertext_sha256 = sha256_hex(&ciphertext);
    let plaintext_sha256 = sha256_hex(plaintext);
    Ok(EncryptedBlobMaterial {
        ciphertext,
        key_hex: hex::encode(key.as_ref()),
        nonce_hex: hex::encode(nonce),
        ciphertext_sha256,
        plaintext_sha256,
    })
}

fn decode_sha256_hex_32(digest_hex: &str) -> Result<[u8; 32], EngineError> {
    let raw = hex::decode(digest_hex.trim()).map_err(|_| EngineError::CryptoFailure)?;
    if raw.len() != 32 {
        return Err(EngineError::CryptoFailure);
    }
    let mut arr = [0u8; 32];
    arr.copy_from_slice(&raw);
    Ok(arr)
}

pub fn decrypt_attachment_aes256gcm(
    ciphertext: &[u8],
    key_hex: &str,
    nonce_hex: &str,
    expected_ciphertext_sha256: &str,
    expected_plaintext_sha256: Option<&str>,
) -> Result<Vec<u8>, EngineError> {
    let expected_cipher = decode_sha256_hex_32(expected_ciphertext_sha256)?;
    let actual_cipher = sha256_bytes(ciphertext);
    if !constant_time_eq_32(&actual_cipher, &expected_cipher) {
        return Err(EngineError::CryptoFailure);
    }
    let key_vec = Zeroizing::new(hex::decode(key_hex).map_err(|_| EngineError::CryptoFailure)?);
    let nonce_vec = hex::decode(nonce_hex).map_err(|_| EngineError::CryptoFailure)?;
    if key_vec.len() != 32 || nonce_vec.len() != 12 {
        return Err(EngineError::CryptoFailure);
    }
    let cipher = Aes256Gcm::new_from_slice(&key_vec).map_err(|_| EngineError::CryptoFailure)?;
    let plaintext = cipher
        .decrypt(AesNonce::from_slice(&nonce_vec), ciphertext)
        .map_err(|_| EngineError::CryptoFailure)?;
    if let Some(expected_plain_hex) = expected_plaintext_sha256 {
        let expected_plain = decode_sha256_hex_32(expected_plain_hex)?;
        let actual_plain = sha256_bytes(&plaintext);
        if !constant_time_eq_32(&actual_plain, &expected_plain) {
            return Err(EngineError::CryptoFailure);
        }
    }
    Ok(plaintext)
}

/// NIP-98 HTTP Auth (`kind 27235`) with mandatory payload SHA-256 binding, standard base64.
pub fn build_nip98_authorization(
    keys: &Keys,
    exact_url: &str,
    method: &str,
    body: &[u8],
) -> Result<String, EngineError> {
    let u_tag = Tag::parse(["u", exact_url]).map_err(|_| EngineError::InvalidRequest)?;
    let m_tag = Tag::parse(["method", &method.to_ascii_uppercase()])
        .map_err(|_| EngineError::InvalidRequest)?;
    let payload_hash = sha256_hex(body);
    let p_tag = Tag::parse(["payload", &payload_hash]).map_err(|_| EngineError::InvalidRequest)?;
    let event = EventBuilder::new(Kind::HttpAuth, "")
        .tags([u_tag, m_tag, p_tag])
        .finalize(keys)
        .map_err(|_| EngineError::CryptoFailure)?;
    Ok(format!("Nostr {}", BASE64_STD.encode(event.as_json())))
}

/// Blossom BUD-11 Authorization (`kind 24242`), base64url unpadded, scoped to server/x/action/expiration.
pub fn build_bud11_authorization(
    keys: &Keys,
    server_origin: &str,
    action: &str,
    ciphertext_sha256: &str,
    ttl_secs: u64,
) -> Result<String, EngineError> {
    if !matches!(action, "upload" | "get" | "delete" | "list") {
        return Err(EngineError::InvalidRequest);
    }
    let exp = Timestamp::now()
        .as_secs()
        .saturating_add(ttl_secs.clamp(30, 600));
    let mut tags = vec![
        Tag::parse(["t", action]).map_err(|_| EngineError::InvalidRequest)?,
        Tag::parse(["expiration", &exp.to_string()]).map_err(|_| EngineError::InvalidRequest)?,
        Tag::parse(["server", server_origin]).map_err(|_| EngineError::InvalidRequest)?,
    ];
    if !ciphertext_sha256.is_empty() {
        tags.push(Tag::parse(["x", ciphertext_sha256]).map_err(|_| EngineError::InvalidRequest)?);
    }
    let event = EventBuilder::new(Kind::Custom(24242), format!("Blossom {action}"))
        .tags(tags)
        .finalize(keys)
        .map_err(|_| EngineError::CryptoFailure)?;
    Ok(format!("Nostr {}", BASE64_URL.encode(event.as_json())))
}

pub fn generate_ed25519_device_keypair() -> (Zeroizing<[u8; 32]>, String) {
    let secret = Zeroizing::new(random_bytes::<32>());
    let signing = SigningKey::from_bytes(&secret);
    let pub_b64 = BASE64_URL.encode(signing.verifying_key().as_bytes());
    (secret, pub_b64)
}

pub fn ed25519_public_b64(secret: &[u8; 32]) -> String {
    let signing = SigningKey::from_bytes(secret);
    BASE64_URL.encode(signing.verifying_key().as_bytes())
}

/// Signs an EdDSA compact JWS binding `(challenge_id, nonce, audience, nostr_public_key, exp)`.
pub fn sign_device_proof_jws(
    device_secret: &[u8; 32],
    challenge_id: &str,
    nonce: &str,
    audience: &str,
    nostr_public_key: &str,
    exp_unix: u64,
) -> Result<String, EngineError> {
    let signing = SigningKey::from_bytes(device_secret);
    let pub_b64 = BASE64_URL.encode(signing.verifying_key().as_bytes());
    let header = serde_json::json!({"alg": "EdDSA", "typ": "JWT"});
    let payload = serde_json::json!({
        "challenge_id": challenge_id,
        "nonce": nonce,
        "aud": audience,
        "nostr_public_key": nostr_public_key,
        "device_public_key": pub_b64,
        "exp": exp_unix,
    });
    let h_b64 = BASE64_URL.encode(header.to_string());
    let p_b64 = BASE64_URL.encode(payload.to_string());
    let signing_input = format!("{h_b64}.{p_b64}");
    let sig = signing.sign(signing_input.as_bytes());
    Ok(format!(
        "{signing_input}.{}",
        BASE64_URL.encode(sig.to_bytes())
    ))
}

pub fn sign_ed25519_detached(secret: &[u8; 32], message: &[u8]) -> [u8; 64] {
    let signing = SigningKey::from_bytes(secret);
    signing.sign(message).to_bytes()
}

pub fn verify_ed25519_detached(
    public_key: &[u8; 32],
    message: &[u8],
    signature: &[u8],
) -> Result<(), EngineError> {
    let vk = VerifyingKey::from_bytes(public_key).map_err(|_| EngineError::CryptoFailure)?;
    let sig =
        ed25519_dalek::Signature::from_slice(signature).map_err(|_| EngineError::CryptoFailure)?;
    vk.verify_strict(message, &sig)
        .map_err(|_| EngineError::CryptoFailure)
}

/// Computes a deterministic Signal-style 60-digit human-readable Safety Number
/// (`12` space-separated 5-digit groups) from two normalized peer public keys/fingerprints.
/// Order-independent: `compute_safety_number(a, b) == compute_safety_number(b, a)`.
pub fn compute_safety_number(key_a: &str, key_b: &str) -> String {
    let a = key_a.trim().to_ascii_lowercase();
    let b = key_b.trim().to_ascii_lowercase();
    let (lo, hi) = if a <= b { (a, b) } else { (b, a) };
    let mut acc = sha256_bytes(format!("relaychat-safety-number-v1:{lo}:{hi}").as_bytes());
    for _ in 0..512 {
        let mut h = Sha256::new();
        h.update(acc);
        h.update(lo.as_bytes());
        h.update(b":");
        h.update(hi.as_bytes());
        acc = h.finalize().into();
    }
    // Extract 12 groups of 5 decimal digits (60 digits total) using two chained hashes
    let acc2 = sha256_bytes(&acc);
    let mut material = [0u8; 64];
    material[..32].copy_from_slice(&acc);
    material[32..].copy_from_slice(&acc2);
    let mut groups = Vec::with_capacity(12);
    for i in 0..12 {
        let off = i * 5;
        let v = ((u64::from(material[off]) << 32)
            | (u64::from(material[off + 1]) << 24)
            | (u64::from(material[off + 2]) << 16)
            | (u64::from(material[off + 3]) << 8)
            | u64::from(material[off + 4]))
            % 100_000;
        groups.push(format!("{v:05}"));
    }
    groups.join(" ")
}
