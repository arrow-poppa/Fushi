//! Direct playback through Twitch's internal web services.
//!
//! This is the only module of the crate that names those services: the GraphQL endpoint with
//! its persisted queries, the usher playlist service and the web player's public client id.
//! `fushi/test/media/video/twitch/twitch_private_api_confinement_guard_test.dart` fails when any
//! other file of the crate mentions them.
//!
//! It is the default video source, the user's decision of 2026-12-22
//! (docs/agent/decision-board.md). The host opens `directPlaybackEnabled` for every video source
//! but the official player. While it is closed, which is also how the core starts, the resolver
//! hub answers `authorization_required` before this module is called, so not one request leaves
//! the process.
//!
//! The requests are the anonymous ones the web player itself makes:
//!
//! * No cookie or user identifier is attached to any of them, and no OAuth token but one: the
//!   web session the user can opt into (`web_session.rs`), on the playback-token request alone.
//!   When a resolve with it fails, one more is made without it, inside the same bound. The
//!   crate's own honest user agent is kept.
//! * The playback token Twitch hands back is opaque here: only its verdict and expiry are read.
//!   It goes to the usher service and nowhere else, and a redirect is never followed, so a
//!   misbehaving host cannot receive it either.
//! * Nothing of a response body is echoed into an error or kept: the master playlist names the
//!   caller's address among its session data.
//!
//! Twitch plays its advertisements inside the stream on this path; nothing here touches them.

use crate::auth::{AuthManager, Secret};
use crate::config::{Config, MAX_PLAYLIST_BYTES, Shared};
use crate::error::{TwError, TwResult, code, malformed};
use crate::filter::RequestFilter;
use crate::hls::{HlsPlaylistInfo, parse_playlist};
use crate::net::{
    header_u64, map_reqwest_error, parse_json_body, parse_url, read_limited, status_error,
    url_allowed,
};
use crate::resolver::{
    DirectPlaybackProvider, PlaybackCapabilities, QualityVariant, ResolveRequest, ResolveTarget,
    ResolvedPlaybackSource, build_source, fresh_metadata,
};
use crate::util::{random_bytes, random_hex, valid_login};
use crate::web_session::{self, WARNING_FAILED, WARNING_REJECTED};
use futures_util::future::BoxFuture;
use serde_json::{Value, json};
use std::cmp::Ordering;
use std::collections::BTreeMap;
use std::sync::Arc;
use std::time::Duration;
use url::Url;

/// The internal GraphQL endpoint.
pub const DEFAULT_GQL_URL: &str = "https://gql.twitch.tv/gql";
/// The usher playlist service.
pub const DEFAULT_USHER_BASE_URL: &str = "https://usher.ttvnw.net";

/// The web player's public client id: the one every anonymous visitor of the site presents.
const WEB_CLIENT_ID: &str = "kimne78kx3ncx6brgo4mv6wki5h1ko";
/// What the web player sends as `Origin` and `Referer` to the usher service.
const PLAYER_ORIGIN: &str = "https://player.twitch.tv";
/// Persisted-query hashes of the web player's playback-token and clip-token requests.
const ACCESS_TOKEN_QUERY: &str = "ed230aa1e33e07eebb8928504583da78a5173989fadfb1ac94be06a04f3cdbe9";
const CLIP_TOKEN_QUERY: &str = "993d9a5131f15a37bd16f32342c44ed1e0b1a9b968c6afdb662d2cddd595f6c5";
const PLAYER_TYPE: &str = "site";
const PLATFORM: &str = "web";
/// Largest GraphQL answer that is read; real ones are a few kilobytes.
const MAX_GQL_BYTES: usize = 512 * 1024;
/// A source is renewed this long before its token lapses (the margin `build_source` uses).
const REFRESH_MARGIN_MS: u64 = 30_000;
/// The longest a whole direct resolve takes, the token request and the playlist request
/// together; a lower request timeout bounds it as well. A player that waits has the official
/// embed to offer instead, so this is shorter than the two requests' own limits added up.
const DIRECT_DEADLINE: Duration = Duration::from_secs(10);

/// What the playback token is for.
#[derive(Clone, Copy)]
enum Subject<'a> {
    Live(&'a str),
    Vod(&'a str),
}

/// The signed playback token. `value` is the document Twitch signed; it is sent back to the
/// usher service verbatim and its content is never copied anywhere else.
struct PlaybackToken {
    signature: String,
    value: String,
    expires_ms: Option<u64>,
}

pub(crate) struct Reply {
    pub(crate) status: u16,
    pub(crate) body: Vec<u8>,
    pub(crate) retry_after_ms: Option<u64>,
}

/// An HTTP client that never follows a redirect and keeps the crate's honest user agent.
pub(crate) fn build_client(cfg: &Config) -> TwResult<reqwest::Client> {
    reqwest::Client::builder()
        .use_rustls_tls()
        .user_agent(concat!("fushi_twitch/", env!("CARGO_PKG_VERSION")))
        .connect_timeout(Duration::from_millis(cfg.connect_timeout_ms))
        .timeout(Duration::from_millis(cfg.request_timeout_ms))
        .gzip(true)
        .redirect(reqwest::redirect::Policy::none())
        .build()
        .map_err(|_| TwError::with_message(code::INTERNAL, "http client could not be built"))
}

pub(crate) async fn send(request: reqwest::RequestBuilder, limit: usize) -> TwResult<Reply> {
    let mut response = request
        .send()
        .await
        .map_err(|error| map_reqwest_error(&error))?;
    let status = response.status();
    if status.is_redirection() {
        return Err(TwError::with_message(
            code::REDIRECT_BLOCKED,
            "the service answered with a redirect",
        )
        .status(status.as_u16()));
    }
    let retry_after_ms =
        header_u64(response.headers(), "retry-after").map(|seconds| seconds.saturating_mul(1_000));
    let body = read_limited(&mut response, limit).await?;
    Ok(Reply {
        status: status.as_u16(),
        body,
        retry_after_ms,
    })
}

/// Whether an answer says that Twitch wants a client-integrity proof.
fn mentions_integrity(json: &Value) -> bool {
    let mut texts: Vec<&str> = Vec::new();
    for key in ["message", "error"] {
        if let Some(text) = json.get(key).and_then(Value::as_str) {
            texts.push(text);
        }
    }
    if let Some(errors) = json.get("errors").and_then(Value::as_array) {
        texts.extend(
            errors
                .iter()
                .filter_map(|error| error.get("message").and_then(Value::as_str)),
        );
    }
    texts
        .iter()
        .any(|text| text.to_ascii_lowercase().contains("integrity"))
}

fn integrity_error(status: u16) -> TwError {
    let error = TwError::with_message(
        code::INTEGRITY_REQUIRED,
        "Twitch asked for a client integrity check, which this client cannot pass",
    );
    if (200..300).contains(&status) {
        error
    } else {
        error.status(status)
    }
}

/// The error a GraphQL answer reports, if it reports one.
fn graphql_failure(json: &Value) -> Option<TwError> {
    let first = json.get("errors")?.as_array()?.first()?;
    let message = first
        .get("message")
        .and_then(Value::as_str)
        .unwrap_or("")
        .to_ascii_lowercase();
    let kind = first
        .pointer("/extensions/code")
        .and_then(Value::as_str)
        .unwrap_or("")
        .to_ascii_lowercase();
    Some(
        if message.contains("persistedquerynotfound") || kind.contains("persistedquery") {
            TwError::with_message(
                code::DIRECT_UNAVAILABLE,
                "Twitch no longer accepts this internal request",
            )
        } else if message.contains("unauthenticated") || kind.contains("unauthenticated") {
            TwError::new(code::UNAUTHORIZED)
        } else {
            TwError::with_message(
                code::SERVER_ERROR,
                "Twitch's internal API reported an error",
            )
        },
    )
}

/// One GraphQL request, with the user's web session when `session` is given. An answer that is
/// not a success never reaches the caller.
async fn graphql(
    client: &reqwest::Client,
    endpoint: &Url,
    body: &Value,
    session: Option<&Secret>,
) -> TwResult<Value> {
    let mut request = client
        .post(endpoint.clone())
        .header("Client-ID", WEB_CLIENT_ID)
        .header(reqwest::header::ACCEPT, "application/json")
        .json(body);
    if let Some(token) = session {
        request = request.header(
            reqwest::header::AUTHORIZATION,
            web_session::authorization(token)?,
        );
    }
    let reply = send(request, MAX_GQL_BYTES).await?;
    // An error body is not always JSON; what cannot be parsed simply carries no detail.
    let json = parse_json_body(&reply.body).unwrap_or(Value::Null);
    if mentions_integrity(&json) {
        return Err(integrity_error(reply.status));
    }
    if !(200..300).contains(&reply.status) {
        return Err(status_error(reply.status, &json, reply.retry_after_ms));
    }
    if json.is_null() {
        return Err(malformed());
    }
    Ok(json)
}

/// `data.<field>` as an object, or why there is none: an error the service reported, else a
/// null (the channel, video or clip does not exist).
fn data_object<'a>(json: &'a Value, field: &str, missing: &str) -> TwResult<&'a Value> {
    match json.pointer(&format!("/data/{field}")) {
        Some(node) if node.is_object() => Ok(node),
        _ => Err(graphql_failure(json)
            .unwrap_or_else(|| TwError::with_message(code::NOT_FOUND, missing))),
    }
}

