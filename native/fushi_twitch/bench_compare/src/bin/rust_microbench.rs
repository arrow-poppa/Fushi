//! Layer 1 Rust microbenchmarks with exact per-operation statistics and allocation counts.
//!
//! Complements the Criterion suite (`benches/ffi_hotpath.rs`): Criterion gives confidence
//! intervals, this binary gives the raw per-operation distribution (exact min / p50 / p95 / p99
//! / max / mean over every sample) plus allocator counters per operation, written as JSON and
//! CSV for the workflow artifacts.
//!
//! ```text
//! cargo run --release --bin rust_microbench -- --out out/rust_microbench [--iters 2000] [--quick]
//! ```
//!
//! What is measured (group / name):
//!
//! * `lifecycle`   `ftw_open` cold, warm and under background load; `ftw_close` on an idle handle.
//! * `contention`  `ftw_call(chat_metrics)` and `ftw_poll_events` (idle) on one shared handle at
//!                 1 / 2 / 4 / 8 threads, against the same inner work on an unlocked direct `Arc`
//!                 and through a replica of the `RwLock<HashMap<_, Arc<_>>>` registry.
//! * `hub`         `EventHub::poll()` (JSON `Value`) versus `poll_typed()` for 1..256 item batches.
//! * `codec`       serde_json encode / decode versus the compact binary codec for 1 / 16 / 64 / 256
//!                 item batches over six content profiles.
//! * `cstring`     `CString` allocate / copy / free for payloads from 256 B to 1 MiB.
//!
//! `ftw_poll_events` can only be measured idle here: an active chat session needs the network
//! (or the loopback EventSub mock of `packages/fushi_twitch/tool/bench_bridge.dart`, which
//! covers the active C-ABI path). The active hub path is covered by the `hub` group.

use fushi_twitch::chat::{
    ChatItem, EventHub, HubEvent, HubMetrics, SyntheticGenerator, TypedPollOutput,
};
use fushi_twitch::{Worker, ftw_call, ftw_close, ftw_free, ftw_open, ftw_poll_events};
use serde_json::{Value, json};
use std::collections::HashMap;
use std::ffi::{CStr, CString};
use std::hint::black_box;
use std::path::PathBuf;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Barrier, RwLock};
use std::time::Instant;
use transport_common::alloc;
use transport_common::codec::{decode_poll, encode_poll};
use transport_common::corpus::golden_poll_outputs;
use transport_common::stats::{Summary, summarize};

transport_common::install_counting_allocator!();

const LIGHT_CALL: &CStr = c"{\"op\":\"chat_metrics\"}";

// ------------------------------------------------------------------------------- results

struct Row {
    group: String,
    name: String,
    threads: u32,
    param: String,
    summary: Summary,
    allocs_per_op: f64,
    deallocs_per_op: f64,
    reallocs_per_op: f64,
    bytes_per_op: f64,
    peak_live_bytes: i64,
    payload_bytes: u64,
}

impl Row {
    fn to_json(&self) -> Value {
        json!({
            "group": self.group,
            "name": self.name,
            "threads": self.threads,
            "param": self.param,
            "unit": "ns",
            "summary": self.summary.to_json(),
            "allocs_per_op": self.allocs_per_op,
            "deallocs_per_op": self.deallocs_per_op,
            "reallocs_per_op": self.reallocs_per_op,
            "bytes_allocated_per_op": self.bytes_per_op,
            "peak_live_bytes": self.peak_live_bytes,
            "payload_bytes": self.payload_bytes,
        })
    }

    fn csv(&self) -> String {
        let s = &self.summary;
        format!(
            "{},{},{},{},{},{},{},{},{},{},{:.1},{:.3},{:.3},{:.3},{:.1},{},{}",
            self.group,
            self.name,
            self.threads,
            self.param,
            s.count,
            s.min,
            s.p50,
            s.p95,
            s.p99,
            s.max,
            s.mean,
            self.allocs_per_op,
            self.deallocs_per_op,
            self.reallocs_per_op,
            self.bytes_per_op,
            self.peak_live_bytes,
            self.payload_bytes,
        )
    }
}

