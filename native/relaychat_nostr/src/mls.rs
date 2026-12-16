use std::collections::BTreeMap;
use std::sync::Mutex;

use base64::Engine;
use base64::engine::general_purpose::STANDARD as BASE64_STD;
use openmls::prelude::tls_codec::Serialize as _;
use openmls::prelude::*;
use openmls_basic_credential::SignatureKeyPair;
use openmls_memory_storage::MemoryStorage;
use openmls_rust_crypto::RustCrypto;
use serde::{Deserialize, Serialize};

use zeroize::{Zeroize, Zeroizing};

use crate::crypto::{random_bytes, sha256_hex};
use crate::session::EngineError;
use crate::store::{AttachmentDescriptor, ClientStore, ConversationView};

pub const MARMOT_CIPHERSUITE: Ciphersuite =
    Ciphersuite::MLS_128_DHKEMX25519_CHACHA20POLY1305_SHA256_Ed25519;

pub const KIND_MLS_KEYPACKAGE: u16 = 30443;
pub const KIND_MLS_WELCOME_RUMOR: u16 = 444;
pub const KIND_MLS_GROUP_MESSAGE: u16 = 445;

#[derive(Default)]
struct RelayMlsProvider {
    crypto: RustCrypto,
    storage: MemoryStorage,
}

impl OpenMlsProvider for RelayMlsProvider {
    type CryptoProvider = RustCrypto;
    type RandProvider = RustCrypto;
    type StorageProvider = MemoryStorage;

    fn storage(&self) -> &Self::StorageProvider {
        &self.storage
    }

    fn crypto(&self) -> &Self::CryptoProvider {
        &self.crypto
    }

