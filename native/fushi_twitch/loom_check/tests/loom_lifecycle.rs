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
//!
//! Milestone 1.5c adds the `DartPort` doorbell: `src/dart_port.rs` and `src/notifier.rs` are
//! compiled in the same way, against loom's `AtomicBool` and `Mutex`, with a fake
//! `Dart_PostCObject` that counts what it is asked to post. The properties:
//!
//! * a change that races with the receiver's drain-and-rearm is either drained or announced by
//!   a second post, never left behind without a wakeup, and the doorbell never posts twice for
//!   one rearm cycle,
//! * once `close()` returned nothing is ever posted again, however the post raced with it,
//! * attach and detach racing with `close()` leave a gate that stays shut for good,
//! * a refused post (the receive port is gone) never leaves the doorbell stuck.
#![cfg(loom)]

use loom::sync::Arc;
use loom::sync::atomic::{AtomicBool, AtomicU64, AtomicUsize, Ordering};
use loom::thread;
use std::sync::atomic::{AtomicUsize as StdAtomicUsize, Ordering as StdOrdering};

/// The synchronization primitives `lifecycle.rs` and `notifier.rs` are built on, loom's flavour.
mod sync {
    pub use loom::sync::Mutex;
    pub use loom::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
}

/// The production audit counters, as no-ops: the model does not count wakeups.
#[allow(dead_code)]
mod audit {
    pub fn wakeup_posted() {}
    pub fn wakeup_coalesced() {}
    pub fn wakeup_post_failed() {}
    pub fn wakeup_suppressed_closed() {}
}

#[allow(dead_code)]
#[path = "../../src/lifecycle.rs"]
mod lifecycle;

#[allow(dead_code)]
#[path = "../../src/dart_port.rs"]
mod dart_port;

#[allow(dead_code)]
#[path = "../../src/notifier.rs"]
mod notifier;

use dart_port::DartCObject;
use lifecycle::{CLOSED, CLOSING, Lifecycle, OPEN};
use notifier::EventNotifier;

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

// ---------------------------------------------------------------- the DartPort doorbell

/// Ports below this value accept a post, ports from it on refuse it (a closed receive port).
const REFUSING: i64 = 4;

/// How often the fake `Dart_PostCObject` was called, per port. The loom tests run in parallel
/// threads of one process, so each takes a port (an index) of its own. Plain `std` atomics are
/// enough: loom runs one model thread at a time and the counters are only read between sync
/// points.
static POSTS: [StdAtomicUsize; 8] = [const { StdAtomicUsize::new(0) }; 8];

unsafe extern "C" fn fake_post(port: i64, message: *mut DartCObject) -> bool {
    // SAFETY: the notifier passes a pointer to a live message that it owns for the whole call.
    let message = unsafe { &*message };
    assert!(message.int64().is_some(), "the doorbell carries an int64");
    POSTS[port as usize].fetch_add(1, StdOrdering::SeqCst);
    port < REFUSING
}

fn posts(port: i64) -> usize {
    POSTS[port as usize].load(StdOrdering::SeqCst)
}

fn reset(port: i64) {
    POSTS[port as usize].store(0, StdOrdering::SeqCst);
}

/// The receiver drains everything and rearms while a second producer makes one more change.
/// `data` stands for the hub: the number of changes nobody polled yet, touched with `Relaxed`
/// orderings on purpose, so the synchronization has to come from the notifier itself.
#[test]
fn a_change_racing_with_the_rearm_is_either_drained_or_announced_never_lost() {
    model(|| {
        let port = 0;
        reset(port);
        let gate = Arc::new(EventNotifier::new());
        let data = Arc::new(AtomicUsize::new(0));
        assert!(gate.attach_port(Some(fake_post), port));

        // The first change rang the doorbell, and Dart is on its way to poll.
        data.fetch_add(1, Ordering::Relaxed);
        gate.notify();
        assert_eq!(posts(port), 1);

        let producer = {
            let (gate, data) = (gate.clone(), data.clone());
            thread::spawn(move || {
                data.fetch_add(1, Ordering::Relaxed);
                gate.notify();
            })
        };
        let receiver = {
            let (gate, data) = (gate.clone(), data.clone());
            thread::spawn(move || {
                let drained = data.swap(0, Ordering::Relaxed);
                gate.rearm(|| data.load(Ordering::Relaxed) != 0);
                drained
            })
        };
        producer.join().unwrap();
        let drained = receiver.join().unwrap();
        let left = data.load(Ordering::Relaxed);
        assert_eq!(
            drained + left,
            2,
            "every change is accounted for exactly once"
        );
        if left != 0 {
            assert!(
                posts(port) >= 2,
                "a change was left behind without a wakeup (drained {drained}, left {left})"
            );
        }
        assert!(posts(port) <= 2, "one doorbell per rearm cycle");
    });
}

/// `close()` takes the same mutex every post holds, so a post is either finished before it
/// returns or finds the port gone.
#[test]
fn once_close_returns_the_doorbell_never_rings_again() {
    model(|| {
        let port = 1;
        reset(port);
        let gate = Arc::new(EventNotifier::new());
        assert!(gate.attach_port(Some(fake_post), port));
        let producer = {
            let gate = gate.clone();
            thread::spawn(move || {
                gate.notify();
                gate.notify();
            })
        };
        gate.close();
        let at_close = posts(port);
        producer.join().unwrap();
        assert_eq!(
            posts(port),
            at_close,
            "a post arrived after close() returned"
        );
        assert!(!gate.attach_port(Some(fake_post), port), "closed for good");
        gate.notify();
        assert_eq!(posts(port), at_close);
    });
}

#[test]
fn attach_and_detach_racing_with_close_leave_a_gate_that_stays_shut() {
    model(|| {
        let port = 2;
        reset(port);
        let gate = Arc::new(EventNotifier::new());
        let user = {
            let gate = gate.clone();
            thread::spawn(move || {
                if gate.attach_port(Some(fake_post), port) {
                    gate.notify();
                }
                gate.detach_port();
            })
        };
        let closer = {
            let gate = gate.clone();
            thread::spawn(move || gate.close())
        };
        user.join().unwrap();
        closer.join().unwrap();
        let settled = posts(port);
        gate.notify();
        gate.rearm(|| true);
        assert_eq!(posts(port), settled, "a closed gate never posts");
        assert!(!gate.attach_port(Some(fake_post), port));
    });
}

/// A refused post clears the doorbell again. Without that, two producers racing on a dead port
/// could leave it armed forever and every later change would be coalesced into nothing.
#[test]
fn a_refused_post_never_leaves_the_doorbell_stuck() {
    model(|| {
        let port = REFUSING;
        reset(port);
        let gate = Arc::new(EventNotifier::new());
        assert!(gate.attach_port(Some(fake_post), port));
        let first = {
            let gate = gate.clone();
            thread::spawn(move || gate.notify())
        };
        let second = {
            let gate = gate.clone();
            thread::spawn(move || gate.notify())
        };
        first.join().unwrap();
        second.join().unwrap();
        let attempts = posts(port);
        assert!(
            (1..=2).contains(&attempts),
            "{attempts} attempts for two changes"
        );
        gate.notify();
        assert_eq!(
            posts(port),
            attempts + 1,
            "the doorbell was left stuck after a refused post"
        );
    });
}
