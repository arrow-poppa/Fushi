//! Fushi native Twitch client: one thin C ABI over a Rust core that owns all state.
//!
//! Exports (all wrapped in `catch_unwind`, none unwinds across the boundary):
//!
//! * `ftw_open() -> *mut Worker`: the returned value is an opaque **handle token**, not the
//!   address of anything (see "Handle registry" below).
//! * `ftw_call(worker, json) -> *mut c_char`: one command, one JSON envelope back.
//! * `ftw_poll_events(worker, max_events) -> *mut c_char`: drains the chat/health hub. Safe to
//!   call from another thread than `ftw_call`, also while `ftw_close` runs.
//! * `ftw_cancel(id, generation)`: the only function that may be called without the worker.
//! * `ftw_free(ptr)`: frees any string returned above; null is a no-op.
//! * `ftw_close(worker)`
//!
//! Envelope: `{"data": ...}` or `{"error": code, "message"?, "status"?, "retryAfterMs"?}`. Whenever
//! credentials were created, rotated or cleared during the call the envelope also carries
//! `"auth": <record>` or `"auth": null`; the Dart side persists it in its vault. Tokens and the
//! PKCE verifier never leave Rust any other way.
//!
//! # Safety contract
//!
//! Recoverable misuse is answered with data, never with undefined behaviour:
//!
//! * `ftw_call(null, _)` and `ftw_call(_, null)` return a heap-allocated error envelope
//!   (`invalid_request`) that the caller must release with `ftw_free`.
//! * `ftw_poll_events(null, _)` returns `null` directly; `ftw_free(null)` is a no-op. The
//!   asymmetry is deliberate: a poll has no error channel, `null` means "stop polling".
//! * `ftw_call` on a worker that is closing, already closed or never existed answers
//!   `{"error": "closed"}`; `ftw_poll_events` answers `null`; `ftw_close` is a no-op. Requests
//!   above 8 MiB answer `size`, bytes that are not JSON answer `invalid_request`.
//!
//! # Handle registry
//!
//! A worker handle is a process-wide, monotonically allocated, non-zero token (an address-sized
//! integer carrying no provenance), looked up in a registry that owns every live worker as an
//! `Arc<Worker>`. No entry point ever dereferences a handle: each one resolves the token first,
//! so a handle that is stale, repeated, closed concurrently or simply made up is answered with
//! data (`closed` / `null` / no-op) instead of being read through. A call or poll holds its own
//! `Arc` for its whole duration, so `ftw_close` can remove the registry entry at any time: the
//! worker is torn down when the last reference goes away, never under a running operation.
//!
//! Two preconditions remain, and violating them is undefined behaviour that cannot be detected:
//! an `input` that is not NUL-terminated or not readable for the duration of the call, and a
//! string passed to `ftw_free` twice or not allocated by this library. `ftw_close` waits up to
//! `CLOSE_GRACE` for admitted calls to leave; if one is still running afterwards it returns
//! anyway (an unclean drop in `ffi-audit` builds) and the worker finishes tearing down as soon as
//! that call returns. See `docs/twitch-ffi-safety.md` for the full table and the `unsafe` audit
//! inventory.

#![deny(unsafe_op_in_unsafe_fn)]
#![deny(clippy::undocumented_unsafe_blocks)]
#![deny(clippy::multiple_unsafe_ops_per_block)]

// Required by fushi/test/build/native_crate_worktree_fingerprint_guard_test.dart: it makes
// cargo rebuild the crate when the worktree root baked in by .cargo/config.toml changes.
const _: Option<&str> = option_env!("FUSHI_WORKTREE_ROOT");

pub mod auth;
pub mod chat;
pub mod config;
pub mod error;
pub mod eventsub;
pub mod filter;
pub mod helix;
pub mod hls;
pub mod lifecycle;
pub mod net;
pub mod resolver;
pub mod util;

use auth::AuthManager;
use chat::{EventHub, run_virtual};
use config::{Ctx, Shared};
use error::{TwError, TwResult, code};
use eventsub::ChatController;
use filter::RequestFilter;
use helix::Helix;
use hls::parse_playlist;
use lifecycle::{InFlightGuard, Lifecycle};
use net::{Fetcher, ReqwestFetcher, parse_url};
use resolver::{ACCEPT_HEADER, ResolveRequest, ResolverHub, fetch_text};
use serde_json::{Value, json};
use std::collections::HashMap;
use std::ffi::{CStr, CString, c_char};
use std::panic::{AssertUnwindSafe, catch_unwind};
use std::sync::atomic::{AtomicU64, AtomicUsize, Ordering};
use std::sync::{Arc, LazyLock, Mutex, RwLock};
use std::time::{Duration, Instant};
use tokio::sync::watch;
use util::{get_bool, get_str, get_str_list, get_u64, mono_ms};

/// The atomics the lifecycle gate is built on. `tests/loom_lifecycle.rs` compiles
/// `lifecycle.rs` against loom's atomics through the same module name.
mod sync {
    pub use std::sync::atomic::{AtomicUsize, Ordering};
}

/// Instrumentation for leak and lifecycle audits. Exists only in unit tests and in builds with
/// the non-default `ffi-audit` feature; production builds get empty inline functions, so no
/// audit symbol, string or counter reaches a release artifact.
#[cfg(any(test, feature = "ffi-audit"))]
pub(crate) mod audit {
    use serde_json::{Value, json};
    use std::sync::atomic::{AtomicU64, Ordering::SeqCst};

    static TOTAL_OPENS: AtomicU64 = AtomicU64::new(0);
    static TOTAL_CLOSES: AtomicU64 = AtomicU64::new(0);
    static TOTAL_ALLOCS: AtomicU64 = AtomicU64::new(0);
    static TOTAL_FREES: AtomicU64 = AtomicU64::new(0);
    static MAX_IN_FLIGHT_CALLS: AtomicU64 = AtomicU64::new(0);
    static MAX_IN_FLIGHT_POLLS: AtomicU64 = AtomicU64::new(0);
    static UNCLEAN_DROPS: AtomicU64 = AtomicU64::new(0);

    pub fn opened() {
        TOTAL_OPENS.fetch_add(1, SeqCst);
    }

    pub fn closed() {
        TOTAL_CLOSES.fetch_add(1, SeqCst);
    }

    pub fn allocated() {
        TOTAL_ALLOCS.fetch_add(1, SeqCst);
    }

    pub fn freed() {
        TOTAL_FREES.fetch_add(1, SeqCst);
    }

    pub fn in_flight(calls: usize, polls: usize) {
        MAX_IN_FLIGHT_CALLS.fetch_max(calls as u64, SeqCst);
        MAX_IN_FLIGHT_POLLS.fetch_max(polls as u64, SeqCst);
    }

    pub fn unclean_drop() {
        UNCLEAN_DROPS.fetch_add(1, SeqCst);
    }

    /// Process-wide counters (camelCase on the wire, like every other envelope).
    pub fn stats() -> Value {
        let opens = TOTAL_OPENS.load(SeqCst);
        let closes = TOTAL_CLOSES.load(SeqCst);
        let allocs = TOTAL_ALLOCS.load(SeqCst);
        let frees = TOTAL_FREES.load(SeqCst);
        json!({
            "liveWorkers": opens.saturating_sub(closes),
            "liveCstrings": allocs.saturating_sub(frees),
            "totalOpens": opens,
            "totalCloses": closes,
            "totalAllocs": allocs,
            "totalFrees": frees,
            "maxInFlightCalls": MAX_IN_FLIGHT_CALLS.load(SeqCst),
            "maxInFlightPolls": MAX_IN_FLIGHT_POLLS.load(SeqCst),
            "uncleanDrops": UNCLEAN_DROPS.load(SeqCst),
        })
    }
}

