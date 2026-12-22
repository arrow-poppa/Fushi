//! `FTB1` v1: the compact, versioned binary wire format of one poll result (Variant B2,
//! Milestone 1.5c). It carries exactly what `ftw_poll_events` carries as JSON, without the JSON
//! tree on either side of the boundary. The Dart decoder (`lib/src/ftb1.dart`) mirrors this file
//! rule for rule, including every limit below.
//!
//! Little-endian, no padding, no self-description beyond a four byte magic and a version byte.
//!
//! ```text
//! poll     := "FTB1" version:u8 flags:u8 reserved:u16
//!             active:u8 next_poll_ms:u32 metrics event_count:u32 event* [auth:str]
//! flags    := 0x00 nothing else follows the events      (byte-identical to the benchmarked FTB1)
//!           | 0x01 AUTH_CLEARED: the vault record was wiped (the JSON path's `"auth": null`)
//!           | 0x02 AUTH_RECORD: `auth` is a JSON object, the new vault record
//!             (every other value, including 0x03, is rejected)
//! metrics  := 13 * u64 (queue_depth, max_queue_depth, dropped_messages, dropped_retained,
//!             events_processed, duplicates, stale_rejected, batches_emitted, delivered,
//!             reconnects, keepalive_timeouts, malformed, resync_epochs) resync_required:u8
//! event    := 1 chatBatch  generation:u64 item_count:u32 item*
//!           | 2 resync     generation:u64 epoch:u64 dropped_retained:u64 replay_supported:u8 str
//!           | 3 session    generation:u64 channel:str state:str code:opt_str
//!           | 4 health     json:str
//! item     := 0 message | 1 deletion | 2 clear | 3 notice   (fields in declaration order)
//! message  := id channel_id channel_login user_id login display_name : str
//!             color:opt_str badge_count:u16 badge* fragment_count:u16 fragment*
//!             text message_type : str reply:u8 [reply fields] bits:u8 [u64]
//!             received_at_ms:u64 truncated:u8
//! badge    := set_id id info : str
//! fragment := 0 text | 1 emote | 2 gif | 3 cheermote | 4 mention | 5 link | 6 unknown
//! str      := len:u32 utf8-bytes          opt_str := present:u8 [str]
//! ```
//!
//! `sessionId` is not shipped: the core only ever emits `chat-<generation>`, so both decoders
//! derive it from the generation.
//!
//! A session's `code` says why it is in that state (`reconnecting`, `error` and `closed` always
//! carry one). It is a word of a closed vocabulary (`unauthorized`, `keepalive_timeout`, `left`,
//! ...), never prose: Dart switches on it, so nothing may search it for substrings. The slot held
//! free text under the name `detail` before; the layout did not change, hence the version.
//!
//! # Rules both sides enforce
//!
//! A frame is rejected, never repaired, when: the magic or version is unknown, `flags` is not
//! one of the three values above, `reserved` is not zero, a boolean or presence byte is above 1,
//! a string is not UTF-8, the health or auth JSON does not parse (the auth record must be an
//! object), a tag is unknown, bytes remain after the last field, or one of the limits below is
//! exceeded. Every count is checked against its limit **and** against the bytes that remain
//! *before* anything is allocated, so a hostile length cannot reserve memory.
//!
//! # Secret hygiene
//!
//! [`CodecError`] carries a `&'static str` tag and nothing else: no offset into a payload, no
//! field value, no fragment of the input. [`PollAuthDelta`] redacts its record in `Debug`. The
//! auth record (it holds the access and refresh token) lives in exactly one place of a frame:
//! the trailing `auth` string.
//!
//! The encoder never produces a frame the decoder would reject for size: counts and strings
//! beyond the limits are clipped consistently (the hub's own bounds are far below them).

use crate::chat::{
    ChatBadge, ChatFragment, ChatItem, ChatMessage, ChatReply, HubEvent, HubMetrics,
    TypedPollOutput, session_id,
};
use serde_json::Value;
use std::fmt;

pub const MAGIC: [u8; 4] = *b"FTB1";
pub const VERSION: u8 = 1;

/// `flags` bit: credentials were cleared; the Dart vault must be wiped.
pub const FLAG_AUTH_CLEARED: u8 = 0x01;
/// `flags` bit: a vault record follows the events.
pub const FLAG_AUTH_RECORD: u8 = 0x02;

/// Size of a frame without events and without auth: header (8) + active (1) + next poll (4) +
/// metrics (13 * 8 + 1) + event count (4). No valid frame is shorter.
pub const MIN_FRAME_BYTES: usize = 122;
/// The largest frame a decoder accepts.
pub const MAX_FRAME_BYTES: usize = 16 * 1024 * 1024;
pub const MAX_EVENTS: usize = 256;
pub const MAX_ITEMS_PER_BATCH: usize = 1024;
pub const MAX_BADGES: usize = 64;
pub const MAX_FRAGMENTS: usize = 512;
/// The longest string (and health / auth JSON text) a decoder accepts, in bytes.
pub const MAX_STRING_BYTES: usize = 1024 * 1024;

/// Initial `Vec` capacity is never trusted beyond this many elements.
const PREALLOC: usize = 64;

/// Why a frame was rejected. Only ever one of a fixed set of static tags (`"magic"`,
/// `"version"`, `"flags"`, `"reserved"`, `"bool"`, `"opt tag"`, `"truncated"`, `"overflow"`,
/// `"limit"`, `"utf8"`, `"json"`, `"fragment tag"`, `"item tag"`, `"event tag"`,
/// `"trailing bytes"`), never a piece of the payload.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct CodecError(pub &'static str);

impl fmt::Display for CodecError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "ftb1: {}", self.0)
    }
}

impl std::error::Error for CodecError {}

