//! The worker lifecycle gate: a three-state machine plus RAII in-flight accounting.
//!
//! ```text
//! Open --begin_close--> Closing --finish_close--> Closed
//! ```
//!
//! * Admission (`enter_call` / `enter_poll`) and the `Open -> Closing` transition are single
//!   read-modify-write operations on **one** atomic word, so they are totally ordered by that
//!   word's modification order. A caller is either admitted (and then counted before `Closing`
//!   is visible to the closer) or refused. There is no store-buffering window in which the
//!   closer sees "nothing in flight" while a caller still believes the worker is open, and the
//!   argument does not depend on `SeqCst` fences (which loom only models approximately).
//! * The word packs the state into the low two bits and the number of admitted operations
//!   above them. The per-kind counters are diagnostics only.
//! * [`InFlightGuard`] releases its slot in `Drop`, so a panic that unwinds out of a command
//!   cannot leave the worker looking busy.
//!
//! This file is also compiled by `tests/loom_lifecycle.rs` (through `#[path]`) against loom's
//! atomics, which is why it only depends on `crate::sync` and never on tokio or std clocks.

use crate::sync::{AtomicUsize, Ordering};

/// The worker accepts calls and polls.
pub const OPEN: u8 = 0;
/// `ftw_close` has started: new calls and polls are refused, admitted ones may finish.
pub const CLOSING: u8 = 1;
/// Teardown is complete.
pub const CLOSED: u8 = 2;

const STATE_MASK: usize = 0b11;
const ONE_OPERATION: usize = 0b100;

/// Which entry point an operation came through.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Kind {
    Call,
    Poll,
}

/// Lifecycle state and in-flight accounting for one worker.
pub struct Lifecycle {
    gate: AtomicUsize,
    calls: AtomicUsize,
    polls: AtomicUsize,
}

impl Default for Lifecycle {
    fn default() -> Self {
        Self::new()
    }
}

impl Lifecycle {
    pub fn new() -> Self {
        Self {
            gate: AtomicUsize::new(usize::from(OPEN)),
            calls: AtomicUsize::new(0),
            polls: AtomicUsize::new(0),
        }
    }

    /// Current state: [`OPEN`], [`CLOSING`] or [`CLOSED`].
    pub fn state(&self) -> u8 {
        match self.gate.load(Ordering::SeqCst) & STATE_MASK {
            0 => OPEN,
            1 => CLOSING,
            _ => CLOSED,
        }
    }

    /// Operations currently admitted (calls and polls together).
    pub fn in_flight(&self) -> usize {
        self.gate.load(Ordering::SeqCst) >> 2
    }

    pub fn in_flight_calls(&self) -> usize {
        self.calls.load(Ordering::SeqCst)
    }

    pub fn in_flight_polls(&self) -> usize {
        self.polls.load(Ordering::SeqCst)
    }

    /// Admits a command. `None` once the worker is no longer [`OPEN`].
    pub fn enter_call(&self) -> Option<InFlightGuard<'_>> {
        self.enter(Kind::Call)
    }

    /// Admits a poll. `None` once the worker is no longer [`OPEN`].
    pub fn enter_poll(&self) -> Option<InFlightGuard<'_>> {
        self.enter(Kind::Poll)
    }

    fn enter(&self, kind: Kind) -> Option<InFlightGuard<'_>> {
        let before = self.gate.fetch_add(ONE_OPERATION, Ordering::SeqCst);
        if before & STATE_MASK != usize::from(OPEN) {
            // Refused: give the slot back. The transient count is harmless, a closer only
            // ever waits for it to drop to zero.
            self.gate.fetch_sub(ONE_OPERATION, Ordering::SeqCst);
            return None;
        }
        let counter = match kind {
            Kind::Call => &self.calls,
            Kind::Poll => &self.polls,
        };
        counter.fetch_add(1, Ordering::SeqCst);
        Some(InFlightGuard {
            gate: &self.gate,
            counter,
        })
    }

    /// `Open -> Closing`. Returns `true` for the one caller that performed the transition.
    pub fn begin_close(&self) -> bool {
        let mut current = self.gate.load(Ordering::SeqCst);
        loop {
            if current & STATE_MASK != usize::from(OPEN) {
                return false;
            }
            let next = (current & !STATE_MASK) | usize::from(CLOSING);
            match self
                .gate
                .compare_exchange_weak(current, next, Ordering::SeqCst, Ordering::SeqCst)
            {
                Ok(_) => return true,
                Err(observed) => current = observed,
            }
        }
    }

    /// `Closing -> Closed`. A worker that was never asked to close is left untouched.
    pub fn finish_close(&self) {
        let mut current = self.gate.load(Ordering::SeqCst);
        loop {
            if current & STATE_MASK != usize::from(CLOSING) {
                return;
            }
            let next = (current & !STATE_MASK) | usize::from(CLOSED);
            match self
                .gate
                .compare_exchange_weak(current, next, Ordering::SeqCst, Ordering::SeqCst)
            {
                Ok(_) => return,
                Err(observed) => current = observed,
            }
        }
    }
}

