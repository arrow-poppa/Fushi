//! `twitch_chat_emotes`: Twitch's own emotes for the emote picker of a channel's chat, all of
//! them from official Helix endpoints.
//!
//! Three lists, each best effort: the global emotes, the channel's own, and those the account can
//! use there. The last one needs the `user:read:emotes` scope. An account that signed in before
//! Fushi asked for it does not have it: the list is then not requested, and the reply says so.

use super::{Helix, Query, invalid, vo, vs};
use crate::chat::emote_path_ok;
use crate::config::Ctx;
use crate::emotes::{cdn_url, name_ok};
use crate::error::{TwError, TwResult, code};
use crate::util::{get_str, lock, valid_id};
use serde::Serialize;
use serde_json::{Value, json};
use std::collections::HashSet;
use std::sync::Arc;
use std::time::Duration;
use tokio::time::{Instant, timeout_at};

const USER_EMOTES_SCOPE: &str = "user:read:emotes";
const CDN_HOST: &str = "static-cdn.jtvnw.net";
/// For an answer that leaves its `template` out.
const DEFAULT_TEMPLATE: &str =
    "https://static-cdn.jtvnw.net/emoticons/v2/{{id}}/{{format}}/{{theme_mode}}/{{scale}}";
const GLOBAL_TTL_MS: u64 = 30 * 60 * 1000;
/// Helix chooses the page size of `/chat/emotes/user` itself.
const MAX_USER_PAGES: usize = 5;
/// For the whole command, retries included: a chat message waits behind it. What has arrived by
/// then is the answer.
const DEADLINE: Duration = Duration::from_secs(6);

#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
struct ChatEmote {
    id: String,
    name: String,
    url: String,
    animated: bool,
    emote_type: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    owner_id: Option<String>,
}

type EmoteSet = Arc<Vec<ChatEmote>>;

/// The global emotes, which are the same for every account and channel.
#[derive(Clone)]
pub(super) struct GlobalEmotes {
    emotes: EmoteSet,
    fresh_until_ms: u64,
}

/// What the account can use in a channel.
#[derive(Default)]
struct UserEmotes {
    emotes: Vec<ChatEmote>,
    /// Every page was read.
    complete: bool,
    /// A page after the first one failed.
    failed: bool,
}

impl Helix {
    pub(super) async fn twitch_chat_emotes(
        &self,
        ctx: &Ctx,
        req: &Value,
        now_ms: u64,
    ) -> TwResult<Value> {
        let user_id = self.self_id()?;
        let broadcaster = get_str(req, "broadcasterId")
            .filter(|id| valid_id(id))
            .ok_or_else(|| invalid("broadcasterId is required"))?;
        let has_scope = self.auth.has_scope(USER_EMOTES_SCOPE);
        let deadline = Instant::now() + DEADLINE;
        let (user, channel, global) = tokio::join!(
            async {
                if has_scope {
                    self.user_emotes(ctx, deadline, &user_id, &broadcaster)
                        .await
                        .map(Some)
                } else {
                    Ok(None)
                }
            },
            self.channel_emotes(ctx, deadline, &broadcaster),
            self.global_emotes(ctx, deadline, now_ms),
        );
        catalog(&broadcaster, has_scope, user, channel, global)
    }

    async fn emote_page(
        &self,
        ctx: &Ctx,
        deadline: Instant,
        path: &str,
        query: &Query,
    ) -> TwResult<Value> {
        timeout_at(deadline, self.get(ctx, path, &query.0))
            .await
            .unwrap_or_else(|_| Err(TwError::new(code::TIMEOUT)))
    }

    async fn global_emotes(&self, ctx: &Ctx, deadline: Instant, now_ms: u64) -> TwResult<EmoteSet> {
        let cached = lock(&self.global_emotes).clone();
        if let Some(cached) = cached.filter(|cached| now_ms < cached.fresh_until_ms) {
            return Ok(cached.emotes);
        }
        let response = self
            .emote_page(ctx, deadline, "/chat/emotes/global", &Query::new())
            .await?;
        let emotes = Arc::new(emotes_of(&response, "globals", None)?);
        *lock(&self.global_emotes) = Some(GlobalEmotes {
            emotes: emotes.clone(),
            fresh_until_ms: now_ms.saturating_add(GLOBAL_TTL_MS),
        });
        Ok(emotes)
    }

