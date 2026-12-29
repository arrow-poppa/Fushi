//! Public-client Twitch OAuth: device code flow, PKCE authorization code exchange, token
//! refresh, validation and revocation.
//!
//! * No client secret and no third-party credential exists anywhere in this crate.
//! * Tokens and the PKCE verifier never leave Rust except as the opaque credential record
//!   that Dart persists in its vault (`take_dirty` / `export_record`).
//! * Twitch rotates the refresh token of a public client on every refresh. The refresh runs
//!   in a detached task so a cancelled caller cannot drop a rotated token, and the new record
//!   is surfaced through the dirty flag.
//! * Error messages are sanitized; tokens, codes and cookies are never formatted into them.

use crate::config::Ctx;
use crate::error::{TwError, TwResult, code, malformed};
use crate::net::{join_base, map_reqwest_error, parse_json_body, read_limited, status_error};
use crate::notifier::EventNotifier;
use crate::util::{ct_eq, lock, now_ms, random_bytes};
use crate::web_session::{Dropped, WebSession, not_signed_in};
use base64::Engine;
use base64::engine::general_purpose::URL_SAFE_NO_PAD;
use serde_json::{Value, json};
use sha2::{Digest, Sha256};
use std::fmt;
use std::sync::{Arc, Mutex, OnceLock};
use url::Url;

const OAUTH_BODY_LIMIT: usize = 256 * 1024;
const REFRESH_SKEW_MS: u64 = 60_000;
const PKCE_TTL_MS: u64 = 10 * 60_000;
const DEVICE_GRANT: &str = "urn:ietf:params:oauth:grant-type:device_code";
const RECORD_VERSION: u64 = 1;

/// A secret string whose `Debug` output is redacted.
#[derive(Clone)]
pub struct Secret(String);

impl Secret {
    pub fn new(value: impl Into<String>) -> Self {
        Self(value.into())
    }

    pub fn expose(&self) -> &str {
        &self.0
    }
}

impl fmt::Debug for Secret {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str("Secret(***)")
    }
}

#[derive(Debug, Clone, Default)]
struct Session {
    access: Option<Secret>,
    refresh: Option<Secret>,
    expires_at_ms: u64,
    user_id: String,
    login: String,
    scopes: Vec<String>,
    client_id: String,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
enum Dirty {
    #[default]
    Clean,
    Updated,
    Cleared,
}

#[derive(Debug)]
struct DeviceFlow {
    device_code: Secret,
    scopes: Vec<String>,
    interval_ms: u64,
    expires_at_ms: u64,
}

#[derive(Debug)]
struct PkceFlow {
    verifier: Secret,
    state: String,
    redirect_uri: String,
    created_ms: u64,
}

#[derive(Default)]
struct Inner {
    session: Session,
    device: Option<DeviceFlow>,
    pkce: Option<PkceFlow>,
    dirty: Dirty,
    /// The twitch.tv web session the user opted into (`web_session.rs`).
    web: Option<WebSession>,
    /// Why the last web session was dropped, until the host was told.
    web_dropped: Option<Dropped>,
}

impl Inner {
    fn drop_web(&mut self, why: Dropped) {
        if self.web.take().is_some() {
            self.web_dropped = Some(why);
        }
    }

