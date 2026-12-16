//! The account NIP-17 key is shared even by formerly paired devices. Only
//! per-recipient ciphertext may enter that transport, never personal state.
use crate::crypto::{decrypt_field, derive_subkey, encrypt_field, sha256_hex};
use crate::store::{AccountSecrets, ConversationView, now_ms};
use crate::{EngineError, RelayChatEngine};
use base64::{Engine, engine::general_purpose::URL_SAFE_NO_PAD as B64};
use ed25519_dalek::{SigningKey, VerifyingKey};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use std::collections::{BTreeMap, BTreeSet};
use std::sync::Arc;
use x25519_dalek::{PublicKey, StaticSecret};
use zeroize::Zeroizing;

const ENABLED: &str = "privacy.personal_sync";
const STARS: &str = "starred_messages";
type Stars = BTreeMap<String, BTreeSet<String>>;
type Result<T> = std::result::Result<T, EngineError>;

#[derive(Serialize, Deserialize)]
struct Change {
    plane: String,
    external_id: String,
    clock: u64,
    operation: Operation,
}

#[derive(Serialize, Deserialize)]
enum Operation {
    Draft(String),
    Star { event: String, enabled: bool },
    Read(u64),
}

impl Change {
    fn clock_key(&self) -> String {
        let item = match &self.operation {
            Operation::Star { event, .. } => Some(event),
            _ => None,
        };
        let identity = json!([self.plane, self.external_id, item]).to_string();
        format!("personal_clock:{}", sha256_hex(identity.as_bytes()))
    }
}

// RFC 7748 Montgomery form of the Ed25519 keys already verified at pairing.
fn pair_key(local: &AccountSecrets, peer: &str) -> Result<Zeroizing<[u8; 32]>> {
    let raw: [u8; 32] = B64
        .decode(peer)
        .map_err(|_| EngineError::CryptoFailure)?
        .try_into()
        .map_err(|_| EngineError::CryptoFailure)?;
    let public = VerifyingKey::from_bytes(&raw).map_err(|_| EngineError::CryptoFailure)?;
    let secret_bytes = local.device_ed25519_secret()?;
    let signing = SigningKey::from_bytes(&secret_bytes);
    let secret = StaticSecret::from(signing.to_scalar_bytes());
    let shared = secret.diffie_hellman(&PublicKey::from(public.to_montgomery().to_bytes()));
    if !shared.was_contributory() {
        return Err(EngineError::CryptoFailure);
    }
    derive_subkey(shared.as_bytes(), b"relaychat/personal-sync/v1")
}

fn active_peer(device: &Value) -> bool {
    device["current"] == false && device["verified"] == true && device["revoked"] == false
}