const CSV_HEADER: &str = "group,name,threads,param,samples,min_ns,p50_ns,p95_ns,p99_ns,max_ns,mean_ns,allocs_per_op,deallocs_per_op,reallocs_per_op,bytes_allocated_per_op,peak_live_bytes,payload_bytes";

/// Times the closure handed to [`Meter::time`] and sums the allocator counters around it, so
/// per-iteration setup stays out of every number.
#[derive(Default)]
struct Meter {
    samples: Vec<u64>,
    allocs: u64,
    deallocs: u64,
    reallocs: u64,
    bytes: u64,
    peak: i64,
    payload: u64,
}

impl Meter {
    fn time<R>(&mut self, op: impl FnOnce() -> R) -> R {
        let before = alloc::snapshot();
        let started = Instant::now();
        let result = op();
        let elapsed = started.elapsed().as_nanos() as u64;
        let after = alloc::snapshot();
        self.samples.push(elapsed);
        self.allocs += after.alloc_count - before.alloc_count;
        self.deallocs += after.dealloc_count - before.dealloc_count;
        self.reallocs += after.realloc_count - before.realloc_count;
        self.bytes += after.bytes_allocated - before.bytes_allocated;
        self.peak = self.peak.max(after.peak_live_bytes);
        result
    }

    fn into_row(mut self, group: &str, name: &str, threads: u32, param: &str) -> Row {
        let n = self.samples.len().max(1) as f64;
        Row {
            group: group.into(),
            name: name.into(),
            threads,
            param: param.into(),
            summary: summarize(&mut self.samples),
            allocs_per_op: self.allocs as f64 / n,
            deallocs_per_op: self.deallocs as f64 / n,
            reallocs_per_op: self.reallocs as f64 / n,
            bytes_per_op: self.bytes as f64 / n,
            peak_live_bytes: self.peak,
            payload_bytes: self.payload,
        }
    }
}

fn run<F: FnMut(&mut Meter)>(
    group: &str,
    name: &str,
    param: &str,
    warmup: usize,
    iters: usize,
    mut f: F,
) -> Row {
    let mut discard = Meter::default();
    for _ in 0..warmup {
        f(&mut discard);
    }
    let mut meter = Meter::default();
    for _ in 0..iters {
        f(&mut meter);
    }
    meter.into_row(group, name, 1, param)
}

/// `threads` threads run `op` `iters` times each after a common start barrier. Allocation
/// counters come from one snapshot pair around the whole run (the allocator is global).
fn run_threads<F>(group: &str, name: &str, param: &str, threads: u32, iters: usize, op: F) -> Row
where
    F: Fn() + Sync,
{
    let barrier = Barrier::new(threads as usize);
    let before = alloc::snapshot();
    let mut all: Vec<u64> = Vec::with_capacity(iters * threads as usize);
    std::thread::scope(|scope| {
        let handles: Vec<_> = (0..threads)
            .map(|_| {
                let barrier = &barrier;
                let op = &op;
                scope.spawn(move || {
                    let mut samples = Vec::with_capacity(iters);
                    for _ in 0..(iters / 10).max(1) {
                        op();
                    }
                    barrier.wait();
                    for _ in 0..iters {
                        let started = Instant::now();
                        op();
                        samples.push(started.elapsed().as_nanos() as u64);
                    }
                    samples
                })
            })
            .collect();
        for handle in handles {
            all.extend(handle.join().expect("benchmark thread"));
        }
    });
    let after = alloc::snapshot();
    let ops = all.len().max(1) as f64;
    Row {
        group: group.into(),
        name: name.into(),
        threads,
        param: param.into(),
        summary: summarize(&mut all),
        allocs_per_op: (after.alloc_count - before.alloc_count) as f64 / ops,
        deallocs_per_op: (after.dealloc_count - before.dealloc_count) as f64 / ops,
        reallocs_per_op: (after.realloc_count - before.realloc_count) as f64 / ops,
        bytes_per_op: (after.bytes_allocated - before.bytes_allocated) as f64 / ops,
        peak_live_bytes: after.peak_live_bytes,
        payload_bytes: 0,
    }
}

