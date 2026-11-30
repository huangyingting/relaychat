use std::collections::HashMap;
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};

use futures_util::{SinkExt, StreamExt};
use nostr_sdk::prelude::*;
use serde_json::{Value, json};
use tokio::net::{TcpListener, TcpStream};
use tokio::sync::{Mutex, broadcast};
use tokio::task::JoinHandle;
use tokio_tungstenite::accept_async;
use tokio_tungstenite::tungstenite::Message;

static CHALLENGE_COUNTER: AtomicU64 = AtomicU64::new(1);

#[derive(Clone)]
enum Signal {
    Event(Box<Event>),
    Ack(EventId, bool),
}

pub struct Relay {
    pub url: String,
    events: Arc<Mutex<Vec<Event>>>,
    reject_gifts: Arc<AtomicBool>,
    drop_gift_ack: Arc<AtomicBool>,
    signals: broadcast::Sender<Signal>,
    task: JoinHandle<()>,
}

impl Relay {
    pub async fn start() -> Self {
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let url = format!("ws://{}/", listener.local_addr().unwrap());
        let events = Arc::new(Mutex::new(Vec::new()));
        let reject_gifts = Arc::new(AtomicBool::new(false));
        let drop_gift_ack = Arc::new(AtomicBool::new(false));
        let (signals, _) = broadcast::channel(128);
        let (endpoint, store, reject, drop_ack, bus) = (
            url.clone(),
            events.clone(),
            reject_gifts.clone(),
            drop_gift_ack.clone(),
            signals.clone(),
        );
        let task = tokio::spawn(async move {
            let mut connections = tokio::task::JoinSet::new();
            loop {
                tokio::select! {
                    accepted = listener.accept() => {
                        let Ok((socket, _)) = accepted else { break };
                        connections.spawn(connection(socket, endpoint.clone(), store.clone(),
                            reject.clone(), drop_ack.clone(), bus.clone()));
                    }
                    _ = connections.join_next(), if !connections.is_empty() => {}
                }
            }
        });
        Self {
            url,
            events,
            reject_gifts,
            drop_gift_ack,
            signals,
            task,
        }
    }

    pub async fn events(&self) -> Vec<Event> {
        self.events.lock().await.clone()
    }

    pub fn reject_gifts(&self, reject: bool) {
        self.reject_gifts.store(reject, Ordering::Relaxed);
    }

    pub fn drop_gift_ack(&self, drop_ack: bool) {
        self.drop_gift_ack.store(drop_ack, Ordering::Relaxed);
    }

    pub fn late_ack(&self, id: EventId, accepted: bool) {
        let _ = self.signals.send(Signal::Ack(id, accepted));
    }

    pub async fn inject(&self, event: Event) {
        self.events.lock().await.push(event.clone());
        let _ = self.signals.send(Signal::Event(Box::new(event)));
    }
}

impl Drop for Relay {
    fn drop(&mut self) {
        self.task.abort();
    }
}

fn matches(filter: &Value, event: &Event) -> bool {
    if let Some(kinds) = filter["kinds"].as_array()
        && !kinds
            .iter()
            .any(|kind| kind.as_u64() == Some(event.kind.as_u16() as u64))
    {
        return false;
    }
    if let Some(authors) = filter["authors"].as_array()
        && !authors
            .iter()
            .any(|author| author.as_str() == Some(event.pubkey.to_hex().as_str()))
    {
        return false;
    }
    if let Some(recipients) = filter["#p"].as_array()
        && !event.tags.iter().any(|tag| {
            let values = tag.as_slice();
            values.first().is_some_and(|value| value == "p")
                && values.get(1).is_some_and(|value| {
                    recipients
                        .iter()
                        .any(|p| p.as_str() == Some(value.as_str()))
                })
        })
    {
        return false;
    }
    !filter["since"]
        .as_u64()
        .is_some_and(|since| event.created_at.as_secs() < since)
}

fn readable(event: &Event, authenticated: Option<PublicKey>) -> bool {
    event.kind != Kind::GiftWrap
        || authenticated.is_some_and(|public_key| {
            event
                .tags
                .public_keys()
                .any(|recipient| recipient == public_key)
        })
}

fn valid_auth(event: &Event, challenge: &str, url: &str) -> bool {
    event.kind.as_u16() == 22242
        && event.verify().is_ok()
        && event
            .created_at
            .as_secs()
            .abs_diff(Timestamp::now().as_secs())
            <= 60
        && event
            .tags
            .iter()
            .any(|tag| tag.as_slice() == ["challenge", challenge])
        && event
            .tags
            .iter()
            .any(|tag| tag.as_slice() == ["relay", url])
}

