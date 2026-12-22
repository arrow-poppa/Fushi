//! The credit-gated emitter behind variant C.
//!
//! flutter_rust_bridge's `StreamSink::add` never blocks and never reports backpressure: if
//! Rust produces faster than Dart consumes, the Dart-side stream buffer would grow without
//! bound and the hub would never shed, so `resyncRequired` could not happen. To make C
//! behave like A / B / B2, emission is gated by one credit (`max_in_flight_batches = 1`):
//!
//! 1. the emitter acquires the credit (waiting counts as a `credit_wait`),
//! 2. it polls the hub until a poll yields events (no credit is consumed by empty polls),
//! 3. it hands that single batch to the sink and does **not** poll again,
//! 4. Dart consumes the batch and calls `ack_batch`, which returns the credit.
//!
//! While step 1 blocks, the hub keeps accepting pushes and sheds oldest-first, so the load that
//! the consumer cannot absorb is dropped inside `EventHub` and surfaces as `droppedMessages`
//! and `resyncRequired`, as in the polling variants. `max_in_flight` is tracked by
//! [`Telemetry`](transport_common::driver::Telemetry) and must never exceed 1.

use fushi_twitch::chat::TypedPollOutput;
use std::collections::HashMap;
use std::sync::atomic::{AtomicBool, Ordering::*};
use std::sync::mpsc::{Sender, channel};
use std::sync::{Arc, Mutex, MutexGuard, OnceLock};
use std::time::{Duration, Instant};
use tokio::runtime::{Builder, Runtime};
use tokio::sync::{Notify, Semaphore};
use transport_common::driver::{Ctx, SAMPLE_ENCODE, SAMPLE_POLL, lookup, now_us};

/// One shared multi-thread runtime for every emitter of the process.
fn runtime() -> &'static Runtime {
    static RUNTIME: OnceLock<Runtime> = OnceLock::new();
    RUNTIME.get_or_init(|| {
        Builder::new_multi_thread()
            .worker_threads(2)
            .thread_name("bench-frb")
            .enable_time()
            .build()
            .expect("tokio runtime")
    })
}

struct Gate {
    ctx: Arc<Ctx>,
    credits: Semaphore,
    wake: Notify,
    stop: Notify,
    stopped: AtomicBool,
}

fn gates() -> &'static Mutex<HashMap<u64, Arc<Gate>>> {
    static GATES: OnceLock<Mutex<HashMap<u64, Arc<Gate>>>> = OnceLock::new();
    GATES.get_or_init(|| Mutex::new(HashMap::new()))
}

fn lock<T>(mutex: &Mutex<T>) -> MutexGuard<'_, T> {
    mutex
        .lock()
        .unwrap_or_else(|poisoned| poisoned.into_inner())
}

/// Signals the shutdown hook when the emitter task ends, whatever path it leaves by.
struct DoneGuard {
    ctx_id: u64,
    gate: Arc<Gate>,
    tx: Sender<()>,
}

impl Drop for DoneGuard {
    fn drop(&mut self) {
        {
            let mut map = lock(gates());
            if map
                .get(&self.ctx_id)
                .is_some_and(|cur| Arc::ptr_eq(cur, &self.gate))
            {
                map.remove(&self.ctx_id);
            }
        }
        let _ = self.tx.send(());
    }
}