#[cfg(not(any(test, feature = "ffi-audit")))]
pub(crate) mod audit {
    #[inline(always)]
    pub fn opened() {}
    #[inline(always)]
    pub fn closed() {}
    #[inline(always)]
    pub fn allocated() {}
    #[inline(always)]
    pub fn freed() {}
    #[inline(always)]
    pub fn in_flight(_calls: usize, _polls: usize) {}
    #[inline(always)]
    pub fn unclean_drop() {}
}

pub const ABI_VERSION: u64 = 1;
const MAX_REQUEST_BYTES: usize = 8 * 1024 * 1024;
const CLOSE_GRACE: Duration = Duration::from_secs(2);

static NEXT_WORKER: AtomicU64 = AtomicU64::new(1);
/// Next handle token. Tokens are never zero (zero is the null handle) and never reused while
/// their worker is registered.
static NEXT_HANDLE: AtomicUsize = AtomicUsize::new(1);
/// handle token -> live worker. The registry owns one `Arc`; every in-flight call or poll owns
/// another, so a worker outlives the operations that are inside it.
static WORKERS: LazyLock<RwLock<HashMap<usize, Arc<Worker>>>> = LazyLock::new(Default::default);
/// worker id -> latest valid request generation. Written by `ftw_cancel` from any thread.
static CANCEL: LazyLock<Mutex<HashMap<u64, watch::Sender<u64>>>> = LazyLock::new(Default::default);

/// Operations that may be abandoned when Dart advances the generation. Everything that mutates
/// credentials or a session is excluded on purpose: abandoning it halfway is worse than
/// finishing it.
fn is_cancellable(op: &str) -> bool {
    matches!(
        op,
        "current_user"
            | "users"
            | "followed_streams"
            | "streams"
            | "top_categories"
            | "search_channels"
            | "search_categories"
            | "channel_profile"
            | "follow_status"
            | "videos"
            | "clips"
            | "hls_fetch"
            | "resolve"
            | "endpoint_health"
    )
}

/// Everything the commands operate on.
pub struct Core {
    shared: Arc<Shared>,
    auth: Arc<AuthManager>,
    helix: Arc<Helix>,
    filter: Arc<RequestFilter>,
    fetcher: Arc<dyn Fetcher>,
    hub: Arc<EventHub>,
    resolvers: Arc<ResolverHub>,
    chat: ChatController,
}

impl Core {
    fn new() -> TwResult<Self> {
        let shared = Shared::new()?;
        let cfg = shared.ctx().cfg;
        let auth = AuthManager::new();
        let helix = Helix::new(auth.clone());
        let filter = Arc::new(RequestFilter::new());
        let fetcher: Arc<dyn Fetcher> = Arc::new(ReqwestFetcher::new(shared.clone()));
        let hub = Arc::new(EventHub::new(
            cfg.chat_queue_capacity,
            cfg.chat_retained_capacity,
            cfg.batch_window_ms,
        ));
        let resolvers = Arc::new(ResolverHub::new(
            fetcher.clone(),
            filter.clone(),
            hub.clone(),
        ));
        let chat = ChatController::new(shared.clone(), helix.clone(), hub.clone());
        Ok(Self {
            shared,
            auth,
            helix,
            filter,
            fetcher,
            hub,
            resolvers,
            chat,
        })
    }

    fn configure(&self, req: &Value) -> TwResult<Value> {
        let cfg = self.shared.configure(req)?;
        self.hub.reconfigure(
            cfg.chat_queue_capacity,
            cfg.chat_retained_capacity,
            cfg.batch_window_ms,
        );
        self.resolvers
            .set_direct_enabled(cfg.direct_playback_enabled);
        Ok(json!({
            "clientIdConfigured": !cfg.client_id.is_empty(),
            "allowLocalOverrides": cfg.allow_local_overrides,
            "directPlaybackEnabled": cfg.direct_playback_enabled,
            "queueCapacity": cfg.chat_queue_capacity,
            "retainedCapacity": cfg.chat_retained_capacity,
            "batchWindowMs": cfg.batch_window_ms,
        }))
    }

    /// Audit hook: fills the real event hub through the same entry points a chat session
    /// uses, so the C ABI harness can saturate the queues without a network. Begins a
    /// synthetic session when none is active; `end: true` ends it afterwards.
    #[cfg(any(test, feature = "ffi-audit"))]
    fn audit_flood(&self, req: &Value) -> TwResult<Value> {
        let messages = get_u64(req, "messages").unwrap_or(0).min(100_000);
        let retained = get_u64(req, "retained").unwrap_or(0).min(100_000);
        let end = get_bool(req, "end").unwrap_or(false);
        // Keys must stay unique within a session or the dedup ring would swallow a repeat.
        let offset = get_u64(req, "offset").unwrap_or(0);
        let generation = match self.hub.active_generation() {
            0 => self.hub.begin_session("audit"),
            active => active,
        };
        let now = mono_ms();
        let mut generator = chat::SyntheticGenerator::new(generation);
        for n in offset..offset + messages {
            let message = generator.next_message(now);
            self.hub.push_message(
                generation,
                &format!("audit-m{generation}-{n}"),
                message,
                now,
            );
        }
        for n in offset..offset + retained {
            let item = chat::ChatItem::Deletion {
                message_id: format!("audit-x{n}"),
                user_id: None,
                login: None,
            };
            self.hub
                .push_chat_item(generation, &format!("audit-d{generation}-{n}"), item, now);
        }
        if end {
            self.hub.end_session(generation, Some("audit"), now);
        }
        Ok(json!({"generation": generation, "sessionId": chat::session_id(generation)}))
    }

