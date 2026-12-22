//! The deterministic golden corpus.
//!
//! Everything here is built from EventSub-shaped JSON and normalized by the production
//! `normalize_notification`, so the corpus exercises the real normalization path and carries no
//! hand-built fragments. Timestamps are constants: the same corpus produces the same bytes in
//! every transport and every run.
//!
//! Invariant the corpus keeps for every message: `text` equals the concatenation of the
//! fragments' display text (text / link / mention / cheermote text, emote name, unknown fallback
//! text; a native `gif` has no display text and its raw text is therefore left out of `text`).

use fushi_twitch::chat::{ChatItem, EventHub, TypedPollOutput, normalize_notification};
use serde_json::{Value, json};

/// Phases of the golden run: 0 content, 1 retained overflow (`resyncRequired`), 2 `closed`.
pub const GOLDEN_PHASES: u32 = 3;
/// Hub configuration of the golden run: small retained queue so phase 1 overflows it.
pub const GOLDEN_QUEUE: usize = 256;
pub const GOLDEN_RETAINED: usize = 8;
pub const GOLDEN_CHANNEL: &str = "somechannel";

pub enum GoldenOp {
    Session(&'static str, Option<&'static str>),
    Notification(&'static str, Value),
    Health(Value),
    End(Option<&'static str>),
}

fn chat_event(id: &str, text: &str, fragments: Value) -> Value {
    json!({
        "broadcaster_user_id": "100",
        "broadcaster_user_login": GOLDEN_CHANNEL,
        "chatter_user_id": "7",
        "chatter_user_login": "alice",
        "chatter_user_name": "Alice",
        "message_id": id,
        "color": "#FF0000",
        "message_type": "text",
        "badges": [],
        "message": {"text": text, "fragments": fragments},
    })
}

fn text_fragment(text: &str) -> Value {
    json!({"type": "text", "text": text})
}

fn message(id: &str, text: &str) -> GoldenOp {
    GoldenOp::Notification(
        "channel.chat.message",
        chat_event(id, text, json!([text_fragment(text)])),
    )
}

fn phase_content() -> Vec<GoldenOp> {
    let mut ops = vec![
        GoldenOp::Session(
            "connecting",
            Some("https://id.example/oauth?access_token=abcdef0123456789abcdef"),
        ),
        GoldenOp::Session("connected", None),
        message("golden-ascii", "hello chat, plain ASCII"),
        message("golden-ja", "こんばんは！今日の配信も楽しみです。"),
        message("golden-emoji", "👨‍👩‍👧‍👦 家族 🇯🇵🇺🇸 👍🏽 ❤️ ok"),
        message(
            "golden-combining",
            "e\u{0301}le\u{0300}ve a\u{20E3} か\u{3099}き",
        ),
        message("golden-mixed", "مرحبا hello 日本語 שלום 🎉"),
    ];
    // Emotes: static and animated, with the CDN URL derived from the id.
    ops.push(GoldenOp::Notification(
        "channel.chat.message",
        chat_event(
            "golden-emotes",
            "Kappa 草 LUL",
            json!([
                {"type": "emote", "text": "Kappa", "emote": {"id": "25", "emote_set_id": "0", "format": ["static", "animated"]}},
                text_fragment(" 草 "),
                {"type": "emote", "text": "LUL", "emote": {"id": "425618", "emote_set_id": "0", "format": ["static"]}},
            ]),
        ),
    ));
    // Native GIFs, nested and top-level form. A gif has no display text: it is not in `text`.
    ops.push(GoldenOp::Notification(
        "channel.chat.message",
        chat_event(
            "golden-gif",
            "look  and ",
            json!([
                text_fragment("look "),
                {"type": "gif", "text": "wave", "gif": {"id": "g1", "asset": "https://media.example/wave.webp", "width": 120, "height": 90, "preview_url": "https://media.example/wave.png"}},
                text_fragment(" and "),
                {"type": "gif", "text": "top", "id": "g2", "asset": "https://media.example/top.webp"},
            ]),
        ),
    ));
    // Cheermote with bits.
    let mut cheer = chat_event(
        "golden-cheer",
        "cheer100 thanks",
        json!([
            {"type": "cheermote", "text": "cheer100", "cheermote": {"prefix": "cheer", "bits": 100, "tier": 1}},
            text_fragment(" thanks"),
        ]),
    );
    cheer["cheer"] = json!({"bits": 100});
    ops.push(GoldenOp::Notification("channel.chat.message", cheer));
    // Mention, a link in the middle of Japanese text, and an unknown fragment type.
    ops.push(GoldenOp::Notification(
        "channel.chat.message",
        chat_event(
            "golden-link",
            "@bob 見て https://example.com/配信 です boom",
            json!([
                {"type": "mention", "text": "@bob", "mention": {"user_id": "300", "user_login": "bob", "user_name": "Bob"}},
                text_fragment(" 見て https://example.com/配信 です "),
                {"type": "powerup", "text": "boom"},
            ]),
        ),
    ));
    // Badges and reply metadata.
    let mut reply = chat_event(
        "golden-reply",
        "ありがとう、了解です",
        json!([text_fragment("ありがとう、了解です")]),
    );
    reply["badges"] = json!([
        {"set_id": "moderator", "id": "1", "info": ""},
        {"set_id": "subscriber", "id": "12", "info": "14"},
    ]);
    reply["reply"] = json!({
        "parent_message_id": "golden-ja",
        "parent_user_id": "8",
        "parent_user_login": "carol",
        "parent_message_body": "こんばんは！",
        "thread_message_id": "golden-ja",
    });
    ops.push(GoldenOp::Notification("channel.chat.message", reply));
    // Moderation: a deletion, a user clear, a room clear and a notice.
    ops.push(GoldenOp::Notification(
        "channel.chat.message_delete",
        json!({"message_id": "golden-ascii", "target_user_id": "7", "target_user_login": "alice"}),
    ));
    ops.push(GoldenOp::Notification(
        "channel.chat.clear_user_messages",
        json!({"target_user_id": "9", "target_user_login": "bob"}),
    ));
    ops.push(GoldenOp::Notification("channel.chat.clear", json!({})));
    ops.push(GoldenOp::Notification(
        "channel.chat.notification",
        json!({
            "notice_type": "sub",
            "system_message": "Bob subscribed",
            "message": {"text": "ようこそ"},
            "chatter_user_id": "9",
            "chatter_user_login": "bob",
            "chatter_user_name": "Bob",
        }),
    ));
    ops.push(GoldenOp::Health(json!({
        "endpoints": [{"name": "eventsub", "state": "ok", "latencyMs": 12}],
    })));
    ops
}

/// Twelve deletions into a retained queue of eight: the overflow sheds, latches one resync.
fn phase_overflow() -> Vec<GoldenOp> {
    (0..12)
        .map(|n| {
            GoldenOp::Notification(
                "channel.chat.message_delete",
                json!({"message_id": format!("flood-{n}"), "target_user_id": "7", "target_user_login": "alice"}),
            )
        })
        .collect()
}

pub fn golden_ops(phase: u32) -> Vec<GoldenOp> {
    match phase {
        0 => phase_content(),
        1 => phase_overflow(),
        2 => vec![GoldenOp::End(Some("bye"))],
        _ => Vec::new(),
    }
}

/// Pushes one golden phase into `hub` for `generation`; returns the number of operations.
pub fn apply_golden(hub: &EventHub, generation: u64, phase: u32) -> u32 {
    let now = 1_000 + u64::from(phase);
    let ops = golden_ops(phase);
    let count = ops.len() as u32;
    for (index, op) in ops.into_iter().enumerate() {
        match op {
            GoldenOp::Session(state, detail) => {
                hub.push_session(generation, state, detail, now);
            }
            GoldenOp::Notification(kind, event) => {
                if let Some(item) = normalize_notification(kind, &event, now) {
                    let key = format!("golden-{phase}-{index}");
                    hub.push_chat_item(generation, &key, item, now);
                }
            }
            GoldenOp::Health(payload) => hub.push_health(payload),
            GoldenOp::End(reason) => hub.end_session(generation, reason, now),
        }
    }
    count
}

/// Runs the whole golden flow on a private hub through `poll_typed` and returns every poll
/// that produced events. Used by the codec tests and by the Rust microbenchmarks.
pub fn golden_poll_outputs() -> Vec<TypedPollOutput> {
    let hub = EventHub::new_unclamped(GOLDEN_QUEUE, GOLDEN_RETAINED, 0);
    let generation = hub.begin_session(GOLDEN_CHANNEL);
    let mut outputs = Vec::new();
    for phase in 0..GOLDEN_PHASES {
        apply_golden(&hub, generation, phase);
        loop {
            let out = hub.poll_typed(10_000 + u64::from(phase), 64);
            if out.events.is_empty() {
                break;
            }
            outputs.push(out);
        }
    }
    outputs
}

/// Chat items of one `golden_poll_outputs` run, flattened (for corpus statistics in tests).
pub fn golden_items() -> Vec<ChatItem> {
    use fushi_twitch::chat::HubEvent;
    golden_poll_outputs()
        .into_iter()
        .flat_map(|out| out.events)
        .filter_map(|event| match event {
            HubEvent::ChatBatch { items, .. } => Some(items),
            _ => None,
        })
        .flatten()
        .collect()
}

#[cfg(test)]
mod tests {
    use super::*;
    use fushi_twitch::chat::{ChatFragment, HubEvent};

    fn display_text(fragment: &ChatFragment) -> &str {
        match fragment {
            ChatFragment::Text { text } => text,
            ChatFragment::Emote { name, .. } => name,
            ChatFragment::Gif { .. } => "",
            ChatFragment::Cheermote { text, .. } => text,
            ChatFragment::Mention { text, .. } => text,
            ChatFragment::Link { text, .. } => text,
            ChatFragment::Unknown { fallback_text, .. } => fallback_text,
        }
    }

    #[test]
    fn every_golden_message_keeps_the_text_invariant() {
        let mut checked = 0;
        for item in golden_items() {
            if let ChatItem::Message(m) = item {
                let joined: String = m.fragments.iter().map(display_text).collect();
                assert_eq!(m.text, joined, "message {}", m.id);
                checked += 1;
            }
        }
        assert_eq!(checked, 10);
    }

    #[test]
    fn the_golden_flow_covers_every_event_kind() {
        let outputs = golden_poll_outputs();
        let mut kinds = std::collections::BTreeSet::new();
        for out in &outputs {
            for event in &out.events {
                kinds.insert(match event {
                    HubEvent::ChatBatch { .. } => "chatBatch",
                    HubEvent::ResyncRequired { .. } => "resyncRequired",
                    HubEvent::Session { state, .. } if state == "closed" => "closed",
                    HubEvent::Session { .. } => "session",
                    HubEvent::Health(_) => "health",
                });
            }
        }
        for kind in ["chatBatch", "resyncRequired", "closed", "session", "health"] {
            assert!(kinds.contains(kind), "missing {kind}");
        }
        let items = golden_items();
        let has = |f: fn(&ChatItem) -> bool| items.iter().any(f);
        assert!(has(|i| matches!(i, ChatItem::Deletion { .. })));
        assert!(has(|i| matches!(
            i,
            ChatItem::Clear {
                user_id: Some(_),
                ..
            }
        )));
        assert!(has(|i| matches!(i, ChatItem::Clear { user_id: None, .. })));
        assert!(has(|i| matches!(i, ChatItem::Notice { .. })));
    }
}
