use std::collections::{BTreeMap, HashMap, HashSet};
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::Duration;

use futures_util::StreamExt;
use nostr::nips::{nip44, nip59::GiftWrapBuilder};
use nostr_sdk::prelude::*;
use serde::{Deserialize, Serialize};
use tokio::sync::Mutex;
use tokio::task::JoinHandle;

pub const MAX_TEXT_BYTES: usize = 4096;
pub const ONLINE_MAX_TEXT_BYTES: usize = 16_384;
pub const MAX_EVENT_BYTES: usize = 262_144;
const MAX_MESSAGES: usize = 1000;
const MAX_SENDS: usize = 100;
const MAX_RELAYS: usize = 32;

#[derive(Debug, Clone, Copy, thiserror::Error, Serialize, PartialEq, Eq)]
#[serde(rename_all = "snake_case")]
pub enum EngineError {
    #[error("invalid_request")]
    InvalidRequest,
    #[error("invalid_recipient")]
    InvalidRecipient,
    #[error("empty_message")]
    EmptyMessage,
    #[error("payload_too_large")]
    PayloadTooLarge,
    #[error("invalid_relay")]
    InvalidRelay,
    #[error("recipient_not_ready")]
    RecipientNotReady,
    #[error("relay_rejected")]
    RelayRejected,
    #[error("delivery_unknown")]
    DeliveryUnknown,
    #[error("upload_cancelled")]
    UploadCancelled,
    #[error("crypto_failure")]
    CryptoFailure,
    #[error("session_closed")]
    SessionClosed,
    #[error("idempotency_conflict")]
    IdempotencyConflict,
    #[error("resource_limit")]
    ResourceLimit,
    #[error("identity_changed")]
    IdentityChanged,
    #[error("account_locked")]
    AccountLocked,
    #[error("unsupported_capability")]
    UnsupportedCapability,
    #[error("permission_required")]
    PermissionRequired,
}

#[derive(Clone, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct SessionConfig {
    pub relays: Vec<String>,
    #[serde(default)]
    pub inbox_relays: Vec<String>,
    #[serde(default = "default_timeout")]
    pub timeout_seconds: u64,
}

fn default_timeout() -> u64 {
    5
}

#[derive(Debug, Clone, Copy, Serialize, PartialEq, Eq)]
#[serde(rename_all = "snake_case")]
pub enum DeliveryState {
    Pending,
    RelayAccepted,
    Failed,
    Unknown,
}

#[derive(Debug, Clone, Serialize)]
pub struct Message {
    pub id: String,
    pub sender: String,
    pub recipient: String,
    pub text: String,
    pub created_at: u64,
    pub delivery: DeliveryState,
}

#[derive(Clone)]
struct SendBundle {
    peer: PublicKey,
    text: String,
    rumor_id: EventId,
    peer_wrap: Event,
    self_wrap: Event,
    relays: Vec<RelayUrl>,
    attempted_relays: HashSet<RelayUrl>,
    acknowledgements: HashMap<RelayUrl, bool>,
}

#[derive(Default)]
struct State {
    messages: BTreeMap<EventId, Message>,
    sends: HashMap<String, SendBundle>,
    peers: HashSet<PublicKey>,
}

impl State {
    fn trim_messages(&mut self) {
        if self.messages.len() > MAX_MESSAGES {
            let oldest = self
                .messages
                .iter()
                .min_by_key(|(id, message)| (message.created_at, **id))
                .map(|(id, _)| *id);
            if let Some(oldest) = oldest {
                self.messages.remove(&oldest);
            }
        }
    }
}

pub struct Nip17Session {
    keys: Keys,
    client: Client,
    discovery: Vec<RelayUrl>,
    inbox: Vec<RelayUrl>,
    timeout: Duration,
    state: Mutex<State>,
    send_gate: Mutex<()>,
    relays: Mutex<HashSet<RelayUrl>>,
    receiver: Mutex<Option<JoinHandle<()>>>,
    closed: AtomicBool,
}

