//! Shared building blocks of the A / B / B2 / C transport benchmark.
//!
//! * [`alloc`]: a counting global allocator (installed by each final artifact with
//!   [`install_counting_allocator!`]).
//! * [`stats`]: exact percentile summaries.
//! * [`codec`]: the compact, versioned binary wire format used by variant B2 and its decoder.
//! * [`corpus`]: the deterministic golden corpus and the load generator.
//! * [`driver`]: the benchmark context (hub, producer thread, telemetry, coalescing wakeup).
//! * [`abi`]: the `bc_*` control ABI every variant library exports through one macro, so the
//!   Dart harness drives all four variants identically.
//!
//! Nothing in this crate is shipped; it exists only inside the isolated `bench_compare`
//! workspace.

pub mod abi;
pub mod alloc;
pub mod codec;
pub mod corpus;
pub mod dart_port;
pub mod driver;
pub mod stats;
