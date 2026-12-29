//! Helix client: rate-limit aware, bounded retries with exponential backoff and jitter, an
//! 8 MiB response cap and HTTPS validation (plain http only for explicit local overrides).
//!
//! Follow/unfollow: Twitch removed the public `PUT`/`DELETE /users/follows` endpoints in
//! 2023 and offers no supported public write endpoint, so those mutations return the
//! structured `unsupported_by_helix_api` error. The follow *relationship* is read through
//! `GET /channels/followed`.

mod chat_emotes;

use crate::auth::AuthManager;
use crate::config::{Ctx, MAX_BODY_BYTES};
use crate::error::{TwError, TwResult, code};
use crate::net::{
    header_u64, is_retryable, join_base, map_reqwest_error, parse_json_body, parse_url,
    read_limited, status_error,
};
use crate::util::{
    backoff_ms, get_bool, get_str, get_str_list, get_u64, jitter_unit, lock, mono_ms, now_ms,
    optional_channel, valid_id, valid_login,
};
use futures_util::future::join_all;
use reqwest::Method;
use serde_json::{Value, json};
use std::collections::{HashMap, HashSet};
use std::sync::{Arc, Mutex};
use std::time::Duration;

/// Tracks `Ratelimit-Remaining` / `Ratelimit-Reset` (epoch seconds) from the last response.
#[derive(Debug, Default)]
pub struct RateLimiter {
    remaining: Option<u64>,
    reset_at_ms: u64,
}

impl RateLimiter {
    pub fn observe(&mut self, remaining: Option<u64>, reset_secs: Option<u64>) {
        if remaining.is_some() {
            self.remaining = remaining;
        }
        if let Some(reset) = reset_secs {
            self.reset_at_ms = reset.saturating_mul(1000);
        }
    }

    /// How long to hold the next request back. Zero unless the bucket is empty.
    pub fn wait_ms(&self, now_ms: u64, max_wait_ms: u64) -> u64 {
        match self.remaining {
            Some(0) if self.reset_at_ms > now_ms => (self.reset_at_ms - now_ms).min(max_wait_ms),
            _ => 0,
        }
    }
}

#[derive(Debug, Default, Clone)]
pub struct Query(pub Vec<(String, String)>);

impl Query {
    pub fn new() -> Self {
        Self::default()
    }

    pub fn add(&mut self, key: &str, value: impl Into<String>) -> &mut Self {
        self.0.push((key.to_string(), value.into()));
        self
    }

    pub fn opt(&mut self, key: &str, value: Option<String>) -> &mut Self {
        if let Some(value) = value {
            self.0.push((key.to_string(), value));
        }
        self
    }

    pub fn multi(&mut self, key: &str, values: &[String]) -> &mut Self {
        for value in values {
            self.0.push((key.to_string(), value.clone()));
        }
        self
    }
}

pub struct Helix {
    auth: Arc<AuthManager>,
    limiter: Mutex<RateLimiter>,
    global_emotes: Mutex<Option<chat_emotes::GlobalEmotes>>,
}

fn build_url(ctx: &Ctx, path: &str, query: &[(String, String)]) -> TwResult<url::Url> {
    let mut url = parse_url(
        &join_base(&ctx.cfg.helix_base_url, path),
        ctx.allow_local(),
        false,
    )?;
    if !query.is_empty() {
        let mut pairs = url.query_pairs_mut();
        for (key, value) in query {
            pairs.append_pair(key, value);
        }
    }
    Ok(url)
}

fn jittered(ctx: &Ctx, attempt: u32) -> Duration {
    Duration::from_millis(backoff_ms(
        attempt,
        ctx.cfg.retry_base_ms,
        ctx.cfg.retry_cap_ms,
        jitter_unit(),
    ))
}

impl Helix {
    pub fn new(auth: Arc<AuthManager>) -> Arc<Self> {
        Arc::new(Self {
            auth,
            limiter: Mutex::new(RateLimiter::default()),
            global_emotes: Mutex::new(None),
        })
    }

    pub fn auth(&self) -> &Arc<AuthManager> {
        &self.auth
    }

    pub async fn get(&self, ctx: &Ctx, path: &str, query: &[(String, String)]) -> TwResult<Value> {
        self.send(ctx, Method::GET, path, query, None).await
    }

    pub async fn post_json(&self, ctx: &Ctx, path: &str, body: &Value) -> TwResult<Value> {
        self.send(ctx, Method::POST, path, &[], Some(body)).await
    }

    async fn send(
        &self,
        ctx: &Ctx,
        method: Method,
        path: &str,
        query: &[(String, String)],
        body: Option<&Value>,
    ) -> TwResult<Value> {
        let client_id = ctx.client_id()?.to_string();
        let max_retries = ctx.cfg.max_retries;
        let mut attempt: u32 = 0;
        let mut refreshed = false;
        loop {
            let token = self.auth.access_token(ctx).await?;
            let wait = lock(&self.limiter).wait_ms(now_ms(), ctx.cfg.rate_limit_max_wait_ms);
            if wait > 0 {
                tokio::time::sleep(Duration::from_millis(wait)).await;
            }
            let url = build_url(ctx, path, query)?;
            let mut request = ctx
                .http
                .request(method.clone(), url)
                .bearer_auth(&token)
                .header("Client-Id", client_id.as_str());
            if let Some(body) = body {
                request = request.json(body);
            }
            let mut response = match request.send().await {
                Ok(response) => response,
                Err(error) => {
                    let mapped = map_reqwest_error(&error);
                    if is_retryable(&mapped) && attempt < max_retries {
                        tokio::time::sleep(jittered(ctx, attempt)).await;
                        attempt += 1;
                        continue;
                    }
                    return Err(mapped);
                }
            };
            let status = response.status().as_u16();
            let remaining = header_u64(response.headers(), "ratelimit-remaining");
            let reset = header_u64(response.headers(), "ratelimit-reset");
            let retry_after = header_u64(response.headers(), "retry-after");
            lock(&self.limiter).observe(remaining, reset);
            let bytes = read_limited(&mut response, MAX_BODY_BYTES).await?;
            match status {
                200..=299 => return parse_json_body(&bytes),
                401 if !refreshed => {
                    refreshed = true;
                    self.auth.on_unauthorized(ctx, &token).await?;
                    continue;
                }
                429 => {
                    let wait_ms = reset
                        .map(|reset| reset.saturating_mul(1000).saturating_sub(now_ms()))
                        .or_else(|| retry_after.map(|seconds| seconds.saturating_mul(1000)))
                        .unwrap_or_else(|| jittered(ctx, attempt).as_millis() as u64)
                        .min(ctx.cfg.rate_limit_max_wait_ms);
                    if attempt < max_retries {
                        tokio::time::sleep(Duration::from_millis(wait_ms.saturating_add(50))).await;
                        attempt += 1;
                        continue;
                    }
                    let body = parse_json_body(&bytes).unwrap_or(Value::Null);
                    return Err(status_error(status, &body, Some(wait_ms)));
                }
                500 | 502 | 503 | 504 if attempt < max_retries => {
                    tokio::time::sleep(jittered(ctx, attempt)).await;
                    attempt += 1;
                    continue;
                }
                _ => {
                    let body = parse_json_body(&bytes).unwrap_or(Value::Null);
                    return Err(status_error(status, &body, None));
                }
            }
        }
    }

    /// Runs a Helix operation. `None` means the op is not a Helix op.
    pub async fn dispatch(&self, ctx: &Ctx, op: &str, req: &Value) -> Option<TwResult<Value>> {
        let result = match op {
            "current_user" => self.current_user(ctx).await,
            "users" => self.users(ctx, req).await,
            "channels" => self.channels(ctx, req).await,
            "followed_streams" => self.followed_streams(ctx, req).await,
            "followed_carousel" => self.followed_carousel(ctx, req).await,
            "followed_channels" => self.followed_channels(ctx, req).await,
            "recent_archives" => self.recent_archives(ctx, req).await,
            "streams" => self.streams(ctx, req).await,
            "top_categories" => self.top_categories(ctx, req).await,
            "search_channels" => self.search_channels(ctx, req).await,
            "search_categories" => self.search_categories(ctx, req).await,
            "channel_profile" => self.channel_profile(ctx, req).await,
            "channel_page" => self.channel_page(ctx, req).await,
            "follow_status" => self.follow_status(ctx, req).await,
            "follow" | "unfollow" => Err(unsupported_follow()),
            "videos" => self.videos(ctx, req).await,
            "clips" => self.clips(ctx, req).await,
            "schedule" => self.schedule(ctx, req).await,
            "send_chat_message" => self.send_chat_message(ctx, req).await,
            "twitch_chat_emotes" => self.twitch_chat_emotes(ctx, req, mono_ms()).await,
            _ => return None,
        };
        Some(result)
    }