fn token_request(subject: Subject<'_>) -> Value {
    let (is_live, login, video) = match subject {
        Subject::Live(login) => (true, login, ""),
        Subject::Vod(id) => (false, "", id),
    };
    json!({
        "operationName": "PlaybackAccessToken",
        "extensions": {"persistedQuery": {"version": 1, "sha256Hash": ACCESS_TOKEN_QUERY}},
        "variables": {
            "isLive": is_live,
            "login": login,
            "isVod": !is_live,
            "vodID": video,
            "playerType": PLAYER_TYPE,
            "platform": PLATFORM,
        },
    })
}

fn clip_request(slug: &str) -> Value {
    json!({
        "operationName": "VideoAccessToken_Clip",
        "extensions": {"persistedQuery": {"version": 1, "sha256Hash": CLIP_TOKEN_QUERY}},
        "variables": {"slug": slug, "platform": PLATFORM},
    })
}

/// Reads a `{signature, value}` token node. Twitch's own verdict inside it (blocked, region
/// locked) fails the resolve before the usher service is asked.
fn parse_token(node: &Value) -> TwResult<PlaybackToken> {
    let text = |key: &str| {
        node.get(key)
            .and_then(Value::as_str)
            .filter(|value| !value.is_empty())
            .map(str::to_string)
    };
    let (Some(signature), Some(value)) = (text("signature"), text("value")) else {
        return Err(malformed());
    };
    // The value is a JSON document Twitch signed. Only its verdict and expiry are read: the rest
    // of it (it names the caller's address, among other things) is never copied anywhere.
    let claims: Value = serde_json::from_str(&value).unwrap_or(Value::Null);
    let blocked = claims
        .pointer("/authorization/forbidden")
        .and_then(Value::as_bool)
        == Some(true)
        || claims
            .get("geoblock_reason")
            .and_then(Value::as_str)
            .is_some_and(|reason| !reason.is_empty());
    if blocked {
        return Err(TwError::with_message(
            code::FORBIDDEN,
            "Twitch does not allow this to be played here",
        ));
    }
    let expires_ms = claims
        .get("expires")
        .and_then(Value::as_u64)
        .map(|seconds| seconds.saturating_mul(1_000));
    Ok(PlaybackToken {
        signature,
        value,
        expires_ms,
    })
}

/// The usher address of a channel or a video, carrying the token.
fn usher_url(base: &Url, subject: Subject<'_>, token: &PlaybackToken) -> TwResult<Url> {
    let mut url = base.clone();
    {
        let mut path = url.path_segments_mut().map_err(|_| {
            TwError::with_message(code::INVALID_REQUEST, "the usher address cannot be a base")
        })?;
        path.pop_if_empty();
        match subject {
            Subject::Live(login) => path
                .extend(["api", "v2", "channel", "hls"])
                .push(&format!("{login}.m3u8")),
            Subject::Vod(id) => path.extend(["vod", "v2"]).push(&format!("{id}.m3u8")),
        };
    }
    {
        let (signature_key, token_key) = match subject {
            Subject::Live(_) => ("sig", "token"),
            Subject::Vod(_) => ("nauthsig", "nauth"),
        };
        let cache_buster = u32::from_be_bytes(random_bytes::<4>()) % 1_000_000;
        let mut query = url.query_pairs_mut();
        query
            .append_pair("platform", PLATFORM)
            .append_pair("p", &cache_buster.to_string())
            .append_pair("allow_source", "true")
            .append_pair("allow_audio_only", "true")
            .append_pair("playlist_include_framerate", "true")
            .append_pair("multigroup_video", "true")
            .append_pair("supported_codecs", "h264")
            .append_pair(signature_key, &token.signature)
            .append_pair(token_key, &token.value);
        if matches!(subject, Subject::Live(_)) {
            query.append_pair("fast_bread", "true");
        }
    }
    Ok(url)
}

