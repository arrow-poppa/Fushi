//! Provider-independent stream resolution.
//!
//! Three resolvers produce the same normalized [`ResolvedPlaybackSource`]:
//!
//! * [`ControlledFixtureResolver`]: deterministic local/CI playlists.
//! * [`CustomEndpointResolver`]: optional, user-configured HTTPS endpoint profiles with
//!   manual selection, priority order, optional failover, bounded retries with exponential
//!   backoff, a circuit breaker and an on-demand health check that is suspended while the
//!   Twitch provider is inactive.
//! * [`AuthorizedDirectResolver`]: direct Twitch playback behind the `directPlaybackEnabled`
//!   gate. The core starts with it closed; the host opens it for every video source but the
//!   official player. It holds no Twitch address itself: the provider it calls while the gate is
//!   open is `crate::gql::DirectPlayback`, the only module that knows them, and while the gate is
//!   closed it answers `authorization_required` without calling anything.
//!
//! Hard invariants for custom endpoints: no third-party URL is compiled in; the resolver has
//! no access to Twitch OAuth tokens, cookies or user identity and sends none of them; only an
//! allowlist of non-credential headers is ever forwarded. The host's list replaces the previous
//! one as a whole (see [`ResolverHub::configure`]).
//!
//! The source order of `auto` is the user's endpoints first, then (gate open) the direct
//! provider. The official embedded player is the Dart side's last resort, not a resolver.

use crate::chat::EventHub;
use crate::config::MAX_PLAYLIST_BYTES;
use crate::error::{TwError, TwResult, code, malformed};
use crate::filter::RequestFilter;
use crate::hls::{HlsPlaylistInfo, HlsVariant, parse_playlist};
use crate::net::{FetchRequest, Fetcher, is_retryable, parse_url};
use crate::util::{
    backoff_ms, get_bool, get_str, get_u64, jitter_unit, lock, optional_channel, random_hex,
    valid_id, valid_login,
};
use futures_util::future::BoxFuture;
use serde::Serialize;
use serde_json::{Value, json};
use std::collections::{BTreeMap, HashMap};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex, RwLock};
use std::time::Duration;
use url::Url;

/// Sent on every custom-endpoint playlist request.
pub const ACCEPT_HEADER: &str =
    "application/x-mpegURL, application/vnd.apple.mpegurl, application/json, text/plain";
/// Query appended when a profile URL is a bare base (no placeholder, no query).
pub const BARE_BASE_QUERY: &str = "allow_source=true&allow_audio_only=true&fast_bread=true";
/// Header names a profile may configure and the player may receive. Credentials are never
/// on this list.
pub const ALLOWED_HEADERS: &[&str] = &["user-agent", "referer", "origin", "accept-language"];

const PLACEHOLDERS: [&str; 2] = ["$channelName", "{channelName}"];

// ------------------------------------------------------------------------ result model

#[derive(Debug, Clone, Serialize, PartialEq)]
#[serde(rename_all = "camelCase")]
pub struct PlaybackCapabilities {
    pub is_live: bool,
    pub can_seek: bool,
    pub can_change_speed: bool,
    pub has_live_edge: bool,
    pub supports_dvr: bool,
    pub supports_audio_only: bool,
    pub latency_profile: String,
}

impl PlaybackCapabilities {
    pub fn live(supports_dvr: bool, supports_audio_only: bool) -> Self {
        Self {
            is_live: true,
            can_seek: supports_dvr,
            can_change_speed: false,
            has_live_edge: true,
            supports_dvr,
            supports_audio_only,
            latency_profile: "low".to_string(),
        }
    }

    pub fn vod(supports_audio_only: bool) -> Self {
        Self {
            is_live: false,
            can_seek: true,
            can_change_speed: true,
            has_live_edge: false,
            supports_dvr: false,
            supports_audio_only,
            latency_profile: "vod".to_string(),
        }
    }
}

#[derive(Debug, Clone, Serialize, PartialEq)]
#[serde(rename_all = "camelCase")]
pub struct QualityVariant {
    pub id: String,
    pub label: String,
    pub uri: String,
    pub bandwidth: u64,
    pub width: Option<u32>,
    pub height: Option<u32>,
    pub frame_rate: Option<f64>,
    pub audio_only: bool,
    pub is_source: bool,
}

impl From<&HlsVariant> for QualityVariant {
    fn from(variant: &HlsVariant) -> Self {
        Self {
            id: variant
                .name
                .to_ascii_lowercase()
                .replace(char::is_whitespace, "_"),
            label: variant.name.clone(),
            uri: variant.uri.clone(),
            bandwidth: variant.bandwidth,
            width: variant.width,
            height: variant.height,
            frame_rate: variant.frame_rate,
            audio_only: variant.audio_only,
            is_source: variant.is_source,
        }
    }
}

#[derive(Debug, Clone, Serialize, PartialEq)]
#[serde(rename_all = "camelCase")]
pub struct RecoveryMetadata {
    pub resolver: String,
    pub endpoint_id: Option<String>,
    pub attempts: u32,
    /// `endpointId:code[:httpStatus]` entries for endpoints that failed before this one
    /// succeeded (the same shape as the aggregate failure message).
    pub failover_from: Vec<String>,
    pub retryable: bool,
    /// Resolve again before this epoch-ms instant to avoid an expired playlist.
    pub refresh_before_ms: Option<u64>,
    pub warnings: Vec<String>,
}

#[derive(Debug, Clone, Serialize, PartialEq)]
#[serde(rename_all = "camelCase")]
pub struct ResolvedPlaybackSource {
    pub source_uri: String,
    pub media_type: String,
    pub quality_variants: Vec<QualityVariant>,
    pub expires_at_ms: Option<u64>,
    pub is_live: bool,
    pub is_vod: bool,
    pub supports_dvr: bool,
    pub capabilities: PlaybackCapabilities,
    pub session_id: String,
    pub headers: BTreeMap<String, String>,
    pub recovery_metadata: RecoveryMetadata,
}

#[derive(Debug, Clone, PartialEq)]
pub enum ResolveTarget {
    Live(String),
    Vod(String),
    Clip(String),
}

#[derive(Debug, Clone, PartialEq)]
pub struct ResolveRequest {
    pub target: ResolveTarget,
    pub preferred_quality: Option<String>,
    pub audio_only: bool,
}

impl ResolveRequest {
    pub fn from_json(req: &Value) -> TwResult<Self> {
        // A `channel` that is present as a string is always validated (an empty string is
        // `invalid_channel`, not "missing"); absent or non-string falls through to the
        // other targets and finally to `invalid_request`.
        let target = if let Some(channel) = optional_channel(req, "channel")? {
            ResolveTarget::Live(channel)
        } else if let Some(id) = get_str(req, "videoId") {
            if !valid_id(&id) {
                return Err(TwError::with_message(
                    code::INVALID_REQUEST,
                    "invalid videoId",
                ));
            }
            ResolveTarget::Vod(id)
        } else if let Some(id) = get_str(req, "clipId") {
            if !valid_id(&id) {
                return Err(TwError::with_message(
                    code::INVALID_REQUEST,
                    "invalid clipId",
                ));
            }
            ResolveTarget::Clip(id)
        } else {
            return Err(TwError::with_message(
                code::INVALID_REQUEST,
                "channel, videoId or clipId is required",
            ));
        };
        Ok(Self {
            target,
            preferred_quality: get_str(req, "quality"),
            audio_only: get_bool(req, "audioOnly").unwrap_or(false),
        })
    }
}

fn target_key(target: &ResolveTarget) -> String {
    match target {
        ResolveTarget::Live(channel) => channel.to_ascii_lowercase(),
        ResolveTarget::Vod(id) => format!("vod:{id}"),
        ResolveTarget::Clip(id) => format!("clip:{id}"),
    }
}

pub trait StreamResolver: Send + Sync {
    fn name(&self) -> &'static str;
    fn resolve<'a>(
        &'a self,
        request: &'a ResolveRequest,
    ) -> BoxFuture<'a, TwResult<ResolvedPlaybackSource>>;
}

/// Validates a header map from configuration. Anything outside the allowlist, including every
/// credential header, is rejected rather than silently dropped.
pub fn validate_headers(input: Option<&Value>) -> TwResult<BTreeMap<String, String>> {
    let mut out = BTreeMap::new();
    let Some(value) = input else {
        return Ok(out);
    };
    if value.is_null() {
        return Ok(out);
    }
    let map = value
        .as_object()
        .ok_or_else(|| TwError::with_message(code::INVALID_PROFILE, "headers must be an object"))?;
    for (name, raw) in map {
        let lower = name.to_ascii_lowercase();
        if !ALLOWED_HEADERS.contains(&lower.as_str()) {
            return Err(TwError::with_message(
                code::INVALID_PROFILE,
                &format!("header '{lower}' is not allowed on custom endpoints"),
            ));
        }
        let text = raw.as_str().ok_or_else(|| {
            TwError::with_message(code::INVALID_PROFILE, "header values must be strings")
        })?;
        if text.is_empty() || text.len() > 512 || text.chars().any(char::is_control) {
            return Err(TwError::with_message(
                code::INVALID_PROFILE,
                "header value is empty, too long or contains control characters",
            ));
        }
        out.insert(lower, text.to_string());
    }
    Ok(out)
}

/// Builds the normalized source from a parsed playlist. A master playlist does not say whether
/// it is live, so the resolver's own knowledge (`live_hint`) decides.
#[allow(clippy::too_many_arguments)]
pub(crate) fn build_source(
    source_uri: String,
    info: &HlsPlaylistInfo,
    live_hint: bool,
    dvr_override: Option<bool>,
    request: &ResolveRequest,
    headers: BTreeMap<String, String>,
    metadata: RecoveryMetadata,
) -> ResolvedPlaybackSource {
    let mut variants: Vec<QualityVariant> = if info.kind == "master" {
        info.variants.iter().map(QualityVariant::from).collect()
    } else {
        vec![QualityVariant {
            id: "source".to_string(),
            label: "source".to_string(),
            uri: source_uri.clone(),
            bandwidth: 0,
            width: None,
            height: None,
            frame_rate: None,
            audio_only: false,
            is_source: true,
        }]
    };
    if let Some(wanted) = request.preferred_quality.as_deref() {
        let wanted = wanted.to_ascii_lowercase();
        if let Some(index) = variants
            .iter()
            .position(|v| v.label.to_ascii_lowercase().contains(&wanted))
        {
            let preferred = variants.remove(index);
            variants.insert(0, preferred);
        }
    }
    let supports_audio_only = variants.iter().any(|v| v.audio_only);
    let (is_live, is_vod) = if info.kind == "media" {
        (info.is_live, info.is_vod)
    } else {
        (live_hint, !live_hint)
    };
    let supports_dvr = dvr_override.unwrap_or(if info.kind == "media" {
        info.supports_dvr
    } else {
        false
    });
    let capabilities = if is_live {
        PlaybackCapabilities::live(supports_dvr, supports_audio_only)
    } else {
        PlaybackCapabilities::vod(supports_audio_only)
    };
    let mut metadata = metadata;
    metadata.refresh_before_ms = info.expires_at_ms.map(|ms| ms.saturating_sub(30_000));
    metadata.warnings = info.warnings.clone();
    ResolvedPlaybackSource {
        source_uri,
        media_type: "hls".to_string(),
        quality_variants: variants,
        expires_at_ms: info.expires_at_ms,
        is_live,
        is_vod,
        supports_dvr,
        capabilities,
        session_id: random_hex(8),
        headers,
        recovery_metadata: metadata,
    }
}

/// A source for a playlist url whose contents could not be inspected.
fn pointer_only_source(
    source_uri: String,
    request: &ResolveRequest,
    headers: BTreeMap<String, String>,
    metadata: RecoveryMetadata,
) -> ResolvedPlaybackSource {
    let live = matches!(request.target, ResolveTarget::Live(_));
    ResolvedPlaybackSource {
        quality_variants: vec![QualityVariant {
            id: "source".to_string(),
            label: "source".to_string(),
            uri: source_uri.clone(),
            bandwidth: 0,
            width: None,
            height: None,
            frame_rate: None,
            audio_only: false,
            is_source: true,
        }],
        source_uri,
        media_type: "hls".to_string(),
        expires_at_ms: None,
        is_live: live,
        is_vod: !live,
        supports_dvr: false,
        capabilities: if live {
            PlaybackCapabilities::live(false, false)
        } else {
            PlaybackCapabilities::vod(false)
        },
        session_id: random_hex(8),
        headers,
        recovery_metadata: metadata,
    }
}

pub(crate) fn fresh_metadata(resolver: &str, endpoint_id: Option<&str>) -> RecoveryMetadata {
    RecoveryMetadata {
        resolver: resolver.to_string(),
        endpoint_id: endpoint_id.map(str::to_string),
        attempts: 1,
        failover_from: Vec::new(),
        retryable: true,
        refresh_before_ms: None,
        warnings: Vec::new(),
    }
}

pub async fn fetch_text(
    fetcher: &dyn Fetcher,
    filter: &RequestFilter,
    url: &Url,
    headers: Vec<(String, String)>,
    timeout: Duration,
) -> TwResult<String> {
    if !filter.evaluate(url).allowed {
        return Err(TwError::new(code::BLOCKED));
    }
    let response = fetcher
        .get(FetchRequest {
            url: url.clone(),
            headers,
            max_bytes: MAX_PLAYLIST_BYTES,
            timeout,
        })
        .await?;
    match response.status {
        200..=299 => String::from_utf8(response.body).map_err(|_| malformed()),
        status => Err(crate::net::status_error(status, &Value::Null, None)),
    }
}

/// The rows of a list the host replaces. Something that is not a list is refused: it must not be
/// read as an empty one.
fn list_rows<'a>(rows: &'a Value, name: &str) -> TwResult<&'a [Value]> {
    rows.as_array().map(Vec::as_slice).ok_or_else(|| {
        TwError::with_message(code::INVALID_PROFILE, &format!("{name} must be a list"))
    })
}

// ------------------------------------------------------------------ fixture resolver

#[derive(Debug, Clone)]
pub struct FixtureEntry {
    pub key: String,
    pub source_uri: String,
    /// Inline playlist text. When absent the playlist is fetched from `source_uri`.
    pub playlist: Option<String>,
    pub live: bool,
    pub supports_dvr: Option<bool>,
    pub headers: BTreeMap<String, String>,
}

