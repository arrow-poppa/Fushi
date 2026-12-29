//! Chat model, EventSub normalization, the bounded event hub and the synthetic load generator.
//!
//! The hub is the only place where chat data waits for Dart. It has two bounded queues:
//!
//! * `messages` is sheddable: when it is full the *oldest* message is dropped and counted.
//! * `retained` holds deletions, clears, notices, session and health events. These are never
//!   shed in favour of messages; only when the retained queue itself overflows is the oldest
//!   non-session entry dropped (and counted).
//!
//! Both queues share one sequence counter, so a poll merges them back into arrival order. Time
//! is always passed in (`now_ms`), which keeps batching and load tests deterministic.

use crate::error::sanitize_code;
use crate::notifier::EventNotifier;
use crate::util::{lock, mono_ms, valid_id};
use serde::Serialize;
use serde_json::{Value, json};
use std::collections::{HashSet, VecDeque};
use std::sync::{Arc, Mutex, OnceLock};
use url::Url;

pub const MAX_MESSAGE_CHARS: usize = 600;
pub const MAX_FRAGMENTS: usize = 150;
pub const MAX_BADGES: usize = 12;
pub const MAX_FIELD_CHARS: usize = 100;
pub const MAX_BATCH_ITEMS: usize = 256;
pub const DEDUP_CAPACITY: usize = 2048;
pub const MIN_BATCH_WINDOW_MS: u64 = 16;
pub const MAX_BATCH_WINDOW_MS: u64 = 50;
pub const MAX_IDLE_POLL_MS: u64 = 250;
/// The only `reason` a `resyncRequired` event carries today.
pub const RESYNC_REASON: &str = "retained_overflow";
/// Twitch's documented emote CDN. Only the emote id from the EventSub payload is appended.
pub const EMOTE_CDN_BASE: &str = "https://static-cdn.jtvnw.net/emoticons/v2";

// ------------------------------------------------------------------------------ text

fn is_extender(c: char) -> bool {
    matches!(c,
        '\u{0300}'..='\u{036F}'
        | '\u{1AB0}'..='\u{1AFF}'
        | '\u{1DC0}'..='\u{1DFF}'
        | '\u{20D0}'..='\u{20FF}'
        | '\u{FE00}'..='\u{FE0F}'
        | '\u{FE20}'..='\u{FE2F}'
        | '\u{200D}'
        | '\u{1F3FB}'..='\u{1F3FF}'
        | '\u{E0020}'..='\u{E007F}'
        | '\u{E0100}'..='\u{E01EF}'
        | '\u{3099}'..='\u{309A}')
}

/// Keeps at most `max` user-perceived characters. This approximates extended grapheme clusters
/// (combining marks, variation selectors, ZWJ sequences, skin tones, tag sequences, regional
/// indicator pairs) so emoji and accented text are never cut in the middle.
/// Returns `(text, cluster_count, truncated)`.
pub fn truncate_graphemes(text: &str, max: usize) -> (String, usize, bool) {
    let mut clusters = 0usize;
    let mut previous: Option<char> = None;
    let mut ri_run = 0usize;
    for (index, c) in text.char_indices() {
        let is_ri = ('\u{1F1E6}'..='\u{1F1FF}').contains(&c);
        let joins = match previous {
            None => false,
            Some(p) => is_extender(c) || p == '\u{200D}' || (is_ri && ri_run % 2 == 1),
        };
        if !joins {
            if clusters == max {
                return (text[..index].to_string(), clusters, true);
            }
            clusters += 1;
        }
        ri_run = if is_ri { ri_run + 1 } else { 0 };
        previous = Some(c);
    }
    (text.to_string(), clusters, false)
}

fn clean_text(text: &str, max: usize) -> String {
    let filtered: String = text.chars().filter(|c| !c.is_control()).collect();
    truncate_graphemes(&filtered, max).0
}

fn field(value: &Value, key: &str, max: usize) -> Option<String> {
    value
        .get(key)
        .and_then(Value::as_str)
        .map(|text| clean_text(text, max))
        .filter(|text| !text.is_empty())
}

fn valid_color(raw: &str) -> bool {
    raw.len() == 7 && raw.starts_with('#') && raw[1..].bytes().all(|b| b.is_ascii_hexdigit())
}

// -------------------------------------------------------------------------- fragments

#[derive(Debug, Clone, Serialize, PartialEq)]
#[serde(
    tag = "type",
    rename_all = "camelCase",
    rename_all_fields = "camelCase"
)]
pub enum ChatFragment {
    Text {
        text: String,
    },
    Emote {
        id: String,
        name: String,
        url: String,
        animated: bool,
    },
    Gif {
        id: String,
        asset: String,
        width: Option<u32>,
        height: Option<u32>,
        preview_url: Option<String>,
    },
    Cheermote {
        prefix: String,
        bits: u64,
        tier: u64,
        text: String,
    },
    Mention {
        user_id: Option<String>,
        login: Option<String>,
        name: Option<String>,
        text: String,
    },
    Link {
        url: String,
        text: String,
    },
    Unknown {
        raw_type: String,
        fallback_text: String,
    },
}

fn is_link_boundary(text: &str, index: usize) -> bool {
    text[..index]
        .chars()
        .next_back()
        .is_none_or(|c| !c.is_ascii_alphanumeric())
}

fn trim_link(raw: &str) -> &str {
    raw.trim_end_matches(|c: char| {
        matches!(
            c,
            '.' | ','
                | '!'
                | '?'
                | ';'
                | ':'
                | ')'
                | ']'
                | '}'
                | '>'
                | '\''
                | '"'
                | '。'
                | '、'
                | '！'
                | '？'
                | '」'
                | '』'
                | '）'
                | '】'
                | '…'
        )
    })
}

/// Splits plain text into `Text` and `Link` fragments. Only http(s) urls with a host qualify.
pub fn split_links(text: &str) -> Vec<ChatFragment> {
    let mut out = Vec::new();
    let mut pending_start = 0usize;
    let mut search = 0usize;
    while let Some(found) = text[search..].find("http") {
        let start = search + found;
        let rest = &text[start..];
        let scheme_ok = rest.starts_with("http://") || rest.starts_with("https://");
        if !scheme_ok || !is_link_boundary(text, start) {
            search = start + 4;
            continue;
        }
        // A link ends at whitespace or at the first non-ASCII character, so text that follows
        // directly in Japanese chat ("https://example.com/x。よろしく") is not swallowed.
        let end = rest
            .char_indices()
            .find(|(_, c)| !c.is_ascii_graphic())
            .map(|(offset, _)| start + offset)
            .unwrap_or(text.len());
        let candidate = trim_link(&text[start..end]);
        let valid = Url::parse(candidate)
            .map(|url| matches!(url.scheme(), "http" | "https") && url.host_str().is_some())
            .unwrap_or(false);
        if !valid || candidate.len() < 8 {
            search = start + 4;
            continue;
        }
        if start > pending_start {
            out.push(ChatFragment::Text {
                text: text[pending_start..start].to_string(),
            });
        }
        out.push(ChatFragment::Link {
            url: candidate.to_string(),
            text: candidate.to_string(),
        });
        pending_start = start + candidate.len();
        search = pending_start;
    }
    if pending_start < text.len() {
        out.push(ChatFragment::Text {
            text: text[pending_start..].to_string(),
        });
    }
    out
}

pub(crate) fn emote_path_ok(id: &str) -> bool {
    !id.is_empty()
        && id.len() <= 64
        && id
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'_' | b'-'))
}

fn https_url(raw: &str) -> Option<String> {
    let url = Url::parse(raw).ok()?;
    (url.scheme() == "https" && url.host_str().is_some() && url.username().is_empty())
        .then(|| url.to_string())
}

fn small_u32(value: Option<&Value>) -> Option<u32> {
    value
        .and_then(Value::as_u64)
        .filter(|n| (1..=8192).contains(n))
        .map(|n| n as u32)
}

fn unknown(raw: &Value, text: &str) -> ChatFragment {
    ChatFragment::Unknown {
        raw_type: raw
            .get("type")
            .and_then(Value::as_str)
            .map(|t| clean_text(t, 32))
            .unwrap_or_default(),
        fallback_text: text.to_string(),
    }
}

fn gif_fragment(raw: &Value, text: &str) -> ChatFragment {
    // Tolerates `{"type":"gif","gif":{...}}` as well as fields at the top level.
    let body = raw.get("gif").filter(|v| v.is_object()).unwrap_or(raw);
    let pick = |keys: &[&str]| -> Option<String> {
        keys.iter()
            .find_map(|key| body.get(*key).or_else(|| raw.get(*key)))
            .and_then(Value::as_str)
            .map(str::to_string)
    };
    let asset = pick(&["asset", "url", "src"]).and_then(|raw_url| https_url(&raw_url));
    let id = pick(&["id"])
        .map(|id| clean_text(&id, 64))
        .filter(|id| !id.is_empty());
    match (id, asset) {
        (Some(id), Some(asset)) => ChatFragment::Gif {
            id,
            asset,
            width: small_u32(body.get("width").or_else(|| raw.get("width"))),
            height: small_u32(body.get("height").or_else(|| raw.get("height"))),
            preview_url: pick(&["preview_url", "previewUrl", "preview"])
                .and_then(|raw_url| https_url(&raw_url)),
        },
        _ => unknown(raw, text),
    }
}

/// Converts one EventSub fragment. `text` is the (already clipped) visible text.
pub fn convert_fragment(raw: &Value, text: &str) -> Vec<ChatFragment> {
    let kind = raw.get("type").and_then(Value::as_str).unwrap_or("");
    match kind {
        "text" => split_links(text),
        "emote" => {
            let emote = raw.get("emote").filter(|v| v.is_object());
            let id = emote
                .and_then(|e| e.get("id"))
                .and_then(Value::as_str)
                .filter(|id| emote_path_ok(id));
            match id {
                Some(id) => {
                    let animated = emote
                        .and_then(|e| e.get("format"))
                        .and_then(Value::as_array)
                        .is_some_and(|formats| {
                            formats.iter().any(|f| f.as_str() == Some("animated"))
                        });
                    let format = if animated { "animated" } else { "static" };
                    vec![ChatFragment::Emote {
                        id: id.to_string(),
                        name: text.to_string(),
                        url: format!("{EMOTE_CDN_BASE}/{id}/{format}/dark/2.0"),
                        animated,
                    }]
                }
                None => vec![unknown(raw, text)],
            }
        }
        "cheermote" => {
            let cheer = raw.get("cheermote").filter(|v| v.is_object());
            match cheer.and_then(|c| field(c, "prefix", 32)) {
                Some(prefix) => vec![ChatFragment::Cheermote {
                    prefix,
                    bits: cheer
                        .and_then(|c| c.get("bits"))
                        .and_then(Value::as_u64)
                        .unwrap_or(0),
                    tier: cheer
                        .and_then(|c| c.get("tier"))
                        .and_then(Value::as_u64)
                        .unwrap_or(0),
                    text: text.to_string(),
                }],
                None => vec![unknown(raw, text)],
            }
        }
        "mention" => {
            let mention = raw.get("mention").filter(|v| v.is_object());
            vec![ChatFragment::Mention {
                user_id: mention.and_then(|m| field(m, "user_id", 32)),
                login: mention.and_then(|m| field(m, "user_login", 64)),
                name: mention.and_then(|m| field(m, "user_name", MAX_FIELD_CHARS)),
                text: text.to_string(),
            }]
        }
        "gif" => vec![gif_fragment(raw, text)],
        _ => vec![unknown(raw, text)],
    }
}

// ------------------------------------------------------------------------ messages

#[derive(Debug, Clone, Serialize, PartialEq)]
#[serde(rename_all = "camelCase")]
pub struct ChatBadge {
    pub set_id: String,
    pub id: String,
    pub info: String,
}

#[derive(Debug, Clone, Serialize, PartialEq)]
#[serde(rename_all = "camelCase")]
pub struct ChatReply {
    pub parent_message_id: String,
    pub parent_user_id: Option<String>,
    pub parent_user_login: Option<String>,
    pub parent_message_body: Option<String>,
    pub thread_message_id: Option<String>,
}

#[derive(Debug, Clone, Serialize, PartialEq)]
#[serde(rename_all = "camelCase")]
pub struct ChatMessage {
    pub id: String,
    pub channel_id: String,
    pub channel_login: String,
    pub user_id: String,
    pub login: String,
    pub display_name: String,
    pub color: Option<String>,
    pub badges: Vec<ChatBadge>,
    pub fragments: Vec<ChatFragment>,
    pub text: String,
    pub message_type: String,
    pub reply: Option<ChatReply>,
    pub bits: Option<u64>,
    pub received_at_ms: u64,
    pub truncated: bool,
}

#[derive(Debug, Clone, Serialize, PartialEq)]
#[serde(
    tag = "kind",
    rename_all = "camelCase",
    rename_all_fields = "camelCase"
)]
pub enum ChatItem {
    // Boxed: a chat message is far larger than every other variant. `Box<T>` serializes exactly
    // like `T`, so the wire JSON is unchanged.
    Message(Box<ChatMessage>),
    Deletion {
        message_id: String,
        user_id: Option<String>,
        login: Option<String>,
    },
    Clear {
        user_id: Option<String>,
        login: Option<String>,
    },
    Notice {
        notice_type: String,
        system_message: String,
        text: String,
        message_id: Option<String>,
        user_id: Option<String>,
        login: Option<String>,
        display_name: Option<String>,
    },
}

