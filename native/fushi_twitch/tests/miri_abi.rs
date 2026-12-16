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
//! ABI v2 (Milestone 1.5c) adds the `FTB1` binary codec, the allocation protocol of
//! `ftw_poll_events_bin` / `ftw_free_bin` (an exact-length `Box<[u8]>` handed out as a thin
//! pointer and rebuilt from the pointer and the length) and the doorbell gate, which posts
//! through a C function pointer from whichever thread made a change. Those are exercised here
//! too, except for the part that needs a live worker.
//!
//! What Miri does **not** cover, by construction: a live worker. `ftw_open` builds a tokio
//! multi-thread runtime (epoll, threads, timers) and `ftw_call` for real commands drives
//! sockets, none of which Miri can execute, and it cannot load the `cdylib` the way the Dart VM
//! does. Those paths are covered by `abi_safety`, the sanitizers and the Dart tests.
//!
//! Nothing in this file reads a clock: the hub takes its time as an argument.

use fushi_twitch::chat::{
    ChatItem, DedupRing, EventHub, HubEvent, SyntheticGenerator, TypedPollOutput, session_id,
    truncate_graphemes,
};
use fushi_twitch::codec::{self, PollAuthDelta};
use fushi_twitch::dart_port::DartCObject;
use fushi_twitch::eventsub::{FrameKind, parse_frame};
use fushi_twitch::filter::RequestFilter;
use fushi_twitch::hls::parse_playlist;
use fushi_twitch::lifecycle::{CLOSED, CLOSING, Lifecycle, OPEN};
use fushi_twitch::notifier::EventNotifier;
use fushi_twitch::{
    Worker, ftw_attach_port, ftw_call, ftw_cancel, ftw_close, ftw_free, ftw_free_bin,
    ftw_poll_events, ftw_poll_events_bin, ftw_rearm_events,
};
use serde_json::{Value, json};
use std::ffi::{CStr, CString};
use std::sync::Mutex;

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

// ------------------------------------------------- ABI v2: the binary lane and the doorbell

/// Every `(port, value)` the fake `Dart_PostCObject` accepted. Each test uses ports of its own.
static POSTED: Mutex<Vec<(i64, i64)>> = Mutex::new(Vec::new());

/// A stand-in for `Dart_PostCObject`: a negative port is a closed port (the post is refused),
/// any other port records the `int64` it was asked to post.
unsafe extern "C" fn fake_post(port: i64, message: *mut DartCObject) -> bool {
    if port < 0 {
        return false;
    }
    // SAFETY: the library passes a pointer to a live message that it owns for the whole call, as
    // `Dart_PostCObject` requires.
    let message = unsafe { &*message };
    let value = message.int64().unwrap_or(-1);
    POSTED
        .lock()
        .unwrap_or_else(|poisoned| poisoned.into_inner())
        .push((port, value));
    true
}

fn posts_to(port: i64) -> usize {
    POSTED
        .lock()
        .unwrap_or_else(|poisoned| poisoned.into_inner())
        .iter()
        .filter(|&&(posted_to, _)| posted_to == port)
        .count()
}

/// A poll with a chat batch (messages and a deletion) and a session event, drained at a time
/// when the batch window has long passed. Reads no clock.
fn rich_output() -> TypedPollOutput {
    let hub = EventHub::new(32, 64, 33);
    let g = hub.begin_session("abc");
    let mut generator = SyntheticGenerator::new(g);
    hub.push_message(g, "m1", generator.next_message(0), 0);
    hub.push_message(g, "m2", generator.next_message(0), 0);
    hub.push_chat_item(g, "d1", deletion("x1"), 0);
    hub.push_session(g, "reconnecting", Some("socket closed"), 0);
    let output = hub.poll_typed(1_000, 64);
    assert!(
        output
            .events
            .iter()
            .any(|event| matches!(event, HubEvent::ChatBatch { .. })),
        "the sample carries a chat batch"
    );
    assert!(
        output
            .events
            .iter()
            .any(|event| matches!(event, HubEvent::Session { .. })),
        "the sample carries a session event"
    );
    output
}

