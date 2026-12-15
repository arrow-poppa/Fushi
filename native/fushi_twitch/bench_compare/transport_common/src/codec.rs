//! Compact, versioned binary wire format of a poll result (variant B2).
//!
//! Little-endian, no padding, no self-description beyond a four byte magic and a version byte.
//! The Dart decoder in `bench_compare/dart/lib/src/common/binary_codec.dart` mirrors this file;
//! both are verified against the same golden corpus by `run_compare verify`.
//!
//! ```text
//! poll     := "FTB1" version:u8 flags:u8 reserved:u16
//!             active:u8 next_poll_ms:u32 metrics event_count:u32 event*
//! metrics  := 13 * u64 (queue_depth, max_queue_depth, dropped_messages, dropped_retained,
//!             events_processed, duplicates, stale_rejected, batches_emitted, delivered,
//!             reconnects, keepalive_timeouts, malformed, resync_epochs) resync_required:u8
//! event    := 1 chatBatch  generation:u64 item_count:u32 item*
//!           | 2 resync     generation:u64 epoch:u64 dropped_retained:u64 replay_supported:u8 str
//!           | 3 session    generation:u64 channel:str state:str detail:opt_str
//!           | 4 health     json:str
//! item     := 0 message | 1 deletion | 2 clear | 3 notice   (fields in declaration order)
//! str      := len:u32 utf8-bytes          opt_str := present:u8 [str]
//! ```
//!
//! `sessionId` is not shipped: the core only ever emits `chat-<generation>`, so both decoders
//! derive it from the generation.

use fushi_twitch::chat::{
    ChatBadge, ChatFragment, ChatItem, ChatMessage, ChatReply, HubEvent, HubMetrics,
    TypedPollOutput, session_id,
};
use serde_json::Value;