    fn self_id(&self) -> TwResult<String> {
        self.auth
            .user_id()
            .ok_or_else(|| TwError::with_message(code::UNAUTHORIZED, "not signed in"))
    }

    async fn current_user(&self, ctx: &Ctx) -> TwResult<Value> {
        let response = self.get(ctx, "/users", &[]).await?;
        match response["data"].get(0) {
            Some(user) => Ok(norm_user(user)),
            None => Err(TwError::new(code::NOT_FOUND)),
        }
    }

    async fn users(&self, ctx: &Ctx, req: &Value) -> TwResult<Value> {
        let ids = checked_ids(&get_str_list(req, "ids"), 100)?;
        let logins = checked_logins(&get_str_list(req, "logins"), 100)?;
        if ids.is_empty() && logins.is_empty() {
            return Err(invalid("ids or logins are required"));
        }
        let mut query = Query::new();
        query.multi("id", &ids).multi("login", &logins);
        let response = self.get(ctx, "/users", &query.0).await?;
        Ok(json!({"items": rows(&response, norm_user)}))
    }

    async fn channels(&self, ctx: &Ctx, req: &Value) -> TwResult<Value> {
        let ids = checked_ids(&get_str_list(req, "broadcasterIds"), 100)?;
        if ids.is_empty() {
            return Err(invalid("broadcasterIds are required"));
        }
        let mut query = Query::new();
        query.multi("broadcaster_id", &ids);
        let response = self.get(ctx, "/channels", &query.0).await?;
        Ok(json!({"items": rows(&response, norm_channel)}))
    }

    /// One coarse query for the Live tab's "From channels you follow" strip: the
    /// followed channels with their profile, channel metadata, live stream and
    /// last broadcast. Three waves of parallel requests, eight at most: the
    /// followed list with the live followed streams, then the profiles with the
    /// channel metadata, then up to [`CAROUSEL_DATED`] best-effort `/videos`
    /// lookups that date the offline channels. Every other request is
    /// required: its failure is returned as it is, never shown as an offline
    /// channel or as an empty strip.
    async fn followed_carousel(&self, ctx: &Ctx, req: &Value) -> TwResult<Value> {
        let user_id = self.self_id()?;
        let limit = get_u64(req, "first")
            .unwrap_or(CAROUSEL_DEFAULT)
            .clamp(1, CAROUSEL_MAX);
        let mut query = Query::new();
        query
            .add("user_id", user_id)
            .add("first", limit.to_string());
        let (follows, live) = tokio::join!(
            self.get(ctx, "/channels/followed", &query.0),
            self.get(ctx, "/streams/followed", &query.0),
        );
        let follows = follows?;
        let streams = rows(&live?, norm_stream);
        let ids = carousel_ids(&streams, &follows, limit as usize);
        if ids.is_empty() {
            return Ok(json!({"items": []}));
        }

        let mut users_query = Query::new();
        users_query.multi("id", &ids);
        let mut channels_query = Query::new();
        channels_query.multi("broadcaster_id", &ids);
        let (users, channels) = tokio::join!(
            self.get(ctx, "/users", &users_query.0),
            self.get(ctx, "/channels", &channels_query.0),
        );
        let users = rows(&users?, norm_user);
        let channels = rows(&channels?, norm_channel);

        let live_ids: HashSet<&str> = streams
            .iter()
            .filter_map(|stream| stream["userId"].as_str())
            .collect();
        let dated: Vec<&String> = ids
            .iter()
            .filter(|id| !live_ids.contains(id.as_str()))
            .take(CAROUSEL_DATED)
            .collect();
        let found = join_all(dated.iter().map(|id| self.last_stream(ctx, id))).await;
        let last_streams: HashMap<String, Value> = dated
            .iter()
            .zip(found)
            .filter_map(|(id, last)| last.map(|last| ((*id).clone(), last)))
            .collect();

        Ok(json!({
            "items": carousel_items(&ids, &users, &channels, &streams, &last_streams),
        }))
    }

    /// When the channel's latest broadcast started and how long it lasted, or
    /// `None` when it has no archive or the request failed: a decoration of
    /// the carousel, never a reason to fail it.
    async fn last_stream(&self, ctx: &Ctx, user_id: &str) -> Option<Value> {
        let mut query = Query::new();
        query
            .add("user_id", user_id)
            .add("first", "1")
            .add("type", "archive");
        let response = self.get(ctx, "/videos", &query.0).await.ok()?;
        let video = norm_video(response["data"].get(0)?);
        Some(json!({
            "startedAt": video["createdAt"],
            "durationSeconds": video["durationSeconds"],
        }))
    }

    async fn followed_streams(&self, ctx: &Ctx, req: &Value) -> TwResult<Value> {
        let user_id = self.self_id()?;
        let mut query = Query::new();
        query
            .add("user_id", user_id)
            .add("first", first(req))
            .opt("after", cursor(req)?);
        let response = self.get(ctx, "/streams/followed", &query.0).await?;
        Ok(page(&response, norm_stream))
    }

    /// One page of the channels the user follows, in the order Helix lists them
    /// (newest follow first), each with its profile. The profiles are one
    /// best-effort request for the whole page: without them the page still
    /// lists the channels, with a null profile.
    async fn followed_channels(&self, ctx: &Ctx, req: &Value) -> TwResult<Value> {
        let user_id = self.self_id()?;
        let mut query = Query::new();
        query
            .add("user_id", user_id)
            .add("first", first(req))
            .opt("after", cursor(req)?);
        let response = self.get(ctx, "/channels/followed", &query.0).await?;
        let ids = followed_ids(&response);
        let users = if ids.is_empty() {
            Vec::new()
        } else {
            let mut users_query = Query::new();
            users_query.multi("id", &ids);
            match self.get(ctx, "/users", &users_query.0).await {
                Ok(users) => rows(&users, norm_user),
                Err(_) => Vec::new(),
            }
        };
        Ok(followed_channels_page(&response, &users))
    }

    /// The latest archived broadcasts of a few channels, newest first: one
    /// parallel `/videos` request per channel, at most [`ARCHIVE_CHANNELS`]. A
    /// channel whose request fails is left out; only when every one fails is
    /// the (first) error returned.
    async fn recent_archives(&self, ctx: &Ctx, req: &Value) -> TwResult<Value> {
        let user_ids = distinct(checked_ids(
            &get_str_list(req, "userIds"),
            ARCHIVE_CHANNELS,
        )?);
        if user_ids.is_empty() {
            return Err(invalid("userIds are required"));
        }
        let per_channel = get_u64(req, "perChannel")
            .unwrap_or(1)
            .clamp(1, ARCHIVES_PER_CHANNEL);
        let answers = join_all(
            user_ids
                .iter()
                .map(|user_id| self.archives_of(ctx, user_id, per_channel)),
        )
        .await;
        Ok(json!({"items": merge_archives(answers)?}))
    }

    async fn archives_of(&self, ctx: &Ctx, user_id: &str, count: u64) -> TwResult<Vec<Value>> {
        let mut query = Query::new();
        query
            .add("user_id", user_id)
            .add("first", count.to_string())
            .add("type", "archive");
        let response = self.get(ctx, "/videos", &query.0).await?;
        Ok(rows(&response, norm_video))
    }

    async fn streams(&self, ctx: &Ctx, req: &Value) -> TwResult<Value> {
        let languages = get_str_list(req, "languages");
        if languages.len() > 100
            || languages
                .iter()
                .any(|l| l.len() > 8 || !l.bytes().all(|b| b.is_ascii_alphabetic() || b == b'-'))
        {
            return Err(invalid("invalid language filter"));
        }
        let games = checked_ids(&get_str_list(req, "gameIds"), 100)?;
        let user_ids = checked_ids(&get_str_list(req, "userIds"), 100)?;
        let user_logins = checked_logins(&get_str_list(req, "userLogins"), 100)?;
        let mut query = Query::new();
        query
            .add("type", "live")
            .add("first", first(req))
            .opt("after", cursor(req)?)
            .multi("language", &languages)
            .multi("game_id", &games)
            .multi("user_id", &user_ids)
            .multi("user_login", &user_logins);
        let response = self.get(ctx, "/streams", &query.0).await?;
        Ok(page(&response, norm_stream))
    }

