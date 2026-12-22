//! Counting global allocator.
//!
//! Wraps the system allocator and keeps process-wide counters in atomics. Every counter is
//! `Relaxed`: they are statistics, not synchronization. Each final artifact (a variant cdylib or
//! the microbenchmark binary) installs the allocator exactly once with
//! [`install_counting_allocator!`](crate::install_counting_allocator); the counters therefore
//! describe that artifact's own heap, never another library's.

use std::alloc::{GlobalAlloc, Layout, System};
use std::sync::atomic::{AtomicI64, AtomicU64, Ordering::Relaxed};

static ALLOC_COUNT: AtomicU64 = AtomicU64::new(0);
static DEALLOC_COUNT: AtomicU64 = AtomicU64::new(0);
static REALLOC_COUNT: AtomicU64 = AtomicU64::new(0);
static BYTES_ALLOCATED: AtomicU64 = AtomicU64::new(0);
static LIVE_BYTES: AtomicI64 = AtomicI64::new(0);
static PEAK_LIVE_BYTES: AtomicI64 = AtomicI64::new(0);

/// Forwards to [`System`] and counts.
pub struct CountingAlloc;

#[inline]
fn grow(bytes: usize) {
    let live = LIVE_BYTES.fetch_add(bytes as i64, Relaxed) + bytes as i64;
    PEAK_LIVE_BYTES.fetch_max(live, Relaxed);
}

unsafe impl GlobalAlloc for CountingAlloc {
    unsafe fn alloc(&self, layout: Layout) -> *mut u8 {
        // SAFETY: the caller upholds the `GlobalAlloc::alloc` contract; it is forwarded as is.
        let ptr = unsafe { System.alloc(layout) };
        if !ptr.is_null() {
            ALLOC_COUNT.fetch_add(1, Relaxed);
            BYTES_ALLOCATED.fetch_add(layout.size() as u64, Relaxed);
            grow(layout.size());
        }
        ptr
    }

    unsafe fn alloc_zeroed(&self, layout: Layout) -> *mut u8 {
        // SAFETY: forwarded unchanged.
        let ptr = unsafe { System.alloc_zeroed(layout) };
        if !ptr.is_null() {
            ALLOC_COUNT.fetch_add(1, Relaxed);
            BYTES_ALLOCATED.fetch_add(layout.size() as u64, Relaxed);
            grow(layout.size());
        }
        ptr
    }

    unsafe fn dealloc(&self, ptr: *mut u8, layout: Layout) {
        // SAFETY: forwarded unchanged; `ptr` / `layout` come from a matching `alloc`.
        unsafe { System.dealloc(ptr, layout) };
        DEALLOC_COUNT.fetch_add(1, Relaxed);
        LIVE_BYTES.fetch_sub(layout.size() as i64, Relaxed);
    }

    unsafe fn realloc(&self, ptr: *mut u8, layout: Layout, new_size: usize) -> *mut u8 {
        // SAFETY: forwarded unchanged.
        let next = unsafe { System.realloc(ptr, layout, new_size) };
        if !next.is_null() {
            REALLOC_COUNT.fetch_add(1, Relaxed);
            if new_size > layout.size() {
                BYTES_ALLOCATED.fetch_add((new_size - layout.size()) as u64, Relaxed);
                grow(new_size - layout.size());
            } else {
                LIVE_BYTES.fetch_sub((layout.size() - new_size) as i64, Relaxed);
            }
        }
        next
    }
}

/// One reading of the counters.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub struct AllocSnapshot {
    pub alloc_count: u64,
    pub dealloc_count: u64,
    pub realloc_count: u64,
    pub bytes_allocated: u64,
    pub live_bytes: i64,
    pub peak_live_bytes: i64,
}

impl AllocSnapshot {
    /// Counter growth since `earlier`. `live_bytes` / `peak_live_bytes` stay absolute.
    pub fn since(&self, earlier: &AllocSnapshot) -> AllocSnapshot {
        AllocSnapshot {
            alloc_count: self.alloc_count - earlier.alloc_count,
            dealloc_count: self.dealloc_count - earlier.dealloc_count,
            realloc_count: self.realloc_count - earlier.realloc_count,
            bytes_allocated: self.bytes_allocated - earlier.bytes_allocated,
            live_bytes: self.live_bytes,
            peak_live_bytes: self.peak_live_bytes,
        }
    }
}

pub fn snapshot() -> AllocSnapshot {
    AllocSnapshot {
        alloc_count: ALLOC_COUNT.load(Relaxed),
        dealloc_count: DEALLOC_COUNT.load(Relaxed),
        realloc_count: REALLOC_COUNT.load(Relaxed),
        bytes_allocated: BYTES_ALLOCATED.load(Relaxed),
        live_bytes: LIVE_BYTES.load(Relaxed),
        peak_live_bytes: PEAK_LIVE_BYTES.load(Relaxed),
    }
}

/// Restarts peak tracking from the current live size (between measurement phases).
pub fn reset_peak() {
    PEAK_LIVE_BYTES.store(LIVE_BYTES.load(Relaxed), Relaxed);
}

/// Installs [`CountingAlloc`] as the global allocator of the artifact that expands this macro.
/// Expand it at most once per artifact.
#[macro_export]
macro_rules! install_counting_allocator {
    () => {
        #[global_allocator]
        static BENCH_ALLOCATOR: $crate::alloc::CountingAlloc = $crate::alloc::CountingAlloc;
    };
}
