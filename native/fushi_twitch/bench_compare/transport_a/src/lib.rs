//! Variant A: C-ABI polling. Dart polls on a timer; every poll is `EventHub::poll()` rendered
//! as a JSON C string, exactly like production `ftw_poll_events`.

transport_common::install_counting_allocator!();
transport_common::export_control_abi!();
transport_common::export_json_poll_abi!();