    fn rand(&self) -> &Self::RandProvider {
        &self.crypto
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
struct PersistedMlsEnvelope {
    signer_bytes: Vec<u8>,
    storage_entries: BTreeMap<String, String>,
}

impl Drop for PersistedMlsEnvelope {
    fn drop(&mut self) {
        self.signer_bytes.zeroize();
        for val in self.storage_entries.values_mut() {
            val.zeroize();
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct MarmotApplicationPayload {
    pub client_id: String,
    pub kind: String,
    pub text: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub reply_to: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub target_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub attachment: Option<AttachmentDescriptor>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub expires_at_ms: Option<u64>,
    pub created_at_ms: u64,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct MarmotWelcomeEnvelope {
    pub routing_id_hex: String,
    pub title: String,
    pub welcome_b64: String,
}

#[derive(Debug, Clone)]
#[allow(clippy::large_enum_variant)]
pub enum ProcessedMarmotOutcome {
    Application {
        conversation_id: String,
        sender_nostr_pubkey: String,
        epoch: u64,
        payload: MarmotApplicationPayload,
    },
    CommitMerged {
        conversation_id: String,
        new_epoch: u64,
        members: Vec<String>,
        self_evicted: bool,
    },
    ProposalAutoCommitted {
        conversation_id: String,
        new_epoch: u64,
        commit_b64: String,
        members: Vec<String>,
    },
    IgnoredOwnMessage,
}

pub type MarmotGroupCreation = (
    ConversationView,
    String,
    Option<String>,
    Option<(Vec<String>, MarmotWelcomeEnvelope)>,
);

pub struct MarmotEngine {
    lock: Mutex<()>,
    consumed_pairing_tokens: Mutex<(
        std::collections::HashSet<String>,
        std::collections::VecDeque<String>,
    )>,
}

impl Default for MarmotEngine {
    fn default() -> Self {
        Self::new()
    }
}

impl MarmotEngine {
    pub fn new() -> Self {
        Self {
            lock: Mutex::new(()),
            consumed_pairing_tokens: Mutex::new((
                std::collections::HashSet::new(),
                std::collections::VecDeque::new(),
            )),
        }
    }

    fn load_or_init_state(
        &self,
        store: &ClientStore,
        account_id: &str,
        nostr_pubkey_hex: &str,
    ) -> Result<(RelayMlsProvider, SignatureKeyPair, CredentialWithKey), EngineError> {
        const MAX_MLS_STORAGE_ENTRIES: usize = 65_536;
        let (provider, signer) = match store.load_mls_storage(account_id)? {
            Some(raw) => {
                let raw = Zeroizing::new(raw);
                let env: PersistedMlsEnvelope =
                    serde_json::from_slice(&raw).map_err(|_| EngineError::CryptoFailure)?;
                if env.storage_entries.len() > MAX_MLS_STORAGE_ENTRIES {
                    return Err(EngineError::CryptoFailure);
                }
                let storage = MemoryStorage::default();
                let load_entries_res: Result<(), EngineError> = (|| {
                    let mut map = storage
                        .values
                        .write()
                        .map_err(|_| EngineError::CryptoFailure)?;
                    for (k_b64, v_b64) in &env.storage_entries {
                        let k = BASE64_STD
                            .decode(k_b64)
                            .map_err(|_| EngineError::CryptoFailure)?;
                        let v = BASE64_STD
                            .decode(v_b64)
                            .map_err(|_| EngineError::CryptoFailure)?;
                        map.insert(k, v);
                    }
                    Ok(())
                })();
                let signer_res = serde_json::from_slice::<SignatureKeyPair>(&env.signer_bytes)
                    .map_err(|_| EngineError::CryptoFailure);
                drop(env);
                load_entries_res?;
                let signer = signer_res?;
                (
                    RelayMlsProvider {
                        crypto: RustCrypto::default(),
                        storage,
                    },
                    signer,
                )
            }
            None => {
                let provider = RelayMlsProvider::default();
                let signer = SignatureKeyPair::new(MARMOT_CIPHERSUITE.signature_algorithm())
                    .map_err(|_| EngineError::CryptoFailure)?;
                signer
                    .store(provider.storage())
                    .map_err(|_| EngineError::CryptoFailure)?;
                (provider, signer)
            }
        };
        let credential = BasicCredential::new(nostr_pubkey_hex.as_bytes().to_vec());
        let credential_with_key = CredentialWithKey {
            credential: credential.into(),
            signature_key: signer.public().into(),
        };
        Ok((provider, signer, credential_with_key))
    }

    fn persist_state(
        &self,
        store: &ClientStore,
        account_id: &str,
        provider: &RelayMlsProvider,
        signer: &SignatureKeyPair,
    ) -> Result<(), EngineError> {
        let mut storage_entries = BTreeMap::new();
        {
            let map = provider
                .storage
                .values
                .read()
                .map_err(|_| EngineError::CryptoFailure)?;
            for (k, v) in map.iter() {
                storage_entries.insert(BASE64_STD.encode(k), BASE64_STD.encode(v));
            }
        }
        let signer_bytes =
            Zeroizing::new(serde_json::to_vec(signer).map_err(|_| EngineError::CryptoFailure)?);
        let env = PersistedMlsEnvelope {
            signer_bytes: (*signer_bytes).clone(),
            storage_entries,
        };
        let raw_res = serde_json::to_vec(&env);
        drop(env);
        let raw = Zeroizing::new(raw_res.map_err(|_| EngineError::CryptoFailure)?);
        store.save_mls_storage(account_id, &raw)
    }

    /// Generates a fresh RFC 9420 KeyPackage (serialized as Base64 for Nostr `kind 30443`).
    pub fn generate_key_package_b64(
        &self,
        store: &ClientStore,
        account_id: &str,
        nostr_pubkey_hex: &str,
    ) -> Result<(String, String), EngineError> {
        let _guard = self.lock.lock().map_err(|_| EngineError::SessionClosed)?;
        let (provider, signer, cred_with_key) =
            self.load_or_init_state(store, account_id, nostr_pubkey_hex)?;
        let bundle = KeyPackage::builder()
            .build(MARMOT_CIPHERSUITE, &provider, &signer, cred_with_key)
            .map_err(|_| EngineError::CryptoFailure)?;
        let kp_bytes = bundle
            .key_package()
            .tls_serialize_detached()
            .map_err(|_| EngineError::CryptoFailure)?;
        let kp_ref = sha256_hex(&kp_bytes);
        self.persist_state(store, account_id, &provider, &signer)?;
        Ok((kp_ref, BASE64_STD.encode(kp_bytes)))
    }

    fn parse_key_package_b64(
        provider: &RelayMlsProvider,
        kp_b64: &str,
    ) -> Result<KeyPackage, EngineError> {
        let trimmed = kp_b64.trim();
        if trimmed.is_empty() || trimmed.len() > 65_536 {
            return Err(EngineError::InvalidRequest);
        }
        let raw = BASE64_STD
            .decode(trimmed)
            .map_err(|_| EngineError::InvalidRequest)?;
        let kp_in = KeyPackageIn::tls_deserialize_exact_bytes(&raw)
            .map_err(|_| EngineError::InvalidRequest)?;
        let kp = kp_in
            .validate(provider.crypto(), ProtocolVersion::Mls10)
            .map_err(|_| EngineError::CryptoFailure)?;
        if kp.ciphersuite() != MARMOT_CIPHERSUITE {
            return Err(EngineError::CryptoFailure);
        }
        let cred_id = extract_credential_identity(kp.leaf_node().credential());
        if nostr_sdk::prelude::PublicKey::from_hex(&cred_id).is_err() {
            return Err(EngineError::InvalidRecipient);
        }
        Ok(kp)
    }

    /// Validates an externally supplied Base64 KeyPackage and optionally verifies its MLS
    /// `BasicCredential` identity equals `expected_peer_hex`.
    pub fn validate_peer_key_package_b64(
        kp_b64: &str,
        expected_peer_hex: Option<&str>,
    ) -> Result<String, EngineError> {
        let provider = RelayMlsProvider::default();
        let kp = Self::parse_key_package_b64(&provider, kp_b64)?;
        let cred_pk = nostr_sdk::prelude::PublicKey::from_hex(&extract_credential_identity(
            kp.leaf_node().credential(),
        ))
        .map_err(|_| EngineError::InvalidRecipient)?
        .to_hex();
        if let Some(expected) = expected_peer_hex {
            let exp_norm = nostr_sdk::prelude::PublicKey::from_hex(expected.trim())
                .map_err(|_| EngineError::InvalidRecipient)?
                .to_hex();
            if cred_pk != exp_norm {
                return Err(EngineError::IdentityChanged);
            }
        }
        Ok(cred_pk)
    }

    /// Creates a new OpenMLS group with `use_ratchet_tree_extension = true` and optional initial
    /// member KeyPackages, returning the conversation, optional Commit (`kind 445`), and optional
    /// Welcome envelope (`kind 444` inside NIP-59 GiftWrap).
    pub fn create_group(
        &self,
        store: &ClientStore,
        account_id: &str,
        nostr_pubkey_hex: &str,
        title: &str,
        member_key_packages_b64: &[String],
    ) -> Result<MarmotGroupCreation, EngineError> {
        if member_key_packages_b64.len() > 256 {
            return Err(EngineError::PayloadTooLarge);
        }
        let clean_title = sanitize_group_title(title);
        let _guard = self.lock.lock().map_err(|_| EngineError::SessionClosed)?;
        let (provider, signer, cred_with_key) =
            self.load_or_init_state(store, account_id, nostr_pubkey_hex)?;
        let create_cfg = MlsGroupCreateConfig::builder()
            .ciphersuite(MARMOT_CIPHERSUITE)
            .use_ratchet_tree_extension(true)
            .build();
        let mut group = MlsGroup::new(&provider, &signer, &create_cfg, cred_with_key)
            .map_err(|_| EngineError::CryptoFailure)?;
        let mls_group_id_hex = hex::encode(group.group_id().as_slice());
        // Separate routing ID so relay observers never see the internal MLS group ID directly.
        let routing_id_hex = hex::encode(random_bytes::<16>());

        let mut added_pubkeys = Vec::new();
        let mut commit_b64 = None;
        let mut welcome_out = None;
        if !member_key_packages_b64.is_empty() {
            let mut kps: Vec<KeyPackage> = Vec::with_capacity(member_key_packages_b64.len());
            for kp_str in member_key_packages_b64 {
                let kp = Self::parse_key_package_b64(&provider, kp_str)?;
                let kp_sig = kp.leaf_node().signature_key().as_slice();
                if kp_sig != signer.public()
                    && !kps
                        .iter()
                        .any(|existing| existing.leaf_node().signature_key().as_slice() == kp_sig)
                {
                    let member_id = nostr_sdk::prelude::PublicKey::from_hex(
                        &extract_credential_identity(kp.leaf_node().credential()),
                    )
                    .map_err(|_| EngineError::InvalidRecipient)?
                    .to_hex();
                    if !added_pubkeys.iter().any(|existing| existing == &member_id) {
                        added_pubkeys.push(member_id);
                    }
                    kps.push(kp);
                }
            }
            if !kps.is_empty() {
                let (commit_msg, welcome_msg, _group_info) = group
                    .add_members(&provider, &signer, &kps)
                    .map_err(|_| EngineError::CryptoFailure)?;
                group
                    .merge_pending_commit(&provider)
                    .map_err(|_| EngineError::CryptoFailure)?;
                let commit_raw = commit_msg
                    .tls_serialize_detached()
                    .map_err(|_| EngineError::CryptoFailure)?;
                let welcome_raw = welcome_msg
                    .tls_serialize_detached()
                    .map_err(|_| EngineError::CryptoFailure)?;
                commit_b64 = Some(BASE64_STD.encode(commit_raw));
                welcome_out = Some((
                    added_pubkeys.clone(),
                    MarmotWelcomeEnvelope {
                        routing_id_hex: routing_id_hex.clone(),
                        title: clean_title.clone(),
                        welcome_b64: BASE64_STD.encode(welcome_raw),
                    },
                ));
            }
        }

        let epoch = group.epoch().as_u64();
        self.persist_state(store, account_id, &provider, &signer)?;

        let conv = store.upsert_conversation(
            account_id,
            "marmot",
            &routing_id_hex,
            "marmot",
            "group",
            "private",
            &clean_title,
        )?;
        store.save_mls_group_meta(
            account_id,
            &conv.conversation_id,
            &mls_group_id_hex,
            &routing_id_hex,
            epoch,
            "owner",
        )?;
        store.upsert_participant(
            account_id,
            "marmot",
            &conv.conversation_id,
            nostr_pubkey_hex,
            "join",
            "owner",
        )?;
        for peer_pk in &added_pubkeys {
            store.upsert_participant(
                account_id,
                "marmot",
                &conv.conversation_id,
                peer_pk,
                "join",
                "member",
            )?;
        }
        let refreshed = store.get_conversation(account_id, &conv.conversation_id)?;
        Ok((refreshed, routing_id_hex, commit_b64, welcome_out))
    }

    /// Joins an OpenMLS group from a NIP-59 gift-wrapped `MarmotWelcomeEnvelope` (`kind 444`).
    pub fn join_from_welcome(
        &self,
        store: &ClientStore,
        account_id: &str,
        nostr_pubkey_hex: &str,
        envelope: &MarmotWelcomeEnvelope,
    ) -> Result<ConversationView, EngineError> {
        self.join_from_welcome_verified(store, account_id, nostr_pubkey_hex, envelope, None)
    }

    /// Joins an OpenMLS group and, when `expected_sender_hex` is supplied, verifies the NIP-59
    /// Welcome sender is an authenticated member of the resulting OpenMLS ratchet tree.
    pub fn join_from_welcome_verified(
        &self,
        store: &ClientStore,
        account_id: &str,
        nostr_pubkey_hex: &str,
        envelope: &MarmotWelcomeEnvelope,
        expected_sender_hex: Option<&str>,
    ) -> Result<ConversationView, EngineError> {
        let routing_id_hex = normalize_routing_id_hex(&envelope.routing_id_hex)?;
        let welcome_trimmed = envelope.welcome_b64.trim();
        if welcome_trimmed.is_empty() || welcome_trimmed.len() > 262_144 {
            return Err(EngineError::PayloadTooLarge);
        }
        let clean_title = sanitize_group_title(&envelope.title);
        let my_norm_pk = nostr_sdk::prelude::PublicKey::from_hex(nostr_pubkey_hex.trim())
            .map_err(|_| EngineError::InvalidRequest)?
            .to_hex();

        let _guard = self.lock.lock().map_err(|_| EngineError::SessionClosed)?;
        let existing_group = store.lookup_mls_group_by_routing(account_id, &routing_id_hex)?;
        let sender_norm_opt = match expected_sender_hex {
            Some(sender) => Some(
                nostr_sdk::prelude::PublicKey::from_hex(sender.trim())
                    .map_err(|_| EngineError::InvalidRequest)?
                    .to_hex(),
            ),
            None => None,
        };
        if let Some((ref existing_cid, _, _)) = existing_group {
            // Only allow replacing an existing group via Welcome when initiated by the verified group owner.
            let sender_is_owner = sender_norm_opt.as_ref().is_some_and(|s_pk| {
                store
                    .list_participants(account_id, existing_cid)
                    .unwrap_or_default()
                    .iter()
                    .any(|p| p.role == "owner" && p.external_id.eq_ignore_ascii_case(s_pk))
            });
            if !sender_is_owner {
                return store.get_conversation(account_id, existing_cid);
            }
        }
        let (provider, signer, _) = self.load_or_init_state(store, account_id, &my_norm_pk)?;
        let raw_welcome = BASE64_STD
            .decode(welcome_trimmed)
            .map_err(|_| EngineError::InvalidRequest)?;
        let msg_in = MlsMessageIn::tls_deserialize_exact_bytes(&raw_welcome)
            .map_err(|_| EngineError::InvalidRequest)?;
        let welcome = match msg_in.extract() {
            MlsMessageBodyIn::Welcome(w) => w,
            _ => return Err(EngineError::InvalidRequest),
        };
        let join_cfg = MlsGroupJoinConfig::builder()
            .use_ratchet_tree_extension(true)
            .build();
        if let Some((_, ref existing_gid_hex, _)) = existing_group
            && let Ok(old_gid_bytes) = hex::decode(existing_gid_hex)
        {
            let old_gid = GroupId::from_slice(&old_gid_bytes);
            if let Ok(Some(mut old_grp)) = MlsGroup::load(provider.storage(), &old_gid) {
                // Remove stale group from the in-memory provider before staging the replacement Welcome.
                // Disk state in SQLite remains untouched unless persist_state() succeeds below.
                let _ = old_grp.delete(provider.storage());
            }
        }
        let staged = StagedWelcome::new_from_welcome(&provider, &join_cfg, welcome, None)
            .map_err(|_| EngineError::CryptoFailure)?;
        if let Some((ref existing_cid, _, existing_epoch)) = existing_group {
            let incoming_epoch = staged.group_context().epoch().as_u64();
            if incoming_epoch <= existing_epoch {
                return store.get_conversation(account_id, existing_cid);
            }
        }
        let mut group = staged
            .into_group(&provider)
            .map_err(|_| EngineError::CryptoFailure)?;
        if group.ciphersuite() != MARMOT_CIPHERSUITE {
            let _ = group.delete(provider.storage());
            return Err(EngineError::CryptoFailure);
        }
        let own_cred_ok = group
            .own_leaf()
            .and_then(|l| {
                nostr_sdk::prelude::PublicKey::from_hex(&extract_credential_identity(
                    l.credential(),
                ))
                .ok()
            })
            .is_some_and(|pk| pk.to_hex() == my_norm_pk);
        if !own_cred_ok {
            let _ = group.delete(provider.storage());
            return Err(EngineError::IdentityChanged);
        }

        let mls_group_id_hex = hex::encode(group.group_id().as_slice());
        let epoch = group.epoch().as_u64();
        let raw_member_creds: Vec<String> = group
            .members()
            .map(|m| extract_credential_identity(&m.credential))
            .collect();
        let mut member_ids: Vec<String> = Vec::new();
        for cred_s in raw_member_creds {
            let Ok(pk) = nostr_sdk::prelude::PublicKey::from_hex(&cred_s) else {
                let _ = group.delete(provider.storage());
                return Err(EngineError::CryptoFailure);
            };
            let pk_hex = pk.to_hex();
            if !member_ids.iter().any(|existing| existing == &pk_hex) {
                member_ids.push(pk_hex);
            }
        }
        if let Some(sender) = expected_sender_hex {
            let sender_norm = nostr_sdk::prelude::PublicKey::from_hex(sender.trim())
                .map_err(|_| EngineError::InvalidRequest)?
                .to_hex();
            if !member_ids.iter().any(|m| m == &sender_norm) {
                let _ = group.delete(provider.storage());
                return Err(EngineError::PermissionRequired);
            }
        }
        self.persist_state(store, account_id, &provider, &signer)?;

        let conv = store.upsert_conversation(
            account_id,
            "marmot",
            &routing_id_hex,
            "marmot",
            "group",
            "private",
            &clean_title,
        )?;
        store.save_mls_group_meta(
            account_id,
            &conv.conversation_id,
            &mls_group_id_hex,
            &routing_id_hex,
            epoch,
            "member",
        )?;
        for mid in member_ids {
            let member_role = if sender_norm_opt.as_deref() == Some(mid.as_str()) {
                "owner"
            } else {
                "member"
            };
            store.upsert_participant(
                account_id,
                "marmot",
                &conv.conversation_id,
                &mid,
                "join",
                member_role,
            )?;
        }
        store.get_conversation(account_id, &conv.conversation_id)
    }

    /// Atomically heals a diverged/stale group member by evicting their stale leaf(s) and
    /// re-adding their fresh KeyPackage, returning the commit frame(s) and replacement Welcome (#9).
    pub fn resync_member_in_group(
        &self,
        store: &ClientStore,
        account_id: &str,
        nostr_pubkey_hex: &str,
        conversation_id: &str,
        member_pubkey_hex: &str,
        new_kp_b64: &str,
    ) -> Result<(u64, Vec<String>, MarmotWelcomeEnvelope), EngineError> {
        let norm_member_pk = nostr_sdk::prelude::PublicKey::from_hex(member_pubkey_hex.trim())
            .map_err(|_| EngineError::InvalidRecipient)?
            .to_hex();
        let _guard = self.lock.lock().map_err(|_| EngineError::SessionClosed)?;
        let (mls_group_id_hex, routing_id_hex, _, role) = store
            .get_mls_group_meta(account_id, conversation_id)?
            .ok_or(EngineError::InvalidRequest)?;
        let conv = store.get_conversation(account_id, conversation_id)?;
        let (provider, signer, _) = self.load_or_init_state(store, account_id, nostr_pubkey_hex)?;
        let gid = GroupId::from_slice(
            &hex::decode(&mls_group_id_hex).map_err(|_| EngineError::CryptoFailure)?,
        );
        let mut group = MlsGroup::load(provider.storage(), &gid)
            .map_err(|_| EngineError::CryptoFailure)?
            .ok_or(EngineError::InvalidRequest)?;
        if group.pending_commit().is_some() {
            let _ = group.clear_pending_commit(provider.storage());
        }
        let kp = Self::parse_key_package_b64(&provider, new_kp_b64)?;
        let kp_id = nostr_sdk::prelude::PublicKey::from_hex(&extract_credential_identity(
            kp.leaf_node().credential(),
        ))
        .map_err(|_| EngineError::InvalidRecipient)?
        .to_hex();
        if kp_id != norm_member_pk {
            return Err(EngineError::PermissionRequired);
        }

        let mut commits = Vec::new();
        let own_idx = group.own_leaf_index();
        let stale_leaves: Vec<LeafNodeIndex> = group
            .members()
            .filter(|m| {
                m.index != own_idx
                    && extract_credential_identity(&m.credential)
                        .eq_ignore_ascii_case(&norm_member_pk)
            })
            .map(|m| m.index)
            .collect();
        if !stale_leaves.is_empty() {
            let (rm_commit, _, _) = group
                .remove_members(&provider, &signer, &stale_leaves)
                .map_err(|_| EngineError::CryptoFailure)?;
            group
                .merge_pending_commit(&provider)
                .map_err(|_| EngineError::CryptoFailure)?;
            commits.push(
                BASE64_STD.encode(
                    rm_commit
                        .tls_serialize_detached()
                        .map_err(|_| EngineError::CryptoFailure)?,
                ),
            );
        }

        let (add_commit, welcome_msg, _) = group
            .add_members(&provider, &signer, &[kp])
            .map_err(|_| EngineError::CryptoFailure)?;
        group
            .merge_pending_commit(&provider)
            .map_err(|_| EngineError::CryptoFailure)?;
        let new_epoch = group.epoch().as_u64();
        self.persist_state(store, account_id, &provider, &signer)?;
        store.save_mls_group_meta(
            account_id,
            conversation_id,
            &mls_group_id_hex,
            &routing_id_hex,
            new_epoch,
            &role,
        )?;
        commits.push(
            BASE64_STD.encode(
                add_commit
                    .tls_serialize_detached()
                    .map_err(|_| EngineError::CryptoFailure)?,
            ),
        );
        let welcome_b64 = BASE64_STD.encode(
            welcome_msg
                .tls_serialize_detached()
                .map_err(|_| EngineError::CryptoFailure)?,
        );
        Ok((
            new_epoch,
            commits,
            MarmotWelcomeEnvelope {
                routing_id_hex,
                title: conv.title,
                welcome_b64,
            },
        ))
    }

    /// Adds new members to an existing OpenMLS group, ratcheting the epoch forward.
    pub fn add_members_to_group(
        &self,
        store: &ClientStore,
        account_id: &str,
        nostr_pubkey_hex: &str,
        conversation_id: &str,
        member_key_packages_b64: &[String],
    ) -> Result<(u64, String, Vec<String>, MarmotWelcomeEnvelope), EngineError> {
        if member_key_packages_b64.is_empty() {
            return Err(EngineError::InvalidRequest);
        }
        if member_key_packages_b64.len() > 256 {
            return Err(EngineError::PayloadTooLarge);
        }
        let _guard = self.lock.lock().map_err(|_| EngineError::SessionClosed)?;
        let (mls_group_id_hex, routing_id_hex, _, role) = store
            .get_mls_group_meta(account_id, conversation_id)?
            .ok_or(EngineError::InvalidRequest)?;
        let conv = store.get_conversation(account_id, conversation_id)?;
        let (provider, signer, _) = self.load_or_init_state(store, account_id, nostr_pubkey_hex)?;
        let gid = GroupId::from_slice(
            &hex::decode(&mls_group_id_hex).map_err(|_| EngineError::CryptoFailure)?,
        );
        let mut group = MlsGroup::load(provider.storage(), &gid)
            .map_err(|_| EngineError::CryptoFailure)?
            .ok_or(EngineError::InvalidRequest)?;

        if group.pending_commit().is_some() {
            let _ = group.clear_pending_commit(provider.storage());
        }
        let existing_member_count = group.members().count();
        let mut kps = Vec::new();
        let mut added_pubkeys = Vec::new();
        for s in member_key_packages_b64 {
            let kp = Self::parse_key_package_b64(&provider, s)?;
            let kp_sig = kp.leaf_node().signature_key().as_slice();
            if group
                .members()
                .any(|m| m.signature_key.as_slice() == kp_sig)
                || kps.iter().any(|existing: &KeyPackage| {
                    existing.leaf_node().signature_key().as_slice() == kp_sig
                })
            {
                return Err(EngineError::IdempotencyConflict);
            }
            let member_id = nostr_sdk::prelude::PublicKey::from_hex(&extract_credential_identity(
                kp.leaf_node().credential(),
            ))
            .map_err(|_| EngineError::InvalidRecipient)?
            .to_hex();
            if !added_pubkeys.iter().any(|existing| existing == &member_id) {
                added_pubkeys.push(member_id);
            }
            kps.push(kp);
        }
        if kps.is_empty() {
            return Err(EngineError::InvalidRequest);
        }
        if existing_member_count.saturating_add(kps.len()) > 256 {
            return Err(EngineError::ResourceLimit);
        }
        let (commit_msg, welcome_msg, _) = group
            .add_members(&provider, &signer, &kps)
            .map_err(|_| EngineError::CryptoFailure)?;
        group
            .merge_pending_commit(&provider)
            .map_err(|_| EngineError::CryptoFailure)?;
        let new_epoch = group.epoch().as_u64();
        self.persist_state(store, account_id, &provider, &signer)?;
        store.save_mls_group_meta(
            account_id,
            conversation_id,
            &mls_group_id_hex,
            &routing_id_hex,
            new_epoch,
            &role,
        )?;
        for pk in &added_pubkeys {
            store.upsert_participant(
                account_id,
                "marmot",
                conversation_id,
                pk,
                "join",
                "member",
            )?;
        }
        let commit_b64 = BASE64_STD.encode(
            commit_msg
                .tls_serialize_detached()
                .map_err(|_| EngineError::CryptoFailure)?,
        );
        let welcome_b64 = BASE64_STD.encode(
            welcome_msg
                .tls_serialize_detached()
                .map_err(|_| EngineError::CryptoFailure)?,
        );
        Ok((
            new_epoch,
            commit_b64,
            added_pubkeys,
            MarmotWelcomeEnvelope {
                routing_id_hex,
                title: conv.title,
                welcome_b64,
            },
        ))
    }

    /// Removes a member by Nostr pubkey from an OpenMLS group, ratcheting the epoch so the
    /// evicted member enjoys post-compromise forward secrecy and cannot decrypt future epochs!
    pub fn remove_member_from_group(
        &self,
        store: &ClientStore,
        account_id: &str,
        nostr_pubkey_hex: &str,
        conversation_id: &str,
        target_nostr_pubkey: &str,
    ) -> Result<(u64, String), EngineError> {
        let norm_target_pk = nostr_sdk::prelude::PublicKey::parse(target_nostr_pubkey.trim())
            .map_err(|_| EngineError::InvalidRecipient)?
            .to_hex();
        let _guard = self.lock.lock().map_err(|_| EngineError::SessionClosed)?;
        let (mls_group_id_hex, routing_id_hex, _, role) = store
            .get_mls_group_meta(account_id, conversation_id)?
            .ok_or(EngineError::InvalidRequest)?;
        let (provider, signer, _) = self.load_or_init_state(store, account_id, nostr_pubkey_hex)?;
        let gid = GroupId::from_slice(
            &hex::decode(&mls_group_id_hex).map_err(|_| EngineError::CryptoFailure)?,
        );
        let mut group = MlsGroup::load(provider.storage(), &gid)
            .map_err(|_| EngineError::CryptoFailure)?
            .ok_or(EngineError::InvalidRequest)?;
        if group.pending_commit().is_some() {
            let _ = group.clear_pending_commit(provider.storage());
        }
        let own_idx = group.own_leaf_index();
        let target_leaves: Vec<LeafNodeIndex> = group
            .members()
            .filter(|m| {
                m.index != own_idx
                    && extract_credential_identity(&m.credential)
                        .eq_ignore_ascii_case(&norm_target_pk)
            })
            .map(|m| m.index)
            .collect();
        if target_leaves.is_empty() {
            return Err(EngineError::InvalidRecipient);
        }
        let (commit_msg, _welcome, _) = group
            .remove_members(&provider, &signer, &target_leaves)
            .map_err(|_| EngineError::CryptoFailure)?;
        group
            .merge_pending_commit(&provider)
            .map_err(|_| EngineError::CryptoFailure)?;
        let new_epoch = group.epoch().as_u64();
        self.persist_state(store, account_id, &provider, &signer)?;
        store.save_mls_group_meta(
            account_id,
            conversation_id,
            &mls_group_id_hex,
            &routing_id_hex,
            new_epoch,
            &role,
        )?;
        store.upsert_participant(
            account_id,
            "marmot",
            conversation_id,
            &norm_target_pk,
            "leave",
            "member",
        )?;
        let commit_b64 = BASE64_STD.encode(
            commit_msg
                .tls_serialize_detached()
                .map_err(|_| EngineError::CryptoFailure)?,
        );
        Ok((new_epoch, commit_b64))
    }

    /// Performs an RFC 9420 `self_update` leaf key rotation for post-compromise security (PCS),
    /// ratcheting the group epoch forward and returning `(new_epoch, commit_b64)`.
    pub fn self_update_group(
        &self,
        store: &ClientStore,
        account_id: &str,
        nostr_pubkey_hex: &str,
        conversation_id: &str,
    ) -> Result<(u64, String), EngineError> {
        let _guard = self.lock.lock().map_err(|_| EngineError::SessionClosed)?;
        let (mls_group_id_hex, routing_id_hex, _, role) = store
            .get_mls_group_meta(account_id, conversation_id)?
            .ok_or(EngineError::InvalidRequest)?;
        let (provider, signer, _) = self.load_or_init_state(store, account_id, nostr_pubkey_hex)?;
        let gid = GroupId::from_slice(
            &hex::decode(&mls_group_id_hex).map_err(|_| EngineError::CryptoFailure)?,
        );
        let mut group = MlsGroup::load(provider.storage(), &gid)
            .map_err(|_| EngineError::CryptoFailure)?
            .ok_or(EngineError::InvalidRequest)?;
        if group.pending_commit().is_some() {
            let _ = group.clear_pending_commit(provider.storage());
        }
        let commit_bundle = group
            .self_update(&provider, &signer, LeafNodeParameters::default())
            .map_err(|_| EngineError::CryptoFailure)?;
        group
            .merge_pending_commit(&provider)
            .map_err(|_| EngineError::CryptoFailure)?;
        let new_epoch = group.epoch().as_u64();
        self.persist_state(store, account_id, &provider, &signer)?;
        store.save_mls_group_meta(
            account_id,
            conversation_id,
            &mls_group_id_hex,
            &routing_id_hex,
            new_epoch,
            &role,
        )?;
        let commit_b64 = BASE64_STD.encode(
            commit_bundle
                .into_commit()
                .tls_serialize_detached()
                .map_err(|_| EngineError::CryptoFailure)?,
        );
        Ok((new_epoch, commit_b64))
    }

    /// Leaves an OpenMLS group (`group.leave_group`), returning `(routing_id_hex, leave_proposal_b64)`
    /// and purging the local group metadata so future frames are ignored.
    pub fn leave_group(
        &self,
        store: &ClientStore,
        account_id: &str,
        nostr_pubkey_hex: &str,
        conversation_id: &str,
    ) -> Result<(String, String), EngineError> {
        let _guard = self.lock.lock().map_err(|_| EngineError::SessionClosed)?;
        let (mls_group_id_hex, routing_id_hex, _, role) = store
            .get_mls_group_meta(account_id, conversation_id)?
            .ok_or(EngineError::InvalidRequest)?;
        let (provider, signer, _) = self.load_or_init_state(store, account_id, nostr_pubkey_hex)?;
        let gid = GroupId::from_slice(
            &hex::decode(&mls_group_id_hex).map_err(|_| EngineError::CryptoFailure)?,
        );
        let mut group = MlsGroup::load(provider.storage(), &gid)
            .map_err(|_| EngineError::CryptoFailure)?
            .ok_or(EngineError::InvalidRequest)?;
        if group.pending_commit().is_some() {
            let _ = group.clear_pending_commit(provider.storage());
        }
        let leave_msg = group
            .leave_group(&provider, &signer)
            .map_err(|_| EngineError::CryptoFailure)?;
        let _ = group.delete(provider.storage());
        self.persist_state(store, account_id, &provider, &signer)?;
        store.delete_mls_group_meta(account_id, conversation_id)?;
        let _ = store.upsert_participant(
            account_id,
            "marmot",
            conversation_id,
            nostr_pubkey_hex,
            "leave",
            &role,
        );
        let leave_b64 = BASE64_STD.encode(
            leave_msg
                .tls_serialize_detached()
                .map_err(|_| EngineError::CryptoFailure)?,
        );
        Ok((routing_id_hex, leave_b64))
    }

    /// Encrypts an application message in the group's current MLS epoch (`MlsMessageOut` Base64).
    pub fn encrypt_group_application(
        &self,
        store: &ClientStore,
        account_id: &str,
        nostr_pubkey_hex: &str,
        conversation_id: &str,
        payload: &MarmotApplicationPayload,
    ) -> Result<(String, String, u64), EngineError> {
        let _guard = self.lock.lock().map_err(|_| EngineError::SessionClosed)?;
        let (mls_group_id_hex, routing_id_hex, _, _) = store
            .get_mls_group_meta(account_id, conversation_id)?
            .ok_or(EngineError::InvalidRequest)?;
        let (provider, signer, _) = self.load_or_init_state(store, account_id, nostr_pubkey_hex)?;
        let gid = GroupId::from_slice(
            &hex::decode(&mls_group_id_hex).map_err(|_| EngineError::CryptoFailure)?,
        );
        let mut group = MlsGroup::load(provider.storage(), &gid)
            .map_err(|_| EngineError::CryptoFailure)?
            .ok_or(EngineError::InvalidRequest)?;
        if group.pending_commit().is_some() {
            let _ = group.clear_pending_commit(provider.storage());
        }
        let bytes = serde_json::to_vec(payload).map_err(|_| EngineError::CryptoFailure)?;
        let mls_out = group
            .create_message(&provider, &signer, &bytes)
            .map_err(|_| EngineError::CryptoFailure)?;
        let epoch = group.epoch().as_u64();
        let raw = mls_out
            .tls_serialize_detached()
            .map_err(|_| EngineError::CryptoFailure)?;
        self.persist_state(store, account_id, &provider, &signer)?;
        Ok((routing_id_hex, BASE64_STD.encode(raw), epoch))
    }

    /// Processes an incoming `kind 445` MLS ciphertext (either Application message or StagedCommit).
    pub fn process_incoming_group_frame(
        &self,
        store: &ClientStore,
        account_id: &str,
        nostr_pubkey_hex: &str,
        routing_id_hex: &str,
        ciphertext_b64: &str,
    ) -> Result<ProcessedMarmotOutcome, EngineError> {
        let norm_routing_id = normalize_routing_id_hex(routing_id_hex)?;
        let cipher_trimmed = ciphertext_b64.trim();
        if cipher_trimmed.is_empty() || cipher_trimmed.len() > 524_288 {
            return Err(EngineError::PayloadTooLarge);
        }
        let _guard = self.lock.lock().map_err(|_| EngineError::SessionClosed)?;
        let (conversation_id, mls_group_id_hex, _) = store
            .lookup_mls_group_by_routing(account_id, &norm_routing_id)?
            .ok_or(EngineError::InvalidRequest)?;
        let (provider, signer, _) = self.load_or_init_state(store, account_id, nostr_pubkey_hex)?;
        let gid = GroupId::from_slice(
            &hex::decode(&mls_group_id_hex).map_err(|_| EngineError::CryptoFailure)?,
        );
        let mut group = MlsGroup::load(provider.storage(), &gid)
            .map_err(|_| EngineError::CryptoFailure)?
            .ok_or(EngineError::InvalidRequest)?;
        let raw = BASE64_STD
            .decode(cipher_trimmed)
            .map_err(|_| EngineError::InvalidRequest)?;
        let msg_in = MlsMessageIn::tls_deserialize_exact_bytes(&raw)
            .map_err(|_| EngineError::InvalidRequest)?;
        let protocol_msg: ProtocolMessage = msg_in
            .try_into_protocol_message()
            .map_err(|_| EngineError::InvalidRequest)?;

        let msg_epoch = protocol_msg.epoch().as_u64();
        let local_epoch = group.epoch().as_u64();
        if msg_epoch > local_epoch {
            return Err(EngineError::CryptoFailure);
        }

        let processed = match group.process_message(&provider, protocol_msg) {
            Ok(p) => p,
            Err(ProcessMessageError::InvalidCommit(_))
            | Err(ProcessMessageError::ValidationError(_)) => {
                return Ok(ProcessedMarmotOutcome::IgnoredOwnMessage);
            }
            Err(_) => return Err(EngineError::CryptoFailure),
        };
        let is_own_leaf =
            matches!(processed.sender(), Sender::Member(idx) if *idx == group.own_leaf_index());
        let sender_cred = processed.credential().clone();
        let sender_identity =
            nostr_sdk::prelude::PublicKey::from_hex(&extract_credential_identity(&sender_cred))
                .map_err(|_| EngineError::CryptoFailure)?
                .to_hex();
        if is_own_leaf {
            self.persist_state(store, account_id, &provider, &signer)?;
            return Ok(ProcessedMarmotOutcome::IgnoredOwnMessage);
        }

        let outcome = match processed.into_content() {
            ProcessedMessageContent::ApplicationMessage(app_msg) => {
                let bytes = app_msg.into_bytes();
                if bytes.len() > 262_144 {
                    return Err(EngineError::PayloadTooLarge);
                }
                let payload: MarmotApplicationPayload =
                    serde_json::from_slice(&bytes).map_err(|_| EngineError::InvalidRequest)?;
                validate_marmot_application_payload(&payload)?;
                ProcessedMarmotOutcome::Application {
                    conversation_id,
                    sender_nostr_pubkey: sender_identity,
                    epoch: group.epoch().as_u64(),
                    payload,
                }
            }
            ProcessedMessageContent::StagedCommitMessage(staged_commit) => {
                group
                    .merge_staged_commit(&provider, *staged_commit)
                    .map_err(|_| EngineError::CryptoFailure)?;
                let new_epoch = group.epoch().as_u64();
                let mut members: Vec<String> = Vec::new();
                for m in group.members() {
                    if let Ok(pk) = nostr_sdk::prelude::PublicKey::from_hex(
                        &extract_credential_identity(&m.credential),
                    ) {
                        let hx = pk.to_hex();
                        if !members.iter().any(|ex| ex == &hx) {
                            members.push(hx);
                        }
                    }
                }
                let own_still_present = group.own_leaf().is_some();
                let (_, _, _, role) = store
                    .get_mls_group_meta(account_id, &conversation_id)?
                    .unwrap_or((
                        mls_group_id_hex.clone(),
                        norm_routing_id.clone(),
                        new_epoch,
                        "member".into(),
                    ));
                if own_still_present {
                    store.save_mls_group_meta(
                        account_id,
                        &conversation_id,
                        &mls_group_id_hex,
                        &norm_routing_id,
                        new_epoch,
                        &role,
                    )?;
                } else {
                    let _ = group.delete(provider.storage());
                    let _ = store.delete_mls_group_meta(account_id, &conversation_id);
                    if !members
                        .iter()
                        .any(|m| m.eq_ignore_ascii_case(nostr_pubkey_hex))
                    {
                        let _ = store.upsert_participant(
                            account_id,
                            "marmot",
                            &conversation_id,
                            nostr_pubkey_hex,
                            "leave",
                            &role,
                        );
                    }
                }
                let existing = store.list_participants(account_id, &conversation_id)?;
                let existing_roles: std::collections::HashMap<String, String> = existing
                    .iter()
                    .map(|ex| (ex.external_id.to_ascii_lowercase(), ex.role.clone()))
                    .collect();
                for ex in existing {
                    if !members.iter().any(|m| m == &ex.external_id) {
                        let _ = store.upsert_participant(
                            account_id,
                            "marmot",
                            &conversation_id,
                            &ex.external_id,
                            "leave",
                            &ex.role,
                        );
                    }
                }
                for m in &members {
                    let preserved_role = existing_roles
                        .get(&m.to_ascii_lowercase())
                        .map(String::as_str)
                        .unwrap_or("member");
                    let _ = store.upsert_participant(
                        account_id,
                        "marmot",
                        &conversation_id,
                        m,
                        "join",
                        preserved_role,
                    );
                }
                ProcessedMarmotOutcome::CommitMerged {
                    conversation_id,
                    new_epoch,
                    members,
                    self_evicted: !own_still_present,
                }
            }
            ProcessedMessageContent::ProposalMessage(queued_proposal) => {
                let is_add_proposal = matches!(queued_proposal.proposal(), Proposal::Add(_));
                group
                    .store_pending_proposal(provider.storage(), *queued_proposal)
                    .map_err(|_| EngineError::CryptoFailure)?;
                let meta_role = store
                    .get_mls_group_meta(account_id, &conversation_id)?
                    .map(|(_, _, _, r)| r)
                    .unwrap_or_else(|| "member".into());
                if !is_add_proposal
                    && meta_role == "owner"
                    && let Ok((commit_msg, _welcome_opt, _)) =
                        group.commit_to_pending_proposals(&provider, &signer)
                    && group.merge_pending_commit(&provider).is_ok()
                {
                    let new_epoch = group.epoch().as_u64();
                    let mut members: Vec<String> = Vec::new();
                    for m in group.members() {
                        if let Ok(pk) = nostr_sdk::prelude::PublicKey::from_hex(
                            &extract_credential_identity(&m.credential),
                        ) {
                            let hx = pk.to_hex();
                            if !members.iter().any(|ex| ex == &hx) {
                                members.push(hx);
                            }
                        }
                    }
                    store.save_mls_group_meta(
                        account_id,
                        &conversation_id,
                        &mls_group_id_hex,
                        &norm_routing_id,
                        new_epoch,
                        &meta_role,
                    )?;
                    let existing = store.list_participants(account_id, &conversation_id)?;
                    let existing_roles: std::collections::HashMap<String, String> = existing
                        .iter()
                        .map(|ex| (ex.external_id.to_ascii_lowercase(), ex.role.clone()))
                        .collect();
                    for ex in existing {
                        if !members.iter().any(|m| m == &ex.external_id) {
                            let _ = store.upsert_participant(
                                account_id,
                                "marmot",
                                &conversation_id,
                                &ex.external_id,
                                "leave",
                                &ex.role,
                            );
                        }
                    }
                    for m in &members {
                        let preserved_role = if m.eq_ignore_ascii_case(nostr_pubkey_hex) {
                            meta_role.as_str()
                        } else {
                            existing_roles
                                .get(&m.to_ascii_lowercase())
                                .map(String::as_str)
                                .unwrap_or("member")
                        };
                        let _ = store.upsert_participant(
                            account_id,
                            "marmot",
                            &conversation_id,
                            m,
                            "join",
                            preserved_role,
                        );
                    }
                    let commit_b64 = BASE64_STD.encode(
                        commit_msg
                            .tls_serialize_detached()
                            .map_err(|_| EngineError::CryptoFailure)?,
                    );
                    ProcessedMarmotOutcome::ProposalAutoCommitted {
                        conversation_id,
                        new_epoch,
                        commit_b64,
                        members,
                    }
                } else {
                    ProcessedMarmotOutcome::IgnoredOwnMessage
                }
            }
            _ => ProcessedMarmotOutcome::IgnoredOwnMessage,
        };
        self.persist_state(store, account_id, &provider, &signer)?;
        Ok(outcome)
    }
}

fn sanitize_group_title(raw: &str) -> String {
    let cleaned: String = raw
        .trim()
        .chars()
        .filter(|c| !c.is_control())
        .take(128)
        .collect();
    if cleaned.is_empty() {
        "Marmot Group".to_owned()
    } else {
        cleaned
    }
}

fn normalize_routing_id_hex(raw: &str) -> Result<String, EngineError> {
    let trimmed = raw.trim();
    if trimmed.len() < 32 || trimmed.len() > 64 || !trimmed.len().is_multiple_of(2) {
        return Err(EngineError::InvalidRequest);
    }
    let decoded = hex::decode(trimmed).map_err(|_| EngineError::InvalidRequest)?;
    Ok(hex::encode(decoded))
}

fn validate_marmot_application_payload(
    payload: &MarmotApplicationPayload,
) -> Result<(), EngineError> {
    let cid = payload.client_id.trim();
    if cid.is_empty() || cid.len() > 128 || cid.chars().any(char::is_control) {
        return Err(EngineError::InvalidRequest);
    }
    if !matches!(
        payload.kind.as_str(),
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
            | "receipt"
            | "call_signal"
    ) {
        return Err(EngineError::InvalidRequest);
    }
    if payload.text.len() > crate::session::ONLINE_MAX_TEXT_BYTES {
        return Err(EngineError::PayloadTooLarge);
    }
    let max_created_ms = crate::store::now_ms().saturating_add(600_000);
    if payload.created_at_ms > max_created_ms {
        return Err(EngineError::InvalidRequest);
    }
    if let Some(ref att) = payload.attachment
        && (att.bytes == 0
            || att.bytes > 64 * 1024 * 1024
            || att.key_hex.len() != 64
            || !att.key_hex.bytes().all(|b| b.is_ascii_hexdigit())
            || att.nonce_hex.len() != 24
            || !att.nonce_hex.bytes().all(|b| b.is_ascii_hexdigit())
            || att.ciphertext_sha256.len() != 64
            || !att.ciphertext_sha256.bytes().all(|b| b.is_ascii_hexdigit()))
    {
        return Err(EngineError::InvalidRequest);
    }
    Ok(())
}

fn extract_credential_identity(cred: &Credential) -> String {
    BasicCredential::try_from(cred.clone())
        .ok()
        .and_then(|bc| String::from_utf8(bc.identity().to_vec()).ok())
        .unwrap_or_else(|| hex::encode(cred.serialized_content()))
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct PairedHistoryItem {
    #[serde(default)]
    pub provider_event_id: Option<String>,
    pub plane: String,
    pub crypto_suite: String,
    pub kind: String,
    pub external_id: String,
    pub conversation_title: String,
    pub sender_external_id: String,
    pub text: String,
    pub created_at_ms: u64,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct DevicePairingPayload {
    pub format: String,
    pub nostr_public_key: Option<String>,
    pub nostr_secret_hex: Option<String>,
    pub bunker_uri: Option<String>,
    pub nip46_client_secret_hex: Option<String>,
    pub display_name: Option<String>,
    pub origin_device_id: String,
    pub origin_device_pub_b64: String,
    pub mls_keypackage_b64: Option<String>,
    pub endpoints: crate::store::EndpointConfig,
    pub issued_at_ms: u64,
    pub device_signature_b64: String,
    #[serde(default)]
    pub recent_history: Vec<PairedHistoryItem>,
    #[serde(default)]
    pub synced_settings: std::collections::BTreeMap<String, String>,
}

impl Drop for DevicePairingPayload {
    fn drop(&mut self) {
        if let Some(ref mut sk) = self.nostr_secret_hex {
            sk.zeroize();
        }
        if let Some(ref mut buri) = self.bunker_uri {
            buri.zeroize();
        }
        if let Some(ref mut csec) = self.nip46_client_secret_hex {
            csec.zeroize();
        }
        for item in &mut self.recent_history {
            item.text.zeroize();
        }
        for val in self.synced_settings.values_mut() {
            val.zeroize();
        }
    }
}

/// Deterministic OpenMLS commit priority comparator to resolve concurrent epoch forks across
/// unordered Nostr relays: higher epoch wins; on equal epoch, lowest lexicographical Nostr
/// `event_id` wins deterministically across every group member.
pub fn compare_commit_priority(
    epoch_a: u64,
    event_id_a: &str,
    epoch_b: u64,
    event_id_b: &str,
) -> std::cmp::Ordering {
    epoch_a
        .cmp(&epoch_b)
        .then_with(|| event_id_b.cmp(event_id_a))
}

impl MarmotEngine {
    /// Exports a one-time AEAD-encrypted multi-device pairing package (`devices.pair` `export`)
    /// containing an OpenMLS KeyPackage + signed device attestation + endpoint configuration,
    /// sealed with Argon2id(out_of_band_code, salt) so the decryption key is NEVER embedded
    /// inside the QR code or clipboard token (Alert #8).
    pub fn export_device_pairing_bundle_v2(
        &self,
        store: &ClientStore,
        account_id: &str,
        include_account_keys: bool,
        passphrase: Option<&str>,
    ) -> Result<(String, Zeroizing<String>), EngineError> {
        let acct = store.get_account(account_id)?;
        let secrets = store.load_account_secrets(account_id)?;
        let endpoints = store.get_endpoints(account_id)?;
        let device_pub_b64 = store.device_public_b64(account_id)?;
        let device_sk = secrets.device_ed25519_secret()?;
        let mls_kp_b64 = if let Some(ref npk) = acct.nostr_public_key {
            self.generate_key_package_b64(store, account_id, npk)
                .ok()
                .map(|(_, b64)| b64)
        } else {
            None
        };
        let ts = crate::store::now_ms();
        let canonical = format!(
            "pair-v1:{}:{}:{}:{}",
            acct.nostr_public_key.as_deref().unwrap_or("local"),
            secrets.device_id,
            device_pub_b64,
            ts
        );
        let sig = crate::crypto::sign_ed25519_detached(&device_sk, canonical.as_bytes());
        // Collect a compact encrypted history backfill (up to 20 recent non-redacted
        // messages, ≤ 12 KiB total) when exporting full account keys to a new device.
        let mut recent_history = Vec::new();
        if include_account_keys && let Ok(convs) = store.list_conversations(account_id, false) {
            let mut total_bytes = 0usize;
            for conv in convs.into_iter().filter(|c| c.plane != "marmot").take(8) {
                if recent_history.len() >= 20 || total_bytes >= 12_288 {
                    break;
                }
                if let Ok(page) = store.timeline_page(account_id, &conv.conversation_id, None, 5) {
                    for msg in page.items {
                        if recent_history.len() >= 20 || total_bytes >= 12_288 {
                            break;
                        }
                        if msg.content_state != "available" || msg.expires_at_ms.is_some() {
                            continue;
                        }
                        let Some(body) = msg.decrypted_body else {
                            continue;
                        };
                        let trimmed = body.trim();
                        if trimmed.is_empty() || trimmed.len() > 1024 {
                            continue;
                        }
                        total_bytes += trimmed.len() + conv.title.len() + 64;
                        recent_history.push(PairedHistoryItem {
                            provider_event_id: msg.provider_event_id,
                            plane: conv.plane.clone(),
                            crypto_suite: conv.crypto_suite.clone(),
                            kind: conv.kind.clone(),
                            external_id: conv.external_id.clone(),
                            conversation_title: conv.title.clone(),
                            sender_external_id: msg.sender_external_id,
                            text: trimmed.to_owned(),
                            created_at_ms: msg.created_at_ms,
                        });
                    }
                }
            }
        }
        let mut synced_settings = std::collections::BTreeMap::new();
        if include_account_keys {
            for k in [
                "ui_theme_mode",
                "ui_locale",
                "privacy.dm_policy",
                "endpoint_proxy_url",
            ] {
                if let Ok(Some(v)) = store.get_setting(account_id, k)
                    && !v.trim().is_empty()
                    && v.len() <= 512
                {
                    synced_settings.insert(k.to_owned(), v);
                }
            }
        }
        let payload = DevicePairingPayload {
            format: "relaychat-device-pair-v1".into(),
            nostr_public_key: acct.nostr_public_key,
            nostr_secret_hex: if include_account_keys {
                secrets.nostr_secret_hex.clone()
            } else {
                None
            },
            bunker_uri: if include_account_keys {
                secrets.bunker_uri.clone()
            } else {
                None
            },
            nip46_client_secret_hex: if include_account_keys {
                secrets.nip46_client_secret_hex.clone()
            } else {
                None
            },
            display_name: acct.display_name,
            origin_device_id: secrets.device_id.clone(),
            origin_device_pub_b64: device_pub_b64,
            mls_keypackage_b64: mls_kp_b64,
            endpoints,
            issued_at_ms: ts,
            device_signature_b64: BASE64_STD.encode(sig),
            recent_history,
            synced_settings,
        };
        let pairing_code: Zeroizing<String> =
            match passphrase.map(str::trim).filter(|s| !s.is_empty()) {
                Some(user_pass) => {
                    if user_pass.len() < 8 || user_pass.len() > 256 {
                        return Err(EngineError::InvalidRequest);
                    }
                    Zeroizing::new(user_pass.to_owned())
                }
                None => {
                    let raw = random_bytes::<8>();
                    let hx = hex::encode(raw).to_ascii_uppercase();
                    Zeroizing::new(format!(
                        "{}-{}-{}-{}",
                        &hx[0..4],
                        &hx[4..8],
                        &hx[8..12],
                        &hx[12..16]
                    ))
                }
            };
        let salt = random_bytes::<16>();
        let aead_key = crate::crypto::derive_passphrase_key(&pairing_code, &salt)?;
        let plain_res = serde_json::to_vec(&payload);
        drop(payload);
        let plain = Zeroizing::new(plain_res.map_err(|_| EngineError::CryptoFailure)?);
        let cipher = crate::crypto::encrypt_field(&aead_key, "pair", "bundle", "v2", &plain)?;
        let token = format!(
            "relaychat-pair-v2:{}:{}",
            BASE64_STD.encode(salt),
            BASE64_STD.encode(cipher)
        );
        Ok((token, pairing_code))
    }

    /// Accepts a passphrase-sealed `relaychat-pair-v2:<salt>:<cipher>` bundle (`devices.pair` `accept`),
    /// verifying the out-of-band pairing code and Ed25519 device attestation (Alert #8).
    /// Rejects legacy key-in-token `relaychat-pair-v1:` bundles.
    pub fn accept_device_pairing_bundle_v2(
        &self,
        store: &ClientStore,
        existing_account_id: Option<&str>,
        pairing_token: &str,
        passphrase: &str,
    ) -> Result<serde_json::Value, EngineError> {
        let trimmed_tok = pairing_token.trim();
        let trimmed_code = passphrase.trim();
        if trimmed_tok.len() > 131_072 {
            return Err(EngineError::PayloadTooLarge);
        }
        if trimmed_code.len() < 8 || trimmed_code.len() > 256 {
            return Err(EngineError::InvalidRequest);
        }
        let rest = trimmed_tok
            .strip_prefix("relaychat-pair-v2:")
            .ok_or(EngineError::InvalidRequest)?;
        let (salt_b64, cip_b64) = rest.split_once(':').ok_or(EngineError::InvalidRequest)?;
        let salt_vec = BASE64_STD
            .decode(salt_b64)
            .map_err(|_| EngineError::InvalidRequest)?;
        if salt_vec.len() != 16 {
            return Err(EngineError::InvalidRequest);
        }
        let mut salt = [0u8; 16];
        salt.copy_from_slice(&salt_vec);
        let cipher = BASE64_STD
            .decode(cip_b64)
            .map_err(|_| EngineError::InvalidRequest)?;
        let aead_key = crate::crypto::derive_passphrase_key(trimmed_code, &salt)?;
        let plain = Zeroizing::new(crate::crypto::decrypt_field(
            &aead_key, "pair", "bundle", "v2", &cipher,
        )?);
        let payload: DevicePairingPayload =
            serde_json::from_slice(&plain).map_err(|_| EngineError::InvalidRequest)?;
        if payload.format != "relaychat-device-pair-v1" {
            return Err(EngineError::InvalidRequest);
        }
        if payload.origin_device_id.trim().is_empty()
            || payload.origin_device_id.len() > 64
            || payload.origin_device_id.chars().any(char::is_control)
        {
            return Err(EngineError::InvalidRequest);
        }
        if let (Some(kp_b64), Some(npk)) = (
            payload.mls_keypackage_b64.as_deref(),
            payload.nostr_public_key.as_deref(),
        ) {
            Self::validate_peer_key_package_b64(kp_b64, Some(npk))?;
        }
        let dev_pub = base64::engine::general_purpose::URL_SAFE_NO_PAD
            .decode(&payload.origin_device_pub_b64)
            .or_else(|_| BASE64_STD.decode(&payload.origin_device_pub_b64))
            .map_err(|_| EngineError::InvalidRequest)?;
        if dev_pub.len() != 32 {
            return Err(EngineError::InvalidRequest);
        }
        let mut dev_pk_arr = [0u8; 32];
        dev_pk_arr.copy_from_slice(&dev_pub);
        let sig = BASE64_STD
            .decode(&payload.device_signature_b64)
            .map_err(|_| EngineError::InvalidRequest)?;
        let canonical = format!(
            "pair-v1:{}:{}:{}:{}",
            payload.nostr_public_key.as_deref().unwrap_or("local"),
            payload.origin_device_id,
            payload.origin_device_pub_b64,
            payload.issued_at_ms
        );
        crate::crypto::verify_ed25519_detached(&dev_pk_arr, canonical.as_bytes(), &sig)?;

        const MAX_PAIRING_BUNDLE_AGE_MS: u64 = 15 * 60 * 1000;
        const MAX_FUTURE_SKEW_MS: u64 = 60 * 1000;
        let now = crate::store::now_ms();
        if payload.issued_at_ms > now.saturating_add(MAX_FUTURE_SKEW_MS)
            || now.saturating_sub(payload.issued_at_ms) > MAX_PAIRING_BUNDLE_AGE_MS
        {
            return Err(EngineError::InvalidRequest);
        }
        let token_hash = sha256_hex(trimmed_tok.as_bytes());
        let consumed_setting_key = format!("consumed_pair:{token_hash}");
        if let Some(aid) = existing_account_id {
            let existing = store.get_account(aid)?;
            if let (Some(exp_pk), Some(bundle_pk)) = (
                existing.nostr_public_key.as_deref(),
                payload.nostr_public_key.as_deref(),
            ) && !exp_pk.eq_ignore_ascii_case(bundle_pk)
            {
                return Err(EngineError::IdentityChanged);
            }
            if store
                .get_setting(aid, &consumed_setting_key)
                .ok()
                .flatten()
                .is_some()
            {
                return Err(EngineError::IdempotencyConflict);
            }
        } else if let Some(bundle_pk) = payload.nostr_public_key.as_deref()
            && let Ok(existing_accounts) = store.list_accounts()
            && let Some(matched) = existing_accounts.into_iter().find(|a| {
                a.nostr_public_key
                    .as_deref()
                    .is_some_and(|pk| pk.eq_ignore_ascii_case(bundle_pk))
            })
            && store
                .get_setting(&matched.account_id, &consumed_setting_key)
                .ok()
                .flatten()
                .is_some()
        {
            return Err(EngineError::IdempotencyConflict);
        }
        {
            const MAX_SEEN_PAIR_TOKENS: usize = 1024;
            let mut seen = self
                .consumed_pairing_tokens
                .lock()
                .map_err(|_| EngineError::SessionClosed)?;
            if !seen.0.insert(token_hash.clone()) {
                return Err(EngineError::IdempotencyConflict);
            }
            seen.1.push_back(token_hash.clone());
            while seen.1.len() > MAX_SEEN_PAIR_TOKENS {
                if let Some(evicted) = seen.1.pop_front() {
                    seen.0.remove(&evicted);
                }
            }
        }

        let import_res: Result<String, EngineError> = match existing_account_id {
            Some(aid) => Ok(aid.to_owned()),
            None => {
                let acct_res = if let Some(ref sk_hex) = payload.nostr_secret_hex {
                    store.import_nostr_account(
                        sk_hex,
                        None,
                        payload.display_name.as_deref(),
                        payload.endpoints.clone(),
                    )
                } else if let (Some(npk), Some(buri), Some(csec)) = (
                    &payload.nostr_public_key,
                    &payload.bunker_uri,
                    &payload.nip46_client_secret_hex,
                ) {
                    store.import_nip46_bunker_account(
                        npk,
                        buri,
                        csec,
                        payload.display_name.as_deref(),
                        payload.endpoints.clone(),
                    )
                } else {
                    store.create_local_account(payload.display_name.as_deref())
                };
                acct_res.map(|a| a.account_id)
            }
        };
        let target_account_id = match import_res {
            Ok(id) => id,
            Err(e) => {
                if let Ok(mut seen) = self.consumed_pairing_tokens.lock() {
                    seen.0.remove(&token_hash);
                    seen.1.retain(|h| h != &token_hash);
                }
                return Err(e);
            }
        };
        let _ = store.put_setting(&target_account_id, &consumed_setting_key, &now.to_string());
        let mdk_ref = match &payload.mls_keypackage_b64 {
            Some(kp) => format!(
                "openmls:{}:kp:{}",
                payload.origin_device_id,
                &sha256_hex(kp.as_bytes())[..16]
            ),
            None => format!("openmls:{}", payload.origin_device_id),
        };
        let device_rec = store.record_paired_device(
            &target_account_id,
            &payload.origin_device_id,
            &mdk_ref,
            &payload.origin_device_pub_b64,
        )?;
        let mut backfilled_messages = 0usize;
        for item in payload.recent_history.iter().take(40) {
            if item.text.trim().is_empty()
                || item.text.len() > 2048
                || !matches!(item.plane.as_str(), "nostr" | "relaymesh" | "bitchat")
                || !matches!(
                    item.crypto_suite.as_str(),
                    "nip17" | "noise" | "bitchat" | "public"
                )
                || !matches!(item.kind.as_str(), "direct" | "channel" | "group")
                || item.external_id.trim().is_empty()
                || item.external_id.len() > 256
                || item.external_id.chars().any(char::is_control)
                || item.sender_external_id.trim().is_empty()
                || item.sender_external_id.len() > 256
                || item.sender_external_id.chars().any(char::is_control)
            {
                continue;
            }
            let privacy = if item.crypto_suite == "public" {
                "public"
            } else {
                "private"
            };
            if let Ok(conv) = store.upsert_conversation(
                &target_account_id,
                &item.plane,
                &item.external_id,
                &item.crypto_suite,
                &item.kind,
                privacy,
                &item.conversation_title,
            ) {
                let dedup_id = format!(
                    "pair-backfill-{}-{}",
                    item.created_at_ms,
                    &sha256_hex(item.text.as_bytes())[..12]
                );
                if store
                    .insert_or_get_message(
                        &target_account_id,
                        &item.plane,
                        &conv.conversation_id,
                        item.provider_event_id.as_deref().filter(|id| {
                            !id.is_empty() && id.len() <= 256 && !id.chars().any(char::is_control)
                        }),
                        Some(&dedup_id),
                        &item.sender_external_id,
                        "text",
                        Some(&crate::store::MessageBodyEnvelope {
                            text: item.text.clone(),
                            reply_to: None,
                            reactions: Default::default(),
                            edited: false,
                        }),
                        "available",
                        None,
                        item.created_at_ms,
                        None,
                        "delivered",
                    )
                    .is_ok()
                {
                    backfilled_messages += 1;
                }
            }
        }
        for (k, v) in &payload.synced_settings {
            if v.len() <= 512
                && matches!(
                    k.as_str(),
                    "ui_theme_mode" | "ui_locale" | "privacy.dm_policy" | "endpoint_proxy_url"
                )
            {
                if k == "endpoint_proxy_url" && crate::engine::parse_socks5_proxy_addr(v).is_err() {
                    continue;
                }
                let _ = store.put_setting(&target_account_id, k, v);
            }
        }
        let account_view = store.get_account(&target_account_id)?;
        let has_kp = payload.mls_keypackage_b64.is_some();
        Ok(serde_json::json!({
            "account_id": target_account_id,
            "account": account_view,
            "paired_device": device_rec,
            "has_mls_keypackage": has_kp,
            "mls_keypackage_b64": payload.mls_keypackage_b64,
            "backfilled_messages": backfilled_messages,
        }))
    }
}