    async fn top_categories(&self, ctx: &Ctx, req: &Value) -> TwResult<Value> {
        let mut query = Query::new();
        query.add("first", first(req)).opt("after", cursor(req)?);
        let response = self.get(ctx, "/games/top", &query.0).await?;
        Ok(page(&response, norm_category))
    }

    async fn search_channels(&self, ctx: &Ctx, req: &Value) -> TwResult<Value> {
        let text = search_text(req)?;
        let mut query = Query::new();
        query
            .add("query", text)
            .add("first", first(req))
            .opt("after", cursor(req)?);
        if get_bool(req, "liveOnly") == Some(true) {
            query.add("live_only", "true");
        }
        let response = self.get(ctx, "/search/channels", &query.0).await?;
        Ok(page(&response, norm_search_channel))
    }

    async fn search_categories(&self, ctx: &Ctx, req: &Value) -> TwResult<Value> {
        let text = search_text(req)?;
        let mut query = Query::new();
        query
            .add("query", text)
            .add("first", first(req))
            .opt("after", cursor(req)?);
        let response = self.get(ctx, "/search/categories", &query.0).await?;
        Ok(page(&response, norm_category))
    }

    async fn channel_profile(&self, ctx: &Ctx, req: &Value) -> TwResult<Value> {
        let mut query = Query::new();
        match (optional_channel(req, "login")?, get_str(req, "id")) {
            (Some(login), _) => {
                query.add("login", login);
            }
            (None, Some(id)) if valid_id(&id) => {
                query.add("id", id);
            }
            _ => return Err(invalid("a valid login or id is required")),
        }
        let users = self.get(ctx, "/users", &query.0).await?;
        let user = users["data"]
            .get(0)
            .cloned()
            .ok_or_else(|| TwError::new(code::NOT_FOUND))?;
        let broadcaster_id = user["id"].as_str().unwrap_or("").to_string();
        let mut channel_query = Query::new();
        channel_query.add("broadcaster_id", broadcaster_id.clone());
        let channel = self.get(ctx, "/channels", &channel_query.0).await?;
        let mut stream_query = Query::new();
        stream_query.add("user_id", broadcaster_id.clone());
        let stream = self.get(ctx, "/streams", &stream_query.0).await?;
        let live = stream["data"].get(0).map(norm_stream);
        let following =
            if get_bool(req, "includeFollow") == Some(true) && self.auth.user_id().is_some() {
                Some(self.follow_relation(ctx, &broadcaster_id).await?)
            } else {
                None
            };
        Ok(json!({
            "user": norm_user(&user),
            "channel": norm_channel(channel["data"].get(0).unwrap_or(&Value::Null)),
            "stream": live,
            "isLive": live.is_some(),
            "following": following,
        }))
    }

    /// Coarse-grained channel page query returning user, channel metadata, live
    /// stream, follower total, follow relationship, recent videos, featured
    /// clips, streamed categories with box art, and upcoming schedule in one
    /// FFI round-trip. Optional sections degrade cleanly instead of failing the
    /// whole page.
    async fn channel_page(&self, ctx: &Ctx, req: &Value) -> TwResult<Value> {
        let mut query = Query::new();
        match (optional_channel(req, "login")?, get_str(req, "id")) {
            (Some(login), _) => {
                query.add("login", login);
            }
            (None, Some(id)) if valid_id(&id) => {
                query.add("id", id);
            }
            _ => return Err(invalid("a valid login or id is required")),
        }
        let users = self.get(ctx, "/users", &query.0).await?;
        let user = users["data"]
            .get(0)
            .cloned()
            .ok_or_else(|| TwError::new(code::NOT_FOUND))?;
        let broadcaster_id = user["id"].as_str().unwrap_or("").to_string();
        if !valid_id(&broadcaster_id) {
            return Err(TwError::new(code::NOT_FOUND));
        }

        let mut channel_query = Query::new();
        channel_query.add("broadcaster_id", broadcaster_id.clone());
        let channel_resp = self.get(ctx, "/channels", &channel_query.0).await?;
        let channel_row = channel_resp["data"].get(0).unwrap_or(&Value::Null);

        let mut stream_query = Query::new();
        stream_query.add("user_id", broadcaster_id.clone());
        let stream_resp = self.get(ctx, "/streams", &stream_query.0).await?;
        let live = stream_resp["data"].get(0).map(norm_stream);

        let (following, follow_scope_missing) =
            if get_bool(req, "includeFollow") == Some(true) && self.auth.user_id().is_some() {
                match self.follow_relation(ctx, &broadcaster_id).await {
                    Ok(relation) => (Some(relation), false),
                    Err(err) if matches!(err.code, code::UNAUTHORIZED | code::FORBIDDEN) => {
                        (None, true)
                    }
                    Err(_) => (None, false),
                }
            } else {
                (None, false)
            };

        let mut followers_query = Query::new();
        followers_query
            .add("broadcaster_id", broadcaster_id.clone())
            .add("first", "1");
        let follower_count = match self
            .get(ctx, "/channels/followers", &followers_query.0)
            .await
        {
            Ok(resp) => resp.get("total").and_then(Value::as_i64),
            Err(_) => None,
        };

        let mut videos_query = Query::new();
        videos_query
            .add("user_id", broadcaster_id.clone())
            .add("first", "10")
            .add("type", "archive");
        let recent_videos = match self.get(ctx, "/videos", &videos_query.0).await {
            Ok(resp) => rows(&resp, norm_video),
            Err(_) => Vec::new(),
        };

        let mut featured_query = Query::new();
        featured_query
            .add("broadcaster_id", broadcaster_id.clone())
            .add("first", "10")
            .add("is_featured", "true");
        let mut featured_clips = match self.get(ctx, "/clips", &featured_query.0).await {
            Ok(resp) => rows(&resp, norm_clip),
            Err(_) => Vec::new(),
        };
        if featured_clips.is_empty() {
            let mut clips_query = Query::new();
            clips_query
                .add("broadcaster_id", broadcaster_id.clone())
                .add("first", "10");
            if let Ok(resp) = self.get(ctx, "/clips", &clips_query.0).await {
                featured_clips = rows(&resp, norm_clip);
            }
        }

        let mut game_ids: Vec<String> = Vec::new();
        let mut push_game = |candidate: &str| {
            if !candidate.is_empty()
                && valid_id(candidate)
                && !game_ids.iter().any(|existing| existing == candidate)
                && game_ids.len() < 10
            {
                game_ids.push(candidate.to_string());
            }
        };
        if let Some(gid) = live
            .as_ref()
            .and_then(|s| s.get("gameId"))
            .and_then(Value::as_str)
        {
            push_game(gid);
        }
        if let Some(gid) = channel_row.get("game_id").and_then(Value::as_str) {
            push_game(gid);
        }
        for clip in &featured_clips {
            if let Some(gid) = clip.get("gameId").and_then(Value::as_str) {
                push_game(gid);
            }
        }
        let categories = if game_ids.is_empty() {
            Vec::new()
        } else {
            let mut games_query = Query::new();
            games_query.multi("id", &game_ids);
            match self.get(ctx, "/games", &games_query.0).await {
                Ok(resp) => rows(&resp, norm_category),
                Err(_) => Vec::new(),
            }
        };

        let mut schedule_query = Query::new();
        schedule_query
            .add("broadcaster_id", broadcaster_id)
            .add("first", "10");
        let schedule = match self.get(ctx, "/schedule", &schedule_query.0).await {
            Ok(resp) => resp["data"]["segments"]
                .as_array()
                .map(|list| list.iter().map(norm_schedule_segment).collect())
                .unwrap_or_default(),
            Err(_) => Vec::new(),
        };

        Ok(json!({
            "user": norm_user(&user),
            "channel": norm_channel(channel_row),
            "stream": live,
            "isLive": live.is_some(),
            "following": following,
            "followScopeMissing": follow_scope_missing,
            "followerCount": follower_count,
            "recentVideos": recent_videos,
            "featuredClips": featured_clips,
            "categories": categories,
            "schedule": schedule,
        }))
    }