/// What a poll reports about the credentials, next to the chat events.
#[derive(Clone, PartialEq)]
pub enum PollAuthDelta {
    /// Nothing changed.
    Unchanged,
    /// The credentials were cleared: wipe the vault (the JSON path's `"auth": null`).
    Cleared,
    /// The credentials changed: persist this record (a JSON object).
    Updated(Value),
}

impl fmt::Debug for PollAuthDelta {
    /// The record holds tokens: it is never printed.
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::Unchanged => f.write_str("Unchanged"),
            Self::Cleared => f.write_str("Cleared"),
            Self::Updated(_) => f.write_str("Updated(<redacted>)"),
        }
    }
}

// ------------------------------------------------------------------------------ encoding

/// `text` cut to at most [`MAX_STRING_BYTES`] bytes, on a character boundary.
fn clip(text: &str) -> &str {
    if text.len() <= MAX_STRING_BYTES {
        return text;
    }
    let mut end = MAX_STRING_BYTES;
    while !text.is_char_boundary(end) {
        end -= 1;
    }
    &text[..end]
}

struct Writer<'a>(&'a mut Vec<u8>);

impl Writer<'_> {
    fn u8(&mut self, v: u8) {
        self.0.push(v);
    }
    fn bool(&mut self, v: bool) {
        self.0.push(u8::from(v));
    }
    fn u16(&mut self, v: u16) {
        self.0.extend_from_slice(&v.to_le_bytes());
    }
    fn u32(&mut self, v: u32) {
        self.0.extend_from_slice(&v.to_le_bytes());
    }
    fn u64(&mut self, v: u64) {
        self.0.extend_from_slice(&v.to_le_bytes());
    }
    fn str(&mut self, v: &str) {
        let v = clip(v);
        self.u32(v.len() as u32);
        self.0.extend_from_slice(v.as_bytes());
    }
    fn opt_str(&mut self, v: &Option<String>) {
        match v {
            Some(text) => {
                self.u8(1);
                self.str(text);
            }
            None => self.u8(0),
        }
    }
    fn opt_u32(&mut self, v: Option<u32>) {
        match v {
            Some(n) => {
                self.u8(1);
                self.u32(n);
            }
            None => self.u8(0),
        }
    }
}

fn encode_fragment(w: &mut Writer<'_>, fragment: &ChatFragment) {
    match fragment {
        ChatFragment::Text { text } => {
            w.u8(0);
            w.str(text);
        }
        ChatFragment::Emote {
            id,
            name,
            url,
            animated,
        } => {
            w.u8(1);
            w.str(id);
            w.str(name);
            w.str(url);
            w.bool(*animated);
        }
        ChatFragment::Gif {
            id,
            asset,
            width,
            height,
            preview_url,
        } => {
            w.u8(2);
            w.str(id);
            w.str(asset);
            w.opt_u32(*width);
            w.opt_u32(*height);
            w.opt_str(preview_url);
        }
        ChatFragment::Cheermote {
            prefix,
            bits,
            tier,
            text,
        } => {
            w.u8(3);
            w.str(prefix);
            w.u64(*bits);
            w.u64(*tier);
            w.str(text);
        }
        ChatFragment::Mention {
            user_id,
            login,
            name,
            text,
        } => {
            w.u8(4);
            w.opt_str(user_id);
            w.opt_str(login);
            w.opt_str(name);
            w.str(text);
        }
        ChatFragment::Link { url, text } => {
            w.u8(5);
            w.str(url);
            w.str(text);
        }
        ChatFragment::Unknown {
            raw_type,
            fallback_text,
        } => {
            w.u8(6);
            w.str(raw_type);
            w.str(fallback_text);
        }
    }
}

fn encode_message(w: &mut Writer<'_>, m: &ChatMessage) {
    w.str(&m.id);
    w.str(&m.channel_id);
    w.str(&m.channel_login);
    w.str(&m.user_id);
    w.str(&m.login);
    w.str(&m.display_name);
    w.opt_str(&m.color);
    let badges = m.badges.len().min(MAX_BADGES);
    w.u16(badges as u16);
    for badge in m.badges.iter().take(badges) {
        w.str(&badge.set_id);
        w.str(&badge.id);
        w.str(&badge.info);
    }
    let fragments = m.fragments.len().min(MAX_FRAGMENTS);
    w.u16(fragments as u16);
    for fragment in m.fragments.iter().take(fragments) {
        encode_fragment(w, fragment);
    }
    w.str(&m.text);
    w.str(&m.message_type);
    match &m.reply {
        Some(reply) => {
            w.u8(1);
            w.str(&reply.parent_message_id);
            w.opt_str(&reply.parent_user_id);
            w.opt_str(&reply.parent_user_login);
            w.opt_str(&reply.parent_message_body);
            w.opt_str(&reply.thread_message_id);
        }
        None => w.u8(0),
    }
    match m.bits {
        Some(bits) => {
            w.u8(1);
            w.u64(bits);
        }
        None => w.u8(0),
    }
    w.u64(m.received_at_ms);
    w.bool(m.truncated);
}

fn encode_item(w: &mut Writer<'_>, item: &ChatItem) {
    match item {
        ChatItem::Message(message) => {
            w.u8(0);
            encode_message(w, message);
        }
        ChatItem::Deletion {
            message_id,
            user_id,
            login,
        } => {
            w.u8(1);
            w.str(message_id);
            w.opt_str(user_id);
            w.opt_str(login);
        }
        ChatItem::Clear { user_id, login } => {
            w.u8(2);
            w.opt_str(user_id);
            w.opt_str(login);
        }
        ChatItem::Notice {
            notice_type,
            system_message,
            text,
            message_id,
            user_id,
            login,
            display_name,
        } => {
            w.u8(3);
            w.str(notice_type);
            w.str(system_message);
            w.str(text);
            w.opt_str(message_id);
            w.opt_str(user_id);
            w.opt_str(login);
            w.opt_str(display_name);
        }
    }
}