impl FixtureEntry {
    pub fn from_json(row: &Value, allow_local: bool) -> TwResult<(String, Self)> {
        let kind = get_str(row, "kind").unwrap_or_else(|| "live".to_string());
        let key = get_str(row, "key").ok_or_else(|| {
            TwError::with_message(code::INVALID_PROFILE, "fixture key is required")
        })?;
        let (target, live) = match kind.as_str() {
            "live" => {
                if !valid_login(&key) {
                    return Err(TwError::new(code::INVALID_CHANNEL));
                }
                (ResolveTarget::Live(key.clone()), true)
            }
            "vod" => (ResolveTarget::Vod(key.clone()), false),
            "clip" => (ResolveTarget::Clip(key.clone()), false),
            _ => {
                return Err(TwError::with_message(
                    code::INVALID_PROFILE,
                    "fixture kind must be live, vod or clip",
                ));
            }
        };
        let source_uri = get_str(row, "sourceUri").ok_or_else(|| {
            TwError::with_message(code::INVALID_PROFILE, "fixture sourceUri is required")
        })?;
        parse_url(&source_uri, allow_local, false)?;
        let entry = Self {
            key,
            source_uri,
            playlist: get_str(row, "playlist"),
            live,
            supports_dvr: get_bool(row, "supportsDvr"),
            headers: validate_headers(row.get("headers"))?,
        };
        Ok((target_key(&target), entry))
    }
}

pub struct ControlledFixtureResolver {
    entries: HashMap<String, FixtureEntry>,
    fetcher: Arc<dyn Fetcher>,
    filter: Arc<RequestFilter>,
    allow_local: bool,
}

impl ControlledFixtureResolver {
    pub fn new(
        entries: HashMap<String, FixtureEntry>,
        fetcher: Arc<dyn Fetcher>,
        filter: Arc<RequestFilter>,
        allow_local: bool,
    ) -> Self {
        Self {
            entries,
            fetcher,
            filter,
            allow_local,
        }
    }

    pub fn from_json(
        rows: &Value,
        fetcher: Arc<dyn Fetcher>,
        filter: Arc<RequestFilter>,
        allow_local: bool,
    ) -> TwResult<Self> {
        let mut entries = HashMap::new();
        for row in list_rows(rows, "fixtures")? {
            let (key, entry) = FixtureEntry::from_json(row, allow_local)?;
            entries.insert(key, entry);
        }
        Ok(Self::new(entries, fetcher, filter, allow_local))
    }

    pub fn has(&self, target: &ResolveTarget) -> bool {
        self.entries.contains_key(&target_key(target))
    }

    pub fn len(&self) -> usize {
        self.entries.len()
    }

    pub fn is_empty(&self) -> bool {
        self.entries.is_empty()
    }
}

impl StreamResolver for ControlledFixtureResolver {
    fn name(&self) -> &'static str {
        "fixture"
    }

    fn resolve<'a>(
        &'a self,
        request: &'a ResolveRequest,
    ) -> BoxFuture<'a, TwResult<ResolvedPlaybackSource>> {
        Box::pin(async move {
            let entry = self
                .entries
                .get(&target_key(&request.target))
                .ok_or_else(|| {
                    TwError::with_message(code::NOT_FOUND, "no fixture for this target")
                })?;
            let source_url = parse_url(&entry.source_uri, self.allow_local, false)?;
            let text = match &entry.playlist {
                Some(text) => text.clone(),
                None => {
                    fetch_text(
                        self.fetcher.as_ref(),
                        &self.filter,
                        &source_url,
                        Vec::new(),
                        Duration::from_secs(10),
                    )
                    .await?
                }
            };
            let info = parse_playlist(&text, Some(&source_url))?;
            Ok(build_source(
                entry.source_uri.clone(),
                &info,
                entry.live,
                entry.supports_dvr,
                request,
                entry.headers.clone(),
                fresh_metadata("fixture", None),
            ))
        })
    }
}

// ----------------------------------------------------------------- circuit breaker

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum CircuitState {
    Closed,
    Open,
    HalfOpen,
}

impl CircuitState {
    pub fn as_str(self) -> &'static str {
        match self {
            CircuitState::Closed => "closed",
            CircuitState::Open => "open",
            CircuitState::HalfOpen => "half_open",
        }
    }
}

/// Failure-count breaker: `threshold` consecutive failures open it, `cooldown_ms` later a
/// single probe is allowed (half-open); the probe's outcome closes or re-opens it.
#[derive(Debug, Clone)]
pub struct CircuitBreaker {
    threshold: u32,
    cooldown_ms: u64,
    consecutive_failures: u32,
    opened_at_ms: Option<u64>,
    probe_in_flight: bool,
}

impl CircuitBreaker {
    pub fn new(threshold: u32, cooldown_ms: u64) -> Self {
        Self {
            threshold: threshold.max(1),
            cooldown_ms,
            consecutive_failures: 0,
            opened_at_ms: None,
            probe_in_flight: false,
        }
    }

    pub fn state(&self, now_ms: u64) -> CircuitState {
        match self.opened_at_ms {
            None => CircuitState::Closed,
            Some(opened) if now_ms.saturating_sub(opened) >= self.cooldown_ms => {
                CircuitState::HalfOpen
            }
            Some(_) => CircuitState::Open,
        }
    }

    /// Asks for permission to send a request.
    pub fn allow(&mut self, now_ms: u64) -> bool {
        match self.state(now_ms) {
            CircuitState::Closed => true,
            CircuitState::Open => false,
            CircuitState::HalfOpen => {
                if self.probe_in_flight {
                    false
                } else {
                    self.probe_in_flight = true;
                    true
                }
            }
        }
    }

    pub fn record_success(&mut self) {
        self.consecutive_failures = 0;
        self.opened_at_ms = None;
        self.probe_in_flight = false;
    }

    pub fn record_failure(&mut self, now_ms: u64) {
        let was_half_open = self.probe_in_flight || self.state(now_ms) == CircuitState::HalfOpen;
        self.probe_in_flight = false;
        self.consecutive_failures = self.consecutive_failures.saturating_add(1);
        if was_half_open || self.consecutive_failures >= self.threshold {
            self.opened_at_ms = Some(now_ms);
        }
    }

    /// The request ended without saying anything about the endpoint's health.
    pub fn release(&mut self) {
        self.probe_in_flight = false;
    }

    pub fn consecutive_failures(&self) -> u32 {
        self.consecutive_failures
    }

    pub fn cooldown_remaining_ms(&self, now_ms: u64) -> u64 {
        match self.opened_at_ms {
            Some(opened) => (opened.saturating_add(self.cooldown_ms)).saturating_sub(now_ms),
            None => 0,
        }
    }
}

// ----------------------------------------------------------------- custom endpoints

fn placeholder_in_authority(template: &str) -> bool {
    let after_scheme = template
        .split_once("://")
        .map(|(_, rest)| rest)
        .unwrap_or(template);
    let authority = after_scheme.split(['/', '?', '#']).next().unwrap_or("");
    PLACEHOLDERS.iter().any(|p| authority.contains(p))
}

/// Expands a profile URL for one channel.
///
/// * The channel must match `^[a-zA-Z0-9_]{1,64}$`; anything else is rejected before any
///   substitution (no path or query injection).
/// * A URL containing `$channelName` or `{channelName}` is a template: every occurrence is
///   replaced with the channel.
/// * A URL without placeholder, query and fragment is a bare base: it expands to
///   `{base}/live/{channel}?allow_source=true&allow_audio_only=true&fast_bread=true`
///   (a non-root base path is kept as a prefix).
/// * Anything else (query or fragment but no placeholder) is ambiguous and rejected.
pub fn expand_endpoint_url(template: &str, channel: &str) -> TwResult<String> {
    if !valid_login(channel) {
        return Err(TwError::with_message(
            code::INVALID_CHANNEL,
            "channel must be 1-64 letters, digits or underscores",
        ));
    }
    let template = template.trim();
    if PLACEHOLDERS.iter().any(|p| template.contains(p)) {
        if placeholder_in_authority(template) {
            return Err(TwError::with_message(
                code::INVALID_PROFILE,
                "the channel placeholder cannot be part of the host",
            ));
        }
        let mut out = template.to_string();
        for placeholder in PLACEHOLDERS {
            out = out.replace(placeholder, channel);
        }
        return Ok(out);
    }
    let parsed = Url::parse(template)
        .map_err(|_| TwError::with_message(code::INVALID_PROFILE, "invalid endpoint url"))?;
    if parsed.query().is_some() || parsed.fragment().is_some() {
        return Err(TwError::with_message(
            code::INVALID_PROFILE,
            "use $channelName or {channelName} in a url that has a query, or a bare base url",
        ));
    }
    let base = parsed.as_str().trim_end_matches('/');
    Ok(format!("{base}/live/{channel}?{BARE_BASE_QUERY}"))
}

#[derive(Debug, Clone)]
pub struct EndpointProfile {
    pub id: String,
    pub name: String,
    pub url: String,
    pub priority: i32,
    pub enabled: bool,
    /// Bounds one whole attempt (connect, headers and body).
    pub connect_timeout_ms: u64,
    pub headers: BTreeMap<String, String>,
    pub health_url: Option<String>,
}

impl EndpointProfile {
    pub fn from_json(row: &Value, allow_local: bool) -> TwResult<Self> {
        let id = get_str(row, "id")
            .filter(|id| {
                id.len() <= 64
                    && id
                        .bytes()
                        .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'_' | b'-' | b'.'))
            })
            .ok_or_else(|| TwError::with_message(code::INVALID_PROFILE, "invalid profile id"))?;
        let url = get_str(row, "url").ok_or_else(|| {
            TwError::with_message(code::INVALID_PROFILE, "profile url is required")
        })?;
        let timeout = match get_u64(row, "connectTimeoutMs") {
            Some(ms) if (200..=60_000).contains(&ms) => ms,
            Some(_) => {
                return Err(TwError::with_message(
                    code::INVALID_PROFILE,
                    "connectTimeoutMs must be between 200 and 60000",
                ));
            }
            None => 6_000,
        };
        let health_url = get_str(row, "healthUrl");
        if let Some(health) = &health_url {
            parse_url(health, allow_local, false)?;
        }
        // Prove the URL expands and passes the scheme policy with a sample channel.
        let sample = expand_endpoint_url(&url, "samplechannel")?;
        parse_url(&sample, allow_local, false)?;
        Ok(Self {
            name: get_str(row, "name").unwrap_or_else(|| id.clone()),
            id,
            url,
            priority: row
                .get("priority")
                .and_then(Value::as_i64)
                .unwrap_or(100)
                .clamp(-10_000, 10_000) as i32,
            enabled: get_bool(row, "enabled").unwrap_or(true),
            connect_timeout_ms: timeout,
            headers: validate_headers(row.get("headers"))?,
            health_url,
        })
    }
}

#[derive(Debug, Clone)]
pub struct Policy {
    pub selected: Option<String>,
    pub auto_failover: bool,
    pub max_retries: u32,
    pub retry_base_ms: u64,
    pub retry_cap_ms: u64,
    pub failure_threshold: u32,
    pub cooldown_ms: u64,
    pub health_interval_ms: u64,
}

impl Default for Policy {
    fn default() -> Self {
        Self {
            selected: None,
            auto_failover: false,
            max_retries: 1,
            retry_base_ms: 300,
            retry_cap_ms: 3_000,
            failure_threshold: 3,
            cooldown_ms: 30_000,
            health_interval_ms: 0,
        }
    }
}

fn policy_number(row: &Value, key: &str, min: u64, max: u64, current: u64) -> TwResult<u64> {
    match get_u64(row, key) {
        Some(value) if (min..=max).contains(&value) => Ok(value),
        Some(_) => Err(TwError::with_message(
            code::INVALID_PROFILE,
            &format!("{key} is out of range"),
        )),
        None => Ok(current),
    }
}

impl Policy {
    pub fn from_json(row: &Value) -> TwResult<Self> {
        let mut policy = Policy::default();
        if let Some(selected) = get_str(row, "selectedProfile") {
            policy.selected = Some(selected);
        }
        policy.auto_failover = get_bool(row, "autoFailover").unwrap_or(policy.auto_failover);
        policy.max_retries =
            policy_number(row, "maxRetries", 0, 5, u64::from(policy.max_retries))? as u32;
        policy.retry_base_ms = policy_number(row, "retryBaseMs", 1, 30_000, policy.retry_base_ms)?;
        policy.retry_cap_ms = policy_number(row, "retryCapMs", 1, 120_000, policy.retry_cap_ms)?;
        policy.failure_threshold = policy_number(
            row,
            "failureThreshold",
            1,
            50,
            u64::from(policy.failure_threshold),
        )? as u32;
        policy.cooldown_ms = policy_number(row, "cooldownMs", 0, 3_600_000, policy.cooldown_ms)?;
        policy.health_interval_ms = policy_number(
            row,
            "healthIntervalMs",
            0,
            3_600_000,
            policy.health_interval_ms,
        )?;
        if policy.health_interval_ms != 0 && policy.health_interval_ms < 5_000 {
            return Err(TwError::with_message(
                code::INVALID_PROFILE,
                "healthIntervalMs must be 0 (off) or at least 5000",
            ));
        }
        Ok(policy)
    }
}

#[derive(Debug, Default, Clone)]
struct EndpointStats {
    last_error: Option<String>,
    last_latency_ms: Option<u64>,
    last_checked_at_ms: Option<u64>,
    successes: u64,
    failures: u64,
}

struct EndpointRuntime {
    profile: EndpointProfile,
    breaker: Mutex<CircuitBreaker>,
    stats: Mutex<EndpointStats>,
}

#[derive(Debug, Clone, Serialize, PartialEq)]
#[serde(rename_all = "camelCase")]
pub struct EndpointHealthStatus {
    pub id: String,
    pub name: String,
    pub priority: i32,
    pub enabled: bool,
    pub state: String,
    pub consecutive_failures: u32,
    pub cooldown_remaining_ms: u64,
    pub last_error: Option<String>,
    pub last_latency_ms: Option<u64>,
    pub last_checked_at_ms: Option<u64>,
    pub successes: u64,
    pub failures: u64,
}

pub type Clock = Arc<dyn Fn() -> u64 + Send + Sync>;

pub fn system_clock() -> Clock {
    Arc::new(crate::util::mono_ms)
}

/// One endpoint that did not produce a playlist during a resolve.
///
/// The wire form is `endpointId:code`, with `:httpStatus` appended when the endpoint answered
/// with an HTTP status (`preset.pp_sa:forbidden:403`). This is the only place that renders it,
/// so [`RecoveryMetadata::failover_from`] and the aggregate error message cannot drift apart.
/// Dart parses the same shape in `parseTwitchPlaybackFailure`; it carries no URL, header or
/// credential, only an endpoint id, a stable error code and a three-digit status.
struct EndpointFailure {
    endpoint_id: String,
    code: &'static str,
    status: Option<u16>,
}

impl EndpointFailure {
    fn new(endpoint_id: &str, error: &TwError) -> Self {
        Self {
            endpoint_id: endpoint_id.to_string(),
            code: error.code,
            status: error.status,
        }
    }

    fn circuit_open(endpoint_id: &str) -> Self {
        Self::new(endpoint_id, &TwError::new(code::CIRCUIT_OPEN))
    }
}

