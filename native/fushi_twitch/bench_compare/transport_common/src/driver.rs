//! The benchmark context shared by every variant: one `EventHub`, a deterministic producer
//! thread, telemetry, and the coalescing wakeup state machine.
//!
//! # Coalescing wakeup protocol (B, B2; C uses the same gate with a `Notify` hook)
//!
//! `pending` is true while a wakeup is outstanding or Dart is draining.
//!
//! * Producer, after every push: `notify()`. If `pending.swap(true)` was already true the push
//!   is *coalesced* (counted, nothing posted); on the false -> true edge exactly one `int64` is
//!   posted. So the number of messages in flight on the port never exceeds one.
//! * Dart, on a wakeup: polls; while the poll leaves queued items it re-polls after
//!   `nextPollMs` (a timer, not another wakeup). Only when a poll leaves the hub empty does it
//!   call [`Ctx::rearm`].
//! * `rearm` clears `pending` with `swap(false, AcqRel)` **before** the final non-empty
//!   re-check. A push that raced with the clear is therefore seen by the re-check (the AcqRel
//!   swap synchronizes with the producer's earlier swap, and the hub mutex orders the data),
//!   and a push after the clear sees `pending == false` and posts itself. No wakeup is lost.
//! * `close()` takes the port mutex and marks the slot closed; every post happens under that
//!   mutex and re-checks the flag, so after `close()` returns nothing can be posted anymore.

use crate::alloc;
use crate::corpus;
use crate::dart_port::{DartPort, PostCObjectFn};
use crate::stats::{self, Summary};
use fushi_twitch::chat::{ChatItem, EventHub, SyntheticGenerator};
use serde_json::{Value, json};
use std::collections::HashMap;
use std::sync::atomic::{AtomicBool, AtomicI64, AtomicU64, Ordering::*};
use std::sync::{Arc, Mutex, MutexGuard, OnceLock};
use std::thread::JoinHandle;
use std::time::{Duration, Instant};

/// Maximum recorded per-poll samples per kind (4 bytes each).
const SAMPLE_CAP: usize = 2_000_000;

fn lock<T>(mutex: &Mutex<T>) -> MutexGuard<'_, T> {
    mutex
        .lock()
        .unwrap_or_else(|poisoned| poisoned.into_inner())
}

fn epoch() -> Instant {
    static EPOCH: OnceLock<Instant> = OnceLock::new();
    *EPOCH.get_or_init(Instant::now)
}

/// Microseconds on the process-wide monotonic benchmark clock (`bc_now_us` in the ABI).
pub fn now_us() -> u64 {
    epoch().elapsed().as_micros() as u64
}

// ---------------------------------------------------------------------------- telemetry

pub const SAMPLE_POLL: u32 = 0;
pub const SAMPLE_ENCODE: u32 = 1;

#[derive(Default)]
pub struct Telemetry {
    pub pushed: AtomicU64,
    pub polls: AtomicU64,
    pub credit_waits: AtomicU64,
    pub in_flight: AtomicI64,
    pub max_in_flight: AtomicI64,
    pub rearm_reposts: AtomicU64,
    pub sample_overflow: AtomicU64,
    poll_ns: Mutex<Vec<u32>>,
    encode_ns: Mutex<Vec<u32>>,
}

impl Telemetry {
    pub fn record(&self, kind: u32, ns: u64) {
        let target = if kind == SAMPLE_POLL {
            &self.poll_ns
        } else {
            &self.encode_ns
        };
        let mut samples = lock(target);
        if samples.len() < SAMPLE_CAP {
            samples.push(ns.min(u32::MAX as u64) as u32);
        } else {
            self.sample_overflow.fetch_add(1, Relaxed);
        }
    }

    pub fn summary(&self, kind: u32) -> Summary {
        let target = if kind == SAMPLE_POLL {
            &self.poll_ns
        } else {
            &self.encode_ns
        };
        let mut copy: Vec<u64> = lock(target).iter().map(|&v| u64::from(v)).collect();
        stats::summarize(&mut copy)
    }