    /// A web session never outlives the account it was linked for.
    fn drop_foreign_web(&mut self) {
        let user_id = &self.session.user_id;
        let foreign =
            !user_id.is_empty() && self.web.as_ref().is_some_and(|web| web.user_id != *user_id);
        if foreign {
            self.drop_web(Dropped::AccountChanged);
        }
    }
}

pub struct AuthManager {
    inner: Mutex<Inner>,
    /// Serializes refreshes: refresh tokens of public clients are single use.
    gate: tokio::sync::Mutex<()>,
    /// The wakeup gate of the `DartPort` event transport, set once by the worker. A credential
    /// change must reach the Dart vault even when no chat event follows it.
    notifier: OnceLock<Arc<EventNotifier>>,
}

/// Outcome of one device-code token poll.
#[derive(Debug, PartialEq)]
pub enum DevicePoll {
    Authorized(Value),
    Pending,
    SlowDown,
    Denied,
    Expired,
    Failed(TwError),
}

/// Classifies a `POST /token` answer for the device grant. Twitch reports the pending state
/// as `{"status":400,"message":"authorization_pending"}`; RFC 8628 style `error` fields are
/// accepted as well.
pub fn classify_device_poll(status: u16, body: &Value) -> DevicePoll {
    if status == 200 && body.get("access_token").and_then(Value::as_str).is_some() {
        return DevicePoll::Authorized(body.clone());
    }
    let text = ["message", "error", "error_description"]
        .iter()
        .filter_map(|key| body.get(*key).and_then(Value::as_str))
        .collect::<Vec<_>>()
        .join(" ")
        .to_ascii_lowercase();
    if text.contains("authorization_pending") {
        DevicePoll::Pending
    } else if text.contains("slow_down") {
        DevicePoll::SlowDown
    } else if text.contains("access_denied") || text.contains("denied") {
        DevicePoll::Denied
    } else if text.contains("expired")
        || text.contains("invalid device code")
        || text.contains("invalid_device_code")
    {
        DevicePoll::Expired
    } else {
        DevicePoll::Failed(status_error(status, body, None))
    }
}

pub fn scopes_from(value: &Value) -> Vec<String> {
    match value {
        Value::Array(rows) => rows
            .iter()
            .filter_map(Value::as_str)
            .map(str::to_string)
            .collect(),
        Value::String(text) => text.split_whitespace().map(str::to_string).collect(),
        _ => Vec::new(),
    }
}

pub fn pkce_challenge(verifier: &str) -> String {
    URL_SAFE_NO_PAD.encode(Sha256::digest(verifier.as_bytes()))
}

pub fn needs_refresh(now_ms: u64, expires_at_ms: u64, has_refresh: bool) -> bool {
    has_refresh && expires_at_ms != 0 && now_ms.saturating_add(REFRESH_SKEW_MS) >= expires_at_ms
}

pub fn build_authorize_url(
    base: &str,
    client_id: &str,
    redirect_uri: &str,
    scopes: &[String],
    state: &str,
    challenge: &str,
    force_verify: bool,
) -> TwResult<String> {
    let mut url = Url::parse(&join_base(base, "authorize"))
        .map_err(|_| TwError::with_message(code::INVALID_REQUEST, "invalid oauth base url"))?;
    {
        let mut query = url.query_pairs_mut();
        query
            .append_pair("client_id", client_id)
            .append_pair("redirect_uri", redirect_uri)
            .append_pair("response_type", "code")
            .append_pair("scope", &scopes.join(" "))
            .append_pair("state", state)
            .append_pair("code_challenge", challenge)
            .append_pair("code_challenge_method", "S256");
        if force_verify {
            query.append_pair("force_verify", "true");
        }
    }
    Ok(url.into())
}

fn oauth_url(ctx: &Ctx, endpoint: &str) -> TwResult<Url> {
    crate::net::parse_url(
        &join_base(&ctx.cfg.oauth_base_url, endpoint),
        ctx.allow_local(),
        false,
    )
}

async fn oauth_post(ctx: &Ctx, endpoint: &str, form: &[(&str, &str)]) -> TwResult<(u16, Value)> {
    let url = oauth_url(ctx, endpoint)?;
    let mut response = ctx
        .http
        .post(url)
        .form(form)
        .send()
        .await
        .map_err(|error| map_reqwest_error(&error))?;
    let status = response.status().as_u16();
    let bytes = read_limited(&mut response, OAUTH_BODY_LIMIT).await?;
    let body = parse_json_body(&bytes).unwrap_or(Value::Null);
    Ok((status, body))
}

impl AuthManager {
    pub fn new() -> Arc<Self> {
        Arc::new(Self {
            inner: Mutex::new(Inner::default()),
            gate: tokio::sync::Mutex::new(()),
            notifier: OnceLock::new(),
        })
    }

    /// Connects the manager to the wakeup gate. Only the first call has an effect (`false` when
    /// a notifier was attached before).
    pub fn attach_notifier(&self, notifier: Arc<EventNotifier>) -> bool {
        self.notifier.set(notifier).is_ok()
    }

    /// Announces a credential change. Always called **after** the `inner` guard was dropped:
    /// the gate's own mutex is a leaf and stays out from under this one.
    fn notify(&self) {
        if let Some(notifier) = self.notifier.get() {
            notifier.notify();
        }
    }

    /// True while a poll has a credential change to report. Unlike [`take_dirty`], it does not
    /// consume anything.
    ///
    /// [`take_dirty`]: Self::take_dirty
    pub fn has_dirty(&self) -> bool {
        lock(&self.inner).dirty != Dirty::Clean
    }

    pub fn status(&self) -> Value {
        let inner = lock(&self.inner);
        let session = &inner.session;
        json!({
            "authenticated": session.access.is_some(),
            "userId": session.user_id,
            "login": session.login,
            "scopes": session.scopes,
            "expiresAtMs": session.expires_at_ms,
        })
    }

    pub fn is_authenticated(&self) -> bool {
        lock(&self.inner).session.access.is_some()
    }

    pub fn user_id(&self) -> Option<String> {
        let inner = lock(&self.inner);
        if inner.session.access.is_some() && !inner.session.user_id.is_empty() {
            Some(inner.session.user_id.clone())
        } else {
            None
        }
    }

    pub fn has_scope(&self, scope: &str) -> bool {
        let inner = lock(&self.inner);
        inner.session.scopes.iter().any(|granted| granted == scope)
    }

    fn current_access(&self) -> Option<String> {
        lock(&self.inner)
            .session
            .access
            .as_ref()
            .map(|secret| secret.expose().to_string())
    }

    /// The opaque record Dart stores in its vault.
    pub fn export_record(&self) -> Option<Value> {
        let inner = lock(&self.inner);
        let session = &inner.session;
        let access = session.access.as_ref()?;
        Some(json!({
            "v": RECORD_VERSION,
            "clientId": session.client_id,
            "accessToken": access.expose(),
            "refreshToken": session.refresh.as_ref().map(Secret::expose),
            "expiresAtMs": session.expires_at_ms,
            "userId": session.user_id,
            "login": session.login,
            "scopes": session.scopes,
        }))
    }

    /// `None`: nothing changed. `Some(Null)`: credentials were cleared, wipe the vault.
    /// `Some(record)`: credentials changed (login or refresh), persist the record.
    pub fn take_dirty(&self) -> Option<Value> {
        let state = {
            let mut inner = lock(&self.inner);
            std::mem::take(&mut inner.dirty)
        };
        match state {
            Dirty::Clean => None,
            Dirty::Cleared => Some(Value::Null),
            Dirty::Updated => Some(self.export_record().unwrap_or(Value::Null)),
        }
    }

