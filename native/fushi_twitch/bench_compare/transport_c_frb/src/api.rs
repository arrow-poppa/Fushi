//! The flutter_rust_bridge surface of variant C: one stream, one acknowledgement.
//!
//! The DTOs are flat on purpose (a `kind` tag plus the union of all fields): enums with data
//! would make the generated Dart depend on `freezed` / `build_runner`. Field usage per kind is
//! documented on each struct and mirrored by `bench_compare/dart/lib/src/variants/variant_c.dart`.
//! 64-bit counters are `i64` because flutter_rust_bridge maps `i64` to a plain Dart `int` on native
//! targets (`u64` would become `BigInt`); no counter or timestamp here can exceed `i64::MAX`.
//! Everything that is not an API function is private so the code generator ignores it.

use crate::emitter;
use crate::frb_generated::StreamSink;
use flutter_rust_bridge::frb;
use fushi_twitch::chat::{
    ChatFragment, ChatItem, ChatMessage, HubEvent, HubMetrics, TypedPollOutput,
};

/// Poll metrics (the 13 counters plus the resync latch of `HubMetrics`).
pub struct MetricsDto {
    pub queue_depth: i64,
    pub max_queue_depth: i64,
    pub dropped_messages: i64,
    pub dropped_retained: i64,
    pub events_processed: i64,
    pub duplicates: i64,
    pub stale_rejected: i64,
    pub batches_emitted: i64,
    pub delivered: i64,
    pub reconnects: i64,
    pub keepalive_timeouts: i64,
    pub malformed: i64,
    pub resync_epochs: i64,
    pub resync_required: bool,
}

pub struct BadgeDto {
    pub set_id: String,
    pub id: String,
    pub info: String,
}

pub struct ReplyDto {
    pub parent_message_id: String,
    pub parent_user_id: Option<String>,
    pub parent_user_login: Option<String>,
    pub parent_message_body: Option<String>,
    pub thread_message_id: Option<String>,
}

/// `kind`: 0 text (`text`), 1 emote (`id`, `name`, `url`, `animated`), 2 gif (`id`, `asset`,
/// `width`, `height`, `preview_url`), 3 cheermote (`prefix`, `bits`, `tier`, `text`),
/// 4 mention (`user_id`, `login`, `mention_name`, `text`), 5 link (`url`, `text`),
/// 6 unknown (`raw_type`, `text` = fallback text). Unused fields keep their zero value.
pub struct FragmentDto {
    pub kind: u8,
    pub text: String,
    pub id: String,
    pub name: String,
    pub url: String,
    pub animated: bool,
    pub asset: String,
    pub width: Option<u32>,
    pub height: Option<u32>,
    pub preview_url: Option<String>,
    pub prefix: String,
    pub bits: i64,
    pub tier: i64,
    pub user_id: Option<String>,
    pub login: Option<String>,
    pub mention_name: Option<String>,
    pub raw_type: String,
}

pub struct MessageDto {
    pub id: String,
    pub channel_id: String,
    pub channel_login: String,
    pub user_id: String,
    pub login: String,
    pub display_name: String,
    pub color: Option<String>,
    pub badges: Vec<BadgeDto>,
    pub fragments: Vec<FragmentDto>,
    pub text: String,
    pub message_type: String,
    pub reply: Option<ReplyDto>,
    pub bits: Option<i64>,
    pub received_at_ms: i64,
    pub truncated: bool,
}

/// `kind`: 0 message (`message`), 1 deletion (`message_id`, `user_id`, `login`),
/// 2 clear (`user_id`, `login`), 3 notice (`notice_type`, `system_message`, `text`,
/// `message_id`, `user_id`, `login`, `display_name`).
pub struct ItemDto {
    pub kind: u8,
    pub message: Option<MessageDto>,
    pub notice_type: String,
    pub system_message: String,
    pub text: String,
    pub message_id: Option<String>,
    pub user_id: Option<String>,
    pub login: Option<String>,
    pub display_name: Option<String>,
}

/// `kind`: 1 chatBatch (`generation`, `items`), 2 resyncRequired (`generation`, `epoch`,
/// `dropped_retained`, `replay_supported`, `reason`), 3 session (`generation`, `channel`,
/// `state`, `detail`), 4 health (`health_json`). `sessionId` is `chat-<generation>`.
pub struct EventDto {
    pub kind: u8,
    pub generation: i64,
    pub items: Vec<ItemDto>,
    pub epoch: i64,
    pub dropped_retained: i64,
    pub replay_supported: bool,
    pub reason: String,
    pub channel: String,
    pub state: String,
    pub detail: Option<String>,
    pub health_json: String,
}

