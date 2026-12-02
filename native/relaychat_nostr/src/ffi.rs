use std::collections::HashMap;
use std::ffi::{CString, c_char};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex, OnceLock};

use base64::Engine;
use base64::engine::general_purpose::STANDARD as BASE64_STD;
use nostr_sdk::prelude::*;
use serde::Deserialize;
use serde_json::{Value, json};
use tokio::runtime::{Builder, Runtime};
use zeroize::{Zeroize, Zeroizing};

use crate::engine::RelayChatEngine;
use crate::nostr_ext::{ProfileMetadataDto, RelayPolicyEntryDto, verify_nip05_identifier};
use crate::session::{EngineError, Nip17Session, SessionConfig, parse_peer};
use crate::store::EndpointConfig;

const MAX_REQUEST_BYTES: usize = 65_536;
const MAX_MEDIA_ENGINE_REQUEST_BYTES: usize = 4 * 1024 * 1024;
const MAX_SESSIONS: usize = 16;
const MAX_ENGINES: usize = 16;

static SESSIONS: OnceLock<Mutex<HashMap<u64, Arc<Nip17Session>>>> = OnceLock::new();
static ENGINES: OnceLock<Mutex<HashMap<u64, Arc<RelayChatEngine>>>> = OnceLock::new();
static RUNTIME: OnceLock<Runtime> = OnceLock::new();
static NEXT_HANDLE: AtomicU64 = AtomicU64::new(1);

fn sessions() -> &'static Mutex<HashMap<u64, Arc<Nip17Session>>> {
    SESSIONS.get_or_init(|| Mutex::new(HashMap::new()))
}

fn engines() -> &'static Mutex<HashMap<u64, Arc<RelayChatEngine>>> {
    ENGINES.get_or_init(|| Mutex::new(HashMap::new()))
}

fn runtime() -> &'static Runtime {
    RUNTIME.get_or_init(|| {
        Builder::new_multi_thread()
            .worker_threads(4)
            .thread_name("relaychat-core")
            .enable_all()
            .build()
            .expect("native runtime")
    })
}

fn allocate_handle() -> Result<u64, EngineError> {
    NEXT_HANDLE
        .try_update(Ordering::Relaxed, Ordering::Relaxed, |value| {
            value.checked_add(1)
        })
        .map_err(|_| EngineError::ResourceLimit)
}

#[derive(Deserialize)]
#[serde(tag = "command", rename_all = "snake_case", deny_unknown_fields)]
enum Request {
    // === P0 backward-compatible NIP-17 gateway commands ===
    Open {
        config: SessionConfig,
    },
    ResolvePeer {
        input: String,
    },
    Identity {
        handle: u64,
    },
    Contacts {
        handle: u64,
    },
    History {
        handle: u64,
        peer: String,
        limit: usize,
    },
    SendText {
        handle: u64,
        peer: String,
        client_id: String,
        text: String,
    },
    Close {
        handle: u64,
    },

    // === Full Multi-Plane RelayChatEngine Bridge Commands ===
    EngineOpen {
        #[serde(default)]
        data_dir: Option<String>,
    },
    EngineClose {
        engine_handle: u64,
    },
    AccountsList {
        engine_handle: u64,
    },
    AccountsCreateNostr {
        engine_handle: u64,
        #[serde(default)]
        display_name: Option<String>,
        #[serde(default)]
        endpoints: EndpointConfig,
    },
    AccountsImportNostr {
        engine_handle: u64,
        secret_input: String,
        #[serde(default)]
        password: Option<String>,
        #[serde(default)]
        display_name: Option<String>,
        #[serde(default)]
        endpoints: EndpointConfig,
    },
    AccountsCreateLocal {
        engine_handle: u64,
        #[serde(default)]
        display_name: Option<String>,
    },
    AccountsActivate {
        engine_handle: u64,
        account_id: String,
    },
    AccountsLogout {
        engine_handle: u64,
        account_id: String,
        #[serde(default)]
        erase_local_data: bool,
    },
    AccountsBackup {
        engine_handle: u64,
        account_id: String,
        #[serde(default)]
        session_generation: Option<u64>,
        passphrase: String,
    },
    AccountsRestore {
        engine_handle: u64,
        passphrase: String,
        encrypted_bundle: String,
    },
    EndpointsConfigure {
        engine_handle: u64,
        account_id: String,
        #[serde(default)]
        session_generation: Option<u64>,
        endpoints: EndpointConfig,
    },
    StateSnapshot {
        engine_handle: u64,
        account_id: String,
        #[serde(default)]
        session_generation: Option<u64>,
    },
    EventsWait {
        engine_handle: u64,
        #[serde(default)]
        account_id: Option<String>,
        after_sequence: u64,
        #[serde(default = "default_wait_ms")]
        timeout_ms: u64,
    },
    ConversationsList {
        engine_handle: u64,
        account_id: String,
        #[serde(default)]
        session_generation: Option<u64>,
        #[serde(default)]
        include_archived: bool,
    },
    ConversationsSetArchived {
        engine_handle: u64,
        account_id: String,
        #[serde(default)]
        session_generation: Option<u64>,
        conversation_id: String,
        archived: bool,
    },
    ConversationsDelete {
        engine_handle: u64,
        account_id: String,
        #[serde(default)]
        session_generation: Option<u64>,
        conversation_id: String,
    },
    ConversationsCreate {
        engine_handle: u64,
        account_id: String,
        #[serde(default)]
        session_generation: Option<u64>,
        plane: String,
        crypto_suite: String,
        kind: String,
        #[serde(default)]
        title: String,
        #[serde(default)]
        invitees: Vec<String>,
    },
    ConversationsMembers {
        engine_handle: u64,
        account_id: String,
        #[serde(default)]
        session_generation: Option<u64>,
        conversation_id: String,
    },
    ConversationsModifyMembership {
        engine_handle: u64,
        account_id: String,
        #[serde(default)]
        session_generation: Option<u64>,
        conversation_id: String,
        action: String,
        #[serde(default)]
        peer: String,
    },
    MlsPublishKeyPackage {
        engine_handle: u64,
        account_id: String,
        #[serde(default)]
        session_generation: Option<u64>,
    },
    TimelinePage {
        engine_handle: u64,
        account_id: String,
        #[serde(default)]
        session_generation: Option<u64>,
        conversation_id: String,
        #[serde(default)]
        cursor: Option<String>,
        #[serde(default = "default_page_limit")]
        limit: usize,
    },
    MessagesSendText {
        engine_handle: u64,
        account_id: String,
        #[serde(default)]
        session_generation: Option<u64>,
        conversation_id: String,
        client_id: String,
        text: String,
        #[serde(default)]
        reply_to: Option<String>,
        #[serde(default)]
        expires_in_ms: Option<u64>,
    },
    MessagesReact {
        engine_handle: u64,
        account_id: String,
        #[serde(default)]
        session_generation: Option<u64>,
        conversation_id: String,
        target_id: String,
        reaction: String,
    },
    MessagesEdit {
        engine_handle: u64,
        account_id: String,
        #[serde(default)]
        session_generation: Option<u64>,
        conversation_id: String,
        target_id: String,
        replacement_text: String,
    },
    MessagesRedact {
        engine_handle: u64,
        account_id: String,
        #[serde(default)]
        session_generation: Option<u64>,
        conversation_id: String,
        target_id: String,
    },
    MessagesMarkRead {
        engine_handle: u64,
        account_id: String,
        #[serde(default)]
        session_generation: Option<u64>,
        conversation_id: String,
        message_id: String,
    },
    MessagesSearch {
        engine_handle: u64,
        account_id: String,
        #[serde(default)]
        session_generation: Option<u64>,
        query: String,
        #[serde(default = "default_page_limit")]
        limit: usize,
    },
    AttachmentsSend {
        engine_handle: u64,
        account_id: String,
        #[serde(default)]
        session_generation: Option<u64>,
        conversation_id: String,
        client_id: String,
        file_path: String,
        #[serde(default)]
        mime_type: Option<String>,
        #[serde(default)]
        expires_in_ms: Option<u64>,
    },
    AttachmentsDownload {
        engine_handle: u64,
        account_id: String,
        #[serde(default)]
        session_generation: Option<u64>,
        attachment_id: String,
    },
    MeshStart {
        engine_handle: u64,
        account_id: String,
        #[serde(default)]
        session_generation: Option<u64>,
        #[serde(default = "default_mesh_mode")]
        mode: String,
        #[serde(default)]
        peer_udp_addrs: Vec<String>,
    },
    MeshStop {
        engine_handle: u64,
        account_id: String,
        #[serde(default)]
        session_generation: Option<u64>,
    },
    MeshStatus {
        engine_handle: u64,
        account_id: String,
        #[serde(default)]
        session_generation: Option<u64>,
    },
    MeshGenerateQr {
        engine_handle: u64,
        account_id: String,
        #[serde(default)]
        session_generation: Option<u64>,
        #[serde(default)]
        include_nostr_binding: bool,
    },
    MeshVerifyQr {
        engine_handle: u64,
        account_id: String,
        #[serde(default)]
        session_generation: Option<u64>,
        qr_json: String,
        #[serde(default)]
        consent_nostr_binding: bool,
    },
    MeshIngestGattFrame {
        engine_handle: u64,
        account_id: String,
        source_tag: u16,
        frame_b64: String,
    },
    MeshDrainGattFrames {
        engine_handle: u64,
    },
    PeersList {
        engine_handle: u64,
        account_id: String,
        #[serde(default)]
        session_generation: Option<u64>,
        #[serde(default)]
        plane: Option<String>,
    },
    PeersUpsert {
        engine_handle: u64,
        account_id: String,
        #[serde(default)]
        session_generation: Option<u64>,
        plane: String,
        external_id: String,
        #[serde(default)]
        name: Option<String>,
    },
    PeersSetTrust {
        engine_handle: u64,
        account_id: String,
        #[serde(default)]
        session_generation: Option<u64>,
        peer_id: String,
        trust: String,
    },
    CallsStart {
        engine_handle: u64,
        account_id: String,
        #[serde(default)]
        session_generation: Option<u64>,
        conversation_id: String,
        #[serde(default)]
        video: bool,
    },
    CallsJoin {
        engine_handle: u64,
        account_id: String,
        #[serde(default)]
        session_generation: Option<u64>,
        call_id: String,
        conversation_id: String,
        #[serde(default)]
        invitation_capability: Option<String>,
    },
    CallsEnd {
        engine_handle: u64,
        account_id: String,
        #[serde(default)]
        session_generation: Option<u64>,
        call_id: String,
        #[serde(default)]
        end_for_all: bool,
    },
    CallsSetMute {
        engine_handle: u64,
        account_id: String,
        #[serde(default)]
        session_generation: Option<u64>,
        call_id: String,
        muted: bool,
    },
    CallsSetCamera {
        engine_handle: u64,
        account_id: String,
        #[serde(default)]
        session_generation: Option<u64>,
        call_id: String,
        camera_enabled: bool,
    },
    CallsRotateKeys {
        engine_handle: u64,
        account_id: String,
        #[serde(default)]
        session_generation: Option<u64>,
        call_id: String,
    },
    CallsEncryptFrame {
        engine_handle: u64,
        account_id: String,
        #[serde(default)]
        session_generation: Option<u64>,
        call_id: String,
        frame_b64: String,
    },
    ServicesRegisterDevice {
        engine_handle: u64,
        account_id: String,
        #[serde(default)]
        session_generation: Option<u64>,
        platform: String,
    },
    ServicesBootstrapRelays {
        service_url: String,
    },
    SettingsPut {
        engine_handle: u64,
        account_id: String,
        #[serde(default)]
        session_generation: Option<u64>,
        name: String,
        value: String,
    },
    SettingsGet {
        engine_handle: u64,
        account_id: String,
        #[serde(default)]
        session_generation: Option<u64>,
        name: String,
    },

