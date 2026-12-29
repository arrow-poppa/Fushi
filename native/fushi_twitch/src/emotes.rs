//! Third-party chat emotes: the public, read-only sets of 7TV v3, BetterTTV v3 and
//! FrankerFaceZ v1.
//!
//! The requests carry nothing of the user. They go out without a token, a client id or a cookie,
//! and the only thing they name is the public id of the channel whose chat is open.
//!
//! Emotes are decoration, so every failure is an empty (or the last known) set and never an
//! error: a chat works the same without them. Each set is kept in memory for a while, because a
//! rotation, a reconnect or coming back to a channel asks for it again. Every service has its own
//! copy of all that, so one that is down or blocked changes nothing about the others.

mod bttv;
mod ffz;
mod seventv;

use crate::config::{Config, Ctx, MAX_BODY_BYTES};
use crate::error::{TwError, TwResult, code};
use crate::filter::RequestFilter;
use crate::net::{FetchRequest, Fetcher, join_base, parse_url};
use crate::util::{get_str, lock, valid_id};
use serde::de::{DeserializeOwned, IgnoredAny};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use std::sync::{Arc, Mutex};
use std::time::Duration;
use url::Url;

pub use bttv::DEFAULT_BASE_URL as DEFAULT_BTTV_BASE_URL;
pub use ffz::DEFAULT_BASE_URL as DEFAULT_FFZ_BASE_URL;
pub use seventv::DEFAULT_BASE_URL as DEFAULT_SEVENTV_BASE_URL;

const REQUEST_TIMEOUT: Duration = Duration::from_secs(6);
const GLOBAL_TTL_MS: u64 = 30 * 60 * 1000;
const CHANNEL_TTL_MS: u64 = 10 * 60 * 1000;
/// How long a failed request is not repeated. Short, because it may have been a bad moment, but
/// not zero: where the service is blocked, every join would wait for the timeout again.
const RETRY_AFTER_MS: u64 = 60 * 1000;
const MAX_CHANNELS: usize = 32;
const MAX_EMOTES_PER_SET: usize = 1_000;
/// The longest name seen in a real set has 77 characters.
const MAX_NAME_CHARS: usize = 128;
const MAX_DIMENSION: u32 = 8_192;

#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct ThirdPartyEmote {
    pub id: String,
    pub name: String,
    pub url: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub width: Option<u32>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub height: Option<u32>,
    pub animated: bool,
    pub zero_width: bool,
    pub provider: &'static str,
}

type Parse = fn(&[u8]) -> Option<Vec<ThirdPartyEmote>>;

/// What is different about one service: where its sets are and how to read them.
struct Provider {
    base: fn(&Config) -> &str,
    global_path: &'static str,
    /// The id of the channel is appended.
    channel_path: &'static str,
    parse_global: Parse,
    parse_channel: Parse,
}

// ------------------------------------------------------------------------------ payload
//
// The payloads are typed on purpose: a large channel answers with more than 2 MB of JSON, most of
// it owners, tags and AVIF files, and only the fields named in the structs are ever kept.

/// A value of the expected shape, or anything else: one odd row must not cost the whole set.
#[derive(Deserialize)]
#[serde(untagged)]
enum Lenient<T> {
    Good(T),
    Other(IgnoredAny),
}

fn parse<T: DeserializeOwned>(body: &[u8]) -> Option<T> {
    serde_json::from_slice(body).ok()
}

/// The rows that can be used, up to the cap.
fn good<T>(
    rows: Vec<Lenient<T>>,
    convert: impl Fn(T) -> Option<ThirdPartyEmote>,
) -> Vec<ThirdPartyEmote> {
    rows.into_iter()
        .filter_map(|row| match row {
            Lenient::Good(raw) => convert(raw),
            Lenient::Other(IgnoredAny) => None,
        })
        .take(MAX_EMOTES_PER_SET)
        .collect()
}

/// `raw` when it is a plain `https` address on the service's own picture host `cdn`. Some answers
/// leave the scheme out. AVIF is refused because not every platform decodes it.
pub(crate) fn cdn_url(raw: &str, cdn: &str) -> Option<String> {
    let url = if raw.starts_with("//") {
        Url::parse(&format!("https:{raw}"))
    } else {
        Url::parse(raw)
    }
    .ok()?;
    let safe = url.scheme() == "https"
        && url.host_str() == Some(cdn)
        && url.port().is_none()
        && url.username().is_empty()
        && url.password().is_none()
        && url.query().is_none()
        && url.fragment().is_none()
        && !url.path().to_ascii_lowercase().ends_with(".avif");
    safe.then(|| url.to_string())
}