/// A poll that starts with a `resyncRequired`.
fn resync_output() -> TypedPollOutput {
    let hub = EventHub::new(16, 4, 33);
    let g = hub.begin_session("abc");
    for n in 0..9 {
        hub.push_chat_item(g, &format!("d{n}"), deletion(&format!("x{n}")), 0);
    }
    let output = hub.poll_typed(1_000, 64);
    assert!(matches!(
        output.events.first(),
        Some(HubEvent::ResyncRequired { .. })
    ));
    output
}

fn frame_of(output: &TypedPollOutput, auth: &PollAuthDelta) -> Vec<u8> {
    let mut frame = Vec::with_capacity(512);
    codec::encode_poll(output, auth, &mut frame);
    frame
}

#[test]
fn the_binary_lane_and_the_doorbell_answer_a_made_up_handle_with_data_and_touch_nothing() {
    let bogus = std::ptr::without_provenance::<Worker>(0xdead_beef);
    let mut len = u64::MAX;
    // SAFETY: the handle is only looked up, never dereferenced; `len` is a live, aligned,
    // writable `u64`.
    let frame = unsafe { ftw_poll_events_bin(bogus, 8, &mut len) };
    assert!(frame.is_null());
    assert_eq!(len, 0, "the length is reset before the lookup can fail");

    len = u64::MAX;
    // SAFETY: a null worker is the documented recoverable misuse and is never read; `len` is a
    // live, aligned, writable `u64`.
    let frame = unsafe { ftw_poll_events_bin(std::ptr::null(), 8, &mut len) };
    assert!(frame.is_null());
    assert_eq!(len, 0);

    // SAFETY: a null `out_len` is the documented, handled case; the handle is only looked up.
    let refused = unsafe { ftw_poll_events_bin(bogus, 8, std::ptr::null_mut()) };
    assert!(refused.is_null());

    for worker in [bogus, std::ptr::null()] {
        // SAFETY: the handle is only looked up, never dereferenced; `fake_post` has the contract
        // of `Dart_PostCObject`.
        let attached = unsafe { ftw_attach_port(worker, Some(fake_post), 5_001) };
        assert_eq!(attached, 0, "nothing to attach to");
        // SAFETY: the handle is only looked up, never dereferenced; a null `post` is a detach.
        let detached = unsafe { ftw_attach_port(worker, None, 0) };
        assert_eq!(detached, 0);
        // SAFETY: the handle is only looked up, never dereferenced.
        unsafe { ftw_rearm_events(worker) };
    }
    assert_eq!(posts_to(5_001), 0);

    // SAFETY: freeing null is a documented no-op whatever the length.
    unsafe { ftw_free_bin(std::ptr::null_mut(), 0) };
    // SAFETY: freeing null is a documented no-op whatever the length.
    unsafe { ftw_free_bin(std::ptr::null_mut(), 4_096) };
}

/// `ftw_poll_events_bin` needs a live worker, which Miri cannot run, but the allocation protocol
/// it follows does not: an exact-length `Box<[u8]>` leaves as a thin pointer plus a length and
/// comes back through `ftw_free_bin`. Miri checks that the deallocation matches the allocation.
#[test]
fn a_frame_boxed_the_way_the_library_does_it_is_released_by_ftw_free_bin_with_its_length() {
    let output = rich_output();
    let frame = frame_of(&output, &PollAuthDelta::Unchanged);
    let boxed = frame.into_boxed_slice();
    let len = boxed.len() as u64;
    let ptr = Box::into_raw(boxed).cast::<u8>();

    // A zero length is refused before the pointer is looked at: the buffer stays intact.
    // SAFETY: a zero length is refused before the pointer is looked at.
    unsafe { ftw_free_bin(ptr, 0) };
    // SAFETY: `ptr` is the live buffer of `len` bytes created above and nobody has freed it.
    let copy = unsafe { std::slice::from_raw_parts(ptr, len as usize) }.to_vec();
    assert_eq!(&copy[..4], b"FTB1");
    let (decoded, auth) = codec::decode_poll(&copy).expect("a valid frame");
    assert_eq!(decoded, output);
    assert_eq!(auth, PollAuthDelta::Unchanged);

    // SAFETY: `ptr` and `len` are those of the box created above, and it is freed exactly once.
    unsafe { ftw_free_bin(ptr, len) };
}

