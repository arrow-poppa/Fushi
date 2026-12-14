//! Resolver inputs: resolve requests, endpoint URL templates and channel names.
#![no_main]

use fushi_twitch::resolver::{ResolveRequest, expand_endpoint_url};
use fushi_twitch::util::{optional_channel, valid_login};
use libfuzzer_sys::fuzz_target;

fuzz_target!(|data: &[u8]| {
    let Ok(text) = std::str::from_utf8(data) else {
        return;
    };
    if let Ok(value) = serde_json::from_str::<serde_json::Value>(text) {
        let _ = ResolveRequest::from_json(&value);
        let _ = optional_channel(&value, "channel");
    }
    // `template<newline>channel`: both halves go through the same expansion the core uses.
    let (template, channel) = text.split_once('\n').unwrap_or((text, "channel_1"));
    if expand_endpoint_url(template, channel).is_ok() {
        // An expansion is only ever accepted for a valid channel name.
        assert!(valid_login(channel));
    }
});
