//! Feeds arbitrary bytes to `ftw_call` on one long-lived worker.
//!
//! Only commands that cannot open a socket are exercised: a fuzzer must never turn into a
//! network client. Anything that is not a JSON object with a string `op`, including broken
//! JSON and bad UTF-8, still goes through the real C ABI so the error paths are covered.
#![no_main]

use fushi_twitch::{Worker, ftw_call, ftw_free, ftw_open};
use libfuzzer_sys::fuzz_target;
use std::ffi::{CStr, CString};
use std::sync::OnceLock;

/// Commands whose handlers never touch the network.
const OFFLINE_OPS: &[&str] = &[
    "init",
    "hls_parse",
    "filter_configure",
    "filter_check",
    "filter_stats",
    "chat_metrics",
    "chat_leave",
    "chat_join",
    "chat_synthetic",
    "auth_status",
    "resolver_configure",
    "endpoint_select",
    "users",
    "channel_profile",
];

fn worker() -> *mut Worker {
    static WORKER: OnceLock<usize> = OnceLock::new();
    *WORKER.get_or_init(|| {
        let worker = ftw_open();
        assert!(!worker.is_null());
        worker as usize
    }) as *mut Worker
}

fuzz_target!(|data: &[u8]| {
    if data.len() > 64 * 1024 {
        return;
    }
    if let Ok(serde_json::Value::Object(map)) = serde_json::from_slice::<serde_json::Value>(data) {
        if let Some(op) = map.get("op").and_then(|op| op.as_str()) {
            if !OFFLINE_OPS.contains(&op) {
                return;
            }
        }
    }
    let Ok(input) = CString::new(
        data.iter()
            .copied()
            .filter(|b| *b != 0)
            .collect::<Vec<u8>>(),
    ) else {
        return;
    };
    // SAFETY: the worker is created once, never closed, and `input` is a NUL-terminated string
    // that outlives the call.
    let reply = unsafe { ftw_call(worker(), input.as_ptr()) };
    assert!(
        !reply.is_null(),
        "ftw_call must always answer with an envelope"
    );
    // SAFETY: `reply` is a live NUL-terminated string just returned by the library.
    let text = unsafe { CStr::from_ptr(reply) }
        .to_str()
        .expect("replies are UTF-8");
    let envelope: serde_json::Value = serde_json::from_str(text).expect("replies are JSON");
    assert!(
        envelope.get("data").is_some() || envelope.get("error").is_some(),
        "every reply is a data or an error envelope"
    );
    // SAFETY: `reply` came from the library and is freed exactly once; `text` is dead here.
    unsafe { ftw_free(reply) };
});
