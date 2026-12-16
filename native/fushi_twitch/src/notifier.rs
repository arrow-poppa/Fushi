//! The coalescing wakeup gate of the `DartPort` event transport (Variant B2, Milestone 1.5c).
//!
//! Producers (the event hub and the auth manager) call [`EventNotifier::notify`] after every
//! change that makes a poll worthwhile. Dart answers a wakeup by polling and, once a poll left
//! nothing behind, calls [`EventNotifier::rearm`] (`ftw_rearm_events`).
//!
//! # Coalescing protocol
//!
//! `pending` is true while a wakeup is outstanding or Dart is draining.
//!
//! * Producer, after every change: `notify()`. If `pending.swap(true)` already returned `true`
//!   the change is *coalesced* (counted, nothing posted); on the `false -> true` edge exactly
//!   one `int64` is posted. So the number of doorbell messages in flight never exceeds one.
//! * Dart, on a wakeup: polls. While the poll leaves queued items it polls again after the
//!   `nextPollMs` hint (a timer, not another wakeup). Only when a poll leaves nothing behind
//!   does it call `rearm`.
//! * `rearm` clears `pending` with `swap(false, AcqRel)` **before** the final "is anything
//!   pending" re-check. A change that raced with the clear is therefore seen by the re-check
//!   (the `AcqRel` swap synchronizes with the producer's earlier swap, and the hub / auth mutex
//!   orders the data), and a change after the clear sees `pending == false` and posts itself.
//!   No wakeup is lost.
//!
//! # Closing
//!
//! Every post happens while the `slot` mutex is held and re-checks the port, and
//! [`close`](EventNotifier::close) takes the same mutex, so after `close()` returns nothing can
//! be posted anymore (`ftw_close` calls it right after it started closing the worker). A post
//! that failed (the receive port is gone) clears `pending` again and is never retried or
//! queued.
//!
//! # Lock order
//!
//! The `slot` mutex is a leaf: nothing is called while it is held except the post function,
//! which does not re-enter this crate. Callers must not hold the hub or auth mutex while calling
//! [`notify`](EventNotifier::notify) (the producers drop their guard first), so no cycle exists.
//!
//! This file is compiled twice: as part of the crate and, through `#[path]`, by the standalone
//! loom crate (`loom_check`). It may therefore only depend on `crate::sync`, `crate::audit`,
//! `crate::dart_port` and `std`, and it has no `const fn`.

use crate::audit;
use crate::dart_port::{DartPort, PostCObjectFn};
use crate::sync::{AtomicBool, Mutex, Ordering};

/// The doorbell payload. Dart ignores the value; only the arrival matters.
const WAKEUP: i64 = 1;

struct PortSlot {
    port: Option<DartPort>,
    closed: bool,
}

/// The gate in front of every wakeup (see the module documentation).
pub struct EventNotifier {
    pending: AtomicBool,
    /// Fast path of `notify`: false while no port is attached, so an idle worker pays one load.
    has_port: AtomicBool,
    slot: Mutex<PortSlot>,
}

impl Default for EventNotifier {
    fn default() -> Self {
        Self::new()
    }
}

impl EventNotifier {
    pub fn new() -> Self {
        Self {
            pending: AtomicBool::new(false),
            has_port: AtomicBool::new(false),
            slot: Mutex::new(PortSlot {
                port: None,
                closed: false,
            }),
        }
    }

    /// Registers (or replaces) the Dart port and clears the coalescing state, so the next
    /// change posts. `false` when `post` is null or the notifier is closed.
    ///
    /// Anything that became pending before the port existed was not announced: the Dart side
    /// follows an attach with a rearm, whose re-check announces it.
    pub fn attach_port(&self, post: Option<PostCObjectFn>, port: i64) -> bool {
        let mut slot = self.slot.lock().unwrap_or_else(|e| e.into_inner());
        if slot.closed {
            return false;
        }
        match DartPort::new(post, port) {
            Some(dart) => {
                slot.port = Some(dart);
                self.pending.store(false, Ordering::Release);
                self.has_port.store(true, Ordering::Release);
                true
            }
            None => false,
        }
    }

