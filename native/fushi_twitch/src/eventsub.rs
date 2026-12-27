//! Twitch EventSub over WebSocket: frame parsing, subscription management, the session task
//! (welcome, subscribe, keepalive, reconnect handoff, backoff) and the chat controller.
//!
//! Protocol notes this module relies on:
//!
//! * After `session_welcome` the client has ~10 s to `POST /eventsub/subscriptions`; otherwise
//!   the server closes the socket with 4003. A `409` means "already subscribed" and is fine.
//! * `session_reconnect` hands the client a `reconnect_url`. The new socket gets its own
//!   welcome whose subscriptions are carried over by the server, so the handoff must NOT
//!   subscribe again. Both sockets are read until the new welcome so no notification is lost;
//!   notifications that arrive on both are removed by the envelope `message_id`.
//! * A silent socket is declared dead after `keepalive_timeout_seconds` plus 50 % grace.
//! * The host has several addresses, and one of them can be unreachable from the network the
//!   device is on. They are raced a short stagger apart (RFC 8305), so a dead one costs a
//!   moment and not the whole connect timeout.
//!
//! The pure parts (`parse_frame`, `subscription_body`, `ingest_notification`, delay and close
//! policies) are unit tested without sockets; the I/O loop is covered by the Dart integration
//! tests against a local mock server.

use crate::auth::AuthManager;
use crate::chat::{
    ChatItem, EventHub, PushOutcome, SyntheticGenerator, normalize_notification, session_id,
};
use crate::config::{Ctx, Shared};
use crate::error::{TwError, TwResult, code};
use crate::helix::Helix;
use crate::net::parse_url;
use crate::util::{
    backoff_ms, get_str, get_u64, jitter_unit, lock, mono_ms, now_ms, required_channel, valid_id,
};
use futures_util::StreamExt;
use futures_util::future::join_all;
use futures_util::stream::FuturesUnordered;
use serde_json::{Value, json};
use std::future::Future;
use std::net::SocketAddr;
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};
use tokio::net::TcpStream;
use tokio::sync::watch;
use tokio::task::JoinHandle;
use tokio_tungstenite::tungstenite::protocol::WebSocketConfig;
use tokio_tungstenite::tungstenite::{Error as WsError, Message};
use tokio_tungstenite::{MaybeTlsStream, WebSocketStream, client_async_tls_with_config};
use url::{Host, Url};

type Ws = WebSocketStream<MaybeTlsStream<TcpStream>>;

pub const MAX_FRAME_BYTES: usize = 1024 * 1024;
/// How long one address may stay unanswered before the next one is dialled next to it
/// (the "Connection Attempt Delay" of RFC 8305).
pub const DIAL_STAGGER: Duration = Duration::from_millis(250);
/// Time the server allows between welcome and the first subscription.
pub const SUBSCRIBE_TIMEOUT: Duration = Duration::from_secs(8);
pub const WELCOME_TIMEOUT: Duration = Duration::from_secs(10);
/// Twitch gives the client 30 s to connect to the `reconnect_url`.
pub const HANDOFF_TIMEOUT: Duration = Duration::from_secs(30);
pub const HEALTHY_AFTER: Duration = Duration::from_secs(30);
pub const MAX_CONSECUTIVE_FAILURES: u32 = 8;
/// Initial connection failures before giving up and surfacing the error to the UI,
/// so a broken handshake does not leave the user staring at a spinner for minutes.
pub const INITIAL_MAX_FAILURES: u32 = 3;
pub const RECONNECT_BASE_MS: u64 = 1_000;
pub const RECONNECT_CAP_MS: u64 = 30_000;
pub const MAX_SYNTHETIC_BURST: u64 = 20_000;

// ------------------------------------------------------------------------------ frames

#[derive(Debug, Clone, PartialEq)]
pub enum FrameKind {
    Welcome {
        session_id: String,
        keepalive_s: u64,
    },
    Keepalive,
    Notification {
        subscription_type: String,
        event: Value,
    },
    Reconnect {
        reconnect_url: String,
    },
    Revocation {
        subscription_type: String,
        status: String,
    },
    Other(String),
}

#[derive(Debug, Clone, PartialEq)]
pub struct Frame {
    /// Envelope id; unique per message and the key for duplicate suppression.
    pub message_id: String,
    pub kind: FrameKind,
}

fn text_at<'a>(value: &'a Value, path: &[&str]) -> Option<&'a str> {
    let mut current = value;
    for key in path {
        current = current.get(*key)?;
    }
    current.as_str()
}

/// Parses one text frame. `Err` carries a fixed reason; it never echoes frame content.
pub fn parse_frame(text: &str) -> Result<Frame, &'static str> {
    let root: Value = serde_json::from_str(text).map_err(|_| "not_json")?;
    let metadata = root.get("metadata").ok_or("no_metadata")?;
    let message_id = text_at(metadata, &["message_id"])
        .filter(|id| !id.is_empty() && id.len() <= 128)
        .ok_or("no_message_id")?
        .to_string();
    let kind = text_at(metadata, &["message_type"]).ok_or("no_message_type")?;
    let payload = root.get("payload").unwrap_or(&Value::Null);
    let kind = match kind {
        "session_welcome" => {
            let session = payload.get("session").ok_or("no_session")?;
            let id = text_at(session, &["id"])
                .filter(|id| !id.is_empty() && id.len() <= 128)
                .ok_or("no_session_id")?;
            FrameKind::Welcome {
                session_id: id.to_string(),
                keepalive_s: get_u64(session, "keepalive_timeout_seconds").unwrap_or(10),
            }
        }
        "session_keepalive" => FrameKind::Keepalive,
        "notification" => {
            let subscription_type = text_at(metadata, &["subscription_type"])
                .or_else(|| text_at(payload, &["subscription", "type"]))
                .ok_or("no_subscription_type")?
                .to_string();
            let event = payload
                .get("event")
                .filter(|event| event.is_object())
                .ok_or("no_event")?
                .clone();
            FrameKind::Notification {
                subscription_type,
                event,
            }
        }
        "session_reconnect" => FrameKind::Reconnect {
            reconnect_url: text_at(payload, &["session", "reconnect_url"])
                .filter(|url| !url.is_empty())
                .ok_or("no_reconnect_url")?
                .to_string(),
        },
        "revocation" => FrameKind::Revocation {
            subscription_type: text_at(payload, &["subscription", "type"])
                .unwrap_or("")
                .to_string(),
            status: text_at(payload, &["subscription", "status"])
                .unwrap_or("")
                .to_string(),
        },
        other => FrameKind::Other(other.chars().take(40).collect()),
    };
    Ok(Frame { message_id, kind })
}

// ------------------------------------------------------------------------ subscriptions

pub struct SubSpec {
    pub kind: &'static str,
    pub version: &'static str,
    /// A failed required subscription ends the session; optional ones are best effort.
    pub required: bool,
}

pub const SUBSCRIPTIONS: [SubSpec; 5] = [
    SubSpec {
        kind: "channel.chat.message",
        version: "1",
        required: true,
    },
    SubSpec {
        kind: "channel.chat.message_delete",
        version: "1",
        required: false,
    },
    SubSpec {
        kind: "channel.chat.clear",
        version: "1",
        required: false,
    },
    SubSpec {
        kind: "channel.chat.clear_user_messages",
        version: "1",
        required: false,
    },
    SubSpec {
        kind: "channel.chat.notification",
        version: "1",
        required: false,
    },
];