    async fn dispatch(&self, ctx: &Ctx, op: &str, req: &Value) -> TwResult<Value> {
        if let Some(result) = self.helix.dispatch(ctx, op, req).await {
            return result;
        }
        match op {
            "configure" => self.configure(req),
            // ---- auth
            "restore" => {
                let record = req.get("record").cloned().unwrap_or(Value::Null);
                self.auth.restore(ctx, &record).await
            }
            "auth_status" | "auth_snapshot" => Ok(self.auth.status()),
            "oauth_device_start" => {
                self.auth
                    .device_start(ctx, &get_str_list(req, "scopes"))
                    .await
            }
            "oauth_device_poll" => self.auth.device_poll(ctx).await,
            "oauth_pkce_begin" => {
                let redirect = get_str(req, "redirectUri").ok_or_else(|| {
                    TwError::with_message(code::INVALID_REQUEST, "redirectUri is required")
                })?;
                self.auth.pkce_begin(
                    ctx,
                    &redirect,
                    &get_str_list(req, "scopes"),
                    get_bool(req, "forceVerify").unwrap_or(false),
                )
            }
            "oauth_pkce_exchange" => {
                let (Some(auth_code), Some(state)) = (get_str(req, "code"), get_str(req, "state"))
                else {
                    return Err(TwError::with_message(
                        code::INVALID_REQUEST,
                        "code and state are required",
                    ));
                };
                self.auth.pkce_exchange(ctx, &auth_code, &state).await
            }
            "oauth_validate" => self.auth.validate(ctx).await,
            "oauth_refresh" => self.auth.refresh_if_stale(ctx, None).await,
            "logout" => Ok(self.auth.logout(ctx).await),
            // Test hook: proves the C ABI contains a panic raised while a command runs.
            #[cfg(test)]
            "__test_panic" => panic!("simulated command failure"),
            // Audit hooks: present only in unit tests and `--features ffi-audit` builds. A
            // release library answers both with `command` (checked by verify_release_artifact.py).
            #[cfg(any(test, feature = "ffi-audit"))]
            "__audit_stats" => Ok(audit::stats()),
            #[cfg(any(test, feature = "ffi-audit"))]
            "__audit_panic" => panic!("simulated audit failure"),
            #[cfg(any(test, feature = "ffi-audit"))]
            "__audit_flood" => self.audit_flood(req),
            // ---- playlists
            "hls_parse" => {
                let text = get_str(req, "text").ok_or_else(|| {
                    TwError::with_message(code::INVALID_REQUEST, "text is required")
                })?;
                let base = match get_str(req, "baseUrl") {
                    Some(raw) => Some(parse_url(&raw, ctx.allow_local(), false)?),
                    None => None,
                };
                Ok(json!(parse_playlist(&text, base.as_ref())?))
            }
            "hls_fetch" => {
                let raw = get_str(req, "url").ok_or_else(|| {
                    TwError::with_message(code::INVALID_REQUEST, "url is required")
                })?;
                let url = parse_url(&raw, ctx.allow_local(), false)?;
                let text = fetch_text(
                    self.fetcher.as_ref(),
                    &self.filter,
                    &url,
                    vec![("accept".to_string(), ACCEPT_HEADER.to_string())],
                    Duration::from_millis(ctx.cfg.request_timeout_ms),
                )
                .await?;
                Ok(json!(parse_playlist(&text, Some(&url))?))
            }
            // ---- resolvers
            "resolver_configure" => self.resolvers.configure(req, ctx.allow_local()),
            "resolve" => {
                let request = ResolveRequest::from_json(req)?;
                let which = get_str(req, "resolver").unwrap_or_else(|| "auto".to_string());
                Ok(json!(self.resolvers.resolve(&which, &request).await?))
            }
            "provider_active" => {
                let active = get_bool(req, "active").ok_or_else(|| {
                    TwError::with_message(code::INVALID_REQUEST, "active is required")
                })?;
                Ok(self.resolvers.set_active(active))
            }
            "endpoint_health" => Ok(self
                .resolvers
                .health(get_bool(req, "check").unwrap_or(false))
                .await),
            "endpoint_select" => self.resolvers.select_profile(get_str(req, "profile")),
            // ---- request filter
            "filter_configure" => {
                self.filter.configure(
                    get_bool(req, "enabled").unwrap_or(false),
                    get_bool(req, "builtin").unwrap_or(true),
                    &get_str_list(req, "block"),
                    &get_str_list(req, "allow"),
                );
                Ok(self.filter.stats())
            }
            "filter_check" => {
                let raw = get_str(req, "url").ok_or_else(|| {
                    TwError::with_message(code::INVALID_REQUEST, "url is required")
                })?;
                let url = parse_url(&raw, true, false)?;
                let decision = self.filter.evaluate(&url);
                Ok(json!({"allowed": decision.allowed, "reason": decision.reason}))
            }
            "filter_stats" => Ok(self.filter.stats()),
            // ---- chat
            "chat_join" => self.chat.join(req).await,
            "chat_leave" => Ok(self.chat.leave().await),
            "chat_metrics" => Ok(self.chat.metrics()),
            "chat_synthetic" => self.chat.inject_synthetic(req),
            "chat_load_test" => {
                let rate = get_u64(req, "rate")
                    .filter(|rate| (1..=2_000).contains(rate))
                    .ok_or_else(|| {
                        TwError::with_message(code::INVALID_REQUEST, "rate must be 1-2000")
                    })? as u32;
                let duration = get_u64(req, "durationMs")
                    .filter(|ms| (100..=60_000).contains(ms))
                    .ok_or_else(|| {
                        TwError::with_message(code::INVALID_REQUEST, "durationMs must be 100-60000")
                    })?;
                let cfg = &ctx.cfg;
                Ok(json!(run_virtual(
                    rate,
                    duration,
                    cfg.batch_window_ms,
                    cfg.chat_queue_capacity,
                    cfg.chat_retained_capacity,
                    cfg.batch_window_ms,
                )))
            }
            _ => Err(TwError::with_message(code::COMMAND, "unknown command")),
        }
    }
}

pub struct Worker {
    id: u64,
    lifecycle: Lifecycle,
    runtime: Option<tokio::runtime::Runtime>,
    core: Core,
    cancel: watch::Receiver<u64>,
}

// `ftw_poll_events` runs on another thread than `ftw_call` against the same `Arc<Worker>`.
const _: fn() = || {
    fn assert_send_sync<T: Send + Sync>() {}
    assert_send_sync::<Worker>();
};

impl Worker {
    fn new() -> TwResult<Self> {
        let runtime = tokio::runtime::Builder::new_multi_thread()
            .worker_threads(2)
            .thread_name("fushi-twitch")
            .enable_all()
            .build()
            .map_err(|_| TwError::with_message(code::INTERNAL, "runtime could not be built"))?;
        let core = Core::new()?;
        let id = NEXT_WORKER.fetch_add(1, Ordering::Relaxed);
        let (sender, cancel) = watch::channel(0u64);
        CANCEL
            .lock()
            .map_err(|_| TwError::new(code::INTERNAL))?
            .insert(id, sender);
        Ok(Self {
            id,
            lifecycle: Lifecycle::new(),
            runtime: Some(runtime),
            core,
            cancel,
        })
    }

    /// Admits one `ftw_call`; `None` once the worker is closing or closed.
    fn enter_call(&self) -> Option<InFlightGuard<'_>> {
        let guard = self.lifecycle.enter_call()?;
        audit::in_flight(
            self.lifecycle.in_flight_calls(),
            self.lifecycle.in_flight_polls(),
        );
        Some(guard)
    }

    /// Admits one `ftw_poll_events`; `None` once the worker is closing or closed.
    fn enter_poll(&self) -> Option<InFlightGuard<'_>> {
        let guard = self.lifecycle.enter_poll()?;
        audit::in_flight(
            self.lifecycle.in_flight_calls(),
            self.lifecycle.in_flight_polls(),
        );
        Some(guard)
    }

    /// Non-blocking half of closing: `Open -> Closing` (new calls and polls are refused), wake
    /// every cancellable read and stop the background tasks. Idempotent, and it takes `&self`
    /// so it can run while other threads are still inside.
    fn start_closing(&self) {
        self.lifecycle.begin_close();
        // Dropping the sender wakes `cancel.changed()` in every in-flight cancellable read.
        if let Ok(mut map) = CANCEL.lock() {
            map.remove(&self.id);
        }
        self.core.chat.shutdown();
        self.core.resolvers.shutdown();
    }

    /// [`Self::start_closing`], then wait up to `grace` for admitted operations to leave.
    /// Returns `true` when nothing is in flight any more.
    #[cfg(test)]
    fn quiesce(&self, grace: Duration) -> bool {
        self.start_closing();
        let deadline = Instant::now() + grace;
        while self.lifecycle.in_flight() != 0 {
            if Instant::now() >= deadline {
                return false;
            }
            std::thread::sleep(Duration::from_millis(1));
        }
        true
    }

    fn execute(&self, bytes: &[u8]) -> (String, TwResult<Value>) {
        if bytes.len() > MAX_REQUEST_BYTES {
            return (String::new(), Err(TwError::new(code::SIZE)));
        }
        let Ok(req) = serde_json::from_slice::<Value>(bytes) else {
            return (String::new(), Err(TwError::new(code::INVALID_REQUEST)));
        };
        let Some(op) = req.get("op").and_then(Value::as_str) else {
            return (String::new(), Err(TwError::new(code::COMMAND)));
        };
        let op = op.to_string();
        if op == "init" {
            return (op, Ok(json!({"id": self.id, "abi": ABI_VERSION})));
        }
        let Some(runtime) = self.runtime.as_ref() else {
            return (op, Err(TwError::new(code::INTERNAL)));
        };
        let cancellable = is_cancellable(&op);
        // A private receiver per call: the generation check and the wait for the next change
        // never race with another call on the same worker.
        let mut cancel = self.cancel.clone();
        let current = *cancel.borrow_and_update();
        if cancellable && req.get("generation").and_then(Value::as_u64) != Some(current) {
            return (op, Err(TwError::new(code::CANCELLED)));
        }
        let ctx = self.core.shared.ctx();
        let result = runtime.block_on(async {
            if cancellable {
                tokio::select! {
                    biased;
                    _ = cancel.changed() => Err(TwError::new(code::CANCELLED)),
                    result = self.core.dispatch(&ctx, &op, &req) => result,
                }
            } else {
                self.core.dispatch(&ctx, &op, &req).await
            }
        });
        (op, result)
    }

    /// Runs one command and builds the envelope, including the credential echo.
    fn run(&self, bytes: &[u8]) -> Value {
        let (op, result) = self.execute(bytes);
        let mut envelope = match result {
            Ok(data) => json!({"data": data}),
            Err(error) => error.to_json(),
        };
        let dirty = self.core.auth.take_dirty();
        let auth = if op == "auth_snapshot" {
            // Explicit snapshot: always report the current state, whatever the dirty flag says.
            Some(self.core.auth.export_record().unwrap_or(Value::Null))
        } else {
            dirty
        };
        if let Some(auth) = auth {
            envelope["auth"] = auth;
        }
        envelope
    }

    fn poll(&self, max_events: u32) -> Value {
        let mut output = self.core.hub.poll(mono_ms(), max_events as usize).to_json();
        if let Some(auth) = self.core.auth.take_dirty() {
            output["auth"] = auth;
        }
        output
    }
}