fn encode_metrics(w: &mut Writer<'_>, m: &HubMetrics) {
    for value in [
        m.queue_depth,
        m.max_queue_depth,
        m.dropped_messages,
        m.dropped_retained,
        m.events_processed,
        m.duplicates,
        m.stale_rejected,
        m.batches_emitted,
        m.delivered,
        m.reconnects,
        m.keepalive_timeouts,
        m.malformed,
        m.resync_epochs,
    ] {
        w.u64(value);
    }
    w.bool(m.resync_required);
}

/// Appends the binary form of one poll result (`output` plus the credential change `auth`) to
/// `buf`.
pub fn encode_poll(output: &TypedPollOutput, auth: &PollAuthDelta, buf: &mut Vec<u8>) {
    let (flags, record) = match auth {
        PollAuthDelta::Unchanged => (0, None),
        PollAuthDelta::Cleared => (FLAG_AUTH_CLEARED, None),
        PollAuthDelta::Updated(value) => (FLAG_AUTH_RECORD, Some(value.to_string())),
    };
    let mut w = Writer(buf);
    w.0.extend_from_slice(&MAGIC);
    w.u8(VERSION);
    w.u8(flags);
    w.u16(0);
    w.bool(output.active);
    w.u32(output.next_poll_ms.min(u64::from(u32::MAX)) as u32);
    encode_metrics(&mut w, &output.metrics);
    let events = output.events.len().min(MAX_EVENTS);
    w.u32(events as u32);
    for event in output.events.iter().take(events) {
        match event {
            HubEvent::ChatBatch {
                generation, items, ..
            } => {
                w.u8(1);
                w.u64(*generation);
                let items_len = items.len().min(MAX_ITEMS_PER_BATCH);
                w.u32(items_len as u32);
                for item in items.iter().take(items_len) {
                    encode_item(&mut w, item);
                }
            }
            HubEvent::ResyncRequired {
                generation,
                epoch,
                reason,
                dropped_retained,
                replay_supported,
                ..
            } => {
                w.u8(2);
                w.u64(*generation);
                w.u64(*epoch);
                w.u64(*dropped_retained);
                w.bool(*replay_supported);
                w.str(reason);
            }
            HubEvent::Session {
                generation,
                channel,
                state,
                code,
                ..
            } => {
                w.u8(3);
                w.u64(*generation);
                w.str(channel);
                w.str(state);
                w.opt_str(code);
            }
            HubEvent::Health(value) => {
                w.u8(4);
                w.str(&value.to_string());
            }
        }
    }
    if let Some(record) = record {
        w.str(&record);
    }
}

// ------------------------------------------------------------------------------ decoding

struct Reader<'a> {
    buf: &'a [u8],
    pos: usize,
}

impl<'a> Reader<'a> {
    fn remaining(&self) -> usize {
        self.buf.len() - self.pos
    }

    fn take(&mut self, n: usize) -> Result<&'a [u8], CodecError> {
        let end = self.pos.checked_add(n).ok_or(CodecError("overflow"))?;
        let slice = self.buf.get(self.pos..end).ok_or(CodecError("truncated"))?;
        self.pos = end;
        Ok(slice)
    }

    fn u8(&mut self) -> Result<u8, CodecError> {
        Ok(self.take(1)?[0])
    }

    fn bool(&mut self) -> Result<bool, CodecError> {
        match self.u8()? {
            0 => Ok(false),
            1 => Ok(true),
            _ => Err(CodecError("bool")),
        }
    }

    /// A presence byte: 0 = absent, 1 = present.
    fn present(&mut self) -> Result<bool, CodecError> {
        match self.u8()? {
            0 => Ok(false),
            1 => Ok(true),
            _ => Err(CodecError("opt tag")),
        }
    }

    fn u16(&mut self) -> Result<u16, CodecError> {
        let b = self.take(2)?;
        Ok(u16::from_le_bytes([b[0], b[1]]))
    }

    fn u32(&mut self) -> Result<u32, CodecError> {
        let b = self.take(4)?;
        Ok(u32::from_le_bytes([b[0], b[1], b[2], b[3]]))
    }

    fn u64(&mut self) -> Result<u64, CodecError> {
        let b = self.take(8)?;
        let mut raw = [0u8; 8];
        raw.copy_from_slice(b);
        Ok(u64::from_le_bytes(raw))
    }

    /// Validates an element count **before** anything is reserved for it: it must respect
    /// `max`, and every element takes at least one byte, so it cannot exceed what is left.
    fn count(&self, count: usize, max: usize) -> Result<usize, CodecError> {
        if count > max {
            return Err(CodecError("limit"));
        }
        if count > self.remaining() {
            return Err(CodecError("truncated"));
        }
        Ok(count)
    }

    fn str(&mut self) -> Result<String, CodecError> {
        let len = self.u32()? as usize;
        if len > MAX_STRING_BYTES {
            return Err(CodecError("limit"));
        }
        let bytes = self.take(len)?;
        std::str::from_utf8(bytes)
            .map(str::to_owned)
            .map_err(|_| CodecError("utf8"))
    }

    fn opt_str(&mut self) -> Result<Option<String>, CodecError> {
        if self.present()? {
            self.str().map(Some)
        } else {
            Ok(None)
        }
    }

    fn opt_u32(&mut self) -> Result<Option<u32>, CodecError> {
        if self.present()? {
            self.u32().map(Some)
        } else {
            Ok(None)
        }
    }

    /// A `str` that must hold valid JSON.
    fn json(&mut self) -> Result<Value, CodecError> {
        let text = self.str()?;
        serde_json::from_str(&text).map_err(|_| CodecError("json"))
    }
}