/// A name is matched against one word of a message, so one that holds a space never matches.
pub(crate) fn name_ok(name: &str) -> bool {
    !name.is_empty()
        && name.chars().count() <= MAX_NAME_CHARS
        && !name.chars().any(|c| c.is_whitespace() || c.is_control())
}

/// Both sides when both are believable, or neither.
fn size_of(width: Option<u32>, height: Option<u32>) -> (Option<u32>, Option<u32>) {
    let sane = |side: Option<u32>| side.is_some_and(|n| (1..=MAX_DIMENSION).contains(&n));
    if sane(width) && sane(height) {
        (width, height)
    } else {
        (None, None)
    }
}

// ------------------------------------------------------------------------------ cache

type EmoteSet = Arc<Vec<ThirdPartyEmote>>;

#[derive(Clone)]
struct Cached {
    emotes: EmoteSet,
    fresh_until_ms: u64,
}

#[derive(Default)]
struct Cache {
    global: Option<Cached>,
    /// Most recently used last.
    channels: Vec<(String, Cached)>,
}

impl Cache {
    fn channel(&mut self, id: &str) -> Option<Cached> {
        let index = self.channels.iter().position(|(key, _)| key == id)?;
        let entry = self.channels.remove(index);
        let cached = entry.1.clone();
        self.channels.push(entry);
        Some(cached)
    }

    fn store_channel(&mut self, id: &str, cached: Cached) {
        self.channels.retain(|(key, _)| key != id);
        if self.channels.len() >= MAX_CHANNELS {
            self.channels.remove(0);
        }
        self.channels.push((id.to_string(), cached));
    }
}

/// What to keep after a request: the new set, or on a failure the last known one, asked for
/// again soon.
fn settle(
    fetched: Option<Vec<ThirdPartyEmote>>,
    last: Option<Cached>,
    ttl_ms: u64,
    now_ms: u64,
) -> Cached {
    match fetched {
        Some(emotes) => Cached {
            emotes: Arc::new(emotes),
            fresh_until_ms: now_ms.saturating_add(ttl_ms),
        },
        None => Cached {
            emotes: last.map(|cached| cached.emotes).unwrap_or_default(),
            fresh_until_ms: now_ms.saturating_add(RETRY_AFTER_MS),
        },
    }
}

/// One service with the sets it gave.
struct Source {
    provider: Provider,
    cache: Mutex<Cache>,
}

/// The sets one service has for a channel.
struct Sets {
    global: EmoteSet,
    channel: EmoteSet,
}

pub struct EmoteService {
    fetcher: Arc<dyn Fetcher>,
    filter: Arc<RequestFilter>,
    /// The one whose names count most comes last.
    sources: [Source; 3],
}

impl EmoteService {
    pub fn new(fetcher: Arc<dyn Fetcher>, filter: Arc<RequestFilter>) -> Self {
        Self {
            fetcher,
            filter,
            sources: [ffz::PROVIDER, bttv::PROVIDER, seventv::PROVIDER].map(|provider| Source {
                provider,
                cache: Mutex::new(Cache::default()),
            }),
        }
    }

    /// `chat_emotes`: the sets of a channel, those of every service in one list. Only a request
    /// that names no channel is an error. All requests run side by side and none is repeated, so
    /// the command lane is held for one [`REQUEST_TIMEOUT`] at the most.
    pub async fn load(&self, ctx: &Ctx, req: &Value, now_ms: u64) -> TwResult<Value> {
        let id = get_str(req, "broadcasterId")
            .filter(|id| valid_id(id) && id.bytes().all(|b| b.is_ascii_digit()))
            .ok_or_else(|| {
                TwError::with_message(code::INVALID_REQUEST, "broadcasterId must be numeric")
            })?;
        let [ffz, bttv, seventv] = &self.sources;
        let (ffz, bttv, seventv) = tokio::join!(
            self.sets(ctx, ffz, &id, now_ms),
            self.sets(ctx, bttv, &id, now_ms),
            self.sets(ctx, seventv, &id, now_ms),
        );
        let all = [ffz, bttv, seventv];
        let global: Vec<_> = all.iter().flat_map(|sets| sets.global.iter()).collect();
        let channel: Vec<_> = all.iter().flat_map(|sets| sets.channel.iter()).collect();
        Ok(json!({"global": global, "channel": channel}))
    }

