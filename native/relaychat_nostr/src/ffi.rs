use std::collections::HashMap;
use std::ffi::{CString, c_char};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex, OnceLock};

use base64::Engine;
use base64::engine::general_purpose::STANDARD as BASE64_STD;
use serde::Deserialize;
use serde_json::{Value, json};
use tokio::runtime::{Builder, Runtime};
use zeroize::Zeroizing;

use crate::engine::RelayChatEngine;
use crate::nostr_ext::{ProfileMetadataDto, RelayPolicyEntryDto, verify_nip05_identifier};
use crate::session::{EngineError, parse_peer};
use crate::store::EndpointConfig;

const MAX_REQUEST_BYTES: usize = 65_536;
const MAX_MEDIA_ENGINE_REQUEST_BYTES: usize = 4 * 1024 * 1024;
const MAX_ENGINES: usize = 16;

static ENGINES: OnceLock<Mutex<HashMap<u64, Arc<RelayChatEngine>>>> = OnceLock::new();
static RUNTIME: OnceLock<Runtime> = OnceLock::new();
static PANIC_HOOK_INSTALLED: OnceLock<()> = OnceLock::new();
static NEXT_HANDLE: AtomicU64 = AtomicU64::new(1);

fn install_sanitized_panic_hook() {
    PANIC_HOOK_INSTALLED.get_or_init(|| {
        std::panic::set_hook(Box::new(|info| {
            // Issue #42: Emit strictly location-only panic metadata (never
            // payload strings that might contain keys or decrypted text).
            let loc = info
                .location()
                .map(|l| format!("{}:{}:{}", l.file(), l.line(), l.column()))
                .unwrap_or_else(|| "unknown".to_owned());
            eprintln!("{{\"event\":\"rust_panic\",\"location\":\"{loc}\"}}");
        }));
    });
}

fn engines() -> &'static Mutex<HashMap<u64, Arc<RelayChatEngine>>> {
    ENGINES.get_or_init(|| Mutex::new(HashMap::new()))
}