    // === v2 Commands: PIN Lock, NIP-00/02/05/46/65, Device Pairing, Voice/Delete, Courier, Call Signaling, Aux API ===
    AccountsConnectNip46 {
        engine_handle: u64,
        bunker_uri: String,
        #[serde(default)]
        display_name: Option<String>,
        #[serde(default)]
        endpoints: EndpointConfig,
    },
    AccountsSetPin {
        engine_handle: u64,
        account_id: String,
        #[serde(default)]
        session_generation: Option<u64>,
        pin: String,
    },
    AccountsClearPin {
        engine_handle: u64,
        account_id: String,
        #[serde(default)]
        session_generation: Option<u64>,
        current_pin: String,
    },
    AccountsLock {
        engine_handle: u64,
        account_id: String,
    },
    AccountsUnlock {
        engine_handle: u64,
        account_id: String,
        pin: String,
    },
    ProfilePublish {
        engine_handle: u64,
        account_id: String,
        #[serde(default)]
        session_generation: Option<u64>,
        profile: ProfileMetadataDto,
    },
    ProfileFetch {
        engine_handle: u64,
        account_id: String,
        #[serde(default)]
        session_generation: Option<u64>,
        pubkey: String,
    },
    ContactsPublish {
        engine_handle: u64,
        account_id: String,
        #[serde(default)]
        session_generation: Option<u64>,
    },
    ContactsSync {
        engine_handle: u64,
        account_id: String,
        #[serde(default)]
        session_generation: Option<u64>,
    },
    Nip05Resolve {
        identifier: String,
    },
    RelaysPublishNip65 {
        engine_handle: u64,
        account_id: String,
        #[serde(default)]
        session_generation: Option<u64>,
        relays: Vec<RelayPolicyEntryDto>,
    },
    RelaysFetchNip65 {
        engine_handle: u64,
        account_id: String,
        #[serde(default)]
        session_generation: Option<u64>,
        pubkey: String,
    },
    DevicesListLocal {
        engine_handle: u64,
        account_id: String,
        #[serde(default)]
        session_generation: Option<u64>,
    },
    DevicesRevokeLocal {
        engine_handle: u64,
        account_id: String,
        #[serde(default)]
        session_generation: Option<u64>,
        device_id: String,
    },
    DevicesPairExport {
        engine_handle: u64,
        account_id: String,
        #[serde(default)]
        session_generation: Option<u64>,
        #[serde(default = "default_true")]
        include_account_keys: bool,
    },
    DevicesPairAccept {
        engine_handle: u64,
        #[serde(default)]
        account_id: Option<String>,
        pairing_token: String,
    },
    AttachmentsDelete {
        engine_handle: u64,
        account_id: String,
        #[serde(default)]
        session_generation: Option<u64>,
        attachment_id: String,
    },
    AttachmentsSendVoiceNote {
        engine_handle: u64,
        account_id: String,
        #[serde(default)]
        session_generation: Option<u64>,
        conversation_id: String,
        client_id: String,
        #[serde(default)]
        pcm_b64: Option<String>,
        #[serde(default)]
        pcm_path: Option<String>,
        #[serde(default = "default_sample_rate")]
        sample_rate_hz: u32,
        #[serde(default = "default_voice_duration_ms")]
        duration_ms: u64,
        #[serde(default)]
        expires_in_ms: Option<u64>,
    },
    MeshSetCourierPolicy {
        engine_handle: u64,
        account_id: String,
        #[serde(default)]
        session_generation: Option<u64>,
        opt_in: bool,
    },
    CallsReject {
        engine_handle: u64,
        account_id: String,
        #[serde(default)]
        session_generation: Option<u64>,
        call_id: String,
        #[serde(default)]
        busy: bool,
    },
    CallsUpdateMembership {
        engine_handle: u64,
        account_id: String,
        #[serde(default)]
        session_generation: Option<u64>,
        call_id: String,
        #[serde(default)]
        add_participants: Vec<String>,
        #[serde(default)]
        remove_participants: Vec<String>,
    },
    CallsDecryptFrame {
        engine_handle: u64,
        account_id: String,
        #[serde(default)]
        session_generation: Option<u64>,
        call_id: String,
        ciphertext_b64: String,
    },
    CallsSendMeshFrame {
        engine_handle: u64,
        account_id: String,
        #[serde(default)]
        session_generation: Option<u64>,
        call_id: String,
        frame_b64: String,
    },
    ServicesRefreshSession {
        engine_handle: u64,
        account_id: String,
        #[serde(default)]
        session_generation: Option<u64>,
    },
    ServicesRevokeCurrentSession {
        engine_handle: u64,
        account_id: String,
        #[serde(default)]
        session_generation: Option<u64>,
    },
    ServicesListDevices {
        engine_handle: u64,
        account_id: String,
        #[serde(default)]
        session_generation: Option<u64>,
    },
    ServicesRenameDevice {
        engine_handle: u64,
        account_id: String,
        #[serde(default)]
        session_generation: Option<u64>,
        device_id: String,
        label: String,
        expected_revision: u64,
    },
    ServicesRevokeDevice {
        engine_handle: u64,
        account_id: String,
        #[serde(default)]
        session_generation: Option<u64>,
        device_id: String,
    },
    ServicesUpsertPush {
        engine_handle: u64,
        account_id: String,
        #[serde(default)]
        session_generation: Option<u64>,
        device_id: String,
        platform: String,
        token: String,
    },
    ServicesDeletePush {
        engine_handle: u64,
        account_id: String,
        #[serde(default)]
        session_generation: Option<u64>,
        device_id: String,
    },
    ServicesGetPreferences {
        engine_handle: u64,
        account_id: String,
        #[serde(default)]
        session_generation: Option<u64>,
    },
    ServicesPutPreferences {
        engine_handle: u64,
        account_id: String,
        #[serde(default)]
        session_generation: Option<u64>,
        expected_revision: u64,
        preferences: Value,
    },
    ServicesSubmitDiagnostics {
        engine_handle: u64,
        account_id: String,
        #[serde(default)]
        session_generation: Option<u64>,
        summary: String,
        #[serde(default)]
        entries: Vec<String>,
    },
    MaintenanceSweep {
        engine_handle: u64,
        account_id: String,
        #[serde(default)]
        session_generation: Option<u64>,
    },
    #[serde(alias = "outbox.flush")]
    OutboxFlush {
        engine_handle: u64,
        account_id: String,
        #[serde(default)]
        session_generation: Option<u64>,
    },
    #[serde(alias = "services.wakePush")]
    ServicesWakePush {
        engine_handle: u64,
        account_id: String,
        #[serde(default)]
        session_generation: Option<u64>,
        recipients: Vec<String>,
        #[serde(default)]
        reason: Option<String>,
    },
    #[serde(alias = "conversations.pin")]
    ConversationsPin {
        engine_handle: u64,
        account_id: String,
        #[serde(default)]
        session_generation: Option<u64>,
        conversation_id: String,
        pinned: bool,
    },
    #[serde(alias = "conversations.mute")]
    ConversationsMute {
        engine_handle: u64,
        account_id: String,
        #[serde(default)]
        session_generation: Option<u64>,
        conversation_id: String,
        muted: bool,
    },
    #[serde(alias = "mesh.listBindings")]
    MeshListBindings {
        engine_handle: u64,
        account_id: String,
        #[serde(default)]
        session_generation: Option<u64>,
    },
    #[serde(alias = "mesh.revokeBinding")]
    MeshRevokeBinding {
        engine_handle: u64,
        account_id: String,
        #[serde(default)]
        session_generation: Option<u64>,
        binding_id: String,
    },
    #[serde(alias = "messages.shareCrossPlane")]
    MessagesShareCrossPlane {
        engine_handle: u64,
        account_id: String,
        #[serde(default)]
        session_generation: Option<u64>,
        source_message_id: String,
        target_conversation_id: String,
        client_id: String,
        #[serde(default)]
        audience_confirmed: bool,
    },
}