    async fn sets(&self, ctx: &Ctx, source: &Source, id: &str, now_ms: u64) -> Sets {
        let (global, channel) = tokio::join!(
            self.global(ctx, source, now_ms),
            self.channel(ctx, source, id, now_ms),
        );
        Sets { global, channel }
    }

    async fn global(&self, ctx: &Ctx, source: &Source, now_ms: u64) -> EmoteSet {
        let last = lock(&source.cache).global.clone();
        if let Some(cached) = last.as_ref().filter(|c| now_ms < c.fresh_until_ms) {
            return cached.emotes.clone();
        }
        let provider = &source.provider;
        let fetched = self
            .fetch(
                ctx,
                (provider.base)(&ctx.cfg),
                provider.global_path,
                provider.parse_global,
            )
            .await;
        let cached = settle(fetched, last, GLOBAL_TTL_MS, now_ms);
        lock(&source.cache).global = Some(cached.clone());
        cached.emotes
    }

    async fn channel(&self, ctx: &Ctx, source: &Source, id: &str, now_ms: u64) -> EmoteSet {
        let last = lock(&source.cache).channel(id);
        if let Some(cached) = last.as_ref().filter(|c| now_ms < c.fresh_until_ms) {
            return cached.emotes.clone();
        }
        let provider = &source.provider;
        let path = format!("{}{id}", provider.channel_path);
        let fetched = self
            .fetch(
                ctx,
                (provider.base)(&ctx.cfg),
                &path,
                provider.parse_channel,
            )
            .await;
        let cached = settle(fetched, last, CHANNEL_TTL_MS, now_ms);
        lock(&source.cache).store_channel(id, cached.clone());
        cached.emotes
    }

    /// `None` when the service did not answer usefully. "Not found" is an answer: the channel
    /// does not use the service.
    async fn fetch(
        &self,
        ctx: &Ctx,
        base: &str,
        path: &str,
        parse: Parse,
    ) -> Option<Vec<ThirdPartyEmote>> {
        let url = parse_url(&join_base(base, path), ctx.allow_local(), false).ok()?;
        if !self.filter.evaluate(&url).allowed {
            return None;
        }
        let response = self
            .fetcher
            .get(FetchRequest {
                url,
                headers: vec![("accept".to_string(), "application/json".to_string())],
                max_bytes: MAX_BODY_BYTES,
                timeout: REQUEST_TIMEOUT,
            })
            .await
            .ok()?;
        match response.status {
            200..=299 => parse(&response.body),
            404 => Some(Vec::new()),
            _ => None,
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::config::Shared;
    use crate::net::FetchResponse;
    use futures_util::future::BoxFuture;
    use std::collections::HashMap;
    use tokio::sync::Barrier;

    pub fn names(emotes: &[ThirdPartyEmote]) -> Vec<&str> {
        emotes.iter().map(|e| e.name.as_str()).collect()
    }

    #[test]
    fn a_picture_only_ever_comes_from_the_emote_cdn_over_https() {
        const CDN: &str = "cdn.example";
        for raw in ["//cdn.example/emote/a/2", "https://cdn.example/emote/a/2"] {
            assert_eq!(
                cdn_url(raw, CDN).as_deref(),
                Some("https://cdn.example/emote/a/2")
            );
        }
        for raw in [
            "http://cdn.example/emote/a",
            "//evil.example/emote/a",
            "//cdn.example.evil.example/emote/a",
            "//evil.example/cdn.example/emote/a",
            "//user@cdn.example/emote/a",
            "//user:pw@cdn.example/emote/a",
            "//cdn.example@evil.example/emote/a",
            "//cdn.example:8443/emote/a",
            "//cdn.example/emote/a?next=",
            "//cdn.example/emote/a#",
            "//cdn.example/emote/a/2x.avif",
            "//cdn.example/emote/a/2X.AVIF",
            "//127.0.0.1/emote/a",
            "file:///emote/a",
            "/emote/a",
            "",
        ] {
            assert_eq!(cdn_url(raw, CDN), None, "{raw}");
        }
    }

    /// Answers by host and path and records what was asked. Anything without an answer fails to
    /// connect.
    #[derive(Default)]
    struct Service {
        answers: Mutex<HashMap<String, (u16, Vec<u8>)>>,
        asked: Mutex<Vec<String>>,
        headers: Mutex<Vec<(String, String)>>,
        /// Holds every request back until this many are waiting.
        together: Option<Barrier>,
    }

    impl Service {
        fn answer(&self, address: &str, status: u16, body: Vec<u8>) {
            lock(&self.answers).insert(address.to_string(), (status, body));
        }

        /// Everything asked for since the last call, sorted.
        fn asked(&self) -> Vec<String> {
            let mut asked = std::mem::take(&mut *lock(&self.asked));
            asked.sort();
            asked
        }
    }

    impl Fetcher for Service {
        fn get<'a>(&'a self, request: FetchRequest) -> BoxFuture<'a, TwResult<FetchResponse>> {
            Box::pin(async move {
                assert_eq!(request.url.scheme(), "https");
                assert_eq!(request.url.query(), None);
                assert!(request.timeout <= Duration::from_secs(6));
                lock(&self.headers).extend(request.headers);
                let host = request.url.host_str().unwrap();
                let address = format!("{host}{}", request.url.path());
                lock(&self.asked).push(address.clone());
                if let Some(together) = &self.together {
                    together.wait().await;
                }
                match lock(&self.answers).get(&address).cloned() {
                    Some((status, body)) => Ok(FetchResponse {
                        status,
                        body,
                        content_type: None,
                    }),
                    None => Err(TwError::new(code::NETWORK)),
                }
            })
        }
    }

