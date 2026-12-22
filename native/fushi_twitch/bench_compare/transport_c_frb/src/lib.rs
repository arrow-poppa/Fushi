// Variant C: `flutter_rust_bridge` 2.13.0 `StreamSink` over `EventHub::poll_typed()`.
//
// `StreamSink::add` has no native backpressure, so the emitter is gated by an explicit credit:
// at most one batch is in flight, replenished only when Dart calls `ack_batch` after consuming
// it. While a batch is unacknowledged the emitter does not poll the hub, so the queues fill
// and shed oldest-first exactly like the polling variants (`resyncRequired` included). See
// `emitter.rs` and `docs/twitch-ffi-benchmarks.md`.
//
// Note: this file intentionally uses `//` comments (not inner `//!` doc comments) and omits
// the generated module declaration verbatim. `flutter_rust_bridge_codegen generate` runs a
// raw substring check on `lib.rs` before prepending the generated module declaration at line 1;
// both `//!` headers and a literal comment match would break codegen or compilation.

transport_common::install_counting_allocator!();
transport_common::export_control_abi!();

pub mod api;
mod emitter;
