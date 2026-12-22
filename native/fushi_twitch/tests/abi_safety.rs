//! C ABI safety harness. Imports only the ten exported `ftw_*` symbols (plus the process-wide
//! audit counters and the audit-only commands when built with `--features ffi-audit`), and the
//! public `codec` / `dart_port` modules to read what the binary lane and the doorbell deliver.
//!
//! ABI v2 (Milestone 1.5c) adds the `DartPort` doorbell and the `FTB1` binary poll next to the
//! six v1 functions. The v1 half of this file is unchanged on purpose: it is the proof that a
//! caller that only knows ABI v1 keeps working against the v2 library.
//!
//! Fast tests run on every pull request. `stress_10k_lifecycle_iterations` is `#[ignore]` and
//! runs in the heavy validation workflow:
//!
//! ```text
//! cargo test --release --features ffi-audit --test abi_safety \
//!     stress_10k_lifecycle_iterations -- --ignored --nocapture
//! ```
//!
//! Everything pseudo-random is driven by `FUSHI_TWITCH_SEED` (decimal or `0x` hex, default
//! `0x5EED_CAFE_2026_0115`), which is printed once per run so a failure can be replayed.
//!
//! The audit counters are process-wide, so every test takes one lock and the leak assertions
//! compare a snapshot taken before and after the scenario.

use fushi_twitch::chat::TypedPollOutput;
use fushi_twitch::codec::{self, PollAuthDelta};
use fushi_twitch::dart_port::{DartCObject, PostCObjectFn};
use fushi_twitch::{
    Worker, ftw_attach_port, ftw_call, ftw_cancel, ftw_close, ftw_free, ftw_free_bin, ftw_open,
    ftw_poll_events, ftw_poll_events_bin, ftw_rearm_events,
};
use serde_json::{Value, json};
use std::ffi::{CStr, CString, c_char};
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Mutex, MutexGuard, Once};
use std::time::{Duration, Instant};

const DEFAULT_SEED: u64 = 0x5EED_CAFE_2026_0115;
const MAX_REQUEST_BYTES: usize = 8 * 1024 * 1024;
const MASTER: &str = "#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=8000000,RESOLUTION=1920x1080,CODECS=\"avc1.64002A,mp4a.40.2\",VIDEO=\"chunked\",FRAME-RATE=60.000\nhttps://cdn.example/1080.m3u8\n";

static SERIAL: Mutex<()> = Mutex::new(());
static LOG_SEED: Once = Once::new();

fn seed() -> u64 {
    std::env::var("FUSHI_TWITCH_SEED")
        .ok()
        .and_then(|raw| {
            let raw = raw.trim().replace('_', "");
            match raw.strip_prefix("0x").or_else(|| raw.strip_prefix("0X")) {
                Some(hex) => u64::from_str_radix(hex, 16).ok(),
                None => raw.parse().ok(),
            }
        })
        .unwrap_or(DEFAULT_SEED)
}

fn serial() -> MutexGuard<'static, ()> {
    let guard = SERIAL
        .lock()
        .unwrap_or_else(|poisoned| poisoned.into_inner());
    LOG_SEED.call_once(|| eprintln!("FUSHI_TWITCH_SEED=0x{:016x}", seed()));
    guard
}

/// splitmix64: tiny, deterministic and good enough to pick scenarios.
struct Rng(u64);

impl Rng {
    fn next_u64(&mut self) -> u64 {
        self.0 = self.0.wrapping_add(0x9E37_79B9_7F4A_7C15);
        let mut z = self.0;
        z = (z ^ (z >> 30)).wrapping_mul(0xBF58_476D_1CE4_E5B9);
        z = (z ^ (z >> 27)).wrapping_mul(0x94D0_49BB_1331_11EB);
        z ^ (z >> 31)
    }

    fn below(&mut self, bound: u64) -> u64 {
        self.next_u64() % bound
    }
}

/// Owns one worker handle. A handle is an opaque registry token, never an address, so closing
/// it twice, closing it while other threads are inside, or building one from an arbitrary
/// integer are all defined: `Drop` closes it once more, which is a no-op when a test already did.
struct Handle(*mut Worker);

// SAFETY: a handle is an integer token without provenance that no entry point dereferences, and
// the ABI allows every function to be called from any thread at any time.
unsafe impl Send for Handle {}
// SAFETY: see the `Send` impl; every entry point resolves the token through the library's
// registry and synchronizes inside.
unsafe impl Sync for Handle {}

/// A token nobody ever issued: no provenance, address `0xdead_beef`. Under Miri's strict
/// provenance a dereference of it would be reported.
fn made_up_handle() -> *mut Worker {
    std::ptr::without_provenance_mut::<Worker>(0xdead_beef)
}

fn take_json(output: *mut c_char) -> Value {
    assert!(!output.is_null(), "the library answered null");
    // SAFETY: `output` is non-null and was just returned by the library: a live, NUL-terminated
    // string that nobody has freed.
    let text = unsafe { CStr::from_ptr(output) };
    let parsed = serde_json::from_str(text.to_str().expect("replies are UTF-8")).expect("JSON");
    // SAFETY: `output` came from the library, `text` is no longer used, and it is freed once.
    unsafe { ftw_free(output) };
    parsed
}

// ------------------------------------------------------------ the ABI v2 binary lane and doorbell

/// Every `(port, value)` the fake `Dart_PostCObject` accepted, in order. Each test uses ports
/// of its own, so one shared log is enough.
static POSTED: Mutex<Vec<(i64, i64)>> = Mutex::new(Vec::new());

/// A stand-in for `Dart_PostCObject`: a negative port is a port that was closed (the post is
/// refused and nothing is recorded); any other port records the `int64` it was asked to post.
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

/// How many doorbell messages the fake accepted for `port`.
fn posts_to(port: i64) -> usize {
    POSTED
        .lock()
        .unwrap_or_else(|poisoned| poisoned.into_inner())
        .iter()
        .filter(|&&(posted_to, _)| posted_to == port)
        .count()
}

/// `ftw_attach_port`: `1` when the port is attached, `0` otherwise (a detach, a null `post`, a
/// zero `port`, or a worker that is null, closing, closed or never opened).
fn attach_port(worker: *const Worker, post: Option<PostCObjectFn>, port: i64) -> u32 {
    // SAFETY: `worker` is a registry token (or a made-up value) that is only looked up, and
    // `post`, when present, is `fake_post`, which has the contract of `Dart_PostCObject`.
    unsafe { ftw_attach_port(worker, post, port) }
}

fn rearm_events(worker: *const Worker) {
    // SAFETY: `worker` is a registry token (or a made-up value) that is only looked up.
    unsafe { ftw_rearm_events(worker) };
}

/// Copies a binary frame returned by the library out and releases it with the length that came
/// with it.
fn take_bin(frame: *mut u8, len: u64) -> Vec<u8> {
    assert!(!frame.is_null(), "the library answered null");
    let size = usize::try_from(len).expect("the length fits the address space");
    // SAFETY: `frame` is non-null and was just returned by `ftw_poll_events_bin` as a live
    // buffer of exactly `len` bytes that nobody has freed.
    let copy = unsafe { std::slice::from_raw_parts(frame, size) }.to_vec();
    // SAFETY: `frame` and `len` are exactly what the library returned, and it is freed once.
    unsafe { ftw_free_bin(frame, len) };
    copy
}

impl Handle {
    fn open() -> Self {
        let worker = ftw_open();
        assert!(!worker.is_null(), "ftw_open returned null");
        Self(worker)
    }

    fn call(&self, request: Value) -> Value {
        self.call_bytes(request.to_string().into_bytes())
    }

    fn call_bytes(&self, bytes: Vec<u8>) -> Value {
        let input = CString::new(bytes).expect("no interior NUL");
        // SAFETY: the handle is only looked up, never dereferenced; `input` is NUL-terminated
        // and outlives the call.
        let output = unsafe { ftw_call(self.0, input.as_ptr()) };
        take_json(output)
    }

    fn poll(&self, max: u32) -> Value {
        self.poll_opt(max).expect("the poll answered null")
    }

    /// A poll that may answer null: a closed, closing or unknown worker.
    fn poll_opt(&self, max: u32) -> Option<Value> {
        // SAFETY: the handle is only looked up, never dereferenced.
        let output = unsafe { ftw_poll_events(self.0, max) };
        if output.is_null() {
            return None;
        }
        Some(take_json(output))
    }

    /// One `ftw_poll_events_bin`, copied out and released. `None` is the null answer of a
    /// closing, closed or unknown worker, which must come with a zero length.
    fn poll_bin_opt(&self, max: u32) -> Option<Vec<u8>> {
        let mut len = u64::MAX;
        // SAFETY: the handle is only looked up, never dereferenced; `len` is a live, aligned,
        // writable `u64` for the duration of the call.
        let frame = unsafe { ftw_poll_events_bin(self.0, max, &mut len) };
        if frame.is_null() {
            assert_eq!(len, 0, "a null answer reports a zero length");
            return None;
        }
        Some(take_bin(frame, len))
    }

    fn poll_bin(&self, max: u32) -> Vec<u8> {
        self.poll_bin_opt(max)
            .expect("the binary poll answered null")
    }