    const BTTV_GLOBAL: &str = "api.betterttv.net/3/cached/emotes/global";
    const BTTV_42: &str = "api.betterttv.net/3/cached/users/twitch/42";
    const FFZ_GLOBAL: &str = "api.frankerfacez.com/v1/set/global";
    const FFZ_42: &str = "api.frankerfacez.com/v1/room/id/42";
    const SEVENTV_GLOBAL: &str = "7tv.io/v3/emote-sets/global";
    const SEVENTV_42: &str = "7tv.io/v3/users/twitch/42";
    /// Sorted, like [`Service::asked`].
    const GLOBALS: [&str; 3] = [SEVENTV_GLOBAL, BTTV_GLOBAL, FFZ_GLOBAL];
    const CHANNELS: [&str; 3] = [SEVENTV_42, BTTV_42, FFZ_42];
    const ALL: [&str; 6] = [
        SEVENTV_GLOBAL,
        SEVENTV_42,
        BTTV_GLOBAL,
        BTTV_42,
        FFZ_42,
        FFZ_GLOBAL,
    ];

    struct Rig {
        service: Arc<Service>,
        filter: Arc<RequestFilter>,
        emotes: EmoteService,
        ctx: Ctx,
    }

    impl Rig {
        fn new() -> Self {
            Self::over(Service::default())
        }

        fn over(service: Service) -> Self {
            let service = Arc::new(service);
            let filter = Arc::new(RequestFilter::new());
            Self {
                emotes: EmoteService::new(service.clone(), filter.clone()),
                service,
                filter,
                ctx: Shared::new().unwrap().ctx(),
            }
        }

        /// Every service answers for channel 42.
        fn all_answer(&self) {
            let service = &self.service;
            service.answer(SEVENTV_GLOBAL, 200, seventv::tests::global_of("7g"));
            service.answer(SEVENTV_42, 200, seventv::tests::channel_of("7c"));
            service.answer(BTTV_GLOBAL, 200, bttv::tests::global_of("bg"));
            service.answer(BTTV_42, 200, bttv::tests::channel_of("bc"));
            service.answer(FFZ_GLOBAL, 200, ffz::tests::global_of("fg"));
            service.answer(FFZ_42, 200, ffz::tests::channel_of("fc"));
        }

