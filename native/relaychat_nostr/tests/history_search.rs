use relaychat_nostr::session::EngineError;
use relaychat_nostr::store::{
    AttachmentDescriptor, ClientStore, EndpointConfig, MessageBodyEnvelope,
};

#[test]
fn searches_older_than_2000_and_pages_through_tied_timestamps() {
    let store = ClientStore::open_in_memory(".".into()).unwrap();
    let account = store
        .create_nostr_account(
            None,
            EndpointConfig {
                relays: vec![],
                dm_relays: vec![],
                blossom_url: String::new(),
                service_url: String::new(),
                call_url: String::new(),
            },
        )
        .unwrap();
    let aid = &account.account_id;
    let peer = "ab".repeat(32);
    let conv = store
        .upsert_conversation(aid, "nostr", &peer, "nip17", "direct", "private", "Bob")
        .unwrap();
    let insert = |text: &str, created| {
        store
            .insert_or_get_message(
                aid,
                "nostr",
                &conv.conversation_id,
                None,
                None,
                &peer,
                "text",
                Some(&MessageBodyEnvelope {
                    text: text.into(),
                    reply_to: None,
                    reactions: Default::default(),
                    edited: false,
                }),
                "available",
                None,
                created,
                None,
                "delivered",
            )
            .unwrap()
            .message_id
    };
    let old = insert("请查收季度总结", 1);
    let file = AttachmentDescriptor {
        url: "https://example.org/private-link".into(),
        mime_type: "application/pdf".into(),
        file_name: "2026年财务报表_100%.PDF".into(),
        algorithm: "aes-gcm".into(),
        key_hex: "22".repeat(32),
        nonce_hex: "33".repeat(12),
        ciphertext_sha256: "11".repeat(32),
        plaintext_sha256: "44".repeat(32),
        bytes: 17,
        duration_ms: None,
        waveform: vec![],
        thumbnail_b64: None,
    };
    let attachment = store
        .insert_attachment(aid, &old, &file, None, "available")
        .unwrap();
    store
        .put_setting(
            aid,
            &format!("voice_transcript:{}", attachment.attachment_id),
            "集合地点 海边",
        )
        .unwrap();
    assert_eq!(
        store
            .search_messages(aid, "from:abab on:1970-01-01 海边", 5)
            .unwrap()[0]
            .message_id,
        old
    );
    assert!(
        store
            .search_messages(aid, "from:ffff 海边", 5)
            .unwrap()
            .is_empty()
    );
    assert!(
        store
            .search_messages(aid, "on:1970-01-02 海边", 5)
            .unwrap()
            .is_empty()
    );
    assert!(
        store
            .search_messages(aid, "private-link", 1)
            .unwrap()
            .is_empty()
    );
    assert_eq!(
        store.search_messages(aid, "财务", 1).unwrap()[0].message_id,
        old
    );
    let mut expected = Vec::new();
    for i in 0..2050 {
        if i % 50 == 0 {
            expected.push(insert("新的季度总结", 2));
        } else {
            insert("普通消息", 2);
        }
    }
    expected.sort_unstable_by(|a, b| b.cmp(a));
    expected.push(old.clone());
    let results = store.search_messages(aid, "季度总结", 100).unwrap();
    assert_eq!(
        results
            .into_iter()
            .map(|m| m.message_id)
            .collect::<Vec<_>>(),
        expected
    );
    let results = store.search_messages(aid, "查收 报表_100%.pdf", 1).unwrap();
    assert_eq!(results[0].message_id, old);
    assert_eq!(results[0].attachments[0].file_name, file.file_name);
    assert_eq!(store.search_messages(aid, "普通", 999).unwrap().len(), 100);
    store.lock_account(aid).unwrap();
    assert!(matches!(
        store.search_messages(aid, "财务", 1),
        Err(EngineError::AccountLocked)
    ));
}