    pub fn reset_samples(&self) {
        lock(&self.poll_ns).clear();
        lock(&self.encode_ns).clear();
    }

    /// Marks one batch handed to the consumer (C): the credit gate must keep this at most 1.
    pub fn enter_in_flight(&self) {
        let now = self.in_flight.fetch_add(1, AcqRel) + 1;
        self.max_in_flight.fetch_max(now, Relaxed);
    }

    /// `true` when a batch was actually in flight (a stray acknowledgement returns `false`).
    pub fn leave_in_flight(&self) -> bool {
        self.in_flight
            .fetch_update(AcqRel, Acquire, |v| if v > 0 { Some(v - 1) } else { None })
            .is_ok()
    }
}

// ----------------------------------------------------------------------------- notifier

struct PortSlot {
    port: Option<DartPort>,
    closed: bool,
}

type Hook = Arc<dyn Fn() + Send + Sync>;

/// The gate in front of every wakeup (see the module docs).
pub struct Notifier {
    pending: AtomicBool,
    active: AtomicBool,
    has_port: AtomicBool,
    has_hook: AtomicBool,
    slot: Mutex<PortSlot>,
    hook: Mutex<Option<Hook>>,
    pub wakeups_posted: AtomicU64,
    pub wakeups_coalesced: AtomicU64,
    pub wakeups_post_failed: AtomicU64,
    pub wakeups_suppressed_closed: AtomicU64,
    pub hook_calls: AtomicU64,
}

impl Notifier {
    fn new() -> Self {
        Self {
            pending: AtomicBool::new(false),
            active: AtomicBool::new(true),
            has_port: AtomicBool::new(false),
            has_hook: AtomicBool::new(false),
            slot: Mutex::new(PortSlot {
                port: None,
                closed: false,
            }),
            hook: Mutex::new(None),
            wakeups_posted: AtomicU64::new(0),
            wakeups_coalesced: AtomicU64::new(0),
            wakeups_post_failed: AtomicU64::new(0),
            wakeups_suppressed_closed: AtomicU64::new(0),
            hook_calls: AtomicU64::new(0),
        }
    }

    /// Registers the Dart port. `false` when `post` is null or the slot is already closed.
    pub fn attach_port(&self, post: Option<PostCObjectFn>, port: i64) -> bool {
        let mut slot = lock(&self.slot);
        if slot.closed {
            return false;
        }
        match DartPort::new(post, port) {
            Some(dart) => {
                slot.port = Some(dart);
                self.has_port.store(true, Release);
                true
            }
            None => false,
        }
    }

    /// Variant C: a callback that wakes the emitter task (already coalescing by itself).
    pub fn set_hook(&self, hook: Hook) {
        let slot = lock(&self.slot);
        if slot.closed {
            return;
        }
        *lock(&self.hook) = Some(hook);
        self.has_hook.store(true, Release);
    }

    pub fn set_active(&self, active: bool) {
        self.active.store(active, Release);
    }

    pub fn is_active(&self) -> bool {
        self.active.load(Acquire)
    }

    /// Called after every push that made the hub non-empty.
    pub fn notify(&self) {
        if !self.active.load(Acquire) {
            return;
        }
        if self.has_hook.load(Acquire) {
            let hook = lock(&self.hook).clone();
            if let Some(hook) = hook {
                self.hook_calls.fetch_add(1, Relaxed);
                hook();
            }
        }
        if !self.has_port.load(Acquire) {
            return;
        }
        if self.pending.swap(true, AcqRel) {
            self.wakeups_coalesced.fetch_add(1, Relaxed);
            return;
        }
        self.post();
    }

    fn post(&self) {
        let slot = lock(&self.slot);
        match (&slot.port, slot.closed) {
            (Some(port), false) => {
                if port.post_int(now_us() as i64) {
                    self.wakeups_posted.fetch_add(1, Relaxed);
                } else {
                    // Receiver gone: allow a later attempt, never queue anything.
                    self.wakeups_post_failed.fetch_add(1, Relaxed);
                    self.pending.store(false, Release);
                }
            }
            _ => {
                self.wakeups_suppressed_closed.fetch_add(1, Relaxed);
            }
        }
    }