    /// A binary poll decoded by the production codec: whatever the core emits must be a frame
    /// its own decoder accepts.
    fn poll_decoded(&self, max: u32) -> (TypedPollOutput, PollAuthDelta) {
        codec::decode_poll(&self.poll_bin(max)).expect("the core emits valid frames")
    }

    fn attach_port(&self, post: Option<PostCObjectFn>, port: i64) -> u32 {
        attach_port(self.0, post, port)
    }

    fn rearm_events(&self) {
        rearm_events(self.0);
    }

    /// Closes the worker now; the later `Drop` close is a no-op.
    fn close(&self) {
        // SAFETY: the handle is only looked up, never dereferenced; closing is idempotent.
        unsafe { ftw_close(self.0) };
    }

    fn id(&self) -> u64 {
        self.call(json!({"op": "init"}))["data"]["id"]
            .as_u64()
            .expect("init returns the worker id")
    }
}

impl Drop for Handle {
    fn drop(&mut self) {
        self.close();
    }
}

// ---------------------------------------------------------------------------- audit counters

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
#[cfg_attr(not(feature = "ffi-audit"), allow(dead_code))]
struct Audit {
    live_workers: u64,
    live_cstrings: u64,
    unclean_drops: u64,
    total_opens: u64,
    total_closes: u64,
    registered_handles: u64,
    draining_workers: u64,
    runtimes_requested: u64,
    runtimes_completed: u64,
    runtimes_unconfirmed: u64,
    live_bin_buffers: u64,
}

#[cfg(feature = "ffi-audit")]
fn snapshot() -> Option<Audit> {
    let probe = Handle::open();
    let stats = probe.call(json!({"op": "__audit_stats"}));
    let field = |key: &str| {
        stats["data"][key]
            .as_u64()
            .unwrap_or_else(|| panic!("missing audit field {key}: {stats}"))
    };
    Some(Audit {
        // The probe itself is alive while it reads the counters.
        live_workers: field("liveWorkers").saturating_sub(1),
        live_cstrings: field("liveCstrings"),
        unclean_drops: field("uncleanDrops"),
        total_opens: field("totalOpens").saturating_sub(1),
        total_closes: field("totalCloses"),
        // The probe is registered while it reads, exactly like it is counted as live.
        registered_handles: field("registeredHandles").saturating_sub(1),
        draining_workers: field("drainingWorkers"),
        runtimes_requested: field("totalRuntimeShutdownRequested"),
        runtimes_completed: field("totalRuntimeShutdownCompleted"),
        runtimes_unconfirmed: field("totalRuntimeShutdownUnconfirmed"),
        live_bin_buffers: field("liveBinBuffers"),
    })
}

#[cfg(not(feature = "ffi-audit"))]
fn snapshot() -> Option<Audit> {
    None
}

/// Runs `scenario` alone in the process and proves it left no worker, no string and no unclean
/// drop behind (when the audit counters exist).
fn audited<T>(label: &str, scenario: impl FnOnce() -> T) -> T {
    let _lock = serial();
    let before = snapshot();
    let output = scenario();
    if let (Some(before), Some(after)) = (before, snapshot()) {
        assert_eq!(
            after.live_workers, before.live_workers,
            "{label}: workers leaked"
        );
        assert_eq!(
            after.live_cstrings, before.live_cstrings,
            "{label}: strings leaked"
        );
        assert_eq!(
            after.unclean_drops, before.unclean_drops,
            "{label}: an unclean drop happened"
        );
        assert_eq!(
            after.total_opens - before.total_opens,
            after.total_closes - before.total_closes,
            "{label}: opens and closes differ"
        );
        assert_eq!(
            after.registered_handles, before.registered_handles,
            "{label}: a handle is still registered"
        );
        assert_eq!(
            after.draining_workers, before.draining_workers,
            "{label}: a worker left the registry but is still draining"
        );
        assert_eq!(
            after.live_bin_buffers, before.live_bin_buffers,
            "{label}: a binary frame was never freed"
        );
        assert_eq!(
            after.runtimes_unconfirmed, before.runtimes_unconfirmed,
            "{label}: a runtime shutdown could not be confirmed"
        );
        // Every requested shutdown has exactly one outcome (a runtime is only ever "gone" when
        // it was waited for and all its threads stopped).
        assert_eq!(
            after.runtimes_requested - before.runtimes_requested,
            (after.runtimes_completed - before.runtimes_completed)
                + (after.runtimes_unconfirmed - before.runtimes_unconfirmed),
            "{label}: a requested runtime shutdown has no outcome"
        );
    }
    output
}

// ------------------------------------------------------------------------------ fast tests

#[test]
fn null_arguments_return_data_and_the_asymmetry_is_documented_behaviour() {
    audited("null arguments", || {
        let worker = Handle::open();
        // A null worker or a null input still yields a heap-allocated envelope to free.
        // SAFETY: null arguments are the documented recoverable misuse and are never read.
        let reply = unsafe { ftw_call(std::ptr::null(), c"{}".as_ptr()) };
        assert_eq!(take_json(reply)["error"], "invalid_request");
        // SAFETY: the handle is live and a null `input` is the documented recoverable misuse.
        let reply = unsafe { ftw_call(worker.0, std::ptr::null()) };
        assert_eq!(take_json(reply)["error"], "invalid_request");
        // SAFETY: both pointers are null, which is the documented recoverable misuse.
        let reply = unsafe { ftw_call(std::ptr::null(), std::ptr::null()) };
        assert_eq!(take_json(reply)["error"], "invalid_request");
        // A poll has no error channel: null worker means a null result, and freeing null is a
        // no-op, so the caller can release unconditionally.
        // SAFETY: a null worker is the documented recoverable misuse and is never read.
        let poll = unsafe { ftw_poll_events(std::ptr::null(), 8) };
        assert!(poll.is_null());
        // SAFETY: freeing and closing null are documented no-ops.
        unsafe { ftw_free(poll) };
        // SAFETY: as above.
        unsafe { ftw_free(std::ptr::null_mut()) };
        // SAFETY: as above.
        unsafe { ftw_close(std::ptr::null_mut()) };
        // `ftw_cancel` may name any id, live or not.
        ftw_cancel(u64::MAX, 7);
        ftw_cancel(0, 0);
        assert_eq!(worker.call(json!({"op": "init"}))["data"]["abi"], 2);
    });
}

#[test]
fn closed_repeated_and_made_up_handles_are_answered_with_data_and_leave_nothing_behind() {
    audited("stale handles", || {
        let worker = Handle::open();
        assert_eq!(worker.call(json!({"op": "init"}))["data"]["abi"], 2);
        worker.close();
        // A closed handle: calls answer `closed`, polls answer null, closing again is a no-op,
        // also when several threads do it at once.
        assert_eq!(worker.call(json!({"op": "init"}))["error"], "closed");
        assert!(worker.poll_opt(8).is_none());
        worker.close();
        std::thread::scope(|scope| {
            for _ in 0..4 {
                scope.spawn(|| worker.close());
            }
        });
        assert_eq!(worker.call(json!({"op": "init"}))["error"], "closed");
        // A token that was never issued is treated the same way.
        let bogus = Handle(made_up_handle());
        assert_eq!(bogus.call(json!({"op": "init"}))["error"], "closed");
        assert!(bogus.poll_opt(8).is_none());
        bogus.close();
        // Live workers are untouched by all of the above.
        let other = Handle::open();
        assert_eq!(other.call(json!({"op": "init"}))["data"]["abi"], 2);
    });
}

#[test]
fn a_handle_is_a_plain_token_that_can_be_rebuilt_from_its_integer_value() {
    // The Dart crash reaper relies on this: it closes a worker that a dead isolate left behind
    // using only the integer it recorded.
    audited("rebuilt token", || {
        let worker = Handle::open();
        let rebuilt = Handle(std::ptr::without_provenance_mut::<Worker>(worker.0.addr()));
        assert_eq!(rebuilt.call(json!({"op": "init"}))["data"]["abi"], 2);
        rebuilt.close();
        assert_eq!(worker.call(json!({"op": "init"}))["error"], "closed");
        assert!(worker.poll_opt(8).is_none());
        // The second close, from the original owner, is harmless.
        worker.close();
    });
}