impl Drop for Worker {
    fn drop(&mut self) {
        // This runs when the last `Arc<Worker>` goes away: normally inside `ftw_close`, but on
        // the thread of a slow call or poll when `ftw_close` gave up waiting for it. Nothing can
        // be in flight any more (every operation holds an `Arc`), and every step is idempotent.
        self.start_closing();
        if let Some(runtime) = self.runtime.take() {
            shut_down_runtime(runtime);
        }
        self.lifecycle.finish_close();
        audit::closed();
    }
}

/// Shuts a worker runtime down, waiting at most `CLOSE_GRACE` for its tasks. Tokio refuses to
/// block inside an async context, and the last `Arc<Worker>` may be released from one, so there
/// the shutdown is handed to a short-lived thread that is not joined.
fn shut_down_runtime(runtime: tokio::runtime::Runtime) {
    if tokio::runtime::Handle::try_current().is_err() {
        runtime.shutdown_timeout(CLOSE_GRACE);
        return;
    }
    let slot = Arc::new(Mutex::new(Some(runtime)));
    let handoff = Arc::clone(&slot);
    let spawned = std::thread::Builder::new()
        .name("fushi-twitch-rt-drop".into())
        .spawn(move || {
            let runtime = handoff.lock().unwrap_or_else(|e| e.into_inner()).take();
            if let Some(runtime) = runtime {
                runtime.shutdown_timeout(CLOSE_GRACE);
            }
        });
    if spawned.is_err() {
        // No thread could be started: stop the runtime without waiting, which is allowed in an
        // async context, rather than dropping it there (that would panic).
        let runtime = slot.lock().unwrap_or_else(|e| e.into_inner()).take();
        if let Some(runtime) = runtime {
            runtime.shutdown_background();
        }
    }
}

/// Registers a new worker and returns its opaque handle token (never zero, never reused while
/// the worker is registered). The token is an integer without provenance: it cannot be
/// dereferenced, only looked up.
fn register_worker(worker: Worker) -> *mut Worker {
    let worker = Arc::new(worker);
    let mut workers = WORKERS.write().unwrap_or_else(|e| e.into_inner());
    let token = loop {
        let candidate = NEXT_HANDLE.fetch_add(1, Ordering::Relaxed);
        if candidate != 0 && !workers.contains_key(&candidate) {
            break candidate;
        }
    };
    workers.insert(token, worker);
    // Counted under the write lock, so no `remove_worker` (and thus no `audit::closed`) can
    // observe the worker before it has been counted as open.
    audit::opened();
    std::ptr::without_provenance_mut::<Worker>(token)
}

/// Resolves a handle token to its worker, or `None` for null, closed and made-up handles. The
/// returned `Arc` keeps the worker alive for as long as the caller holds it.
fn lookup_worker(handle: *const Worker) -> Option<Arc<Worker>> {
    if handle.is_null() {
        return None;
    }
    let workers = WORKERS.read().unwrap_or_else(|e| e.into_inner());
    workers.get(&handle.addr()).cloned()
}

/// Unregisters a handle token and hands its registry reference to the caller. `None` for null,
/// already closed and made-up handles, so a repeated or concurrent close is a no-op.
fn remove_worker(handle: *mut Worker) -> Option<Arc<Worker>> {
    if handle.is_null() {
        return None;
    }
    let mut workers = WORKERS.write().unwrap_or_else(|e| e.into_inner());
    workers.remove(&handle.addr())
}

fn into_c(value: &Value) -> *mut c_char {
    // serde_json escapes NUL, so the conversion cannot fail for its output.
    let raw = CString::new(value.to_string()).map_or(std::ptr::null_mut(), CString::into_raw);
    if !raw.is_null() {
        audit::allocated();
    }
    raw
}

/// Creates a worker and returns its handle, or null when the runtime or the core could not be
/// built (no error channel exists before a worker does).
///
/// The handle is an opaque token, not a pointer: it is never dereferenced, so a stale or
/// invented handle is harmless. It stays valid until it is passed to [`ftw_close`].
#[unsafe(no_mangle)]
pub extern "C" fn ftw_open() -> *mut Worker {
    catch_unwind(Worker::new)
        .ok()
        .and_then(Result::ok)
        .map_or(std::ptr::null_mut(), register_worker)
}

/// Advances the cancellation generation of worker `id`. Reads issued with an older generation
/// are abandoned. Safe from any thread, with any `id`: an unknown or closed id is a no-op.
#[unsafe(no_mangle)]
pub extern "C" fn ftw_cancel(id: u64, generation: u64) {
    let _ = catch_unwind(|| {
        if let Ok(map) = CANCEL.lock() {
            if let Some(sender) = map.get(&id) {
                sender.send_replace(generation);
            }
        }
    });
}

/// Runs one JSON command and returns one heap-allocated JSON envelope (never null unless the
/// allocation itself failed). Release it with [`ftw_free`].
///
/// Recoverable inputs: a null `worker` or `input` answers `invalid_request`, a worker that is
/// closing, already closed or never opened answers `closed`, oversized or non-JSON input answers
/// `size` / `invalid_request`, and a panic inside a command answers `internal`.
///
/// # Safety
/// `worker` may be any value: it is only looked up in the handle registry, never dereferenced.
/// `input` must be null (answered with `invalid_request`) or a valid, NUL-terminated, readable C
/// string that stays alive for the call. Several threads may call `ftw_call` on one worker,
/// including while another thread closes it.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn ftw_call(worker: *const Worker, input: *const c_char) -> *mut c_char {
    let envelope = catch_unwind(AssertUnwindSafe(|| {
        if worker.is_null() || input.is_null() {
            return TwError::new(code::INVALID_REQUEST).to_json();
        }
        // The `Arc` is held for the whole call, so a concurrent `ftw_close` cannot free the
        // worker under it; `_admitted` is declared after it and therefore released first.
        let Some(worker) = lookup_worker(worker) else {
            return TwError::new(code::CLOSED).to_json();
        };
        let Some(_admitted) = worker.enter_call() else {
            return TwError::new(code::CLOSED).to_json();
        };
        // SAFETY: `input` is non-null and, by contract, NUL-terminated and readable up to its
        // terminator for the duration of the call; the bytes are only read, never stored.
        let input = unsafe { CStr::from_ptr(input) };
        worker.run(input.to_bytes())
    }))
    .unwrap_or_else(|_| TwError::new(code::INTERNAL).to_json());
    into_c(&envelope)
}

