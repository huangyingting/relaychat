use std::collections::{HashMap, VecDeque};
use std::net::SocketAddr;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex};
use std::time::Duration;

use base64::Engine;
use base64::engine::general_purpose::STANDARD as BASE64_STD;
use futures_util::StreamExt;
use nostr::nips::{nip44, nip59::GiftWrapBuilder};
use nostr_sdk::prelude::*;
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use tokio::net::UdpSocket;
use tokio::sync::{Notify, RwLock};
use tokio::task::JoinHandle;
use uuid::Uuid;

use crate::calls::{
    CallSessionViewDto, CallSubsystem, fetch_bootstrap_relays, register_device_with_auxiliary,
};
use crate::media::{
    MAX_ATTACHMENT_BYTES, build_nip17_kind15_tags, download_and_decrypt_attachment,
    encrypt_and_upload_attachment, message_kind_for_mime, parse_nip17_kind15_rumor,
};
use crate::mesh::{
    BITCHAT_MAX_FRAME_BYTES, DEFAULT_GATT_MTU_PAYLOAD, MeshIngestOutcome, MeshStatusDto,
    MeshSubsystem,
};
use crate::mls::{
    KIND_MLS_GROUP_MESSAGE, KIND_MLS_KEYPACKAGE, KIND_MLS_WELCOME_RUMOR, MarmotApplicationPayload,
    MarmotEngine, MarmotWelcomeEnvelope, ProcessedMarmotOutcome,
};
use crate::session::{EngineError, parse_peer};
use crate::store::{
    AccountView, AttachmentView, ClientStore, ConversationView, EndpointConfig,
    MessageBodyEnvelope, MessageViewDto, PeerView, TimelinePageDto, now_ms,
};