fn runtime() -> &'static Runtime {
    install_sanitized_panic_hook();
    crate::ensure_crypto_provider();
    RUNTIME.get_or_init(|| {
        // Mobile phones benefit from fewer idle Tokio workers & shorter blocking-pool
        // keepalive to cut kernel thread stacks, scheduler wakeups, and PSS RAM.
        #[cfg(any(target_os = "android", target_os = "ios"))]
        let workers = 2usize;
        #[cfg(not(any(target_os = "android", target_os = "ios")))]
        let workers = 4usize;

        Builder::new_multi_thread()
            .worker_threads(workers)
            .max_blocking_threads(4)
            .thread_keep_alive(std::time::Duration::from_secs(15))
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
    ResolvePeer {
        input: String,
    },

    // === Full Multi-Plane RelayChatEngine Bridge Commands ===
    EngineOpen {
        #[serde(default)]
        data_dir: Option<String>,
        #[serde(default)]
        vault_kek_b64: Option<String>,
        #[serde(default)]
        require_kek: bool,
    },
    EngineClose {
        engine_handle: u64,
    },
    EngineSetPowerState {
        engine_handle: u64,
        backgrounded: bool,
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
        #[serde(default)]
        current_pin: Option<String>,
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
        #[serde(default)]
        thumbnail_b64: Option<String>,
    },
    AttachmentsCancelUpload {
        engine_handle: u64,
        account_id: String,
        session_generation: u64,
        client_id: String,
    },
    AttachmentsEvictCache {
        engine_handle: u64,
        account_id: String,
        #[serde(default)]
        session_generation: Option<u64>,
        attachment_id: String,
    },
    AttachmentsDownload {
        engine_handle: u64,
        account_id: String,
        #[serde(default)]
        session_generation: Option<u64>,
        attachment_id: String,
    },
    AttachmentsReadBytes {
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
    MeshEncodeLoraFrame {
        engine_handle: u64,
        account_id: String,
        #[serde(default)]
        session_generation: Option<u64>,
        text: String,
        #[serde(default)]
        hop_ttl: Option<u8>,
    },
    MeshIngestLoraFrame {
        engine_handle: u64,
        account_id: String,
        #[serde(default)]
        session_generation: Option<u64>,
        frame_b64: String,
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
        #[serde(default)]
        current_pin: Option<String>,
    },
    AccountsClearPin {
        engine_handle: u64,
        account_id: String,
        #[serde(default)]
        session_generation: Option<u64>,
        current_pin: String,
    },
    AccountsVerifyPin {
        engine_handle: u64,
        account_id: String,
        #[serde(default)]
        session_generation: Option<u64>,
        pin: String,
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
        #[serde(default)]
        current_pin: Option<String>,
        #[serde(default)]
        passphrase: Option<String>,
    },
    DevicesPairAccept {
        engine_handle: u64,
        #[serde(default)]
        account_id: Option<String>,
        pairing_token: String,
        #[serde(default)]
        passphrase: String,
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
        #[serde(default)]
        pcm16: bool,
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
    #[serde(alias = "conversations.rename")]
    ConversationsRename {
        engine_handle: u64,
        account_id: String,
        #[serde(default)]
        session_generation: Option<u64>,
        conversation_id: String,
        title: String,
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
    #[serde(alias = "accounts.setDuressPin")]
    AccountsSetDuressPin {
        engine_handle: u64,
        account_id: String,
        #[serde(default)]
        session_generation: Option<u64>,
        primary_pin: String,
        duress_pin: String,
        #[serde(default = "default_duress_action")]
        action: String,
    },
    #[serde(alias = "accounts.clearDuressPin")]
    AccountsClearDuressPin {
        engine_handle: u64,
        account_id: String,
        #[serde(default)]
        session_generation: Option<u64>,
        primary_pin: String,
    },
    #[serde(alias = "accounts.hasDuressPin")]
    AccountsHasDuressPin {
        engine_handle: u64,
        account_id: String,
        #[serde(default)]
        session_generation: Option<u64>,
    },
    #[serde(alias = "proxy.test")]
    ProxyTest {
        engine_handle: u64,
        account_id: String,
        #[serde(default)]
        session_generation: Option<u64>,
        #[serde(default)]
        proxy_url: Option<String>,
    },
    #[serde(alias = "diagnostics.run")]
    DiagnosticsRun {
        engine_handle: u64,
        account_id: String,
        #[serde(default)]
        session_generation: Option<u64>,
    },
    #[serde(alias = "peers.safetyNumber")]
    PeersSafetyNumber {
        engine_handle: u64,
        account_id: String,
        #[serde(default)]
        session_generation: Option<u64>,
        peer_key: String,
        #[serde(default)]
        plane: Option<String>,
    },
    #[serde(alias = "mesh.sendSos")]
    MeshSendSos {
        engine_handle: u64,
        account_id: String,
        #[serde(default)]
        session_generation: Option<u64>,
        #[serde(default)]
        note: String,
        #[serde(default)]
        lat: Option<f64>,
        #[serde(default)]
        lon: Option<f64>,
        #[serde(default)]
        accuracy_m: Option<f64>,
    },
}

fn default_duress_action() -> String {
    "wipe".into()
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
        Request::ResolvePeer { input } => Ok(json!({"public_key":parse_peer(&input)?.to_hex()})),

        // === Multi-Plane Engine Dispatch ===
        Request::EngineOpen {
            data_dir,
            vault_kek_b64,
            require_kek,
        } => {
            if engines()
                .lock()
                .map_err(|_| EngineError::SessionClosed)?
                .len()
                >= MAX_ENGINES
            {
                return Err(EngineError::ResourceLimit);
            }
            let vault_kek: Option<Zeroizing<[u8; 32]>> = match vault_kek_b64
                .map(Zeroizing::new)
                .filter(|s| !s.trim().is_empty())
            {
                Some(b64) => {
                    let raw = Zeroizing::new(
                        BASE64_STD
                            .decode(b64.trim())
                            .map_err(|_| EngineError::InvalidRequest)?,
                    );
                    if raw.len() != 32 {
                        return Err(EngineError::InvalidRequest);
                    }
                    let mut arr = Zeroizing::new([0u8; 32]);
                    arr.copy_from_slice(&raw);
                    Some(arr)
                }
                None => None,
            };
            let inst = RelayChatEngine::open_at_path_with_kek_policy(
                data_dir.as_deref(),
                vault_kek.as_deref().copied(),
                require_kek,
            )?;
            let handle = match allocate_handle() {
                Ok(handle) => handle,
                Err(_) => {
                    inst.shutdown().await;
                    return Err(EngineError::ResourceLimit);
                }
            };
            let inserted = {
                let mut all = engines().lock().map_err(|_| EngineError::SessionClosed)?;
                if all.len() >= MAX_ENGINES {
                    false
                } else {
                    all.insert(handle, inst.clone());
                    true
                }
            };
            if !inserted {
                inst.shutdown().await;
                return Err(EngineError::ResourceLimit);
            }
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
        Request::EngineSetPowerState {
            engine_handle,
            backgrounded,
        } => {
            let inst = engine(engine_handle)?;
            let affected = inst.set_power_state(backgrounded).await;
            Ok(json!({
                "backgrounded": backgrounded,
                "affected_runtimes": affected,
            }))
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
            secret_input,
            password,
            display_name,
            endpoints,
        } => {
            let secret_input = Zeroizing::new(secret_input);
            let password = password.map(Zeroizing::new);
            let inst = engine(engine_handle)?;
            let acct = inst.store.import_nostr_account(
                &secret_input,
                password.as_deref().map(String::as_str),
                display_name.as_deref(),
                endpoints,
            )?;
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
            passphrase,
            current_pin,
        } => {
            let passphrase = Zeroizing::new(passphrase);
            let current_pin = current_pin.map(Zeroizing::new);
            let inst = engine(engine_handle)?;
            inst.verify_generation(&account_id, session_generation)?;
            let (bundle, ncryptsec) = inst.store.export_backup(
                &account_id,
                &passphrase,
                current_pin.as_deref().map(String::as_str),
            )?;
            let ncryptsec = ncryptsec.map(Zeroizing::new);
            Ok(json!({
                "encrypted_bundle": bundle,
                "ncryptsec": ncryptsec.as_deref(),
            }))
        }
        Request::AccountsRestore {
            engine_handle,
            passphrase,
            encrypted_bundle,
        } => {
            let passphrase = Zeroizing::new(passphrase);
            let encrypted_bundle = Zeroizing::new(encrypted_bundle);
            let inst = engine(engine_handle)?;
            let acct = inst.store.restore_backup(&passphrase, &encrypted_bundle)?;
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
            let account = inst.verify_generation(&account_id, session_generation)?;
            let matches = inst.search_messages(&account_id, &query, limit.clamp(1, 100))?;
            // The account may have been locked and reopened between history pages.
            inst.verify_generation(&account_id, Some(account.session_generation))?;
            Ok(json!(matches))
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
            thumbnail_b64,
        } => {
            let inst = engine(engine_handle)?;
            inst.verify_generation(&account_id, session_generation)?;
            let (op, att) = inst
                .send_encrypted_attachment_with_thumbnail(
                    &account_id,
                    &conversation_id,
                    &client_id,
                    &file_path,
                    mime_type.as_deref(),
                    expires_in_ms,
                    thumbnail_b64.as_deref(),
                )
                .await?;
            Ok(json!({"operation": op, "attachment": att}))
        }
        Request::AttachmentsCancelUpload {
            engine_handle,
            account_id,
            session_generation,
            client_id,
        } => {
            let inst = engine(engine_handle)?;
            inst.verify_generation(&account_id, Some(session_generation))?;
            Ok(json!({"cancelled":inst.cancel_upload(&account_id,session_generation,&client_id)}))
        }
        Request::AttachmentsEvictCache {
            engine_handle,
            account_id,
            session_generation,
            attachment_id,
        } => {
            let inst = engine(engine_handle)?;
            inst.verify_generation(&account_id, session_generation)?;
            Ok(json!({"evicted": inst.store.evict_attachment_cache(&account_id, &attachment_id)?}))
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
        Request::AttachmentsReadBytes {
            engine_handle,
            account_id,
            session_generation,
            attachment_id,
        } => {
            let inst = engine(engine_handle)?;
            inst.verify_generation(&account_id, session_generation)?;
            let plain = inst
                .store
                .read_cached_attachment_bytes(&account_id, &attachment_id)?;
            Ok(json!({"bytes_b64": BASE64_STD.encode(&*plain)}))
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
        Request::MeshEncodeLoraFrame {
            engine_handle,
            account_id,
            session_generation,
            text,
            hop_ttl,
        } => {
            let inst = engine(engine_handle)?;
            inst.verify_generation(&account_id, session_generation)?;
            let bytes = inst.encode_lora_frame_for_account(
                &account_id,
                &text,
                hop_ttl.unwrap_or(crate::mesh::DEFAULT_MESH_HOPS),
            )?;
            Ok(json!({
                "frame_b64": BASE64_STD.encode(&bytes),
                "bytes": bytes.len(),
                "max_bytes": crate::mesh::LORA_MAX_FRAME_BYTES,
            }))
        }
        Request::MeshIngestLoraFrame {
            engine_handle,
            account_id,
            session_generation,
            frame_b64,
        } => {
            let inst = engine(engine_handle)?;
            inst.verify_generation(&account_id, session_generation)?;
            let raw = BASE64_STD
                .decode(frame_b64.trim())
                .map_err(|_| EngineError::InvalidRequest)?;
            let msg = inst.ingest_lora_frame_for_account(&account_id, &raw)?;
            Ok(json!({
                "ingested": msg.is_some(),
                "message": msg,
            }))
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
            invitation_capability,
        } => {
            let invitation_capability = invitation_capability.map(Zeroizing::new);
            let inst = engine(engine_handle)?;
            inst.verify_generation(&account_id, session_generation)?;
            let res = inst
                .join_call(
                    &account_id,
                    &call_id,
                    &conversation_id,
                    invitation_capability.as_deref().map(String::as_str),
                )
                .await?;
            Ok(json!(res))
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
            frame_b64,
        } => {
            let frame_b64 = Zeroizing::new(frame_b64);
            let inst = engine(engine_handle)?;
            inst.verify_generation(&account_id, session_generation)?;
            if !inst.calls.call_belongs_to_account(&call_id, &account_id) {
                return Err(EngineError::InvalidRequest);
            }
            let raw = Zeroizing::new(
                BASE64_STD
                    .decode(frame_b64.trim())
                    .map_err(|_| EngineError::InvalidRequest)?,
            );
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
            if name.trim().is_empty()
                || name.len() > 128
                || name.chars().any(char::is_control)
                || value.len() > 65_536
            {
                return Err(EngineError::InvalidRequest);
            }
            let inst = engine(engine_handle)?;
            inst.verify_generation(&account_id, session_generation)?;
            let parsed_proxy = if name == "endpoint_proxy_url" {
                crate::engine::parse_socks5_proxy_addr(&value)?
            } else {
                None
            };
            let rev = if name.starts_with("draft:")
                || matches!(name.as_str(), "starred_messages" | "privacy.personal_sync")
            {
                inst.put_personal_setting(&account_id, session_generation, &name, &value)?
            } else {
                inst.store.put_setting(&account_id, &name, &value)?
            };
            if name == "endpoint_proxy_url" {
                let proxy_enabled = parsed_proxy.is_some();
                crate::set_active_socks5_proxy(Some(&account_id), parsed_proxy);
                if proxy_enabled {
                    inst.stop_udp_multicast_discovery(&account_id).await;
                }
                let endpoints = inst.store.get_endpoints(&account_id)?;
                inst.configure_endpoints(&account_id, endpoints).await?;
            } else if name.starts_with("pinned_msg:")
                || name.starts_with("group_announcement:")
                || matches!(name.as_str(), "privacy.dm_policy" | "privacy.nip13_min_pow")
            {
                let now_secs = nostr_sdk::prelude::Timestamp::now().as_secs().to_string();
                let _ = inst
                    .store
                    .put_setting(&account_id, &format!("sync_ts:{name}"), &now_secs);
                let inst_clone = inst.clone();
                let aid_clone = account_id.clone();
                let sync_msg = json!({"kind": "setting", "name": name, "value": value});
                tokio::spawn(async move {
                    inst_clone.publish_self_sync(&aid_clone, sync_msg).await;
                });
            }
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
            bunker_uri,
            display_name,
            endpoints,
        } => {
            let bunker_uri = Zeroizing::new(bunker_uri);
            let inst = engine(engine_handle)?;
            let res = inst
                .connect_nip46_account(&bunker_uri, display_name.as_deref(), endpoints)
                .await?;
            Ok(json!(res))
        }
        Request::AccountsSetPin {
            engine_handle,
            account_id,
            session_generation,
            pin,
            current_pin,
        } => {
            let pin = Zeroizing::new(pin);
            let current_pin = current_pin.map(Zeroizing::new);
            let inst = engine(engine_handle)?;
            inst.verify_generation(&account_id, session_generation)?;
            Ok(json!(inst.set_account_pin_with_current(
                &account_id,
                &pin,
                current_pin.as_deref().map(String::as_str),
            )?))
        }
        Request::AccountsClearPin {
            engine_handle,
            account_id,
            session_generation,
            current_pin,
        } => {
            let current_pin = Zeroizing::new(current_pin);
            let inst = engine(engine_handle)?;
            inst.verify_generation(&account_id, session_generation)?;
            Ok(json!(inst.clear_account_pin(&account_id, &current_pin)?))
        }
        Request::AccountsVerifyPin {
            engine_handle,
            account_id,
            session_generation,
            pin,
        } => {
            let pin = Zeroizing::new(pin);
            let inst = engine(engine_handle)?;
            inst.verify_generation(&account_id, session_generation)?;
            inst.store
                .verify_pin_for_sensitive_action(&account_id, Some(&pin))?;
            Ok(json!({"verified": true}))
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
            pin,
        } => {
            let pin = Zeroizing::new(pin);
            if account_id.trim().is_empty() || account_id.len() > 128 {
                return Err(EngineError::InvalidRequest);
            }
            let inst = engine(engine_handle)?;
            Ok(json!(inst.unlock_account(&account_id, &pin).await?))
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
            let _guard = inst
                .personal_sync_lock
                .lock()
                .map_err(|_| EngineError::SessionClosed)?;
            Ok(json!(
                inst.store.revoke_local_device(&account_id, &device_id)?
            ))
        }
        Request::DevicesPairExport {
            engine_handle,
            account_id,
            session_generation,
            include_account_keys,
            current_pin,
            passphrase,
        } => {
            let current_pin = current_pin.map(Zeroizing::new);
            let passphrase = passphrase.map(Zeroizing::new);
            let inst = engine(engine_handle)?;
            inst.verify_generation(&account_id, session_generation)?;
            inst.export_device_pairing(
                &account_id,
                include_account_keys,
                current_pin.as_deref().map(String::as_str),
                passphrase.as_deref().map(String::as_str),
            )
        }
        Request::DevicesPairAccept {
            engine_handle,
            account_id,
            pairing_token,
            passphrase,
        } => {
            let pairing_token = Zeroizing::new(pairing_token);
            let passphrase = Zeroizing::new(passphrase);
            let inst = engine(engine_handle)?;
            if let Some(ref aid) = account_id {
                if aid.trim().is_empty() || aid.len() > 128 {
                    return Err(EngineError::InvalidRequest);
                }
                inst.verify_generation(aid, None)?;
            }
            inst.accept_device_pairing(account_id.as_deref(), &pairing_token, &passphrase)
                .await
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
            } else if let Some(b64) = pcm_b64.filter(|s| !s.trim().is_empty()) {
                let b64 = Zeroizing::new(b64);
                if b64.trim().len() > MAX_MEDIA_ENGINE_REQUEST_BYTES {
                    return Err(EngineError::PayloadTooLarge);
                }
                let decoded = BASE64_STD
                    .decode(b64.trim())
                    .map_err(|_| EngineError::InvalidRequest)?;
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
            pcm16,
            engine_handle,
            account_id,
            session_generation,
            call_id,
            frame_b64,
        } => {
            let frame_b64 = Zeroizing::new(frame_b64);
            let inst = engine(engine_handle)?;
            inst.verify_generation(&account_id, session_generation)?;
            if !inst.calls.call_belongs_to_account(&call_id, &account_id) {
                return Err(EngineError::InvalidRequest);
            }
            let raw = Zeroizing::new(
                BASE64_STD
                    .decode(frame_b64.trim())
                    .map_err(|_| EngineError::InvalidRequest)?,
            );
            if raw.is_empty() || raw.len() > 262_144 {
                return Err(EngineError::PayloadTooLarge);
            }
            let raw = if pcm16 && inst.calls.mesh_adpcm(&call_id) {
                Zeroizing::new(crate::media::pack_voice_frame(
                    &raw,
                    inst.mesh.voice_congested(),
                )?)
            } else {
                raw
            };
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
            token,
        } => {
            let token = Zeroizing::new(token);
            let inst = engine(engine_handle)?;
            inst.verify_generation(&account_id, session_generation)?;
            inst.aux_upsert_push(&account_id, &device_id, &platform, &token)
                .await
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
        Request::ConversationsRename {
            engine_handle,
            account_id,
            session_generation,
            conversation_id,
            title,
        } => {
            let inst = engine(engine_handle)?;
            inst.verify_generation(&account_id, session_generation)?;
            Ok(json!(
                inst.rename_conversation(&account_id, &conversation_id, &title)
                    .await?
            ))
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
        Request::AccountsSetDuressPin {
            engine_handle,
            account_id,
            session_generation,
            primary_pin,
            duress_pin,
            action,
        } => {
            let primary_pin = Zeroizing::new(primary_pin);
            let duress_pin = Zeroizing::new(duress_pin);
            let inst = engine(engine_handle)?;
            inst.verify_generation(&account_id, session_generation)?;
            let ok =
                inst.set_account_duress_pin(&account_id, &primary_pin, &duress_pin, &action)?;
            Ok(json!({"configured": ok, "action": action}))
        }
        Request::AccountsClearDuressPin {
            engine_handle,
            account_id,
            session_generation,
            primary_pin,
        } => {
            let primary_pin = Zeroizing::new(primary_pin);
            let inst = engine(engine_handle)?;
            inst.verify_generation(&account_id, session_generation)?;
            let ok = inst.clear_account_duress_pin(&account_id, &primary_pin)?;
            Ok(json!({"cleared": ok}))
        }
        Request::AccountsHasDuressPin {
            engine_handle,
            account_id,
            session_generation,
        } => {
            let inst = engine(engine_handle)?;
            inst.verify_generation(&account_id, session_generation)?;
            Ok(json!({"has_duress_pin": inst.store.has_account_duress_pin(&account_id)}))
        }
        Request::ProxyTest {
            engine_handle,
            account_id,
            session_generation,
            proxy_url,
        } => {
            let inst = engine(engine_handle)?;
            inst.verify_generation(&account_id, session_generation)?;
            inst.test_socks5_proxy(&account_id, proxy_url.as_deref())
                .await
        }
        Request::DiagnosticsRun {
            engine_handle,
            account_id,
            session_generation,
        } => {
            let inst = engine(engine_handle)?;
            inst.verify_generation(&account_id, session_generation)?;
            inst.run_diagnostics(&account_id).await
        }
        Request::PeersSafetyNumber {
            engine_handle,
            account_id,
            session_generation,
            peer_key,
            plane,
        } => {
            let inst = engine(engine_handle)?;
            inst.verify_generation(&account_id, session_generation)?;
            let sn = inst.safety_number_for_peer(&account_id, &peer_key, plane.as_deref())?;
            Ok(json!({"safety_number": sn}))
        }
        Request::MeshSendSos {
            engine_handle,
            account_id,
            session_generation,
            note,
            lat,
            lon,
            accuracy_m,
        } => {
            let inst = engine(engine_handle)?;
            inst.verify_generation(&account_id, session_generation)?;
            let msg = inst
                .send_mesh_sos(&account_id, &note, lat, lon, accuracy_m)
                .await?;
            Ok(json!(msg))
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
            | "devices_pair_accept"
            | "devices.pairAccept"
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
            // Scrub decrypted timeline/key/audio JSON bytes before freeing FFI heap slab (Alert #12).
            let mut bytes = unsafe { CString::from_raw(value) }.into_bytes_with_nul();
            for b in &mut bytes {
                unsafe { std::ptr::write_volatile(b, 0) };
            }
            std::sync::atomic::compiler_fence(std::sync::atomic::Ordering::SeqCst);
        }));
    }
}
