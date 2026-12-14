//! Fushi native Twitch client: one thin C ABI over a Rust core that owns all state.
//!
//! Exports (all wrapped in `catch_unwind`, none unwinds across the boundary):
//!
//! * `ftw_open() -> *mut Worker`
//! * `ftw_call(worker, json) -> *mut c_char`: one command, one JSON envelope back.
//! * `ftw_poll_events(worker, max_events) -> *mut c_char`: drains the chat/health hub. Safe to
//!   call from another thread than `ftw_call`; the caller must stop polling before
//!   `ftw_close`.
//! * `ftw_cancel(id, generation)`: the only function that may be called without the worker.
//! * `ftw_free(ptr)`: frees any string returned above; null is a no-op.
//! * `ftw_close(worker)`
//!
//! Envelope: `{"data": ...}` or `{"error": code, "message"?, "status"?, "retryAfterMs"?}`. Whenever
//! credentials were created, rotated or cleared during the call the envelope also carries
//! `"auth": <record>` or `"auth": null`; the Dart side persists it in its vault. Tokens and the
//! PKCE verifier never leave Rust any other way.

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
use net::{Fetcher, ReqwestFetcher, parse_url};
use resolver::{ACCEPT_HEADER, ResolveRequest, ResolverHub, fetch_text};
use serde_json::{Value, json};
use std::collections::HashMap;
use std::ffi::{CStr, CString, c_char};
use std::panic::{AssertUnwindSafe, catch_unwind};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, LazyLock, Mutex};
use std::time::Duration;
use tokio::sync::watch;
use util::{get_bool, get_str, get_str_list, get_u64, mono_ms};

pub const ABI_VERSION: u64 = 1;
const MAX_REQUEST_BYTES: usize = 8 * 1024 * 1024;
const CLOSE_GRACE: Duration = Duration::from_secs(2);

static NEXT_WORKER: AtomicU64 = AtomicU64::new(1);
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
    runtime: Option<tokio::runtime::Runtime>,
    core: Core,
    cancel: watch::Receiver<u64>,
}

// `ftw_poll_events` runs on another thread than `ftw_call` against the same `&Worker`.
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
            runtime: Some(runtime),
            core,
            cancel,
        })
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
        if let Ok(mut map) = CANCEL.lock() {
            map.remove(&self.id);
        }
        self.core.chat.shutdown();
        self.core.resolvers.shutdown();
        if let Some(runtime) = self.runtime.take() {
            runtime.shutdown_timeout(CLOSE_GRACE);
        }
    }
}

fn into_c(value: &Value) -> *mut c_char {
    // serde_json escapes NUL, so the conversion cannot fail for its output.
    CString::new(value.to_string()).map_or(std::ptr::null_mut(), CString::into_raw)
}

#[unsafe(no_mangle)]
pub extern "C" fn ftw_open() -> *mut Worker {
    catch_unwind(Worker::new)
        .ok()
        .and_then(Result::ok)
        .map_or(std::ptr::null_mut(), |worker| {
            Box::into_raw(Box::new(worker))
        })
}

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

/// # Safety
/// `worker` comes from `ftw_open` and is not closed concurrently; `input` is a valid
/// NUL-terminated string.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn ftw_call(worker: *const Worker, input: *const c_char) -> *mut c_char {
    let envelope = catch_unwind(AssertUnwindSafe(|| {
        if worker.is_null() || input.is_null() {
            return TwError::new(code::INVALID_REQUEST).to_json();
        }
        let worker = unsafe { &*worker };
        let bytes = unsafe { CStr::from_ptr(input) }.to_bytes();
        worker.run(bytes)
    }))
    .unwrap_or_else(|_| TwError::new(code::INTERNAL).to_json());
    into_c(&envelope)
}

/// # Safety
/// `worker` comes from `ftw_open`. The caller stops polling before `ftw_close`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn ftw_poll_events(worker: *const Worker, max_events: u32) -> *mut c_char {
    catch_unwind(AssertUnwindSafe(|| {
        if worker.is_null() {
            return std::ptr::null_mut();
        }
        let worker = unsafe { &*worker };
        into_c(&worker.poll(max_events))
    }))
    .unwrap_or(std::ptr::null_mut())
}

/// # Safety
/// `value` is null or a pointer returned by `ftw_call` / `ftw_poll_events`, freed once.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn ftw_free(value: *mut c_char) {
    if value.is_null() {
        return;
    }
    let _ = catch_unwind(AssertUnwindSafe(|| unsafe {
        drop(CString::from_raw(value))
    }));
}

/// # Safety
/// `worker` comes from `ftw_open`, has no call or poll in flight and is not used afterwards.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn ftw_close(worker: *mut Worker) {
    if worker.is_null() {
        return;
    }
    let _ = catch_unwind(AssertUnwindSafe(|| unsafe { drop(Box::from_raw(worker)) }));
}

#[cfg(test)]
mod tests {
    use super::*;

    const MASTER: &str = "#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=8000000,RESOLUTION=1920x1080,CODECS=\"avc1.64002A,mp4a.40.2\",VIDEO=\"chunked\",FRAME-RATE=60.000\nhttps://cdn.example/1080.m3u8\n";

    struct Handle(*mut Worker);

    // The ABI allows `ftw_poll_events` and `ftw_cancel` from other threads than `ftw_call`
    // against the same worker; only `ftw_close` needs every other call to have returned.
    unsafe impl Send for Handle {}
    unsafe impl Sync for Handle {}

    impl Handle {
        fn open() -> Self {
            let worker = ftw_open();
            assert!(!worker.is_null());
            Self(worker)
        }

        fn raw(&self, text: &str) -> Value {
            let input = CString::new(text).unwrap();
            let output = unsafe { ftw_call(self.0, input.as_ptr()) };
            assert!(!output.is_null());
            let parsed =
                serde_json::from_str(unsafe { CStr::from_ptr(output) }.to_str().unwrap()).unwrap();
            unsafe { ftw_free(output) };
            parsed
        }

        fn call(&self, request: Value) -> Value {
            self.raw(&request.to_string())
        }

        fn poll(&self, max: u32) -> Value {
            let output = unsafe { ftw_poll_events(self.0, max) };
            assert!(!output.is_null());
            let parsed =
                serde_json::from_str(unsafe { CStr::from_ptr(output) }.to_str().unwrap()).unwrap();
            unsafe { ftw_free(output) };
            parsed
        }
    }

    impl Drop for Handle {
        fn drop(&mut self) {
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
        unsafe {
            ftw_free(std::ptr::null_mut());
            ftw_close(std::ptr::null_mut());
            let reply = ftw_call(std::ptr::null(), std::ptr::null());
            assert!(!reply.is_null());
            let text = CStr::from_ptr(reply).to_str().unwrap().to_string();
            ftw_free(reply);
            assert!(text.contains("invalid_request"));
            assert!(ftw_poll_events(std::ptr::null(), 8).is_null());
        }
        ftw_cancel(u64::MAX, 3);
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
        use std::time::Instant;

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