#[test]
fn closing_while_calls_and_polls_are_still_running_is_safe_and_leaks_nothing() {
    audited("close vs active operations", || {
        let worker = Handle::open();
        let calls = AtomicU64::new(0);
        let polls = AtomicU64::new(0);
        let refused = AtomicU64::new(0);
        std::thread::scope(|scope| {
            for _ in 0..3 {
                scope.spawn(|| {
                    let started = Instant::now();
                    loop {
                        assert!(started.elapsed() < Duration::from_secs(30), "never refused");
                        let reply = worker.call(json!({"op": "filter_stats"}));
                        if reply["error"] == "closed" {
                            refused.fetch_add(1, Ordering::SeqCst);
                            break;
                        }
                        assert!(reply["data"].is_object(), "{reply}");
                        calls.fetch_add(1, Ordering::SeqCst);
                    }
                });
                scope.spawn(|| {
                    let started = Instant::now();
                    loop {
                        assert!(started.elapsed() < Duration::from_secs(30), "never refused");
                        match worker.poll_opt(16) {
                            Some(out) => {
                                assert!(out["events"].is_array(), "{out}");
                                polls.fetch_add(1, Ordering::SeqCst);
                            }
                            None => {
                                refused.fetch_add(1, Ordering::SeqCst);
                                break;
                            }
                        }
                    }
                });
            }
            // Close only once calls and polls are demonstrably running, and do not stop them
            // first: this is the race the handle registry exists for.
            let waited = Instant::now();
            while calls.load(Ordering::SeqCst) == 0 || polls.load(Ordering::SeqCst) == 0 {
                assert!(waited.elapsed() < Duration::from_secs(30), "no activity");
                std::thread::yield_now();
            }
            std::thread::sleep(Duration::from_millis(20));
            worker.close();
        });
        assert_eq!(
            refused.load(Ordering::SeqCst),
            6,
            "every thread saw the close"
        );
        assert_eq!(worker.call(json!({"op": "init"}))["error"], "closed");
    });
}

#[test]
fn closing_with_a_cancellable_read_in_flight_wakes_it_and_tears_down_cleanly() {
    audited("close vs in-flight read", || {
        // The listener accepts connections into its backlog and never answers.
        let listener = std::net::TcpListener::bind("127.0.0.1:0").expect("bind");
        let url = format!(
            "http://127.0.0.1:{}/slow.m3u8",
            listener.local_addr().unwrap().port()
        );
        let worker = Handle::open();
        let configured = worker
            .call(json!({"op": "configure", "clientId": "abc123", "allowLocalOverrides": true}));
        assert!(configured["data"].is_object(), "{configured}");
        let started = AtomicBool::new(false);
        let begun = Instant::now();
        let outcome = std::thread::scope(|scope| {
            let reader = scope.spawn(|| {
                started.store(true, Ordering::SeqCst);
                worker.call(json!({"op": "hls_fetch", "url": url, "generation": 0}))
            });
            while !started.load(Ordering::SeqCst) {
                std::thread::yield_now();
            }
            std::thread::sleep(Duration::from_millis(150));
            // The read is still running: the close wakes it and waits for it to leave.
            worker.close();
            reader.join().unwrap()
        });
        assert!(
            ["cancelled", "closed", "timeout", "network"]
                .contains(&outcome["error"].as_str().unwrap_or("")),
            "{outcome}"
        );
        assert!(begun.elapsed() < Duration::from_secs(15));
        drop(listener);
    });
}