impl std::fmt::Display for EndpointFailure {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "{}:{}", self.endpoint_id, self.code)?;
        match self.status {
            Some(status) => write!(f, ":{status}"),
            None => Ok(()),
        }
    }
}

pub struct CustomEndpointResolver {
    endpoints: Vec<EndpointRuntime>,
    policy: RwLock<Policy>,
    fetcher: Arc<dyn Fetcher>,
    filter: Arc<RequestFilter>,
    allow_local: bool,
    clock: Clock,
    active: AtomicBool,
    /// The id of the endpoint that last resolved a stream. With failover on it is tried right
    /// after the manually selected endpoint (first when none is selected), see
    /// [`CustomEndpointResolver::ordered`]. It lives here, not in the configuration the host
    /// pushes: what worked last is a fact of the running resolver, and telling the host's
    /// configuration about it would mean rebuilding the resolver, and with it every circuit
    /// breaker and counter, in the middle of playback.
    last_success: Mutex<Option<String>>,
}

enum Interpreted {
    Playlist { text: String, uri: Url },
    Pointer { uri: Url },
}

fn interpret_body(body: &[u8], request_url: &Url, allow_local: bool) -> TwResult<Interpreted> {
    let text = std::str::from_utf8(body).map_err(|_| malformed())?;
    let trimmed = text.trim_start_matches('\u{feff}').trim_start();
    if trimmed.starts_with("#EXTM3U") {
        return Ok(Interpreted::Playlist {
            text: trimmed.to_string(),
            uri: request_url.clone(),
        });
    }
    let json: Value = serde_json::from_str(trimmed).map_err(|_| {
        TwError::with_message(
            code::PLAYLIST_INVALID,
            "endpoint returned neither a playlist nor json",
        )
    })?;
    for key in ["url", "playlist", "source", "hls", "m3u8", "stream", "uri"] {
        if let Some(candidate) = json.get(key).and_then(Value::as_str) {
            return Ok(Interpreted::Pointer {
                uri: parse_url(candidate, allow_local, false)?,
            });
        }
    }
    Err(TwError::with_message(
        code::PLAYLIST_INVALID,
        "json response has no playlist url",
    ))
}

impl CustomEndpointResolver {
    pub fn new(
        profiles: Vec<EndpointProfile>,
        policy: Policy,
        fetcher: Arc<dyn Fetcher>,
        filter: Arc<RequestFilter>,
        allow_local: bool,
        clock: Clock,
    ) -> TwResult<Self> {
        let mut seen = std::collections::HashSet::new();
        for profile in &profiles {
            if !seen.insert(profile.id.clone()) {
                return Err(TwError::with_message(
                    code::INVALID_PROFILE,
                    "duplicate profile id",
                ));
            }
        }
        if let Some(selected) = &policy.selected {
            if !profiles.iter().any(|p| &p.id == selected) {
                return Err(TwError::with_message(
                    code::INVALID_PROFILE,
                    "selectedProfile does not match any profile",
                ));
            }
        }
        let mut profiles = profiles;
        profiles.sort_by_key(|p| p.priority);
        let endpoints = profiles
            .into_iter()
            .map(|profile| EndpointRuntime {
                breaker: Mutex::new(CircuitBreaker::new(
                    policy.failure_threshold,
                    policy.cooldown_ms,
                )),
                stats: Mutex::new(EndpointStats::default()),
                profile,
            })
            .collect();
        Ok(Self {
            endpoints,
            policy: RwLock::new(policy),
            fetcher,
            filter,
            allow_local,
            clock,
            active: AtomicBool::new(false),
            last_success: Mutex::new(None),
        })
    }

    pub fn from_json(
        profiles: &Value,
        policy: &Value,
        fetcher: Arc<dyn Fetcher>,
        filter: Arc<RequestFilter>,
        allow_local: bool,
        clock: Clock,
    ) -> TwResult<Self> {
        let mut parsed = Vec::new();
        for row in list_rows(profiles, "endpoints")? {
            parsed.push(EndpointProfile::from_json(row, allow_local)?);
        }
        Self::new(
            parsed,
            Policy::from_json(policy)?,
            fetcher,
            filter,
            allow_local,
            clock,
        )
    }

    pub fn policy(&self) -> Policy {
        self.policy
            .read()
            .unwrap_or_else(|e| e.into_inner())
            .clone()
    }

    pub fn set_selected(&self, selected: Option<String>) -> TwResult<()> {
        if let Some(id) = &selected {
            if !self.endpoints.iter().any(|e| &e.profile.id == id) {
                return Err(TwError::with_message(
                    code::INVALID_PROFILE,
                    "unknown profile id",
                ));
            }
        }
        self.policy
            .write()
            .unwrap_or_else(|e| e.into_inner())
            .selected = selected;
        Ok(())
    }

    pub fn has_enabled_endpoint(&self) -> bool {
        self.endpoints.iter().any(|e| e.profile.enabled)
    }

    pub fn set_active(&self, active: bool) {
        self.active.store(active, Ordering::SeqCst);
    }

    pub fn is_active(&self) -> bool {
        self.active.load(Ordering::SeqCst)
    }

    /// Endpoints to try, in order: the manually selected profile first, then (only with
    /// failover) the rest by priority. Without a selection the first by priority is used, and
    /// with failover all of them.
    ///
    /// With failover the endpoint that last resolved a stream is moved up to follow the
    /// selected one (or to the front when nothing is selected): what just worked is likelier
    /// to work again than whatever the priorities say, and the endpoints ahead of it are not
    /// asked to fail first. A manual selection still goes before it, and without failover only
    /// one endpoint is ever tried, so the memory changes nothing there.
    fn ordered(&self) -> Vec<&EndpointRuntime> {
        let policy = self.policy();
        let enabled: Vec<&EndpointRuntime> = self
            .endpoints
            .iter()
            .filter(|e| e.profile.enabled)
            .collect();
        let (mut list, selected_count) = match &policy.selected {
            Some(selected) => {
                let (mut chosen, rest): (Vec<_>, Vec<_>) = enabled
                    .into_iter()
                    .partition(|endpoint| &endpoint.profile.id == selected);
                let selected_count = chosen.len();
                if policy.auto_failover {
                    chosen.extend(rest);
                }
                (chosen, selected_count)
            }
            None => {
                let mut list = enabled;
                if !policy.auto_failover {
                    list.truncate(1);
                }
                (list, 0)
            }
        };
        if policy.auto_failover {
            let last = lock(&self.last_success).clone();
            if let Some(last) = last {
                if let Some(index) = list.iter().position(|e| e.profile.id == last) {
                    if index > selected_count {
                        let preferred = list.remove(index);
                        list.insert(selected_count, preferred);
                    }
                }
            }
        }
        list
    }

    pub fn statuses(&self) -> Vec<EndpointHealthStatus> {
        let now = (self.clock)();
        self.endpoints
            .iter()
            .map(|endpoint| {
                let breaker = lock(&endpoint.breaker);
                let stats = lock(&endpoint.stats);
                EndpointHealthStatus {
                    id: endpoint.profile.id.clone(),
                    name: endpoint.profile.name.clone(),
                    priority: endpoint.profile.priority,
                    enabled: endpoint.profile.enabled,
                    state: if endpoint.profile.enabled {
                        breaker.state(now).as_str().to_string()
                    } else {
                        "disabled".to_string()
                    },
                    consecutive_failures: breaker.consecutive_failures(),
                    cooldown_remaining_ms: breaker.cooldown_remaining_ms(now),
                    last_error: stats.last_error.clone(),
                    last_latency_ms: stats.last_latency_ms,
                    last_checked_at_ms: stats.last_checked_at_ms,
                    successes: stats.successes,
                    failures: stats.failures,
                }
            })
            .collect()
    }

    /// On-demand probe of every enabled endpoint that has a `healthUrl`. Does nothing (no
    /// network at all) while the provider is inactive.
    pub async fn check_health(&self) -> Vec<EndpointHealthStatus> {
        if !self.is_active() {
            return self.statuses();
        }
        for endpoint in self.endpoints.iter().filter(|e| e.profile.enabled) {
            let Some(health) = &endpoint.profile.health_url else {
                continue;
            };
            let Ok(url) = parse_url(health, self.allow_local, false) else {
                continue;
            };
            if !self.filter.evaluate(&url).allowed {
                continue;
            }
            let started = (self.clock)();
            let outcome = self
                .fetcher
                .get(FetchRequest {
                    url,
                    headers: vec![("accept".to_string(), "*/*".to_string())],
                    max_bytes: 4 * 1024,
                    timeout: Duration::from_millis(endpoint.profile.connect_timeout_ms.min(5_000)),
                })
                .await;
            let now = (self.clock)();
            let latency = now.saturating_sub(started);
            let healthy = matches!(&outcome, Ok(response) if response.status < 500);
            {
                let mut stats = lock(&endpoint.stats);
                stats.last_checked_at_ms = Some(now);
                stats.last_latency_ms = Some(latency);
                stats.last_error = match &outcome {
                    Ok(response) if response.status >= 500 => Some(code::SERVER_ERROR.to_string()),
                    Ok(_) => None,
                    Err(error) => Some(error.code.to_string()),
                };
            }
            let mut breaker = lock(&endpoint.breaker);
            if healthy {
                if breaker.state(now) == CircuitState::HalfOpen {
                    breaker.record_success();
                }
            } else {
                breaker.record_failure(now);
            }
        }
        self.statuses()
    }

    async fn fetch_playlist(
        &self,
        endpoint: &EndpointRuntime,
        url: &Url,
        headers: &[(String, String)],
        request: &ResolveRequest,
    ) -> TwResult<ResolvedPlaybackSource> {
        let timeout = Duration::from_millis(endpoint.profile.connect_timeout_ms);
        let response = self
            .fetcher
            .get(FetchRequest {
                url: url.clone(),
                headers: headers.to_vec(),
                max_bytes: MAX_PLAYLIST_BYTES,
                timeout,
            })
            .await?;
        if !(200..300).contains(&response.status) {
            return Err(crate::net::status_error(
                response.status,
                &Value::Null,
                None,
            ));
        }
        let (text, source_url) = match interpret_body(&response.body, url, self.allow_local)? {
            Interpreted::Playlist { text, uri } => (text, uri),
            Interpreted::Pointer { uri } => {
                match fetch_text(
                    self.fetcher.as_ref(),
                    &self.filter,
                    &uri,
                    headers.to_vec(),
                    timeout,
                )
                .await
                {
                    Ok(text) => (text, uri),
                    // Parsing the variants is best effort: a pointer the player can open
                    // itself still resolves, with a single source variant and a warning.
                    Err(error) if error.code != code::BLOCKED => {
                        let mut metadata = fresh_metadata("custom", Some(&endpoint.profile.id));
                        metadata.warnings.push("variants_unavailable".to_string());
                        return Ok(pointer_only_source(
                            uri.to_string(),
                            request,
                            endpoint.profile.headers.clone(),
                            metadata,
                        ));
                    }
                    Err(error) => return Err(error),
                }
            }
        };
        let info = parse_playlist(&text, Some(&source_url))?;
        Ok(build_source(
            source_url.to_string(),
            &info,
            true,
            None,
            request,
            endpoint.profile.headers.clone(),
            fresh_metadata("custom", Some(&endpoint.profile.id)),
        ))
    }

    /// One endpoint: bounded retries with exponential backoff. The breaker is told once, after
    /// the retries are used up.
    async fn try_endpoint(
        &self,
        endpoint: &EndpointRuntime,
        channel: &str,
        request: &ResolveRequest,
        attempts: &mut u32,
    ) -> TwResult<ResolvedPlaybackSource> {
        let prepared = expand_endpoint_url(&endpoint.profile.url, channel)
            .and_then(|expanded| parse_url(&expanded, self.allow_local, false));
        let url = match prepared {
            Ok(url) => url,
            Err(error) => {
                // A half-open probe slot must not stay reserved by a request that never ran.
                lock(&endpoint.breaker).release();
                return Err(error);
            }
        };
        if !self.filter.evaluate(&url).allowed {
            lock(&endpoint.breaker).release();
            return Err(TwError::new(code::BLOCKED));
        }
        // Only the allowlisted profile headers and the fixed Accept header are sent: there is
        // no Authorization, Cookie or user-identifying header anywhere in this path.
        let mut headers: Vec<(String, String)> = endpoint
            .profile
            .headers
            .iter()
            .map(|(name, value)| (name.clone(), value.clone()))
            .collect();
        headers.push(("accept".to_string(), ACCEPT_HEADER.to_string()));
        let policy = self.policy();
        let mut retry: u32 = 0;
        loop {
            *attempts += 1;
            let started = (self.clock)();
            match self.fetch_playlist(endpoint, &url, &headers, request).await {
                Ok(source) => {
                    let now = (self.clock)();
                    lock(&endpoint.breaker).record_success();
                    let mut stats = lock(&endpoint.stats);
                    stats.successes += 1;
                    stats.last_error = None;
                    stats.last_latency_ms = Some(now.saturating_sub(started));
                    stats.last_checked_at_ms = Some(now);
                    drop(stats);
                    *lock(&self.last_success) = Some(endpoint.profile.id.clone());
                    return Ok(source);
                }
                Err(error) if error.code == code::NOT_FOUND => {
                    // The endpoint answered; the channel simply is not there.
                    lock(&endpoint.breaker).record_success();
                    return Err(error);
                }
                Err(error) => {
                    let transient = is_retryable(&error) && error.code != code::RATE_LIMITED;
                    if transient && retry < policy.max_retries {
                        let delay = backoff_ms(
                            retry,
                            policy.retry_base_ms,
                            policy.retry_cap_ms,
                            jitter_unit(),
                        );
                        tokio::time::sleep(Duration::from_millis(delay)).await;
                        retry += 1;
                        continue;
                    }
                    let now = (self.clock)();
                    lock(&endpoint.breaker).record_failure(now);
                    let mut stats = lock(&endpoint.stats);
                    stats.failures += 1;
                    stats.last_error = Some(error.code.to_string());
                    stats.last_checked_at_ms = Some(now);
                    return Err(error);
                }
            }
        }
    }
}