    /// Clears `pending` before the caller's final non-empty re-check.
    fn clear_pending(&self) {
        self.pending.swap(false, AcqRel);
    }

    /// After this returns no wakeup can be posted anymore.
    pub fn close(&self) {
        self.active.store(false, Release);
        let mut slot = lock(&self.slot);
        slot.closed = true;
        slot.port = None;
        self.has_port.store(false, Release);
        *lock(&self.hook) = None;
        self.has_hook.store(false, Release);
    }
}

// -------------------------------------------------------------------------------- ctx

struct Producer {
    stop: Arc<AtomicBool>,
    handle: JoinHandle<()>,
}

/// Shape of the producer load.
#[derive(Debug, Clone, Copy)]
pub struct Load {
    pub rate_per_sec: u32,
    /// `0` = sustained at `rate_per_sec`; otherwise alternate `burst_on_ms` at the rate with
    /// `burst_off_ms` of silence.
    pub burst_on_ms: u32,
    pub burst_off_ms: u32,
    /// Stop after this many messages (`0` = until stopped).
    pub total: u64,
    /// Push one retained item (a deletion) after every N-th message (`0` = never). Retained
    /// overflow is the only thing that raises `resyncRequired`, so the stress scenarios use it.
    pub retained_every: u32,
}

pub struct Ctx {
    pub id: u64,
    pub hub: Arc<EventHub>,
    pub tel: Telemetry,
    pub notifier: Notifier,
    pub seed: u64,
    generation: AtomicU64,
    closed: AtomicBool,
    producer: Mutex<Option<Producer>>,
    generator: Mutex<SyntheticGenerator>,
    hooks: Mutex<Option<Vec<Box<dyn FnOnce() + Send>>>>,
}

fn registry() -> &'static Mutex<HashMap<u64, Arc<Ctx>>> {
    static REGISTRY: OnceLock<Mutex<HashMap<u64, Arc<Ctx>>>> = OnceLock::new();
    REGISTRY.get_or_init(|| Mutex::new(HashMap::new()))
}

static NEXT_ID: AtomicU64 = AtomicU64::new(1);

pub fn lookup(id: u64) -> Option<Arc<Ctx>> {
    lock(registry()).get(&id).cloned()
}

pub fn active_context_count() -> usize {
    lock(registry()).len()
}

impl Ctx {
    /// Creates a context with an active session and registers it under a fresh id.
    pub fn open(
        queue_capacity: usize,
        retained_capacity: usize,
        window_ms: u64,
        seed: u64,
        unclamped: bool,
    ) -> Arc<Ctx> {
        let hub = if unclamped {
            EventHub::new_unclamped(queue_capacity, retained_capacity, window_ms)
        } else {
            EventHub::new(queue_capacity, retained_capacity, window_ms)
        };
        let generation = hub.begin_session(corpus::GOLDEN_CHANNEL);
        let ctx = Arc::new(Ctx {
            id: NEXT_ID.fetch_add(1, Relaxed),
            hub: Arc::new(hub),
            tel: Telemetry::default(),
            notifier: Notifier::new(),
            seed,
            generation: AtomicU64::new(generation),
            closed: AtomicBool::new(false),
            producer: Mutex::new(None),
            generator: Mutex::new(SyntheticGenerator::new(seed)),
            hooks: Mutex::new(Some(Vec::new())),
        });
        lock(registry()).insert(ctx.id, ctx.clone());
        ctx
    }

    pub fn now_ms(&self) -> u64 {
        now_us() / 1000
    }

    pub fn is_closed(&self) -> bool {
        self.closed.load(Acquire)
    }

    pub fn generation(&self) -> u64 {
        self.generation.load(Acquire)
    }

    /// Runs `hook` once during [`shutdown`](Self::shutdown), after the producer stopped,
    /// or immediately if this context has already shut down.
    pub fn add_shutdown_hook(&self, hook: Box<dyn FnOnce() + Send>) {
        let immediate = {
            let mut slot = lock(&self.hooks);
            match slot.as_mut() {
                Some(hooks) => {
                    hooks.push(hook);
                    None
                }
                None => Some(hook),
            }
        };
        if let Some(hook) = immediate {
            hook();
        }
    }