pub fn parse_peer(input: &str) -> Result<PublicKey, EngineError> {
    let input = input.trim();
    if input.len() == 64 && input.bytes().all(|b| b.is_ascii_hexdigit()) {
        return PublicKey::from_hex(input).map_err(|_| EngineError::InvalidRecipient);
    }
    if input.starts_with("npub1") {
        return PublicKey::from_bech32(input).map_err(|_| EngineError::InvalidRecipient);
    }
    Err(EngineError::InvalidRecipient)
}

pub fn parse_relay(input: &str) -> Result<RelayUrl, EngineError> {
    let trimmed = input.trim();
    if trimmed.is_empty() || trimmed.len() > 512 || trimmed.bytes().any(|b| b < 0x20 || b == 0x7f) {
        return Err(EngineError::InvalidRelay);
    }
    let parsed = url::Url::parse(trimmed).map_err(|_| EngineError::InvalidRelay)?;
    if !parsed.username().is_empty()
        || parsed.password().is_some()
        || parsed.query().is_some()
        || parsed.fragment().is_some()
        || parsed.host().is_none()
    {
        return Err(EngineError::InvalidRelay);
    }
    let loopback = match parsed.host() {
        Some(url::Host::Ipv4(ip)) => {
            if !ip.is_loopback()
                && crate::nostr_ext::is_ssrf_blocked_ip(std::net::IpAddr::V4(ip), false)
            {
                return Err(EngineError::InvalidRelay);
            }
            ip.is_loopback()
        }
        Some(url::Host::Ipv6(ip)) => {
            if !ip.is_loopback()
                && crate::nostr_ext::is_ssrf_blocked_ip(std::net::IpAddr::V6(ip), false)
            {
                return Err(EngineError::InvalidRelay);
            }
            ip.is_loopback()
        }
        Some(url::Host::Domain(d)) => d.eq_ignore_ascii_case("localhost"),
        None => false,
    };
    if parsed.scheme() != "wss" && !(parsed.scheme() == "ws" && loopback) {
        return Err(EngineError::InvalidRelay);
    }
    RelayUrl::parse(trimmed).map_err(|_| EngineError::InvalidRelay)
}

fn relay_list(values: &[String]) -> Result<Vec<RelayUrl>, EngineError> {
    if values.is_empty() || values.len() > 3 {
        return Err(EngineError::InvalidRelay);
    }
    let mut seen = HashSet::new();
    let mut urls = Vec::new();
    for value in values {
        let url = parse_relay(value)?;
        if seen.insert(url.clone()) {
            urls.push(url);
        }
    }
    Ok(urls)
}

fn private_recipient(tags: &Tags) -> Result<PublicKey, EngineError> {
    let mut recipients = tags
        .iter()
        .filter(|tag| tag.as_slice().first().is_some_and(|s| s == "p"));
    let tag = recipients.next().ok_or(EngineError::InvalidRequest)?;
    if recipients.next().is_some() || !(2..=3).contains(&tag.as_slice().len()) {
        return Err(EngineError::InvalidRequest);
    }
    PublicKey::from_hex(&tag.as_slice()[1]).map_err(|_| EngineError::InvalidRequest)
}

fn valid_expiration(tags: &Tags) -> bool {
    let mut seen = false;
    tags.iter()
        .filter(|tag| {
            tag.as_slice()
                .first()
                .is_some_and(|value| value == "expiration")
        })
        .all(|tag| {
            let values = tag.as_slice();
            let valid = !seen
                && values.len() == 2
                && values[1]
                    .parse::<u64>()
                    .is_ok_and(|expiry| expiry > Timestamp::now().as_secs());
            seen = true;
            valid
        })
}

