//! Model checking of the worker lifecycle gate under loom.
//!
//! `src/lifecycle.rs` is compiled into this test crate (through `#[path]`) against loom's
//! atomics, so the model runs the production code, not a copy of it. The surrounding
//! "resource" (what a worker's memory is) is a plain loom atomic flag that the closer clears
//! once the gate says nothing is in flight.
//!
//! ```text
//! cd native/fushi_twitch/loom_check
//! RUSTFLAGS="--cfg loom" cargo test --release --locked --test loom_lifecycle -- --nocapture
//! ```
//!
//! This crate is isolated from `fushi_twitch` (own `[workspace]`, own `Cargo.lock`) so that loom
//! never enters the production dependency graph.
//!
//! Loom explores interleavings of the atomic operations. It does not model tokio, sockets or
//! the Dart VM; the properties are the ones the C ABI relies on:
//!
//! * an operation admitted before `Closing` is visible always finishes before the closer may
//!   free the resource (no use after close),
//! * admission and refusal partition the callers: nobody is both, nobody is lost,
//! * exactly one `ftw_close` wins `Open -> Closing`,
//! * the generation handoff that wakes a stuck read always lets the closer finish.
#![cfg(loom)]

use loom::sync::Arc;
use loom::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use loom::thread;

/// The atomics `lifecycle.rs` is built on, loom's flavour.
mod sync {
    pub use loom::sync::atomic::{AtomicUsize, Ordering};
}

#[allow(dead_code)]
#[path = "../../src/lifecycle.rs"]
mod lifecycle;

use lifecycle::{CLOSED, CLOSING, Lifecycle, OPEN};

fn model(body: impl Fn() + Sync + Send + 'static) {
    let mut builder = loom::model::Builder::new();
    builder.preemption_bound = Some(3);
    builder.check(body);
}

#[test]
fn close_waits_for_every_admitted_operation_before_the_resource_is_freed() {
    model(|| {
        let life = Arc::new(Lifecycle::new());
        let alive = Arc::new(AtomicBool::new(true));

        let call = {
            let (life, alive) = (life.clone(), alive.clone());
            thread::spawn(move || {
                if let Some(guard) = life.enter_call() {
                    assert!(
                        alive.load(Ordering::SeqCst),
                        "call used the worker after free"
                    );
                    drop(guard);
                    true
                } else {
                    false
                }
            })
        };
        let poll = {
            let (life, alive) = (life.clone(), alive.clone());
            thread::spawn(move || {
                if let Some(guard) = life.enter_poll() {
                    assert!(
                        alive.load(Ordering::SeqCst),
                        "poll used the worker after free"
                    );
                    drop(guard);
                    true
                } else {
                    false
                }
            })
        };

        assert!(life.begin_close());
        while life.in_flight() != 0 {
            thread::yield_now();
        }
        // The "free": from here on nothing admitted may still be running.
        alive.store(false, Ordering::SeqCst);
        life.finish_close();

        let admitted = [call.join().unwrap(), poll.join().unwrap()];
        assert_eq!(life.state(), CLOSED);
        assert_eq!(life.in_flight(), 0);
        assert_eq!(life.in_flight_calls() + life.in_flight_polls(), 0);
        // Whoever was refused saw a closing worker; whoever was admitted already left.
        let _ = admitted;
    });
}

#[test]
fn an_operation_is_admitted_or_refused_never_both_and_never_lost() {
    model(|| {
        let life = Arc::new(Lifecycle::new());
        let outcomes = Arc::new(AtomicU64::new(0));

        let caller = {
            let (life, outcomes) = (life.clone(), outcomes.clone());
            thread::spawn(move || {
                let admitted = life.enter_call().is_some();
                outcomes.fetch_add(if admitted { 1 } else { 100 }, Ordering::SeqCst);
                admitted
            })
        };
        let closer = {
            let life = life.clone();
            thread::spawn(move || {
                let won = life.begin_close();
                while life.in_flight() != 0 {
                    thread::yield_now();
                }
                life.finish_close();
                won
            })
        };
        let admitted = caller.join().unwrap();
        assert!(
            closer.join().unwrap(),
            "the only closer must win the transition"
        );
        let total = outcomes.load(Ordering::SeqCst);
        assert_eq!(total, if admitted { 1 } else { 100 });
        assert_eq!(life.in_flight(), 0, "the slot is always given back");
        assert_eq!(life.state(), CLOSED);
        // After the close nobody is admitted any more.
        assert!(life.enter_call().is_none());
    });
}

#[test]
fn exactly_one_of_two_concurrent_closers_performs_the_transition() {
    model(|| {
        let life = Arc::new(Lifecycle::new());
        let first = {
            let life = life.clone();
            thread::spawn(move || life.begin_close())
        };
        let second = {
            let life = life.clone();
            thread::spawn(move || life.begin_close())
        };
        let wins = u32::from(first.join().unwrap()) + u32::from(second.join().unwrap());
        assert_eq!(wins, 1);
        assert_eq!(life.state(), CLOSING);
        life.finish_close();
        assert_eq!(life.state(), CLOSED);
    });
}

#[test]
fn the_state_never_moves_backwards_whatever_the_interleaving() {
    model(|| {
        let life = Arc::new(Lifecycle::new());
        let watcher = {
            let life = life.clone();
            thread::spawn(move || {
                let mut last = OPEN;
                for _ in 0..3 {
                    let now = life.state();
                    assert!(now >= last, "state went from {last} back to {now}");
                    last = now;
                    thread::yield_now();
                }
            })
        };
        life.begin_close();
        life.finish_close();
        watcher.join().unwrap();
        assert_eq!(life.state(), CLOSED);
    });
}

/// Models the cancel handoff: closing bumps the generation, which wakes a read that is
/// parked on it, so the closer's wait for "nothing in flight" always terminates.
#[test]
fn bumping_the_generation_always_lets_a_stuck_read_leave_so_close_finishes() {
    model(|| {
        let life = Arc::new(Lifecycle::new());
        let generation = Arc::new(AtomicU64::new(0));
        let alive = Arc::new(AtomicBool::new(true));

        let read = {
            let (life, generation, alive) = (life.clone(), generation.clone(), alive.clone());
            thread::spawn(move || {
                if let Some(guard) = life.enter_call() {
                    // A cancellable read parked until the generation moves on.
                    while generation.load(Ordering::SeqCst) == 0 {
                        thread::yield_now();
                    }
                    assert!(alive.load(Ordering::SeqCst), "the read outlived its worker");
                    drop(guard);
                }
            })
        };

        life.begin_close();
        generation.store(u64::MAX, Ordering::SeqCst);
        while life.in_flight() != 0 {
            thread::yield_now();
        }
        alive.store(false, Ordering::SeqCst);
        life.finish_close();
        read.join().unwrap();
        assert_eq!(life.state(), CLOSED);
    });
}
