//! Feeds arbitrary bytes to the `FTB1` binary poll decoder.
//!
//! The decoder is the half of the codec that faces bytes it did not write itself (the Dart
//! decoder mirrors it, rule for rule). Three properties are checked on every input:
//!
//! * `decode_poll` never panics, overflows or allocates for a length the frame cannot back,
//! * a rejected frame is rejected with one of the documented static tags and nothing else, so no
//!   fragment of the input can ever leak through an error,
//! * a frame that is accepted survives a round trip: encoding what was decoded and decoding that
//!   again gives the same poll result and the same credential delta.
//!
//! Nothing here touches a worker, a socket or the filesystem.
#![no_main]

use fushi_twitch::chat::HubEvent;
use fushi_twitch::codec::{
    MAX_FRAME_BYTES, MAX_STRING_BYTES, PollAuthDelta, decode_poll, encode_poll,
};
use libfuzzer_sys::fuzz_target;

/// Every tag a rejected frame may carry (`CodecError` holds a `&'static str`, never input).
const TAGS: &[&str] = &[
    "magic",
    "version",
    "flags",
    "reserved",
    "bool",
    "opt tag",
    "truncated",
    "overflow",
    "limit",
    "utf8",
    "json",
    "fragment tag",
    "item tag",
    "event tag",
    "trailing bytes",
];

fuzz_target!(|data: &[u8]| {
    // Frames beyond a few MiB only slow the fuzzer down; the 16 MiB cap itself is a unit test.
    if data.len() > 4 * 1024 * 1024 {
        return;
    }
    match decode_poll(data) {
        Err(error) => {
            assert!(
                TAGS.contains(&error.0),
                "an undocumented error tag: {:?}",
                error.0
            );
            assert!(
                error.to_string().len() < 80,
                "an error must stay short and carry no payload"
            );
        }
        Ok((output, auth)) => {
            let mut again = Vec::new();
            encode_poll(&output, &auth, &mut again);
            // Compact JSON numbers (e.g. `1e15` -> `1000000000000000.0`) can expand a
            // near-limit Health/auth JSON payload past `MAX_STRING_BYTES` (clipped mid-JSON)
            // or push the re-encoded frame past `MAX_FRAME_BYTES`. When re-serialization
            // stays within both caps, the round trip must succeed and match exactly; when it
            // overflows, decoding must still fail cleanly with a documented tag.
            let json_expanded = matches!(
                &auth,
                PollAuthDelta::Updated(value) if value.to_string().len() > MAX_STRING_BYTES
            ) || output.events.iter().any(|event| {
                matches!(
                    event,
                    HubEvent::Health(value) if value.to_string().len() > MAX_STRING_BYTES
                )
            });
            if again.len() <= MAX_FRAME_BYTES && !json_expanded {
                let (output_again, auth_again) =
                    decode_poll(&again).expect("the encoder emits what the decoder accepts");
                assert!(
                    output == output_again,
                    "the poll result changed in a round trip"
                );
                assert!(
                    auth == auth_again,
                    "the credential delta changed in a round trip"
                );
            } else if let Err(error) = decode_poll(&again) {
                assert!(
                    TAGS.contains(&error.0),
                    "an undocumented error tag: {:?}",
                    error.0
                );
                assert!(
                    error.to_string().len() < 80,
                    "an error must stay short and carry no payload"
                );
            }
            // The redacting `Debug` must hold for whatever the frame carried.
            assert!(
                !format!("{auth:?}").contains('{'),
                "a credential record leaked into Debug output"
            );
        }
    }
});
