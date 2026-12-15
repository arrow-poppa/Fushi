//! Variant B2: the same coalesced `DartPort` wakeup as B, but the drain is
//! `EventHub::poll_typed()` encoded with the compact binary codec (`tx_poll_bin` +
//! `tx_free_bin`). Dart copies the bytes into a fresh `Uint8List` before freeing.

transport_common::install_counting_allocator!();
transport_common::export_control_abi!();
transport_common::export_port_abi!();
transport_common::export_binary_poll_abi!();