fn decode_fragment(r: &mut Reader<'_>) -> Result<ChatFragment, CodecError> {
    Ok(match r.u8()? {
        0 => ChatFragment::Text { text: r.str()? },
        1 => ChatFragment::Emote {
            id: r.str()?,
            name: r.str()?,
            url: r.str()?,
            animated: r.bool()?,
        },
        2 => ChatFragment::Gif {
            id: r.str()?,
            asset: r.str()?,
            width: r.opt_u32()?,
            height: r.opt_u32()?,
            preview_url: r.opt_str()?,
        },
        3 => ChatFragment::Cheermote {
            prefix: r.str()?,
            bits: r.u64()?,
            tier: r.u64()?,
            text: r.str()?,
        },
        4 => ChatFragment::Mention {
            user_id: r.opt_str()?,
            login: r.opt_str()?,
            name: r.opt_str()?,
            text: r.str()?,
        },
        5 => ChatFragment::Link {
            url: r.str()?,
            text: r.str()?,
        },
        6 => ChatFragment::Unknown {
            raw_type: r.str()?,
            fallback_text: r.str()?,
        },
        _ => return Err(CodecError("fragment tag")),
    })
}

fn decode_message(r: &mut Reader<'_>) -> Result<ChatMessage, CodecError> {
    let id = r.str()?;
    let channel_id = r.str()?;
    let channel_login = r.str()?;
    let user_id = r.str()?;
    let login = r.str()?;
    let display_name = r.str()?;
    let color = r.opt_str()?;
    let badge_count = r.u16()? as usize;
    let badge_count = r.count(badge_count, MAX_BADGES)?;
    let mut badges = Vec::with_capacity(badge_count.min(PREALLOC));
    for _ in 0..badge_count {
        badges.push(ChatBadge {
            set_id: r.str()?,
            id: r.str()?,
            info: r.str()?,
        });
    }
    let fragment_count = r.u16()? as usize;
    let fragment_count = r.count(fragment_count, MAX_FRAGMENTS)?;
    let mut fragments = Vec::with_capacity(fragment_count.min(PREALLOC));
    for _ in 0..fragment_count {
        fragments.push(decode_fragment(r)?);
    }
    let text = r.str()?;
    let message_type = r.str()?;
    let reply = if r.present()? {
        Some(ChatReply {
            parent_message_id: r.str()?,
            parent_user_id: r.opt_str()?,
            parent_user_login: r.opt_str()?,
            parent_message_body: r.opt_str()?,
            thread_message_id: r.opt_str()?,
        })
    } else {
        None
    };
    let bits = if r.present()? { Some(r.u64()?) } else { None };
    let received_at_ms = r.u64()?;
    let truncated = r.bool()?;
    Ok(ChatMessage {
        id,
        channel_id,
        channel_login,
        user_id,
        login,
        display_name,
        color,
        badges,
        fragments,
        text,
        message_type,
        reply,
        bits,
        received_at_ms,
        truncated,
    })
}

fn decode_item(r: &mut Reader<'_>) -> Result<ChatItem, CodecError> {
    Ok(match r.u8()? {
        0 => ChatItem::Message(Box::new(decode_message(r)?)),
        1 => ChatItem::Deletion {
            message_id: r.str()?,
            user_id: r.opt_str()?,
            login: r.opt_str()?,
        },
        2 => ChatItem::Clear {
            user_id: r.opt_str()?,
            login: r.opt_str()?,
        },
        3 => ChatItem::Notice {
            notice_type: r.str()?,
            system_message: r.str()?,
            text: r.str()?,
            message_id: r.opt_str()?,
            user_id: r.opt_str()?,
            login: r.opt_str()?,
            display_name: r.opt_str()?,
        },
        _ => return Err(CodecError("item tag")),
    })
}

fn decode_metrics(r: &mut Reader<'_>) -> Result<HubMetrics, CodecError> {
    Ok(HubMetrics {
        queue_depth: r.u64()?,
        max_queue_depth: r.u64()?,
        dropped_messages: r.u64()?,
        dropped_retained: r.u64()?,
        events_processed: r.u64()?,
        duplicates: r.u64()?,
        stale_rejected: r.u64()?,
        batches_emitted: r.u64()?,
        delivered: r.u64()?,
        reconnects: r.u64()?,
        keepalive_timeouts: r.u64()?,
        malformed: r.u64()?,
        resync_epochs: r.u64()?,
        resync_required: r.bool()?,
    })
}

fn decode_event(r: &mut Reader<'_>) -> Result<HubEvent, CodecError> {
    Ok(match r.u8()? {
        1 => {
            let generation = r.u64()?;
            let item_count = r.u32()? as usize;
            let item_count = r.count(item_count, MAX_ITEMS_PER_BATCH)?;
            let mut items = Vec::with_capacity(item_count.min(PREALLOC));
            for _ in 0..item_count {
                items.push(decode_item(r)?);
            }
            HubEvent::ChatBatch {
                session_id: session_id(generation),
                generation,
                items,
            }
        }
        2 => {
            let generation = r.u64()?;
            let epoch = r.u64()?;
            let dropped_retained = r.u64()?;
            let replay_supported = r.bool()?;
            let reason = r.str()?;
            HubEvent::ResyncRequired {
                session_id: session_id(generation),
                generation,
                epoch,
                reason,
                dropped_retained,
                replay_supported,
            }
        }
        3 => {
            let generation = r.u64()?;
            HubEvent::Session {
                session_id: session_id(generation),
                generation,
                channel: r.str()?,
                state: r.str()?,
                code: r.opt_str()?,
            }
        }
        4 => HubEvent::Health(r.json()?),
        _ => return Err(CodecError("event tag")),
    })
}

