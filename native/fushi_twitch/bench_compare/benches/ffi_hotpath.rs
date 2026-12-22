//! Criterion suite for the fushi_twitch FFI hot path (statistical companion of
//! `src/bin/rust_microbench.rs`; Criterion writes estimates and confidence intervals under
//! `target/criterion/`).
//!
//! Groups: `ffi_lifecycle` (open / close), `ffi_threads` (`ftw_call` / `ftw_poll_events` at
//! 1, 2, 4, 8 threads against an unlocked direct `Arc`), `hub_poll` (`poll` versus `poll_typed`
//! for 1..256 item batches), `codec` (serde_json versus the compact binary codec) and
//! `cstring`.

use criterion::{BatchSize, BenchmarkId, Criterion, Throughput, criterion_group, criterion_main};
use fushi_twitch::chat::{
    ChatItem, EventHub, HubEvent, HubMetrics, SyntheticGenerator, TypedPollOutput,
};
use fushi_twitch::{Worker, ftw_call, ftw_close, ftw_free, ftw_open, ftw_poll_events};
use serde_json::Value;
use std::ffi::{CStr, CString};
use std::hint::black_box;
use std::sync::{Arc, Barrier};
use std::time::{Duration, Instant};
use transport_common::codec::{decode_poll, encode_poll};
use transport_common::corpus::golden_poll_outputs;

const LIGHT_CALL: &CStr = c"{\"op\":\"chat_metrics\"}";
const THREADS: [usize; 4] = [1, 2, 4, 8];

fn config() -> Criterion {
    Criterion::default()
        .sample_size(30)
        .warm_up_time(Duration::from_millis(500))
        .measurement_time(Duration::from_secs(2))
}

/// Runs `op` on `threads` threads, `iters` total iterations split evenly, and returns the wall
/// time of the slowest thread (what a Criterion `iter_custom` sample needs).
fn timed_threads<F: Fn() + Sync>(threads: usize, iters: u64, op: F) -> Duration {
    let per_thread = (iters as usize / threads).max(1);
    let barrier = Barrier::new(threads);
    let mut slowest = Duration::ZERO;
    std::thread::scope(|scope| {
        let handles: Vec<_> = (0..threads)
            .map(|_| {
                let barrier = &barrier;
                let op = &op;
                scope.spawn(move || {
                    barrier.wait();
                    let started = Instant::now();
                    for _ in 0..per_thread {
                        op();
                    }
                    started.elapsed()
                })
            })
            .collect();
        for handle in handles {
            slowest = slowest.max(handle.join().expect("benchmark thread"));
        }
    });
    // Normalize to the requested iteration count so Criterion's per-iteration time is right.
    slowest.mul_f64(iters as f64 / (per_thread * threads) as f64)
}

fn lifecycle(c: &mut Criterion) {
    let mut group = c.benchmark_group("ffi_lifecycle");
    group.sample_size(10);
    group.bench_function("ftw_open_warm", |b| {
        b.iter_custom(|iters| {
            let mut total = Duration::ZERO;
            for _ in 0..iters {
                let started = Instant::now();
                let worker = ftw_open();
                total += started.elapsed();
                // SAFETY: `worker` was returned by `ftw_open` and is closed once.
                unsafe { ftw_close(worker) };
            }
            total
        })
    });
    group.bench_function("ftw_close_idle", |b| {
        b.iter_custom(|iters| {
            let mut total = Duration::ZERO;
            for _ in 0..iters {
                let worker = ftw_open();
                let started = Instant::now();
                // SAFETY: as above.
                unsafe { ftw_close(worker) };
                total += started.elapsed();
            }
            total
        })
    });
    group.finish();
}

fn threads(c: &mut Criterion) {
    let worker = ftw_open();
    let handle = worker as usize;
    let hub = Arc::new(EventHub::new(256, 64, 33));
    let mut group = c.benchmark_group("ffi_threads");
    for count in THREADS {
        group.bench_with_input(
            BenchmarkId::new("ftw_call_chat_metrics", count),
            &count,
            |b, &n| {
                b.iter_custom(|iters| {
                    timed_threads(n, iters, || unsafe {
                        let out = ftw_call(handle as *const Worker, LIGHT_CALL.as_ptr());
                        black_box(out);
                        ftw_free(out);
                    })
                })
            },
        );
        group.bench_with_input(
            BenchmarkId::new("ftw_poll_events_idle", count),
            &count,
            |b, &n| {
                b.iter_custom(|iters| {
                    timed_threads(n, iters, || unsafe {
                        let out = ftw_poll_events(handle as *const Worker, 8);
                        black_box(out);
                        ftw_free(out);
                    })
                })
            },
        );
        group.bench_with_input(
            BenchmarkId::new("baseline_direct_arc_poll_idle", count),
            &count,
            |b, &n| {
                b.iter_custom(|iters| {
                    timed_threads(n, iters, || {
                        let hub = black_box(hub.clone());
                        black_box(hub.poll(0, 8).to_json().to_string());
                    })
                })
            },
        );
    }
    group.finish();
    // SAFETY: `worker` was returned by `ftw_open` and is closed once.
    unsafe { ftw_close(worker) };
}