    async fn schedule(&self, ctx: &Ctx, req: &Value) -> TwResult<Value> {
        let broadcaster = get_str(req, "broadcasterId")
            .filter(|id| valid_id(id))
            .ok_or_else(|| invalid("broadcasterId is required"))?;
        let mut query = Query::new();
        query
            .add("broadcaster_id", broadcaster)
            .add("first", first(req))
            .opt("after", cursor(req)?);
        match self.get(ctx, "/schedule", &query.0).await {
            Ok(response) => {
                let items: Vec<Value> = response["data"]["segments"]
                    .as_array()
                    .map(|list| list.iter().map(norm_schedule_segment).collect())
                    .unwrap_or_default();
                Ok(json!({
                    "items": items,
                    "cursor": response["pagination"].get("cursor").and_then(Value::as_str),
                }))
            }
            Err(error) if error.code == code::NOT_FOUND => Ok(json!({
                "items": [],
                "cursor": null,
            })),
            Err(error) => Err(error),
        }
    }

    async fn follow_relation(&self, ctx: &Ctx, broadcaster_id: &str) -> TwResult<Value> {
        let user_id = self.self_id()?;
        let mut query = Query::new();
        query
            .add("user_id", user_id)
            .add("broadcaster_id", broadcaster_id);
        let response = self.get(ctx, "/channels/followed", &query.0).await?;
        Ok(match response["data"].get(0) {
            Some(row) => json!({"following": true, "followedAt": vo(row, "followed_at")}),
            None => json!({"following": false, "followedAt": null}),
        })
    }

    async fn follow_status(&self, ctx: &Ctx, req: &Value) -> TwResult<Value> {
        let broadcaster = get_str(req, "broadcasterId")
            .filter(|id| valid_id(id))
            .ok_or_else(|| invalid("broadcasterId is required"))?;
        self.follow_relation(ctx, &broadcaster).await
    }

    async fn videos(&self, ctx: &Ctx, req: &Value) -> TwResult<Value> {
        let ids = checked_ids(&get_str_list(req, "ids"), 100)?;
        let user_id = get_str(req, "userId");
        let game_id = get_str(req, "gameId");
        if ids.is_empty() && user_id.is_none() && game_id.is_none() {
            return Err(invalid("ids, userId or gameId is required"));
        }
        for id in user_id.iter().chain(game_id.iter()) {
            if !valid_id(id) {
                return Err(invalid("invalid id"));
            }
        }
        if user_id.is_none() && game_id.is_none() {
            return self.videos_by_id(ctx, &ids).await;
        }
        let mut query = Query::new();
        query
            .multi("id", &ids)
            .opt("user_id", user_id)
            .opt("game_id", game_id)
            .add("first", first(req))
            .opt("after", cursor(req)?)
            .opt(
                "type",
                one_of(req, "type", &["all", "archive", "highlight", "upload"])?,
            )
            .opt("sort", one_of(req, "sort", &["time", "trending", "views"])?)
            .opt(
                "period",
                one_of(req, "period", &["all", "day", "week", "month"])?,
            )
            .opt(
                "language",
                get_str(req, "language").filter(|l| l.len() <= 8),
            );
        let response = self.get(ctx, "/videos", &query.0).await?;
        Ok(page(&response, norm_video))
    }

    /// The videos with these ids that still exist. Helix takes the page size,
    /// the cursor and the filters only with a user or a game, so they are not
    /// sent. Helix documents that it skips an unknown id among known ones, but
    /// it has also been reported to refuse the whole batch with a 404. A refused
    /// batch is therefore asked for one id at a time, so that one deleted video
    /// cannot hide the rest. One id alone keeps its `not_found`.
    async fn videos_by_id(&self, ctx: &Ctx, ids: &[String]) -> TwResult<Value> {
        let mut query = Query::new();
        query.multi("id", ids);
        match self.get(ctx, "/videos", &query.0).await {
            Err(error) if error.code == code::NOT_FOUND && ids.len() > 1 => {}
            answer => return Ok(page(&answer?, norm_video)),
        }
        let answers = join_all(ids.iter().map(|id| async move {
            let mut query = Query::new();
            query.add("id", id.clone());
            self.get(ctx, "/videos", &query.0).await
        }))
        .await;
        let mut items = Vec::new();
        for answer in answers {
            match answer {
                Ok(response) => items.extend(rows(&response, norm_video)),
                Err(error) if error.code == code::NOT_FOUND => {}
                Err(error) => return Err(error),
            }
        }
        Ok(json!({"items": items, "cursor": null}))
    }

    async fn clips(&self, ctx: &Ctx, req: &Value) -> TwResult<Value> {
        let ids = checked_ids(&get_str_list(req, "ids"), 100)?;
        let broadcaster = get_str(req, "broadcasterId");
        let game_id = get_str(req, "gameId");
        if ids.is_empty() && broadcaster.is_none() && game_id.is_none() {
            return Err(invalid("ids, broadcasterId or gameId is required"));
        }
        for id in broadcaster.iter().chain(game_id.iter()) {
            if !valid_id(id) {
                return Err(invalid("invalid id"));
            }
        }
        let mut query = Query::new();
        query
            .multi("id", &ids)
            .opt("broadcaster_id", broadcaster)
            .opt("game_id", game_id)
            .add("first", first(req))
            .opt("after", cursor(req)?)
            .opt("started_at", timestamp(req, "startedAt")?)
            .opt("ended_at", timestamp(req, "endedAt")?);
        if let Some(featured) = get_bool(req, "isFeatured") {
            query.add("is_featured", if featured { "true" } else { "false" });
        }
        let response = self.get(ctx, "/clips", &query.0).await?;
        Ok(page(&response, norm_clip))
    }

    async fn send_chat_message(&self, ctx: &Ctx, req: &Value) -> TwResult<Value> {
        let sender = self.self_id()?;
        let broadcaster = get_str(req, "broadcasterId")
            .filter(|id| valid_id(id))
            .ok_or_else(|| invalid("broadcasterId is required"))?;
        let message = req
            .get("message")
            .and_then(Value::as_str)
            .map(str::trim)
            .filter(|m| !m.is_empty())
            .ok_or_else(|| invalid("message is required"))?;
        if message.chars().count() > 500 {
            return Err(invalid("message is longer than 500 characters"));
        }
        let mut body = json!({
            "broadcaster_id": broadcaster,
            "sender_id": sender,
            "message": message,
        });
        if let Some(parent) = get_str(req, "replyParentMessageId") {
            if !valid_id(&parent) {
                return Err(invalid("invalid replyParentMessageId"));
            }
            body["reply_parent_message_id"] = json!(parent);
        }
        let response = self.post_json(ctx, "/chat/messages", &body).await?;
        let row = response["data"].get(0).unwrap_or(&Value::Null);
        Ok(json!({
            "messageId": vo(row, "message_id"),
            "isSent": vb(row, "is_sent"),
            "dropReason": row.get("drop_reason").filter(|r| !r.is_null()).map(|r| json!({
                "code": vs(r, "code"),
                "message": vs(r, "message"),
            })),
        }))
    }
}

pub fn unsupported_follow() -> TwError {
    TwError::with_message(
        code::UNSUPPORTED_BY_HELIX,
        "Twitch removed the public Helix follow and unfollow endpoints in 2023; following must be done on twitch.tv",
    )
}

fn invalid(message: &str) -> TwError {
    TwError::with_message(code::INVALID_REQUEST, message)
}

fn first(req: &Value) -> String {
    get_u64(req, "first")
        .unwrap_or(20)
        .clamp(1, 100)
        .to_string()
}

/// The page to ask for, under the same name the previous answer gave it
/// (`cursor`, see [`page`]); it reaches Helix as `after`.
fn cursor(req: &Value) -> TwResult<Option<String>> {
    match get_str(req, "cursor") {
        Some(value)
            if value.len() <= 512
                && value.bytes().all(|b| {
                    b.is_ascii_alphanumeric()
                        || matches!(b, b'=' | b'_' | b'-' | b'+' | b'/' | b'.')
                }) =>
        {
            Ok(Some(value))
        }
        Some(_) => Err(invalid("invalid cursor")),
        None => Ok(None),
    }
}