/// Decodes one poll result produced by [`encode_poll`], strictly (see the module rules).
pub fn decode_poll(bytes: &[u8]) -> Result<(TypedPollOutput, PollAuthDelta), CodecError> {
    if bytes.len() > MAX_FRAME_BYTES {
        return Err(CodecError("limit"));
    }
    let mut r = Reader { buf: bytes, pos: 0 };
    if r.take(4)? != MAGIC {
        return Err(CodecError("magic"));
    }
    if r.u8()? != VERSION {
        return Err(CodecError("version"));
    }
    let flags = r.u8()?;
    if !matches!(flags, 0 | FLAG_AUTH_CLEARED | FLAG_AUTH_RECORD) {
        return Err(CodecError("flags"));
    }
    if r.u16()? != 0 {
        return Err(CodecError("reserved"));
    }
    let active = r.bool()?;
    let next_poll_ms = u64::from(r.u32()?);
    let metrics = decode_metrics(&mut r)?;
    let count = r.u32()? as usize;
    let count = r.count(count, MAX_EVENTS)?;
    let mut events = Vec::with_capacity(count.min(PREALLOC));
    for _ in 0..count {
        events.push(decode_event(&mut r)?);
    }
    let auth = match flags {
        FLAG_AUTH_CLEARED => PollAuthDelta::Cleared,
        FLAG_AUTH_RECORD => match r.json()? {
            record @ Value::Object(_) => PollAuthDelta::Updated(record),
            _ => return Err(CodecError("json")),
        },
        _ => PollAuthDelta::Unchanged,
    };
    if r.remaining() != 0 {
        return Err(CodecError("trailing bytes"));
    }
    Ok((
        TypedPollOutput {
            events,
            metrics,
            next_poll_ms,
            active,
        },
        auth,
    ))
}

#[cfg(all(test, not(loom)))]
mod tests {
    use super::*;
    use serde_json::json;

    fn message(id: &str, text: &str) -> ChatMessage {
        ChatMessage {
            id: id.into(),
            channel_id: "100".into(),
            channel_login: "somechannel".into(),
            user_id: "7".into(),
            login: "alice".into(),
            display_name: "Alice".into(),
            color: Some("#FF0000".into()),
            badges: vec![
                ChatBadge {
                    set_id: "moderator".into(),
                    id: "1".into(),
                    info: String::new(),
                },
                ChatBadge {
                    set_id: "subscriber".into(),
                    id: "12".into(),
                    info: "14".into(),
                },
            ],
            fragments: vec![
                ChatFragment::Text { text: text.into() },
                ChatFragment::Emote {
                    id: "25".into(),
                    name: "Kappa".into(),
                    url: "https://static-cdn.jtvnw.net/emoticons/v2/25/static/dark/2.0".into(),
                    animated: false,
                },
                ChatFragment::Gif {
                    id: "g1".into(),
                    asset: "https://cdn.example/g1.gif".into(),
                    width: Some(64),
                    height: None,
                    preview_url: Some("https://cdn.example/g1.png".into()),
                },
                ChatFragment::Cheermote {
                    prefix: "Cheer".into(),
                    bits: 100,
                    tier: 1,
                    text: "Cheer100".into(),
                },
                ChatFragment::Mention {
                    user_id: Some("8".into()),
                    login: None,
                    name: Some("Bob".into()),
                    text: "@bob".into(),
                },
                ChatFragment::Link {
                    url: "https://example.org/x".into(),
                    text: "https://example.org/x".into(),
                },
                ChatFragment::Unknown {
                    raw_type: "future_thing".into(),
                    fallback_text: "??".into(),
                },
            ],
            text: text.into(),
            message_type: "text".into(),
            reply: Some(ChatReply {
                parent_message_id: "p1".into(),
                parent_user_id: Some("9".into()),
                parent_user_login: None,
                parent_message_body: Some("parent".into()),
                thread_message_id: None,
            }),
            bits: Some(u64::MAX),
            received_at_ms: 1_700_000_000_123,
            truncated: true,
        }
    }

    fn metrics(seed: u64) -> HubMetrics {
        HubMetrics {
            queue_depth: seed,
            max_queue_depth: seed + 1,
            dropped_messages: seed + 2,
            dropped_retained: seed + 3,
            events_processed: seed + 4,
            duplicates: seed + 5,
            stale_rejected: seed + 6,
            batches_emitted: seed + 7,
            delivered: seed + 8,
            reconnects: seed + 9,
            keepalive_timeouts: seed + 10,
            malformed: seed + 11,
            resync_epochs: seed + 12,
            resync_required: seed % 2 == 1,
        }
    }

    fn empty_output() -> TypedPollOutput {
        TypedPollOutput {
            events: Vec::new(),
            metrics: HubMetrics::default(),
            next_poll_ms: 0,
            active: false,
        }
    }

    /// Every event, item and fragment kind, with text that stresses UTF-8 handling.
    fn samples() -> Vec<TypedPollOutput> {
        let texts = [
            "hello world",
            "こんにちは、世界 日本語のチャット",
            "👩‍👩‍👧‍👦 family 🇯🇵 flag e\u{0301}le\u{0300}ve",
            "مرحبا بالجميع שלום",
            "",
        ];
        let items: Vec<ChatItem> = texts
            .iter()
            .enumerate()
            .map(|(n, t)| ChatItem::Message(Box::new(message(&format!("m{n}"), t))))
            .chain([
                ChatItem::Deletion {
                    message_id: "m1".into(),
                    user_id: Some("7".into()),
                    login: None,
                },
                ChatItem::Clear {
                    user_id: None,
                    login: None,
                },
                ChatItem::Notice {
                    notice_type: "sub".into(),
                    system_message: "Alice subscribed".into(),
                    text: String::new(),
                    message_id: Some("n1".into()),
                    user_id: Some("7".into()),
                    login: Some("alice".into()),
                    display_name: None,
                },
            ])
            .collect();
        vec![
            empty_output(),
            TypedPollOutput {
                events: vec![
                    HubEvent::Session {
                        session_id: session_id(3),
                        generation: 3,
                        channel: "somechannel".into(),
                        state: "connected".into(),
                        code: Some("ok".into()),
                    },
                    HubEvent::ChatBatch {
                        session_id: session_id(3),
                        generation: 3,
                        items,
                    },
                    HubEvent::ResyncRequired {
                        session_id: session_id(3),
                        generation: 3,
                        epoch: 2,
                        reason: "retained_overflow".into(),
                        dropped_retained: 9,
                        replay_supported: false,
                    },
                    HubEvent::Health(json!({"type": "health", "endpoints": [], "n": 1.5})),
                    HubEvent::Session {
                        session_id: session_id(3),
                        generation: 3,
                        channel: "somechannel".into(),
                        state: "closed".into(),
                        code: None,
                    },
                ],
                metrics: metrics(7),
                next_poll_ms: 33,
                active: true,
            },
            TypedPollOutput {
                events: Vec::new(),
                metrics: metrics(2),
                next_poll_ms: 250,
                active: true,
            },
        ]
    }