    /// Stops posting and clears the coalescing state. Idempotent; a later attach starts over.
    pub fn detach_port(&self) {
        let mut slot = self.slot.lock().unwrap_or_else(|e| e.into_inner());
        slot.port = None;
        self.has_port.store(false, Ordering::Release);
        self.pending.store(false, Ordering::Release);
    }

    /// Called by a producer after a change that a poll would deliver.
    pub fn notify(&self) {
        if !self.has_port.load(Ordering::Acquire) {
            return;
        }
        if self.pending.swap(true, Ordering::AcqRel) {
            audit::wakeup_coalesced();
            return;
        }
        self.post();
    }

    fn post(&self) {
        let slot = self.slot.lock().unwrap_or_else(|e| e.into_inner());
        match slot.port.as_ref() {
            Some(port) => {
                if port.post_int(WAKEUP) {
                    audit::wakeup_posted();
                } else {
                    // The receiver is gone: allow a later attempt, never queue anything.
                    audit::wakeup_post_failed();
                    self.pending.store(false, Ordering::Release);
                }
            }
            None => {
                // Detached or closed between the fast-path check and here.
                audit::wakeup_suppressed_closed();
                self.pending.store(false, Ordering::Release);
            }
        }
    }

    /// Clears `pending`. Must come before the caller's final "anything left?" re-check.
    pub fn clear_pending(&self) {
        self.pending.swap(false, Ordering::AcqRel);
    }

    /// The Dart-side rearm: clears `pending`, **then** asks `has_pending`, and announces the
    /// leftover work if there is any.
    pub fn rearm(&self, has_pending: impl FnOnce() -> bool) {
        self.clear_pending();
        if has_pending() {
            self.notify();
        }
    }

    /// After this returns no wakeup can be posted anymore, and no port can be attached.
    pub fn close(&self) {
        let mut slot = self.slot.lock().unwrap_or_else(|e| e.into_inner());
        slot.closed = true;
        slot.port = None;
        self.has_port.store(false, Ordering::Release);
        self.pending.store(false, Ordering::Release);
    }

    #[cfg(all(test, not(loom)))]
    pub(crate) fn is_pending(&self) -> bool {
        self.pending.load(Ordering::Acquire)
    }

    #[cfg(all(test, not(loom)))]
    pub(crate) fn has_port(&self) -> bool {
        self.has_port.load(Ordering::Acquire)
    }
}

#[cfg(all(test, not(loom)))]
mod tests {
    use super::*;
    use crate::dart_port::testing::{fake_post, posts_to};
    use std::sync::Arc;
    use std::sync::atomic::AtomicUsize;
    use std::time::{Duration, Instant};

    fn attached(port: i64) -> EventNotifier {
        let notifier = EventNotifier::new();
        assert!(notifier.attach_port(Some(fake_post), port));
        notifier
    }

    #[test]
    fn nothing_is_posted_or_armed_without_a_port() {
        let notifier = EventNotifier::new();
        notifier.notify();
        notifier.notify();
        assert!(!notifier.is_pending());
        assert!(!notifier.has_port());
    }

    #[test]
    fn a_missing_post_function_is_refused() {
        let notifier = EventNotifier::new();
        assert!(!notifier.attach_port(None, 9_001));
        assert!(!notifier.has_port());
        notifier.notify();
        assert!(!notifier.is_pending());
    }

    #[test]
    fn changes_coalesce_into_one_post_until_rearmed() {
        let port = 9_101;
        let notifier = attached(port);
        for _ in 0..50 {
            notifier.notify();
        }
        assert_eq!(posts_to(port), 1, "50 changes, one doorbell");
        assert!(notifier.is_pending());

        // Dart drained everything: rearming without leftovers stays silent...
        notifier.rearm(|| false);
        assert_eq!(posts_to(port), 1);
        assert!(!notifier.is_pending());
        // ...and the next change rings again.
        notifier.notify();
        assert_eq!(posts_to(port), 2);
        // Leftovers found by the re-check are announced by the rearm itself.
        notifier.rearm(|| true);
        assert_eq!(posts_to(port), 3);
        assert!(notifier.is_pending());
    }