    /// True while something is queued or latched, i.e. a poll can still produce events.
    pub fn has_pending(&self) -> bool {
        let m = self.hub.metrics();
        m.queue_depth > 0 || m.resync_required
    }

    /// Dart found the hub empty after a poll: re-enable wakeups, then re-check (see the module
    /// docs for why the clear comes first).
    pub fn rearm(&self) {
        self.notifier.clear_pending();
        if self.has_pending() {
            self.tel.rearm_reposts.fetch_add(1, Relaxed);
            self.notifier.notify();
        }
    }

    // ----------------------------------------------------------------- session control

    pub fn begin_session(&self) -> u64 {
        let generation = self.hub.begin_session(corpus::GOLDEN_CHANNEL);
        self.generation.store(generation, Release);
        generation
    }

    pub fn end_session(&self, reason: Option<&str>) {
        self.hub
            .end_session(self.generation(), reason, self.now_ms());
        self.notifier.notify();
    }

    pub fn golden_phase(&self, phase: u32) -> u32 {
        let count = corpus::apply_golden(&self.hub, self.generation(), phase);
        self.notifier.notify();
        count
    }

    // -------------------------------------------------------------------------- push

    /// Pushes `count` stamped messages right now (a synchronous burst).
    pub fn push_burst(&self, count: u32) -> u32 {
        for _ in 0..count {
            self.push_one();
        }
        count
    }

    fn push_deletion(&self, n: u64) {
        let key = format!("del-{n}");
        let item = ChatItem::Deletion {
            message_id: format!("m-{n}"),
            user_id: None,
            login: None,
        };
        self.hub
            .push_chat_item(self.generation(), &key, item, self.now_ms());
        self.notifier.notify();
    }

    fn push_one(&self) {
        let stamp = now_us();
        let message = lock(&self.generator).next_message(stamp);
        let key = message.id.clone();
        self.hub
            .push_message(self.generation(), &key, message, stamp / 1000);
        self.tel.pushed.fetch_add(1, Relaxed);
        self.notifier.notify();
    }

    // ---------------------------------------------------------------------- producer

    fn spawn_producer<F>(self: &Arc<Self>, run: F) -> bool
    where
        F: FnOnce(Arc<Ctx>, Arc<AtomicBool>) + Send + 'static,
    {
        let mut slot = lock(&self.producer);
        if slot.is_some() || self.is_closed() {
            return false;
        }
        let stop = Arc::new(AtomicBool::new(false));
        let ctx = self.clone();
        let flag = stop.clone();
        let handle = std::thread::Builder::new()
            .name("bench-producer".into())
            .spawn(move || run(ctx, flag));
        match handle {
            Ok(handle) => {
                *slot = Some(Producer { stop, handle });
                true
            }
            Err(_) => false,
        }
    }

    /// Starts the rate producer. `false` when one is already running or the spawn failed.
    pub fn start_producer(self: &Arc<Self>, load: Load) -> bool {
        self.spawn_producer(move |ctx, stop| {
            let start = Instant::now();
            let mut sent: u64 = 0;
            while !stop.load(Acquire) {
                let due = due_count(&load, start.elapsed().as_micros() as u64);
                let target = if load.total > 0 {
                    due.min(load.total)
                } else {
                    due
                };
                while sent < target {
                    ctx.push_one();
                    sent += 1;
                    if load.retained_every > 0
                        && sent.is_multiple_of(u64::from(load.retained_every))
                    {
                        ctx.push_deletion(sent);
                    }
                    if sent.is_multiple_of(64) && stop.load(Acquire) {
                        return;
                    }
                }
                if load.total > 0 && sent >= load.total {
                    return;
                }
                std::thread::sleep(Duration::from_micros(250));
            }
        })
    }