/// One admitted call or poll. Dropping it (including while unwinding) releases the slot.
pub struct InFlightGuard<'a> {
    gate: &'a AtomicUsize,
    counter: &'a AtomicUsize,
}

impl Drop for InFlightGuard<'_> {
    fn drop(&mut self) {
        self.counter.fetch_sub(1, Ordering::SeqCst);
        self.gate.fetch_sub(ONE_OPERATION, Ordering::SeqCst);
    }
}

#[cfg(all(test, not(loom)))]
mod tests {
    use super::*;

    #[test]
    fn the_state_machine_only_moves_forward() {
        let lifecycle = Lifecycle::new();
        assert_eq!(lifecycle.state(), OPEN);
        lifecycle.finish_close();
        assert_eq!(lifecycle.state(), OPEN, "finish without begin is ignored");
        assert!(lifecycle.begin_close());
        assert!(
            !lifecycle.begin_close(),
            "only one caller performs the transition"
        );
        assert_eq!(lifecycle.state(), CLOSING);
        lifecycle.finish_close();
        assert_eq!(lifecycle.state(), CLOSED);
        assert!(!lifecycle.begin_close());
        lifecycle.finish_close();
        assert_eq!(lifecycle.state(), CLOSED);
    }

    #[test]
    fn guards_count_per_kind_and_release_on_drop() {
        let lifecycle = Lifecycle::new();
        let call = lifecycle.enter_call().unwrap();
        let poll_a = lifecycle.enter_poll().unwrap();
        let poll_b = lifecycle.enter_poll().unwrap();
        assert_eq!(
            (
                lifecycle.in_flight(),
                lifecycle.in_flight_calls(),
                lifecycle.in_flight_polls()
            ),
            (3, 1, 2)
        );
        drop(poll_a);
        drop(call);
        assert_eq!(lifecycle.in_flight(), 1);
        drop(poll_b);
        assert_eq!(lifecycle.in_flight(), 0);
        assert_eq!(lifecycle.in_flight_calls() + lifecycle.in_flight_polls(), 0);
    }

    #[test]
    fn a_closing_worker_refuses_new_work_but_lets_admitted_work_finish() {
        let lifecycle = Lifecycle::new();
        let admitted = lifecycle.enter_call().unwrap();
        assert!(lifecycle.begin_close());
        assert!(lifecycle.enter_call().is_none());
        assert!(lifecycle.enter_poll().is_none());
        assert_eq!(
            lifecycle.in_flight(),
            1,
            "refused entries give their slot back"
        );
        drop(admitted);
        assert_eq!(lifecycle.in_flight(), 0);
        lifecycle.finish_close();
        assert!(lifecycle.enter_call().is_none());
    }

    #[test]
    fn a_panic_unwinding_through_a_guard_releases_the_slot() {
        let lifecycle = Lifecycle::new();
        let result = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
            let _guard = lifecycle.enter_call().unwrap();
            assert_eq!(lifecycle.in_flight(), 1);
            panic!("simulated lifecycle unwind");
        }));
        assert!(result.is_err());
        assert_eq!(lifecycle.in_flight(), 0);
        assert!(lifecycle.enter_call().is_some());
    }
}