impl StreamResolver for CustomEndpointResolver {
    fn name(&self) -> &'static str {
        "custom"
    }

    fn resolve<'a>(
        &'a self,
        request: &'a ResolveRequest,
    ) -> BoxFuture<'a, TwResult<ResolvedPlaybackSource>> {
        Box::pin(async move {
            let channel = match &request.target {
                ResolveTarget::Live(channel) => channel.clone(),
                _ => {
                    return Err(TwError::with_message(
                        code::UNSUPPORTED_KIND,
                        "custom endpoints resolve live channels only",
                    ));
                }
            };
            if !valid_login(&channel) {
                return Err(TwError::new(code::INVALID_CHANNEL));
            }
            let candidates = self.ordered();
            if candidates.is_empty() {
                return Err(TwError::new(code::NO_ENDPOINT));
            }
            let mut failures: Vec<EndpointFailure> = Vec::new();
            let mut last_status: Option<u16> = None;
            let mut attempts: u32 = 0;
            for endpoint in candidates {
                let now = (self.clock)();
                if !lock(&endpoint.breaker).allow(now) {
                    failures.push(EndpointFailure::circuit_open(&endpoint.profile.id));
                    continue;
                }
                match self
                    .try_endpoint(endpoint, &channel, request, &mut attempts)
                    .await
                {
                    Ok(mut source) => {
                        source.recovery_metadata.attempts = attempts;
                        source.recovery_metadata.failover_from =
                            failures.iter().map(ToString::to_string).collect();
                        return Ok(source);
                    }
                    Err(error)
                        if error.code == code::NOT_FOUND || error.code == code::INVALID_CHANNEL =>
                    {
                        return Err(error);
                    }
                    Err(error) => {
                        last_status = error.status.or(last_status);
                        failures.push(EndpointFailure::new(&endpoint.profile.id, &error));
                    }
                }
            }
            let only_open = failures
                .iter()
                .all(|failure| failure.code == code::CIRCUIT_OPEN);
            let error_code = if only_open {
                code::CIRCUIT_OPEN
            } else {
                code::ENDPOINT_FAILED
            };
            let summary: Vec<String> = failures.iter().map(ToString::to_string).collect();
            let mut err = TwError::with_message(error_code, &summary.join(" "));
            if let Some(status) = last_status {
                err = err.status(status);
            }
            Err(err)
        })
    }
}

// ----------------------------------------------------------------- direct resolver

/// Where direct playback comes from while its gate is open. The production implementation is
/// `crate::gql::DirectPlayback`; tests install their own.
pub trait DirectPlaybackProvider: Send + Sync {
    fn resolve<'a>(
        &'a self,
        request: &'a ResolveRequest,
    ) -> BoxFuture<'a, TwResult<ResolvedPlaybackSource>>;
}

/// Gated direct Twitch playback. Disabled by default, and while it is disabled the provider is
/// not called: no request is made, not even a probe. There is no WebView fallback here.
pub struct AuthorizedDirectResolver {
    enabled: AtomicBool,
    provider: RwLock<Option<Arc<dyn DirectPlaybackProvider>>>,
}

impl AuthorizedDirectResolver {
    pub fn new(enabled: bool) -> Self {
        Self {
            enabled: AtomicBool::new(enabled),
            provider: RwLock::new(None),
        }
    }

    pub fn set_enabled(&self, enabled: bool) {
        self.enabled.store(enabled, Ordering::SeqCst);
    }

    pub fn is_enabled(&self) -> bool {
        self.enabled.load(Ordering::SeqCst)
    }

    pub fn set_provider(&self, provider: Option<Arc<dyn DirectPlaybackProvider>>) {
        *self.provider.write().unwrap_or_else(|e| e.into_inner()) = provider;
    }
}

impl StreamResolver for AuthorizedDirectResolver {
    fn name(&self) -> &'static str {
        "direct"
    }

    fn resolve<'a>(
        &'a self,
        request: &'a ResolveRequest,
    ) -> BoxFuture<'a, TwResult<ResolvedPlaybackSource>> {
        Box::pin(async move {
            if !self.is_enabled() {
                return Err(TwError::with_message(
                    code::AUTHORIZATION_REQUIRED,
                    "direct playback is switched off",
                ));
            }
            let provider = self
                .provider
                .read()
                .unwrap_or_else(|e| e.into_inner())
                .clone();
            match provider {
                Some(provider) => provider.resolve(request).await,
                None => Err(TwError::with_message(
                    code::DIRECT_UNAVAILABLE,
                    "no direct playback provider is installed",
                )),
            }
        })
    }
}

// ----------------------------------------------------------------------------- hub

/// Whether the user's endpoints having failed with `error` leaves room for the next source: the
/// endpoints are exhausted or unusable for this target, as opposed to a request that is wrong.
fn falls_through(error: &TwError) -> bool {
    matches!(
        error.code,
        code::ENDPOINT_FAILED
            | code::CIRCUIT_OPEN
            | code::NO_ENDPOINT
            | code::UNSUPPORTED_KIND
            | code::NOT_FOUND
    )
}

/// The entries (`id:code[:status]`) of the endpoints' failure, one per endpoint that was asked, as
/// the endpoint resolver wrote them: they are what tells which proxy failed, and how. Only the two
/// codes whose message is that list are split; any other error (no endpoint is configured, the
/// target is not a live channel) is one entry of its own, because its message is prose.
fn proxy_entries(proxies: &TwError) -> Vec<String> {
    match (proxies.code, proxies.message.as_deref()) {
        (code::ENDPOINT_FAILED | code::CIRCUIT_OPEN, Some(entries))
            if !entries.trim().is_empty() =>
        {
            entries.split_whitespace().map(str::to_string).collect()
        }
        _ => vec![EndpointFailure::new("custom", proxies).to_string()],
    }
}

/// The error of an `auto` resolve in which the endpoints and then the direct provider failed.
/// Dart picks the actionable reason out of the `source:code[:status]` entries (the same shape the
/// endpoint failures use), so every source that failed contributes its own entries: each proxy as
/// the endpoint resolver reported it, then the direct one last. Folding the proxies into one
/// `custom:endpoint_failed` entry would drop what Dart reads and make a geoblock by Twitch read
/// like a proxy's refusal. A definitive answer about the channel itself stands on its own.
fn merge_failures(proxies: &TwError, direct: TwError) -> TwError {
    if matches!(
        direct.code,
        code::NOT_FOUND | code::INVALID_CHANNEL | code::CANCELLED
    ) {
        return direct;
    }
    let mut entries = proxy_entries(proxies);
    entries.push(EndpointFailure::new("direct", &direct).to_string());
    let merged = TwError::with_message(code::ENDPOINT_FAILED, &entries.join(" "));
    match direct.status.or(proxies.status) {
        Some(status) => merged.status(status),
        None => merged,
    }
}

/// Owns the three resolvers and the optional periodic health task.
pub struct ResolverHub {
    fixture: RwLock<Option<Arc<ControlledFixtureResolver>>>,
    custom: RwLock<Option<Arc<CustomEndpointResolver>>>,
    direct: AuthorizedDirectResolver,
    fetcher: Arc<dyn Fetcher>,
    filter: Arc<RequestFilter>,
    events: Arc<EventHub>,
    active: AtomicBool,
    health_task: Mutex<Option<tokio::task::JoinHandle<()>>>,
}

impl ResolverHub {
    pub fn new(
        fetcher: Arc<dyn Fetcher>,
        filter: Arc<RequestFilter>,
        events: Arc<EventHub>,
    ) -> Self {
        Self {
            fixture: RwLock::new(None),
            custom: RwLock::new(None),
            direct: AuthorizedDirectResolver::new(false),
            fetcher,
            filter,
            events,
            active: AtomicBool::new(false),
            health_task: Mutex::new(None),
        }
    }

    pub fn set_direct_enabled(&self, enabled: bool) {
        self.direct.set_enabled(enabled);
    }

    pub fn set_direct_provider(&self, provider: Arc<dyn DirectPlaybackProvider>) {
        self.direct.set_provider(Some(provider));
    }

    fn custom(&self) -> Option<Arc<CustomEndpointResolver>> {
        self.custom
            .read()
            .unwrap_or_else(|e| e.into_inner())
            .clone()
    }

    fn fixture(&self) -> Option<Arc<ControlledFixtureResolver>> {
        self.fixture
            .read()
            .unwrap_or_else(|e| e.into_inner())
            .clone()
    }

    /// Replaces the sections present in `req` (`fixtures`, `endpoints` with `policy`).
    ///
    /// The `endpoints` list is replaced as a whole. An empty one leaves no endpoints, and so
    /// does one the core refuses: endpoints the user replaced are never asked again, and their
    /// health probes stop.
    pub fn configure(&self, req: &Value, allow_local: bool) -> TwResult<Value> {
        if let Some(rows) = req.get("fixtures") {
            let resolver = ControlledFixtureResolver::from_json(
                rows,
                self.fetcher.clone(),
                self.filter.clone(),
                allow_local,
            )?;
            *self.fixture.write().unwrap_or_else(|e| e.into_inner()) = Some(Arc::new(resolver));
        }
        if let Some(rows) = req.get("endpoints") {
            let (next, refused) = match self.endpoint_resolver(rows, req.get("policy"), allow_local)
            {
                Ok(next) => (next, Ok(())),
                Err(error) => (None, Err(error)),
            };
            *self.custom.write().unwrap_or_else(|e| e.into_inner()) = next;
            self.restart_health_task();
            refused?;
        }
        Ok(self.summary())
    }

    /// The resolver for an `endpoints` list, or none for an empty one. Anything that is not a
    /// list is refused like any other list the core cannot use.
    fn endpoint_resolver(
        &self,
        rows: &Value,
        policy: Option<&Value>,
        allow_local: bool,
    ) -> TwResult<Option<Arc<CustomEndpointResolver>>> {
        if rows.as_array().is_some_and(Vec::is_empty) {
            return Ok(None);
        }
        let empty = json!({});
        let resolver = CustomEndpointResolver::from_json(
            rows,
            policy.unwrap_or(&empty),
            self.fetcher.clone(),
            self.filter.clone(),
            allow_local,
            system_clock(),
        )?;
        resolver.set_active(self.active.load(Ordering::SeqCst));
        Ok(Some(Arc::new(resolver)))
    }

    pub fn summary(&self) -> Value {
        json!({
            "fixtures": self.fixture().map(|f| f.len()).unwrap_or(0),
            "endpoints": self.custom().map(|c| c.statuses().len()).unwrap_or(0),
            "active": self.active.load(Ordering::SeqCst),
        })
    }

    pub fn select_profile(&self, profile: Option<String>) -> TwResult<Value> {
        let custom = self
            .custom()
            .ok_or_else(|| TwError::new(code::NO_ENDPOINT))?;
        custom.set_selected(profile)?;
        Ok(self.summary())
    }

    pub async fn resolve(
        &self,
        which: &str,
        request: &ResolveRequest,
    ) -> TwResult<ResolvedPlaybackSource> {
        match which {
            "fixture" => match self.fixture() {
                Some(fixture) => fixture.resolve(request).await,
                None => Err(TwError::new(code::NO_ENDPOINT)),
            },
            "custom" => match self.custom() {
                Some(custom) => custom.resolve(request).await,
                None => Err(TwError::new(code::NO_ENDPOINT)),
            },
            "direct" => self.direct.resolve(request).await,
            "auto" => {
                if let Some(fixture) = self.fixture() {
                    if fixture.has(&request.target) {
                        return fixture.resolve(request).await;
                    }
                }
                let mut proxies: Option<TwError> = None;
                if let Some(custom) = self.custom() {
                    if custom.has_enabled_endpoint() {
                        match custom.resolve(request).await {
                            Ok(source) => return Ok(source),
                            // The next source is tried only while the direct gate is open.
                            // Otherwise the endpoints' failure is the answer, unchanged, and
                            // nothing else is contacted.
                            Err(error) if self.direct.is_enabled() && falls_through(&error) => {
                                proxies = Some(error);
                            }
                            Err(error) => return Err(error),
                        }
                    }
                }
                match (self.direct.resolve(request).await, proxies) {
                    (Ok(mut source), Some(failure)) => {
                        source.recovery_metadata.attempts += 1;
                        source
                            .recovery_metadata
                            .failover_from
                            .extend(proxy_entries(&failure));
                        Ok(source)
                    }
                    (Ok(source), None) => Ok(source),
                    (Err(error), Some(failure)) => Err(merge_failures(&failure, error)),
                    (Err(error), None) => Err(error),
                }
            }
            _ => Err(TwError::with_message(
                code::INVALID_REQUEST,
                "resolver must be fixture, custom, direct or auto",
            )),
        }
    }

    /// Provider activity gate. While inactive nothing probes the network and the periodic
    /// health task does not exist.
    pub fn set_active(&self, active: bool) -> Value {
        self.active.store(active, Ordering::SeqCst);
        self.events.set_provider_active(active);
        if let Some(custom) = self.custom() {
            custom.set_active(active);
        }
        self.restart_health_task();
        self.summary()
    }

    pub async fn health(&self, check: bool) -> Value {
        let active = self.active.load(Ordering::SeqCst);
        let Some(custom) = self.custom() else {
            return json!({"active": active, "checked": false, "endpoints": []});
        };
        let checked = check && active;
        let statuses = if checked {
            custom.check_health().await
        } else {
            custom.statuses()
        };
        json!({"active": active, "checked": checked, "endpoints": statuses})
    }

    fn restart_health_task(&self) {
        let mut slot = lock(&self.health_task);
        if let Some(task) = slot.take() {
            task.abort();
        }
        if !self.active.load(Ordering::SeqCst) {
            return;
        }
        let Some(custom) = self.custom() else {
            return;
        };
        let interval = custom.policy().health_interval_ms;
        if interval == 0 {
            return;
        }
        let events = self.events.clone();
        *slot = Some(tokio::spawn(async move {
            loop {
                tokio::time::sleep(Duration::from_millis(interval)).await;
                if !custom.is_active() {
                    break;
                }
                let statuses = custom.check_health().await;
                events.push_health(json!({"endpoints": statuses}));
            }
        }));
    }