#[test]
fn ftb1_frames_round_trip_with_every_credential_delta() {
    for output in [rich_output(), resync_output()] {
        for auth in [
            PollAuthDelta::Unchanged,
            PollAuthDelta::Cleared,
            PollAuthDelta::Updated(json!({"v": 2, "login": "someone", "scopes": ["chat:read"]})),
        ] {
            let frame = frame_of(&output, &auth);
            let (decoded, echoed) = codec::decode_poll(&frame).expect("a valid frame");
            assert_eq!(decoded, output);
            assert_eq!(echoed, auth);
        }
    }
    let idle = frame_of(
        &EventHub::new(4, 4, 33).poll_typed(0, 8),
        &PollAuthDelta::Unchanged,
    );
    assert_eq!(idle.len(), codec::MIN_FRAME_BYTES);
}

#[test]
fn malformed_ftb1_frames_are_rejected_or_survived_without_ub() {
    let frame = frame_of(&resync_output(), &PollAuthDelta::Cleared);
    // Every strict prefix is a truncated frame.
    for cut in 0..frame.len() {
        assert!(
            codec::decode_poll(&frame[..cut]).is_err(),
            "a prefix of {cut} bytes was accepted"
        );
    }
    // Flipping any single byte may or may not still be a frame; it must never be undefined
    // behaviour, a panic or an allocation the frame cannot back.
    for at in 0..frame.len() {
        let mut corrupted = frame.clone();
        corrupted[at] ^= 0xFF;
        let _ = codec::decode_poll(&corrupted);
    }
    // A hostile event count is refused before anything is allocated for it.
    let mut hostile = frame_of(
        &EventHub::new(4, 4, 33).poll_typed(0, 8),
        &PollAuthDelta::Unchanged,
    );
    assert_eq!(hostile.len(), codec::MIN_FRAME_BYTES);
    let count_at = codec::MIN_FRAME_BYTES - 4;
    hostile[count_at..].copy_from_slice(&u32::MAX.to_le_bytes());
    let error = codec::decode_poll(&hostile).expect_err("a count the frame cannot hold");
    assert_eq!(error.0, "limit");
    // Trailing bytes after a complete frame are refused too.
    let mut trailing = frame.clone();
    trailing.push(0);
    assert!(codec::decode_poll(&trailing).is_err());
}

#[test]
fn the_wakeup_gate_posts_through_a_c_callback_once_per_burst_and_never_after_close() {
    let port = 5_101;
    let gate = EventNotifier::new();
    // Nothing happens without a port, and a missing post function is refused.
    gate.notify();
    assert!(!gate.attach_port(None, port));
    assert_eq!(posts_to(port), 0);

    assert!(gate.attach_port(Some(fake_post), port));
    // Two producers race on one doorbell: one post for the whole burst.
    std::thread::scope(|scope| {
        for _ in 0..2 {
            scope.spawn(|| {
                for _ in 0..8 {
                    gate.notify();
                }
            });
        }
    });
    assert_eq!(posts_to(port), 1);
    // The receiver drained everything: a rearm without leftovers is silent, the next change
    // rings, and a rearm that finds leftovers announces them itself.
    gate.rearm(|| false);
    assert_eq!(posts_to(port), 1);
    gate.notify();
    assert_eq!(posts_to(port), 2);
    gate.rearm(|| true);
    assert_eq!(posts_to(port), 3);

    // A refused post (the receive port is gone) is dropped and frees the doorbell again.
    assert!(gate.attach_port(Some(fake_post), -port));
    gate.notify();
    gate.notify();
    assert_eq!(posts_to(-port), 0);

    // Closing is final.
    assert!(gate.attach_port(Some(fake_post), port));
    gate.close();
    let posted = posts_to(port);
    gate.notify();
    gate.rearm(|| true);
    assert!(!gate.attach_port(Some(fake_post), port));
    assert_eq!(posts_to(port), posted);
}