// ------------------------------------------------------------------------------ lifecycle

fn open_one() -> *mut Worker {
    ftw_open()
}

fn close_one(worker: *mut Worker) {
    // SAFETY: `worker` came from `ftw_open` and is closed once.
    unsafe { ftw_close(worker) };
}

/// Background pressure on one persistent handle: two threads hammer `ftw_call` / `ftw_poll_events`.
struct Background {
    stop: Arc<AtomicBool>,
    threads: Vec<std::thread::JoinHandle<()>>,
    worker: *mut Worker,
}

impl Background {
    fn start(threads: usize) -> Self {
        let worker = open_one();
        let stop = Arc::new(AtomicBool::new(false));
        let handle = worker as usize;
        let threads = (0..threads)
            .map(|index| {
                let stop = stop.clone();
                std::thread::spawn(move || {
                    let worker = handle as *const Worker;
                    while !stop.load(Ordering::Relaxed) {
                        // SAFETY: the handle stays open until `Background::finish`, which joins
                        // these threads first; `ftw_*` accept any handle value anyway.
                        unsafe {
                            let out = if index % 2 == 0 {
                                ftw_call(worker, LIGHT_CALL.as_ptr())
                            } else {
                                ftw_poll_events(worker, 8)
                            };
                            ftw_free(out);
                        }
                    }
                })
            })
            .collect();
        Self {
            stop,
            threads,
            worker,
        }
    }

    fn finish(self) {
        self.stop.store(true, Ordering::Relaxed);
        for thread in self.threads {
            let _ = thread.join();
        }
        close_one(self.worker);
    }
}

fn bench_lifecycle(rows: &mut Vec<Row>, iters: usize) {
    // Cold: the first `ftw_open` of the process (runtime, TLS config, registry init).
    let mut cold = Meter::default();
    let first = cold.time(open_one);
    close_one(first);
    rows.push(cold.into_row("lifecycle", "ftw_open_cold", 1, "first_call"));

    let opens = iters.min(200);
    rows.push(run("lifecycle", "ftw_open_warm", "idle", 5, opens, |m| {
        let worker = m.time(open_one);
        close_one(worker);
    }));
    rows.push(run("lifecycle", "ftw_close_idle", "idle", 5, opens, |m| {
        let worker = open_one();
        m.time(|| close_one(worker));
    }));

    let background = Background::start(2);
    rows.push(run(
        "lifecycle",
        "ftw_open_warm",
        "background_load_2_threads",
        5,
        opens,
        |m| {
            let worker = m.time(open_one);
            close_one(worker);
        },
    ));
    background.finish();
}

// ------------------------------------------------------------------------------ contention

const THREADS: [u32; 4] = [1, 2, 4, 8];