#[test]
fn malformed_buffers_behind_valid_pointers_are_recoverable() {
    audited("malformed buffers", || {
        let worker = Handle::open();
        let cases: Vec<(&str, Vec<u8>, &str)> = vec![
            ("empty", Vec::new(), "invalid_request"),
            ("not json", b"not json at all".to_vec(), "invalid_request"),
            (
                "invalid utf-8",
                vec![b'{', 0xFF, 0xFE, b'}'],
                "invalid_request",
            ),
            (
                "invalid utf-8 inside a string",
                b"{\"op\":\"\xFF\xC0\"}".to_vec(),
                "invalid_request",
            ),
            ("truncated", b"{\"op\":\"init\"".to_vec(), "invalid_request"),
            ("json but no object", b"[1,2,3]".to_vec(), "command"),
            ("json null", b"null".to_vec(), "command"),
            ("op is not a string", br#"{"op": 5}"#.to_vec(), "command"),
            ("unknown op", br#"{"op": "nope"}"#.to_vec(), "command"),
            (
                "recursion bomb",
                "[".repeat(200_000).into_bytes(),
                "invalid_request",
            ),
        ];
        for (name, bytes, expected) in cases {
            let reply = worker.call_bytes(bytes);
            assert_eq!(reply["error"], expected, "{name}: {reply}");
        }
        // The worker is still healthy afterwards.
        assert_eq!(worker.call(json!({"op": "init"}))["data"]["abi"], 2);
    });
}

#[test]
fn requests_over_eight_mebibytes_are_rejected_at_the_boundary() {
    audited("size limit", || {
        let worker = Handle::open();
        let head = br#"{"op":"filter_stats","pad":""#;
        let tail = br#""}"#;
        let exact = MAX_REQUEST_BYTES - head.len() - tail.len();
        let build = |pad: usize| {
            let mut bytes = head.to_vec();
            bytes.extend(std::iter::repeat_n(b'x', pad));
            bytes.extend_from_slice(tail);
            bytes
        };
        let at_the_limit = worker.call_bytes(build(exact));
        assert!(
            at_the_limit["data"].is_object(),
            "a request of exactly 8 MiB is accepted"
        );
        let over = worker.call_bytes(build(exact + 1));
        assert_eq!(over["error"], "size");
        assert_eq!(worker.call(json!({"op": "init"}))["data"]["abi"], 2);
    });
}

#[test]
fn open_close_reopen_cycles_leave_nothing_behind() {
    audited("reopen", || {
        let mut previous = 0;
        for _ in 0..25 {
            let worker = Handle::open();
            let id = worker.id();
            assert!(id > previous, "worker ids only grow ({previous} -> {id})");
            previous = id;
            assert_eq!(
                worker.call(json!({"op": "filter_stats"}))["data"]["enabled"],
                false
            );
            assert!(worker.poll(8)["events"].is_array());
        }
    });
}

#[test]
fn a_stale_cancel_never_touches_a_later_worker() {
    audited("late cancel", || {
        let first = Handle::open();
        let first_id = first.id();
        drop(first);
        let second = Handle::open();
        ftw_cancel(first_id, 99);
        let reply = second.call(json!({"op": "current_user", "generation": 0}));
        assert_eq!(
            reply["error"], "not_configured",
            "the read was admitted, not cancelled: {reply}"
        );
    });
}

#[test]
fn open_call_cancel_close_is_deterministic() {
    audited("call and cancel", || {
        let worker = Handle::open();
        let id = worker.id();
        let admitted = worker.call(json!({"op": "current_user", "generation": 0}));
        assert_eq!(admitted["error"], "not_configured");
        ftw_cancel(id, 5);
        let stale = worker.call(json!({"op": "current_user", "generation": 0}));
        assert_eq!(stale["error"], "cancelled", "generation 0 is stale now");
        let fresh = worker.call(json!({"op": "current_user", "generation": 5}));
        assert_eq!(fresh["error"], "not_configured", "generation 5 is current");
        // Writes are never cancelled, whatever generation they carry.
        assert_eq!(
            worker.call(json!({"op": "filter_stats", "generation": 0}))["data"]["enabled"],
            false
        );
        let parsed = worker.call(json!({"op": "hls_parse", "text": MASTER}));
        assert_eq!(parsed["data"]["kind"], "master");
    });
}

#[test]
fn polling_cancelling_and_calling_from_threads_then_closing_is_clean() {
    audited("threads", || {
        let worker = Handle::open();
        let id = worker.id();
        let stop = AtomicBool::new(false);
        let polls = AtomicU64::new(0);
        let calls = AtomicU64::new(0);
        std::thread::scope(|scope| {
            for _ in 0..2 {
                scope.spawn(|| {
                    while !stop.load(Ordering::SeqCst) {
                        assert!(worker.poll(16)["events"].is_array());
                        polls.fetch_add(1, Ordering::SeqCst);
                    }
                });
            }
            scope.spawn(|| {
                let mut generation = 0;
                while !stop.load(Ordering::SeqCst) {
                    generation += 1;
                    ftw_cancel(id, generation);
                    std::thread::yield_now();
                }
            });
            scope.spawn(|| {
                while !stop.load(Ordering::SeqCst) {
                    let reply = worker.call(json!({"op": "filter_stats"}));
                    assert!(reply["data"].is_object(), "{reply}");
                    calls.fetch_add(1, Ordering::SeqCst);
                }
            });
            std::thread::sleep(Duration::from_millis(300));
            stop.store(true, Ordering::SeqCst);
        });
        assert!(polls.load(Ordering::SeqCst) > 0 && calls.load(Ordering::SeqCst) > 0);
        // Every thread is joined: closing is allowed now.
    });
}

#[test]
fn cancelling_a_stuck_read_from_another_thread_ends_it_and_the_worker_closes_cleanly() {
    audited("cancel a stuck read", || {
        // The listener accepts connections into its backlog and never answers.
        let listener = std::net::TcpListener::bind("127.0.0.1:0").expect("bind");
        let url = format!(
            "http://127.0.0.1:{}/slow.m3u8",
            listener.local_addr().unwrap().port()
        );
        let worker = Handle::open();
        let id = worker.id();
        let configured = worker
            .call(json!({"op": "configure", "clientId": "abc123", "allowLocalOverrides": true}));
        assert!(configured["data"].is_object(), "{configured}");
        let started = AtomicBool::new(false);
        let begun = Instant::now();
        let outcome = std::thread::scope(|scope| {
            let reader = scope.spawn(|| {
                started.store(true, Ordering::SeqCst);
                worker.call(json!({"op": "hls_fetch", "url": url, "generation": 0}))
            });
            while !started.load(Ordering::SeqCst) {
                std::thread::yield_now();
            }
            std::thread::sleep(Duration::from_millis(150));
            ftw_cancel(id, 1);
            reader.join().unwrap()
        });
        assert!(
            ["cancelled", "timeout", "network"].contains(&outcome["error"].as_str().unwrap_or("")),
            "{outcome}"
        );
        assert!(begun.elapsed() < Duration::from_secs(15));
        // The reader has returned, so closing is allowed; the unit tests in lib.rs cover a
        // close that overlaps an admitted read.
        drop(worker);
        drop(listener);
    });
}

#[test]
fn channel_arguments_are_validated_before_any_network_and_leave_no_session() {
    audited("channel validation", || {
        let worker = Handle::open();
        for bad in ["", "   ", "a/b", "x?y=1"] {
            let reply = worker.call(json!({"op": "chat_join", "channel": bad}));
            assert_eq!(reply["error"], "invalid_channel", "{bad:?}: {reply}");
        }
        assert_eq!(
            worker.call(json!({"op": "chat_join"}))["error"],
            "invalid_request"
        );
        // A valid name without a signed-in user is refused before any socket opens.
        let reply = worker.call(json!({"op": "chat_join", "channel": "someone"}));
        assert!(reply["error"].is_string(), "{reply}");
        let poll = worker.poll(8);
        assert_eq!(poll["active"], false, "no session was started");
        assert_eq!(poll["events"].as_array().map(Vec::len), Some(0));
        assert_eq!(
            worker.call(json!({"op": "chat_leave"}))["data"]["left"],
            false
        );
    });
}

// ------------------------------------------------- ABI v2: the binary lane and the doorbell

#[test]
fn the_v2_library_still_answers_a_caller_that_only_knows_abi_v1() {
    audited("v1 caller", || {
        let worker = Handle::open();
        let init = worker.call(json!({"op": "init"}));
        assert_eq!(init["data"]["abi"], 2);
        // The new fields are additive: a v1 caller reads `abi` and nothing else.
        assert_eq!(
            init["data"]["capabilities"],
            json!(["json_poll", "dart_port_v1", "ftb1_v1"])
        );
        assert_eq!(init["data"]["ftb1Version"], 1);
        // The JSON lane keeps its v1 shape, with no port attached and nothing rearmed.
        let poll = worker.poll(8);
        assert!(poll["events"].is_array(), "{poll}");
        assert!(poll["metrics"].is_object(), "{poll}");
        assert!(poll["nextPollMs"].is_u64(), "{poll}");
        assert!(poll["active"].is_boolean(), "{poll}");
        worker.call(json!({"op": "configure", "clientId": "testclient123"}));
        let restored = worker.call(json!({"op": "restore", "record": {"v": 9}}));
        assert!(restored["data"].is_object(), "{restored}");
    });
}

#[test]
fn the_binary_lane_answers_misuse_with_data_and_leaves_nothing_behind() {
    audited("binary lane misuse", || {
        let worker = Handle::open();
        // A null worker, a made-up token and a closed one: null, with the length reset to zero.
        let mut len = u64::MAX;
        // SAFETY: a null worker is the documented recoverable misuse and is never read; `len`
        // is a live, aligned, writable `u64`.
        let frame = unsafe { ftw_poll_events_bin(std::ptr::null(), 8, &mut len) };
        assert!(frame.is_null());
        assert_eq!(len, 0, "the length is reset before anything can fail");
        let bogus = Handle(made_up_handle());
        assert!(bogus.poll_bin_opt(8).is_none());
        let gone = Handle::open();
        gone.close();
        assert!(gone.poll_bin_opt(8).is_none());
        // A null `out_len` is answered with null and written through never.
        // SAFETY: a null `out_len` is the documented, handled case; the handle is only looked up.
        let refused = unsafe { ftw_poll_events_bin(worker.0, 8, std::ptr::null_mut()) };
        assert!(refused.is_null());

        // Freeing null does nothing whatever the length.
        // SAFETY: freeing null is a documented no-op.
        unsafe { ftw_free_bin(std::ptr::null_mut(), 0) };
        // SAFETY: freeing null is a documented no-op.
        unsafe { ftw_free_bin(std::ptr::null_mut(), 128) };
        // A zero length is refused before the pointer is looked at: the buffer stays intact and
        // is then released with its real length.
        let mut real_len = 0u64;
        // SAFETY: the handle is only looked up; `real_len` is a live, aligned, writable `u64`.
        let real = unsafe { ftw_poll_events_bin(worker.0, 8, &mut real_len) };
        assert!(!real.is_null() && real_len >= codec::MIN_FRAME_BYTES as u64);
        // SAFETY: a zero length is refused before the pointer is looked at.
        unsafe { ftw_free_bin(real, 0) };
        // SAFETY: `real` is still the live buffer of `real_len` bytes the library returned.
        let magic = unsafe { std::slice::from_raw_parts(real, 4) }.to_vec();
        assert_eq!(magic, b"FTB1");
        // SAFETY: `real` and `real_len` are what the library returned, and it is freed once.
        unsafe { ftw_free_bin(real, real_len) };

        // The doorbell entry points treat the same stand-ins as no-ops, never as errors.
        for target in [std::ptr::null(), made_up_handle().cast_const()] {
            assert_eq!(attach_port(target, Some(fake_post), 9_500), 0);
            assert_eq!(attach_port(target, None, 0), 0);
            rearm_events(target);
        }
        gone.close();
        assert_eq!(attach_port(gone.0, Some(fake_post), 9_500), 0);
        rearm_events(gone.0);
        assert_eq!(
            posts_to(9_500),
            0,
            "nothing was attached, nothing was posted"
        );
        // The worker the misuse was aimed at is untouched.
        assert!(worker.poll_decoded(8).0.events.is_empty());
    });
}

#[test]
fn an_idle_binary_poll_is_the_smallest_valid_frame_and_agrees_with_the_json_lane() {
    audited("idle binary frame", || {
        let worker = Handle::open();
        let frame = worker.poll_bin(8);
        assert_eq!(frame.len(), codec::MIN_FRAME_BYTES);
        assert_eq!(&frame[..4], b"FTB1");
        let (binary, auth) = codec::decode_poll(&frame).expect("a valid frame");
        assert!(binary.events.is_empty());
        assert!(!binary.active);
        assert_eq!(auth, PollAuthDelta::Unchanged);
        let json = worker.poll(8);
        assert_eq!(json["active"], binary.active);
        assert_eq!(json["events"].as_array().map(Vec::len), Some(0));
        assert_eq!(
            json["metrics"],
            serde_json::to_value(&binary.metrics).expect("metrics serialize")
        );
    });
}

#[test]
fn the_doorbell_follows_attach_rearm_detach_and_close_and_stays_silent_afterwards() {
    audited("doorbell lifecycle", || {
        let port = 9_501;
        let worker = Handle::open();
        worker.call(json!({"op": "configure", "clientId": "testclient123"}));
        // `restore` of an unusable record clears the credentials: a credential change. Without a
        // port nothing is posted.
        worker.call(json!({"op": "restore", "record": {"v": 9}}));
        assert_eq!(posts_to(port), 0);
        assert_eq!(attach_port(worker.0, Some(fake_post), port), 1);
        // Attaching announces nothing by itself, and neither does a rearm with nothing pending
        // (the envelope of the call above already consumed the change).
        rearm_events(worker.0);
        assert_eq!(posts_to(port), 0);

        // A change rings the doorbell once, and further changes coalesce until it is rearmed.
        worker.call(json!({"op": "restore", "record": {"v": 9}}));
        assert_eq!(posts_to(port), 1);
        worker.call(json!({"op": "restore", "record": {"v": 9}}));
        assert_eq!(posts_to(port), 1, "coalesced while unacknowledged");
        rearm_events(worker.0);
        assert_eq!(posts_to(port), 1, "nothing is left, so the rearm is silent");
        worker.call(json!({"op": "restore", "record": {"v": 9}}));
        assert_eq!(posts_to(port), 2, "rings again after the rearm");

        // A detach stops the doorbell; a null post or a zero port is the same detach.
        assert_eq!(attach_port(worker.0, None, 0), 0);
        worker.call(json!({"op": "restore", "record": {"v": 9}}));
        assert_eq!(posts_to(port), 2, "no post after a detach");
        assert_eq!(attach_port(worker.0, Some(fake_post), 0), 0);
        // Attaching again starts over.
        assert_eq!(attach_port(worker.0, Some(fake_post), port), 1);
        worker.call(json!({"op": "restore", "record": {"v": 9}}));
        assert_eq!(posts_to(port), 3);

        // Closing is final: nothing is posted afterwards and nothing can be attached.
        worker.close();
        let posted = posts_to(port);
        assert_eq!(attach_port(worker.0, Some(fake_post), port), 0);
        rearm_events(worker.0);
        assert_eq!(
            worker.call(json!({"op": "restore", "record": {"v": 9}}))["error"],
            "closed"
        );
        assert!(worker.poll_bin_opt(8).is_none());
        assert_eq!(posts_to(port), posted, "no post once ftw_close returned");
    });
}

#[test]
fn doorbells_belong_to_their_worker_and_a_new_attach_replaces_the_old_port() {
    audited("doorbell ownership", || {
        let (port_a, port_b, replacement) = (9_511, 9_512, 9_513);
        let first = Handle::open();
        let second = Handle::open();
        for worker in [&first, &second] {
            worker.call(json!({"op": "configure", "clientId": "testclient123"}));
        }
        assert_eq!(attach_port(first.0, Some(fake_post), port_a), 1);
        assert_eq!(attach_port(second.0, Some(fake_post), port_b), 1);
        first.call(json!({"op": "restore", "record": {"v": 9}}));
        assert_eq!(posts_to(port_a), 1);
        assert_eq!(
            posts_to(port_b),
            0,
            "another worker's change is not this one's"
        );

        // Attaching again replaces the port (and clears the coalescing state).
        assert_eq!(attach_port(first.0, Some(fake_post), replacement), 1);
        first.call(json!({"op": "restore", "record": {"v": 9}}));
        assert_eq!(posts_to(replacement), 1);
        assert_eq!(posts_to(port_a), 1, "the old port hears nothing more");

        // Closing one worker does not silence the other.
        first.close();
        second.call(json!({"op": "restore", "record": {"v": 9}}));
        assert_eq!(posts_to(port_b), 1);
        assert_eq!(posts_to(replacement), 1);
    });
}

#[test]
fn a_closed_receive_port_is_survived_and_a_working_one_can_take_over() {
    audited("dead port", || {
        let worker = Handle::open();
        worker.call(json!({"op": "configure", "clientId": "testclient123"}));
        // A negative port is a closed port for the fake: every post is refused.
        assert_eq!(attach_port(worker.0, Some(fake_post), -9_521), 1);
        for _ in 0..5 {
            let reply = worker.call(json!({"op": "restore", "record": {"v": 9}}));
            assert!(reply["data"].is_object(), "{reply}");
            assert!(worker.poll_decoded(8).0.events.is_empty());
        }
        assert_eq!(
            posts_to(-9_521),
            0,
            "a refused post is dropped, never queued"
        );
        // Detaching and attaching a live port later works as usual.
        assert_eq!(attach_port(worker.0, Some(fake_post), 9_522), 1);
        worker.call(json!({"op": "restore", "record": {"v": 9}}));
        assert_eq!(posts_to(9_522), 1);
    });
}

#[test]
fn closing_while_the_binary_lane_and_the_doorbell_are_busy_is_safe_and_posts_nothing_afterwards() {
    audited("close vs the binary lane", || {
        let port = 9_531;
        let worker = Handle::open();
        worker.call(json!({"op": "configure", "clientId": "testclient123"}));
        assert_eq!(attach_port(worker.0, Some(fake_post), port), 1);
        let frames = AtomicU64::new(0);
        let calls = AtomicU64::new(0);
        let refused = AtomicU64::new(0);
        let posted_at_close = std::thread::scope(|scope| {
            // Two pollers behave like Dart: poll, then rearm, again and again.
            for _ in 0..2 {
                scope.spawn(|| {
                    let started = Instant::now();
                    loop {
                        assert!(started.elapsed() < Duration::from_secs(30), "never refused");
                        match worker.poll_bin_opt(64) {
                            Some(frame) => {
                                codec::decode_poll(&frame).expect("the core emits valid frames");
                                frames.fetch_add(1, Ordering::SeqCst);
                                worker.rearm_events();
                            }
                            None => {
                                refused.fetch_add(1, Ordering::SeqCst);
                                break;
                            }
                        }
                    }
                });
            }
            // One thread keeps swapping the port, and stops when an attach is refused for good.
            scope.spawn(|| {
                let started = Instant::now();
                loop {
                    assert!(started.elapsed() < Duration::from_secs(30), "never refused");
                    if worker.attach_port(Some(fake_post), port) == 0 {
                        refused.fetch_add(1, Ordering::SeqCst);
                        break;
                    }
                    worker.attach_port(None, 0);
                }
            });
            // One thread makes the credential changes that ring the doorbell.
            scope.spawn(|| {
                let started = Instant::now();
                loop {
                    assert!(started.elapsed() < Duration::from_secs(30), "never refused");
                    let reply = worker.call(json!({"op": "restore", "record": {"v": 9}}));
                    if reply["error"] == "closed" {
                        refused.fetch_add(1, Ordering::SeqCst);
                        break;
                    }
                    assert!(reply["data"].is_object(), "{reply}");
                    calls.fetch_add(1, Ordering::SeqCst);
                }
            });
            let waited = Instant::now();
            while frames.load(Ordering::SeqCst) == 0 || calls.load(Ordering::SeqCst) == 0 {
                assert!(waited.elapsed() < Duration::from_secs(30), "no activity");
                std::thread::yield_now();
            }
            std::thread::sleep(Duration::from_millis(20));
            // The close races with everything above. When it returns, no wakeup may ever be
            // posted again, even by a thread that was inside a call when it started.
            worker.close();
            posts_to(port)
        });
        assert_eq!(
            refused.load(Ordering::SeqCst),
            4,
            "every thread saw the close"
        );
        assert_eq!(
            posts_to(port),
            posted_at_close,
            "a post arrived after ftw_close returned"
        );
    });
}

#[cfg(not(feature = "ffi-audit"))]
#[test]
fn audit_and_panic_commands_do_not_exist_in_a_default_build() {
    audited("default build", || {
        let worker = Handle::open();
        for op in [
            "__audit_stats",
            "__audit_panic",
            "__audit_flood",
            "__test_panic",
        ] {
            let reply = worker.call(json!({"op": op}));
            assert_eq!(reply["error"], "command", "{op}: {reply}");
        }
    });
}

#[cfg(feature = "ffi-audit")]
mod audit_build {
    use super::*;
    use fushi_twitch::chat::HubEvent;

    /// Polls until the worker reports it is idle, returning every event in order.
    fn drain(worker: &Handle) -> Vec<Value> {
        drain_until(worker, |out| out["active"] == false)
    }

    /// Polls until the queues are empty and no resync is latched, even though the audit
    /// session may still be active.
    fn drain_without_ending(worker: &Handle) -> Vec<Value> {
        drain_until(worker, |out| {
            out["metrics"]["queueDepth"] == 0 && out["metrics"]["resyncRequired"] == false
        })
    }

    fn drain_until(worker: &Handle, done: impl Fn(&Value) -> bool) -> Vec<Value> {
        let mut events = Vec::new();
        for _ in 0..1_000 {
            let out = worker.poll(64);
            let batch = out["events"].as_array().cloned().unwrap_or_default();
            let idle = batch.is_empty();
            events.extend(batch);
            if done(&out) {
                return events;
            }
            if idle {
                std::thread::sleep(Duration::from_millis(3));
            }
        }
        panic!("the hub never drained");
    }

    fn of_type<'a>(events: &'a [Value], kind: &str) -> Vec<&'a Value> {
        events.iter().filter(|e| e["type"] == kind).collect()
    }

    #[test]
    fn the_audit_counters_track_opens_closes_and_strings() {
        audited("counters", || {
            let before = snapshot().expect("audit build");
            let worker = Handle::open();
            let during = snapshot().expect("audit build");
            assert_eq!(during.live_workers, before.live_workers + 1);
            assert_eq!(worker.call(json!({"op": "init"}))["data"]["abi"], 2);
            drop(worker);
            let after = snapshot().expect("audit build");
            assert_eq!(after.live_workers, before.live_workers);
            assert_eq!(after.live_cstrings, before.live_cstrings);
            assert!(after.total_closes > before.total_closes);
            assert_eq!(after.unclean_drops, before.unclean_drops);
        });
    }

    /// One reading of the lifecycle counters, taken through a probe worker that stays open for
    /// the whole scenario, so the probe's own constant share cancels out of every difference.
    #[derive(Debug, Clone, Copy)]
    struct Stage {
        registered: u64,
        draining: u64,
        live_workers: u64,
        threads: u64,
        invalidations: u64,
        built: u64,
        requested: u64,
        completed: u64,
        unconfirmed: u64,
        background: u64,
        unclean: u64,
    }

    fn stage(probe: &Handle) -> Stage {
        let stats = probe.call(json!({"op": "__audit_stats"}));
        let field = |key: &str| {
            stats["data"][key]
                .as_u64()
                .unwrap_or_else(|| panic!("missing audit field {key}: {stats}"))
        };
        Stage {
            registered: field("registeredHandles"),
            draining: field("drainingWorkers"),
            live_workers: field("liveWorkers"),
            threads: field("liveRuntimeThreads"),
            invalidations: field("totalInvalidations"),
            built: field("totalRuntimesBuilt"),
            requested: field("totalRuntimeShutdownRequested"),
            completed: field("totalRuntimeShutdownCompleted"),
            unconfirmed: field("totalRuntimeShutdownUnconfirmed"),
            background: field("backgroundRuntimeDrops"),
            unclean: field("uncleanDrops"),
        }
    }

    fn wait_until(what: &str, limit: Duration, mut condition: impl FnMut() -> bool) {
        let deadline = Instant::now() + limit;
        while !condition() {
            assert!(Instant::now() < deadline, "timed out waiting for {what}");
            std::thread::sleep(Duration::from_millis(2));
        }
    }

    #[test]
    fn a_closing_worker_is_invalidated_then_drained_then_gone_and_every_stage_is_visible() {
        audited("staged close", || {
            let listener = std::net::TcpListener::bind("127.0.0.1:0").expect("bind");
            listener
                .set_nonblocking(true)
                .expect("non-blocking listener");
            let port = listener.local_addr().unwrap().port();
            let probe = Handle::open();
            let base = stage(&probe);

            // Stage 1: open and registered.
            let worker = Handle::open();
            let configured = worker.call(json!({
                "op": "configure",
                "clientId": "abc123",
                "allowLocalOverrides": true,
                "oauthBaseUrl": format!("http://127.0.0.1:{port}/oauth2"),
                "requestTimeoutMs": 60_000,
                "maxRetries": 0,
            }));
            assert!(configured["data"].is_object(), "{configured}");
            let open = stage(&probe);
            assert_eq!(open.registered, base.registered + 1);
            assert_eq!(open.live_workers, base.live_workers + 1);
            assert_eq!(
                open.draining, base.draining,
                "an open worker is not draining"
            );
            assert_eq!(open.built, base.built + 1);
            assert!(
                open.threads > base.threads,
                "its runtime threads are counted: {open:?}"
            );
            assert_eq!(open.invalidations, base.invalidations);

            let accepted = AtomicBool::new(false);
            let release = AtomicBool::new(false);
            // `oauth_device_start` is not cancellable, so closing cannot abort it: the worker
            // has to drain, which is exactly the stage that is observed here.
            let (draining, closed_reply, call_reply) = std::thread::scope(|scope| {
                // Accepts the single connection of the request and then holds it, unanswered,
                // until released.
                let server = scope.spawn(|| {
                    let deadline = Instant::now() + Duration::from_secs(10);
                    let held = loop {
                        match listener.accept() {
                            Ok((stream, _)) => break Some(stream),
                            Err(e)
                                if e.kind() == std::io::ErrorKind::WouldBlock
                                    && Instant::now() < deadline =>
                            {
                                std::thread::sleep(Duration::from_millis(2));
                            }
                            Err(_) => break None,
                        }
                    };
                    accepted.store(held.is_some(), Ordering::SeqCst);
                    let deadline = Instant::now() + Duration::from_secs(30);
                    while !release.load(Ordering::SeqCst) && Instant::now() < deadline {
                        std::thread::sleep(Duration::from_millis(5));
                    }
                    drop(held);
                });
                let call =
                    scope.spawn(|| worker.call(json!({"op": "oauth_device_start", "scopes": []})));
                wait_until(
                    "the request to reach the server",
                    Duration::from_secs(10),
                    || accepted.load(Ordering::SeqCst),
                );

                // Stage 2: `ftw_close` removes the handle at once and then waits (within its
                // two second grace) for the admitted call.
                let closer = scope.spawn(|| worker.close());
                let mut draining = None;
                let deadline = Instant::now() + Duration::from_millis(1_200);
                while draining.is_none() && Instant::now() < deadline {
                    let now = stage(&probe);
                    if now.registered == base.registered {
                        draining = Some(now);
                    } else {
                        std::thread::sleep(Duration::from_millis(2));
                    }
                }
                let closed_reply = worker.call(json!({"op": "init"}));
                // Released before anything is asserted, so a failure cannot hang the scope.
                release.store(true, Ordering::SeqCst);
                closer.join().unwrap();
                let call_reply = call.join().unwrap();
                server.join().unwrap();
                (draining, closed_reply, call_reply)
            });

            let draining = draining.expect("the handle left the registry while its call ran");
            assert_eq!(
                closed_reply["error"], "closed",
                "a removed handle is answered with data"
            );
            assert_eq!(draining.registered, base.registered, "invalidated at once");
            assert_eq!(draining.invalidations, base.invalidations + 1);
            assert_eq!(
                draining.draining,
                base.draining + 1,
                "removed but not torn down"
            );
            assert_eq!(
                draining.live_workers, open.live_workers,
                "still counted as open"
            );
            assert!(
                draining.threads > base.threads,
                "its runtime is still alive while a call runs: {draining:?}"
            );
            assert_eq!(
                (draining.requested, draining.completed, draining.unconfirmed),
                (base.requested, base.completed, base.unconfirmed),
                "no runtime shutdown has been asked for while a call still runs"
            );
            assert!(
                call_reply.is_object(),
                "the held call still gets its envelope"
            );

            // Stage 3: the call returned, so the worker is torn down and its runtime is gone.
            let done = stage(&probe);
            assert_eq!(done.registered, base.registered);
            assert_eq!(done.draining, base.draining);
            assert_eq!(done.live_workers, base.live_workers);
            assert_eq!(
                done.threads, base.threads,
                "every runtime thread has stopped: {done:?}"
            );
            assert_eq!(done.invalidations, base.invalidations + 1);
            assert_eq!(done.requested, base.requested + 1);
            assert_eq!(
                done.completed,
                base.completed + 1,
                "stopped inside its grace"
            );
            assert_eq!(
                done.unconfirmed, base.unconfirmed,
                "nothing is merely hoped to be gone"
            );
            assert_eq!(done.background, base.background);
            assert_eq!(
                done.unclean, base.unclean,
                "the close never gave up on the call"
            );
            drop(worker);
            drop(probe);
        });
    }

    #[test]
    fn a_contained_panic_returns_internal_and_leaves_the_worker_and_the_heap_clean() {
        audited("panic injection", || {
            let worker = Handle::open();
            for _ in 0..5 {
                let reply = worker.call(
                    json!({"op": "__audit_panic", "secret": "tok_abcdefghijklmnopqrstuvwxyz"}),
                );
                assert_eq!(reply["error"], "internal");
                let text = reply.to_string();
                assert!(
                    !text.contains("simulated") && !text.contains("tok_abcdef"),
                    "the panic payload and the request never leak: {text}"
                );
                assert_eq!(
                    worker.call(json!({"op": "filter_stats"}))["data"]["enabled"],
                    false
                );
                assert!(worker.poll(8)["events"].is_array());
            }
        });
    }

    #[test]
    fn retained_saturation_latches_exactly_one_resync_and_never_loses_it() {
        audited("retained saturation", || {
            let worker = Handle::open();
            let configured = worker.call(json!({"op": "configure", "retainedCapacity": 1024}));
            assert!(configured["data"].is_object(), "{configured}");
            let flood = worker.call(json!({"op": "__audit_flood", "retained": 6000}));
            assert_eq!(flood["data"]["generation"], 1);
            let events = drain_without_ending(&worker);
            let resyncs = of_type(&events, "resyncRequired");
            assert_eq!(resyncs.len(), 1, "one latch for the whole burst");
            assert_eq!(events[0]["type"], "resyncRequired", "it leads the poll");
            assert_eq!(resyncs[0]["droppedRetained"], 6000 - 1024);
            assert_eq!(resyncs[0]["replaySupported"], false);
            assert_eq!(resyncs[0]["reason"], "retained_overflow");
            assert_eq!(resyncs[0]["sessionId"], "chat-1");
            assert_eq!(resyncs[0]["epoch"], 1);
            let delivered: usize = of_type(&events, "chatBatch")
                .iter()
                .map(|batch| batch["items"].as_array().map_or(0, Vec::len))
                .sum();
            assert_eq!(delivered, 1024, "the newest 1024 deletions survive");
            // A second burst opens a second epoch.
            let again =
                worker.call(json!({"op": "__audit_flood", "retained": 2000, "offset": 6000}));
            assert_eq!(again["data"]["generation"], 1);
            let events = drain_without_ending(&worker);
            let resyncs = of_type(&events, "resyncRequired");
            assert_eq!(resyncs.len(), 1);
            assert_eq!(resyncs[0]["epoch"], 2);
            // End the audit session so the worker goes idle.
            let _ = worker.call(json!({"op": "__audit_flood", "end": true}));
            drain(&worker);
        });
    }

    #[test]
    fn the_closed_event_survives_saturation_and_arrives_last() {
        audited("terminal closed", || {
            let worker = Handle::open();
            let flood = worker.call(
                json!({"op": "__audit_flood", "retained": 5000, "messages": 3000, "end": true}),
            );
            assert_eq!(flood["data"]["sessionId"], "chat-1");
            let events = drain(&worker);
            let closed: Vec<&Value> = events
                .iter()
                .filter(|e| e["type"] == "session" && e["state"] == "closed")
                .collect();
            assert_eq!(closed.len(), 1, "exactly one terminal closed");
            assert_eq!(
                events.last().map(|e| &e["state"]),
                Some(&json!("closed")),
                "closed follows every queued item of its session"
            );
            assert_eq!(of_type(&events, "resyncRequired").len(), 1);
            assert_eq!(events[0]["type"], "resyncRequired");
        });
    }

    #[test]
    fn message_overflow_sheds_messages_without_asking_for_a_resync() {
        audited("message overflow", || {
            let worker = Handle::open();
            let flood = worker.call(json!({"op": "__audit_flood", "messages": 6000, "end": true}));
            assert_eq!(flood["data"]["generation"], 1);
            let events = drain(&worker);
            assert!(of_type(&events, "resyncRequired").is_empty());
            let delivered: usize = of_type(&events, "chatBatch")
                .iter()
                .map(|batch| batch["items"].as_array().map_or(0, Vec::len))
                .sum();
            assert_eq!(delivered, 2048, "the default queue keeps the newest 2048");
        });
    }

    #[test]
    fn counters_see_concurrent_entry_and_leave_nothing_in_flight() {
        audited("in flight", || {
            let worker = Handle::open();
            std::thread::scope(|scope| {
                for _ in 0..3 {
                    scope.spawn(|| {
                        for _ in 0..50 {
                            assert!(worker.poll(8)["events"].is_array());
                            assert!(worker.call(json!({"op": "filter_stats"}))["data"].is_object());
                        }
                    });
                }
            });
            let stats = worker.call(json!({"op": "__audit_stats"}));
            assert!(stats["data"]["maxInFlightPolls"].as_u64().unwrap() >= 1);
            assert!(stats["data"]["maxInFlightCalls"].as_u64().unwrap() >= 1);
            assert_eq!(stats["data"]["uncleanDrops"], 0);
        });
    }

    // ------------------------------------------------ ABI v2: the doorbell and the binary lane

    /// The process-wide doorbell and binary-buffer counters, read through a probe worker that
    /// stays open for the whole scenario.
    #[derive(Debug, Clone, Copy)]
    struct Counters {
        posted: u64,
        coalesced: u64,
        failed: u64,
        bin_allocs: u64,
        bin_frees: u64,
        live_bins: u64,
    }

    fn counters(probe: &Handle) -> Counters {
        let stats = probe.call(json!({"op": "__audit_stats"}));
        let field = |key: &str| {
            stats["data"][key]
                .as_u64()
                .unwrap_or_else(|| panic!("missing audit field {key}: {stats}"))
        };
        Counters {
            posted: field("wakeupsPosted"),
            coalesced: field("wakeupsCoalesced"),
            failed: field("wakeupsPostFailed"),
            bin_allocs: field("totalBinAllocs"),
            bin_frees: field("totalBinFrees"),
            live_bins: field("liveBinBuffers"),
        }
    }

    /// Polls the binary lane until `done` says the hub is drained, returning every event in
    /// order.
    fn drain_bin_until(worker: &Handle, done: impl Fn(&TypedPollOutput) -> bool) -> Vec<HubEvent> {
        let mut events = Vec::new();
        for _ in 0..1_000 {
            let (output, _) = worker.poll_decoded(64);
            let idle = output.events.is_empty();
            let finished = done(&output);
            events.extend(output.events);
            if finished {
                return events;
            }
            if idle {
                std::thread::sleep(Duration::from_millis(3));
            }
        }
        panic!("the hub never drained");
    }

    /// Polls until the queues are empty and no resync is latched.
    fn drain_bin(worker: &Handle) -> Vec<HubEvent> {
        drain_bin_until(worker, |output| {
            output.metrics.queue_depth == 0 && !output.metrics.resync_required
        })
    }

    fn item_count(events: &[HubEvent]) -> usize {
        events
            .iter()
            .map(|event| match event {
                HubEvent::ChatBatch { items, .. } => items.len(),
                _ => 0,
            })
            .sum()
    }

    #[test]
    fn a_burst_rings_the_doorbell_once_and_a_rearm_announces_only_what_is_left() {
        audited("doorbell burst", || {
            let port = 9_541;
            let probe = Handle::open();
            let base = counters(&probe);
            let worker = Handle::open();
            assert_eq!(attach_port(worker.0, Some(fake_post), port), 1);
            rearm_events(worker.0);
            assert_eq!(posts_to(port), 0, "nothing is pending, nothing rings");

            worker.call(json!({"op": "__audit_flood", "messages": 20, "retained": 2}));
            assert_eq!(posts_to(port), 1, "twenty-two changes, one doorbell");
            let burst = counters(&probe);
            assert_eq!(burst.posted - base.posted, 1);
            assert_eq!(burst.coalesced - base.coalesced, 21, "the rest coalesced");

            // Dart drains everything that is there and rearms: silence while nothing is left...
            assert_eq!(item_count(&drain_bin(&worker)), 22);
            rearm_events(worker.0);
            assert_eq!(posts_to(port), 1);
            // ...and the next change rings again.
            worker.call(json!({"op": "__audit_flood", "messages": 1, "offset": 100}));
            assert_eq!(posts_to(port), 2);
            // A rearm that finds work left announces it once, and then coalesces again.
            rearm_events(worker.0);
            assert_eq!(posts_to(port), 3);
            worker.call(json!({"op": "__audit_flood", "messages": 5, "offset": 200}));
            assert_eq!(posts_to(port), 3);
            assert_eq!(item_count(&drain_bin(&worker)), 6);

            let end = counters(&probe);
            assert_eq!(end.posted - base.posted, 3);
            assert_eq!(end.failed, base.failed, "no post was refused");
        });
    }

    #[test]
    fn a_resync_overflow_reaches_the_binary_lane_once_and_the_doorbell_survives_it() {
        audited("binary resync", || {
            let port = 9_542;
            let worker = Handle::open();
            let configured = worker.call(json!({"op": "configure", "retainedCapacity": 1024}));
            assert!(configured["data"].is_object(), "{configured}");
            assert_eq!(attach_port(worker.0, Some(fake_post), port), 1);

            let flood = worker.call(json!({"op": "__audit_flood", "retained": 6000}));
            assert_eq!(flood["data"]["generation"], 1);
            assert_eq!(posts_to(port), 1, "the whole burst is one doorbell");
            let events = drain_bin(&worker);
            let resyncs = events
                .iter()
                .filter(|event| matches!(event, HubEvent::ResyncRequired { .. }))
                .count();
            assert_eq!(resyncs, 1, "one latch for the whole burst");
            match &events[0] {
                HubEvent::ResyncRequired {
                    session_id,
                    epoch,
                    reason,
                    dropped_retained,
                    replay_supported,
                    ..
                } => {
                    assert_eq!(session_id, "chat-1");
                    assert_eq!(*epoch, 1);
                    assert_eq!(reason, "retained_overflow");
                    assert_eq!(*dropped_retained, 6000 - 1024);
                    assert!(!replay_supported);
                }
                other => panic!("the resync leads the poll: {other:?}"),
            }
            assert_eq!(item_count(&events), 1024, "the newest 1024 survive");

            // Everything is delivered and nothing is latched: the rearm is silent...
            rearm_events(worker.0);
            assert_eq!(posts_to(port), 1);
            // ...and a second burst opens a second epoch and rings the doorbell again.
            worker.call(json!({"op": "__audit_flood", "retained": 2000, "offset": 6000}));
            assert_eq!(posts_to(port), 2);
            let events = drain_bin(&worker);
            let epochs: Vec<u64> = events
                .iter()
                .filter_map(|event| match event {
                    HubEvent::ResyncRequired { epoch, .. } => Some(*epoch),
                    _ => None,
                })
                .collect();
            assert_eq!(epochs, [2]);
            // End the audit session so the worker goes idle.
            worker.call(json!({"op": "__audit_flood", "end": true}));
            let events = drain_bin_until(&worker, |output| !output.active);
            assert!(
                events.iter().any(|event| matches!(
                    event,
                    HubEvent::Session { state, .. } if state == "closed"
                )),
                "the terminal closed event reaches the binary lane: {events:?}"
            );
        });
    }

    #[test]
    fn every_binary_buffer_is_counted_when_it_is_handed_out_and_when_it_is_released() {
        audited("binary buffer accounting", || {
            let probe = Handle::open();
            let base = counters(&probe);
            let worker = Handle::open();
            for _ in 0..25 {
                worker.poll_bin(8);
            }
            let polled = counters(&probe);
            assert_eq!(polled.bin_allocs - base.bin_allocs, 25);
            assert_eq!(polled.bin_frees - base.bin_frees, 25);
            assert_eq!(polled.live_bins, base.live_bins);

            // A refused poll hands out nothing.
            let gone = Handle::open();
            gone.close();
            for _ in 0..10 {
                assert!(gone.poll_bin_opt(8).is_none());
            }
            assert_eq!(counters(&probe).bin_allocs, polled.bin_allocs);

            // A free the library refuses releases nothing and is not counted as a release.
            let mut len = 0u64;
            // SAFETY: the handle is only looked up; `len` is a live, aligned, writable `u64`.
            let frame = unsafe { ftw_poll_events_bin(worker.0, 8, &mut len) };
            assert!(!frame.is_null() && len > 0);
            assert_eq!(counters(&probe).live_bins, base.live_bins + 1);
            // SAFETY: a zero length is refused before the pointer is looked at.
            unsafe { ftw_free_bin(frame, 0) };
            // SAFETY: freeing null is a documented no-op.
            unsafe { ftw_free_bin(std::ptr::null_mut(), len) };
            assert_eq!(counters(&probe).live_bins, base.live_bins + 1);
            // SAFETY: `frame` and `len` are what the library returned, and it is freed once.
            unsafe { ftw_free_bin(frame, len) };
            let end = counters(&probe);
            assert_eq!(end.live_bins, base.live_bins);
            assert_eq!(end.bin_allocs - base.bin_allocs, 26);
            assert_eq!(end.bin_frees - base.bin_frees, 26);
        });
    }

    #[test]
    fn a_refused_post_is_counted_once_per_change_and_never_queued_or_retried() {
        audited("refused posts", || {
            let probe = Handle::open();
            let base = counters(&probe);
            let worker = Handle::open();
            worker.call(json!({"op": "configure", "clientId": "testclient123"}));
            // A negative port is a closed port for the fake: every post is refused.
            assert_eq!(attach_port(worker.0, Some(fake_post), -9_543), 1);
            for _ in 0..3 {
                worker.call(json!({"op": "restore", "record": {"v": 9}}));
            }
            let end = counters(&probe);
            assert_eq!(end.failed - base.failed, 3, "one failed attempt per change");
            assert_eq!(end.posted, base.posted, "nothing was accepted");
            assert_eq!(
                end.coalesced, base.coalesced,
                "a refusal frees the doorbell"
            );
        });
    }
}

