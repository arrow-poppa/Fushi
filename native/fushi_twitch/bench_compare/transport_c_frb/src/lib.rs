//! Variant C: `flutter_rust_bridge` 2.13.0 `StreamSink` over `EventHub::poll_typed()`.
//!
//! `StreamSink::add` has no native backpressure, so the emitter is gated by an explicit credit:
//! at most one batch is in flight, replenished only when Dart calls `ack_batch` after consuming
//! it. While a batch is unacknowledged the emitter does not poll the hub, so the queues fill
//! and shed oldest-first exactly like the polling variants (`resyncRequired` included). See
//! `emitter.rs` and `docs/twitch-ffi-benchmarks.md`.
//!
//! `flutter_rust_bridge_codegen generate` (run from `bench_compare/dart`) writes
//! `src/frb_generated.rs` and injects `mod frb_generated;` into this file; both are build
//! artifacts and are not committed.

transport_common::install_counting_allocator!();
transport_common::export_control_abi!();

pub mod api;
mod emitter;