/// Normalizes a `channel.chat.message` event. Returns `None` for payloads without an id or a
/// chatter, which the caller counts as malformed.
pub fn normalize_chat_message(event: &Value, received_at_ms: u64) -> Option<ChatMessage> {
    let id = field(event, "message_id", 64).filter(|id| valid_id(id))?;
    let user_id = field(event, "chatter_user_id", 32)?;
    let message = event.get("message").filter(|v| v.is_object())?;
    let raw_text = message.get("text").and_then(Value::as_str).unwrap_or("");
    let mut budget = MAX_MESSAGE_CHARS;
    let mut truncated = false;
    let mut fragments: Vec<ChatFragment> = Vec::new();
    let raw_fragments = message
        .get("fragments")
        .and_then(Value::as_array)
        .filter(|list| !list.is_empty());
    match raw_fragments {
        Some(list) => {
            for raw in list.iter().take(MAX_FRAGMENTS) {
                if budget == 0 {
                    truncated = true;
                    break;
                }
                let raw_fragment_text = raw.get("text").and_then(Value::as_str).unwrap_or("");
                let stripped: String = raw_fragment_text
                    .chars()
                    .filter(|c| !c.is_control())
                    .collect();
                let (clipped, clusters, cut) = truncate_graphemes(&stripped, budget);
                if cut {
                    truncated = true;
                    fragments.extend(split_links(&clipped));
                    break;
                }
                budget -= clusters;
                fragments.extend(convert_fragment(raw, &clipped));
            }
            if list.len() > MAX_FRAGMENTS {
                truncated = true;
            }
        }
        None => {
            let stripped: String = raw_text.chars().filter(|c| !c.is_control()).collect();
            let (clipped, _, cut) = truncate_graphemes(&stripped, MAX_MESSAGE_CHARS);
            truncated = cut;
            fragments = split_links(&clipped);
        }
    }
    fragments.truncate(MAX_FRAGMENTS);
    let stripped_text: String = raw_text.chars().filter(|c| !c.is_control()).collect();
    let (text, _, text_cut) = truncate_graphemes(&stripped_text, MAX_MESSAGE_CHARS);
    let login = field(event, "chatter_user_login", 64).unwrap_or_default();
    let badges = event
        .get("badges")
        .and_then(Value::as_array)
        .map(|list| {
            list.iter()
                .take(MAX_BADGES)
                .filter_map(|badge| {
                    Some(ChatBadge {
                        set_id: field(badge, "set_id", 64)?,
                        id: field(badge, "id", 64)?,
                        info: field(badge, "info", 64).unwrap_or_default(),
                    })
                })
                .collect()
        })
        .unwrap_or_default();
    let reply = event
        .get("reply")
        .filter(|v| v.is_object())
        .and_then(|reply| {
            Some(ChatReply {
                parent_message_id: field(reply, "parent_message_id", 64)?,
                parent_user_id: field(reply, "parent_user_id", 32),
                parent_user_login: field(reply, "parent_user_login", 64),
                parent_message_body: field(reply, "parent_message_body", 200),
                thread_message_id: field(reply, "thread_message_id", 64),
            })
        });
    Some(ChatMessage {
        id,
        channel_id: field(event, "broadcaster_user_id", 32).unwrap_or_default(),
        channel_login: field(event, "broadcaster_user_login", 64).unwrap_or_default(),
        display_name: field(event, "chatter_user_name", MAX_FIELD_CHARS)
            .unwrap_or_else(|| login.clone()),
        user_id,
        login,
        color: event
            .get("color")
            .and_then(Value::as_str)
            .filter(|c| valid_color(c))
            .map(str::to_string),
        badges,
        fragments,
        text,
        message_type: field(event, "message_type", 40).unwrap_or_else(|| "text".to_string()),
        reply,
        bits: event
            .get("cheer")
            .filter(|v| v.is_object())
            .and_then(|cheer| cheer.get("bits"))
            .and_then(Value::as_u64),
        received_at_ms,
        truncated: truncated || text_cut,
    })
}

/// Maps an EventSub subscription type plus its `event` object to a chat item.
pub fn normalize_notification(
    subscription_type: &str,
    event: &Value,
    received_at_ms: u64,
) -> Option<ChatItem> {
    match subscription_type {
        "channel.chat.message" => normalize_chat_message(event, received_at_ms)
            .map(|message| ChatItem::Message(Box::new(message))),
        "channel.chat.message_delete" => Some(ChatItem::Deletion {
            message_id: field(event, "message_id", 64)?,
            user_id: field(event, "target_user_id", 32),
            login: field(event, "target_user_login", 64),
        }),
        "channel.chat.clear" => Some(ChatItem::Clear {
            user_id: None,
            login: None,
        }),
        "channel.chat.clear_user_messages" => Some(ChatItem::Clear {
            user_id: Some(field(event, "target_user_id", 32)?),
            login: field(event, "target_user_login", 64),
        }),
        "channel.chat.notification" => Some(ChatItem::Notice {
            notice_type: field(event, "notice_type", 40).unwrap_or_else(|| "unknown".to_string()),
            system_message: field(event, "system_message", 400).unwrap_or_default(),
            text: event
                .get("message")
                .and_then(|m| m.get("text"))
                .and_then(Value::as_str)
                .map(|t| clean_text(t, MAX_MESSAGE_CHARS))
                .unwrap_or_default(),
            message_id: field(event, "message_id", 64),
            user_id: field(event, "chatter_user_id", 32),
            login: field(event, "chatter_user_login", 64),
            display_name: field(event, "chatter_user_name", MAX_FIELD_CHARS),
        }),
        _ => None,
    }
}

// ----------------------------------------------------------------------------- dedup

/// Fixed-size memory of recently seen keys.
#[derive(Debug)]
pub struct DedupRing {
    capacity: usize,
    order: VecDeque<String>,
    seen: HashSet<String>,
}

impl DedupRing {
    pub fn new(capacity: usize) -> Self {
        Self {
            capacity: capacity.max(1),
            order: VecDeque::new(),
            seen: HashSet::new(),
        }
    }

    /// Returns `true` when the key is new.
    pub fn insert(&mut self, key: &str) -> bool {
        if self.seen.contains(key) {
            return false;
        }
        if self.order.len() >= self.capacity {
            if let Some(oldest) = self.order.pop_front() {
                self.seen.remove(&oldest);
            }
        }
        self.order.push_back(key.to_string());
        self.seen.insert(key.to_string());
        true
    }

    pub fn clear(&mut self) {
        self.order.clear();
        self.seen.clear();
    }

    pub fn len(&self) -> usize {
        self.order.len()
    }

    pub fn is_empty(&self) -> bool {
        self.order.is_empty()
    }
}

// ------------------------------------------------------------------------------- hub

#[derive(Debug, Clone, Default, Serialize, PartialEq)]
#[serde(rename_all = "camelCase")]
pub struct HubMetrics {
    pub queue_depth: u64,
    pub max_queue_depth: u64,
    pub dropped_messages: u64,
    pub dropped_retained: u64,
    pub events_processed: u64,
    pub duplicates: u64,
    pub stale_rejected: u64,
    pub batches_emitted: u64,
    pub delivered: u64,
    pub reconnects: u64,
    pub keepalive_timeouts: u64,
    pub malformed: u64,
    /// Overflow bursts since the session began (each one produced one `resyncRequired`).
    pub resync_epochs: u64,
    /// True while a `resyncRequired` is latched and has not been delivered yet.
    pub resync_required: bool,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum PushOutcome {
    Accepted,
    Duplicate,
    Stale,
}

/// One session transition. It is kept typed inside the hub so that `poll` (JSON) and
/// `poll_typed` render the very same data; `to_value` is the wire form.
#[derive(Debug, Clone, PartialEq, Eq)]
struct SessionEvent {
    generation: u64,
    channel: String,
    state: String,
    /// Why the session is in this state, as a code from a closed vocabulary (`left`,
    /// `unauthorized`, `keepalive_timeout`, ...), never prose: Dart switches on it. Already
    /// passed through [`sanitize_code`].
    code: Option<String>,
}

impl SessionEvent {
    fn to_value(&self) -> Value {
        let mut value = json!({
            "type": "session",
            "sessionId": session_id(self.generation),
            "generation": self.generation,
            "channel": self.channel,
            "state": self.state,
        });
        if let Some(code) = &self.code {
            value["code"] = json!(code);
        }
        value
    }
}

/// The latched `resyncRequired` payload, rendered by [`EventRenderer::resync`].
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
struct ResyncNotice {
    generation: u64,
    epoch: u64,
    dropped_retained: u64,
}

#[derive(Debug)]
enum Retained {
    // Boxed: `ChatItem` is much larger than the standalone `Session` / `Health` values.
    Chat(Box<ChatItem>),
    Session(SessionEvent),
    /// The complete wire object, including `"type": "health"`.
    Health(Value),
}

#[derive(Debug)]
struct Queued<T> {
    seq: u64,
    generation: u64,
    at_ms: u64,
    item: T,
}

#[derive(Debug)]
struct HubState {
    queue_capacity: usize,
    retained_capacity: usize,
    window_ms: u64,
    next_seq: u64,
    generation_counter: u64,
    active_generation: u64,
    channel: String,
    messages: VecDeque<Queued<ChatMessage>>,
    retained: VecDeque<Queued<Retained>>,
    dedup: DedupRing,
    metrics: HubMetrics,
    idle_polls: u32,
    provider_active: bool,
    /// Out-of-band latch: a retained entry was shed and Dart has not been told yet. It lives
    /// outside `retained`, so no later overflow can evict it.
    resync_pending: bool,
    /// Monotonic for the lifetime of the hub; one step per unacknowledged overflow burst.
    resync_epoch: u64,
    /// Retained entries lost since the last delivered `resyncRequired`.
    resync_dropped_retained: u64,
    /// Generation of the session the overflow hit (the active one when the victim was a
    /// session-less health entry, `0` before any session exists).
    resync_generation: u64,
    /// The `closed` transition of the session that just ended. Latched out of band so that it
    /// can never be evicted by retained overflow; delivered after that session's queued items.
    terminal_session: Option<SessionEvent>,
}

impl HubState {
    fn seq(&mut self) -> u64 {
        self.next_seq += 1;
        self.next_seq
    }

    fn depth(&self) -> u64 {
        (self.messages.len() + self.retained.len()) as u64
    }

    fn touch_depth(&mut self) {
        let depth = self.depth();
        if depth > self.metrics.max_queue_depth {
            self.metrics.max_queue_depth = depth;
        }
    }

    /// Frees one retained slot, counts it and latches a resync: the oldest non-session entry
    /// goes first, so session transitions outlive deletions, clears and notices. Only when
    /// every entry is a session event is the oldest of those dropped.
    fn shed_retained(&mut self) {
        let victim = self
            .retained
            .iter()
            .position(|q| !matches!(q.item, Retained::Session(_)));
        let removed = match victim {
            Some(index) => self.retained.remove(index),
            None => self.retained.pop_front(),
        };
        self.metrics.dropped_retained += 1;
        let generation = match removed {
            Some(entry) if entry.generation != 0 => entry.generation,
            _ => self.active_generation,
        };
        self.arm_resync(generation);
    }

    /// Records that retained state was lost. The first loss of a burst opens a new epoch; any
    /// further loss before delivery only adds to the count.
    fn arm_resync(&mut self, generation: u64) {
        if !self.resync_pending {
            self.resync_epoch += 1;
            self.metrics.resync_epochs += 1;
            self.resync_pending = true;
            self.resync_generation = generation;
        } else if generation != 0 {
            self.resync_generation = generation;
        }
        self.resync_dropped_retained += 1;
        self.metrics.resync_required = true;
    }

    /// Builds the latched `resyncRequired` event and clears the latch. The caller holds the
    /// hub lock, so delivery and reset are one atomic step.
    fn take_resync(&mut self) -> ResyncNotice {
        let notice = ResyncNotice {
            generation: self.resync_generation,
            epoch: self.resync_epoch,
            dropped_retained: self.resync_dropped_retained,
        };
        self.resync_pending = false;
        self.resync_dropped_retained = 0;
        self.metrics.resync_required = false;
        notice
    }

    /// True once every queued item of the terminal session has been delivered, i.e. when its
    /// `closed` event may follow without overtaking anything.
    fn terminal_ready(&self) -> bool {
        match &self.terminal_session {
            None => false,
            Some(session) => {
                let generation = session.generation;
                !self.messages.iter().any(|q| q.generation == generation)
                    && !self.retained.iter().any(|q| q.generation == generation)
            }
        }
    }

    fn push_retained(&mut self, entry: Queued<Retained>) {
        if self.retained.len() >= self.retained_capacity {
            self.shed_retained();
        }
        self.retained.push_back(entry);
        self.touch_depth();
    }

    fn session_event(&self, generation: u64, state: &str, code: Option<&str>) -> SessionEvent {
        SessionEvent {
            generation,
            channel: self.channel.clone(),
            state: state.to_string(),
            code: code.map(sanitize_code),
        }
    }

    /// True when a poll at `now_ms` would deliver something: the oldest queued item has
    /// waited a full window, a session / health event is waiting, or a resync / terminal
    /// `closed` is latched.
    fn is_ready(&self, now_ms: u64) -> bool {
        if self.resync_pending || self.terminal_session.is_some() {
            return true;
        }
        let standalone = self
            .retained
            .iter()
            .any(|q| !matches!(q.item, Retained::Chat(_)));
        match self.oldest_at() {
            None => false,
            Some(oldest) => standalone || now_ms.saturating_sub(oldest) >= self.window_ms,
        }
    }

    fn oldest_at(&self) -> Option<u64> {
        match (self.messages.front(), self.retained.front()) {
            (Some(m), Some(r)) => Some(m.at_ms.min(r.at_ms)),
            (Some(m), None) => Some(m.at_ms),
            (None, Some(r)) => Some(r.at_ms),
            (None, None) => None,
        }
    }