// --------------------------------------------------------------- subprocess-isolated misuse

/// The child half of the subprocess test: the recoverable-but-nasty inputs, run in a process
/// of their own so that a crash, abort or hang is reported as a failed test instead of taking
/// the whole runner down. Run explicitly with `--ignored`; the parent test does that.
#[test]
#[ignore = "executed by misuse_survives_in_a_child_process"]
fn subprocess_misuse_child() {
    let worker = Handle::open();
    // A buffer that ends exactly at its NUL, a single NUL-only buffer, and non-UTF-8 bytes.
    for bytes in [
        vec![b'{'],
        vec![b' '],
        vec![0xC3, 0x28],
        vec![0xF0, 0x9F, 0x92],
    ] {
        let reply = worker.call_bytes(bytes);
        assert_eq!(reply["error"], "invalid_request", "{reply}");
    }
    // An 8 MiB + 1 buffer.
    let reply = worker.call_bytes(vec![b'x'; MAX_REQUEST_BYTES + 1]);
    assert_eq!(reply["error"], "size");
    // Freeing and closing null, polling a null worker, cancelling a stranger.
    // SAFETY: freeing null is a documented no-op.
    unsafe { ftw_free(std::ptr::null_mut()) };
    // SAFETY: a null worker is the documented recoverable misuse and is never read.
    let polled = unsafe { ftw_poll_events(std::ptr::null(), 1) };
    assert!(polled.is_null());
    ftw_cancel(u64::MAX, u64::MAX);
    // A made-up token and a closed one are answered with data.
    let bogus = Handle(made_up_handle());
    assert_eq!(bogus.call(json!({"op": "init"}))["error"], "closed");
    assert!(bogus.poll_opt(1).is_none());
    bogus.close();
    let gone = Handle::open();
    gone.close();
    assert_eq!(gone.call(json!({"op": "init"}))["error"], "closed");
    drop(worker);
    println!("CHILD_OK");
}