pub fn subscription_body(
    spec: &SubSpec,
    broadcaster_id: &str,
    user_id: &str,
    session_id: &str,
) -> Value {
    json!({
        "type": spec.kind,
        "version": spec.version,
        "condition": {"broadcaster_user_id": broadcaster_id, "user_id": user_id},
        "transport": {"method": "websocket", "session_id": session_id},
    })
}

fn is_chat_type(kind: &str) -> bool {
    SUBSCRIPTIONS.iter().any(|spec| spec.kind == kind)
}

/// Subscribes to every chat type for this socket. Returns the optional types that failed.
pub async fn subscribe_all(
    helix: &Helix,
    ctx: &Ctx,
    broadcaster_id: &str,
    user_id: &str,
    session: &str,
) -> TwResult<Vec<&'static str>> {
    let attempts = SUBSCRIPTIONS.iter().map(|spec| async move {
        let body = subscription_body(spec, broadcaster_id, user_id, session);
        (
            spec,
            helix.post_json(ctx, "/eventsub/subscriptions", &body).await,
        )
    });
    let mut missing = Vec::new();
    for (spec, result) in join_all(attempts).await {
        match result {
            Ok(_) => {}
            Err(error) if error.code == code::CONFLICT => {}
            Err(error) if spec.required => return Err(error),
            Err(_) => missing.push(spec.kind),
        }
    }
    Ok(missing)
}

pub fn revocation_is_fatal(subscription_type: &str) -> bool {
    SUBSCRIPTIONS
        .iter()
        .any(|spec| spec.required && spec.kind == subscription_type)
}

// ------------------------------------------------------------------------------ policies

/// `keepalive_timeout_seconds` plus 50 % grace, bounded so a hostile value cannot disable it.
pub fn keepalive_timeout(keepalive_s: u64) -> Duration {
    Duration::from_millis(keepalive_s.clamp(1, 600) * 1_500)
}

pub fn reconnect_delay_ms(consecutive_failures: u32, unit: f64) -> u64 {
    backoff_ms(
        consecutive_failures.saturating_sub(1),
        RECONNECT_BASE_MS,
        RECONNECT_CAP_MS,
        unit,
    )
}

/// Reason string for the documented EventSub close codes; every one leads to a reconnect.
pub fn close_reason(code: Option<u16>) -> &'static str {
    match code {
        Some(4000) => "server_error",
        Some(4001) => "client_sent_inbound_traffic",
        Some(4002) => "ping_pong_failed",
        Some(4003) => "connection_unused",
        Some(4004) => "reconnect_grace_expired",
        Some(4005) => "network_timeout",
        Some(4006) => "network_error",
        Some(4007) => "invalid_reconnect",
        Some(_) => "closed_by_server",
        None => "connection_lost",
    }
}

// ----------------------------------------------------------------------------- ingestion

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Ingest {
    Pushed(PushOutcome),
    Malformed,
    Ignored,
}

/// Normalizes one notification and queues it. `key` is the envelope message id.
pub fn ingest_notification(
    hub: &EventHub,
    generation: u64,
    key: &str,
    subscription_type: &str,
    event: &Value,
    wall_ms: u64,
    mono: u64,
) -> Ingest {
    if !is_chat_type(subscription_type) {
        return Ingest::Ignored;
    }
    match normalize_notification(subscription_type, event, wall_ms) {
        Some(item) => Ingest::Pushed(hub.push_chat_item(generation, key, item, mono)),
        None => {
            hub.note_malformed();
            Ingest::Malformed
        }
    }
}

// ---------------------------------------------------------------------------- the session