    /// The one poll state machine behind `EventHub::poll` and `EventHub::poll_typed`; `renderer`
    /// only decides how dequeued entries are represented.
    fn drain<R: EventRenderer>(
        &mut self,
        now_ms: u64,
        max_events: usize,
        renderer: &R,
    ) -> Drained<R::Event> {
        let max_events = max_events.clamp(1, 64);
        let window = self.window_ms;
        let mut events: Vec<R::Event> = Vec::new();
        // Decided before the latch is consumed: a latched resync or `closed` flushes at once.
        let ready = self.is_ready(now_ms);
        // The latched resync goes first: whatever follows in this poll is post-gap state.
        if self.resync_pending {
            events.push(renderer.resync(self.take_resync()));
        }
        if ready {
            let mut batch: Vec<R::Item> = Vec::new();
            let mut batch_generation = 0u64;
            let mut delivered = 0u64;
            let mut batches = 0u64;
            loop {
                let from_messages = match (self.messages.front(), self.retained.front()) {
                    (None, None) => break,
                    (Some(_), None) => true,
                    (None, Some(_)) => false,
                    (Some(m), Some(r)) => m.seq < r.seq,
                };
                let (item_generation, is_chat) = if from_messages {
                    (self.messages.front().map_or(0, |q| q.generation), true)
                } else {
                    self.retained.front().map_or((0, true), |q| {
                        (q.generation, matches!(q.item, Retained::Chat(_)))
                    })
                };
                if is_chat {
                    if !batch.is_empty()
                        && (batch_generation != item_generation || batch.len() >= MAX_BATCH_ITEMS)
                    {
                        events.push(renderer.batch(batch_generation, std::mem::take(&mut batch)));
                        batches += 1;
                    }
                    if batch.is_empty() && events.len() >= max_events {
                        break;
                    }
                    batch_generation = item_generation;
                    let item = if from_messages {
                        self.messages.pop_front().map(|q| renderer.message(q.item))
                    } else {
                        self.retained.pop_front().and_then(|q| match q.item {
                            Retained::Chat(item) => Some(renderer.chat_item(*item)),
                            _ => None,
                        })
                    };
                    if let Some(item) = item {
                        batch.push(item);
                        delivered += 1;
                    }
                } else {
                    if !batch.is_empty() {
                        events.push(renderer.batch(batch_generation, std::mem::take(&mut batch)));
                        batches += 1;
                    }
                    if events.len() >= max_events {
                        break;
                    }
                    if let Some(q) = self.retained.pop_front() {
                        match q.item {
                            Retained::Session(session) => events.push(renderer.session(session)),
                            Retained::Health(value) => events.push(renderer.health(value)),
                            Retained::Chat(_) => {}
                        }
                    }
                }
            }
            if !batch.is_empty() {
                events.push(renderer.batch(batch_generation, batch));
                batches += 1;
            }
            self.metrics.delivered += delivered;
            self.metrics.batches_emitted += batches;
        }
        // The terminal `closed` follows the last queued item of its session; if this poll is
        // full or items remain, it stays latched for the next one.
        if events.len() < max_events && self.terminal_ready() {
            if let Some(session) = self.terminal_session.take() {
                events.push(renderer.session(session));
            }
        }
        let remaining = self.depth();
        let latched = self.resync_pending || self.terminal_session.is_some();
        let next_poll_ms = if remaining > 0 || latched {
            match self.oldest_at() {
                _ if self.is_ready(now_ms) => 0,
                Some(oldest) => window.saturating_sub(now_ms.saturating_sub(oldest)),
                None => window,
            }
        } else if !events.is_empty() {
            self.idle_polls = 0;
            window
        } else {
            self.idle_polls = self.idle_polls.saturating_add(1);
            let shift = self.idle_polls.saturating_sub(1).min(3);
            (window << shift).min(MAX_IDLE_POLL_MS)
        };
        if remaining > 0 && !events.is_empty() {
            self.idle_polls = 0;
        }
        let active =
            self.active_generation != 0 || self.provider_active || remaining > 0 || latched;
        let mut metrics = self.metrics.clone();
        metrics.queue_depth = remaining;
        Drained {
            events,
            metrics,
            next_poll_ms: if active { next_poll_ms } else { 0 },
            active,
        }
    }
}

/// Decides how [`HubState::drain`] represents what it dequeues. `EventHub::poll` renders JSON
/// values ([`JsonRenderer`]); `EventHub::poll_typed` renders [`HubEvent`]s ([`TypedRenderer`]).
trait EventRenderer {
    type Item;
    type Event;
    fn message(&self, message: ChatMessage) -> Self::Item;
    fn chat_item(&self, item: ChatItem) -> Self::Item;
    fn batch(&self, generation: u64, items: Vec<Self::Item>) -> Self::Event;
    fn resync(&self, notice: ResyncNotice) -> Self::Event;
    fn session(&self, session: SessionEvent) -> Self::Event;
    fn health(&self, value: Value) -> Self::Event;
}

/// What one drain produced, before it is wrapped in a [`PollOutput`] / [`TypedPollOutput`].
struct Drained<E> {
    events: Vec<E>,
    metrics: HubMetrics,
    next_poll_ms: u64,
    active: bool,
}

struct JsonRenderer;

impl EventRenderer for JsonRenderer {
    type Item = Value;
    type Event = Value;

    fn message(&self, message: ChatMessage) -> Value {
        json!(ChatItem::Message(Box::new(message)))
    }

    fn chat_item(&self, item: ChatItem) -> Value {
        json!(item)
    }

    fn batch(&self, generation: u64, items: Vec<Value>) -> Value {
        json!({
            "type": "chatBatch",
            "sessionId": session_id(generation),
            "generation": generation,
            "items": items,
        })
    }

    fn resync(&self, notice: ResyncNotice) -> Value {
        json!({
            "type": "resyncRequired",
            "sessionId": session_id(notice.generation),
            "generation": notice.generation,
            "epoch": notice.epoch,
            "reason": RESYNC_REASON,
            "droppedRetained": notice.dropped_retained,
            "replaySupported": false,
        })
    }

    fn session(&self, session: SessionEvent) -> Value {
        session.to_value()
    }

    fn health(&self, value: Value) -> Value {
        value
    }
}

struct TypedRenderer;

impl EventRenderer for TypedRenderer {
    type Item = ChatItem;
    type Event = HubEvent;

    fn message(&self, message: ChatMessage) -> ChatItem {
        ChatItem::Message(Box::new(message))
    }

    fn chat_item(&self, item: ChatItem) -> ChatItem {
        item
    }

    fn batch(&self, generation: u64, items: Vec<ChatItem>) -> HubEvent {
        HubEvent::ChatBatch {
            session_id: session_id(generation),
            generation,
            items,
        }
    }

    fn resync(&self, notice: ResyncNotice) -> HubEvent {
        HubEvent::ResyncRequired {
            session_id: session_id(notice.generation),
            generation: notice.generation,
            epoch: notice.epoch,
            reason: RESYNC_REASON.to_string(),
            dropped_retained: notice.dropped_retained,
            replay_supported: false,
        }
    }

    fn session(&self, session: SessionEvent) -> HubEvent {
        HubEvent::Session {
            session_id: session_id(session.generation),
            generation: session.generation,
            channel: session.channel,
            state: session.state,
            code: session.code,
        }
    }

    fn health(&self, value: Value) -> HubEvent {
        HubEvent::Health(value)
    }
}

pub fn session_id(generation: u64) -> String {
    format!("chat-{generation}")
}

#[derive(Debug, Clone)]
pub struct PollOutput {
    pub events: Vec<Value>,
    pub metrics: HubMetrics,
    pub next_poll_ms: u64,
    pub active: bool,
}

impl PollOutput {
    pub fn to_json(&self) -> Value {
        json!({
            "events": self.events,
            "metrics": self.metrics,
            "nextPollMs": self.next_poll_ms,
            "active": self.active,
        })
    }
}

/// One poll event without the JSON tree: the typed twin of the `Value`s in
/// [`PollOutput::events`]. Its `Serialize` impl produces exactly those values.
#[derive(Debug, Clone, PartialEq)]
pub enum HubEvent {
    ChatBatch {
        session_id: String,
        generation: u64,
        items: Vec<ChatItem>,
    },
    ResyncRequired {
        session_id: String,
        generation: u64,
        epoch: u64,
        reason: String,
        dropped_retained: u64,
        replay_supported: bool,
    },
    Session {
        session_id: String,
        generation: u64,
        channel: String,
        state: String,
        /// Sanitized, like the `code` of the JSON event.
        code: Option<String>,
    },
    /// The complete wire object, including `"type": "health"`.
    Health(Value),
}

impl Serialize for HubEvent {
    fn serialize<S: serde::Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
        #[derive(Serialize)]
        #[serde(
            tag = "type",
            rename_all = "camelCase",
            rename_all_fields = "camelCase"
        )]
        enum Wire<'a> {
            ChatBatch {
                session_id: &'a str,
                generation: u64,
                items: &'a [ChatItem],
            },
            ResyncRequired {
                session_id: &'a str,
                generation: u64,
                epoch: u64,
                reason: &'a str,
                dropped_retained: u64,
                replay_supported: bool,
            },
            Session {
                session_id: &'a str,
                generation: u64,
                channel: &'a str,
                state: &'a str,
                #[serde(skip_serializing_if = "Option::is_none")]
                code: Option<&'a str>,
            },
        }
        match self {
            Self::ChatBatch {
                session_id,
                generation,
                items,
            } => Wire::ChatBatch {
                session_id,
                generation: *generation,
                items,
            }
            .serialize(serializer),
            Self::ResyncRequired {
                session_id,
                generation,
                epoch,
                reason,
                dropped_retained,
                replay_supported,
            } => Wire::ResyncRequired {
                session_id,
                generation: *generation,
                epoch: *epoch,
                reason,
                dropped_retained: *dropped_retained,
                replay_supported: *replay_supported,
            }
            .serialize(serializer),
            Self::Session {
                session_id,
                generation,
                channel,
                state,
                code,
            } => Wire::Session {
                session_id,
                generation: *generation,
                channel,
                state,
                code: code.as_deref(),
            }
            .serialize(serializer),
            Self::Health(value) => value.serialize(serializer),
        }
    }
}

/// The typed twin of [`PollOutput`]; serializes to `PollOutput::to_json()`.
#[derive(Debug, Clone, Serialize, PartialEq)]
#[serde(rename_all = "camelCase")]
pub struct TypedPollOutput {
    pub events: Vec<HubEvent>,
    pub metrics: HubMetrics,
    pub next_poll_ms: u64,
    pub active: bool,
}

pub struct EventHub {
    state: Mutex<HubState>,
    /// The wakeup gate of the `DartPort` event transport. Set once by the worker; absent for a
    /// hub that nobody listens to (unit tests, the benchmark crate), where every producer's
    /// `notify` is a no-op.
    notifier: OnceLock<Arc<EventNotifier>>,
}

impl EventHub {
    pub fn new(queue_capacity: usize, retained_capacity: usize, batch_window_ms: u64) -> Self {
        Self::with_window(
            queue_capacity,
            retained_capacity,
            batch_window_ms.clamp(MIN_BATCH_WINDOW_MS, MAX_BATCH_WINDOW_MS),
        )
    }

    /// Like [`new`](Self::new) but keeps `batch_window_ms` as given, so `0` (flush at once) is
    /// possible. For benchmarks and tests only: production configuration always goes through
    /// `new` / `reconfigure`, which clamp to `[MIN_BATCH_WINDOW_MS, MAX_BATCH_WINDOW_MS]`.
    pub fn new_unclamped(
        queue_capacity: usize,
        retained_capacity: usize,
        batch_window_ms: u64,
    ) -> Self {
        Self::with_window(queue_capacity, retained_capacity, batch_window_ms)
    }

    fn with_window(queue_capacity: usize, retained_capacity: usize, window_ms: u64) -> Self {
        Self {
            state: Mutex::new(HubState {
                queue_capacity: queue_capacity.max(1),
                retained_capacity: retained_capacity.max(1),
                window_ms,
                next_seq: 0,
                generation_counter: 0,
                active_generation: 0,
                channel: String::new(),
                messages: VecDeque::new(),
                retained: VecDeque::new(),
                dedup: DedupRing::new(DEDUP_CAPACITY),
                metrics: HubMetrics::default(),
                idle_polls: 0,
                provider_active: false,
                resync_pending: false,
                resync_epoch: 0,
                resync_dropped_retained: 0,
                resync_generation: 0,
                terminal_session: None,
            }),
            notifier: OnceLock::new(),
        }
    }

    /// Connects the hub to the wakeup gate. Only the first call has an effect (`false` when a
    /// notifier was attached before).
    pub fn attach_notifier(&self, notifier: Arc<EventNotifier>) -> bool {
        self.notifier.set(notifier).is_ok()
    }

    /// Tells the wakeup gate that a poll now has something to deliver. Always called **after**
    /// the state guard was dropped: the gate's own mutex is a leaf, and keeping it out from
    /// under the hub mutex keeps the lock order acyclic.
    fn notify(&self) {
        if let Some(notifier) = self.notifier.get() {
            notifier.notify();
        }
    }

    /// True while a poll would deliver or report something: queued messages or retained
    /// entries (the batch window may still hold them back, but `queue_depth` counts them and
    /// the Dart side then polls on a timer), a latched resync, or a latched terminal `closed`.
    ///
    /// This is exactly the complement of what a poll that returned "nothing left" leaves
    /// behind, which is what keeps `rearm -> wakeup -> empty poll -> rearm` from looping.
    pub fn has_pending(&self) -> bool {
        let st = lock(&self.state);
        !st.messages.is_empty()
            || !st.retained.is_empty()
            || st.resync_pending
            || st.terminal_session.is_some()
    }

    /// Applies new limits in place; queued items beyond a reduced capacity are shed (oldest
    /// first, retained session events last) and counted.
    pub fn reconfigure(
        &self,
        queue_capacity: usize,
        retained_capacity: usize,
        batch_window_ms: u64,
    ) {
        let mut guard = lock(&self.state);
        let st = &mut *guard;
        st.queue_capacity = queue_capacity.max(1);
        st.retained_capacity = retained_capacity.max(1);
        st.window_ms = batch_window_ms.clamp(MIN_BATCH_WINDOW_MS, MAX_BATCH_WINDOW_MS);
        while st.messages.len() > st.queue_capacity {
            st.messages.pop_front();
            st.metrics.dropped_messages += 1;
        }
        while st.retained.len() > st.retained_capacity {
            st.shed_retained();
        }
        // Shedding retained entries latches a resync that Dart has to be told about.
        let latched = st.resync_pending;
        drop(guard);
        if latched {
            self.notify();
        }
    }

    /// Starts a new session: drops everything still queued for the previous one and returns the
    /// new generation. Entries pushed with an older generation are rejected from now on.
    pub fn begin_session(&self, channel: &str) -> u64 {
        let mut guard = lock(&self.state);
        let st = &mut *guard;
        st.generation_counter += 1;
        let generation = st.generation_counter;
        st.messages.clear();
        st.retained.retain(|q| q.generation == 0);
        st.dedup.clear();
        st.metrics = HubMetrics::default();
        st.idle_polls = 0;
        // Everything latched for the superseded session is moot now. `resync_epoch` keeps
        // counting so an epoch number is never reused.
        st.resync_pending = false;
        st.resync_dropped_retained = 0;
        st.resync_generation = 0;
        st.terminal_session = None;
        st.active_generation = generation;
        st.channel = clean_text(channel, 64);
        generation
    }

    /// Latches the final `closed` session event and rejects any later push for `generation`.
    /// The event is held outside the retained queue, so no overflow can drop it; `poll`
    /// delivers it after the session's remaining queued items.
    pub fn end_session(&self, generation: u64, reason: Option<&str>, _now_ms: u64) {
        let mut guard = lock(&self.state);
        let st = &mut *guard;
        if generation == 0 || generation != st.active_generation {
            return;
        }
        let session = st.session_event(generation, "closed", reason);
        st.terminal_session = Some(session);
        st.active_generation = 0;
        drop(guard);
        self.notify();
    }

    pub fn active_generation(&self) -> u64 {
        lock(&self.state).active_generation
    }

    /// Queues one session transition. `code` says why, from the closed vocabulary documented on
    /// `SessionEvent`; the producer in `eventsub.rs` can only pass `&'static str`.
    pub fn push_session(
        &self,
        generation: u64,
        state: &str,
        code: Option<&str>,
        now_ms: u64,
    ) -> bool {
        let mut guard = lock(&self.state);
        let st = &mut *guard;
        if generation == 0 || generation != st.active_generation {
            st.metrics.stale_rejected += 1;
            return false;
        }
        let session = st.session_event(generation, state, code);
        let seq = st.seq();
        st.push_retained(Queued {
            seq,
            generation,
            at_ms: now_ms,
            item: Retained::Session(session),
        });
        drop(guard);
        self.notify();
        true
    }