#[tokio::test]
async fn paired_changes_are_private_ordered_and_session_bound() {
    use crate::store::MessageBodyEnvelope;
    use nostr_sdk::prelude::*;
    let a = RelayChatEngine::open(None).unwrap();
    let b = RelayChatEngine::open(None).unwrap();
    let aa = a
        .store
        .create_nostr_account(None, Default::default())
        .unwrap();
    let aid = &aa.account_id;
    let conv = a
        .store
        .upsert_conversation(
            aid,
            "nostr",
            &"ab".repeat(32),
            "nip17",
            "direct",
            "private",
            "Chat",
        )
        .unwrap();
    let event = "cd".repeat(32);
    a.store
        .insert_or_get_message(
            aid,
            "nostr",
            &conv.conversation_id,
            Some(&event),
            None,
            &conv.external_id,
            "text",
            Some(&MessageBodyEnvelope {
                text: "message".into(),
                reply_to: None,
                reactions: Default::default(),
                edited: false,
            }),
            "available",
            None,
            100,
            None,
            "delivered",
        )
        .unwrap();
    let (token, code) = a
        .mls
        .export_device_pairing_bundle_v2(&a.store, aid, true, None)
        .unwrap();
    let accepted = b
        .mls
        .accept_device_pairing_bundle_v2(&b.store, None, &token, &code)
        .unwrap();
    let bid = accepted["account_id"].as_str().unwrap();
    let gen_b = b.store.get_account(bid).unwrap().session_generation;
    let local = b
        .store
        .list_conversations(bid, true)
        .unwrap()
        .pop()
        .unwrap();
    let cid = &local.conversation_id;
    let key = format!("draft:{cid}");
    let draft = || Operation::Draft("secret draft".into());
    let send = |op| a.seal_change(aid, &conv, op).unwrap();
    assert!(send(draft()).is_empty());
    a.put_personal_setting(aid, Some(aa.session_generation), ENABLED, "1")
        .unwrap();
    assert!(send(draft()).is_empty()); // one-way pairing is not enough
    let (token, code) = b
        .mls
        .export_device_pairing_bundle_v2(&b.store, bid, false, None)
        .unwrap();
    a.mls
        .accept_device_pairing_bundle_v2(&a.store, Some(aid), &token, &code)
        .unwrap();
    let first = send(draft()).pop().unwrap();
    assert!(!first.to_string().contains("secret draft"));
    assert!(b.apply_personal(bid, gen_b, &first).is_err());
    b.store.put_setting(bid, ENABLED, "1").unwrap();
    let mut damaged = first.clone();
    damaged["data"] = json!("AAAA");
    assert!(b.apply_personal(bid, gen_b, &damaged).is_err());
    let signer = a.store.account_nostr_signer(aid).unwrap().unwrap();
    let receiver = b.store.account_nostr_signer(bid).unwrap().unwrap();
    let pk = signer.public_key();
    let rumor = EventBuilder::new(
        Kind::PrivateDirectMessage,
        format!("__relaychat_sync_v1__:{first}"),
    )
    .tag(Tag::public_key(pk))
    .finalize_unsigned(pk);
    let wrap = signer.wrap_nip59_gift(pk, rumor).await.unwrap();
    assert!(!wrap.as_json().contains("secret draft"));
    b.handle_inbound_nostr_event(bid, &receiver, wrap)
        .await
        .unwrap();
    let apply = |packet: &Value| b.apply_personal(bid, gen_b, packet).unwrap();
    assert_eq!(
        b.store.get_setting(bid, &key).unwrap().as_deref(),
        Some("secret draft")
    );
    apply(&send(Operation::Draft(String::new()))[0]);
    apply(&first);
    assert_eq!(b.store.get_setting(bid, &key).unwrap().as_deref(), Some(""));

    let star = |enabled| {
        send(Operation::Star {
            event: event.clone(),
            enabled,
        })
        .pop()
        .unwrap()
    };
    let marked = star(true);
    apply(&marked);
    let message = b
        .store
        .personal_star_target(bid, cid, &event)
        .unwrap()
        .unwrap();
    assert!(b.stars(bid).unwrap()[cid].contains(&message));
    apply(&star(false));
    apply(&marked);
    assert!(b.stars(bid).unwrap().is_empty());
    assert_eq!(local.unread_count, 1);
    apply(&send(Operation::Read(100))[0]);
    apply(&send(Operation::Read(50))[0]);
    assert_eq!(b.store.get_conversation(bid, cid).unwrap().unread_count, 0);

    let delayed = send(draft()).pop().unwrap();
    apply(&delayed);
    b.put_personal_setting(bid, Some(gen_b), &key, "local edit")
        .unwrap();
    apply(&delayed);
    assert_eq!(
        b.store.get_setting(bid, &key).unwrap().as_deref(),
        Some("local edit")
    );

    let pending = send(draft()).pop().unwrap();
    b.store.lock_account(bid).unwrap();
    assert!(b.apply_personal(bid, gen_b, &pending).is_err());
    let next = b
        .store
        .unlock_account(bid, None)
        .unwrap()
        .session_generation;
    assert!(b.apply_personal(bid, gen_b, &pending).is_err());
    b.store
        .revoke_local_device(bid, first["from"].as_str().unwrap())
        .unwrap();
    assert!(b.apply_personal(bid, next, &pending).is_err());
    a.store
        .revoke_local_device(aid, first["to"].as_str().unwrap())
        .unwrap();
    assert!(!a.can_publish_personal(aid, aa.session_generation, &pending));
    assert!(send(draft()).is_empty());
    b.store.delete_account(bid).unwrap();
    assert!(b.apply_personal(bid, next, &pending).is_err());
}

impl RelayChatEngine {
    fn personal_enabled(&self, aid: &str) -> bool {
        self.store
            .get_setting(aid, ENABLED)
            .ok()
            .flatten()
            .as_deref()
            == Some("1")
    }

    pub(crate) fn can_publish_personal(&self, aid: &str, generation: u64, packet: &Value) -> bool {
        self.verify_generation(aid, Some(generation)).is_ok()
            && self.personal_enabled(aid)
            && self.store.list_local_devices(aid).is_ok_and(|devices| {
                devices
                    .iter()
                    .any(|d| active_peer(d) && d["device_id"] == packet["to"])
            })
    }

