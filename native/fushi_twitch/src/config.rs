//! Runtime configuration and the shared HTTP context.
//!
//! Defaults point at the official Twitch endpoints. Every base URL can be replaced for
//! deterministic localhost tests, but plain `http`/`ws` is accepted only for loopback
//! hosts and only after `allowLocalOverrides` is set explicitly.

use crate::emotes::{DEFAULT_BTTV_BASE_URL, DEFAULT_FFZ_BASE_URL, DEFAULT_SEVENTV_BASE_URL};
use crate::error::{TwError, TwResult, code};
use crate::gql::{DEFAULT_GQL_URL, DEFAULT_USHER_BASE_URL};
use crate::net::{parse_url, redirect_allowed};
use crate::util::{get_bool, get_str, get_u64};
use serde_json::Value;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Once, RwLock};
use std::time::Duration;

/// Hard cap for every Helix / OAuth response body.
pub const MAX_BODY_BYTES: usize = 8 * 1024 * 1024;
/// Hard cap for playlists and resolver responses.
pub const MAX_PLAYLIST_BYTES: usize = 2 * 1024 * 1024;

pub const DEFAULT_OAUTH_BASE_URL: &str = "https://id.twitch.tv/oauth2";
pub const DEFAULT_HELIX_BASE_URL: &str = "https://api.twitch.tv/helix";
pub const DEFAULT_EVENTSUB_WS_URL: &str = "wss://eventsub.wss.twitch.tv/ws";

#[derive(Debug, Clone)]
pub struct Config {
    pub client_id: String,
    pub oauth_base_url: String,
    pub helix_base_url: String,
    pub eventsub_ws_url: String,
    /// Where the direct playback module sends its requests (see `gql.rs`). The defaults
    /// are named there, never here; a base only differs for the loopback test servers.
    pub gql_url: String,
    pub usher_base_url: String,
    /// The public emote APIs (see `emotes.rs`).
    pub seventv_base_url: String,
    pub bttv_base_url: String,
    pub ffz_base_url: String,
    pub allow_local_overrides: bool,
    pub connect_timeout_ms: u64,
    pub request_timeout_ms: u64,
    pub max_retries: u32,
    pub retry_base_ms: u64,
    pub retry_cap_ms: u64,
    pub rate_limit_max_wait_ms: u64,
    pub device_poll_min_ms: u64,
    pub chat_queue_capacity: usize,
    pub chat_retained_capacity: usize,
    pub batch_window_ms: u64,
    pub direct_playback_enabled: bool,
}

impl Default for Config {
    fn default() -> Self {
        Self {
            client_id: String::new(),
            oauth_base_url: DEFAULT_OAUTH_BASE_URL.to_string(),
            helix_base_url: DEFAULT_HELIX_BASE_URL.to_string(),
            eventsub_ws_url: DEFAULT_EVENTSUB_WS_URL.to_string(),
            gql_url: DEFAULT_GQL_URL.to_string(),
            usher_base_url: DEFAULT_USHER_BASE_URL.to_string(),
            seventv_base_url: DEFAULT_SEVENTV_BASE_URL.to_string(),
            bttv_base_url: DEFAULT_BTTV_BASE_URL.to_string(),
            ffz_base_url: DEFAULT_FFZ_BASE_URL.to_string(),
            allow_local_overrides: false,
            connect_timeout_ms: 8_000,
            request_timeout_ms: 20_000,
            max_retries: 3,
            retry_base_ms: 400,
            retry_cap_ms: 8_000,
            rate_limit_max_wait_ms: 10_000,
            device_poll_min_ms: 1_000,
            chat_queue_capacity: 2_048,
            chat_retained_capacity: 1_024,
            batch_window_ms: 33,
            direct_playback_enabled: false,
        }
    }
}

fn bounded(req: &Value, key: &str, min: u64, max: u64, current: u64) -> TwResult<u64> {
    match get_u64(req, key) {
        Some(value) if (min..=max).contains(&value) => Ok(value),
        Some(_) => Err(TwError::with_message(
            code::INVALID_REQUEST,
            &format!("{key} is out of range"),
        )),
        None => Ok(current),
    }
}