    async fn channel_emotes(
        &self,
        ctx: &Ctx,
        deadline: Instant,
        broadcaster: &str,
    ) -> TwResult<Vec<ChatEmote>> {
        let mut query = Query::new();
        query.add("broadcaster_id", broadcaster);
        let response = self
            .emote_page(ctx, deadline, "/chat/emotes", &query)
            .await?;
        emotes_of(&response, "", Some(broadcaster))
    }

    /// The error is the first page's. One of a later page keeps what the earlier ones gave.
    async fn user_emotes(
        &self,
        ctx: &Ctx,
        deadline: Instant,
        user_id: &str,
        broadcaster: &str,
    ) -> TwResult<UserEmotes> {
        let mut found = UserEmotes::default();
        let mut cursors: Vec<String> = Vec::new();
        for page in 0..MAX_USER_PAGES {
            let mut query = Query::new();
            query
                .add("user_id", user_id)
                .add("broadcaster_id", broadcaster)
                .opt("after", cursors.last().cloned());
            let answer = self
                .emote_page(ctx, deadline, "/chat/emotes/user", &query)
                .await
                .and_then(|response| {
                    let emotes = emotes_of(&response, "", None)?;
                    Ok((emotes, vo(&response["pagination"], "cursor")))
                });
            let next = match answer {
                Ok((emotes, next)) => {
                    found.emotes.extend(emotes);
                    next
                }
                Err(error) if page == 0 => return Err(error),
                Err(_) => {
                    found.failed = true;
                    break;
                }
            };
            match next {
                None => {
                    found.complete = true;
                    break;
                }
                // Helix has been seen to hand out the same cursors in a circle.
                Some(next) if cursors.contains(&next) => break,
                Some(next) => cursors.push(next),
            }
        }
        Ok(found)
    }
}

fn listed<'a>(row: &'a Value, key: &str) -> Vec<&'a str> {
    row[key]
        .as_array()
        .into_iter()
        .flatten()
        .filter_map(Value::as_str)
        .collect()
}

/// The picture of an emote, and whether it moves. `None` when the address is not on Twitch's own
/// picture host. For most emotes this is the address `chat.rs` gives the same emote in a message,
/// so both share one download.
fn picture(template: Option<&str>, row: &Value) -> Option<(String, bool)> {
    let id = row["id"].as_str().filter(|id| emote_path_ok(id))?;
    let animated = listed(row, "format").contains(&"animated");
    let themes = listed(row, "theme_mode");
    let theme = themes
        .iter()
        .find(|theme| **theme == "dark")
        .or_else(|| themes.iter().find(|theme| emote_path_ok(theme)))
        .copied()
        .unwrap_or("default");
    let scale = if listed(row, "scale").contains(&"2.0") {
        "2.0"
    } else {
        "1.0"
    };
    let url = template
        .unwrap_or(DEFAULT_TEMPLATE)
        .replace("{{id}}", id)
        .replace("{{format}}", if animated { "animated" } else { "static" })
        .replace("{{theme_mode}}", theme)
        .replace("{{scale}}", scale);
    cdn_url(&url, CDN_HOST).map(|url| (url, animated))
}

/// The usable rows of an answer. `kind` and `owner` are for the rows that do not name theirs.
fn emotes_of(response: &Value, kind: &str, owner: Option<&str>) -> TwResult<Vec<ChatEmote>> {
    let rows = response["data"]
        .as_array()
        .ok_or_else(|| TwError::new(code::MALFORMED))?;
    let template = vo(response, "template");
    Ok(rows
        .iter()
        .filter_map(|row| {
            let (url, animated) = picture(template.as_deref(), row)?;
            Some(ChatEmote {
                id: vs(row, "id"),
                name: vo(row, "name").filter(|name| name_ok(name))?,
                url,
                animated,
                emote_type: vo(row, "emote_type").unwrap_or_else(|| kind.to_string()),
                owner_id: vo(row, "owner_id")
                    .filter(|id| valid_id(id))
                    .or_else(|| owner.map(str::to_string)),
            })
        })
        .collect())
}

/// What a reply has already.
#[derive(Default)]
struct Seen<'a> {
    ids: HashSet<&'a str>,
    names: HashSet<&'a str>,
}