/// Drains the event hub. Returns one heap-allocated JSON poll envelope, or **null** (not an
/// error envelope) for a null, closing, closed or never opened worker and after a contained
/// panic; `ftw_free(null)` is a no-op, so the caller may release the result unconditionally.
/// Release it with [`ftw_free`].
///
/// # Safety
/// `worker` may be any value: it is only looked up in the handle registry, never dereferenced.
/// Safe to call from a different thread than `ftw_call`, also while another thread closes the
/// worker.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn ftw_poll_events(worker: *const Worker, max_events: u32) -> *mut c_char {
    catch_unwind(AssertUnwindSafe(|| {
        let Some(worker) = lookup_worker(worker) else {
            return std::ptr::null_mut();
        };
        let Some(_admitted) = worker.enter_poll() else {
            return std::ptr::null_mut();
        };
        into_c(&worker.poll(max_events))
    }))
    .unwrap_or(std::ptr::null_mut())
}

/// Releases a string returned by [`ftw_call`] or [`ftw_poll_events`]. Null is a no-op.
///
/// # Safety
/// `value` must be null or a pointer returned by this library that has not been freed yet.
/// Freeing a foreign pointer or the same pointer twice is undefined behaviour.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn ftw_free(value: *mut c_char) {
    if value.is_null() {
        return;
    }
    let _ = catch_unwind(AssertUnwindSafe(|| {
        // SAFETY: `value` is non-null and, by contract, was produced by `CString::into_raw`
        // in `into_c` and is freed exactly once, so ownership can be taken back here.
        let owned = unsafe { CString::from_raw(value) };
        drop(owned);
        audit::freed();
    }));
}

/// Closes a worker: its handle is unregistered, new calls and polls are refused, cancellable
/// reads are woken, background tasks stop, and the runtime is shut down within a bounded grace
/// period. Closing a null, already closed or never opened handle is a no-op, so a repeated or
/// concurrent close is harmless.
///
/// Calls and polls that were already admitted are waited for, together with the references they
/// hold, for at most `CLOSE_GRACE`. If one is still running afterwards this function returns
/// anyway (`ffi-audit` builds count an unclean drop) and the worker finishes tearing down on the
/// thread of the last operation to leave. Nothing is leaked and nothing is freed under a running
/// operation.
///
/// # Safety
/// `worker` may be any value: it is only looked up in the handle registry, never dereferenced.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn ftw_close(worker: *mut Worker) {
    let _ = catch_unwind(AssertUnwindSafe(|| {
        let Some(worker) = remove_worker(worker) else {
            return;
        };
        // One deadline for the whole close. After the removal above no new reference can be
        // created, so the strong count only goes down.
        let deadline = Instant::now() + CLOSE_GRACE;
        worker.start_closing();
        while worker.lifecycle.in_flight() != 0 || Arc::strong_count(&worker) != 1 {
            if Instant::now() >= deadline {
                audit::unclean_drop();
                break;
            }
            std::thread::sleep(Duration::from_millis(1));
        }
        // Normally the last reference: the worker is torn down right here. Otherwise the slow
        // operation's own reference tears it down when it returns.
        drop(worker);
    }));
}

#[cfg(test)]
mod tests {
    use super::*;

    const MASTER: &str = "#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=8000000,RESOLUTION=1920x1080,CODECS=\"avc1.64002A,mp4a.40.2\",VIDEO=\"chunked\",FRAME-RATE=60.000\nhttps://cdn.example/1080.m3u8\n";

    struct Handle(*mut Worker);

    // SAFETY: a handle is an opaque registry token (an integer without provenance) that no entry
    // point dereferences, and the ABI allows `ftw_call`, `ftw_poll_events` and `ftw_cancel` from
    // any thread, so sharing it across threads is sound.
    unsafe impl Send for Handle {}
    // SAFETY: see the `Send` impl above; all entry points resolve the token through the registry
    // and synchronize inside.
    unsafe impl Sync for Handle {}

    /// Reads a C string returned by the library into JSON and frees it.
    fn take_json(output: *mut c_char) -> Value {
        assert!(!output.is_null());
        // SAFETY: `output` is non-null and was just returned by the library, so it is a live,
        // NUL-terminated string that nobody has freed yet.
        let text = unsafe { CStr::from_ptr(output) };
        let parsed = serde_json::from_str(text.to_str().unwrap()).unwrap();
        // SAFETY: `output` came from the library, `text` is no longer used, freed exactly once.
        unsafe { ftw_free(output) };
        parsed
    }

    impl Handle {
        fn open() -> Self {
            let worker = ftw_open();
            assert!(!worker.is_null());
            Self(worker)
        }

        fn raw(&self, text: &str) -> Value {
            let input = CString::new(text).unwrap();
            // SAFETY: `self.0` is a live handle from `ftw_open` that is closed only in `Drop`,
            // and `input` is a NUL-terminated string that outlives the call.
            let output = unsafe { ftw_call(self.0, input.as_ptr()) };
            take_json(output)
        }

        fn call(&self, request: Value) -> Value {
            self.raw(&request.to_string())
        }

        fn poll(&self, max: u32) -> Value {
            // SAFETY: `self.0` is a live handle from `ftw_open` that is closed only in `Drop`.
            let output = unsafe { ftw_poll_events(self.0, max) };
            take_json(output)
        }

        /// A poll that must answer `null` (a closing worker).
        fn poll_is_null(&self) -> bool {
            // SAFETY: `self.0` is a live handle from `ftw_open` that is closed only in `Drop`.
            let output = unsafe { ftw_poll_events(self.0, 8) };
            if output.is_null() {
                return true;
            }
            // SAFETY: `output` is a non-null string just returned by the library, freed once.
            unsafe { ftw_free(output) };
            false
        }

        /// The registered worker. The returned `Arc` is an extra reference: drop it before the
        /// handle is closed if the close is expected to finish cleanly.
        fn worker(&self) -> Arc<Worker> {
            lookup_worker(self.0).expect("the handle is registered until it is dropped")
        }
    }

    impl Drop for Handle {
        fn drop(&mut self) {
            // `ftw_close` is idempotent, so a test that already closed the handle may drop it.
            // SAFETY: the handle is a registry token, never dereferenced.
            unsafe { ftw_close(self.0) };
        }
    }

    #[test]
    fn init_reports_the_worker_id_and_abi_version() {
        let worker = Handle::open();
        let reply = worker.call(json!({"op": "init"}));
        assert_eq!(reply["data"]["abi"], 1);
        assert!(reply["data"]["id"].as_u64().unwrap() >= 1);
        assert!(reply.get("auth").is_none());
        let second = Handle::open();
        assert_ne!(
            reply["data"]["id"],
            second.call(json!({"op": "init"}))["data"]["id"]
        );
    }