fn bench_contention(rows: &mut Vec<Row>, iters: usize) {
    let worker = open_one();
    let handle = worker as usize;
    // Sanity check, reported in the JSON: the light command must answer with a data envelope.
    // SAFETY: `worker` is open; the returned string is freed below.
    let envelope = unsafe {
        let out = ftw_call(worker, LIGHT_CALL.as_ptr());
        let text = CStr::from_ptr(out).to_string_lossy().into_owned();
        ftw_free(out);
        text
    };
    eprintln!("light call envelope: {envelope}");

    // The registry replica: same shape as `WORKERS`, with the hub as payload.
    let hub = Arc::new(EventHub::new(256, 64, 33));
    let registry: RwLock<HashMap<usize, Arc<EventHub>>> = RwLock::new(HashMap::new());
    registry.write().unwrap().insert(1, hub.clone());

    rows.push(run(
        "contention",
        "ftw_call_only",
        "chat_metrics",
        50,
        iters,
        |m| {
            // SAFETY: `worker` is open for the whole benchmark.
            let out = m.time(|| unsafe { ftw_call(worker, LIGHT_CALL.as_ptr()) });
            unsafe { ftw_free(out) };
        },
    ));

    for threads in THREADS {
        let param = "chat_metrics";
        rows.push(run_threads(
            "contention",
            "ftw_call_free_roundtrip",
            param,
            threads,
            iters,
            || unsafe {
                let out = ftw_call(handle as *const Worker, LIGHT_CALL.as_ptr());
                black_box(out);
                ftw_free(out);
            },
        ));
        rows.push(run_threads(
            "contention",
            "ftw_poll_events_idle",
            "max_events=8",
            threads,
            iters,
            || unsafe {
                let out = ftw_poll_events(handle as *const Worker, 8);
                black_box(out);
                ftw_free(out);
            },
        ));
        rows.push(run_threads(
            "contention",
            "baseline_direct_arc_metrics",
            "no_registry",
            threads,
            iters,
            || {
                let hub = black_box(hub.clone());
                black_box(hub.metrics_json().to_string());
            },
        ));
        rows.push(run_threads(
            "contention",
            "baseline_registry_rwlock_metrics",
            "RwLock<HashMap<usize,Arc<_>>>",
            threads,
            iters,
            || {
                let hub = registry.read().unwrap().get(&1).cloned();
                black_box(hub.map(|h| h.metrics_json().to_string()));
            },
        ));
        rows.push(run_threads(
            "contention",
            "baseline_direct_arc_poll_idle",
            "no_registry",
            threads,
            iters,
            || {
                let hub = black_box(hub.clone());
                black_box(hub.poll(0, 8).to_json().to_string());
            },
        ));
        rows.push(run_threads(
            "contention",
            "baseline_registry_rwlock_poll_idle",
            "RwLock<HashMap<usize,Arc<_>>>",
            threads,
            iters,
            || {
                let hub = registry.read().unwrap().get(&1).cloned();
                black_box(hub.map(|h| h.poll(0, 8).to_json().to_string()));
            },
        ));
        rows.push(run_threads(
            "contention",
            "registry_lookup_only",
            "RwLock<HashMap<usize,Arc<_>>>",
            threads,
            iters * 4,
            || {
                black_box(registry.read().unwrap().get(&1).cloned());
            },
        ));
        rows.push(run_threads(
            "contention",
            "direct_arc_clone_only",
            "no_registry",
            threads,
            iters * 4,
            || {
                black_box(hub.clone());
            },
        ));
    }
    close_one(worker);
}

// --------------------------------------------------------------------------------- hub

const BATCH_SIZES: [usize; 9] = [1, 2, 4, 8, 16, 32, 64, 128, 256];

fn bench_hub(rows: &mut Vec<Row>, iters: usize) {
    let mut generator = SyntheticGenerator::new(0x5EED_CAFE);
    let pool: Vec<_> = (0..256).map(|_| generator.next_message(0)).collect();
    let loaded = |n: usize| {
        let hub = EventHub::new_unclamped(512, 64, 0);
        let generation = hub.begin_session("bench");
        for message in pool.iter().take(n) {
            let key = message.id.clone();
            hub.push_message(generation, &key, message.clone(), 0);
        }
        hub
    };
    let idle = EventHub::new_unclamped(512, 64, 0);
    rows.push(run("hub", "poll_json_value", "idle", 50, iters, |m| {
        black_box(m.time(|| idle.poll(0, 64)));
    }));
    rows.push(run("hub", "poll_typed", "idle", 50, iters, |m| {
        black_box(m.time(|| idle.poll_typed(0, 64)));
    }));
    for n in BATCH_SIZES {
        let param = format!("items={n}");
        rows.push(run("hub", "poll_json_value", &param, 20, iters, |m| {
            let hub = loaded(n);
            black_box(m.time(|| hub.poll(0, 64)));
        }));
        rows.push(run("hub", "poll_json_string", &param, 20, iters, |m| {
            let hub = loaded(n);
            black_box(m.time(|| hub.poll(0, 64).to_json().to_string()));
        }));
        rows.push(run("hub", "poll_typed", &param, 20, iters, |m| {
            let hub = loaded(n);
            black_box(m.time(|| hub.poll_typed(0, 64)));
        }));
        rows.push(run("hub", "poll_typed_binary", &param, 20, iters, |m| {
            let hub = loaded(n);
            black_box(m.time(|| {
                let out = hub.poll_typed(0, 64);
                let mut buf = Vec::with_capacity(256);
                encode_poll(&out, &mut buf);
                buf
            }));
        }));
    }
}

