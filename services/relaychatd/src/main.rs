use std::collections::HashMap;
use std::env;
use std::net::SocketAddr;
use std::path::PathBuf;
use std::sync::Arc;
use std::time::Duration;

use relaychatd::auth::{ensure_crypto_provider, is_hex64};
use relaychatd::db::Store;
use relaychatd::qr;
use relaychatd::server::{Config, Server};

fn env_or(key: &str, fallback: &str) -> String {
    env::var(key)
        .ok()
        .filter(|s| !s.trim().is_empty())
        .unwrap_or_else(|| fallback.to_owned())
}

fn env_bool(key: &str) -> bool {
    env::var(key)
        .ok()
        .is_some_and(|v| matches!(v.trim().to_ascii_lowercase().as_str(), "1" | "true" | "yes"))
}

fn parse_nip05_directory(raw: &str) -> HashMap<String, String> {
    let mut out = HashMap::new();
    for entry in raw.split([',', '\n', ';']) {
        let e = entry.trim();
        let Some((name, pk)) = e.split_once('=') else {
            continue;
        };
        let n = name.trim().to_ascii_lowercase();
        let p = pk.trim().to_ascii_lowercase();
        if !n.is_empty() && is_hex64(&p) {
            out.insert(n, p);
        }
    }
    out
}

