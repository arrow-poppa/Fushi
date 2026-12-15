//! C ABI safety harness. Imports only the six exported `ftw_*` symbols (plus the process-wide
//! audit counters and the audit-only commands when built with `--features ffi-audit`).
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

use fushi_twitch::{Worker, ftw_call, ftw_cancel, ftw_close, ftw_free, ftw_open, ftw_poll_events};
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
        assert_eq!(worker.call(json!({"op": "init"}))["data"]["abi"], 1);
    });
}

#[test]
fn closed_repeated_and_made_up_handles_are_answered_with_data_and_leave_nothing_behind() {
    audited("stale handles", || {
        let worker = Handle::open();
        assert_eq!(worker.call(json!({"op": "init"}))["data"]["abi"], 1);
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
        assert_eq!(other.call(json!({"op": "init"}))["data"]["abi"], 1);
    });
}

#[test]
fn a_handle_is_a_plain_token_that_can_be_rebuilt_from_its_integer_value() {
    // The Dart crash reaper relies on this: it closes a worker that a dead isolate left behind
    // using only the integer it recorded.
    audited("rebuilt token", || {
        let worker = Handle::open();
        let rebuilt = Handle(std::ptr::without_provenance_mut::<Worker>(worker.0.addr()));
        assert_eq!(rebuilt.call(json!({"op": "init"}))["data"]["abi"], 1);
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
        assert_eq!(worker.call(json!({"op": "init"}))["data"]["abi"], 1);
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
        assert_eq!(worker.call(json!({"op": "init"}))["data"]["abi"], 1);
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
            assert_eq!(worker.call(json!({"op": "init"}))["data"]["abi"], 1);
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

/// 10,000 deterministic lifecycle iterations over open / call / poll / cancel / close /
/// reopen, with a small pool of simultaneously live workers. Replay with the logged seed.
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
            Some((worker, id)) => match rng.below(8) {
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
    }
}