fn hub_poll(c: &mut Criterion) {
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
    let mut group = c.benchmark_group("hub_poll");
    for n in [1usize, 4, 16, 64, 256] {
        group.throughput(Throughput::Elements(n as u64));
        group.bench_with_input(BenchmarkId::new("poll_json_value", n), &n, |b, &n| {
            b.iter_batched(
                || loaded(n),
                |hub| black_box(hub.poll(0, 64)),
                BatchSize::SmallInput,
            )
        });
        group.bench_with_input(BenchmarkId::new("poll_json_string", n), &n, |b, &n| {
            b.iter_batched(
                || loaded(n),
                |hub| black_box(hub.poll(0, 64).to_json().to_string()),
                BatchSize::SmallInput,
            )
        });
        group.bench_with_input(BenchmarkId::new("poll_typed", n), &n, |b, &n| {
            b.iter_batched(
                || loaded(n),
                |hub| black_box(hub.poll_typed(0, 64)),
                BatchSize::SmallInput,
            )
        });
        group.bench_with_input(BenchmarkId::new("poll_typed_binary", n), &n, |b, &n| {
            b.iter_batched(
                || loaded(n),
                |hub| {
                    let out = hub.poll_typed(0, 64);
                    let mut buf = Vec::with_capacity(256);
                    encode_poll(&out, &mut buf);
                    black_box(buf)
                },
                BatchSize::SmallInput,
            )
        });
    }
    group.finish();
}

fn codec(c: &mut Criterion) {
    let items: Vec<ChatItem> = golden_poll_outputs()
        .into_iter()
        .flat_map(|out| out.events)
        .filter_map(|event| match event {
            HubEvent::ChatBatch { items, .. } => Some(items),
            _ => None,
        })
        .flatten()
        .collect();
    let mut group = c.benchmark_group("codec");
    for n in [1usize, 16, 64, 256] {
        let output = TypedPollOutput {
            events: vec![HubEvent::ChatBatch {
                session_id: "chat-1".into(),
                generation: 1,
                items: items.iter().cycle().take(n).cloned().collect(),
            }],
            metrics: HubMetrics::default(),
            next_poll_ms: 16,
            active: true,
        };
        let json_text = serde_json::to_string(&output).expect("json");
        let mut binary = Vec::new();
        encode_poll(&output, &mut binary);
        group.throughput(Throughput::Bytes(json_text.len() as u64));
        group.bench_with_input(BenchmarkId::new("json_encode", n), &n, |b, _| {
            b.iter(|| black_box(serde_json::to_string(&output)))
        });
        group.bench_with_input(BenchmarkId::new("json_decode_value", n), &n, |b, _| {
            b.iter(|| black_box(serde_json::from_str::<Value>(&json_text)))
        });
        group.throughput(Throughput::Bytes(binary.len() as u64));
        group.bench_with_input(BenchmarkId::new("binary_encode", n), &n, |b, _| {
            b.iter(|| {
                let mut buf = Vec::with_capacity(256);
                encode_poll(&output, &mut buf);
                black_box(buf)
            })
        });
        group.bench_with_input(BenchmarkId::new("binary_decode", n), &n, |b, _| {
            b.iter(|| black_box(decode_poll(&binary)))
        });
    }
    group.finish();
}

fn cstring(c: &mut Criterion) {
    let mut group = c.benchmark_group("cstring");
    for size in [256usize, 4 * 1024, 64 * 1024, 1024 * 1024] {
        let text = "x".repeat(size);
        group.throughput(Throughput::Bytes(size as u64));
        group.bench_with_input(BenchmarkId::new("alloc_copy_free", size), &size, |b, _| {
            b.iter_batched(
                || text.clone(),
                |owned| {
                    let c = CString::new(owned).expect("no NUL");
                    // SAFETY: the pointer comes straight from `into_raw` and is reclaimed once.
                    drop(unsafe { CString::from_raw(c.into_raw()) });
                },
                BatchSize::SmallInput,
            )
        });
    }
    group.finish();
}

criterion_group! {
    name = benches;
    config = config();
    targets = lifecycle, threads, hub_poll, codec, cstring
}
criterion_main!(benches);