fn normalized_base(raw: &str, allow_local: bool, websocket: bool) -> TwResult<String> {
    let url = parse_url(raw, allow_local, websocket)?;
    Ok(url.as_str().trim_end_matches('/').to_string())
}

impl Config {
    /// Applies a partial update (camelCase keys). Nothing is changed when validation fails.
    pub fn apply(&mut self, patch: &Value) -> TwResult<()> {
        let mut next = self.clone();
        if let Some(allow) = get_bool(patch, "allowLocalOverrides") {
            next.allow_local_overrides = allow;
        }
        let allow = next.allow_local_overrides;
        if let Some(id) = get_str(patch, "clientId") {
            if id.len() > 128 || !id.bytes().all(|b| b.is_ascii_alphanumeric()) {
                return Err(TwError::with_message(
                    code::INVALID_REQUEST,
                    "clientId must be alphanumeric",
                ));
            }
            next.client_id = id;
        }
        if let Some(url) = get_str(patch, "oauthBaseUrl") {
            next.oauth_base_url = normalized_base(&url, allow, false)?;
        }
        if let Some(url) = get_str(patch, "helixBaseUrl") {
            next.helix_base_url = normalized_base(&url, allow, false)?;
        }
        if let Some(url) = get_str(patch, "eventsubUrl") {
            next.eventsub_ws_url = normalized_base(&url, allow, true)?;
        }
        if let Some(url) = get_str(patch, "gqlUrl") {
            next.gql_url = normalized_base(&url, allow, false)?;
        }
        if let Some(url) = get_str(patch, "usherBaseUrl") {
            next.usher_base_url = normalized_base(&url, allow, false)?;
        }
        if let Some(url) = get_str(patch, "7tvBaseUrl") {
            next.seventv_base_url = normalized_base(&url, allow, false)?;
        }
        if let Some(url) = get_str(patch, "bttvBaseUrl") {
            next.bttv_base_url = normalized_base(&url, allow, false)?;
        }
        if let Some(url) = get_str(patch, "ffzBaseUrl") {
            next.ffz_base_url = normalized_base(&url, allow, false)?;
        }
        if !allow {
            // Turning the override off must not leave a plain-http endpoint behind.
            for (current, websocket) in [
                (&next.oauth_base_url, false),
                (&next.helix_base_url, false),
                (&next.eventsub_ws_url, true),
                (&next.gql_url, false),
                (&next.usher_base_url, false),
                (&next.seventv_base_url, false),
                (&next.bttv_base_url, false),
                (&next.ffz_base_url, false),
            ] {
                parse_url(current, false, websocket)?;
            }
        }
        next.connect_timeout_ms = bounded(
            patch,
            "connectTimeoutMs",
            200,
            60_000,
            next.connect_timeout_ms,
        )?;
        next.request_timeout_ms = bounded(
            patch,
            "requestTimeoutMs",
            500,
            120_000,
            next.request_timeout_ms,
        )?;
        next.max_retries = bounded(patch, "maxRetries", 0, 6, u64::from(next.max_retries))? as u32;
        next.retry_base_ms = bounded(patch, "retryBaseMs", 1, 30_000, next.retry_base_ms)?;
        next.retry_cap_ms = bounded(patch, "retryCapMs", 1, 120_000, next.retry_cap_ms)?;
        next.rate_limit_max_wait_ms = bounded(
            patch,
            "rateLimitMaxWaitMs",
            0,
            120_000,
            next.rate_limit_max_wait_ms,
        )?;
        next.device_poll_min_ms =
            bounded(patch, "deviceMinPollMs", 0, 60_000, next.device_poll_min_ms)?;
        next.chat_queue_capacity = bounded(
            patch,
            "queueCapacity",
            16,
            65_536,
            next.chat_queue_capacity as u64,
        )? as usize;
        next.chat_retained_capacity = bounded(
            patch,
            "retainedCapacity",
            16,
            65_536,
            next.chat_retained_capacity as u64,
        )? as usize;
        next.batch_window_ms = bounded(patch, "batchWindowMs", 16, 50, next.batch_window_ms)?;
        if let Some(enabled) = get_bool(patch, "directPlaybackEnabled") {
            next.direct_playback_enabled = enabled;
        }
        *self = next;
        Ok(())
    }
}

/// Everything a request needs, cheap to clone.
#[derive(Clone)]
pub struct Ctx {
    pub http: reqwest::Client,
    pub cfg: Arc<Config>,
}

