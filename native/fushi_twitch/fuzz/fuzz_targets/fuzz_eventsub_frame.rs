//! EventSub frames: the frame parser, and the chat normalizer for notification payloads.
#![no_main]

use fushi_twitch::chat::normalize_chat_message;
use fushi_twitch::eventsub::{FrameKind, parse_frame};
use libfuzzer_sys::fuzz_target;

fuzz_target!(|data: &[u8]| {
    let Ok(text) = std::str::from_utf8(data) else {
        return;
    };
    let Ok(frame) = parse_frame(text) else {
        return;
    };
    assert!(!frame.message_id.is_empty());
    if let FrameKind::Notification { event, .. } = frame.kind {
        if let Some(message) = normalize_chat_message(&event, 0) {
            // Whatever the payload said, the normalized message serializes.
            let _ = serde_json::to_string(&message).expect("messages serialize");
        }
    }
});