    /// Loads a vault record. Returns false for unusable records and records written for a
    /// different client id.
    pub fn import_record(&self, record: &Value, client_id: &str) -> bool {
        let parsed = match record {
            Value::String(text) => serde_json::from_str::<Value>(text).ok(),
            other => Some(other.clone()),
        };
        let Some(record) = parsed else {
            return false;
        };
        if record.get("v").and_then(Value::as_u64) != Some(RECORD_VERSION) {
            return false;
        }
        if record.get("clientId").and_then(Value::as_str) != Some(client_id) {
            return false;
        }
        let Some(access) = record
            .get("accessToken")
            .and_then(Value::as_str)
            .filter(|token| !token.is_empty())
        else {
            return false;
        };
        let refresh = record
            .get("refreshToken")
            .and_then(Value::as_str)
            .filter(|token| !token.is_empty());
        let session = Session {
            access: Some(Secret::new(access)),
            refresh: refresh.map(Secret::new),
            expires_at_ms: record
                .get("expiresAtMs")
                .and_then(Value::as_u64)
                .unwrap_or(0),
            user_id: record
                .get("userId")
                .and_then(Value::as_str)
                .unwrap_or("")
                .to_string(),
            login: record
                .get("login")
                .and_then(Value::as_str)
                .unwrap_or("")
                .to_string(),
            scopes: record.get("scopes").map(scopes_from).unwrap_or_default(),
            client_id: client_id.to_string(),
        };
        let mut inner = lock(&self.inner);
        inner.session = session;
        inner.drop_foreign_web();
        true
    }

    /// The tokens of a refresh: the account stays the one it was.
    fn set_tokens(&self, body: &Value, client_id: &str, now: u64) -> TwResult<()> {
        self.store_tokens(body, client_id, now, false)
    }

    /// The tokens of a new sign-in. Whose they are is unknown until they are validated, so
    /// nothing of the previous account stays beside them.
    fn set_login_tokens(&self, body: &Value, client_id: &str, now: u64) -> TwResult<()> {
        self.store_tokens(body, client_id, now, true)
    }

    fn store_tokens(
        &self,
        body: &Value,
        client_id: &str,
        now: u64,
        new_login: bool,
    ) -> TwResult<()> {
        let access = body
            .get("access_token")
            .and_then(Value::as_str)
            .filter(|token| !token.is_empty())
            .ok_or_else(malformed)?;
        let refresh = body
            .get("refresh_token")
            .and_then(Value::as_str)
            .filter(|token| !token.is_empty());
        let expires_in = body.get("expires_in").and_then(Value::as_u64);
        let scopes = body.get("scope").map(scopes_from).unwrap_or_default();
        let mut inner = lock(&self.inner);
        if new_login {
            inner.session = Session::default();
        }
        {
            let session = &mut inner.session;
            session.access = Some(Secret::new(access));
            if let Some(refresh) = refresh {
                session.refresh = Some(Secret::new(refresh));
            }
            session.expires_at_ms = expires_in
                .map(|seconds| now.saturating_add(seconds.saturating_mul(1000)))
                .unwrap_or(0);
            session.client_id = client_id.to_string();
            if !scopes.is_empty() {
                session.scopes = scopes;
            }
        }
        inner.dirty = Dirty::Updated;
        drop(inner);
        self.notify();
        Ok(())
    }

    fn clear_session(&self) {
        let mut inner = lock(&self.inner);
        inner.session = Session::default();
        inner.device = None;
        inner.pkce = None;
        inner.drop_web(Dropped::AccountChanged);
        inner.dirty = Dirty::Cleared;
        drop(inner);
        self.notify();
    }

    // -------------------------------------------------------------------- web session

    /// The web session token, only while the account it was linked for is the signed-in one.
    pub(crate) fn web_session_token(&self) -> Option<Secret> {
        let inner = lock(&self.inner);
        let web = inner.web.as_ref()?;
        (inner.session.access.is_some() && inner.session.user_id == web.user_id)
            .then(|| web.token.clone())
    }

    /// Keeps `web` for the signed-in account, and refuses it when there is none or when it
    /// belongs to another one.
    pub(crate) fn keep_web_session(&self, web: WebSession) -> TwResult<()> {
        let mut inner = lock(&self.inner);
        if inner.session.access.is_none() || inner.session.user_id.is_empty() {
            return Err(not_signed_in());
        }
        if inner.session.user_id != web.user_id {
            return Err(TwError::with_message(
                code::ACCOUNT_MISMATCH,
                "that is not the account signed in to Fushi",
            ));
        }
        inner.web = Some(web);
        inner.web_dropped = None;
        Ok(())
    }

    /// Lets go of the web session because the user switched it off.
    pub(crate) fn remove_web_session(&self) {
        lock(&self.inner).drop_web(Dropped::Removed);
    }

    /// Lets go of the web session Twitch refused, unless another one replaced it meanwhile.
    pub(crate) fn reject_web_session(&self, refused: &Secret) {
        let mut inner = lock(&self.inner);
        let held = inner
            .web
            .as_ref()
            .is_some_and(|web| web.token.expose() == refused.expose());
        if held {
            inner.drop_web(Dropped::Rejected);
        }
    }

    /// Why a web session was dropped since the last call, if one was.
    pub(crate) fn take_web_dropped(&self) -> Option<Dropped> {
        lock(&self.inner).web_dropped.take()
    }

    // ---------------------------------------------------------------- device code flow