pub fn decode_message(keys: &Keys, event: &Event) -> Result<(EventId, Message), EngineError> {
    if event.as_json().len() > MAX_EVENT_BYTES
        || event.kind != Kind::GiftWrap
        || private_recipient(&event.tags)? != keys.public_key()
    {
        return Err(EngineError::InvalidRequest);
    }
    if !valid_expiration(&event.tags) {
        return Err(EngineError::InvalidRequest);
    }
    event.verify().map_err(|_| EngineError::CryptoFailure)?;
    let seal_json = nip44::decrypt(keys.secret_key(), &event.pubkey, &event.content)
        .map_err(|_| EngineError::CryptoFailure)?;
    let seal = Event::from_json(seal_json).map_err(|_| EngineError::CryptoFailure)?;
    seal.verify().map_err(|_| EngineError::CryptoFailure)?;
    if seal.kind != Kind::Seal
        || seal.tags.iter().any(|tag| {
            tag.as_slice()
                .first()
                .is_none_or(|value| value != "expiration")
        })
        || !valid_expiration(&seal.tags)
    {
        return Err(EngineError::InvalidRequest);
    }
    let rumor_json = nip44::decrypt(keys.secret_key(), &seal.pubkey, &seal.content)
        .map_err(|_| EngineError::CryptoFailure)?;
    let rumor = UnsignedEvent::from_json(rumor_json).map_err(|_| EngineError::CryptoFailure)?;
    if rumor.pubkey != seal.pubkey {
        return Err(EngineError::CryptoFailure);
    }
    let id = rumor.id.ok_or(EngineError::InvalidRequest)?;
    rumor.verify_id().map_err(|_| EngineError::CryptoFailure)?;
    if rumor.kind != Kind::PrivateDirectMessage
        || rumor.content.len() > MAX_TEXT_BYTES
        || rumor.tags.len() > 128
        || !valid_expiration(&rumor.tags)
        || rumor.created_at.as_secs() > Timestamp::now().as_secs().saturating_add(300)
    {
        return Err(EngineError::InvalidRequest);
    }
    let recipient = private_recipient(&rumor.tags)?;
    if rumor.pubkey != keys.public_key() && recipient != keys.public_key() {
        return Err(EngineError::InvalidRequest);
    }
    let message = Message {
        id: id.to_hex(),
        sender: rumor.pubkey.to_hex(),
        recipient: recipient.to_hex(),
        text: rumor.content,
        created_at: rumor.created_at.as_secs(),
        delivery: DeliveryState::Unknown,
    };
    Ok((id, message))
}

impl Nip17Session {
    pub async fn connect(keys: Keys, config: SessionConfig) -> Result<Arc<Self>, EngineError> {
        crate::ensure_crypto_provider();
        if !(1..=30).contains(&config.timeout_seconds) {
            return Err(EngineError::InvalidRequest);
        }
        let discovery = relay_list(&config.relays)?;
        let inbox = if config.inbox_relays.is_empty() {
            discovery.clone()
        } else {
            relay_list(&config.inbox_relays)?
        };
        let client = Client::builder()
            .authenticator(SignerAuthenticator::new(keys.clone()))
            .build();
        let session = Arc::new(Self {
            keys,
            client,
            discovery,
            inbox,
            timeout: Duration::from_secs(config.timeout_seconds),
            state: Mutex::new(State::default()),
            send_gate: Mutex::new(()),
            relays: Mutex::new(HashSet::new()),
            receiver: Mutex::new(None),
            closed: AtomicBool::new(false),
        });
        let result = session.start().await;
        if let Err(error) = result {
            session.close().await;
            return Err(error);
        }
        Ok(session)
    }

    pub fn public_key(&self) -> PublicKey {
        self.keys.public_key()
    }

    fn check_open(&self) -> Result<(), EngineError> {
        if self.closed.load(Ordering::Acquire) {
            Err(EngineError::SessionClosed)
        } else {
            Ok(())
        }
    }

    async fn add_relays(&self, urls: &[RelayUrl]) -> Result<(), EngineError> {
        let mut known = self.relays.lock().await;
        for url in urls {
            if known.contains(url) {
                continue;
            }
            if known.len() >= MAX_RELAYS {
                return Err(EngineError::ResourceLimit);
            }
            let mut limits = RelayLimits::default();
            limits.messages.max_size = Some(MAX_EVENT_BYTES as u32);
            limits.events.max_size = Some(MAX_EVENT_BYTES as u32);
            limits.events.max_num_tags = Some(128);
            self.client
                .add_relay(url.clone())
                .limits(limits)
                .connect_timeout(self.timeout)
                .and_connect()
                .await
                .map_err(|_| EngineError::DeliveryUnknown)?;
            known.insert(url.clone());
        }
        Ok(())
    }