    /// Endpoint health is not tied to a chat session (generation 0) and survives
    /// `begin_session`.
    pub fn push_health(&self, payload: Value) {
        let mut value = json!({"type": "health"});
        if let (Some(target), Some(source)) = (value.as_object_mut(), payload.as_object()) {
            for (key, entry) in source {
                target.insert(key.clone(), entry.clone());
            }
        }
        let mut guard = lock(&self.state);
        let st = &mut *guard;
        let seq = st.seq();
        st.push_retained(Queued {
            seq,
            generation: 0,
            at_ms: mono_ms(),
            item: Retained::Health(value),
        });
        drop(guard);
        self.notify();
    }

    pub fn set_provider_active(&self, active: bool) {
        lock(&self.state).provider_active = active;
    }

    pub fn push_chat_item(
        &self,
        generation: u64,
        key: &str,
        item: ChatItem,
        now_ms: u64,
    ) -> PushOutcome {
        let mut guard = lock(&self.state);
        let st = &mut *guard;
        if generation == 0 || generation != st.active_generation {
            st.metrics.stale_rejected += 1;
            return PushOutcome::Stale;
        }
        if !key.is_empty() && !st.dedup.insert(key) {
            st.metrics.duplicates += 1;
            return PushOutcome::Duplicate;
        }
        st.metrics.events_processed += 1;
        let seq = st.seq();
        match item {
            ChatItem::Message(message) => {
                if st.messages.len() >= st.queue_capacity {
                    st.messages.pop_front();
                    st.metrics.dropped_messages += 1;
                }
                st.messages.push_back(Queued {
                    seq,
                    generation,
                    at_ms: now_ms,
                    item: *message,
                });
                st.touch_depth();
            }
            other => st.push_retained(Queued {
                seq,
                generation,
                at_ms: now_ms,
                item: Retained::Chat(Box::new(other)),
            }),
        }
        drop(guard);
        self.notify();
        PushOutcome::Accepted
    }

    pub fn push_message(
        &self,
        generation: u64,
        key: &str,
        message: ChatMessage,
        now_ms: u64,
    ) -> PushOutcome {
        self.push_chat_item(
            generation,
            key,
            ChatItem::Message(Box::new(message)),
            now_ms,
        )
    }

    pub fn note_reconnect(&self) {
        lock(&self.state).metrics.reconnects += 1;
    }

    pub fn note_keepalive_timeout(&self) {
        lock(&self.state).metrics.keepalive_timeouts += 1;
    }

    pub fn note_malformed(&self) {
        lock(&self.state).metrics.malformed += 1;
    }

    pub fn metrics(&self) -> HubMetrics {
        let st = lock(&self.state);
        let mut metrics = st.metrics.clone();
        metrics.queue_depth = st.depth();
        metrics
    }

    pub fn metrics_json(&self) -> Value {
        json!(self.metrics())
    }

    /// Builds the next set of events for Dart. Chat items are grouped into `chatBatch` events
    /// (per generation, at most [`MAX_BATCH_ITEMS`] each); session and health events stand
    /// alone. Nothing is returned until the oldest queued item has waited one batch window,
    /// unless a session or health event is queued, which flushes at once.
    pub fn poll(&self, now_ms: u64, max_events: usize) -> PollOutput {
        let drained = lock(&self.state).drain(now_ms, max_events, &JsonRenderer);
        PollOutput {
            events: drained.events,
            metrics: drained.metrics,
            next_poll_ms: drained.next_poll_ms,
            active: drained.active,
        }
    }

    /// [`poll`](Self::poll) without the intermediate `serde_json::Value` tree: the same lock,
    /// ready check, batching, ordering, idle backoff and metrics (they are one function,
    /// `HubState::drain`), but the events come out as [`HubEvent`]s. Serializing the result
    /// yields exactly `poll(..).to_json()`.
    pub fn poll_typed(&self, now_ms: u64, max_events: usize) -> TypedPollOutput {
        let drained = lock(&self.state).drain(now_ms, max_events, &TypedRenderer);
        TypedPollOutput {
            events: drained.events,
            metrics: drained.metrics,
            next_poll_ms: drained.next_poll_ms,
            active: drained.active,
        }
    }
}

// ------------------------------------------------------------------- synthetic load

const CORPUS: &[&str] = &[
    "hello chat, this is a plain ASCII message",
    "こんばんは！今日の配信も楽しみです",
    "初見です。よろしくお願いします🙏",
    "👨‍👩‍👧‍👦 family 🇯🇵🇺🇸 flags 👍🏽 tones ❤️ hearts",
    "مرحبا بالجميع في هذا البث الرائع",
    "שלום לכולם, איזה סטרים מדהים",
    "mixed العربية and English و日本語 in one line",
    "e\u{0301}le\u{0300}ve with combining marks and a\u{20E3} keycap",
    "LUL LUL LUL LUL LUL",
    "どうして？？？？？？？？？？？？？？？？？？？？？？？？",
];

#[derive(Debug, Clone)]
pub struct SyntheticGenerator {
    state: u64,
    index: u64,
}

impl SyntheticGenerator {
    pub fn new(seed: u64) -> Self {
        Self {
            state: seed ^ 0x9E37_79B9_7F4A_7C15,
            index: 0,
        }
    }

    fn next_u64(&mut self) -> u64 {
        // splitmix64: deterministic, no external state.
        self.state = self.state.wrapping_add(0x9E37_79B9_7F4A_7C15);
        let mut z = self.state;
        z = (z ^ (z >> 30)).wrapping_mul(0xBF58_476D_1CE4_E5B9);
        z = (z ^ (z >> 27)).wrapping_mul(0x94D0_49BB_1331_11EB);
        z ^ (z >> 31)
    }

    pub fn index(&self) -> u64 {
        self.index
    }

    pub fn next_message(&mut self, received_at_ms: u64) -> ChatMessage {
        let index = self.index;
        self.index += 1;
        let pick = (self.next_u64() % CORPUS.len() as u64) as usize;
        let user = self.next_u64() % 40;
        let mut text = CORPUS[pick].to_string();
        let mut fragments = split_links(&text);
        if index.is_multiple_of(7) {
            text.push_str(" Kappa");
            fragments.push(ChatFragment::Text { text: " ".into() });
            fragments.push(ChatFragment::Emote {
                id: "25".into(),
                name: "Kappa".into(),
                url: format!("{EMOTE_CDN_BASE}/25/static/dark/2.0"),
                animated: false,
            });
        }
        if index.is_multiple_of(11) {
            text.push_str(" @viewer3");
            fragments.push(ChatFragment::Mention {
                user_id: Some("3".into()),
                login: Some("viewer3".into()),
                name: Some("viewer3".into()),
                text: " @viewer3".into(),
            });
        }
        if index.is_multiple_of(13) {
            let link = " https://example.com/clip";
            text.push_str(link);
            fragments.extend(split_links(link));
        }
        ChatMessage {
            id: format!("synthetic-{index}"),
            channel_id: "1".into(),
            channel_login: "synthetic".into(),
            user_id: format!("{}", 1000 + user),
            login: format!("viewer{user}"),
            display_name: if user.is_multiple_of(5) {
                format!("視聴者{user}")
            } else {
                format!("viewer{user}")
            },
            color: Some("#00FF7F".into()),
            badges: Vec::new(),
            fragments,
            text,
            message_type: "text".into(),
            reply: None,
            bits: None,
            received_at_ms,
            truncated: false,
        }
    }
}

#[derive(Debug, Clone, Serialize, PartialEq)]
#[serde(rename_all = "camelCase")]
pub struct LoadReport {
    pub rate_per_sec: u32,
    pub duration_ms: u64,
    pub produced: u64,
    pub delivered: u64,
    pub dropped_messages: u64,
    pub dropped_retained: u64,
    pub retained_produced: u64,
    pub retained_delivered: u64,
    pub ordered: bool,
    pub max_queue_depth: u64,
    pub batches: u64,
    pub polls: u64,
    pub max_batch_items: u64,
    pub max_latency_ms: u64,
}