    pub async fn device_start(&self, ctx: &Ctx, scopes: &[String]) -> TwResult<Value> {
        let client_id = ctx.client_id()?.to_string();
        let scope_text = scopes.join(" ");
        let (status, body) = oauth_post(
            ctx,
            "device",
            &[
                ("client_id", client_id.as_str()),
                ("scopes", scope_text.as_str()),
            ],
        )
        .await?;
        if status != 200 {
            return Err(status_error(status, &body, None));
        }
        let text = |key: &str| {
            body.get(key)
                .and_then(Value::as_str)
                .filter(|value| !value.is_empty())
                .map(str::to_string)
        };
        let device_code = text("device_code").ok_or_else(malformed)?;
        let user_code = text("user_code").ok_or_else(malformed)?;
        let verification_uri = text("verification_uri").ok_or_else(malformed)?;
        Url::parse(&verification_uri).map_err(|_| malformed())?;
        let expires_in = body
            .get("expires_in")
            .and_then(Value::as_u64)
            .unwrap_or(1800);
        let server_interval = body.get("interval").and_then(Value::as_u64).unwrap_or(5);
        let interval_ms = server_interval
            .saturating_mul(1000)
            .max(ctx.cfg.device_poll_min_ms);
        let expires_at_ms = now_ms().saturating_add(expires_in.saturating_mul(1000));
        lock(&self.inner).device = Some(DeviceFlow {
            device_code: Secret::new(device_code),
            scopes: scopes.to_vec(),
            interval_ms,
            expires_at_ms,
        });
        Ok(json!({
            "userCode": user_code,
            "verificationUri": verification_uri,
            "expiresInSeconds": expires_in,
            "expiresAtMs": expires_at_ms,
            "intervalMs": interval_ms,
        }))
    }

    pub async fn device_poll(&self, ctx: &Ctx) -> TwResult<Value> {
        let client_id = ctx.client_id()?.to_string();
        let (device_code, scope_text, interval_ms, expires_at_ms) = {
            let inner = lock(&self.inner);
            match &inner.device {
                Some(flow) => (
                    flow.device_code.expose().to_string(),
                    flow.scopes.join(" "),
                    flow.interval_ms,
                    flow.expires_at_ms,
                ),
                None => return Err(TwError::new(code::NO_PENDING_FLOW)),
            }
        };
        if now_ms() >= expires_at_ms {
            lock(&self.inner).device = None;
            return Ok(json!({"status": "expired"}));
        }
        let (status, body) = oauth_post(
            ctx,
            "token",
            &[
                ("client_id", client_id.as_str()),
                ("scopes", scope_text.as_str()),
                ("device_code", device_code.as_str()),
                ("grant_type", DEVICE_GRANT),
            ],
        )
        .await?;
        match classify_device_poll(status, &body) {
            DevicePoll::Authorized(tokens) => {
                lock(&self.inner).device = None;
                let auth = self.finish_login(ctx, &tokens).await?;
                Ok(json!({"status": "authorized", "auth": auth}))
            }
            DevicePoll::Pending => Ok(json!({"status": "pending", "intervalMs": interval_ms})),
            DevicePoll::SlowDown => {
                let next = interval_ms.saturating_add(5_000);
                if let Some(flow) = lock(&self.inner).device.as_mut() {
                    flow.interval_ms = next;
                }
                Ok(json!({"status": "slow_down", "intervalMs": next}))
            }
            DevicePoll::Denied => {
                lock(&self.inner).device = None;
                Ok(json!({"status": "denied"}))
            }
            DevicePoll::Expired => {
                lock(&self.inner).device = None;
                Ok(json!({"status": "expired"}))
            }
            DevicePoll::Failed(error) => Err(error),
        }
    }

    // ------------------------------------------------------------------------- PKCE

    pub fn pkce_begin(
        &self,
        ctx: &Ctx,
        redirect_uri: &str,
        scopes: &[String],
        force_verify: bool,
    ) -> TwResult<Value> {
        let client_id = ctx.client_id()?.to_string();
        Url::parse(redirect_uri)
            .map_err(|_| TwError::with_message(code::INVALID_REQUEST, "invalid redirect uri"))?;
        let verifier = URL_SAFE_NO_PAD.encode(random_bytes::<64>());
        let challenge = pkce_challenge(&verifier);
        let state = URL_SAFE_NO_PAD.encode(random_bytes::<24>());
        let url = build_authorize_url(
            &ctx.cfg.oauth_base_url,
            &client_id,
            redirect_uri,
            scopes,
            &state,
            &challenge,
            force_verify,
        )?;
        lock(&self.inner).pkce = Some(PkceFlow {
            verifier: Secret::new(verifier),
            state: state.clone(),
            redirect_uri: redirect_uri.to_string(),
            created_ms: now_ms(),
        });
        Ok(json!({"authorizeUrl": url, "state": state}))
    }

    pub async fn pkce_exchange(&self, ctx: &Ctx, auth_code: &str, state: &str) -> TwResult<Value> {
        let client_id = ctx.client_id()?.to_string();
        // The flow is single use: a wrong state or a failed exchange consumes it.
        let flow = lock(&self.inner)
            .pkce
            .take()
            .ok_or_else(|| TwError::new(code::NO_PENDING_FLOW))?;
        if !ct_eq(&flow.state, state) {
            return Err(TwError::new(code::STATE_MISMATCH));
        }
        if now_ms().saturating_sub(flow.created_ms) > PKCE_TTL_MS {
            return Err(TwError::with_message(
                code::NO_PENDING_FLOW,
                "the sign-in attempt expired",
            ));
        }
        let (status, body) = oauth_post(
            ctx,
            "token",
            &[
                ("client_id", client_id.as_str()),
                ("code", auth_code),
                ("grant_type", "authorization_code"),
                ("code_verifier", flow.verifier.expose()),
                ("redirect_uri", flow.redirect_uri.as_str()),
            ],
        )
        .await?;
        if status != 200 {
            return Err(status_error(status, &body, None));
        }
        self.finish_login(ctx, &body).await
    }