    pub fn shutdown(&self) {
        self.active.store(false, Ordering::SeqCst);
        if let Some(task) = lock(&self.health_task).take() {
            task.abort();
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::net::FetchResponse;
    use std::collections::VecDeque;
    use std::sync::atomic::AtomicU64;

    const MASTER: &str = "#EXTM3U\n#EXT-X-MEDIA:TYPE=VIDEO,GROUP-ID=\"chunked\",NAME=\"1080p60 (source)\"\n#EXT-X-STREAM-INF:BANDWIDTH=8000000,RESOLUTION=1920x1080,CODECS=\"avc1.64002A,mp4a.40.2\",VIDEO=\"chunked\",FRAME-RATE=60.000\nhttps://cdn.example/1080.m3u8\n#EXT-X-STREAM-INF:BANDWIDTH=160000,CODECS=\"mp4a.40.2\",VIDEO=\"audio_only\"\nhttps://cdn.example/audio.m3u8\n";
    const MEDIA_LIVE: &str = "#EXTM3U\n#EXT-X-TARGETDURATION:2\n#EXTINF:2,\nhttps://cdn.example/0.ts\n#EXTINF:2,\nhttps://cdn.example/1.ts\n";
    const VOD: &str = "#EXTM3U\n#EXT-X-PLAYLIST-TYPE:VOD\n#EXT-X-TARGETDURATION:4\n#EXTINF:4,\nhttps://cdn.example/0.ts\n#EXT-X-ENDLIST\n";

    fn playlist(text: &str) -> TwResult<FetchResponse> {
        Ok(FetchResponse {
            status: 200,
            body: text.as_bytes().to_vec(),
            content_type: Some("application/vnd.apple.mpegurl".to_string()),
        })
    }

    fn status(code: u16) -> TwResult<FetchResponse> {
        Ok(FetchResponse {
            status: code,
            body: Vec::new(),
            content_type: None,
        })
    }

    struct Scripted {
        url_part: String,
        responses: Mutex<VecDeque<TwResult<FetchResponse>>>,
    }

    /// One recorded request: its URL and headers.
    type RecordedCall = (String, Vec<(String, String)>);

    /// Scripted transport: no sockets. Records every request it receives.
    struct FakeFetcher {
        script: Vec<Scripted>,
        calls: Mutex<Vec<RecordedCall>>,
    }

    impl FakeFetcher {
        fn new(rules: Vec<(&str, Vec<TwResult<FetchResponse>>)>) -> Arc<Self> {
            Arc::new(Self {
                script: rules
                    .into_iter()
                    .map(|(part, responses)| Scripted {
                        url_part: part.to_string(),
                        responses: Mutex::new(responses.into()),
                    })
                    .collect(),
                calls: Mutex::new(Vec::new()),
            })
        }

        fn urls(&self) -> Vec<String> {
            lock(&self.calls)
                .iter()
                .map(|(url, _)| url.clone())
                .collect()
        }
    }

    impl Fetcher for FakeFetcher {
        fn get<'a>(&'a self, request: FetchRequest) -> BoxFuture<'a, TwResult<FetchResponse>> {
            Box::pin(async move {
                lock(&self.calls).push((request.url.to_string(), request.headers.clone()));
                for rule in &self.script {
                    if request.url.as_str().contains(&rule.url_part) {
                        let mut queue = lock(&rule.responses);
                        return if queue.len() > 1 {
                            queue
                                .pop_front()
                                .unwrap_or_else(|| Err(TwError::new(code::NETWORK)))
                        } else {
                            queue
                                .front()
                                .cloned()
                                .unwrap_or_else(|| Err(TwError::new(code::NETWORK)))
                        };
                    }
                }
                Err(TwError::new(code::NETWORK))
            })
        }
    }

    fn profile(id: &str, url: &str, priority: i32) -> EndpointProfile {
        EndpointProfile::from_json(
            &json!({"id": id, "url": url, "priority": priority, "connectTimeoutMs": 500}),
            true,
        )
        .unwrap()
    }

    fn fast_policy() -> Policy {
        Policy {
            auto_failover: true,
            max_retries: 1,
            retry_base_ms: 1,
            retry_cap_ms: 2,
            failure_threshold: 2,
            cooldown_ms: 1_000,
            ..Policy::default()
        }
    }

    fn resolver(
        fetcher: Arc<FakeFetcher>,
        profiles: Vec<EndpointProfile>,
        policy: Policy,
        clock: Arc<AtomicU64>,
    ) -> CustomEndpointResolver {
        let ticks = clock.clone();
        CustomEndpointResolver::new(
            profiles,
            policy,
            fetcher,
            Arc::new(RequestFilter::new()),
            true,
            Arc::new(move || ticks.load(Ordering::SeqCst)),
        )
        .unwrap()
    }

    fn live(channel: &str) -> ResolveRequest {
        ResolveRequest {
            target: ResolveTarget::Live(channel.to_string()),
            preferred_quality: None,
            audio_only: false,
        }
    }