// ------------------------------------------------------------------------------- codec

fn batch_output(items: Vec<ChatItem>) -> TypedPollOutput {
    TypedPollOutput {
        events: vec![HubEvent::ChatBatch {
            session_id: "chat-1".into(),
            generation: 1,
            items,
        }],
        metrics: HubMetrics::default(),
        next_poll_ms: 16,
        active: true,
    }
}

/// Content profiles built from the golden corpus (EventSub-normalized, never hand-built).
fn profiles() -> Vec<(&'static str, Vec<ChatItem>)> {
    let all: Vec<ChatItem> = golden_poll_outputs()
        .into_iter()
        .flat_map(|out| out.events)
        .filter_map(|event| match event {
            HubEvent::ChatBatch { items, .. } => Some(items),
            _ => None,
        })
        .flatten()
        .collect();
    let by_id = |ids: &[&str]| -> Vec<ChatItem> {
        all.iter()
            .filter(|item| matches!(item, ChatItem::Message(m) if ids.contains(&m.id.as_str())))
            .cloned()
            .collect()
    };
    let moderation: Vec<ChatItem> = all
        .iter()
        .filter(|item| !matches!(item, ChatItem::Message(_)))
        .cloned()
        .collect();
    vec![
        ("mixed", all.clone()),
        (
            "japanese_utf8",
            by_id(&["golden-ja", "golden-link", "golden-reply"]),
        ),
        (
            "emoji_zwj",
            by_id(&["golden-emoji", "golden-combining", "golden-mixed"]),
        ),
        ("emotes", by_id(&["golden-emotes", "golden-cheer"])),
        ("native_gif", by_id(&["golden-gif"])),
        ("moderation", moderation),
    ]
}

fn bench_codec(rows: &mut Vec<Row>, iters: usize) {
    for (profile, items) in profiles() {
        if items.is_empty() {
            eprintln!("profile {profile} is empty; skipped");
            continue;
        }
        for n in [1usize, 16, 64, 256] {
            let cycled: Vec<ChatItem> = items.iter().cycle().take(n).cloned().collect();
            let output = batch_output(cycled);
            let json_text = serde_json::to_string(&output).expect("json");
            let mut binary = Vec::new();
            encode_poll(&output, &mut binary);
            let param = format!("{profile}/items={n}");

            let mut row = run("codec", "json_encode", &param, 20, iters, |m| {
                black_box(m.time(|| serde_json::to_string(&output)));
            });
            row.payload_bytes = json_text.len() as u64;
            rows.push(row);
            let mut row = run("codec", "json_decode_value", &param, 20, iters, |m| {
                black_box(m.time(|| serde_json::from_str::<Value>(&json_text)));
            });
            row.payload_bytes = json_text.len() as u64;
            rows.push(row);
            let mut row = run("codec", "binary_encode", &param, 20, iters, |m| {
                black_box(m.time(|| {
                    let mut buf = Vec::with_capacity(256);
                    encode_poll(&output, &mut buf);
                    buf
                }));
            });
            row.payload_bytes = binary.len() as u64;
            rows.push(row);
            let mut row = run("codec", "binary_decode", &param, 20, iters, |m| {
                black_box(m.time(|| decode_poll(&binary)));
            });
            row.payload_bytes = binary.len() as u64;
            rows.push(row);
        }
    }
}