#[tokio::main]
async fn main() {
    ensure_crypto_provider();

    let mut listen = env_or("RELAYCHATD_LISTEN", "127.0.0.1:8787");
    let mut db_path = env_or("RELAYCHATD_DB", "./relaychatd.sqlite3");
    let mut blob_dir = env_or("RELAYCHATD_BLOBS", "./blobs");
    let mut public_url = env_or("RELAYCHATD_PUBLIC_URL", "");
    let mut sfu_url = env_or("RELAYCHATD_SFU_URL", "wss://sfu.relaychat.example");
    let mut livekit_api_url = env_or("RELAYCHATD_LIVEKIT_API_URL", "");
    let mut livekit_key = env_or("RELAYCHATD_LIVEKIT_KEY", "relaychat-livekit");
    let mut livekit_secret = env_or("RELAYCHATD_LIVEKIT_SECRET", "");
    let mut fcm_endpoint = env_or("RELAYCHATD_FCM_ENDPOINT", "");
    let mut fcm_token = env_or("RELAYCHATD_FCM_TOKEN", "");
    let mut apns_endpoint = env_or("RELAYCHATD_APNS_ENDPOINT", "");
    let mut apns_token = env_or("RELAYCHATD_APNS_TOKEN", "");
    let mut apns_topic = env_or("RELAYCHATD_APNS_TOPIC", "");
    let mut master_key_hex = env_or("RELAYCHATD_MASTER_KEY_HEX", "");
    let mut relays_csv = env_or("RELAYCHATD_RELAYS", "wss://relay.damus.io,wss://nos.lol");
    let mut rate_limit_rps: f64 = env_or("RELAYCHATD_RATE_LIMIT_RPS", "200")
        .parse()
        .unwrap_or(200.0);
    let mut rate_limit_burst: i64 = env_or("RELAYCHATD_RATE_LIMIT_BURST", "400")
        .parse()
        .unwrap_or(400);
    let mut trust_proxy = env_bool("RELAYCHATD_TRUST_PROXY");
    let mut require_list_auth = env_bool("RELAYCHATD_BLOSSOM_REQUIRE_LIST_AUTH");
    let mut nip05_raw = env_or("RELAYCHATD_NIP05_DIRECTORY", "");
    let mut android_cert = env_or("RELAYCHATD_ANDROID_CERT_SHA256", "");
    let mut apple_app_id = env_or("RELAYCHATD_APPLE_APP_ID", "");
    let mut metrics_token = env_or("RELAYCHATD_METRICS_TOKEN", "");

    let args: Vec<String> = env::args().collect();
    let mut i = 1usize;
    while i < args.len() {
        let arg = args[i].as_str();
        let next_val = |idx: &mut usize| -> String {
            *idx += 1;
            args.get(*idx).cloned().unwrap_or_default()
        };
        let (flag, inline) = match arg.split_once('=') {
            Some((f, v)) => (f, Some(v.to_owned())),
            None => (arg, None),
        };
        match flag {
            "--listen" | "-listen" => listen = inline.unwrap_or_else(|| next_val(&mut i)),
            "--db" | "-db" => db_path = inline.unwrap_or_else(|| next_val(&mut i)),
            "--blob-dir" | "-blob-dir" => blob_dir = inline.unwrap_or_else(|| next_val(&mut i)),
            "--public-url" | "-public-url" => {
                public_url = inline.unwrap_or_else(|| next_val(&mut i))
            }
            "--sfu-url" | "-sfu-url" => sfu_url = inline.unwrap_or_else(|| next_val(&mut i)),
            "--livekit-api-url" | "-livekit-api-url" => {
                livekit_api_url = inline.unwrap_or_else(|| next_val(&mut i))
            }
            "--livekit-key" | "-livekit-key" => {
                livekit_key = inline.unwrap_or_else(|| next_val(&mut i))
            }
            "--livekit-secret" | "-livekit-secret" => {
                livekit_secret = inline.unwrap_or_else(|| next_val(&mut i))
            }
            "--fcm-endpoint" | "-fcm-endpoint" => {
                fcm_endpoint = inline.unwrap_or_else(|| next_val(&mut i))
            }
            "--fcm-token" | "-fcm-token" => fcm_token = inline.unwrap_or_else(|| next_val(&mut i)),
            "--apns-endpoint" | "-apns-endpoint" => {
                apns_endpoint = inline.unwrap_or_else(|| next_val(&mut i))
            }
            "--apns-token" | "-apns-token" => {
                apns_token = inline.unwrap_or_else(|| next_val(&mut i))
            }
            "--apns-topic" | "-apns-topic" => {
                apns_topic = inline.unwrap_or_else(|| next_val(&mut i))
            }
            "--master-key" | "-master-key" => {
                master_key_hex = inline.unwrap_or_else(|| next_val(&mut i))
            }
            "--relays" | "-relays" => relays_csv = inline.unwrap_or_else(|| next_val(&mut i)),
            "--rate-limit-rps" | "-rate-limit-rps" => {
                if let Ok(v) = inline.unwrap_or_else(|| next_val(&mut i)).parse() {
                    rate_limit_rps = v;
                }
            }
            "--rate-limit-burst" | "-rate-limit-burst" => {
                if let Ok(v) = inline.unwrap_or_else(|| next_val(&mut i)).parse() {
                    rate_limit_burst = v;
                }
            }
            "--trust-proxy" | "-trust-proxy" => {
                trust_proxy = inline.is_none_or(|v| matches!(v.as_str(), "1" | "true" | "yes"));
            }
            "--blossom-require-list-auth" | "-blossom-require-list-auth" => {
                require_list_auth =
                    inline.is_none_or(|v| matches!(v.as_str(), "1" | "true" | "yes"));
            }
            "--nip05-directory" | "-nip05-directory" => {
                nip05_raw = inline.unwrap_or_else(|| next_val(&mut i))
            }
            "--android-cert-sha256" | "-android-cert-sha256" => {
                android_cert = inline.unwrap_or_else(|| next_val(&mut i))
            }
            "--apple-app-id" | "-apple-app-id" => {
                apple_app_id = inline.unwrap_or_else(|| next_val(&mut i))
            }
            "--metrics-token" | "-metrics-token" => {
                metrics_token = inline.unwrap_or_else(|| next_val(&mut i))
            }
            _ => {}
        }
        i += 1;
    }

    let mut master_key = [0u8; 32];
    if !master_key_hex.trim().is_empty() {
        let raw = hex::decode(master_key_hex.trim()).unwrap_or_else(|e| {
            eprintln!("invalid --master-key hex: {e}");
            std::process::exit(1);
        });
        if raw.len() != 32 {
            eprintln!("--master-key must be 64 hex chars (32 bytes)");
            std::process::exit(1);
        }
        master_key.copy_from_slice(&raw);
    }

    let bootstrap_relays: Vec<String> = relays_csv
        .split(',')
        .map(|s| s.trim().to_owned())
        .filter(|s| !s.is_empty())
        .collect();

    let store = Store::open(&db_path).unwrap_or_else(|e| {
        eprintln!("open db failed: {e}");
        std::process::exit(1);
    });
    let srv = Server::new(
        store,
        Config {
            public_base_url: public_url.clone(),
            sfu_url,
            livekit_api_url,
            livekit_api_key: livekit_key,
            livekit_secret,
            fcm_endpoint,
            fcm_bearer_token: fcm_token,
            apns_endpoint,
            apns_auth_token: apns_token,
            apns_topic,
            at_rest_master_key: master_key,
            blob_dir: PathBuf::from(blob_dir),
            bootstrap_relays,
            rate_limit_rps,
            rate_limit_burst,
            trust_forwarded_headers: trust_proxy,
            require_auth_for_blossom_list: require_list_auth,
            nip05_directory: parse_nip05_directory(&nip05_raw),
            android_package_cert_sha256: android_cert,
            apple_app_id,
            metrics_bearer_token: metrics_token,
            now_fn: None,
            allow_insecure_unifiedpush_for_tests: false,
        },
    )
    .unwrap_or_else(|e| {
        eprintln!("init server failed: {e}");
        std::process::exit(1);
    });

    let pruner = Arc::clone(&srv);
    tokio::spawn(async move {
        let mut interval = tokio::time::interval(Duration::from_secs(300));
        loop {
            interval.tick().await;
            let _ = pruner.prune_expired(pruner.now());
        }
    });

    let addr: SocketAddr = listen.parse().unwrap_or_else(|e| {
        eprintln!("invalid --listen address '{listen}': {e}");
        std::process::exit(1);
    });
    let listener = tokio::net::TcpListener::bind(addr)
        .await
        .unwrap_or_else(|e| {
            eprintln!("bind {addr} failed: {e}");
            std::process::exit(1);
        });

    let origin = if !public_url.trim().is_empty() {
        public_url.trim().to_owned()
    } else {
        format!("http://{listen}")
    };
    let provision_uri = srv.provision_uri(&origin);
    eprintln!("relaychatd (Rust) listening on {listen}");
    eprintln!("relaychatd 1-scan provision URI: {provision_uri}");
    if let Ok(art) = qr::render_terminal(&provision_uri) {
        eprintln!("relaychatd scan QR with RelayChat (Me -> Scan Provisioning QR):\n{art}");
    }

    let app = srv
        .router()
        .into_make_service_with_connect_info::<SocketAddr>();
    axum::serve(listener, app)
        .with_graceful_shutdown(shutdown_signal())
        .await
        .unwrap_or_else(|e| {
            eprintln!("server error: {e}");
            std::process::exit(1);
        });
}

async fn shutdown_signal() {
    let ctrl_c = async {
        let _ = tokio::signal::ctrl_c().await;
    };
    #[cfg(unix)]
    let terminate = async {
        if let Ok(mut sig) =
            tokio::signal::unix::signal(tokio::signal::unix::SignalKind::terminate())
        {
            sig.recv().await;
        }
    };
    #[cfg(not(unix))]
    let terminate = std::future::pending::<()>();
    tokio::select! {
        _ = ctrl_c => {},
        _ = terminate => {},
    }
}