pub const MAGIC: [u8; 4] = *b"FTB1";
pub const VERSION: u8 = 1;

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct CodecError(pub &'static str);

// ------------------------------------------------------------------------------ encoding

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
    w.u16(m.badges.len() as u16);
    for badge in &m.badges {
        w.str(&badge.set_id);
        w.str(&badge.id);
        w.str(&badge.info);
    }
    w.u16(m.fragments.len() as u16);
    for fragment in &m.fragments {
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

/// Appends the binary form of `output` to `buf`.
pub fn encode_poll(output: &TypedPollOutput, buf: &mut Vec<u8>) {
    let mut w = Writer(buf);
    w.0.extend_from_slice(&MAGIC);
    w.u8(VERSION);
    w.u8(0);
    w.u16(0);
    w.bool(output.active);
    w.u32(output.next_poll_ms.min(u32::MAX as u64) as u32);
    encode_metrics(&mut w, &output.metrics);
    w.u32(output.events.len() as u32);
    for event in &output.events {
        match event {
            HubEvent::ChatBatch {
                generation, items, ..
            } => {
                w.u8(1);
                w.u64(*generation);
                w.u32(items.len() as u32);
                for item in items {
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
                detail,
                ..
            } => {
                w.u8(3);
                w.u64(*generation);
                w.str(channel);
                w.str(state);
                w.opt_str(detail);
            }
            HubEvent::Health(value) => {
                w.u8(4);
                w.str(&value.to_string());
            }
        }
    }
}

// ------------------------------------------------------------------------------ decoding

struct Reader<'a> {
    buf: &'a [u8],
    pos: usize,
}

impl<'a> Reader<'a> {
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
        Ok(self.u8()? != 0)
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
    fn str(&mut self) -> Result<String, CodecError> {
        let len = self.u32()? as usize;
        let bytes = self.take(len)?;
        std::str::from_utf8(bytes)
            .map(str::to_owned)
            .map_err(|_| CodecError("utf8"))
    }
    fn opt_str(&mut self) -> Result<Option<String>, CodecError> {
        if self.u8()? == 0 {
            Ok(None)
        } else {
            self.str().map(Some)
        }
    }
    fn opt_u32(&mut self) -> Result<Option<u32>, CodecError> {
        if self.u8()? == 0 {
            Ok(None)
        } else {
            self.u32().map(Some)
        }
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
    let mut badges = Vec::with_capacity(badge_count);
    for _ in 0..badge_count {
        badges.push(ChatBadge {
            set_id: r.str()?,
            id: r.str()?,
            info: r.str()?,
        });
    }
    let fragment_count = r.u16()? as usize;
    let mut fragments = Vec::with_capacity(fragment_count);
    for _ in 0..fragment_count {
        fragments.push(decode_fragment(r)?);
    }
    let text = r.str()?;
    let message_type = r.str()?;
    let reply = if r.u8()? == 0 {
        None
    } else {
        Some(ChatReply {
            parent_message_id: r.str()?,
            parent_user_id: r.opt_str()?,
            parent_user_login: r.opt_str()?,
            parent_message_body: r.opt_str()?,
            thread_message_id: r.opt_str()?,
        })
    };
    let bits = if r.u8()? == 0 { None } else { Some(r.u64()?) };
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

/// Decodes one poll result produced by [`encode_poll`].
pub fn decode_poll(bytes: &[u8]) -> Result<TypedPollOutput, CodecError> {
    let mut r = Reader { buf: bytes, pos: 0 };
    if r.take(4)? != MAGIC {
        return Err(CodecError("magic"));
    }
    if r.u8()? != VERSION {
        return Err(CodecError("version"));
    }
    let _flags = r.u8()?;
    let _reserved = r.u16()?;
    let active = r.bool()?;
    let next_poll_ms = r.u32()? as u64;
    let metrics = decode_metrics(&mut r)?;
    let count = r.u32()? as usize;
    let mut events = Vec::with_capacity(count.min(1024));
    for _ in 0..count {
        let event = match r.u8()? {
            1 => {
                let generation = r.u64()?;
                let item_count = r.u32()? as usize;
                let mut items = Vec::with_capacity(item_count.min(4096));
                for _ in 0..item_count {
                    items.push(decode_item(&mut r)?);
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
                    detail: r.opt_str()?,
                }
            }
            4 => {
                let text = r.str()?;
                let value: Value = serde_json::from_str(&text).map_err(|_| CodecError("json"))?;
                HubEvent::Health(value)
            }
            _ => return Err(CodecError("event tag")),
        };
        events.push(event);
    }
    if r.pos != bytes.len() {
        return Err(CodecError("trailing bytes"));
    }
    Ok(TypedPollOutput {
        events,
        metrics,
        next_poll_ms,
        active,
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::corpus::golden_poll_outputs;

    #[test]
    fn golden_corpus_round_trips_exactly() {
        let outputs = golden_poll_outputs();
        assert!(outputs.len() >= 3);
        for output in outputs {
            let mut buf = Vec::new();
            encode_poll(&output, &mut buf);
            let decoded = decode_poll(&buf).unwrap();
            assert_eq!(decoded.events, output.events);
            assert_eq!(decoded.metrics, output.metrics);
            assert_eq!(decoded.next_poll_ms, output.next_poll_ms);
            assert_eq!(decoded.active, output.active);
        }
    }

    #[test]
    fn truncated_and_corrupt_input_is_rejected_not_panicked() {
        let mut buf = Vec::new();
        for output in golden_poll_outputs() {
            buf.clear();
            encode_poll(&output, &mut buf);
            for cut in 0..buf.len() {
                assert!(decode_poll(&buf[..cut]).is_err(), "cut at {cut}");
            }
            let mut bad = buf.clone();
            bad[0] = b'X';
            assert_eq!(decode_poll(&bad).err(), Some(CodecError("magic")));
        }
    }

    #[test]
    fn binary_is_smaller_than_json_for_the_golden_corpus() {
        for output in golden_poll_outputs() {
            let mut buf = Vec::new();
            encode_poll(&output, &mut buf);
            let json = serde_json::to_string(&output).unwrap();
            assert!(buf.len() < json.len(), "{} !< {}", buf.len(), json.len());
        }
    }
}
