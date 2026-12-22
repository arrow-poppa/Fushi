//! The `bc_*` control ABI and the per-transport poll helpers.
//!
//! The exported symbols are produced by the `export_*_abi!` macros, expanded once in each
//! variant library, so a symbol is always defined in the cdylib that exports it (never
//! inherited from an rlib). The Dart harness drives the control plane (open / close /
//! producer / session / stats) identically for A, B, B2 and C; only the data plane differs:
//!
//! | variant | data plane                                                              |
//! |---------|-------------------------------------------------------------------------|
//! | A       | `tx_poll_json` on a Dart timer                                          |
//! | B       | coalesced `DartPort` wakeup, then `tx_poll_json`                         |
//! | B2      | coalesced `DartPort` wakeup, then `tx_poll_bin` (compact binary)         |
//! | C       | flutter_rust_bridge `StreamSink` with an explicit one-batch credit gate  |

use crate::codec;
use crate::driver::{Ctx, Load, SAMPLE_ENCODE, SAMPLE_POLL, lookup, now_us};
use crate::{alloc, corpus};
use serde_json::json;
use std::ffi::{CString, c_char};
use std::sync::Arc;
use std::time::Instant;

pub fn into_c_string(text: String) -> *mut c_char {
    CString::new(text).map_or(std::ptr::null_mut(), CString::into_raw)
}

/// # Safety
/// `ptr` is null or came from [`into_c_string`] and has not been freed.
pub unsafe fn free_c_string(ptr: *mut c_char) {
    if !ptr.is_null() {
        // SAFETY: by contract `ptr` was produced by `CString::into_raw` and is freed once.
        drop(unsafe { CString::from_raw(ptr) });
    }
}

fn with_ctx<R>(id: u64, default: R, f: impl FnOnce(&Arc<Ctx>) -> R) -> R {
    match lookup(id) {
        Some(ctx) => f(&ctx),
        None => default,
    }
}

pub fn open(
    queue_capacity: u32,
    retained_capacity: u32,
    window_ms: u32,
    seed: u64,
    flags: u32,
) -> u64 {
    Ctx::open(
        queue_capacity as usize,
        retained_capacity as usize,
        u64::from(window_ms),
        seed,
        flags & 1 != 0,
    )
    .id
}

pub fn close(id: u64) -> u32 {
    u32::from(Ctx::close(id))
}

pub fn set_active(id: u64, active: u32) {
    with_ctx(id, (), |ctx| {
        ctx.notifier.set_active(active != 0);
        if active != 0 {
            // Wakeups were suppressed while paused: report what accumulated.
            if ctx.has_pending() {
                ctx.notifier.notify();
            }
        }
    });
}

pub fn golden_phase(id: u64, phase: u32) -> u32 {
    with_ctx(id, 0, |ctx| ctx.golden_phase(phase))
}

pub fn producer_start(
    id: u64,
    rate: u32,
    burst_on_ms: u32,
    burst_off_ms: u32,
    total: u64,
    retained_every: u32,
) -> u32 {
    with_ctx(id, 0, |ctx| {
        u32::from(ctx.start_producer(Load {
            rate_per_sec: rate,
            burst_on_ms,
            burst_off_ms,
            total,
            retained_every,
        }))
    })
}

pub fn staggered_start(id: u64, count: u32, max_gap_us: u32, seed: u64) -> u32 {
    with_ctx(id, 0, |ctx| {
        u32::from(ctx.start_staggered(count, max_gap_us, seed))
    })
}

pub fn producer_stop(id: u64) {
    with_ctx(id, (), |ctx| ctx.stop_producer());
}

pub fn producer_running(id: u64) -> u32 {
    with_ctx(id, 0, |ctx| u32::from(ctx.producer_running()))
}

pub fn push_burst(id: u64, count: u32) -> u32 {
    with_ctx(id, 0, |ctx| ctx.push_burst(count))
}

pub fn begin_session(id: u64) -> u64 {
    with_ctx(id, 0, |ctx| ctx.begin_session())
}

pub fn end_session(id: u64) {
    with_ctx(id, (), |ctx| ctx.end_session(Some("bench")));
}

pub fn stats_json(id: u64) -> *mut c_char {
    with_ctx(id, std::ptr::null_mut(), |ctx| {
        into_c_string(ctx.stats_json().to_string())
    })
}

pub fn sample_summary_json(id: u64, kind: u32) -> *mut c_char {
    with_ctx(id, std::ptr::null_mut(), |ctx| {
        into_c_string(ctx.tel.summary(kind).to_json().to_string())
    })
}

pub fn samples_reset(id: u64) {
    with_ctx(id, (), |ctx| ctx.tel.reset_samples());
}