fn default_true() -> bool {
    true
}

fn default_sample_rate() -> u32 {
    16_000
}

fn default_voice_duration_ms() -> u64 {
    1_500
}

fn default_wait_ms() -> u64 {
    12_000
}

fn default_page_limit() -> usize {
    50
}

fn default_mesh_mode() -> String {
    "balanced".into()
}

fn session(handle: u64) -> Result<Arc<Nip17Session>, EngineError> {
    sessions()
        .lock()
        .map_err(|_| EngineError::SessionClosed)?
        .get(&handle)
        .cloned()
        .ok_or(EngineError::SessionClosed)
}

fn engine(handle: u64) -> Result<Arc<RelayChatEngine>, EngineError> {
    engines()
        .lock()
        .map_err(|_| EngineError::SessionClosed)?
        .get(&handle)
        .cloned()
        .ok_or(EngineError::SessionClosed)
}

async fn dispatch(request: Request) -> Result<Value, EngineError> {
    match request {
        Request::Open { config } => {
            if sessions()
                .lock()
                .map_err(|_| EngineError::SessionClosed)?
                .len()
                >= MAX_SESSIONS
            {
                return Err(EngineError::ResourceLimit);
            }
            let session = Nip17Session::connect(Keys::generate(), config).await?;
            let handle = match allocate_handle() {
                Ok(handle) => handle,
                Err(_) => {
                    session.close().await;
                    return Err(EngineError::ResourceLimit);
                }
            };
            let result = json!({"handle":handle,"public_key":session.public_key().to_hex(),
                "npub":session.public_key().to_bech32().map_err(|_| EngineError::CryptoFailure)?,
                "crypto_suite":"nip17","storage":"memory-only","session_generation":1});
            let inserted = {
                let mut all = sessions().lock().map_err(|_| EngineError::SessionClosed)?;
                if all.len() >= MAX_SESSIONS {
                    false
                } else {
                    all.insert(handle, session.clone());
                    true
                }
            };
            if !inserted {
                session.close().await;
                return Err(EngineError::ResourceLimit);
            }
            Ok(result)
        }
        Request::ResolvePeer { input } => Ok(json!({"public_key":parse_peer(&input)?.to_hex()})),
        Request::Identity { handle } => {
            let session = session(handle)?;
            Ok(json!({"public_key":session.public_key().to_hex()}))
        }
        Request::Contacts { handle } => Ok(json!(session(handle)?.contacts().await?)),
        Request::History {
            handle,
            peer,
            limit,
        } => Ok(json!(
            session(handle)?
                .history(parse_peer(&peer)?, limit.clamp(1, 200))
                .await?
        )),
        Request::SendText {
            handle,
            peer,
            client_id,
            text,
        } => {
            let event_id = session(handle)?
                .send_text(parse_peer(&peer)?, &client_id, &text)
                .await?;
            Ok(json!({"event_id":event_id,"delivery":"relay_accepted"}))
        }
        Request::Close { handle } => {
            let removed = sessions()
                .lock()
                .map_err(|_| EngineError::SessionClosed)?
                .remove(&handle);
            if let Some(session) = removed {
                session.close().await;
            }
            Ok(json!({}))
        }

        // === Multi-Plane Engine Dispatch ===
        Request::EngineOpen { data_dir } => {
            if engines()
                .lock()
                .map_err(|_| EngineError::SessionClosed)?
                .len()
                >= MAX_ENGINES
            {
                return Err(EngineError::ResourceLimit);
            }
            let inst = RelayChatEngine::open_at_path(data_dir.as_deref())?;
            let handle = allocate_handle()?;
            let mut all = engines().lock().map_err(|_| EngineError::SessionClosed)?;
            if all.len() >= MAX_ENGINES {
                return Err(EngineError::ResourceLimit);
            }
            all.insert(handle, inst.clone());
            Ok(json!({
                "engine_handle": handle,
                "accounts": inst.store.list_accounts()?,
            }))
        }
        Request::EngineClose { engine_handle } => {
            let removed = engines()
                .lock()
                .map_err(|_| EngineError::SessionClosed)?
                .remove(&engine_handle);
            if let Some(inst) = removed {
                inst.shutdown().await;
            }
            Ok(json!({}))
        }
        Request::AccountsList { engine_handle } => {
            Ok(json!(engine(engine_handle)?.store.list_accounts()?))
        }
        Request::AccountsCreateNostr {
            engine_handle,
            display_name,
            endpoints,
        } => {
            let inst = engine(engine_handle)?;
            let acct = inst
                .store
                .create_nostr_account(display_name.as_deref(), endpoints)?;
            let activated = inst.activate_account(&acct.account_id).await?;
            Ok(json!(activated))
        }
        Request::AccountsImportNostr {
            engine_handle,
            mut secret_input,
            mut password,
            display_name,
            endpoints,
        } => {
            let inst = engine(engine_handle)?;
            let acct_res = inst.store.import_nostr_account(
                &secret_input,
                password.as_deref(),
                display_name.as_deref(),
                endpoints,
            );
            secret_input.zeroize();
            if let Some(ref mut pw) = password {
                pw.zeroize();
            }
            let acct = acct_res?;
            let activated = inst.activate_account(&acct.account_id).await?;
            Ok(json!(activated))
        }
        Request::AccountsCreateLocal {
            engine_handle,
            display_name,
        } => {
            let inst = engine(engine_handle)?;
            let acct = inst.store.create_local_account(display_name.as_deref())?;
            let activated = inst.activate_account(&acct.account_id).await?;
            Ok(json!(activated))
        }
        Request::AccountsActivate {
            engine_handle,
            account_id,
        } => {
            if account_id.trim().is_empty() || account_id.len() > 128 {
                return Err(EngineError::InvalidRequest);
            }
            Ok(json!(
                engine(engine_handle)?.activate_account(&account_id).await?
            ))
        }
        Request::AccountsLogout {
            engine_handle,
            account_id,
            erase_local_data,
        } => {
            if account_id.trim().is_empty() || account_id.len() > 128 {
                return Err(EngineError::InvalidRequest);
            }
            let inst = engine(engine_handle)?;
            inst.stop_account_runtimes(&account_id).await;
            if erase_local_data {
                inst.store.delete_account(&account_id)?;
                Ok(json!({"deleted": true}))
            } else {
                let bumped = inst.store.bump_session_generation(&account_id)?;
                Ok(json!({"deleted": false, "account": bumped}))
            }
        }
        Request::AccountsBackup {
            engine_handle,
            account_id,
            session_generation,
            mut passphrase,
        } => {
            let inst = engine(engine_handle)?;
            inst.verify_generation(&account_id, session_generation)?;
            let res = inst.store.export_backup(&account_id, &passphrase);
            passphrase.zeroize();
            let (bundle, mut ncryptsec) = res?;
            let out = json!({
                "encrypted_bundle": bundle,
                "ncryptsec": ncryptsec,
            });
            if let Some(ref mut nc) = ncryptsec {
                nc.zeroize();
            }
            Ok(out)
        }
        Request::AccountsRestore {
            engine_handle,
            mut passphrase,
            mut encrypted_bundle,
        } => {
            let inst = engine(engine_handle)?;
            let acct_res = inst.store.restore_backup(&passphrase, &encrypted_bundle);
            passphrase.zeroize();
            encrypted_bundle.zeroize();
            let acct = acct_res?;
            let activated = inst.activate_account(&acct.account_id).await?;
            Ok(json!(activated))
        }
        Request::EndpointsConfigure {
            engine_handle,
            account_id,
            session_generation,
            endpoints,
        } => {
            let inst = engine(engine_handle)?;
            inst.verify_generation(&account_id, session_generation)?;
            Ok(json!(
                inst.configure_endpoints(&account_id, endpoints).await?
            ))
        }
        Request::StateSnapshot {
            engine_handle,
            account_id,
            session_generation,
        } => {
            let inst = engine(engine_handle)?;
            inst.verify_generation(&account_id, session_generation)?;
            inst.snapshot(&account_id).await
        }
        Request::EventsWait {
            engine_handle,
            account_id,
            after_sequence,
            timeout_ms,
        } => {
            if let Some(ref aid) = account_id
                && (aid.trim().is_empty() || aid.len() > 128)
            {
                return Err(EngineError::InvalidRequest);
            }
            let inst = engine(engine_handle)?;
            let clamped_timeout_ms = timeout_ms.min(30_000);
            let events = inst
                .wait_events(account_id.as_deref(), after_sequence, clamped_timeout_ms)
                .await;
            Ok(json!(events))
        }
        Request::ConversationsList {
            engine_handle,
            account_id,
            session_generation,
            include_archived,
        } => {
            let inst = engine(engine_handle)?;
            inst.verify_generation(&account_id, session_generation)?;
            Ok(json!(
                inst.store
                    .list_conversations(&account_id, include_archived)?
            ))
        }
        Request::ConversationsSetArchived {
            engine_handle,
            account_id,
            session_generation,
            conversation_id,
            archived,
        } => {
            let inst = engine(engine_handle)?;
            inst.verify_generation(&account_id, session_generation)?;
            let updated =
                inst.store
                    .set_conversation_archived(&account_id, &conversation_id, archived)?;
            let acct = inst.store.get_account(&account_id)?;
            inst.emit_bridge_event(
                &account_id,
                acct.session_generation,
                "timelineChanged",
                json!({"conversation_id": conversation_id, "archived": archived}),
            );
            Ok(json!(updated))
        }
        Request::ConversationsDelete {
            engine_handle,
            account_id,
            session_generation,
            conversation_id,
        } => {
            let inst = engine(engine_handle)?;
            inst.verify_generation(&account_id, session_generation)?;
            inst.delete_conversation(&account_id, &conversation_id)
                .await?;
            Ok(json!({"deleted": true, "conversation_id": conversation_id}))
        }
        Request::ConversationsCreate {
            engine_handle,
            account_id,
            session_generation,
            plane,
            crypto_suite,
            kind,
            title,
            invitees,
        } => {
            let inst = engine(engine_handle)?;
            inst.verify_generation(&account_id, session_generation)?;
            Ok(json!(
                inst.create_conversation(
                    &account_id,
                    &plane,
                    &crypto_suite,
                    &kind,
                    &title,
                    &invitees
                )
                .await?
            ))
        }
        Request::ConversationsMembers {
            engine_handle,
            account_id,
            session_generation,
            conversation_id,
        } => {
            let inst = engine(engine_handle)?;
            inst.verify_generation(&account_id, session_generation)?;
            Ok(json!(
                inst.store
                    .list_participants(&account_id, &conversation_id)?
            ))
        }
        Request::ConversationsModifyMembership {
            engine_handle,
            account_id,
            session_generation,
            conversation_id,
            action,
            peer,
        } => {
            let inst = engine(engine_handle)?;
            inst.verify_generation(&account_id, session_generation)?;
            Ok(json!(
                inst.modify_marmot_membership(&account_id, &conversation_id, &action, &peer)
                    .await?
            ))
        }
        Request::MlsPublishKeyPackage {
            engine_handle,
            account_id,
            session_generation,
        } => {
            let inst = engine(engine_handle)?;
            inst.verify_generation(&account_id, session_generation)?;
            let (kp_ref, kp_b64) = inst.publish_mls_key_package(&account_id).await?;
            Ok(json!({"key_package_ref": kp_ref, "key_package_b64": kp_b64}))
        }
        Request::TimelinePage {
            engine_handle,
            account_id,
            session_generation,
            conversation_id,
            cursor,
            limit,
        } => {
            let inst = engine(engine_handle)?;
            inst.verify_generation(&account_id, session_generation)?;
            Ok(json!(inst.timeline_page(
                &account_id,
                &conversation_id,
                cursor.as_deref(),
                limit.clamp(1, 100)
            )?))
        }
        Request::MessagesSendText {
            engine_handle,
            account_id,
            session_generation,
            conversation_id,
            client_id,
            text,
            reply_to,
            expires_in_ms,
        } => {
            let inst = engine(engine_handle)?;
            inst.verify_generation(&account_id, session_generation)?;
            Ok(json!(
                inst.send_text_in_conversation(
                    &account_id,
                    &conversation_id,
                    &client_id,
                    &text,
                    reply_to.as_deref(),
                    expires_in_ms
                )
                .await?
            ))
        }
        Request::MessagesReact {
            engine_handle,
            account_id,
            session_generation,
            conversation_id,
            target_id,
            reaction,
        } => {
            let inst = engine(engine_handle)?;
            inst.verify_generation(&account_id, session_generation)?;
            Ok(json!(
                inst.react_to_message(&account_id, &conversation_id, &target_id, &reaction)
                    .await?
            ))
        }
        Request::MessagesEdit {
            engine_handle,
            account_id,
            session_generation,
            conversation_id,
            target_id,
            replacement_text,
        } => {
            let inst = engine(engine_handle)?;
            inst.verify_generation(&account_id, session_generation)?;
            Ok(json!(
                inst.edit_or_redact_message(
                    &account_id,
                    &conversation_id,
                    &target_id,
                    Some(&replacement_text)
                )
                .await?
            ))
        }
        Request::MessagesRedact {
            engine_handle,
            account_id,
            session_generation,
            conversation_id,
            target_id,
        } => {
            let inst = engine(engine_handle)?;
            inst.verify_generation(&account_id, session_generation)?;
            Ok(json!(
                inst.edit_or_redact_message(&account_id, &conversation_id, &target_id, None)
                    .await?
            ))
        }
        Request::MessagesMarkRead {
            engine_handle,
            account_id,
            session_generation,
            conversation_id,
            message_id,
        } => {
            let inst = engine(engine_handle)?;
            inst.verify_generation(&account_id, session_generation)?;
            inst.mark_message_read(&account_id, &conversation_id, &message_id)
                .await?;
            Ok(json!({}))
        }
        Request::MessagesSearch {
            engine_handle,
            account_id,
            session_generation,
            query,
            limit,
        } => {
            let inst = engine(engine_handle)?;
            inst.verify_generation(&account_id, session_generation)?;
            Ok(json!(inst.search_messages(
                &account_id,
                &query,
                limit.clamp(1, 100)
            )?))
        }
        Request::AttachmentsSend {
            engine_handle,
            account_id,
            session_generation,
            conversation_id,
            client_id,
            file_path,
            mime_type,
            expires_in_ms,
        } => {
            let inst = engine(engine_handle)?;
            inst.verify_generation(&account_id, session_generation)?;
            let (op, att) = inst
                .send_encrypted_attachment_expiring(
                    &account_id,
                    &conversation_id,
                    &client_id,
                    &file_path,
                    mime_type.as_deref(),
                    expires_in_ms,
                )
                .await?;
            Ok(json!({"operation": op, "attachment": att}))
        }
        Request::AttachmentsDownload {
            engine_handle,
            account_id,
            session_generation,
            attachment_id,
        } => {
            let inst = engine(engine_handle)?;
            inst.verify_generation(&account_id, session_generation)?;
            Ok(json!(
                inst.download_attachment(&account_id, &attachment_id)
                    .await?
            ))
        }
        Request::MeshStart {
            engine_handle,
            account_id,
            session_generation,
            mode,
            peer_udp_addrs,
        } => {
            let inst = engine(engine_handle)?;
            inst.verify_generation(&account_id, session_generation)?;
            Ok(json!(
                inst.start_mesh(&account_id, &mode, &peer_udp_addrs).await?
            ))
        }
        Request::MeshStop {
            engine_handle,
            account_id,
            session_generation,
        } => {
            let inst = engine(engine_handle)?;
            inst.verify_generation(&account_id, session_generation)?;
            Ok(json!(inst.stop_mesh(&account_id).await?))
        }
        Request::MeshStatus {
            engine_handle,
            account_id,
            session_generation,
        } => {
            let inst = engine(engine_handle)?;
            inst.verify_generation(&account_id, session_generation)?;
            Ok(json!(inst.mesh_status(&account_id).await?))
        }
        Request::MeshGenerateQr {
            engine_handle,
            account_id,
            session_generation,
            include_nostr_binding,
        } => {
            let inst = engine(engine_handle)?;
            inst.verify_generation(&account_id, session_generation)?;
            let qr =
                inst.mesh
                    .generate_qr_proof(&inst.store, &account_id, include_nostr_binding)?;
            Ok(json!({"qr_json": qr}))
        }
        Request::MeshVerifyQr {
            engine_handle,
            account_id,
            session_generation,
            qr_json,
            consent_nostr_binding,
        } => {
            let inst = engine(engine_handle)?;
            let acct = inst.verify_generation(&account_id, session_generation)?;
            let peer = inst.mesh.verify_qr_proof(
                &inst.store,
                &account_id,
                &qr_json,
                consent_nostr_binding,
            )?;
            inst.emit_bridge_event(
                &account_id,
                acct.session_generation,
                "peersChanged",
                json!({"peer_id": peer.peer_id, "trust": peer.trust}),
            );
            Ok(json!(peer))
        }
        Request::MeshIngestGattFrame {
            engine_handle,
            account_id,
            source_tag,
            frame_b64,
        } => {
            if account_id.trim().is_empty() || account_id.len() > 128 {
                return Err(EngineError::InvalidRequest);
            }
            let inst = engine(engine_handle)?;
            inst.verify_generation(&account_id, None)?;
            let raw = BASE64_STD
                .decode(frame_b64.trim())
                .map_err(|_| EngineError::InvalidRequest)?;
            if raw.is_empty() || raw.len() > 65_536 {
                return Err(EngineError::PayloadTooLarge);
            }
            inst.ingest_mesh_frame(&account_id, source_tag, &raw)
                .await?;
            Ok(json!({}))
        }
        Request::MeshDrainGattFrames { engine_handle } => {
            let inst = engine(engine_handle)?;
            Ok(json!(inst.drain_gatt_frames_b64()))
        }
        Request::PeersList {
            engine_handle,
            account_id,
            session_generation,
            plane,
        } => {
            let inst = engine(engine_handle)?;
            inst.verify_generation(&account_id, session_generation)?;
            Ok(json!(inst.list_peers(&account_id, plane.as_deref())?))
        }
        Request::PeersUpsert {
            engine_handle,
            account_id,
            session_generation,
            plane,
            external_id,
            name,
        } => {
            let inst = engine(engine_handle)?;
            let acct = inst.verify_generation(&account_id, session_generation)?;
            if !matches!(plane.as_str(), "nostr" | "relaymesh" | "bitchat") {
                return Err(EngineError::InvalidRequest);
            }
            let normalized = if plane == "nostr" {
                parse_peer(&external_id)?.to_hex()
            } else {
                let trimmed = external_id.trim();
                if trimmed.is_empty()
                    || trimmed.len() > 256
                    || trimmed.chars().any(char::is_control)
                {
                    return Err(EngineError::InvalidRecipient);
                }
                trimmed.to_owned()
            };
            let clean_name = name.and_then(|n| {
                let s: String = n
                    .trim()
                    .chars()
                    .filter(|c| !c.is_control())
                    .take(128)
                    .collect();
                (!s.is_empty()).then_some(s)
            });
            let peer = inst.store.upsert_peer(
                &account_id,
                &plane,
                &normalized,
                None,
                clean_name.as_deref(),
                None,
            )?;
            inst.emit_bridge_event(
                &account_id,
                acct.session_generation,
                "peersChanged",
                json!({"peer_id": peer.peer_id}),
            );
            Ok(json!(peer))
        }
        Request::PeersSetTrust {
            engine_handle,
            account_id,
            session_generation,
            peer_id,
            trust,
        } => {
            let inst = engine(engine_handle)?;
            let acct = inst.verify_generation(&account_id, session_generation)?;
            let peer = inst.store.set_peer_trust(&account_id, &peer_id, &trust)?;
            inst.emit_bridge_event(
                &account_id,
                acct.session_generation,
                "peersChanged",
                json!({"peer_id": peer.peer_id, "trust": peer.trust}),
            );
            Ok(json!(peer))
        }
        Request::CallsStart {
            engine_handle,
            account_id,
            session_generation,
            conversation_id,
            video,
        } => {
            let inst = engine(engine_handle)?;
            inst.verify_generation(&account_id, session_generation)?;
            Ok(json!(
                inst.start_call(&account_id, &conversation_id, video)
                    .await?
            ))
        }
        Request::CallsJoin {
            engine_handle,
            account_id,
            session_generation,
            call_id,
            conversation_id,
            mut invitation_capability,
        } => {
            let inst = engine(engine_handle)?;
            inst.verify_generation(&account_id, session_generation)?;
            let res = inst
                .join_call(
                    &account_id,
                    &call_id,
                    &conversation_id,
                    invitation_capability.as_deref(),
                )
                .await;
            if let Some(ref mut cap) = invitation_capability {
                cap.zeroize();
            }
            Ok(json!(res?))
        }
        Request::CallsEnd {
            engine_handle,
            account_id,
            session_generation,
            call_id,
            end_for_all,
        } => {
            let inst = engine(engine_handle)?;
            inst.verify_generation(&account_id, session_generation)?;
            Ok(json!(
                inst.end_call(&account_id, &call_id, end_for_all).await?
            ))
        }
        Request::CallsSetMute {
            engine_handle,
            account_id,
            session_generation,
            call_id,
            muted,
        } => {
            let inst = engine(engine_handle)?;
            inst.verify_generation(&account_id, session_generation)?;
            if !inst.calls.call_belongs_to_account(&call_id, &account_id) {
                return Err(EngineError::InvalidRequest);
            }
            Ok(json!(inst.calls.set_mute(&call_id, muted)?))
        }
        Request::CallsSetCamera {
            engine_handle,
            account_id,
            session_generation,
            call_id,
            camera_enabled,
        } => {
            let inst = engine(engine_handle)?;
            inst.verify_generation(&account_id, session_generation)?;
            if !inst.calls.call_belongs_to_account(&call_id, &account_id) {
                return Err(EngineError::InvalidRequest);
            }
            Ok(json!(inst.calls.set_camera(&call_id, camera_enabled)?))
        }
        Request::CallsRotateKeys {
            engine_handle,
            account_id,
            session_generation,
            call_id,
        } => {
            let inst = engine(engine_handle)?;
            inst.verify_generation(&account_id, session_generation)?;
            if !inst.calls.call_belongs_to_account(&call_id, &account_id) {
                return Err(EngineError::InvalidRequest);
            }
            Ok(json!(inst.calls.rotate_media_keys(&call_id)?))
        }
        Request::CallsEncryptFrame {
            engine_handle,
            account_id,
            session_generation,
            call_id,
            mut frame_b64,
        } => {
            let inst = engine(engine_handle)?;
            inst.verify_generation(&account_id, session_generation)?;
            if !inst.calls.call_belongs_to_account(&call_id, &account_id) {
                frame_b64.zeroize();
                return Err(EngineError::InvalidRequest);
            }
            let raw = Zeroizing::new(
                BASE64_STD
                    .decode(frame_b64.trim())
                    .map_err(|_| EngineError::InvalidRequest)?,
            );
            frame_b64.zeroize();
            if raw.is_empty() || raw.len() > 262_144 {
                return Err(EngineError::PayloadTooLarge);
            }
            let cipher_b64 = inst.calls.encrypt_media_frame(&call_id, &raw)?;
            Ok(json!({"ciphertext_b64": cipher_b64}))
        }
        Request::ServicesRegisterDevice {
            engine_handle,
            account_id,
            session_generation,
            platform,
        } => {
            let inst = engine(engine_handle)?;
            inst.verify_generation(&account_id, session_generation)?;
            inst.register_device(&account_id, &platform).await
        }
        Request::ServicesBootstrapRelays { service_url } => {
            if service_url.trim().is_empty() || service_url.len() > 512 {
                return Err(EngineError::InvalidRequest);
            }
            crate::calls::fetch_bootstrap_relays(&service_url).await
        }
        Request::SettingsPut {
            engine_handle,
            account_id,
            session_generation,
            name,
            value,
        } => {
            let inst = engine(engine_handle)?;
            inst.verify_generation(&account_id, session_generation)?;
            let rev = inst.store.put_setting(&account_id, &name, &value)?;
            Ok(json!({"revision": rev}))
        }
        Request::SettingsGet {
            engine_handle,
            account_id,
            session_generation,
            name,
        } => {
            let inst = engine(engine_handle)?;
            inst.verify_generation(&account_id, session_generation)?;
            let val = inst.store.get_setting(&account_id, &name)?;
            Ok(json!({"value": val}))
        }
        Request::AccountsConnectNip46 {
            engine_handle,
            mut bunker_uri,
            display_name,
            endpoints,
        } => {
            let inst = engine(engine_handle)?;
            let res = inst
                .connect_nip46_account(&bunker_uri, display_name.as_deref(), endpoints)
                .await;
            bunker_uri.zeroize();
            Ok(json!(res?))
        }
        Request::AccountsSetPin {
            engine_handle,
            account_id,
            session_generation,
            mut pin,
        } => {
            let inst = engine(engine_handle)?;
            inst.verify_generation(&account_id, session_generation)?;
            let res = inst.set_account_pin(&account_id, &pin);
            pin.zeroize();
            Ok(json!(res?))
        }
        Request::AccountsClearPin {
            engine_handle,
            account_id,
            session_generation,
            mut current_pin,
        } => {
            let inst = engine(engine_handle)?;
            inst.verify_generation(&account_id, session_generation)?;
            let res = inst.clear_account_pin(&account_id, &current_pin);
            current_pin.zeroize();
            Ok(json!(res?))
        }
        Request::AccountsLock {
            engine_handle,
            account_id,
        } => {
            if account_id.trim().is_empty() || account_id.len() > 128 {
                return Err(EngineError::InvalidRequest);
            }
            let inst = engine(engine_handle)?;
            Ok(json!(inst.lock_account(&account_id).await?))
        }
        Request::AccountsUnlock {
            engine_handle,
            account_id,
            mut pin,
        } => {
            if account_id.trim().is_empty() || account_id.len() > 128 {
                pin.zeroize();
                return Err(EngineError::InvalidRequest);
            }
            let inst = engine(engine_handle)?;
            let res = inst.unlock_account(&account_id, &pin).await;
            pin.zeroize();
            Ok(json!(res?))
        }
        Request::ProfilePublish {
            engine_handle,
            account_id,
            session_generation,
            profile,
        } => {
            let inst = engine(engine_handle)?;
            inst.verify_generation(&account_id, session_generation)?;
            inst.publish_profile(&account_id, &profile).await
        }
        Request::ProfileFetch {
            engine_handle,
            account_id,
            session_generation,
            pubkey,
        } => {
            let inst = engine(engine_handle)?;
            inst.verify_generation(&account_id, session_generation)?;
            Ok(json!(inst.fetch_profile(&account_id, &pubkey).await?))
        }
        Request::ContactsPublish {
            engine_handle,
            account_id,
            session_generation,
        } => {
            let inst = engine(engine_handle)?;
            inst.verify_generation(&account_id, session_generation)?;
            inst.publish_contacts(&account_id).await
        }
        Request::ContactsSync {
            engine_handle,
            account_id,
            session_generation,
        } => {
            let inst = engine(engine_handle)?;
            inst.verify_generation(&account_id, session_generation)?;
            Ok(json!(inst.sync_contacts(&account_id).await?))
        }
        Request::Nip05Resolve { identifier } => {
            if identifier.trim().is_empty() || identifier.len() > 320 {
                return Err(EngineError::InvalidRequest);
            }
            Ok(json!(
                verify_nip05_identifier(&identifier, None, true).await?
            ))
        }
        Request::RelaysPublishNip65 {
            engine_handle,
            account_id,
            session_generation,
            relays,
        } => {
            let inst = engine(engine_handle)?;
            inst.verify_generation(&account_id, session_generation)?;
            inst.publish_nip65_relays(&account_id, &relays).await
        }
        Request::RelaysFetchNip65 {
            engine_handle,
            account_id,
            session_generation,
            pubkey,
        } => {
            let inst = engine(engine_handle)?;
            inst.verify_generation(&account_id, session_generation)?;
            Ok(json!(inst.fetch_nip65_relays(&account_id, &pubkey).await?))
        }
        Request::DevicesListLocal {
            engine_handle,
            account_id,
            session_generation,
        } => {
            let inst = engine(engine_handle)?;
            inst.verify_generation(&account_id, session_generation)?;
            Ok(json!(inst.store.list_local_devices(&account_id)?))
        }
        Request::DevicesRevokeLocal {
            engine_handle,
            account_id,
            session_generation,
            device_id,
        } => {
            let inst = engine(engine_handle)?;
            inst.verify_generation(&account_id, session_generation)?;
            Ok(json!(
                inst.store.revoke_local_device(&account_id, &device_id)?
            ))
        }
        Request::DevicesPairExport {
            engine_handle,
            account_id,
            session_generation,
            include_account_keys,
        } => {
            let inst = engine(engine_handle)?;
            inst.verify_generation(&account_id, session_generation)?;
            inst.export_device_pairing(&account_id, include_account_keys)
        }
        Request::DevicesPairAccept {
            engine_handle,
            account_id,
            mut pairing_token,
        } => {
            let inst = engine(engine_handle)?;
            if let Some(ref aid) = account_id {
                if aid.trim().is_empty() || aid.len() > 128 {
                    pairing_token.zeroize();
                    return Err(EngineError::InvalidRequest);
                }
                if let Err(err) = inst.verify_generation(aid, None) {
                    pairing_token.zeroize();
                    return Err(err);
                }
            }
            let res = inst
                .accept_device_pairing(account_id.as_deref(), &pairing_token)
                .await;
            pairing_token.zeroize();
            res
        }
        Request::AttachmentsDelete {
            engine_handle,
            account_id,
            session_generation,
            attachment_id,
        } => {
            let inst = engine(engine_handle)?;
            inst.verify_generation(&account_id, session_generation)?;
            inst.delete_attachment(&account_id, &attachment_id).await?;
            Ok(json!({"deleted": true, "attachment_id": attachment_id}))
        }
        Request::AttachmentsSendVoiceNote {
            engine_handle,
            account_id,
            session_generation,
            conversation_id,
            client_id,
            pcm_b64,
            pcm_path,
            sample_rate_hz,
            duration_ms,
            expires_in_ms,
        } => {
            let inst = engine(engine_handle)?;
            inst.verify_generation(&account_id, session_generation)?;
            let pcm_or_wav = if let Some(path) = pcm_path.filter(|s| !s.trim().is_empty()) {
                let p = std::path::Path::new(path.trim());
                let meta = std::fs::symlink_metadata(p).map_err(|_| EngineError::InvalidRequest)?;
                if meta.file_type().is_symlink() || !meta.is_file() {
                    return Err(EngineError::InvalidRequest);
                }
                if meta.len() == 0 || meta.len() > 25 * 1024 * 1024 {
                    return Err(EngineError::PayloadTooLarge);
                }
                Some(std::fs::read(p).map_err(|_| EngineError::InvalidRequest)?)
            } else if let Some(mut b64) = pcm_b64.filter(|s| !s.trim().is_empty()) {
                if b64.trim().len() > MAX_MEDIA_ENGINE_REQUEST_BYTES {
                    b64.zeroize();
                    return Err(EngineError::PayloadTooLarge);
                }
                let decoded_res = BASE64_STD.decode(b64.trim());
                b64.zeroize();
                let decoded = decoded_res.map_err(|_| EngineError::InvalidRequest)?;
                if decoded.is_empty() || decoded.len() > MAX_MEDIA_ENGINE_REQUEST_BYTES {
                    return Err(EngineError::PayloadTooLarge);
                }
                Some(decoded)
            } else {
                None
            };
            let (op, att) = inst
                .send_voice_note_expiring(
                    &account_id,
                    &conversation_id,
                    &client_id,
                    pcm_or_wav,
                    sample_rate_hz,
                    duration_ms,
                    expires_in_ms,
                )
                .await?;
            Ok(json!({"operation": op, "attachment": att}))
        }
        Request::MeshSetCourierPolicy {
            engine_handle,
            account_id,
            session_generation,
            opt_in,
        } => {
            let inst = engine(engine_handle)?;
            inst.verify_generation(&account_id, session_generation)?;
            inst.mesh
                .set_courier_enabled(&inst.store, &account_id, opt_in)?;
            Ok(json!(inst.mesh_status(&account_id).await?))
        }
        Request::CallsReject {
            engine_handle,
            account_id,
            session_generation,
            call_id,
            busy,
        } => {
            let inst = engine(engine_handle)?;
            inst.verify_generation(&account_id, session_generation)?;
            if !inst.calls.call_belongs_to_account(&call_id, &account_id) {
                return Err(EngineError::InvalidRequest);
            }
            Ok(json!(inst.reject_call(&account_id, &call_id, busy).await?))
        }
        Request::CallsUpdateMembership {
            engine_handle,
            account_id,
            session_generation,
            call_id,
            add_participants,
            remove_participants,
        } => {
            let inst = engine(engine_handle)?;
            inst.verify_generation(&account_id, session_generation)?;
            Ok(json!(
                inst.update_call_membership(
                    &account_id,
                    &call_id,
                    &add_participants,
                    &remove_participants,
                )
                .await?
            ))
        }
        Request::CallsDecryptFrame {
            engine_handle,
            account_id,
            session_generation,
            call_id,
            ciphertext_b64,
        } => {
            let inst = engine(engine_handle)?;
            inst.verify_generation(&account_id, session_generation)?;
            if !inst.calls.call_belongs_to_account(&call_id, &account_id) {
                return Err(EngineError::InvalidRequest);
            }
            let plain = Zeroizing::new(inst.calls.decrypt_media_frame(&call_id, &ciphertext_b64)?);
            Ok(json!({"frame_b64": BASE64_STD.encode(&*plain)}))
        }
        Request::CallsSendMeshFrame {
            engine_handle,
            account_id,
            session_generation,
            call_id,
            mut frame_b64,
        } => {
            let inst = engine(engine_handle)?;
            inst.verify_generation(&account_id, session_generation)?;
            if !inst.calls.call_belongs_to_account(&call_id, &account_id) {
                frame_b64.zeroize();
                return Err(EngineError::InvalidRequest);
            }
            let raw = Zeroizing::new(
                BASE64_STD
                    .decode(frame_b64.trim())
                    .map_err(|_| EngineError::InvalidRequest)?,
            );
            frame_b64.zeroize();
            if raw.is_empty() || raw.len() > 262_144 {
                return Err(EngineError::PayloadTooLarge);
            }
            let sent_frames = inst
                .send_call_mesh_frame(&account_id, &call_id, &raw)
                .await?;
            Ok(json!({"sent_frames": sent_frames}))
        }
        Request::ServicesRefreshSession {
            engine_handle,
            account_id,
            session_generation,
        } => {
            let inst = engine(engine_handle)?;
            inst.verify_generation(&account_id, session_generation)?;
            inst.aux_refresh_session(&account_id).await
        }
        Request::ServicesRevokeCurrentSession {
            engine_handle,
            account_id,
            session_generation,
        } => {
            let inst = engine(engine_handle)?;
            inst.verify_generation(&account_id, session_generation)?;
            inst.aux_revoke_current_session(&account_id).await
        }
        Request::ServicesListDevices {
            engine_handle,
            account_id,
            session_generation,
        } => {
            let inst = engine(engine_handle)?;
            inst.verify_generation(&account_id, session_generation)?;
            inst.aux_list_devices(&account_id).await
        }
        Request::ServicesRenameDevice {
            engine_handle,
            account_id,
            session_generation,
            device_id,
            label,
            expected_revision,
        } => {
            let inst = engine(engine_handle)?;
            inst.verify_generation(&account_id, session_generation)?;
            inst.aux_rename_device(&account_id, &device_id, &label, expected_revision)
                .await
        }
        Request::ServicesRevokeDevice {
            engine_handle,
            account_id,
            session_generation,
            device_id,
        } => {
            let inst = engine(engine_handle)?;
            inst.verify_generation(&account_id, session_generation)?;
            inst.aux_revoke_device(&account_id, &device_id).await
        }
        Request::ServicesUpsertPush {
            engine_handle,
            account_id,
            session_generation,
            device_id,
            platform,
            mut token,
        } => {
            let inst = engine(engine_handle)?;
            inst.verify_generation(&account_id, session_generation)?;
            let res = inst
                .aux_upsert_push(&account_id, &device_id, &platform, &token)
                .await;
            token.zeroize();
            res
        }
        Request::ServicesDeletePush {
            engine_handle,
            account_id,
            session_generation,
            device_id,
        } => {
            let inst = engine(engine_handle)?;
            inst.verify_generation(&account_id, session_generation)?;
            inst.aux_delete_push(&account_id, &device_id).await
        }
        Request::ServicesGetPreferences {
            engine_handle,
            account_id,
            session_generation,
        } => {
            let inst = engine(engine_handle)?;
            inst.verify_generation(&account_id, session_generation)?;
            inst.aux_get_preferences(&account_id).await
        }
        Request::ServicesPutPreferences {
            engine_handle,
            account_id,
            session_generation,
            expected_revision,
            preferences,
        } => {
            let inst = engine(engine_handle)?;
            inst.verify_generation(&account_id, session_generation)?;
            inst.aux_put_preferences(&account_id, expected_revision, &preferences)
                .await
        }
        Request::ServicesSubmitDiagnostics {
            engine_handle,
            account_id,
            session_generation,
            summary,
            entries,
        } => {
            let inst = engine(engine_handle)?;
            inst.verify_generation(&account_id, session_generation)?;
            inst.aux_submit_diagnostics(&account_id, &summary, &entries)
                .await
        }
        Request::MaintenanceSweep {
            engine_handle,
            account_id,
            session_generation,
        } => {
            let inst = engine(engine_handle)?;
            inst.verify_generation(&account_id, session_generation)?;
            let purged = inst.store.sweep_expired(&account_id)?;
            Ok(json!({"purged_messages": purged}))
        }
        Request::OutboxFlush {
            engine_handle,
            account_id,
            session_generation,
        } => {
            let inst = engine(engine_handle)?;
            inst.verify_generation(&account_id, session_generation)?;
            inst.flush_outbox(&account_id).await
        }
        Request::ServicesWakePush {
            engine_handle,
            account_id,
            session_generation,
            recipients,
            reason,
        } => {
            let inst = engine(engine_handle)?;
            inst.verify_generation(&account_id, session_generation)?;
            inst.aux_wake_push(&account_id, &recipients, reason.as_deref())
                .await
        }
        Request::ConversationsPin {
            engine_handle,
            account_id,
            session_generation,
            conversation_id,
            pinned,
        } => {
            let inst = engine(engine_handle)?;
            inst.verify_generation(&account_id, session_generation)?;
            Ok(json!(inst.set_conversation_pinned(
                &account_id,
                &conversation_id,
                pinned,
            )?))
        }
        Request::ConversationsMute {
            engine_handle,
            account_id,
            session_generation,
            conversation_id,
            muted,
        } => {
            let inst = engine(engine_handle)?;
            inst.verify_generation(&account_id, session_generation)?;
            Ok(json!(inst.set_conversation_muted(
                &account_id,
                &conversation_id,
                muted,
            )?))
        }
        Request::MeshListBindings {
            engine_handle,
            account_id,
            session_generation,
        } => {
            let inst = engine(engine_handle)?;
            inst.verify_generation(&account_id, session_generation)?;
            Ok(json!(inst.list_identity_bindings(&account_id)?))
        }
        Request::MeshRevokeBinding {
            engine_handle,
            account_id,
            session_generation,
            binding_id,
        } => {
            let inst = engine(engine_handle)?;
            inst.verify_generation(&account_id, session_generation)?;
            let revoked = inst.revoke_identity_binding(&account_id, &binding_id)?;
            Ok(json!({"revoked": revoked, "binding_id": binding_id}))
        }
        Request::MessagesShareCrossPlane {
            engine_handle,
            account_id,
            session_generation,
            source_message_id,
            target_conversation_id,
            client_id,
            audience_confirmed,
        } => {
            let inst = engine(engine_handle)?;
            inst.verify_generation(&account_id, session_generation)?;
            Ok(json!(
                inst.share_message_cross_plane(
                    &account_id,
                    &source_message_id,
                    &target_conversation_id,
                    &client_id,
                    audience_confirmed,
                )
                .await?
            ))
        }
    }
}