fn search_text(req: &Value) -> TwResult<String> {
    let text = get_str(req, "query").ok_or_else(|| invalid("query is required"))?;
    if text.chars().count() > 100 {
        return Err(invalid("query is too long"));
    }
    Ok(text)
}

fn one_of(req: &Value, key: &str, allowed: &[&str]) -> TwResult<Option<String>> {
    match get_str(req, key) {
        Some(value) if allowed.contains(&value.as_str()) => Ok(Some(value)),
        Some(_) => Err(invalid(&format!("unsupported {key}"))),
        None => Ok(None),
    }
}

fn timestamp(req: &Value, key: &str) -> TwResult<Option<String>> {
    match get_str(req, key) {
        Some(value)
            if value.len() <= 32
                && value.bytes().all(|b| {
                    b.is_ascii_digit() || matches!(b, b'T' | b'Z' | b':' | b'-' | b'+' | b'.')
                }) =>
        {
            Ok(Some(value))
        }
        Some(_) => Err(invalid(&format!("invalid {key}"))),
        None => Ok(None),
    }
}

fn checked_ids(values: &[String], max: usize) -> TwResult<Vec<String>> {
    if values.len() > max || values.iter().any(|v| !valid_id(v)) {
        return Err(invalid("invalid id list"));
    }
    Ok(values.to_vec())
}

fn checked_logins(values: &[String], max: usize) -> TwResult<Vec<String>> {
    if values.len() > max || values.iter().any(|v| !valid_login(v)) {
        return Err(invalid("invalid login list"));
    }
    Ok(values.to_vec())
}

// ---------------------------------------------------------------------- normalization

/// Channels shown by the Live tab's carousel when the caller names no number.
const CAROUSEL_DEFAULT: u64 = 12;
const CAROUSEL_MAX: u64 = 20;
/// Offline channels dated with one `/videos` request each.
const CAROUSEL_DATED: usize = 4;

/// Channels one `recent_archives` call may ask about, one request each.
const ARCHIVE_CHANNELS: usize = 8;
const ARCHIVES_PER_CHANNEL: u64 = 5;

fn distinct(ids: Vec<String>) -> Vec<String> {
    let mut seen: HashSet<String> = HashSet::new();
    ids.into_iter()
        .filter(|id| seen.insert(id.clone()))
        .collect()
}

/// The channels of a `/channels/followed` answer, each once.
fn followed_ids(follows: &Value) -> Vec<String> {
    distinct(
        follows["data"]
            .as_array()
            .into_iter()
            .flatten()
            .filter_map(|row| row["broadcaster_id"].as_str())
            .filter(|id| valid_id(id))
            .map(str::to_string)
            .collect(),
    )
}

/// A `/channels/followed` answer as a page: one item per channel, its names
/// taken from the profile when the row has none.
fn followed_channels_page(follows: &Value, users: &[Value]) -> Value {
    let users = index_by(users, "id");
    let mut listed: HashSet<&str> = HashSet::new();
    let items: Vec<Value> = follows["data"]
        .as_array()
        .into_iter()
        .flatten()
        .filter_map(|row| {
            let id = row["broadcaster_id"].as_str().filter(|id| valid_id(id))?;
            if !listed.insert(id) {
                return None;
            }
            let profile = users.get(id).copied();
            let name = |key: &str, profile_key: &str| {
                vo(row, key)
                    .or_else(|| profile.and_then(|user| vo(user, profile_key)))
                    .unwrap_or_default()
            };
            Some(json!({
                "broadcasterId": id,
                "broadcasterLogin": name("broadcaster_login", "login"),
                "broadcasterName": name("broadcaster_name", "displayName"),
                "followedAt": vo(row, "followed_at"),
                "profile": profile,
            }))
        })
        .collect();
    json!({
        "items": items,
        "cursor": follows["pagination"].get("cursor").and_then(Value::as_str),
    })
}

/// The archives of every channel that answered, newest first. The error is the
/// first one, and only when no channel answered.
fn merge_archives(answers: Vec<TwResult<Vec<Value>>>) -> TwResult<Vec<Value>> {
    let mut archives: Vec<Value> = Vec::new();
    let mut answered = false;
    let mut first_error = None;
    for answer in answers {
        match answer {
            Ok(videos) => {
                answered = true;
                archives.extend(videos);
            }
            Err(error) => first_error = first_error.or(Some(error)),
        }
    }
    if let Some(error) = first_error.filter(|_| !answered) {
        return Err(error);
    }
    // Helix writes every date as `YYYY-MM-DDTHH:MM:SSZ`, which sorts as text.
    archives.sort_by(|a, b| archive_date(b).cmp(archive_date(a)));
    Ok(archives)
}

fn archive_date(video: &Value) -> &str {
    video["publishedAt"]
        .as_str()
        .or_else(|| video["createdAt"].as_str())
        .unwrap_or("")
}

/// The channels of the carousel: the live ones first, then the followed channels
/// in the order Helix lists them, each once, at most `cap`.
fn carousel_ids(live: &[Value], follows: &Value, cap: usize) -> Vec<String> {
    let candidates = live
        .iter()
        .filter_map(|stream| stream["userId"].as_str())
        .chain(
            follows["data"]
                .as_array()
                .into_iter()
                .flatten()
                .filter_map(|row| row["broadcaster_id"].as_str()),
        );
    let mut ids: Vec<String> = Vec::new();
    for id in candidates {
        if ids.len() >= cap {
            break;
        }
        if valid_id(id) && !ids.iter().any(|known| known == id) {
            ids.push(id.to_string());
        }
    }
    ids
}

fn index_by<'a>(rows: &'a [Value], key: &str) -> HashMap<&'a str, &'a Value> {
    rows.iter()
        .filter_map(|row| row.get(key).and_then(Value::as_str).map(|id| (id, row)))
        .collect()
}

/// Pairs each channel id with its profile, channel metadata, live stream and
/// last broadcast. A channel without a profile (a closed account) is dropped:
/// it could not be shown. Missing metadata degrades to an empty channel.
fn carousel_items(
    ids: &[String],
    users: &[Value],
    channels: &[Value],
    live: &[Value],
    last_streams: &HashMap<String, Value>,
) -> Vec<Value> {
    let users = index_by(users, "id");
    let channels = index_by(channels, "broadcasterId");
    let live = index_by(live, "userId");
    ids.iter()
        .filter_map(|id| {
            let user = users.get(id.as_str())?;
            Some(json!({
                "user": user,
                "channel": channels
                    .get(id.as_str())
                    .copied()
                    .cloned()
                    .unwrap_or_else(|| norm_channel(&Value::Null)),
                "stream": live.get(id.as_str()),
                "lastStream": last_streams.get(id),
            }))
        })
        .collect()
}

fn vs(value: &Value, key: &str) -> String {
    value
        .get(key)
        .and_then(Value::as_str)
        .unwrap_or("")
        .to_string()
}

fn vo(value: &Value, key: &str) -> Option<String> {
    value
        .get(key)
        .and_then(Value::as_str)
        .filter(|s| !s.is_empty())
        .map(str::to_string)
}

fn vi(value: &Value, key: &str) -> i64 {
    value.get(key).and_then(Value::as_i64).unwrap_or(0)
}

fn vb(value: &Value, key: &str) -> bool {
    value.get(key).and_then(Value::as_bool).unwrap_or(false)
}

fn vtags(value: &Value, key: &str) -> Vec<String> {
    value
        .get(key)
        .and_then(Value::as_array)
        .map(|rows| {
            rows.iter()
                .filter_map(Value::as_str)
                .map(str::to_string)
                .collect()
        })
        .unwrap_or_default()
}

/// Helix thumbnail templates use `{width}x{height}` (streams) or `%{width}x%{height}` (videos).
/// Both are normalized to `{width}x{height}` for the Dart side to fill in.
pub fn thumbnail_template(url: &str) -> String {
    url.replace("%{width}", "{width}")
        .replace("%{height}", "{height}")
}

/// Parses Helix video durations such as `3h2m1s`.
pub fn parse_duration_secs(text: &str) -> u64 {
    let mut total: u64 = 0;
    let mut number: u64 = 0;
    for c in text.chars() {
        if let Some(digit) = c.to_digit(10) {
            number = number.saturating_mul(10).saturating_add(u64::from(digit));
            continue;
        }
        match c {
            'h' => total = total.saturating_add(number.saturating_mul(3600)),
            'm' => total = total.saturating_add(number.saturating_mul(60)),
            's' => total = total.saturating_add(number),
            _ => {}
        }
        number = 0;
    }
    total
}