async fn connection(
    socket: TcpStream,
    url: String,
    events: Arc<Mutex<Vec<Event>>>,
    reject: Arc<AtomicBool>,
    drop_ack: Arc<AtomicBool>,
    signals: broadcast::Sender<Signal>,
) {
    let Ok(mut ws) = accept_async(socket).await else {
        return;
    };
    let challenge = format!(
        "relaychat-test-{}",
        CHALLENGE_COUNTER.fetch_add(1, Ordering::Relaxed)
    );
    if ws
        .send(Message::Text(json!(["AUTH", challenge]).to_string().into()))
        .await
        .is_err()
    {
        return;
    }
    let mut authenticated = None;
    let mut subscriptions: HashMap<String, Vec<Value>> = HashMap::new();
    let mut notifications = signals.subscribe();
    loop {
        tokio::select! {
            packet = ws.next() => {
                let text = match packet {
                    Some(Ok(Message::Text(text))) => text,
                    Some(Ok(Message::Ping(data))) => {
                        if ws.send(Message::Pong(data)).await.is_err() { break; }
                        continue;
                    }
                    Some(Ok(Message::Pong(_))) | Some(Ok(Message::Binary(_))) => continue,
                    _ => break,
                };
                let Ok(data) = serde_json::from_str::<Value>(&text) else { continue };
                match data[0].as_str() {
                    Some("AUTH") => {
                        let Ok(event) = Event::from_json(data[1].to_string()) else { continue };
                        let accepted = valid_auth(&event, &challenge, &url);
                        if accepted { authenticated = Some(event.pubkey); }
                        let reply = json!(["OK",event.id.to_hex(),accepted,if accepted {""} else {"invalid: auth"}]);
                        if ws.send(Message::Text(reply.to_string().into())).await.is_err() { break; }
                    }
                    Some("REQ") => {
                        let Some(id) = data[1].as_str() else { continue };
                        let Some(array) = data.as_array() else { continue };
                        let filters = array[2..].to_vec();
                        let needs_auth = filters.iter().any(|filter| filter["kinds"].as_array()
                            .is_some_and(|kinds| kinds.iter().any(|kind| kind.as_u64() == Some(1059))));
                        if needs_auth && authenticated.is_none() {
                            let reply = json!(["CLOSED", id, "auth-required: authenticate first"]);
                            if ws.send(Message::Text(reply.to_string().into())).await.is_err() { break; }
                            continue;
                        }
                        subscriptions.insert(id.to_owned(), filters.clone());
                        let mut stored = events.lock().await.clone();
                        stored.sort_by(|a,b| b.created_at.cmp(&a.created_at).then_with(|| a.id.cmp(&b.id)));
                        for event in &stored {
                            if readable(event, authenticated) && filters.iter().any(|filter| matches(filter,event)) {
                                let reply = json!(["EVENT",id,event]);
                                if ws.send(Message::Text(reply.to_string().into())).await.is_err() { return; }
                            }
                        }
                        if ws.send(Message::Text(json!(["EOSE",id]).to_string().into())).await.is_err() { break; }
                    }
                    Some("EVENT") => {
                        let Ok(event) = Event::from_json(data[1].to_string()) else { continue };
                        let accepted = event.verify().is_ok() && !(event.kind == Kind::GiftWrap && reject.load(Ordering::Relaxed));
                        if accepted {
                            let mut stored = events.lock().await;
                            if !stored.iter().any(|old| old.id == event.id) {
                                stored.push(event.clone());
                                let _ = signals.send(Signal::Event(Box::new(event.clone())));
                            }
                        }
                        if !(event.kind == Kind::GiftWrap && drop_ack.load(Ordering::Relaxed)) {
                            let reply = json!(["OK",event.id.to_hex(),accepted,if accepted {""} else {"blocked: test rejection"}]);
                            if ws.send(Message::Text(reply.to_string().into())).await.is_err() { break; }
                        }
                    }
                    Some("CLOSE") => {
                        if let Some(id) = data[1].as_str() { subscriptions.remove(id); }
                    }
                    _ => {}
                }
            }
            signal = notifications.recv() => {
                match signal {
                    Ok(Signal::Event(event)) => {
                        for (id,filters) in &subscriptions {
                            if readable(&event,authenticated) && filters.iter().any(|filter| matches(filter,&event))
                                && ws.send(Message::Text(json!(["EVENT",id,event]).to_string().into())).await.is_err() {
                                return;
                            }
                        }
                    }
                    Ok(Signal::Ack(id, accepted)) => {
                        if ws.send(Message::Text(json!(["OK",id.to_hex(),accepted,""]).to_string().into())).await.is_err() { break; }
                    }
                    Err(broadcast::error::RecvError::Lagged(_)) => {}
                    Err(_) => break,
                }
            }
        }
    }
}