/// One poll result, tagged with the benchmark-clock time at which Rust handed it over.
pub struct PollDto {
    pub emit_us: i64,
    pub active: bool,
    pub next_poll_ms: i64,
    pub metrics: MetricsDto,
    pub events: Vec<EventDto>,
}

/// Starts the credit-gated emitter of benchmark context `ctx` and returns immediately; poll
/// results arrive on the returned Dart `Stream<PollDto>` (one in flight at most).
pub fn start_stream(ctx: i64, max_events: u32, sink: StreamSink<PollDto>) -> anyhow::Result<()> {
    emitter::start(ctx as u64, max_events, move |output, emit_us| {
        sink.add(to_poll_dto(output, emit_us)).is_ok()
    })
}

/// Returns the credit after Dart consumed one batch (`max_in_flight_batches = 1`).
#[frb(sync)]
pub fn ack_batch(ctx: i64) {
    emitter::ack(ctx as u64)
}

/// Stops the emitter of `ctx` (the context itself is closed with `bc_close`).
#[frb(sync)]
pub fn stop_stream(ctx: i64) {
    emitter::stop(ctx as u64)
}

// ------------------------------------------------------------------------ conversions

fn to_poll_dto(output: &TypedPollOutput, emit_us: u64) -> PollDto {
    PollDto {
        emit_us: emit_us as i64,
        active: output.active,
        next_poll_ms: output.next_poll_ms as i64,
        metrics: to_metrics_dto(&output.metrics),
        events: output.events.iter().map(to_event_dto).collect(),
    }
}

fn to_metrics_dto(m: &HubMetrics) -> MetricsDto {
    MetricsDto {
        queue_depth: m.queue_depth as i64,
        max_queue_depth: m.max_queue_depth as i64,
        dropped_messages: m.dropped_messages as i64,
        dropped_retained: m.dropped_retained as i64,
        events_processed: m.events_processed as i64,
        duplicates: m.duplicates as i64,
        stale_rejected: m.stale_rejected as i64,
        batches_emitted: m.batches_emitted as i64,
        delivered: m.delivered as i64,
        reconnects: m.reconnects as i64,
        keepalive_timeouts: m.keepalive_timeouts as i64,
        malformed: m.malformed as i64,
        resync_epochs: m.resync_epochs as i64,
        resync_required: m.resync_required,
    }
}

fn empty_event(kind: u8) -> EventDto {
    EventDto {
        kind,
        generation: 0,
        items: Vec::new(),
        epoch: 0,
        dropped_retained: 0,
        replay_supported: false,
        reason: String::new(),
        channel: String::new(),
        state: String::new(),
        detail: None,
        health_json: String::new(),
    }
}

fn to_event_dto(event: &HubEvent) -> EventDto {
    match event {
        HubEvent::ChatBatch {
            generation, items, ..
        } => EventDto {
            generation: *generation as i64,
            items: items.iter().map(to_item_dto).collect(),
            ..empty_event(1)
        },
        HubEvent::ResyncRequired {
            generation,
            epoch,
            reason,
            dropped_retained,
            replay_supported,
            ..
        } => EventDto {
            generation: *generation as i64,
            epoch: *epoch as i64,
            dropped_retained: *dropped_retained as i64,
            replay_supported: *replay_supported,
            reason: reason.clone(),
            ..empty_event(2)
        },
        HubEvent::Session {
            generation,
            channel,
            state,
            code,
            ..
        } => EventDto {
            generation: *generation as i64,
            channel: channel.clone(),
            state: state.clone(),
            // The bridge DTO keeps its own field name; only the core's `code` is copied into it.
            detail: code.clone(),
            ..empty_event(3)
        },
        HubEvent::Health(value) => EventDto {
            health_json: value.to_string(),
            ..empty_event(4)
        },
    }
}

fn empty_item(kind: u8) -> ItemDto {
    ItemDto {
        kind,
        message: None,
        notice_type: String::new(),
        system_message: String::new(),
        text: String::new(),
        message_id: None,
        user_id: None,
        login: None,
        display_name: None,
    }
}