fn rows(response: &Value, map: fn(&Value) -> Value) -> Vec<Value> {
    response["data"]
        .as_array()
        .map(|items| items.iter().map(map).collect())
        .unwrap_or_default()
}

fn page(response: &Value, map: fn(&Value) -> Value) -> Value {
    json!({
        "items": rows(response, map),
        "cursor": response["pagination"].get("cursor").and_then(Value::as_str),
    })
}

pub fn norm_user(v: &Value) -> Value {
    json!({
        "id": vs(v, "id"),
        "login": vs(v, "login"),
        "displayName": vs(v, "display_name"),
        "type": vs(v, "type"),
        "broadcasterType": vs(v, "broadcaster_type"),
        "description": vs(v, "description"),
        "profileImageUrl": vs(v, "profile_image_url"),
        "offlineImageUrl": vs(v, "offline_image_url"),
        "createdAt": vo(v, "created_at"),
    })
}

pub fn norm_stream(v: &Value) -> Value {
    json!({
        "id": vs(v, "id"),
        "userId": vs(v, "user_id"),
        "userLogin": vs(v, "user_login"),
        "userName": vs(v, "user_name"),
        "gameId": vs(v, "game_id"),
        "gameName": vs(v, "game_name"),
        "type": vs(v, "type"),
        "title": vs(v, "title"),
        "viewerCount": vi(v, "viewer_count"),
        "startedAt": vo(v, "started_at"),
        "language": vs(v, "language"),
        "thumbnailUrl": thumbnail_template(&vs(v, "thumbnail_url")),
        "tags": vtags(v, "tags"),
        "isMature": vb(v, "is_mature"),
    })
}

pub fn norm_category(v: &Value) -> Value {
    json!({
        "id": vs(v, "id"),
        "name": vs(v, "name"),
        "boxArtUrl": thumbnail_template(&vs(v, "box_art_url")),
        "igdbId": vo(v, "igdb_id"),
    })
}

pub fn norm_search_channel(v: &Value) -> Value {
    json!({
        "id": vs(v, "id"),
        "login": vs(v, "broadcaster_login"),
        "displayName": vs(v, "display_name"),
        "gameId": vs(v, "game_id"),
        "gameName": vs(v, "game_name"),
        "isLive": vb(v, "is_live"),
        "title": vs(v, "title"),
        "thumbnailUrl": vs(v, "thumbnail_url"),
        "tags": vtags(v, "tags"),
        "startedAt": vo(v, "started_at"),
        "language": vs(v, "broadcaster_language"),
    })
}

pub fn norm_channel(v: &Value) -> Value {
    json!({
        "broadcasterId": vs(v, "broadcaster_id"),
        "broadcasterLogin": vs(v, "broadcaster_login"),
        "broadcasterName": vs(v, "broadcaster_name"),
        "language": vs(v, "broadcaster_language"),
        "gameId": vs(v, "game_id"),
        "gameName": vs(v, "game_name"),
        "title": vs(v, "title"),
        "delay": vi(v, "delay"),
        "tags": vtags(v, "tags"),
        "contentClassificationLabels": vtags(v, "content_classification_labels"),
        "isBrandedContent": vb(v, "is_branded_content"),
    })
}

pub fn norm_video(v: &Value) -> Value {
    let duration = vs(v, "duration");
    json!({
        "id": vs(v, "id"),
        "streamId": vo(v, "stream_id"),
        "userId": vs(v, "user_id"),
        "userLogin": vs(v, "user_login"),
        "userName": vs(v, "user_name"),
        "title": vs(v, "title"),
        "description": vs(v, "description"),
        "createdAt": vo(v, "created_at"),
        "publishedAt": vo(v, "published_at"),
        "url": vs(v, "url"),
        "thumbnailUrl": thumbnail_template(&vs(v, "thumbnail_url")),
        "viewCount": vi(v, "view_count"),
        "language": vs(v, "language"),
        "type": vs(v, "type"),
        "durationSeconds": parse_duration_secs(&duration),
        "duration": duration,
    })
}

pub fn norm_clip(v: &Value) -> Value {
    json!({
        "id": vs(v, "id"),
        "url": vs(v, "url"),
        "embedUrl": vs(v, "embed_url"),
        "broadcasterId": vs(v, "broadcaster_id"),
        "broadcasterName": vs(v, "broadcaster_name"),
        "creatorId": vs(v, "creator_id"),
        "creatorName": vs(v, "creator_name"),
        "videoId": vo(v, "video_id"),
        "gameId": vs(v, "game_id"),
        "language": vs(v, "language"),
        "title": vs(v, "title"),
        "viewCount": vi(v, "view_count"),
        "createdAt": vo(v, "created_at"),
        "thumbnailUrl": thumbnail_template(&vs(v, "thumbnail_url")),
        "durationSeconds": v.get("duration").and_then(Value::as_f64).unwrap_or(0.0),
        "vodOffset": v.get("vod_offset").and_then(Value::as_i64),
        "isFeatured": vb(v, "is_featured"),
    })
}