    // ------------------------------------------------------------ validate / refresh

    async fn finish_login(&self, ctx: &Ctx, tokens: &Value) -> TwResult<Value> {
        let client_id = ctx.client_id()?.to_string();
        self.set_login_tokens(tokens, &client_id, now_ms())?;
        match self.validate(ctx).await {
            Ok(status) => {
                lock(&self.inner).dirty = Dirty::Updated;
                self.notify();
                Ok(status)
            }
            Err(error) => {
                self.clear_session();
                Err(error)
            }
        }
    }

    /// `GET /validate`. A 401 is reported as `unauthorized` and leaves the session untouched;
    /// the caller decides whether to refresh.
    pub async fn validate(&self, ctx: &Ctx) -> TwResult<Value> {
        let token = self
            .current_access()
            .ok_or_else(|| TwError::with_message(code::UNAUTHORIZED, "not signed in"))?;
        let url = oauth_url(ctx, "validate")?;
        let mut response = ctx
            .http
            .get(url)
            .header("Authorization", format!("OAuth {token}"))
            .send()
            .await
            .map_err(|error| map_reqwest_error(&error))?;
        let status = response.status().as_u16();
        let bytes = read_limited(&mut response, OAUTH_BODY_LIMIT).await?;
        let body = parse_json_body(&bytes).unwrap_or(Value::Null);
        if status == 401 {
            return Err(
                TwError::with_message(code::UNAUTHORIZED, "token is not valid").status(401),
            );
        }
        if status != 200 {
            return Err(status_error(status, &body, None));
        }
        let client_id = ctx.client_id()?;
        if body.get("client_id").and_then(Value::as_str) != Some(client_id) {
            return Err(TwError::with_message(
                code::UNAUTHORIZED,
                "token belongs to a different client",
            ));
        }
        {
            let mut inner = lock(&self.inner);
            let session = &mut inner.session;
            session.user_id = body
                .get("user_id")
                .and_then(Value::as_str)
                .unwrap_or("")
                .to_string();
            session.login = body
                .get("login")
                .and_then(Value::as_str)
                .unwrap_or("")
                .to_string();
            let scopes = body.get("scopes").map(scopes_from).unwrap_or_default();
            if !scopes.is_empty() {
                session.scopes = scopes;
            }
            if let Some(seconds) = body.get("expires_in").and_then(Value::as_u64) {
                session.expires_at_ms = now_ms().saturating_add(seconds.saturating_mul(1000));
            }
            inner.drop_foreign_web();
        }
        Ok(self.status())
    }

    async fn refresh_inner(&self, ctx: &Ctx, stale: Option<&str>) -> TwResult<Value> {
        let _gate = self.gate.lock().await;
        let (refresh, access_now) = {
            let inner = lock(&self.inner);
            (
                inner
                    .session
                    .refresh
                    .as_ref()
                    .map(|secret| secret.expose().to_string()),
                inner
                    .session
                    .access
                    .as_ref()
                    .map(|secret| secret.expose().to_string()),
            )
        };
        // Another caller refreshed while this one waited for the gate.
        if let (Some(stale), Some(current)) = (stale, access_now.as_deref()) {
            if stale != current {
                return Ok(self.status());
            }
        }
        let Some(refresh) = refresh else {
            self.clear_session();
            return Err(TwError::with_message(
                code::UNAUTHORIZED,
                "the session expired",
            ));
        };
        let client_id = ctx.client_id()?.to_string();
        let (status, body) = oauth_post(
            ctx,
            "token",
            &[
                ("grant_type", "refresh_token"),
                ("refresh_token", refresh.as_str()),
                ("client_id", client_id.as_str()),
            ],
        )
        .await?;
        if status == 200 {
            self.set_tokens(&body, &client_id, now_ms())?;
            return Ok(self.status());
        }
        if status == 400 || status == 401 {
            self.clear_session();
            return Err(TwError::with_message(
                code::UNAUTHORIZED,
                "the refresh token is no longer valid",
            )
            .status(status));
        }
        Err(status_error(status, &body, None))
    }

    /// Single-flight refresh in a detached task: dropping the caller (cancellation) never
    /// abandons a refresh whose rotated token the server already issued.
    pub async fn refresh_if_stale(
        self: &Arc<Self>,
        ctx: &Ctx,
        stale: Option<String>,
    ) -> TwResult<Value> {
        let manager = Arc::clone(self);
        let ctx = ctx.clone();
        tokio::spawn(async move { manager.refresh_inner(&ctx, stale.as_deref()).await })
            .await
            .map_err(|_| TwError::new(code::INTERNAL))?
    }

    /// Returns a usable access token, refreshing first when it is about to expire.
    pub async fn access_token(self: &Arc<Self>, ctx: &Ctx) -> TwResult<String> {
        let (token, expires_at_ms, has_refresh) = {
            let inner = lock(&self.inner);
            (
                inner
                    .session
                    .access
                    .as_ref()
                    .map(|secret| secret.expose().to_string()),
                inner.session.expires_at_ms,
                inner.session.refresh.is_some(),
            )
        };
        let token =
            token.ok_or_else(|| TwError::with_message(code::UNAUTHORIZED, "not signed in"))?;
        if needs_refresh(now_ms(), expires_at_ms, has_refresh) {
            self.refresh_if_stale(ctx, Some(token)).await?;
            return self
                .current_access()
                .ok_or_else(|| TwError::with_message(code::UNAUTHORIZED, "not signed in"));
        }
        Ok(token)
    }