    fn updated() -> PollAuthDelta {
        PollAuthDelta::Updated(json!({
            "v": 1,
            "clientId": "testclient",
            "accessToken": "access-SECRET-MARKER",
            "refreshToken": "refresh-SECRET-MARKER",
            "expiresAtMs": 1,
            "userId": "42",
            "login": "viewer",
            "scopes": ["user:read:chat"],
        }))
    }

    fn deltas() -> [PollAuthDelta; 3] {
        [PollAuthDelta::Unchanged, PollAuthDelta::Cleared, updated()]
    }

    fn encode(output: &TypedPollOutput, auth: &PollAuthDelta) -> Vec<u8> {
        let mut buf = Vec::new();
        encode_poll(output, auth, &mut buf);
        buf
    }

    #[test]
    fn every_event_kind_and_auth_delta_round_trips_exactly() {
        for output in samples() {
            for delta in deltas() {
                let bytes = encode(&output, &delta);
                let (decoded, auth) = decode_poll(&bytes).unwrap();
                assert_eq!(decoded.events, output.events);
                assert_eq!(decoded.metrics, output.metrics);
                assert_eq!(decoded.next_poll_ms, output.next_poll_ms);
                assert_eq!(decoded.active, output.active);
                assert_eq!(auth, delta);
            }
        }
    }

    #[test]
    fn the_empty_frame_has_the_documented_minimum_size() {
        let bytes = encode(&empty_output(), &PollAuthDelta::Unchanged);
        assert_eq!(bytes.len(), MIN_FRAME_BYTES);
        assert_eq!(&bytes[..4], b"FTB1");
        // version, flags, reserved
        assert_eq!(&bytes[4..8], &[1, 0, 0, 0]);
        // Nothing shorter decodes.
        for cut in 0..MIN_FRAME_BYTES {
            assert!(decode_poll(&bytes[..cut]).is_err(), "cut at {cut}");
        }
        assert!(decode_poll(&bytes).is_ok());
    }

    #[test]
    fn flags_without_auth_leave_the_frame_identical_to_the_benchmarked_layout() {
        let output = &samples()[1];
        let plain = encode(output, &PollAuthDelta::Unchanged);
        assert_eq!(plain[5], 0);
        let cleared = encode(output, &PollAuthDelta::Cleared);
        assert_eq!(cleared[5], FLAG_AUTH_CLEARED);
        assert_eq!(cleared.len(), plain.len(), "a clear adds no bytes");
        let mut as_plain = cleared.clone();
        as_plain[5] = 0;
        assert_eq!(as_plain, plain);
        let with_record = encode(output, &updated());
        assert_eq!(with_record[5], FLAG_AUTH_RECORD);
        assert_eq!(&with_record[..plain.len()][6..], &plain[6..]);
    }

    #[test]
    fn unknown_flags_are_rejected() {
        let good = encode(&empty_output(), &PollAuthDelta::Unchanged);
        for flags in [0x03u8, 0x04, 0x08, 0x10, 0x80, 0xFF] {
            let mut bad = good.clone();
            bad[5] = flags;
            assert_eq!(
                decode_poll(&bad).err(),
                Some(CodecError("flags")),
                "{flags:#x}"
            );
        }
    }

    #[test]
    fn header_fields_are_strict() {
        let good = encode(&empty_output(), &PollAuthDelta::Unchanged);
        let patch = |index: usize, value: u8| {
            let mut bad = good.clone();
            bad[index] = value;
            decode_poll(&bad).err()
        };
        assert_eq!(patch(0, b'X'), Some(CodecError("magic")));
        assert_eq!(patch(4, 2), Some(CodecError("version")));
        assert_eq!(patch(4, 0), Some(CodecError("version")));
        assert_eq!(patch(6, 1), Some(CodecError("reserved")));
        assert_eq!(patch(7, 1), Some(CodecError("reserved")));
        // `active` is a boolean.
        assert_eq!(patch(8, 2), Some(CodecError("bool")));
        assert_eq!(patch(8, 255), Some(CodecError("bool")));
        // `resync_required` is the last metrics byte (13 * 8 bytes after next_poll_ms).
        assert_eq!(patch(13 + 13 * 8, 7), Some(CodecError("bool")));
    }

