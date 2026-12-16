use std::collections::{HashMap, VecDeque};
use std::net::SocketAddr;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Arc, Mutex};
use std::time::Duration;

use base64::Engine;
use base64::engine::general_purpose::STANDARD as BASE64_STD;
use futures_util::StreamExt;
use nostr_sdk::prelude::*;
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use tokio::net::UdpSocket;
use tokio::sync::{Notify, RwLock};
use tokio::task::JoinHandle;
use uuid::Uuid;

use crate::aux_client::{
    aux_delete_push_registration, aux_get_preferences, aux_list_devices, aux_put_preferences,
    aux_refresh_session, aux_rename_device, aux_revoke_current_session, aux_revoke_device,
    aux_submit_diagnostics, aux_upsert_push_registration,
};
use crate::bitchat_wire::{BITCHAT_MAX_CONTENT_UTF8_BYTES, BitchatWirePacket};
use crate::calls::{
    CallSessionViewDto, CallSignalPayload, CallSubsystem, fetch_bootstrap_relays,
    register_device_with_auxiliary,
};
use crate::media::{
    MAX_ATTACHMENT_BYTES, build_attachment_metadata_tags, build_compact_voice_note_wav_bytes,
    build_nip17_kind15_tags, build_voice_note_wav_bytes, delete_attachment_everywhere,
    download_and_decrypt_attachment, encrypt_and_upload_attachment,
    encrypt_and_upload_attachment_bytes, extract_wav_metadata, infer_mime_type,
    message_kind_for_mime, parse_attachment_descriptor_from_tags, parse_nip17_kind15_rumor,
    sanitize_display_filename,
};
use crate::mesh::{
    BITCHAT_MAX_FRAME_BYTES, DEFAULT_GATT_MTU_PAYLOAD, MAX_OFFLINE_ATTACHMENT_BYTES,
    MeshIngestOutcome, MeshStatusDto, MeshSubsystem,
};
use crate::mls::{
    KIND_MLS_GROUP_MESSAGE, KIND_MLS_KEYPACKAGE, KIND_MLS_WELCOME_RUMOR, MarmotApplicationPayload,
    MarmotEngine, MarmotWelcomeEnvelope, ProcessedMarmotOutcome,
};
use crate::nostr_ext::{
    ContactEntryDto, ProfileMetadataDto, RelayPolicyEntryDto, is_safe_discovered_relay_url,
    is_valid_nostr_relay_url, nip46_connect_bunker, parse_kind0_metadata_event,
    parse_kind3_contacts_event, parse_kind10002_relay_list_event, verify_nip05_identifier,
};
use crate::session::{EngineError, parse_peer};
use crate::store::{
    AccountView, AttachmentView, ClientStore, ConversationView, EndpointConfig,
    MessageBodyEnvelope, MessageViewDto, PeerView, TimelinePageDto, now_ms,
};

const EVENT_RING_CAPACITY: usize = 512;
const RELAYMESH_MAX_TEXT_BYTES: usize = 4096;
const ONLINE_MAX_TEXT_BYTES: usize = 16_384;

pub(crate) fn parse_socks5_proxy_addr(raw: &str) -> Result<Option<SocketAddr>, EngineError> {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return Ok(None);
    }
    if trimmed.len() > 256 || trimmed.chars().any(char::is_control) {
        return Err(EngineError::InvalidRelay);
    }
    let parsed = url::Url::parse(trimmed).map_err(|_| EngineError::InvalidRelay)?;
    if !matches!(parsed.scheme(), "socks5" | "socks5h")
        || !parsed.username().is_empty()
        || parsed.password().is_some()
        || !(parsed.path().is_empty() || parsed.path() == "/")
        || parsed.query().is_some()
        || parsed.fragment().is_some()
    {
        return Err(EngineError::InvalidRelay);
    }
    let port = parsed.port().ok_or(EngineError::InvalidRelay)?;
    if port == 0 {
        return Err(EngineError::InvalidRelay);
    }
    let host = parsed.host_str().ok_or(EngineError::InvalidRelay)?;
    let clean = host.trim_matches(|c| c == '[' || c == ']');
    let ip: std::net::IpAddr = if clean.eq_ignore_ascii_case("localhost") {
        std::net::IpAddr::V4(std::net::Ipv4Addr::LOCALHOST)
    } else {
        clean.parse().map_err(|_| EngineError::InvalidRelay)?
    };
    Ok(Some(SocketAddr::new(ip, port)))
}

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
    closed: AtomicBool,
    ring: Mutex<VecDeque<BridgeEventDto>>,
    notify: Notify,
}

impl EventBus {
    fn new() -> Self {
        Self {
            next_seq: AtomicU64::new(1),
            closed: AtomicBool::new(false),
            ring: Mutex::new(VecDeque::with_capacity(EVENT_RING_CAPACITY)),
            notify: Notify::new(),
        }
    }

    /// Marks the event bus closed and wakes all blocked `events_wait` callers
    /// immediately so long-sleep mobile event pumps (5s/25s) still shut down in <5 ms (#56).
    fn close(&self) {
        self.closed.store(true, Ordering::SeqCst);
        self.notify.notify_waiters();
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

    fn purge_account(&self, account_id: &str) {
        if let Ok(mut guard) = self.ring.lock() {
            guard.retain(|e| e.account_id != account_id);
        }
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

        let notified = self.notify.notified();
        tokio::pin!(notified);
        notified.as_mut().enable();
        let immediate = collect();
        if !immediate.is_empty() || timeout_ms == 0 || self.closed.load(Ordering::SeqCst) {
            return immediate;
        }
        let _ = tokio::time::timeout(Duration::from_millis(timeout_ms.min(30_000)), notified).await;
        collect()
    }
}

struct ActiveNostrRuntime {
    client: Client,
    signer: crate::nostr_ext::AccountNostrSigner,
    listener_task: JoinHandle<()>,
    sweeper_task: JoinHandle<()>,
}

struct ActiveMeshUdpRuntime {
    socket: Arc<UdpSocket>,
    local_addr: SocketAddr,
    peers: Arc<RwLock<Vec<SocketAddr>>>,
    listener_task: JoinHandle<()>,
    ingest_worker: JoinHandle<()>,
    discovery_task: Option<JoinHandle<()>>,
}

enum AttachmentUploadInput<'a> {
    FilePath(&'a str),
    Memory {
        file_name: String,
        bytes: zeroize::Zeroizing<Vec<u8>>,
    },
}

pub struct RelayChatEngine {
    pub store: Arc<ClientStore>,
    pub mls: Arc<MarmotEngine>,
    pub mesh: Arc<MeshSubsystem>,
    pub calls: Arc<CallSubsystem>,
    events: Arc<EventBus>,
    nostr_runtimes: RwLock<HashMap<String, ActiveNostrRuntime>>,
    suspended_nostr_accounts: Mutex<Vec<String>>,
    mesh_udp_runtimes: RwLock<HashMap<String, ActiveMeshUdpRuntime>>,
    mesh_tx_lock: tokio::sync::Mutex<()>,
    pub(crate) personal_sync_lock: Mutex<()>,
    uploads: Mutex<HashMap<(String, u64, String), tokio::sync::oneshot::Sender<()>>>,
    pin_unlock_failures: std::sync::Mutex<HashMap<String, (u32, u64)>>,
    sos_last_sent_ms: std::sync::Mutex<HashMap<String, u64>>,
    pending_marmot_frames:
        std::sync::Mutex<HashMap<(String, String), std::collections::VecDeque<Event>>>,
    giftwrap_sync_cursor_secs: std::sync::Mutex<HashMap<String, (u64, u64)>>,
    published_relay_list_digest: std::sync::Mutex<HashMap<String, String>>,
}

impl RelayChatEngine {
    pub fn open(data_dir: Option<&Path>) -> Result<Arc<Self>, EngineError> {
        Self::open_with_kek(data_dir, None)
    }

    pub fn open_with_kek(
        data_dir: Option<&Path>,
        vault_kek: Option<[u8; 32]>,
    ) -> Result<Arc<Self>, EngineError> {
        Self::open_with_kek_policy(data_dir, vault_kek, false)
    }