impl<'a> Seen<'a> {
    /// The `emotes` that are new by id and by name. A message carries only the name, so of the
    /// smiley sets of Turbo and Prime, which all have a `:)`, one is enough.
    fn unseen(&mut self, emotes: impl Iterator<Item = &'a ChatEmote>) -> Vec<&'a ChatEmote> {
        emotes
            .filter(|emote| {
                let (id, name) = (emote.id.as_str(), emote.name.as_str());
                let unseen = !self.ids.contains(id) && !self.names.contains(name);
                if unseen {
                    self.ids.insert(id);
                    self.names.insert(name);
                }
                unseen
            })
            .collect()
    }
}

/// One reply out of the three answers. Every emote and every name is in it once: a global one
/// under `global`, one that the account can use under `user` with this channel's first, and what
/// the channel has beyond that under `channel`. The error is the first one, and only when nothing
/// answered.
fn catalog(
    broadcaster: &str,
    has_scope: bool,
    user: TwResult<Option<UserEmotes>>,
    channel: TwResult<Vec<ChatEmote>>,
    global: TwResult<EmoteSet>,
) -> TwResult<Value> {
    let answered = matches!(user, Ok(Some(_))) || channel.is_ok() || global.is_ok();
    let mut first_error = None;
    let user = kept(user, &mut first_error).unwrap_or_default();
    let channel = kept(channel, &mut first_error);
    let global = kept(global, &mut first_error);
    let partial = first_error.is_some() || user.failed;
    if let Some(error) = first_error.filter(|_| !answered) {
        return Err(error);
    }
    let (own, others): (Vec<&ChatEmote>, Vec<&ChatEmote>) = user
        .emotes
        .iter()
        .partition(|emote| emote.owner_id.as_deref() == Some(broadcaster));
    let mut seen = Seen::default();
    let global = seen.unseen(global.iter());
    let usable = seen.unseen(own.into_iter().chain(others));
    let channel = seen.unseen(channel.iter());
    Ok(json!({
        "hasUserScope": has_scope,
        "userComplete": user.complete,
        "partial": partial,
        "user": usable,
        "channel": channel,
        "global": global,
    }))
}

fn kept<T: Default>(answer: TwResult<T>, first_error: &mut Option<TwError>) -> T {
    answer.unwrap_or_else(|error| {
        first_error.get_or_insert(error);
        T::default()
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::auth::AuthManager;
    use crate::chat::EMOTE_CDN_BASE;
    use crate::config::Shared;
    use crate::test_server::{Mock, Recorded, Reply};
    use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};

    fn helix(scopes: &[&str]) -> Arc<Helix> {
        let auth = AuthManager::new();
        let record = json!({
            "v": 1, "clientId": "testclient123", "accessToken": "token",
            "refreshToken": "refresh", "expiresAtMs": 0, "userId": "42",
            "login": "me", "scopes": scopes,
        });
        assert!(auth.import_record(&record, "testclient123"));
        Helix::new(auth)
    }

    fn ctx(mock: &Mock) -> Ctx {
        let shared = Shared::new().unwrap();
        shared
            .configure(&json!({
                "clientId": "testclient123",
                "allowLocalOverrides": true,
                "helixBaseUrl": format!("{}/helix", mock.base()),
                "maxRetries": 0,
            }))
            .unwrap();
        shared.ctx()
    }

    fn row(id: &str, name: &str) -> Value {
        json!({
            "id": id, "name": name, "format": ["static"],
            "scale": ["1.0", "2.0", "3.0"], "theme_mode": ["light", "dark"],
        })
    }

    fn user_row(id: &str, name: &str, kind: &str, owner: &str) -> Value {
        let mut row = row(id, name);
        row["emote_type"] = json!(kind);
        row["owner_id"] = json!(owner);
        row
    }

    fn answer(rows: Value) -> Value {
        json!({"data": rows, "template": DEFAULT_TEMPLATE})
    }

    fn names(reply: &Value, list: &str) -> Vec<String> {
        reply[list]
            .as_array()
            .unwrap()
            .iter()
            .map(|emote| vs(emote, "name"))
            .collect()
    }

    fn paths(mock: &Mock) -> Vec<String> {
        let mut paths: Vec<String> = mock
            .requests()
            .iter()
            .map(|request| request.path().to_string())
            .collect();
        paths.sort();
        paths
    }

    async fn ask(helix: &Helix, mock: &Mock, now_ms: u64) -> TwResult<Value> {
        helix
            .twitch_chat_emotes(&ctx(mock), &json!({"broadcasterId": "100"}), now_ms)
            .await
    }

    #[test]
    fn pictures_are_built_from_the_template_and_what_the_emote_offers() {
        for (format, scale, themes, end, moves) in [
            (
                json!(["static", "animated"]),
                json!(["1.0", "2.0"]),
                json!(["light", "dark"]),
                "animated/dark/2.0",
                true,
            ),
            (
                json!(["static"]),
                json!(["1.0"]),
                json!(["light"]),
                "static/light/1.0",
                false,
            ),
            (
                json!(["static"]),
                json!(["2.0", "3.0"]),
                json!(["default"]),
                "static/default/2.0",
                false,
            ),
            (
                Value::Null,
                Value::Null,
                Value::Null,
                "static/default/1.0",
                false,
            ),
            (
                json!(["static"]),
                json!(["2.0"]),
                json!(["../x", "light"]),
                "static/light/2.0",
                false,
            ),
        ] {
            let row = json!({"id": "e_1", "format": format, "scale": scale, "theme_mode": themes});
            let expected = Some((format!("{EMOTE_CDN_BASE}/e_1/{end}"), moves));
            assert_eq!(picture(Some(DEFAULT_TEMPLATE), &row), expected, "{row}");
            assert_eq!(picture(None, &row), expected, "without a template: {row}");
        }
        let moved = "https://static-cdn.jtvnw.net/v3/{{id}}-{{scale}}/{{theme_mode}}/{{format}}";
        assert_eq!(
            picture(Some(moved), &row("e_1", "One")).unwrap().0,
            "https://static-cdn.jtvnw.net/v3/e_1-2.0/dark/static",
            "the template decides, not our idea of the address"
        );
    }

    #[test]
    fn unsafe_rows_are_left_out() {
        for template in [
            "http://static-cdn.jtvnw.net/{{id}}",
            "https://static-cdn.jtvnw.net.example/{{id}}",
            "https://user@static-cdn.jtvnw.net/{{id}}",
            "https://static-cdn.jtvnw.net:8443/{{id}}",
            "https://static-cdn.jtvnw.net/{{id}}?next=x",
            "file:///{{id}}",
        ] {
            assert_eq!(
                picture(Some(template), &row("e_1", "One")),
                None,
                "{template}"
            );
        }
        let read = emotes_of(
            &answer(json!([
                row("ok", "Fine"),
                row("../x", "Path"),
                row("", "NoId"),
                row("space", "two words"),
                row("noname", ""),
                {"name": "Missing"},
                "text",
            ])),
            "globals",
            None,
        )
        .unwrap();
        assert_eq!(read.len(), 1);
        assert_eq!(
            (read[0].name.as_str(), read[0].emote_type.as_str()),
            ("Fine", "globals")
        );
        assert_eq!(
            emotes_of(&json!({}), "", None).unwrap_err().code,
            code::MALFORMED
        );
    }

    #[tokio::test]
    async fn the_three_lists_become_one_without_repeats() {
        let mock = Mock::start(|request: &Recorded| {
            let rows = match request.path() {
                "/helix/chat/emotes/global" => json!([row("25", "Kappa"), row("86", "BibleThump")]),
                "/helix/chat/emotes" => json!([
                    {"id": "c1", "name": "chanHi", "format": ["static"], "scale": ["2.0"],
                     "theme_mode": ["dark"], "emote_type": "subscriptions", "tier": "1000"},
                    {"id": "c2", "name": "chanBits", "format": ["static"], "scale": ["2.0"],
                     "theme_mode": ["dark"], "emote_type": "bitstier"},
                ]),
                "/helix/chat/emotes/user" => json!([
                    user_row("o1", "otherHi", "subscriptions", "200"),
                    user_row("25", "Kappa", "globals", ""),
                    user_row("c1", "chanHi", "subscriptions", "100"),
                    user_row("o1", "otherHi", "subscriptions", "200"),
                ]),
                _ => return Reply::json(404, &json!({})),
            };
            Reply::json(200, &answer(rows))
        });
        let helix = helix(&["user:read:chat", USER_EMOTES_SCOPE]);
        let reply = ask(&helix, &mock, 0).await.unwrap();
        assert_eq!(names(&reply, "global"), ["Kappa", "BibleThump"]);
        assert_eq!(names(&reply, "user"), ["chanHi", "otherHi"]);
        assert_eq!(names(&reply, "channel"), ["chanBits"]);
        assert_eq!(
            (
                &reply["hasUserScope"],
                &reply["userComplete"],
                &reply["partial"]
            ),
            (&json!(true), &json!(true), &json!(false))
        );
        assert_eq!(
            reply["user"][1],
            json!({
                "id": "o1", "name": "otherHi", "animated": false,
                "url": format!("{EMOTE_CDN_BASE}/o1/static/dark/2.0"),
                "emoteType": "subscriptions", "ownerId": "200",
            })
        );
        assert_eq!(reply["channel"][0]["ownerId"], "100");
        assert_eq!(reply["global"][0]["emoteType"], "globals");
        assert!(reply["global"][0].get("ownerId").is_none());

        for request in mock.requests() {
            let query = request.query();
            let query: Vec<(&str, &str)> = query
                .iter()
                .map(|(key, value)| (key.as_str(), value.as_str()))
                .collect();
            match request.path() {
                "/helix/chat/emotes/global" => assert!(query.is_empty()),
                "/helix/chat/emotes" => assert_eq!(query, [("broadcaster_id", "100")]),
                _ => assert_eq!(query, [("user_id", "42"), ("broadcaster_id", "100")]),
            }
        }
    }

    #[tokio::test]
    async fn a_name_is_listed_once_whatever_the_ids_are() {
        let mock = Mock::start(|request: &Recorded| {
            let rows = match request.path() {
                "/helix/chat/emotes/global" => json!([row("1", ":)"), row("25", "Kappa")]),
                "/helix/chat/emotes" => {
                    json!([row("c2", ":D"), row("25", "late"), row("c3", "late")])
                }
                "/helix/chat/emotes/user" => json!([
                    user_row("555555559", ":)", "smilies", "0"),
                    user_row("1900", ":D", "smilies", "0"),
                    user_row("555555560", ":D", "smilies", "0"),
                    user_row("o1", "hi", "subscriptions", "200"),
                    user_row("c1", "hi", "subscriptions", "100"),
                ]),
                _ => return Reply::json(404, &json!({})),
            };
            Reply::json(200, &answer(rows))
        });
        let reply = ask(&helix(&[USER_EMOTES_SCOPE]), &mock, 0).await.unwrap();
        let found = |list: &str| -> Vec<String> {
            let emotes = reply[list].as_array().unwrap().iter();
            emotes
                .map(|emote| format!("{} {}", vs(emote, "id"), vs(emote, "name")))
                .collect()
        };
        assert_eq!(found("global"), ["1 :)", "25 Kappa"]);
        assert_eq!(found("user"), ["c1 hi", "1900 :D"], "this channel's first");
        assert_eq!(
            found("channel"),
            ["c3 late"],
            "an emote left out for its id does not take its name"
        );
    }

    #[tokio::test]
    async fn global_emotes_are_kept_for_a_while_and_a_failure_is_not() {
        let down = Arc::new(AtomicBool::new(true));
        let mock = Mock::start({
            let down = down.clone();
            move |request: &Recorded| match request.path() {
                "/helix/chat/emotes/global" if down.load(Ordering::SeqCst) => {
                    Reply::json(503, &json!({}))
                }
                _ => Reply::json(200, &answer(json!([row("25", "Kappa")]))),
            }
        });
        let helix = helix(&[]);
        let asked_global = || {
            paths(&mock)
                .iter()
                .filter(|path| path.ends_with("/global"))
                .count()
        };
        let first = ask(&helix, &mock, 1_000).await.unwrap();
        assert!(names(&first, "global").is_empty());
        assert_eq!(first["partial"], true);
        down.store(false, Ordering::SeqCst);
        for (now_ms, requests) in [
            (1_000, 2),
            (1_000 + GLOBAL_TTL_MS - 1, 2),
            (1_000 + GLOBAL_TTL_MS, 3),
        ] {
            let reply = ask(&helix, &mock, now_ms).await.unwrap();
            assert_eq!(names(&reply, "global"), ["Kappa"]);
            assert_eq!(reply["partial"], false);
            assert_eq!(asked_global(), requests, "at {now_ms}");
        }
    }

    #[tokio::test]
    async fn without_the_scope_the_users_emotes_are_not_requested() {
        let mock = Mock::start(|_: &Recorded| Reply::json(200, &answer(json!([row("1", "One")]))));
        let reply = ask(&helix(&["user:read:chat"]), &mock, 0).await.unwrap();
        assert_eq!(
            paths(&mock),
            ["/helix/chat/emotes", "/helix/chat/emotes/global"]
        );
        assert_eq!(reply["hasUserScope"], false);
        assert_eq!(reply["userComplete"], false);
        assert_eq!(reply["partial"], false, "nothing that was asked for failed");
        assert_eq!(names(&reply, "global"), ["One"]);
    }

    #[tokio::test]
    async fn one_list_that_fails_costs_only_itself() {
        for refused in ["", "/global", "/user"] {
            let refused = format!("/helix/chat/emotes{refused}");
            let mock = Mock::start({
                let refused = refused.clone();
                move |request: &Recorded| {
                    let path = request.path();
                    if path == refused {
                        return Reply::json(403, &json!({"message": "no"}));
                    }
                    let list = path.rsplit('/').next().unwrap_or_default();
                    Reply::json(200, &answer(json!([row(list, list)])))
                }
            });
            let reply = ask(&helix(&[USER_EMOTES_SCOPE]), &mock, 0).await.unwrap();
            assert_eq!(reply["partial"], true, "{refused}");
            let filled = ["user", "channel", "global"]
                .iter()
                .filter(|list| !names(&reply, list).is_empty())
                .count();
            assert_eq!(filled, 2, "{refused}: {reply}");
        }
        let mock = Mock::start(|_: &Recorded| Reply::json(403, &json!({"message": "no"})));
        let both: [&[&str]; 2] = [&[], &[USER_EMOTES_SCOPE]];
        for scopes in both {
            let error = ask(&helix(scopes), &mock, 0).await.unwrap_err();
            assert_eq!(error.code, code::FORBIDDEN);
        }
    }

    /// Serves `/chat/emotes/user` page by page. The cursor of page `n` is what `next` gives.
    fn paged(next: fn(usize) -> Option<&'static str>, broken: Option<usize>) -> Mock {
        let page = AtomicUsize::new(0);
        Mock::start(move |request: &Recorded| {
            if request.path() != "/helix/chat/emotes/user" {
                return Reply::json(200, &answer(json!([])));
            }
            let n = page.fetch_add(1, Ordering::SeqCst);
            if broken == Some(n) {
                return Reply::json(500, &json!({}));
            }
            let mut body = answer(json!([row(&format!("p{n}"), &format!("Page{n}"))]));
            body["pagination"] = match next(n) {
                Some(cursor) => json!({"cursor": cursor}),
                None => json!({}),
            };
            Reply::json(200, &body)
        })
    }

    #[tokio::test]
    async fn the_users_emotes_are_read_page_by_page() {
        const CURSORS: [&str; 7] = ["a", "b", "c", "d", "e", "f", "g"];
        type Next = fn(usize) -> Option<&'static str>;
        let two: Next = |n| (n == 0).then_some("a=&b");
        let endless: Next = |n| Some(CURSORS[n]);
        let circle: Next = |n| Some(CURSORS[n % 2]);
        for (what, next, broken, pages, complete, partial) in [
            ("two pages", two, None, 2, true, false),
            (
                "more than the cap",
                endless,
                None,
                MAX_USER_PAGES,
                false,
                false,
            ),
            ("a circle of cursors", circle, None, 3, false, false),
            ("a later page fails", endless, Some(2), 2, false, true),
        ] {
            let mock = paged(next, broken);
            let reply = ask(&helix(&[USER_EMOTES_SCOPE]), &mock, 0).await.unwrap();
            let expected: Vec<String> = (0..pages).map(|n| format!("Page{n}")).collect();
            assert_eq!(names(&reply, "user"), expected, "{what}");
            assert_eq!(reply["userComplete"], complete, "{what}");
            assert_eq!(reply["partial"], partial, "{what}");
            let after: Vec<Option<String>> = mock
                .requests()
                .iter()
                .filter(|request| request.path().ends_with("/user"))
                .map(|request| request.query_value("after"))
                .collect();
            assert_eq!(after.len(), pages + usize::from(broken.is_some()), "{what}");
            for (n, after) in after.iter().enumerate() {
                let given = n.checked_sub(1).and_then(next);
                assert_eq!(after.as_deref(), given, "{what}, page {n}");
            }
        }
    }

    #[tokio::test]
    async fn bad_requests_end_before_the_network() {
        let mock = Mock::start(|_: &Recorded| Reply::json(200, &answer(json!([]))));
        let ctx = ctx(&mock);
        for req in [json!({}), json!({"broadcasterId": "../x"})] {
            let result = helix(&[]).twitch_chat_emotes(&ctx, &req, 0).await;
            assert_eq!(result.unwrap_err().code, code::INVALID_REQUEST, "{req}");
        }
        let signed_out = Helix::new(AuthManager::new());
        let result = signed_out
            .dispatch(&ctx, "twitch_chat_emotes", &json!({"broadcasterId": "100"}))
            .await
            .unwrap();
        assert_eq!(result.unwrap_err().code, code::UNAUTHORIZED);
        assert_eq!(mock.count(), 0);
    }
}