    /// Starts the staggered single-message producer used by the lost-wakeup stress: `count`
    /// messages, each followed by a deterministic pseudo-random gap of `0..=max_gap_us`.
    pub fn start_staggered(self: &Arc<Self>, count: u32, max_gap_us: u32, seed: u64) -> bool {
        self.spawn_producer(move |ctx, stop| {
            let mut state = seed ^ 0x9E37_79B9_7F4A_7C15;
            for _ in 0..count {
                if stop.load(Acquire) {
                    return;
                }
                ctx.push_one();
                state = state.wrapping_add(0x9E37_79B9_7F4A_7C15);
                let mut z = state;
                z = (z ^ (z >> 30)).wrapping_mul(0xBF58_476D_1CE4_E5B9);
                z = (z ^ (z >> 27)).wrapping_mul(0x94D0_49BB_1331_11EB);
                z ^= z >> 31;
                let gap = z % (u64::from(max_gap_us) + 1);
                if gap > 0 {
                    std::thread::sleep(Duration::from_micros(gap));
                }
            }
        })
    }

    pub fn producer_running(&self) -> bool {
        lock(&self.producer)
            .as_ref()
            .is_some_and(|p| !p.handle.is_finished())
    }

    /// Stops and joins the producer thread (a no-op when none exists).
    pub fn stop_producer(&self) {
        let producer = lock(&self.producer).take();
        if let Some(producer) = producer {
            producer.stop.store(true, Release);
            let _ = producer.handle.join();
        }
    }

    /// Stops everything this context owns. After it returns: no producer thread, no wakeup can
    /// be posted, shutdown hooks ran. Safe to call twice.
    pub fn shutdown(&self) {
        if self.closed.swap(true, AcqRel) {
            return;
        }
        self.notifier.close();
        self.stop_producer();
        let hooks = lock(&self.hooks).take().unwrap_or_default();
        for hook in hooks {
            hook();
        }
    }

    /// Shuts the context down and removes it from the registry.
    pub fn close(id: u64) -> bool {
        let ctx = lock(registry()).remove(&id);
        match ctx {
            Some(ctx) => {
                ctx.shutdown();
                true
            }
            None => false,
        }
    }

    // --------------------------------------------------------------------------- stats

    pub fn stats_json(&self) -> Value {
        let m = self.hub.metrics();
        let a = alloc::snapshot();
        json!({
            "ctx": self.id,
            "now_us": now_us(),
            "pushed": self.tel.pushed.load(Relaxed),
            "polls": self.tel.polls.load(Acquire),
            "wakeups_posted": self.notifier.wakeups_posted.load(Relaxed),
            "wakeups_coalesced": self.notifier.wakeups_coalesced.load(Relaxed),
            "wakeups_post_failed": self.notifier.wakeups_post_failed.load(Relaxed),
            "wakeups_suppressed_closed": self.notifier.wakeups_suppressed_closed.load(Relaxed),
            "emitter_wakeups": self.notifier.hook_calls.load(Relaxed),
            "rearm_reposts": self.tel.rearm_reposts.load(Relaxed),
            "credit_waits": self.tel.credit_waits.load(Relaxed),
            "in_flight": self.tel.in_flight.load(Relaxed),
            "max_in_flight": self.tel.max_in_flight.load(Relaxed),
            "sample_overflow": self.tel.sample_overflow.load(Relaxed),
            "dropped_messages": m.dropped_messages,
            "dropped_retained": m.dropped_retained,
            "resync_epochs": m.resync_epochs,
            "resync_required": m.resync_required,
            "queue_depth": m.queue_depth,
            "max_queue_depth": m.max_queue_depth,
            "delivered": m.delivered,
            "batches_emitted": m.batches_emitted,
            "events_processed": m.events_processed,
            "alloc": {
                "alloc_count": a.alloc_count,
                "dealloc_count": a.dealloc_count,
                "realloc_count": a.realloc_count,
                "bytes_allocated": a.bytes_allocated,
                "live_bytes": a.live_bytes,
                "peak_live_bytes": a.peak_live_bytes,
            },
        })
    }
}