pub fn norm_schedule_segment(v: &Value) -> Value {
    let cat = v.get("category").filter(|c| !c.is_null());
    json!({
        "id": vs(v, "id"),
        "startTime": vo(v, "start_time"),
        "endTime": vo(v, "end_time"),
        "title": vs(v, "title"),
        "canceledUntil": vo(v, "canceled_until"),
        "categoryId": cat.map(|c| vs(c, "id")).unwrap_or_default(),
        "categoryName": cat.map(|c| vs(c, "name")).unwrap_or_default(),
        "isRecurring": vb(v, "is_recurring"),
    })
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

    fn signed_in_helix() -> Arc<Helix> {
        let auth = AuthManager::new();
        let record = json!({
            "v": 1, "clientId": "testclient123", "accessToken": "token",
            "refreshToken": "refresh", "expiresAtMs": 0, "userId": "42",
            "login": "me", "scopes": [],
        });
        assert!(auth.import_record(&record, "testclient123"));
        Helix::new(auth)
    }

    #[test]
    fn rate_limiter_waits_only_when_the_bucket_is_empty() {
        let mut limiter = RateLimiter::default();
        assert_eq!(limiter.wait_ms(1_000, 10_000), 0);
        limiter.observe(Some(5), Some(2));
        assert_eq!(limiter.wait_ms(1_000, 10_000), 0, "tokens remain");
        limiter.observe(Some(0), Some(4));
        assert_eq!(limiter.wait_ms(1_000, 10_000), 3_000);
        assert_eq!(limiter.wait_ms(1_000, 1_500), 1_500, "capped");
        assert_eq!(limiter.wait_ms(4_000, 10_000), 0, "window already reset");
        limiter.observe(Some(30), None);
        assert_eq!(limiter.wait_ms(1_000, 10_000), 0);
    }

    #[test]
    fn query_builder_keeps_order_and_repeats_multi_values() {
        let mut query = Query::new();
        query
            .add("first", "20")
            .opt("after", None)
            .opt("cursor", Some("abc".to_string()))
            .multi("language", &["ja".to_string(), "en".to_string()]);
        assert_eq!(
            query.0,
            vec![
                ("first".to_string(), "20".to_string()),
                ("cursor".to_string(), "abc".to_string()),
                ("language".to_string(), "ja".to_string()),
                ("language".to_string(), "en".to_string()),
            ]
        );
    }

    #[test]
    fn urls_are_built_from_the_configured_base_with_encoded_queries() {
        let ctx = ctx();
        let query = vec![("query".to_string(), "日本語 & more".to_string())];
        let url = build_url(&ctx, "/search/channels", &query).unwrap();
        assert_eq!(url.host_str(), Some("api.twitch.tv"));
        assert_eq!(url.path(), "/helix/search/channels");
        let pairs: Vec<_> = url.query_pairs().into_owned().collect();
        assert_eq!(
            pairs,
            vec![("query".to_string(), "日本語 & more".to_string())]
        );
        assert!(build_url(&ctx, "/users", &[]).unwrap().query().is_none());
    }

    #[test]
    fn video_durations_parse() {
        assert_eq!(parse_duration_secs("3h2m1s"), 10_921);
        assert_eq!(parse_duration_secs("45s"), 45);
        assert_eq!(parse_duration_secs("1h"), 3_600);
        assert_eq!(parse_duration_secs(""), 0);
    }

    #[test]
    fn thumbnails_are_normalized_to_one_template_form() {
        assert_eq!(
            thumbnail_template("https://x/y-{width}x{height}.jpg"),
            "https://x/y-{width}x{height}.jpg"
        );
        assert_eq!(
            thumbnail_template("https://x/y-%{width}x%{height}.jpg"),
            "https://x/y-{width}x{height}.jpg"
        );
    }

    #[test]
    fn stream_and_user_normalization_use_stable_camel_case_keys() {
        let stream = norm_stream(&json!({
            "id": "1", "user_id": "2", "user_login": "name", "user_name": "Name",
            "game_id": "3", "game_name": "Game", "type": "live", "title": "配信",
            "viewer_count": 12, "started_at": "2026-01-01T00:00:00Z", "language": "ja",
            "thumbnail_url": "https://t/{width}x{height}.jpg", "tags": ["日本語"], "is_mature": true,
        }));
        assert_eq!(stream["userLogin"], "name");
        assert_eq!(stream["viewerCount"], 12);
        assert_eq!(stream["title"], "配信");
        assert_eq!(stream["tags"][0], "日本語");
        assert_eq!(stream["isMature"], true);
        let user = norm_user(&json!({"id": "9", "login": "a", "display_name": "A"}));
        assert_eq!(user["displayName"], "A");
        assert_eq!(user["createdAt"], Value::Null);
        let video = norm_video(
            &json!({"id": "v", "duration": "1h1m1s", "thumbnail_url": "https://t/%{width}x%{height}.jpg"}),
        );
        assert_eq!(video["durationSeconds"], 3_661);
        assert_eq!(video["thumbnailUrl"], "https://t/{width}x{height}.jpg");
        let clip = norm_clip(&json!({"id": "c", "duration": 29.9, "vod_offset": 120}));
        assert_eq!(clip["vodOffset"], 120);
        assert!((clip["durationSeconds"].as_f64().unwrap() - 29.9).abs() < 1e-9);
        let category = norm_category(
            &json!({"id": "1", "name": "N", "box_art_url": "https://b/{width}x{height}.jpg"}),
        );
        assert_eq!(category["name"], "N");
    }

    #[test]
    fn pages_carry_the_pagination_cursor() {
        let response =
            json!({"data": [{"id": "1"}, {"id": "2"}], "pagination": {"cursor": "next"}});
        let result = page(&response, norm_category);
        assert_eq!(result["items"].as_array().unwrap().len(), 2);
        assert_eq!(result["cursor"], "next");
        let last = page(&json!({"data": [], "pagination": {}}), norm_category);
        assert_eq!(last["cursor"], Value::Null);
    }

    #[test]
    fn the_cursor_of_an_answer_is_the_cursor_of_the_next_request() {
        let answer = page(
            &json!({"data": [], "pagination": {"cursor": "eyJiIjpudWxsfQ==_-"}}),
            norm_category,
        );
        assert_eq!(
            cursor(&json!({"cursor": answer["cursor"]})).unwrap(),
            Some("eyJiIjpudWxsfQ==_-".to_string())
        );
        assert_eq!(cursor(&json!({"cursor": null})).unwrap(), None);
        assert_eq!(cursor(&json!({})).unwrap(), None);
    }

    #[test]
    fn argument_validation_rejects_injection_attempts() {
        assert_eq!(first(&json!({"first": 500})), "100");
        assert_eq!(first(&json!({})), "20");
        assert_eq!(first(&json!({"first": 0})), "1");
        assert!(cursor(&json!({"cursor": "a&b=c"})).is_err());
        assert!(
            one_of(&json!({"type": "archive"}), "type", &["archive"])
                .unwrap()
                .is_some()
        );
        assert!(one_of(&json!({"type": "x&y"}), "type", &["archive"]).is_err());
        assert!(
            timestamp(&json!({"startedAt": "2026-01-01T00:00:00Z"}), "startedAt")
                .unwrap()
                .is_some()
        );
        assert!(timestamp(&json!({"startedAt": "now; drop"}), "startedAt").is_err());
        assert!(checked_ids(&["12".to_string(), "../x".to_string()], 100).is_err());
        assert!(checked_logins(&["ok_name".to_string()], 100).is_ok());
        assert!(search_text(&json!({"query": ""})).is_err());
    }

    #[tokio::test]
    async fn follow_and_unfollow_return_the_structured_unsupported_error() {
        let helix = signed_in_helix();
        let ctx = ctx();
        for op in ["follow", "unfollow"] {
            let result = helix
                .dispatch(&ctx, op, &json!({"broadcasterId": "1"}))
                .await;
            let error = result.unwrap().unwrap_err();
            assert_eq!(error.code, code::UNSUPPORTED_BY_HELIX);
            assert_eq!(error.to_json()["error"], "unsupported_by_helix_api");
        }
        assert!(
            helix
                .dispatch(&ctx, "not_a_helix_op", &json!({}))
                .await
                .is_none()
        );
    }

    #[tokio::test]
    async fn local_validation_fails_before_any_network_request() {
        let helix = signed_in_helix();
        let ctx = ctx();
        let long = "x".repeat(501);
        let result = helix
            .dispatch(
                &ctx,
                "send_chat_message",
                &json!({"broadcasterId": "1", "message": long}),
            )
            .await
            .unwrap();
        assert_eq!(result.unwrap_err().code, code::INVALID_REQUEST);
        let result = helix
            .dispatch(
                &ctx,
                "send_chat_message",
                &json!({"broadcasterId": "1", "message": "  "}),
            )
            .await
            .unwrap();
        assert_eq!(result.unwrap_err().code, code::INVALID_REQUEST);
        let result = helix.dispatch(&ctx, "videos", &json!({})).await.unwrap();
        assert_eq!(result.unwrap_err().code, code::INVALID_REQUEST);
        let result = helix
            .dispatch(&ctx, "clips", &json!({"gameId": "../x"}))
            .await
            .unwrap();
        assert_eq!(result.unwrap_err().code, code::INVALID_REQUEST);
        let result = helix
            .dispatch(&ctx, "channel_profile", &json!({"login": "a/b"}))
            .await
            .unwrap();
        assert_eq!(result.unwrap_err().code, code::INVALID_CHANNEL);
        let result = helix
            .dispatch(&ctx, "channel_profile", &json!({"login": ""}))
            .await
            .unwrap();
        assert_eq!(result.unwrap_err().code, code::INVALID_CHANNEL);
        let result = helix
            .dispatch(&ctx, "channel_profile", &json!({}))
            .await
            .unwrap();
        assert_eq!(result.unwrap_err().code, code::INVALID_REQUEST);
        let result = helix
            .dispatch(&ctx, "channel_page", &json!({"login": "a/b"}))
            .await
            .unwrap();
        assert_eq!(result.unwrap_err().code, code::INVALID_CHANNEL);
        let result = helix
            .dispatch(&ctx, "channel_page", &json!({}))
            .await
            .unwrap();
        assert_eq!(result.unwrap_err().code, code::INVALID_REQUEST);
        let result = helix
            .dispatch(&ctx, "schedule", &json!({"broadcasterId": "../x"}))
            .await
            .unwrap();
        assert_eq!(result.unwrap_err().code, code::INVALID_REQUEST);
        let result = helix
            .dispatch(&ctx, "search_channels", &json!({}))
            .await
            .unwrap();
        assert_eq!(result.unwrap_err().code, code::INVALID_REQUEST);
    }

    #[test]
    fn schedule_segment_and_featured_clip_normalize_cleanly() {
        let segment = norm_schedule_segment(&json!({
            "id": "seg1",
            "start_time": "2026-12-23T18:00:00Z",
            "end_time": "2026-12-23T21:00:00Z",
            "title": "Evening stream",
            "canceled_until": null,
            "category": {"id": "509658", "name": "Just Chatting"},
            "is_recurring": true,
        }));
        assert_eq!(segment["id"], "seg1");
        assert_eq!(segment["title"], "Evening stream");
        assert_eq!(segment["categoryId"], "509658");
        assert_eq!(segment["categoryName"], "Just Chatting");
        assert_eq!(segment["isRecurring"], true);

        let clip = norm_clip(&json!({
            "id": "ClipSlug",
            "title": "Highlight",
            "is_featured": true,
            "view_count": 5500,
        }));
        assert_eq!(clip["isFeatured"], true);
        assert_eq!(clip["viewCount"], 5500);
    }

    #[test]
    fn channel_carries_the_classification_labels_and_the_branded_content_flag() {
        let channel = norm_channel(&json!({
            "broadcaster_id": "42",
            "broadcaster_login": "demo",
            "broadcaster_name": "Demo",
            "title": "Sponsored stream",
            "content_classification_labels": ["MatureGame", "ProfanityVulgarity"],
            "is_branded_content": true,
        }));
        assert_eq!(channel["isBrandedContent"], true);
        assert_eq!(
            channel["contentClassificationLabels"],
            json!(["MatureGame", "ProfanityVulgarity"])
        );
        let bare = norm_channel(&json!({"broadcaster_id": "42"}));
        assert_eq!(bare["isBrandedContent"], false);
        assert_eq!(bare["contentClassificationLabels"], json!([]));
    }

    fn stream_row(user_id: &str) -> Value {
        norm_stream(&json!({"user_id": user_id, "user_login": format!("login{user_id}")}))
    }

    #[test]
    fn carousel_lists_live_channels_first_then_follows_once_each_up_to_the_cap() {
        let live = [stream_row("30"), stream_row("10")];
        let follows = json!({"data": [
            {"broadcaster_id": "10"},
            {"broadcaster_id": "20"},
            {"broadcaster_id": "not an id"},
            {"broadcaster_id": "40"},
            {"broadcaster_id": "50"},
        ]});
        assert_eq!(
            carousel_ids(&live, &follows, 10),
            ["30", "10", "20", "40", "50"]
        );
        assert_eq!(carousel_ids(&live, &follows, 3), ["30", "10", "20"]);
        assert_eq!(carousel_ids(&live, &follows, 1), ["30"]);
        assert!(carousel_ids(&[], &json!({}), 5).is_empty());
    }

    #[test]
    fn carousel_items_pair_every_part_by_channel_id() {
        let ids = ["10", "20", "30"].map(String::from);
        let users = [
            norm_user(&json!({"id": "10", "login": "ten", "display_name": "Ten"})),
            norm_user(&json!({"id": "20", "login": "twenty", "display_name": "Twenty"})),
        ];
        let channels = [norm_channel(
            &json!({"broadcaster_id": "20", "title": "Late show"}),
        )];
        let live = [stream_row("10")];
        let last_streams = HashMap::from([(
            "20".to_string(),
            json!({"startedAt": "2026-12-22T01:00:00Z", "durationSeconds": 3600}),
        )]);
        let items = carousel_items(&ids, &users, &channels, &live, &last_streams);
        assert_eq!(items.len(), 2, "channel 30 has no profile and is dropped");
        assert_eq!(items[0]["user"]["login"], "ten");
        assert_eq!(items[0]["stream"]["userId"], "10");
        assert_eq!(items[0]["lastStream"], Value::Null);
        assert_eq!(
            items[0]["channel"]["title"], "",
            "missing metadata degrades to an empty channel"
        );
        assert_eq!(items[1]["user"]["login"], "twenty");
        assert_eq!(items[1]["stream"], Value::Null);
        assert_eq!(items[1]["channel"]["title"], "Late show");
        assert_eq!(items[1]["lastStream"]["durationSeconds"], 3600);
    }

    #[tokio::test]
    async fn requests_without_a_session_are_unauthorized_before_the_network() {
        let helix = Helix::new(AuthManager::new());
        let result = helix
            .dispatch(&ctx(), "current_user", &json!({}))
            .await
            .unwrap();
        assert_eq!(result.unwrap_err().code, code::UNAUTHORIZED);
        for (op, req) in [
            ("followed_streams", json!({})),
            ("followed_carousel", json!({})),
            ("followed_channels", json!({"first": 40, "cursor": "next"})),
            ("recent_archives", json!({"userIds": ["1"]})),
            ("videos", json!({"ids": ["1", "2"]})),
        ] {
            let result = helix.dispatch(&ctx(), op, &req).await.unwrap();
            assert_eq!(result.unwrap_err().code, code::UNAUTHORIZED, "{op}");
        }
    }

    #[tokio::test]
    async fn followed_channels_and_archives_reject_bad_arguments_before_the_network() {
        let helix = signed_in_helix();
        let too_many: Vec<String> = (0..=ARCHIVE_CHANNELS).map(|id| id.to_string()).collect();
        for (op, req) in [
            ("followed_channels", json!({"cursor": "a&user_id=1"})),
            ("recent_archives", json!({})),
            ("recent_archives", json!({"userIds": []})),
            ("recent_archives", json!({"userIds": ["1", "../x"]})),
            ("recent_archives", json!({"userIds": too_many})),
        ] {
            let result = helix.dispatch(&ctx(), op, &req).await.unwrap();
            assert_eq!(
                result.unwrap_err().code,
                code::INVALID_REQUEST,
                "{op} {req}"
            );
        }
    }

    #[test]
    fn a_followed_page_pairs_each_channel_with_its_profile_once() {
        let follows = json!({
            "data": [
                {"broadcaster_id": "1", "broadcaster_login": "one", "broadcaster_name": "One",
                 "followed_at": "2026-01-02T03:04:05Z"},
                {"broadcaster_id": "2", "followed_at": "2026-01-01T00:00:00Z"},
                {"broadcaster_id": "1", "broadcaster_login": "one", "broadcaster_name": "One"},
                {"broadcaster_id": "../3", "broadcaster_login": "three"},
                {"broadcaster_login": "none"},
                {"broadcaster_id": "4", "broadcaster_login": "four", "broadcaster_name": "Four"},
            ],
            "pagination": {"cursor": "next"},
        });
        assert_eq!(followed_ids(&follows), ["1", "2", "4"]);
        let users: Vec<Value> = [
            json!({"id": "1", "login": "one", "display_name": "One",
                   "profile_image_url": "https://img/one.png"}),
            json!({"id": "2", "login": "two", "display_name": "Two"}),
        ]
        .iter()
        .map(norm_user)
        .collect();

        let page = followed_channels_page(&follows, &users);

        assert_eq!(page["cursor"], "next");
        let items = page["items"].as_array().unwrap();
        assert_eq!(items.len(), 3);
        assert_eq!(items[0]["broadcasterId"], "1");
        assert_eq!(items[0]["broadcasterLogin"], "one");
        assert_eq!(items[0]["broadcasterName"], "One");
        assert_eq!(items[0]["followedAt"], "2026-01-02T03:04:05Z");
        assert_eq!(
            items[0]["profile"]["profileImageUrl"],
            "https://img/one.png"
        );
        assert_eq!(items[1]["broadcasterLogin"], "two", "from the profile");
        assert_eq!(items[1]["broadcasterName"], "Two", "from the profile");
        assert_eq!(items[2]["broadcasterName"], "Four");
        assert_eq!(items[2]["profile"], Value::Null);
        assert_eq!(items[2]["followedAt"], Value::Null);

        let last = followed_channels_page(&json!({"data": [], "pagination": {}}), &[]);
        assert_eq!(last, json!({"items": [], "cursor": null}));
    }

    #[test]
    fn archives_merge_newest_first_and_survive_a_failed_channel() {
        let archive = |id: &str, published: Option<&str>| {
            norm_video(&json!({
                "id": id, "published_at": published, "created_at": "2026-01-02T00:00:00Z",
            }))
        };
        let merged = merge_archives(vec![
            Ok(vec![
                archive("old", Some("2026-01-01T00:00:00Z")),
                archive("undated", None),
            ]),
            Err(TwError::new(code::NOT_FOUND)),
            Ok(vec![archive("new", Some("2026-01-03T00:00:00Z"))]),
        ])
        .unwrap();
        let ids: Vec<&str> = merged.iter().filter_map(|v| v["id"].as_str()).collect();
        assert_eq!(ids, ["new", "undated", "old"]);

        assert!(merge_archives(vec![Ok(Vec::new())]).unwrap().is_empty());
        let failed = merge_archives(vec![
            Err(TwError::new(code::FORBIDDEN)),
            Err(TwError::new(code::NOT_FOUND)),
        ]);
        assert_eq!(failed.unwrap_err().code, code::FORBIDDEN);
    }
}
