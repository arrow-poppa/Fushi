//! The pure-Rust, synchronous subset of the native core, written to run under Miri:
//!
//! ```text
//! cargo +nightly-2026-12-14 miri test --locked --test miri_abi
//! ```
//!
//! Miri checks the handle registry (a made-up token without provenance is answered, never
//! dereferenced), the unsafe string ownership of the C ABI (`CString::into_raw` /
//! `CString::from_raw`, `CStr::from_ptr` on library-owned buffers), the lifecycle gate, the
//! event hub (queues, retained shedding, the out-of-band `resyncRequired` and terminal
//! `closed`), the dedup ring and the parsers, for undefined behaviour, data races on the
//! modelled atomics, leaks and invalid pointer use.
//!
//! What Miri does **not** cover, by construction: a live worker. `ftw_open` builds a tokio
//! multi-thread runtime (epoll, threads, timers) and `ftw_call` for real commands drives
//! sockets, none of which Miri can execute, and it cannot load the `cdylib` the way the Dart VM
//! does. Those paths are covered by `abi_safety`, the sanitizers and the Dart tests.
//!
//! Nothing in this file reads a clock: the hub takes its time as an argument.

use fushi_twitch::chat::{
    ChatItem, DedupRing, EventHub, SyntheticGenerator, session_id, truncate_graphemes,
};
use fushi_twitch::eventsub::{FrameKind, parse_frame};
use fushi_twitch::filter::RequestFilter;
use fushi_twitch::hls::parse_playlist;
use fushi_twitch::lifecycle::{CLOSED, CLOSING, Lifecycle, OPEN};
use fushi_twitch::{Worker, ftw_call, ftw_cancel, ftw_close, ftw_free, ftw_poll_events};
use serde_json::{Value, json};
use std::ffi::{CStr, CString};

fn deletion(id: &str) -> ChatItem {
    ChatItem::Deletion {
        message_id: id.to_string(),
        user_id: None,
        login: None,
    }
}

fn types(events: &[Value]) -> Vec<&str> {
    events.iter().map(|e| e["type"].as_str().unwrap()).collect()
}

// ----------------------------------------------------------------------------- C strings

#[test]
fn c_strings_round_trip_through_the_library_allocator_symmetrically() {
    for text in ["", "ascii", "こんにちは", "emoji 👨‍👩‍👧‍👦", "a\u{301}"] {
        let raw = CString::new(text).unwrap().into_raw();
        // SAFETY: `raw` came from `CString::into_raw` just above and is freed exactly once.
        unsafe { ftw_free(raw) };
    }
    // SAFETY: freeing null is a documented no-op.
    unsafe { ftw_free(std::ptr::null_mut()) };
}

#[test]
fn null_arguments_answer_with_data_and_a_null_poll_without_touching_a_worker() {
    // SAFETY: null arguments are the documented recoverable misuse and are never read.
    let reply = unsafe { ftw_call(std::ptr::null(), std::ptr::null()) };
    assert!(!reply.is_null());
    // SAFETY: `reply` is a live, NUL-terminated string just returned by the library.
    let text = unsafe { CStr::from_ptr(reply) }
        .to_str()
        .unwrap()
        .to_owned();
    // SAFETY: `reply` came from the library and is freed exactly once.
    unsafe { ftw_free(reply) };
    let parsed: Value = serde_json::from_str(&text).unwrap();
    assert_eq!(parsed["error"], "invalid_request");

    // SAFETY: a null worker is the documented recoverable misuse and is never read.
    let poll = unsafe { ftw_poll_events(std::ptr::null(), 8) };
    assert!(
        poll.is_null(),
        "a poll has no error channel: null means stop"
    );
    // SAFETY: closing null is a documented no-op.
    unsafe { ftw_close(std::ptr::null_mut()) };
    ftw_cancel(u64::MAX, 1);
}

