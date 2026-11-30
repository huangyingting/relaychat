use std::collections::HashMap;
use std::ffi::{CString, c_char};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex, OnceLock};

use nostr_sdk::prelude::*;
use serde::Deserialize;
use serde_json::{Value, json};
use tokio::runtime::{Builder, Runtime};

use crate::session::{EngineError, Nip17Session, SessionConfig, parse_peer};

const MAX_REQUEST_BYTES: usize = 65_536;
const MAX_SESSIONS: usize = 8;
static SESSIONS: OnceLock<Mutex<HashMap<u64, Arc<Nip17Session>>>> = OnceLock::new();
static RUNTIME: OnceLock<Runtime> = OnceLock::new();
static NEXT_HANDLE: AtomicU64 = AtomicU64::new(1);

fn sessions() -> &'static Mutex<HashMap<u64, Arc<Nip17Session>>> {
    SESSIONS.get_or_init(|| Mutex::new(HashMap::new()))
}

fn runtime() -> &'static Runtime {
    RUNTIME.get_or_init(|| {
        Builder::new_multi_thread()
            .worker_threads(2)
            .thread_name("relaychat-nostr")
            .enable_all()
            .build()
            .expect("native runtime")
    })
}

#[derive(Deserialize)]
#[serde(tag = "command", rename_all = "snake_case", deny_unknown_fields)]
enum Request {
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
}

fn session(handle: u64) -> Result<Arc<Nip17Session>, EngineError> {
    sessions()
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
            #[allow(deprecated)]
            let allocated =
                NEXT_HANDLE.fetch_update(Ordering::Relaxed, Ordering::Relaxed, |value| {
                    value.checked_add(1)
                });
            let handle = match allocated {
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
            session(handle)?.history(parse_peer(&peer)?, limit).await?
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
    }
}

pub fn request_json(bytes: &[u8]) -> String {
    let result = std::panic::catch_unwind(|| {
        if bytes.len() > MAX_REQUEST_BYTES {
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
    let result = if data.is_null() || length > MAX_REQUEST_BYTES {
        r#"{"ok":false,"error":"invalid_request"}"#.to_owned()
    } else {
        request_json(unsafe { std::slice::from_raw_parts(data, length) })
    };
    CString::new(result)
        .expect("JSON cannot contain unescaped NUL")
        .into_raw()
}

/// # Safety
/// `value` must be null or an allocation returned by `relaychat_nostr_request`
/// that has not already been freed.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn relaychat_nostr_free(value: *mut c_char) {
    if !value.is_null() {
        drop(unsafe { CString::from_raw(value) });
    }
}