    async fn start(self: &Arc<Self>) -> Result<(), EngineError> {
        let urls = [self.discovery.clone(), self.inbox.clone()].concat();
        self.add_relays(&urls).await?;
        self.client.connect().and_wait(self.timeout).await;

        let mut notifications = self.client.notifications();
        let weak = Arc::downgrade(self);
        let receiver = tokio::spawn(async move {
            while let Some(notification) = notifications.next().await {
                let Some(session) = weak.upgrade() else {
                    break;
                };
                if session.check_open().is_err() {
                    break;
                }
                if let ClientNotification::Message { relay_url, message } = notification {
                    match *message {
                        RelayMessage::Event { event, .. } => {
                            session.receive(&event).await;
                        }
                        RelayMessage::Ok {
                            event_id, status, ..
                        } => {
                            session.acknowledge(&relay_url, &event_id, status).await;
                        }
                        _ => {}
                    }
                }
            }
        });
        *self.receiver.lock().await = Some(receiver);

        let filter = Filter::new()
            .kind(Kind::GiftWrap)
            .pubkey(self.public_key())
            .since(Timestamp::from_secs(
                Timestamp::now().as_secs().saturating_sub(172_800),
            ))
            .limit(MAX_MESSAGES);
        let target = ReqTarget::manual(
            self.inbox
                .iter()
                .cloned()
                .map(|url| (url, vec![filter.clone()])),
        );
        self.client
            .subscribe(target)
            .await
            .map_err(|_| EngineError::DeliveryUnknown)?;
        let list = InboxRelayList::new(self.inbox.clone())
            .into_event_builder()
            .finalize(&self.keys)
            .map_err(|_| EngineError::CryptoFailure)?;
        let output = self
            .client
            .send_event(&list)
            .to(urls)
            .ok_timeout(self.timeout)
            .authentication_timeout(self.timeout)
            .await
            .map_err(|_| EngineError::DeliveryUnknown)?;
        if !output.success.values().any(EventSendStatus::is_ack) {
            return Err(EngineError::DeliveryUnknown);
        }
        Ok(())
    }

    async fn receive(&self, event: &Event) {
        let Ok((id, message)) = decode_message(&self.keys, event) else {
            return;
        };
        let Ok(sender) = PublicKey::from_hex(&message.sender) else {
            return;
        };
        let Ok(recipient) = PublicKey::from_hex(&message.recipient) else {
            return;
        };
        let mut state = self.state.lock().await;
        if self.check_open().is_err() {
            return;
        }
        let peer = if sender == self.public_key() {
            recipient
        } else {
            sender
        };
        if !state.peers.contains(&peer) && state.peers.len() >= MAX_MESSAGES {
            return;
        }
        state.peers.insert(peer);
        // A self-copy does not prove that a recipient's relay accepted the message.
        state.messages.entry(id).or_insert(message);
        state.trim_messages();
    }

    async fn acknowledge(&self, relay: &RelayUrl, event_id: &EventId, accepted: bool) {
        let mut state = self.state.lock().await;
        let mut update = None;
        for bundle in state.sends.values_mut() {
            if bundle.peer_wrap.id != *event_id || !bundle.attempted_relays.contains(relay) {
                continue;
            }
            bundle
                .acknowledgements
                .entry(relay.clone())
                .and_modify(|previous| *previous |= accepted)
                .or_insert(accepted);
            let delivery = if bundle.acknowledgements.values().any(|value| *value) {
                Some(DeliveryState::RelayAccepted)
            } else if bundle
                .relays
                .iter()
                .all(|url| bundle.acknowledgements.get(url) == Some(&false))
            {
                Some(DeliveryState::Failed)
            } else {
                None
            };
            update = delivery.map(|delivery| (bundle.rumor_id, delivery));
            break;
        }
        if let Some((id, delivery)) = update
            && let Some(message) = state.messages.get_mut(&id)
            && message.delivery != DeliveryState::RelayAccepted
        {
            message.delivery = delivery;
        }
    }