/// Handles are registry tokens, not addresses. A token that was never issued carries no
/// provenance (`without_provenance`), so any attempt to dereference it would be reported by Miri
/// under `-Zmiri-strict-provenance`; the library must answer with data and touch nothing.
#[test]
fn a_made_up_handle_without_provenance_is_answered_with_data_and_never_dereferenced() {
    let bogus_const = std::ptr::without_provenance::<Worker>(0xdead_beef);
    let bogus_mut = std::ptr::without_provenance_mut::<Worker>(0xdead_beef);
    let input = CString::new(r#"{"op":"init"}"#).unwrap();

    // SAFETY: the handle is only looked up in the registry, never dereferenced; `input` is a
    // live NUL-terminated string.
    let reply = unsafe { ftw_call(bogus_const, input.as_ptr()) };
    assert!(!reply.is_null());
    // SAFETY: `reply` is a live, NUL-terminated string just returned by the library.
    let text = unsafe { CStr::from_ptr(reply) }
        .to_str()
        .unwrap()
        .to_owned();
    // SAFETY: `reply` came from the library and is freed exactly once.
    unsafe { ftw_free(reply) };
    let parsed: Value = serde_json::from_str(&text).unwrap();
    assert_eq!(parsed["error"], "closed");

    // SAFETY: the handle is only looked up, never dereferenced.
    let poll = unsafe { ftw_poll_events(bogus_const, 8) };
    assert!(poll.is_null(), "an unknown worker polls as null");

    // SAFETY: the handle is only looked up, never dereferenced; closing it is a no-op, also
    // when repeated.
    unsafe { ftw_close(bogus_mut) };
    // SAFETY: as above.
    unsafe { ftw_close(bogus_mut) };
}

#[test]
fn invalid_utf8_in_a_valid_buffer_is_detected_by_the_boundary_check() {
    let bytes = CString::new(vec![b'{', 0xFF, 0xFE, b'}']).unwrap();
    assert!(std::str::from_utf8(bytes.as_bytes()).is_err());
    assert!(serde_json::from_slice::<Value>(bytes.as_bytes()).is_err());
}

// ------------------------------------------------------------------------------ lifecycle

#[test]
fn the_lifecycle_gate_moves_forward_and_guards_release_on_unwind() {
    let life = Lifecycle::new();
    assert_eq!(life.state(), OPEN);
    let call = life.enter_call().unwrap();
    let poll = life.enter_poll().unwrap();
    assert_eq!(life.in_flight(), 2);
    assert!(life.begin_close());
    assert!(life.enter_call().is_none() && life.enter_poll().is_none());
    assert_eq!(life.state(), CLOSING);
    assert_eq!(life.in_flight(), 2, "refused entries give their slot back");
    drop(call);
    drop(poll);
    life.finish_close();
    assert_eq!(life.state(), CLOSED);
    assert_eq!(life.in_flight(), 0);

    let life = Lifecycle::new();
    let unwound = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
        let _guard = life.enter_call().unwrap();
        panic!("simulated unwind");
    }));
    assert!(unwound.is_err());
    assert_eq!(life.in_flight(), 0);
}

// ----------------------------------------------------------------------------------- hub

#[test]
fn retained_overflow_latches_a_resync_that_later_saturation_cannot_evict() {
    let hub = EventHub::new(16, 4, 33);
    let g = hub.begin_session("abc");
    for n in 0..300 {
        hub.push_chat_item(g, &format!("d{n}"), deletion(&format!("x{n}")), 0);
    }
    let out = hub.poll(0, 64);
    assert_eq!(out.events[0]["type"], "resyncRequired");
    assert_eq!(out.events[0]["droppedRetained"], 296);
    assert_eq!(out.events[0]["replaySupported"], false);
    assert_eq!(
        types(&out.events)
            .iter()
            .filter(|t| **t == "resyncRequired")
            .count(),
        1
    );
    assert!(!out.metrics.resync_required);
    assert_eq!(out.metrics.dropped_retained, 296);
}

