mod support;

use std::sync::Arc;
use std::time::Duration;

use nostr::nips::nip59::{GiftWrapBuilder, UnwrappedGift};
use nostr_sdk::prelude::*;
use relaychat_nostr::session::{DeliveryState, decode_message, parse_peer, parse_relay};
use relaychat_nostr::{EngineError, Nip17Session, SessionConfig};
use support::Relay;

fn config(discovery: &Relay, inbox: &Relay) -> SessionConfig {
    SessionConfig {
        relays: vec![discovery.url.clone()],
        inbox_relays: vec![inbox.url.clone()],
        timeout_seconds: 1,
    }
}

async fn wait_for_message(session: &Arc<Nip17Session>, peer: PublicKey, text: &str) {
    tokio::time::timeout(Duration::from_secs(5), async {
        loop {
            if session
                .history(peer, 100)
                .await
                .unwrap()
                .iter()
                .any(|message| message.text == text)
            {
                break;
            }
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
    })
    .await
    .unwrap();
}

#[tokio::test]
async fn real_websocket_dm_routes_wraps_and_interoperates_with_sdk() {
    let discovery = Relay::start().await;
    let alice_inbox = Relay::start().await;
    let bob_inbox = Relay::start().await;
    let alice_keys = Keys::generate();
    let bob_keys = Keys::generate();
    let alice = Nip17Session::connect(alice_keys.clone(), config(&discovery, &alice_inbox))
        .await
        .unwrap();
    let bob = Nip17Session::connect(bob_keys.clone(), config(&discovery, &bob_inbox))
        .await
        .unwrap();

    alice
        .send_text(bob.public_key(), "one", "private hello")
        .await
        .unwrap();
    wait_for_message(&bob, alice.public_key(), "private hello").await;
    let alice_wraps: Vec<_> = alice_inbox
        .events()
        .await
        .into_iter()
        .filter(|e| e.kind == Kind::GiftWrap)
        .collect();
    let bob_wraps: Vec<_> = bob_inbox
        .events()
        .await
        .into_iter()
        .filter(|e| e.kind == Kind::GiftWrap)
        .collect();
    assert_eq!(alice_wraps.len(), 1);
    assert_eq!(bob_wraps.len(), 1);
    assert!(
        !discovery
            .events()
            .await
            .iter()
            .any(|e| e.kind == Kind::GiftWrap)
    );
    assert_eq!(private_target(&bob_wraps[0]), bob.public_key());
    assert_eq!(private_target(&alice_wraps[0]), alice.public_key());
    assert_ne!(bob_wraps[0].pubkey, alice.public_key());
    assert!(!bob_wraps[0].as_json().contains("private hello"));
    let bob_gift = UnwrappedGift::from_gift_wrap(&bob_keys, &bob_wraps[0]).unwrap();
    let alice_gift = UnwrappedGift::from_gift_wrap(&alice_keys, &alice_wraps[0]).unwrap();
    assert_eq!(bob_gift.rumor.id, alice_gift.rumor.id);
    assert_eq!(bob_gift.rumor.kind, Kind::PrivateDirectMessage);
    assert_eq!(bob_gift.rumor.content, "private hello");
    assert_eq!(
        alice.history(bob.public_key(), 100).await.unwrap()[0].delivery,
        DeliveryState::RelayAccepted
    );

    let rewrapped = GiftWrapBuilder::new(bob.public_key(), bob_gift.rumor)
        .finalize(&alice_keys)
        .unwrap();
    bob_inbox.inject(rewrapped).await;
    tokio::time::sleep(Duration::from_millis(50)).await;
    assert_eq!(bob.history(alice.public_key(), 100).await.unwrap().len(), 1);

    let external = Client::builder()
        .authenticator(SignerAuthenticator::new(bob_keys.clone()))
        .build();
    external.add_relay(&alice_inbox.url).await.unwrap();
    external.connect().and_wait(Duration::from_secs(1)).await;
    let event = PrivateDirectMessageBuilder::new(alice.public_key(), "SDK peer reply")
        .finalize(&bob_keys)
        .unwrap();
    let output = external
        .send_event(&event)
        .ok_timeout(Duration::from_secs(1))
        .await
        .unwrap();
    assert!(output.success.values().any(EventSendStatus::is_ack));
    wait_for_message(&alice, bob.public_key(), "SDK peer reply").await;
    external.shutdown().await;
    alice.close().await;
    bob.close().await;
}

fn private_target(event: &Event) -> PublicKey {
    event.tags.public_keys().next().unwrap()
}

#[tokio::test]
async fn missing_or_new_empty_dm_list_never_falls_back() {
    let discovery = Relay::start().await;
    let inbox = Relay::start().await;
    let alice = Nip17Session::connect(Keys::generate(), config(&discovery, &inbox))
        .await
        .unwrap();
    let bob_keys = Keys::generate();
    assert_eq!(
        alice
            .send_text(bob_keys.public_key(), "missing", "hello")
            .await
            .unwrap_err(),
        EngineError::RecipientNotReady
    );
    assert!(
        !inbox
            .events()
            .await
            .iter()
            .any(|e| e.kind == Kind::GiftWrap)
    );

    let old = InboxRelayList::new([RelayUrl::parse(&inbox.url).unwrap()])
        .into_event_builder()
        .custom_created_at(Timestamp::from_secs(100))
        .finalize(&bob_keys)
        .unwrap();
    let empty = EventBuilder::new(Kind::InboxRelays, "")
        .custom_created_at(Timestamp::from_secs(101))
        .finalize(&bob_keys)
        .unwrap();
    discovery.inject(old).await;
    discovery.inject(empty).await;
    assert_eq!(
        alice
            .send_text(bob_keys.public_key(), "empty", "hello")
            .await
            .unwrap_err(),
        EngineError::RecipientNotReady
    );
    alice.close().await;
}

#[tokio::test]
async fn negative_peer_ack_is_not_overridden_by_a_successful_self_copy() {
    let discovery = Relay::start().await;
    let alice_inbox = Relay::start().await;
    let bob_inbox = Relay::start().await;
    let alice = Nip17Session::connect(Keys::generate(), config(&discovery, &alice_inbox))
        .await
        .unwrap();
    let bob = Nip17Session::connect(Keys::generate(), config(&discovery, &bob_inbox))
        .await
        .unwrap();
    bob_inbox.reject_gifts(true);
    let error = alice
        .send_text(bob.public_key(), "reject", "not accepted")
        .await
        .unwrap_err();
    assert!(matches!(
        error,
        EngineError::RelayRejected | EngineError::DeliveryUnknown
    ));
    tokio::time::timeout(Duration::from_secs(3), async {
        loop {
            if alice.history(bob.public_key(), 100).await.unwrap()[0].delivery
                == DeliveryState::Failed
            {
                break;
            }
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
    })
    .await
    .unwrap();
    assert!(
        bob.history(alice.public_key(), 100)
            .await
            .unwrap()
            .is_empty()
    );
    assert!(
        alice_inbox
            .events()
            .await
            .iter()
            .any(|e| e.kind == Kind::GiftWrap)
    );
    bob_inbox.reject_gifts(false);
    bob_inbox.drop_gift_ack(true);
    assert_eq!(
        alice
            .send_text(bob.public_key(), "reject", "not accepted")
            .await
            .unwrap_err(),
        EngineError::DeliveryUnknown
    );
    assert_eq!(
        alice.history(bob.public_key(), 100).await.unwrap()[0].delivery,
        DeliveryState::Unknown
    );
    alice.close().await;
    bob.close().await;
}

#[tokio::test]
async fn uncertain_retry_preserves_ids_and_late_ack_upgrades_state() {
    let discovery = Relay::start().await;
    let alice_inbox = Relay::start().await;
    let bob_inbox = Relay::start().await;
    let alice = Nip17Session::connect(Keys::generate(), config(&discovery, &alice_inbox))
        .await
        .unwrap();
    let bob = Nip17Session::connect(Keys::generate(), config(&discovery, &bob_inbox))
        .await
        .unwrap();
    bob_inbox.drop_gift_ack(true);
    assert_eq!(
        alice
            .send_text(bob.public_key(), "retry", "hello")
            .await
            .unwrap_err(),
        EngineError::DeliveryUnknown
    );
    wait_for_message(&bob, alice.public_key(), "hello").await;
    let before: Vec<_> = bob_inbox
        .events()
        .await
        .into_iter()
        .filter(|e| e.kind == Kind::GiftWrap)
        .collect();
    assert_eq!(before.len(), 1);
    assert_eq!(
        alice
            .send_text(bob.public_key(), "retry", "different")
            .await
            .unwrap_err(),
        EngineError::IdempotencyConflict
    );
    bob_inbox.drop_gift_ack(false);
    assert_eq!(
        alice
            .send_text(bob.public_key(), "retry", "hello")
            .await
            .unwrap(),
        before[0].id.to_hex()
    );
    let after: Vec<_> = bob_inbox
        .events()
        .await
        .into_iter()
        .filter(|e| e.kind == Kind::GiftWrap)
        .collect();
    assert_eq!(after.len(), 1);

    bob_inbox.drop_gift_ack(true);
    assert_eq!(
        alice
            .send_text(bob.public_key(), "late", "late receipt")
            .await
            .unwrap_err(),
        EngineError::DeliveryUnknown
    );
    let events = bob_inbox.events().await;
    let late = events
        .iter()
        .filter(|e| e.kind == Kind::GiftWrap)
        .find(|e| e.id != before[0].id)
        .unwrap();
    bob_inbox.late_ack(late.id, true);
    tokio::time::timeout(Duration::from_secs(3), async {
        loop {
            if alice
                .history(bob.public_key(), 100)
                .await
                .unwrap()
                .iter()
                .any(|m| m.text == "late receipt" && m.delivery == DeliveryState::RelayAccepted)
            {
                break;
            }
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
    })
    .await
    .unwrap();
    bob_inbox.late_ack(late.id, false);
    tokio::time::sleep(Duration::from_millis(20)).await;
    assert_eq!(
        alice
            .send_text(bob.public_key(), "late", "late receipt")
            .await
            .unwrap(),
        late.id.to_hex()
    );
    alice.close().await;
    bob.close().await;
}

#[test]
fn rejects_forged_rumor_ids_missing_ids_wrong_sender_and_modified_wraps() {
    let sender = Keys::generate();
    let receiver = Keys::generate();
    let mut rumor = EventBuilder::new(Kind::PrivateDirectMessage, "hello")
        .tag(Tag::public_key(receiver.public_key()))
        .finalize_unsigned(sender.public_key());
    rumor.ensure_id();
    let valid = GiftWrapBuilder::new(receiver.public_key(), rumor.clone())
        .finalize(&sender)
        .unwrap();
    assert!(decode_message(&receiver, &valid).is_ok());
    let mut forged = rumor.clone();
    forged.id = Some(EventId::from_byte_array([0; 32]));
    let event = GiftWrapBuilder::new(receiver.public_key(), forged)
        .finalize(&sender)
        .unwrap();
    assert_eq!(
        decode_message(&receiver, &event).unwrap_err(),
        EngineError::CryptoFailure
    );
    let mut missing = rumor.clone();
    missing.id = None;
    let missing_wrap = wrap_raw(&sender, &receiver, missing, Kind::Seal);
    assert_eq!(
        decode_message(&receiver, &missing_wrap).unwrap_err(),
        EngineError::InvalidRequest
    );
    let wrong_seal = wrap_raw(&sender, &receiver, rumor.clone(), Kind::TextNote);
    assert_eq!(
        decode_message(&receiver, &wrong_seal).unwrap_err(),
        EngineError::InvalidRequest
    );
    let mut mismatch = rumor;
    mismatch.pubkey = Keys::generate().public_key();
    let event = GiftWrapBuilder::new(receiver.public_key(), mismatch)
        .finalize(&sender)
        .unwrap();
    assert_eq!(
        decode_message(&receiver, &event).unwrap_err(),
        EngineError::CryptoFailure
    );
    let mut changed = valid;
    changed.id = EventId::from_byte_array([0; 32]);
    assert_eq!(
        decode_message(&receiver, &changed).unwrap_err(),
        EngineError::CryptoFailure
    );
}

fn wrap_raw(sender: &Keys, receiver: &Keys, rumor: UnsignedEvent, seal_kind: Kind) -> Event {
    let content = nostr::nips::nip44::encrypt(
        sender.secret_key(),
        &receiver.public_key(),
        rumor.as_json(),
        nostr::nips::nip44::Version::default(),
    )
    .unwrap();
    let seal = EventBuilder::new(seal_kind, content)
        .finalize(sender)
        .unwrap();
    let ephemeral = Keys::generate();
    let content = nostr::nips::nip44::encrypt(
        ephemeral.secret_key(),
        &receiver.public_key(),
        seal.as_json(),
        nostr::nips::nip44::Version::default(),
    )
    .unwrap();
    EventBuilder::new(Kind::GiftWrap, content)
        .tag(Tag::public_key(receiver.public_key()))
        .finalize(&ephemeral)
        .unwrap()
}

#[tokio::test]
async fn enforces_utf8_bytes_and_closed_session() {
    let relay = Relay::start().await;
    let alice = Nip17Session::connect(Keys::generate(), config(&relay, &relay))
        .await
        .unwrap();
    assert_eq!(
        alice
            .send_text(Keys::generate().public_key(), "large", &"中".repeat(1366))
            .await
            .unwrap_err(),
        EngineError::PayloadTooLarge
    );
    alice.close().await;
    assert_eq!(
        alice.contacts().await.unwrap_err(),
        EngineError::SessionClosed
    );
}

#[test]
fn rejects_unsafe_urls_and_private_key_inputs() {
    for url in [
        "ws://example.org",
        "https://example.org",
        "wss://user:pass@example.org",
        "wss://example.org/#fragment",
        "wss://example.org/?token=not-a-secret",
    ] {
        assert_eq!(parse_relay(url).unwrap_err(), EngineError::InvalidRelay);
    }
    assert!(parse_relay("ws://127.0.0.1:1234").is_ok());
    assert!(parse_relay("wss://example.org").is_ok());
    for peer in ["nsec1not-a-key", "abc", "npub1invalid"] {
        assert_eq!(parse_peer(peer).unwrap_err(), EngineError::InvalidRecipient);
    }
}

#[test]
fn rejects_expired_future_multi_recipient_and_legacy_messages() {
    let sender = Keys::generate();
    let receiver = Keys::generate();
    let other = Keys::generate();
    let rumors = [
        EventBuilder::new(Kind::PrivateDirectMessage, "expired")
            .tag(Tag::public_key(receiver.public_key()))
            .tag(Tag::parse(["expiration", "1"]).unwrap())
            .finalize_unsigned(sender.public_key()),
        EventBuilder::new(Kind::PrivateDirectMessage, "future")
            .tag(Tag::public_key(receiver.public_key()))
            .custom_created_at(Timestamp::from_secs(u64::MAX))
            .finalize_unsigned(sender.public_key()),
        EventBuilder::new(Kind::PrivateDirectMessage, "multi")
            .tag(Tag::public_key(receiver.public_key()))
            .tag(Tag::public_key(other.public_key()))
            .finalize_unsigned(sender.public_key()),
        EventBuilder::new(Kind::from(4u16), "legacy")
            .tag(Tag::public_key(receiver.public_key()))
            .finalize_unsigned(sender.public_key()),
    ];
    for mut rumor in rumors {
        rumor.ensure_id();
        let event = wrap_raw(&sender, &receiver, rumor, Kind::Seal);
        assert_eq!(
            decode_message(&receiver, &event).unwrap_err(),
            EngineError::InvalidRequest
        );
    }
}

#[tokio::test]
async fn closing_during_an_inflight_send_does_not_restart_the_session() {
    let discovery = Relay::start().await;
    let alice_inbox = Relay::start().await;
    let bob_inbox = Relay::start().await;
    let alice = Nip17Session::connect(Keys::generate(), config(&discovery, &alice_inbox))
        .await
        .unwrap();
    let bob = Nip17Session::connect(Keys::generate(), config(&discovery, &bob_inbox))
        .await
        .unwrap();
    bob_inbox.drop_gift_ack(true);
    let sending = alice.clone();
    let peer = bob.public_key();
    let task = tokio::spawn(async move { sending.send_text(peer, "closing", "in flight").await });
    wait_for_message(&bob, alice.public_key(), "in flight").await;
    tokio::time::timeout(Duration::from_secs(3), alice.close())
        .await
        .unwrap();
    assert_eq!(task.await.unwrap().unwrap_err(), EngineError::SessionClosed);
    assert_eq!(
        alice.contacts().await.unwrap_err(),
        EngineError::SessionClosed
    );
    bob.close().await;
}

#[tokio::test]
async fn late_ack_from_a_previous_recipient_route_is_preserved() {
    let discovery = Relay::start().await;
    let alice_inbox = Relay::start().await;
    let old_inbox = Relay::start().await;
    let new_inbox = Relay::start().await;
    let bob_keys = Keys::generate();
    let alice = Nip17Session::connect(Keys::generate(), config(&discovery, &alice_inbox))
        .await
        .unwrap();
    let bob = Nip17Session::connect(bob_keys.clone(), config(&discovery, &old_inbox))
        .await
        .unwrap();
    old_inbox.drop_gift_ack(true);
    new_inbox.drop_gift_ack(true);
    assert_eq!(
        alice
            .send_text(bob.public_key(), "route", "route change")
            .await
            .unwrap_err(),
        EngineError::DeliveryUnknown
    );
    let wrap = old_inbox
        .events()
        .await
        .into_iter()
        .find(|event| event.kind == Kind::GiftWrap)
        .unwrap();
    let updated = InboxRelayList::new([RelayUrl::parse(&new_inbox.url).unwrap()])
        .into_event_builder()
        .custom_created_at(Timestamp::from_secs(Timestamp::now().as_secs() + 1))
        .finalize(&bob_keys)
        .unwrap();
    discovery.inject(updated).await;
    assert_eq!(
        alice
            .send_text(bob.public_key(), "route", "route change")
            .await
            .unwrap_err(),
        EngineError::DeliveryUnknown
    );
    let retry = new_inbox
        .events()
        .await
        .into_iter()
        .find(|event| event.kind == Kind::GiftWrap)
        .unwrap();
    assert_eq!(retry.id, wrap.id);
    old_inbox.late_ack(wrap.id, true);
    tokio::time::timeout(Duration::from_secs(3), async {
        while alice.history(bob.public_key(), 100).await.unwrap()[0].delivery
            != DeliveryState::RelayAccepted
        {
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
    })
    .await
    .unwrap();
    alice.close().await;
    bob.close().await;
}