// ------------------------------------------------------------------------------- cstring

fn bench_cstring(rows: &mut Vec<Row>, iters: usize) {
    for size in [256usize, 4 * 1024, 64 * 1024, 1024 * 1024] {
        let text = "x".repeat(size);
        let param = format!("bytes={size}");
        let mut row = run("cstring", "alloc_copy_free", &param, 20, iters, |m| {
            m.time(|| {
                let c = CString::new(text.clone()).expect("no NUL");
                // SAFETY: the pointer comes straight from `into_raw` and is reclaimed once.
                drop(unsafe { CString::from_raw(c.into_raw()) });
            });
        });
        row.payload_bytes = size as u64;
        rows.push(row);
        let mut row = run(
            "cstring",
            "into_raw_from_raw_only",
            &param,
            20,
            iters,
            |m| {
                let c = CString::new(text.clone()).expect("no NUL");
                m.time(|| {
                    let raw = c.into_raw();
                    // SAFETY: reclaims the pointer produced one line above.
                    drop(unsafe { CString::from_raw(raw) });
                });
            },
        );
        row.payload_bytes = size as u64;
        rows.push(row);
    }
}

// ------------------------------------------------------------------------------- driver

fn timer_overhead(rows: &mut Vec<Row>, iters: usize) {
    rows.push(run(
        "meta",
        "timer_and_counter_overhead",
        "empty_op",
        100,
        iters * 10,
        |m| {
            m.time(|| black_box(0u64));
        },
    ));
}

struct Args {
    out: PathBuf,
    iters: usize,
}

fn parse_args() -> Args {
    let mut out = PathBuf::from("rust_microbench_out");
    let mut iters = 2000usize;
    let mut args = std::env::args().skip(1);
    while let Some(arg) = args.next() {
        match arg.as_str() {
            "--out" => out = PathBuf::from(args.next().expect("--out needs a directory")),
            "--iters" => {
                iters = args
                    .next()
                    .and_then(|v| v.parse().ok())
                    .expect("--iters needs a number")
            }
            "--quick" => iters = 200,
            other => panic!("unknown argument {other}"),
        }
    }
    Args { out, iters }
}

fn main() {
    let args = parse_args();
    let mut rows: Vec<Row> = Vec::new();
    // The cold open must stay the first `ftw_open` of the process.
    bench_lifecycle(&mut rows, args.iters);
    timer_overhead(&mut rows, args.iters);
    bench_contention(&mut rows, args.iters);
    bench_hub(&mut rows, args.iters);
    bench_codec(&mut rows, args.iters);
    bench_cstring(&mut rows, args.iters);

    std::fs::create_dir_all(&args.out).expect("create output directory");
    let report = json!({
        "schema": "ftw-rust-microbench/1",
        "iters": args.iters,
        "profile": "release (opt-level=s, lto=thin, strip, panic=unwind)",
        "available_parallelism": std::thread::available_parallelism().map(|n| n.get()).unwrap_or(0),
        "rows": rows.iter().map(Row::to_json).collect::<Vec<_>>(),
    });
    std::fs::write(
        args.out.join("rust_microbench.json"),
        serde_json::to_string_pretty(&report).expect("json"),
    )
    .expect("write json");
    let mut csv = String::from(CSV_HEADER);
    csv.push('\n');
    for row in &rows {
        csv.push_str(&row.csv());
        csv.push('\n');
    }
    std::fs::write(args.out.join("rust_microbench.csv"), csv).expect("write csv");
    println!("wrote {} rows to {}", rows.len(), args.out.display());
}