        /// The names of both lists of channel `id` at `now_ms`.
        async fn load(&self, id: &str, now_ms: u64) -> (Vec<String>, Vec<String>) {
            let reply = self
                .emotes
                .load(&self.ctx, &json!({"broadcasterId": id}), now_ms)
                .await
                .unwrap();
            let names = |key: &str| {
                reply[key]
                    .as_array()
                    .unwrap()
                    .iter()
                    .map(|e| e["name"].as_str().unwrap().to_string())
                    .collect()
            };
            (names("global"), names("channel"))
        }
    }

    fn both(global: &[&str], channel: &[&str]) -> (Vec<String>, Vec<String>) {
        let owned = |names: &[&str]| names.iter().map(|name| name.to_string()).collect();
        (owned(global), owned(channel))
    }

    #[tokio::test]
    async fn sets_are_reused_until_they_expire_and_nothing_of_the_user_is_sent() {
        let rig = Rig::new();
        rig.all_answer();
        let first = both(&["fg", "bg", "7g"], &["fc", "bc", "7c"]);
        assert_eq!(rig.load("42", 0).await, first);
        assert_eq!(rig.service.asked(), ALL);
        assert_eq!(rig.load("42", CHANNEL_TTL_MS - 1).await, first);
        assert!(rig.service.asked().is_empty());
        // A channel's set changes more often than the global one.
        rig.service
            .answer(BTTV_42, 200, bttv::tests::channel_of("new"));
        let second = both(&["fg", "bg", "7g"], &["fc", "new", "7c"]);
        assert_eq!(rig.load("42", CHANNEL_TTL_MS).await, second);
        assert_eq!(rig.service.asked(), CHANNELS);
        assert_eq!(rig.load("42", GLOBAL_TTL_MS).await, second);
        assert_eq!(rig.service.asked(), ALL);
        assert!(
            lock(&rig.service.headers)
                .iter()
                .all(|(name, value)| name == "accept" && value == "application/json"),
            "nothing else is sent"
        );
    }

    #[tokio::test]
    async fn all_requests_run_side_by_side() {
        let rig = Rig::over(Service {
            together: Some(Barrier::new(ALL.len())),
            ..Service::default()
        });
        rig.all_answer();
        let load = rig.load("42", 0);
        let loaded = tokio::time::timeout(Duration::from_secs(10), load)
            .await
            .expect("every request must be under way before the first one is answered");
        assert_eq!(loaded, both(&["fg", "bg", "7g"], &["fc", "bc", "7c"]));
    }

    #[tokio::test]
    async fn one_service_that_fails_changes_nothing_about_the_others() {
        // Down from the start: its names are missing and only it is asked again.
        for (global, channel, left) in [
            (SEVENTV_GLOBAL, SEVENTV_42, ["f", "b"]),
            (BTTV_GLOBAL, BTTV_42, ["f", "7"]),
            (FFZ_GLOBAL, FFZ_42, ["b", "7"]),
        ] {
            let rig = Rig::new();
            rig.all_answer();
            rig.service.answer(global, 503, Vec::new());
            lock(&rig.service.answers).remove(channel);
            let left_global = left.map(|name| format!("{name}g"));
            let left_channel = left.map(|name| format!("{name}c"));
            let expected = (left_global.to_vec(), left_channel.to_vec());
            assert_eq!(rig.load("42", 0).await, expected);
            assert_eq!(rig.service.asked(), ALL);
            assert_eq!(rig.load("42", RETRY_AFTER_MS - 1).await, expected);
            assert!(rig.service.asked().is_empty());
            rig.all_answer();
            assert_eq!(
                rig.load("42", RETRY_AFTER_MS).await,
                both(&["fg", "bg", "7g"], &["fc", "bc", "7c"])
            );
            let mut again = [global, channel];
            again.sort_unstable();
            assert_eq!(rig.service.asked(), again);
        }

        // Down later: its last sets stay, and the others still get their new ones.
        let rig = Rig::new();
        rig.all_answer();
        rig.load("42", 0).await;
        rig.service.answer(BTTV_42, 200, b"<html>".to_vec());
        rig.service
            .answer(FFZ_42, 200, ffz::tests::channel_of("new"));
        assert_eq!(rig.load("42", CHANNEL_TTL_MS).await.1, ["new", "bc", "7c"]);
    }