    async fn recipient_relays(&self, peer: PublicKey) -> Result<Vec<RelayUrl>, EngineError> {
        let filter = Filter::new().author(peer).kind(Kind::InboxRelays).limit(32);
        let target = ReqTarget::manual(
            self.discovery
                .iter()
                .cloned()
                .map(|url| (url, vec![filter.clone()])),
        );
        let events = self
            .client
            .fetch_events(target)
            .timeout(self.timeout)
            .max_events(64)
            .await
            .map_err(|_| EngineError::DeliveryUnknown)?;
        self.check_open()?;
        let newest = events
            .iter()
            .filter(|event| {
                event.pubkey == peer && event.kind == Kind::InboxRelays && event.verify().is_ok()
            })
            .max_by(|a, b| {
                a.created_at
                    .cmp(&b.created_at)
                    .then_with(|| b.id.cmp(&a.id))
            })
            .ok_or(EngineError::RecipientNotReady)?;
        if !valid_expiration(&newest.tags)
            || newest.created_at.as_secs() > Timestamp::now().as_secs().saturating_add(300)
        {
            return Err(EngineError::RecipientNotReady);
        }
        let mut seen = HashSet::new();
        let mut urls = Vec::new();
        for tag in newest.tags.iter() {
            let values = tag.as_slice();
            if values.first().is_none_or(|value| value != "relay") {
                continue;
            }
            if values.len() != 2 {
                return Err(EngineError::InvalidRelay);
            }
            let url = parse_relay(&values[1])?;
            if !crate::nostr_ext::is_safe_discovered_relay_url(&values[1], true).await {
                return Err(EngineError::InvalidRelay);
            }
            if seen.insert(url.clone()) {
                urls.push(url);
            }
        }
        if urls.is_empty() {
            return Err(EngineError::RecipientNotReady);
        }
        urls.truncate(3);
        Ok(urls)
    }