impl Ctx {
    pub fn allow_local(&self) -> bool {
        self.cfg.allow_local_overrides
    }

    pub fn client_id(&self) -> TwResult<&str> {
        if self.cfg.client_id.is_empty() {
            Err(TwError::with_message(
                code::NOT_CONFIGURED,
                "a Twitch client id has not been configured",
            ))
        } else {
            Ok(&self.cfg.client_id)
        }
    }
}

fn install_crypto_provider() {
    static ONCE: Once = Once::new();
    ONCE.call_once(|| {
        // Pin the provider so `wss://` never depends on feature unification. An already
        // installed provider is fine.
        //
        // `ring` is pinned on purpose: the default `aws-lc-rs` backend needs CMake and a C
        // toolchain for every cross-compilation target and bloats the cdylib. The pinned rustls
        // reports this call as deprecated (clippy `-D warnings` fails on it), so the lint is
        // silenced here, and only here.
        #[allow(deprecated)]
        let _ = rustls::crypto::ring::default_provider().install_default();
    });
}

pub fn build_client(cfg: &Config, allow_local: Arc<AtomicBool>) -> TwResult<reqwest::Client> {
    reqwest::Client::builder()
        .use_rustls_tls()
        .user_agent(concat!("fushi_twitch/", env!("CARGO_PKG_VERSION")))
        .connect_timeout(Duration::from_millis(cfg.connect_timeout_ms))
        .timeout(Duration::from_millis(cfg.request_timeout_ms))
        .pool_idle_timeout(Duration::from_secs(30))
        .gzip(true)
        .redirect(reqwest::redirect::Policy::custom(move |attempt| {
            if attempt.previous().len() >= 3 {
                attempt.error("too many redirects")
            } else if redirect_allowed(
                attempt.previous().last(),
                attempt.url(),
                allow_local.load(Ordering::Relaxed),
            ) {
                attempt.follow()
            } else {
                attempt.error("redirect target not allowed")
            }
        }))
        .build()
        .map_err(|_| TwError::with_message(code::INTERNAL, "http client could not be built"))
}

/// Shared by the command lane and every background task.
pub struct Shared {
    http: RwLock<reqwest::Client>,
    cfg: RwLock<Arc<Config>>,
    allow_local: Arc<AtomicBool>,
}

impl Shared {
    pub fn new() -> TwResult<Arc<Self>> {
        install_crypto_provider();
        let cfg = Config::default();
        let allow_local = Arc::new(AtomicBool::new(false));
        let client = build_client(&cfg, allow_local.clone())?;
        Ok(Arc::new(Self {
            http: RwLock::new(client),
            cfg: RwLock::new(Arc::new(cfg)),
            allow_local,
        }))
    }

    pub fn ctx(&self) -> Ctx {
        Ctx {
            http: self.http.read().unwrap_or_else(|e| e.into_inner()).clone(),
            cfg: self.cfg.read().unwrap_or_else(|e| e.into_inner()).clone(),
        }
    }