const EVENT_RING_CAPACITY: usize = 512;
const RELAYMESH_MAX_TEXT_BYTES: usize = 4096;
const ONLINE_MAX_TEXT_BYTES: usize = 16_384;

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct BridgeEventDto {
    pub account_id: String,
    pub session_generation: u64,
    pub sequence: u64,
    #[serde(rename = "type")]
    pub event_type: String,
    pub payload: Value,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct CapabilitySetDto {
    pub plane: String,
    pub authenticated: bool,
    pub features: Vec<String>,
    pub max_text_utf8_bytes: usize,
    pub max_attachment_bytes: u64,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct OperationDto {
    pub operation_id: String,
    pub client_id: String,
    pub state: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub message_id: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub provider_event_id: Option<String>,
}

struct EventBus {
    next_seq: AtomicU64,
    ring: Mutex<VecDeque<BridgeEventDto>>,
    notify: Notify,
}

impl EventBus {
    fn new() -> Self {
        Self {
            next_seq: AtomicU64::new(1),
            ring: Mutex::new(VecDeque::with_capacity(EVENT_RING_CAPACITY)),
            notify: Notify::new(),
        }
    }

    fn emit(&self, account_id: &str, session_generation: u64, event_type: &str, payload: Value) {
        let seq = self.next_seq.fetch_add(1, Ordering::SeqCst);
        let ev = BridgeEventDto {
            account_id: account_id.to_owned(),
            session_generation,
            sequence: seq,
            event_type: event_type.to_owned(),
            payload,
        };
        if let Ok(mut guard) = self.ring.lock() {
            if guard.len() >= EVENT_RING_CAPACITY {
                guard.pop_front();
            }
            guard.push_back(ev);
        }
        self.notify.notify_waiters();
    }

    async fn wait_after(
        &self,
        account_id: Option<&str>,
        after_sequence: u64,
        timeout_ms: u64,
    ) -> Vec<BridgeEventDto> {
        let collect = || -> Vec<BridgeEventDto> {
            let Ok(guard) = self.ring.lock() else {
                return Vec::new();
            };
            if let Some(oldest) = guard.front()
                && after_sequence > 0
                && after_sequence.saturating_add(1) < oldest.sequence
            {
                return vec![BridgeEventDto {
                    account_id: account_id.unwrap_or_default().to_owned(),
                    session_generation: oldest.session_generation,
                    sequence: oldest.sequence.saturating_sub(1),
                    event_type: "resyncRequired".into(),
                    payload: json!({"reason": "sequence_gap"}),
                }];
            }
            guard
                .iter()
                .filter(|e| {
                    e.sequence > after_sequence && account_id.is_none_or(|aid| e.account_id == aid)
                })
                .cloned()
                .collect()
        };

        let immediate = collect();
        if !immediate.is_empty() || timeout_ms == 0 {
            return immediate;
        }
        let notified = self.notify.notified();
        let _ = tokio::time::timeout(Duration::from_millis(timeout_ms.min(30_000)), notified).await;
        collect()
    }
}

struct ActiveNostrRuntime {
    client: Client,
    keys: Keys,
    listener_task: JoinHandle<()>,
    sweeper_task: JoinHandle<()>,
}

struct ActiveMeshUdpRuntime {
    socket: Arc<UdpSocket>,
    local_addr: SocketAddr,
    peers: Arc<RwLock<Vec<SocketAddr>>>,
    listener_task: JoinHandle<()>,
}

pub struct RelayChatEngine {
    pub store: Arc<ClientStore>,
    pub mls: Arc<MarmotEngine>,
    pub mesh: Arc<MeshSubsystem>,
    pub calls: Arc<CallSubsystem>,
    events: Arc<EventBus>,
    nostr_runtimes: RwLock<HashMap<String, ActiveNostrRuntime>>,
    mesh_udp_runtimes: RwLock<HashMap<String, ActiveMeshUdpRuntime>>,
}

impl RelayChatEngine {
    pub fn open(data_dir: Option<&Path>) -> Result<Arc<Self>, EngineError> {
        let store = match data_dir {
            Some(dir) => ClientStore::open_in_dir(dir)?,
            None => {
                let tmp = std::env::temp_dir().join(format!("relaychat-mem-{}", Uuid::new_v4()));
                ClientStore::open_in_memory(tmp)?
            }
        };
        Ok(Arc::new(Self {
            store: Arc::new(store),
            mls: Arc::new(MarmotEngine::new()),
            mesh: Arc::new(MeshSubsystem::new()),
            calls: Arc::new(CallSubsystem::new()),
            events: Arc::new(EventBus::new()),
            nostr_runtimes: RwLock::new(HashMap::new()),
            mesh_udp_runtimes: RwLock::new(HashMap::new()),
        }))
    }

    pub async fn shutdown(&self) {
        let mut nostr_map = self.nostr_runtimes.write().await;
        for (_, rt) in nostr_map.drain() {
            rt.listener_task.abort();
            rt.sweeper_task.abort();
            rt.client.disconnect().await;
        }
        let mut mesh_map = self.mesh_udp_runtimes.write().await;
        for (_, rt) in mesh_map.drain() {
            rt.listener_task.abort();
        }
    }

    pub fn verify_generation(
        &self,
        account_id: &str,
        expected_generation: Option<u64>,
    ) -> Result<AccountView, EngineError> {
        let acct = self.store.get_account(account_id)?;
        if let Some(exp) = expected_generation
            && exp != acct.session_generation
        {
            return Err(EngineError::SessionClosed);
        }
        Ok(acct)
    }

    pub async fn wait_events(
        &self,
        account_id: Option<&str>,
        after_sequence: u64,
        timeout_ms: u64,
    ) -> Vec<BridgeEventDto> {
        self.events
            .wait_after(account_id, after_sequence, timeout_ms)
            .await
    }

    pub fn capabilities_for(&self, account: &AccountView) -> Vec<CapabilitySetDto> {
        let has_nostr = account.kind == "nostr";
        vec![
            CapabilitySetDto {
                plane: "nostr".into(),
                authenticated: has_nostr,
                features: if has_nostr {
                    vec![
                        "nip17_dm".into(),
                        "nip28_public_channel".into(),
                        "reactions".into(),
                        "replies".into(),
                        "edit".into(),
                        "redact".into(),
                        "disappearing_ttl".into(),
                        "blossom_e2ee_attachments".into(),
                        "calls_e2ee".into(),
                    ]
                } else {
                    vec![]
                },
                max_text_utf8_bytes: ONLINE_MAX_TEXT_BYTES,
                max_attachment_bytes: MAX_ATTACHMENT_BYTES,
            },
            CapabilitySetDto {
                plane: "marmot".into(),
                authenticated: has_nostr,
                features: if has_nostr {
                    vec![
                        "openmls_rfc9420".into(),
                        "member_add_remove_ratchet".into(),
                        "replies".into(),
                        "reactions".into(),
                        "blossom_e2ee_attachments".into(),
                        "disappearing_ttl".into(),
                    ]
                } else {
                    vec![]
                },
                max_text_utf8_bytes: ONLINE_MAX_TEXT_BYTES,
                max_attachment_bytes: MAX_ATTACHMENT_BYTES,
            },
            CapabilitySetDto {
                plane: "relaymesh".into(),
                authenticated: true,
                features: vec![
                    "noise_xx_direct".into(),
                    "ed25519_public_channel".into(),
                    "gatt_mtu_fragmentation".into(),
                    "multihop_3".into(),
                    "store_and_forward_courier".into(),
                    "qr_verification".into(),
                ],
                max_text_utf8_bytes: RELAYMESH_MAX_TEXT_BYTES,
                max_attachment_bytes: 0,
            },
            CapabilitySetDto {
                plane: "bitchat".into(),
                authenticated: true,
                features: vec!["public_255b_compat".into(), "ed25519_signed".into()],
                max_text_utf8_bytes: BITCHAT_MAX_FRAME_BYTES - 117,
                max_attachment_bytes: 0,
            },
        ]
    }

    pub async fn activate_account(
        self: &Arc<Self>,
        account_id: &str,
    ) -> Result<AccountView, EngineError> {
        let account = self.store.get_account(account_id)?;
        let endpoints = self.store.get_endpoints(account_id)?;
        if account.kind == "nostr" && !endpoints.relays.is_empty() {
            self.ensure_nostr_connected(account_id, &endpoints).await?;
        }
        self.events.emit(
            account_id,
            account.session_generation,
            "accountState",
            json!({"state": "active", "account": &account}),
        );
        Ok(account)
    }

    pub async fn configure_endpoints(
        self: &Arc<Self>,
        account_id: &str,
        config: EndpointConfig,
    ) -> Result<OperationDto, EngineError> {
        let account = self.store.get_account(account_id)?;
        for url in config.relays.iter().chain(config.dm_relays.iter()) {
            let parsed = RelayUrl::parse(url.trim()).map_err(|_| EngineError::InvalidRelay)?;
            if !matches!(parsed.as_str().split(':').next(), Some("ws" | "wss")) {
                return Err(EngineError::InvalidRelay);
            }
        }
        self.store.set_endpoints(account_id, &config)?;
        {
            let mut map = self.nostr_runtimes.write().await;
            if let Some(old) = map.remove(account_id) {
                old.listener_task.abort();
                old.sweeper_task.abort();
                old.client.disconnect().await;
            }
        }
        if account.kind == "nostr" && !config.relays.is_empty() {
            self.ensure_nostr_connected(account_id, &config).await?;
        }
        let op = OperationDto {
            operation_id: Uuid::new_v4().to_string(),
            client_id: format!("relays-{}", now_ms()),
            state: "accepted".into(),
            message_id: None,
            provider_event_id: None,
        };
        self.events.emit(
            account_id,
            account.session_generation,
            "capabilitiesChanged",
            json!({"capabilities": self.capabilities_for(&account)}),
        );
        Ok(op)
    }

    async fn ensure_nostr_connected(
        self: &Arc<Self>,
        account_id: &str,
        endpoints: &EndpointConfig,
    ) -> Result<(Client, Keys), EngineError> {
        {
            let map = self.nostr_runtimes.read().await;
            if let Some(existing) = map.get(account_id) {
                return Ok((existing.client.clone(), existing.keys.clone()));
            }
        }
        let secrets = self.store.load_account_secrets(account_id)?;
        let keys = secrets.nostr_keys()?.ok_or(EngineError::InvalidRequest)?;
        let my_pubkey = keys.public_key();
        let client = Client::builder()
            .authenticator(SignerAuthenticator::new(keys.clone()))
            .build();
        for relay in endpoints.relays.iter().chain(endpoints.dm_relays.iter()) {
            let trimmed = relay.trim();
            if !trimmed.is_empty() {
                client
                    .add_relay(trimmed)
                    .and_connect()
                    .await
                    .map_err(|_| EngineError::InvalidRelay)?;
            }
        }
        client.connect().and_wait(Duration::from_secs(3)).await;

        let mut notifications = client.notifications();

        // Subscribe to NIP-59 GiftWraps (`1059`), Marmot group messages (`445`), and NIP-28 public channels (`42`).
        let _ = client
            .subscribe(
                Filter::new()
                    .pubkey(my_pubkey)
                    .kind(Kind::GiftWrap)
                    .limit(200),
            )
            .await;
        let _ = client
            .subscribe(
                Filter::new()
                    .kind(Kind::Custom(KIND_MLS_GROUP_MESSAGE))
                    .limit(200),
            )
            .await;
        let _ = client
            .subscribe(
                Filter::new()
                    .kinds([Kind::ChannelCreation, Kind::ChannelMessage])
                    .limit(100),
            )
            .await;

        // Publish NIP-17 DM relay list (`kind 10050`) if dm_relays configured
        if !endpoints.dm_relays.is_empty() {
            let mut tags = Vec::new();
            for r in &endpoints.dm_relays {
                if let Ok(t) = Tag::parse(["relay", r]) {
                    tags.push(t);
                }
            }
            if !tags.is_empty()
                && let Ok(ev) = EventBuilder::new(Kind::InboxRelays, "")
                    .tags(tags)
                    .finalize(&keys)
            {
                let _ = client.send_event(&ev).await;
            }
        }

        let engine_weak = Arc::downgrade(self);
        let aid = account_id.to_owned();
        let listener_keys = keys.clone();
        let listener_task = tokio::spawn(async move {
            let mut seen_ids = std::collections::HashSet::new();
            while let Some(notification) = notifications.next().await {
                let maybe_ev = match notification {
                    ClientNotification::Event { event, .. } => Some(*event),
                    ClientNotification::Message { message, .. } => match *message {
                        RelayMessage::Event { event, .. } => Some(event.into_owned()),
                        _ => None,
                    },
                    _ => None,
                };
                if let Some(event) = maybe_ev {
                    if !seen_ids.insert(event.id) {
                        continue;
                    }
                    let Some(engine) = engine_weak.upgrade() else {
                        break;
                    };
                    let _ = engine
                        .handle_inbound_nostr_event(&aid, &listener_keys, event)
                        .await;
                }
            }
        });

        let sweep_weak = Arc::downgrade(self);
        let sweep_aid = account_id.to_owned();
        let sweeper_task = tokio::spawn(async move {
            let mut interval = tokio::time::interval(Duration::from_secs(5));
            loop {
                interval.tick().await;
                let Some(engine) = sweep_weak.upgrade() else {
                    break;
                };
                if let Ok(acct) = engine.store.get_account(&sweep_aid)
                    && let Ok(purged) = engine.store.sweep_expired(&sweep_aid)
                    && purged > 0
                {
                    engine.events.emit(
                        &sweep_aid,
                        acct.session_generation,
                        "timelineChanged",
                        json!({"purged_expired": purged}),
                    );
                }
            }
        });

        let mut map = self.nostr_runtimes.write().await;
        map.insert(
            account_id.to_owned(),
            ActiveNostrRuntime {
                client: client.clone(),
                keys: keys.clone(),
                listener_task,
                sweeper_task,
            },
        );
        Ok((client, keys))
    }

    async fn handle_inbound_nostr_event(
        &self,
        account_id: &str,
        keys: &Keys,
        event: Event,
    ) -> Result<(), EngineError> {
        let acct = self.store.get_account(account_id)?;
        let my_pubkey_hex = acct
            .nostr_public_key
            .clone()
            .ok_or(EngineError::InvalidRequest)?;

        if event.kind == Kind::GiftWrap {
            let (sender_pk, mut rumor) = unwrap_nip59_gift_wrap(keys, &event)?;
            let sender_hex = sender_pk.to_hex();
            if self.store.is_peer_blocked(account_id, "nostr", &sender_hex) {
                return Ok(());
            }
            let rumor_id = rumor.id().to_hex();

            // Marmot OpenMLS Welcome (`kind 444`)
            if rumor.kind == Kind::Custom(KIND_MLS_WELCOME_RUMOR) {
                let env: MarmotWelcomeEnvelope = serde_json::from_str(&rumor.content)
                    .map_err(|_| EngineError::InvalidRequest)?;
                let conv =
                    self.mls
                        .join_from_welcome(&self.store, account_id, &my_pubkey_hex, &env)?;
                self.events.emit(
                    account_id,
                    acct.session_generation,
                    "timelineChanged",
                    json!({"conversation_id": conv.conversation_id, "reason": "marmot_welcome"}),
                );
                return Ok(());
            }

            // Private NIP-17 reaction (`kind 7` inside NIP-59 GiftWrap)
            if rumor.kind == Kind::Reaction {
                if let Some(target_ev) = find_tag_val(&rumor.tags, "e")
                    && let Some(peer_pk) = resolve_dm_counterparty(&rumor, &my_pubkey_hex)
                {
                    let conv = self.store.upsert_conversation(
                        account_id, "nostr", &peer_pk, "nip17", "direct", "private", "",
                    )?;
                    if let Some(updated) = self.store.apply_reaction(
                        account_id,
                        &conv.conversation_id,
                        &target_ev,
                        &sender_hex,
                        rumor.content.trim(),
                    )? {
                        self.events.emit(
                            account_id,
                            acct.session_generation,
                            "timelineChanged",
                            json!({"conversation_id": conv.conversation_id, "message": updated}),
                        );
                    }
                }
                return Ok(());
            }

            // NIP-17 `kind 14` or `kind 15` (encrypted attachment)
            if rumor.kind == Kind::PrivateDirectMessage || rumor.kind == Kind::Custom(15) {
                let Some(peer_pk) = resolve_dm_counterparty(&rumor, &my_pubkey_hex) else {
                    return Ok(());
                };
                let _ = self
                    .store
                    .upsert_peer(account_id, "nostr", &peer_pk, None, None, None)?;
                let conv = self.store.upsert_conversation(
                    account_id, "nostr", &peer_pk, "nip17", "direct", "private", "",
                )?;
                let _ = self.store.upsert_participant(
                    account_id,
                    "nostr",
                    &conv.conversation_id,
                    &peer_pk,
                    "join",
                    "member",
                );

                // Check control tags: receipt / edit / redact
                if let Some(receipt_target) = find_tag_second(&rumor.tags, "receipt") {
                    let r_kind =
                        find_tag_val(&rumor.tags, "receipt").unwrap_or_else(|| "read".into());
                    if let Some(mid) = self.store.record_receipt(
                        account_id,
                        "nostr",
                        &receipt_target,
                        &sender_hex,
                        if r_kind == "delivered" {
                            "delivered"
                        } else {
                            "read"
                        },
                        "nip59_seal",
                    )? {
                        self.events.emit(
                            account_id,
                            acct.session_generation,
                            "operationChanged",
                            json!({"message_id": mid, "state": r_kind}),
                        );
                    }
                    return Ok(());
                }
                if let Some(edit_target) = find_tag_val(&rumor.tags, "edit") {
                    let edited = self.store.edit_message(
                        account_id,
                        &conv.conversation_id,
                        &edit_target,
                        &sender_hex,
                        &rumor.content,
                    )?;
                    self.events.emit(
                        account_id,
                        acct.session_generation,
                        "timelineChanged",
                        json!({"conversation_id": conv.conversation_id, "message": edited}),
                    );
                    return Ok(());
                }
                if let Some(redact_target) = find_tag_val(&rumor.tags, "redact") {
                    let redacted = self.store.redact_message(
                        account_id,
                        &conv.conversation_id,
                        &redact_target,
                        &sender_hex,
                    )?;
                    self.events.emit(
                        account_id,
                        acct.session_generation,
                        "timelineChanged",
                        json!({"conversation_id": conv.conversation_id, "message": redacted}),
                    );
                    return Ok(());
                }

                let reply_to = find_tag_val(&rumor.tags, "e");
                let expires_at_ms = find_tag_val(&rumor.tags, "expiration")
                    .and_then(|s| s.parse::<u64>().ok())
                    .map(|secs| secs.saturating_mul(1000));
                let client_id = find_tag_val(&rumor.tags, "client-id");
                let created_ms = rumor.created_at.as_secs().saturating_mul(1000);

                if rumor.kind == Kind::Custom(15)
                    && let Some(desc) = parse_nip17_kind15_rumor(&rumor)
                {
                    let mkind = message_kind_for_mime(&desc.mime_type);
                    let msg = self.store.insert_or_get_message(
                        account_id,
                        "nostr",
                        &conv.conversation_id,
                        Some(&rumor_id),
                        client_id.as_deref(),
                        &sender_hex,
                        mkind,
                        Some(&MessageBodyEnvelope {
                            text: desc.file_name.clone(),
                            reply_to: reply_to.clone(),
                            reactions: Default::default(),
                            edited: false,
                        }),
                        "available",
                        reply_to.as_deref(),
                        created_ms,
                        expires_at_ms,
                        if sender_hex == my_pubkey_hex {
                            "accepted"
                        } else {
                            "delivered"
                        },
                    )?;
                    if msg.attachments.is_empty() {
                        let _ = self.store.insert_attachment(
                            account_id,
                            &msg.message_id,
                            &desc,
                            None,
                            "pending",
                        )?;
                    }
                    let refreshed = self.store.get_message(account_id, &msg.message_id)?;
                    self.events.emit(
                        account_id,
                        acct.session_generation,
                        "timelineChanged",
                        json!({"conversation_id": conv.conversation_id, "message": refreshed}),
                    );
                    return Ok(());
                }

                let msg = self.store.insert_or_get_message(
                    account_id,
                    "nostr",
                    &conv.conversation_id,
                    Some(&rumor_id),
                    client_id.as_deref(),
                    &sender_hex,
                    "text",
                    Some(&MessageBodyEnvelope {
                        text: rumor.content.clone(),
                        reply_to: reply_to.clone(),
                        reactions: Default::default(),
                        edited: false,
                    }),
                    "available",
                    reply_to.as_deref(),
                    created_ms,
                    expires_at_ms,
                    if sender_hex == my_pubkey_hex {
                        "accepted"
                    } else {
                        "delivered"
                    },
                )?;
                self.events.emit(
                    account_id,
                    acct.session_generation,
                    "timelineChanged",
                    json!({"conversation_id": conv.conversation_id, "message": msg}),
                );
            }
            return Ok(());
        }

        // Marmot OpenMLS group event (`kind 445`)
        if event.kind == Kind::Custom(KIND_MLS_GROUP_MESSAGE) {
            let Some(routing_id) = find_tag_val(&event.tags, "h") else {
                return Ok(());
            };
            if self
                .store
                .lookup_mls_group_by_routing(account_id, &routing_id)?
                .is_none()
            {
                return Ok(());
            }
            match self.mls.process_incoming_group_frame(
                &self.store,
                account_id,
                &my_pubkey_hex,
                &routing_id,
                &event.content,
            ) {
                Ok(ProcessedMarmotOutcome::Application {
                    conversation_id,
                    sender_nostr_pubkey,
                    payload,
                    ..
                }) => {
                    if self
                        .store
                        .is_peer_blocked(account_id, "marmot", &sender_nostr_pubkey)
                    {
                        return Ok(());
                    }
                    if payload.kind == "reaction"
                        && let Some(ref target) = payload.target_id
                    {
                        if let Some(updated) = self.store.apply_reaction(
                            account_id,
                            &conversation_id,
                            target,
                            &sender_nostr_pubkey,
                            &payload.text,
                        )? {
                            self.events.emit(
                                account_id,
                                acct.session_generation,
                                "timelineChanged",
                                json!({"conversation_id": conversation_id, "message": updated}),
                            );
                        }
                        return Ok(());
                    }
                    if payload.kind == "edit"
                        && let Some(ref target) = payload.target_id
                    {
                        let updated = self.store.edit_message(
                            account_id,
                            &conversation_id,
                            target,
                            &sender_nostr_pubkey,
                            &payload.text,
                        )?;
                        self.events.emit(
                            account_id,
                            acct.session_generation,
                            "timelineChanged",
                            json!({"conversation_id": conversation_id, "message": updated}),
                        );
                        return Ok(());
                    }
                    if payload.kind == "redact"
                        && let Some(ref target) = payload.target_id
                    {
                        let redacted = self.store.redact_message(
                            account_id,
                            &conversation_id,
                            target,
                            &sender_nostr_pubkey,
                        )?;
                        self.events.emit(
                            account_id,
                            acct.session_generation,
                            "timelineChanged",
                            json!({"conversation_id": conversation_id, "message": redacted}),
                        );
                        return Ok(());
                    }

                    let msg = self.store.insert_or_get_message(
                        account_id,
                        "marmot",
                        &conversation_id,
                        Some(&event.id.to_hex()),
                        Some(&payload.client_id),
                        &sender_nostr_pubkey,
                        &payload.kind,
                        Some(&MessageBodyEnvelope {
                            text: payload.text.clone(),
                            reply_to: payload.reply_to.clone(),
                            reactions: Default::default(),
                            edited: false,
                        }),
                        "available",
                        payload.reply_to.as_deref(),
                        payload.created_at_ms,
                        payload.expires_at_ms,
                        "delivered",
                    )?;
                    if let Some(ref desc) = payload.attachment
                        && msg.attachments.is_empty()
                    {
                        let _ = self.store.insert_attachment(
                            account_id,
                            &msg.message_id,
                            desc,
                            None,
                            "pending",
                        )?;
                    }
                    let refreshed = self.store.get_message(account_id, &msg.message_id)?;
                    self.events.emit(
                        account_id,
                        acct.session_generation,
                        "timelineChanged",
                        json!({"conversation_id": conversation_id, "message": refreshed}),
                    );
                }
                Ok(ProcessedMarmotOutcome::CommitMerged {
                    conversation_id,
                    new_epoch,
                    members,
                }) => {
                    self.events.emit(
                        account_id,
                        acct.session_generation,
                        "timelineChanged",
                        json!({
                            "conversation_id": conversation_id,
                            "reason": "marmot_epoch_advanced",
                            "epoch": new_epoch,
                            "members": members,
                        }),
                    );
                }
                Ok(ProcessedMarmotOutcome::IgnoredOwnMessage) | Err(_) => {}
            }
            return Ok(());
        }

        // NIP-28 Public Channel creation (`kind 40`)
        if event.kind == Kind::ChannelCreation {
            let title = serde_json::from_str::<Value>(&event.content)
                .ok()
                .and_then(|v| v["name"].as_str().map(str::to_owned))
                .unwrap_or_else(|| format!("#channel-{}", &event.id.to_hex()[..8]));
            let conv = self.store.upsert_conversation(
                account_id,
                "nostr",
                &event.id.to_hex(),
                "public",
                "channel",
                "public",
                &title,
            )?;
            self.events.emit(
                account_id,
                acct.session_generation,
                "timelineChanged",
                json!({"conversation_id": conv.conversation_id, "reason": "nip28_channel_created"}),
            );
            return Ok(());
        }

        // NIP-28 Public Channel message (`kind 42`)
        if event.kind == Kind::ChannelMessage {
            let Some(channel_root) = find_tag_val(&event.tags, "e") else {
                return Ok(());
            };
            let sender_hex = event.pubkey.to_hex();
            if self.store.is_peer_blocked(account_id, "nostr", &sender_hex) {
                return Ok(());
            }
            let existing = self
                .store
                .list_conversations(account_id, true)?
                .into_iter()
                .find(|c| c.plane == "nostr" && c.external_id == channel_root);
            let conv = match existing {
                Some(c) => c,
                None => self.store.upsert_conversation(
                    account_id,
                    "nostr",
                    &channel_root,
                    "public",
                    "channel",
                    "public",
                    &format!("#channel-{}", &channel_root[..channel_root.len().min(8)]),
                )?,
            };
            let msg = self.store.insert_or_get_message(
                account_id,
                "nostr",
                &conv.conversation_id,
                Some(&event.id.to_hex()),
                None,
                &sender_hex,
                "text",
                Some(&MessageBodyEnvelope {
                    text: event.content.clone(),
                    reply_to: None,
                    reactions: Default::default(),
                    edited: false,
                }),
                "available",
                None,
                event.created_at.as_secs().saturating_mul(1000),
                None,
                "delivered",
            )?;
            self.events.emit(
                account_id,
                acct.session_generation,
                "timelineChanged",
                json!({"conversation_id": conv.conversation_id, "message": msg}),
            );
        }
        Ok(())
    }

    pub async fn create_conversation(
        self: &Arc<Self>,
        account_id: &str,
        plane: &str,
        crypto_suite: &str,
        kind: &str,
        title: &str,
        invitees_or_peer: &[String],
    ) -> Result<ConversationView, EngineError> {
        let acct = self.store.get_account(account_id)?;
        match (plane, crypto_suite, kind) {
            ("nostr", "nip17", "direct") => {
                let target = invitees_or_peer
                    .first()
                    .ok_or(EngineError::InvalidRecipient)?;
                let peer_pk = parse_peer(target)?.to_hex();
                let _ = self.store.upsert_peer(
                    account_id,
                    "nostr",
                    &peer_pk,
                    None,
                    Some(title),
                    None,
                )?;
                let conv = self.store.upsert_conversation(
                    account_id, "nostr", &peer_pk, "nip17", "direct", "private", title,
                )?;
                self.store.upsert_participant(
                    account_id,
                    "nostr",
                    &conv.conversation_id,
                    &peer_pk,
                    "join",
                    "member",
                )?;
                Ok(conv)
            }
            ("nostr", "public", "channel") => {
                let channel_id = if let Some(existing_id) = invitees_or_peer.first()
                    && existing_id.len() == 64
                {
                    existing_id.clone()
                } else {
                    let endpoints = self.store.get_endpoints(account_id)?;
                    if !endpoints.relays.is_empty() {
                        let (client, keys) =
                            self.ensure_nostr_connected(account_id, &endpoints).await?;
                        let meta =
                            json!({"name": title, "about": "RelayChat NIP-28 public channel"})
                                .to_string();
                        let ev_id = publish_signed(
                            &client,
                            &keys,
                            EventBuilder::new(Kind::ChannelCreation, meta),
                        )
                        .await?;
                        ev_id.to_hex()
                    } else {
                        hex::encode(crate::crypto::random_bytes::<32>())
                    }
                };
                self.store.upsert_conversation(
                    account_id,
                    "nostr",
                    &channel_id,
                    "public",
                    "channel",
                    "public",
                    title,
                )
            }
            ("marmot", "marmot", "group") => {
                let my_pk = acct
                    .nostr_public_key
                    .as_deref()
                    .ok_or(EngineError::InvalidRequest)?;
                let mut resolved_kps = Vec::with_capacity(invitees_or_peer.len());
                for item in invitees_or_peer {
                    let trimmed = item.trim();
                    if trimmed.is_empty() {
                        continue;
                    }
                    if trimmed.len() == 64 || trimmed.starts_with("npub1") {
                        resolved_kps.push(self.fetch_peer_key_package(account_id, trimmed).await?);
                    } else {
                        resolved_kps.push(trimmed.to_owned());
                    }
                }
                let (conv, _routing, commit_b64, welcome_bundle) =
                    self.mls
                        .create_group(&self.store, account_id, my_pk, title, &resolved_kps)?;
                let endpoints = self.store.get_endpoints(account_id)?;
                if !endpoints.relays.is_empty() {
                    let (client, keys) =
                        self.ensure_nostr_connected(account_id, &endpoints).await?;
                    if let Some(commit) = commit_b64 {
                        let h_tag = Tag::parse(["h", &conv.external_id])
                            .map_err(|_| EngineError::InvalidRequest)?;
                        let _ = publish_signed(
                            &client,
                            &keys,
                            EventBuilder::new(Kind::Custom(KIND_MLS_GROUP_MESSAGE), commit)
                                .tag(h_tag),
                        )
                        .await;
                    }
                    if let Some((recipients, welcome_env)) = welcome_bundle {
                        let content = serde_json::to_string(&welcome_env)
                            .map_err(|_| EngineError::CryptoFailure)?;
                        for recip_hex in recipients {
                            if let Ok(pk) = PublicKey::from_hex(&recip_hex) {
                                let rumor = EventBuilder::new(
                                    Kind::Custom(KIND_MLS_WELCOME_RUMOR),
                                    content.clone(),
                                )
                                .tag(Tag::public_key(pk))
                                .finalize_unsigned(keys.public_key());
                                let _ = publish_gift_wrap(&client, &keys, pk, rumor).await;
                            }
                        }
                    }
                }
                Ok(conv)
            }
            ("relaymesh", "noise", "direct") => {
                let target_fp = invitees_or_peer
                    .first()
                    .ok_or(EngineError::InvalidRecipient)?;
                self.store.upsert_conversation(
                    account_id,
                    "relaymesh",
                    target_fp,
                    "noise",
                    "direct",
                    "private",
                    title,
                )
            }
            ("relaymesh", "public", "channel") => {
                let slug = if title.trim().is_empty() {
                    "nearby-general".to_owned()
                } else {
                    title.trim().trim_start_matches('#').to_owned()
                };
                self.store.upsert_conversation(
                    account_id,
                    "relaymesh",
                    &format!("channel:{slug}"),
                    "public",
                    "channel",
                    "public",
                    &format!("#{slug}"),
                )
            }
            ("bitchat", "public", "channel") => self.store.upsert_conversation(
                account_id,
                "bitchat",
                "bitchat:broadcast",
                "public",
                "channel",
                "public",
                if title.trim().is_empty() {
                    "BitChat Public Mesh"
                } else {
                    title.trim()
                },
            ),
            _ => Err(EngineError::InvalidRequest),
        }
    }

    pub async fn publish_mls_key_package(
        self: &Arc<Self>,
        account_id: &str,
    ) -> Result<(String, String), EngineError> {
        let acct = self.store.get_account(account_id)?;
        let my_pk = acct
            .nostr_public_key
            .as_deref()
            .ok_or(EngineError::InvalidRequest)?;
        let (kp_ref, kp_b64) = self
            .mls
            .generate_key_package_b64(&self.store, account_id, my_pk)?;
        let endpoints = self.store.get_endpoints(account_id)?;
        if !endpoints.relays.is_empty() {
            let (client, keys) = self.ensure_nostr_connected(account_id, &endpoints).await?;
            let d_tag =
                Tag::parse(["d", &kp_ref[..16]]).map_err(|_| EngineError::InvalidRequest)?;
            let enc_tag =
                Tag::parse(["encoding", "base64"]).map_err(|_| EngineError::InvalidRequest)?;
            let _ = publish_signed(
                &client,
                &keys,
                EventBuilder::new(Kind::Custom(KIND_MLS_KEYPACKAGE), kp_b64.clone())
                    .tags([d_tag, enc_tag]),
            )
            .await?;
        }
        Ok((kp_ref, kp_b64))
    }

    pub async fn fetch_peer_key_package(
        self: &Arc<Self>,
        account_id: &str,
        peer_input: &str,
    ) -> Result<String, EngineError> {
        let peer_pk = parse_peer(peer_input)?;
        let endpoints = self.store.get_endpoints(account_id)?;
        let (client, _) = self.ensure_nostr_connected(account_id, &endpoints).await?;
        let events = client
            .fetch_events(
                Filter::new()
                    .author(peer_pk)
                    .kind(Kind::Custom(KIND_MLS_KEYPACKAGE))
                    .limit(5),
            )
            .timeout(Duration::from_secs(4))
            .await
            .map_err(|_| EngineError::RelayRejected)?;
        events
            .into_iter()
            .max_by_key(|e| e.created_at)
            .map(|e| e.content)
            .ok_or(EngineError::InvalidRecipient)
    }

    pub async fn modify_marmot_membership(
        self: &Arc<Self>,
        account_id: &str,
        conversation_id: &str,
        action: &str,
        peer_or_keypackage: &str,
    ) -> Result<OperationDto, EngineError> {
        let acct = self.store.get_account(account_id)?;
        let my_pk = acct
            .nostr_public_key
            .as_deref()
            .ok_or(EngineError::InvalidRequest)?;
        let conv = self.store.get_conversation(account_id, conversation_id)?;
        if conv.plane != "marmot" {
            return Err(EngineError::InvalidRequest);
        }
        let endpoints = self.store.get_endpoints(account_id)?;
        match action {
            "add" => {
                let kp_b64 =
                    if peer_or_keypackage.len() == 64 || peer_or_keypackage.starts_with("npub1") {
                        self.fetch_peer_key_package(account_id, peer_or_keypackage)
                            .await?
                    } else {
                        peer_or_keypackage.to_owned()
                    };
                let (new_epoch, commit_b64, added_pks, welcome_env) =
                    self.mls.add_members_to_group(
                        &self.store,
                        account_id,
                        my_pk,
                        conversation_id,
                        &[kp_b64],
                    )?;
                if !endpoints.relays.is_empty() {
                    let (client, keys) =
                        self.ensure_nostr_connected(account_id, &endpoints).await?;
                    let h_tag = Tag::parse(["h", &conv.external_id])
                        .map_err(|_| EngineError::InvalidRequest)?;
                    let _ = publish_signed(
                        &client,
                        &keys,
                        EventBuilder::new(Kind::Custom(KIND_MLS_GROUP_MESSAGE), commit_b64)
                            .tag(h_tag),
                    )
                    .await;
                    let welcome_str = serde_json::to_string(&welcome_env)
                        .map_err(|_| EngineError::CryptoFailure)?;
                    for rpk in &added_pks {
                        if let Ok(pk) = PublicKey::from_hex(rpk) {
                            let rumor = EventBuilder::new(
                                Kind::Custom(KIND_MLS_WELCOME_RUMOR),
                                welcome_str.clone(),
                            )
                            .tag(Tag::public_key(pk))
                            .finalize_unsigned(keys.public_key());
                            let _ = publish_gift_wrap(&client, &keys, pk, rumor).await;
                        }
                    }
                }
                self.events.emit(
                    account_id,
                    acct.session_generation,
                    "timelineChanged",
                    json!({"conversation_id": conversation_id, "epoch": new_epoch}),
                );
            }
            "remove" => {
                let target_pk = parse_peer(peer_or_keypackage)?.to_hex();
                let (new_epoch, commit_b64) = self.mls.remove_member_from_group(
                    &self.store,
                    account_id,
                    my_pk,
                    conversation_id,
                    &target_pk,
                )?;
                if !endpoints.relays.is_empty() {
                    let (client, keys) =
                        self.ensure_nostr_connected(account_id, &endpoints).await?;
                    let h_tag = Tag::parse(["h", &conv.external_id])
                        .map_err(|_| EngineError::InvalidRequest)?;
                    let _ = publish_signed(
                        &client,
                        &keys,
                        EventBuilder::new(Kind::Custom(KIND_MLS_GROUP_MESSAGE), commit_b64)
                            .tag(h_tag),
                    )
                    .await;
                }
                self.events.emit(
                    account_id,
                    acct.session_generation,
                    "timelineChanged",
                    json!({"conversation_id": conversation_id, "epoch": new_epoch}),
                );
            }
            _ => return Err(EngineError::InvalidRequest),
        }
        Ok(OperationDto {
            operation_id: Uuid::new_v4().to_string(),
            client_id: format!("mls-{action}-{}", now_ms()),
            state: "accepted".into(),
            message_id: None,
            provider_event_id: None,
        })
    }

    pub async fn send_text_in_conversation(
        self: &Arc<Self>,
        account_id: &str,
        conversation_id: &str,
        client_id: &str,
        text: &str,
        reply_to: Option<&str>,
        expires_in_ms: Option<u64>,
    ) -> Result<OperationDto, EngineError> {
        let trimmed = text.trim();
        if trimmed.is_empty() {
            return Err(EngineError::EmptyMessage);
        }
        let acct = self.store.get_account(account_id)?;
        let conv = self.store.get_conversation(account_id, conversation_id)?;
        let created_ms = now_ms();
        let expires_at_ms = expires_in_ms.map(|ttl| created_ms.saturating_add(ttl.max(1000)));

        // Strict plane isolation: never cross-fallback between online and offline planes!
        match (conv.plane.as_str(), conv.crypto_suite.as_str()) {
            ("nostr", "legacy_nip04") => Err(EngineError::InvalidRequest),
            ("nostr", "nip17") => {
                if trimmed.len() > ONLINE_MAX_TEXT_BYTES {
                    return Err(EngineError::PayloadTooLarge);
                }
                let my_pk_hex = acct
                    .nostr_public_key
                    .as_deref()
                    .ok_or(EngineError::InvalidRequest)?;
                let my_pk =
                    PublicKey::from_hex(my_pk_hex).map_err(|_| EngineError::CryptoFailure)?;
                let peer_pk = PublicKey::from_hex(&conv.external_id)
                    .map_err(|_| EngineError::InvalidRecipient)?;
                let outbox = self.store.enqueue_or_load_outbox(
                    account_id,
                    "nostr",
                    conversation_id,
                    client_id,
                    &json!({"text": trimmed, "reply_to": reply_to, "expires_at_ms": expires_at_ms})
                        .to_string(),
                    expires_at_ms,
                )?;
                let msg = self.store.insert_or_get_message(
                    account_id,
                    "nostr",
                    conversation_id,
                    outbox.provider_operation_id.as_deref(),
                    Some(client_id),
                    my_pk_hex,
                    "text",
                    Some(&MessageBodyEnvelope {
                        text: trimmed.to_owned(),
                        reply_to: reply_to.map(str::to_owned),
                        reactions: Default::default(),
                        edited: false,
                    }),
                    "available",
                    reply_to,
                    created_ms,
                    expires_at_ms,
                    "queued",
                )?;
                let endpoints = self.store.get_endpoints(account_id)?;
                if endpoints.relays.is_empty() {
                    self.events.emit(
                        account_id,
                        acct.session_generation,
                        "timelineChanged",
                        json!({"conversation_id": conversation_id, "message": msg}),
                    );
                    return Ok(OperationDto {
                        operation_id: outbox.operation_id,
                        client_id: client_id.to_owned(),
                        state: "queued".into(),
                        message_id: Some(msg.message_id),
                        provider_event_id: None,
                    });
                }
                let (client, keys) = self.ensure_nostr_connected(account_id, &endpoints).await?;
                let mut tags = vec![
                    Tag::public_key(peer_pk),
                    Tag::parse(["client-id", client_id])
                        .map_err(|_| EngineError::InvalidRequest)?,
                ];
                if let Some(r) = reply_to {
                    tags.push(Tag::parse(["e", r]).map_err(|_| EngineError::InvalidRequest)?);
                }
                if let Some(exp_ms) = expires_at_ms {
                    tags.push(
                        Tag::parse(["expiration", &(exp_ms / 1000).to_string()])
                            .map_err(|_| EngineError::InvalidRequest)?,
                    );
                }
                let mut rumor = EventBuilder::new(Kind::PrivateDirectMessage, trimmed)
                    .tags(tags)
                    .finalize_unsigned(my_pk);
                let rumor_id = rumor.id().to_hex();
                let send_res = publish_gift_wrap(&client, &keys, peer_pk, rumor.clone()).await;
                match send_res {
                    Ok(_) => {
                        let _ = publish_gift_wrap(&client, &keys, my_pk, rumor).await;
                        self.store.update_message_delivery(
                            account_id,
                            &msg.message_id,
                            "accepted",
                            Some(&rumor_id),
                        )?;
                        self.store.record_outbox_attempt(
                            account_id,
                            &outbox.operation_id,
                            "accepted",
                            "accepted",
                            Some(&rumor_id),
                            None,
                        )?;
                        let updated = self.store.get_message(account_id, &msg.message_id)?;
                        self.events.emit(
                            account_id,
                            acct.session_generation,
                            "timelineChanged",
                            json!({"conversation_id": conversation_id, "message": updated}),
                        );
                        Ok(OperationDto {
                            operation_id: outbox.operation_id,
                            client_id: client_id.to_owned(),
                            state: "accepted".into(),
                            message_id: Some(msg.message_id),
                            provider_event_id: Some(rumor_id),
                        })
                    }
                    Err(_) => {
                        self.store.update_message_delivery(
                            account_id,
                            &msg.message_id,
                            "uncertain",
                            Some(&rumor_id),
                        )?;
                        self.store.record_outbox_attempt(
                            account_id,
                            &outbox.operation_id,
                            "uncertain",
                            "timeout",
                            Some(&rumor_id),
                            Some("relay_rejected"),
                        )?;
                        Err(EngineError::RelayRejected)
                    }
                }
            }
            ("nostr", "public") => {
                let my_pk_hex = acct
                    .nostr_public_key
                    .as_deref()
                    .ok_or(EngineError::InvalidRequest)?;
                let endpoints = self.store.get_endpoints(account_id)?;
                let mut ev_id_hex = None;
                let mut dstate = "queued";
                if !endpoints.relays.is_empty() {
                    let (client, keys) =
                        self.ensure_nostr_connected(account_id, &endpoints).await?;
                    let root_tag = Tag::parse(["e", &conv.external_id, "", "root"])
                        .map_err(|_| EngineError::InvalidRequest)?;
                    let ev_id = publish_signed(
                        &client,
                        &keys,
                        EventBuilder::new(Kind::ChannelMessage, trimmed).tag(root_tag),
                    )
                    .await?;
                    ev_id_hex = Some(ev_id.to_hex());
                    dstate = "accepted";
                }
                let msg = self.store.insert_or_get_message(
                    account_id,
                    "nostr",
                    conversation_id,
                    ev_id_hex.as_deref(),
                    Some(client_id),
                    my_pk_hex,
                    "text",
                    Some(&MessageBodyEnvelope {
                        text: trimmed.to_owned(),
                        reply_to: reply_to.map(str::to_owned),
                        reactions: Default::default(),
                        edited: false,
                    }),
                    "available",
                    reply_to,
                    created_ms,
                    expires_at_ms,
                    dstate,
                )?;
                self.events.emit(
                    account_id,
                    acct.session_generation,
                    "timelineChanged",
                    json!({"conversation_id": conversation_id, "message": msg}),
                );
                Ok(OperationDto {
                    operation_id: Uuid::new_v4().to_string(),
                    client_id: client_id.to_owned(),
                    state: dstate.into(),
                    message_id: Some(msg.message_id),
                    provider_event_id: ev_id_hex,
                })
            }
            ("marmot", "marmot") => {
                let my_pk_hex = acct
                    .nostr_public_key
                    .as_deref()
                    .ok_or(EngineError::InvalidRequest)?;
                let outbox = self.store.enqueue_or_load_outbox(
                    account_id,
                    "marmot",
                    conversation_id,
                    client_id,
                    trimmed,
                    expires_at_ms,
                )?;
                let payload = MarmotApplicationPayload {
                    client_id: client_id.to_owned(),
                    kind: "text".into(),
                    text: trimmed.to_owned(),
                    reply_to: reply_to.map(str::to_owned),
                    target_id: None,
                    attachment: None,
                    expires_at_ms,
                    created_at_ms: created_ms,
                };
                let (routing_id, cipher_b64, _epoch) = self.mls.encrypt_group_application(
                    &self.store,
                    account_id,
                    my_pk_hex,
                    conversation_id,
                    &payload,
                )?;
                let mut dstate = "queued";
                let mut ev_id = None;
                let endpoints = self.store.get_endpoints(account_id)?;
                if !endpoints.relays.is_empty() {
                    let (client, keys) =
                        self.ensure_nostr_connected(account_id, &endpoints).await?;
                    let h_tag =
                        Tag::parse(["h", &routing_id]).map_err(|_| EngineError::InvalidRequest)?;
                    let sent_id = publish_signed(
                        &client,
                        &keys,
                        EventBuilder::new(Kind::Custom(KIND_MLS_GROUP_MESSAGE), cipher_b64)
                            .tag(h_tag),
                    )
                    .await?;
                    dstate = "accepted";
                    ev_id = Some(sent_id.to_hex());
                }
                let msg = self.store.insert_or_get_message(
                    account_id,
                    "marmot",
                    conversation_id,
                    ev_id.as_deref(),
                    Some(client_id),
                    my_pk_hex,
                    "text",
                    Some(&MessageBodyEnvelope {
                        text: trimmed.to_owned(),
                        reply_to: reply_to.map(str::to_owned),
                        reactions: Default::default(),
                        edited: false,
                    }),
                    "available",
                    reply_to,
                    created_ms,
                    expires_at_ms,
                    dstate,
                )?;
                self.store.record_outbox_attempt(
                    account_id,
                    &outbox.operation_id,
                    dstate,
                    if dstate == "accepted" {
                        "accepted"
                    } else {
                        "rejected"
                    },
                    ev_id.as_deref(),
                    None,
                )?;
                self.events.emit(
                    account_id,
                    acct.session_generation,
                    "timelineChanged",
                    json!({"conversation_id": conversation_id, "message": msg}),
                );
                Ok(OperationDto {
                    operation_id: outbox.operation_id,
                    client_id: client_id.to_owned(),
                    state: dstate.into(),
                    message_id: Some(msg.message_id),
                    provider_event_id: ev_id,
                })
            }
            ("relaymesh", "noise") => {
                if trimmed.len() > RELAYMESH_MAX_TEXT_BYTES {
                    return Err(EngineError::PayloadTooLarge);
                }
                let outbox = self.store.enqueue_or_load_outbox(
                    account_id,
                    "relaymesh",
                    conversation_id,
                    client_id,
                    trimmed,
                    expires_at_ms,
                )?;
                let (msg, packets) = self.mesh.send_private_direct_message(
                    &self.store,
                    account_id,
                    &conv.external_id,
                    client_id,
                    trimmed,
                    reply_to,
                    expires_at_ms,
                )?;
                for pkt in &packets {
                    self.broadcast_mesh_udp(account_id, pkt).await;
                }
                self.store.record_outbox_attempt(
                    account_id,
                    &outbox.operation_id,
                    "carried",
                    "accepted",
                    Some(&msg.message_id),
                    None,
                )?;
                self.events.emit(
                    account_id,
                    acct.session_generation,
                    "timelineChanged",
                    json!({"conversation_id": conversation_id, "message": msg}),
                );
                Ok(OperationDto {
                    operation_id: outbox.operation_id,
                    client_id: client_id.to_owned(),
                    state: "carried".into(),
                    message_id: Some(msg.message_id),
                    provider_event_id: None,
                })
            }
            ("relaymesh", "public") => {
                if trimmed.len() > RELAYMESH_MAX_TEXT_BYTES {
                    return Err(EngineError::PayloadTooLarge);
                }
                let channel = conv
                    .external_id
                    .strip_prefix("channel:")
                    .unwrap_or(&conv.external_id);
                let outbox = self.store.enqueue_or_load_outbox(
                    account_id,
                    "relaymesh",
                    conversation_id,
                    client_id,
                    trimmed,
                    expires_at_ms,
                )?;
                let (msg, cbor, _) = self.mesh.send_public_channel_message(
                    &self.store,
                    account_id,
                    channel,
                    client_id,
                    trimmed,
                    reply_to,
                    expires_at_ms,
                )?;
                self.broadcast_mesh_udp(account_id, &cbor).await;
                self.store.record_outbox_attempt(
                    account_id,
                    &outbox.operation_id,
                    "carried",
                    "accepted",
                    msg.provider_event_id.as_deref(),
                    None,
                )?;
                self.events.emit(
                    account_id,
                    acct.session_generation,
                    "timelineChanged",
                    json!({"conversation_id": conversation_id, "message": msg}),
                );
                Ok(OperationDto {
                    operation_id: outbox.operation_id,
                    client_id: client_id.to_owned(),
                    state: "carried".into(),
                    message_id: Some(msg.message_id),
                    provider_event_id: msg.provider_event_id,
                })
            }
            ("bitchat", "public") => {
                let outbox = self.store.enqueue_or_load_outbox(
                    account_id,
                    "bitchat",
                    conversation_id,
                    client_id,
                    trimmed,
                    None,
                )?;
                let (msg, raw) = self.mesh.send_bitchat_compat_message(
                    &self.store,
                    account_id,
                    client_id,
                    trimmed,
                )?;
                self.broadcast_mesh_udp(account_id, &raw).await;
                self.store.record_outbox_attempt(
                    account_id,
                    &outbox.operation_id,
                    "carried",
                    "accepted",
                    msg.provider_event_id.as_deref(),
                    None,
                )?;
                self.events.emit(
                    account_id,
                    acct.session_generation,
                    "timelineChanged",
                    json!({"conversation_id": conversation_id, "message": msg}),
                );
                Ok(OperationDto {
                    operation_id: outbox.operation_id,
                    client_id: client_id.to_owned(),
                    state: "carried".into(),
                    message_id: Some(msg.message_id),
                    provider_event_id: msg.provider_event_id,
                })
            }
            _ => Err(EngineError::InvalidRequest),
        }
    }

    pub async fn react_to_message(
        self: &Arc<Self>,
        account_id: &str,
        conversation_id: &str,
        target_id: &str,
        emoji: &str,
    ) -> Result<OperationDto, EngineError> {
        let acct = self.store.get_account(account_id)?;
        let conv = self.store.get_conversation(account_id, conversation_id)?;
        let sender_id = acct
            .nostr_public_key
            .clone()
            .unwrap_or_else(|| acct.mesh_fingerprint.clone());
        let updated =
            self.store
                .apply_reaction(account_id, conversation_id, target_id, &sender_id, emoji)?;
        let endpoints = self.store.get_endpoints(account_id)?;

        if conv.plane == "nostr"
            && conv.crypto_suite == "nip17"
            && !endpoints.relays.is_empty()
            && let Some(ref my_hex) = acct.nostr_public_key
        {
            let (client, keys) = self.ensure_nostr_connected(account_id, &endpoints).await?;
            let my_pk = PublicKey::from_hex(my_hex).map_err(|_| EngineError::CryptoFailure)?;
            let peer_pk = PublicKey::from_hex(&conv.external_id)
                .map_err(|_| EngineError::InvalidRecipient)?;
            let target_ev = updated
                .as_ref()
                .and_then(|m| m.provider_event_id.clone())
                .unwrap_or_else(|| target_id.to_owned());
            let rumor = EventBuilder::new(Kind::Reaction, emoji)
                .tags([
                    Tag::public_key(peer_pk),
                    Tag::parse(["e", &target_ev]).map_err(|_| EngineError::InvalidRequest)?,
                ])
                .finalize_unsigned(my_pk);
            let _ = publish_gift_wrap(&client, &keys, peer_pk, rumor).await;
        } else if conv.plane == "marmot"
            && !endpoints.relays.is_empty()
            && let Some(ref my_hex) = acct.nostr_public_key
        {
            let payload = MarmotApplicationPayload {
                client_id: Uuid::new_v4().to_string(),
                kind: "reaction".into(),
                text: emoji.to_owned(),
                reply_to: None,
                target_id: Some(
                    updated
                        .as_ref()
                        .and_then(|m| m.provider_event_id.clone())
                        .unwrap_or_else(|| target_id.to_owned()),
                ),
                attachment: None,
                expires_at_ms: None,
                created_at_ms: now_ms(),
            };
            let (routing_id, cipher_b64, _) = self.mls.encrypt_group_application(
                &self.store,
                account_id,
                my_hex,
                conversation_id,
                &payload,
            )?;
            let (client, keys) = self.ensure_nostr_connected(account_id, &endpoints).await?;
            let h_tag = Tag::parse(["h", &routing_id]).map_err(|_| EngineError::InvalidRequest)?;
            let _ = publish_signed(
                &client,
                &keys,
                EventBuilder::new(Kind::Custom(KIND_MLS_GROUP_MESSAGE), cipher_b64).tag(h_tag),
            )
            .await;
        }

        self.events.emit(
            account_id,
            acct.session_generation,
            "timelineChanged",
            json!({"conversation_id": conversation_id, "message": updated}),
        );
        Ok(OperationDto {
            operation_id: Uuid::new_v4().to_string(),
            client_id: format!("react-{}", now_ms()),
            state: "accepted".into(),
            message_id: updated.map(|m| m.message_id),
            provider_event_id: None,
        })
    }

    pub async fn edit_or_redact_message(
        self: &Arc<Self>,
        account_id: &str,
        conversation_id: &str,
        target_id: &str,
        replacement_text: Option<&str>,
    ) -> Result<OperationDto, EngineError> {
        let acct = self.store.get_account(account_id)?;
        let conv = self.store.get_conversation(account_id, conversation_id)?;
        let sender_id = acct
            .nostr_public_key
            .clone()
            .unwrap_or_else(|| acct.mesh_fingerprint.clone());
        let updated = match replacement_text {
            Some(new_text) => self.store.edit_message(
                account_id,
                conversation_id,
                target_id,
                &sender_id,
                new_text,
            )?,
            None => {
                self.store
                    .redact_message(account_id, conversation_id, target_id, &sender_id)?
            }
        };
        let endpoints = self.store.get_endpoints(account_id)?;
        let wire_target = updated
            .provider_event_id
            .clone()
            .unwrap_or_else(|| target_id.to_owned());

        if conv.plane == "nostr"
            && conv.crypto_suite == "nip17"
            && !endpoints.relays.is_empty()
            && let Some(ref my_hex) = acct.nostr_public_key
        {
            let (client, keys) = self.ensure_nostr_connected(account_id, &endpoints).await?;
            let my_pk = PublicKey::from_hex(my_hex).map_err(|_| EngineError::CryptoFailure)?;
            let peer_pk = PublicKey::from_hex(&conv.external_id)
                .map_err(|_| EngineError::InvalidRecipient)?;
            let control_tag = match replacement_text {
                Some(_) => Tag::parse(["edit", &wire_target]),
                None => Tag::parse(["redact", &wire_target]),
            }
            .map_err(|_| EngineError::InvalidRequest)?;
            let rumor = EventBuilder::new(
                Kind::PrivateDirectMessage,
                replacement_text.unwrap_or_default(),
            )
            .tags([Tag::public_key(peer_pk), control_tag])
            .finalize_unsigned(my_pk);
            let _ = publish_gift_wrap(&client, &keys, peer_pk, rumor).await;
        } else if conv.plane == "marmot"
            && !endpoints.relays.is_empty()
            && let Some(ref my_hex) = acct.nostr_public_key
        {
            let payload = MarmotApplicationPayload {
                client_id: Uuid::new_v4().to_string(),
                kind: if replacement_text.is_some() {
                    "edit".into()
                } else {
                    "redact".into()
                },
                text: replacement_text.unwrap_or_default().to_owned(),
                reply_to: None,
                target_id: Some(wire_target),
                attachment: None,
                expires_at_ms: None,
                created_at_ms: now_ms(),
            };
            let (routing_id, cipher_b64, _) = self.mls.encrypt_group_application(
                &self.store,
                account_id,
                my_hex,
                conversation_id,
                &payload,
            )?;
            let (client, keys) = self.ensure_nostr_connected(account_id, &endpoints).await?;
            let h_tag = Tag::parse(["h", &routing_id]).map_err(|_| EngineError::InvalidRequest)?;
            let _ = publish_signed(
                &client,
                &keys,
                EventBuilder::new(Kind::Custom(KIND_MLS_GROUP_MESSAGE), cipher_b64).tag(h_tag),
            )
            .await;
        }

        self.events.emit(
            account_id,
            acct.session_generation,
            "timelineChanged",
            json!({"conversation_id": conversation_id, "message": updated}),
        );
        Ok(OperationDto {
            operation_id: Uuid::new_v4().to_string(),
            client_id: format!("mutate-{}", now_ms()),
            state: "accepted".into(),
            message_id: Some(updated.message_id),
            provider_event_id: None,
        })
    }

    pub async fn send_encrypted_attachment(
        self: &Arc<Self>,
        account_id: &str,
        conversation_id: &str,
        client_id: &str,
        file_path: &str,
        mime_type: Option<&str>,
    ) -> Result<(OperationDto, AttachmentView), EngineError> {
        let acct = self.store.get_account(account_id)?;
        let conv = self.store.get_conversation(account_id, conversation_id)?;
        if !matches!(conv.plane.as_str(), "nostr" | "marmot") {
            return Err(EngineError::InvalidRequest);
        }
        let secrets = self.store.load_account_secrets(account_id)?;
        let keys = secrets.nostr_keys()?;
        let endpoints = self.store.get_endpoints(account_id)?;
        let my_pk_hex = acct
            .nostr_public_key
            .as_deref()
            .ok_or(EngineError::InvalidRequest)?;

        let prepared = encrypt_and_upload_attachment(
            &self.store,
            account_id,
            keys.as_ref(),
            &endpoints.blossom_url,
            Path::new(file_path),
            mime_type,
        )
        .await?;

        let mkind = message_kind_for_mime(&prepared.descriptor.mime_type);
        let mut ev_id = None;
        let mut dstate = "queued";

        if conv.plane == "nostr" && !endpoints.relays.is_empty() {
            let (client, rt_keys) = self.ensure_nostr_connected(account_id, &endpoints).await?;
            let my_pk = PublicKey::from_hex(my_pk_hex).map_err(|_| EngineError::CryptoFailure)?;
            let peer_pk = PublicKey::from_hex(&conv.external_id)
                .map_err(|_| EngineError::InvalidRecipient)?;
            let mut tags = build_nip17_kind15_tags(peer_pk, &prepared.descriptor, None, None)?;
            tags.push(
                Tag::parse(["client-id", client_id]).map_err(|_| EngineError::InvalidRequest)?,
            );
            let mut rumor = EventBuilder::new(Kind::Custom(15), prepared.descriptor.url.clone())
                .tags(tags)
                .finalize_unsigned(my_pk);
            let rid = rumor.id().to_hex();
            if publish_gift_wrap(&client, &rt_keys, peer_pk, rumor.clone())
                .await
                .is_ok()
            {
                let _ = publish_gift_wrap(&client, &rt_keys, my_pk, rumor).await;
                ev_id = Some(rid);
                dstate = "accepted";
            }
        } else if conv.plane == "marmot" {
            let payload = MarmotApplicationPayload {
                client_id: client_id.to_owned(),
                kind: mkind.into(),
                text: prepared.descriptor.file_name.clone(),
                reply_to: None,
                target_id: None,
                attachment: Some(prepared.descriptor.clone()),
                expires_at_ms: None,
                created_at_ms: now_ms(),
            };
            let (routing_id, cipher_b64, _) = self.mls.encrypt_group_application(
                &self.store,
                account_id,
                my_pk_hex,
                conversation_id,
                &payload,
            )?;
            if !endpoints.relays.is_empty() {
                let (client, rt_keys) = self.ensure_nostr_connected(account_id, &endpoints).await?;
                let h_tag =
                    Tag::parse(["h", &routing_id]).map_err(|_| EngineError::InvalidRequest)?;
                if let Ok(sent_id) = publish_signed(
                    &client,
                    &rt_keys,
                    EventBuilder::new(Kind::Custom(KIND_MLS_GROUP_MESSAGE), cipher_b64).tag(h_tag),
                )
                .await
                {
                    ev_id = Some(sent_id.to_hex());
                    dstate = "accepted";
                }
            }
        }

        let msg = self.store.insert_or_get_message(
            account_id,
            &conv.plane,
            conversation_id,
            ev_id.as_deref(),
            Some(client_id),
            my_pk_hex,
            mkind,
            Some(&MessageBodyEnvelope {
                text: prepared.descriptor.file_name.clone(),
                reply_to: None,
                reactions: Default::default(),
                edited: false,
            }),
            "available",
            None,
            now_ms(),
            None,
            dstate,
        )?;
        let cache_str = prepared.local_cache_path.to_string_lossy().into_owned();
        let att_view = self.store.insert_attachment(
            account_id,
            &msg.message_id,
            &prepared.descriptor,
            Some(&cache_str),
            "available",
        )?;
        let refreshed = self.store.get_message(account_id, &msg.message_id)?;
        self.events.emit(
            account_id,
            acct.session_generation,
            "attachmentProgress",
            json!({"attachment_id": att_view.attachment_id, "state": "available"}),
        );
        self.events.emit(
            account_id,
            acct.session_generation,
            "timelineChanged",
            json!({"conversation_id": conversation_id, "message": refreshed}),
        );
        Ok((
            OperationDto {
                operation_id: Uuid::new_v4().to_string(),
                client_id: client_id.to_owned(),
                state: dstate.into(),
                message_id: Some(msg.message_id),
                provider_event_id: ev_id,
            },
            att_view,
        ))
    }

    pub async fn download_attachment(
        &self,
        account_id: &str,
        attachment_id: &str,
    ) -> Result<AttachmentView, EngineError> {
        let acct = self.store.get_account(account_id)?;
        let secrets = self.store.load_account_secrets(account_id)?;
        let keys = secrets.nostr_keys()?;
        let view =
            download_and_decrypt_attachment(&self.store, account_id, keys.as_ref(), attachment_id)
                .await?;
        self.events.emit(
            account_id,
            acct.session_generation,
            "attachmentProgress",
            json!({"attachment_id": attachment_id, "state": "available", "local_cache_path": view.local_cache_path}),
        );
        Ok(view)
    }

    // === Nearby Mesh Runtime (UDP local mesh bus + GATT frame ABI) ===

    pub async fn start_mesh(
        self: &Arc<Self>,
        account_id: &str,
        mode: &str,
        peer_udp_addrs: &[String],
    ) -> Result<MeshStatusDto, EngineError> {
        let acct = self.store.get_account(account_id)?;
        self.mesh.set_mode(true, Some(mode))?;

        let local_addr = {
            let mut map = self.mesh_udp_runtimes.write().await;
            if let Some(existing) = map.get(account_id) {
                let mut peers_w = existing.peers.write().await;
                for s in peer_udp_addrs {
                    if let Ok(addr) = s.parse::<SocketAddr>()
                        && !peers_w.contains(&addr)
                    {
                        peers_w.push(addr);
                    }
                }
                existing.local_addr
            } else {
                let socket = Arc::new(
                    UdpSocket::bind("127.0.0.1:0")
                        .await
                        .map_err(|_| EngineError::InvalidRelay)?,
                );
                let local_addr = socket.local_addr().map_err(|_| EngineError::InvalidRelay)?;
                let mut parsed_peers = Vec::new();
                for s in peer_udp_addrs {
                    if let Ok(addr) = s.parse::<SocketAddr>() {
                        parsed_peers.push(addr);
                    }
                }
                let peers = Arc::new(RwLock::new(parsed_peers));
                let sock_rx = socket.clone();
                let peers_rx = peers.clone();
                let weak_engine = Arc::downgrade(self);
                let aid = account_id.to_owned();
                let listener_task = tokio::spawn(async move {
                    let mut buf = vec![0u8; 2048];
                    loop {
                        let Ok((n, src_addr)) = sock_rx.recv_from(&mut buf).await else {
                            break;
                        };
                        {
                            let mut pw = peers_rx.write().await;
                            if !pw.contains(&src_addr) {
                                pw.push(src_addr);
                            }
                        }
                        let Some(engine) = weak_engine.upgrade() else {
                            break;
                        };
                        let _ = engine
                            .ingest_mesh_frame(&aid, src_addr.port(), &buf[..n])
                            .await;
                    }
                });
                map.insert(
                    account_id.to_owned(),
                    ActiveMeshUdpRuntime {
                        socket,
                        local_addr,
                        peers,
                        listener_task,
                    },
                );
                local_addr
            }
        };

        // Broadcast our announce beacon + any stored couriers immediately!
        if let Ok((cbor, _)) = self.mesh.build_announce_beacon(&self.store, account_id) {
            self.broadcast_mesh_udp(account_id, &cbor).await;
        }
        if let Ok(couriers) = self.store.take_courier_payloads(account_id, "relaymesh") {
            for (_, _, payload) in couriers {
                self.broadcast_mesh_udp(account_id, &payload).await;
            }
        }
        let status = self
            .mesh
            .status(&self.store, account_id, Some(local_addr.to_string()))?;
        self.events.emit(
            account_id,
            acct.session_generation,
            "capabilitiesChanged",
            json!({"mesh": &status}),
        );
        Ok(status)
    }

    pub async fn stop_mesh(&self, account_id: &str) -> Result<MeshStatusDto, EngineError> {
        let acct = self.store.get_account(account_id)?;
        self.mesh.set_mode(false, Some("off"))?;
        {
            let mut map = self.mesh_udp_runtimes.write().await;
            if let Some(rt) = map.remove(account_id) {
                rt.listener_task.abort();
            }
        }
        let status = self.mesh.status(&self.store, account_id, None)?;
        self.events.emit(
            account_id,
            acct.session_generation,
            "capabilitiesChanged",
            json!({"mesh": &status}),
        );
        Ok(status)
    }

    pub async fn mesh_status(&self, account_id: &str) -> Result<MeshStatusDto, EngineError> {
        let addr = self
            .mesh_udp_runtimes
            .read()
            .await
            .get(account_id)
            .map(|r| r.local_addr.to_string());
        self.mesh.status(&self.store, account_id, addr)
    }

    async fn broadcast_mesh_udp(&self, account_id: &str, packet: &[u8]) {
        let maybe_rt = {
            let map = self.mesh_udp_runtimes.read().await;
            map.get(account_id)
                .map(|r| (r.socket.clone(), r.peers.clone()))
        };
        let Some((socket, peers_lock)) = maybe_rt else {
            return;
        };
        let peers = peers_lock.read().await.clone();
        if peers.is_empty() {
            return;
        }
        if packet.len() <= BITCHAT_MAX_FRAME_BYTES && packet.starts_with(b"BCM1") {
            for p in &peers {
                let _ = socket.send_to(packet, p).await;
            }
            return;
        }
        let seq = (now_ms() & 0xFFFF) as u16;
        if let Ok(frames) =
            MeshSubsystem::fragment_gatt_packet(packet, seq.max(1), DEFAULT_GATT_MTU_PAYLOAD)
        {
            for frame in frames {
                for p in &peers {
                    let _ = socket.send_to(&frame, p).await;
                }
            }
        }
    }

    /// Entry point for BOTH local UDP mesh frames AND mobile BLE GATT characteristic writes!
    pub async fn ingest_mesh_frame(
        &self,
        account_id: &str,
        source_tag: u16,
        frame: &[u8],
    ) -> Result<(), EngineError> {
        let Some(complete_packet) = self.mesh.push_gatt_frame(source_tag, frame)? else {
            return Ok(());
        };
        let acct = self.store.get_account(account_id)?;
        let outcome = self
            .mesh
            .ingest_packet(&self.store, account_id, &complete_packet)?;
        match outcome {
            MeshIngestOutcome::PeerDiscovered(peer) => {
                self.events.emit(
                    account_id,
                    acct.session_generation,
                    "peerChanged",
                    json!({"peer": peer}),
                );
            }
            MeshIngestOutcome::HandshakeProgress {
                peer_fingerprint,
                outbound_frames,
            } => {
                for pkt in outbound_frames {
                    self.broadcast_mesh_udp(account_id, &pkt).await;
                }
                self.events.emit(
                    account_id,
                    acct.session_generation,
                    "peerChanged",
                    json!({"peer_fingerprint": peer_fingerprint, "handshake": "progress"}),
                );
            }
            MeshIngestOutcome::MessageReceived {
                message,
                relay_frames,
            } => {
                for pkt in relay_frames {
                    self.broadcast_mesh_udp(account_id, &pkt).await;
                }
                self.events.emit(
                    account_id,
                    acct.session_generation,
                    "timelineChanged",
                    json!({"conversation_id": message.conversation_id, "message": message}),
                );
            }
            MeshIngestOutcome::AckReceived {
                message_id,
                peer_fingerprint,
            } => {
                self.events.emit(
                    account_id,
                    acct.session_generation,
                    "operationChanged",
                    json!({"message_id": message_id, "peer": peer_fingerprint, "state": "delivered"}),
                );
            }
            MeshIngestOutcome::ForwardedOnly { relay_frames } => {
                for pkt in relay_frames {
                    self.broadcast_mesh_udp(account_id, &pkt).await;
                }
            }
            MeshIngestOutcome::DuplicateOrIgnored => {}
        }
        Ok(())
    }

    pub fn drain_gatt_frames_b64(&self) -> Vec<String> {
        self.mesh
            .drain_outbound_gatt_frames()
            .into_iter()
            .map(|f| BASE64_STD.encode(f))
            .collect()
    }

    // === Calls & Auxiliary Services ===

    pub async fn start_call(
        &self,
        account_id: &str,
        conversation_id: &str,
        video: bool,
    ) -> Result<CallSessionViewDto, EngineError> {
        let acct = self.store.get_account(account_id)?;
        let view = self
            .calls
            .start_call(&self.store, account_id, conversation_id, video)
            .await?;
        self.events.emit(
            account_id,
            acct.session_generation,
            "callState",
            json!({"call": &view}),
        );
        Ok(view)
    }

    pub async fn join_call(
        &self,
        account_id: &str,
        call_id: &str,
        conversation_id: &str,
        invitation_capability: Option<&str>,
    ) -> Result<CallSessionViewDto, EngineError> {
        let acct = self.store.get_account(account_id)?;
        let view = self
            .calls
            .join_call(
                &self.store,
                account_id,
                call_id,
                conversation_id,
                invitation_capability,
            )
            .await?;
        self.events.emit(
            account_id,
            acct.session_generation,
            "callState",
            json!({"call": &view}),
        );
        Ok(view)
    }

    pub async fn end_call(
        &self,
        account_id: &str,
        call_id: &str,
        end_for_all: bool,
    ) -> Result<CallSessionViewDto, EngineError> {
        let acct = self.store.get_account(account_id)?;
        let view = self
            .calls
            .end_or_leave_call(&self.store, account_id, call_id, end_for_all)
            .await?;
        self.events.emit(
            account_id,
            acct.session_generation,
            "callState",
            json!({"call": &view}),
        );
        Ok(view)
    }

    pub async fn register_device(
        &self,
        account_id: &str,
        platform: &str,
    ) -> Result<Value, EngineError> {
        register_device_with_auxiliary(&self.store, account_id, platform).await
    }

    pub async fn bootstrap_relays(&self, service_url: &str) -> Result<Value, EngineError> {
        fetch_bootstrap_relays(service_url).await
    }

    pub async fn snapshot(&self, account_id: &str) -> Result<Value, EngineError> {
        let acct = self.store.get_account(account_id)?;
        let endpoints = self.store.get_endpoints(account_id)?;
        let conversations = self.store.list_conversations(account_id, false)?;
        let peers = self.store.list_peers(account_id, None)?;
        let mesh = self.mesh_status(account_id).await?;
        let active_calls = self.calls.list_active_calls();
        let current_seq = self
            .events
            .next_seq
            .load(Ordering::SeqCst)
            .saturating_sub(1);
        Ok(json!({
            "account": acct,
            "endpoints": endpoints,
            "capabilities": self.capabilities_for(&acct),
            "conversations": conversations,
            "peers": peers,
            "mesh": mesh,
            "calls": active_calls,
            "sequence": current_seq,
        }))
    }

    pub fn timeline_page(
        &self,
        account_id: &str,
        conversation_id: &str,
        cursor: Option<&str>,
        limit: usize,
    ) -> Result<TimelinePageDto, EngineError> {
        self.store
            .timeline_page(account_id, conversation_id, cursor, limit)
    }

    pub fn list_peers(
        &self,
        account_id: &str,
        plane: Option<&str>,
    ) -> Result<Vec<PeerView>, EngineError> {
        self.store.list_peers(account_id, plane)
    }

    pub fn search_messages(
        &self,
        account_id: &str,
        query: &str,
        limit: usize,
    ) -> Result<Vec<MessageViewDto>, EngineError> {
        self.store.search_messages(account_id, query, limit)
    }

    pub fn open_at_path(path_str: Option<&str>) -> Result<Arc<Self>, EngineError> {
        let p = path_str
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(PathBuf::from);
        Self::open(p.as_deref())
    }
}

fn find_tag_val(tags: &Tags, name: &str) -> Option<String> {
    tags.iter().find_map(|t| {
        let s = t.as_slice();
        if s.len() >= 2 && s[0] == name {
            Some(s[1].clone())
        } else {
            None
        }
    })
}

fn find_tag_second(tags: &Tags, name: &str) -> Option<String> {
    tags.iter().find_map(|t| {
        let s = t.as_slice();
        if s.len() >= 3 && s[0] == name {
            Some(s[2].clone())
        } else {
            None
        }
    })
}

async fn publish_signed(
    client: &Client,
    keys: &Keys,
    builder: EventBuilder,
) -> Result<EventId, EngineError> {
    let ev = builder
        .finalize(keys)
        .map_err(|_| EngineError::CryptoFailure)?;
    let out = client
        .send_event(&ev)
        .await
        .map_err(|_| EngineError::RelayRejected)?;
    if out.success.is_empty() {
        Err(EngineError::RelayRejected)
    } else {
        Ok(ev.id)
    }
}

async fn publish_gift_wrap(
    client: &Client,
    keys: &Keys,
    recipient: PublicKey,
    rumor: UnsignedEvent,
) -> Result<EventId, EngineError> {
    let wrap = GiftWrapBuilder::new(recipient, rumor)
        .finalize(keys)
        .map_err(|_| EngineError::CryptoFailure)?;
    let out = client
        .send_event(&wrap)
        .await
        .map_err(|_| EngineError::RelayRejected)?;
    if out.success.is_empty() {
        Err(EngineError::RelayRejected)
    } else {
        Ok(wrap.id)
    }
}

fn unwrap_nip59_gift_wrap(
    keys: &Keys,
    event: &Event,
) -> Result<(PublicKey, UnsignedEvent), EngineError> {
    if event.kind != Kind::GiftWrap {
        return Err(EngineError::InvalidRequest);
    }
    event.verify().map_err(|_| EngineError::CryptoFailure)?;
    let seal_json = nip44::decrypt(keys.secret_key(), &event.pubkey, &event.content)
        .map_err(|_| EngineError::CryptoFailure)?;
    let seal = Event::from_json(seal_json).map_err(|_| EngineError::CryptoFailure)?;
    seal.verify().map_err(|_| EngineError::CryptoFailure)?;
    if seal.kind != Kind::Seal {
        return Err(EngineError::InvalidRequest);
    }
    let rumor_json = nip44::decrypt(keys.secret_key(), &seal.pubkey, &seal.content)
        .map_err(|_| EngineError::CryptoFailure)?;
    let mut rumor = UnsignedEvent::from_json(rumor_json).map_err(|_| EngineError::CryptoFailure)?;
    if rumor.pubkey != seal.pubkey {
        return Err(EngineError::CryptoFailure);
    }
    let _ = rumor.id();
    rumor.verify_id().map_err(|_| EngineError::CryptoFailure)?;
    Ok((seal.pubkey, rumor))
}

fn resolve_dm_counterparty(rumor: &UnsignedEvent, my_pubkey_hex: &str) -> Option<String> {
    let sender = rumor.pubkey.to_hex();
    let p_tags: Vec<String> = rumor
        .tags
        .iter()
        .filter_map(|t| {
            let s = t.as_slice();
            if s.len() >= 2 && s[0] == "p" {
                Some(s[1].clone())
            } else {
                None
            }
        })
        .collect();
    if sender != my_pubkey_hex {
        if p_tags.iter().any(|p| p == my_pubkey_hex) {
            Some(sender)
        } else {
            None
        }
    } else {
        p_tags
            .into_iter()
            .find(|p| p != my_pubkey_hex)
            .or(Some(sender))
    }
}