    /// Called after a 401 from Helix with the token that was rejected.
    pub async fn on_unauthorized(self: &Arc<Self>, ctx: &Ctx, rejected: &str) -> TwResult<()> {
        self.refresh_if_stale(ctx, Some(rejected.to_string()))
            .await
            .map(|_| ())
    }

    fn status_with_validated(&self, validated: bool) -> Value {
        let mut status = self.status();
        status["validated"] = json!(validated);
        status
    }

    /// Restores a vault record. A network failure keeps the credentials (offline start);
    /// only a definitive rejection clears them.
    pub async fn restore(self: &Arc<Self>, ctx: &Ctx, record: &Value) -> TwResult<Value> {
        let client_id = ctx.client_id()?.to_string();
        if record.is_null() {
            return Ok(self.status_with_validated(false));
        }
        if !self.import_record(record, &client_id) {
            self.clear_session();
            return Ok(self.status_with_validated(false));
        }
        match self.validate(ctx).await {
            Ok(_) => Ok(self.status_with_validated(true)),
            Err(error) if error.code == code::UNAUTHORIZED => {
                match self.refresh_if_stale(ctx, None).await {
                    Ok(_) => match self.validate(ctx).await {
                        Ok(_) => Ok(self.status_with_validated(true)),
                        Err(second) if second.code == code::UNAUTHORIZED => {
                            self.clear_session();
                            Ok(self.status_with_validated(false))
                        }
                        Err(_) => Ok(self.status_with_validated(false)),
                    },
                    Err(_) => Ok(self.status_with_validated(false)),
                }
            }
            Err(_) => Ok(self.status_with_validated(false)),
        }
    }