    pub fn configure(&self, patch: &Value) -> TwResult<Arc<Config>> {
        let mut next = (*self.ctx().cfg).clone();
        next.apply(patch)?;
        self.allow_local
            .store(next.allow_local_overrides, Ordering::Relaxed);
        let client = build_client(&next, self.allow_local.clone())?;
        let next = Arc::new(next);
        *self.http.write().unwrap_or_else(|e| e.into_inner()) = client;
        *self.cfg.write().unwrap_or_else(|e| e.into_inner()) = next.clone();
        Ok(next)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn defaults_point_at_official_twitch_endpoints() {
        let cfg = Config::default();
        assert_eq!(cfg.oauth_base_url, "https://id.twitch.tv/oauth2");
        assert_eq!(cfg.helix_base_url, "https://api.twitch.tv/helix");
        assert_eq!(cfg.eventsub_ws_url, "wss://eventsub.wss.twitch.tv/ws");
        assert_eq!(cfg.gql_url, DEFAULT_GQL_URL);
        assert_eq!(cfg.usher_base_url, DEFAULT_USHER_BASE_URL);
        assert_eq!(cfg.seventv_base_url, "https://7tv.io/v3");
        assert_eq!(cfg.bttv_base_url, "https://api.betterttv.net/3");
        assert_eq!(cfg.ffz_base_url, "https://api.frankerfacez.com/v1");
        assert!(
            DEFAULT_GQL_URL.starts_with("https://")
                && DEFAULT_USHER_BASE_URL.starts_with("https://")
        );
        assert!(
            !cfg.direct_playback_enabled,
            "direct playback stays closed until the host opens it"
        );
        assert!(!cfg.allow_local_overrides);
        assert_eq!(cfg.batch_window_ms, 33);
        assert!(cfg.client_id.is_empty());
    }

    #[test]
    fn plain_http_requires_the_explicit_local_override() {
        let mut cfg = Config::default();
        let patch = json!({"helixBaseUrl": "http://127.0.0.1:9/helix"});
        assert_eq!(cfg.apply(&patch).unwrap_err().code, code::INSECURE_URL);
        assert_eq!(cfg.helix_base_url, DEFAULT_HELIX_BASE_URL);
        for plain in [
            json!({"gqlUrl": "http://127.0.0.1:9/x"}),
            json!({"usherBaseUrl": "http://127.0.0.1:9/x"}),
            json!({"7tvBaseUrl": "http://127.0.0.1:9/x"}),
            json!({"bttvBaseUrl": "http://127.0.0.1:9/x"}),
            json!({"ffzBaseUrl": "http://127.0.0.1:9/x"}),
        ] {
            assert_eq!(
                cfg.apply(&plain).unwrap_err().code,
                code::INSECURE_URL,
                "{plain} needs the explicit local override too"
            );
        }
        let patch = json!({
            "allowLocalOverrides": true,
            "helixBaseUrl": "http://127.0.0.1:9/helix/",
            "oauthBaseUrl": "http://localhost:9/oauth2",
            "eventsubUrl": "ws://127.0.0.1:9/ws",
            "gqlUrl": "http://127.0.0.1:9/gql",
            "usherBaseUrl": "http://localhost:9/usher/",
        });
        cfg.apply(&patch).unwrap();
        assert_eq!(cfg.helix_base_url, "http://127.0.0.1:9/helix");
        assert_eq!(cfg.eventsub_ws_url, "ws://127.0.0.1:9/ws");
        assert_eq!(cfg.gql_url, "http://127.0.0.1:9/gql");
        assert_eq!(cfg.usher_base_url, "http://localhost:9/usher");
        // A remote plain-http host stays rejected even with the override.
        let remote = json!({"helixBaseUrl": "http://example.com/helix"});
        assert_eq!(cfg.apply(&remote).unwrap_err().code, code::INSECURE_URL);
        // Disabling the override while a local endpoint is configured is refused.
        let off = json!({"allowLocalOverrides": false});
        assert_eq!(cfg.apply(&off).unwrap_err().code, code::INSECURE_URL);
        assert!(cfg.allow_local_overrides);
    }

    #[test]
    fn numeric_options_are_range_checked_atomically() {
        let mut cfg = Config::default();
        let bad = json!({"maxRetries": 2, "batchWindowMs": 5});
        assert_eq!(cfg.apply(&bad).unwrap_err().code, code::INVALID_REQUEST);
        assert_eq!(
            cfg.max_retries, 3,
            "a failed patch must not be partially applied"
        );
        let good = json!({"maxRetries": 1, "batchWindowMs": 16, "queueCapacity": 64, "clientId": "abc123"});
        cfg.apply(&good).unwrap();
        assert_eq!(
            (
                cfg.max_retries,
                cfg.batch_window_ms,
                cfg.chat_queue_capacity
            ),
            (1, 16, 64)
        );
        assert_eq!(cfg.client_id, "abc123");
        assert!(cfg.apply(&json!({"clientId": "has space"})).is_err());
        assert!(cfg.apply(&json!({"batchWindowMs": 51})).is_err());
    }

    #[test]
    fn client_id_is_required_for_requests() {
        let shared = Shared::new().unwrap();
        assert_eq!(
            shared.ctx().client_id().unwrap_err().code,
            code::NOT_CONFIGURED
        );
        shared.configure(&json!({"clientId": "abc"})).unwrap();
        assert_eq!(shared.ctx().client_id().unwrap(), "abc");
    }
}