/// Fetches and parses the master playlist.
async fn master_playlist(
    client: &reqwest::Client,
    url: &Url,
    subject: Subject<'_>,
) -> TwResult<HlsPlaylistInfo> {
    let reply = send(
        client
            .get(url.clone())
            .header("Origin", PLAYER_ORIGIN)
            .header("Referer", PLAYER_ORIGIN),
        MAX_PLAYLIST_BYTES,
    )
    .await?;
    match reply.status {
        200..=299 => {
            let text = String::from_utf8(reply.body).map_err(|_| malformed())?;
            let info = parse_playlist(&text, Some(url))?;
            if info.kind != "master" || info.variants.is_empty() {
                return Err(TwError::with_message(
                    code::PLAYLIST_INVALID,
                    "the usher service did not return a master playlist",
                ));
            }
            Ok(info)
        }
        404 => Err(TwError::with_message(
            code::NOT_FOUND,
            match subject {
                Subject::Live(_) => "the channel is not live",
                Subject::Vod(_) => "the video was not found",
            },
        )
        .status(404)),
        status => Err(status_error(
            status,
            &parse_json_body(&reply.body).unwrap_or(Value::Null),
            reply.retry_after_ms,
        )),
    }
}

/// The source of a live channel or a video: its master playlist, parsed.
fn stream_source(
    url: &Url,
    mut info: HlsPlaylistInfo,
    token: &PlaybackToken,
    request: &ResolveRequest,
    live: bool,
) -> ResolvedPlaybackSource {
    info.expires_at_ms = match (info.expires_at_ms, token.expires_ms) {
        (Some(parsed), Some(signed)) => Some(parsed.min(signed)),
        (parsed, signed) => parsed.or(signed),
    };
    build_source(
        url.to_string(),
        &info,
        live,
        None,
        request,
        BTreeMap::new(),
        fresh_metadata("direct", None),
    )
}

/// The source of a clip: plain MP4 files, one per quality, each signed for this request.
fn clip_source(
    clip: &Value,
    request: &ResolveRequest,
    allow_local: bool,
) -> TwResult<ResolvedPlaybackSource> {
    let token = parse_token(clip.get("playbackAccessToken").ok_or_else(malformed)?)?;
    let entries = clip
        .get("videoQualities")
        .and_then(Value::as_array)
        .ok_or_else(malformed)?;
    let mut variants: Vec<QualityVariant> = Vec::new();
    for entry in entries {
        let Some(raw) = entry
            .get("sourceURL")
            .and_then(Value::as_str)
            .filter(|raw| !raw.is_empty())
        else {
            continue;
        };
        let Ok(mut media) = Url::parse(raw) else {
            continue;
        };
        if !url_allowed(&media, allow_local) {
            continue;
        }
        media
            .query_pairs_mut()
            .append_pair("sig", &token.signature)
            .append_pair("token", &token.value);
        let height = entry
            .get("quality")
            .and_then(Value::as_str)
            .and_then(|quality| quality.trim_end_matches('p').parse::<u32>().ok());
        let frame_rate = entry
            .get("frameRate")
            .and_then(Value::as_f64)
            .filter(|rate| *rate > 0.0);
        let label = match (height, frame_rate) {
            (Some(height), Some(rate)) if rate > 30.0 => {
                format!("{height}p{}", rate.round() as u32)
            }
            (Some(height), _) => format!("{height}p"),
            (None, _) => "source".to_string(),
        };
        variants.push(QualityVariant {
            id: label.clone(),
            label,
            uri: media.to_string(),
            bandwidth: 0,
            width: None,
            height,
            frame_rate,
            audio_only: false,
            is_source: false,
        });
    }
    if variants.is_empty() {
        return Err(TwError::with_message(
            code::NOT_FOUND,
            "the clip has no playable media",
        ));
    }
    variants.sort_by(|a, b| {
        b.height.cmp(&a.height).then_with(|| {
            b.frame_rate
                .partial_cmp(&a.frame_rate)
                .unwrap_or(Ordering::Equal)
        })
    });
    variants[0].is_source = true;
    if let Some(wanted) = request
        .preferred_quality
        .as_deref()
        .map(str::to_ascii_lowercase)
    {
        if let Some(index) = variants
            .iter()
            .position(|variant| variant.label.to_ascii_lowercase().contains(&wanted))
        {
            let preferred = variants.remove(index);
            variants.insert(0, preferred);
        }
    }
    let mut metadata = fresh_metadata("direct", None);
    metadata.refresh_before_ms = token
        .expires_ms
        .map(|expires| expires.saturating_sub(REFRESH_MARGIN_MS));
    Ok(ResolvedPlaybackSource {
        source_uri: variants[0].uri.clone(),
        media_type: "mp4".to_string(),
        quality_variants: variants,
        expires_at_ms: token.expires_ms,
        is_live: false,
        is_vod: true,
        supports_dvr: false,
        capabilities: PlaybackCapabilities::vod(false),
        session_id: random_hex(8),
        headers: BTreeMap::new(),
        recovery_metadata: metadata,
    })
}

fn timed_out() -> TwError {
    TwError::with_message(code::TIMEOUT, "direct playback took too long")
}

/// The direct playback provider the resolver hub calls while direct playback is allowed.
pub struct DirectPlayback {
    shared: Arc<Shared>,
    filter: Arc<RequestFilter>,
    /// Holds the user's web session when they opted into it.
    account: Option<Arc<AuthManager>>,
}

impl DirectPlayback {
    pub fn new(shared: Arc<Shared>, filter: Arc<RequestFilter>) -> Self {
        Self {
            shared,
            filter,
            account: None,
        }
    }

    /// Makes the playback-token request with the web session `account` holds, when it holds one.
    pub fn with_account(mut self, account: Arc<AuthManager>) -> Self {
        self.account = Some(account);
        self
    }

    /// A configured base, validated the way every base URL is, and passed through the user's
    /// request filter like every other playback request.
    fn endpoint(&self, raw: &str, allow_local: bool) -> TwResult<Url> {
        let url = parse_url(raw, allow_local, false)?;
        if self.filter.evaluate(&url).allowed {
            Ok(url)
        } else {
            Err(TwError::new(code::BLOCKED))
        }
    }

    /// One playback-token request: `data.<field>`. An answer that refuses the web session it
    /// carries drops that session; nothing else does, the usher service included.
    async fn token_node(
        &self,
        client: &reqwest::Client,
        gql: &Url,
        body: &Value,
        field: &str,
        missing: &str,
        session: Option<&Secret>,
    ) -> TwResult<Value> {
        let node = graphql(client, gql, body, session)
            .await
            .and_then(|answer| data_object(&answer, field, missing).cloned());
        if let (Err(error), Some(token), Some(account)) = (&node, session, &self.account) {
            if error.code == code::UNAUTHORIZED {
                account.reject_web_session(token);
            }
        }
        node
    }

    async fn stream(
        &self,
        client: &reqwest::Client,
        gql: &Url,
        cfg: &Config,
        subject: Subject<'_>,
        request: &ResolveRequest,
        session: Option<&Secret>,
    ) -> TwResult<ResolvedPlaybackSource> {
        // Both addresses are checked before the first request leaves.
        let usher = self.endpoint(&cfg.usher_base_url, cfg.allow_local_overrides)?;
        let (field, missing, live) = match subject {
            Subject::Live(_) => (
                "streamPlaybackAccessToken",
                "the channel does not exist",
                true,
            ),
            Subject::Vod(_) => (
                "videoPlaybackAccessToken",
                "the video does not exist",
                false,
            ),
        };
        let body = token_request(subject);
        let node = self
            .token_node(client, gql, &body, field, missing, session)
            .await?;
        let token = parse_token(&node)?;
        let url = usher_url(&usher, subject, &token)?;
        let info = master_playlist(client, &url, subject).await?;
        Ok(stream_source(&url, info, &token, request, live))
    }

