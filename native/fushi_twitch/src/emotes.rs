//! Third-party chat emotes: the public, read-only 7TV v3 sets.
//!
//! The requests carry nothing of the user. They go out without a token, a client id or a cookie,
//! and the only thing they name is the public id of the channel whose chat is open.
//!
//! Emotes are decoration, so every failure is an empty (or the last known) set and never an
//! error: a chat works the same without them. Each set is kept in memory for a while, because a
//! rotation, a reconnect or coming back to a channel asks for it again.

use crate::config::{Ctx, MAX_BODY_BYTES};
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

pub const DEFAULT_SEVENTV_BASE_URL: &str = "https://7tv.io/v3";
/// The only host an emote picture may come from.
const EMOTE_CDN_HOST: &str = "cdn.7tv.app";
const PROVIDER: &str = "7tv";

/// Bit of an emote's own `data.flags`: it was made to be drawn over the emote before it.
const FLAG_ZERO_WIDTH: u64 = 1 << 8;
/// The same meaning in `flags` of the set's entry, where it is another bit: a channel can mark
/// an emote of its set this way whatever the emote itself says.
const ENTRY_FLAG_ZERO_WIDTH: u64 = 1;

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

/// The files worth loading, best first. AVIF is left out because not every platform decodes it,
/// and the larger sizes because a chat line is never that high.
const FILES: [&str; 6] = ["2x.webp", "1x.webp", "2x.png", "1x.png", "2x.gif", "1x.gif"];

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

// ------------------------------------------------------------------------------ payload
//
// Typed on purpose: a large channel answers with more than 2 MB of JSON, most of it owners, tags
// and AVIF files, and only the fields named here are ever kept.

/// A value of the expected shape, or anything else: one odd row must not cost the whole set.
#[derive(Deserialize)]
#[serde(untagged)]
enum Lenient<T> {
    Good(T),
    Other(IgnoredAny),
}

#[derive(Deserialize)]
struct RawSet {
    #[serde(default)]
    emotes: Option<Vec<Lenient<RawEmote>>>,
}

/// `/users/twitch/{id}`: the channel's active set is one field of it, null when it has none.
#[derive(Deserialize)]
struct RawConnection {
    #[serde(default)]
    emote_set: Option<RawSet>,
}

#[derive(Deserialize)]
struct RawEmote {
    id: String,
    name: String,
    #[serde(default)]
    flags: Option<u64>,
    data: RawData,
}

#[derive(Deserialize)]
struct RawData {
    #[serde(default)]
    flags: Option<u64>,
    #[serde(default)]
    animated: Option<bool>,
    host: RawHost,
}

#[derive(Deserialize)]
struct RawHost {
    url: String,
    #[serde(default)]
    files: Vec<Lenient<RawFile>>,
}

#[derive(Deserialize)]
struct RawFile {
    name: String,
    #[serde(default)]
    format: Option<String>,
    #[serde(default)]
    width: Option<u32>,
    #[serde(default)]
    height: Option<u32>,
}

/// The address of `file` below the emote's `host`, which the service writes without a scheme.
/// Anything that is not plain `https` on the emote CDN is refused.
fn picture_url(host: &str, file: &str) -> Option<String> {
    let base = if host.starts_with("//") {
        format!("https:{host}")
    } else {
        host.to_string()
    };
    let url = Url::parse(&join_base(&base, file)).ok()?;
    let safe = url.scheme() == "https"
        && url.host_str() == Some(EMOTE_CDN_HOST)
        && url.port().is_none()
        && url.username().is_empty()
        && url.password().is_none()
        && url.query().is_none()
        && url.fragment().is_none();
    safe.then(|| url.to_string())
}

fn best_file(files: &[Lenient<RawFile>]) -> Option<&RawFile> {
    FILES.iter().find_map(|wanted| {
        files.iter().find_map(|file| match file {
            Lenient::Good(file)
                if file.name == *wanted
                    && !file
                        .format
                        .as_deref()
                        .is_some_and(|format| format.eq_ignore_ascii_case("AVIF")) =>
            {
                Some(file)
            }
            _ => None,
        })
    })
}