/// Runs a whole load scenario on a virtual clock (1 ms steps, no sleeping): one message per
/// `1000 / rate` ms and a deletion after every 100th message, polled every `poll_interval_ms`.
pub fn run_virtual(
    rate_per_sec: u32,
    duration_ms: u64,
    poll_interval_ms: u64,
    queue_capacity: usize,
    retained_capacity: usize,
    window_ms: u64,
) -> LoadReport {
    let hub = EventHub::new(queue_capacity, retained_capacity, window_ms);
    let generation = hub.begin_session("synthetic");
    let poll_interval = poll_interval_ms.max(1);
    let mut generator = SyntheticGenerator::new(7);
    let mut pushed_at: Vec<u64> = Vec::new();
    let mut produced = 0u64;
    let mut retained_produced = 0u64;
    let mut delivered = 0u64;
    let mut retained_delivered = 0u64;
    let mut ordered = true;
    let mut last_message: i64 = -1;
    let mut last_deletion: i64 = -1;
    let mut max_latency = 0u64;
    let mut max_batch = 0u64;
    let mut polls = 0u64;
    let mut consume = |output: &PollOutput, now: u64, pushed_at: &[u64]| {
        for event in &output.events {
            if event["type"] != "chatBatch" {
                continue;
            }
            let items = event["items"].as_array().map_or(&[][..], Vec::as_slice);
            max_batch = max_batch.max(items.len() as u64);
            for item in items {
                match item["kind"].as_str() {
                    Some("message") => {
                        let index = item["id"]
                            .as_str()
                            .and_then(|id| id.strip_prefix("synthetic-"))
                            .and_then(|n| n.parse::<i64>().ok())
                            .unwrap_or(-2);
                        if index <= last_message {
                            ordered = false;
                        }
                        last_message = index;
                        delivered += 1;
                        if let Some(at) = pushed_at.get(index.max(0) as usize) {
                            max_latency = max_latency.max(now.saturating_sub(*at));
                        }
                    }
                    Some("deletion") => {
                        let index = item["messageId"]
                            .as_str()
                            .and_then(|id| id.strip_prefix("synthetic-"))
                            .and_then(|n| n.parse::<i64>().ok())
                            .unwrap_or(-2);
                        if index <= last_deletion {
                            ordered = false;
                        }
                        last_deletion = index;
                        retained_delivered += 1;
                    }
                    _ => {}
                }
            }
        }
    };
    for now in 0..=duration_ms {
        let target = u64::from(rate_per_sec) * now / 1000;
        while produced < target {
            let message = generator.next_message(now);
            let id = message.id.clone();
            pushed_at.push(now);
            hub.push_message(generation, &id, message, now);
            produced += 1;
            if produced.is_multiple_of(100) {
                retained_produced += 1;
                hub.push_chat_item(
                    generation,
                    &format!("del-{produced}"),
                    ChatItem::Deletion {
                        message_id: id,
                        user_id: None,
                        login: None,
                    },
                    now,
                );
            }
        }
        if now % poll_interval == 0 {
            let output = hub.poll(now, 64);
            polls += 1;
            consume(&output, now, &pushed_at);
        }
    }
    let mut now = duration_ms;
    for _ in 0..10_000 {
        now += window_ms.clamp(MIN_BATCH_WINDOW_MS, MAX_BATCH_WINDOW_MS);
        let output = hub.poll(now, 64);
        polls += 1;
        consume(&output, now, &pushed_at);
        if output.metrics.queue_depth == 0 {
            break;
        }
    }
    let metrics = hub.metrics();
    LoadReport {
        rate_per_sec,
        duration_ms,
        produced,
        delivered,
        dropped_messages: metrics.dropped_messages,
        dropped_retained: metrics.dropped_retained,
        retained_produced,
        retained_delivered,
        ordered,
        max_queue_depth: metrics.max_queue_depth,
        batches: metrics.batches_emitted,
        polls,
        max_batch_items: max_batch,
        max_latency_ms: max_latency,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn message(id: &str) -> ChatMessage {
        let mut generator = SyntheticGenerator::new(1);
        let mut m = generator.next_message(0);
        m.id = id.to_string();
        m
    }

    fn deletion(id: &str) -> ChatItem {
        ChatItem::Deletion {
            message_id: id.to_string(),
            user_id: None,
            login: None,
        }
    }

    fn session_states(output: &PollOutput) -> Vec<String> {
        output
            .events
            .iter()
            .filter(|e| e["type"] == "session")
            .map(|e| e["state"].as_str().unwrap_or("?").to_string())
            .collect()
    }

    fn item_ids(output: &PollOutput) -> Vec<String> {
        output
            .events
            .iter()
            .filter(|e| e["type"] == "chatBatch")
            .flat_map(|e| e["items"].as_array().cloned().unwrap_or_default())
            .map(|item| {
                item["id"]
                    .as_str()
                    .or_else(|| item["messageId"].as_str())
                    .unwrap_or("?")
                    .to_string()
            })
            .collect()
    }

    // ------------------------------------------------------------------ text helpers

    #[test]
    fn truncation_never_splits_perceived_characters() {
        let family = "👨‍👩‍👧‍👦";
        assert_eq!(
            truncate_graphemes(&format!("ab{family}cd"), 3),
            (format!("ab{family}"), 3, true)
        );
        assert_eq!(
            truncate_graphemes("e\u{0301}x", 1),
            ("e\u{0301}".to_string(), 1, true)
        );
        assert_eq!(
            truncate_graphemes("🇯🇵🇺🇸🇧🇷", 2),
            ("🇯🇵🇺🇸".to_string(), 2, true)
        );
        assert_eq!(truncate_graphemes("👍🏽👍", 1), ("👍🏽".to_string(), 1, true));
        assert_eq!(
            truncate_graphemes("❤\u{FE0F}❤", 1),
            ("❤\u{FE0F}".to_string(), 1, true)
        );
        assert_eq!(
            truncate_graphemes("日本語", 2),
            ("日本".to_string(), 2, true)
        );
        assert_eq!(truncate_graphemes("abc", 3), ("abc".to_string(), 3, false));
        assert_eq!(truncate_graphemes("", 0), (String::new(), 0, false));
        assert_eq!(truncate_graphemes("abc", 0), (String::new(), 0, true));
    }

    #[test]
    fn links_are_split_trimmed_and_validated() {
        let parts = split_links("see https://example.com/a?b=1, ok");
        assert_eq!(
            parts,
            vec![
                ChatFragment::Text {
                    text: "see ".into()
                },
                ChatFragment::Link {
                    url: "https://example.com/a?b=1".into(),
                    text: "https://example.com/a?b=1".into()
                },
                ChatFragment::Text {
                    text: ", ok".into()
                },
            ]
        );
        let jp = split_links("詳細はhttps://example.com/x。よろしく");
        assert!(matches!(&jp[1], ChatFragment::Link { url, .. } if url == "https://example.com/x"));
        for text in [
            "ftp://example.com",
            "xhttps://example.com",
            "http://",
            "https://",
            "httpx://a.b",
            "plain",
        ] {
            assert!(
                split_links(text)
                    .iter()
                    .all(|f| matches!(f, ChatFragment::Text { .. })),
                "{text}"
            );
        }
        assert_eq!(split_links(""), Vec::<ChatFragment>::new());
        let two = split_links("http://a.example/x https://b.example/y");
        assert_eq!(
            two.iter()
                .filter(|f| matches!(f, ChatFragment::Link { .. }))
                .count(),
            2
        );
    }

    // ----------------------------------------------------------------- normalization

    fn chat_event() -> Value {
        json!({
            "broadcaster_user_id": "100", "broadcaster_user_login": "streamer",
            "chatter_user_id": "200", "chatter_user_login": "viewer", "chatter_user_name": "Viewer",
            "message_id": "msg-1", "color": "#1E90FF", "message_type": "text",
            "badges": [{"set_id": "moderator", "id": "1", "info": ""}, {"set_id": "", "id": "x"}],
            "cheer": {"bits": 100},
            "reply": {"parent_message_id": "p-1", "parent_user_login": "other", "parent_message_body": "hi", "thread_message_id": "t-1"},
            "message": {
                "text": "Kappa @other cheer100 https://example.com 🎉 ???",
                "fragments": [
                    {"type": "emote", "text": "Kappa", "emote": {"id": "25", "emote_set_id": "0", "format": ["static", "animated"]}},
                    {"type": "text", "text": " "},
                    {"type": "mention", "text": "@other", "mention": {"user_id": "300", "user_login": "other", "user_name": "Other"}},
                    {"type": "text", "text": " "},
                    {"type": "cheermote", "text": "cheer100", "cheermote": {"prefix": "cheer", "bits": 100, "tier": 1}},
                    {"type": "text", "text": " https://example.com 🎉 "},
                    {"type": "gif", "text": "wave", "gif": {"id": "g1", "asset": "https://media.example/wave.webp", "width": 120, "height": 90, "preview_url": "https://media.example/wave.png"}},
                    {"type": "gif", "text": "top", "id": "g2", "asset": "https://media.example/top.webp"},
                    {"type": "gif", "text": "bad", "id": "g3", "asset": "http://media.example/insecure.webp"},
                    {"type": "powerup", "text": "boom"},
                    {"text": "no type"}
                ]
            }
        })
    }

    #[test]
    fn chat_messages_are_normalized_with_every_fragment_variant() {
        let m = normalize_chat_message(&chat_event(), 42).unwrap();
        assert_eq!(
            (m.id.as_str(), m.user_id.as_str(), m.login.as_str()),
            ("msg-1", "200", "viewer")
        );
        assert_eq!(m.display_name, "Viewer");
        assert_eq!(m.channel_id, "100");
        assert_eq!(m.color.as_deref(), Some("#1E90FF"));
        assert_eq!(m.bits, Some(100));
        assert_eq!(m.received_at_ms, 42);
        assert_eq!(m.badges.len(), 1, "badges without a set id are dropped");
        assert_eq!(m.reply.as_ref().unwrap().parent_message_id, "p-1");
        assert!(!m.truncated);
        let kinds: Vec<&str> = m
            .fragments
            .iter()
            .map(|f| match f {
                ChatFragment::Text { .. } => "text",
                ChatFragment::Emote { .. } => "emote",
                ChatFragment::Gif { .. } => "gif",
                ChatFragment::Cheermote { .. } => "cheermote",
                ChatFragment::Mention { .. } => "mention",
                ChatFragment::Link { .. } => "link",
                ChatFragment::Unknown { .. } => "unknown",
            })
            .collect();
        assert_eq!(
            kinds,
            [
                "emote",
                "text",
                "mention",
                "text",
                "cheermote",
                "text",
                "link",
                "text",
                "gif",
                "gif",
                "unknown",
                "unknown",
                "unknown"
            ]
        );
        match &m.fragments[0] {
            ChatFragment::Emote {
                id,
                name,
                url,
                animated,
            } => {
                assert_eq!(
                    (id.as_str(), name.as_str(), *animated),
                    ("25", "Kappa", true)
                );
                assert_eq!(
                    url,
                    "https://static-cdn.jtvnw.net/emoticons/v2/25/animated/dark/2.0"
                );
            }
            other => panic!("{other:?}"),
        }
        assert!(
            matches!(&m.fragments[8], ChatFragment::Gif { id, asset, width: Some(120), height: Some(90), preview_url: Some(p) } if id == "g1" && asset.ends_with("wave.webp") && p.ends_with("wave.png"))
        );
        assert!(
            matches!(&m.fragments[9], ChatFragment::Gif { id, width: None, .. } if id == "g2"),
            "top-level gif fields"
        );
        assert!(
            matches!(&m.fragments[10], ChatFragment::Unknown { raw_type, fallback_text } if raw_type == "gif" && fallback_text == "bad"),
            "insecure gif asset falls back"
        );
        assert!(
            matches!(&m.fragments[11], ChatFragment::Unknown { raw_type, fallback_text } if raw_type == "powerup" && fallback_text == "boom")
        );
        assert!(
            matches!(&m.fragments[12], ChatFragment::Unknown { raw_type, .. } if raw_type.is_empty())
        );
    }

    #[test]
    fn gif_fragments_parse_the_nested_form_and_fall_back_when_malformed() {
        let nested =
            json!({"type": "gif", "gif": {"id": "g1", "asset": "https://media.example/wave.webp"}});
        assert_eq!(
            convert_fragment(&nested, ""),
            vec![ChatFragment::Gif {
                id: "g1".into(),
                asset: "https://media.example/wave.webp".into(),
                width: None,
                height: None,
                preview_url: None,
            }]
        );
        let sized = json!({"type": "gif", "text": "wave", "gif": {"id": "g2", "asset": "https://media.example/w.webp", "width": 120, "height": 0, "preview_url": "https://media.example/w.png"}});
        assert_eq!(
            convert_fragment(&sized, "wave"),
            vec![ChatFragment::Gif {
                id: "g2".into(),
                asset: "https://media.example/w.webp".into(),
                width: Some(120),
                height: None,
                preview_url: Some("https://media.example/w.png".into()),
            }],
            "a zero height is dropped, the preview is kept"
        );
        for raw in [
            json!({"type": "gif"}),
            json!({"type": "gif", "gif": "not an object"}),
            json!({"type": "gif", "gif": {"id": "g1"}}),
            json!({"type": "gif", "gif": {"asset": "https://media.example/a.webp"}}),
            json!({"type": "gif", "gif": {"id": "g1", "asset": 7}}),
            json!({"type": "gif", "gif": {"id": "g1", "asset": "javascript:alert(1)"}}),
            json!({"type": "gif", "gif": {"id": "g1", "asset": "http://media.example/a.webp"}}),
            json!({"type": "gif", "gif": {"id": "g1", "asset": "https://user:pw@media.example/a.webp"}}),
        ] {
            assert_eq!(
                convert_fragment(&raw, "fallback"),
                vec![ChatFragment::Unknown {
                    raw_type: "gif".into(),
                    fallback_text: "fallback".into(),
                }],
                "{raw}"
            );
        }
    }

    #[test]
    fn fragments_serialize_with_a_type_tag_and_camel_case() {
        let value = json!(ChatFragment::Unknown {
            raw_type: "x".into(),
            fallback_text: "y".into()
        });
        assert_eq!(
            value,
            json!({"type": "unknown", "rawType": "x", "fallbackText": "y"})
        );
        let gif = json!(ChatFragment::Gif {
            id: "1".into(),
            asset: "https://a.example/g".into(),
            width: None,
            height: Some(2),
            preview_url: None
        });
        assert_eq!(gif["type"], "gif");
        assert_eq!(gif["previewUrl"], Value::Null);
        assert_eq!(gif["height"], 2);
        let item = json!(deletion("m"));
        assert_eq!(
            item,
            json!({"kind": "deletion", "messageId": "m", "userId": null, "login": null})
        );
        let message = json!(ChatItem::Message(Box::new(message("a"))));
        assert_eq!(message["kind"], "message");
        assert_eq!(message["id"], "a");
        assert!(message["fragments"].is_array());
        assert!(message["receivedAtMs"].is_number());
    }

    #[test]
    fn malformed_and_hostile_messages_are_rejected_or_bounded() {
        assert!(normalize_chat_message(&json!({}), 0).is_none());
        assert!(
            normalize_chat_message(&json!({"message_id": "a", "message": {}}), 0).is_none(),
            "no chatter"
        );
        assert!(
            normalize_chat_message(
                &json!({"message_id": "a/../b", "chatter_user_id": "1", "message": {"text": "x"}}),
                0
            )
            .is_none()
        );
        assert!(
            normalize_chat_message(&json!({"message_id": "a", "chatter_user_id": "1"}), 0)
                .is_none(),
            "no message object"
        );
        let bad_color = normalize_chat_message(&json!({"message_id": "a", "chatter_user_id": "1", "color": "red", "message": {"text": "x"}}), 0).unwrap();
        assert_eq!(bad_color.color, None);
        assert_eq!(
            bad_color.fragments,
            vec![ChatFragment::Text { text: "x".into() }],
            "falls back to the plain text"
        );

        let long = "あ".repeat(900);
        let m = normalize_chat_message(&json!({"message_id": "a", "chatter_user_id": "1", "message": {"text": long, "fragments": [{"type": "text", "text": long}]}}), 0).unwrap();
        assert!(m.truncated);
        assert_eq!(m.text.chars().count(), MAX_MESSAGE_CHARS);
        assert_eq!(m.fragments.len(), 1);
        match &m.fragments[0] {
            ChatFragment::Text { text } => assert_eq!(text.chars().count(), MAX_MESSAGE_CHARS),
            other => panic!("{other:?}"),
        }

        let many: Vec<Value> = (0..400)
            .map(|i| json!({"type": "text", "text": format!("w{i} ")}))
            .collect();
        let m = normalize_chat_message(&json!({"message_id": "a", "chatter_user_id": "1", "message": {"text": "x", "fragments": many}}), 0).unwrap();
        assert!(m.fragments.len() <= MAX_FRAGMENTS);
        assert!(m.truncated);

        let ctrl = normalize_chat_message(&json!({"message_id": "a", "chatter_user_id": "1", "chatter_user_name": "Na\u{0}me\u{7}", "message": {"text": "a\u{0}b\nc"}}), 0).unwrap();
        assert_eq!(ctrl.text, "abc");
        assert_eq!(ctrl.display_name, "Name");
    }

    #[test]
    fn long_text_is_cut_on_a_cluster_boundary() {
        let family = "👨‍👩‍👧‍👦";
        let text = format!("{}{family}", "a".repeat(MAX_MESSAGE_CHARS - 1));
        let m = normalize_chat_message(&json!({"message_id": "a", "chatter_user_id": "1", "message": {"text": text, "fragments": [{"type": "text", "text": text}]}}), 0).unwrap();
        assert!(
            !m.truncated,
            "exactly at the limit: the whole family counts as one character"
        );
        assert!(m.text.ends_with(family));
        let over = format!("{}{family}x", "a".repeat(MAX_MESSAGE_CHARS - 1));
        let m = normalize_chat_message(
            &json!({"message_id": "a", "chatter_user_id": "1", "message": {"text": over}}),
            0,
        )
        .unwrap();
        assert!(m.truncated);
        assert!(
            m.text.ends_with(family),
            "never a partial sequence: {:?}",
            m.text.chars().last()
        );
    }

    #[test]
    fn other_notification_types_are_normalized() {
        let deleted = normalize_notification(
            "channel.chat.message_delete",
            &json!({"message_id": "m1", "target_user_id": "9", "target_user_login": "bob"}),
            0,
        )
        .unwrap();
        assert_eq!(
            deleted,
            ChatItem::Deletion {
                message_id: "m1".into(),
                user_id: Some("9".into()),
                login: Some("bob".into())
            }
        );
        assert_eq!(
            normalize_notification("channel.chat.clear", &json!({}), 0),
            Some(ChatItem::Clear {
                user_id: None,
                login: None
            })
        );
        assert_eq!(
            normalize_notification(
                "channel.chat.clear_user_messages",
                &json!({"target_user_id": "9", "target_user_login": "bob"}),
                0
            ),
            Some(ChatItem::Clear {
                user_id: Some("9".into()),
                login: Some("bob".into())
            })
        );
        assert!(
            normalize_notification("channel.chat.clear_user_messages", &json!({}), 0).is_none()
        );
        assert!(normalize_notification("channel.chat.message_delete", &json!({}), 0).is_none());
        let notice = normalize_notification("channel.chat.notification", &json!({"notice_type": "sub", "system_message": "Bob subscribed", "message": {"text": "hi"}, "chatter_user_id": "9"}), 0).unwrap();
        assert!(
            matches!(notice, ChatItem::Notice { ref notice_type, ref system_message, ref text, .. } if notice_type == "sub" && system_message == "Bob subscribed" && text == "hi")
        );
        assert!(normalize_notification("channel.follow", &json!({}), 0).is_none());
    }

    // ------------------------------------------------------------------------ dedup

    #[test]
    fn dedup_ring_forgets_the_oldest_key_first() {
        let mut ring = DedupRing::new(3);
        assert!(ring.is_empty());
        assert!(ring.insert("a") && ring.insert("b") && ring.insert("c"));
        assert!(!ring.insert("a"));
        assert!(ring.insert("d"), "evicts a");
        assert!(ring.insert("a"), "a was forgotten");
        assert_eq!(ring.len(), 3);
        ring.clear();
        assert!(ring.is_empty());
        assert!(ring.insert("d"));
    }

    // -------------------------------------------------------------------------- hub

    #[test]
    fn nothing_is_delivered_before_the_batch_window_expires() {
        let hub = EventHub::new(64, 64, 33);
        let g = hub.begin_session("abc");
        hub.push_message(g, "1", message("m1"), 100);
        hub.push_message(g, "2", message("m2"), 120);
        let early = hub.poll(110, 8);
        assert!(early.events.is_empty());
        assert_eq!(
            early.next_poll_ms, 23,
            "window is measured from the oldest queued item"
        );
        assert!(early.active);
        let out = hub.poll(133, 8);
        assert_eq!(out.events.len(), 1);
        assert_eq!(out.events[0]["type"], "chatBatch");
        assert_eq!(out.events[0]["sessionId"], "chat-1");
        assert_eq!(
            item_ids(&out),
            ["m1", "m2"],
            "the whole queue is flushed on expiry"
        );
        assert_eq!(out.metrics.delivered, 2);
        assert_eq!(out.metrics.batches_emitted, 1);
        assert_eq!(out.next_poll_ms, 33);
    }

    #[test]
    fn full_message_queue_drops_the_oldest_and_counts_it() {
        let hub = EventHub::new(3, 8, 33);
        let g = hub.begin_session("abc");
        for n in 1..=5 {
            hub.push_message(g, &format!("k{n}"), message(&format!("m{n}")), 0);
        }
        let out = hub.poll(100, 8);
        assert_eq!(item_ids(&out), ["m3", "m4", "m5"]);
        assert_eq!(out.metrics.dropped_messages, 2);
        assert_eq!(out.metrics.max_queue_depth, 3);
        assert_eq!(out.metrics.events_processed, 5);
    }

    #[test]
    fn retained_events_survive_a_message_flood_and_keep_their_order() {
        let hub = EventHub::new(4, 8, 33);
        let g = hub.begin_session("abc");
        hub.push_message(g, "k1", message("m1"), 0);
        hub.push_chat_item(g, "d1", deletion("m1"), 0);
        for n in 2..=11 {
            hub.push_message(g, &format!("k{n}"), message(&format!("m{n}")), 0);
        }
        hub.push_chat_item(
            g,
            "c1",
            ChatItem::Clear {
                user_id: None,
                login: None,
            },
            0,
        );
        let out = hub.poll(100, 8);
        // m1 was shed, its deletion is retained; clear has neither id nor messageId.
        assert_eq!(item_ids(&out), ["m1", "m8", "m9", "m10", "m11", "?"]);
        assert_eq!(out.metrics.dropped_messages, 7);
        assert_eq!(out.metrics.dropped_retained, 0);
        let kinds: Vec<String> = out.events[0]["items"]
            .as_array()
            .unwrap()
            .iter()
            .map(|i| i["kind"].as_str().unwrap().to_string())
            .collect();
        assert_eq!(
            kinds,
            [
                "deletion", "message", "message", "message", "message", "clear"
            ]
        );
    }

    #[test]
    fn retained_overflow_drops_the_oldest_non_session_entry_and_counts_it() {
        let hub = EventHub::new(8, 3, 33);
        let g = hub.begin_session("abc");
        hub.push_session(g, "connected", None, 0);
        hub.push_chat_item(g, "d1", deletion("a"), 0);
        hub.push_chat_item(g, "d2", deletion("b"), 0);
        hub.push_chat_item(g, "d3", deletion("c"), 0);
        hub.push_chat_item(g, "d4", deletion("d"), 0);
        let out = hub.poll(0, 8);
        assert_eq!(out.metrics.dropped_retained, 2);
        // The overflow victims are the two oldest *non-session* entries (a, b); the session
        // event, although the oldest entry of all, is preserved.
        assert_eq!(session_states(&out), ["connected"]);
        assert_eq!(
            out.events[0]["type"], "resyncRequired",
            "the latched resync leads the poll"
        );
        assert_eq!(
            out.events[1]["state"], "connected",
            "session events are shed last"
        );
        assert_eq!(item_ids(&out), ["c", "d"]);
    }

    #[test]
    fn retained_overflow_keeps_every_session_event_while_other_entries_exist() {
        let hub = EventHub::new(8, 4, 33);
        let g = hub.begin_session("abc");
        hub.push_session(g, "connecting", None, 0);
        hub.push_session(g, "connected", None, 0);
        for n in 1..=10 {
            hub.push_chat_item(g, &format!("d{n}"), deletion(&format!("x{n}")), 0);
        }
        let out = hub.poll(0, 8);
        // Four slots: both session events stay, so only two deletions fit; the other eight
        // were each dropped as the oldest non-session entry and counted.
        assert_eq!(out.metrics.dropped_retained, 8);
        assert_eq!(session_states(&out), ["connecting", "connected"]);
        assert_eq!(item_ids(&out), ["x9", "x10"]);
        assert!(out.metrics.max_queue_depth <= 4);
    }

    #[test]
    fn retained_overflow_with_only_session_entries_drops_the_oldest_session() {
        let hub = EventHub::new(8, 2, 33);
        let g = hub.begin_session("abc");
        hub.push_session(g, "connecting", None, 0);
        hub.push_session(g, "reconnecting", None, 0);
        hub.push_session(g, "connected", None, 0);
        let out = hub.poll(0, 8);
        assert_eq!(out.metrics.dropped_retained, 1);
        assert_eq!(session_states(&out), ["reconnecting", "connected"]);
    }

    fn resync_events(output: &PollOutput) -> Vec<&Value> {
        output
            .events
            .iter()
            .filter(|e| e["type"] == "resyncRequired")
            .collect()
    }

    #[test]
    fn retained_overflow_latches_one_resync_that_leads_the_next_poll() {
        let hub = EventHub::new(8, 3, 33);
        let g = hub.begin_session("abc");
        for n in 1..=7 {
            hub.push_chat_item(g, &format!("d{n}"), deletion(&format!("x{n}")), 0);
        }
        assert!(hub.metrics().resync_required);
        let out = hub.poll(0, 8);
        let resync = resync_events(&out);
        assert_eq!(
            resync.len(),
            1,
            "one latch per burst, however many were shed"
        );
        let event = resync[0];
        assert_eq!(out.events[0], *event, "the resync is the first event");
        assert_eq!(event["sessionId"], "chat-1");
        assert_eq!(event["generation"], 1);
        assert_eq!(event["epoch"], 1);
        assert_eq!(event["reason"], "retained_overflow");
        assert_eq!(event["droppedRetained"], 4);
        assert_eq!(event["replaySupported"], false);
        assert_eq!(out.metrics.dropped_retained, 4);
        assert_eq!(out.metrics.resync_epochs, 1);
        assert!(!out.metrics.resync_required, "delivery clears the latch");
        assert_eq!(item_ids(&out), ["x5", "x6", "x7"]);
        assert!(
            resync_events(&hub.poll(1, 8)).is_empty(),
            "delivered exactly once"
        );
    }

    #[test]
    fn a_resync_cannot_be_evicted_by_later_retained_saturation() {
        let hub = EventHub::new(8, 4, 33);
        let g = hub.begin_session("abc");
        for n in 1..=5_000 {
            hub.push_chat_item(g, &format!("d{n}"), deletion(&format!("x{n}")), 0);
        }
        let out = hub.poll(0, 64);
        let resync = resync_events(&out);
        assert_eq!(resync.len(), 1);
        assert_eq!(out.events[0]["type"], "resyncRequired");
        assert_eq!(resync[0]["droppedRetained"], 4_996);
        assert_eq!(resync[0]["epoch"], 1);
        assert_eq!(item_ids(&out), ["x4997", "x4998", "x4999", "x5000"]);
        assert!(out.metrics.max_queue_depth <= 4);
    }

    #[test]
    fn an_overflow_after_delivery_opens_a_new_epoch_with_a_fresh_count() {
        let hub = EventHub::new(8, 2, 33);
        let g = hub.begin_session("abc");
        for n in 1..=4 {
            hub.push_chat_item(g, &format!("a{n}"), deletion(&format!("a{n}")), 0);
        }
        let first = hub.poll(0, 8);
        assert_eq!(resync_events(&first)[0]["epoch"], 1);
        assert_eq!(resync_events(&first)[0]["droppedRetained"], 2);
        for n in 1..=5 {
            hub.push_chat_item(g, &format!("b{n}"), deletion(&format!("b{n}")), 1);
        }
        let second = hub.poll(1, 8);
        let resync = resync_events(&second);
        assert_eq!(resync.len(), 1);
        assert_eq!(resync[0]["epoch"], 2, "epochs never repeat");
        assert_eq!(
            resync[0]["droppedRetained"], 3,
            "the count restarts per burst"
        );
        assert_eq!(second.metrics.resync_epochs, 2);
    }

    #[test]
    fn a_resync_is_never_dropped_when_the_poll_is_full() {
        let hub = EventHub::new(8, 2, 33);
        let g = hub.begin_session("abc");
        for n in 1..=4 {
            hub.push_chat_item(g, &format!("d{n}"), deletion(&format!("x{n}")), 0);
        }
        // The very first event of a one-event poll is the latched resync.
        let first = hub.poll(100, 1);
        assert_eq!(first.events.len(), 1);
        assert_eq!(first.events[0]["type"], "resyncRequired");
        assert!(first.active);
        assert_eq!(first.next_poll_ms, 0, "the rest is still waiting");
        let second = hub.poll(100, 1);
        assert_eq!(item_ids(&second), ["x3", "x4"]);
    }

    #[test]
    fn shrinking_the_retained_capacity_latches_a_resync_too() {
        let hub = EventHub::new(10, 10, 33);
        let g = hub.begin_session("abc");
        for n in 1..=4 {
            hub.push_chat_item(g, &format!("d{n}"), deletion(&format!("x{n}")), 0);
        }
        assert!(!hub.metrics().resync_required);
        hub.reconfigure(10, 2, 33);
        let out = hub.poll(0, 8);
        let resync = resync_events(&out);
        assert_eq!(resync.len(), 1);
        assert_eq!(resync[0]["droppedRetained"], 2);
        assert_eq!(resync[0]["generation"], 1);
    }

    #[test]
    fn a_shed_health_entry_resyncs_the_active_session_and_none_before_one_exists() {
        let hub = EventHub::new(8, 2, 33);
        for n in 0..4 {
            hub.push_health(json!({"endpoints": [], "n": n}));
        }
        let before = hub.poll(0, 8);
        let resync = resync_events(&before);
        assert_eq!(resync.len(), 1);
        assert_eq!(resync[0]["generation"], 0, "no session existed yet");
        assert_eq!(resync[0]["sessionId"], "chat-0");
        let g = hub.begin_session("abc");
        for n in 0..4 {
            hub.push_health(json!({"endpoints": [], "n": n}));
        }
        let during = hub.poll(0, 8);
        assert_eq!(resync_events(&during)[0]["generation"], g);
    }

    #[test]
    fn a_new_session_discards_a_latched_resync_and_a_pending_closed() {
        let hub = EventHub::new(8, 2, 33);
        let old = hub.begin_session("first");
        for n in 1..=4 {
            hub.push_chat_item(old, &format!("d{n}"), deletion(&format!("x{n}")), 0);
        }
        hub.end_session(old, Some("left"), 1);
        let new = hub.begin_session("second");
        let out = hub.poll(0, 8);
        assert!(out.events.is_empty(), "{:?}", out.events);
        assert!(!out.metrics.resync_required);
        assert_eq!(hub.active_generation(), new);
        for n in 1..=4 {
            hub.push_chat_item(new, &format!("e{n}"), deletion(&format!("y{n}")), 2);
        }
        assert_eq!(
            resync_events(&hub.poll(2, 8))[0]["epoch"],
            2,
            "the epoch counter survives the session switch"
        );
    }

    #[test]
    fn the_closed_event_survives_total_retained_saturation() {
        let hub = EventHub::new(8, 2, 33);
        let g = hub.begin_session("abc");
        for n in 1..=50 {
            hub.push_session(g, &format!("state{n}"), None, 0);
        }
        for n in 1..=50 {
            hub.push_chat_item(g, &format!("d{n}"), deletion(&format!("x{n}")), 0);
        }
        hub.end_session(g, Some("fatal"), 1);
        let out = hub.poll(0, 64);
        let last = out.events.last().unwrap();
        assert_eq!(last["type"], "session");
        assert_eq!(last["state"], "closed");
        assert_eq!(last["code"], "fatal");
        assert_eq!(
            session_states(&out)
                .iter()
                .filter(|s| *s == "closed")
                .count(),
            1
        );
        assert_eq!(out.events[0]["type"], "resyncRequired");
        assert!(!out.active);
    }

    #[test]
    fn the_closed_event_waits_for_the_sessions_queued_items_and_a_free_slot() {
        let hub = EventHub::new(8, 8, 33);
        let g = hub.begin_session("abc");
        hub.push_message(g, "a", message("m1"), 0);
        hub.push_session(g, "reconnecting", None, 1);
        hub.push_message(g, "b", message("m2"), 2);
        hub.end_session(g, Some("left"), 3);
        let mut states = Vec::new();
        let mut ids = Vec::new();
        let mut polls = 0;
        loop {
            let out = hub.poll(10, 1);
            polls += 1;
            states.extend(session_states(&out));
            ids.extend(item_ids(&out));
            assert!(out.events.len() <= 1, "max_events is honoured");
            if !out.active {
                break;
            }
            assert!(polls < 20, "the latch must drain");
        }
        assert_eq!(ids, ["m1", "m2"]);
        assert_eq!(
            states,
            ["reconnecting", "closed"],
            "closed never overtakes the session's own queued items"
        );
    }

    #[test]
    fn duplicates_are_rejected_and_counted() {
        let hub = EventHub::new(8, 8, 33);
        let g = hub.begin_session("abc");
        assert_eq!(
            hub.push_message(g, "same", message("m1"), 0),
            PushOutcome::Accepted
        );
        assert_eq!(
            hub.push_message(g, "same", message("m1"), 1),
            PushOutcome::Duplicate
        );
        assert_eq!(
            hub.push_chat_item(g, "same", deletion("m1"), 1),
            PushOutcome::Duplicate,
            "keys are shared across item kinds"
        );
        let out = hub.poll(100, 8);
        assert_eq!(item_ids(&out), ["m1"]);
        assert_eq!(out.metrics.duplicates, 2);
        assert_eq!(out.metrics.events_processed, 1);
    }

    #[test]
    fn a_new_session_purges_the_queue_and_rejects_stale_generations() {
        let hub = EventHub::new(8, 8, 33);
        let old = hub.begin_session("first");
        hub.push_message(old, "a", message("old1"), 0);
        hub.push_chat_item(old, "b", deletion("old1"), 0);
        hub.push_health(json!({"endpoints": []}));
        let new = hub.begin_session("second");
        assert_eq!((old, new), (1, 2));
        assert_eq!(
            hub.push_message(old, "c", message("late"), 1),
            PushOutcome::Stale
        );
        assert!(!hub.push_session(old, "connected", None, 1));
        assert_eq!(
            hub.push_message(0, "d", message("zero"), 1),
            PushOutcome::Stale
        );
        hub.push_message(new, "a", message("new1"), 1);
        let out = hub.poll(200, 8);
        assert_eq!(
            out.metrics.stale_rejected, 3,
            "counters restart with the session"
        );
        assert_eq!(item_ids(&out), ["new1"]);
        let types: Vec<&str> = out
            .events
            .iter()
            .map(|e| e["type"].as_str().unwrap())
            .collect();
        assert_eq!(
            types,
            ["health", "chatBatch"],
            "health (generation 0) survives, old chat does not"
        );
        assert_eq!(out.events[1]["sessionId"], "chat-2");
    }

    #[test]
    fn ending_a_session_delivers_closed_once_then_goes_inactive() {
        let hub = EventHub::new(8, 8, 33);
        let g = hub.begin_session("abc");
        hub.push_message(g, "a", message("m1"), 0);
        hub.end_session(g, Some("left"), 5);
        assert_eq!(
            hub.push_message(g, "b", message("m2"), 6),
            PushOutcome::Stale
        );
        hub.end_session(g, None, 7);
        let out = hub.poll(10, 8);
        assert_eq!(item_ids(&out), ["m1"]);
        let closed = out.events.last().unwrap();
        assert_eq!(closed["type"], "session");
        assert_eq!(closed["state"], "closed");
        assert_eq!(closed["code"], "left");
        assert_eq!(closed["sessionId"], "chat-1");
        assert!(
            !out.active,
            "queue drained and no session: Dart can stop polling"
        );
        assert_eq!(out.next_poll_ms, 0);
        assert_eq!(hub.active_generation(), 0);
        let again = hub.poll(500, 8);
        assert!(again.events.is_empty() && !again.active);
    }

    #[test]
    fn session_events_flush_immediately_and_split_chat_batches() {
        let hub = EventHub::new(8, 8, 33);
        let g = hub.begin_session("abc");
        hub.push_message(g, "a", message("m1"), 0);
        hub.push_session(g, "reconnecting", Some("keepalive"), 1);
        hub.push_message(g, "b", message("m2"), 2);
        let out = hub.poll(3, 8);
        let types: Vec<&str> = out
            .events
            .iter()
            .map(|e| e["type"].as_str().unwrap())
            .collect();
        assert_eq!(types, ["chatBatch", "session", "chatBatch"]);
        assert_eq!(out.events[1]["state"], "reconnecting");
        assert_eq!(out.metrics.batches_emitted, 2);
    }

    #[test]
    fn max_events_limits_a_poll_and_leaves_the_rest_for_the_next_one() {
        let hub = EventHub::new(32, 32, 33);
        let g = hub.begin_session("abc");
        for n in 0..3 {
            hub.push_message(g, &format!("m{n}"), message(&format!("m{n}")), 0);
            hub.push_session(g, &format!("s{n}"), None, 0);
        }
        let first = hub.poll(0, 2);
        assert_eq!(first.events.len(), 2);
        assert_eq!(first.next_poll_ms, 0, "work is waiting: poll again at once");
        assert!(first.active);
        let mut all = first.events;
        for _ in 0..10 {
            let out = hub.poll(1, 2);
            all.extend(out.events);
            if out.metrics.queue_depth == 0 {
                break;
            }
        }
        let states: Vec<&str> = all
            .iter()
            .filter(|e| e["type"] == "session")
            .map(|e| e["state"].as_str().unwrap())
            .collect();
        assert_eq!(
            all.len(),
            6,
            "three batches and three session events, none lost"
        );
        assert_eq!(
            states,
            ["s0", "s1", "s2"],
            "order is preserved across polls"
        );
        assert_eq!(hub.metrics().queue_depth, 0);
    }

    #[test]
    fn large_bursts_are_split_into_bounded_batches() {
        let hub = EventHub::new(2048, 8, 33);
        let g = hub.begin_session("abc");
        for n in 0..600 {
            hub.push_message(g, &format!("k{n}"), message(&format!("m{n}")), 0);
        }
        let out = hub.poll(100, 64);
        let sizes: Vec<usize> = out
            .events
            .iter()
            .map(|e| e["items"].as_array().unwrap().len())
            .collect();
        assert_eq!(
            sizes,
            [MAX_BATCH_ITEMS, MAX_BATCH_ITEMS, 600 - 2 * MAX_BATCH_ITEMS]
        );
        assert_eq!(out.metrics.delivered, 600);
        assert_eq!(out.metrics.batches_emitted, 3);
    }

    #[test]
    fn idle_polling_backs_off_and_resets_after_activity() {
        let hub = EventHub::new(8, 8, 33);
        let g = hub.begin_session("abc");
        let idle: Vec<u64> = (0..6).map(|n| hub.poll(1000 + n, 8).next_poll_ms).collect();
        assert_eq!(idle, [33, 66, 132, 250, 250, 250]);
        hub.push_message(g, "a", message("m1"), 2000);
        let busy = hub.poll(2100, 8);
        assert_eq!(busy.next_poll_ms, 33);
        assert_eq!(
            hub.poll(2200, 8).next_poll_ms,
            33,
            "first idle poll after activity"
        );
    }

    #[test]
    fn provider_activity_keeps_polling_alive_without_a_chat_session() {
        let hub = EventHub::new(8, 8, 33);
        let idle = hub.poll(0, 8);
        assert!(!idle.active);
        assert_eq!(idle.next_poll_ms, 0);
        hub.set_provider_active(true);
        assert!(hub.poll(1, 8).active);
        hub.push_health(json!({"endpoints": [{"id": "a"}]}));
        let out = hub.poll(2, 8);
        assert_eq!(out.events[0]["type"], "health");
        assert_eq!(out.events[0]["endpoints"][0]["id"], "a");
        hub.set_provider_active(false);
        assert!(!hub.poll(3, 8).active);
    }

    #[test]
    fn poll_json_has_the_documented_shape_and_counters_are_exposed() {
        let hub = EventHub::new(8, 8, 33);
        let g = hub.begin_session("abc");
        hub.note_reconnect();
        hub.note_keepalive_timeout();
        hub.note_malformed();
        hub.push_message(g, "a", message("m1"), 0);
        let json = hub.poll(100, 8).to_json();
        assert!(json["events"].is_array());
        assert_eq!(json["active"], true);
        assert!(json["nextPollMs"].is_number());
        let metrics = &json["metrics"];
        for key in [
            "queueDepth",
            "maxQueueDepth",
            "droppedMessages",
            "droppedRetained",
            "eventsProcessed",
            "duplicates",
            "staleRejected",
            "batchesEmitted",
            "delivered",
            "reconnects",
            "keepaliveTimeouts",
            "malformed",
            "resyncEpochs",
        ] {
            assert!(metrics[key].is_number(), "{key}");
        }
        assert_eq!(metrics["resyncRequired"], false);
        assert_eq!(
            (
                metrics["reconnects"].as_u64(),
                metrics["keepaliveTimeouts"].as_u64(),
                metrics["malformed"].as_u64()
            ),
            (Some(1), Some(1), Some(1))
        );
        assert_eq!(hub.metrics_json()["queueDepth"], 0);
    }

    #[test]
    fn reconfigure_applies_limits_in_place_and_sheds_the_excess() {
        let hub = EventHub::new(10, 10, 33);
        let g = hub.begin_session("abc");
        for n in 0..8 {
            hub.push_message(g, &format!("k{n}"), message(&format!("m{n}")), 0);
        }
        hub.reconfigure(3, 10, 50);
        let out = hub.poll(100, 8);
        assert_eq!(item_ids(&out), ["m5", "m6", "m7"]);
        assert_eq!(out.metrics.dropped_messages, 5);
        assert_eq!(out.next_poll_ms, 50, "the new window is in effect");
    }

    #[test]
    fn reconfigure_shrinking_retained_sheds_non_session_entries_first() {
        let hub = EventHub::new(10, 10, 33);
        let g = hub.begin_session("abc");
        hub.push_session(g, "connected", None, 0);
        for n in 1..=4 {
            hub.push_chat_item(g, &format!("d{n}"), deletion(&format!("x{n}")), 0);
        }
        hub.reconfigure(10, 2, 33);
        let out = hub.poll(0, 8);
        assert_eq!(out.metrics.dropped_retained, 3);
        assert_eq!(session_states(&out), ["connected"]);
        assert_eq!(item_ids(&out), ["x4"]);
    }

    #[test]
    fn batch_window_is_clamped_to_the_documented_range() {
        for (asked, expected) in [(1u64, 16u64), (33, 33), (500, 50)] {
            let hub = EventHub::new(8, 8, asked);
            hub.begin_session("abc");
            assert_eq!(
                hub.poll(0, 8).next_poll_ms,
                expected,
                "idle poll reports the window"
            );
        }
    }

    // ------------------------------------------------------------------ synthetic load

    #[test]
    fn synthetic_messages_are_deterministic_and_cover_the_corpora() {
        let mut a = SyntheticGenerator::new(99);
        let mut b = SyntheticGenerator::new(99);
        let first: Vec<ChatMessage> = (0..200).map(|n| a.next_message(n)).collect();
        let second: Vec<ChatMessage> = (0..200).map(|n| b.next_message(n)).collect();
        assert_eq!(first, second);
        assert_eq!(a.index(), 200);
        let ids: HashSet<&str> = first.iter().map(|m| m.id.as_str()).collect();
        assert_eq!(ids.len(), 200);
        assert!(first.iter().any(|m| m.text.contains("こんばんは")));
        assert!(first.iter().any(|m| m.text.contains('👨')));
        assert!(first.iter().any(|m| m.text.contains("مرحبا")));
        assert!(first.iter().any(|m| m.text.contains("שלום")));
        assert!(first.iter().any(|m| {
            m.fragments
                .iter()
                .any(|f| matches!(f, ChatFragment::Emote { .. }))
        }));
        assert!(first.iter().any(|m| {
            m.fragments
                .iter()
                .any(|f| matches!(f, ChatFragment::Mention { .. }))
        }));
        assert!(first.iter().any(|m| {
            m.fragments
                .iter()
                .any(|f| matches!(f, ChatFragment::Link { .. }))
        }));
        assert_ne!(SyntheticGenerator::new(1).next_message(0).text.len(), 0);
    }

    #[test]
    fn realistic_rates_lose_nothing_stay_ordered_and_stay_within_the_batch_window() {
        for rate in [10u32, 50, 100, 250, 500] {
            let report = run_virtual(rate, 10_000, 33, 2048, 1024, 33);
            assert_eq!(report.produced, u64::from(rate) * 10, "{rate}/s");
            assert_eq!(report.delivered, report.produced, "{rate}/s");
            assert_eq!(report.dropped_messages, 0, "{rate}/s");
            assert_eq!(report.dropped_retained, 0, "{rate}/s");
            assert_eq!(
                report.retained_delivered, report.retained_produced,
                "{rate}/s"
            );
            assert!(report.ordered, "{rate}/s");
            assert!(
                report.max_latency_ms <= 33 + 33,
                "{rate}/s latency {}",
                report.max_latency_ms
            );
            assert!(report.max_batch_items <= MAX_BATCH_ITEMS as u64);
            assert!(report.max_queue_depth <= 2048);
        }
    }

    #[test]
    fn overload_sheds_messages_but_never_retained_events_or_order() {
        let report = run_virtual(500, 10_000, 1_000, 64, 1024, 33);
        assert_eq!(report.produced, 5_000);
        assert!(report.dropped_messages > 0);
        assert_eq!(report.delivered + report.dropped_messages, report.produced);
        assert_eq!(report.retained_produced, 50);
        assert_eq!(
            report.retained_delivered, 50,
            "deletions are retained, not shed"
        );
        assert_eq!(report.dropped_retained, 0);
        assert!(report.ordered);
        assert!(report.max_queue_depth <= 64 + 1024);
    }

    #[test]
    fn load_reports_serialize_in_camel_case() {
        let value = json!(run_virtual(10, 200, 33, 64, 64, 33));
        for key in [
            "ratePerSec",
            "durationMs",
            "produced",
            "delivered",
            "droppedMessages",
            "retainedDelivered",
            "ordered",
            "maxLatencyMs",
        ] {
            assert!(value.get(key).is_some(), "{key}");
        }
    }

    // ----------------------------------------------------- typed poll parity

    fn event_with_text(id: &str, text: &str) -> Value {
        json!({
            "broadcaster_user_id": "100", "broadcaster_user_login": "streamer",
            "chatter_user_id": "200", "chatter_user_login": "viewer", "chatter_user_name": "Viewer",
            "message_id": id, "color": "#1E90FF", "message_type": "text",
            "badges": [], "message": {"text": text}
        })
    }

    /// Loads a hub with every event kind the wire format has: rich messages (emotes, native gif,
    /// cheermote, mention, link, badges, reply), Japanese / ZWJ emoji / combining-mark text,
    /// deletions, clears, a notice, session transitions (one with a token-like code that
    /// `sanitize_code` must cut), a health event, an overflowing retained queue (`resyncRequired`) and
    /// a terminal `closed`. Both hubs of a parity run get the identical script.
    fn fill_parity_hub(hub: &EventHub, overflow_retained: bool) {
        let g = hub.begin_session("streamer");
        hub.push_session(
            g,
            "connecting",
            Some("https://id.example/oauth?access_token=abcdef0123456789abcdef"),
            1,
        );
        let rich = normalize_chat_message(&chat_event(), 2).unwrap();
        hub.push_message(g, "rich", rich, 2);
        let texts = [
            "こんばんは！今日の配信も楽しみです https://example.com/配信",
            "👨‍👩‍👧‍👦 family 🇯🇵🇺🇸 flags 👍🏽 tones",
            "e\u{0301}le\u{0300}ve a\u{20E3} keycap — mixed العربية and 日本語",
            "plain ascii",
        ];
        for (index, text) in texts.iter().enumerate() {
            let id = format!("jp-{index}");
            let event = event_with_text(&id, text);
            let m = normalize_chat_message(&event, 3 + index as u64).unwrap();
            hub.push_message(g, &id, m, 3 + index as u64);
        }
        hub.push_chat_item(g, "del", deletion("jp-1"), 8);
        hub.push_chat_item(
            g,
            "clear-user",
            ChatItem::Clear {
                user_id: Some("9".into()),
                login: Some("bob".into()),
            },
            9,
        );
        hub.push_chat_item(
            g,
            "clear-room",
            ChatItem::Clear {
                user_id: None,
                login: None,
            },
            10,
        );
        let notice = normalize_notification(
            "channel.chat.notification",
            &json!({"notice_type": "sub", "system_message": "Bob subscribed", "message": {"text": "hi"}, "chatter_user_id": "9"}),
            11,
        )
        .unwrap();
        hub.push_chat_item(g, "notice", notice, 11);
        hub.push_session(g, "connected", None, 12);
        hub.push_health(json!({"endpoint": "eventsub", "state": "ok", "latencyMs": 12}));
        let tail =
            normalize_chat_message(&event_with_text("tail", "after the events"), 13).unwrap();
        hub.push_message(g, "tail", tail, 13);
        if overflow_retained {
            for n in 0..6 {
                hub.push_chat_item(g, &format!("flood-{n}"), deletion(&format!("x{n}")), 14);
            }
        }
        hub.end_session(g, Some("bye"), 20);
    }

    /// Polls two identically loaded hubs, one through `poll` and one through `poll_typed`, on
    /// the same schedule and requires the serialized typed output to equal `to_json()` at every
    /// step. Returns the concatenated wire text for coverage assertions.
    fn run_parity(
        queue: usize,
        retained: usize,
        overflow_retained: bool,
        schedule: &[(u64, usize)],
    ) -> String {
        let json_hub = EventHub::new(queue, retained, 33);
        let typed_hub = EventHub::new(queue, retained, 33);
        fill_parity_hub(&json_hub, overflow_retained);
        fill_parity_hub(&typed_hub, overflow_retained);
        let mut wire = String::new();
        for (step, (now, max_events)) in schedule.iter().enumerate() {
            let expected = json_hub.poll(*now, *max_events).to_json();
            let typed = typed_hub.poll_typed(*now, *max_events);
            let actual = serde_json::to_value(typed).unwrap();
            assert_eq!(
                actual, expected,
                "poll {step} at {now} ms (max {max_events})"
            );
            wire.push_str(&expected.to_string());
        }
        wire
    }

    #[test]
    fn poll_typed_serializes_exactly_like_poll_json() {
        // Without overflow: batches, session / health events and `closed`, drained in small
        // polls so carry-over, the batch window and the idle backoff are exercised too.
        let schedule: Vec<(u64, usize)> = [(15, 64), (50, 2), (50, 1), (60, 3), (80, 64)]
            .into_iter()
            .chain((0..6).map(|n| (100 + n * 40, 4)))
            .collect();
        let wire = run_parity(64, 16, false, &schedule);
        for needle in [
            r#""type":"chatBatch""#,
            r#""type":"session""#,
            r#""type":"health""#,
            r#""state":"closed""#,
            r#""kind":"message""#,
            r#""kind":"deletion""#,
            r#""kind":"clear""#,
            r#""kind":"notice""#,
            r#""type":"emote""#,
            r#""type":"gif""#,
            r#""type":"cheermote""#,
            r#""type":"mention""#,
            r#""type":"link""#,
            r#""setId":"moderator""#,
            r#""parentMessageId":"p-1""#,
            "こんばんは",
            "👨‍👩‍👧‍👦",
        ] {
            assert!(wire.contains(needle), "fixture lost coverage of {needle}");
        }
        assert!(
            !wire.contains("access_token"),
            "sanitize must cut the token"
        );

        // With a small retained queue the same script overflows: `resyncRequired` leads a poll.
        let overflow = run_parity(64, 5, true, &[(15, 64), (50, 64), (51, 8), (400, 8)]);
        assert!(overflow.contains(r#""type":"resyncRequired""#));
        assert!(overflow.contains(r#""reason":"retained_overflow""#));
        assert!(overflow.contains(r#""replaySupported":false"#));

        // A full message queue: dropped messages are counted identically.
        let dropped = run_parity(3, 16, false, &[(15, 64), (50, 64), (300, 8)]);
        assert!(dropped.contains(r#""droppedMessages":3"#));
    }

    #[test]
    fn poll_typed_keeps_the_hub_state_machine_of_poll() {
        // The idle backoff, `active` and `nextPollMs` come out of the same drain.
        let json_hub = EventHub::new(8, 8, 33);
        let typed_hub = EventHub::new(8, 8, 33);
        for n in 0..6 {
            let a = json_hub.poll(1000 + n, 8);
            let b = typed_hub.poll_typed(1000 + n, 8);
            assert_eq!((a.next_poll_ms, a.active), (b.next_poll_ms, b.active));
            assert_eq!(a.metrics, b.metrics);
            assert!(a.events.is_empty() && b.events.is_empty());
        }
        let g = json_hub.begin_session("abc");
        typed_hub.begin_session("abc");
        json_hub.push_message(g, "a", message("m1"), 2000);
        typed_hub.push_message(g, "a", message("m1"), 2000);
        let early_json = json_hub.poll(2001, 8);
        let early_typed = typed_hub.poll_typed(2001, 8);
        assert!(early_json.events.is_empty() && early_typed.events.is_empty());
        assert_eq!(early_json.next_poll_ms, early_typed.next_poll_ms);
        let due_json = json_hub.poll(2040, 8);
        let due_typed = typed_hub.poll_typed(2040, 8);
        assert_eq!(due_typed.events.len(), 1);
        assert_eq!(
            serde_json::to_value(&due_typed).unwrap(),
            due_json.to_json()
        );
        assert!(matches!(
            &due_typed.events[0],
            HubEvent::ChatBatch { session_id, generation: 1, items }
                if session_id == "chat-1" && items.len() == 1
        ));
    }

    #[test]
    fn poll_typed_matches_poll_through_an_idle_stretch_of_an_open_session() {
        // A session that stays open and is never ended: one delivery, then only the idle
        // backoff (the hints grow up to MAX_IDLE_POLL_MS) with small `max_events` polls.
        let json_hub = EventHub::new(8, 8, 33);
        let typed_hub = EventHub::new(8, 8, 33);
        let g = json_hub.begin_session("abc");
        assert_eq!(typed_hub.begin_session("abc"), g);
        json_hub.push_message(g, "a", message("m1"), 10);
        typed_hub.push_message(g, "a", message("m1"), 10);
        let mut now = 100;
        let mut hints = Vec::new();
        for step in 0..12 {
            let expected = json_hub.poll(now, 1 + step % 2);
            let typed = typed_hub.poll_typed(now, 1 + step % 2);
            assert_eq!(
                serde_json::to_value(&typed).unwrap(),
                expected.to_json(),
                "idle poll {step} at {now} ms"
            );
            hints.push(expected.next_poll_ms);
            now += expected.next_poll_ms;
        }
        assert!(
            hints.contains(&MAX_IDLE_POLL_MS),
            "the idle stretch must reach the backoff ceiling: {hints:?}"
        );
    }

    #[test]
    fn new_unclamped_keeps_a_zero_batch_window() {
        let clamped = EventHub::new(8, 8, 0);
        let g = clamped.begin_session("abc");
        clamped.push_message(g, "a", message("m1"), 0);
        assert!(
            clamped.poll_typed(1, 8).events.is_empty(),
            "clamped to 16 ms"
        );

        let zero = EventHub::new_unclamped(8, 8, 0);
        let g = zero.begin_session("abc");
        zero.push_message(g, "a", message("m1"), 5);
        let out = zero.poll_typed(5, 8);
        assert_eq!(out.events.len(), 1, "a zero window flushes at once");
    }

    // ------------------------------------------------------------- wakeup notifier

    use crate::dart_port::testing::{fake_post, posts_to};

    fn listening_hub(port: i64) -> (EventHub, Arc<EventNotifier>) {
        let hub = EventHub::new(64, 64, 33);
        let notifier = Arc::new(EventNotifier::new());
        assert!(notifier.attach_port(Some(fake_post), port));
        assert!(hub.attach_notifier(notifier.clone()));
        (hub, notifier)
    }

    /// Whether `action` rang the doorbell, starting from an idle (rearmed) gate.
    fn rings(notifier: &EventNotifier, port: i64, action: impl FnOnce()) -> bool {
        notifier.clear_pending();
        let before = posts_to(port);
        action();
        posts_to(port) > before
    }

    #[test]
    fn only_the_first_notifier_is_attached() {
        let hub = EventHub::new(8, 8, 33);
        assert!(hub.attach_notifier(Arc::new(EventNotifier::new())));
        assert!(!hub.attach_notifier(Arc::new(EventNotifier::new())));
    }

    #[test]
    fn every_producer_that_creates_work_rings_the_doorbell_and_nothing_else_does() {
        let port = 9_201;
        let (hub, notifier) = listening_hub(port);
        let before = posts_to(port);
        let g = hub.begin_session("abc");
        assert_eq!(
            posts_to(port),
            before,
            "starting a session only discards state"
        );

        assert!(rings(&notifier, port, || {
            hub.push_session(g, "connecting", None, 0);
        }));
        assert!(rings(&notifier, port, || {
            hub.push_message(g, "k1", message("m1"), 0);
        }));
        assert!(
            !rings(&notifier, port, || {
                hub.push_message(g, "k1", message("m1"), 0);
            }),
            "a duplicate is not work"
        );
        assert!(
            !rings(&notifier, port, || {
                hub.push_message(g + 7, "k2", message("m2"), 0);
            }),
            "a stale generation is not work"
        );
        assert!(!rings(&notifier, port, || {
            hub.push_session(g + 7, "connected", None, 0);
        }));
        assert!(rings(&notifier, port, || {
            hub.push_chat_item(g, "d1", deletion("m1"), 0);
        }));
        assert!(rings(&notifier, port, || {
            hub.push_health(json!({"endpoints": []}));
        }));
        assert!(
            !rings(&notifier, port, || hub.end_session(g + 7, None, 0)),
            "ending a session that is not the active one changes nothing"
        );
        assert!(rings(&notifier, port, || hub.end_session(
            g,
            Some("left"),
            0
        )));
        assert!(
            !rings(&notifier, port, || hub.set_provider_active(true)),
            "metrics and flags are not events"
        );
        assert!(!rings(&notifier, port, || hub.note_malformed()));
    }

    #[test]
    fn shedding_in_reconfigure_rings_only_when_it_latched_a_resync() {
        let port = 9_202;
        let hub = EventHub::new(64, 8, 33);
        let notifier = Arc::new(EventNotifier::new());
        assert!(notifier.attach_port(Some(fake_post), port));
        assert!(hub.attach_notifier(notifier.clone()));
        let g = hub.begin_session("abc");
        for n in 0..6 {
            hub.push_chat_item(g, &format!("d{n}"), deletion(&format!("x{n}")), 0);
        }
        assert!(!rings(&notifier, port, || hub.reconfigure(64, 16, 33)));
        assert!(rings(&notifier, port, || hub.reconfigure(64, 2, 33)));
        assert!(hub.has_pending());
    }

    #[test]
    fn has_pending_follows_what_a_poll_delivers() {
        let hub = EventHub::new(64, 4, 33);
        assert!(!hub.has_pending());
        let g = hub.begin_session("abc");
        hub.push_message(g, "k1", message("m1"), 100);
        assert!(hub.has_pending());
        // Held back by the batch window: still pending, and the poll says so.
        let early = hub.poll_typed(110, 8);
        assert!(early.events.is_empty());
        assert_eq!(early.metrics.queue_depth, 1);
        assert!(hub.has_pending());
        let out = hub.poll_typed(200, 8);
        assert_eq!(out.metrics.queue_depth, 0);
        assert!(!out.metrics.resync_required);
        assert!(!hub.has_pending());

        // A latched resync is pending until it was delivered.
        for n in 0..6 {
            hub.push_chat_item(g, &format!("d{n}"), deletion(&format!("x{n}")), 300);
        }
        assert!(hub.has_pending());
        let out = hub.poll_typed(400, 64);
        assert!(
            out.events
                .iter()
                .any(|event| matches!(event, HubEvent::ResyncRequired { .. }))
        );
        assert!(!hub.has_pending());

        // The terminal `closed` is pending until it was delivered, after the session's items.
        hub.push_message(g, "k9", message("m9"), 500);
        hub.end_session(g, Some("left"), 500);
        assert!(hub.has_pending());
        let out = hub.poll_typed(600, 64);
        assert!(matches!(
            out.events.last(),
            Some(HubEvent::Session { state, .. }) if state == "closed"
        ));
        assert!(!hub.has_pending());
    }

    /// The Dart loop rearms only when a poll left nothing behind. The hub must agree, otherwise
    /// `rearm -> wakeup -> empty poll -> rearm` would spin.
    #[test]
    fn a_poll_that_leaves_nothing_behind_leaves_the_hub_idle() {
        for scenario in 0..60u64 {
            let hub = EventHub::new(32, 6, 33);
            let g = hub.begin_session("abc");
            for n in 0..(scenario % 13 + 1) {
                let key = format!("k{scenario}-{n}");
                match (scenario + n) % 4 {
                    0 => {
                        hub.push_message(g, &key, message(&key), 1_000 + n);
                    }
                    1 => {
                        hub.push_chat_item(g, &key, deletion(&key), 1_000 + n);
                    }
                    2 => {
                        hub.push_session(g, "reconnecting", None, 1_000 + n);
                    }
                    _ => hub.push_health(json!({"endpoints": [], "n": n})),
                }
            }
            if scenario % 5 == 0 {
                hub.end_session(g, Some("left"), 1_000);
            }
            let max = [1usize, 2, 64][(scenario % 3) as usize];
            let mut now = 1_000;
            for step in 0..40 {
                let out = hub.poll_typed(now, max);
                now += out.next_poll_ms.max(1);
                let left = out.metrics.queue_depth > 0
                    || out.metrics.resync_required
                    || out.events.len() >= max;
                if !left {
                    assert!(
                        !hub.has_pending(),
                        "scenario {scenario} step {step}: the poll reported nothing left"
                    );
                }
            }
            assert!(!hub.has_pending(), "scenario {scenario} must end idle");
        }
    }

    #[test]
    fn an_item_held_by_the_batch_window_costs_one_wakeup_not_a_loop() {
        let port = 9_203;
        let (hub, notifier) = listening_hub(port);
        let g = hub.begin_session("abc");
        let before = posts_to(port);
        hub.push_chat_item(g, "d0", deletion("m0"), 100);
        assert_eq!(posts_to(port) - before, 1);
        // Dart polls inside the window: nothing is deliverable and one item is left, so it
        // does not rearm. Polling again must not ring anything.
        for now in [101, 105, 120] {
            let out = hub.poll_typed(now, 64);
            assert!(out.events.is_empty());
            assert_eq!(out.metrics.queue_depth, 1);
        }
        assert_eq!(
            posts_to(port) - before,
            1,
            "no wakeup before the window elapses"
        );
        // A rearm inside the window announces the leftover once; the rest coalesces.
        notifier.rearm(|| hub.has_pending());
        assert_eq!(posts_to(port) - before, 2);
        for n in 1..=10 {
            hub.push_chat_item(g, &format!("d{n}"), deletion(&format!("m{n}")), 125);
        }
        assert_eq!(
            posts_to(port) - before,
            2,
            "ten more items, no more doorbells"
        );
        // After the window everything is delivered and the next rearm stays quiet.
        let out = hub.poll_typed(200, 64);
        assert_eq!(out.metrics.queue_depth, 0);
        let rung = posts_to(port);
        notifier.rearm(|| hub.has_pending());
        assert_eq!(posts_to(port), rung);
    }
}