#[test]
fn the_closed_event_is_latched_out_of_band_and_arrives_after_the_queued_items() {
    let hub = EventHub::new(16, 2, 33);
    let g = hub.begin_session("abc");
    let mut generator = SyntheticGenerator::new(3);
    hub.push_message(g, "m1", generator.next_message(0), 0);
    for n in 0..20 {
        hub.push_session(g, &format!("state{n}"), None, 0);
    }
    hub.end_session(g, Some("fatal"), 1);
    // One event per poll: the terminal event must not overtake anything and must not be lost.
    let mut seen = Vec::new();
    for _ in 0..16 {
        let out = hub.poll(10, 1);
        seen.extend(out.events.iter().map(|e| {
            (
                e["type"].as_str().unwrap().to_string(),
                e["state"].as_str().map(str::to_string),
            )
        }));
        if !out.active {
            break;
        }
    }
    assert_eq!(seen.first().map(|e| e.0.as_str()), Some("resyncRequired"));
    let last = seen.last().unwrap();
    assert_eq!(
        (last.0.as_str(), last.1.as_deref()),
        ("session", Some("closed"))
    );
    assert_eq!(
        seen.iter()
            .filter(|e| e.1.as_deref() == Some("closed"))
            .count(),
        1
    );
}

#[test]
fn a_new_session_discards_latched_state_and_the_epoch_keeps_counting() {
    let hub = EventHub::new(16, 2, 33);
    let first = hub.begin_session("one");
    for n in 0..5 {
        hub.push_chat_item(first, &format!("a{n}"), deletion(&format!("a{n}")), 0);
    }
    hub.end_session(first, None, 1);
    let second = hub.begin_session("two");
    assert!(hub.poll(0, 8).events.is_empty());
    for n in 0..5 {
        hub.push_chat_item(second, &format!("b{n}"), deletion(&format!("b{n}")), 2);
    }
    let out = hub.poll(2, 8);
    assert_eq!(out.events[0]["epoch"], 2);
    assert_eq!(out.events[0]["sessionId"], session_id(second));
}

#[test]
fn the_dedup_ring_forgets_the_oldest_key_first() {
    let mut ring = DedupRing::new(3);
    for key in ["a", "b", "c"] {
        assert!(ring.insert(key));
    }
    assert!(!ring.insert("b"));
    assert!(ring.insert("d"));
    assert!(ring.insert("a"), "a was the oldest and has been forgotten");
    assert_eq!(ring.len(), 3);
    ring.clear();
    assert!(ring.is_empty());
}

// --------------------------------------------------------------------------------- parsers

#[test]
fn parsers_and_the_request_filter_handle_hostile_input_without_ub() {
    let welcome = json!({
        "metadata": {"message_id": "w-1", "message_type": "session_welcome"},
        "payload": {"session": {"id": "AQo", "keepalive_timeout_seconds": 10}}
    })
    .to_string();
    let frame = parse_frame(&welcome).unwrap();
    assert!(matches!(
        frame.kind,
        FrameKind::Welcome {
            keepalive_s: 10,
            ..
        }
    ));
    let deep = "[".repeat(400);
    for hostile in ["", "{", "[]", "{\"metadata\":5}", deep.as_str(), "\u{0}"] {
        assert!(parse_frame(hostile).is_err(), "{hostile:?}");
    }

    let playlist = "#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=8000000,RESOLUTION=1920x1080\nhttps://cdn.example/1080.m3u8\n";
    assert!(parse_playlist(playlist, None).is_ok());
    assert!(parse_playlist("garbage", None).is_err());

    let filter = RequestFilter::new();
    filter.configure(true, false, &["blocked.example".to_string()], &[]);
    let blocked = url::Url::parse("https://blocked.example/a").unwrap();
    assert!(!filter.evaluate(&blocked).allowed);
    let fine = url::Url::parse("https://fine.example/a").unwrap();
    assert!(filter.evaluate(&fine).allowed);
}

#[test]
fn grapheme_truncation_never_splits_a_perceived_character() {
    let family = "👨‍👩‍👧‍👦";
    let text = format!("a{family}b");
    let (cut, count, truncated) = truncate_graphemes(&text, 2);
    assert_eq!(cut, format!("a{family}"));
    assert_eq!(count, 2);
    assert!(truncated);
    let (whole, _, truncated) = truncate_graphemes("e\u{301}x", 5);
    assert_eq!(whole, "e\u{301}x");
    assert!(!truncated);
}
