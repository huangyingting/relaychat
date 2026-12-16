//! Extended Nostr protocol capabilities per `api/nostr-surface.json`:
//! - NIP-00 (`kind 0`) profile metadata publish & parse
//! - NIP-02 (`kind 3`) contacts / follow list publish & parse
//! - NIP-05 (`/.well-known/nostr.json?name=<local>`) DNS identifier verification
//! - NIP-46 (`kind 24133` + NIP-44v2) `bunker://` remote signer RPC client
//! - NIP-65 (`kind 10002`) general read/write relay list publish & parse

use std::time::Duration;

use ::url::Url;
use futures_util::StreamExt;
use nostr_sdk::prelude::*;
use serde::{Deserialize, Serialize};
use uuid::Uuid;

use crate::session::EngineError;

#[derive(Debug, Clone, Default, Serialize, Deserialize, PartialEq, Eq)]
pub struct ProfileMetadataDto {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub name: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub display_name: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub about: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub picture: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub nip05: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub lud16: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct ContactEntryDto {
    pub pubkey: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub relay_url: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub petname: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct RelayPolicyEntryDto {
    pub url: String,
    pub read: bool,
    pub write: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct Nip05VerificationResult {
    pub identifier: String,
    pub pubkey_hex: String,
    pub relays: Vec<String>,
    pub verified: bool,
}

#[derive(Debug, Clone)]
pub struct ParsedBunkerUri {
    pub remote_signer_pubkey: PublicKey,
    pub relays: Vec<String>,
    pub secret: Option<String>,
}

impl Drop for ParsedBunkerUri {
    fn drop(&mut self) {
        if let Some(ref mut sec) = self.secret {
            zeroize::Zeroize::zeroize(sec);
        }
    }
}

/// Unified Nostr signing & NIP-59 GiftWrap abstraction supporting both local keys (`nsec`)
/// and zero-key-exposure NIP-46 remote bunker signers (`bunker://`).
#[derive(Debug, Clone)]
pub enum AccountNostrSigner {
    Local(Keys),
    Nip46 {
        user_pubkey: PublicKey,
        client_keys: Keys,
        bunker: ParsedBunkerUri,
        proxy_addr: Option<std::net::SocketAddr>,
    },
}

fn nip59_random_timestamp() -> Timestamp {
    let tweak_secs = u64::from_le_bytes(crate::crypto::random_bytes::<8>()) % 172_800;
    Timestamp::from_secs(Timestamp::now().as_secs().saturating_sub(tweak_secs))
}

impl AccountNostrSigner {
    pub fn public_key(&self) -> PublicKey {
        match self {
            Self::Local(keys) => keys.public_key(),
            Self::Nip46 { user_pubkey, .. } => *user_pubkey,
        }
    }

    pub fn transport_keys(&self) -> &Keys {
        match self {
            Self::Local(keys) => keys,
            Self::Nip46 { client_keys, .. } => client_keys,
        }
    }

    pub fn local_keys(&self) -> Option<&Keys> {
        match self {
            Self::Local(keys) => Some(keys),
            Self::Nip46 { .. } => None,
        }
    }

    pub async fn sign_builder(&self, builder: EventBuilder) -> Result<Event, EngineError> {
        match self {
            Self::Local(keys) => builder
                .finalize(keys)
                .map_err(|_| EngineError::CryptoFailure),
            Self::Nip46 {
                user_pubkey,
                client_keys,
                bunker,
                proxy_addr,
            } => {
                let unsigned = builder.finalize_unsigned(*user_pubkey);
                let signed_json = nip46_rpc_call_with_proxy(
                    client_keys,
                    bunker,
                    "sign_event",
                    vec![unsigned.as_json()],
                    6000,
                    *proxy_addr,
                )
                .await?;
                let ev = Event::from_json(&signed_json).map_err(|_| EngineError::CryptoFailure)?;
                ev.verify().map_err(|_| EngineError::CryptoFailure)?;
                if ev.pubkey != *user_pubkey
                    || ev.kind != unsigned.kind
                    || ev.content != unsigned.content
                    || ev.tags != unsigned.tags
                    || ev
                        .created_at
                        .as_secs()
                        .abs_diff(unsigned.created_at.as_secs())
                        > 600
                {
                    return Err(EngineError::CryptoFailure);
                }
                Ok(ev)
            }
        }
    }

    pub async fn wrap_nip59_gift(
        &self,
        recipient: PublicKey,
        mut rumor: UnsignedEvent,
    ) -> Result<Event, EngineError> {
        rumor.ensure_id();
        match self {
            Self::Local(keys) => GiftWrapBuilder::new(recipient, rumor)
                .finalize(keys)
                .map_err(|_| EngineError::CryptoFailure),
            Self::Nip46 {
                user_pubkey,
                client_keys,
                bunker,
                proxy_addr,
            } => {
                if rumor.pubkey != *user_pubkey {
                    return Err(EngineError::CryptoFailure);
                }
                let rumor_json = rumor.as_json();
                let seal_cipher = nip46_rpc_call_with_proxy(
                    client_keys,
                    bunker,
                    "nip44_encrypt",
                    vec![recipient.to_hex(), rumor_json],
                    6000,
                    *proxy_addr,
                )
                .await?;
                let seal_ts = nip59_random_timestamp();
                let seal_unsigned = EventBuilder::new(Kind::Seal, seal_cipher)
                    .custom_created_at(seal_ts)
                    .finalize_unsigned(*user_pubkey);
                let signed_seal_json = nip46_rpc_call_with_proxy(
                    client_keys,
                    bunker,
                    "sign_event",
                    vec![seal_unsigned.as_json()],
                    6000,
                    *proxy_addr,
                )
                .await?;
                let seal =
                    Event::from_json(&signed_seal_json).map_err(|_| EngineError::CryptoFailure)?;
                seal.verify().map_err(|_| EngineError::CryptoFailure)?;
                if seal.pubkey != *user_pubkey || seal.kind != Kind::Seal {
                    return Err(EngineError::CryptoFailure);
                }
                let ephem = Keys::generate();
                let gift_cipher = nip44::encrypt(
                    ephem.secret_key(),
                    &recipient,
                    seal.as_json(),
                    nip44::Version::V2,
                )
                .map_err(|_| EngineError::CryptoFailure)?;
                let wrap_ts = nip59_random_timestamp();
                EventBuilder::new(Kind::GiftWrap, gift_cipher)
                    .tag(Tag::public_key(recipient))
                    .custom_created_at(wrap_ts)
                    .finalize(&ephem)
                    .map_err(|_| EngineError::CryptoFailure)
            }
        }
    }

    pub async fn unwrap_nip59_gift(
        &self,
        event: &Event,
    ) -> Result<(PublicKey, UnsignedEvent), EngineError> {
        if event.kind != Kind::GiftWrap || event.as_json().len() > crate::session::MAX_EVENT_BYTES {
            return Err(EngineError::InvalidRequest);
        }
        let my_pk_hex = self.public_key().to_hex();
        if !event.tags.iter().any(|t| {
            let s = t.as_slice();
            s.len() >= 2 && s[0] == "p" && s[1] == my_pk_hex
        }) {
            return Err(EngineError::InvalidRequest);
        }
        let now_secs = Timestamp::now().as_secs();
        for t in event.tags.iter() {
            let s = t.as_slice();
            if s.first().map(String::as_str) == Some("expiration")
                && (s.len() != 2 || !s[1].parse::<u64>().is_ok_and(|exp| exp > now_secs))
            {
                return Err(EngineError::InvalidRequest);
            }
        }
        event.verify().map_err(|_| EngineError::CryptoFailure)?;
        let (seal_json, rumor_decrypt_mode) = match self {
            Self::Local(keys) => {
                let sj = nip44::decrypt(keys.secret_key(), &event.pubkey, &event.content)
                    .map_err(|_| EngineError::CryptoFailure)?;
                (sj, None)
            }
            Self::Nip46 {
                client_keys,
                bunker,
                proxy_addr,
                ..
            } => {
                let sj = nip46_rpc_call_with_proxy(
                    client_keys,
                    bunker,
                    "nip44_decrypt",
                    vec![event.pubkey.to_hex(), event.content.clone()],
                    6000,
                    *proxy_addr,
                )
                .await?;
                (sj, Some((client_keys, bunker, *proxy_addr)))
            }
        };
        if seal_json.len() > crate::session::MAX_EVENT_BYTES {
            return Err(EngineError::PayloadTooLarge);
        }
        let seal = Event::from_json(&seal_json).map_err(|_| EngineError::CryptoFailure)?;
        seal.verify().map_err(|_| EngineError::CryptoFailure)?;
        if seal.kind != Kind::Seal
            || seal.created_at.as_secs() > now_secs.saturating_add(172_800)
            || seal.tags.iter().any(|t| {
                let s = t.as_slice();
                !(s.len() == 2
                    && s[0] == "expiration"
                    && s[1].parse::<u64>().is_ok_and(|exp| exp > now_secs))
            })
        {
            return Err(EngineError::InvalidRequest);
        }
        let rumor_json = match (self, rumor_decrypt_mode) {
            (Self::Local(keys), _) => {
                nip44::decrypt(keys.secret_key(), &seal.pubkey, &seal.content)
                    .map_err(|_| EngineError::CryptoFailure)?
            }
            (_, Some((client_keys, bunker, proxy_addr))) => {
                nip46_rpc_call_with_proxy(
                    client_keys,
                    bunker,
                    "nip44_decrypt",
                    vec![seal.pubkey.to_hex(), seal.content.clone()],
                    6000,
                    proxy_addr,
                )
                .await?
            }
            _ => return Err(EngineError::CryptoFailure),
        };
        if rumor_json.len() > crate::session::MAX_EVENT_BYTES {
            return Err(EngineError::PayloadTooLarge);
        }
        let rumor =
            UnsignedEvent::from_json(&rumor_json).map_err(|_| EngineError::CryptoFailure)?;
        if rumor.pubkey != seal.pubkey {
            return Err(EngineError::CryptoFailure);
        }
        if rumor.tags.len() > 128 || rumor.created_at.as_secs() > now_secs.saturating_add(600) {
            return Err(EngineError::InvalidRequest);
        }
        let mut seen_exp = false;
        let mut has_p_tag = false;
        let mut addressed_to_me = false;
        for t in rumor.tags.iter() {
            let s = t.as_slice();
            if s.iter().any(|part| part.len() > 4096) {
                return Err(EngineError::PayloadTooLarge);
            }
            if s.first().map(String::as_str) == Some("p")
                && let Some(pk_str) = s.get(1)
            {
                has_p_tag = true;
                if PublicKey::from_hex(pk_str.trim()).is_ok_and(|pk| pk.to_hex() == my_pk_hex) {
                    addressed_to_me = true;
                }
            }
            if s.first().map(String::as_str) == Some("expiration") {
                if seen_exp || s.len() != 2 || !s[1].parse::<u64>().is_ok_and(|exp| exp > now_secs)
                {
                    return Err(EngineError::InvalidRequest);
                }
                seen_exp = true;
            }
        }
        if rumor.pubkey != self.public_key() && has_p_tag && !addressed_to_me {
            return Err(EngineError::InvalidRecipient);
        }
        let _ = rumor.id.ok_or(EngineError::InvalidRequest)?;
        rumor.verify_id().map_err(|_| EngineError::CryptoFailure)?;
        Ok((seal.pubkey, rumor))
    }
}

#[derive(Debug, Serialize, Deserialize)]
struct Nip46RpcRequest {
    id: String,
    method: String,
    params: Vec<String>,
}

#[derive(Debug, Serialize, Deserialize)]
struct Nip46RpcResponse {
    id: String,
    #[serde(default)]
    result: Option<String>,
    #[serde(default)]
    error: Option<String>,
}

fn sanitize_profile_field(input: &Option<String>, max_chars: usize) -> Option<String> {
    let raw = input.as_deref()?.trim();
    if raw.is_empty() {
        return None;
    }
    let cleaned: String = raw
        .chars()
        .filter(|c| !c.is_control() || *c == '\n')
        .take(max_chars)
        .collect();
    let trimmed = cleaned.trim();
    (!trimmed.is_empty()).then(|| trimmed.to_owned())
}

fn is_safe_public_avatar_url(u: &str) -> bool {
    let Ok(parsed) = Url::parse(u) else {
        return false;
    };
    if !matches!(parsed.scheme(), "https" | "http")
        || !parsed.username().is_empty()
        || parsed.password().is_some()
        || parsed.fragment().is_some()
    {
        return false;
    }
    let Some(host) = parsed.host_str() else {
        return false;
    };
    let bare = host.trim_start_matches('[').trim_end_matches(']');
    if bare.eq_ignore_ascii_case("localhost") {
        return false;
    }
    if let Ok(ip) = bare.parse::<std::net::IpAddr>()
        && is_ssrf_blocked_ip(ip, false)
    {
        return false;
    }
    true
}

pub fn sanitize_profile_metadata(
    meta: &ProfileMetadataDto,
) -> Result<ProfileMetadataDto, EngineError> {
    let picture = match sanitize_profile_field(&meta.picture, 1024) {
        Some(u) => {
            if !is_safe_public_avatar_url(&u) {
                return Err(EngineError::InvalidRequest);
            }
            Some(u)
        }
        None => None,
    };
    Ok(ProfileMetadataDto {
        name: sanitize_profile_field(&meta.name, 128),
        display_name: sanitize_profile_field(&meta.display_name, 128),
        about: sanitize_profile_field(&meta.about, 2048),
        picture,
        nip05: sanitize_profile_field(&meta.nip05, 256),
        lud16: sanitize_profile_field(&meta.lud16, 256),
    })
}

/// Builds a signed NIP-00 `kind 0` metadata event.
pub fn build_kind0_metadata_event(
    keys: &Keys,
    meta: &ProfileMetadataDto,
) -> Result<Event, EngineError> {
    let clean = sanitize_profile_metadata(meta)?;
    let json_content = serde_json::to_string(&clean).map_err(|_| EngineError::InvalidRequest)?;
    EventBuilder::new(Kind::Metadata, json_content)
        .finalize(keys)
        .map_err(|_| EngineError::CryptoFailure)
}

/// Parses a `kind 0` metadata event into `ProfileMetadataDto`.
pub fn parse_kind0_metadata_event(event: &Event) -> Result<ProfileMetadataDto, EngineError> {
    if event.kind != Kind::Metadata || event.content.len() > 32_768 {
        return Err(EngineError::InvalidRequest);
    }
    event.verify().map_err(|_| EngineError::CryptoFailure)?;
    let raw: ProfileMetadataDto =
        serde_json::from_str(&event.content).map_err(|_| EngineError::InvalidRequest)?;
    Ok(ProfileMetadataDto {
        name: sanitize_profile_field(&raw.name, 128),
        display_name: sanitize_profile_field(&raw.display_name, 128),
        about: sanitize_profile_field(&raw.about, 2048),
        picture: sanitize_profile_field(&raw.picture, 1024)
            .filter(|u| is_safe_public_avatar_url(u)),
        nip05: sanitize_profile_field(&raw.nip05, 256),
        lud16: sanitize_profile_field(&raw.lud16, 256),
    })
}

/// Builds a signed NIP-02 `kind 3` contact list event.
pub fn build_kind3_contacts_event(
    keys: &Keys,
    contacts: &[ContactEntryDto],
) -> Result<Event, EngineError> {
    if contacts.len() > 4096 {
        return Err(EngineError::ResourceLimit);
    }
    let mut seen_pks = std::collections::HashSet::with_capacity(contacts.len());
    let mut tags = Vec::with_capacity(contacts.len());
    for c in contacts {
        let pk = PublicKey::from_hex(c.pubkey.trim())
            .or_else(|_| PublicKey::from_bech32(c.pubkey.trim()))
            .map_err(|_| EngineError::InvalidRecipient)?;
        let pk_hex = pk.to_hex();
        if !seen_pks.insert(pk_hex.clone()) {
            continue;
        }
        let clean_relay = c
            .relay_url
            .as_deref()
            .map(str::trim)
            .filter(|r| !r.is_empty())
            .map(|r| {
                if is_valid_nostr_relay_url(r) {
                    Ok(r.to_owned())
                } else {
                    Err(EngineError::InvalidRelay)
                }
            })
            .transpose()?;
        let clean_petname = c.petname.as_deref().and_then(|p| {
            let s: String = p
                .trim()
                .chars()
                .filter(|ch| !ch.is_control())
                .take(128)
                .collect();
            (!s.is_empty()).then_some(s)
        });
        let mut raw = vec!["p".to_owned(), pk_hex];
        if clean_relay.is_some() || clean_petname.is_some() {
            raw.push(clean_relay.unwrap_or_default());
        }
        if let Some(pet) = clean_petname {
            raw.push(pet);
        }
        tags.push(Tag::parse(raw).map_err(|_| EngineError::InvalidRequest)?);
    }
    EventBuilder::new(Kind::ContactList, "")
        .tags(tags)
        .finalize(keys)
        .map_err(|_| EngineError::CryptoFailure)
}

/// Parses `p` tags from a NIP-02 `kind 3` contact list event.
pub fn parse_kind3_contacts_event(event: &Event) -> Vec<ContactEntryDto> {
    if event.kind != Kind::ContactList || event.verify().is_err() {
        return Vec::new();
    }
    let mut seen_pks = std::collections::HashSet::new();
    let mut out = Vec::new();
    for tag in event.tags.iter().take(4096) {
        let slice = tag.as_slice();
        if slice.first().map(String::as_str) == Some("p")
            && let Some(pk_raw) = slice.get(1)
            && let Ok(pk) = PublicKey::from_hex(pk_raw.trim())
        {
            let pk_hex = pk.to_hex();
            if !seen_pks.insert(pk_hex.clone()) {
                continue;
            }
            let relay_url = slice
                .get(2)
                .map(|s| s.trim())
                .filter(|s| !s.is_empty() && is_valid_nostr_relay_url(s))
                .map(str::to_owned);
            let petname = slice.get(3).and_then(|s| {
                let clean: String = s
                    .trim()
                    .chars()
                    .filter(|c| !c.is_control())
                    .take(128)
                    .collect();
                (!clean.is_empty()).then_some(clean)
            });
            out.push(ContactEntryDto {
                pubkey: pk_hex,
                relay_url,
                petname,
            });
        }
    }
    out
}

pub fn normalize_nostr_relay_url(input: &str) -> Option<String> {
    if !is_valid_nostr_relay_url(input) {
        return None;
    }
    let trimmed = input.trim();
    let parsed = Url::parse(trimmed).ok()?;
    let mut out = parsed.to_string();
    if !trimmed.ends_with('/')
        && parsed.path() == "/"
        && parsed.query().is_none()
        && out.ends_with('/')
    {
        out.pop();
    }
    Some(out)
}

pub fn is_valid_nostr_relay_url(input: &str) -> bool {
    let trimmed = input.trim();
    if trimmed.is_empty() || trimmed.len() > 512 {
        return false;
    }
    let Ok(parsed) = Url::parse(trimmed) else {
        return false;
    };
    if !parsed.username().is_empty()
        || parsed.password().is_some()
        || parsed.fragment().is_some()
        || parsed.host().is_none()
    {
        return false;
    }
    let loopback = match parsed.host() {
        Some(::url::Host::Ipv4(ip)) => {
            if !ip.is_loopback() && is_ssrf_blocked_ip(std::net::IpAddr::V4(ip), false) {
                return false;
            }
            ip.is_loopback()
        }
        Some(::url::Host::Ipv6(ip)) => {
            if !ip.is_loopback() && is_ssrf_blocked_ip(std::net::IpAddr::V6(ip), false) {
                return false;
            }
            ip.is_loopback()
        }
        Some(::url::Host::Domain(d)) => d.eq_ignore_ascii_case("localhost"),
        None => false,
    };
    parsed.scheme() == "wss" || (parsed.scheme() == "ws" && loopback)
}

pub fn normalize_and_dedup_nip65_entries(
    entries: &[RelayPolicyEntryDto],
) -> Result<Vec<RelayPolicyEntryDto>, EngineError> {
    if entries.len() > 64 {
        return Err(EngineError::ResourceLimit);
    }
    let mut merged: Vec<RelayPolicyEntryDto> = Vec::with_capacity(entries.len());
    for entry in entries {
        let norm = normalize_nostr_relay_url(&entry.url).ok_or(EngineError::InvalidRelay)?;
        if !entry.read && !entry.write {
            continue;
        }
        if let Some(existing) = merged.iter_mut().find(|e| e.url == norm) {
            existing.read |= entry.read;
            existing.write |= entry.write;
        } else {
            merged.push(RelayPolicyEntryDto {
                url: norm,
                read: entry.read,
                write: entry.write,
            });
        }
    }
    Ok(merged)
}

/// Builds a signed NIP-65 `kind 10002` relay list metadata event (`["r", url, "read"|"write"]`).
pub fn build_kind10002_relay_list_event(
    keys: &Keys,
    entries: &[RelayPolicyEntryDto],
) -> Result<Event, EngineError> {
    let deduped = normalize_and_dedup_nip65_entries(entries)?;
    let mut tags = Vec::with_capacity(deduped.len());
    for entry in deduped {
        let raw = match (entry.read, entry.write) {
            (true, true) => vec!["r".to_owned(), entry.url],
            (true, false) => vec!["r".to_owned(), entry.url, "read".to_owned()],
            (false, true) => vec!["r".to_owned(), entry.url, "write".to_owned()],
            (false, false) => continue,
        };
        tags.push(Tag::parse(raw).map_err(|_| EngineError::InvalidRelay)?);
    }
    EventBuilder::new(Kind::Custom(10002), "")
        .tags(tags)
        .finalize(keys)
        .map_err(|_| EngineError::CryptoFailure)
}

/// Parses a NIP-65 `kind 10002` relay list event.
pub fn parse_kind10002_relay_list_event(event: &Event) -> Vec<RelayPolicyEntryDto> {
    if event.kind.as_u16() != 10002 || event.verify().is_err() {
        return Vec::new();
    }
    let mut out: Vec<RelayPolicyEntryDto> = Vec::new();
    for tag in event.tags.iter().take(64) {
        let slice = tag.as_slice();
        if slice.first().map(String::as_str) == Some("r")
            && let Some(url) = slice.get(1)
        {
            let Some(norm) = normalize_nostr_relay_url(url) else {
                continue;
            };
            let (read, write) = match slice.get(2).map(String::as_str) {
                Some("read") => (true, false),
                Some("write") => (false, true),
                None => (true, true),
                _ => continue,
            };
            if let Some(existing) = out.iter_mut().find(|e| e.url == norm) {
                existing.read |= read;
                existing.write |= write;
            } else {
                out.push(RelayPolicyEntryDto {
                    url: norm,
                    read,
                    write,
                });
            }
        }
    }
    out
}

/// Validates an untrusted relay URL discovered from a peer's `kind 10050` or NIP-05 record,
/// enforcing `wss://` on non-loopback hosts and blocking RFC1918/CGNAT/link-local/metadata SSRF IPs.
pub async fn is_safe_discovered_relay_url(input: &str, allow_loopback: bool) -> bool {
    let trimmed = input.trim();
    if trimmed.len() > 512 || !is_valid_nostr_relay_url(trimmed) {
        return false;
    }
    let Ok(parsed) = Url::parse(trimmed) else {
        return false;
    };
    if parsed.query().is_some() {
        return false;
    }
    let Some(host) = parsed.host_str() else {
        return false;
    };
    let bare = host.trim_start_matches('[').trim_end_matches(']');
    if bare.eq_ignore_ascii_case("localhost") {
        return allow_loopback;
    }
    if let Ok(ip) = bare.parse::<std::net::IpAddr>() {
        return !is_ssrf_blocked_ip(ip, allow_loopback);
    }
    if crate::active_socks5_proxy().is_some() {
        // Avoid leaking DNS queries to the local resolver when a SOCKS5/Tor proxy is active.
        let lower = bare.to_ascii_lowercase();
        return !lower.ends_with(".local") && !lower.ends_with(".internal");
    }
    let port = parsed.port_or_known_default().unwrap_or(443);
    let Ok(Ok(addrs)) = tokio::time::timeout(
        Duration::from_secs(2),
        tokio::net::lookup_host((bare, port)),
    )
    .await
    else {
        return false;
    };
    let resolved: Vec<std::net::SocketAddr> = addrs.collect();
    !resolved.is_empty()
        && resolved
            .iter()
            .all(|sa| !is_ssrf_blocked_ip(sa.ip(), allow_loopback))
}

pub fn is_ssrf_blocked_ip(ip: std::net::IpAddr, allow_loopback: bool) -> bool {
    match ip {
        std::net::IpAddr::V4(v4) => {
            if v4.is_loopback() {
                return !allow_loopback;
            }
            let octets = v4.octets();
            v4.is_private()
                || v4.is_link_local()
                || v4.is_broadcast()
                || v4.is_multicast()
                || v4.is_unspecified()
                || (octets[0] == 100 && (octets[1] & 0b1100_0000) == 0b0100_0000)
                || (octets[0] == 192 && octets[1] == 0 && octets[2] == 0)
                || (octets[0] == 198 && (octets[1] == 18 || octets[1] == 19))
                || octets[0] >= 240
        }
        std::net::IpAddr::V6(v6) => {
            if let Some(mapped_v4) = v6.to_ipv4_mapped() {
                return is_ssrf_blocked_ip(std::net::IpAddr::V4(mapped_v4), allow_loopback);
            }
            if v6.is_loopback() {
                return !allow_loopback;
            }
            let segs = v6.segments();
            // IPv4-compatible ::a.b.c.d (deprecated RFC 4291) & IPv4-translated ::ffff:0:a.b.c.d (RFC 2765)
            if (segs[0..6] == [0, 0, 0, 0, 0, 0] && (segs[6] != 0 || segs[7] > 1))
                || (segs[0..4] == [0, 0, 0, 0] && segs[4] == 0xffff && segs[5] == 0)
            {
                let embedded_v4 = std::net::Ipv4Addr::new(
                    (segs[6] >> 8) as u8,
                    segs[6] as u8,
                    (segs[7] >> 8) as u8,
                    segs[7] as u8,
                );
                return is_ssrf_blocked_ip(std::net::IpAddr::V4(embedded_v4), allow_loopback);
            }
            // NAT64 Well-Known (64:ff9b::/96, RFC 6052) & Local-Use (64:ff9b:1::/48, RFC 8215),
            // 6to4 (2002::/16, RFC 3056), Teredo (2001:0000::/32, RFC 4380), Discard (0100::/64, RFC 6666)
            let is_nat64 = segs[0] == 0x0064
                && segs[1] == 0xff9b
                && (segs[2..6] == [0, 0, 0, 0] || segs[2] == 0x0001);
            let is_6to4 = segs[0] == 0x2002;
            let is_teredo = segs[0] == 0x2001 && segs[1] == 0x0000;
            let is_discard = segs[0..4] == [0x0100, 0, 0, 0];
            v6.is_unspecified()
                || v6.is_multicast()
                || (segs[0] & 0xfe00) == 0xfc00
                || (segs[0] & 0xffc0) == 0xfe80
                || (segs[0] == 0x2001 && segs[1] == 0x0db8)
                || is_nat64
                || is_6to4
                || is_teredo
                || is_discard
        }
    }
}

/// Verifies a NIP-05 identifier (`alice@example.com` or `example.com`) against
/// `/.well-known/nostr.json?name=<local>`. Allows `http://127.0.0.1:<port>` / `localhost`
/// when `allow_loopback_http` is enabled for deterministic local testing.
pub async fn verify_nip05_identifier(
    identifier: &str,
    expected_pubkey_hex: Option<&str>,
    allow_loopback_http: bool,
) -> Result<Nip05VerificationResult, EngineError> {
    let trimmed = identifier.trim();
    if trimmed.is_empty() {
        return Err(EngineError::InvalidRequest);
    }
    let (local_part, domain_part) = match trimmed.split_once('@') {
        Some((l, d)) => (l.trim(), d.trim()),
        None => ("_", trimmed),
    };
    if local_part.is_empty()
        || local_part.len() > 64
        || domain_part.is_empty()
        || domain_part.len() > 253
        || domain_part.contains(['/', '?', '#', '@', '\\'])
    {
        return Err(EngineError::InvalidRequest);
    }
    let lower_local = local_part.to_ascii_lowercase();
    if !lower_local
        .chars()
        .all(|c| c.is_ascii_alphanumeric() || matches!(c, '-' | '_' | '.'))
    {
        return Err(EngineError::InvalidRequest);
    }
    let lower_domain = domain_part.to_ascii_lowercase();
    let is_loopback_domain = lower_domain == "localhost"
        || lower_domain.starts_with("localhost:")
        || lower_domain == "127.0.0.1"
        || lower_domain.starts_with("127.0.0.1:")
        || lower_domain == "[::1]"
        || lower_domain.starts_with("[::1]:");
    let scheme = if is_loopback_domain && allow_loopback_http {
        "http"
    } else {
        "https"
    };
    let endpoint = format!("{scheme}://{domain_part}/.well-known/nostr.json?name={lower_local}");
    let parsed_url = Url::parse(&endpoint).map_err(|_| EngineError::InvalidRequest)?;
    if parsed_url.path() != "/.well-known/nostr.json" || !parsed_url.username().is_empty() {
        return Err(EngineError::InvalidRequest);
    }
    let bare_host = if let Some(host) = parsed_url.host_str() {
        let bare = host.trim_start_matches('[').trim_end_matches(']');
        if bare.eq_ignore_ascii_case("localhost") && !allow_loopback_http {
            return Err(EngineError::InvalidRequest);
        }
        if let Ok(ip) = bare.parse::<std::net::IpAddr>()
            && is_ssrf_blocked_ip(ip, allow_loopback_http)
        {
            return Err(EngineError::InvalidRequest);
        }
        bare.to_owned()
    } else {
        return Err(EngineError::InvalidRequest);
    };
    let is_loopback = bare_host.eq_ignore_ascii_case("localhost")
        || bare_host
            .parse::<std::net::IpAddr>()
            .is_ok_and(|ip| ip.is_loopback());
    if parsed_url.scheme() != "https" && !(allow_loopback_http && is_loopback) {
        return Err(EngineError::InvalidRequest);
    }

    let active_proxy = crate::active_socks5_proxy();
    let use_remote_proxy = active_proxy.is_some() && !is_loopback;
    if use_remote_proxy {
        let lower_host = bare_host.to_ascii_lowercase();
        if lower_host == "localhost"
            || lower_host.ends_with(".localhost")
            || lower_host.ends_with(".local")
            || lower_host.ends_with(".internal")
        {
            return Err(EngineError::InvalidRequest);
        }
    }
    let port = parsed_url.port_or_known_default().unwrap_or(443);
    let resolved_addrs: Vec<std::net::SocketAddr> = if use_remote_proxy {
        Vec::new()
    } else {
        let addrs: Vec<std::net::SocketAddr> = tokio::time::timeout(
            Duration::from_secs(4),
            tokio::net::lookup_host((bare_host.as_str(), port)),
        )
        .await
        .map_err(|_| EngineError::RelayRejected)?
        .map_err(|_| EngineError::RelayRejected)?
        .collect();
        if addrs.is_empty()
            || addrs
                .iter()
                .any(|sa| is_ssrf_blocked_ip(sa.ip(), allow_loopback_http))
        {
            return Err(EngineError::InvalidRequest);
        }
        addrs
    };

    let mut client_builder = reqwest::Client::builder()
        .tls_backend_preconfigured(crate::tls_client_config())
        .redirect(reqwest::redirect::Policy::none())
        .timeout(Duration::from_secs(6));
    if let Some((ref proxy_url, _)) = active_proxy
        && use_remote_proxy
    {
        let proxy = reqwest::Proxy::all(proxy_url).map_err(|_| EngineError::InvalidRelay)?;
        client_builder = client_builder.proxy(proxy);
    } else {
        if bare_host.parse::<std::net::IpAddr>().is_err() {
            client_builder = client_builder.resolve_to_addrs(&bare_host, &resolved_addrs);
        }
        if is_loopback {
            client_builder = client_builder.no_proxy();
        }
    }
    let client = client_builder
        .build()
        .map_err(|_| EngineError::RelayRejected)?;
    let mut resp = client
        .get(parsed_url)
        .send()
        .await
        .map_err(|_| EngineError::RelayRejected)?;
    if !resp.status().is_success() {
        return Err(EngineError::RelayRejected);
    }
    if resp.content_length().is_some_and(|len| len > 262_144) {
        return Err(EngineError::PayloadTooLarge);
    }
    let mut raw_bytes = Vec::new();
    while let Some(chunk) = resp.chunk().await.map_err(|_| EngineError::RelayRejected)? {
        if raw_bytes.len().saturating_add(chunk.len()) > 262_144 {
            return Err(EngineError::PayloadTooLarge);
        }
        raw_bytes.extend_from_slice(&chunk);
    }
    let body: serde_json::Value =
        serde_json::from_slice(&raw_bytes).map_err(|_| EngineError::RelayRejected)?;
    let resolved_pk = body
        .get("names")
        .and_then(|n| n.get(&lower_local).or_else(|| n.get(local_part)))
        .and_then(|v| v.as_str())
        .ok_or(EngineError::InvalidRecipient)?;
    let pk = PublicKey::from_hex(resolved_pk).map_err(|_| EngineError::InvalidRecipient)?;
    let pk_hex = pk.to_hex();
    let raw_relays: Vec<String> = body
        .get("relays")
        .and_then(|r| r.get(&pk_hex).or_else(|| r.get(resolved_pk)))
        .and_then(|v| v.as_array())
        .map(|arr| {
            arr.iter()
                .filter_map(|x| x.as_str().and_then(normalize_nostr_relay_url))
                .take(16)
                .collect::<Vec<_>>()
        })
        .unwrap_or_default();
    let mut relays = Vec::with_capacity(raw_relays.len());
    for candidate in raw_relays {
        if !relays.contains(&candidate)
            && is_safe_discovered_relay_url(&candidate, allow_loopback_http).await
        {
            relays.push(candidate);
        }
    }
    let verified = match expected_pubkey_hex {
        Some(exp) => PublicKey::from_hex(exp.trim())
            .or_else(|_| PublicKey::from_bech32(exp.trim()))
            .map(|e| e.to_hex() == pk_hex)
            .unwrap_or(false),
        None => true,
    };
    Ok(Nip05VerificationResult {
        identifier: trimmed.to_owned(),
        pubkey_hex: pk_hex,
        relays,
        verified,
    })
}

/// Parses a NIP-46 `bunker://<remote-signer-pubkey>?relay=wss://...&secret=...` URI.
pub fn parse_bunker_uri(uri: &str) -> Result<ParsedBunkerUri, EngineError> {
    let trimmed = uri.trim();
    if trimmed.is_empty() || trimmed.len() > 2048 {
        return Err(EngineError::InvalidRequest);
    }
    let parsed = Url::parse(trimmed).map_err(|_| EngineError::InvalidRequest)?;
    if parsed.scheme() != "bunker" || !parsed.username().is_empty() || parsed.password().is_some() {
        return Err(EngineError::InvalidRequest);
    }
    let host_or_path = parsed
        .host_str()
        .filter(|h| !h.is_empty())
        .or_else(|| {
            let p = parsed.path().trim_start_matches('/');
            if p.is_empty() { None } else { Some(p) }
        })
        .ok_or(EngineError::InvalidRequest)?;
    let remote_signer_pubkey = PublicKey::from_hex(host_or_path)
        .or_else(|_| PublicKey::from_bech32(host_or_path))
        .map_err(|_| EngineError::InvalidRecipient)?;
    let mut relays = Vec::new();
    let mut secret = None;
    for (k, v) in parsed.query_pairs() {
        match k.as_ref() {
            "relay" => {
                if let Some(norm) = normalize_nostr_relay_url(v.trim())
                    && !relays.contains(&norm)
                {
                    if let Ok(ru) = Url::parse(&norm)
                        && let Some(host) = ru.host_str()
                    {
                        let bare = host.trim_start_matches('[').trim_end_matches(']');
                        if bare.to_ascii_lowercase().ends_with(".local")
                            || bare.to_ascii_lowercase().ends_with(".internal")
                        {
                            return Err(EngineError::InvalidRelay);
                        }
                        if let Ok(ip) = bare.parse::<std::net::IpAddr>()
                            && is_ssrf_blocked_ip(ip, true)
                        {
                            return Err(EngineError::InvalidRelay);
                        }
                    }
                    if relays.len() >= 8 {
                        return Err(EngineError::ResourceLimit);
                    }
                    relays.push(norm);
                }
            }
            "secret" if !v.trim().is_empty() => {
                let s = v.trim();
                if s.len() > 256 || s.chars().any(char::is_control) {
                    return Err(EngineError::InvalidRequest);
                }
                secret = Some(s.to_owned());
            }
            _ => {}
        }
    }
    if relays.is_empty() {
        return Err(EngineError::InvalidRelay);
    }
    Ok(ParsedBunkerUri {
        remote_signer_pubkey,
        relays,
        secret,
    })
}

fn constant_time_str_eq(a: &str, b: &str) -> bool {
    let ab = a.as_bytes();
    let bb = b.as_bytes();
    if ab.len() != bb.len() {
        return false;
    }
    let mut diff = 0u8;
    for (&x, &y) in ab.iter().zip(bb.iter()) {
        diff |= x ^ y;
    }
    diff == 0
}

/// Executes a single NIP-46 RPC call (`kind 24133`, NIP-44v2 encrypted) against a remote bunker.
pub async fn nip46_rpc_call(
    client_keys: &Keys,
    bunker: &ParsedBunkerUri,
    method: &str,
    params: Vec<String>,
    timeout_ms: u64,
) -> Result<String, EngineError> {
    let fallback_proxy = crate::active_socks5_proxy().map(|(_, addr)| addr);
    nip46_rpc_call_with_proxy(
        client_keys,
        bunker,
        method,
        params,
        timeout_ms,
        fallback_proxy,
    )
    .await
}

pub async fn nip46_rpc_call_with_proxy(
    client_keys: &Keys,
    bunker: &ParsedBunkerUri,
    method: &str,
    params: Vec<String>,
    timeout_ms: u64,
    proxy_addr: Option<std::net::SocketAddr>,
) -> Result<String, EngineError> {
    let mut cb = Client::builder().authenticator(SignerAuthenticator::new(client_keys.clone()));
    if let Some(addr) = proxy_addr {
        cb = cb.proxy(nostr_sdk::proxy::Proxy::all(addr));
    }
    let client = cb.build();
    for r in &bunker.relays {
        if !is_safe_discovered_relay_url(r, true).await {
            return Err(EngineError::InvalidRelay);
        }
        let mut limits = RelayLimits::default();
        limits.messages.max_size = Some(crate::session::MAX_EVENT_BYTES as u32);
        limits.events.max_size = Some(crate::session::MAX_EVENT_BYTES as u32);
        limits.events.max_num_tags = Some(128);
        client
            .add_relay(r.as_str())
            .limits(limits)
            .connect_timeout(Duration::from_secs(4))
            .and_connect()
            .await
            .map_err(|_| EngineError::InvalidRelay)?;
    }
    client.connect().and_wait(Duration::from_secs(2)).await;

    let bounded_timeout_ms = timeout_ms.clamp(1000, 15_000);
    let rpc_outcome: Result<String, EngineError> = async {
        let mut notifications = client.notifications();
        let client_pk_hex = client_keys.public_key().to_hex();
        let sub_filter = Filter::new()
            .kind(Kind::Custom(24133))
            .pubkey(client_keys.public_key());
        let _ = client.subscribe(sub_filter).await;

        let req_id = Uuid::new_v4().to_string();
        let req_json = zeroize::Zeroizing::new(
            serde_json::to_string(&Nip46RpcRequest {
                id: req_id.clone(),
                method: method.to_owned(),
                params,
            })
            .map_err(|_| EngineError::InvalidRequest)?,
        );
        let encrypted = nip44::encrypt(
            client_keys.secret_key(),
            &bunker.remote_signer_pubkey,
            req_json.as_str(),
            nip44::Version::V2,
        )
        .map_err(|_| EngineError::CryptoFailure)?;
        let req_event = EventBuilder::new(Kind::Custom(24133), encrypted)
            .tag(Tag::public_key(bunker.remote_signer_pubkey))
            .finalize(client_keys)
            .map_err(|_| EngineError::CryptoFailure)?;
        client
            .send_event(&req_event)
            .await
            .map_err(|_| EngineError::RelayRejected)?;

        let mut seen = std::collections::HashSet::with_capacity(64);
        let mut seen_order = std::collections::VecDeque::with_capacity(64);
        tokio::time::timeout(Duration::from_millis(bounded_timeout_ms), async {
            while let Some(notif) = notifications.next().await {
                let maybe_ev = match notif {
                    ClientNotification::Event { event, .. } => Some(*event),
                    ClientNotification::Message { message, .. } => match *message {
                        RelayMessage::Event { event, .. } => Some(event.into_owned()),
                        _ => None,
                    },
                    _ => None,
                };
                if let Some(event) = maybe_ev {
                    if !seen.insert(event.id) {
                        continue;
                    }
                    seen_order.push_back(event.id);
                    if seen_order.len() > 2048
                        && let Some(old) = seen_order.pop_front()
                    {
                        seen.remove(&old);
                    }
                    if event.kind.as_u16() != 24133
                        || event.pubkey != bunker.remote_signer_pubkey
                        || event.as_json().len() > crate::session::MAX_EVENT_BYTES
                    {
                        continue;
                    }
                    let addressed = event.tags.iter().any(|t| {
                        let s = t.as_slice();
                        s.len() >= 2 && s[0] == "p" && s[1] == client_pk_hex
                    });
                    if !addressed || event.verify().is_err() {
                        continue;
                    }
                    let Ok(plain) = nip44::decrypt(
                        client_keys.secret_key(),
                        &bunker.remote_signer_pubkey,
                        &event.content,
                    )
                    .map(zeroize::Zeroizing::new) else {
                        continue;
                    };
                    let Ok(rpc_res) = serde_json::from_str::<Nip46RpcResponse>(plain.as_str())
                    else {
                        continue;
                    };
                    if rpc_res.id != req_id {
                        continue;
                    }
                    if rpc_res.error.as_ref().is_some_and(|e| !e.is_empty()) {
                        return Err(EngineError::RelayRejected);
                    }
                    if let Some(val) = rpc_res.result {
                        return Ok(val);
                    }
                }
            }
            Err(EngineError::RelayRejected)
        })
        .await
        .map_err(|_| EngineError::RelayRejected)?
    }
    .await;

    client.disconnect().await;
    rpc_outcome
}

/// Connects to a NIP-46 `bunker://` remote signer, performs `connect` + `get_public_key`,
/// and returns `(user_nostr_pubkey_hex, client_secret_hex, relays)`.
pub async fn nip46_connect_bunker(
    bunker_uri: &str,
) -> Result<(String, String, Vec<String>), EngineError> {
    let bunker = parse_bunker_uri(bunker_uri)?;
    let client_keys = Keys::generate();
    let mut connect_params = vec![bunker.remote_signer_pubkey.to_hex()];
    if let Some(ref sec) = bunker.secret {
        connect_params.push(sec.clone());
    }
    let _ = nip46_rpc_call(&client_keys, &bunker, "connect", connect_params, 5000).await?;
    let user_pk_raw =
        nip46_rpc_call(&client_keys, &bunker, "get_public_key", Vec::new(), 5000).await?;
    let user_pk = PublicKey::from_hex(user_pk_raw.trim())
        .or_else(|_| PublicKey::from_bech32(user_pk_raw.trim()))
        .map_err(|_| EngineError::InvalidRecipient)?;
    Ok((
        user_pk.to_hex(),
        client_keys.secret_key().to_secret_hex(),
        bunker.relays.clone(),
    ))
}

/// Requests a remote NIP-46 `sign_event` signature and verifies the returned `Event`.
pub async fn nip46_sign_unsigned_event(
    client_secret_hex: &str,
    bunker_uri: &str,
    unsigned_event_json: &str,
) -> Result<Event, EngineError> {
    let bunker = parse_bunker_uri(bunker_uri)?;
    let sk =
        SecretKey::from_hex(client_secret_hex.trim()).map_err(|_| EngineError::CryptoFailure)?;
    let client_keys = Keys::new(sk);
    let signed_json = nip46_rpc_call(
        &client_keys,
        &bunker,
        "sign_event",
        vec![unsigned_event_json.to_owned()],
        5000,
    )
    .await?;
    let ev = Event::from_json(&signed_json).map_err(|_| EngineError::CryptoFailure)?;
    ev.verify().map_err(|_| EngineError::CryptoFailure)?;
    Ok(ev)
}

/// Spawns a spec-compliant NIP-46 remote-signer (`bunker://`) daemon connected to `relay_url`,
/// supporting `connect`, `ping`, `get_public_key`, `sign_event`, `nip44_encrypt`, and `nip44_decrypt`.
pub async fn spawn_nip46_bunker_daemon(
    user_keys: Keys,
    relay_url: &str,
    secret: Option<&str>,
) -> Result<(String, tokio::task::JoinHandle<()>), EngineError> {
    let client = Client::builder()
        .authenticator(SignerAuthenticator::new(user_keys.clone()))
        .build();
    client
        .add_relay(relay_url)
        .and_connect()
        .await
        .map_err(|_| EngineError::InvalidRelay)?;
    client.connect().and_wait(Duration::from_secs(2)).await;
    let mut notifications = client.notifications();
    let _ = client
        .subscribe(
            Filter::new()
                .kind(Kind::Custom(24133))
                .pubkey(user_keys.public_key()),
        )
        .await;

    let mut uri = format!(
        "bunker://{}?relay={}",
        user_keys.public_key().to_hex(),
        urlencoding_simple(relay_url)
    );
    let expected_secret = secret.map(str::to_owned);
    if let Some(ref s) = expected_secret {
        uri.push_str("&secret=");
        uri.push_str(&urlencoding_simple(s));
    }

    let handle = tokio::spawn(async move {
        const MAX_BUNKER_SEEN: usize = 2048;
        const MAX_AUTHORIZED_CLIENTS: usize = 64;
        let bunker_pk_hex = user_keys.public_key().to_hex();
        let mut seen = std::collections::HashSet::with_capacity(128);
        let mut seen_order = std::collections::VecDeque::with_capacity(128);
        let mut authorized_clients: std::collections::HashSet<PublicKey> =
            std::collections::HashSet::new();
        while let Some(notif) = notifications.next().await {
            let maybe_ev = match notif {
                ClientNotification::Event { event, .. } => Some(*event),
                ClientNotification::Message { message, .. } => match *message {
                    RelayMessage::Event { event, .. } => Some(event.into_owned()),
                    _ => None,
                },
                _ => None,
            };
            let Some(ev) = maybe_ev else {
                continue;
            };
            if ev.kind.as_u16() != 24133
                || ev.pubkey == user_keys.public_key()
                || ev.as_json().len() > crate::session::MAX_EVENT_BYTES
            {
                continue;
            }
            let addressed_to_bunker = ev.tags.iter().any(|t| {
                let s = t.as_slice();
                s.len() >= 2 && s[0] == "p" && s[1] == bunker_pk_hex
            });
            if !addressed_to_bunker || !seen.insert(ev.id) || ev.verify().is_err() {
                continue;
            }
            seen_order.push_back(ev.id);
            if seen_order.len() > MAX_BUNKER_SEEN
                && let Some(evicted) = seen_order.pop_front()
            {
                seen.remove(&evicted);
            }
            let Ok(plain) = nip44::decrypt(user_keys.secret_key(), &ev.pubkey, &ev.content) else {
                continue;
            };
            let Ok(req) = serde_json::from_str::<Nip46RpcRequest>(&plain) else {
                continue;
            };
            if expected_secret.is_some()
                && !matches!(req.method.as_str(), "connect" | "ping")
                && !authorized_clients.contains(&ev.pubkey)
            {
                let unauthorized = Nip46RpcResponse {
                    id: req.id,
                    result: None,
                    error: Some("unauthorized_client".into()),
                };
                if let Ok(resp_json) = serde_json::to_string(&unauthorized)
                    && let Ok(enc) = nip44::encrypt(
                        user_keys.secret_key(),
                        &ev.pubkey,
                        &resp_json,
                        nip44::Version::V2,
                    )
                    && let Ok(reply_ev) = EventBuilder::new(Kind::Custom(24133), enc)
                        .tag(Tag::public_key(ev.pubkey))
                        .finalize(&user_keys)
                {
                    let _ = client.send_event(&reply_ev).await;
                }
                continue;
            }
            let resp = match req.method.as_str() {
                "ping" => Nip46RpcResponse {
                    id: req.id,
                    result: Some("pong".into()),
                    error: None,
                },
                "connect" => {
                    let secret_ok = match &expected_secret {
                        Some(exp) => req
                            .params
                            .get(1)
                            .is_some_and(|got| constant_time_str_eq(got, exp)),
                        None => true,
                    };
                    if secret_ok {
                        if !authorized_clients.contains(&ev.pubkey)
                            && authorized_clients.len() >= MAX_AUTHORIZED_CLIENTS
                        {
                            Nip46RpcResponse {
                                id: req.id,
                                result: None,
                                error: Some("client_limit_reached".into()),
                            }
                        } else {
                            authorized_clients.insert(ev.pubkey);
                            Nip46RpcResponse {
                                id: req.id,
                                result: Some("ack".into()),
                                error: None,
                            }
                        }
                    } else {
                        Nip46RpcResponse {
                            id: req.id,
                            result: None,
                            error: Some("invalid_secret".into()),
                        }
                    }
                }
                "get_public_key" => Nip46RpcResponse {
                    id: req.id,
                    result: Some(user_keys.public_key().to_hex()),
                    error: None,
                },
                "sign_event" => match req
                    .params
                    .first()
                    .and_then(|s| UnsignedEvent::from_json(s).ok())
                {
                    Some(unsigned) => {
                        let signed_res = EventBuilder::new(unsigned.kind, &unsigned.content)
                            .tags(unsigned.tags.to_vec())
                            .custom_created_at(unsigned.created_at)
                            .finalize(&user_keys);
                        match signed_res {
                            Ok(signed) => Nip46RpcResponse {
                                id: req.id,
                                result: Some(signed.as_json()),
                                error: None,
                            },
                            Err(_) => Nip46RpcResponse {
                                id: req.id,
                                result: None,
                                error: Some("sign_failed".into()),
                            },
                        }
                    }
                    None => Nip46RpcResponse {
                        id: req.id,
                        result: None,
                        error: Some("invalid_unsigned_event".into()),
                    },
                },
                "nip44_encrypt" => {
                    let res = (|| -> Option<String> {
                        let peer_pk = PublicKey::from_hex(req.params.first()?).ok()?;
                        let msg = req.params.get(1)?;
                        nip44::encrypt(user_keys.secret_key(), &peer_pk, msg, nip44::Version::V2)
                            .ok()
                    })();
                    match res {
                        Some(ct) => Nip46RpcResponse {
                            id: req.id,
                            result: Some(ct),
                            error: None,
                        },
                        None => Nip46RpcResponse {
                            id: req.id,
                            result: None,
                            error: Some("encrypt_failed".into()),
                        },
                    }
                }
                "nip44_decrypt" => {
                    let res = (|| -> Option<String> {
                        let peer_pk = PublicKey::from_hex(req.params.first()?).ok()?;
                        let ct = req.params.get(1)?;
                        nip44::decrypt(user_keys.secret_key(), &peer_pk, ct).ok()
                    })();
                    match res {
                        Some(pt) => Nip46RpcResponse {
                            id: req.id,
                            result: Some(pt),
                            error: None,
                        },
                        None => Nip46RpcResponse {
                            id: req.id,
                            result: None,
                            error: Some("decrypt_failed".into()),
                        },
                    }
                }
                _ => Nip46RpcResponse {
                    id: req.id,
                    result: None,
                    error: Some("unsupported_method".into()),
                },
            };
            if let Ok(resp_json) = serde_json::to_string(&resp)
                && let Ok(enc) = nip44::encrypt(
                    user_keys.secret_key(),
                    &ev.pubkey,
                    &resp_json,
                    nip44::Version::V2,
                )
                && let Ok(reply_ev) = EventBuilder::new(Kind::Custom(24133), enc)
                    .tag(Tag::public_key(ev.pubkey))
                    .finalize(&user_keys)
            {
                let _ = client.send_event(&reply_ev).await;
            }
        }
    });

    Ok((uri, handle))
}

/// Counts leading zero bits of a 64-character Nostr event ID hex string per NIP-13 Proof-of-Work.
pub fn nip13_leading_zero_bits(event_id_hex: &str) -> u8 {
    let trimmed = event_id_hex.trim();
    if trimmed.len() != 64 {
        return 0;
    }
    let Ok(bytes) = hex::decode(trimmed) else {
        return 0;
    };
    let mut bits = 0u8;
    for b in bytes {
        if b == 0 {
            bits = bits.saturating_add(8);
        } else {
            bits = bits.saturating_add(b.leading_zeros() as u8);
            break;
        }
    }
    bits
}

fn urlencoding_simple(input: &str) -> String {
    let mut out = String::with_capacity(input.len() + 8);
    for b in input.bytes() {
        if b.is_ascii_alphanumeric() || matches!(b, b'-' | b'_' | b'.' | b'~') {
            out.push(b as char);
        } else {
            out.push_str(&format!("%{b:02X}"));
        }
    }
    out
}
