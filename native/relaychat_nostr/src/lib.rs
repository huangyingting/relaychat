pub mod aux_client;
pub mod bitchat_wire;
pub mod calls;
pub mod crypto;
pub mod engine;
pub mod ffi;
pub mod media;
pub mod mesh;
pub mod mls;
pub mod nostr_ext;
pub mod session;
pub mod store;

pub use engine::RelayChatEngine;
pub use session::{EngineError, Message, Nip17Session, SessionConfig};

pub(crate) fn ensure_crypto_provider() {
    let _ = rustls::crypto::ring::default_provider().install_default();
}

pub(crate) fn tls_client_config() -> rustls::ClientConfig {
    ensure_crypto_provider();
    let mut root_store = rustls::RootCertStore::empty();
    root_store.extend(webpki_roots::TLS_SERVER_ROOTS.iter().cloned());
    rustls::ClientConfig::builder()
        .with_root_certificates(root_store)
        .with_no_client_auth()
}

#[cfg(test)]
mod tls_tests {
    use super::*;

    #[test]
    fn rustls_ring_provider_and_reqwest_tls_build_cleanly() {
        ensure_crypto_provider();
        assert!(rustls::crypto::CryptoProvider::get_default().is_some());
        let client = reqwest::Client::builder()
            .tls_backend_preconfigured(tls_client_config())
            .build();
        assert!(client.is_ok());
    }

    #[tokio::test]
    async fn rename_conversation_snapshot_relay_health_and_device_pairing_backfill() {
        let eng_a = RelayChatEngine::open(None).expect("open A");
        let acct = eng_a
            .store
            .create_local_account(Some("Alice"))
            .expect("create local");
        let conv = eng_a
            .create_conversation(
                &acct.account_id,
                "relaymesh",
                "public",
                "channel",
                "old-name",
                &[],
            )
            .await
            .expect("create conv");
        let renamed = eng_a
            .rename_conversation(&acct.account_id, &conv.conversation_id, "New Squad")
            .await
            .expect("rename");
        assert_eq!(renamed.title, "New Squad");

        let _ = eng_a
            .send_text_in_conversation(
                &acct.account_id,
                &conv.conversation_id,
                "cid-backfill-1",
                "Hello paired sibling device!",
                None,
                None,
            )
            .await
            .expect("send text");

        let snap = eng_a.snapshot(&acct.account_id).await.expect("snapshot");
        assert_eq!(snap["relay_health"]["status"], "offline");

        let token = eng_a
            .mls
            .export_device_pairing_bundle(&eng_a.store, &acct.account_id, true)
            .expect("export pairing");
        let eng_b = RelayChatEngine::open(None).expect("open B");
        let accepted = eng_b
            .accept_device_pairing(None, &token)
            .await
            .expect("accept pairing");
        assert!(accepted["backfilled_messages"].as_u64().unwrap_or(0) >= 1);
    }
}