/// A name is matched against one word of a message, so one that holds a space never matches.
fn name_ok(name: &str) -> bool {
    !name.is_empty()
        && name.chars().count() <= MAX_NAME_CHARS
        && !name.chars().any(|c| c.is_whitespace() || c.is_control())
}

fn convert(raw: RawEmote) -> Option<ThirdPartyEmote> {
    if !valid_id(&raw.id) || !name_ok(&raw.name) {
        return None;
    }
    let file = best_file(&raw.data.host.files)?;
    let url = picture_url(&raw.data.host.url, &file.name)?;
    let (width, height) = match (file.width, file.height) {
        (Some(w), Some(h))
            if (1..=MAX_DIMENSION).contains(&w) && (1..=MAX_DIMENSION).contains(&h) =>
        {
            (Some(w), Some(h))
        }
        _ => (None, None),
    };
    Some(ThirdPartyEmote {
        id: raw.id,
        name: raw.name,
        url,
        width,
        height,
        animated: raw.data.animated.unwrap_or(false) && !file.name.ends_with(".png"),
        zero_width: raw.flags.unwrap_or(0) & ENTRY_FLAG_ZERO_WIDTH != 0
            || raw.data.flags.unwrap_or(0) & FLAG_ZERO_WIDTH != 0,
        provider: PROVIDER,
    })
}

fn emotes_of(set: RawSet) -> Vec<ThirdPartyEmote> {
    set.emotes
        .unwrap_or_default()
        .into_iter()
        .filter_map(|row| match row {
            Lenient::Good(raw) => convert(raw),
            Lenient::Other(IgnoredAny) => None,
        })
        .take(MAX_EMOTES_PER_SET)
        .collect()
}

pub fn parse_global(body: &[u8]) -> Option<Vec<ThirdPartyEmote>> {
    parse::<RawSet>(body).map(emotes_of)
}

pub fn parse_channel(body: &[u8]) -> Option<Vec<ThirdPartyEmote>> {
    parse::<RawConnection>(body).map(|raw| raw.emote_set.map(emotes_of).unwrap_or_default())
}

