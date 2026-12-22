//! Variant B: coalesced `DartPort` wakeup + JSON drain.
//!
//! Rust posts at most one `int64` wakeup through `NativeApi.postCObject` (never
//! `NativeCallable.listener`, Android BUG-5413). Dart then drains with `tx_poll_json` and calls
//! `tx_rearm` once the hub is empty; the clear-before-recheck protocol lives in
//! `transport_common::driver`.

transport_common::install_counting_allocator!();
transport_common::export_control_abi!();
transport_common::export_port_abi!();
transport_common::export_json_poll_abi!();