    pub fn open_with_kek_policy(
        data_dir: Option<&Path>,
        vault_kek: Option<[u8; 32]>,
        require_kek: bool,
    ) -> Result<Arc<Self>, EngineError> {
        crate::ensure_crypto_provider();
        let store = match data_dir {
            Some(dir) => match vault_kek {
                Some(kek) => ClientStore::open_in_dir_with_kek_policy(dir, Some(kek), require_kek)?,
                None if require_kek => ClientStore::open_in_dir_with_kek_policy(dir, None, true)?,
                None => ClientStore::open_in_dir(dir)?,
            },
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
            suspended_nostr_accounts: Mutex::new(Vec::new()),
            mesh_udp_runtimes: RwLock::new(HashMap::new()),
            mesh_tx_lock: tokio::sync::Mutex::new(()),
            personal_sync_lock: Mutex::new(()),
            uploads: Mutex::new(HashMap::new()),
            pin_unlock_failures: std::sync::Mutex::new(HashMap::new()),
            sos_last_sent_ms: std::sync::Mutex::new(HashMap::new()),
            pending_marmot_frames: std::sync::Mutex::new(HashMap::new()),
            giftwrap_sync_cursor_secs: std::sync::Mutex::new(HashMap::new()),
            published_relay_list_digest: std::sync::Mutex::new(HashMap::new()),
        }))
    }

    fn flush_giftwrap_sync_cursors(&self) {
        let pending: Vec<(String, u64)> = {
            let Ok(mut map) = self.giftwrap_sync_cursor_secs.lock() else {
                return;
            };
            let mut out = Vec::new();
            for (aid, (latest, persisted)) in map.iter_mut() {
                if *latest > *persisted {
                    *persisted = *latest;
                    out.push((aid.clone(), *latest));
                }
            }
            out
        };
        for (aid, ts) in pending {
            let _ = self
                .store
                .put_setting(&aid, "nostr_giftwrap_sync_secs", &ts.to_string());
        }
    }

    fn record_giftwrap_sync_cursor(&self, account_id: &str, now_secs: u64) {
        // Coalesce cursor persistence to at most once every 30s per account so
        // burst reconnect syncs don't trigger hundreds of redundant SQLite writes.
        let should_persist = {
            let Ok(mut map) = self.giftwrap_sync_cursor_secs.lock() else {
                return;
            };
            let entry = map.entry(account_id.to_owned()).or_insert((now_secs, 0));
            if now_secs > entry.0 {
                entry.0 = now_secs;
            }
            if now_secs.saturating_sub(entry.1) >= 30 {
                entry.1 = now_secs;
                true
            } else {
                false
            }
        };
        if should_persist {
            let _ = self.store.put_setting(
                account_id,
                "nostr_giftwrap_sync_secs",
                &now_secs.to_string(),
            );
        }
    }

    pub fn cancel_upload(&self, account: &str, generation: u64, client: &str) -> bool {
        self.uploads
            .lock()
            .ok()
            .and_then(|mut uploads| {
                uploads.remove(&(account.to_owned(), generation, client.to_owned()))
            })
            .is_some_and(|cancel| cancel.send(()).is_ok())
    }

    pub async fn shutdown(&self) {
        self.events.close();
        self.flush_giftwrap_sync_cursors();
        if let Ok(mut suspended) = self.suspended_nostr_accounts.lock() {
            suspended.clear();
        }
        let mut nostr_map = self.nostr_runtimes.write().await;
        for (_, rt) in nostr_map.drain() {
            rt.listener_task.abort();
            rt.sweeper_task.abort();
            rt.client.disconnect().await;
        }
        let mut mesh_map = self.mesh_udp_runtimes.write().await;
        for (_, rt) in mesh_map.drain() {
            rt.listener_task.abort();
            rt.ingest_worker.abort();
            if let Some(dt) = rt.discovery_task {
                dt.abort();
            }
        }
        if let Ok(mut pending) = self.pending_marmot_frames.lock() {
            pending.clear();
        }
        crate::set_active_socks5_proxy(None, None);
    }

    /// Suspends or resumes persistent Nostr relay WebSockets for mobile deep-sleep (#56).
    /// Disconnecting idle relay sockets in background lets cellular/Wi-Fi modems exit
    /// high-power RRC tail states (push/JobScheduler handles background wakeups), while
    /// returning to foreground reconnects all unlocked accounts immediately.
    pub async fn set_power_state(self: &Arc<Self>, backgrounded: bool) -> usize {
        if backgrounded {
            let drained: Vec<(String, ActiveNostrRuntime)> = {
                let mut map = self.nostr_runtimes.write().await;
                map.drain().collect()
            };
            let count = drained.len();
            if count > 0
                && let Ok(mut suspended) = self.suspended_nostr_accounts.lock()
            {
                for (aid, _) in &drained {
                    if !suspended.contains(aid) {
                        suspended.push(aid.clone());
                    }
                }
            }
            for (_, rt) in drained {
                rt.listener_task.abort();
                rt.sweeper_task.abort();
                rt.client.disconnect().await;
            }
            self.flush_giftwrap_sync_cursors();
            let _ = self.store.compact_for_background();
            count
        } else {
            let to_resume: Vec<String> = {
                let Ok(mut suspended) = self.suspended_nostr_accounts.lock() else {
                    return 0;
                };
                std::mem::take(&mut *suspended)
            };
            let mut resumed = 0usize;
            for aid in to_resume {
                if self.store.is_account_locked(&aid) {
                    continue;
                }
                if let Ok(endpoints) = self.store.get_endpoints(&aid)
                    && self.ensure_nostr_connected(&aid, &endpoints).await.is_ok()
                {
                    resumed += 1;
                }
            }
            resumed
        }
    }

    pub async fn active_nostr_runtime_count(&self) -> usize {
        self.nostr_runtimes.read().await.len()
    }

    pub async fn stop_account_runtimes(&self, account_id: &str) {
        let removed_nostr = {
            let mut nostr_map = self.nostr_runtimes.write().await;
            nostr_map.remove(account_id)
        };
        if let Some(rt) = removed_nostr {
            rt.listener_task.abort();
            rt.sweeper_task.abort();
            rt.client.disconnect().await;
        }
        if let Ok(mut suspended) = self.suspended_nostr_accounts.lock() {
            suspended.retain(|a| a != account_id);
        }
        crate::clear_active_socks5_proxy_for(account_id);
        if let Ok(mut pending) = self.pending_marmot_frames.lock() {
            pending.retain(|(aid, _), _| aid != account_id);
        }
        if let Ok(mut cursors) = self.giftwrap_sync_cursor_secs.lock() {
            cursors.remove(account_id);
        }
        if let Ok(mut digests) = self.published_relay_list_digest.lock() {
            digests.remove(account_id);
        }
        let _ = self.stop_mesh(account_id).await;
        self.mesh.purge_account_state(account_id);
        let _ = self.calls.terminate_calls_for_account(account_id);
        self.events.purge_account(account_id);
    }

    pub fn verify_generation(
        &self,
        account_id: &str,
        expected_generation: Option<u64>,
    ) -> Result<AccountView, EngineError> {
        if self.store.is_account_locked(account_id) {
            return Err(EngineError::AccountLocked);
        }
        let acct = self.store.get_account(account_id)?;
        if let Some(exp) = expected_generation
            && exp != acct.session_generation
        {
            return Err(EngineError::SessionClosed);
        }
        Ok(acct)
    }

    pub fn emit_bridge_event(
        &self,
        account_id: &str,
        session_generation: u64,
        event_type: &str,
        payload: Value,
    ) {
        self.events
            .emit(account_id, session_generation, event_type, payload);
    }

    pub fn set_account_pin(&self, account_id: &str, pin: &str) -> Result<AccountView, EngineError> {
        self.set_account_pin_with_current(account_id, pin, None)
    }

    pub fn set_account_pin_with_current(
        &self,
        account_id: &str,
        pin: &str,
        current_pin: Option<&str>,
    ) -> Result<AccountView, EngineError> {
        self.store
            .set_account_pin_with_current(account_id, pin, current_pin)?;
        let acct = self.store.get_account(account_id)?;
        self.events.emit(
            account_id,
            acct.session_generation,
            "accountState",
            json!({"state": "pin_configured", "account": &acct}),
        );
        Ok(acct)
    }

    pub fn clear_account_pin(
        &self,
        account_id: &str,
        current_pin: &str,
    ) -> Result<AccountView, EngineError> {
        self.store.clear_account_pin(account_id, current_pin)?;
        let acct = self.store.get_account(account_id)?;
        self.events.emit(
            account_id,
            acct.session_generation,
            "accountState",
            json!({"state": "pin_cleared", "account": &acct}),
        );
        Ok(acct)
    }

    pub async fn lock_account(&self, account_id: &str) -> Result<AccountView, EngineError> {
        self.stop_account_runtimes(account_id).await;
        self.store.lock_account(account_id)?;
        let acct = self.store.get_account(account_id)?;
        self.events.emit(
            account_id,
            acct.session_generation,
            "accountState",
            json!({"state": "locked", "account": &acct}),
        );
        Ok(acct)
    }

    pub async fn unlock_account(
        self: &Arc<Self>,
        account_id: &str,
        pin: &str,
    ) -> Result<AccountView, EngineError> {
        let now = now_ms();
        if let Ok(guard) = self.pin_unlock_failures.lock()
            && let Some(&(_, cooldown_until)) = guard.get(account_id)
            && now < cooldown_until
        {
            return Err(EngineError::ResourceLimit);
        }
        // Check Duress PIN before primary PIN: executes silent wipe or decoy account seamlessly.
        if let Some(duress_action) = self.store.check_duress_pin(account_id, pin) {
            if let Ok(mut guard) = self.pin_unlock_failures.lock() {
                guard.remove(account_id);
            }
            if duress_action == "wipe" {
                let all_accounts = self.store.list_accounts().unwrap_or_default();
                for existing in all_accounts {
                    self.stop_account_runtimes(&existing.account_id).await;
                    let _ = self.store.delete_account(&existing.account_id);
                }
                // Cryptographically shred any unrecoverable flash pages previously
                // encrypted under the old master key (Alert #5).
                let _ = self.store.rotate_vault_master_key_for_wipe();
                let decoy = self.store.create_local_account(Some("RelayChat"))?;
                self.events.emit(
                    &decoy.account_id,
                    decoy.session_generation,
                    "accountState",
                    json!({"state": "unlocked", "account": &decoy, "duress_wiped": true}),
                );
                return Ok(decoy);
            } else {
                self.stop_account_runtimes(account_id).await;
                let decoy = self.store.create_local_account(Some("RelayChat"))?;
                // Hide real accounts from `list_accounts()` while in decoy session (Alert #5).
                self.store
                    .set_decoy_visible_account(Some(decoy.account_id.clone()));
                self.events.emit(
                    &decoy.account_id,
                    decoy.session_generation,
                    "accountState",
                    json!({"state": "unlocked", "account": &decoy}),
                );
                return Ok(decoy);
            }
        }
        let acct = match self.store.unlock_account(account_id, Some(pin)) {
            Ok(acct) => {
                if let Ok(mut guard) = self.pin_unlock_failures.lock() {
                    guard.remove(account_id);
                }
                acct
            }
            Err(err) => {
                if matches!(
                    err,
                    EngineError::CryptoFailure | EngineError::InvalidRequest
                ) && let Ok(mut guard) = self.pin_unlock_failures.lock()
                {
                    let count = guard
                        .get(account_id)
                        .map(|(c, _)| *c)
                        .unwrap_or(0)
                        .saturating_add(1);
                    let cooldown = if count >= 8 {
                        now.saturating_add(15_000)
                    } else if count >= 5 {
                        now.saturating_add(5_000)
                    } else {
                        0
                    };
                    guard.insert(account_id.to_owned(), (count, cooldown));
                }
                return Err(err);
            }
        };
        let _ = self.sync_active_socks5_proxy(account_id);
        if let Ok(endpoints) = self.store.get_endpoints(account_id)
            && acct.kind == "nostr"
            && !endpoints.relays.is_empty()
        {
            let _ = self.ensure_nostr_connected(account_id, &endpoints).await;
            let _ = self.flush_outbox(account_id).await;
        }
        self.events.emit(
            account_id,
            acct.session_generation,
            "accountState",
            json!({"state": "unlocked", "account": &acct}),
        );
        Ok(acct)
    }

    pub async fn connect_nip46_account(
        self: &Arc<Self>,
        bunker_uri: &str,
        display_name: Option<&str>,
        mut endpoints: EndpointConfig,
    ) -> Result<AccountView, EngineError> {
        let (remote_user_pk_hex, client_secret_hex, relays) =
            nip46_connect_bunker(bunker_uri).await?;
        if endpoints.relays.is_empty() {
            endpoints.relays = relays;
        }
        let acct = self.store.import_nip46_bunker_account(
            &remote_user_pk_hex,
            bunker_uri,
            &client_secret_hex,
            display_name,
            endpoints,
        )?;
        self.activate_account(&acct.account_id).await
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
                        "nip00_profile".into(),
                        "nip02_contacts".into(),
                        "nip05_dns".into(),
                        "nip17_dm".into(),
                        "nip28_public_channel".into(),
                        "nip46_remote_signer".into(),
                        "nip65_relay_list".into(),
                        "reactions".into(),
                        "replies".into(),
                        "edit".into(),
                        "redact".into(),
                        "read_receipts".into(),
                        "disappearing_ttl".into(),
                        "blossom_e2ee_attachments".into(),
                        "voice_notes".into(),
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
                        "device_pairing".into(),
                        "replies".into(),
                        "reactions".into(),
                        "edit".into(),
                        "redact".into(),
                        "read_receipts".into(),
                        "blossom_e2ee_attachments".into(),
                        "voice_notes".into(),
                        "disappearing_ttl".into(),
                        "calls_e2ee".into(),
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
                    "rcm1_binary_frame".into(),
                    "noise_xx_direct".into(),
                    "ed25519_public_channel".into(),
                    "gatt_mtu_fragmentation_64kib".into(),
                    "multihop_3".into(),
                    "store_and_forward_courier".into(),
                    "courier_opt_in".into(),
                    "offline_inline_attachments".into(),
                    "voice_notes".into(),
                    "read_receipts".into(),
                    "qr_verification".into(),
                ],
                max_text_utf8_bytes: RELAYMESH_MAX_TEXT_BYTES,
                max_attachment_bytes: MAX_OFFLINE_ATTACHMENT_BYTES as u64,
            },
            CapabilitySetDto {
                plane: "bitchat".into(),
                authenticated: true,
                features: vec![
                    "bitchat_v1_binary_tlv".into(),
                    "public_255b_compat".into(),
                    "noise_private_255b".into(),
                    "ed25519_signed".into(),
                ],
                max_text_utf8_bytes: BITCHAT_MAX_CONTENT_UTF8_BYTES,
                max_attachment_bytes: 0,
            },
        ]
    }

    pub(crate) fn sync_active_socks5_proxy(
        &self,
        account_id: &str,
    ) -> Result<Option<SocketAddr>, EngineError> {
        let proxy_raw = self
            .store
            .get_setting(account_id, "endpoint_proxy_url")
            .ok()
            .flatten()
            .unwrap_or_default();
        let parsed = parse_socks5_proxy_addr(&proxy_raw)?;
        crate::set_active_socks5_proxy(Some(account_id), parsed);
        Ok(parsed)
    }

    pub async fn activate_account(
        self: &Arc<Self>,
        account_id: &str,
    ) -> Result<AccountView, EngineError> {
        if self.store.is_account_locked(account_id) {
            return Err(EngineError::AccountLocked);
        }
        let account = self.store.get_account(account_id)?;
        let _ = self.sync_active_socks5_proxy(account_id);
        let endpoints = self.store.get_endpoints(account_id)?;
        if account.kind == "nostr" && !endpoints.relays.is_empty() {
            self.ensure_nostr_connected(account_id, &endpoints).await?;
            let _ = self.flush_outbox(account_id).await;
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
            let trimmed = url.trim();
            if !is_valid_nostr_relay_url(trimmed) {
                return Err(EngineError::InvalidRelay);
            }
            let _ = RelayUrl::parse(trimmed).map_err(|_| EngineError::InvalidRelay)?;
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
            let _ = self.flush_outbox(account_id).await;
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
    ) -> Result<(Client, crate::nostr_ext::AccountNostrSigner), EngineError> {
        let active_proxy = self.sync_active_socks5_proxy(account_id)?;
        {
            let map = self.nostr_runtimes.read().await;
            if let Some(existing) = map.get(account_id) {
                return Ok((existing.client.clone(), existing.signer.clone()));
            }
        }
        let signer = self
            .store
            .account_nostr_signer(account_id)?
            .ok_or(EngineError::InvalidRequest)?;
        crate::ensure_crypto_provider();
        let my_pubkey = signer.public_key();
        let mut client_builder = Client::builder()
            .authenticator(SignerAuthenticator::new(signer.transport_keys().clone()));
        if let Some(proxy_addr) = active_proxy {
            client_builder = client_builder.proxy(nostr_sdk::proxy::Proxy::all(proxy_addr));
        }
        let client = client_builder.build();
        let mut seen_relays = std::collections::HashSet::new();
        for relay in endpoints.relays.iter().chain(endpoints.dm_relays.iter()) {
            let trimmed = relay.trim();
            if !trimmed.is_empty() && seen_relays.insert(trimmed.to_owned()) {
                client
                    .add_relay(trimmed)
                    .await
                    .map_err(|_| EngineError::InvalidRelay)?;
            }
        }
        client.connect().and_wait(Duration::from_secs(2)).await;

        let mut notifications = client.notifications();

        // Subscribe to NIP-59 GiftWraps (`1059`) with 2-day (`172800`s) randomized-timestamp overlap,
        // Marmot group messages (`445`), and NIP-28 public channels (`42`).
        let mut giftwrap_filter = Filter::new()
            .pubkey(my_pubkey)
            .kind(Kind::GiftWrap)
            .limit(500);
        if let Ok(Some(raw_sync)) = self
            .store
            .get_setting(account_id, "nostr_giftwrap_sync_secs")
            && let Ok(sync_secs) = raw_sync.trim().parse::<u64>()
            && sync_secs > 0
        {
            // 48h NIP-59 randomized-timestamp window (172_800s) + 2h clock-skew buffer (180_000s).
            giftwrap_filter =
                giftwrap_filter.since(Timestamp::from_secs(sync_secs.saturating_sub(180_000)));
        }
        let _ = tokio::time::timeout(
            Duration::from_secs(2),
            client.subscribe(giftwrap_filter.clone()),
        )
        .await;
        let _ = self.store.put_setting(
            account_id,
            "nostr_giftwrap_sync_secs",
            &Timestamp::now().as_secs().to_string(),
        );
        let marmot_global_filter = Filter::new()
            .kind(Kind::Custom(KIND_MLS_GROUP_MESSAGE))
            .limit(200);
        let _ = tokio::time::timeout(
            Duration::from_secs(2),
            client.subscribe(marmot_global_filter.clone()),
        )
        .await;
        let mut marmot_h_filter: Option<Filter> = None;
        if let Ok(groups) = self.store.list_mls_groups_for_backup(account_id) {
            let routing_ids: Vec<String> = groups
                .into_iter()
                .map(|g| g.routing_id_hex)
                .filter(|r| !r.is_empty())
                .collect();
            if !routing_ids.is_empty()
                && let Ok(h_tag) = SingleLetterTag::from_char('h')
            {
                let hf = Filter::new()
                    .kind(Kind::Custom(KIND_MLS_GROUP_MESSAGE))
                    .custom_tags(h_tag, routing_ids)
                    .limit(300);
                marmot_h_filter = Some(hf.clone());
                let _ = tokio::time::timeout(Duration::from_secs(2), client.subscribe(hf)).await;
            }
        }
        // Scope NIP-28 relay subscriptions strictly to public channels explicitly joined by
        // this account — never ingest arbitrary global kind 40/42 relay traffic (Round-3 #2).
        let joined_nip28_ids: Vec<EventId> = self
            .store
            .list_conversations(account_id, true)
            .unwrap_or_default()
            .into_iter()
            .filter(|c| c.plane == "nostr" && c.kind == "channel")
            .filter_map(|c| EventId::from_hex(&c.external_id).ok())
            .take(64)
            .collect();
        let nip28_filter = if joined_nip28_ids.is_empty() {
            None
        } else {
            let f = Filter::new()
                .kinds([
                    Kind::ChannelMetadata,
                    Kind::ChannelMessage,
                    Kind::Reaction,
                    Kind::EventDeletion,
                ])
                .events(joined_nip28_ids.clone())
                .limit(150);
            let _ = tokio::time::timeout(Duration::from_secs(2), client.subscribe(f.clone())).await;
            Some(f)
        };

        // Publish NIP-17 DM relay list (`kind 10050`) + NIP-65 relay list (`kind 10002`)
        // asynchronously ONLY when endpoints changed since last publish so mobile
        // background/foreground resumes skip redundant Schnorr signs & relay TX frames.
        let relay_digest = format!(
            "{}|{}",
            endpoints.dm_relays.join(","),
            endpoints.relays.join(",")
        );
        let should_publish_relay_lists = self
            .published_relay_list_digest
            .lock()
            .map(|mut map| {
                if map.get(account_id).map(String::as_str) == Some(relay_digest.as_str()) {
                    false
                } else {
                    map.insert(account_id.to_owned(), relay_digest);
                    true
                }
            })
            .unwrap_or(true);
        if should_publish_relay_lists {
            let publish_client = client.clone();
            let publish_signer = signer.clone();
            let publish_dm_relays = endpoints.dm_relays.clone();
            let publish_relays = endpoints.relays.clone();
            tokio::spawn(async move {
                if !publish_dm_relays.is_empty() {
                    let mut tags = Vec::new();
                    for r in &publish_dm_relays {
                        if let Ok(t) = Tag::parse(["relay", r]) {
                            tags.push(t);
                        }
                    }
                    if !tags.is_empty()
                        && let Ok(ev) = publish_signer
                            .sign_builder(EventBuilder::new(Kind::InboxRelays, "").tags(tags))
                            .await
                    {
                        let _ = tokio::time::timeout(
                            Duration::from_secs(5),
                            publish_client.send_event(&ev),
                        )
                        .await;
                    }
                }
                if !publish_relays.is_empty() {
                    let mut r_tags = Vec::new();
                    for r in &publish_relays {
                        let u = r.trim();
                        if !u.is_empty()
                            && let Ok(t) = Tag::parse(["r", u])
                        {
                            r_tags.push(t);
                        }
                    }
                    if !r_tags.is_empty()
                        && let Ok(ev) = publish_signer
                            .sign_builder(EventBuilder::new(Kind::Custom(10002), "").tags(r_tags))
                            .await
                    {
                        let _ = tokio::time::timeout(
                            Duration::from_secs(5),
                            publish_client.send_event(&ev),
                        )
                        .await;
                    }
                }
            });
        }

        let engine_weak = Arc::downgrade(self);
        let aid = account_id.to_owned();
        let listener_signer = signer.clone();
        let resub_client = client.clone();
        let mut resub_filters = vec![giftwrap_filter.clone(), marmot_global_filter];
        if let Some(nf) = nip28_filter {
            resub_filters.push(nf);
        }
        if let Some(hf) = marmot_h_filter {
            resub_filters.push(hf);
        }
        let listener_task = tokio::spawn(async move {
            const MAX_SEEN_EVENT_IDS: usize = 8192;
            let mut seen_ids = std::collections::HashSet::with_capacity(256);
            let mut seen_order = std::collections::VecDeque::with_capacity(256);
            let mut auth_resub_attempts: u8 = 0;
            let mut last_auth_resub = Option::<std::time::Instant>::None;
            while let Some(notification) = notifications.next().await {
                let maybe_ev = match notification {
                    ClientNotification::Event { event, .. } => Some(*event),
                    ClientNotification::Message { message, .. } => match *message {
                        RelayMessage::Event { event, .. } => Some(event.into_owned()),
                        RelayMessage::Closed { ref message, .. }
                            if auth_resub_attempts < 3
                                && last_auth_resub
                                    .is_none_or(|t| t.elapsed() >= Duration::from_millis(500))
                                && message.to_ascii_lowercase().contains("auth-required") =>
                        {
                            // NIP-42 race: REQ arrived before AUTH completed; re-subscribe all planes after AUTH settles.
                            auth_resub_attempts = auth_resub_attempts.saturating_add(1);
                            last_auth_resub = Some(std::time::Instant::now());
                            let c = resub_client.clone();
                            let filters = resub_filters.clone();
                            tokio::spawn(async move {
                                tokio::time::sleep(Duration::from_millis(150)).await;
                                for f in filters {
                                    let _ = tokio::time::timeout(
                                        Duration::from_secs(2),
                                        c.subscribe(f),
                                    )
                                    .await;
                                }
                            });
                            None
                        }
                        _ => None,
                    },
                    _ => None,
                };
                if let Some(event) = maybe_ev {
                    if !seen_ids.insert(event.id) {
                        continue;
                    }
                    seen_order.push_back(event.id);
                    if seen_order.len() > MAX_SEEN_EVENT_IDS
                        && let Some(evicted) = seen_order.pop_front()
                    {
                        seen_ids.remove(&evicted);
                    }
                    let Some(engine) = engine_weak.upgrade() else {
                        break;
                    };
                    let _ = engine
                        .handle_inbound_nostr_event(&aid, &listener_signer, event)
                        .await;
                }
            }
        });

        let sweep_weak = Arc::downgrade(self);
        let sweep_aid = account_id.to_owned();
        let sweeper_task = tokio::spawn(async move {
            // Adaptive battery-friendly sweeper (#56): sleeps 60 s when no expiring rows exist,
            // or wakes right around the earliest pending expiry (clamped to [2 s, 60 s]).
            loop {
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
                let sleep_ms: u64 = match engine.store.next_expiry_ms(&sweep_aid) {
                    Some(next_ms) => {
                        let now = crate::store::now_ms() as i64;
                        let delta = next_ms.saturating_sub(now).max(2_000) as u64;
                        delta.clamp(2_000, 60_000)
                    }
                    None => 60_000,
                };
                drop(engine);
                tokio::time::sleep(Duration::from_millis(sleep_ms)).await;
            }
        });

        let mut map = self.nostr_runtimes.write().await;
        if self.store.is_account_locked(account_id) {
            listener_task.abort();
            sweeper_task.abort();
            client.disconnect().await;
            return Err(EngineError::AccountLocked);
        }
        if let Some(existing) = map.get(account_id) {
            let ret = (existing.client.clone(), existing.signer.clone());
            drop(map);
            listener_task.abort();
            sweeper_task.abort();
            client.disconnect().await;
            return Ok(ret);
        }
        map.insert(
            account_id.to_owned(),
            ActiveNostrRuntime {
                client: client.clone(),
                signer: signer.clone(),
                listener_task,
                sweeper_task,
            },
        );
        Ok((client, signer))
    }

    pub(crate) async fn handle_inbound_nostr_event(
        self: &Arc<Self>,
        account_id: &str,
        signer: &crate::nostr_ext::AccountNostrSigner,
        event: Event,
    ) -> Result<(), EngineError> {
        if self.store.is_account_locked(account_id) {
            return Err(EngineError::AccountLocked);
        }
        if event.as_json().len() > crate::session::MAX_EVENT_BYTES {
            return Err(EngineError::PayloadTooLarge);
        }
        event.verify().map_err(|_| EngineError::CryptoFailure)?;
        let acct = self.store.get_account(account_id)?;
        let my_pubkey_hex = acct
            .nostr_public_key
            .clone()
            .ok_or(EngineError::InvalidRequest)?;

        if event.kind == Kind::GiftWrap {
            let (sender_pk, mut rumor) = signer.unwrap_nip59_gift(&event).await?;
            let sender_hex = sender_pk.to_hex();
            if self.store.is_peer_blocked(account_id, "nostr", &sender_hex) {
                return Ok(());
            }
            let rumor_id = rumor.id().to_hex();

            // Advance NIP-59 sync cursor with 30s write coalescing so burst syncs
            // don't execute redundant SQLite commits on every GiftWrap (#9, #56).
            self.record_giftwrap_sync_cursor(account_id, Timestamp::now().as_secs());

            // NIP-13 Proof-of-Work anti-spam check for unknown senders (#4).
            if sender_hex != my_pubkey_hex
                && let Ok(Some(raw_pow)) =
                    self.store.get_setting(account_id, "privacy.nip13_min_pow")
                && let Ok(min_pow) = raw_pow.trim().parse::<u8>()
                && min_pow > 0
            {
                let clamped_pow = min_pow.min(28);
                let is_known_trusted = self
                    .store
                    .list_peers(account_id, Some("nostr"))
                    .unwrap_or_default()
                    .iter()
                    .any(|p| {
                        p.external_id.eq_ignore_ascii_case(&sender_hex)
                            && matches!(p.trust.as_str(), "verified" | "pinned")
                    });
                if !is_known_trusted {
                    let wrap_pow = crate::nostr_ext::nip13_leading_zero_bits(&event.id.to_hex());
                    let rumor_pow = crate::nostr_ext::nip13_leading_zero_bits(&rumor_id);
                    if wrap_pow.max(rumor_pow) < clamped_pow {
                        return Ok(());
                    }
                }
            }

            // Continuous self-addressed NIP-17 multi-device encrypted sync (#9).
            if sender_hex == my_pubkey_hex
                && rumor.kind == Kind::PrivateDirectMessage
                && let Some(sync_json) = rumor.content.trim().strip_prefix("__relaychat_sync_v1__:")
            {
                self.apply_inbound_self_sync(
                    account_id,
                    acct.session_generation,
                    sync_json,
                    rumor.created_at.as_secs(),
                );
                return Ok(());
            }

            // OpenMLS stale-epoch auto-Welcome resync request (#9).
            if sender_hex != my_pubkey_hex
                && rumor.kind == Kind::PrivateDirectMessage
                && let Some(resync_json) = rumor
                    .content
                    .trim()
                    .strip_prefix("__relaychat_mls_resync_v1__:")
            {
                let now_s = Timestamp::now().as_secs();
                // Ignore stale replayed resync requests (>5 min old) so NIP-59 48h overlap never churns epochs.
                if now_s.saturating_sub(rumor.created_at.as_secs()) <= 300 {
                    self.handle_inbound_mls_resync_request(
                        account_id,
                        &my_pubkey_hex,
                        &sender_hex,
                        resync_json,
                    )
                    .await;
                }
                return Ok(());
            }

            // Marmot OpenMLS Welcome (`kind 444`): prevent zero-click forced group joins
            // from unverified strangers by requiring self, an accepted/verified contact,
            // or explicit `privacy.dm_policy == "everyone"` (Round-3 #2).
            if rumor.kind == Kind::Custom(KIND_MLS_WELCOME_RUMOR) {
                let dm_policy = self
                    .store
                    .get_setting(account_id, "privacy.dm_policy")
                    .ok()
                    .flatten()
                    .unwrap_or_else(|| "requests".to_owned());
                let sender_allowed = sender_hex == my_pubkey_hex
                    || dm_policy == "everyone"
                    || self
                        .store
                        .is_peer_accepted_contact(account_id, "nostr", &sender_hex);
                if !sender_allowed {
                    self.events.emit(
                        account_id,
                        acct.session_generation,
                        "permissionRequired",
                        json!({"sender": &sender_hex, "reason": "mls_welcome_unverified_sender"}),
                    );
                    return Ok(());
                }
                let env: MarmotWelcomeEnvelope = serde_json::from_str(&rumor.content)
                    .map_err(|_| EngineError::InvalidRequest)?;
                let conv = self.mls.join_from_welcome_verified(
                    &self.store,
                    account_id,
                    &my_pubkey_hex,
                    &env,
                    Some(&sender_hex),
                )?;
                self.events.emit(
                    account_id,
                    acct.session_generation,
                    "timelineChanged",
                    json!({"conversation_id": conv.conversation_id, "reason": "marmot_welcome"}),
                );
                let routing_id = conv.external_id.clone();
                if let Some(client) = {
                    let map = self.nostr_runtimes.read().await;
                    map.get(account_id).map(|rt| rt.client.clone())
                } && let Ok(h_tag) = SingleLetterTag::from_char('h')
                {
                    let _ = client
                        .subscribe(
                            Filter::new()
                                .kind(Kind::Custom(KIND_MLS_GROUP_MESSAGE))
                                .custom_tag(h_tag, routing_id.clone())
                                .limit(200),
                        )
                        .await;
                }
                let buffered: Vec<Event> = {
                    let mut map = self
                        .pending_marmot_frames
                        .lock()
                        .map_err(|_| EngineError::SessionClosed)?;
                    map.remove(&(account_id.to_owned(), routing_id.clone()))
                        .map(|mut q| {
                            let mut v: Vec<Event> = q.drain(..).collect();
                            // Replay buffered frames oldest-first (causal epoch order); tie-break by lowest event_id.
                            v.sort_by(|a, b| {
                                a.created_at
                                    .as_secs()
                                    .cmp(&b.created_at.as_secs())
                                    .then_with(|| a.id.to_hex().cmp(&b.id.to_hex()))
                            });
                            v
                        })
                        .unwrap_or_default()
                };
                for buffered_ev in buffered {
                    let _ = self
                        .process_verified_marmot_frame(
                            account_id,
                            &acct,
                            &my_pubkey_hex,
                            &routing_id,
                            &buffered_ev,
                        )
                        .await;
                }
                return Ok(());
            }

            // Private NIP-17 reaction (`kind 7` inside NIP-59 GiftWrap)
            if rumor.kind == Kind::Reaction {
                let raw_emoji = rumor.content.trim();
                let emoji = if raw_emoji == "+" { "👍" } else { raw_emoji };
                if !emoji.is_empty()
                    && emoji.chars().count() <= 16
                    && emoji.len() <= 64
                    && !emoji.chars().any(char::is_control)
                    && let Some(target_ev) = find_tag_val(&rumor.tags, "e")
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
                        emoji,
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
                // Enforce `privacy.dm_policy == "contacts_only"` directly in the Rust engine (Round-3 #2).
                if sender_hex != my_pubkey_hex {
                    let dm_policy = self
                        .store
                        .get_setting(account_id, "privacy.dm_policy")
                        .ok()
                        .flatten()
                        .unwrap_or_else(|| "requests".to_owned());
                    if dm_policy == "contacts_only"
                        && !self
                            .store
                            .is_peer_accepted_contact(account_id, "nostr", &sender_hex)
                    {
                        return Ok(());
                    }
                }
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
                    let raw_kind =
                        find_tag_val(&rumor.tags, "receipt").unwrap_or_else(|| "read".into());
                    let r_kind = if raw_kind == "delivered" {
                        "delivered"
                    } else {
                        "read"
                    };
                    if sender_hex != my_pubkey_hex
                        && let Some(mid) = self.store.record_receipt(
                            account_id,
                            "nostr",
                            &receipt_target,
                            &sender_hex,
                            r_kind,
                            "nip59_seal",
                        )?
                    {
                        self.events.emit(
                            account_id,
                            acct.session_generation,
                            "operationChanged",
                            json!({"message_id": &mid, "state": r_kind}),
                        );
                        self.events.emit(
                            account_id,
                            acct.session_generation,
                            "deliveryUpdated",
                            json!({"message_id": &mid, "peer": &sender_hex, "state": r_kind}),
                        );
                        if let Ok(updated) = self.store.get_message(account_id, &mid) {
                            self.events.emit(
                                account_id,
                                acct.session_generation,
                                "timelineChanged",
                                json!({"conversation_id": updated.conversation_id, "message": updated}),
                            );
                        }
                    }
                    return Ok(());
                }
                if let Some(edit_target) = find_tag_val(&rumor.tags, "edit") {
                    if rumor.content.len() > ONLINE_MAX_TEXT_BYTES {
                        return Ok(());
                    }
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
                if expires_at_ms.is_some_and(|exp| exp <= now_ms()) {
                    return Ok(());
                }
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

                if let Some(sig) = try_parse_call_signal(&rumor.content) {
                    self.process_inbound_call_signal(
                        account_id,
                        acct.session_generation,
                        &conv.conversation_id,
                        &sender_hex,
                        &sig,
                    )
                    .await;
                    return Ok(());
                }

                if rumor.content.len() > ONLINE_MAX_TEXT_BYTES {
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
            let Some(raw_routing) = find_tag_val(&event.tags, "h") else {
                return Ok(());
            };
            let routing_id = raw_routing.trim().to_ascii_lowercase();
            if routing_id.len() < 32 || routing_id.len() > 64 || hex::decode(&routing_id).is_err() {
                return Ok(());
            }
            if self
                .store
                .lookup_mls_group_by_routing(account_id, &routing_id)?
                .is_none()
            {
                let min_ts = Timestamp::now().as_secs().saturating_sub(300);
                let max_ts = Timestamp::now().as_secs().saturating_add(600);
                let ev_ts = event.created_at.as_secs();
                if ev_ts >= min_ts
                    && ev_ts <= max_ts
                    && event.content.len() <= 524_288
                    && let Ok(mut pending) = self.pending_marmot_frames.lock()
                {
                    let key = (account_id.to_owned(), routing_id);
                    if pending.len() >= 64
                        && !pending.contains_key(&key)
                        && let Some(oldest_key) = pending.keys().next().cloned()
                    {
                        pending.remove(&oldest_key);
                    }
                    let q = pending.entry(key).or_default();
                    if q.len() >= 32 {
                        q.pop_front();
                    }
                    q.push_back(event);
                }
                return Ok(());
            }
            self.process_verified_marmot_frame(
                account_id,
                &acct,
                &my_pubkey_hex,
                &routing_id,
                &event,
            )
            .await?;
            return Ok(());
        }

        let max_public_ts = Timestamp::now().as_secs().saturating_add(600);
        if matches!(
            event.kind,
            Kind::ChannelCreation
                | Kind::ChannelMetadata
                | Kind::ChannelMessage
                | Kind::Reaction
                | Kind::EventDeletion
        ) && event.created_at.as_secs() > max_public_ts
        {
            return Ok(());
        }

        // NIP-28 Public Channel creation (`kind 40`): only ingest channels authored by self
        // or already explicitly joined by this account (never pollute main Inbox, Round-3 #2).
        if event.kind == Kind::ChannelCreation {
            let creator_hex = event.pubkey.to_hex();
            if self
                .store
                .is_peer_blocked(account_id, "nostr", &creator_hex)
            {
                return Ok(());
            }
            let chan_id = event.id.to_hex();
            let already_joined = self
                .store
                .list_conversations(account_id, true)?
                .iter()
                .any(|c| c.plane == "nostr" && c.external_id == chan_id);
            if Some(creator_hex.as_str()) != acct.nostr_public_key.as_deref() && !already_joined {
                return Ok(());
            }
            let title = serde_json::from_str::<Value>(&event.content)
                .ok()
                .and_then(|v| {
                    v["name"].as_str().map(|s| {
                        s.trim()
                            .chars()
                            .filter(|c| !c.is_control())
                            .take(128)
                            .collect::<String>()
                    })
                })
                .filter(|s| !s.is_empty())
                .unwrap_or_else(|| format!("#channel-{}", &chan_id[..8]));
            let conv = self.store.upsert_conversation(
                account_id, "nostr", &chan_id, "public", "channel", "public", &title,
            )?;
            let _ =
                self.store
                    .put_setting(account_id, &format!("chan_owner:{chan_id}"), &creator_hex);
            let _ = self.store.put_setting(
                account_id,
                &format!("chan_meta_ts:{chan_id}"),
                &event.created_at.as_secs().to_string(),
            );
            self.events.emit(
                account_id,
                acct.session_generation,
                "timelineChanged",
                json!({"conversation_id": conv.conversation_id, "reason": "nip28_channel_created"}),
            );
            return Ok(());
        }

        // NIP-28 Public Channel metadata (`kind 41`)
        if event.kind == Kind::ChannelMetadata {
            let sender_hex = event.pubkey.to_hex();
            if self.store.is_peer_blocked(account_id, "nostr", &sender_hex) {
                return Ok(());
            }
            let (Some(channel_root), _) = extract_nip28_root_and_reply(&event.tags) else {
                return Ok(());
            };
            let owner_key = format!("chan_owner:{channel_root}");
            let Ok(Some(known_owner)) = self.store.get_setting(account_id, &owner_key) else {
                return Ok(());
            };
            if known_owner.is_empty() || known_owner != sender_hex {
                return Ok(());
            }
            let meta_ts_key = format!("chan_meta_ts:{channel_root}");
            let ev_secs = event.created_at.as_secs();
            if let Ok(Some(prev_ts_str)) = self.store.get_setting(account_id, &meta_ts_key)
                && let Ok(prev_ts) = prev_ts_str.parse::<u64>()
                && ev_secs < prev_ts
            {
                return Ok(());
            }
            if let Ok(meta) = serde_json::from_str::<Value>(&event.content)
                && let Some(name) = meta.get("name").and_then(|v| v.as_str())
                && let Some(conv) = self.store.update_conversation_title(
                    account_id,
                    "nostr",
                    &channel_root,
                    name,
                )?
            {
                let _ = self
                    .store
                    .put_setting(account_id, &meta_ts_key, &ev_secs.to_string());
                self.events.emit(
                    account_id,
                    acct.session_generation,
                    "timelineChanged",
                    json!({
                        "conversation_id": conv.conversation_id,
                        "reason": "nip28_channel_metadata_updated",
                        "title": conv.title,
                    }),
                );
            }
            return Ok(());
        }

        // NIP-25 Public Reaction (`kind 7`) on NIP-28 channel messages
        if event.kind == Kind::Reaction {
            let sender_hex = event.pubkey.to_hex();
            if self.store.is_peer_blocked(account_id, "nostr", &sender_hex) {
                return Ok(());
            }
            let target_ev = event
                .tags
                .iter()
                .rev()
                .find_map(|t| {
                    let s = t.as_slice();
                    if s.len() >= 2 && s[0] == "e" && s.get(3).map(String::as_str) != Some("root") {
                        Some(s[1].clone())
                    } else {
                        None
                    }
                })
                .or_else(|| find_tag_val(&event.tags, "e"));
            if let Some(target) = target_ev {
                let raw_emoji = event.content.trim();
                let emoji = if raw_emoji.is_empty() || raw_emoji == "+" {
                    "👍"
                } else {
                    raw_emoji
                };
                if emoji.chars().count() > 16
                    || emoji.len() > 64
                    || emoji.chars().any(char::is_control)
                {
                    return Ok(());
                }
                if let Some(updated) = self.store.apply_reaction_by_event_id(
                    account_id,
                    "nostr",
                    &target,
                    &sender_hex,
                    emoji,
                )? {
                    self.events.emit(
                        account_id,
                        acct.session_generation,
                        "timelineChanged",
                        json!({"conversation_id": updated.conversation_id, "message": updated}),
                    );
                }
            }
            return Ok(());
        }

        // NIP-09 Public Event Deletion (`kind 5`) on NIP-28 channel messages
        if event.kind == Kind::EventDeletion {
            let sender_hex = event.pubkey.to_hex();
            if self.store.is_peer_blocked(account_id, "nostr", &sender_hex) {
                return Ok(());
            }
            let mut processed = 0usize;
            for t in event.tags.iter() {
                if processed >= 32 {
                    break;
                }
                let s = t.as_slice();
                if s.len() >= 2 && s[0] == "e" && EventId::from_hex(s[1].trim()).is_ok() {
                    processed += 1;
                    if let Ok(Some(redacted)) = self.store.redact_message_by_event_id(
                        account_id,
                        "nostr",
                        s[1].trim(),
                        &sender_hex,
                    ) {
                        self.events.emit(
                            account_id,
                            acct.session_generation,
                            "timelineChanged",
                            json!({"conversation_id": redacted.conversation_id, "message": redacted}),
                        );
                    }
                }
            }
            return Ok(());
        }

        // NIP-28 Public Channel message (`kind 42`)
        if event.kind == Kind::ChannelMessage {
            if event.content.len() > ONLINE_MAX_TEXT_BYTES {
                return Ok(());
            }
            let (Some(channel_root), reply_to) = extract_nip28_root_and_reply(&event.tags) else {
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
            // Ignore messages for NIP-28 public channels not explicitly joined by the user (Round-3 #2).
            let Some(conv) = existing else {
                return Ok(());
            };
            let client_id = find_tag_val(&event.tags, "client-id");
            let expires_at_ms = find_tag_val(&event.tags, "expiration")
                .and_then(|s| s.parse::<u64>().ok())
                .map(|secs| secs.saturating_mul(1000));
            if expires_at_ms.is_some_and(|exp| exp <= now_ms()) {
                return Ok(());
            }
            let maybe_att = parse_attachment_descriptor_from_tags(&event.content, &event.tags);
            let (mkind, body_text) = match &maybe_att {
                Some(desc) => (
                    message_kind_for_mime(&desc.mime_type),
                    desc.file_name.clone(),
                ),
                None => ("text", event.content.clone()),
            };
            let msg = self.store.insert_or_get_message(
                account_id,
                "nostr",
                &conv.conversation_id,
                Some(&event.id.to_hex()),
                client_id.as_deref(),
                &sender_hex,
                mkind,
                Some(&MessageBodyEnvelope {
                    text: body_text,
                    reply_to: reply_to.clone(),
                    reactions: Default::default(),
                    edited: false,
                }),
                "available",
                reply_to.as_deref(),
                event.created_at.as_secs().saturating_mul(1000),
                expires_at_ms,
                if Some(sender_hex.as_str()) == acct.nostr_public_key.as_deref() {
                    "accepted"
                } else {
                    "delivered"
                },
            )?;
            let msg = if let Some(ref desc) = maybe_att {
                if msg.attachments.is_empty() {
                    let _ = self.store.insert_attachment(
                        account_id,
                        &msg.message_id,
                        desc,
                        None,
                        "pending",
                    );
                    self.store
                        .get_message(account_id, &msg.message_id)
                        .unwrap_or(msg)
                } else {
                    msg
                }
            } else {
                msg
            };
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
                let _ = self.store.mark_peer_accepted_if_untrusted(
                    account_id,
                    "nostr",
                    &peer_pk,
                    None,
                    Some(title),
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
                let channel_id = if let Some(raw_existing) = invitees_or_peer
                    .first()
                    .map(|s| s.trim())
                    .filter(|s| !s.is_empty())
                {
                    EventId::from_hex(raw_existing)
                        .map_err(|_| EngineError::InvalidRequest)?
                        .to_hex()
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
                        let cid_hex = ev_id.to_hex();
                        let _ = self.store.put_setting(
                            account_id,
                            &format!("chan_owner:{cid_hex}"),
                            &keys.public_key().to_hex(),
                        );
                        cid_hex
                    } else {
                        hex::encode(crate::crypto::random_bytes::<32>())
                    }
                };
                let conv = self.store.upsert_conversation(
                    account_id,
                    "nostr",
                    &channel_id,
                    "public",
                    "channel",
                    "public",
                    title,
                )?;
                // Subscribe active Nostr runtime to this explicitly joined/created NIP-28 channel (Round-3 #2).
                if let Ok(chan_ev_id) = EventId::from_hex(&channel_id) {
                    let endpoints = self.store.get_endpoints(account_id)?;
                    if !endpoints.relays.is_empty()
                        && let Ok((client, _)) =
                            self.ensure_nostr_connected(account_id, &endpoints).await
                    {
                        let _ = tokio::time::timeout(
                            Duration::from_secs(2),
                            client.subscribe(
                                Filter::new()
                                    .kind(Kind::ChannelCreation)
                                    .id(chan_ev_id)
                                    .limit(1),
                            ),
                        )
                        .await;
                        let _ = tokio::time::timeout(
                            Duration::from_secs(2),
                            client.subscribe(
                                Filter::new()
                                    .kinds([
                                        Kind::ChannelMetadata,
                                        Kind::ChannelMessage,
                                        Kind::Reaction,
                                        Kind::EventDeletion,
                                    ])
                                    .event(chan_ev_id)
                                    .limit(150),
                            ),
                        )
                        .await;
                    }
                }
                Ok(conv)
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
                    if let Ok(h_tag) = SingleLetterTag::from_char('h') {
                        let _ = client
                            .subscribe(
                                Filter::new()
                                    .kind(Kind::Custom(KIND_MLS_GROUP_MESSAGE))
                                    .custom_tag(h_tag, conv.external_id.clone())
                                    .limit(200),
                            )
                            .await;
                    }
                    if let Some(commit) = commit_b64 {
                        let _ =
                            publish_marmot_group_frame(&client, &conv.external_id, commit).await;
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
                                let peer_dm = self
                                    .discover_recipient_dm_relays(
                                        account_id, &client, pk, &endpoints,
                                    )
                                    .await;
                                if let Ok(wrap) = keys.wrap_nip59_gift(pk, rumor).await {
                                    let _ =
                                        send_event_to_relays_or_all(&client, &peer_dm, &wrap).await;
                                }
                            }
                        }
                    }
                }
                Ok(conv)
            }
            ("relaymesh", "noise", "direct") => {
                let raw_target = invitees_or_peer
                    .first()
                    .ok_or(EngineError::InvalidRecipient)?;
                let target_fp = normalize_relaymesh_target_fp(&self.store, account_id, raw_target)?;
                let _ = self.store.mark_peer_accepted_if_untrusted(
                    account_id,
                    "relaymesh",
                    &target_fp,
                    Some(&target_fp),
                    Some(title),
                )?;
                self.store.upsert_conversation(
                    account_id,
                    "relaymesh",
                    &target_fp,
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
            ("bitchat", "bitchat" | "noise", "direct") => {
                let target_fp = invitees_or_peer
                    .first()
                    .ok_or(EngineError::InvalidRecipient)?;
                self.store.upsert_conversation(
                    account_id, "bitchat", target_fp, "bitchat", "direct", "private", title,
                )
            }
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
        let peer_hex = peer_pk.to_hex();
        let endpoints = self.store.get_endpoints(account_id)?;
        let (client, _) = self.ensure_nostr_connected(account_id, &endpoints).await?;
        let events = client
            .fetch_events(
                Filter::new()
                    .author(peer_pk)
                    .kind(Kind::Custom(KIND_MLS_KEYPACKAGE))
                    .limit(16),
            )
            .timeout(Duration::from_secs(4))
            .await
            .map_err(|_| EngineError::RelayRejected)?;
        let max_ts = Timestamp::now().as_secs().saturating_add(600);
        let mut valid: Vec<Event> = events
            .into_iter()
            .filter(|e| {
                e.pubkey == peer_pk
                    && e.created_at.as_secs() <= max_ts
                    && e.verify().is_ok()
                    && MarmotEngine::validate_peer_key_package_b64(&e.content, Some(&peer_hex))
                        .is_ok()
            })
            .collect();
        valid.sort_by_key(|e| e.created_at);
        valid
            .pop()
            .map(|e| e.content)
            .ok_or(EngineError::InvalidRecipient)
    }

    async fn process_verified_marmot_frame(
        self: &Arc<Self>,
        account_id: &str,
        acct: &AccountView,
        my_pubkey_hex: &str,
        routing_id: &str,
        event: &Event,
    ) -> Result<(), EngineError> {
        match self.mls.process_incoming_group_frame(
            &self.store,
            account_id,
            my_pubkey_hex,
            routing_id,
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
                    || self
                        .store
                        .is_peer_blocked(account_id, "nostr", &sender_nostr_pubkey)
                {
                    return Ok(());
                }
                if payload.kind == "reaction"
                    && let Some(ref target) = payload.target_id
                {
                    let raw_emoji = payload.text.trim();
                    let emoji = if raw_emoji == "+" { "👍" } else { raw_emoji };
                    if !emoji.is_empty()
                        && emoji.chars().count() <= 16
                        && emoji.len() <= 64
                        && !emoji.chars().any(char::is_control)
                        && let Ok(Some(updated)) = self.store.apply_reaction(
                            account_id,
                            &conversation_id,
                            target,
                            &sender_nostr_pubkey,
                            emoji,
                        )
                    {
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
                    if payload.text.len() > ONLINE_MAX_TEXT_BYTES {
                        return Ok(());
                    }
                    if let Ok(updated) = self.store.edit_message(
                        account_id,
                        &conversation_id,
                        target,
                        &sender_nostr_pubkey,
                        &payload.text,
                    ) {
                        self.events.emit(
                            account_id,
                            acct.session_generation,
                            "timelineChanged",
                            json!({"conversation_id": conversation_id, "message": updated}),
                        );
                    }
                    return Ok(());
                }
                if payload.kind == "redact"
                    && let Some(ref target) = payload.target_id
                {
                    if let Ok(redacted) = self.store.redact_message(
                        account_id,
                        &conversation_id,
                        target,
                        &sender_nostr_pubkey,
                    ) {
                        self.events.emit(
                            account_id,
                            acct.session_generation,
                            "timelineChanged",
                            json!({"conversation_id": conversation_id, "message": redacted}),
                        );
                    }
                    return Ok(());
                }
                if payload.kind == "receipt"
                    && let Some(ref target) = payload.target_id
                {
                    let r_kind = if payload.text == "delivered" {
                        "delivered"
                    } else {
                        "read"
                    };
                    if sender_nostr_pubkey != my_pubkey_hex
                        && let Some(mid) = self.store.record_receipt(
                            account_id,
                            "marmot",
                            target,
                            &sender_nostr_pubkey,
                            r_kind,
                            "mls",
                        )?
                    {
                        self.events.emit(
                            account_id,
                            acct.session_generation,
                            "operationChanged",
                            json!({"message_id": &mid, "state": r_kind}),
                        );
                        self.events.emit(
                            account_id,
                            acct.session_generation,
                            "deliveryUpdated",
                            json!({"message_id": &mid, "peer": &sender_nostr_pubkey, "state": r_kind}),
                        );
                        if let Ok(updated) = self.store.get_message(account_id, &mid) {
                            self.events.emit(
                                account_id,
                                acct.session_generation,
                                "timelineChanged",
                                json!({"conversation_id": updated.conversation_id, "message": updated}),
                            );
                        }
                    }
                    return Ok(());
                }
                if payload.kind == "call_signal"
                    && let Some(sig) = try_parse_call_signal(&payload.text)
                {
                    self.process_inbound_call_signal(
                        account_id,
                        acct.session_generation,
                        &conversation_id,
                        &sender_nostr_pubkey,
                        &sig,
                    )
                    .await;
                    return Ok(());
                }
                if !matches!(
                    payload.kind.as_str(),
                    "text" | "image" | "file" | "audio" | "video" | "notice" | "unknown"
                ) {
                    return Ok(());
                }
                if payload.expires_at_ms.is_some_and(|exp| exp <= now_ms()) {
                    return Ok(());
                }
                if payload.text.len() > ONLINE_MAX_TEXT_BYTES {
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
                    if sender_nostr_pubkey == my_pubkey_hex {
                        "accepted"
                    } else {
                        "delivered"
                    },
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
                self_evicted,
            }) => {
                if self_evicted {
                    for cid in self
                        .calls
                        .active_call_ids_for_conversation(&conversation_id)
                        .into_iter()
                        .filter(|cid| self.calls.call_belongs_to_account(cid, account_id))
                    {
                        if let Ok(ended) = self
                            .calls
                            .end_or_leave_call(&self.store, account_id, &cid, false)
                            .await
                        {
                            self.events.emit(
                                account_id,
                                acct.session_generation,
                                "callState",
                                json!({"call": &ended, "reason": "marmot_self_removed"}),
                            );
                            self.events.emit(
                                account_id,
                                acct.session_generation,
                                "callStateChanged",
                                json!({"call": &ended, "reason": "marmot_self_removed"}),
                            );
                        }
                    }
                }
                self.events.emit(
                    account_id,
                    acct.session_generation,
                    "timelineChanged",
                    json!({
                        "conversation_id": conversation_id,
                        "reason": if !self_evicted { "marmot_epoch_advanced" } else { "marmot_removed_from_group" },
                        "epoch": new_epoch,
                        "members": members,
                    }),
                );
            }
            Ok(ProcessedMarmotOutcome::ProposalAutoCommitted {
                conversation_id,
                new_epoch,
                commit_b64,
                members,
            }) => {
                if let Some(client) = {
                    let map = self.nostr_runtimes.read().await;
                    map.get(account_id).map(|rt| rt.client.clone())
                } {
                    let _ = publish_marmot_group_frame(&client, routing_id, commit_b64).await;
                }
                self.events.emit(
                    account_id,
                    acct.session_generation,
                    "timelineChanged",
                    json!({
                        "conversation_id": conversation_id,
                        "reason": "marmot_proposal_committed",
                        "epoch": new_epoch,
                        "members": members,
                    }),
                );
            }
            Ok(ProcessedMarmotOutcome::IgnoredOwnMessage) => {}
            Err(_) => {
                // Stale/diverged OpenMLS epoch: emit a rate-limited resync request to group owner (#9).
                self.maybe_request_mls_epoch_resync(account_id, my_pubkey_hex, routing_id)
                    .await;
            }
        }
        Ok(())
    }

    pub fn encode_lora_frame_for_account(
        &self,
        account_id: &str,
        text: &str,
        hop_ttl: u8,
    ) -> Result<Vec<u8>, EngineError> {
        let secrets = self.store.load_account_secrets(account_id)?;
        let sign_sk = secrets.mesh_sign_secret()?;
        crate::mesh::encode_lora_frame_signed(&sign_sk, text, hop_ttl)
    }

    pub fn ingest_lora_frame_for_account(
        &self,
        account_id: &str,
        raw: &[u8],
    ) -> Result<Option<crate::store::MessageViewDto>, EngineError> {
        let acct = self.store.get_account(account_id)?;
        let decoded = crate::mesh::decode_lora_frame(raw)?;
        let sender_fp = decoded.sender_fingerprint_hex;
        // Enforce peer blocklist against verified Ed25519 sender fingerprint (Alert #13).
        if self
            .store
            .is_peer_blocked(account_id, "relaymesh", &sender_fp)
        {
            return Ok(None);
        }
        if !self.store.mark_mesh_seen(
            account_id,
            "relaymesh",
            &sender_fp,
            &decoded.packet_id_hex,
            600_000,
        )? {
            return Ok(None);
        }
        // Never auto-pin unknown LoRa broadcasters; record as `unknown` until verified (Alert #13).
        let _ = self.store.upsert_peer(
            account_id,
            "relaymesh",
            &sender_fp,
            Some(&sender_fp),
            Some(&format!("LoRa-{}", &decoded.sender_short_hex[..6])),
            Some("unknown"),
        )?;
        let conv = self.store.upsert_conversation(
            account_id,
            "relaymesh",
            "relaymesh:broadcast",
            "public",
            "channel",
            "public",
            "附近大家聊",
        )?;
        let msg = self.store.insert_or_get_message(
            account_id,
            "relaymesh",
            &conv.conversation_id,
            Some(&decoded.packet_id_hex),
            Some(&decoded.packet_id_hex),
            &sender_fp,
            "text",
            Some(&MessageBodyEnvelope {
                text: decoded.text,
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
        self.events.emit(
            account_id,
            acct.session_generation,
            "timelineChanged",
            json!({"conversation_id": conv.conversation_id, "message": msg}),
        );
        Ok(Some(msg))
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
        let require_admin = || -> Result<(), EngineError> {
            let participants = self.store.list_participants(account_id, conversation_id)?;
            let is_privileged = |role: &str| matches!(role, "owner" | "moderator" | "admin");
            let my_is_admin = participants.iter().any(|p| {
                p.membership == "join"
                    && p.external_id.eq_ignore_ascii_case(my_pk)
                    && is_privileged(&p.role)
            });
            if my_is_admin {
                Ok(())
            } else {
                Err(EngineError::PermissionRequired)
            }
        };
        match action {
            "promote" | "demote" => {
                require_admin()?;
                let target_pk = parse_peer(peer_or_keypackage)?.to_hex();
                let participants = self.store.list_participants(account_id, conversation_id)?;
                let target = participants
                    .iter()
                    .find(|p| p.external_id.eq_ignore_ascii_case(&target_pk))
                    .ok_or(EngineError::InvalidRecipient)?;
                if target.role == "owner" || target.membership != "join" {
                    return Err(EngineError::PermissionRequired);
                }
                let next_role = if action == "promote" {
                    "moderator"
                } else {
                    "member"
                };
                self.store.upsert_participant(
                    account_id,
                    "marmot",
                    conversation_id,
                    &target_pk,
                    "join",
                    next_role,
                )?;
                let updated_members = self.store.list_participants(account_id, conversation_id)?;
                self.events.emit(
                    account_id,
                    acct.session_generation,
                    "timelineChanged",
                    json!({
                        "conversation_id": conversation_id,
                        "reason": format!("marmot_role_{action}"),
                        "members": updated_members,
                    }),
                );
            }
            "add" => {
                require_admin()?;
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
                    let _ =
                        publish_marmot_group_frame(&client, &conv.external_id, commit_b64).await;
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
                            let dm_relays = self
                                .discover_recipient_dm_relays(account_id, &client, pk, &endpoints)
                                .await;
                            if let Ok(wrap) = keys.wrap_nip59_gift(pk, rumor).await {
                                let _ =
                                    send_event_to_relays_or_all(&client, &dm_relays, &wrap).await;
                            }
                        }
                    }
                }
                for cid in self
                    .calls
                    .active_call_ids_for_conversation(conversation_id)
                    .into_iter()
                    .filter(|cid| self.calls.call_belongs_to_account(cid, account_id))
                {
                    let _ = self
                        .update_call_membership(account_id, &cid, &added_pks, &[])
                        .await;
                }
                self.events.emit(
                    account_id,
                    acct.session_generation,
                    "timelineChanged",
                    json!({"conversation_id": conversation_id, "epoch": new_epoch}),
                );
            }
            "remove" => {
                require_admin()?;
                let target_pk = parse_peer(peer_or_keypackage)?.to_hex();
                if self
                    .store
                    .list_participants(account_id, conversation_id)?
                    .iter()
                    .any(|p| p.external_id.eq_ignore_ascii_case(&target_pk) && p.role == "owner")
                {
                    return Err(EngineError::PermissionRequired);
                }
                let (new_epoch, commit_b64) = self.mls.remove_member_from_group(
                    &self.store,
                    account_id,
                    my_pk,
                    conversation_id,
                    &target_pk,
                )?;
                if !endpoints.relays.is_empty() {
                    let (client, _) = self.ensure_nostr_connected(account_id, &endpoints).await?;
                    let _ =
                        publish_marmot_group_frame(&client, &conv.external_id, commit_b64).await;
                }
                for cid in self
                    .calls
                    .active_call_ids_for_conversation(conversation_id)
                    .into_iter()
                    .filter(|cid| self.calls.call_belongs_to_account(cid, account_id))
                {
                    let _ = self
                        .update_call_membership(
                            account_id,
                            &cid,
                            &[],
                            std::slice::from_ref(&target_pk),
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
            "self_update" | "rotate_keys" => {
                let (new_epoch, commit_b64) =
                    self.mls
                        .self_update_group(&self.store, account_id, my_pk, conversation_id)?;
                if !endpoints.relays.is_empty() {
                    let (client, _) = self.ensure_nostr_connected(account_id, &endpoints).await?;
                    let _ =
                        publish_marmot_group_frame(&client, &conv.external_id, commit_b64).await;
                }
                self.events.emit(
                    account_id,
                    acct.session_generation,
                    "timelineChanged",
                    json!({"conversation_id": conversation_id, "epoch": new_epoch, "reason": "marmot_self_update"}),
                );
            }
            "leave" => {
                for cid in self
                    .calls
                    .active_call_ids_for_conversation(conversation_id)
                    .into_iter()
                    .filter(|cid| self.calls.call_belongs_to_account(cid, account_id))
                {
                    let _ = self.end_call(account_id, &cid, false).await;
                }
                let (routing_id, leave_b64) =
                    self.mls
                        .leave_group(&self.store, account_id, my_pk, conversation_id)?;
                if !endpoints.relays.is_empty() {
                    let (client, _) = self.ensure_nostr_connected(account_id, &endpoints).await?;
                    let _ = publish_marmot_group_frame(&client, &routing_id, leave_b64).await;
                }
                self.events.emit(
                    account_id,
                    acct.session_generation,
                    "timelineChanged",
                    json!({"conversation_id": conversation_id, "reason": "marmot_left"}),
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
        if conv.kind == "direct"
            && self
                .store
                .is_peer_blocked(account_id, &conv.plane, &conv.external_id)
        {
            return Err(EngineError::InvalidRecipient);
        }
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
                if outbox.state == "accepted" {
                    return Ok(OperationDto {
                        operation_id: outbox.operation_id,
                        client_id: client_id.to_owned(),
                        state: "accepted".into(),
                        message_id: Some(msg.message_id),
                        provider_event_id: outbox.provider_operation_id,
                    });
                }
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
                let peer_dm_relays = self
                    .discover_recipient_dm_relays(account_id, &client, peer_pk, &endpoints)
                    .await;
                let strict_dm_relays = self
                    .store
                    .get_setting(account_id, "require_recipient_dm_relays")
                    .ok()
                    .flatten()
                    .is_some_and(|v| v == "true");
                if strict_dm_relays && peer_dm_relays.is_empty() {
                    self.store.update_message_delivery(
                        account_id,
                        &msg.message_id,
                        "failed",
                        None,
                    )?;
                    self.store.record_outbox_attempt(
                        account_id,
                        &outbox.operation_id,
                        "failed",
                        "rejected",
                        None,
                        Some("recipient_not_ready"),
                    )?;
                    return Err(EngineError::RecipientNotReady);
                }

                let mut prev_json = serde_json::from_str::<Value>(&outbox.payload_json)
                    .unwrap_or_else(|_| {
                        json!({"text": trimmed, "reply_to": reply_to, "expires_at_ms": expires_at_ms})
                    });
                let (rumor_id, peer_wrap, self_wrap, mut peer_sent, mut self_sent) =
                    if let (Some(rid), Some(pw_json), Some(sw_json)) = (
                        prev_json
                            .get("rumor_id")
                            .and_then(|v| v.as_str())
                            .map(str::to_owned),
                        prev_json.get("peer_wrap_json").and_then(|v| v.as_str()),
                        prev_json.get("self_wrap_json").and_then(|v| v.as_str()),
                    ) && let (Ok(pw), Ok(sw)) =
                        (Event::from_json(pw_json), Event::from_json(sw_json))
                    {
                        let ps = prev_json
                            .get("peer_sent")
                            .and_then(|v| v.as_bool())
                            .unwrap_or(false);
                        let ss = prev_json
                            .get("self_sent")
                            .and_then(|v| v.as_bool())
                            .unwrap_or(false);
                        (rid, pw, sw, ps, ss)
                    } else {
                        let mut tags = vec![
                            Tag::public_key(peer_pk),
                            Tag::parse(["client-id", client_id])
                                .map_err(|_| EngineError::InvalidRequest)?,
                        ];
                        if let Some(r) = reply_to {
                            let wire_r = self.resolve_wire_target(account_id, r);
                            tags.push(
                                Tag::parse(["e", &wire_r])
                                    .map_err(|_| EngineError::InvalidRequest)?,
                            );
                        }
                        if let Some(exp_ms) = expires_at_ms {
                            let exp_secs = exp_ms
                                .div_ceil(1000)
                                .max(Timestamp::now().as_secs().saturating_add(1));
                            tags.push(
                                Tag::parse(["expiration", &exp_secs.to_string()])
                                    .map_err(|_| EngineError::InvalidRequest)?,
                            );
                        }
                        let mut rumor = EventBuilder::new(Kind::PrivateDirectMessage, trimmed)
                            .tags(tags)
                            .finalize_unsigned(my_pk);
                        let rid = rumor.id().to_hex();
                        let pw = keys.wrap_nip59_gift(peer_pk, rumor.clone()).await?;
                        let sw = keys.wrap_nip59_gift(my_pk, rumor).await?;
                        if let Some(obj) = prev_json.as_object_mut() {
                            obj.insert("prepared_kind".into(), json!("nip17_wraps"));
                            obj.insert("message_id".into(), json!(msg.message_id));
                            obj.insert("peer_pubkey".into(), json!(peer_pk.to_hex()));
                            obj.insert("rumor_id".into(), json!(rid));
                            obj.insert("peer_wrap_json".into(), json!(pw.as_json()));
                            obj.insert("self_wrap_json".into(), json!(sw.as_json()));
                            obj.insert("peer_sent".into(), json!(false));
                            obj.insert("self_sent".into(), json!(false));
                        }
                        self.store.update_outbox_payload_json(
                            account_id,
                            &outbox.operation_id,
                            &prev_json.to_string(),
                            Some(&rid),
                        )?;
                        (rid, pw, sw, false, false)
                    };

                if !peer_sent
                    && send_event_to_relays_or_all(&client, &peer_dm_relays, &peer_wrap)
                        .await
                        .is_ok()
                {
                    peer_sent = true;
                }
                if peer_sent
                    && !self_sent
                    && send_event_to_relays_or_all(&client, &endpoints.dm_relays, &self_wrap)
                        .await
                        .is_ok()
                {
                    self_sent = true;
                }
                if let Some(obj) = prev_json.as_object_mut() {
                    obj.insert("peer_sent".into(), json!(peer_sent));
                    obj.insert("self_sent".into(), json!(self_sent));
                }
                let _ = self.store.update_outbox_payload_json(
                    account_id,
                    &outbox.operation_id,
                    &prev_json.to_string(),
                    Some(&rumor_id),
                );
                if peer_sent {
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
                } else {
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
                        "uncertain",
                        Some(&rumor_id),
                        Some("relay_rejected"),
                    )?;
                    if let Ok(updated) = self.store.get_message(account_id, &msg.message_id) {
                        self.events.emit(
                            account_id,
                            acct.session_generation,
                            "timelineChanged",
                            json!({"conversation_id": conversation_id, "message": updated}),
                        );
                    }
                    Err(EngineError::RelayRejected)
                }
            }
            ("nostr", "public") => {
                if trimmed.len() > ONLINE_MAX_TEXT_BYTES {
                    return Err(EngineError::PayloadTooLarge);
                }
                let my_pk_hex = acct
                    .nostr_public_key
                    .as_deref()
                    .ok_or(EngineError::InvalidRequest)?;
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
                if outbox.state == "accepted" {
                    return Ok(OperationDto {
                        operation_id: outbox.operation_id,
                        client_id: client_id.to_owned(),
                        state: "accepted".into(),
                        message_id: Some(msg.message_id),
                        provider_event_id: outbox.provider_operation_id,
                    });
                }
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
                let send_res: Result<String, EngineError> = async {
                    let (client, keys) =
                        self.ensure_nostr_connected(account_id, &endpoints).await?;
                    let mut prev_json = serde_json::from_str::<Value>(&outbox.payload_json)
                        .unwrap_or_else(|_| {
                            json!({"text": trimmed, "reply_to": reply_to, "expires_at_ms": expires_at_ms})
                        });
                    let ev = if let Some(ev_json) =
                        prev_json.get("signed_event_json").and_then(|v| v.as_str())
                        && let Ok(parsed) = Event::from_json(ev_json)
                    {
                        parsed
                    } else {
                        let mut tags = vec![
                            Tag::parse(["e", &conv.external_id, "", "root"])
                                .map_err(|_| EngineError::InvalidRequest)?,
                            Tag::parse(["client-id", client_id])
                                .map_err(|_| EngineError::InvalidRequest)?,
                        ];
                        if let Some(r) = reply_to {
                            let wire_r = self.resolve_wire_target(account_id, r);
                            tags.push(
                                Tag::parse(["e", &wire_r, "", "reply"])
                                    .map_err(|_| EngineError::InvalidRequest)?,
                            );
                        }
                        if let Some(exp_ms) = expires_at_ms {
                            let exp_secs = exp_ms
                                .div_ceil(1000)
                                .max(Timestamp::now().as_secs().saturating_add(1));
                            tags.push(
                                Tag::parse(["expiration", &exp_secs.to_string()])
                                    .map_err(|_| EngineError::InvalidRequest)?,
                            );
                        }
                        let signed = keys
                            .sign_builder(EventBuilder::new(Kind::ChannelMessage, trimmed).tags(tags))
                            .await?;
                        let ev_hex = signed.id.to_hex();
                        if let Some(obj) = prev_json.as_object_mut() {
                            obj.insert("prepared_kind".into(), json!("signed_nostr"));
                            obj.insert("message_id".into(), json!(msg.message_id));
                            obj.insert("provider_event_id".into(), json!(ev_hex));
                            obj.insert("signed_event_json".into(), json!(signed.as_json()));
                        }
                        self.store.update_outbox_payload_json(
                            account_id,
                            &outbox.operation_id,
                            &prev_json.to_string(),
                            Some(&ev_hex),
                        )?;
                        signed
                    };
                    send_signed_event(&client, &ev).await?;
                    Ok(ev.id.to_hex())
                }
                .await;
                match send_res {
                    Ok(ev_hex) => {
                        self.store.update_message_delivery(
                            account_id,
                            &msg.message_id,
                            "accepted",
                            Some(&ev_hex),
                        )?;
                        self.store.record_outbox_attempt(
                            account_id,
                            &outbox.operation_id,
                            "accepted",
                            "accepted",
                            Some(&ev_hex),
                            None,
                        )?;
                        let refreshed = self.store.get_message(account_id, &msg.message_id)?;
                        self.events.emit(
                            account_id,
                            acct.session_generation,
                            "timelineChanged",
                            json!({"conversation_id": conversation_id, "message": refreshed}),
                        );
                        Ok(OperationDto {
                            operation_id: outbox.operation_id,
                            client_id: client_id.to_owned(),
                            state: "accepted".into(),
                            message_id: Some(refreshed.message_id),
                            provider_event_id: Some(ev_hex),
                        })
                    }
                    Err(err) => {
                        self.store.update_message_delivery(
                            account_id,
                            &msg.message_id,
                            "uncertain",
                            None,
                        )?;
                        self.store.record_outbox_attempt(
                            account_id,
                            &outbox.operation_id,
                            "uncertain",
                            "uncertain",
                            None,
                            Some("relay_rejected"),
                        )?;
                        if let Ok(updated) = self.store.get_message(account_id, &msg.message_id) {
                            self.events.emit(
                                account_id,
                                acct.session_generation,
                                "timelineChanged",
                                json!({"conversation_id": conversation_id, "message": updated}),
                            );
                        }
                        Err(err)
                    }
                }
            }
            ("marmot", "marmot") => {
                if trimmed.len() > ONLINE_MAX_TEXT_BYTES {
                    return Err(EngineError::PayloadTooLarge);
                }
                let my_pk_hex = acct
                    .nostr_public_key
                    .as_deref()
                    .ok_or(EngineError::InvalidRequest)?;
                let outbox = self.store.enqueue_or_load_outbox(
                    account_id,
                    "marmot",
                    conversation_id,
                    client_id,
                    &json!({"text": trimmed, "reply_to": reply_to, "expires_at_ms": expires_at_ms})
                        .to_string(),
                    expires_at_ms,
                )?;
                let msg = self.store.insert_or_get_message(
                    account_id,
                    "marmot",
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
                if outbox.state == "accepted" {
                    return Ok(OperationDto {
                        operation_id: outbox.operation_id,
                        client_id: client_id.to_owned(),
                        state: "accepted".into(),
                        message_id: Some(msg.message_id),
                        provider_event_id: outbox.provider_operation_id,
                    });
                }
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
                let wire_reply = reply_to.map(|r| self.resolve_wire_target(account_id, r));
                let send_res: Result<String, EngineError> = async {
                    let (client, _) = self.ensure_nostr_connected(account_id, &endpoints).await?;
                    let mut prev_json = serde_json::from_str::<Value>(&outbox.payload_json)
                        .unwrap_or_else(|_| {
                            json!({"text": trimmed, "reply_to": reply_to, "expires_at_ms": expires_at_ms})
                        });
                    let ev = if let Some(ev_json) =
                        prev_json.get("signed_event_json").and_then(|v| v.as_str())
                        && let Ok(parsed) = Event::from_json(ev_json)
                    {
                        parsed
                    } else {
                        let payload = MarmotApplicationPayload {
                            client_id: client_id.to_owned(),
                            kind: "text".into(),
                            text: trimmed.to_owned(),
                            reply_to: wire_reply,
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
                        let built = build_marmot_group_event(&routing_id, cipher_b64)?;
                        let ev_hex = built.id.to_hex();
                        if let Some(obj) = prev_json.as_object_mut() {
                            obj.insert("prepared_kind".into(), json!("marmot_frame"));
                            obj.insert("message_id".into(), json!(msg.message_id));
                            obj.insert("provider_event_id".into(), json!(ev_hex));
                            obj.insert("signed_event_json".into(), json!(built.as_json()));
                        }
                        self.store.update_outbox_payload_json(
                            account_id,
                            &outbox.operation_id,
                            &prev_json.to_string(),
                            Some(&ev_hex),
                        )?;
                        built
                    };
                    send_signed_event(&client, &ev).await?;
                    Ok(ev.id.to_hex())
                }
                .await;
                match send_res {
                    Ok(ev_hex) => {
                        self.store.update_message_delivery(
                            account_id,
                            &msg.message_id,
                            "accepted",
                            Some(&ev_hex),
                        )?;
                        self.store.record_outbox_attempt(
                            account_id,
                            &outbox.operation_id,
                            "accepted",
                            "accepted",
                            Some(&ev_hex),
                            None,
                        )?;
                        let refreshed = self.store.get_message(account_id, &msg.message_id)?;
                        self.events.emit(
                            account_id,
                            acct.session_generation,
                            "timelineChanged",
                            json!({"conversation_id": conversation_id, "message": refreshed}),
                        );
                        Ok(OperationDto {
                            operation_id: outbox.operation_id,
                            client_id: client_id.to_owned(),
                            state: "accepted".into(),
                            message_id: Some(refreshed.message_id),
                            provider_event_id: Some(ev_hex),
                        })
                    }
                    Err(err) => {
                        self.store.update_message_delivery(
                            account_id,
                            &msg.message_id,
                            "uncertain",
                            None,
                        )?;
                        self.store.record_outbox_attempt(
                            account_id,
                            &outbox.operation_id,
                            "uncertain",
                            "uncertain",
                            None,
                            Some("relay_rejected"),
                        )?;
                        if let Ok(updated) = self.store.get_message(account_id, &msg.message_id) {
                            self.events.emit(
                                account_id,
                                acct.session_generation,
                                "timelineChanged",
                                json!({"conversation_id": conversation_id, "message": updated}),
                            );
                        }
                        Err(err)
                    }
                }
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
                    &json!({"text": trimmed, "reply_to": reply_to, "expires_at_ms": expires_at_ms})
                        .to_string(),
                    expires_at_ms,
                )?;
                let wire_reply = reply_to.map(|r| self.resolve_wire_target(account_id, r));
                let msg = {
                    let _tx_guard = self.mesh_tx_lock.lock().await;
                    let (msg, packets) = self.mesh.send_private_direct_message(
                        &self.store,
                        account_id,
                        &conv.external_id,
                        client_id,
                        trimmed,
                        wire_reply.as_deref(),
                        expires_at_ms,
                    )?;
                    for pkt in &packets {
                        self.broadcast_mesh_udp(account_id, pkt).await;
                    }
                    msg
                };
                self.store.record_outbox_attempt(
                    account_id,
                    &outbox.operation_id,
                    "carried",
                    "carried",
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
                    &json!({"text": trimmed, "reply_to": reply_to, "expires_at_ms": expires_at_ms})
                        .to_string(),
                    expires_at_ms,
                )?;
                let wire_reply = reply_to.map(|r| self.resolve_wire_target(account_id, r));
                let (msg, cbor, _) = self.mesh.send_public_channel_message(
                    &self.store,
                    account_id,
                    channel,
                    client_id,
                    trimmed,
                    wire_reply.as_deref(),
                    expires_at_ms,
                )?;
                self.broadcast_mesh_udp(account_id, &cbor).await;
                self.store.record_outbox_attempt(
                    account_id,
                    &outbox.operation_id,
                    "carried",
                    "carried",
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
                let (msg, packets) = self.mesh.send_bitchat_compat_message(
                    &self.store,
                    account_id,
                    client_id,
                    trimmed,
                )?;
                for pkt in &packets {
                    self.broadcast_mesh_udp(account_id, pkt).await;
                }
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
            ("bitchat", "bitchat" | "noise") => {
                let outbox = self.store.enqueue_or_load_outbox(
                    account_id,
                    "bitchat",
                    conversation_id,
                    client_id,
                    trimmed,
                    None,
                )?;
                let msg = {
                    let _tx_guard = self.mesh_tx_lock.lock().await;
                    let (msg, packets) = self.mesh.send_bitchat_private_message(
                        &self.store,
                        account_id,
                        &conv.external_id,
                        client_id,
                        trimmed,
                    )?;
                    for pkt in &packets {
                        self.broadcast_mesh_udp(account_id, pkt).await;
                    }
                    msg
                };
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
        let emoji = emoji.trim();
        if emoji.is_empty() || emoji.chars().any(char::is_control) {
            return Err(EngineError::EmptyMessage);
        }
        if emoji.chars().count() > 16 || emoji.len() > 64 {
            return Err(EngineError::PayloadTooLarge);
        }
        let acct = self.store.get_account(account_id)?;
        let conv = self.store.get_conversation(account_id, conversation_id)?;
        let sender_id = if matches!(conv.plane.as_str(), "relaymesh" | "bitchat") {
            acct.mesh_fingerprint.clone()
        } else {
            acct.nostr_public_key
                .clone()
                .unwrap_or_else(|| acct.mesh_fingerprint.clone())
        };
        let updated =
            self.store
                .apply_reaction(account_id, conversation_id, target_id, &sender_id, emoji)?;
        let endpoints = self.store.get_endpoints(account_id)?;
        let target_ev = updated
            .as_ref()
            .and_then(|m| m.provider_event_id.clone().or_else(|| m.client_id.clone()))
            .unwrap_or_else(|| target_id.to_owned());

        match (conv.plane.as_str(), conv.crypto_suite.as_str()) {
            ("nostr", "nip17") if !endpoints.relays.is_empty() => {
                if let Some(ref my_hex) = acct.nostr_public_key {
                    let (client, keys) =
                        self.ensure_nostr_connected(account_id, &endpoints).await?;
                    let my_pk =
                        PublicKey::from_hex(my_hex).map_err(|_| EngineError::CryptoFailure)?;
                    let peer_pk = PublicKey::from_hex(&conv.external_id)
                        .map_err(|_| EngineError::InvalidRecipient)?;
                    let rumor = EventBuilder::new(Kind::Reaction, emoji)
                        .tags([
                            Tag::public_key(peer_pk),
                            Tag::parse(["e", &target_ev])
                                .map_err(|_| EngineError::InvalidRequest)?,
                        ])
                        .finalize_unsigned(my_pk);
                    let peer_dm = self
                        .discover_recipient_dm_relays(account_id, &client, peer_pk, &endpoints)
                        .await;
                    if let Ok(pw) = keys.wrap_nip59_gift(peer_pk, rumor.clone()).await {
                        let _ = send_event_to_relays_or_all(&client, &peer_dm, &pw).await;
                    }
                    if let Ok(sw) = keys.wrap_nip59_gift(my_pk, rumor).await {
                        let _ =
                            send_event_to_relays_or_all(&client, &endpoints.dm_relays, &sw).await;
                    }
                }
            }
            ("nostr", "public") if !endpoints.relays.is_empty() => {
                let (client, keys) = self.ensure_nostr_connected(account_id, &endpoints).await?;
                let tags = vec![
                    Tag::parse(["e", &conv.external_id, "", "root"])
                        .map_err(|_| EngineError::InvalidRequest)?,
                    Tag::parse(["e", &target_ev]).map_err(|_| EngineError::InvalidRequest)?,
                ];
                let _ = publish_signed(
                    &client,
                    &keys,
                    EventBuilder::new(Kind::Reaction, emoji).tags(tags),
                )
                .await;
            }
            ("marmot", _) if !endpoints.relays.is_empty() => {
                if let Some(ref my_hex) = acct.nostr_public_key {
                    let payload = MarmotApplicationPayload {
                        client_id: Uuid::new_v4().to_string(),
                        kind: "reaction".into(),
                        text: emoji.to_owned(),
                        reply_to: None,
                        target_id: Some(target_ev),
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
                    let (client, _) = self.ensure_nostr_connected(account_id, &endpoints).await?;
                    let _ = publish_marmot_group_frame(&client, &routing_id, cipher_b64).await;
                }
            }
            ("relaymesh", "noise") => {
                let mesh_target = updated
                    .as_ref()
                    .and_then(|m| {
                        m.provider_event_id
                            .clone()
                            .or_else(|| Some(m.message_id.clone()))
                    })
                    .unwrap_or_else(|| target_id.to_owned());
                let packets = {
                    let _tx_guard = self.mesh_tx_lock.lock().await;
                    self.mesh.send_private_mutation(
                        &self.store,
                        account_id,
                        &conv.external_id,
                        "reaction",
                        &mesh_target,
                        emoji,
                    )?
                };
                for pkt in &packets {
                    self.broadcast_mesh_udp(account_id, pkt).await;
                }
            }
            ("relaymesh", "public") => {
                let channel = conv
                    .external_id
                    .strip_prefix("channel:")
                    .unwrap_or(&conv.external_id);
                let (pkt, _) = self.mesh.send_public_mutation(
                    &self.store,
                    account_id,
                    channel,
                    "reaction",
                    &target_ev,
                    emoji,
                )?;
                self.broadcast_mesh_udp(account_id, &pkt).await;
            }
            _ => {}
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
        let sender_id = if matches!(conv.plane.as_str(), "relaymesh" | "bitchat") {
            acct.mesh_fingerprint.clone()
        } else {
            acct.nostr_public_key
                .clone()
                .unwrap_or_else(|| acct.mesh_fingerprint.clone())
        };
        let updated = match replacement_text {
            Some(new_text) => {
                let max_bytes = match conv.plane.as_str() {
                    "relaymesh" => RELAYMESH_MAX_TEXT_BYTES,
                    "bitchat" => BITCHAT_MAX_CONTENT_UTF8_BYTES,
                    _ => ONLINE_MAX_TEXT_BYTES,
                };
                if new_text.trim().len() > max_bytes {
                    return Err(EngineError::PayloadTooLarge);
                }
                self.store.edit_message(
                    account_id,
                    conversation_id,
                    target_id,
                    &sender_id,
                    new_text,
                )?
            }
            None => {
                self.store
                    .redact_message(account_id, conversation_id, target_id, &sender_id)?
            }
        };
        let endpoints = self.store.get_endpoints(account_id)?;
        let wire_target = updated
            .provider_event_id
            .clone()
            .or_else(|| updated.client_id.clone())
            .unwrap_or_else(|| target_id.to_owned());

        match (conv.plane.as_str(), conv.crypto_suite.as_str()) {
            ("nostr", "nip17") if !endpoints.relays.is_empty() => {
                if let Some(ref my_hex) = acct.nostr_public_key {
                    let (client, keys) =
                        self.ensure_nostr_connected(account_id, &endpoints).await?;
                    let my_pk =
                        PublicKey::from_hex(my_hex).map_err(|_| EngineError::CryptoFailure)?;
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
                    let peer_dm = self
                        .discover_recipient_dm_relays(account_id, &client, peer_pk, &endpoints)
                        .await;
                    if let Ok(pw) = keys.wrap_nip59_gift(peer_pk, rumor.clone()).await {
                        let _ = send_event_to_relays_or_all(&client, &peer_dm, &pw).await;
                    }
                    if let Ok(sw) = keys.wrap_nip59_gift(my_pk, rumor).await {
                        let _ =
                            send_event_to_relays_or_all(&client, &endpoints.dm_relays, &sw).await;
                    }
                }
            }
            ("nostr", "public") if !endpoints.relays.is_empty() && replacement_text.is_none() => {
                let (client, keys) = self.ensure_nostr_connected(account_id, &endpoints).await?;
                let e_tag =
                    Tag::parse(["e", &wire_target]).map_err(|_| EngineError::InvalidRequest)?;
                let _ = publish_signed(
                    &client,
                    &keys,
                    EventBuilder::new(Kind::EventDeletion, "").tag(e_tag),
                )
                .await;
            }
            ("marmot", _) if !endpoints.relays.is_empty() => {
                if let Some(ref my_hex) = acct.nostr_public_key {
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
                    let (client, _) = self.ensure_nostr_connected(account_id, &endpoints).await?;
                    let _ = publish_marmot_group_frame(&client, &routing_id, cipher_b64).await;
                }
            }
            ("relaymesh", "noise") => {
                let mesh_target = updated
                    .provider_event_id
                    .clone()
                    .unwrap_or_else(|| updated.message_id.clone());
                let kind = if replacement_text.is_some() {
                    "edit"
                } else {
                    "redact"
                };
                let packets = {
                    let _tx_guard = self.mesh_tx_lock.lock().await;
                    self.mesh.send_private_mutation(
                        &self.store,
                        account_id,
                        &conv.external_id,
                        kind,
                        &mesh_target,
                        replacement_text.unwrap_or_default(),
                    )?
                };
                for pkt in &packets {
                    self.broadcast_mesh_udp(account_id, pkt).await;
                }
            }
            ("relaymesh", "public") => {
                let channel = conv
                    .external_id
                    .strip_prefix("channel:")
                    .unwrap_or(&conv.external_id);
                let kind = if replacement_text.is_some() {
                    "edit"
                } else {
                    "redact"
                };
                let (pkt, _) = self.mesh.send_public_mutation(
                    &self.store,
                    account_id,
                    channel,
                    kind,
                    &wire_target,
                    replacement_text.unwrap_or_default(),
                )?;
                self.broadcast_mesh_udp(account_id, &pkt).await;
            }
            _ => {}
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
        self.send_encrypted_attachment_expiring(
            account_id,
            conversation_id,
            client_id,
            file_path,
            mime_type,
            None,
        )
        .await
    }

    pub async fn send_encrypted_attachment_expiring(
        self: &Arc<Self>,
        account_id: &str,
        conversation_id: &str,
        client_id: &str,
        file_path: &str,
        mime_type: Option<&str>,
        expires_in_ms: Option<u64>,
    ) -> Result<(OperationDto, AttachmentView), EngineError> {
        self.send_encrypted_attachment_with_thumbnail(
            account_id,
            conversation_id,
            client_id,
            file_path,
            mime_type,
            expires_in_ms,
            None,
        )
        .await
    }

    #[allow(clippy::too_many_arguments)]
    pub async fn send_encrypted_attachment_with_thumbnail(
        self: &Arc<Self>,
        account_id: &str,
        conversation_id: &str,
        client_id: &str,
        file_path: &str,
        mime_type: Option<&str>,
        expires_in_ms: Option<u64>,
        thumbnail_b64: Option<&str>,
    ) -> Result<(OperationDto, AttachmentView), EngineError> {
        self.send_encrypted_attachment_inner(
            account_id,
            conversation_id,
            client_id,
            AttachmentUploadInput::FilePath(file_path),
            mime_type,
            expires_in_ms,
            thumbnail_b64,
        )
        .await
    }

    #[allow(clippy::too_many_arguments)]
    async fn send_encrypted_attachment_inner(
        self: &Arc<Self>,
        account_id: &str,
        conversation_id: &str,
        client_id: &str,
        input: AttachmentUploadInput<'_>,
        mime_type: Option<&str>,
        expires_in_ms: Option<u64>,
        thumbnail_b64: Option<&str>,
    ) -> Result<(OperationDto, AttachmentView), EngineError> {
        let acct = self.store.get_account(account_id)?;
        let conv = self.store.get_conversation(account_id, conversation_id)?;
        if conv.kind == "direct"
            && self
                .store
                .is_peer_blocked(account_id, &conv.plane, &conv.external_id)
        {
            return Err(EngineError::InvalidRecipient);
        }
        let expires_at_ms = expires_in_ms.map(|ttl| now_ms().saturating_add(ttl.max(1000)));
        if conv.plane == "relaymesh" && conv.crypto_suite == "noise" {
            let (file_bytes, fname, resolved_mime) = match input {
                AttachmentUploadInput::FilePath(file_path) => {
                    let p = Path::new(file_path);
                    let meta = std::fs::metadata(p).map_err(|_| EngineError::InvalidRequest)?;
                    if !meta.is_file() || meta.len() == 0 {
                        return Err(EngineError::InvalidRequest);
                    }
                    if meta.len() > 262_144 {
                        return Err(EngineError::PayloadTooLarge);
                    }
                    let fb = zeroize::Zeroizing::new(
                        std::fs::read(p).map_err(|_| EngineError::InvalidRequest)?,
                    );
                    let fname = p
                        .file_name()
                        .and_then(|n| n.to_str())
                        .map(sanitize_display_filename)
                        .unwrap_or_else(|| "attachment.bin".into());
                    let resolved_mime = infer_mime_type(p, mime_type);
                    (fb, fname, resolved_mime)
                }
                AttachmentUploadInput::Memory { file_name, bytes } => {
                    if bytes.is_empty() {
                        return Err(EngineError::InvalidRequest);
                    }
                    if bytes.len() > 262_144 {
                        return Err(EngineError::PayloadTooLarge);
                    }
                    let safe_name = sanitize_display_filename(&file_name);
                    let resolved_mime = infer_mime_type(Path::new(&safe_name), mime_type);
                    (bytes, safe_name, resolved_mime)
                }
            };
            let raw_bytes = match crate::media::strip_image_metadata(&resolved_mime, &file_bytes) {
                Some(cleaned) => zeroize::Zeroizing::new(cleaned),
                None => file_bytes,
            };
            let (dur_ms, _wave) = if resolved_mime.starts_with("audio/") {
                extract_wav_metadata(&raw_bytes)
            } else {
                (None, Vec::new())
            };
            let (msg, att_view) = {
                let _tx_guard = self.mesh_tx_lock.lock().await;
                let (msg, packets) = self.mesh.send_private_attachment(
                    &self.store,
                    account_id,
                    &conv.external_id,
                    client_id,
                    None,
                    &fname,
                    &resolved_mime,
                    &raw_bytes,
                    dur_ms,
                    None,
                    expires_at_ms,
                )?;
                let att_view = msg
                    .attachments
                    .first()
                    .cloned()
                    .ok_or(EngineError::CryptoFailure)?;
                for pkt in &packets {
                    self.broadcast_mesh_udp(account_id, pkt).await;
                }
                (msg, att_view)
            };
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
                json!({"conversation_id": conversation_id, "message": msg}),
            );
            return Ok((
                OperationDto {
                    operation_id: Uuid::new_v4().to_string(),
                    client_id: client_id.to_owned(),
                    state: "carried".into(),
                    message_id: Some(msg.message_id),
                    provider_event_id: None,
                },
                att_view,
            ));
        }
        if !matches!(conv.plane.as_str(), "nostr" | "marmot") {
            return Err(EngineError::InvalidRequest);
        }
        let signer = self.store.account_nostr_signer(account_id).ok().flatten();
        let endpoints = self.store.get_endpoints(account_id)?;
        let my_pk_hex = acct
            .nostr_public_key
            .as_deref()
            .ok_or(EngineError::InvalidRequest)?;

        if let Some(existing_msg) = self.store.find_message_by_client_id(
            account_id,
            &conv.plane,
            conversation_id,
            my_pk_hex,
            client_id,
        )? && let Some(existing_att) = existing_msg.attachments.first().cloned()
        {
            return Ok((
                OperationDto {
                    operation_id: format!("dedup-{}", existing_msg.message_id),
                    client_id: client_id.to_owned(),
                    state: existing_msg.delivery_state,
                    message_id: Some(existing_msg.message_id),
                    provider_event_id: existing_msg.provider_event_id,
                },
                existing_att,
            ));
        }

        self.events.emit(
            account_id,
            acct.session_generation,
            "attachmentProgress",
            json!({
                "conversation_id": conversation_id,
                "client_id": client_id,
                "direction": "upload",
                "state": "uploading",
                "percent": 20,
            }),
        );

        let key = (
            account_id.to_owned(),
            acct.session_generation,
            client_id.to_owned(),
        );
        let (stop, cancelled) = tokio::sync::oneshot::channel();
        {
            let mut uploads = self
                .uploads
                .lock()
                .map_err(|_| EngineError::SessionClosed)?;
            uploads.retain(|_, sender| !sender.is_closed());
            if uploads.contains_key(&key) {
                return Err(EngineError::IdempotencyConflict);
            }
            uploads.insert(key.clone(), stop);
        }
        let outcome = tokio::select! {
            biased;
            _ = cancelled => Err(EngineError::UploadCancelled),
            result = async {
                match input {
                    AttachmentUploadInput::FilePath(file_path) => {
                        encrypt_and_upload_attachment(
                            &self.store,
                            account_id,
                            signer.as_ref(),
                            &endpoints.blossom_url,
                            Path::new(file_path),
                            mime_type,
                        )
                        .await
                    }
                    AttachmentUploadInput::Memory { file_name, bytes } => {
                        encrypt_and_upload_attachment_bytes(
                            &self.store,
                            account_id,
                            signer.as_ref(),
                            &endpoints.blossom_url,
                            &file_name,
                            mime_type.unwrap_or("application/octet-stream"),
                            bytes,
                        )
                        .await
                    }
                }
            } => result,
        };
        let registered = self
            .uploads
            .lock()
            .map_err(|_| EngineError::SessionClosed)?
            .remove(&key);
        // Cancellation is only accepted before the message is committed.
        let mut prepared = match if registered.is_none() {
            Err(EngineError::UploadCancelled)
        } else {
            outcome
        } {
            Ok(p) => p,
            Err(err) => {
                self.events.emit(
                    account_id,
                    acct.session_generation,
                    "attachmentProgress",
                    json!({
                        "conversation_id": conversation_id,
                        "client_id": client_id,
                        "direction": "upload",
                        "state": "failed",
                        "percent": 100,
                    }),
                );
                return Err(err);
            }
        };
        self.verify_generation(account_id, Some(acct.session_generation))?;
        if prepared.descriptor.thumbnail_b64.is_none()
            && let Some(raw_thumb) = thumbnail_b64.map(str::trim)
            && !raw_thumb.is_empty()
            && raw_thumb.len() <= 6144
            && BASE64_STD
                .decode(raw_thumb)
                .is_ok_and(|bytes| crate::media::is_valid_thumbnail_image_bytes(&bytes))
        {
            prepared.descriptor.thumbnail_b64 = Some(raw_thumb.to_owned());
        }
        self.events.emit(
            account_id,
            acct.session_generation,
            "attachmentProgress",
            json!({
                "conversation_id": conversation_id,
                "client_id": client_id,
                "direction": "upload",
                "state": "available",
                "percent": 100,
            }),
        );

        let mkind = message_kind_for_mime(&prepared.descriptor.mime_type);
        let outbox = self.store.enqueue_or_load_outbox(
            account_id,
            &conv.plane,
            conversation_id,
            client_id,
            &json!({
                "text": prepared.descriptor.file_name,
                "expires_at_ms": expires_at_ms,
                "attachment_only": true,
            })
            .to_string(),
            expires_at_ms,
        )?;
        let msg = self.store.insert_or_get_message(
            account_id,
            &conv.plane,
            conversation_id,
            outbox.provider_operation_id.as_deref(),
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
            expires_at_ms,
            "queued",
        )?;
        let cache_str = prepared.local_cache_path.to_string_lossy().into_owned();
        let att_view = self.store.insert_attachment(
            account_id,
            &msg.message_id,
            &prepared.descriptor,
            Some(&cache_str),
            "available",
        )?;

        let mut ev_id = None;
        let mut dstate = "queued";

        if conv.plane == "nostr" {
            let my_pk = PublicKey::from_hex(my_pk_hex).map_err(|_| EngineError::CryptoFailure)?;
            if conv.kind == "channel" {
                if let Some(ref local_or_remote_signer) = signer {
                    let chan_id = EventId::from_hex(&conv.external_id)
                        .map_err(|_| EngineError::InvalidRecipient)?;
                    let mut tags = vec![
                        Tag::parse(["e", &chan_id.to_hex(), "", "root"])
                            .map_err(|_| EngineError::InvalidRequest)?,
                        Tag::parse(["client-id", client_id])
                            .map_err(|_| EngineError::InvalidRequest)?,
                    ];
                    tags.extend(build_attachment_metadata_tags(&prepared.descriptor)?);
                    if let Some(exp_ms) = expires_at_ms {
                        let exp_secs = exp_ms
                            .div_ceil(1000)
                            .max(Timestamp::now().as_secs().saturating_add(1));
                        tags.push(
                            Tag::parse(["expiration", &exp_secs.to_string()])
                                .map_err(|_| EngineError::InvalidRequest)?,
                        );
                    }
                    let builder =
                        EventBuilder::new(Kind::ChannelMessage, prepared.descriptor.url.clone())
                            .tags(tags);
                    if let Ok(ev) = local_or_remote_signer.sign_builder(builder).await {
                        let hex_id = ev.id.to_hex();
                        let _ = self.store.update_outbox_payload_json(
                            account_id,
                            &outbox.operation_id,
                            &json!({
                                "text": prepared.descriptor.file_name,
                                "expires_at_ms": expires_at_ms,
                                "prepared_kind": "signed_nostr",
                                "message_id": msg.message_id,
                                "provider_event_id": hex_id,
                                "signed_event_json": ev.as_json(),
                            })
                            .to_string(),
                            Some(&hex_id),
                        );
                        ev_id = Some(hex_id.clone());
                        if !endpoints.relays.is_empty()
                            && let Ok((client, _)) =
                                self.ensure_nostr_connected(account_id, &endpoints).await
                        {
                            if send_signed_event(&client, &ev).await.is_ok() {
                                dstate = "accepted";
                                let _ = self.store.record_outbox_attempt(
                                    account_id,
                                    &outbox.operation_id,
                                    "accepted",
                                    "accepted",
                                    Some(&hex_id),
                                    None,
                                );
                            } else {
                                dstate = "uncertain";
                                let _ = self.store.record_outbox_attempt(
                                    account_id,
                                    &outbox.operation_id,
                                    "uncertain",
                                    "uncertain",
                                    Some(&hex_id),
                                    Some("relay_rejected"),
                                );
                            }
                        }
                    }
                }
            } else if let Some(ref local_or_remote_signer) = signer {
                let peer_pk = PublicKey::from_hex(&conv.external_id)
                    .map_err(|_| EngineError::InvalidRecipient)?;
                let exp_secs = expires_at_ms.map(|ms| {
                    ms.div_ceil(1000)
                        .max(Timestamp::now().as_secs().saturating_add(1))
                });
                let mut tags =
                    build_nip17_kind15_tags(peer_pk, &prepared.descriptor, None, exp_secs)?;
                tags.push(
                    Tag::parse(["client-id", client_id])
                        .map_err(|_| EngineError::InvalidRequest)?,
                );
                let mut rumor =
                    EventBuilder::new(Kind::Custom(15), prepared.descriptor.url.clone())
                        .tags(tags)
                        .finalize_unsigned(my_pk);
                let rid = rumor.id().to_hex();
                let pw = local_or_remote_signer
                    .wrap_nip59_gift(peer_pk, rumor.clone())
                    .await?;
                let sw = local_or_remote_signer.wrap_nip59_gift(my_pk, rumor).await?;
                let mut outbox_doc = json!({
                    "text": prepared.descriptor.file_name,
                    "expires_at_ms": expires_at_ms,
                    "prepared_kind": "nip17_wraps",
                    "message_id": msg.message_id,
                    "peer_pubkey": peer_pk.to_hex(),
                    "rumor_id": rid,
                    "peer_wrap_json": pw.as_json(),
                    "self_wrap_json": sw.as_json(),
                    "peer_sent": false,
                    "self_sent": false,
                });
                let _ = self.store.update_outbox_payload_json(
                    account_id,
                    &outbox.operation_id,
                    &outbox_doc.to_string(),
                    Some(&rid),
                );
                let mut peer_sent = false;
                let mut self_sent = false;
                if !endpoints.relays.is_empty()
                    && let Ok((client, _)) =
                        self.ensure_nostr_connected(account_id, &endpoints).await
                {
                    let peer_dm_relays = self
                        .discover_recipient_dm_relays(account_id, &client, peer_pk, &endpoints)
                        .await;
                    let strict_dm_relays = self
                        .store
                        .get_setting(account_id, "require_recipient_dm_relays")
                        .ok()
                        .flatten()
                        .is_some_and(|v| v == "true");
                    if strict_dm_relays && peer_dm_relays.is_empty() {
                        self.store.update_message_delivery(
                            account_id,
                            &msg.message_id,
                            "failed",
                            Some(&rid),
                        )?;
                        self.store.record_outbox_attempt(
                            account_id,
                            &outbox.operation_id,
                            "failed",
                            "rejected",
                            Some(&rid),
                            Some("recipient_not_ready"),
                        )?;
                        return Err(EngineError::RecipientNotReady);
                    }
                    if send_event_to_relays_or_all(&client, &peer_dm_relays, &pw)
                        .await
                        .is_ok()
                    {
                        peer_sent = true;
                        dstate = "accepted";
                        if send_event_to_relays_or_all(&client, &endpoints.dm_relays, &sw)
                            .await
                            .is_ok()
                        {
                            self_sent = true;
                        }
                    } else {
                        dstate = "uncertain";
                    }
                    if let Some(obj) = outbox_doc.as_object_mut() {
                        obj.insert("peer_sent".into(), json!(peer_sent));
                        obj.insert("self_sent".into(), json!(self_sent));
                    }
                    let _ = self.store.update_outbox_payload_json(
                        account_id,
                        &outbox.operation_id,
                        &outbox_doc.to_string(),
                        Some(&rid),
                    );
                }
                if dstate == "accepted" {
                    let _ = self.store.record_outbox_attempt(
                        account_id,
                        &outbox.operation_id,
                        "accepted",
                        "accepted",
                        Some(&rid),
                        None,
                    );
                } else if dstate == "uncertain" {
                    let _ = self.store.record_outbox_attempt(
                        account_id,
                        &outbox.operation_id,
                        "uncertain",
                        "uncertain",
                        Some(&rid),
                        Some("relay_rejected"),
                    );
                }
                ev_id = Some(rid);
            }
        } else if conv.plane == "marmot" {
            let payload = MarmotApplicationPayload {
                client_id: client_id.to_owned(),
                kind: mkind.into(),
                text: prepared.descriptor.file_name.clone(),
                reply_to: None,
                target_id: None,
                attachment: Some(prepared.descriptor.clone()),
                expires_at_ms,
                created_at_ms: now_ms(),
            };
            let (routing_id, cipher_b64, _) = self.mls.encrypt_group_application(
                &self.store,
                account_id,
                my_pk_hex,
                conversation_id,
                &payload,
            )?;
            let ev = build_marmot_group_event(&routing_id, cipher_b64)?;
            let hex_id = ev.id.to_hex();
            let _ = self.store.update_outbox_payload_json(
                account_id,
                &outbox.operation_id,
                &json!({
                    "text": prepared.descriptor.file_name,
                    "expires_at_ms": expires_at_ms,
                    "prepared_kind": "marmot_frame",
                    "message_id": msg.message_id,
                    "provider_event_id": hex_id,
                    "signed_event_json": ev.as_json(),
                })
                .to_string(),
                Some(&hex_id),
            );
            ev_id = Some(hex_id.clone());
            if !endpoints.relays.is_empty()
                && let Ok((client, _)) = self.ensure_nostr_connected(account_id, &endpoints).await
            {
                if send_signed_event(&client, &ev).await.is_ok() {
                    dstate = "accepted";
                    let _ = self.store.record_outbox_attempt(
                        account_id,
                        &outbox.operation_id,
                        "accepted",
                        "accepted",
                        Some(&hex_id),
                        None,
                    );
                } else {
                    dstate = "uncertain";
                    let _ = self.store.record_outbox_attempt(
                        account_id,
                        &outbox.operation_id,
                        "uncertain",
                        "uncertain",
                        Some(&hex_id),
                        Some("relay_rejected"),
                    );
                }
            }
        }

        self.store.update_message_delivery(
            account_id,
            &msg.message_id,
            dstate,
            ev_id.as_deref(),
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
                operation_id: outbox.operation_id,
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
        let signer = self.store.account_nostr_signer(account_id).ok().flatten();
        let endpoints = self.store.get_endpoints(account_id)?;
        self.events.emit(
            account_id,
            acct.session_generation,
            "attachmentProgress",
            json!({"attachment_id": attachment_id, "direction": "download", "state": "downloading", "percent": 25}),
        );
        let view = match download_and_decrypt_attachment(
            &self.store,
            account_id,
            signer.as_ref(),
            &endpoints.blossom_url,
            attachment_id,
        )
        .await
        {
            Ok(v) => v,
            Err(err) => {
                self.events.emit(
                    account_id,
                    acct.session_generation,
                    "attachmentProgress",
                    json!({"attachment_id": attachment_id, "direction": "download", "state": "failed", "percent": 100}),
                );
                return Err(err);
            }
        };
        self.events.emit(
            account_id,
            acct.session_generation,
            "attachmentProgress",
            json!({"attachment_id": attachment_id, "direction": "download", "state": "available", "percent": 100, "local_cache_path": view.local_cache_path}),
        );
        Ok(view)
    }

    pub async fn delete_attachment(
        &self,
        account_id: &str,
        attachment_id: &str,
    ) -> Result<(), EngineError> {
        let acct = self.store.get_account(account_id)?;
        let signer = self.store.account_nostr_signer(account_id).ok().flatten();
        let endpoints = self.store.get_endpoints(account_id)?;
        delete_attachment_everywhere(
            &self.store,
            account_id,
            signer.as_ref(),
            &endpoints.blossom_url,
            attachment_id,
        )
        .await?;
        self.events.emit(
            account_id,
            acct.session_generation,
            "attachmentProgress",
            json!({"attachment_id": attachment_id, "state": "deleted"}),
        );
        Ok(())
    }

    pub async fn send_voice_note(
        self: &Arc<Self>,
        account_id: &str,
        conversation_id: &str,
        client_id: &str,
        pcm_or_wav: Option<Vec<u8>>,
        sample_rate_hz: u32,
        duration_ms: u64,
    ) -> Result<(OperationDto, AttachmentView), EngineError> {
        self.send_voice_note_expiring(
            account_id,
            conversation_id,
            client_id,
            pcm_or_wav,
            sample_rate_hz,
            duration_ms,
            None,
        )
        .await
    }

    #[allow(clippy::too_many_arguments)]
    pub async fn send_voice_note_expiring(
        self: &Arc<Self>,
        account_id: &str,
        conversation_id: &str,
        client_id: &str,
        pcm_or_wav: Option<Vec<u8>>,
        sample_rate_hz: u32,
        duration_ms: u64,
        expires_in_ms: Option<u64>,
    ) -> Result<(OperationDto, AttachmentView), EngineError> {
        let safe_cid_prefix: String = client_id
            .chars()
            .filter(|c| c.is_ascii_alphanumeric() || matches!(c, '-' | '_'))
            .take(16)
            .collect();
        let file_name = format!(
            "voice_{}_{}.wav",
            now_ms(),
            if safe_cid_prefix.is_empty() {
                "note"
            } else {
                &safe_cid_prefix
            }
        );
        let conv_plane = self
            .store
            .get_conversation(account_id, conversation_id)
            .map(|c| c.plane)
            .unwrap_or_default();
        // Build WAV strictly in RAM (`Zeroizing<Vec<u8>>`) — zero plaintext ever touches `voice_staging/` (Round-2 #3).
        let wav_bytes = if matches!(conv_plane.as_str(), "relaymesh" | "bitchat") {
            build_compact_voice_note_wav_bytes(pcm_or_wav.as_deref(), sample_rate_hz, duration_ms)?
        } else {
            build_voice_note_wav_bytes(pcm_or_wav.as_deref(), sample_rate_hz, duration_ms)?
        };
        self.send_encrypted_attachment_inner(
            account_id,
            conversation_id,
            client_id,
            AttachmentUploadInput::Memory {
                file_name,
                bytes: wav_bytes,
            },
            Some("audio/wav"),
            expires_in_ms,
            None,
        )
        .await
    }

    pub async fn mark_message_read(
        self: &Arc<Self>,
        account_id: &str,
        conversation_id: &str,
        message_id: &str,
    ) -> Result<(), EngineError> {
        let acct = self.store.get_account(account_id)?;
        let conv = self.store.get_conversation(account_id, conversation_id)?;
        let msg = self.store.get_message(account_id, message_id)?;
        if msg.conversation_id != conversation_id {
            return Err(EngineError::InvalidRequest);
        }
        let proof = match conv.plane.as_str() {
            "nostr" => "nip59_seal",
            "marmot" => "mls",
            _ => "noise",
        };
        let me = if matches!(conv.plane.as_str(), "relaymesh" | "bitchat") {
            acct.mesh_fingerprint.clone()
        } else {
            acct.nostr_public_key
                .clone()
                .unwrap_or_else(|| acct.mesh_fingerprint.clone())
        };
        if msg.sender_external_id == me {
            return Ok(());
        }
        let _ =
            self.store
                .record_receipt(account_id, &conv.plane, message_id, &me, "read", proof)?;
        let _ =
            self.store
                .mark_conversation_read_up_to(account_id, conversation_id, msg.created_at_ms);
        if let Ok(updated) = self.store.get_message(account_id, &msg.message_id) {
            self.events.emit(
                account_id,
                acct.session_generation,
                "timelineChanged",
                json!({"conversation_id": conversation_id, "message": updated}),
            );
        }

        let endpoints = self.store.get_endpoints(account_id)?;
        let wire_target = msg
            .provider_event_id
            .clone()
            .or_else(|| msg.client_id.clone())
            .unwrap_or_else(|| message_id.to_owned());

        match (conv.plane.as_str(), conv.crypto_suite.as_str()) {
            ("nostr", "nip17") if !endpoints.relays.is_empty() => {
                if let Some(ref my_hex) = acct.nostr_public_key
                    && let Ok((client, keys)) =
                        self.ensure_nostr_connected(account_id, &endpoints).await
                    && let (Ok(my_pk), Ok(peer_pk)) = (
                        PublicKey::from_hex(my_hex),
                        PublicKey::from_hex(&conv.external_id),
                    )
                    && let Ok(rtag) = Tag::parse(["receipt", "read", &wire_target])
                {
                    let rumor = EventBuilder::new(Kind::PrivateDirectMessage, "")
                        .tags([Tag::public_key(peer_pk), rtag])
                        .finalize_unsigned(my_pk);
                    if let Ok(wrap) = keys.wrap_nip59_gift(peer_pk, rumor).await {
                        let peer_dm = self
                            .discover_recipient_dm_relays(account_id, &client, peer_pk, &endpoints)
                            .await;
                        let _ = send_event_to_relays_or_all(&client, &peer_dm, &wrap).await;
                    }
                }
            }
            ("marmot", "marmot") if !endpoints.relays.is_empty() => {
                if let Some(ref my_hex) = acct.nostr_public_key {
                    let payload = MarmotApplicationPayload {
                        client_id: Uuid::new_v4().to_string(),
                        kind: "receipt".into(),
                        text: "read".into(),
                        reply_to: None,
                        target_id: Some(wire_target),
                        attachment: None,
                        expires_at_ms: None,
                        created_at_ms: now_ms(),
                    };
                    if let Ok((routing_id, cipher_b64, _)) = self.mls.encrypt_group_application(
                        &self.store,
                        account_id,
                        my_hex,
                        conversation_id,
                        &payload,
                    ) && let Ok((client, _)) =
                        self.ensure_nostr_connected(account_id, &endpoints).await
                    {
                        let _ = publish_marmot_group_frame(&client, &routing_id, cipher_b64).await;
                    }
                }
            }
            ("relaymesh", "noise") | ("bitchat", "bitchat" | "noise") => {
                let _tx_guard = self.mesh_tx_lock.lock().await;
                if let Ok(Some(pkt)) = self.mesh.send_read_receipt(
                    &self.store,
                    account_id,
                    &conv.external_id,
                    &wire_target,
                ) {
                    self.broadcast_mesh_udp(account_id, &pkt).await;
                }
            }
            _ => {}
        }
        self.sync_read_position(
            account_id,
            acct.session_generation,
            &conv,
            msg.created_at_ms,
        );
        Ok(())
    }

    // === Nearby Mesh Runtime (UDP local mesh bus + GATT frame ABI) ===

    pub async fn rename_conversation(
        self: &Arc<Self>,
        account_id: &str,
        conversation_id: &str,
        new_title: &str,
    ) -> Result<ConversationView, EngineError> {
        let acct = self.store.get_account(account_id)?;
        let conv = self.store.get_conversation(account_id, conversation_id)?;
        let updated = self
            .store
            .update_conversation_title(account_id, &conv.plane, &conv.external_id, new_title)?
            .ok_or(EngineError::InvalidRequest)?;
        self.events.emit(
            account_id,
            acct.session_generation,
            "timelineChanged",
            json!({"conversation_id": conversation_id, "title": &updated.title, "reason": "conversation_renamed"}),
        );
        Ok(updated)
    }

    pub async fn start_mesh(
        self: &Arc<Self>,
        account_id: &str,
        mode: &str,
        peer_udp_addrs: &[String],
    ) -> Result<MeshStatusDto, EngineError> {
        let acct = self.store.get_account(account_id)?;
        self.mesh.set_mode(true, Some(mode))?;

        const MAX_UDP_MESH_PEERS: usize = 64;
        // Restrict UDP mesh peers strictly to local/private LAN & link-local addresses
        // so a malicious Wi-Fi hotspot/NSD record can never trigger unproxied WAN UDP
        // packets that deanonymize Tor users (Alert #7).
        let is_valid_udp_peer = |addr: &SocketAddr| -> bool {
            if addr.port() == 0 {
                return false;
            }
            match addr.ip() {
                std::net::IpAddr::V4(ip) => {
                    ip.is_loopback() || ip.is_private() || ip.is_link_local()
                }
                std::net::IpAddr::V6(ip) => {
                    let seg0 = ip.segments()[0];
                    ip.is_loopback()
                        || (seg0 & 0xfe00) == 0xfc00 // Unique Local Address fc00::/7
                        || (seg0 & 0xffc0) == 0xfe80 // Link-local fe80::/10
                }
            }
        };
        let tor_proxy_active = self
            .store
            .get_setting(account_id, "endpoint_proxy_url")
            .ok()
            .flatten()
            .is_some_and(|s| !s.trim().is_empty());

        let local_addr = {
            let mut map = self.mesh_udp_runtimes.write().await;
            if let Some(existing) = map.get(account_id) {
                let mut peers_w = existing.peers.write().await;
                for s in peer_udp_addrs {
                    if peers_w.len() >= MAX_UDP_MESH_PEERS {
                        break;
                    }
                    if let Ok(addr) = s.parse::<SocketAddr>()
                        && is_valid_udp_peer(&addr)
                        && !peers_w.contains(&addr)
                    {
                        peers_w.push(addr);
                    }
                }
                existing.local_addr
            } else {
                let raw_socket = match UdpSocket::bind("0.0.0.0:0").await {
                    Ok(s) => s,
                    Err(_) => UdpSocket::bind("127.0.0.1:0")
                        .await
                        .map_err(|_| EngineError::InvalidRelay)?,
                };
                let socket = Arc::new(raw_socket);
                let bound_addr = socket.local_addr().map_err(|_| EngineError::InvalidRelay)?;
                // Expose 127.0.0.1:<port> for local same-host peer helpers while listening on 0.0.0.0:<port> for Wi-Fi LAN peers.
                let local_addr = if bound_addr.ip().is_unspecified() {
                    SocketAddr::from(([127, 0, 0, 1], bound_addr.port()))
                } else {
                    bound_addr
                };
                let mut parsed_peers = Vec::new();
                for s in peer_udp_addrs {
                    if parsed_peers.len() >= MAX_UDP_MESH_PEERS {
                        break;
                    }
                    if let Ok(addr) = s.parse::<SocketAddr>()
                        && is_valid_udp_peer(&addr)
                        && !parsed_peers.contains(&addr)
                    {
                        parsed_peers.push(addr);
                    }
                }
                let peers = Arc::new(RwLock::new(parsed_peers));
                let sock_rx = socket.clone();
                let peers_rx = peers.clone();
                let weak_engine = Arc::downgrade(self);
                let aid = account_id.to_owned();
                let (frame_tx, mut frame_rx) = tokio::sync::mpsc::channel::<(u16, Vec<u8>)>(512);
                let ingest_worker = tokio::spawn(async move {
                    while let Some((src_port, frame_bytes)) = frame_rx.recv().await {
                        let Some(engine) = weak_engine.upgrade() else {
                            break;
                        };
                        let _ = engine.ingest_mesh_frame(&aid, src_port, &frame_bytes).await;
                    }
                });
                let listener_task = tokio::spawn(async move {
                    let mut buf = vec![0u8; 4096];
                    loop {
                        let Ok((n, src_addr)) = sock_rx.recv_from(&mut buf).await else {
                            break;
                        };
                        if !is_valid_udp_peer(&src_addr) {
                            continue;
                        }
                        {
                            let mut pw = peers_rx.write().await;
                            if pw.len() < MAX_UDP_MESH_PEERS && !pw.contains(&src_addr) {
                                pw.push(src_addr);
                            }
                        }
                        if matches!(
                            frame_tx.try_send((src_addr.port(), buf[..n].to_vec())),
                            Err(tokio::sync::mpsc::error::TrySendError::Closed(_))
                        ) {
                            break;
                        }
                    }
                });
                // Best-effort zero-config LAN UDP multicast discovery (`239.255.77.77:49217`)
                // disabled automatically while Tor/SOCKS5 proxy is configured to prevent LAN leaks (Alert #7).
                let discovery_task = if tor_proxy_active {
                    None
                } else {
                    const LAN_MCAST_GROUP: std::net::Ipv4Addr =
                        std::net::Ipv4Addr::new(239, 255, 77, 77);
                    const LAN_MCAST_PORT: u16 = 49217;
                    let my_fp_tag: String = acct.mesh_fingerprint.chars().take(16).collect();
                    let my_port = local_addr.port();
                    let peers_disc = peers.clone();
                    let weak_disc = Arc::downgrade(self);
                    let aid_disc = account_id.to_owned();
                    Some(tokio::spawn(async move {
                        let mcast_dest = SocketAddr::from((LAN_MCAST_GROUP, LAN_MCAST_PORT));
                        let std_sock = match std::net::UdpSocket::bind(("0.0.0.0", LAN_MCAST_PORT))
                            .or_else(|_| std::net::UdpSocket::bind(("0.0.0.0", 0)))
                        {
                            Ok(s) => s,
                            Err(_) => return,
                        };
                        let _ = std_sock.set_nonblocking(true);
                        let _ = std_sock.set_multicast_loop_v4(false);
                        let _ = std_sock.set_multicast_ttl_v4(1);
                        let _ = std_sock
                            .join_multicast_v4(&LAN_MCAST_GROUP, &std::net::Ipv4Addr::UNSPECIFIED);
                        let Ok(disc_sock) = UdpSocket::from_std(std_sock) else {
                            return;
                        };
                        let beacon = format!("RLCD:{my_fp_tag}:{my_port}");
                        let _ = disc_sock.send_to(beacon.as_bytes(), mcast_dest).await;
                        // Battery-friendly LAN multicast (#56): 15s in foreground/emergency, 45s in background.
                        let mut tick = tokio::time::interval(Duration::from_secs(15));
                        let mut tick_count: u64 = 0;
                        let mut rx_buf = [0u8; 256];
                        loop {
                            tokio::select! {
                                _ = tick.tick() => {
                                    tick_count = tick_count.wrapping_add(1);
                                    let is_bg = weak_disc
                                        .upgrade()
                                        .and_then(|e| e.mesh.status(&e.store, &aid_disc, None).ok())
                                        .is_some_and(|st| matches!(st.mode.as_str(), "background" | "low_power"));
                                    if !is_bg || tick_count.is_multiple_of(3) {
                                        let _ = disc_sock.send_to(beacon.as_bytes(), mcast_dest).await;
                                    }
                                }
                                recv = disc_sock.recv_from(&mut rx_buf) => {
                                    let Ok((n, src)) = recv else { break; };
                                    let Ok(line) = std::str::from_utf8(&rx_buf[..n]) else { continue; };
                                    let mut parts = line.trim().split(':');
                                    if parts.next() != Some("RLCD") {
                                        continue;
                                    }
                                    let Some(fp_tag) = parts.next() else { continue; };
                                    let Some(port_s) = parts.next() else { continue; };
                                    if parts.next().is_some()
                                        || fp_tag == my_fp_tag
                                        || !(8..=32).contains(&fp_tag.len())
                                        || !fp_tag.bytes().all(|b| b.is_ascii_hexdigit())
                                    {
                                        continue;
                                    }
                                    let Ok(peer_port) = port_s.parse::<u16>() else { continue; };
                                    if peer_port == 0 {
                                        continue;
                                    }
                                    let candidate = SocketAddr::new(src.ip(), peer_port);
                                    if !is_valid_udp_peer(&candidate) {
                                        continue;
                                    }
                                    let added = {
                                        let mut pw = peers_disc.write().await;
                                        if pw.len() < MAX_UDP_MESH_PEERS && !pw.contains(&candidate) {
                                            pw.push(candidate);
                                            true
                                        } else {
                                            false
                                        }
                                    };
                                    if added && let Some(eng) = weak_disc.upgrade()
                                        && let Ok((cbor, _)) = eng.mesh.build_announce_beacon(&eng.store, &aid_disc)
                                    {
                                        eng.broadcast_mesh_udp(&aid_disc, &cbor).await;
                                    }
                                }
                            }
                        }
                    }))
                };
                map.insert(
                    account_id.to_owned(),
                    ActiveMeshUdpRuntime {
                        socket,
                        local_addr,
                        peers,
                        listener_task,
                        ingest_worker,
                        discovery_task,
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

    /// Immediately aborts any running LAN UDP multicast discovery beacon for `account_id`
    /// when a Tor/SOCKS5 proxy is enabled at runtime so zero cleartext LAN beacons leak (Round-2 #4).
    pub async fn stop_udp_multicast_discovery(&self, account_id: &str) {
        let mut map = self.mesh_udp_runtimes.write().await;
        if let Some(rt) = map.get_mut(account_id)
            && let Some(dt) = rt.discovery_task.take()
        {
            dt.abort();
        }
    }

    pub async fn stop_mesh(&self, account_id: &str) -> Result<MeshStatusDto, EngineError> {
        let acct = self.store.get_account(account_id)?;
        self.mesh.set_mode(false, Some("off"))?;
        {
            let mut map = self.mesh_udp_runtimes.write().await;
            if let Some(rt) = map.remove(account_id) {
                rt.listener_task.abort();
                rt.ingest_worker.abort();
                if let Some(dt) = rt.discovery_task {
                    dt.abort();
                }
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
        if (packet.len() <= BITCHAT_MAX_FRAME_BYTES && packet.starts_with(b"BCM1"))
            || (packet.len() <= 2048
                && packet.first() == Some(&1)
                && !packet.starts_with(b"RCM1")
                && BitchatWirePacket::decode(packet).is_ok())
        {
            for p in &peers {
                let _ = socket.send_to(packet, p).await;
            }
            return;
        }
        let seq = self.mesh.next_seq();
        if let Ok(frames) =
            MeshSubsystem::fragment_gatt_packet(packet, seq, DEFAULT_GATT_MTU_PAYLOAD)
        {
            for (idx, frame) in frames.iter().enumerate() {
                for p in &peers {
                    let _ = socket.send_to(frame, p).await;
                }
                if idx % 16 == 15 {
                    tokio::time::sleep(std::time::Duration::from_millis(1)).await;
                }
            }
        }
    }

    /// Entry point for BOTH local UDP mesh frames AND mobile BLE GATT characteristic writes!
    pub async fn ingest_mesh_frame(
        self: &Arc<Self>,
        account_id: &str,
        source_tag: u16,
        frame: &[u8],
    ) -> Result<(), EngineError> {
        let Some(complete_packet) = self.mesh.push_gatt_frame(source_tag, frame)? else {
            return Ok(());
        };
        let acct = self.store.get_account(account_id)?;
        let tx_guard = self.mesh_tx_lock.lock().await;
        let outcome = self
            .mesh
            .ingest_packet(&self.store, account_id, &complete_packet)?;
        match outcome {
            MeshIngestOutcome::PeerDiscovered {
                peer,
                identity_changed,
                relay_frames,
            } => {
                for pkt in relay_frames {
                    self.broadcast_mesh_udp(account_id, &pkt).await;
                }
                if !identity_changed
                    && peer.plane == "relaymesh"
                    && let Ok(couriers) = self.store.take_courier_payloads(account_id, "relaymesh")
                    && !couriers.is_empty()
                {
                    for (_, _, c_pkt) in couriers {
                        let seq = self.mesh.next_seq();
                        if let Ok(gatt_chunks) = MeshSubsystem::fragment_gatt_packet(
                            &c_pkt,
                            seq,
                            DEFAULT_GATT_MTU_PAYLOAD,
                        ) {
                            self.mesh.enqueue_outbound_gatt_frames(&gatt_chunks);
                        }
                        self.broadcast_mesh_udp(account_id, &c_pkt).await;
                    }
                }
                drop(tx_guard);
                self.events.emit(
                    account_id,
                    acct.session_generation,
                    "peerChanged",
                    json!({"peer": &peer, "identity_changed": identity_changed}),
                );
                self.events.emit(
                    account_id,
                    acct.session_generation,
                    "peerDiscovered",
                    json!({"peer": &peer}),
                );
                if identity_changed {
                    self.events.emit(
                        account_id,
                        acct.session_generation,
                        "identityChanged",
                        json!({"peer": &peer, "quarantined": true}),
                    );
                }
            }
            MeshIngestOutcome::HandshakeProgress {
                peer_fingerprint,
                outbound_frames,
            } => {
                for pkt in outbound_frames {
                    self.broadcast_mesh_udp(account_id, &pkt).await;
                }
                drop(tx_guard);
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
                drop(tx_guard);
                if let Some(sig) = message
                    .decrypted_body
                    .as_deref()
                    .and_then(try_parse_call_signal)
                {
                    self.process_inbound_call_signal(
                        account_id,
                        acct.session_generation,
                        &message.conversation_id,
                        &message.sender_external_id,
                        &sig,
                    )
                    .await;
                    return Ok(());
                }
                self.events.emit(
                    account_id,
                    acct.session_generation,
                    "timelineChanged",
                    json!({"conversation_id": message.conversation_id, "message": message}),
                );
            }
            MeshIngestOutcome::MutationApplied {
                message,
                relay_frames,
            } => {
                for pkt in relay_frames {
                    self.broadcast_mesh_udp(account_id, &pkt).await;
                }
                drop(tx_guard);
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
                kind,
            } => {
                drop(tx_guard);
                self.events.emit(
                    account_id,
                    acct.session_generation,
                    "operationChanged",
                    json!({"message_id": &message_id, "peer": &peer_fingerprint, "state": &kind}),
                );
                self.events.emit(
                    account_id,
                    acct.session_generation,
                    "deliveryUpdated",
                    json!({"message_id": &message_id, "peer": &peer_fingerprint, "state": &kind}),
                );
                if let Ok(updated) = self.store.get_message(account_id, &message_id) {
                    self.events.emit(
                        account_id,
                        acct.session_generation,
                        "timelineChanged",
                        json!({"conversation_id": updated.conversation_id, "message": updated}),
                    );
                }
            }
            MeshIngestOutcome::CallFrameReceived {
                call_id,
                sender_fingerprint,
                cipher_b64,
                relay_frames,
            } => {
                for pkt in relay_frames {
                    self.broadcast_mesh_udp(account_id, &pkt).await;
                }
                drop(tx_guard);
                if self.calls.call_belongs_to_account(&call_id, account_id)
                    && let Ok(plain) = self.calls.decrypt_media_frame(&call_id, &cipher_b64)
                {
                    let plain_z = zeroize::Zeroizing::new(plain);
                    let decoded = if self.calls.mesh_adpcm(&call_id) && plain_z.starts_with(b"RA1")
                    {
                        let Some(pcm) = crate::media::unpack_voice_frame(&plain_z) else {
                            return Ok(());
                        };
                        zeroize::Zeroizing::new(pcm)
                    } else {
                        plain_z
                    };
                    self.events.emit(
                        account_id,
                        acct.session_generation,
                        "callMediaFrame",
                        json!({
                            "call_id": call_id,
                            "sender_fingerprint": sender_fingerprint,
                            "frame_b64": BASE64_STD.encode(decoded.as_slice()),
                        }),
                    );
                }
            }
            MeshIngestOutcome::CallSignalReceived {
                conversation_id,
                sender_fingerprint,
                signal_text,
                relay_frames,
            } => {
                for pkt in relay_frames {
                    self.broadcast_mesh_udp(account_id, &pkt).await;
                }
                drop(tx_guard);
                if let Some(sig) = try_parse_call_signal(&signal_text) {
                    self.process_inbound_call_signal(
                        account_id,
                        acct.session_generation,
                        &conversation_id,
                        &sender_fingerprint,
                        &sig,
                    )
                    .await;
                }
            }
            MeshIngestOutcome::ForwardedOnly { relay_frames } => {
                for pkt in relay_frames {
                    self.broadcast_mesh_udp(account_id, &pkt).await;
                }
                drop(tx_guard);
            }
            MeshIngestOutcome::DuplicateOrIgnored => {
                drop(tx_guard);
            }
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

    pub async fn send_call_mesh_frame(
        self: &Arc<Self>,
        account_id: &str,
        call_id: &str,
        pcm_or_opus_frame: &[u8],
    ) -> Result<usize, EngineError> {
        if !self.calls.call_belongs_to_account(call_id, account_id) {
            return Err(EngineError::InvalidRequest);
        }
        let call = self.calls.get_call(call_id)?;
        let conv = self
            .store
            .get_conversation(account_id, &call.conversation_id)?;
        if conv.plane != "relaymesh" {
            return Err(EngineError::InvalidRequest);
        }
        let target_fp = normalize_relaymesh_target_fp(&self.store, account_id, &conv.external_id)?;
        let cipher_b64 = self.calls.encrypt_media_frame(call_id, pcm_or_opus_frame)?;
        let tx_guard = self.mesh_tx_lock.lock().await;
        let (binary_pkt, gatt_frames) = self.mesh.build_encrypted_call_frame(
            &self.store,
            account_id,
            &target_fp,
            call_id,
            &cipher_b64,
        )?;
        let count = gatt_frames.len();
        self.broadcast_mesh_udp(account_id, &binary_pkt).await;
        drop(tx_guard);
        Ok(count)
    }

    // === Calls & Auxiliary Services ===

    async fn get_connected_nostr(
        &self,
        account_id: &str,
    ) -> Option<(Client, crate::nostr_ext::AccountNostrSigner)> {
        let map = self.nostr_runtimes.read().await;
        map.get(account_id)
            .map(|existing| (existing.client.clone(), existing.signer.clone()))
    }

    async fn prewarm_nostr_for_conversation(
        self: &Arc<Self>,
        account_id: &str,
        conversation_id: &str,
    ) {
        if let Ok(conv) = self.store.get_conversation(account_id, conversation_id)
            && matches!(conv.plane.as_str(), "nostr" | "marmot")
            && let Ok(endpoints) = self.store.get_endpoints(account_id)
            && !endpoints.relays.is_empty()
        {
            let _ = self.ensure_nostr_connected(account_id, &endpoints).await;
        }
    }

    async fn send_call_signal_to_conversation(
        self: &Arc<Self>,
        account_id: &str,
        conversation_id: &str,
        signal: &CallSignalPayload,
    ) {
        let Ok(acct) = self.store.get_account(account_id) else {
            return;
        };
        let Ok(conv) = self.store.get_conversation(account_id, conversation_id) else {
            return;
        };
        let mut signal = signal.clone();
        if conv.plane == "relaymesh" {
            signal.sender_pubkey.clone_from(&acct.mesh_fingerprint);
        }
        let Ok(sig_json) = serde_json::to_string(&signal) else {
            return;
        };
        let encoded = format!("__relaychat_call_signal_v1__:{sig_json}");
        let endpoints = self.store.get_endpoints(account_id).unwrap_or_default();

        match (conv.plane.as_str(), conv.crypto_suite.as_str()) {
            ("nostr", "nip17") if !endpoints.relays.is_empty() => {
                if let Some(ref my_hex) = acct.nostr_public_key
                    && let Some((client, keys)) = self.get_connected_nostr(account_id).await
                    && let (Ok(my_pk), Ok(peer_pk)) = (
                        PublicKey::from_hex(my_hex),
                        PublicKey::from_hex(&conv.external_id),
                    )
                {
                    let rumor = EventBuilder::new(Kind::PrivateDirectMessage, encoded)
                        .tag(Tag::public_key(peer_pk))
                        .finalize_unsigned(my_pk);
                    let peer_dm = self
                        .discover_recipient_dm_relays(account_id, &client, peer_pk, &endpoints)
                        .await;
                    if let Ok(wrap) = keys.wrap_nip59_gift(peer_pk, rumor.clone()).await {
                        let _ = send_event_to_relays_or_all(&client, &peer_dm, &wrap).await;
                    }
                    // Multi-device sync: notify sibling devices when call is answered/rejected/ended.
                    if peer_pk != my_pk
                        && matches!(signal.action.as_str(), "accept" | "reject" | "hangup")
                        && let Ok(self_wrap) = keys.wrap_nip59_gift(my_pk, rumor).await
                    {
                        let _ =
                            send_event_to_relays_or_all(&client, &endpoints.dm_relays, &self_wrap)
                                .await;
                    }
                }
            }
            ("marmot", "marmot") if !endpoints.relays.is_empty() => {
                if let Some(ref my_hex) = acct.nostr_public_key {
                    let payload = MarmotApplicationPayload {
                        client_id: format!("call-sig-{}", Uuid::new_v4()),
                        kind: "call_signal".into(),
                        text: encoded,
                        reply_to: None,
                        target_id: None,
                        attachment: None,
                        expires_at_ms: None,
                        created_at_ms: now_ms(),
                    };
                    if let Ok((routing_id, cipher_b64, _)) = self.mls.encrypt_group_application(
                        &self.store,
                        account_id,
                        my_hex,
                        conversation_id,
                        &payload,
                    ) && let Some((client, _)) = self.get_connected_nostr(account_id).await
                    {
                        let _ = publish_marmot_group_frame(&client, &routing_id, cipher_b64).await;
                    }
                }
            }
            ("relaymesh", "noise") => {
                let _tx_guard = self.mesh_tx_lock.lock().await;
                if let Ok(packets) = self.mesh.send_private_mutation(
                    &self.store,
                    account_id,
                    &conv.external_id,
                    "call_signal",
                    &signal.call_id,
                    &encoded,
                ) {
                    for pkt in &packets {
                        self.broadcast_mesh_udp(account_id, pkt).await;
                    }
                }
            }
            _ => {}
        }
    }

    async fn process_inbound_call_signal(
        self: &Arc<Self>,
        account_id: &str,
        session_generation: u64,
        conversation_id: &str,
        authenticated_sender: &str,
        signal: &CallSignalPayload,
    ) {
        let sender = authenticated_sender.trim();
        if sender.is_empty() {
            return;
        }
        let claimed = signal.sender_pubkey.trim();
        if !claimed.is_empty() && !claimed.eq_ignore_ascii_case(sender) {
            return;
        }
        let Ok(acct) = self.store.get_account(account_id) else {
            return;
        };
        let is_self_device = acct
            .nostr_public_key
            .as_deref()
            .is_some_and(|pk| pk.eq_ignore_ascii_case(sender))
            || acct.mesh_fingerprint.eq_ignore_ascii_case(sender);

        if is_self_device {
            match signal.action.as_str() {
                "accept" => {
                    if let Some(view) = self.calls.dismiss_answered_elsewhere(
                        account_id,
                        &signal.call_id,
                        conversation_id,
                    ) {
                        self.events.emit(
                            account_id,
                            session_generation,
                            "callState",
                            json!({"call": &view, "action": "answered_elsewhere", "sender": sender}),
                        );
                        self.events.emit(
                            account_id,
                            session_generation,
                            "callStateChanged",
                            json!({"call": &view, "action": "answered_elsewhere", "sender": sender}),
                        );
                    }
                }
                "reject" | "hangup" => {
                    if self.calls.get_call(&signal.call_id).is_ok()
                        && let Ok(view) = self.calls.ingest_call_signal_for_account(
                            Some(account_id),
                            signal,
                            Some(conversation_id),
                        )
                    {
                        self.events.emit(
                            account_id,
                            session_generation,
                            "callState",
                            json!({"call": &view, "action": &signal.action, "sender": sender}),
                        );
                        self.events.emit(
                            account_id,
                            session_generation,
                            "callStateChanged",
                            json!({"call": &view, "action": &signal.action, "sender": sender}),
                        );
                    }
                }
                _ => {}
            }
            return;
        }

        if let Ok(peers) = self.store.list_peers(account_id, None)
            && peers.iter().any(|p| {
                (p.external_id.eq_ignore_ascii_case(sender)
                    || p.peer_id == sender
                    || p.fingerprint
                        .as_deref()
                        .is_some_and(|fp| fp.eq_ignore_ascii_case(sender)))
                    && p.trust == "blocked"
            })
        {
            return;
        }
        let conv_opt = self
            .store
            .get_conversation(account_id, conversation_id)
            .ok();
        // Block unsolicited CallKit / Telecom ringing from unverified strangers in direct chats (Round-3 #4).
        if signal.action == "invite"
            && let Some(ref conv) = conv_opt
            && conv.kind == "direct"
        {
            let is_self = acct
                .nostr_public_key
                .as_deref()
                .is_some_and(|pk| pk.eq_ignore_ascii_case(sender))
                || acct.mesh_fingerprint.eq_ignore_ascii_case(sender);
            if !is_self {
                let dm_policy = self
                    .store
                    .get_setting(account_id, "privacy.dm_policy")
                    .ok()
                    .flatten()
                    .unwrap_or_else(|| "requests".to_owned());
                if dm_policy != "everyone"
                    && !self
                        .store
                        .is_peer_accepted_contact(account_id, &conv.plane, sender)
                {
                    return;
                }
            }
        }
        if let Some(ref conv) = conv_opt
            && let Ok(participants) = self.store.list_participants(account_id, conversation_id)
        {
            let authorized = conv.external_id.eq_ignore_ascii_case(sender)
                || participants
                    .iter()
                    .any(|p| p.membership == "join" && p.external_id.eq_ignore_ascii_case(sender));
            if !authorized {
                return;
            }
        }
        // In group calls, a single invitee rejecting/busy or a non-owner hangup must not
        // terminate the ongoing group call for all remaining members.
        if conv_opt.as_ref().is_some_and(|c| c.kind == "group") {
            if matches!(signal.action.as_str(), "reject" | "busy") {
                return;
            }
            if signal.action == "hangup"
                && let Some(owner_pk) = self.calls.call_owner_pubkey(&signal.call_id)
                && !sender.eq_ignore_ascii_case(&owner_pk)
            {
                return;
            }
        }
        let had_existing = self.calls.get_call(&signal.call_id).is_ok();
        let Ok(view) = self.calls.ingest_call_signal_for_account(
            Some(account_id),
            signal,
            Some(conversation_id),
        ) else {
            return;
        };
        if signal.action == "invite" && (had_existing || view.state == "ended") {
            return;
        }
        self.events.emit(
            account_id,
            session_generation,
            "callState",
            json!({"call": &view, "action": &signal.action, "sender": sender}),
        );
        self.events.emit(
            account_id,
            session_generation,
            "callStateChanged",
            json!({"call": &view, "action": &signal.action, "sender": sender}),
        );
        if signal.action == "invite" && matches!(view.state.as_str(), "busy" | "ringing") {
            let me = acct.nostr_public_key.unwrap_or(acct.mesh_fingerprint);
            let auto_action = if view.state == "busy" {
                "busy"
            } else {
                "ringing"
            };
            let reply = CallSignalPayload {
                mesh_adpcm: true,
                relaychat_call_signal: 1,
                action: auto_action.into(),
                call_id: signal.call_id.clone(),
                conversation_id: conversation_id.to_owned(),
                video: signal.video,
                sfu_url: None,
                invitation_capability: None,
                media_secret_b64: None,
                revision: view.revision,
                key_epoch: view.key_epoch,
                sender_pubkey: me,
            };
            self.send_call_signal_to_conversation(account_id, conversation_id, &reply)
                .await;
        }
    }

    pub async fn start_call(
        self: &Arc<Self>,
        account_id: &str,
        conversation_id: &str,
        video: bool,
    ) -> Result<CallSessionViewDto, EngineError> {
        let acct = self.store.get_account(account_id)?;
        let conv = self.store.get_conversation(account_id, conversation_id)?;
        if conv.kind == "direct"
            && self
                .store
                .is_peer_blocked(account_id, &conv.plane, &conv.external_id)
        {
            return Err(EngineError::InvalidRecipient);
        }
        self.prewarm_nostr_for_conversation(account_id, conversation_id)
            .await;
        let view = self
            .calls
            .start_call(&self.store, account_id, conversation_id, video)
            .await?;
        let sender = acct
            .nostr_public_key
            .clone()
            .unwrap_or_else(|| acct.mesh_fingerprint.clone());
        if let Ok(sig) = self
            .calls
            .build_call_signal(&view.call_id, "invite", &sender)
        {
            self.send_call_signal_to_conversation(account_id, conversation_id, &sig)
                .await;
        }
        self.events.emit(
            account_id,
            acct.session_generation,
            "callState",
            json!({"call": &view}),
        );
        self.events.emit(
            account_id,
            acct.session_generation,
            "callStateChanged",
            json!({"call": &view}),
        );
        Ok(view)
    }

    pub async fn join_call(
        self: &Arc<Self>,
        account_id: &str,
        call_id: &str,
        conversation_id: &str,
        invitation_capability: Option<&str>,
    ) -> Result<CallSessionViewDto, EngineError> {
        let acct = self.store.get_account(account_id)?;
        self.prewarm_nostr_for_conversation(account_id, conversation_id)
            .await;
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
        let sender = acct
            .nostr_public_key
            .clone()
            .unwrap_or_else(|| acct.mesh_fingerprint.clone());
        if let Ok(sig) = self.calls.build_call_signal(call_id, "accept", &sender) {
            self.send_call_signal_to_conversation(account_id, conversation_id, &sig)
                .await;
        }
        self.events.emit(
            account_id,
            acct.session_generation,
            "callState",
            json!({"call": &view}),
        );
        self.events.emit(
            account_id,
            acct.session_generation,
            "callStateChanged",
            json!({"call": &view}),
        );
        Ok(view)
    }

    pub async fn reject_call(
        self: &Arc<Self>,
        account_id: &str,
        call_id: &str,
        busy: bool,
    ) -> Result<CallSessionViewDto, EngineError> {
        let acct = self.store.get_account(account_id)?;
        if !self.calls.call_belongs_to_account(call_id, account_id) {
            return Err(EngineError::InvalidRequest);
        }
        let sender = acct
            .nostr_public_key
            .clone()
            .unwrap_or_else(|| acct.mesh_fingerprint.clone());
        let sig_opt = self
            .calls
            .build_call_signal(call_id, if busy { "busy" } else { "reject" }, &sender)
            .ok();
        let view = self.calls.reject_or_busy_call(call_id, busy)?;
        if let Some(sig) = sig_opt {
            self.send_call_signal_to_conversation(account_id, &view.conversation_id, &sig)
                .await;
        }
        self.events.emit(
            account_id,
            acct.session_generation,
            "callState",
            json!({"call": &view}),
        );
        self.events.emit(
            account_id,
            acct.session_generation,
            "callStateChanged",
            json!({"call": &view}),
        );
        Ok(view)
    }

    pub async fn update_call_membership(
        self: &Arc<Self>,
        account_id: &str,
        call_id: &str,
        add_participants: &[String],
        remove_participants: &[String],
    ) -> Result<CallSessionViewDto, EngineError> {
        let acct = self.store.get_account(account_id)?;
        let view = self
            .calls
            .update_call_membership(
                &self.store,
                account_id,
                call_id,
                add_participants,
                remove_participants,
            )
            .await?;
        let sender = acct
            .nostr_public_key
            .clone()
            .unwrap_or_else(|| acct.mesh_fingerprint.clone());
        if let Ok(sig) = self.calls.build_call_signal(call_id, "rekey", &sender) {
            self.send_call_signal_to_conversation(account_id, &view.conversation_id, &sig)
                .await;
        }
        self.events.emit(
            account_id,
            acct.session_generation,
            "callState",
            json!({"call": &view}),
        );
        self.events.emit(
            account_id,
            acct.session_generation,
            "callStateChanged",
            json!({"call": &view}),
        );
        Ok(view)
    }

    pub async fn end_call(
        self: &Arc<Self>,
        account_id: &str,
        call_id: &str,
        end_for_all: bool,
    ) -> Result<CallSessionViewDto, EngineError> {
        let acct = self.store.get_account(account_id)?;
        if !self.calls.call_belongs_to_account(call_id, account_id) {
            return Err(EngineError::InvalidRequest);
        }
        let sender = acct
            .nostr_public_key
            .clone()
            .unwrap_or_else(|| acct.mesh_fingerprint.clone());
        let sig_opt = self
            .calls
            .build_call_signal(call_id, "hangup", &sender)
            .ok();
        let view = self
            .calls
            .end_or_leave_call(&self.store, account_id, call_id, end_for_all)
            .await?;
        let is_group_conv = self
            .store
            .get_conversation(account_id, &view.conversation_id)
            .is_ok_and(|c| c.kind == "group");
        if (end_for_all || !is_group_conv)
            && let Some(sig) = sig_opt
        {
            self.send_call_signal_to_conversation(account_id, &view.conversation_id, &sig)
                .await;
        }
        self.events.emit(
            account_id,
            acct.session_generation,
            "callState",
            json!({"call": &view}),
        );
        self.events.emit(
            account_id,
            acct.session_generation,
            "callStateChanged",
            json!({"call": &view}),
        );
        Ok(view)
    }

    // === NIP-00 / NIP-02 / NIP-05 / NIP-65 / NIP-46 & Device Pairing & Auxiliary API ===

    pub async fn publish_profile(
        self: &Arc<Self>,
        account_id: &str,
        profile: &ProfileMetadataDto,
    ) -> Result<Value, EngineError> {
        let clean_profile = crate::nostr_ext::sanitize_profile_metadata(profile)?;
        if let Some(name) = clean_profile
            .display_name
            .as_deref()
            .or(clean_profile.name.as_deref())
            && !name.trim().is_empty()
        {
            let _ = self.store.update_account_display_name(account_id, name);
        }
        let endpoints = self.store.get_endpoints(account_id)?;
        let secrets = self.store.load_account_secrets(account_id)?;
        if endpoints.relays.is_empty() {
            let _ = self.store.put_setting(
                account_id,
                "nostr.profile",
                &serde_json::to_string(&clean_profile).unwrap_or_default(),
            );
            return Ok(json!({"state": "queued_local", "profile": clean_profile}));
        }
        let (client, signer) = self.ensure_nostr_connected(account_id, &endpoints).await?;
        let content =
            serde_json::to_string(&clean_profile).map_err(|_| EngineError::InvalidRequest)?;
        let ev = signer
            .sign_builder(EventBuilder::new(Kind::Metadata, content))
            .await?;
        let out = client
            .send_event(&ev)
            .await
            .map_err(|_| EngineError::RelayRejected)?;
        if out.success.is_empty() {
            return Err(EngineError::RelayRejected);
        }
        let state = if secrets.nostr_secret_hex.is_some() {
            "published"
        } else {
            "published_nip46"
        };
        Ok(json!({"state": state, "event_id": ev.id.to_hex(), "profile": clean_profile}))
    }

    pub async fn fetch_profile(
        self: &Arc<Self>,
        account_id: &str,
        pubkey_or_npub: &str,
    ) -> Result<ProfileMetadataDto, EngineError> {
        let target_pk = parse_peer(pubkey_or_npub)?;
        let endpoints = self.store.get_endpoints(account_id)?;
        let (client, _) = self.ensure_nostr_connected(account_id, &endpoints).await?;
        let events = client
            .fetch_events(
                Filter::new()
                    .author(target_pk)
                    .kind(Kind::Metadata)
                    .limit(5),
            )
            .timeout(Duration::from_secs(4))
            .await
            .map_err(|_| EngineError::RelayRejected)?;
        let max_ts = Timestamp::now().as_secs().saturating_add(600);
        let latest = events
            .into_iter()
            .filter(|e| {
                e.pubkey == target_pk
                    && e.kind == Kind::Metadata
                    && e.created_at.as_secs() <= max_ts
                    && e.verify().is_ok()
            })
            .max_by_key(|e| (e.created_at, e.id))
            .ok_or(EngineError::InvalidRecipient)?;
        let profile = parse_kind0_metadata_event(&latest)?;
        let display = profile.display_name.as_deref().or(profile.name.as_deref());
        let _ = self.store.upsert_peer(
            account_id,
            "nostr",
            &target_pk.to_hex(),
            None,
            display,
            None,
        );
        Ok(profile)
    }

    pub async fn publish_contacts(
        self: &Arc<Self>,
        account_id: &str,
    ) -> Result<Value, EngineError> {
        let acct = self.store.get_account(account_id)?;
        let my_pk = acct.nostr_public_key.as_deref().unwrap_or("");
        let peers = self.store.list_peers(account_id, Some("nostr"))?;
        let contacts: Vec<ContactEntryDto> = peers
            .into_iter()
            .filter(|p| p.trust != "blocked" && p.external_id != my_pk)
            .map(|p| ContactEntryDto {
                pubkey: p.external_id,
                relay_url: None,
                petname: p.name,
            })
            .collect();
        let endpoints = self.store.get_endpoints(account_id)?;
        let (client, signer) = self.ensure_nostr_connected(account_id, &endpoints).await?;
        let mut tags = Vec::with_capacity(contacts.len());
        for c in &contacts {
            let pk = PublicKey::from_hex(c.pubkey.trim())
                .or_else(|_| PublicKey::from_bech32(c.pubkey.trim()))
                .map_err(|_| EngineError::InvalidRecipient)?;
            let mut raw = vec!["p".to_owned(), pk.to_hex()];
            if c.relay_url.is_some() || c.petname.is_some() {
                raw.push(c.relay_url.clone().unwrap_or_default());
            }
            if let Some(ref pet) = c.petname {
                raw.push(pet.clone());
            }
            tags.push(Tag::parse(raw).map_err(|_| EngineError::InvalidRequest)?);
        }
        let ev = signer
            .sign_builder(EventBuilder::new(Kind::ContactList, "").tags(tags))
            .await?;
        let out = client
            .send_event(&ev)
            .await
            .map_err(|_| EngineError::RelayRejected)?;
        if out.success.is_empty() {
            return Err(EngineError::RelayRejected);
        }
        Ok(json!({"event_id": ev.id.to_hex(), "count": contacts.len()}))
    }

    pub async fn sync_contacts(
        self: &Arc<Self>,
        account_id: &str,
    ) -> Result<Vec<PeerView>, EngineError> {
        let acct = self.store.get_account(account_id)?;
        let my_hex = acct.nostr_public_key.ok_or(EngineError::InvalidRequest)?;
        let my_pk = PublicKey::from_hex(&my_hex).map_err(|_| EngineError::CryptoFailure)?;
        let endpoints = self.store.get_endpoints(account_id)?;
        let (client, _) = self.ensure_nostr_connected(account_id, &endpoints).await?;
        let events = client
            .fetch_events(Filter::new().author(my_pk).kind(Kind::ContactList).limit(5))
            .timeout(Duration::from_secs(4))
            .await
            .map_err(|_| EngineError::RelayRejected)?;
        let max_ts = Timestamp::now().as_secs().saturating_add(600);
        if let Some(latest) = events
            .into_iter()
            .filter(|e| {
                e.pubkey == my_pk
                    && e.kind == Kind::ContactList
                    && e.created_at.as_secs() <= max_ts
                    && e.verify().is_ok()
            })
            .max_by_key(|e| (e.created_at, e.id))
        {
            for entry in parse_kind3_contacts_event(&latest) {
                let _ = self.store.upsert_peer(
                    account_id,
                    "nostr",
                    &entry.pubkey,
                    None,
                    entry.petname.as_deref(),
                    None,
                );
            }
        }
        self.store.list_peers(account_id, Some("nostr"))
    }

    pub async fn resolve_nip05_identity(&self, identifier: &str) -> Result<Value, EngineError> {
        let v = verify_nip05_identifier(identifier, None, true).await?;
        Ok(json!(v))
    }

    pub async fn publish_nip65_relays(
        self: &Arc<Self>,
        account_id: &str,
        relays: &[RelayPolicyEntryDto],
    ) -> Result<Value, EngineError> {
        let deduped = crate::nostr_ext::normalize_and_dedup_nip65_entries(relays)?;
        if deduped.is_empty() {
            return Err(EngineError::InvalidRelay);
        }
        let endpoints = self.store.get_endpoints(account_id)?;
        let (client, signer) = self.ensure_nostr_connected(account_id, &endpoints).await?;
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
        let ev = signer
            .sign_builder(EventBuilder::new(Kind::Custom(10002), "").tags(tags))
            .await?;
        let out = client
            .send_event(&ev)
            .await
            .map_err(|_| EngineError::RelayRejected)?;
        if out.success.is_empty() {
            return Err(EngineError::RelayRejected);
        }
        Ok(json!({"event_id": ev.id.to_hex()}))
    }

    pub async fn fetch_nip65_relays(
        self: &Arc<Self>,
        account_id: &str,
        pubkey_or_npub: &str,
    ) -> Result<Vec<RelayPolicyEntryDto>, EngineError> {
        let pk = parse_peer(pubkey_or_npub)?;
        let endpoints = self.store.get_endpoints(account_id)?;
        let (client, _) = self.ensure_nostr_connected(account_id, &endpoints).await?;
        let events = client
            .fetch_events(Filter::new().author(pk).kind(Kind::Custom(10002)).limit(5))
            .timeout(Duration::from_secs(4))
            .await
            .map_err(|_| EngineError::RelayRejected)?;
        let max_ts = Timestamp::now().as_secs().saturating_add(600);
        let latest = events
            .into_iter()
            .filter(|e| {
                e.pubkey == pk
                    && e.kind == Kind::Custom(10002)
                    && e.created_at.as_secs() <= max_ts
                    && e.verify().is_ok()
            })
            .max_by_key(|e| (e.created_at, e.id))
            .ok_or(EngineError::InvalidRecipient)?;
        Ok(parse_kind10002_relay_list_event(&latest))
    }

    pub fn export_device_pairing(
        &self,
        account_id: &str,
        include_account_keys: bool,
        current_pin: Option<&str>,
        passphrase: Option<&str>,
    ) -> Result<Value, EngineError> {
        // Require Vault PIN re-authentication before exporting raw account keys (Alert #8).
        if include_account_keys && self.store.has_account_pin(account_id) {
            self.store
                .verify_pin_for_sensitive_action(account_id, current_pin)?;
        }
        let (token, pairing_code) = self.mls.export_device_pairing_bundle_v2(
            &self.store,
            account_id,
            include_account_keys,
            passphrase,
        )?;
        Ok(json!({
            "pairing_token": token,
            "pairing_code": &*pairing_code,
        }))
    }

    pub async fn accept_device_pairing(
        self: &Arc<Self>,
        existing_account_id: Option<&str>,
        pairing_token: &str,
        passphrase: &str,
    ) -> Result<Value, EngineError> {
        let res = self.mls.accept_device_pairing_bundle_v2(
            &self.store,
            existing_account_id,
            pairing_token,
            passphrase,
        )?;
        if existing_account_id.is_none()
            && let Some(aid) = res.get("account_id").and_then(|v| v.as_str())
        {
            let _ = self.activate_account(aid).await;
        }
        Ok(res)
    }

    pub async fn aux_refresh_session(&self, account_id: &str) -> Result<Value, EngineError> {
        aux_refresh_session(&self.store, account_id).await
    }

    pub async fn aux_revoke_current_session(&self, account_id: &str) -> Result<Value, EngineError> {
        aux_revoke_current_session(&self.store, account_id).await?;
        Ok(json!({"revoked": true}))
    }

    pub async fn aux_list_devices(&self, account_id: &str) -> Result<Value, EngineError> {
        aux_list_devices(&self.store, account_id).await
    }

    pub async fn aux_rename_device(
        &self,
        account_id: &str,
        device_id: &str,
        label: &str,
        expected_revision: u64,
    ) -> Result<Value, EngineError> {
        aux_rename_device(&self.store, account_id, device_id, label, expected_revision).await
    }

    pub async fn aux_revoke_device(
        &self,
        account_id: &str,
        device_id: &str,
    ) -> Result<Value, EngineError> {
        aux_revoke_device(&self.store, account_id, device_id).await?;
        Ok(json!({"revoked": true, "device_id": device_id}))
    }

    pub async fn aux_upsert_push(
        &self,
        account_id: &str,
        device_id: &str,
        platform: &str,
        token: &str,
    ) -> Result<Value, EngineError> {
        let endpoints = self.store.get_endpoints(account_id).unwrap_or_default();
        aux_upsert_push_registration(
            &self.store,
            account_id,
            (!device_id.trim().is_empty()).then_some(device_id),
            platform,
            token,
            true,
            &endpoints.relays,
        )
        .await
    }

    pub async fn aux_delete_push(
        &self,
        account_id: &str,
        device_id: &str,
    ) -> Result<Value, EngineError> {
        aux_delete_push_registration(
            &self.store,
            account_id,
            (!device_id.trim().is_empty()).then_some(device_id),
        )
        .await?;
        Ok(json!({"deleted": true, "device_id": device_id}))
    }

    pub async fn aux_get_preferences(&self, account_id: &str) -> Result<Value, EngineError> {
        aux_get_preferences(&self.store, account_id).await
    }

    pub async fn aux_put_preferences(
        &self,
        account_id: &str,
        expected_revision: u64,
        preferences: &Value,
    ) -> Result<Value, EngineError> {
        aux_put_preferences(&self.store, account_id, expected_revision, preferences).await
    }

    pub async fn aux_submit_diagnostics(
        &self,
        account_id: &str,
        summary: &str,
        entries: &[String],
    ) -> Result<Value, EngineError> {
        aux_submit_diagnostics(
            &self.store,
            account_id,
            concat!("v", env!("CARGO_PKG_VERSION")),
            std::env::consts::OS,
            summary,
            &json!({"entries": entries}),
        )
        .await
    }

    pub async fn aux_wake_push(
        &self,
        account_id: &str,
        recipients: &[String],
        reason: Option<&str>,
    ) -> Result<Value, EngineError> {
        crate::aux_client::aux_trigger_wake_push(&self.store, account_id, recipients, reason).await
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
        let active_calls = self.calls.list_active_calls_for_account(account_id);
        let configured_total = {
            let mut set = std::collections::HashSet::new();
            for r in endpoints.relays.iter().chain(endpoints.dm_relays.iter()) {
                let t = r.trim();
                if !t.is_empty() {
                    set.insert(t);
                }
            }
            set.len()
        };
        let (connected_relays, total_relays, relay_status) = {
            let maybe_client = {
                let map = self.nostr_runtimes.read().await;
                map.get(account_id).map(|rt| rt.client.clone())
            };
            if let Some(client) = maybe_client {
                let relays = client.relays().await;
                let total = relays.len().max(configured_total);
                let connected = relays
                    .values()
                    .filter(|r| matches!(r.status(), RelayStatus::Connected))
                    .count();
                let status = if connected > 0 {
                    "connected"
                } else if total > 0 {
                    "connecting"
                } else {
                    "offline"
                };
                (connected, total, status)
            } else if acct.kind == "local" || configured_total == 0 {
                (0, 0, "offline")
            } else {
                (0, configured_total, "connecting")
            }
        };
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
            "relay_health": {
                "connected": connected_relays,
                "total": total_relays,
                "status": relay_status,
            },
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

    pub fn set_conversation_pinned(
        &self,
        account_id: &str,
        conversation_id: &str,
        pinned: bool,
    ) -> Result<ConversationView, EngineError> {
        let acct = self.store.get_account(account_id)?;
        let conv = self
            .store
            .set_conversation_pinned(account_id, conversation_id, pinned)?;
        self.events.emit(
            account_id,
            acct.session_generation,
            "timelineChanged",
            json!({"conversation_id": conversation_id, "pinned": pinned}),
        );
        Ok(conv)
    }

    pub fn set_conversation_muted(
        &self,
        account_id: &str,
        conversation_id: &str,
        muted: bool,
    ) -> Result<ConversationView, EngineError> {
        let acct = self.store.get_account(account_id)?;
        let conv = self
            .store
            .set_conversation_muted(account_id, conversation_id, muted)?;
        self.events.emit(
            account_id,
            acct.session_generation,
            "timelineChanged",
            json!({"conversation_id": conversation_id, "muted": muted}),
        );
        Ok(conv)
    }

    pub async fn delete_conversation(
        self: &Arc<Self>,
        account_id: &str,
        conversation_id: &str,
    ) -> Result<(), EngineError> {
        let acct = self.store.get_account(account_id)?;
        let active_cids = self.calls.active_call_ids_for_conversation(conversation_id);
        for cid in active_cids {
            if self.calls.call_belongs_to_account(&cid, account_id) {
                let _ = self.end_call(account_id, &cid, false).await;
            }
        }
        if let Ok(Some((_, routing_id, _, _))) =
            self.store.get_mls_group_meta(account_id, conversation_id)
            && let Ok(mut map) = self.pending_marmot_frames.lock()
        {
            map.remove(&(account_id.to_owned(), routing_id));
        }
        self.store
            .delete_conversation(account_id, conversation_id)?;
        self.events.emit(
            account_id,
            acct.session_generation,
            "timelineChanged",
            json!({"conversation_id": conversation_id, "deleted": true}),
        );
        Ok(())
    }

    pub fn list_identity_bindings(
        &self,
        account_id: &str,
    ) -> Result<Vec<crate::store::IdentityBindingViewDto>, EngineError> {
        self.store.list_identity_bindings(account_id)
    }

    pub fn revoke_identity_binding(
        &self,
        account_id: &str,
        binding_id: &str,
    ) -> Result<bool, EngineError> {
        let acct = self.store.get_account(account_id)?;
        let revoked = self.store.revoke_identity_binding(account_id, binding_id)?;
        if revoked {
            self.events.emit(
                account_id,
                acct.session_generation,
                "capabilitiesChanged",
                json!({"revoked_binding_id": binding_id}),
            );
        }
        Ok(revoked)
    }

    /// Explicitly shares/forwards a decrypted message across planes ONLY after explicit user
    /// confirmation of the new audience/privacy boundary (`audience_confirmed == true`).
    pub async fn share_message_cross_plane(
        self: &Arc<Self>,
        account_id: &str,
        source_message_id: &str,
        target_conversation_id: &str,
        client_id: &str,
        audience_confirmed: bool,
    ) -> Result<OperationDto, EngineError> {
        if !audience_confirmed {
            return Err(EngineError::PermissionRequired);
        }
        let src_msg = self.store.get_message(account_id, source_message_id)?;
        if src_msg.content_state != "available"
            || src_msg.expires_at_ms.is_some_and(|exp| exp <= now_ms())
        {
            return Err(EngineError::InvalidRequest);
        }
        let body = src_msg
            .decrypted_body
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .ok_or(EngineError::EmptyMessage)?;
        if src_msg.conversation_id == target_conversation_id {
            return Err(EngineError::InvalidRequest);
        }
        let target_conv = self
            .store
            .get_conversation(account_id, target_conversation_id)?;
        let forwarded_text = if matches!(target_conv.plane.as_str(), "bitchat") {
            let max_body = 210usize;
            let mut clipped = body.to_owned();
            while clipped.len() > max_body {
                clipped.pop();
            }
            format!("[转发:{}] {}", src_msg.plane, clipped)
        } else {
            format!("[跨平面转发自 {}] {}", src_msg.plane, body)
        };
        self.send_text_in_conversation(
            account_id,
            target_conversation_id,
            client_id,
            &forwarded_text,
            None,
            None,
        )
        .await
    }

    fn resolve_wire_target(&self, account_id: &str, local_or_wire_id: &str) -> String {
        if let Ok(msg) = self.store.get_message(account_id, local_or_wire_id) {
            msg.provider_event_id
                .or(msg.client_id)
                .unwrap_or(msg.message_id)
        } else {
            local_or_wire_id.to_owned()
        }
    }

    async fn discover_recipient_dm_relays(
        &self,
        account_id: &str,
        client: &Client,
        peer_pk: PublicKey,
        endpoints: &crate::store::EndpointConfig,
    ) -> Vec<String> {
        let cache_key = format!("dm_relays:{}", peer_pk.to_hex());
        if let Ok(Some(cached_raw)) = self.store.get_setting(account_id, &cache_key)
            && let Ok(cached_val) = serde_json::from_str::<Value>(&cached_raw)
            && let Some(exp_ms) = cached_val.get("expires_at_ms").and_then(|n| n.as_u64())
            && exp_ms > now_ms()
            && let Some(arr) = cached_val.get("relays").and_then(|a| a.as_array())
        {
            let urls: Vec<String> = arr
                .iter()
                .filter_map(|v| v.as_str().map(str::to_owned))
                .collect();
            if !urls.is_empty() {
                for u in &urls {
                    let _ = client.add_relay(u).and_connect().await;
                }
                return urls;
            }
        }

        let allow_local = endpoints
            .relays
            .iter()
            .chain(endpoints.dm_relays.iter())
            .any(|r| {
                ::url::Url::parse(r.trim())
                    .ok()
                    .and_then(|u| u.host_str().map(crate::calls::is_loopback_http_host))
                    .unwrap_or(false)
            });

        let mut discovered = Vec::new();
        if let Ok(events) = client
            .fetch_events(
                Filter::new()
                    .author(peer_pk)
                    .kind(Kind::InboxRelays)
                    .limit(4),
            )
            .timeout(Duration::from_millis(650))
            .await
            && let Some(latest) = events
                .into_iter()
                .filter(|ev| {
                    ev.pubkey == peer_pk && ev.kind == Kind::InboxRelays && ev.verify().is_ok()
                })
                .max_by_key(|ev| (ev.created_at, ev.id))
        {
            for tag in latest.tags.iter() {
                let s = tag.as_slice();
                if s.len() >= 2 && (s[0] == "relay" || s[0] == "r") {
                    let candidate = s[1].trim();
                    if !discovered.iter().any(|u: &String| u == candidate)
                        && is_safe_discovered_relay_url(candidate, allow_local).await
                    {
                        discovered.push(candidate.to_owned());
                        if discovered.len() >= 5 {
                            break;
                        }
                    }
                }
            }
        }

        if !discovered.is_empty() {
            if client.relays().await.len() < 48 {
                for u in &discovered {
                    let _ = client.add_relay(u).and_connect().await;
                }
            }
            let _ = self.store.put_setting(
                account_id,
                &cache_key,
                &json!({
                    "relays": discovered,
                    "expires_at_ms": now_ms().saturating_add(600_000),
                })
                .to_string(),
            );
        }
        discovered
    }

    async fn replay_prepared_outbox_item(
        self: &Arc<Self>,
        account_id: &str,
        item: &crate::store::OutboxRecord,
        payload_val: &mut Value,
    ) -> Result<Option<OperationDto>, EngineError> {
        let Some(prepared_kind) = payload_val
            .get("prepared_kind")
            .and_then(|v| v.as_str())
            .map(str::to_owned)
        else {
            return Ok(None);
        };
        let endpoints = self.store.get_endpoints(account_id)?;
        if endpoints.relays.is_empty() {
            return Err(EngineError::RelayRejected);
        }
        let (client, _) = self.ensure_nostr_connected(account_id, &endpoints).await?;
        let message_id = payload_val
            .get("message_id")
            .and_then(|v| v.as_str())
            .map(str::to_owned);

        match prepared_kind.as_str() {
            "nip17_wraps" => {
                let rid = payload_val
                    .get("rumor_id")
                    .and_then(|v| v.as_str())
                    .ok_or(EngineError::InvalidRequest)?
                    .to_owned();
                let pw_json = payload_val
                    .get("peer_wrap_json")
                    .and_then(|v| v.as_str())
                    .ok_or(EngineError::InvalidRequest)?;
                let sw_json = payload_val
                    .get("self_wrap_json")
                    .and_then(|v| v.as_str())
                    .ok_or(EngineError::InvalidRequest)?;
                let pw = Event::from_json(pw_json).map_err(|_| EngineError::CryptoFailure)?;
                let sw = Event::from_json(sw_json).map_err(|_| EngineError::CryptoFailure)?;
                let mut peer_sent = payload_val
                    .get("peer_sent")
                    .and_then(|v| v.as_bool())
                    .unwrap_or(false);
                let mut self_sent = payload_val
                    .get("self_sent")
                    .and_then(|v| v.as_bool())
                    .unwrap_or(false);
                let peer_dm_relays = if let Some(pk_hex) =
                    payload_val.get("peer_pubkey").and_then(|v| v.as_str())
                    && let Ok(peer_pk) = PublicKey::from_hex(pk_hex)
                {
                    self.discover_recipient_dm_relays(account_id, &client, peer_pk, &endpoints)
                        .await
                } else {
                    Vec::new()
                };
                if !peer_sent
                    && send_event_to_relays_or_all(&client, &peer_dm_relays, &pw)
                        .await
                        .is_ok()
                {
                    peer_sent = true;
                }
                if peer_sent
                    && !self_sent
                    && send_event_to_relays_or_all(&client, &endpoints.dm_relays, &sw)
                        .await
                        .is_ok()
                {
                    self_sent = true;
                }
                if let Some(obj) = payload_val.as_object_mut() {
                    obj.insert("peer_sent".into(), json!(peer_sent));
                    obj.insert("self_sent".into(), json!(self_sent));
                }
                let _ = self.store.update_outbox_payload_json(
                    account_id,
                    &item.operation_id,
                    &payload_val.to_string(),
                    Some(&rid),
                );
                if peer_sent {
                    if let Some(ref mid) = message_id {
                        let _ = self.store.update_message_delivery(
                            account_id,
                            mid,
                            "accepted",
                            Some(&rid),
                        );
                    }
                    self.store.record_outbox_attempt(
                        account_id,
                        &item.operation_id,
                        "accepted",
                        "accepted",
                        Some(&rid),
                        None,
                    )?;
                    Ok(Some(OperationDto {
                        operation_id: item.operation_id.clone(),
                        client_id: item.client_id.clone(),
                        state: "accepted".into(),
                        message_id,
                        provider_event_id: Some(rid),
                    }))
                } else {
                    self.store.record_outbox_attempt(
                        account_id,
                        &item.operation_id,
                        "uncertain",
                        "uncertain",
                        Some(&rid),
                        Some("relay_rejected"),
                    )?;
                    Err(EngineError::RelayRejected)
                }
            }
            "signed_nostr" | "marmot_frame" => {
                let ev_json = payload_val
                    .get("signed_event_json")
                    .and_then(|v| v.as_str())
                    .ok_or(EngineError::InvalidRequest)?;
                let ev = Event::from_json(ev_json).map_err(|_| EngineError::CryptoFailure)?;
                let ev_hex = ev.id.to_hex();
                if send_signed_event(&client, &ev).await.is_ok() {
                    if let Some(ref mid) = message_id {
                        let _ = self.store.update_message_delivery(
                            account_id,
                            mid,
                            "accepted",
                            Some(&ev_hex),
                        );
                    }
                    self.store.record_outbox_attempt(
                        account_id,
                        &item.operation_id,
                        "accepted",
                        "accepted",
                        Some(&ev_hex),
                        None,
                    )?;
                    Ok(Some(OperationDto {
                        operation_id: item.operation_id.clone(),
                        client_id: item.client_id.clone(),
                        state: "accepted".into(),
                        message_id,
                        provider_event_id: Some(ev_hex),
                    }))
                } else {
                    self.store.record_outbox_attempt(
                        account_id,
                        &item.operation_id,
                        "uncertain",
                        "uncertain",
                        Some(&ev_hex),
                        Some("relay_rejected"),
                    )?;
                    Err(EngineError::RelayRejected)
                }
            }
            _ => Ok(None),
        }
    }

    /// Retries and drains queued, uncertain, or failed SQLite `outbox` records across
    /// `nostr`, `mdk` (`marmot`), and `mesh` (`relaymesh`/`bitchat`) planes without duplicating timeline rows.
    pub async fn flush_outbox(self: &Arc<Self>, account_id: &str) -> Result<Value, EngineError> {
        let acct = self.store.get_account(account_id)?;
        let _ = self.store.sweep_expired(account_id);
        let mut flushed = 0usize;
        let mut failed = 0usize;
        let mut remaining = 0usize;
        for owner in ["nostr", "mdk", "mesh"] {
            let pending = self.store.list_pending_outbox(account_id, owner)?;
            for item in pending {
                let mut parsed_val = serde_json::from_str::<Value>(&item.payload_json).ok();
                let (text, reply_to, expires_at_ms, attachment_only) = if let Some(ref v) =
                    parsed_val
                    && let Some(t) = v.get("text").and_then(|s| s.as_str())
                {
                    let r = v
                        .get("reply_to")
                        .and_then(|s| s.as_str())
                        .map(str::to_owned);
                    let exp = v.get("expires_at_ms").and_then(|n| n.as_u64());
                    let att = v
                        .get("attachment_only")
                        .and_then(|b| b.as_bool())
                        .unwrap_or(false);
                    (t.to_owned(), r, exp, att)
                } else {
                    (item.payload_json.clone(), None, item.expires_at_ms, false)
                };
                let rem_ttl = expires_at_ms.and_then(|exp| {
                    let now = now_ms();
                    if exp > now { Some(exp - now) } else { None }
                });
                if expires_at_ms.is_some() && rem_ttl.is_none() {
                    let _ = self.store.record_outbox_attempt(
                        account_id,
                        &item.operation_id,
                        "expired",
                        "rejected",
                        None,
                        Some("expired"),
                    );
                    continue;
                }
                if let Some(ref mut pv) = parsed_val
                    && pv.get("prepared_kind").is_some()
                {
                    match self
                        .replay_prepared_outbox_item(account_id, &item, pv)
                        .await
                    {
                        Ok(Some(op)) if matches!(op.state.as_str(), "accepted" | "carried") => {
                            flushed += 1;
                            if let Some(ref mid) = op.message_id
                                && let Ok(updated) = self.store.get_message(account_id, mid)
                            {
                                self.events.emit(
                                    account_id,
                                    acct.session_generation,
                                    "timelineChanged",
                                    json!({
                                        "conversation_id": item.conversation_id,
                                        "message": updated,
                                    }),
                                );
                            }
                            self.events.emit(
                                account_id,
                                acct.session_generation,
                                "operationChanged",
                                json!({
                                    "operation_id": op.operation_id,
                                    "client_id": op.client_id,
                                    "state": op.state,
                                    "message_id": op.message_id,
                                }),
                            );
                            continue;
                        }
                        Ok(None) => {}
                        Err(_) => {
                            failed += 1;
                            remaining += 1;
                            continue;
                        }
                        Ok(Some(_)) => {
                            remaining += 1;
                            continue;
                        }
                    }
                }
                if attachment_only {
                    remaining += 1;
                    continue;
                }
                match self
                    .send_text_in_conversation(
                        account_id,
                        &item.conversation_id,
                        &item.client_id,
                        &text,
                        reply_to.as_deref(),
                        rem_ttl,
                    )
                    .await
                {
                    Ok(op) if matches!(op.state.as_str(), "accepted" | "carried") => {
                        flushed += 1;
                        self.events.emit(
                            account_id,
                            acct.session_generation,
                            "operationChanged",
                            json!({
                                "operation_id": op.operation_id,
                                "client_id": op.client_id,
                                "state": op.state,
                                "message_id": op.message_id,
                            }),
                        );
                    }
                    Err(_) => {
                        failed += 1;
                        remaining += 1;
                    }
                    Ok(_) => {
                        remaining += 1;
                    }
                }
            }
        }
        Ok(json!({
            "flushed": flushed,
            "failed": failed,
            "remaining": remaining,
        }))
    }

    pub fn open_at_path(path_str: Option<&str>) -> Result<Arc<Self>, EngineError> {
        Self::open_at_path_with_kek(path_str, None)
    }

    pub fn open_at_path_with_kek(
        path_str: Option<&str>,
        vault_kek: Option<[u8; 32]>,
    ) -> Result<Arc<Self>, EngineError> {
        Self::open_at_path_with_kek_policy(path_str, vault_kek, false)
    }

    pub fn open_at_path_with_kek_policy(
        path_str: Option<&str>,
        vault_kek: Option<[u8; 32]>,
        require_kek: bool,
    ) -> Result<Arc<Self>, EngineError> {
        let p = path_str
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(PathBuf::from);
        Self::open_with_kek_policy(p.as_deref(), vault_kek, require_kek)
    }

    /// Publishes an encrypted self-addressed NIP-17 multi-device sync envelope (`__relaychat_sync_v1__`)
    /// so paired sibling devices stay synchronized on pinned messages, group announcements,
    /// anti-spam settings, and per-device sealed personal state.
    pub async fn publish_self_sync(
        self: &Arc<Self>,
        account_id: &str,
        sync_payload: serde_json::Value,
    ) {
        self.publish_sync_checked(account_id, sync_payload, None)
            .await;
    }

    pub(crate) async fn publish_sync_checked(
        self: &Arc<Self>,
        account_id: &str,
        sync_payload: Value,
        personal_generation: Option<u64>,
    ) {
        let Ok(acct) = self.store.get_account(account_id) else {
            return;
        };
        let Some(ref my_hex) = acct.nostr_public_key else {
            return;
        };
        let Ok(my_pk) = PublicKey::from_hex(my_hex) else {
            return;
        };
        let endpoints = self.store.get_endpoints(account_id).unwrap_or_default();
        if endpoints.relays.is_empty() {
            return;
        }
        let Some((client, keys)) = self.get_connected_nostr(account_id).await else {
            return;
        };
        let body = format!("__relaychat_sync_v1__:{sync_payload}");
        let rumor = EventBuilder::new(Kind::PrivateDirectMessage, body)
            .tag(Tag::public_key(my_pk))
            .finalize_unsigned(my_pk);
        if let Ok(wrap) = keys.wrap_nip59_gift(my_pk, rumor).await {
            if let Some(generation) = personal_generation
                && !self.can_publish_personal(account_id, generation, &sync_payload)
            {
                return;
            }
            let _ = send_event_to_relays_or_all(&client, &endpoints.dm_relays, &wrap).await;
        }
    }

    fn apply_inbound_self_sync(
        &self,
        account_id: &str,
        session_generation: u64,
        sync_json: &str,
        rumor_created_at_secs: u64,
    ) {
        let Ok(val) = serde_json::from_str::<serde_json::Value>(sync_json) else {
            return;
        };
        match val.get("kind").and_then(|v| v.as_str()) {
            Some("setting") => {
                let Some(name) = val.get("name").and_then(|v| v.as_str()) else {
                    return;
                };
                let Some(value) = val.get("value").and_then(|v| v.as_str()) else {
                    return;
                };
                let allowed = name.starts_with("pinned_msg:")
                    || name.starts_with("group_announcement:")
                    || matches!(
                        name,
                        "privacy.dm_policy"
                            | "privacy.nip13_min_pow"
                            | "ui_theme_mode"
                            | "ui_locale"
                    );
                if allowed
                    && name.len() <= 128
                    && !name.chars().any(char::is_control)
                    && value.len() <= 4096
                {
                    // Enforce monotonic per-setting timestamp so 48h NIP-59 replay never reverts newer state.
                    let ts_key = format!("sync_ts:{name}");
                    if let Ok(Some(prev)) = self.store.get_setting(account_id, &ts_key)
                        && let Ok(prev_ts) = prev.parse::<u64>()
                        && rumor_created_at_secs <= prev_ts
                    {
                        return;
                    }
                    if self.store.put_setting(account_id, name, value).is_ok() {
                        let _ = self.store.put_setting(
                            account_id,
                            &ts_key,
                            &rumor_created_at_secs.to_string(),
                        );
                        self.events.emit(
                            account_id,
                            session_generation,
                            "syncApplied",
                            json!({"kind": "setting", "name": name}),
                        );
                    }
                }
            }
            Some("personal_v1") => {
                let _ = self.apply_personal(account_id, session_generation, &val);
            }
            _ => {}
        }
    }

    async fn maybe_request_mls_epoch_resync(
        self: &Arc<Self>,
        account_id: &str,
        my_pubkey_hex: &str,
        routing_id: &str,
    ) {
        let Ok(Some((conv_id, _, local_epoch))) = self
            .store
            .lookup_mls_group_by_routing(account_id, routing_id)
        else {
            return;
        };
        let role = self
            .store
            .get_mls_group_meta(account_id, &conv_id)
            .ok()
            .flatten()
            .map(|(_, _, _, r)| r)
            .unwrap_or_else(|| "member".into());
        if role == "owner" {
            return;
        }
        // Rate-limit resync requests to at most once every 60s per group (recorded after relay send).
        let key = format!("mls_resync_ts:{routing_id}");
        let now = now_ms();
        if let Ok(Some(prev)) = self.store.get_setting(account_id, &key)
            && let Ok(prev_ms) = prev.parse::<u64>()
            && now.saturating_sub(prev_ms) < 60_000
        {
            return;
        }

        let owner_pk_hex = match self
            .store
            .list_participants(account_id, &conv_id)
            .ok()
            .and_then(|ps| {
                ps.into_iter()
                    .find(|p| {
                        p.role == "owner"
                            && p.membership == "join"
                            && p.external_id != my_pubkey_hex
                    })
                    .map(|p| p.external_id)
            }) {
            Some(pk) => pk,
            None => return,
        };
        let Ok((_, kp_b64)) =
            self.mls
                .generate_key_package_b64(&self.store, account_id, my_pubkey_hex)
        else {
            return;
        };
        let Some((client, keys)) = self.get_connected_nostr(account_id).await else {
            return;
        };
        let Ok(my_pk) = PublicKey::from_hex(my_pubkey_hex) else {
            return;
        };
        let Ok(owner_pk) = PublicKey::from_hex(&owner_pk_hex) else {
            return;
        };
        let req = json!({
            "routing_id": routing_id,
            "local_epoch": local_epoch,
            "key_package_b64": kp_b64,
        });
        let rumor = EventBuilder::new(
            Kind::PrivateDirectMessage,
            format!("__relaychat_mls_resync_v1__:{req}"),
        )
        .tag(Tag::public_key(owner_pk))
        .finalize_unsigned(my_pk);
        let endpoints = self.store.get_endpoints(account_id).unwrap_or_default();
        let mut owner_relays = self
            .discover_recipient_dm_relays(account_id, &client, owner_pk, &endpoints)
            .await;
        for r in endpoints.relays.iter().chain(endpoints.dm_relays.iter()) {
            if !owner_relays.iter().any(|existing| existing == r) {
                owner_relays.push(r.clone());
            }
        }
        if let Ok(wrap) = keys.wrap_nip59_gift(owner_pk, rumor).await
            && send_event_to_relays_or_all(&client, &owner_relays, &wrap)
                .await
                .is_ok()
        {
            let _ = self.store.put_setting(account_id, &key, &now.to_string());
        }
    }

    async fn handle_inbound_mls_resync_request(
        self: &Arc<Self>,
        account_id: &str,
        my_pubkey_hex: &str,
        sender_hex: &str,
        resync_json: &str,
    ) {
        let Ok(val) = serde_json::from_str::<serde_json::Value>(resync_json) else {
            return;
        };
        let Some(raw_routing_id) = val.get("routing_id").and_then(|v| v.as_str()) else {
            return;
        };
        let routing_id = raw_routing_id.trim().to_ascii_lowercase();
        let routing_id = routing_id.as_str();
        let Some(kp_b64) = val.get("key_package_b64").and_then(|v| v.as_str()) else {
            return;
        };
        let Ok(Some((conv_id, _, _))) = self
            .store
            .lookup_mls_group_by_routing(account_id, routing_id)
        else {
            return;
        };
        let role = self
            .store
            .get_mls_group_meta(account_id, &conv_id)
            .ok()
            .flatten()
            .map(|(_, _, _, r)| r)
            .unwrap_or_default();
        if role != "owner" {
            return;
        }
        // Only heal existing authorized group members (never add strangers!).
        let is_member = self
            .store
            .list_participants(account_id, &conv_id)
            .unwrap_or_default()
            .iter()
            .any(|p| p.membership == "join" && p.external_id.eq_ignore_ascii_case(sender_hex));
        if !is_member {
            return;
        }
        if crate::mls::MarmotEngine::validate_peer_key_package_b64(kp_b64, Some(sender_hex))
            .is_err()
        {
            return;
        }
        // Rate-limit owner-side healing per (group, member) to once every 60s.
        let rl_key = format!("mls_heal_ts:{routing_id}:{sender_hex}");
        let now = now_ms();
        if let Ok(Some(prev)) = self.store.get_setting(account_id, &rl_key)
            && let Ok(prev_ms) = prev.parse::<u64>()
            && now.saturating_sub(prev_ms) < 60_000
        {
            return;
        }

        let Ok((_, commits, welcome_env)) = self.mls.resync_member_in_group(
            &self.store,
            account_id,
            my_pubkey_hex,
            &conv_id,
            sender_hex,
            kp_b64,
        ) else {
            return;
        };
        let _ = self
            .store
            .put_setting(account_id, &rl_key, &now.to_string());
        let Some((client, keys)) = self.get_connected_nostr(account_id).await else {
            return;
        };
        for commit_b64 in commits {
            let _ = publish_marmot_group_frame(&client, routing_id, commit_b64).await;
        }
        if let (Ok(my_pk), Ok(peer_pk), Ok(content)) = (
            PublicKey::from_hex(my_pubkey_hex),
            PublicKey::from_hex(sender_hex),
            serde_json::to_string(&welcome_env),
        ) {
            let rumor = EventBuilder::new(Kind::Custom(KIND_MLS_WELCOME_RUMOR), content)
                .tag(Tag::public_key(peer_pk))
                .finalize_unsigned(my_pk);
            let endpoints = self.store.get_endpoints(account_id).unwrap_or_default();
            let mut peer_relays = self
                .discover_recipient_dm_relays(account_id, &client, peer_pk, &endpoints)
                .await;
            for r in endpoints.relays.iter().chain(endpoints.dm_relays.iter()) {
                if !peer_relays.iter().any(|existing| existing == r) {
                    peer_relays.push(r.clone());
                }
            }
            if let Ok(wrap) = keys.wrap_nip59_gift(peer_pk, rumor).await {
                let _ = send_event_to_relays_or_all(&client, &peer_relays, &wrap).await;
            }
        }
    }

    pub fn set_account_duress_pin(
        &self,
        account_id: &str,
        primary_pin: &str,
        duress_pin: &str,
        action: &str,
    ) -> Result<bool, EngineError> {
        self.store
            .set_account_duress_pin(account_id, primary_pin, duress_pin, action)?;
        Ok(true)
    }

    pub fn clear_account_duress_pin(
        &self,
        account_id: &str,
        primary_pin: &str,
    ) -> Result<bool, EngineError> {
        self.store
            .clear_account_duress_pin(account_id, primary_pin)?;
        Ok(true)
    }

    pub fn safety_number_for_peer(
        &self,
        account_id: &str,
        peer_key: &str,
        plane: Option<&str>,
    ) -> Result<String, EngineError> {
        let acct = self.store.get_account(account_id)?;
        let clean_peer = peer_key.trim();
        if clean_peer.is_empty()
            || clean_peer.len() > 256
            || clean_peer.chars().any(char::is_control)
        {
            return Err(EngineError::InvalidRequest);
        }
        let is_mesh = plane.is_some_and(|p| matches!(p.trim(), "relaymesh" | "bitchat"));
        let my_key = if is_mesh {
            acct.mesh_fingerprint.as_str()
        } else {
            acct.nostr_public_key
                .as_deref()
                .filter(|k| !k.is_empty())
                .unwrap_or(&acct.mesh_fingerprint)
        };
        Ok(crate::crypto::compute_safety_number(my_key, clean_peer))
    }

    /// Performs a real non-DNS-leaking TCP + RFC 1928 SOCKS5 greeting (`0x05 0x01 0x00` -> `0x05 0x00`)
    /// handshake against `raw_proxy_url` (or the account's saved `endpoint_proxy_url`).
    pub async fn test_socks5_proxy(
        &self,
        account_id: &str,
        override_url: Option<&str>,
    ) -> Result<serde_json::Value, EngineError> {
        let raw = match override_url.map(str::trim).filter(|s| !s.is_empty()) {
            Some(s) => s.to_owned(),
            None => self
                .store
                .get_setting(account_id, "endpoint_proxy_url")
                .ok()
                .flatten()
                .unwrap_or_default(),
        };
        let Some(addr) = parse_socks5_proxy_addr(&raw)? else {
            return Ok(json!({
                "configured": false,
                "reachable": false,
                "rtt_ms": 0,
                "proxy_url": "",
            }));
        };
        let canonical = format!("socks5h://{addr}");
        let start = std::time::Instant::now();
        let probe = tokio::time::timeout(Duration::from_secs(4), async {
            use tokio::io::{AsyncReadExt, AsyncWriteExt};
            let mut stream = tokio::net::TcpStream::connect(addr).await?;
            stream.write_all(&[0x05, 0x01, 0x00]).await?;
            let mut resp = [0u8; 2];
            stream.read_exact(&mut resp).await?;
            if resp[0] == 0x05 && resp[1] != 0xFF {
                Ok::<(), std::io::Error>(())
            } else {
                Err(std::io::Error::new(
                    std::io::ErrorKind::InvalidData,
                    "unexpected socks5 greeting response",
                ))
            }
        })
        .await;
        let rtt_ms = start.elapsed().as_millis() as u64;
        let reachable = matches!(probe, Ok(Ok(())));
        Ok(json!({
            "configured": true,
            "reachable": reachable,
            "rtt_ms": rtt_ms,
            "proxy_url": canonical,
        }))
    }

    /// Runs strictly redacted local & network diagnostics (zero keys, peer IDs, or message bodies).
    pub async fn run_diagnostics(
        &self,
        account_id: &str,
    ) -> Result<serde_json::Value, EngineError> {
        let acct = self.store.get_account(account_id)?;
        let endpoints = self.store.get_endpoints(account_id)?;
        let proxy = self
            .test_socks5_proxy(account_id, None)
            .await
            .unwrap_or_else(
                |_| json!({"configured": false, "reachable": false, "rtt_ms": 0, "proxy_url": ""}),
            );
        let mut relay_rows = Vec::new();
        {
            let map = self.nostr_runtimes.read().await;
            if let Some(rt) = map.get(account_id) {
                for (url, relay) in rt.client.relays().await {
                    let status = relay.status();
                    let st = format!("{status:?}");
                    relay_rows.push(json!({
                        "url": url.to_string(),
                        "status": st,
                        "connected": status == RelayStatus::Connected,
                    }));
                }
            } else {
                for u in &endpoints.relays {
                    relay_rows.push(json!({
                        "url": u,
                        "status": "Disconnected",
                        "connected": false,
                    }));
                }
            }
        }
        let mesh = self.mesh_status(account_id).await.ok();
        let udp_bound = self.mesh_udp_runtimes.read().await.contains_key(account_id);
        let has_duress = self.store.has_account_duress_pin(account_id);
        Ok(json!({
            "vault_ok": true,
            "account_kind": acct.kind,
            "has_pin": acct.has_pin,
            "has_duress_pin": has_duress,
            "proxy": proxy,
            "relays": relay_rows,
            "blossom_configured": !endpoints.blossom_url.trim().is_empty(),
            "service_configured": !endpoints.service_url.trim().is_empty(),
            "call_configured": !endpoints.call_url.trim().is_empty(),
            "mesh": {
                "enabled": mesh.as_ref().is_some_and(|m| m.enabled),
                "mode": mesh.as_ref().map(|m| m.mode.clone()).unwrap_or_else(|| "off".into()),
                "udp_bound": udp_bound,
                "nearby_peers": mesh.as_ref().map(|m| m.nearby_peer_count).unwrap_or(0),
                "courier_enabled": mesh.as_ref().is_some_and(|m| m.courier_enabled),
            },
            "timestamp_ms": now_ms(),
        }))
    }

    /// Sends a rate-limited, Ed25519-signed multi-hop SOS emergency broadcast on RelayMesh
    /// public channel (`#sos` / nearby square) with optional explicit offline GPS coordinates.
    pub async fn send_mesh_sos(
        self: &Arc<Self>,
        account_id: &str,
        note: &str,
        lat: Option<f64>,
        lon: Option<f64>,
        accuracy_m: Option<f64>,
    ) -> Result<MessageViewDto, EngineError> {
        const SOS_COOLDOWN_MS: u64 = 15_000;
        let now = now_ms();
        {
            let guard = self
                .sos_last_sent_ms
                .lock()
                .map_err(|_| EngineError::SessionClosed)?;
            if let Some(&prev) = guard.get(account_id)
                && now.saturating_sub(prev) < SOS_COOLDOWN_MS
            {
                return Err(EngineError::ResourceLimit);
            }
        }
        let clean_note: String = note
            .trim()
            .chars()
            .filter(|c| !c.is_control())
            .take(200)
            .collect();
        let body = if let (Some(la), Some(lo)) = (lat, lon)
            && la.is_finite()
            && lo.is_finite()
            && (-90.0..=90.0).contains(&la)
            && (-180.0..=180.0).contains(&lo)
        {
            let acc = accuracy_m
                .filter(|a| a.is_finite() && *a >= 0.0 && *a <= 100_000.0)
                .map(|a| format!(",±{:.0}m", a))
                .unwrap_or_default();
            let desc = if clean_note.is_empty() {
                "Emergency assistance requested"
            } else {
                &clean_note
            };
            format!("[RELAYCHAT_SOS:{la:.5},{lo:.5}{acc}|{desc}]")
        } else {
            let desc = if clean_note.is_empty() {
                "Emergency assistance requested"
            } else {
                &clean_note
            };
            format!("[RELAYCHAT_SOS:none|{desc}]")
        };

        let cid = format!("sos-{}", Uuid::new_v4());
        let msg = {
            let _tx_guard = self.mesh_tx_lock.lock().await;
            let (msg, wire_pkt, _gatt_frames) = self.mesh.send_public_channel_message(
                &self.store,
                account_id,
                "public",
                &cid,
                &body,
                None,
                None,
            )?;
            self.broadcast_mesh_udp(account_id, &wire_pkt).await;
            msg
        };
        if let Ok(mut guard) = self.sos_last_sent_ms.lock() {
            guard.insert(account_id.to_owned(), now_ms());
        }
        let acct = self.store.get_account(account_id)?;
        self.events.emit(
            account_id,
            acct.session_generation,
            "timelineChanged",
            json!({"conversation_id": &msg.conversation_id, "message": &msg}),
        );
        Ok(msg)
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

fn extract_nip28_root_and_reply(tags: &Tags) -> (Option<String>, Option<String>) {
    let mut root = None;
    let mut reply = None;
    let mut unmarked = Vec::new();
    for t in tags.iter() {
        let s = t.as_slice();
        if s.len() >= 2 && s[0] == "e" {
            match s.get(3).map(String::as_str) {
                Some("root") => root = Some(s[1].clone()),
                Some("reply") => reply = Some(s[1].clone()),
                _ => unmarked.push(s[1].clone()),
            }
        }
    }
    if root.is_none()
        && let Some(first) = unmarked.first()
    {
        root = Some(first.clone());
        if reply.is_none() && unmarked.len() >= 2 {
            reply = unmarked.last().cloned();
        }
    } else if reply.is_none()
        && let Some(other) = unmarked.into_iter().find(|id| Some(id) != root.as_ref())
    {
        reply = Some(other);
    }
    (root, reply)
}

fn build_marmot_group_event(
    routing_id_hex: &str,
    ciphertext_b64: String,
) -> Result<Event, EngineError> {
    let ephem_keys = Keys::generate();
    let h_tag = Tag::parse(["h", routing_id_hex]).map_err(|_| EngineError::InvalidRequest)?;
    EventBuilder::new(Kind::Custom(KIND_MLS_GROUP_MESSAGE), ciphertext_b64)
        .tag(h_tag)
        .finalize(&ephem_keys)
        .map_err(|_| EngineError::CryptoFailure)
}

async fn send_signed_event(client: &Client, ev: &Event) -> Result<EventId, EngineError> {
    let out = client
        .send_event(ev)
        .await
        .map_err(|_| EngineError::RelayRejected)?;
    if out.success.is_empty() {
        Err(EngineError::RelayRejected)
    } else {
        Ok(ev.id)
    }
}

async fn send_event_to_relays_or_all(
    client: &Client,
    target_relays: &[String],
    ev: &Event,
) -> Result<EventId, EngineError> {
    let clean: Vec<&str> = target_relays
        .iter()
        .map(|s| s.trim())
        .filter(|s| !s.is_empty())
        .collect();
    if !clean.is_empty() {
        for r in &clean {
            let _ = client.add_relay(*r).and_connect().await;
        }
        if let Ok(out) = client.send_event(ev).to(clean).await
            && !out.success.is_empty()
        {
            return Ok(ev.id);
        }
    }
    send_signed_event(client, ev).await
}

async fn publish_marmot_group_frame(
    client: &Client,
    routing_id_hex: &str,
    ciphertext_b64: String,
) -> Result<EventId, EngineError> {
    let ev = build_marmot_group_event(routing_id_hex, ciphertext_b64)?;
    send_signed_event(client, &ev).await
}

async fn publish_signed(
    client: &Client,
    signer: &crate::nostr_ext::AccountNostrSigner,
    builder: EventBuilder,
) -> Result<EventId, EngineError> {
    let ev = signer.sign_builder(builder).await?;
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

fn resolve_dm_counterparty(rumor: &UnsignedEvent, my_pubkey_hex: &str) -> Option<String> {
    let sender = rumor.pubkey.to_hex();
    let p_tags: Vec<String> = rumor
        .tags
        .iter()
        .filter_map(|t| {
            let s = t.as_slice();
            if s.len() >= 2 && s[0] == "p" {
                PublicKey::from_hex(s[1].trim()).ok().map(|pk| pk.to_hex())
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

fn try_parse_call_signal(text: &str) -> Option<CallSignalPayload> {
    let trimmed = text.trim();
    let json_part = trimmed
        .strip_prefix("__relaychat_call_signal_v1__:")
        .or_else(|| {
            if trimmed.starts_with('{') && trimmed.contains("\"relaychat_call_signal\"") {
                Some(trimmed)
            } else {
                None
            }
        })?;
    let sig: CallSignalPayload = serde_json::from_str(json_part).ok()?;
    (sig.relaychat_call_signal == 1).then_some(sig)
}

fn normalize_relaymesh_target_fp(
    store: &ClientStore,
    account_id: &str,
    raw: &str,
) -> Result<String, EngineError> {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return Err(EngineError::InvalidRecipient);
    }
    if trimmed.len() == 64 && trimmed.bytes().all(|b| b.is_ascii_hexdigit()) {
        return Ok(trimmed.to_ascii_lowercase());
    }
    if let Some(rest) = trimmed.strip_prefix("mesh:") {
        let noise_b64 = rest.split(':').next().unwrap_or("");
        if let Ok(noise_pub) = BASE64_STD.decode(noise_b64)
            && noise_pub.len() == 32
        {
            return Ok(crate::crypto::sha256_hex(&noise_pub));
        }
    }
    if let Ok(peers) = store.list_peers(account_id, Some("relaymesh"))
        && let Some(found) = peers
            .into_iter()
            .find(|p| p.peer_id == trimmed || p.external_id == trimmed)
        && let Some(fp) = found.fingerprint
    {
        return Ok(fp);
    }
    Ok(trimmed.to_owned())
}