pub fn alloc_json() -> *mut c_char {
    let a = alloc::snapshot();
    into_c_string(
        json!({
            "alloc_count": a.alloc_count,
            "dealloc_count": a.dealloc_count,
            "realloc_count": a.realloc_count,
            "bytes_allocated": a.bytes_allocated,
            "live_bytes": a.live_bytes,
            "peak_live_bytes": a.peak_live_bytes,
            "active_contexts": crate::driver::active_context_count(),
            "golden_phases": corpus::GOLDEN_PHASES,
            "now_us": now_us(),
        })
        .to_string(),
    )
}

pub fn attach_port(id: u64, post: Option<crate::dart_port::PostCObjectFn>, port: i64) -> u32 {
    with_ctx(id, 0, |ctx| u32::from(ctx.notifier.attach_port(post, port)))
}

pub fn rearm(id: u64) {
    with_ctx(id, (), |ctx| ctx.rearm());
}

// ------------------------------------------------------------------------ poll helpers

/// One JSON poll exactly like production (`EventHub::poll` -> `to_json` -> C string), with the
/// hub time and the encode time recorded separately.
pub fn poll_json(ctx: &Ctx, max_events: u32) -> *mut c_char {
    let t0 = Instant::now();
    let out = ctx.hub.poll(ctx.now_ms(), max_events as usize);
    let t1 = Instant::now();
    let raw = into_c_string(out.to_json().to_string());
    let t2 = Instant::now();
    ctx.tel.record(SAMPLE_POLL, (t1 - t0).as_nanos() as u64);
    ctx.tel.record(SAMPLE_ENCODE, (t2 - t1).as_nanos() as u64);
    ctx.tel
        .polls
        .fetch_add(1, std::sync::atomic::Ordering::Relaxed);
    raw
}

/// One typed poll encoded with the compact binary codec. The buffer is a boxed slice; hand it
/// back to [`free_binary`] with the length written to `out_len`.
pub fn poll_binary(ctx: &Ctx, max_events: u32) -> (*mut u8, u64) {
    let t0 = Instant::now();
    let out = ctx.hub.poll_typed(ctx.now_ms(), max_events as usize);
    let t1 = Instant::now();
    let mut buf = Vec::with_capacity(256);
    codec::encode_poll(&out, &mut buf);
    let boxed = buf.into_boxed_slice();
    let len = boxed.len() as u64;
    let ptr = Box::into_raw(boxed) as *mut u8;
    let t2 = Instant::now();
    ctx.tel.record(SAMPLE_POLL, (t1 - t0).as_nanos() as u64);
    ctx.tel.record(SAMPLE_ENCODE, (t2 - t1).as_nanos() as u64);
    ctx.tel
        .polls
        .fetch_add(1, std::sync::atomic::Ordering::Relaxed);
    (ptr, len)
}

/// # Safety
/// `ptr` / `len` come from one [`poll_binary`] call and are freed at most once.
pub unsafe fn free_binary(ptr: *mut u8, len: u64) {
    if !ptr.is_null() {
        let slice = std::ptr::slice_from_raw_parts_mut(ptr, len as usize);
        // SAFETY: `slice` is the exact pointer / length pair `Box::into_raw` produced.
        drop(unsafe { Box::from_raw(slice) });
    }
}

// ------------------------------------------------------------------------------ macros