    #[tokio::test]
    async fn a_failure_is_an_empty_set_or_the_last_known_one() {
        let rig = Rig::new();
        let empty = both(&[], &[]);
        // No connection, an error page, a rate limit and a server error.
        for (now, answer) in [
            (0, None),
            (RETRY_AFTER_MS, Some((200, b"<html>".to_vec()))),
            (2 * RETRY_AFTER_MS, Some((429, Vec::new()))),
            (3 * RETRY_AFTER_MS, Some((503, Vec::new()))),
        ] {
            if let Some((status, body)) = answer {
                for address in ALL {
                    rig.service.answer(address, status, body.clone());
                }
            }
            assert_eq!(rig.load("42", now).await, empty);
            assert_eq!(rig.service.asked(), ALL);
            // Not asked again right away.
            assert_eq!(rig.load("42", now + RETRY_AFTER_MS - 1).await, empty);
            assert!(rig.service.asked().is_empty());
        }
        let good = 4 * RETRY_AFTER_MS;
        rig.all_answer();
        let known = both(&["fg", "bg", "7g"], &["fc", "bc", "7c"]);
        assert_eq!(rig.load("42", good).await, known);
        for address in CHANNELS {
            rig.service.answer(address, 503, Vec::new());
        }
        assert_eq!(rig.load("42", good + CHANNEL_TTL_MS).await, known);
        // "Not found" is no failure: the channel stopped using them, and that is kept.
        for address in CHANNELS {
            rig.service.answer(address, 404, b"{}".to_vec());
        }
        let gone = good + CHANNEL_TTL_MS + RETRY_AFTER_MS;
        assert!(rig.load("42", gone).await.1.is_empty());
        rig.service.asked();
        assert!(rig.load("42", gone + CHANNEL_TTL_MS - 1).await.1.is_empty());
        assert!(rig.service.asked().is_empty());
        rig.load("42", good + GLOBAL_TTL_MS).await;
        assert_eq!(
            rig.service
                .asked()
                .iter()
                .filter(|address| GLOBALS.contains(&address.as_str()))
                .count(),
            GLOBALS.len()
        );
    }

    #[tokio::test]
    async fn only_the_least_recently_used_channel_is_forgotten() {
        let rig = Rig::new();
        let of = |id: usize| {
            [
                format!("7tv.io/v3/users/twitch/{id}"),
                format!("api.betterttv.net/3/cached/users/twitch/{id}"),
                format!("api.frankerfacez.com/v1/room/id/{id}"),
            ]
        };
        for address in GLOBALS {
            rig.service.answer(address, 404, Vec::new());
        }
        for id in 1..=MAX_CHANNELS + 1 {
            for address in of(id) {
                rig.service.answer(&address, 404, Vec::new());
            }
        }
        for id in 1..=MAX_CHANNELS {
            rig.load(&id.to_string(), 0).await;
        }
        rig.load("1", 0).await;
        rig.load(&(MAX_CHANNELS + 1).to_string(), 0).await;
        rig.service.asked();
        rig.load("1", 0).await;
        assert!(rig.service.asked().is_empty(), "used again, so kept");
        rig.load("2", 0).await;
        assert_eq!(rig.service.asked(), of(2));
        for source in &rig.emotes.sources {
            assert_eq!(lock(&source.cache).channels.len(), MAX_CHANNELS);
        }
    }

    #[tokio::test]
    async fn only_a_numeric_channel_id_reaches_the_address() {
        let rig = Rig::new();
        for id in ["", " ", "abc", "4/2", "42?x=1", "../42", "４２", "-1"] {
            let error = rig
                .emotes
                .load(&rig.ctx, &json!({"broadcasterId": id}), 0)
                .await
                .unwrap_err();
            assert_eq!(error.code, code::INVALID_REQUEST, "{id}");
        }
        for req in [json!({}), json!({"broadcasterId": 42})] {
            assert!(rig.emotes.load(&rig.ctx, &req, 0).await.is_err());
        }
        assert!(rig.service.asked().is_empty());
    }

    #[tokio::test]
    async fn the_request_filter_applies_to_each_service() {
        let rig = Rig::new();
        rig.all_answer();
        rig.filter
            .configure(true, false, &["7tv.io".to_string()], &[]);
        assert_eq!(rig.load("42", 0).await, both(&["fg", "bg"], &["fc", "bc"]));
        assert_eq!(
            rig.service.asked(),
            [BTTV_GLOBAL, BTTV_42, FFZ_42, FFZ_GLOBAL]
        );
    }
}