    #[test]
    fn the_recheck_runs_after_pending_was_cleared() {
        let port = 9_102;
        let notifier = attached(port);
        notifier.notify();
        assert!(notifier.is_pending());
        // A change that lands while the re-check runs sees `pending == false` and rings.
        notifier.rearm(|| {
            assert!(!notifier.is_pending(), "pending must be cleared first");
            false
        });
        assert!(!notifier.is_pending());
    }

    #[test]
    fn a_failed_post_clears_pending_and_queues_nothing() {
        // A negative port is a closed port for the fake.
        let notifier = attached(-9_103);
        notifier.notify();
        assert!(
            !notifier.is_pending(),
            "a refused post must not stay pending"
        );
        notifier.notify();
        assert!(!notifier.is_pending());
        // The notifier is still usable after the failure.
        assert!(notifier.attach_port(Some(fake_post), 9_103));
        notifier.notify();
        assert_eq!(posts_to(9_103), 1);
    }

    #[test]
    fn detaching_stops_posts_and_clears_the_coalescing_state() {
        let port = 9_104;
        let notifier = attached(port);
        notifier.notify();
        assert_eq!(posts_to(port), 1);
        notifier.detach_port();
        assert!(!notifier.is_pending());
        assert!(!notifier.has_port());
        notifier.notify();
        notifier.rearm(|| true);
        assert_eq!(posts_to(port), 1, "no post after a detach");
        // Detaching twice is harmless.
        notifier.detach_port();
    }

    #[test]
    fn attaching_again_replaces_the_port_and_starts_a_fresh_cycle() {
        let (first, second) = (9_105, 9_106);
        let notifier = attached(first);
        notifier.notify();
        assert_eq!(posts_to(first), 1);
        assert!(notifier.attach_port(Some(fake_post), second));
        assert!(
            !notifier.is_pending(),
            "a new port starts with nothing outstanding"
        );
        notifier.notify();
        assert_eq!(posts_to(first), 1);
        assert_eq!(posts_to(second), 1);
    }

    #[test]
    fn closing_is_final() {
        let port = 9_107;
        let notifier = attached(port);
        notifier.notify();
        notifier.close();
        let posted = posts_to(port);
        notifier.notify();
        notifier.rearm(|| true);
        assert_eq!(posts_to(port), posted, "no post once close() returned");
        assert!(
            !notifier.attach_port(Some(fake_post), port),
            "no attach after close"
        );
        assert!(!notifier.is_pending());
        assert!(!notifier.has_port());
        notifier.close();
    }

    #[test]
    fn a_producer_burst_never_loses_the_last_wakeup() {
        // The Dart side of the protocol, with real threads: wait for a doorbell, drain, rearm.
        let port = 9_108;
        let notifier = Arc::new(attached(port));
        let available = Arc::new(AtomicUsize::new(0));
        const TOTAL: usize = 20_000;

        let producers: Vec<_> = (0..4)
            .map(|_| {
                let (notifier, available) = (notifier.clone(), available.clone());
                std::thread::spawn(move || {
                    for _ in 0..TOTAL / 4 {
                        available.fetch_add(1, Ordering::SeqCst);
                        notifier.notify();
                    }
                })
            })
            .collect();

        let deadline = Instant::now() + Duration::from_secs(20);
        let mut consumed = 0usize;
        let mut seen_posts = 0usize;
        while consumed < TOTAL {
            assert!(
                Instant::now() < deadline,
                "a wakeup was lost: {consumed}/{TOTAL}"
            );
            let posts = posts_to(port);
            if posts == seen_posts {
                std::thread::sleep(Duration::from_micros(50));
                continue;
            }
            seen_posts = posts;
            consumed += available.swap(0, Ordering::SeqCst);
            notifier.rearm(|| available.load(Ordering::SeqCst) > 0);
        }
        for producer in producers {
            producer.join().unwrap();
        }
        assert_eq!(consumed, TOTAL);
        assert!(posts_to(port) < TOTAL, "wakeups must coalesce");
    }
}