fn to_item_dto(item: &ChatItem) -> ItemDto {
    match item {
        ChatItem::Message(message) => ItemDto {
            message: Some(to_message_dto(message)),
            ..empty_item(0)
        },
        ChatItem::Deletion {
            message_id,
            user_id,
            login,
        } => ItemDto {
            message_id: Some(message_id.clone()),
            user_id: user_id.clone(),
            login: login.clone(),
            ..empty_item(1)
        },
        ChatItem::Clear { user_id, login } => ItemDto {
            user_id: user_id.clone(),
            login: login.clone(),
            ..empty_item(2)
        },
        ChatItem::Notice {
            notice_type,
            system_message,
            text,
            message_id,
            user_id,
            login,
            display_name,
        } => ItemDto {
            notice_type: notice_type.clone(),
            system_message: system_message.clone(),
            text: text.clone(),
            message_id: message_id.clone(),
            user_id: user_id.clone(),
            login: login.clone(),
            display_name: display_name.clone(),
            ..empty_item(3)
        },
    }
}

fn to_message_dto(m: &ChatMessage) -> MessageDto {
    MessageDto {
        id: m.id.clone(),
        channel_id: m.channel_id.clone(),
        channel_login: m.channel_login.clone(),
        user_id: m.user_id.clone(),
        login: m.login.clone(),
        display_name: m.display_name.clone(),
        color: m.color.clone(),
        badges: m
            .badges
            .iter()
            .map(|b| BadgeDto {
                set_id: b.set_id.clone(),
                id: b.id.clone(),
                info: b.info.clone(),
            })
            .collect(),
        fragments: m.fragments.iter().map(to_fragment_dto).collect(),
        text: m.text.clone(),
        message_type: m.message_type.clone(),
        reply: m.reply.as_ref().map(|r| ReplyDto {
            parent_message_id: r.parent_message_id.clone(),
            parent_user_id: r.parent_user_id.clone(),
            parent_user_login: r.parent_user_login.clone(),
            parent_message_body: r.parent_message_body.clone(),
            thread_message_id: r.thread_message_id.clone(),
        }),
        bits: m.bits.map(|b| b as i64),
        received_at_ms: m.received_at_ms as i64,
        truncated: m.truncated,
    }
}

fn empty_fragment(kind: u8) -> FragmentDto {
    FragmentDto {
        kind,
        text: String::new(),
        id: String::new(),
        name: String::new(),
        url: String::new(),
        animated: false,
        asset: String::new(),
        width: None,
        height: None,
        preview_url: None,
        prefix: String::new(),
        bits: 0,
        tier: 0,
        user_id: None,
        login: None,
        mention_name: None,
        raw_type: String::new(),
    }
}

fn to_fragment_dto(fragment: &ChatFragment) -> FragmentDto {
    match fragment {
        ChatFragment::Text { text } => FragmentDto {
            text: text.clone(),
            ..empty_fragment(0)
        },
        ChatFragment::Emote {
            id,
            name,
            url,
            animated,
        } => FragmentDto {
            id: id.clone(),
            name: name.clone(),
            url: url.clone(),
            animated: *animated,
            ..empty_fragment(1)
        },
        ChatFragment::Gif {
            id,
            asset,
            width,
            height,
            preview_url,
        } => FragmentDto {
            id: id.clone(),
            asset: asset.clone(),
            width: *width,
            height: *height,
            preview_url: preview_url.clone(),
            ..empty_fragment(2)
        },
        ChatFragment::Cheermote {
            prefix,
            bits,
            tier,
            text,
        } => FragmentDto {
            prefix: prefix.clone(),
            bits: *bits as i64,
            tier: *tier as i64,
            text: text.clone(),
            ..empty_fragment(3)
        },
        ChatFragment::Mention {
            user_id,
            login,
            name,
            text,
        } => FragmentDto {
            user_id: user_id.clone(),
            login: login.clone(),
            mention_name: name.clone(),
            text: text.clone(),
            ..empty_fragment(4)
        },
        ChatFragment::Link { url, text } => FragmentDto {
            url: url.clone(),
            text: text.clone(),
            ..empty_fragment(5)
        },
        ChatFragment::Unknown {
            raw_type,
            fallback_text,
        } => FragmentDto {
            raw_type: raw_type.clone(),
            text: fallback_text.clone(),
            ..empty_fragment(6)
        },
    }
}