/// How one connection ended. The `code` of a `Fatal` and the `reason` of a `Reconnect` become the
/// `code` of the session events Dart reads, so they are words of one closed vocabulary
/// (`unauthorized`, `keepalive_timeout`, ...) and `&'static str`, never text built at run time.
#[derive(Debug)]
enum Outcome {
    Stopped,
    Fatal { code: &'static str },
    Reconnect { reason: &'static str, healthy: bool },
}

enum Next {
    Frame(Frame),
    Malformed,
    Idle,
    Closed(Option<u16>),
    Failed,
    Timeout,
    Stopped,
}

enum Handled {
    Continue,
    Fatal(&'static str),
    Handoff(String),
}

struct SessionEnv {
    ctx: Ctx,
    helix: Arc<Helix>,
    hub: Arc<EventHub>,
    generation: u64,
    broadcaster_id: String,
    user_id: String,
    stop: watch::Receiver<bool>,
}

impl SessionEnv {
    /// Publishes a session transition. `code` says why, from the closed vocabulary; being
    /// `&'static str`, it cannot be prose assembled from an error message.
    fn state(&self, state: &str, code: Option<&'static str>) {
        self.hub
            .push_session(self.generation, state, code, mono_ms());
    }

    fn handle(&self, frame: Frame) -> Handled {
        match frame.kind {
            FrameKind::Notification {
                subscription_type,
                event,
            } => {
                ingest_notification(
                    &self.hub,
                    self.generation,
                    &frame.message_id,
                    &subscription_type,
                    &event,
                    now_ms(),
                    mono_ms(),
                );
                Handled::Continue
            }
            FrameKind::Reconnect { reconnect_url } => Handled::Handoff(reconnect_url),
            FrameKind::Revocation {
                subscription_type, ..
            } if revocation_is_fatal(&subscription_type) => Handled::Fatal(code::UNAUTHORIZED),
            _ => Handled::Continue,
        }
    }
}

async fn wait_stop(stop: &mut watch::Receiver<bool>) {
    loop {
        if *stop.borrow_and_update() {
            return;
        }
        if stop.changed().await.is_err() {
            return;
        }
    }
}

async fn sleep_or_stop(ms: u64, stop: &mut watch::Receiver<bool>) -> bool {
    tokio::select! {
        _ = tokio::time::sleep(Duration::from_millis(ms)) => true,
        _ = wait_stop(stop) => false,
    }
}

fn classify(item: Option<Result<Message, WsError>>) -> Next {
    match item {
        None => Next::Closed(None),
        Some(Err(_)) => Next::Failed,
        Some(Ok(Message::Text(text))) => match parse_frame(text.as_str()) {
            Ok(frame) => Next::Frame(frame),
            Err(_) => Next::Malformed,
        },
        Some(Ok(Message::Ping(_) | Message::Pong(_) | Message::Frame(_))) => Next::Idle,
        Some(Ok(Message::Binary(_))) => Next::Malformed,
        Some(Ok(Message::Close(frame))) => Next::Closed(frame.map(|f| u16::from(f.code))),
    }
}

async fn read_raw(ws: &mut Ws) -> Next {
    classify(ws.next().await)
}

async fn next_event(ws: &mut Ws, wait: Duration, stop: &mut watch::Receiver<bool>) -> Next {
    tokio::select! {
        _ = wait_stop(stop) => Next::Stopped,
        read = tokio::time::timeout(wait, read_raw(ws)) => read.unwrap_or(Next::Timeout),
    }
}

async fn close_quietly(ws: &mut Ws) {
    let _ = tokio::time::timeout(Duration::from_secs(1), ws.close(None)).await;
}

/// The host and port to look up. An IPv6 literal comes without the brackets it has in a URL,
/// which the resolver would take for part of a name.
fn dial_target(url: &Url) -> Option<(String, u16)> {
    let host = match url.host()? {
        Host::Domain(name) => name.to_string(),
        Host::Ipv4(ip) => ip.to_string(),
        Host::Ipv6(ip) => ip.to_string(),
    };
    Some((host, url.port_or_known_default()?))
}

/// The order in which to dial what the resolver answered: the two address families in turns,
/// starting with the family it put first, so that one family without a route takes no more than
/// one stagger. Every failed `attempt` starts one address further on: an address that accepts
/// the connection and then never speaks would otherwise win each race again.
fn dial_order(resolved: Vec<SocketAddr>, attempt: u32) -> Vec<SocketAddr> {
    let Some(first) = resolved.first().copied() else {
        return resolved;
    };
    let (lead, other): (Vec<SocketAddr>, Vec<SocketAddr>) = resolved
        .into_iter()
        .partition(|addr| addr.is_ipv6() == first.is_ipv6());
    let mut order = Vec::with_capacity(lead.len() + other.len());
    let mut other = other.into_iter();
    for addr in lead {
        order.push(addr);
        order.extend(other.next());
    }
    order.extend(other);
    let start = attempt as usize % order.len();
    order.rotate_left(start);
    order
}

/// Dials `addrs` one after the other, `stagger` apart or as soon as one of them fails, and
/// returns the first connection. The attempts live in this future, so the ones that lost, and
/// all of them when the caller gives up, are dropped with it.
async fn dial_first<T, D, F>(
    addrs: Vec<SocketAddr>,
    stagger: Duration,
    dial: D,
) -> std::io::Result<T>
where
    D: Fn(SocketAddr) -> F,
    F: Future<Output = std::io::Result<T>>,
{
    let mut waiting = addrs.into_iter();
    let mut dialing = FuturesUnordered::new();
    let mut last_error = None;
    loop {
        if let Some(addr) = waiting.next() {
            dialing.push(dial(addr));
        } else if dialing.is_empty() {
            return Err(last_error.unwrap_or_else(|| {
                std::io::Error::new(std::io::ErrorKind::NotFound, "no address to dial")
            }));
        }
        let more = waiting.len() > 0;
        tokio::select! {
            Some(dialled) = dialing.next() => match dialled {
                Ok(connection) => return Ok(connection),
                Err(error) => last_error = Some(error),
            },
            _ = tokio::time::sleep(stagger), if more => {}
        }
    }
}

/// Opens the socket to `url`. `attempt` counts the failures in a row before this one, see
/// [`dial_order`]. One `connect_timeout_ms` covers all of it: lookup, dialling, TLS and the
/// WebSocket handshake. Leaving the channel ends it at once, and what it had opened is dropped.
async fn connect(env: &mut SessionEnv, url: &str, attempt: u32) -> Result<Ws, Outcome> {
    let parsed = parse_url(url, env.ctx.allow_local(), true)
        .map_err(|error| Outcome::Fatal { code: error.code })?;
    let Some((host, port)) = dial_target(&parsed) else {
        return Err(Outcome::Fatal {
            code: code::INVALID_REQUEST,
        });
    };
    let config = WebSocketConfig::default()
        .max_message_size(Some(MAX_FRAME_BYTES))
        .max_frame_size(Some(MAX_FRAME_BYTES));
    let opening = async {
        let resolved: Vec<SocketAddr> = tokio::net::lookup_host((host.as_str(), port))
            .await
            .map_err(WsError::Io)?
            .collect();
        let order = dial_order(resolved, attempt);
        let stream = dial_first(order, DIAL_STAGGER, TcpStream::connect)
            .await
            .map_err(WsError::Io)?;
        // Small frames in both directions; a socket that cannot say so still works.
        let _ = stream.set_nodelay(true);
        client_async_tls_with_config(parsed.as_str(), stream, Some(config), None).await
    };
    let limit = Duration::from_millis(env.ctx.cfg.connect_timeout_ms);
    let opened = tokio::select! {
        _ = wait_stop(&mut env.stop) => return Err(Outcome::Stopped),
        opened = tokio::time::timeout(limit, opening) => opened,
    };
    match opened {
        Ok(Ok((ws, _))) => Ok(ws),
        Err(_) => Err(Outcome::Reconnect {
            reason: "connect_timeout",
            healthy: false,
        }),
        Ok(Err(WsError::Http(_))) => Err(Outcome::Reconnect {
            reason: "connect_http_error",
            healthy: false,
        }),
        Ok(Err(_)) => Err(Outcome::Reconnect {
            reason: "connect_failed",
            healthy: false,
        }),
    }
}

/// Waits for `session_welcome` on a fresh socket. WebSocket control frames
/// (`Ping`/`Pong`, classified as `Next::Idle`) are skipped until the welcome
/// deadline because Twitch's live EventSub server sends a leading `Ping`
/// frame before `session_welcome`; any unexpected data frame is a protocol
/// error.
async fn read_welcome(env: &mut SessionEnv, ws: &mut Ws) -> Result<(String, u64), Outcome> {
    let deadline = tokio::time::Instant::now() + WELCOME_TIMEOUT;
    loop {
        let remaining = deadline.saturating_duration_since(tokio::time::Instant::now());
        if remaining.is_zero() {
            return Err(Outcome::Reconnect {
                reason: "welcome_timeout",
                healthy: false,
            });
        }
        match next_event(ws, remaining, &mut env.stop).await {
            Next::Idle => continue,
            Next::Frame(Frame {
                kind:
                    FrameKind::Welcome {
                        session_id,
                        keepalive_s,
                    },
                ..
            }) => return Ok((session_id, keepalive_s)),
            Next::Stopped => return Err(Outcome::Stopped),
            Next::Timeout => {
                return Err(Outcome::Reconnect {
                    reason: "welcome_timeout",
                    healthy: false,
                });
            }
            Next::Closed(close) => {
                return Err(Outcome::Reconnect {
                    reason: close_reason(close),
                    healthy: false,
                });
            }
            _ => {
                return Err(Outcome::Reconnect {
                    reason: "no_welcome",
                    healthy: false,
                });
            }
        }
    }
}

/// Moves to the server-provided `reconnect_url` without losing notifications and without
/// subscribing again. Returns the new socket and its keepalive.
async fn handoff(env: &mut SessionEnv, old: &mut Ws, url: &str) -> Result<(Ws, u64), Outcome> {
    if parse_url(url, env.ctx.allow_local(), true).is_err() {
        return Err(Outcome::Reconnect {
            reason: "bad_reconnect_url",
            healthy: true,
        });
    }
    let mut fresh = connect(env, url, 0)
        .await
        .map_err(|outcome| match outcome {
            Outcome::Fatal { .. } => Outcome::Reconnect {
                reason: "bad_reconnect_url",
                healthy: true,
            },
            other => other,
        })?;
    let deadline = tokio::time::Instant::now() + HANDOFF_TIMEOUT;
    let mut old_alive = true;
    loop {
        tokio::select! {
            _ = wait_stop(&mut env.stop) => {
                close_quietly(&mut fresh).await;
                return Err(Outcome::Stopped);
            }
            _ = tokio::time::sleep_until(deadline) => {
                return Err(Outcome::Reconnect { reason: "handoff_timeout", healthy: true });
            }
            event = read_raw(old), if old_alive => match event {
                Next::Frame(frame) => {
                    // Notifications that were already in flight on the old socket still count.
                    let _ = env.handle(frame);
                }
                Next::Closed(_) | Next::Failed => old_alive = false,
                _ => {}
            },
            event = read_raw(&mut fresh) => match event {
                Next::Frame(Frame { kind: FrameKind::Welcome { keepalive_s, .. }, .. }) => {
                    close_quietly(old).await;
                    return Ok((fresh, keepalive_s));
                }
                Next::Frame(frame) => {
                    let _ = env.handle(frame);
                }
                Next::Closed(close) => {
                    return Err(Outcome::Reconnect { reason: close_reason(close), healthy: true });
                }
                Next::Failed => {
                    return Err(Outcome::Reconnect { reason: "socket_error", healthy: true });
                }
                _ => {}
            },
        }
    }
}

/// One connection lifetime: connect, welcome, subscribe, then read until something ends it.
/// `attempt` is the number of failures in a row before this one.
async fn serve(env: &mut SessionEnv, url: &str, attempt: u32) -> Outcome {
    let mut ws = match connect(env, url, attempt).await {
        Ok(ws) => ws,
        Err(outcome) => return outcome,
    };
    let (session, keepalive_s) = match read_welcome(env, &mut ws).await {
        Ok(welcome) => welcome,
        Err(outcome) => {
            close_quietly(&mut ws).await;
            return outcome;
        }
    };
    let subscribed = tokio::select! {
        _ = wait_stop(&mut env.stop) => {
            close_quietly(&mut ws).await;
            return Outcome::Stopped;
        }
        result = tokio::time::timeout(
            SUBSCRIBE_TIMEOUT,
            subscribe_all(&env.helix, &env.ctx, &env.broadcaster_id, &env.user_id, &session),
        ) => result,
    };
    match subscribed {
        Ok(Ok(missing)) if missing.is_empty() => env.state("connected", None),
        Ok(Ok(_)) => env.state("connected", Some("optional_subscriptions_missing")),
        Ok(Err(error)) => {
            close_quietly(&mut ws).await;
            return match error.code {
                code::UNAUTHORIZED
                | code::FORBIDDEN
                | code::NOT_CONFIGURED
                | code::INVALID_REQUEST => Outcome::Fatal { code: error.code },
                _ => Outcome::Reconnect {
                    reason: "subscribe_failed",
                    healthy: false,
                },
            };
        }
        Err(_) => {
            close_quietly(&mut ws).await;
            return Outcome::Reconnect {
                reason: "subscribe_timeout",
                healthy: false,
            };
        }
    }
    let started = Instant::now();
    let healthy = |started: Instant| started.elapsed() >= HEALTHY_AFTER;
    let mut keepalive = keepalive_timeout(keepalive_s);
    loop {
        match next_event(&mut ws, keepalive, &mut env.stop).await {
            Next::Stopped => {
                close_quietly(&mut ws).await;
                return Outcome::Stopped;
            }
            Next::Timeout => {
                env.hub.note_keepalive_timeout();
                close_quietly(&mut ws).await;
                return Outcome::Reconnect {
                    reason: "keepalive_timeout",
                    healthy: healthy(started),
                };
            }
            Next::Closed(close) => {
                return Outcome::Reconnect {
                    reason: close_reason(close),
                    healthy: healthy(started),
                };
            }
            Next::Failed => {
                return Outcome::Reconnect {
                    reason: "socket_error",
                    healthy: healthy(started),
                };
            }
            Next::Malformed => env.hub.note_malformed(),
            Next::Idle => {}
            Next::Frame(frame) => match env.handle(frame) {
                Handled::Continue => {}
                Handled::Fatal(code) => {
                    close_quietly(&mut ws).await;
                    return Outcome::Fatal { code };
                }
                Handled::Handoff(next_url) => match handoff(env, &mut ws, &next_url).await {
                    Ok((fresh, next_keepalive)) => {
                        ws = fresh;
                        keepalive = keepalive_timeout(next_keepalive);
                        env.state("connected", Some("reconnect_handoff"));
                    }
                    Err(Outcome::Stopped) => {
                        close_quietly(&mut ws).await;
                        return Outcome::Stopped;
                    }
                    Err(outcome) => {
                        close_quietly(&mut ws).await;
                        return outcome;
                    }
                },
            },
        }
    }
}

async fn run_session(mut env: SessionEnv, base_url: String) {
    let generation = env.generation;
    let mut failures: u32 = 0;
    let mut ever_connected = false;
    loop {
        env.state("connecting", None);
        match serve(&mut env, &base_url, failures).await {
            Outcome::Stopped => {
                env.hub.end_session(generation, Some("left"), mono_ms());
                return;
            }
            Outcome::Fatal { code } => {
                env.state("error", Some(code));
                env.hub.end_session(generation, Some(code), mono_ms());
                return;
            }
            Outcome::Reconnect { reason, healthy } => {
                if healthy {
                    ever_connected = true;
                }
                env.hub.note_reconnect();
                failures = if healthy { 0 } else { failures + 1 };
                let max_failures = if ever_connected {
                    MAX_CONSECUTIVE_FAILURES
                } else {
                    INITIAL_MAX_FAILURES
                };
                if failures > max_failures {
                    env.state("error", Some(reason));
                    env.hub.end_session(generation, Some(reason), mono_ms());
                    return;
                }
                env.state("reconnecting", Some(reason));
                let delay = reconnect_delay_ms(failures, jitter_unit());
                if !sleep_or_stop(delay, &mut env.stop).await {
                    env.hub.end_session(generation, Some("left"), mono_ms());
                    return;
                }
            }
        }
    }
}

// ------------------------------------------------------------------------- controller

struct ActiveChat {
    generation: u64,
    stop: watch::Sender<bool>,
    handle: JoinHandle<()>,
}

pub struct ChatController {
    shared: Arc<Shared>,
    helix: Arc<Helix>,
    hub: Arc<EventHub>,
    current: Mutex<Option<ActiveChat>>,
    synthetic: Mutex<SyntheticGenerator>,
}

impl ChatController {
    pub fn new(shared: Arc<Shared>, helix: Arc<Helix>, hub: Arc<EventHub>) -> Self {
        Self {
            shared,
            helix,
            hub,
            current: Mutex::new(None),
            synthetic: Mutex::new(SyntheticGenerator::new(0xF05)),
        }
    }

    pub fn hub(&self) -> &Arc<EventHub> {
        &self.hub
    }

    async fn stop_current(&self) -> bool {
        let active = lock(&self.current).take();
        let Some(mut active) = active else {
            return false;
        };
        let _ = active.stop.send(true);
        let finished = tokio::time::timeout(Duration::from_secs(3), &mut active.handle).await;
        if finished.is_err() {
            active.handle.abort();
        }
        // Idempotent: the task normally did this already.
        self.hub
            .end_session(active.generation, Some("left"), mono_ms());
        true
    }

    /// Leaves the current channel (if any) and starts a session for `channel`. The old socket
    /// is closed before the new one opens.
    pub async fn join(&self, req: &Value) -> TwResult<Value> {
        let channel = required_channel(req, "channel")?;
        let login = channel.to_ascii_lowercase();
        let auth: &Arc<AuthManager> = self.helix.auth();
        let user_id = match (auth.is_authenticated(), auth.user_id()) {
            (true, Some(id)) => id,
            _ => {
                return Err(TwError::with_message(
                    code::UNAUTHORIZED,
                    "sign in to join chat",
                ));
            }
        };
        let ctx = self.shared.ctx();
        ctx.client_id()?;
        let users = self
            .helix
            .get(&ctx, "/users", &[("login".to_string(), login.clone())])
            .await?;
        let entry = users
            .get("data")
            .and_then(Value::as_array)
            .and_then(|list| list.first())
            .ok_or_else(|| TwError::with_message(code::NOT_FOUND, "channel not found"))?;
        let broadcaster_id = get_str(entry, "id")
            .filter(|id| valid_id(id))
            .ok_or_else(crate::error::malformed)?;
        let display_name = get_str(entry, "display_name").unwrap_or_else(|| login.clone());
        // Everything that can fail has happened: only now is the previous session closed, and
        // its socket is gone before the new one opens. A failed join leaves it running.
        self.stop_current().await;
        let generation = self.hub.begin_session(&login);
        let (stop_tx, stop_rx) = watch::channel(false);
        let env = SessionEnv {
            ctx: ctx.clone(),
            helix: self.helix.clone(),
            hub: self.hub.clone(),
            generation,
            broadcaster_id: broadcaster_id.clone(),
            user_id,
            stop: stop_rx,
        };
        let handle = tokio::spawn(run_session(env, ctx.cfg.eventsub_ws_url.clone()));
        *lock(&self.current) = Some(ActiveChat {
            generation,
            stop: stop_tx,
            handle,
        });
        Ok(json!({
            "sessionId": session_id(generation),
            "generation": generation,
            "channel": login,
            "displayName": display_name,
            "broadcasterId": broadcaster_id,
        }))
    }

    pub async fn leave(&self) -> Value {
        json!({"left": self.stop_current().await})
    }

    pub fn metrics(&self) -> Value {
        self.hub.metrics_json()
    }

    /// Injects deterministic synthetic messages into the active session.
    pub fn inject_synthetic(&self, req: &Value) -> TwResult<Value> {
        let generation = self.hub.active_generation();
        if generation == 0 {
            return Err(TwError::new(code::NOT_JOINED));
        }
        let count = get_u64(req, "count")
            .filter(|n| (1..=MAX_SYNTHETIC_BURST).contains(n))
            .ok_or_else(|| {
                TwError::with_message(code::INVALID_REQUEST, "count must be between 1 and 20000")
            })?;
        let mut generator = lock(&self.synthetic);
        let (mut accepted, mut rejected) = (0u64, 0u64);
        for _ in 0..count {
            let message = generator.next_message(now_ms());
            let key = message.id.clone();
            match self.hub.push_chat_item(
                generation,
                &key,
                ChatItem::Message(Box::new(message)),
                mono_ms(),
            ) {
                PushOutcome::Accepted => accepted += 1,
                _ => rejected += 1,
            }
        }
        Ok(json!({"injected": accepted, "rejected": rejected, "sessionId": session_id(generation)}))
    }

    /// Synchronous teardown for worker close; the runtime is shut down right after.
    pub fn shutdown(&self) {
        if let Some(active) = lock(&self.current).take() {
            let _ = active.stop.send(true);
            active.handle.abort();
            self.hub
                .end_session(active.generation, Some("shutdown"), mono_ms());
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn welcome(keepalive: Value) -> String {
        json!({
            "metadata": {"message_id": "w-1", "message_type": "session_welcome", "message_timestamp": "2024-01-01T00:00:00Z"},
            "payload": {"session": {"id": "AQo", "status": "connected", "keepalive_timeout_seconds": keepalive, "reconnect_url": null}}
        })
        .to_string()
    }

    fn notification(message_id: &str, kind: &str, event: Value) -> String {
        json!({
            "metadata": {"message_id": message_id, "message_type": "notification", "subscription_type": kind},
            "payload": {"subscription": {"id": "s", "type": kind, "status": "enabled"}, "event": event}
        })
        .to_string()
    }

    fn chat_event(id: &str) -> Value {
        json!({
            "broadcaster_user_id": "1", "chatter_user_id": "2", "chatter_user_login": "viewer",
            "message_id": id, "message": {"text": "hello", "fragments": [{"type": "text", "text": "hello"}]}
        })
    }

    // ---------------------------------------------------------------------- frames

    #[test]
    fn welcome_keepalive_reconnect_and_revocation_frames_parse() {
        assert_eq!(
            parse_frame(&welcome(json!(10))).unwrap(),
            Frame {
                message_id: "w-1".into(),
                kind: FrameKind::Welcome {
                    session_id: "AQo".into(),
                    keepalive_s: 10
                }
            }
        );
        assert!(
            matches!(
                parse_frame(&welcome(Value::Null)).unwrap().kind,
                FrameKind::Welcome {
                    keepalive_s: 10,
                    ..
                }
            ),
            "a missing keepalive falls back to the protocol default"
        );
        let keepalive = json!({"metadata": {"message_id": "k", "message_type": "session_keepalive"}, "payload": {}}).to_string();
        assert_eq!(parse_frame(&keepalive).unwrap().kind, FrameKind::Keepalive);
        let reconnect = json!({
            "metadata": {"message_id": "r", "message_type": "session_reconnect"},
            "payload": {"session": {"id": "AQo", "status": "reconnecting", "keepalive_timeout_seconds": null, "reconnect_url": "wss://eventsub.example/ws?token=x"}}
        })
        .to_string();
        assert_eq!(
            parse_frame(&reconnect).unwrap().kind,
            FrameKind::Reconnect {
                reconnect_url: "wss://eventsub.example/ws?token=x".into()
            }
        );
        let revocation = json!({
            "metadata": {"message_id": "v", "message_type": "revocation"},
            "payload": {"subscription": {"type": "channel.chat.message", "status": "authorization_revoked"}}
        })
        .to_string();
        assert_eq!(
            parse_frame(&revocation).unwrap().kind,
            FrameKind::Revocation {
                subscription_type: "channel.chat.message".into(),
                status: "authorization_revoked".into()
            }
        );
        let other =
            json!({"metadata": {"message_id": "o", "message_type": "mystery"}, "payload": {}})
                .to_string();
        assert_eq!(
            parse_frame(&other).unwrap().kind,
            FrameKind::Other("mystery".into())
        );
    }

    #[test]
    fn notifications_carry_type_event_and_the_envelope_id() {
        let frame = parse_frame(&notification(
            "n-1",
            "channel.chat.message",
            chat_event("m1"),
        ))
        .unwrap();
        assert_eq!(frame.message_id, "n-1");
        match frame.kind {
            FrameKind::Notification {
                subscription_type,
                event,
            } => {
                assert_eq!(subscription_type, "channel.chat.message");
                assert_eq!(event["message_id"], "m1");
            }
            other => panic!("{other:?}"),
        }
        let payload_only = json!({
            "metadata": {"message_id": "n-2", "message_type": "notification"},
            "payload": {"subscription": {"type": "channel.chat.clear"}, "event": {}}
        })
        .to_string();
        assert!(
            matches!(parse_frame(&payload_only).unwrap().kind, FrameKind::Notification { ref subscription_type, .. } if subscription_type == "channel.chat.clear")
        );
    }

    #[test]
    fn malformed_frames_fail_with_fixed_reasons_that_never_echo_content() {
        for (text, reason) in [
            ("not json at all secret-token-1234567890abcdef", "not_json"),
            ("{}", "no_metadata"),
            (r#"{"metadata":{}}"#, "no_message_id"),
            (r#"{"metadata":{"message_id":"a"}}"#, "no_message_type"),
            (
                r#"{"metadata":{"message_id":"a","message_type":"session_welcome"},"payload":{}}"#,
                "no_session",
            ),
            (
                r#"{"metadata":{"message_id":"a","message_type":"session_welcome"},"payload":{"session":{}}}"#,
                "no_session_id",
            ),
            (
                r#"{"metadata":{"message_id":"a","message_type":"notification"},"payload":{"event":{}}}"#,
                "no_subscription_type",
            ),
            (
                r#"{"metadata":{"message_id":"a","message_type":"notification","subscription_type":"x"},"payload":{}}"#,
                "no_event",
            ),
            (
                r#"{"metadata":{"message_id":"a","message_type":"session_reconnect"},"payload":{"session":{}}}"#,
                "no_reconnect_url",
            ),
        ] {
            assert_eq!(parse_frame(text).unwrap_err(), reason, "{text}");
        }
        let long_id = format!(
            r#"{{"metadata":{{"message_id":"{}","message_type":"session_keepalive"}}}}"#,
            "x".repeat(200)
        );
        assert_eq!(parse_frame(&long_id).unwrap_err(), "no_message_id");
    }

    #[test]
    fn websocket_messages_are_classified() {
        assert!(matches!(classify(None), Next::Closed(None)));
        assert!(matches!(
            classify(Some(Err(WsError::ConnectionClosed))),
            Next::Failed
        ));
        assert!(matches!(
            classify(Some(Ok(Message::Text(welcome(json!(10)).into())))),
            Next::Frame(_)
        ));
        assert!(matches!(
            classify(Some(Ok(Message::Text("garbage".into())))),
            Next::Malformed
        ));
        assert!(matches!(
            classify(Some(Ok(Message::Binary(vec![1u8].into())))),
            Next::Malformed
        ));
        assert!(matches!(
            classify(Some(Ok(Message::Ping(Vec::<u8>::new().into())))),
            Next::Idle
        ));
        assert!(matches!(
            classify(Some(Ok(Message::Pong(Vec::<u8>::new().into())))),
            Next::Idle
        ));
        assert!(matches!(
            classify(Some(Ok(Message::Close(None)))),
            Next::Closed(None)
        ));
        let frame = tokio_tungstenite::tungstenite::protocol::CloseFrame {
            code: 4003u16.into(),
            reason: "unused".into(),
        };
        assert!(matches!(
            classify(Some(Ok(Message::Close(Some(frame))))),
            Next::Closed(Some(4003))
        ));
    }

    // ------------------------------------------------------------- subscriptions

    #[test]
    fn subscription_bodies_use_the_websocket_transport_and_both_ids() {
        let body = subscription_body(&SUBSCRIPTIONS[0], "100", "200", "sess-1");
        assert_eq!(
            body,
            json!({
                "type": "channel.chat.message", "version": "1",
                "condition": {"broadcaster_user_id": "100", "user_id": "200"},
                "transport": {"method": "websocket", "session_id": "sess-1"}
            })
        );
        let kinds: Vec<&str> = SUBSCRIPTIONS.iter().map(|s| s.kind).collect();
        assert_eq!(
            kinds,
            [
                "channel.chat.message",
                "channel.chat.message_delete",
                "channel.chat.clear",
                "channel.chat.clear_user_messages",
                "channel.chat.notification"
            ]
        );
        assert_eq!(SUBSCRIPTIONS.iter().filter(|s| s.required).count(), 1);
        assert!(
            SUBSCRIPTIONS[0].required,
            "only the message subscription is mandatory"
        );
        assert!(revocation_is_fatal("channel.chat.message"));
        assert!(!revocation_is_fatal("channel.chat.clear"));
        assert!(!revocation_is_fatal("something.else"));
    }

    // ---------------------------------------------------------------- policies

    #[test]
    fn keepalive_gets_fifty_percent_grace_and_is_bounded() {
        assert_eq!(keepalive_timeout(10), Duration::from_millis(15_000));
        assert_eq!(keepalive_timeout(1), Duration::from_millis(1_500));
        assert_eq!(
            keepalive_timeout(0),
            Duration::from_millis(1_500),
            "never disabled"
        );
        assert_eq!(keepalive_timeout(100_000), Duration::from_millis(900_000));
    }

    #[test]
    fn reconnect_delay_grows_exponentially_with_jitter_and_is_capped() {
        for failures in 1..=12u32 {
            let low = reconnect_delay_ms(failures, 0.0);
            let high = reconnect_delay_ms(failures, 0.999_999);
            let exp = (RECONNECT_BASE_MS << (failures - 1).min(20)).min(RECONNECT_CAP_MS);
            assert!(low >= exp / 2 - 1 && low <= exp, "{failures}: {low}");
            assert!(high <= RECONNECT_CAP_MS, "{failures}: {high}");
            assert!(high >= low);
        }
        assert!(reconnect_delay_ms(1, 0.5) <= 1_000);
        assert!(reconnect_delay_ms(8, 0.5) > 8_000);
        assert!(
            reconnect_delay_ms(0, 0.5) <= 1_000,
            "a healthy reconnect retries almost at once"
        );
    }

    #[test]
    fn documented_close_codes_have_reasons() {
        for (value, reason) in [
            (4000u16, "server_error"),
            (4001, "client_sent_inbound_traffic"),
            (4002, "ping_pong_failed"),
            (4003, "connection_unused"),
            (4004, "reconnect_grace_expired"),
            (4005, "network_timeout"),
            (4006, "network_error"),
            (4007, "invalid_reconnect"),
            (1006, "closed_by_server"),
        ] {
            assert_eq!(close_reason(Some(value)), reason);
        }
        assert_eq!(close_reason(None), "connection_lost");
    }

    /// Dart switches on the `code` of a session event, so every code the session loop can send is
    /// a word of the closed vocabulary, and the hub must hand it on unchanged: its text scrubber
    /// reads any 24-character run of letters as a token, which once turned
    /// `client_sent_inbound_traffic` into `[redacted]`.
    #[test]
    fn every_code_a_session_reports_is_a_word_the_hub_hands_on_untouched() {
        // The `reason: "..."` literals of the production code, read from its own source so that a
        // reason added later is covered without anyone remembering to list it here.
        let source = include_str!("eventsub.rs");
        let production = source.split("#[cfg(test)]").next().unwrap_or(source);
        let mut codes: Vec<String> = production
            .split("reason: \"")
            .skip(1)
            .filter_map(|rest| rest.split('"').next())
            .map(str::to_string)
            .collect();
        assert!(codes.len() >= 10, "the scan found the reasons: {codes:?}");
        for value in [
            1000u16, 1006, 4000, 4001, 4002, 4003, 4004, 4005, 4006, 4007,
        ] {
            codes.push(close_reason(Some(value)).to_string());
        }
        codes.push(close_reason(None).to_string());
        // The rest of what the loop sends: how a session ended, what is fatal, and the note of a
        // `connected` that is not the plain case.
        for fixed in [
            "left",
            "shutdown",
            "optional_subscriptions_missing",
            "reconnect_handoff",
            code::UNAUTHORIZED,
            code::FORBIDDEN,
            code::NOT_CONFIGURED,
            code::INVALID_REQUEST,
            code::INSECURE_URL,
        ] {
            codes.push(fixed.to_string());
        }

        let hub = EventHub::new(32, 64, 33);
        let generation = hub.begin_session("channel");
        for sent in &codes {
            assert!(crate::error::is_code(sent), "{sent:?} is not a code word");
            hub.push_session(generation, "reconnecting", Some(sent), 0);
            let received =
                hub.poll_typed(1_000, 64)
                    .events
                    .into_iter()
                    .find_map(|event| match event {
                        crate::chat::HubEvent::Session { code: received, .. } => received,
                        _ => None,
                    });
            assert_eq!(
                received.as_deref(),
                Some(sent.as_str()),
                "the hub changed {sent}"
            );
        }
    }

    // --------------------------------------------------------------- ingestion

    #[test]
    fn notifications_are_normalized_queued_and_deduplicated_by_envelope_id() {
        let hub = EventHub::new(64, 64, 33);
        let g = hub.begin_session("abc");
        let event = chat_event("m1");
        assert_eq!(
            ingest_notification(&hub, g, "env-1", "channel.chat.message", &event, 5, 10),
            Ingest::Pushed(PushOutcome::Accepted)
        );
        assert_eq!(
            ingest_notification(&hub, g, "env-1", "channel.chat.message", &event, 5, 11),
            Ingest::Pushed(PushOutcome::Duplicate),
            "the same envelope arriving on both sockets of a handoff"
        );
        assert_eq!(
            ingest_notification(
                &hub,
                g,
                "env-2",
                "channel.chat.message_delete",
                &json!({"message_id": "m1", "target_user_login": "viewer"}),
                5,
                12
            ),
            Ingest::Pushed(PushOutcome::Accepted)
        );
        assert_eq!(
            ingest_notification(&hub, g, "env-3", "channel.follow", &json!({}), 5, 13),
            Ingest::Ignored
        );
        assert_eq!(
            ingest_notification(
                &hub,
                g,
                "env-4",
                "channel.chat.message",
                &json!({"message_id": "x"}),
                5,
                14
            ),
            Ingest::Malformed
        );
        assert_eq!(
            ingest_notification(
                &hub,
                g + 1,
                "env-5",
                "channel.chat.message",
                &chat_event("m2"),
                5,
                15
            ),
            Ingest::Pushed(PushOutcome::Stale)
        );
        let out = hub.poll(100, 8);
        assert_eq!(out.metrics.duplicates, 1);
        assert_eq!(out.metrics.malformed, 1);
        assert_eq!(out.metrics.stale_rejected, 1);
        let items = out.events[0]["items"].as_array().unwrap();
        assert_eq!(items.len(), 2);
        assert_eq!(items[0]["kind"], "message");
        assert_eq!(items[0]["receivedAtMs"], 5);
        assert_eq!(items[1]["kind"], "deletion");
    }

    // -------------------------------------------------------------- controller

    fn controller() -> ChatController {
        let shared = Shared::new().unwrap();
        let helix = Helix::new(AuthManager::new());
        ChatController::new(shared, helix, Arc::new(EventHub::new(256, 64, 33)))
    }

    #[tokio::test]
    async fn join_validates_the_channel_and_requires_a_signed_in_user_before_any_network() {
        let chat = controller();
        let long = "a".repeat(65);
        for bad in ["", "a/b", "a b", "../x", "x?y=1", long.as_str()] {
            let error = chat.join(&json!({"channel": bad})).await.unwrap_err();
            assert_eq!(error.code, code::INVALID_CHANNEL, "{bad:?}");
        }
        assert_eq!(
            chat.join(&json!({})).await.unwrap_err().code,
            code::INVALID_REQUEST
        );
        let error = chat
            .join(&json!({"channel": "valid_name"}))
            .await
            .unwrap_err();
        assert_eq!(error.code, code::UNAUTHORIZED);
        assert_eq!(chat.hub().active_generation(), 0, "no session was started");
    }

    #[tokio::test]
    async fn leave_without_a_session_is_a_no_op() {
        let chat = controller();
        assert_eq!(chat.leave().await, json!({"left": false}));
        chat.shutdown();
    }

    #[tokio::test]
    async fn synthetic_bursts_need_a_session_and_keep_ids_unique_across_bursts() {
        let chat = controller();
        assert_eq!(
            chat.inject_synthetic(&json!({"count": 5}))
                .unwrap_err()
                .code,
            code::NOT_JOINED
        );
        let generation = chat.hub().begin_session("synthetic");
        for bad in [
            json!({}),
            json!({"count": 0}),
            json!({"count": MAX_SYNTHETIC_BURST + 1}),
        ] {
            assert_eq!(
                chat.inject_synthetic(&bad).unwrap_err().code,
                code::INVALID_REQUEST
            );
        }
        let first = chat.inject_synthetic(&json!({"count": 50})).unwrap();
        let second = chat.inject_synthetic(&json!({"count": 50})).unwrap();
        assert_eq!(first["injected"], 50);
        assert_eq!(second["injected"], 50, "ids continue instead of repeating");
        assert_eq!(second["rejected"], 0);
        assert_eq!(first["sessionId"], session_id(generation));
        let out = chat.hub().poll(1_000_000, 64);
        assert_eq!(out.metrics.delivered, 100);
        assert_eq!(chat.metrics()["queueDepth"], 0);
    }

    #[tokio::test]
    async fn read_welcome_skips_leading_websocket_ping_frames() {
        use futures_util::SinkExt;

        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let addr = listener.local_addr().unwrap();
        let server = tokio::spawn(async move {
            let (stream, _) = listener.accept().await.unwrap();
            let mut ws = tokio_tungstenite::accept_async(stream).await.unwrap();
            // Reproduce live Twitch EventSub behavior: a Ping control frame
            // arrives immediately before session_welcome.
            ws.send(Message::Ping(Default::default())).await.unwrap();
            ws.send(Message::Text(welcome(json!(15)).into()))
                .await
                .unwrap();
            let _ = ws.next().await;
        });

        let (mut env, _stop) = local_env(json!({}));
        let url = format!("ws://{addr}/ws");
        let mut ws = connect(&mut env, &url, 0).await.unwrap();
        let (session_id, keepalive_s) = read_welcome(&mut env, &mut ws).await.unwrap();
        assert_eq!(session_id, "AQo");
        assert_eq!(keepalive_s, 15);
        close_quietly(&mut ws).await;
        let _ = server.await;
    }

    /// A session that may talk to loopback servers, with `patch` on top of the defaults.
    fn local_env(mut patch: Value) -> (SessionEnv, watch::Sender<bool>) {
        patch["allowLocalOverrides"] = json!(true);
        let shared = Shared::new().unwrap();
        shared.configure(&patch).unwrap();
        let hub = Arc::new(EventHub::new(64, 32, 33));
        let generation = hub.begin_session("demo");
        let (stop_tx, stop_rx) = watch::channel(false);
        let env = SessionEnv {
            ctx: shared.ctx(),
            helix: Helix::new(AuthManager::new()),
            hub,
            generation,
            broadcaster_id: "100".to_string(),
            user_id: "42".to_string(),
            stop: stop_rx,
        };
        (env, stop_tx)
    }

    fn addresses(list: &[&str]) -> Vec<SocketAddr> {
        list.iter().map(|addr| addr.parse().unwrap()).collect()
    }

    #[test]
    fn the_address_families_take_turns_and_every_failure_starts_one_further() {
        let resolved = addresses(&[
            "[2001:db8::1]:443",
            "[2001:db8::2]:443",
            "[2001:db8::3]:443",
            "192.0.2.1:443",
            "192.0.2.2:443",
        ]);
        let first = addresses(&[
            "[2001:db8::1]:443",
            "192.0.2.1:443",
            "[2001:db8::2]:443",
            "192.0.2.2:443",
            "[2001:db8::3]:443",
        ]);
        assert_eq!(dial_order(resolved.clone(), 0), first);
        let second = dial_order(resolved.clone(), 1);
        assert_eq!(second[0], first[1]);
        assert_eq!(second[4], first[0], "nothing is left out");
        assert_eq!(dial_order(resolved, 5), first, "and it comes round again");

        // The family that the resolver prefers stays in front.
        assert_eq!(
            dial_order(addresses(&["192.0.2.1:443", "[2001:db8::1]:443"]), 0),
            addresses(&["192.0.2.1:443", "[2001:db8::1]:443"])
        );
        // One family, one address, none.
        let only_v4 = addresses(&["192.0.2.1:443", "192.0.2.2:443"]);
        assert_eq!(dial_order(only_v4.clone(), 0), only_v4);
        assert_eq!(
            dial_order(addresses(&["192.0.2.1:443"]), 7),
            addresses(&["192.0.2.1:443"])
        );
        assert!(dial_order(Vec::new(), 3).is_empty());
    }

    #[test]
    fn the_address_to_look_up_has_no_brackets_and_the_port_of_its_scheme() {
        let target = |raw: &str| dial_target(&Url::parse(raw).unwrap());
        assert_eq!(
            target("wss://eventsub.wss.twitch.tv/ws?keepalive_timeout_seconds=30"),
            Some(("eventsub.wss.twitch.tv".to_string(), 443))
        );
        assert_eq!(
            target("ws://[::1]:8080/ws"),
            Some(("::1".to_string(), 8080))
        );
        assert_eq!(
            target("ws://127.0.0.1/ws"),
            Some(("127.0.0.1".to_string(), 80))
        );
    }

    #[tokio::test]
    async fn an_address_that_never_answers_costs_one_stagger_and_is_dropped() {
        struct Dropped(Arc<std::sync::atomic::AtomicBool>);
        impl Drop for Dropped {
            fn drop(&mut self) {
                self.0.store(true, std::sync::atomic::Ordering::SeqCst);
            }
        }

        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let live = listener.local_addr().unwrap();
        // Never dialled for real: how a network treats this address differs per machine.
        let dead: SocketAddr = "192.0.2.1:443".parse().unwrap();
        let dropped = Arc::new(std::sync::atomic::AtomicBool::new(false));
        let stagger = Duration::from_millis(50);
        let started = Instant::now();
        let stream = tokio::time::timeout(
            Duration::from_secs(10),
            dial_first(vec![dead, live], stagger, |addr| {
                let flag = dropped.clone();
                async move {
                    if addr == dead {
                        let _guard = Dropped(flag);
                        std::future::pending::<()>().await;
                    }
                    TcpStream::connect(addr).await
                }
            }),
        )
        .await
        .expect("the dead address does not hold up the live one")
        .unwrap();
        assert_eq!(stream.peer_addr().unwrap(), live);
        assert!(started.elapsed() >= stagger, "the first one had its turn");
        assert!(dropped.load(std::sync::atomic::Ordering::SeqCst));
    }

    #[tokio::test]
    async fn an_address_that_fails_hands_over_at_once_and_the_last_error_is_kept() {
        let refused = || std::io::Error::from(std::io::ErrorKind::ConnectionRefused);
        let addrs = addresses(&["192.0.2.1:1", "192.0.2.2:2", "192.0.2.3:3"]);
        // With a stagger this long only the failures can move it on.
        let stagger = Duration::from_secs(600);
        let port = tokio::time::timeout(
            Duration::from_secs(10),
            dial_first(addrs.clone(), stagger, |addr| async move {
                match addr.port() {
                    3 => Ok(addr.port()),
                    _ => Err(refused()),
                }
            }),
        )
        .await
        .expect("no stagger is waited out")
        .unwrap();
        assert_eq!(port, 3);

        let all_failed = dial_first(addrs, stagger, |_| async move { Err::<(), _>(refused()) });
        assert_eq!(
            all_failed.await.unwrap_err().kind(),
            std::io::ErrorKind::ConnectionRefused
        );
        let nothing = dial_first(Vec::new(), stagger, |_| async move { Ok(()) });
        assert_eq!(
            nothing.await.unwrap_err().kind(),
            std::io::ErrorKind::NotFound
        );
    }

    #[tokio::test]
    async fn a_name_with_several_addresses_connects_whatever_the_start() {
        // `localhost` answers with one or both families; the server is on one of them.
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let port = listener.local_addr().unwrap().port();
        let server = tokio::spawn(async move {
            for _ in 0..3 {
                let (stream, _) = listener.accept().await.unwrap();
                let _ws = tokio_tungstenite::accept_async(stream).await.unwrap();
            }
        });
        let (mut env, _stop) = local_env(json!({}));
        for attempt in 0..3 {
            let opened = connect(&mut env, &format!("ws://localhost:{port}/ws"), attempt).await;
            assert!(opened.is_ok(), "attempt {attempt}");
        }
        server.await.unwrap();
    }

    #[tokio::test]
    async fn leaving_ends_a_socket_that_is_still_opening() {
        let (mut env, stop) = local_env(json!({"connectTimeoutMs": 10_000}));
        let silent = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        let url = format!("ws://{}/ws", silent.local_addr().unwrap());
        let server = std::thread::spawn(move || {
            use std::io::Read;
            let (mut stream, _) = silent.accept().unwrap();
            let mut request = [0_u8; 4096];
            assert!(stream.read(&mut request).unwrap() > 0);
            // The handshake is never answered, and the viewer leaves while it is waited for.
            let left = Instant::now();
            stop.send(true).unwrap();
            // Open until the client drops it.
            while stream.read(&mut request).is_ok_and(|received| received > 0) {}
            left
        });
        let opened = connect(&mut env, &url, 0).await;
        assert!(matches!(opened, Err(Outcome::Stopped)));
        let left = server.join().unwrap();
        let took = left.elapsed();
        assert!(took < Duration::from_secs(1), "{took:?}");
    }

    #[tokio::test]
    async fn a_failed_connect_keeps_its_reason() {
        async fn reason(env: &mut SessionEnv, url: &str) -> &'static str {
            match connect(env, url, 0).await {
                Err(Outcome::Reconnect {
                    reason,
                    healthy: false,
                }) => reason,
                Err(Outcome::Fatal { code }) => code,
                _ => "unexpected",
            }
        }

        // Accepted by the system and never answered: one timeout covers the handshake too.
        let (mut hurried, _hurried_stop) = local_env(json!({"connectTimeoutMs": 300}));
        let silent = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        let url = format!("ws://{}/ws", silent.local_addr().unwrap());
        assert_eq!(reason(&mut hurried, &url).await, "connect_timeout");

        let (mut env, _stop) = local_env(json!({}));
        let refusing = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        let url = format!("ws://{}/ws", refusing.local_addr().unwrap());
        let server = std::thread::spawn(move || {
            use std::io::{Read, Write};
            let (mut stream, _) = refusing.accept().unwrap();
            let mut request = [0_u8; 4096];
            assert!(stream.read(&mut request).unwrap() > 0);
            stream
                .write_all(b"HTTP/1.1 403 Forbidden\r\ncontent-length: 0\r\n\r\n")
                .unwrap();
            // Open until the client has read the answer and hangs up.
            while stream.read(&mut request).is_ok_and(|received| received > 0) {}
        });
        assert_eq!(reason(&mut env, &url).await, "connect_http_error");
        server.join().unwrap();

        let closed = {
            let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
            listener.local_addr().unwrap()
        };
        assert_eq!(
            reason(&mut env, &format!("ws://{closed}/ws")).await,
            "connect_failed"
        );
        assert_eq!(
            reason(&mut env, "ws://192.0.2.1/ws").await,
            code::INSECURE_URL,
            "an address that is not allowed is never dialled"
        );
    }
}