    #[test]
    fn presence_and_boolean_bytes_inside_events_are_strict() {
        // One session event with an optional code: [.. event_count=1][3 gen:u64 channel state code]
        let output = TypedPollOutput {
            events: vec![HubEvent::Session {
                session_id: session_id(1),
                generation: 1,
                channel: "c".into(),
                state: "s".into(),
                code: None,
            }],
            ..empty_output()
        };
        let good = encode(&output, &PollAuthDelta::Unchanged);
        let last = good.len() - 1;
        assert_eq!(good[last], 0, "code is absent");
        let mut bad = good.clone();
        bad[last] = 2;
        assert_eq!(decode_poll(&bad).err(), Some(CodecError("opt tag")));
        // present with nothing after it
        let mut short = good.clone();
        short[last] = 1;
        assert_eq!(decode_poll(&short).err(), Some(CodecError("truncated")));

        let resync = TypedPollOutput {
            events: vec![HubEvent::ResyncRequired {
                session_id: session_id(1),
                generation: 1,
                epoch: 1,
                reason: "r".into(),
                dropped_retained: 1,
                replay_supported: false,
            }],
            ..empty_output()
        };
        let good = encode(&resync, &PollAuthDelta::Unchanged);
        // replay_supported sits before the reason (4 + 1 bytes)
        let at = good.len() - 5 - 1;
        assert_eq!(good[at], 0);
        let mut bad = good.clone();
        bad[at] = 9;
        assert_eq!(decode_poll(&bad).err(), Some(CodecError("bool")));
    }

    #[test]
    fn truncation_at_every_offset_is_an_error_never_a_panic() {
        for output in samples() {
            for delta in deltas() {
                let bytes = encode(&output, &delta);
                for cut in 0..bytes.len() {
                    assert!(decode_poll(&bytes[..cut]).is_err(), "cut at {cut}");
                }
                assert!(decode_poll(&bytes).is_ok());
            }
        }
    }

    #[test]
    fn corrupting_any_single_byte_never_panics() {
        for output in samples().iter().skip(1) {
            let bytes = encode(output, &updated());
            for index in 0..bytes.len() {
                for flip in [0x01u8, 0x80, 0xFF] {
                    let mut bad = bytes.clone();
                    bad[index] ^= flip;
                    // Either rejected, or still a well-formed (different) frame.
                    let _ = decode_poll(&bad);
                }
            }
        }
    }

    #[test]
    fn trailing_bytes_are_rejected() {
        for delta in deltas() {
            let mut bytes = encode(&samples()[1], &delta);
            bytes.push(0);
            assert_eq!(
                decode_poll(&bytes).err(),
                Some(CodecError("trailing bytes"))
            );
        }
        // Auth bytes without the flag are trailing bytes too.
        let mut bytes = encode(&empty_output(), &PollAuthDelta::Unchanged);
        bytes.extend_from_slice(&2u32.to_le_bytes());
        bytes.extend_from_slice(b"{}");
        assert_eq!(
            decode_poll(&bytes).err(),
            Some(CodecError("trailing bytes"))
        );
    }

    /// `[header][active][next][metrics]` then a hostile event count.
    fn frame_with_event_count(count: u32) -> Vec<u8> {
        let mut bytes = encode(&empty_output(), &PollAuthDelta::Unchanged);
        let at = bytes.len() - 4;
        bytes[at..].copy_from_slice(&count.to_le_bytes());
        bytes
    }

    #[test]
    fn hostile_counts_are_refused_before_anything_is_allocated() {
        // More events than the limit, or than the bytes that remain.
        assert_eq!(
            decode_poll(&frame_with_event_count(u32::MAX)).err(),
            Some(CodecError("limit"))
        );
        assert_eq!(
            decode_poll(&frame_with_event_count(MAX_EVENTS as u32 + 1)).err(),
            Some(CodecError("limit"))
        );
        assert_eq!(
            decode_poll(&frame_with_event_count(MAX_EVENTS as u32)).err(),
            Some(CodecError("truncated"))
        );
        // A chat batch announcing more items than the limit.
        let mut bytes = frame_with_event_count(1);
        bytes.push(1);
        bytes.extend_from_slice(&1u64.to_le_bytes());
        bytes.extend_from_slice(&(MAX_ITEMS_PER_BATCH as u32 + 1).to_le_bytes());
        assert_eq!(decode_poll(&bytes).err(), Some(CodecError("limit")));
        // A string longer than the limit, on a frame that is far too short to hold it.
        let mut bytes = frame_with_event_count(1);
        bytes.push(4);
        bytes.extend_from_slice(&u32::MAX.to_le_bytes());
        assert_eq!(decode_poll(&bytes).err(), Some(CodecError("limit")));
        // ...and one inside the limit that the frame cannot hold.
        let mut bytes = frame_with_event_count(1);
        bytes.push(4);
        bytes.extend_from_slice(&1000u32.to_le_bytes());
        assert_eq!(decode_poll(&bytes).err(), Some(CodecError("truncated")));
        // A frame beyond the cap is not even looked at.
        let huge = vec![0u8; MAX_FRAME_BYTES + 1];
        assert_eq!(decode_poll(&huge).err(), Some(CodecError("limit")));
    }

    #[test]
    fn badge_and_fragment_counts_respect_their_limits() {
        let mut m = message("m", "t");
        m.badges = (0..MAX_BADGES + 5)
            .map(|n| ChatBadge {
                set_id: format!("b{n}"),
                id: "1".into(),
                info: String::new(),
            })
            .collect();
        m.fragments = (0..MAX_FRAGMENTS + 5)
            .map(|n| ChatFragment::Text {
                text: format!("t{n}"),
            })
            .collect();
        let output = TypedPollOutput {
            events: vec![HubEvent::ChatBatch {
                session_id: session_id(1),
                generation: 1,
                items: vec![ChatItem::Message(Box::new(m))],
            }],
            ..empty_output()
        };
        // The encoder clips to the limits, so its frame always decodes...
        let bytes = encode(&output, &PollAuthDelta::Unchanged);
        let (decoded, _) = decode_poll(&bytes).unwrap();
        let HubEvent::ChatBatch { items, .. } = &decoded.events[0] else {
            panic!("expected a batch");
        };
        let ChatItem::Message(clipped) = &items[0] else {
            panic!("expected a message");
        };
        assert_eq!(clipped.badges.len(), MAX_BADGES);
        assert_eq!(clipped.fragments.len(), MAX_FRAGMENTS);
        // ...while a frame that announces more is refused by the decoder.
        let mut forged = frame_with_event_count(1);
        forged.push(1);
        forged.extend_from_slice(&1u64.to_le_bytes());
        forged.extend_from_slice(&1u32.to_le_bytes());
        forged.push(0); // message
        for _ in 0..6 {
            forged.extend_from_slice(&0u32.to_le_bytes()); // six empty strings
        }
        forged.push(0); // no colour
        forged.extend_from_slice(&(MAX_BADGES as u16 + 1).to_le_bytes());
        forged.extend(std::iter::repeat_n(0u8, 4096));
        assert_eq!(decode_poll(&forged).err(), Some(CodecError("limit")));
    }