    fn header<'a>(headers: &'a [(String, String)], name: &str) -> Option<&'a str> {
        headers
            .iter()
            .find(|(key, _)| key.eq_ignore_ascii_case(name))
            .map(|(_, value)| value.as_str())
    }

    #[test]
    fn bare_base_urls_expand_to_the_live_path_with_the_fixed_query() {
        let expected = |base: &str| format!("{base}/live/somechannel?{BARE_BASE_QUERY}");
        assert_eq!(
            expand_endpoint_url("https://resolver.example.com", "somechannel").unwrap(),
            expected("https://resolver.example.com")
        );
        assert_eq!(
            expand_endpoint_url("https://resolver.example.com/", "somechannel").unwrap(),
            expected("https://resolver.example.com")
        );
        assert_eq!(
            expand_endpoint_url("https://resolver.example.com/api/v2/", "somechannel").unwrap(),
            expected("https://resolver.example.com/api/v2")
        );
        assert_eq!(
            expand_endpoint_url("http://127.0.0.1:8080", "Chan_9").unwrap(),
            format!("http://127.0.0.1:8080/live/Chan_9?{BARE_BASE_QUERY}")
        );
        assert!(BARE_BASE_QUERY.contains("allow_source=true"));
        assert!(BARE_BASE_QUERY.contains("allow_audio_only=true"));
        assert!(BARE_BASE_QUERY.contains("fast_bread=true"));
    }

    #[test]
    fn explicit_templates_substitute_both_placeholder_forms() {
        assert_eq!(
            expand_endpoint_url("https://r.example/play/$channelName/index.m3u8?x=1", "abc")
                .unwrap(),
            "https://r.example/play/abc/index.m3u8?x=1"
        );
        assert_eq!(
            expand_endpoint_url("https://r.example/play/{channelName}.m3u8", "abc").unwrap(),
            "https://r.example/play/abc.m3u8"
        );
        assert_eq!(
            expand_endpoint_url("https://r.example/{channelName}?c=$channelName", "abc").unwrap(),
            "https://r.example/abc?c=abc"
        );
    }

    #[test]
    fn invalid_channels_and_ambiguous_templates_are_rejected() {
        let long = "a".repeat(65);
        for channel in [
            "",
            "a/b",
            "a?x=1",
            "a b",
            "../x",
            "a#b",
            "a%2Fb",
            "ünï",
            long.as_str(),
        ] {
            let error =
                expand_endpoint_url("https://r.example/{channelName}", channel).unwrap_err();
            assert_eq!(error.code, code::INVALID_CHANNEL, "{channel:?}");
            let error = expand_endpoint_url("https://r.example", channel).unwrap_err();
            assert_eq!(error.code, code::INVALID_CHANNEL, "{channel:?}");
        }
        for template in [
            "https://r.example/live?token=1",
            "https://r.example/#frag",
            "https://{channelName}.r.example/",
            "https://$channelName.r.example/path",
            "not a url",
        ] {
            let error = expand_endpoint_url(template, "abc").unwrap_err();
            assert_eq!(error.code, code::INVALID_PROFILE, "{template}");
        }
    }

    #[test]
    fn profiles_reject_credential_headers_and_insecure_urls() {
        for name in [
            "Authorization",
            "cookie",
            "X-Api-Key",
            "Proxy-Authorization",
            "Accept",
        ] {
            let row = json!({"id": "p", "url": "https://r.example", "headers": {name: "v"}});
            let error = EndpointProfile::from_json(&row, false).unwrap_err();
            assert_eq!(error.code, code::INVALID_PROFILE, "{name}");
        }
        let ok = json!({"id": "p", "url": "https://r.example", "headers": {"User-Agent": "x", "Referer": "https://a"}});
        let profile = EndpointProfile::from_json(&ok, false).unwrap();
        assert_eq!(
            profile.headers.get("user-agent").map(String::as_str),
            Some("x")
        );
        let bad_value = json!({"id": "p", "url": "https://r.example", "headers": {"referer": "a\r\nCookie: x"}});
        assert!(EndpointProfile::from_json(&bad_value, false).is_err());
        let insecure = json!({"id": "p", "url": "http://r.example"});
        assert_eq!(
            EndpointProfile::from_json(&insecure, true)
                .unwrap_err()
                .code,
            code::INSECURE_URL
        );
        let local = json!({"id": "p", "url": "http://127.0.0.1:9"});
        assert_eq!(
            EndpointProfile::from_json(&local, false).unwrap_err().code,
            code::INSECURE_URL
        );
        assert!(EndpointProfile::from_json(&local, true).is_ok());
        assert!(
            EndpointProfile::from_json(&json!({"id": "bad id", "url": "https://r.example"}), false)
                .is_err()
        );
        assert!(
            EndpointProfile::from_json(
                &json!({"id": "p", "url": "https://r.example", "connectTimeoutMs": 5}),
                false
            )
            .is_err()
        );
    }

    #[test]
    fn circuit_breaker_opens_cools_down_and_probes_once() {
        let mut breaker = CircuitBreaker::new(2, 1_000);
        assert_eq!(breaker.state(0), CircuitState::Closed);
        assert!(breaker.allow(0));
        breaker.record_failure(10);
        assert_eq!(breaker.state(10), CircuitState::Closed, "below threshold");
        breaker.record_failure(20);
        assert_eq!(breaker.state(20), CircuitState::Open);
        assert!(!breaker.allow(500));
        assert_eq!(breaker.cooldown_remaining_ms(520), 500);
        assert_eq!(breaker.state(1_020), CircuitState::HalfOpen);
        assert!(breaker.allow(1_020), "one probe");
        assert!(
            !breaker.allow(1_021),
            "no second probe while one is in flight"
        );
        breaker.record_failure(1_030);
        assert_eq!(
            breaker.state(1_030),
            CircuitState::Open,
            "a failed probe re-opens at once"
        );
        assert!(breaker.allow(2_100));
        breaker.record_success();
        assert_eq!(breaker.state(2_100), CircuitState::Closed);
        assert_eq!(breaker.consecutive_failures(), 0);
        breaker.record_failure(3_000);
        breaker.release();
        assert!(
            breaker.allow(3_001),
            "closed again, a single failure stays below the threshold"
        );
    }

    #[tokio::test]
    async fn custom_resolver_sends_no_credentials_and_the_fixed_accept_header() {
        let fetcher = FakeFetcher::new(vec![("resolver.example", vec![playlist(MASTER)])]);
        let row = json!({"id": "a", "url": "https://resolver.example", "headers": {"User-Agent": "fushi-test", "Referer": "https://app.example/"}});
        let profile = EndpointProfile::from_json(&row, false).unwrap();
        let resolver = CustomEndpointResolver::new(
            vec![profile],
            Policy::default(),
            fetcher.clone(),
            Arc::new(RequestFilter::new()),
            false,
            system_clock(),
        )
        .unwrap();
        let source = resolver.resolve(&live("somechannel")).await.unwrap();
        assert_eq!(
            source.source_uri,
            format!("https://resolver.example/live/somechannel?{BARE_BASE_QUERY}")
        );
        assert_eq!(source.media_type, "hls");
        assert!(source.is_live && !source.is_vod);
        assert_eq!(source.recovery_metadata.resolver, "custom");
        assert_eq!(source.recovery_metadata.endpoint_id.as_deref(), Some("a"));
        assert_eq!(source.quality_variants[0].label, "1080p60 (source)");
        assert!(source.capabilities.supports_audio_only);
        assert!(source.capabilities.is_live && source.capabilities.has_live_edge);
        assert_eq!(
            source.headers.get("referer").map(String::as_str),
            Some("https://app.example/")
        );
        assert_eq!(source.session_id.len(), 16);

        let calls = lock(&fetcher.calls);
        assert_eq!(calls.len(), 1);
        let headers = &calls[0].1;
        assert_eq!(header(headers, "accept"), Some(ACCEPT_HEADER));
        assert_eq!(header(headers, "user-agent"), Some("fushi-test"));
        for forbidden in [
            "authorization",
            "cookie",
            "client-id",
            "x-user-id",
            "proxy-authorization",
        ] {
            assert!(
                header(headers, forbidden).is_none(),
                "{forbidden} must never be sent"
            );
        }
        for (_, value) in headers {
            assert!(!value.to_ascii_lowercase().contains("oauth"));
            assert!(!value.to_ascii_lowercase().contains("bearer"));
        }
    }

    #[tokio::test]
    async fn custom_resolver_uses_explicit_templates_and_rejects_bad_channels_before_any_request() {
        let fetcher = FakeFetcher::new(vec![("play", vec![playlist(MASTER)])]);
        let p1 = profile(
            "t1",
            "https://resolver.example/play/$channelName/index.m3u8",
            0,
        );
        let p2 = profile(
            "t2",
            "https://resolver.example/play2/{channelName}/index.m3u8",
            1,
        );
        let clock = Arc::new(AtomicU64::new(0));
        let resolver = resolver(fetcher.clone(), vec![p1, p2], fast_policy(), clock);
        let source = resolver.resolve(&live("abc_9")).await.unwrap();
        assert_eq!(
            source.source_uri,
            "https://resolver.example/play/abc_9/index.m3u8"
        );
        for bad in ["a/b", "a?x=1", "", "x y"] {
            let error = resolver
                .resolve(&ResolveRequest {
                    target: ResolveTarget::Live(bad.to_string()),
                    preferred_quality: None,
                    audio_only: false,
                })
                .await
                .unwrap_err();
            assert_eq!(error.code, code::INVALID_CHANNEL, "{bad:?}");
        }
        assert_eq!(
            fetcher.urls().len(),
            1,
            "invalid channels never reach the network"
        );
        let vod = ResolveRequest {
            target: ResolveTarget::Vod("123".into()),
            preferred_quality: None,
            audio_only: false,
        };
        assert_eq!(
            resolver.resolve(&vod).await.unwrap_err().code,
            code::UNSUPPORTED_KIND
        );
    }

    #[tokio::test]
    async fn priority_order_manual_selection_and_failover() {
        let fetcher = FakeFetcher::new(vec![
            ("/high/", vec![status(503)]),
            ("/mid/", vec![playlist(MEDIA_LIVE)]),
            ("/low/", vec![playlist(MASTER)]),
        ]);
        let profiles = vec![
            profile("low", "https://r.example/low/{channelName}", 30),
            profile("high", "https://r.example/high/{channelName}", 10),
            profile("mid", "https://r.example/mid/{channelName}", 20),
        ];
        let clock = Arc::new(AtomicU64::new(0));
        // Priority order with failover: the failing "high" is skipped, "mid" answers.
        let auto = resolver(
            fetcher.clone(),
            profiles.clone(),
            fast_policy(),
            clock.clone(),
        );
        let source = auto.resolve(&live("abc")).await.unwrap();
        assert_eq!(source.recovery_metadata.endpoint_id.as_deref(), Some("mid"));
        assert_eq!(
            source.recovery_metadata.failover_from,
            vec!["high:server_error:503".to_string()],
            "an HTTP failure keeps its status after the code"
        );
        assert_eq!(
            source.quality_variants.len(),
            1,
            "a media playlist yields one source variant"
        );
        assert_eq!(
            source.recovery_metadata.attempts, 3,
            "two tries for high plus one for mid"
        );

        // Manual selection first, then the rest by priority.
        let mut manual = fast_policy();
        manual.selected = Some("low".to_string());
        let resolver_manual = resolver(fetcher.clone(), profiles.clone(), manual, clock.clone());
        let source = resolver_manual.resolve(&live("abc")).await.unwrap();
        assert_eq!(source.recovery_metadata.endpoint_id.as_deref(), Some("low"));
        assert!(source.recovery_metadata.failover_from.is_empty());

        // Without failover only the selected (or first by priority) endpoint is used.
        let mut strict = fast_policy();
        strict.auto_failover = false;
        let first_only = resolver(
            fetcher.clone(),
            profiles.clone(),
            strict.clone(),
            clock.clone(),
        );
        let error = first_only.resolve(&live("abc")).await.unwrap_err();
        assert_eq!(error.code, code::ENDPOINT_FAILED);
        assert_eq!(error.status, Some(503));
        assert_eq!(error.message.as_deref(), Some("high:server_error:503"));
        strict.selected = Some("mid".to_string());
        let selected_only = resolver(fetcher.clone(), profiles, strict, clock);
        assert!(selected_only.resolve(&live("abc")).await.is_ok());
        selected_only.set_selected(Some("high".into())).unwrap();
        assert_eq!(
            selected_only.resolve(&live("abc")).await.unwrap_err().code,
            code::ENDPOINT_FAILED
        );
        assert!(selected_only.set_selected(Some("nope".into())).is_err());
    }

    /// A policy whose endpoints are tried once each and whose breakers stay shut, so the order of
    /// the requests is the only thing a test sees.
    fn one_try_policy() -> Policy {
        let mut policy = fast_policy();
        policy.max_retries = 0;
        policy.failure_threshold = 50;
        policy
    }

    #[tokio::test]
    async fn the_endpoint_that_last_worked_is_tried_first_with_failover() {
        let fetcher = FakeFetcher::new(vec![
            ("/high/", vec![status(503)]),
            ("/mid/", vec![status(503)]),
            ("/low/", vec![playlist(MASTER)]),
        ]);
        let profiles = vec![
            profile("high", "https://r.example/high/{channelName}", 10),
            profile("mid", "https://r.example/mid/{channelName}", 20),
            profile("low", "https://r.example/low/{channelName}", 30),
        ];
        let clock = Arc::new(AtomicU64::new(0));
        let resolver = resolver(fetcher.clone(), profiles, one_try_policy(), clock);

        let first = resolver.resolve(&live("abc")).await.unwrap();
        assert_eq!(first.recovery_metadata.endpoint_id.as_deref(), Some("low"));
        assert_eq!(
            first.recovery_metadata.failover_from,
            vec![
                "high:server_error:503".to_string(),
                "mid:server_error:503".to_string()
            ],
            "nothing has worked yet, so priority decides"
        );
        let asked = fetcher.urls().len();
        assert_eq!(asked, 3);

        // The next session starts with what worked: nothing ahead of it has to fail again.
        let second = resolver.resolve(&live("abc")).await.unwrap();
        assert_eq!(second.recovery_metadata.endpoint_id.as_deref(), Some("low"));
        assert!(second.recovery_metadata.failover_from.is_empty());
        let urls = fetcher.urls();
        assert_eq!(
            urls.len(),
            asked + 1,
            "one request, to the endpoint that worked"
        );
        assert!(urls[asked].contains("/low/"));
    }

    #[tokio::test]
    async fn the_memory_follows_the_latest_success() {
        // "a" answers once and then fails; "b" always answers.
        let fetcher = FakeFetcher::new(vec![
            ("/a/", vec![playlist(MASTER), status(503)]),
            ("/b/", vec![playlist(MASTER)]),
        ]);
        let profiles = vec![
            profile("a", "https://r.example/a/{channelName}", 10),
            profile("b", "https://r.example/b/{channelName}", 20),
        ];
        let clock = Arc::new(AtomicU64::new(0));
        let resolver = resolver(fetcher.clone(), profiles, one_try_policy(), clock);

        let first = resolver.resolve(&live("abc")).await.unwrap();
        assert_eq!(first.recovery_metadata.endpoint_id.as_deref(), Some("a"));
        // "a" is tried first again, fails, and "b" takes over...
        let second = resolver.resolve(&live("abc")).await.unwrap();
        assert_eq!(second.recovery_metadata.endpoint_id.as_deref(), Some("b"));
        assert_eq!(
            second.recovery_metadata.failover_from,
            vec!["a:server_error:503".to_string()]
        );
        // ...and from then on "b" goes first, so the failing "a" is not asked at all.
        let asked = fetcher.urls().len();
        let third = resolver.resolve(&live("abc")).await.unwrap();
        assert_eq!(third.recovery_metadata.endpoint_id.as_deref(), Some("b"));
        assert!(third.recovery_metadata.failover_from.is_empty());
        let urls = fetcher.urls();
        assert_eq!(urls.len(), asked + 1);
        assert!(urls[asked].contains("/b/"));
    }

    #[tokio::test]
    async fn a_manual_selection_goes_first_and_the_last_success_follows_it() {
        let fetcher = FakeFetcher::new(vec![
            ("/high/", vec![status(503)]),
            ("/mid/", vec![status(503)]),
            ("/low/", vec![playlist(MASTER)]),
        ]);
        let profiles = vec![
            profile("high", "https://r.example/high/{channelName}", 10),
            profile("mid", "https://r.example/mid/{channelName}", 20),
            profile("low", "https://r.example/low/{channelName}", 30),
        ];
        let mut policy = one_try_policy();
        policy.selected = Some("mid".to_string());
        let clock = Arc::new(AtomicU64::new(0));
        let resolver = resolver(fetcher.clone(), profiles, policy, clock);

        // The selection first, then the rest by priority: "low" answers last.
        let first = resolver.resolve(&live("abc")).await.unwrap();
        assert_eq!(first.recovery_metadata.endpoint_id.as_deref(), Some("low"));
        assert_eq!(
            first.recovery_metadata.failover_from,
            vec![
                "mid:server_error:503".to_string(),
                "high:server_error:503".to_string()
            ]
        );
        let asked = fetcher.urls().len();

        // The selection still goes first; the endpoint that worked comes before "high".
        let second = resolver.resolve(&live("abc")).await.unwrap();
        assert_eq!(
            second.recovery_metadata.failover_from,
            vec!["mid:server_error:503".to_string()]
        );
        let urls = fetcher.urls();
        assert_eq!(urls.len(), asked + 2);
        assert!(urls[asked].contains("/mid/"));
        assert!(urls[asked + 1].contains("/low/"));
    }

    #[tokio::test]
    async fn without_failover_the_memory_changes_nothing() {
        let fetcher = FakeFetcher::new(vec![
            ("/high/", vec![status(503)]),
            ("/low/", vec![playlist(MASTER)]),
        ]);
        let profiles = vec![
            profile("high", "https://r.example/high/{channelName}", 10),
            profile("low", "https://r.example/low/{channelName}", 30),
        ];
        let mut policy = one_try_policy();
        policy.auto_failover = false;
        policy.selected = Some("low".to_string());
        let clock = Arc::new(AtomicU64::new(0));
        let resolver = resolver(fetcher, profiles, policy, clock);

        assert!(resolver.resolve(&live("abc")).await.is_ok());
        resolver.set_selected(None).unwrap();
        // Only the first by priority is asked, whatever worked last.
        let error = resolver.resolve(&live("abc")).await.unwrap_err();
        assert_eq!(error.code, code::ENDPOINT_FAILED);
        assert_eq!(error.message.as_deref(), Some("high:server_error:503"));
    }

    #[tokio::test]
    async fn retries_are_bounded_and_not_found_does_not_fail_over() {
        let fetcher = FakeFetcher::new(vec![
            ("/flaky/", vec![status(502), playlist(MASTER)]),
            ("/gone/", vec![status(404)]),
        ]);
        let clock = Arc::new(AtomicU64::new(0));
        let flaky = resolver(
            fetcher.clone(),
            vec![profile("flaky", "https://r.example/flaky/{channelName}", 0)],
            fast_policy(),
            clock.clone(),
        );
        let source = flaky.resolve(&live("abc")).await.unwrap();
        assert_eq!(
            source.recovery_metadata.attempts, 2,
            "one retry recovered it"
        );
        assert_eq!(flaky.statuses()[0].successes, 1);
        assert_eq!(flaky.statuses()[0].consecutive_failures, 0);

        let gone = resolver(
            fetcher.clone(),
            vec![
                profile("gone", "https://r.example/gone/{channelName}", 0),
                profile("other", "https://r.example/flaky/{channelName}", 1),
            ],
            fast_policy(),
            clock,
        );
        let before = fetcher.urls().len();
        assert_eq!(
            gone.resolve(&live("abc")).await.unwrap_err().code,
            code::NOT_FOUND
        );
        assert_eq!(
            fetcher.urls().len() - before,
            1,
            "404 is final: no retry, no failover"
        );
        assert_eq!(gone.statuses()[0].consecutive_failures, 0);
    }

    #[tokio::test]
    async fn circuit_opens_after_the_threshold_skips_the_endpoint_and_recovers() {
        let fetcher = FakeFetcher::new(vec![
            ("/bad/", vec![status(500)]),
            ("/good/", vec![playlist(MASTER)]),
        ]);
        let clock = Arc::new(AtomicU64::new(0));
        let mut policy = fast_policy();
        policy.max_retries = 0;
        // "bad" is the manual selection, so it is asked every time. Without a selection the
        // resolver remembers that "good" worked and stops asking "bad" at all.
        policy.selected = Some("bad".to_string());
        let resolver = resolver(
            fetcher.clone(),
            vec![
                profile("bad", "https://r.example/bad/{channelName}", 0),
                profile("good", "https://r.example/good/{channelName}", 1),
            ],
            policy,
            clock.clone(),
        );
        for _ in 0..2 {
            let source = resolver.resolve(&live("abc")).await.unwrap();
            assert_eq!(
                source.recovery_metadata.endpoint_id.as_deref(),
                Some("good")
            );
        }
        let bad = resolver
            .statuses()
            .into_iter()
            .find(|s| s.id == "bad")
            .unwrap();
        assert_eq!(bad.state, "open");
        assert_eq!(bad.failures, 2);
        let calls_before = fetcher
            .urls()
            .iter()
            .filter(|u| u.contains("/bad/"))
            .count();
        let source = resolver.resolve(&live("abc")).await.unwrap();
        assert_eq!(
            source.recovery_metadata.failover_from,
            vec!["bad:circuit_open".to_string()]
        );
        let calls_after = fetcher
            .urls()
            .iter()
            .filter(|u| u.contains("/bad/"))
            .count();
        assert_eq!(calls_before, calls_after, "an open circuit sends nothing");

        // After the cooldown a single probe goes out; it fails again and re-opens the circuit.
        clock.store(5_000, Ordering::SeqCst);
        let source = resolver.resolve(&live("abc")).await.unwrap();
        assert_eq!(
            source.recovery_metadata.failover_from,
            vec!["bad:server_error:500".to_string()]
        );
        let calls_probe = fetcher
            .urls()
            .iter()
            .filter(|u| u.contains("/bad/"))
            .count();
        assert_eq!(calls_probe, calls_after + 1);
        let bad = resolver
            .statuses()
            .into_iter()
            .find(|s| s.id == "bad")
            .unwrap();
        assert_eq!(bad.state, "open");
    }

    #[tokio::test]
    async fn all_open_circuits_report_circuit_open() {
        let fetcher = FakeFetcher::new(vec![("/bad/", vec![status(500)])]);
        let clock = Arc::new(AtomicU64::new(0));
        let mut policy = fast_policy();
        policy.max_retries = 0;
        policy.failure_threshold = 1;
        let resolver = resolver(
            fetcher,
            vec![profile("bad", "https://r.example/bad/{channelName}", 0)],
            policy,
            clock,
        );
        assert_eq!(
            resolver.resolve(&live("abc")).await.unwrap_err().code,
            code::ENDPOINT_FAILED
        );
        assert_eq!(
            resolver.resolve(&live("abc")).await.unwrap_err().code,
            code::CIRCUIT_OPEN
        );
    }

    #[tokio::test]
    async fn json_pointer_responses_are_followed_and_validated() {
        let pointer = r#"{"url": "https://cdn.example/final/master.m3u8"}"#;
        let fetcher = FakeFetcher::new(vec![
            ("r.example/json/", vec![playlist(pointer)]),
            ("cdn.example/final/", vec![playlist(MASTER)]),
            ("r.example/junk/", vec![playlist("<html>nope</html>")]),
            (
                "r.example/insecure/",
                vec![playlist(r#"{"url": "http://evil.example/x.m3u8"}"#)],
            ),
        ]);
        let clock = Arc::new(AtomicU64::new(0));
        let mut policy = fast_policy();
        policy.max_retries = 0;
        let json_resolver = resolver(
            fetcher.clone(),
            vec![profile("j", "https://r.example/json/{channelName}", 0)],
            policy.clone(),
            clock.clone(),
        );
        let source = json_resolver.resolve(&live("abc")).await.unwrap();
        assert_eq!(source.source_uri, "https://cdn.example/final/master.m3u8");
        for part in ["junk", "insecure"] {
            let bad = resolver(
                fetcher.clone(),
                vec![profile(
                    "b",
                    &format!("https://r.example/{part}/{{channelName}}"),
                    0,
                )],
                policy.clone(),
                clock.clone(),
            );
            assert!(bad.resolve(&live("abc")).await.is_err(), "{part}");
        }
    }

    #[tokio::test]
    async fn a_pointer_whose_variants_cannot_be_fetched_still_resolves_with_a_warning() {
        let pointer = r#"{"playlist": "https://cdn.example/down/master.m3u8"}"#;
        let fetcher = FakeFetcher::new(vec![
            ("r.example/json/", vec![playlist(pointer)]),
            ("cdn.example/down/", vec![status(503)]),
        ]);
        let mut policy = fast_policy();
        policy.max_retries = 0;
        let resolver = resolver(
            fetcher,
            vec![profile("j", "https://r.example/json/{channelName}", 0)],
            policy,
            Arc::new(AtomicU64::new(0)),
        );
        let source = resolver.resolve(&live("abc")).await.unwrap();
        assert_eq!(source.source_uri, "https://cdn.example/down/master.m3u8");
        assert_eq!(source.quality_variants.len(), 1);
        assert!(source.quality_variants[0].is_source);
        assert_eq!(
            source.recovery_metadata.warnings,
            vec!["variants_unavailable".to_string()]
        );
        assert!(source.is_live && source.capabilities.is_live);
        assert_eq!(resolver.statuses()[0].consecutive_failures, 0);
    }

    #[tokio::test]
    async fn filter_blocks_endpoint_hosts_without_counting_as_endpoint_failure() {
        let fetcher = FakeFetcher::new(vec![("r.example", vec![playlist(MASTER)])]);
        let filter = Arc::new(RequestFilter::new());
        filter.configure(true, false, &["blocked.example".to_string()], &[]);
        let clock = Arc::new(AtomicU64::new(0));
        let ticks = clock.clone();
        let resolver = CustomEndpointResolver::new(
            vec![
                profile("blocked", "https://blocked.example/{channelName}", 0),
                profile("ok", "https://r.example/{channelName}", 1),
            ],
            fast_policy(),
            fetcher.clone(),
            filter,
            true,
            Arc::new(move || ticks.load(Ordering::SeqCst)),
        )
        .unwrap();
        let source = resolver.resolve(&live("abc")).await.unwrap();
        assert_eq!(source.recovery_metadata.endpoint_id.as_deref(), Some("ok"));
        assert_eq!(
            source.recovery_metadata.failover_from,
            vec!["blocked:blocked_by_filter".to_string()]
        );
        assert!(
            fetcher
                .urls()
                .iter()
                .all(|u| !u.contains("blocked.example"))
        );
        let blocked = resolver
            .statuses()
            .into_iter()
            .find(|s| s.id == "blocked")
            .unwrap();
        assert_eq!(blocked.failures, 0);
    }

    #[tokio::test]
    async fn health_checks_are_suspended_while_inactive_and_probe_when_active() {
        let fetcher = FakeFetcher::new(vec![("health", vec![status(200)])]);
        let health_profile = EndpointProfile::from_json(
            &json!({"id": "h", "url": "https://r.example/{channelName}", "healthUrl": "https://r.example/health"}),
            false,
        )
        .unwrap();
        let clock = Arc::new(AtomicU64::new(100));
        let resolver = resolver(
            fetcher.clone(),
            vec![health_profile],
            fast_policy(),
            clock.clone(),
        );
        assert!(!resolver.is_active());
        let statuses = resolver.check_health().await;
        assert_eq!(
            fetcher.urls().len(),
            0,
            "no network while the provider is inactive"
        );
        assert_eq!(statuses[0].last_checked_at_ms, None);

        resolver.set_active(true);
        clock.store(250, Ordering::SeqCst);
        let statuses = resolver.check_health().await;
        assert_eq!(fetcher.urls().len(), 1);
        assert_eq!(statuses[0].last_checked_at_ms, Some(250));
        assert_eq!(statuses[0].last_error, None);
        assert_eq!(statuses[0].state, "closed");

        resolver.set_active(false);
        resolver.check_health().await;
        assert_eq!(fetcher.urls().len(), 1, "suspended again");
    }

    #[tokio::test]
    async fn fixture_resolver_serves_inline_live_and_vod_playlists() {
        let fetcher = FakeFetcher::new(vec![("fixtures.test/fetched", vec![playlist(MASTER)])]);
        let rows = json!([
            {"kind": "live", "key": "FixtureChan", "sourceUri": "http://127.0.0.1:9/live/master.m3u8", "playlist": MASTER},
            {"kind": "live", "key": "livemedia", "sourceUri": "http://127.0.0.1:9/live/media.m3u8", "playlist": MEDIA_LIVE, "supportsDvr": true},
            {"kind": "vod", "key": "555", "sourceUri": "http://127.0.0.1:9/vod/555.m3u8", "playlist": VOD},
            {"kind": "live", "key": "fetched", "sourceUri": "https://fixtures.test/fetched/master.m3u8"},
        ]);
        let resolver = ControlledFixtureResolver::from_json(
            &rows,
            fetcher.clone(),
            Arc::new(RequestFilter::new()),
            true,
        )
        .unwrap();
        assert_eq!(resolver.len(), 4);
        let master = resolver.resolve(&live("fixturechan")).await.unwrap();
        assert_eq!(master.source_uri, "http://127.0.0.1:9/live/master.m3u8");
        assert!(master.is_live && master.capabilities.is_live && !master.supports_dvr);
        assert_eq!(master.recovery_metadata.resolver, "fixture");
        assert_eq!(master.quality_variants.len(), 2);
        let media = resolver.resolve(&live("LiveMedia")).await.unwrap();
        assert!(
            media.supports_dvr && media.capabilities.supports_dvr && media.capabilities.can_seek
        );
        let vod = resolver
            .resolve(&ResolveRequest {
                target: ResolveTarget::Vod("555".into()),
                preferred_quality: None,
                audio_only: false,
            })
            .await
            .unwrap();
        assert!(
            vod.is_vod
                && !vod.is_live
                && vod.capabilities.can_seek
                && vod.capabilities.can_change_speed
        );
        assert_eq!(vod.capabilities.latency_profile, "vod");
        let fetched = resolver.resolve(&live("fetched")).await.unwrap();
        assert_eq!(fetched.quality_variants.len(), 2);
        assert_eq!(
            fetcher.urls().len(),
            1,
            "inline fixtures never touch the network"
        );
        assert_eq!(
            resolver.resolve(&live("missing")).await.unwrap_err().code,
            code::NOT_FOUND
        );
        assert!(resolver.has(&ResolveTarget::Vod("555".into())));
        assert!(!resolver.has(&ResolveTarget::Clip("555".into())));
    }

    #[tokio::test]
    async fn preferred_quality_moves_a_matching_variant_first() {
        let fetcher = FakeFetcher::new(vec![]);
        let rows = json!([{"kind": "live", "key": "abc", "sourceUri": "https://x.test/m.m3u8", "playlist": MASTER}]);
        let resolver = ControlledFixtureResolver::from_json(
            &rows,
            fetcher,
            Arc::new(RequestFilter::new()),
            false,
        )
        .unwrap();
        let mut request = live("abc");
        request.preferred_quality = Some("audio".to_string());
        let source = resolver.resolve(&request).await.unwrap();
        assert!(source.quality_variants[0].audio_only);
    }

    struct Always;
    impl DirectPlaybackProvider for Always {
        fn resolve<'a>(
            &'a self,
            request: &'a ResolveRequest,
        ) -> BoxFuture<'a, TwResult<ResolvedPlaybackSource>> {
            Box::pin(async move {
                let info = parse_playlist(MEDIA_LIVE, None).unwrap();
                Ok(build_source(
                    "https://authorized.example/x.m3u8".to_string(),
                    &info,
                    true,
                    None,
                    request,
                    BTreeMap::new(),
                    fresh_metadata("direct", None),
                ))
            })
        }
    }

    #[tokio::test]
    async fn direct_resolver_is_gated_and_defaults_to_authorization_required() {
        let direct = AuthorizedDirectResolver::new(false);
        let error = direct.resolve(&live("abc")).await.unwrap_err();
        assert_eq!(error.code, code::AUTHORIZATION_REQUIRED);
        assert_eq!(error.to_json()["error"], "authorization_required");
        direct.set_enabled(true);
        assert_eq!(
            direct.resolve(&live("abc")).await.unwrap_err().code,
            code::DIRECT_UNAVAILABLE
        );
        direct.set_provider(Some(Arc::new(Always)));
        assert_eq!(
            direct.resolve(&live("abc")).await.unwrap().source_uri,
            "https://authorized.example/x.m3u8"
        );
        direct.set_enabled(false);
        assert_eq!(
            direct.resolve(&live("abc")).await.unwrap_err().code,
            code::AUTHORIZATION_REQUIRED
        );
    }

    #[tokio::test]
    async fn hub_routes_auto_to_fixture_then_custom_then_the_gated_direct_resolver() {
        let fetcher = FakeFetcher::new(vec![("r.example", vec![playlist(MASTER)])]);
        let events = Arc::new(EventHub::new(64, 64, 33));
        let hub = ResolverHub::new(fetcher.clone(), Arc::new(RequestFilter::new()), events);
        let error = hub.resolve("auto", &live("abc")).await.unwrap_err();
        assert_eq!(
            error.code,
            code::AUTHORIZATION_REQUIRED,
            "nothing configured: direct is gated"
        );
        hub.configure(
            &json!({
                "fixtures": [{"kind": "live", "key": "fixed", "sourceUri": "https://x.test/m.m3u8", "playlist": MASTER}],
                "endpoints": [{"id": "e", "url": "https://r.example"}],
                "policy": {"autoFailover": true, "maxRetries": 0},
            }),
            false,
        )
        .unwrap();
        assert_eq!(
            hub.resolve("auto", &live("fixed"))
                .await
                .unwrap()
                .recovery_metadata
                .resolver,
            "fixture"
        );
        assert_eq!(
            hub.resolve("auto", &live("other"))
                .await
                .unwrap()
                .recovery_metadata
                .resolver,
            "custom"
        );
        assert_eq!(
            hub.resolve("direct", &live("other"))
                .await
                .unwrap_err()
                .code,
            code::AUTHORIZATION_REQUIRED
        );
        assert_eq!(
            hub.resolve("nope", &live("x")).await.unwrap_err().code,
            code::INVALID_REQUEST
        );
        hub.set_direct_enabled(true);
        assert_eq!(
            hub.resolve("direct", &live("other"))
                .await
                .unwrap_err()
                .code,
            code::DIRECT_UNAVAILABLE
        );
        let summary = hub.select_profile(Some("e".into())).unwrap();
        assert_eq!(summary["endpoints"], 1);
        assert!(hub.select_profile(Some("zzz".into())).is_err());
        let health = hub.health(true).await;
        assert_eq!(health["active"], false);
        assert_eq!(health["checked"], false);
        hub.shutdown();
    }

    /// Counts its calls and answers like [`Always`].
    struct Counting {
        calls: AtomicU64,
    }

    impl Counting {
        fn calls(&self) -> u64 {
            self.calls.load(Ordering::SeqCst)
        }
    }

    impl DirectPlaybackProvider for Counting {
        fn resolve<'a>(
            &'a self,
            request: &'a ResolveRequest,
        ) -> BoxFuture<'a, TwResult<ResolvedPlaybackSource>> {
            Box::pin(async move {
                self.calls.fetch_add(1, Ordering::SeqCst);
                Always.resolve(request).await
            })
        }
    }

    /// A provider whose answer is always `error`.
    struct Failing {
        error: TwError,
    }

    impl DirectPlaybackProvider for Failing {
        fn resolve<'a>(
            &'a self,
            _request: &'a ResolveRequest,
        ) -> BoxFuture<'a, TwResult<ResolvedPlaybackSource>> {
            Box::pin(async move { Err(self.error.clone()) })
        }
    }

    fn vod(id: &str) -> ResolveRequest {
        ResolveRequest {
            target: ResolveTarget::Vod(id.to_string()),
            preferred_quality: None,
            audio_only: false,
        }
    }

    /// A hub whose one configured endpoint answers 500, with a counting direct provider.
    fn hub_with_failing_endpoint(direct_enabled: bool) -> (ResolverHub, Arc<Counting>) {
        let fetcher = FakeFetcher::new(vec![("r.example", vec![status(500)])]);
        let events = Arc::new(EventHub::new(64, 64, 33));
        let hub = ResolverHub::new(fetcher, Arc::new(RequestFilter::new()), events);
        let direct = Arc::new(Counting {
            calls: AtomicU64::new(0),
        });
        hub.set_direct_provider(direct.clone());
        hub.set_direct_enabled(direct_enabled);
        hub.configure(
            &json!({
                "endpoints": [{"id": "e", "url": "https://r.example"}],
                "policy": {"autoFailover": true, "maxRetries": 0},
            }),
            false,
        )
        .unwrap();
        (hub, direct)
    }

    #[tokio::test]
    async fn auto_goes_on_to_the_direct_provider_only_while_it_is_allowed() {
        let (hub, direct) = hub_with_failing_endpoint(true);
        let source = hub.resolve("auto", &live("abc")).await.unwrap();
        assert_eq!(source.recovery_metadata.resolver, "direct");
        assert_eq!(
            source.recovery_metadata.failover_from,
            ["e:server_error:500"],
            "the endpoints' own entries are kept, in the shape every failure has"
        );
        assert_eq!(source.recovery_metadata.attempts, 2);
        assert_eq!(direct.calls(), 1);

        let (hub, direct) = hub_with_failing_endpoint(false);
        let error = hub.resolve("auto", &live("abc")).await.unwrap_err();
        assert_eq!(error.code, code::ENDPOINT_FAILED);
        assert_eq!(
            error.message.as_deref(),
            Some("e:server_error:500"),
            "with direct playback off the endpoints' error is returned unchanged"
        );
        assert_eq!(
            direct.calls(),
            0,
            "direct playback is off: nothing is contacted"
        );
    }

    #[tokio::test]
    async fn auto_resolves_videos_and_clips_directly_when_the_endpoints_cannot() {
        // Endpoints resolve live channels only: `unsupported_kind` leaves room for the next source.
        let (hub, direct) = hub_with_failing_endpoint(true);
        assert_eq!(
            hub.resolve("auto", &vod("55"))
                .await
                .unwrap()
                .recovery_metadata
                .resolver,
            "direct"
        );
        assert_eq!(direct.calls(), 1);
        let (hub, direct) = hub_with_failing_endpoint(false);
        assert_eq!(
            hub.resolve("auto", &vod("55")).await.unwrap_err().code,
            code::UNSUPPORTED_KIND
        );
        assert_eq!(direct.calls(), 0);
    }

    #[tokio::test]
    async fn auto_does_not_call_the_direct_provider_when_the_endpoints_succeed_or_the_request_is_wrong()
     {
        let fetcher = FakeFetcher::new(vec![("r.example", vec![playlist(MASTER)])]);
        let events = Arc::new(EventHub::new(64, 64, 33));
        let hub = ResolverHub::new(fetcher, Arc::new(RequestFilter::new()), events);
        let direct = Arc::new(Counting {
            calls: AtomicU64::new(0),
        });
        hub.set_direct_provider(direct.clone());
        hub.set_direct_enabled(true);
        hub.configure(
            &json!({"endpoints": [{"id": "e", "url": "https://r.example"}]}),
            false,
        )
        .unwrap();
        let source = hub.resolve("auto", &live("abc")).await.unwrap();
        assert_eq!(source.recovery_metadata.resolver, "custom");
        assert_eq!(
            hub.resolve("auto", &live("not a channel"))
                .await
                .unwrap_err()
                .code,
            code::INVALID_CHANNEL
        );
        assert_eq!(direct.calls(), 0);
    }

    #[tokio::test]
    async fn auto_reports_both_failures_in_the_endpoint_failure_shape() {
        let fetcher = FakeFetcher::new(vec![("r.example", vec![status(500)])]);
        let build = |error: TwError| {
            let hub = ResolverHub::new(
                fetcher.clone(),
                Arc::new(RequestFilter::new()),
                Arc::new(EventHub::new(64, 64, 33)),
            );
            hub.set_direct_provider(Arc::new(Failing { error }));
            hub.set_direct_enabled(true);
            hub.configure(
                &json!({
                    "endpoints": [{"id": "e", "url": "https://r.example"}],
                    "policy": {"autoFailover": true, "maxRetries": 0},
                }),
                false,
            )
            .unwrap();
            hub
        };

        let hub = build(TwError::new(code::INTEGRITY_REQUIRED));
        let error = hub.resolve("auto", &live("abc")).await.unwrap_err();
        assert_eq!(error.code, code::ENDPOINT_FAILED);
        assert_eq!(
            error.message.as_deref(),
            Some("e:server_error:500 direct:integrity_required")
        );
        assert_eq!(error.status, Some(500));

        let hub = build(TwError::new(code::RATE_LIMITED).status(429));
        let error = hub.resolve("auto", &live("abc")).await.unwrap_err();
        assert_eq!(
            error.message.as_deref(),
            Some("e:server_error:500 direct:rate_limited:429")
        );
        assert_eq!(error.status, Some(429), "the direct status is the latest");

        // An offline or unknown channel is an answer, not a failure of the sources.
        let hub = build(TwError::new(code::NOT_FOUND).status(404));
        let error = hub.resolve("auto", &live("abc")).await.unwrap_err();
        assert_eq!(error.code, code::NOT_FOUND);
        assert_eq!(error.status, Some(404));
    }

    /// Every proxy that failed keeps its own entry in the merged failure, so Dart can tell a
    /// geoblock by Twitch (`direct:forbidden`) from a refusal by one of the proxies.
    #[tokio::test]
    async fn auto_keeps_each_proxys_entry_and_the_direct_one_apart() {
        let fetcher = FakeFetcher::new(vec![
            ("a.example", vec![status(403)]),
            ("b.example", vec![status(500)]),
        ]);
        let hub = ResolverHub::new(
            fetcher,
            Arc::new(RequestFilter::new()),
            Arc::new(EventHub::new(64, 64, 33)),
        );
        hub.set_direct_provider(Arc::new(Failing {
            error: TwError::new(code::FORBIDDEN).status(403),
        }));
        hub.set_direct_enabled(true);
        hub.configure(
            &json!({
                "endpoints": [
                    {"id": "a", "url": "https://a.example", "priority": 1},
                    {"id": "b", "url": "https://b.example", "priority": 2},
                ],
                "policy": {"autoFailover": true, "maxRetries": 0},
            }),
            false,
        )
        .unwrap();
        let error = hub.resolve("auto", &live("abc")).await.unwrap_err();
        assert_eq!(error.code, code::ENDPOINT_FAILED);
        let message = error.message.as_deref().unwrap_or_default();
        assert_eq!(
            message.split_whitespace().collect::<Vec<_>>(),
            [
                "a:forbidden:403",
                "b:server_error:500",
                "direct:forbidden:403"
            ],
            "one entry per source that failed, the direct one last: {message}"
        );
        assert!(
            !message.contains("custom:endpoint_failed"),
            "the proxies are not folded into one entry"
        );
    }

    /// A hub with the direct gate open and one endpoint that works, and what each was asked.
    fn hub_with_working_endpoint() -> (ResolverHub, Arc<FakeFetcher>, Arc<Counting>) {
        let fetcher = FakeFetcher::new(vec![("r.example", vec![playlist(MASTER)])]);
        let events = Arc::new(EventHub::new(64, 64, 33));
        let hub = ResolverHub::new(fetcher.clone(), Arc::new(RequestFilter::new()), events);
        let direct = Arc::new(Counting {
            calls: AtomicU64::new(0),
        });
        hub.set_direct_provider(direct.clone());
        hub.set_direct_enabled(true);
        hub.configure(
            &json!({"endpoints": [{"id": "e", "url": "https://r.example"}]}),
            false,
        )
        .unwrap();
        (hub, fetcher, direct)
    }

    #[tokio::test]
    async fn an_empty_list_leaves_no_endpoint_and_the_old_one_is_never_asked_again() {
        let (hub, fetcher, direct) = hub_with_working_endpoint();
        let source = hub.resolve("auto", &live("abc")).await.unwrap();
        assert_eq!(source.recovery_metadata.resolver, "custom");
        let asked = fetcher.urls().len();
        assert_eq!(direct.calls(), 0);

        let summary = hub.configure(&json!({"endpoints": []}), false).unwrap();
        assert_eq!(summary["endpoints"], 0);
        let source = hub.resolve("auto", &live("abc")).await.unwrap();
        assert_eq!(source.recovery_metadata.resolver, "direct");
        assert!(source.recovery_metadata.failover_from.is_empty());
        assert_eq!(fetcher.urls().len(), asked, "the old endpoint is not asked");
        assert_eq!(
            hub.resolve("custom", &live("abc")).await.unwrap_err().code,
            code::NO_ENDPOINT
        );
        assert_eq!(hub.health(true).await["endpoints"], json!([]));
    }

    #[tokio::test]
    async fn a_refused_list_leaves_no_endpoint_either() {
        for refused in [
            json!([
                {"id": "x", "url": "https://s.example"},
                {"id": "x", "url": "https://t.example"},
            ]),
            json!([{"id": "x", "url": "http://s.example"}]),
            // Not a list at all.
            json!({"id": "x", "url": "https://s.example"}),
        ] {
            let (hub, fetcher, direct) = hub_with_working_endpoint();
            assert!(
                hub.configure(&json!({"endpoints": refused}), false)
                    .is_err()
            );
            assert_eq!(hub.summary()["endpoints"], 0);
            let source = hub.resolve("auto", &live("abc")).await.unwrap();
            assert_eq!(source.recovery_metadata.resolver, "direct");
            assert_eq!(direct.calls(), 1);
            assert!(
                fetcher.urls().is_empty(),
                "neither the replaced list nor the refused one is asked"
            );
        }
    }

    #[tokio::test]
    async fn emptying_the_list_ends_the_health_task_and_none_starts_later() {
        let events = Arc::new(EventHub::new(64, 64, 33));
        let hub = ResolverHub::new(
            FakeFetcher::new(vec![]),
            Arc::new(RequestFilter::new()),
            events,
        );
        hub.set_active(true);
        hub.configure(
            &json!({
                "endpoints": [{"id": "e", "url": "https://r.example", "healthUrl": "https://r.example/health"}],
                "policy": {"healthIntervalMs": 5000},
            }),
            false,
        )
        .unwrap();
        assert!(lock(&hub.health_task).is_some());

        hub.configure(&json!({"endpoints": []}), false).unwrap();
        assert!(lock(&hub.health_task).is_none());
        hub.set_active(true);
        assert!(lock(&hub.health_task).is_none());
        let health = hub.health(true).await;
        assert_eq!(health["checked"], false);
        assert_eq!(health["endpoints"], json!([]));
    }

    /// An error that is not a list of entries (its message is prose) is one entry of its own,
    /// never split into words.
    #[test]
    fn a_proxy_error_with_a_prose_message_is_one_entry() {
        let prose = TwError::with_message(
            code::UNSUPPORTED_KIND,
            "custom endpoints resolve live channels only",
        );
        assert_eq!(proxy_entries(&prose), ["custom:unsupported_kind"]);
        let none = TwError::new(code::NO_ENDPOINT);
        assert_eq!(proxy_entries(&none), ["custom:no_endpoint"]);
        let open = TwError::with_message(code::CIRCUIT_OPEN, "a:circuit_open b:circuit_open");
        assert_eq!(proxy_entries(&open), ["a:circuit_open", "b:circuit_open"]);
        let merged = merge_failures(&prose, TwError::new(code::INTEGRITY_REQUIRED));
        assert_eq!(
            merged.message.as_deref(),
            Some("custom:unsupported_kind direct:integrity_required")
        );
    }

    #[test]
    fn resolve_requests_validate_their_targets() {
        let ok = ResolveRequest::from_json(
            &json!({"channel": "abc_1", "quality": "720p", "audioOnly": true}),
        )
        .unwrap();
        assert_eq!(ok.target, ResolveTarget::Live("abc_1".into()));
        assert_eq!(ok.preferred_quality.as_deref(), Some("720p"));
        assert!(ok.audio_only);
        for bad in [
            json!("a/b"),
            json!(""),
            json!("   "),
            json!("a b"),
            json!("x".repeat(65)),
        ] {
            assert_eq!(
                ResolveRequest::from_json(&json!({"channel": bad.clone()}))
                    .unwrap_err()
                    .code,
                code::INVALID_CHANNEL,
                "{bad}"
            );
        }
        // An explicit empty channel is invalid even when another target is present.
        assert_eq!(
            ResolveRequest::from_json(&json!({"channel": "", "videoId": "123"}))
                .unwrap_err()
                .code,
            code::INVALID_CHANNEL
        );
        // Missing, null or non-string channel with no other target is a malformed request.
        for req in [json!({}), json!({"channel": null}), json!({"channel": 7})] {
            assert_eq!(
                ResolveRequest::from_json(&req).unwrap_err().code,
                code::INVALID_REQUEST,
                "{req}"
            );
        }
        assert_eq!(
            ResolveRequest::from_json(&json!({"channel": "  padded_1  "}))
                .unwrap()
                .target,
            ResolveTarget::Live("padded_1".into())
        );
        assert_eq!(
            ResolveRequest::from_json(&json!({"videoId": "123"}))
                .unwrap()
                .target,
            ResolveTarget::Vod("123".into())
        );
        assert_eq!(
            ResolveRequest::from_json(&json!({"clipId": "Slug-1"}))
                .unwrap()
                .target,
            ResolveTarget::Clip("Slug-1".into())
        );
        assert!(ResolveRequest::from_json(&json!({})).is_err());
        assert!(ResolveRequest::from_json(&json!({"videoId": "../x"})).is_err());
    }

    #[test]
    fn capability_presets_follow_the_playback_model() {
        let live = PlaybackCapabilities::live(false, true);
        assert!(live.is_live && live.has_live_edge && !live.can_seek && !live.can_change_speed);
        assert_eq!(live.latency_profile, "low");
        let live_dvr = PlaybackCapabilities::live(true, false);
        assert!(live_dvr.can_seek && live_dvr.supports_dvr);
        let vod = PlaybackCapabilities::vod(false);
        assert!(!vod.is_live && vod.can_seek && vod.can_change_speed && !vod.has_live_edge);
    }

    #[tokio::test]
    async fn custom_endpoint_resolves_sanitized_ivs_proxy_playlist() {
        let token = "x".repeat(400);
        let body = format!(
            "#EXTM3U\n\
#EXT-X-SESSION-DATA:DATA-ID=\"NODE\",VALUE=\"synthetic-edge\"\n\
#EXT-X-SESSION-DATA:DATA-ID=\"PROXY\",VALUE=\"synthetic\"\n\
#EXT-X-STREAM-INF:BANDWIDTH=7966580,RESOLUTION=1920x1080,CODECS=\"avc1.64002A,mp4a.40.2\",FRAME-RATE=60.000,STABLE-VARIANT-ID=\"1080p60\",IVS-NAME=\"1080p60\",IVS-VARIANT-SOURCE=\"source\"\n\
https://edge.playlist.example/v1/playlist/{token}_1080.m3u8\n\
#EXT-X-STREAM-INF:BANDWIDTH=160000,CODECS=\"mp4a.40.2\",STABLE-VARIANT-ID=\"audio_only\",IVS-NAME=\"audio_only\",IVS-VARIANT-SOURCE=\"transcode\"\n\
https://edge.playlist.example/v1/playlist/{token}_audio.m3u8\n"
        );
        let fetcher = FakeFetcher::new(vec![("/live/sample_channel", vec![playlist(&body)])]);
        let clock = Arc::new(AtomicU64::new(100));
        let res = resolver(
            fetcher.clone(),
            vec![profile("preset.eu", "https://proxy.example", 0)],
            fast_policy(),
            clock,
        );
        let source = res.resolve(&live("sample_channel")).await.unwrap();
        assert_eq!(source.recovery_metadata.resolver, "custom");
        assert_eq!(
            source.recovery_metadata.endpoint_id.as_deref(),
            Some("preset.eu")
        );
        assert_eq!(
            source.source_uri,
            format!("https://proxy.example/live/sample_channel?{BARE_BASE_QUERY}")
        );
        assert_eq!(source.quality_variants.len(), 2);
        assert!(source.quality_variants[0].is_source);
        assert_eq!(source.quality_variants[0].label, "1080p60");
        assert!(source.quality_variants[1].audio_only);
        assert!(source.capabilities.supports_audio_only);
        let calls = lock(&fetcher.calls);
        assert_eq!(calls.len(), 1);
        assert!(
            calls[0]
                .1
                .iter()
                .all(|(k, _)| !matches!(k.as_str(), "authorization" | "cookie"))
        );
    }

    #[tokio::test]
    async fn custom_endpoint_preserves_http_status_and_specific_failure_details() {
        let fetcher = FakeFetcher::new(vec![
            ("/blocked/", vec![status(403)]),
            ("/slow/", vec![Err(TwError::new(code::TIMEOUT))]),
            ("/html/", vec![playlist("<html>forbidden</html>")]),
        ]);
        let clock = Arc::new(AtomicU64::new(0));
        let mut policy = fast_policy();
        policy.auto_failover = false;
        policy.max_retries = 0;

        let blocked = resolver(
            fetcher.clone(),
            vec![profile(
                "preset.pp_sa",
                "https://r.example/blocked/{channelName}",
                0,
            )],
            policy.clone(),
            clock.clone(),
        );
        let err = blocked.resolve(&live("abc")).await.unwrap_err();
        assert_eq!(err.code, code::ENDPOINT_FAILED);
        assert_eq!(err.status, Some(403));
        assert_eq!(err.message.as_deref(), Some("preset.pp_sa:forbidden:403"));

        let slow = resolver(
            fetcher.clone(),
            vec![profile(
                "preset.slow",
                "https://r.example/slow/{channelName}",
                0,
            )],
            policy.clone(),
            clock.clone(),
        );
        let err = slow.resolve(&live("abc")).await.unwrap_err();
        assert_eq!(err.code, code::ENDPOINT_FAILED);
        assert_eq!(err.status, None);
        assert_eq!(err.message.as_deref(), Some("preset.slow:timeout"));

        let html = resolver(
            fetcher,
            vec![profile(
                "preset.html",
                "https://r.example/html/{channelName}",
                0,
            )],
            policy,
            clock,
        );
        let err = html.resolve(&live("abc")).await.unwrap_err();
        assert_eq!(err.code, code::ENDPOINT_FAILED);
        assert_eq!(err.message.as_deref(), Some("preset.html:playlist_invalid"));
    }

    #[test]
    fn endpoint_failures_render_one_wire_shape_with_an_optional_status() {
        let forbidden = TwError::new(code::FORBIDDEN).status(403);
        assert_eq!(
            EndpointFailure::new("preset.pp_sa", &forbidden).to_string(),
            "preset.pp_sa:forbidden:403"
        );
        assert_eq!(
            EndpointFailure::new("preset.slow", &TwError::new(code::TIMEOUT)).to_string(),
            "preset.slow:timeout"
        );
        assert_eq!(
            EndpointFailure::circuit_open("bad").to_string(),
            "bad:circuit_open"
        );
    }
}
