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
}