#[derive(Deserialize)]
struct CommandHeader {
    command: String,
}

fn allows_large_engine_payload(bytes: &[u8]) -> bool {
    if bytes.len() > MAX_MEDIA_ENGINE_REQUEST_BYTES {
        return false;
    }
    let Ok(header) = serde_json::from_slice::<CommandHeader>(bytes) else {
        return false;
    };
    matches!(
        header.command.as_str(),
        "attachments_send_voice_note"
            | "attachments.sendVoiceNote"
            | "accounts_restore"
            | "accounts.restore"
            | "calls_encrypt_frame"
            | "calls.encryptFrame"
            | "calls_decrypt_frame"
            | "calls.decryptFrame"
            | "calls_send_mesh_frame"
            | "calls.sendMeshFrame"
            | "mesh_ingest_gatt_frame"
            | "mesh.ingestGattFrame"
    )
}

pub fn request_json(bytes: &[u8]) -> String {
    let result = std::panic::catch_unwind(|| {
        if bytes.len() > MAX_MEDIA_ENGINE_REQUEST_BYTES
            || (bytes.len() > MAX_REQUEST_BYTES && !allows_large_engine_payload(bytes))
        {
            return json!({"ok":false,"error":"payload_too_large"});
        }
        let request: Request = match serde_json::from_slice(bytes) {
            Ok(request) => request,
            Err(_) => return json!({"ok":false,"error":"invalid_request"}),
        };
        match runtime().block_on(dispatch(request)) {
            Ok(result) => json!({"ok":true,"result":result}),
            Err(error) => json!({"ok":false,"error":error}),
        }
    })
    .unwrap_or_else(|_| json!({"ok":false,"error":"internal_error"}));
    result.to_string()
}

/// # Safety
/// `data` must point to `length` readable bytes. The returned allocation must
/// be freed exactly once with `relaychat_nostr_free`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn relaychat_nostr_request(data: *const u8, length: usize) -> *mut c_char {
    let result = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
        if data.is_null() {
            r#"{"ok":false,"error":"invalid_request"}"#.to_owned()
        } else if length > MAX_MEDIA_ENGINE_REQUEST_BYTES {
            r#"{"ok":false,"error":"payload_too_large"}"#.to_owned()
        } else if length == 0 {
            request_json(&[])
        } else {
            request_json(unsafe { std::slice::from_raw_parts(data, length) })
        }
    }))
    .unwrap_or_else(|_| r#"{"ok":false,"error":"internal_error"}"#.to_owned());
    match CString::new(result) {
        Ok(cstr) => cstr.into_raw(),
        Err(_) => CString::from(c"{\"ok\":false,\"error\":\"internal_error\"}").into_raw(),
    }
}

/// # Safety
/// `value` must be null or an allocation returned by `relaychat_nostr_request`
/// that has not already been freed.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn relaychat_nostr_free(value: *mut c_char) {
    if !value.is_null() {
        let _ = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
            drop(unsafe { CString::from_raw(value) });
        }));
    }
}