    /// Clears the session first (so cancellation cannot leave it half signed in), then
    /// revokes the access token at Twitch on a best-effort basis.
    pub async fn logout(&self, ctx: &Ctx) -> Value {
        let token = self.current_access();
        let client_id = ctx.cfg.client_id.clone();
        self.clear_session();
        if let Some(token) = token {
            if !client_id.is_empty() {
                let _ = oauth_post(
                    ctx,
                    "revoke",
                    &[("client_id", client_id.as_str()), ("token", token.as_str())],
                )
                .await;
            }
        }
        json!({"authenticated": false})
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::config::Shared;

    fn ctx() -> Ctx {
        let shared = Shared::new().unwrap();
        shared
            .configure(&json!({"clientId": "testclient123"}))
            .unwrap();
        shared.ctx()
    }

    #[test]
    fn pkce_challenge_matches_rfc7636_appendix_b() {
        let verifier = "dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk";
        assert_eq!(
            pkce_challenge(verifier),
            "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM"
        );
    }

    #[test]
    fn authorize_url_carries_pkce_parameters_and_no_secret() {
        let url = build_authorize_url(
            "https://id.twitch.tv/oauth2",
            "client1",
            "fushi://auth/twitch",
            &["user:read:chat".to_string(), "chat:read".to_string()],
            "state1",
            "challenge1",
            true,
        )
        .unwrap();
        let parsed = Url::parse(&url).unwrap();
        assert_eq!(parsed.path(), "/oauth2/authorize");
        let pairs: std::collections::HashMap<_, _> = parsed.query_pairs().into_owned().collect();
        assert_eq!(pairs["response_type"], "code");
        assert_eq!(pairs["code_challenge_method"], "S256");
        assert_eq!(pairs["code_challenge"], "challenge1");
        assert_eq!(pairs["scope"], "user:read:chat chat:read");
        assert_eq!(pairs["force_verify"], "true");
        assert!(!pairs.contains_key("client_secret"));
    }

    #[test]
    fn device_poll_classification_covers_twitch_and_rfc_shapes() {
        let ok = json!({"access_token": "a", "refresh_token": "r", "expires_in": 100});
        assert!(matches!(
            classify_device_poll(200, &ok),
            DevicePoll::Authorized(_)
        ));
        let pending = json!({"status": 400, "message": "authorization_pending"});
        assert_eq!(classify_device_poll(400, &pending), DevicePoll::Pending);
        let rfc = json!({"error": "authorization_pending"});
        assert_eq!(classify_device_poll(400, &rfc), DevicePoll::Pending);
        let slow = json!({"error": "slow_down"});
        assert_eq!(classify_device_poll(400, &slow), DevicePoll::SlowDown);
        let denied = json!({"message": "access_denied"});
        assert_eq!(classify_device_poll(400, &denied), DevicePoll::Denied);
        let expired = json!({"message": "invalid device code"});
        assert_eq!(classify_device_poll(400, &expired), DevicePoll::Expired);
        match classify_device_poll(500, &json!({"message": "boom"})) {
            DevicePoll::Failed(error) => assert_eq!(error.code, code::SERVER_ERROR),
            other => panic!("unexpected {other:?}"),
        }
    }

    #[test]
    fn scopes_accept_arrays_and_space_separated_strings() {
        assert_eq!(scopes_from(&json!(["a", "b"])), vec!["a", "b"]);
        assert_eq!(scopes_from(&json!("a  b")), vec!["a", "b"]);
        assert!(scopes_from(&json!(3)).is_empty());
    }

    #[test]
    fn refresh_is_scheduled_with_a_safety_margin() {
        assert!(needs_refresh(1_000_000, 1_030_000, true));
        assert!(!needs_refresh(1_000_000, 1_120_000, true));
        assert!(!needs_refresh(1_000_000, 1_030_000, false));
        assert!(!needs_refresh(1_000_000, 0, true));
    }

    #[test]
    fn debug_output_never_contains_tokens() {
        let manager = AuthManager::new();
        manager
            .set_tokens(
                &json!({"access_token": "ACCESS-SECRET-VALUE", "refresh_token": "REFRESH-SECRET-VALUE", "expires_in": 3600}),
                "client",
                1_000,
            )
            .unwrap();
        let debug = format!("{:?}", lock(&manager.inner).session);
        assert!(!debug.contains("ACCESS-SECRET-VALUE"), "{debug}");
        assert!(!debug.contains("REFRESH-SECRET-VALUE"), "{debug}");
        let status = manager.status().to_string();
        assert!(!status.contains("SECRET"), "{status}");
    }

    #[test]
    fn record_roundtrip_and_client_mismatch() {
        let manager = AuthManager::new();
        manager
            .set_tokens(
                &json!({"access_token": "a1", "refresh_token": "r1", "expires_in": 100, "scope": ["chat:read"]}),
                "clientA",
                5_000,
            )
            .unwrap();
        {
            let mut inner = lock(&manager.inner);
            inner.session.user_id = "42".to_string();
            inner.session.login = "someone".to_string();
        }
        let record = manager.export_record().unwrap();
        assert_eq!(record["accessToken"], "a1");
        assert_eq!(record["refreshToken"], "r1");
        assert_eq!(record["expiresAtMs"], 105_000);
        assert_eq!(record["userId"], "42");

        let other = AuthManager::new();
        assert!(
            !other.import_record(&record, "clientB"),
            "different client id"
        );
        assert!(!other.import_record(&json!({"v": 2}), "clientA"));
        assert!(!other.import_record(&json!("not json"), "clientA"));
        assert!(other.import_record(&record, "clientA"));
        assert_eq!(other.user_id().as_deref(), Some("42"));
        let as_text = Value::String(record.to_string());
        let third = AuthManager::new();
        assert!(third.import_record(&as_text, "clientA"));
        assert_eq!(third.status()["login"], "someone");
    }

    #[test]
    fn dirty_flag_reports_updates_once_and_clears() {
        let manager = AuthManager::new();
        assert!(manager.take_dirty().is_none());
        manager
            .set_tokens(&json!({"access_token": "a", "refresh_token": "r"}), "c", 1)
            .unwrap();
        let update = manager.take_dirty().unwrap();
        assert_eq!(update["accessToken"], "a");
        assert!(manager.take_dirty().is_none(), "consumed");
        manager.clear_session();
        assert_eq!(manager.take_dirty(), Some(Value::Null));
        assert!(!manager.is_authenticated());
        assert!(manager.export_record().is_none());
    }

    #[test]
    fn credential_changes_ring_the_doorbell_and_has_dirty_does_not_consume() {
        use crate::dart_port::testing::{fake_post, posts_to};
        let port = 9_301;
        let manager = AuthManager::new();
        let notifier = Arc::new(EventNotifier::new());
        assert!(notifier.attach_port(Some(fake_post), port));
        assert!(manager.attach_notifier(notifier.clone()));
        assert!(
            !manager.attach_notifier(Arc::new(EventNotifier::new())),
            "only the first notifier is attached"
        );
        assert!(!manager.has_dirty());

        manager
            .set_tokens(&json!({"access_token": "a", "refresh_token": "r"}), "c", 1)
            .unwrap();
        assert_eq!(posts_to(port), 1, "a login rings");
        assert!(manager.has_dirty());
        assert!(manager.has_dirty(), "has_dirty must not consume the change");
        assert_eq!(manager.take_dirty().unwrap()["accessToken"], "a");
        assert!(!manager.has_dirty());

        // Dart drained and rearmed: the next change rings again.
        notifier.rearm(|| manager.has_dirty());
        assert_eq!(posts_to(port), 1);
        manager.clear_session();
        assert_eq!(posts_to(port), 2, "clearing the credentials rings");
        assert!(manager.has_dirty());
        assert_eq!(manager.take_dirty(), Some(Value::Null));

        // A manager nobody listens to must not care.
        let silent = AuthManager::new();
        silent.clear_session();
        assert!(silent.has_dirty());
    }

    #[test]
    fn refresh_response_without_new_refresh_token_keeps_the_old_one() {
        let manager = AuthManager::new();
        manager
            .set_tokens(&json!({"access_token": "a", "refresh_token": "r1"}), "c", 1)
            .unwrap();
        manager
            .set_tokens(&json!({"access_token": "b"}), "c", 2)
            .unwrap();
        let record = manager.export_record().unwrap();
        assert_eq!(record["accessToken"], "b");
        assert_eq!(record["refreshToken"], "r1");
    }

    #[test]
    fn token_response_without_access_token_is_malformed() {
        let manager = AuthManager::new();
        let error = manager
            .set_tokens(&json!({"refresh_token": "r"}), "c", 1)
            .unwrap_err();
        assert_eq!(error.code, code::MALFORMED);
    }

    #[test]
    fn pkce_begin_keeps_the_verifier_inside_the_manager() {
        let manager = AuthManager::new();
        let ctx = ctx();
        let started = manager
            .pkce_begin(
                &ctx,
                "http://localhost:3000/cb",
                &["chat:read".to_string()],
                false,
            )
            .unwrap();
        let url = started["authorizeUrl"].as_str().unwrap();
        let verifier = lock(&manager.inner)
            .pkce
            .as_ref()
            .map(|flow| flow.verifier.expose().to_string())
            .unwrap();
        assert!(verifier.len() >= 43 && verifier.len() <= 128);
        assert!(!url.contains(&verifier));
        assert!(url.contains(&format!("code_challenge={}", pkce_challenge(&verifier))));
        assert_eq!(started["state"].as_str().unwrap().len(), 32);
    }

    #[tokio::test]
    async fn pkce_exchange_rejects_a_wrong_state_and_consumes_the_flow() {
        let manager = AuthManager::new();
        let ctx = ctx();
        manager
            .pkce_begin(&ctx, "http://localhost:3000/cb", &[], false)
            .unwrap();
        let wrong = manager.pkce_exchange(&ctx, "code", "wrong-state").await;
        assert_eq!(wrong.unwrap_err().code, code::STATE_MISMATCH);
        let again = manager.pkce_exchange(&ctx, "code", "wrong-state").await;
        assert_eq!(again.unwrap_err().code, code::NO_PENDING_FLOW);
    }

    #[tokio::test]
    async fn device_poll_without_a_started_flow_is_an_error() {
        let manager = AuthManager::new();
        let error = manager.device_poll(&ctx()).await.unwrap_err();
        assert_eq!(error.code, code::NO_PENDING_FLOW);
    }

    /// A signed-in manager whose account is `user_id`, with a web session of the same account.
    fn with_web_session(user_id: &str) -> Arc<AuthManager> {
        let manager = AuthManager::new();
        let record = json!({
            "v": RECORD_VERSION,
            "clientId": "c",
            "accessToken": "a",
            "userId": user_id,
        });
        assert!(manager.import_record(&record, "c"));
        manager.keep_web_session(web_session_of(user_id)).unwrap();
        manager
    }

    fn web_session_of(user_id: &str) -> WebSession {
        WebSession {
            token: Secret::new(format!("web-token-{user_id}")),
            user_id: user_id.to_string(),
            login: String::new(),
        }
    }

    #[test]
    fn a_web_session_is_kept_only_for_the_signed_in_account() {
        let manager = AuthManager::new();
        let refused = manager.keep_web_session(web_session_of("42")).unwrap_err();
        assert_eq!(refused.code, code::AUTHORIZATION_REQUIRED);
        let manager = with_web_session("42");
        let refused = manager.keep_web_session(web_session_of("43")).unwrap_err();
        assert_eq!(refused.code, code::ACCOUNT_MISMATCH);
        assert_eq!(
            manager.web_session_token().unwrap().expose(),
            "web-token-42",
            "a refused one does not replace the one held"
        );
        assert!(manager.take_web_dropped().is_none());
    }

    #[test]
    fn a_web_session_goes_with_its_account() {
        // Signing out.
        let manager = with_web_session("42");
        manager.clear_session();
        assert!(manager.web_session_token().is_none());
        assert_eq!(manager.take_web_dropped(), Some(Dropped::AccountChanged));
        assert!(manager.take_web_dropped().is_none(), "reported once");

        // Another account's record replaces this one.
        let manager = with_web_session("42");
        let record =
            json!({"v": RECORD_VERSION, "clientId": "c", "accessToken": "b", "userId": "43"});
        assert!(manager.import_record(&record, "c"));
        assert!(manager.web_session_token().is_none());
        assert_eq!(manager.take_web_dropped(), Some(Dropped::AccountChanged));

        // The same account's record keeps it.
        let manager = with_web_session("42");
        let record =
            json!({"v": RECORD_VERSION, "clientId": "c", "accessToken": "b", "userId": "42"});
        assert!(manager.import_record(&record, "c"));
        assert!(manager.web_session_token().is_some());
        assert!(manager.take_web_dropped().is_none());

        // Switching it off.
        manager.remove_web_session();
        assert!(manager.web_session_token().is_none());
        assert_eq!(manager.take_web_dropped(), Some(Dropped::Removed));
        manager.remove_web_session();
        assert!(manager.take_web_dropped().is_none(), "there was none left");
    }

    #[test]
    fn a_new_sign_in_never_stands_beside_the_previous_account() {
        let manager = with_web_session("42");
        manager
            .set_login_tokens(&json!({"access_token": "new"}), "c", 1)
            .unwrap();
        let record = manager.export_record().unwrap();
        assert_eq!(record["userId"], "", "unknown until validated");
        assert_eq!(record["refreshToken"], Value::Null);
        assert!(manager.web_session_token().is_none());

        // A token answer that is not one leaves the session as it was.
        let manager = with_web_session("42");
        manager.set_login_tokens(&json!({}), "c", 1).unwrap_err();
        assert_eq!(manager.user_id().as_deref(), Some("42"));
        assert!(manager.web_session_token().is_some());

        // A refresh keeps the account, and the web session with it.
        manager
            .set_tokens(&json!({"access_token": "b"}), "c", 2)
            .unwrap();
        assert!(manager.web_session_token().is_some());
    }

    #[test]
    fn only_the_refused_web_session_is_dropped() {
        let manager = with_web_session("42");
        manager.reject_web_session(&Secret::new("an-older-token"));
        assert!(manager.web_session_token().is_some());
        let held = manager.web_session_token().unwrap();
        manager.reject_web_session(&held);
        assert!(manager.web_session_token().is_none());
        assert_eq!(manager.take_web_dropped(), Some(Dropped::Rejected));
        assert!(!format!("{held:?}").contains("web-token"));
    }

    #[tokio::test]
    async fn restore_without_a_record_stays_signed_out() {
        let manager = AuthManager::new();
        let status = manager.restore(&ctx(), &Value::Null).await.unwrap();
        assert_eq!(status["authenticated"], false);
        assert!(manager.take_dirty().is_none());
        // An unusable record is cleared so the vault gets wiped.
        let status = manager.restore(&ctx(), &json!({"v": 9})).await.unwrap();
        assert_eq!(status["authenticated"], false);
        assert_eq!(manager.take_dirty(), Some(Value::Null));
    }
}