    async fn resolve_target(
        &self,
        request: &ResolveRequest,
        session: Option<&Secret>,
    ) -> TwResult<ResolvedPlaybackSource> {
        let ctx = self.shared.ctx();
        let gql = self.endpoint(&ctx.cfg.gql_url, ctx.allow_local())?;
        let client = build_client(&ctx.cfg)?;
        match &request.target {
            ResolveTarget::Live(login) => {
                if !valid_login(login) {
                    return Err(TwError::new(code::INVALID_CHANNEL));
                }
                let login = login.to_ascii_lowercase();
                let subject = Subject::Live(&login);
                self.stream(&client, &gql, &ctx.cfg, subject, request, session)
                    .await
            }
            ResolveTarget::Vod(id) => {
                let subject = Subject::Vod(id);
                self.stream(&client, &gql, &ctx.cfg, subject, request, session)
                    .await
            }
            ResolveTarget::Clip(slug) => {
                let body = clip_request(slug);
                let missing = "the clip does not exist";
                let clip = self
                    .token_node(&client, &gql, &body, "clip", missing, session)
                    .await?;
                clip_source(&clip, request, ctx.allow_local())
            }
        }
    }

    /// With the user's web session when there is one, and once more without it when that does
    /// not work. The attempt with the session gets half of `limit`, so the other half is left
    /// for the anonymous one.
    async fn resolve_within(
        &self,
        request: &ResolveRequest,
        limit: Duration,
    ) -> TwResult<ResolvedPlaybackSource> {
        let linked = self
            .account
            .as_ref()
            .and_then(|account| account.web_session_token().map(|token| (account, token)));
        let Some((account, token)) = linked else {
            return self.resolve_target(request, None).await;
        };
        let attempt = self.resolve_target(request, Some(&token));
        let error = match tokio::time::timeout(limit / 2, attempt).await {
            Ok(Ok(source)) => return Ok(source),
            Ok(Err(error)) => error,
            Err(_) => timed_out(),
        };
        // What says something about the target itself would not change without the session.
        if matches!(
            error.code,
            code::NOT_FOUND | code::INVALID_CHANNEL | code::BLOCKED
        ) {
            return Err(error);
        }
        let warning = if account.web_session_token().is_some() {
            format!("{WARNING_FAILED}:{}", error.code)
        } else {
            WARNING_REJECTED.to_string()
        };
        let mut source = self.resolve_target(request, None).await?;
        source.recovery_metadata.attempts += 1;
        source.recovery_metadata.warnings.push(warning);
        Ok(source)
    }
}

impl DirectPlaybackProvider for DirectPlayback {
    fn resolve<'a>(
        &'a self,
        request: &'a ResolveRequest,
    ) -> BoxFuture<'a, TwResult<ResolvedPlaybackSource>> {
        Box::pin(async move {
            let limit = DIRECT_DEADLINE.min(Duration::from_millis(
                self.shared.ctx().cfg.request_timeout_ms,
            ));
            match tokio::time::timeout(limit, self.resolve_within(request, limit)).await {
                Ok(result) => result,
                Err(_) => Err(timed_out()),
            }
        })
    }
}

/// A stand-in for the whole service (token requests, usher playlists, clip tokens), for this
/// module's tests and for the crate's end-to-end test of the gate. Test-only; it keeps the
/// service's request and answer shapes in this file, the only one allowed to know them.
#[cfg(test)]
pub(crate) mod fake_service {
    use super::*;
    use crate::test_server::{Mock, Recorded, Reply as Answer};

    /// Claims as the service signs them, with a far-future expiry and the caller's address.
    pub(crate) const CLAIMS: &str = r#"{"expires":4102444800,"authorization":{"forbidden":false,"reason":""},"geoblock_reason":"","user_ip":"198.51.100.7","channel":"x"}"#;
    /// The caller's address as the playlist's session data names it.
    pub(crate) const SESSION_ADDRESS: &str = "203.0.113.9";

    fn master(host: &str) -> String {
        format!(
            "#EXTM3U\n\
#EXT-X-SESSION-DATA:DATA-ID=\"USER-IP\",VALUE=\"{SESSION_ADDRESS}\"\n\
#EXT-X-STREAM-INF:BANDWIDTH=6830802,RESOLUTION=1920x1080,CODECS=\"avc1.64002A,mp4a.40.2\",FRAME-RATE=60.000,STABLE-VARIANT-ID=\"1080p60\",IVS-NAME=\"1080p60\",IVS-VARIANT-SOURCE=\"source\"\n\
http://{host}/media/1080p60.m3u8\n\
#EXT-X-STREAM-INF:BANDWIDTH=1427999,RESOLUTION=852x480,CODECS=\"avc1.4D401F,mp4a.40.2\",FRAME-RATE=30.000,STABLE-VARIANT-ID=\"480p30\",IVS-NAME=\"480p\",IVS-VARIANT-SOURCE=\"transcode\"\n\
http://{host}/media/480p30.m3u8\n\
#EXT-X-STREAM-INF:BANDWIDTH=160000,CODECS=\"mp4a.40.2\",STABLE-VARIANT-ID=\"audio_only\",IVS-NAME=\"audio_only\",IVS-VARIANT-SOURCE=\"transcode\"\n\
http://{host}/media/audio_only.m3u8\n"
        )
    }

    pub(crate) fn token_answer(video: bool, claims: &str) -> Answer {
        let node = json!({"value": claims, "signature": "signature-abc"});
        let data = if video {
            json!({"videoPlaybackAccessToken": node})
        } else {
            json!({"streamPlaybackAccessToken": node})
        };
        Answer::json(200, &json!({"data": data}))
    }

    /// A stand-in for the whole service: token requests, usher playlists and clip tokens.
    pub(crate) fn twitch(claims: &'static str) -> Mock {
        Mock::start(move |request: &Recorded| answer(request, claims))
    }

    /// What the service answers to `request`, naming its media on the host that was asked.
    pub(crate) fn answer(request: &Recorded, claims: &str) -> Answer {
        answer_from(request, claims, request.header("host").unwrap_or(""))
    }