fn parse<T: DeserializeOwned>(body: &[u8]) -> Option<T> {
    serde_json::from_slice(body).ok()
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

pub struct EmoteService {
    fetcher: Arc<dyn Fetcher>,
    filter: Arc<RequestFilter>,
    cache: Mutex<Cache>,
}

impl EmoteService {
    pub fn new(fetcher: Arc<dyn Fetcher>, filter: Arc<RequestFilter>) -> Self {
        Self {
            fetcher,
            filter,
            cache: Mutex::new(Cache::default()),
        }
    }

    /// `chat_emotes`: both sets of a channel. Only a request that names no channel is an error.
    /// The two requests run side by side and are not repeated, so the command lane is held for
    /// one [`REQUEST_TIMEOUT`] at the most.
    pub async fn load(&self, ctx: &Ctx, req: &Value, now_ms: u64) -> TwResult<Value> {
        let id = get_str(req, "broadcasterId")
            .filter(|id| valid_id(id) && id.bytes().all(|b| b.is_ascii_digit()))
            .ok_or_else(|| {
                TwError::with_message(code::INVALID_REQUEST, "broadcasterId must be numeric")
            })?;
        let (global, channel) =
            tokio::join!(self.global(ctx, now_ms), self.channel(ctx, &id, now_ms));
        Ok(json!({"global": *global, "channel": *channel}))
    }

    async fn global(&self, ctx: &Ctx, now_ms: u64) -> EmoteSet {
        let last = lock(&self.cache).global.clone();
        if let Some(cached) = last.as_ref().filter(|c| now_ms < c.fresh_until_ms) {
            return cached.emotes.clone();
        }
        let fetched = self.fetch(ctx, "emote-sets/global", parse_global).await;
        let cached = settle(fetched, last, GLOBAL_TTL_MS, now_ms);
        lock(&self.cache).global = Some(cached.clone());
        cached.emotes
    }

    async fn channel(&self, ctx: &Ctx, id: &str, now_ms: u64) -> EmoteSet {
        let last = lock(&self.cache).channel(id);
        if let Some(cached) = last.as_ref().filter(|c| now_ms < c.fresh_until_ms) {
            return cached.emotes.clone();
        }
        let path = format!("users/twitch/{id}");
        let fetched = self.fetch(ctx, &path, parse_channel).await;
        let cached = settle(fetched, last, CHANNEL_TTL_MS, now_ms);
        lock(&self.cache).store_channel(id, cached.clone());
        cached.emotes
    }

    /// `None` when the service did not answer usefully. "Not found" is an answer: the channel
    /// does not use 7TV.
    async fn fetch(
        &self,
        ctx: &Ctx,
        path: &str,
        parse: fn(&[u8]) -> Option<Vec<ThirdPartyEmote>>,
    ) -> Option<Vec<ThirdPartyEmote>> {
        let raw = join_base(&ctx.cfg.seventv_base_url, path);
        let url = parse_url(&raw, ctx.allow_local(), false).ok()?;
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

    /// One file as the service lists it.
    fn file(name: &str, format: &str) -> Value {
        json!({"name": name, "static_name": name, "width": 64, "height": 32,
               "frame_count": 1, "size": 900, "format": format})
    }

    fn all_files() -> Value {
        json!([
            file("1x.avif", "AVIF"),
            file("2x.avif", "AVIF"),
            file("1x.webp", "WEBP"),
            file("2x.webp", "WEBP"),
            file("4x.webp", "WEBP"),
            file("2x.gif", "GIF")
        ])
    }

    fn emote(name: &str, entry_flags: u64, data_flags: u64) -> Value {
        json!({
            "id": format!("id-{name}"), "name": name, "flags": entry_flags,
            "timestamp": 1, "actor_id": null,
            "data": {
                "id": format!("id-{name}"), "name": "its original name", "flags": data_flags,
                "listed": true, "animated": true, "tags": [], "owner": {"username": "someone"},
                "host": {"url": format!("//cdn.7tv.app/emote/id-{name}"), "files": all_files()}
            }
        })
    }

    fn global(emotes: Vec<Value>) -> Vec<u8> {
        json!({"id": "g", "name": "Global", "emotes": emotes})
            .to_string()
            .into_bytes()
    }

    fn channel(emotes: Vec<Value>) -> Vec<u8> {
        json!({"id": "42", "platform": "TWITCH", "username": "somechannel",
               "emote_set": {"id": "c", "emotes": emotes}, "user": {"id": "u"}})
        .to_string()
        .into_bytes()
    }

    fn names(emotes: &[ThirdPartyEmote]) -> Vec<&str> {
        emotes.iter().map(|e| e.name.as_str()).collect()
    }

    #[test]
    fn both_payloads_are_read_with_the_name_the_channel_gave() {
        let set = parse_global(&global(vec![emote("Clap", 0, 0)])).unwrap();
        assert_eq!(
            set,
            vec![ThirdPartyEmote {
                id: "id-Clap".to_string(),
                name: "Clap".to_string(),
                url: "https://cdn.7tv.app/emote/id-Clap/2x.webp".to_string(),
                width: Some(64),
                height: Some(32),
                animated: true,
                zero_width: false,
                provider: "7tv",
            }]
        );
        let set = parse_channel(&channel(vec![emote("KEKW", 0, 0)])).unwrap();
        assert_eq!(names(&set), ["KEKW"]);
        assert_eq!(
            json!(set[0]),
            json!({"id": "id-KEKW", "name": "KEKW", "animated": true, "zeroWidth": false,
                   "url": "https://cdn.7tv.app/emote/id-KEKW/2x.webp",
                   "width": 64, "height": 32, "provider": "7tv"})
        );
        // A linked channel without an active set, and one that never made one.
        for body in [
            json!({"id": "42", "emote_set": null}),
            json!({"id": "42"}),
            json!({"id": "42", "emote_set": {"id": "c", "emotes": null}}),
            json!({"id": "42", "emote_set": {"id": "c"}}),
        ] {
            assert_eq!(parse_channel(body.to_string().as_bytes()), Some(vec![]));
        }
    }

    #[test]
    fn avif_is_never_picked_and_the_rest_follows_the_order() {
        let pick = |files: Value| {
            let mut raw = emote("x", 0, 0);
            raw["data"]["host"]["files"] = files;
            parse_global(&global(vec![raw]))
                .unwrap()
                .first()
                .map(|e| (e.url.rsplit('/').next().unwrap().to_string(), e.animated))
        };
        let mut left: Vec<(&str, &str)> = vec![
            ("2x.webp", "WEBP"),
            ("1x.webp", "WEBP"),
            ("2x.png", "PNG"),
            ("1x.png", "PNG"),
            ("2x.gif", "GIF"),
            ("1x.gif", "GIF"),
        ];
        while let Some((best, _)) = left.first().copied() {
            // Listed worst first, with AVIF in front: the order of the answer does not matter.
            let mut files = vec![file("2x.avif", "AVIF"), file("4x.webp", "WEBP")];
            files.extend(left.iter().rev().map(|(name, format)| file(name, format)));
            // A PNG is the still version of an animated emote.
            assert_eq!(
                pick(json!(files)),
                Some((best.to_string(), !best.ends_with(".png")))
            );
            left.remove(0);
        }
        assert_eq!(pick(json!([file("1x.avif", "AVIF")])), None);
        assert_eq!(pick(json!([file("2x.webp", "avif")])), None);
        assert_eq!(pick(json!([])), None);
    }

    #[test]
    fn either_zero_width_flag_counts_and_other_bits_do_not() {
        let zero = |entry: u64, data: u64| {
            parse_global(&global(vec![emote("x", entry, data)])).unwrap()[0].zero_width
        };
        // What the service really sends for such an emote.
        assert!(zero(1, 256));
        assert!(zero(0, 256));
        assert!(zero(0, 256 | (1 << 16)));
        // Marked by the channel only.
        assert!(zero(1, 0));
        assert!(!zero(0, 0));
        // Bit 0 of the emote itself means private.
        assert!(!zero(0, 1));
        assert!(!zero(1 << 16, 1 << 1));
    }

    #[test]
    fn a_picture_only_ever_comes_from_the_emote_cdn_over_https() {
        assert_eq!(
            picture_url("//cdn.7tv.app/emote/a", "2x.webp").as_deref(),
            Some("https://cdn.7tv.app/emote/a/2x.webp")
        );
        assert_eq!(
            picture_url("https://cdn.7tv.app/emote/a/", "2x.webp").as_deref(),
            Some("https://cdn.7tv.app/emote/a/2x.webp")
        );
        for host in [
            "http://cdn.7tv.app/emote/a",
            "//evil.example/emote/a",
            "//cdn.7tv.app.evil.example/emote/a",
            "//evil.example/cdn.7tv.app/emote/a",
            "//user@cdn.7tv.app/emote/a",
            "//user:pw@cdn.7tv.app/emote/a",
            "//cdn.7tv.app@evil.example/emote/a",
            "//cdn.7tv.app:8443/emote/a",
            "//cdn.7tv.app/emote/a?next=",
            "//cdn.7tv.app/emote/a#",
            "//127.0.0.1/emote/a",
            "file:///emote/a",
            "/emote/a",
            "",
        ] {
            assert_eq!(picture_url(host, "2x.webp"), None, "{host}");
        }
        let mut raw = emote("x", 0, 0);
        raw["data"]["host"]["url"] = json!("//evil.example/emote/a");
        assert_eq!(parse_global(&global(vec![raw])), Some(vec![]));
    }

    #[test]
    fn an_odd_row_is_left_out_and_the_rest_of_the_set_stays() {
        let named = |name: &str| {
            let mut raw = emote("ok", 0, 0);
            raw["name"] = json!(name);
            raw
        };
        let longest = "x".repeat(MAX_NAME_CHARS);
        let mut no_size = named("NoSize");
        no_size["data"]["host"]["files"] = json!([7, {"name": "1x.webp"}]);
        let mut bad_id = named("BadId");
        bad_id["id"] = json!("a/b");
        let set = parse_global(&global(vec![
            json!(null),
            json!("text"),
            json!({"id": "a", "name": "NoData"}),
            json!({"id": 5, "name": "NumberId", "data": {}}),
            bad_id,
            named(""),
            named("two words"),
            named("ideographic\u{3000}space"),
            named("bell\u{7}"),
            named(&format!("{longest}x")),
            no_size,
            named("表情"),
            named(&longest),
        ]))
        .unwrap();
        assert_eq!(names(&set), ["NoSize", "表情", longest.as_str()]);
        assert_eq!((set[0].width, set[0].height), (None, None));
        for body in ["", "not json", "[]", "7", "{\"emotes\": 7}"] {
            assert_eq!(parse_global(body.as_bytes()), None, "{body}");
        }
    }

    #[test]
    fn a_set_is_bounded() {
        let many = (0..MAX_EMOTES_PER_SET + 5)
            .map(|n| emote(&format!("e{n}"), 0, 0))
            .collect();
        assert_eq!(
            parse_global(&global(many)).unwrap().len(),
            MAX_EMOTES_PER_SET
        );
    }

    /// Answers by path and records what was asked. A path without an answer fails to connect.
    #[derive(Default)]
    struct Service {
        answers: Mutex<HashMap<String, (u16, Vec<u8>)>>,
        asked: Mutex<Vec<String>>,
        headers: Mutex<Vec<(String, String)>>,
    }

    impl Service {
        fn answer(&self, path: &str, status: u16, body: Vec<u8>) {
            lock(&self.answers).insert(path.to_string(), (status, body));
        }

        /// The paths asked for since the last call, sorted.
        fn asked(&self) -> Vec<String> {
            let mut asked = std::mem::take(&mut *lock(&self.asked));
            asked.sort();
            asked
        }
    }

    impl Fetcher for Service {
        fn get<'a>(&'a self, request: FetchRequest) -> BoxFuture<'a, TwResult<FetchResponse>> {
            Box::pin(async move {
                assert_eq!(request.url.host_str(), Some("7tv.io"));
                assert!(request.timeout <= Duration::from_secs(6));
                lock(&self.headers).extend(request.headers);
                let path = request.url.path().to_string();
                lock(&self.asked).push(path.clone());
                match lock(&self.answers).get(&path).cloned() {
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

    const GLOBAL_PATH: &str = "/v3/emote-sets/global";

    struct Rig {
        service: Arc<Service>,
        filter: Arc<RequestFilter>,
        emotes: EmoteService,
        ctx: Ctx,
    }

    impl Rig {
        fn new() -> Self {
            let service = Arc::new(Service::default());
            let filter = Arc::new(RequestFilter::new());
            Self {
                emotes: EmoteService::new(service.clone(), filter.clone()),
                service,
                filter,
                ctx: Shared::new().unwrap().ctx(),
            }
        }

        /// The names of both sets of channel `id` at `now_ms`.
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

    #[tokio::test]
    async fn sets_are_reused_until_they_expire() {
        let rig = Rig::new();
        rig.service
            .answer(GLOBAL_PATH, 200, global(vec![emote("Clap", 0, 0)]));
        rig.service.answer(
            "/v3/users/twitch/42",
            200,
            channel(vec![emote("KEKW", 0, 0)]),
        );
        let both = (vec!["Clap".to_string()], vec!["KEKW".to_string()]);
        assert_eq!(rig.load("42", 0).await, both);
        assert_eq!(rig.service.asked(), [GLOBAL_PATH, "/v3/users/twitch/42"]);
        assert_eq!(rig.load("42", CHANNEL_TTL_MS - 1).await, both);
        assert!(rig.service.asked().is_empty());
        // The channel's set changes more often than the global one.
        rig.service.answer(
            "/v3/users/twitch/42",
            200,
            channel(vec![emote("New", 0, 0)]),
        );
        assert_eq!(rig.load("42", CHANNEL_TTL_MS).await.1, ["New"]);
        assert_eq!(rig.service.asked(), ["/v3/users/twitch/42"]);
        assert_eq!(rig.load("42", GLOBAL_TTL_MS).await.0, ["Clap"]);
        assert_eq!(rig.service.asked(), [GLOBAL_PATH, "/v3/users/twitch/42"]);
        assert!(
            lock(&rig.service.headers)
                .iter()
                .all(|(name, _)| name == "accept"),
            "nothing else is sent"
        );
    }

    #[tokio::test]
    async fn a_failure_is_an_empty_set_or_the_last_known_one() {
        let rig = Rig::new();
        let path = "/v3/users/twitch/42";
        // No connection, an error page, a rate limit and a server error.
        for (now, answer) in [
            (0, None),
            (RETRY_AFTER_MS, Some((200, b"<html>".to_vec()))),
            (2 * RETRY_AFTER_MS, Some((429, Vec::new()))),
            (3 * RETRY_AFTER_MS, Some((503, Vec::new()))),
        ] {
            if let Some((status, body)) = answer {
                rig.service.answer(path, status, body);
            }
            assert_eq!(rig.load("42", now).await, (vec![], vec![]));
            assert_eq!(rig.service.asked(), [GLOBAL_PATH, path]);
            // Not asked again right away.
            assert_eq!(rig.load("42", now + RETRY_AFTER_MS - 1).await.1.len(), 0);
            assert!(rig.service.asked().is_empty());
        }
        let good = 4 * RETRY_AFTER_MS;
        rig.service
            .answer(path, 200, channel(vec![emote("KEKW", 0, 0)]));
        assert_eq!(rig.load("42", good).await.1, ["KEKW"]);
        rig.service.answer(path, 503, Vec::new());
        assert_eq!(rig.load("42", good + CHANNEL_TTL_MS).await.1, ["KEKW"]);
        // "Not found" is no failure: the channel stopped using it, and that is kept.
        rig.service.asked();
        rig.service.answer(path, 404, b"{}".to_vec());
        let gone = good + CHANNEL_TTL_MS + RETRY_AFTER_MS;
        assert!(rig.load("42", gone).await.1.is_empty());
        rig.service.asked();
        assert!(rig.load("42", gone + CHANNEL_TTL_MS - 1).await.1.is_empty());
        assert_eq!(rig.service.asked(), [GLOBAL_PATH]);
    }

    #[tokio::test]
    async fn only_the_least_recently_used_channel_is_forgotten() {
        let rig = Rig::new();
        for id in 1..=MAX_CHANNELS + 1 {
            rig.service
                .answer(&format!("/v3/users/twitch/{id}"), 404, Vec::new());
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
        assert_eq!(rig.service.asked(), ["/v3/users/twitch/2"]);
        assert_eq!(lock(&rig.emotes.cache).channels.len(), MAX_CHANNELS);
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
    async fn the_request_filter_applies() {
        let rig = Rig::new();
        rig.filter
            .configure(true, false, &["7tv.io".to_string()], &[]);
        assert_eq!(rig.load("42", 0).await, (vec![], vec![]));
        assert!(rig.service.asked().is_empty());
    }
}