/// Starts the emitter of context `ctx_id`. `emit` receives each batch and the emit timestamp
/// (benchmark clock, microseconds) and returns `false` when the stream is gone.
pub fn start<F>(ctx_id: u64, max_events: u32, emit: F) -> anyhow::Result<()>
where
    F: Fn(&TypedPollOutput, u64) -> bool + Send + Sync + 'static,
{
    let ctx = lookup(ctx_id).ok_or_else(|| anyhow::anyhow!("unknown benchmark context"))?;
    if ctx.is_closed() {
        return Err(anyhow::anyhow!("benchmark context already closed"));
    }
    let gate = Arc::new(Gate {
        ctx: ctx.clone(),
        credits: Semaphore::new(1),
        wake: Notify::new(),
        stop: Notify::new(),
        stopped: AtomicBool::new(false),
    });
    if lock(gates()).insert(ctx_id, gate.clone()).is_some() {
        return Err(anyhow::anyhow!(
            "an emitter is already running for this context"
        ));
    }
    // `notify_one` keeps one permit, so a push between "poll returned empty" and "await the
    // wakeup" cannot be lost, and any number of pushes coalesce into one wakeup.
    let wake = gate.clone();
    ctx.notifier
        .set_hook(Arc::new(move || wake.wake.notify_one()));
    let (done_tx, done_rx) = channel::<()>();
    let done_gate = gate.clone();
    let task_gate = gate.clone();
    runtime().spawn(async move {
        let _done = DoneGuard {
            ctx_id,
            gate: done_gate,
            tx: done_tx,
        };
        run(task_gate, max_events, emit).await;
    });
    let hook_gate = gate;
    ctx.add_shutdown_hook(Box::new(move || {
        hook_gate.stopped.store(true, Release);
        hook_gate.credits.close();
        hook_gate.stop.notify_one();
        hook_gate.wake.notify_one();
        let _ = done_rx.recv_timeout(Duration::from_secs(2));
        lock(gates()).remove(&hook_gate.ctx.id);
    }));
    Ok(())
}

/// Returns the credit after Dart consumed one batch. A stray acknowledgement (nothing in
/// flight) is ignored, so the number of credits can never exceed one.
pub fn ack(ctx_id: u64) {
    let gate = lock(gates()).get(&ctx_id).cloned();
    if let Some(gate) = gate {
        if gate.ctx.tel.leave_in_flight() {
            gate.credits.add_permits(1);
        }
    }
}

/// Stops the emitter of `ctx_id` without closing the context.
pub fn stop(ctx_id: u64) {
    let gate = lock(gates()).get(&ctx_id).cloned();
    if let Some(gate) = gate {
        gate.stopped.store(true, Release);
        gate.credits.close();
        gate.stop.notify_one();
        gate.wake.notify_one();
    }
}

async fn run<F>(gate: Arc<Gate>, max_events: u32, emit: F)
where
    F: Fn(&TypedPollOutput, u64) -> bool + Send + Sync + 'static,
{
    let ctx = gate.ctx.clone();
    loop {
        // Step 1: the credit. Waiting here is what keeps the hub from being drained.
        if gate.credits.available_permits() == 0 {
            ctx.tel
                .credit_waits
                .fetch_add(1, std::sync::atomic::Ordering::Relaxed);
        }
        let permit = tokio::select! {
            permit = gate.credits.acquire() => permit,
            _ = gate.stop.notified() => return,
        };
        match permit {
            Ok(permit) => permit.forget(),
            Err(_) => return,
        }
        // Step 2: poll until something is deliverable.
        let output = loop {
            if gate.stopped.load(Acquire) || ctx.is_closed() {
                return;
            }
            let started = Instant::now();
            let output = ctx.hub.poll_typed(ctx.now_ms(), max_events as usize);
            ctx.tel
                .record(SAMPLE_POLL, started.elapsed().as_nanos() as u64);
            ctx.tel.polls.fetch_add(1, Release);
            if !output.events.is_empty() {
                break output;
            }
            if output.metrics.queue_depth > 0 || output.metrics.resync_required {
                // Queued but not ready (batch window): sleep until it is, never spin.
                let wait = Duration::from_millis(output.next_poll_ms.max(1));
                tokio::select! {
                    _ = tokio::time::sleep(wait) => {}
                    _ = gate.stop.notified() => return,
                }
            } else {
                tokio::select! {
                    _ = gate.wake.notified() => {}
                    _ = gate.stop.notified() => return,
                }
            }
        };
        // Step 3: hand over exactly one batch and wait for its acknowledgement.
        ctx.tel.enter_in_flight();
        let started = Instant::now();
        let delivered = emit(&output, now_us());
        ctx.tel
            .record(SAMPLE_ENCODE, started.elapsed().as_nanos() as u64);
        if !delivered {
            ctx.tel.leave_in_flight();
            return;
        }
    }
}