    fn clock(&self, aid: &str, change: &Change) -> Result<(u64, String)> {
        match self.store.get_setting(aid, &change.clock_key())? {
            None => Ok((0, String::new())),
            Some(raw) => serde_json::from_str(&raw).map_err(|_| EngineError::CryptoFailure),
        }
    }

    fn seal_change(
        &self,
        aid: &str,
        conv: &ConversationView,
        operation: Operation,
    ) -> Result<Vec<Value>> {
        if !matches!(conv.plane.as_str(), "nostr" | "marmot") || !self.personal_enabled(aid) {
            return Ok(vec![]);
        }
        let me = self.store.load_account_secrets(aid)?;
        let mut change = Change {
            plane: conv.plane.clone(),
            external_id: conv.external_id.clone(),
            clock: now_ms(),
            operation,
        };
        if !matches!(change.operation, Operation::Read(_)) {
            change.clock = change
                .clock
                .max(self.clock(aid, &change)?.0.saturating_add(1));
            self.store.put_setting(
                aid,
                &change.clock_key(),
                &json!([change.clock, me.device_id]).to_string(),
            )?;
        }
        let plain =
            Zeroizing::new(serde_json::to_vec(&change).map_err(|_| EngineError::InvalidRequest)?);
        if plain.len() > 24_576 {
            return Ok(vec![]);
        }
        let mut packets = Vec::new();
        for peer in self
            .store
            .list_local_devices(aid)?
            .iter()
            .filter(|d| active_peer(d))
        {
            let (Some(to), Some(pk)) = (peer["device_id"].as_str(), peer["public_key"].as_str())
            else {
                continue;
            };
            let Ok(key) = pair_key(&me, pk) else { continue };
            let sealed = encrypt_field(&key, &me.device_id, "personal_v1", to, &plain)?;
            packets.push(
                json!({"kind":"personal_v1","from":me.device_id,"to":to,"data":B64.encode(sealed)}),
            );
        }
        Ok(packets)
    }

    fn queue_personal(
        self: &Arc<Self>,
        aid: &str,
        generation: u64,
        conv: &ConversationView,
        op: Operation,
    ) {
        let Ok(packets) = self.seal_change(aid, conv, op) else {
            return;
        };
        if packets.is_empty() {
            return;
        }
        let engine = self.clone();
        let aid = aid.to_owned();
        tokio::spawn(async move {
            for packet in packets {
                if engine.can_publish_personal(&aid, generation, &packet) {
                    engine
                        .publish_sync_checked(&aid, packet, Some(generation))
                        .await;
                }
            }
        });
    }

    pub(crate) fn sync_read_position(
        self: &Arc<Self>,
        aid: &str,
        generation: u64,
        conv: &ConversationView,
        at: u64,
    ) {
        if self.verify_generation(aid, Some(generation)).is_ok() {
            self.queue_personal(aid, generation, conv, Operation::Read(at));
        }
    }

    fn stars(&self, aid: &str) -> Result<Stars> {
        let raw = self
            .store
            .get_setting(aid, STARS)?
            .unwrap_or_else(|| "{}".into());
        serde_json::from_str(&raw).map_err(|_| EngineError::InvalidRequest)
    }

    pub(crate) fn put_personal_setting(
        self: &Arc<Self>,
        aid: &str,
        generation: Option<u64>,
        name: &str,
        value: &str,
    ) -> Result<u64> {
        let _guard = self
            .personal_sync_lock
            .lock()
            .map_err(|_| EngineError::SessionClosed)?;
        let acct = self.verify_generation(aid, generation)?;
        let enabled = name != ENABLED && self.personal_enabled(aid);
        let previous = (enabled && name == STARS)
            .then(|| self.stars(aid))
            .transpose()?;
        let rev = self.store.put_setting(aid, name, value)?;
        if !enabled {
            return Ok(rev);
        }
        if let Some(id) = name.strip_prefix("draft:")
            && let Ok(conv) = self.store.get_conversation(aid, id)
        {
            self.queue_personal(
                aid,
                acct.session_generation,
                &conv,
                Operation::Draft(value.to_owned()),
            );
        }
        if let Some(old) = previous
            && let Ok(new) = serde_json::from_str::<Stars>(value)
        {
            let empty = BTreeSet::new();
            for id in old.keys().chain(new.keys()).collect::<BTreeSet<_>>() {
                let before = old.get(id).unwrap_or(&empty);
                let after = new.get(id).unwrap_or(&empty);
                if before == after {
                    continue;
                }
                let Ok(conv) = self.store.get_conversation(aid, id) else {
                    continue;
                };
                for target in before.symmetric_difference(after) {
                    if let Ok(msg) = self.store.get_message(aid, target)
                        && msg.conversation_id == *id
                        && msg.expires_at_ms.is_none()
                        && msg.content_state == "available"
                        && let Some(event) = msg.provider_event_id
                    {
                        self.queue_personal(
                            aid,
                            acct.session_generation,
                            &conv,
                            Operation::Star {
                                event,
                                enabled: after.contains(target),
                            },
                        );
                    }
                }
            }
        }
        Ok(rev)
    }