#[test]
fn misuse_survives_in_a_child_process() {
    let _lock = serial();
    let exe = std::env::current_exe().expect("test binary path");
    let output = std::process::Command::new(exe)
        .args([
            "subprocess_misuse_child",
            "--exact",
            "--ignored",
            "--nocapture",
            "--test-threads=1",
        ])
        .output()
        .expect("the child process starts");
    let stdout = String::from_utf8_lossy(&output.stdout);
    assert!(
        output.status.success() && stdout.contains("CHILD_OK"),
        "child failed: status={:?}\nstdout:\n{stdout}\nstderr:\n{}",
        output.status,
        String::from_utf8_lossy(&output.stderr)
    );
}

// --------------------------------------------------------------------------------- stress

fn stress_iterations() -> u64 {
    std::env::var("FUSHI_TWITCH_STRESS_ITERS")
        .ok()
        .and_then(|raw| raw.trim().replace('_', "").parse().ok())
        .unwrap_or(10_000)
}

/// 10,000 deterministic lifecycle iterations over open / call / poll (JSON and binary) / doorbell
/// attach and detach / cancel / close / reopen, with a small pool of simultaneously live
/// workers. Replay with the logged seed.
#[test]
#[ignore = "heavy: run by the stress-10k job"]
fn stress_10k_lifecycle_iterations() {
    let _lock = serial();
    let seed = seed();
    let iterations = stress_iterations();
    eprintln!("stress: seed=0x{seed:016x} iterations={iterations}");
    let before = snapshot();
    let mut rng = Rng(seed);
    let mut pool: Vec<Option<(Handle, u64)>> = (0..4).map(|_| None).collect();
    let mut generation_of = [0u64; 4];
    let mut opens = 0u64;
    let mut closes = 0u64;
    for iteration in 0..iterations {
        let slot = rng.below(4) as usize;
        match pool[slot].take() {
            None => {
                let worker = Handle::open();
                let id = worker.id();
                generation_of[slot] = 0;
                opens += 1;
                pool[slot] = Some((worker, id));
            }
            Some((worker, id)) => match rng.below(10) {
                0 => {
                    drop(worker);
                    closes += 1;
                }
                1 => {
                    let reply = worker.call(json!({"op": "hls_parse", "text": MASTER}));
                    assert_eq!(reply["data"]["kind"], "master", "iteration {iteration}");
                    pool[slot] = Some((worker, id));
                }
                2 => {
                    assert!(worker.poll(16)["events"].is_array());
                    pool[slot] = Some((worker, id));
                }
                3 => {
                    generation_of[slot] += 1;
                    ftw_cancel(id, generation_of[slot]);
                    let stale = worker.call(json!({"op": "current_user", "generation": 0}));
                    assert_eq!(stale["error"], "cancelled", "iteration {iteration}");
                    pool[slot] = Some((worker, id));
                }
                4 => {
                    // reopen: close this one and immediately open its successor
                    drop(worker);
                    closes += 1;
                    let next = Handle::open();
                    let next_id = next.id();
                    assert!(next_id > id, "ids never repeat");
                    generation_of[slot] = 0;
                    opens += 1;
                    pool[slot] = Some((next, next_id));
                }
                5 => {
                    let bytes = (0..rng.below(64))
                        .map(|_| b'a' + rng.below(26) as u8)
                        .collect();
                    let reply = worker.call_bytes(bytes);
                    assert!(reply["error"].is_string(), "iteration {iteration}");
                    pool[slot] = Some((worker, id));
                }
                6 => {
                    #[cfg(feature = "ffi-audit")]
                    {
                        let reply = worker.call(json!({"op": "__audit_panic"}));
                        assert_eq!(reply["error"], "internal", "iteration {iteration}");
                    }
                    #[cfg(not(feature = "ffi-audit"))]
                    {
                        let reply = worker.call(json!({"op": "filter_stats"}));
                        assert!(reply["data"].is_object());
                    }
                    pool[slot] = Some((worker, id));
                }
                7 => {
                    // The binary lane, the way Dart drives it: poll, then rearm.
                    let (output, _) = worker.poll_decoded(16);
                    assert!(output.events.len() <= 16, "iteration {iteration}");
                    rearm_events(worker.0);
                    pool[slot] = Some((worker, id));
                }
                8 => {
                    // The doorbell: attach (or detach) a port, then make a credential change
                    // that rings it. The fake accepts every post, so the log only grows.
                    let port = 9_600 + slot as i64;
                    if rng.below(4) == 0 {
                        assert_eq!(attach_port(worker.0, None, 0), 0, "iteration {iteration}");
                    } else {
                        assert_eq!(
                            attach_port(worker.0, Some(fake_post), port),
                            1,
                            "iteration {iteration}"
                        );
                    }
                    worker.call(json!({"op": "configure", "clientId": "stressclient123"}));
                    let reply = worker.call(json!({"op": "restore", "record": {"v": 9}}));
                    assert!(reply["data"].is_object(), "iteration {iteration}: {reply}");
                    pool[slot] = Some((worker, id));
                }
                _ => {
                    let reply = worker.call(json!({"op": "chat_metrics"}));
                    assert!(reply["data"].is_object(), "iteration {iteration}");
                    assert!(worker.poll(8)["events"].is_array());
                    pool[slot] = Some((worker, id));
                }
            },
        }
        if iteration % 1_000 == 0 {
            eprintln!("stress: iteration {iteration}");
        }
    }
    for entry in &mut pool {
        if entry.take().is_some() {
            closes += 1;
        }
    }
    eprintln!("stress: done, {opens} opens / {closes} closes");
    assert_eq!(opens, closes, "every worker that was opened was closed");
    if let (Some(before), Some(after)) = (before, snapshot()) {
        assert_eq!(after.live_workers, before.live_workers, "workers leaked");
        assert_eq!(after.live_cstrings, before.live_cstrings, "strings leaked");
        assert_eq!(after.unclean_drops, before.unclean_drops, "unclean drops");
        assert_eq!(
            after.live_bin_buffers, before.live_bin_buffers,
            "binary frames leaked"
        );
    }
}