/// The control plane every variant exports.
#[macro_export]
macro_rules! export_control_abi {
    () => {
        #[unsafe(no_mangle)]
        pub extern "C" fn bc_now_us() -> u64 {
            $crate::driver::now_us()
        }
        #[unsafe(no_mangle)]
        pub extern "C" fn bc_open(
            queue_capacity: u32,
            retained_capacity: u32,
            window_ms: u32,
            seed: u64,
            flags: u32,
        ) -> u64 {
            $crate::abi::open(queue_capacity, retained_capacity, window_ms, seed, flags)
        }
        #[unsafe(no_mangle)]
        pub extern "C" fn bc_close(ctx: u64) -> u32 {
            $crate::abi::close(ctx)
        }
        #[unsafe(no_mangle)]
        pub extern "C" fn bc_set_active(ctx: u64, active: u32) {
            $crate::abi::set_active(ctx, active)
        }
        #[unsafe(no_mangle)]
        pub extern "C" fn bc_golden_phase(ctx: u64, phase: u32) -> u32 {
            $crate::abi::golden_phase(ctx, phase)
        }
        #[unsafe(no_mangle)]
        pub extern "C" fn bc_producer_start(
            ctx: u64,
            rate_per_sec: u32,
            burst_on_ms: u32,
            burst_off_ms: u32,
            total: u64,
            retained_every: u32,
        ) -> u32 {
            $crate::abi::producer_start(
                ctx,
                rate_per_sec,
                burst_on_ms,
                burst_off_ms,
                total,
                retained_every,
            )
        }
        #[unsafe(no_mangle)]
        pub extern "C" fn bc_staggered_start(
            ctx: u64,
            count: u32,
            max_gap_us: u32,
            seed: u64,
        ) -> u32 {
            $crate::abi::staggered_start(ctx, count, max_gap_us, seed)
        }
        #[unsafe(no_mangle)]
        pub extern "C" fn bc_producer_stop(ctx: u64) {
            $crate::abi::producer_stop(ctx)
        }
        #[unsafe(no_mangle)]
        pub extern "C" fn bc_producer_running(ctx: u64) -> u32 {
            $crate::abi::producer_running(ctx)
        }
        #[unsafe(no_mangle)]
        pub extern "C" fn bc_push_burst(ctx: u64, count: u32) -> u32 {
            $crate::abi::push_burst(ctx, count)
        }
        #[unsafe(no_mangle)]
        pub extern "C" fn bc_begin_session(ctx: u64) -> u64 {
            $crate::abi::begin_session(ctx)
        }
        #[unsafe(no_mangle)]
        pub extern "C" fn bc_end_session(ctx: u64) {
            $crate::abi::end_session(ctx)
        }
        #[unsafe(no_mangle)]
        pub extern "C" fn bc_stats_json(ctx: u64) -> *mut ::std::ffi::c_char {
            $crate::abi::stats_json(ctx)
        }
        #[unsafe(no_mangle)]
        pub extern "C" fn bc_sample_summary_json(ctx: u64, kind: u32) -> *mut ::std::ffi::c_char {
            $crate::abi::sample_summary_json(ctx, kind)
        }
        #[unsafe(no_mangle)]
        pub extern "C" fn bc_samples_reset(ctx: u64) {
            $crate::abi::samples_reset(ctx)
        }
        #[unsafe(no_mangle)]
        pub extern "C" fn bc_alloc_json() -> *mut ::std::ffi::c_char {
            $crate::abi::alloc_json()
        }
        /// # Safety
        /// `ptr` is null or a string returned by this library, freed once.
        #[unsafe(no_mangle)]
        pub unsafe extern "C" fn bc_free_str(ptr: *mut ::std::ffi::c_char) {
            unsafe { $crate::abi::free_c_string(ptr) }
        }
    };
}

/// `tx_attach_port` / `tx_rearm`: the coalesced `DartPort` wakeup (B and B2).
#[macro_export]
macro_rules! export_port_abi {
    () => {
        #[unsafe(no_mangle)]
        pub extern "C" fn tx_attach_port(
            ctx: u64,
            post: Option<$crate::dart_port::PostCObjectFn>,
            port: i64,
        ) -> u32 {
            $crate::abi::attach_port(ctx, post, port)
        }
        #[unsafe(no_mangle)]
        pub extern "C" fn tx_rearm(ctx: u64) {
            $crate::abi::rearm(ctx)
        }
    };
}

/// `tx_poll_json` (A and B). The result is released with `bc_free_str`.
#[macro_export]
macro_rules! export_json_poll_abi {
    () => {
        #[unsafe(no_mangle)]
        pub extern "C" fn tx_poll_json(ctx: u64, max_events: u32) -> *mut ::std::ffi::c_char {
            match $crate::driver::lookup(ctx) {
                Some(ctx) => $crate::abi::poll_json(&ctx, max_events),
                None => ::std::ptr::null_mut(),
            }
        }
    };
}

/// `tx_poll_bin` / `tx_free_bin` (B2).
#[macro_export]
macro_rules! export_binary_poll_abi {
    () => {
        /// Returns a boxed byte buffer (length in `*out_len`), or null for an unknown context.
        ///
        /// # Safety
        /// `out_len` must be a valid, writable `u64` pointer.
        #[unsafe(no_mangle)]
        pub unsafe extern "C" fn tx_poll_bin(
            ctx: u64,
            max_events: u32,
            out_len: *mut u64,
        ) -> *mut u8 {
            match $crate::driver::lookup(ctx) {
                Some(ctx) => {
                    let (ptr, len) = $crate::abi::poll_binary(&ctx, max_events);
                    unsafe { *out_len = len };
                    ptr
                }
                None => {
                    unsafe { *out_len = 0 };
                    ::std::ptr::null_mut()
                }
            }
        }
        /// # Safety
        /// `ptr` / `len` come from one `tx_poll_bin` call and are released once.
        #[unsafe(no_mangle)]
        pub unsafe extern "C" fn tx_free_bin(ptr: *mut u8, len: u64) {
            unsafe { $crate::abi::free_binary(ptr, len) }
        }
    };
}