    #[test]
    fn bad_input_yields_stable_error_codes_without_echoing_it() {
        let worker = Handle::open();
        assert_eq!(worker.raw("not json at all")["error"], "invalid_request");
        assert_eq!(worker.raw("{}")["error"], "command");
        assert_eq!(worker.raw(r#"{"op": 5}"#)["error"], "command");
        let unknown = worker
            .call(json!({"op": "does_not_exist", "secret": "tok_abcdefghijklmnopqrstuvwxyz"}));
        assert_eq!(unknown["error"], "command");
        assert!(!unknown.to_string().contains("tok_abcdef"));
        let huge = format!(
            r#"{{"op":"configure","pad":"{}"}}"#,
            "x".repeat(MAX_REQUEST_BYTES)
        );
        assert_eq!(worker.raw(&huge)["error"], "size");
    }

    #[test]
    fn null_pointers_and_double_free_guards_do_not_crash() {
        // SAFETY: freeing and closing a null pointer are documented no-ops.
        unsafe { ftw_free(std::ptr::null_mut()) };
        // SAFETY: as above.
        unsafe { ftw_close(std::ptr::null_mut()) };
        // SAFETY: null arguments are the documented recoverable misuse and are never read.
        let reply = unsafe { ftw_call(std::ptr::null(), std::ptr::null()) };
        let reply = take_json(reply);
        assert_eq!(reply["error"], "invalid_request");
        // SAFETY: a null worker is the documented recoverable misuse and is never read.
        let poll = unsafe { ftw_poll_events(std::ptr::null(), 8) };
        assert!(poll.is_null());
        ftw_cancel(u64::MAX, 3);
    }

    #[test]
    fn handles_are_non_zero_unique_tokens_that_die_with_their_worker() {
        let first = Handle::open();
        let second = Handle::open();
        assert_ne!(first.0.addr(), 0);
        assert_ne!(first.0.addr(), second.0.addr());
        assert!(lookup_worker(first.0).is_some());
        let stale = std::ptr::without_provenance_mut::<Worker>(first.0.addr());
        // SAFETY: a handle is only looked up, never dereferenced; closing it twice is a no-op.
        unsafe { ftw_close(stale) };
        assert!(lookup_worker(stale).is_none(), "a closed handle is gone");
        assert_eq!(first.call(json!({"op": "init"}))["error"], "closed");
        assert!(first.poll_is_null());
        // SAFETY: as above; the second close of the same token must do nothing.
        unsafe { ftw_close(stale) };
        assert_eq!(second.call(json!({"op": "init"}))["data"]["abi"], 1);
    }

    #[test]
    fn made_up_handles_are_answered_with_data_and_never_dereferenced() {
        let bogus = std::ptr::without_provenance_mut::<Worker>(0xdead_beef);
        let input = CString::new(r#"{"op":"init"}"#).unwrap();
        // SAFETY: the handle is only looked up; `input` is a NUL-terminated string.
        let reply = take_json(unsafe { ftw_call(bogus, input.as_ptr()) });
        assert_eq!(reply["error"], "closed");
        // SAFETY: as above.
        let polled = unsafe { ftw_poll_events(bogus, 8) };
        assert!(polled.is_null());
        // SAFETY: as above.
        unsafe { ftw_close(bogus) };
    }

    #[test]
    fn closing_while_a_call_still_holds_the_worker_defers_the_teardown_without_leaking() {
        let worker = Handle::open();
        let held = worker.worker();
        assert_eq!(Arc::strong_count(&held), 2, "registry + this reference");
        let begun = Instant::now();
        // SAFETY: the handle is only looked up.
        unsafe { ftw_close(worker.0) };
        assert!(
            begun.elapsed() >= CLOSE_GRACE,
            "the close waited for the extra reference for the whole grace"
        );
        assert!(lookup_worker(worker.0).is_none());
        assert_eq!(
            Arc::strong_count(&held),
            1,
            "the registry reference is gone"
        );
        assert_eq!(held.lifecycle.state(), lifecycle::CLOSING);
        drop(held);
    }

    #[test]
    fn a_null_input_on_a_live_worker_is_a_recoverable_error() {
        let worker = Handle::open();
        // SAFETY: the handle is live; a null `input` is the documented recoverable misuse.
        let reply = unsafe { ftw_call(worker.0, std::ptr::null()) };
        assert_eq!(take_json(reply)["error"], "invalid_request");
    }

    #[test]
    fn a_closing_worker_refuses_calls_and_polls_but_stays_memory_safe_until_freed() {
        let worker = Handle::open();
        assert_eq!(worker.call(json!({"op": "init"}))["data"]["abi"], 1);
        assert_eq!(worker.worker().lifecycle.state(), lifecycle::OPEN);
        assert!(worker.worker().quiesce(Duration::from_millis(200)));
        assert_eq!(worker.worker().lifecycle.state(), lifecycle::CLOSING);
        assert_eq!(worker.call(json!({"op": "init"}))["error"], "closed");
        assert_eq!(
            worker.call(json!({"op": "filter_stats"}))["error"],
            "closed"
        );
        assert!(worker.poll_is_null());
        assert!(
            worker.worker().quiesce(Duration::from_millis(50)),
            "quiescing again is a harmless no-op"
        );
        assert_eq!(worker.worker().lifecycle.in_flight(), 0);
    }

    #[test]
    fn closing_while_a_cancellable_read_is_in_flight_wakes_it_and_closes_cleanly() {
        // A server that accepts and never answers keeps `hls_fetch` running until it is
        // cancelled.
        let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        let url = format!(
            "http://127.0.0.1:{}/slow.m3u8",
            listener.local_addr().unwrap().port()
        );
        let worker = Handle::open();
        let configured = worker
            .call(json!({"op": "configure", "clientId": "abc123", "allowLocalOverrides": true}));
        assert!(configured["data"].is_object(), "{configured}");
        let started = AtomicU64::new(0);
        let outcome = std::thread::scope(|scope| {
            let reader = scope.spawn(|| {
                started.store(1, Ordering::SeqCst);
                worker.call(json!({"op": "hls_fetch", "url": url, "generation": 0}))
            });
            while started.load(Ordering::SeqCst) == 0 {
                std::thread::yield_now();
            }
            // Give the read time to be admitted and to open its connection; the listener
            // keeps it in the accept backlog without ever answering.
            std::thread::sleep(Duration::from_millis(150));
            assert!(
                worker.worker().quiesce(Duration::from_secs(10)),
                "the read is woken by the close and leaves in time"
            );
            reader.join().unwrap()
        });
        assert!(
            ["cancelled", "closed", "network"].contains(&outcome["error"].as_str().unwrap_or("")),
            "{outcome}"
        );
        assert_eq!(worker.worker().lifecycle.in_flight(), 0);
    }

    #[test]
    fn configure_validates_before_applying_and_reports_the_effective_settings() {
        let worker = Handle::open();
        let reply = worker.call(json!({"op": "configure", "clientId": "abc123", "queueCapacity": 64, "batchWindowMs": 20}));
        assert_eq!(reply["data"]["clientIdConfigured"], true);
        assert_eq!(reply["data"]["queueCapacity"], 64);
        assert_eq!(reply["data"]["batchWindowMs"], 20);
        assert_eq!(reply["data"]["directPlaybackEnabled"], false);
        let bad = worker.call(json!({"op": "configure", "queueCapacity": 1}));
        assert_eq!(bad["error"], "invalid_request");
        let unchanged = worker.call(json!({"op": "configure"}));
        assert_eq!(
            unchanged["data"]["queueCapacity"], 64,
            "a rejected patch changes nothing"
        );
        let insecure =
            worker.call(json!({"op": "configure", "helixBaseUrl": "http://example.com/helix"}));
        assert_eq!(insecure["error"], "insecure_url");
        let local = worker.call(json!({"op": "configure", "allowLocalOverrides": true, "helixBaseUrl": "http://127.0.0.1:9/helix"}));
        assert_eq!(local["data"]["allowLocalOverrides"], true);
    }

    #[test]
    fn network_commands_need_a_client_id_and_a_session_before_doing_anything() {
        let worker = Handle::open();
        let id = worker.call(json!({"op": "init"}))["data"]["id"]
            .as_u64()
            .unwrap();
        let reply = worker.call(json!({"op": "current_user", "generation": 0}));
        assert_eq!(reply["error"], "not_configured");
        let _ = worker.call(json!({"op": "configure", "clientId": "abc123"}));
        let reply = worker.call(json!({"op": "current_user", "generation": 0}));
        assert_eq!(reply["error"], "unauthorized");
        assert_eq!(
            worker.call(json!({"op": "chat_join", "channel": "somechannel"}))["error"],
            "unauthorized"
        );
        assert_eq!(
            worker.call(json!({"op": "chat_join", "channel": "bad/channel"}))["error"],
            "invalid_channel"
        );
        // Reads from an older generation are cancelled before they start; other commands are not.
        ftw_cancel(id, 5);
        assert_eq!(
            worker.call(json!({"op": "current_user", "generation": 4}))["error"],
            "cancelled"
        );
        assert_eq!(
            worker.call(json!({"op": "current_user"}))["error"],
            "cancelled",
            "a read without a generation is stale too"
        );
        assert_eq!(
            worker.call(json!({"op": "current_user", "generation": 5}))["error"],
            "unauthorized"
        );
        assert_eq!(
            worker.call(json!({"op": "auth_status", "generation": 4}))["data"]["authenticated"],
            false
        );
        assert_eq!(
            worker.call(json!({"op": "follow", "generation": 0}))["error"],
            "unsupported_by_helix_api"
        );
    }

    #[test]
    fn auth_snapshot_always_echoes_the_credential_state() {
        let worker = Handle::open();
        let snapshot = worker.call(json!({"op": "auth_snapshot"}));
        assert!(snapshot.as_object().unwrap().contains_key("auth"));
        assert_eq!(
            snapshot["auth"],
            Value::Null,
            "no session: an explicit null"
        );
        assert_eq!(snapshot["data"]["authenticated"], false);
        assert!(
            worker
                .call(json!({"op": "auth_status"}))
                .get("auth")
                .is_none()
        );
        let restored = worker.call(json!({"op": "restore", "record": null}));
        assert_eq!(restored["error"], "not_configured");
        let _ = worker.call(json!({"op": "configure", "clientId": "abc123"}));
        assert_eq!(
            worker.call(json!({"op": "restore", "record": null}))["data"]["authenticated"],
            false
        );
        let junk = worker.call(json!({"op": "restore", "record": {"v": 9}}));
        assert_eq!(
            junk["data"]["authenticated"], false,
            "an unusable record is dropped"
        );
    }

    #[test]
    fn pkce_begin_returns_an_authorize_url_and_never_the_verifier() {
        let worker = Handle::open();
        let _ = worker.call(json!({"op": "configure", "clientId": "abc123"}));
        let reply = worker.call(json!({"op": "oauth_pkce_begin", "redirectUri": "http://localhost:3000/cb", "scopes": ["user:read:chat", "chat:read"]}));
        let url = reply["data"]["authorizeUrl"].as_str().unwrap();
        assert!(url.starts_with("https://id.twitch.tv/oauth2/authorize?"));
        assert!(
            url.contains("client_id=abc123")
                && url.contains("code_challenge=")
                && url.contains("code_challenge_method=S256")
        );
        assert!(!url.contains("code_verifier") && !url.contains("client_secret"));
        assert!(!reply.to_string().contains("verifier"));
        assert!(reply["data"]["state"].as_str().unwrap().len() >= 16);
        assert!(reply.get("auth").is_none());
        let exchange =
            worker.call(json!({"op": "oauth_pkce_exchange", "code": "c", "state": "wrong"}));
        assert_eq!(exchange["error"], "state_mismatch");
        let again =
            worker.call(json!({"op": "oauth_pkce_exchange", "code": "c", "state": "wrong"}));
        assert_eq!(
            again["error"], "no_pending_flow",
            "the attempt is single use"
        );
        assert_eq!(
            worker.call(json!({"op": "oauth_pkce_begin"}))["error"],
            "invalid_request"
        );
    }

    #[test]
    fn playlist_filter_and_fixture_commands_work_without_a_network() {
        let worker = Handle::open();
        let parsed = worker.call(json!({"op": "hls_parse", "text": MASTER, "baseUrl": "https://cdn.example/x/master.m3u8"}));
        assert_eq!(parsed["data"]["kind"], "master");
        assert_eq!(parsed["data"]["variants"][0]["height"], 1080);
        assert_eq!(
            worker.call(json!({"op": "hls_parse", "text": "garbage"}))["error"],
            "playlist_invalid"
        );

        let off =
            worker.call(json!({"op": "filter_check", "url": "https://ads.example.net/x.m3u8"}));
        assert_eq!(off["data"]["allowed"], true);
        assert_eq!(off["data"]["reason"], "disabled");
        let on = worker.call(json!({"op": "filter_configure", "enabled": true, "builtin": false, "block": ["blocked.example"], "allow": ["fine.blocked.example"]}));
        assert_eq!(on["data"]["enabled"], true);
        assert_eq!(
            worker.call(json!({"op": "filter_check", "url": "https://blocked.example/a"}))["data"]
                ["allowed"],
            false
        );
        assert_eq!(
            worker.call(json!({"op": "filter_check", "url": "https://fine.blocked.example/a"}))["data"]
                ["allowed"],
            true
        );
        assert_eq!(
            worker.call(json!({"op": "filter_stats"}))["data"]["blockedCount"],
            1
        );
        let blocked = worker.call(json!({"op": "hls_fetch", "url": "https://blocked.example/master.m3u8", "generation": 0}));
        assert_eq!(blocked["error"], "blocked_by_filter");

        let configured = worker.call(json!({"op": "resolver_configure", "fixtures": [
            {"kind": "live", "key": "FixtureChan", "sourceUri": "https://fixtures.example/live.m3u8", "playlist": MASTER}
        ]}));
        assert_eq!(configured["data"]["fixtures"], 1);
        let resolved = worker.call(json!({"op": "resolve", "resolver": "fixture", "channel": "fixturechan", "generation": 0}));
        assert_eq!(
            resolved["data"]["sourceUri"],
            "https://fixtures.example/live.m3u8"
        );
        assert_eq!(resolved["data"]["isLive"], true);
        assert_eq!(resolved["data"]["recoveryMetadata"]["resolver"], "fixture");
        assert_eq!(resolved["data"]["capabilities"]["hasLiveEdge"], true);
        assert_eq!(
            worker.call(
                json!({"op": "resolve", "resolver": "direct", "channel": "x", "generation": 0})
            )["error"],
            "authorization_required"
        );
        assert_eq!(
            worker.call(json!({"op": "resolve", "channel": "a/b", "generation": 0}))["error"],
            "invalid_channel"
        );
    }

    #[test]
    fn provider_activity_drives_the_poll_active_flag_and_health_is_not_probed_when_idle() {
        let worker = Handle::open();
        let idle = worker.poll(16);
        assert_eq!(idle["active"], false);
        assert_eq!(idle["events"], json!([]));
        assert_eq!(idle["nextPollMs"], 0);
        assert!(idle["metrics"]["queueDepth"].is_number());
        assert!(idle.get("auth").is_none());
        let _ = worker.call(json!({"op": "resolver_configure", "endpoints": [{"id": "e", "url": "https://resolver.example", "healthUrl": "https://resolver.example/health"}]}));
        let health = worker.call(json!({"op": "endpoint_health", "check": true, "generation": 0}));
        assert_eq!(
            health["data"]["checked"], false,
            "inactive provider: no network"
        );
        let on = worker.call(json!({"op": "provider_active", "active": true}));
        assert_eq!(on["data"]["active"], true);
        assert_eq!(worker.poll(16)["active"], true);
        let off = worker.call(json!({"op": "provider_active", "active": false}));
        assert_eq!(off["data"]["active"], false);
        assert_eq!(worker.poll(16)["active"], false);
        assert_eq!(
            worker.call(json!({"op": "endpoint_select", "profile": "e"}))["data"]["endpoints"],
            1
        );
        assert_eq!(
            worker.call(json!({"op": "endpoint_select", "profile": "nope"}))["error"],
            "invalid_profile"
        );
    }

    #[test]
    fn synthetic_chat_flows_through_the_poll_lane_and_the_load_test_reports_no_loss() {
        let worker = Handle::open();
        assert_eq!(
            worker.call(json!({"op": "chat_synthetic", "count": 10}))["error"],
            "not_joined"
        );
        let report = worker.call(json!({"op": "chat_load_test", "rate": 250, "durationMs": 2000}));
        assert_eq!(report["data"]["produced"], 500);
        assert_eq!(report["data"]["delivered"], 500);
        assert_eq!(report["data"]["ordered"], true);
        assert_eq!(report["data"]["droppedMessages"], 0);
        assert_eq!(
            worker.call(json!({"op": "chat_load_test", "rate": 0, "durationMs": 2000}))["error"],
            "invalid_request"
        );
        assert_eq!(
            worker.call(json!({"op": "chat_metrics"}))["data"]["queueDepth"],
            0
        );
        assert_eq!(
            worker.call(json!({"op": "chat_leave"}))["data"]["left"],
            false
        );
    }

    #[test]
    fn a_panic_inside_a_command_is_contained_and_the_worker_stays_usable() {
        let worker = Handle::open();
        let reply =
            worker.call(json!({"op": "__test_panic", "secret": "tok_abcdefghijklmnopqrstuvwxyz"}));
        assert_eq!(reply["error"], "internal");
        let text = reply.to_string();
        assert!(
            !text.contains("simulated") && !text.contains("tok_abcdef"),
            "the panic payload and the request never leak: {text}"
        );
        // The same worker keeps serving commands, polls and further panics.
        assert_eq!(worker.call(json!({"op": "init"}))["data"]["abi"], 1);
        assert_eq!(
            worker.call(json!({"op": "filter_stats"}))["data"]["enabled"],
            false
        );
        assert!(worker.poll(8)["events"].is_array());
        assert_eq!(
            worker.call(json!({"op": "__test_panic"}))["error"],
            "internal"
        );
        assert_eq!(
            worker.call(json!({"op": "chat_metrics"}))["data"]["queueDepth"],
            0
        );
    }

    #[test]
    fn concurrent_poll_cancel_and_call_shut_down_cleanly() {
        use std::sync::atomic::AtomicBool;

        // A server that accepts connections and never answers keeps `hls_fetch` in flight
        // until the generation moves on.
        let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        listener.set_nonblocking(true).unwrap();
        let url = format!(
            "http://127.0.0.1:{}/slow.m3u8",
            listener.local_addr().unwrap().port()
        );
        let worker = Handle::open();
        let id = worker.call(json!({"op": "init"}))["data"]["id"]
            .as_u64()
            .unwrap();
        let configured = worker
            .call(json!({"op": "configure", "clientId": "abc123", "allowLocalOverrides": true}));
        assert!(configured["data"].is_object(), "{configured}");

        // Sets the flag on drop, so even a panicking command lane releases the canceller.
        struct SetOnDrop<'a>(&'a AtomicBool);
        impl Drop for SetOnDrop<'_> {
            fn drop(&mut self) {
                self.0.store(true, Ordering::SeqCst);
            }
        }

        let stop = AtomicBool::new(false);
        let lane_done = AtomicBool::new(false);
        let generation = AtomicU64::new(0);
        let polls = AtomicU64::new(0);
        let calls = AtomicU64::new(0);
        let cancelled = AtomicU64::new(0);
        let (worker_ref, url_ref) = (&worker, url.as_str());
        let (stop_ref, lane_done_ref, generation_ref) = (&stop, &lane_done, &generation);
        let (polls_ref, calls_ref, cancelled_ref) = (&polls, &calls, &cancelled);
        let listener_ref = &listener;

        std::thread::scope(|scope| {
            scope.spawn(move || {
                let mut held = Vec::new();
                while !stop_ref.load(Ordering::SeqCst) {
                    match listener_ref.accept() {
                        Ok((stream, _)) => held.push(stream),
                        Err(_) => std::thread::sleep(Duration::from_millis(2)),
                    }
                }
                drop(held);
            });
            // Pollers: they only touch the hub, like the Dart poll timer.
            for _ in 0..2 {
                scope.spawn(move || {
                    while !stop_ref.load(Ordering::SeqCst) {
                        let output = worker_ref.poll(16);
                        assert!(output["events"].is_array(), "{output}");
                        polls_ref.fetch_add(1, Ordering::SeqCst);
                        std::thread::yield_now();
                    }
                });
            }
            // Canceller: advances the generation from its own thread. It outlives `stop` and only
            // ends with the command lane, so a read started after the last bump is still cancelled
            // instead of waiting out the 20 s request timeout.
            scope.spawn(move || {
                while !lane_done_ref.load(Ordering::SeqCst) {
                    std::thread::sleep(Duration::from_millis(4));
                    let next = generation_ref.fetch_add(1, Ordering::SeqCst) + 1;
                    ftw_cancel(id, next);
                }
            });
            // The command lane: a stuck read, then cheap commands that must not be cancelled.
            scope.spawn(move || {
                let _done = SetOnDrop(lane_done_ref);
                let mut active = false;
                while !stop_ref.load(Ordering::SeqCst) {
                    let current = generation_ref.load(Ordering::SeqCst);
                    let reply = worker_ref
                        .call(json!({"op": "hls_fetch", "url": url_ref, "generation": current}));
                    match reply["error"].as_str() {
                        Some("cancelled") => {
                            cancelled_ref.fetch_add(1, Ordering::SeqCst);
                        }
                        Some("timeout" | "network") => {}
                        other => panic!("unexpected hls_fetch outcome {other:?}: {reply}"),
                    }
                    active = !active;
                    for request in [
                        json!({"op": "filter_stats"}),
                        json!({"op": "chat_metrics"}),
                        json!({"op": "provider_active", "active": active}),
                        json!({"op": "auth_status"}),
                    ] {
                        let reply = worker_ref.call(request.clone());
                        assert!(reply["data"].is_object(), "{request}: {reply}");
                    }
                    calls_ref.fetch_add(1, Ordering::SeqCst);
                }
            });
            std::thread::sleep(Duration::from_millis(600));
            stop_ref.store(true, Ordering::SeqCst);
        });

        assert!(polls.load(Ordering::SeqCst) > 0, "pollers ran");
        assert!(calls.load(Ordering::SeqCst) > 0, "the command lane ran");
        assert!(
            cancelled.load(Ordering::SeqCst) > 0,
            "at least one read was cancelled (stale on arrival or abandoned in flight)"
        );

        // Every other thread has been joined: closing now is allowed and must not hang.
        let closing = Instant::now();
        drop(worker);
        assert!(closing.elapsed() < Duration::from_secs(10));
        assert!(
            !CANCEL.lock().unwrap().contains_key(&id),
            "close removes the cancel channel"
        );
        // A late cancel for a closed worker is a harmless no-op.
        ftw_cancel(id, 10_000);
    }

    #[test]
    fn the_crate_exports_exactly_the_documented_c_symbols() {
        let source = include_str!("lib.rs");
        let exported: Vec<&str> = source
            .lines()
            .filter(|line| line.contains("extern \"C\" fn ftw_"))
            .filter_map(|line| line.split("fn ").nth(1))
            .filter_map(|rest| rest.split('(').next())
            .collect();
        assert_eq!(
            exported,
            [
                "ftw_open",
                "ftw_cancel",
                "ftw_call",
                "ftw_poll_events",
                "ftw_free",
                "ftw_close"
            ]
        );
        assert!(source.contains("const _: Option<&str> = option_env!(\"FUSHI_WORKTREE_ROOT\");"));
    }
}