/// Cumulative number of messages due after `elapsed_us` for `load`.
pub fn due_count(load: &Load, elapsed_us: u64) -> u64 {
    let rate = u64::from(load.rate_per_sec);
    if load.burst_on_ms == 0 {
        return elapsed_us.saturating_mul(rate) / 1_000_000;
    }
    let on_us = u64::from(load.burst_on_ms) * 1000;
    let cycle_us = on_us + u64::from(load.burst_off_ms) * 1000;
    let full_cycles = elapsed_us / cycle_us;
    let in_cycle = (elapsed_us % cycle_us).min(on_us);
    full_cycles * (on_us * rate / 1_000_000) + in_cycle * rate / 1_000_000
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn sustained_and_burst_schedules_count_messages_exactly() {
        let sustained = Load {
            rate_per_sec: 1000,
            burst_on_ms: 0,
            burst_off_ms: 0,
            total: 0,
            retained_every: 0,
        };
        assert_eq!(due_count(&sustained, 1_000_000), 1000);
        assert_eq!(due_count(&sustained, 2_500), 2);
        let burst = Load {
            rate_per_sec: 1000,
            burst_on_ms: 100,
            burst_off_ms: 400,
            total: 0,
            retained_every: 0,
        };
        // One cycle (500 ms) delivers 100 messages, all of them in its first 100 ms.
        assert_eq!(due_count(&burst, 50_000), 50);
        assert_eq!(due_count(&burst, 100_000), 100);
        assert_eq!(due_count(&burst, 450_000), 100);
        assert_eq!(due_count(&burst, 500_000), 100);
        assert_eq!(due_count(&burst, 550_000), 150);
        assert_eq!(due_count(&burst, 1_000_000), 200);
    }

    #[test]
    fn coalescing_posts_once_until_rearmed() {
        use crate::dart_port::testing::{POSTED, fake_post};
        let ctx = Ctx::open(64, 16, 0, 1, true);
        assert!(
            ctx.notifier
                .attach_port(Some(fake_post), 7_100_000 + ctx.id as i64)
        );
        let port = 7_100_000 + ctx.id as i64;
        let posted = || {
            POSTED
                .lock()
                .unwrap()
                .iter()
                .filter(|(p, _)| *p == port)
                .count()
        };
        ctx.push_burst(5);
        assert_eq!(posted(), 1, "five pushes, one wakeup");
        assert_eq!(ctx.notifier.wakeups_coalesced.load(Relaxed), 4);
        // Draining everything and re-arming with an empty hub posts nothing.
        let out = ctx.hub.poll_typed(ctx.now_ms(), 64);
        assert!(!out.events.is_empty());
        ctx.rearm();
        assert_eq!(posted(), 1);
        // The next push is a fresh false -> true edge.
        ctx.push_burst(1);
        assert_eq!(posted(), 2);
        // A rearm that finds queued items re-posts at once (the race the protocol closes).
        ctx.rearm();
        assert_eq!(posted(), 3);
        Ctx::close(ctx.id);
        ctx.push_burst(3);
        assert_eq!(posted(), 3, "nothing is posted after close");
    }

    #[test]
    fn shutdown_joins_the_producer_and_runs_hooks_once() {
        let ctx = Ctx::open(64, 16, 0, 2, true);
        assert!(ctx.start_producer(Load {
            rate_per_sec: 2000,
            burst_on_ms: 0,
            burst_off_ms: 0,
            total: 0,
            retained_every: 0,
        }));
        assert!(!ctx.start_producer(Load {
            rate_per_sec: 1,
            burst_on_ms: 0,
            burst_off_ms: 0,
            total: 0,
            retained_every: 0,
        }));
        let ran = Arc::new(AtomicU64::new(0));
        let seen = ran.clone();
        ctx.add_shutdown_hook(Box::new(move || {
            seen.fetch_add(1, Relaxed);
        }));
        std::thread::sleep(Duration::from_millis(20));
        assert!(Ctx::close(ctx.id));
        ctx.shutdown();
        assert_eq!(ran.load(Relaxed), 1);
        assert!(!ctx.producer_running());
        assert!(lookup(ctx.id).is_none());
    }
}