    pub(crate) fn apply_personal(&self, aid: &str, generation: u64, packet: &Value) -> Result<()> {
        let _guard = self
            .personal_sync_lock
            .lock()
            .map_err(|_| EngineError::SessionClosed)?;
        self.verify_generation(aid, Some(generation))?;
        if !self.personal_enabled(aid) {
            return Err(EngineError::PermissionRequired);
        }
        let me = self.store.load_account_secrets(aid)?;
        if packet["to"] != me.device_id || packet["kind"] != "personal_v1" {
            return Err(EngineError::InvalidRequest);
        }
        let from = packet["from"].as_str().ok_or(EngineError::InvalidRequest)?;
        let peer = self
            .store
            .list_local_devices(aid)?
            .into_iter()
            .find(|d| active_peer(d) && d["device_id"] == from)
            .ok_or(EngineError::PermissionRequired)?;
        let key = pair_key(
            &me,
            peer["public_key"]
                .as_str()
                .ok_or(EngineError::CryptoFailure)?,
        )?;
        let data = packet["data"]
            .as_str()
            .filter(|s| s.len() <= 33_000)
            .ok_or(EngineError::InvalidRequest)?;
        let sealed = B64.decode(data).map_err(|_| EngineError::CryptoFailure)?;
        let plain = Zeroizing::new(decrypt_field(
            &key,
            from,
            "personal_v1",
            &me.device_id,
            &sealed,
        )?);
        let change: Change =
            serde_json::from_slice(&plain).map_err(|_| EngineError::InvalidRequest)?;
        if !matches!(change.plane.as_str(), "nostr" | "marmot") || change.clock > now_ms() + 300_000
        {
            return Err(EngineError::InvalidRequest);
        }
        let conv = self
            .store
            .list_conversations(aid, true)?
            .into_iter()
            .find(|c| c.plane == change.plane && c.external_id == change.external_id)
            .ok_or(EngineError::InvalidRequest)?;
        let cid = &conv.conversation_id;
        if let Operation::Read(at) = change.operation {
            if at == 0 || at > now_ms() + 300_000 {
                return Err(EngineError::InvalidRequest);
            }
            self.store.mark_conversation_read_up_to(aid, cid, at)?;
        } else {
            let stamp = (change.clock, from.to_owned());
            if stamp <= self.clock(aid, &change)? {
                return Ok(());
            }
            let clock_key = change.clock_key();
            match change.operation {
                Operation::Draft(text) => {
                    self.store
                        .put_setting(aid, &format!("draft:{cid}"), &text)?;
                }
                Operation::Star { event, enabled } => {
                    let target = self
                        .store
                        .personal_star_target(aid, cid, &event)?
                        .ok_or(EngineError::InvalidRequest)?;
                    let mut stars = self.stars(aid)?;
                    let set = stars.entry(cid.clone()).or_default();
                    if enabled {
                        set.insert(target);
                    } else {
                        set.remove(&target);
                    }
                    if set.is_empty() {
                        stars.remove(cid);
                    }
                    let value =
                        serde_json::to_string(&stars).map_err(|_| EngineError::InvalidRequest)?;
                    if value.len() > 65_536 {
                        return Err(EngineError::InvalidRequest);
                    }
                    self.store.put_setting(aid, STARS, &value)?;
                }
                Operation::Read(_) => unreachable!(),
            }
            self.store
                .put_setting(aid, &clock_key, &json!(stamp).to_string())?;
        }
        self.emit_bridge_event(
            aid,
            generation,
            "syncApplied",
            json!({"kind":"personal_v1","conversation_id":cid}),
        );
        Ok(())
    }
}