    #[test]
    fn invalid_utf8_and_json_are_rejected() {
        // A health event whose JSON is broken.
        let mut bytes = frame_with_event_count(1);
        bytes.push(4);
        bytes.extend_from_slice(&3u32.to_le_bytes());
        bytes.extend_from_slice(b"{no");
        assert_eq!(decode_poll(&bytes).err(), Some(CodecError("json")));
        // A session channel that is not UTF-8.
        let mut bytes = frame_with_event_count(1);
        bytes.push(3);
        bytes.extend_from_slice(&1u64.to_le_bytes());
        bytes.extend_from_slice(&2u32.to_le_bytes());
        bytes.extend_from_slice(&[0xFF, 0xFE]);
        assert_eq!(decode_poll(&bytes).err(), Some(CodecError("utf8")));
        // The auth record must be a JSON object, valid JSON, valid UTF-8.
        for (text, tag) in [
            (&b"[1]"[..], "json"),
            (&b"null"[..], "json"),
            (&b"\"x\""[..], "json"),
            (&b"{bad"[..], "json"),
            (&[0x7B, 0xFF, 0x7D][..], "utf8"),
        ] {
            let mut bytes = encode(&empty_output(), &PollAuthDelta::Unchanged);
            bytes[5] = FLAG_AUTH_RECORD;
            bytes.extend_from_slice(&(text.len() as u32).to_le_bytes());
            bytes.extend_from_slice(text);
            assert_eq!(decode_poll(&bytes).err(), Some(CodecError(tag)));
        }
        // A missing auth string is a truncation.
        let mut bytes = encode(&empty_output(), &PollAuthDelta::Unchanged);
        bytes[5] = FLAG_AUTH_RECORD;
        assert_eq!(decode_poll(&bytes).err(), Some(CodecError("truncated")));
    }

    #[test]
    fn unknown_tags_are_rejected() {
        let mut bytes = frame_with_event_count(1);
        bytes.push(9);
        assert_eq!(decode_poll(&bytes).err(), Some(CodecError("event tag")));
        let mut bytes = frame_with_event_count(1);
        bytes.push(1);
        bytes.extend_from_slice(&1u64.to_le_bytes());
        bytes.extend_from_slice(&1u32.to_le_bytes());
        bytes.push(9);
        assert_eq!(decode_poll(&bytes).err(), Some(CodecError("item tag")));
    }

    #[test]
    fn errors_and_debug_output_never_carry_payload_or_secrets() {
        let secret_frame = encode(&samples()[1], &updated());
        // Break the frame after the record in every way the decoder distinguishes.
        let mut trailing = secret_frame.clone();
        trailing.push(0);
        let truncated = secret_frame[..secret_frame.len() - 1].to_vec();
        let mut flags = secret_frame.clone();
        flags[5] = 0x03;
        for broken in [trailing, truncated, flags] {
            let error = decode_poll(&broken).expect_err("must be rejected");
            let text = format!("{error} {error:?}");
            assert!(!text.contains("SECRET"), "{text}");
            assert!(!text.contains("alice"), "{text}");
            assert!(text.len() < 80, "an error is a short static tag: {text}");
        }
        let delta = format!("{:?}", updated());
        assert!(!delta.contains("SECRET"), "{delta}");
        assert!(!delta.contains("viewer"), "{delta}");
        assert!(delta.contains("redacted"));
        assert_eq!(format!("{:?}", PollAuthDelta::Cleared), "Cleared");
    }

    #[test]
    fn oversized_strings_are_clipped_on_a_character_boundary() {
        // 3-byte characters: the cut at exactly MAX_STRING_BYTES falls inside a character.
        let long = "あ".repeat(MAX_STRING_BYTES / 3 + 10);
        assert!(long.len() > MAX_STRING_BYTES);
        let output = TypedPollOutput {
            events: vec![HubEvent::Session {
                session_id: session_id(1),
                generation: 1,
                channel: long,
                state: "s".into(),
                code: None,
            }],
            ..empty_output()
        };
        let bytes = encode(&output, &PollAuthDelta::Unchanged);
        let (decoded, _) = decode_poll(&bytes).unwrap();
        let HubEvent::Session { channel, .. } = &decoded.events[0] else {
            panic!("expected a session");
        };
        assert!(channel.len() <= MAX_STRING_BYTES);
        assert!(channel.len() > MAX_STRING_BYTES - 3);
        assert!(channel.chars().all(|c| c == 'あ'));
    }

    #[test]
    fn a_decoded_frame_re_encodes_to_the_same_value() {
        // The property the fuzz target checks, on the fixtures.
        for output in samples() {
            for delta in deltas() {
                let (first, first_auth) = decode_poll(&encode(&output, &delta)).unwrap();
                let (second, second_auth) = decode_poll(&encode(&first, &first_auth)).unwrap();
                assert_eq!(first.events, second.events);
                assert_eq!(first.metrics, second.metrics);
                assert_eq!(first_auth, second_auth);
            }
        }
    }
}