    pub async fn send_text(
        &self,
        peer: PublicKey,
        client_id: &str,
        text: &str,
    ) -> Result<String, EngineError> {
        self.check_open()?;
        if text.trim().is_empty() {
            return Err(EngineError::EmptyMessage);
        }
        if text.len() > MAX_TEXT_BYTES {
            return Err(EngineError::PayloadTooLarge);
        }
        if client_id.is_empty() || client_id.len() > 128 {
            return Err(EngineError::InvalidRequest);
        }
        let _gate = self.send_gate.lock().await;
        self.check_open()?;
        let existing = {
            let state = self.state.lock().await;
            state.sends.get(client_id).cloned()
        };
        if let Some(bundle) = &existing {
            if bundle.peer != peer || bundle.text != text {
                return Err(EngineError::IdempotencyConflict);
            }
            if bundle.acknowledgements.values().any(|accepted| *accepted) {
                return Ok(bundle.peer_wrap.id.to_hex());
            }
        }
        let relays = self.recipient_relays(peer).await?;
        self.add_relays(&relays).await?;
        self.client.connect().and_wait(self.timeout).await;
        self.check_open()?;
        let mut bundle = if let Some(bundle) = existing {
            bundle
        } else {
            if self.state.lock().await.sends.len() >= MAX_SENDS {
                return Err(EngineError::ResourceLimit);
            }
            let client_tag = Tag::parse(["relaychat:client_id", client_id])
                .map_err(|_| EngineError::InvalidRequest)?;
            let mut rumor = EventBuilder::new(Kind::PrivateDirectMessage, text)
                .tag(Tag::public_key(peer))
                .tag(client_tag)
                .finalize_unsigned(self.public_key());
            let rumor_id = rumor.id();
            let peer_wrap = GiftWrapBuilder::new(peer, rumor.clone())
                .finalize(&self.keys)
                .map_err(|_| EngineError::CryptoFailure)?;
            let self_wrap = GiftWrapBuilder::new(self.public_key(), rumor.clone())
                .finalize(&self.keys)
                .map_err(|_| EngineError::CryptoFailure)?;
            let message = Message {
                id: rumor_id.to_hex(),
                sender: self.public_key().to_hex(),
                recipient: peer.to_hex(),
                text: text.to_owned(),
                created_at: rumor.created_at.as_secs(),
                delivery: DeliveryState::Pending,
            };
            let mut state = self.state.lock().await;
            if !state.peers.contains(&peer) && state.peers.len() >= MAX_MESSAGES {
                return Err(EngineError::ResourceLimit);
            }
            state.peers.insert(peer);
            state.messages.insert(rumor_id, message);
            state.trim_messages();
            SendBundle {
                peer,
                text: text.to_owned(),
                rumor_id,
                peer_wrap,
                self_wrap,
                relays: Vec::new(),
                attempted_relays: HashSet::new(),
                acknowledgements: HashMap::new(),
            }
        };
        bundle.relays = relays.clone();
        bundle.attempted_relays.extend(relays.iter().cloned());
        let peer_wrap = bundle.peer_wrap.clone();
        let self_wrap = bundle.self_wrap.clone();
        {
            let mut state = self.state.lock().await;
            if let Some(current) = state.sends.get(client_id) {
                bundle.acknowledgements = current.acknowledgements.clone();
                bundle
                    .attempted_relays
                    .extend(current.attempted_relays.iter().cloned());
            }
            if bundle.acknowledgements.values().any(|accepted| *accepted) {
                return Ok(peer_wrap.id.to_hex());
            }
            bundle.acknowledgements.retain(|_, accepted| *accepted);
            if let Some(message) = state.messages.get_mut(&bundle.rumor_id) {
                message.delivery = DeliveryState::Pending;
            }
            state.sends.insert(client_id.to_owned(), bundle);
        }
        self.check_open()?;

        let peer_send = self
            .client
            .send_event(&peer_wrap)
            .to(relays.clone())
            .ok_timeout(self.timeout)
            .authentication_timeout(self.timeout);
        let self_send = self
            .client
            .send_event(&self_wrap)
            .to(self.inbox.clone())
            .ok_timeout(self.timeout)
            .authentication_timeout(self.timeout);
        let (peer_output, _) = tokio::join!(async { peer_send.await }, async { self_send.await });
        self.check_open()?;
        if let Ok(output) = &peer_output {
            for (url, status) in &output.success {
                if status.is_ack() {
                    self.acknowledge(url, &peer_wrap.id, true).await;
                }
            }
        }
        let mut state = self.state.lock().await;
        let bundle = state
            .sends
            .get(client_id)
            .ok_or(EngineError::SessionClosed)?;
        if bundle.acknowledgements.values().any(|accepted| *accepted) {
            return Ok(peer_wrap.id.to_hex());
        }
        if bundle
            .relays
            .iter()
            .all(|url| bundle.acknowledgements.get(url) == Some(&false))
        {
            return Err(EngineError::RelayRejected);
        }
        let id = bundle.rumor_id;
        if let Some(message) = state.messages.get_mut(&id)
            && message.delivery != DeliveryState::RelayAccepted
        {
            message.delivery = DeliveryState::Unknown;
        }
        Err(EngineError::DeliveryUnknown)
    }

    pub async fn history(
        &self,
        peer: PublicKey,
        limit: usize,
    ) -> Result<Vec<Message>, EngineError> {
        self.check_open()?;
        if !(1..=100).contains(&limit) {
            return Err(EngineError::InvalidRequest);
        }
        let me = self.public_key().to_hex();
        let peer = peer.to_hex();
        let state = self.state.lock().await;
        let mut messages: Vec<_> = state
            .messages
            .values()
            .filter(|message| {
                (message.sender == me && message.recipient == peer)
                    || (message.sender == peer && message.recipient == me)
            })
            .cloned()
            .collect();
        messages.sort_by(|a, b| {
            a.created_at
                .cmp(&b.created_at)
                .then_with(|| a.id.cmp(&b.id))
        });
        if messages.len() > limit {
            messages.drain(..messages.len() - limit);
        }
        Ok(messages)
    }

    pub async fn contacts(&self) -> Result<Vec<String>, EngineError> {
        self.check_open()?;
        let mut peers: Vec<_> = self
            .state
            .lock()
            .await
            .peers
            .iter()
            .map(PublicKey::to_hex)
            .collect();
        peers.sort();
        Ok(peers)
    }

    pub async fn close(&self) {
        self.closed.store(true, Ordering::Release);
        let _gate = self.send_gate.lock().await;
        self.client.shutdown().await;
        if let Some(receiver) = self.receiver.lock().await.take() {
            receiver.abort();
        }
        *self.state.lock().await = State::default();
    }
}