    /// [`answer`], with the media on `media` (`host:port`).
    pub(crate) fn answer_from(request: &Recorded, claims: &str, media: &str) -> Answer {
        match (request.method.as_str(), request.path()) {
            ("POST", "/gql") => {
                let body = request.json();
                match body["operationName"].as_str() {
                    Some("PlaybackAccessToken") => {
                        token_answer(body["variables"]["isVod"] == true, claims)
                    }
                    Some("VideoAccessToken_Clip") => {
                        let data = json!({"clip": {
                            "playbackAccessToken": {"value": claims, "signature": "signature-abc"},
                            "videoQualities": [
                                {"frameRate": 30, "quality": "480", "sourceURL": format!("http://{media}/clips/a-480.mp4")},
                                {"frameRate": 60, "quality": "720", "sourceURL": format!("http://{media}/clips/a-720.mp4")},
                                {"frameRate": 0, "quality": "360", "sourceURL": ""},
                            ],
                        }});
                        Answer::json(200, &json!({"data": data}))
                    }
                    _ => Answer::json(400, &json!({"error": "Bad Request"})),
                }
            }
            ("GET", path)
                if path.starts_with("/usher/api/v2/channel/hls/")
                    || path.starts_with("/usher/vod/v2/") =>
            {
                Answer::text(200, "application/vnd.apple.mpegurl", &master(media))
            }
            _ => Answer::text(404, "text/plain", ""),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::fake_service::{CLAIMS, SESSION_ADDRESS, answer, token_answer, twitch};
    use super::*;
    use crate::test_server::{Mock, Recorded, Reply as Answer};
    use crate::web_session::Dropped;

    const EXPIRES_MS: u64 = 4_102_444_800_000;

    fn shared_for(mock: &Mock) -> Arc<Shared> {
        let shared = Shared::new().unwrap();
        shared
            .configure(&json!({
                "clientId": "abc123",
                "allowLocalOverrides": true,
                "gqlUrl": format!("{}/gql", mock.base()),
                "usherBaseUrl": format!("{}/usher", mock.base()),
            }))
            .unwrap();
        shared
    }

    fn provider(shared: &Arc<Shared>) -> DirectPlayback {
        DirectPlayback::new(shared.clone(), Arc::new(RequestFilter::new()))
    }

    fn request(target: ResolveTarget) -> ResolveRequest {
        ResolveRequest {
            target,
            preferred_quality: None,
            audio_only: false,
        }
    }

    fn live(login: &str) -> ResolveRequest {
        request(ResolveTarget::Live(login.to_string()))
    }

    /// No request of the flow carries a credential, whatever the host.
    fn assert_anonymous(requests: &[Recorded]) {
        for recorded in requests {
            for name in [
                "authorization",
                "cookie",
                "proxy-authorization",
                "x-device-id",
            ] {
                assert!(
                    recorded.header(name).is_none(),
                    "{} {} carried {name}",
                    recorded.method,
                    recorded.path()
                );
            }
        }
    }

    #[tokio::test]
    async fn a_live_channel_resolves_through_the_token_then_the_usher_playlist() {
        let mock = twitch(CLAIMS);
        let shared = shared_for(&mock);
        let source = provider(&shared)
            .resolve(&live("SomeChannel"))
            .await
            .unwrap();

        assert_eq!(source.recovery_metadata.resolver, "direct");
        assert_eq!(source.media_type, "hls");
        assert!(source.is_live && !source.is_vod);
        assert!(source.headers.is_empty(), "libmpv needs no extra headers");
        assert_eq!(source.quality_variants.len(), 3);
        assert_eq!(
            source
                .quality_variants
                .iter()
                .filter(|variant| variant.is_source)
                .count(),
            1
        );
        assert!(source.quality_variants.iter().any(|v| v.audio_only));
        assert_eq!(source.expires_at_ms, Some(EXPIRES_MS));
        assert_eq!(
            source.recovery_metadata.refresh_before_ms,
            Some(EXPIRES_MS - REFRESH_MARGIN_MS)
        );

        let seen = mock.requests();
        assert_eq!(seen.len(), 2, "one token request and one playlist request");
        let token = &seen[0];
        assert_eq!(token.method, "POST");
        assert_eq!(token.header("client-id"), Some(WEB_CLIENT_ID));
        assert!(
            token
                .header("user-agent")
                .is_some_and(|agent| agent.starts_with("fushi_twitch/")),
            "the honest user agent is kept"
        );
        let body = token.json();
        assert_eq!(body["operationName"], "PlaybackAccessToken");
        assert_eq!(
            body["extensions"]["persistedQuery"]["sha256Hash"],
            ACCESS_TOKEN_QUERY
        );
        assert_eq!(body["variables"]["login"], "somechannel");
        assert_eq!(body["variables"]["isLive"], true);
        assert_eq!(body["variables"]["isVod"], false);
        let usher = &seen[1];
        assert_eq!(usher.method, "GET");
        assert_eq!(usher.path(), "/usher/api/v2/channel/hls/somechannel.m3u8");
        assert_eq!(usher.query_value("sig").as_deref(), Some("signature-abc"));
        assert_eq!(usher.query_value("token").as_deref(), Some(CLAIMS));
        assert_eq!(usher.query_value("allow_source").as_deref(), Some("true"));
        assert_eq!(usher.query_value("fast_bread").as_deref(), Some("true"));
        assert_eq!(usher.header("origin"), Some(PLAYER_ORIGIN));
        assert_anonymous(&seen);

        let wire = serde_json::to_string(&source).unwrap();
        assert!(
            !wire.contains(SESSION_ADDRESS) && !wire.contains("USER-IP"),
            "the playlist's session data never reaches the result"
        );
    }

    #[tokio::test]
    async fn a_video_resolves_through_the_video_usher_path_and_can_seek() {
        let mock = twitch(CLAIMS);
        let shared = shared_for(&mock);
        let source = provider(&shared)
            .resolve(&request(ResolveTarget::Vod("123456789".to_string())))
            .await
            .unwrap();
        assert!(!source.is_live && source.is_vod);
        assert!(source.capabilities.can_seek);
        assert!(!source.capabilities.has_live_edge);
        let seen = mock.requests();
        let body = seen[0].json();
        assert_eq!(body["variables"]["isVod"], true);
        assert_eq!(body["variables"]["vodID"], "123456789");
        assert_eq!(body["variables"]["login"], "");
        assert_eq!(seen[1].path(), "/usher/vod/v2/123456789.m3u8");
        assert_eq!(
            seen[1].query_value("nauthsig").as_deref(),
            Some("signature-abc")
        );
        assert_eq!(seen[1].query_value("nauth").as_deref(), Some(CLAIMS));
        assert!(
            seen[1].query_value("sig").is_none() && seen[1].query_value("fast_bread").is_none(),
            "a video does not use the live parameters"
        );
        assert_anonymous(&seen);
    }

    #[tokio::test]
    async fn the_whole_resolve_is_bounded_not_only_each_request() {
        // Each answer is within one request's limit, the two together are not. Without the
        // bound the playlist's 404 would be the error.
        let mock = Mock::start(|request: &Recorded| {
            std::thread::sleep(Duration::from_millis(400));
            match request.path() {
                "/gql" => token_answer(false, CLAIMS),
                _ => Answer::text(404, "text/plain", ""),
            }
        });
        let shared = shared_for(&mock);
        shared.configure(&json!({"requestTimeoutMs": 600})).unwrap();
        let error = provider(&shared)
            .resolve(&live("somechannel"))
            .await
            .unwrap_err();
        assert_eq!(error.code, code::TIMEOUT);
    }

    #[tokio::test]
    async fn a_clip_resolves_to_signed_media_files_best_quality_first() {
        let mock = twitch(CLAIMS);
        let shared = shared_for(&mock);
        let source = provider(&shared)
            .resolve(&request(ResolveTarget::Clip("SlugName-1".to_string())))
            .await
            .unwrap();
        assert_eq!(source.media_type, "mp4");
        assert!(!source.is_live && source.is_vod && source.capabilities.can_seek);
        let labels: Vec<&str> = source
            .quality_variants
            .iter()
            .map(|variant| variant.label.as_str())
            .collect();
        assert_eq!(labels, ["720p60", "480p"], "unusable entries are skipped");
        assert!(source.quality_variants[0].is_source);
        assert_eq!(source.source_uri, source.quality_variants[0].uri);
        let media = Url::parse(&source.source_uri).unwrap();
        assert_eq!(media.path(), "/clips/a-720.mp4");
        let pairs: Vec<(String, String)> = media.query_pairs().into_owned().collect();
        assert!(pairs.contains(&("sig".to_string(), "signature-abc".to_string())));
        assert!(pairs.contains(&("token".to_string(), CLAIMS.to_string())));
        let seen = mock.requests();
        assert_eq!(seen.len(), 1, "a clip needs only its token request");
        let body = seen[0].json();
        assert_eq!(body["operationName"], "VideoAccessToken_Clip");
        assert_eq!(body["variables"]["slug"], "SlugName-1");
        assert_anonymous(&seen);

        let mut preferred = request(ResolveTarget::Clip("SlugName-1".to_string()));
        preferred.preferred_quality = Some("480".to_string());
        let source = provider(&shared).resolve(&preferred).await.unwrap();
        assert_eq!(source.quality_variants[0].label, "480p");
    }

    #[tokio::test]
    async fn an_offline_channel_and_an_unknown_one_are_not_found() {
        // Offline: the token is issued, the usher service has no such channel.
        let offline = Mock::start(|request: &Recorded| {
            if request.method == "POST" {
                token_answer(false, CLAIMS)
            } else {
                Answer::json(404, &json!([{"error": "Can not find channel"}]))
            }
        });
        let shared = shared_for(&offline);
        let error = provider(&shared).resolve(&live("quiet")).await.unwrap_err();
        assert_eq!(error.code, code::NOT_FOUND);
        assert_eq!(error.status, Some(404));

        // Unknown: the token request itself answers null.
        let unknown = Mock::start(|_: &Recorded| {
            Answer::json(200, &json!({"data": {"streamPlaybackAccessToken": null}}))
        });
        let shared = shared_for(&unknown);
        let error = provider(&shared)
            .resolve(&live("nobody"))
            .await
            .unwrap_err();
        assert_eq!(error.code, code::NOT_FOUND);
        assert_eq!(
            unknown.count(),
            1,
            "no playlist is requested without a token"
        );

        let missing_video = Mock::start(|_: &Recorded| {
            Answer::json(200, &json!({"data": {"videoPlaybackAccessToken": null}}))
        });
        let shared = shared_for(&missing_video);
        let error = provider(&shared)
            .resolve(&request(ResolveTarget::Vod("1".to_string())))
            .await
            .unwrap_err();
        assert_eq!(error.code, code::NOT_FOUND);

        let missing_clip =
            Mock::start(|_: &Recorded| Answer::json(200, &json!({"data": {"clip": null}})));
        let shared = shared_for(&missing_clip);
        let error = provider(&shared)
            .resolve(&request(ResolveTarget::Clip("Gone".to_string())))
            .await
            .unwrap_err();
        assert_eq!(error.code, code::NOT_FOUND);
    }

    #[tokio::test]
    async fn an_integrity_demand_is_its_own_error_whatever_the_status() {
        for (status, body) in [
            (
                200,
                json!({"errors": [{"message": "failed integrity check"}]}),
            ),
            (
                401,
                json!({"error": "Unauthorized", "message": "failed integrity check"}),
            ),
            (
                403,
                json!({"errors": [{"message": "Client-Integrity header is required"}]}),
            ),
        ] {
            let mock = Mock::start(move |_: &Recorded| Answer::json(status, &body));
            let shared = shared_for(&mock);
            let error = provider(&shared).resolve(&live("some")).await.unwrap_err();
            assert_eq!(error.code, code::INTEGRITY_REQUIRED, "status {status}");
            assert_eq!(mock.count(), 1, "nothing else is attempted");
        }
    }

    #[tokio::test]
    async fn a_removed_persisted_query_and_service_failures_map_to_stable_codes() {
        let cases = [
            (
                200,
                json!({"errors": [{"message": "PersistedQueryNotFound"}]}),
                code::DIRECT_UNAVAILABLE,
            ),
            (
                200,
                json!({"errors": [{"message": "service error"}]}),
                code::SERVER_ERROR,
            ),
            (
                200,
                json!({"errors": [{"message": "x", "extensions": {"code": "Unauthenticated"}}]}),
                code::UNAUTHORIZED,
            ),
            (500, json!({"message": "boom"}), code::SERVER_ERROR),
            (400, json!({"message": "bad"}), code::INVALID_REQUEST),
        ];
        for (status, body, expected) in cases {
            let mock = Mock::start(move |_: &Recorded| Answer::json(status, &body));
            let shared = shared_for(&mock);
            let error = provider(&shared).resolve(&live("some")).await.unwrap_err();
            assert_eq!(error.code, expected, "status {status}");
        }

        let limited = Mock::start(|_: &Recorded| {
            Answer::json(429, &json!({"message": "slow down"})).with_header("retry-after", "7")
        });
        let shared = shared_for(&limited);
        let error = provider(&shared).resolve(&live("some")).await.unwrap_err();
        assert_eq!(error.code, code::RATE_LIMITED);
        assert_eq!(error.retry_after_ms, Some(7_000));

        let garbage = Mock::start(|_: &Recorded| Answer::text(200, "text/html", "<html>"));
        let shared = shared_for(&garbage);
        let error = provider(&shared).resolve(&live("some")).await.unwrap_err();
        assert_eq!(error.code, code::MALFORMED);
    }

    #[tokio::test]
    async fn twitchs_own_verdict_fails_before_the_usher_service_is_asked() {
        for claims in [
            r#"{"expires":4102444800,"authorization":{"forbidden":true,"reason":"x"}}"#,
            r#"{"expires":4102444800,"geoblock_reason":"region"}"#,
        ] {
            let mock = twitch(claims);
            let shared = shared_for(&mock);
            let error = provider(&shared).resolve(&live("some")).await.unwrap_err();
            assert_eq!(error.code, code::FORBIDDEN, "{claims}");
            assert_eq!(mock.count(), 1, "only the token request was made");
        }
    }

    #[tokio::test]
    async fn a_playlist_that_is_not_a_master_is_refused() {
        let mock = Mock::start(|request: &Recorded| {
            if request.method == "POST" {
                token_answer(false, CLAIMS)
            } else {
                Answer::text(
                    200,
                    "application/vnd.apple.mpegurl",
                    "#EXTM3U\n#EXT-X-TARGETDURATION:2\n#EXTINF:2,\nhttp://127.0.0.1/0.ts\n",
                )
            }
        });
        let shared = shared_for(&mock);
        let error = provider(&shared).resolve(&live("some")).await.unwrap_err();
        assert_eq!(error.code, code::PLAYLIST_INVALID);
    }

    #[tokio::test]
    async fn a_redirect_is_never_followed_so_no_other_host_gets_the_token() {
        let elsewhere = Mock::start(|_: &Recorded| Answer::text(200, "text/plain", "taken"));
        let target = format!("{}/collect", elsewhere.base());
        // The token request is redirected.
        let first = Mock::start(move |_: &Recorded| Answer::redirect(&target));
        let shared = shared_for(&first);
        let error = provider(&shared).resolve(&live("some")).await.unwrap_err();
        assert_eq!(error.code, code::REDIRECT_BLOCKED);

        // The playlist request (which carries the token) is redirected.
        let target = format!("{}/collect", elsewhere.base());
        let second = Mock::start(move |request: &Recorded| {
            if request.method == "POST" {
                token_answer(false, CLAIMS)
            } else {
                Answer::redirect(&target)
            }
        });
        let shared = shared_for(&second);
        let error = provider(&shared).resolve(&live("some")).await.unwrap_err();
        assert_eq!(error.code, code::REDIRECT_BLOCKED);
        assert_eq!(
            elsewhere.count(),
            0,
            "neither the client id nor the token was sent on"
        );
    }

    #[tokio::test]
    async fn bad_targets_and_blocked_hosts_fail_before_any_request() {
        let mock = twitch(CLAIMS);
        let shared = shared_for(&mock);
        let error = provider(&shared)
            .resolve(&live("not a login"))
            .await
            .unwrap_err();
        assert_eq!(error.code, code::INVALID_CHANNEL);

        let filter = Arc::new(RequestFilter::new());
        filter.configure(true, false, &["127.0.0.1".to_string()], &[]);
        let blocked = DirectPlayback::new(shared.clone(), filter);
        let error = blocked.resolve(&live("some")).await.unwrap_err();
        assert_eq!(error.code, code::BLOCKED);
        assert_eq!(mock.count(), 0, "a blocked host is never contacted");
    }

    /// Shaped like a real web session token (30 letters and digits), and not one.
    const WEB_TOKEN: &str = "websessiontoken0123456789abcde";

    /// An account signed in as 42 that holds [`WEB_TOKEN`].
    fn linked_account() -> Arc<AuthManager> {
        let account = AuthManager::new();
        let record =
            json!({"v": 1, "clientId": "abc123", "accessToken": "account-access", "userId": "42"});
        assert!(account.import_record(&record, "abc123"));
        let stored = json!({"v": 1, "token": WEB_TOKEN, "userId": "42"});
        web_session::restore(&account, &stored).unwrap();
        account
    }

    /// [`twitch`], except that a request carrying a session is answered by `with_session`.
    fn twitch_but(with_session: impl Fn(&Recorded) -> Answer + Send + 'static) -> Mock {
        Mock::start(move |request: &Recorded| {
            if request.header("authorization").is_some() {
                with_session(request)
            } else {
                answer(request, CLAIMS)
            }
        })
    }

    fn session_warnings(source: &ResolvedPlaybackSource) -> Vec<&str> {
        source
            .recovery_metadata
            .warnings
            .iter()
            .map(String::as_str)
            .filter(|warning| warning.starts_with("web_session"))
            .collect()
    }

    /// The token is nowhere in what the service received but the `Authorization` header of the
    /// requests to the GraphQL path.
    fn assert_token_only_on_the_token_requests(requests: &[Recorded]) {
        for recorded in requests {
            let path = recorded.path();
            assert!(!recorded.target.contains(WEB_TOKEN), "{path}");
            assert!(!recorded.body.contains(WEB_TOKEN), "{path}");
            for (name, value) in &recorded.headers {
                if value.contains(WEB_TOKEN) {
                    assert_eq!((path, name.as_str()), ("/gql", "authorization"));
                }
            }
        }
    }

    #[tokio::test]
    async fn the_web_session_goes_on_the_token_request_and_nowhere_else() {
        let mock = twitch(CLAIMS);
        let shared = shared_for(&mock);
        let account = linked_account();
        let provider = provider(&shared).with_account(account.clone());
        for target in [
            ResolveTarget::Live("somechannel".to_string()),
            ResolveTarget::Vod("55".to_string()),
            ResolveTarget::Clip("SlugName-1".to_string()),
        ] {
            let source = provider.resolve(&request(target)).await.unwrap();
            assert!(session_warnings(&source).is_empty());
            assert_eq!(source.recovery_metadata.attempts, 1);
            assert!(!serde_json::to_string(&source).unwrap().contains(WEB_TOKEN));
        }
        let seen = mock.requests();
        assert_eq!(seen.len(), 5);
        let expected = format!("OAuth {WEB_TOKEN}");
        for recorded in &seen {
            let sent = recorded.header("authorization");
            match recorded.path() {
                "/gql" => assert_eq!(sent, Some(expected.as_str())),
                path => assert_eq!(sent, None, "{path}"),
            }
        }
        assert_token_only_on_the_token_requests(&seen);
        assert!(account.take_web_dropped().is_none());
    }

    #[tokio::test]
    async fn a_refused_web_session_is_dropped_and_playback_goes_on_without_it() {
        for (status, body) in [
            (
                401,
                json!({"error": "Unauthorized", "message": "The \"Authorization\" token is invalid."}),
            ),
            (200, json!({"errors": [{"message": "unauthenticated"}]})),
        ] {
            let mock = twitch_but(move |_| Answer::json(status, &body));
            let shared = shared_for(&mock);
            let account = linked_account();
            let provider = provider(&shared).with_account(account.clone());
            let source = provider.resolve(&live("somechannel")).await.unwrap();
            assert_eq!(session_warnings(&source), ["web_session_rejected"]);
            assert_eq!(source.recovery_metadata.attempts, 2);
            assert!(account.web_session_token().is_none(), "{status}");
            assert_eq!(account.take_web_dropped(), Some(Dropped::Rejected));
            let seen = mock.requests();
            assert_eq!(
                seen.len(),
                3,
                "refused, then the anonymous token and playlist"
            );
            assert!(seen[0].header("authorization").is_some());
            assert_anonymous(&seen[1..]);
            assert_token_only_on_the_token_requests(&seen);
            // Gone for good: the next resolve is anonymous from the start.
            let source = provider.resolve(&live("somechannel")).await.unwrap();
            assert!(session_warnings(&source).is_empty());
            assert_anonymous(&mock.requests()[3..]);
        }
    }

    #[tokio::test]
    async fn other_failures_with_the_web_session_fall_back_once_and_keep_it() {
        let region = r#"{"expires":4102444800,"geoblock_reason":"region"}"#;
        for (status, body, failed) in [
            (
                200,
                json!({"errors": [{"message": "failed integrity check"}]}),
                code::INTEGRITY_REQUIRED,
            ),
            (
                401,
                json!({"message": "failed integrity check"}),
                code::INTEGRITY_REQUIRED,
            ),
            (403, json!({"message": "no"}), code::FORBIDDEN),
            (429, json!({"message": "slow down"}), code::RATE_LIMITED),
            (500, json!({"message": "boom"}), code::SERVER_ERROR),
            (
                200,
                json!({"data": {"streamPlaybackAccessToken": {"value": "x"}}}),
                code::MALFORMED,
            ),
            (
                200,
                json!({"data": {"streamPlaybackAccessToken": {"value": region, "signature": "s"}}}),
                code::FORBIDDEN,
            ),
        ] {
            let mock = twitch_but(move |_| Answer::json(status, &body));
            let shared = shared_for(&mock);
            let account = linked_account();
            let source = provider(&shared)
                .with_account(account.clone())
                .resolve(&live("somechannel"))
                .await
                .unwrap();
            assert_eq!(
                session_warnings(&source),
                [format!("web_session_failed:{failed}")]
            );
            assert!(account.web_session_token().is_some(), "{failed}");
            assert!(account.take_web_dropped().is_none());
            assert_eq!(mock.count(), 3, "{failed}: once with it, once without");
        }
    }

    #[tokio::test]
    async fn the_usher_service_refusing_does_not_drop_the_web_session() {
        const LINKED_CLAIMS: &str = r#"{"expires":4102444800,"channel":"linked"}"#;
        let mock = Mock::start(|request: &Recorded| {
            if request.header("authorization").is_some() {
                token_answer(false, LINKED_CLAIMS)
            } else if request.query_value("token").as_deref() == Some(LINKED_CLAIMS) {
                Answer::json(401, &json!([{"error": "unauthorized"}]))
            } else {
                answer(request, CLAIMS)
            }
        });
        let shared = shared_for(&mock);
        let account = linked_account();
        let source = provider(&shared)
            .with_account(account.clone())
            .resolve(&live("somechannel"))
            .await
            .unwrap();
        assert_eq!(
            session_warnings(&source),
            ["web_session_failed:unauthorized"]
        );
        assert!(account.web_session_token().is_some());
        assert!(account.take_web_dropped().is_none());
        assert_eq!(mock.count(), 4);
    }

    #[tokio::test]
    async fn an_answer_about_the_target_is_not_asked_again_without_the_web_session() {
        let unknown = Mock::start(|_: &Recorded| {
            Answer::json(200, &json!({"data": {"streamPlaybackAccessToken": null}}))
        });
        let offline = Mock::start(|request: &Recorded| {
            if request.method == "POST" {
                token_answer(false, CLAIMS)
            } else {
                Answer::json(404, &json!([{"error": "Can not find channel"}]))
            }
        });
        for (mock, requests) in [(&unknown, 1), (&offline, 2)] {
            let shared = shared_for(mock);
            let account = linked_account();
            let error = provider(&shared)
                .with_account(account.clone())
                .resolve(&live("quiet"))
                .await
                .unwrap_err();
            assert_eq!(error.code, code::NOT_FOUND);
            assert_eq!(mock.count(), requests);
            assert!(account.web_session_token().is_some());
        }
    }

    #[tokio::test]
    async fn when_both_attempts_fail_the_answer_is_the_anonymous_ones() {
        let mock = Mock::start(|request: &Recorded| {
            if request.header("authorization").is_some() {
                Answer::json(403, &json!({"message": "no"}))
            } else {
                Answer::json(500, &json!({"message": "boom"}))
            }
        });
        let shared = shared_for(&mock);
        let error = provider(&shared)
            .with_account(linked_account())
            .resolve(&live("somechannel"))
            .await
            .unwrap_err();
        assert_eq!(error.code, code::SERVER_ERROR);
        assert!(!error.to_json().to_string().contains(WEB_TOKEN));
        assert_eq!(mock.count(), 2);
    }

    #[tokio::test]
    async fn a_hung_attempt_with_the_web_session_leaves_time_for_the_anonymous_one() {
        // The server takes one request at a time, so the anonymous request is served only after
        // the hung one: past the half the session attempt gets, inside the whole limit.
        let mock = twitch_but(|_| {
            std::thread::sleep(Duration::from_millis(1_300));
            Answer::json(200, &json!({}))
        });
        let shared = shared_for(&mock);
        shared
            .configure(&json!({"requestTimeoutMs": 2_000}))
            .unwrap();
        let account = linked_account();
        let source = provider(&shared)
            .with_account(account.clone())
            .resolve(&live("somechannel"))
            .await
            .unwrap();
        assert_eq!(session_warnings(&source), ["web_session_failed:timeout"]);
        assert!(account.web_session_token().is_some());
    }

    /// What the service received, with the usher request's random cache buster masked.
    fn received(requests: &[Recorded]) -> Vec<String> {
        requests
            .iter()
            .map(|recorded| {
                let query: Vec<(String, String)> = recorded
                    .query()
                    .into_iter()
                    .map(|(key, value)| {
                        let value = if key == "p" { "*".to_string() } else { value };
                        (key, value)
                    })
                    .collect();
                format!(
                    "{} {} {query:?} {:?} {}",
                    recorded.method,
                    recorded.path(),
                    recorded.headers,
                    recorded.body
                )
            })
            .collect()
    }

    #[tokio::test]
    async fn with_the_option_off_the_requests_are_exactly_the_anonymous_ones() {
        let mock = twitch(CLAIMS);
        let shared = shared_for(&mock);
        let targets = || {
            [
                ResolveTarget::Live("somechannel".to_string()),
                ResolveTarget::Vod("55".to_string()),
                ResolveTarget::Clip("SlugName-1".to_string()),
            ]
        };
        // A provider that knows no account, and one whose account let go of its web session.
        let without = provider(&shared);
        for target in targets() {
            without.resolve(&request(target)).await.unwrap();
        }
        let count = mock.count();
        let account = linked_account();
        account.remove_web_session();
        let off = provider(&shared).with_account(account);
        for target in targets() {
            off.resolve(&request(target)).await.unwrap();
        }
        let seen = mock.requests();
        let (first, second) = seen.split_at(count);
        assert_eq!(received(first), received(second));
        assert_anonymous(&seen);
    }
}
