//! Small shared helpers: clocks, randomness, backoff, argument extraction.

use crate::error::{TwError, TwResult, code};
use rand::Rng;
use serde_json::Value;
use std::sync::{Mutex, MutexGuard, OnceLock};
use std::time::{Instant, SystemTime, UNIX_EPOCH};

/// A poisoned lock only means another thread panicked; the data is still usable.
pub fn lock<T>(mutex: &Mutex<T>) -> MutexGuard<'_, T> {
    mutex.lock().unwrap_or_else(|e| e.into_inner())
}

/// Unix epoch milliseconds.
pub fn now_ms() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_millis() as u64)
        .unwrap_or(0)
}

/// Monotonic milliseconds since the first call in this process.
pub fn mono_ms() -> u64 {
    static START: OnceLock<Instant> = OnceLock::new();
    START.get_or_init(Instant::now).elapsed().as_millis() as u64
}

pub fn random_bytes<const N: usize>() -> [u8; N] {
    let mut bytes = [0u8; N];
    rand::rng().fill(&mut bytes[..]);
    bytes
}

pub fn random_hex(byte_len: usize) -> String {
    let mut bytes = vec![0u8; byte_len];
    rand::rng().fill(&mut bytes[..]);
    bytes.iter().map(|b| format!("{b:02x}")).collect()
}

/// Uniform value in `[0, 1)`.
pub fn jitter_unit() -> f64 {
    rand::random::<f64>()
}

/// Exponential backoff with "equal jitter": the result lies in `[exp/2, exp]` where
/// `exp = min(cap, base * 2^attempt)`. `unit` is the random source in `[0, 1]`.
pub fn backoff_ms(attempt: u32, base_ms: u64, cap_ms: u64, unit: f64) -> u64 {
    let exp = base_ms
        .saturating_mul(1u64 << attempt.min(20))
        .min(cap_ms.max(1));
    let half = exp / 2;
    half + ((exp - half) as f64 * unit.clamp(0.0, 1.0)) as u64
}

/// Constant-time byte comparison for secrets and OAuth `state` values.
pub fn ct_eq(a: &str, b: &str) -> bool {
    let (a, b) = (a.as_bytes(), b.as_bytes());
    if a.len() != b.len() {
        return false;
    }
    let mut diff = 0u8;
    for (x, y) in a.iter().zip(b.iter()) {
        diff |= x ^ y;
    }
    diff == 0
}

/// Truncates to at most `max` characters on a character boundary.
pub fn truncate_chars(text: &str, max: usize) -> String {
    match text.char_indices().nth(max) {
        Some((index, _)) => text[..index].to_string(),
        None => text.to_string(),
    }
}

/// Twitch login names: 1..=64 ASCII letters, digits and underscores.
pub fn valid_login(value: &str) -> bool {
    !value.is_empty()
        && value.len() <= 64
        && value
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b == b'_')
}

/// Numeric Twitch ids and opaque ids (video, clip, cursor-free): conservative charset.
pub fn valid_id(value: &str) -> bool {
    !value.is_empty()
        && value.len() <= 128
        && value
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'_' | b'-' | b':'))
}

/// Reads an optional channel login from `req[key]`.
///
/// A key that is absent or not a JSON string is `None` (the caller decides whether that is an
/// error). A string is trimmed and validated *as given*: an empty or malformed value is
/// `invalid_channel`, never silently treated as missing (which `get_str` would do for `""`).
pub fn optional_channel(req: &Value, key: &str) -> TwResult<Option<String>> {
    match req.get(key).and_then(Value::as_str) {
        None => Ok(None),
        Some(raw) => {
            let channel = raw.trim();
            if valid_login(channel) {
                Ok(Some(channel.to_string()))
            } else {
                Err(TwError::with_message(
                    code::INVALID_CHANNEL,
                    "channel must be 1-64 letters, digits or underscores",
                ))
            }
        }
    }
}

/// Like [`optional_channel`], but a missing or non-string value is `invalid_request`.
pub fn required_channel(req: &Value, key: &str) -> TwResult<String> {
    optional_channel(req, key)?
        .ok_or_else(|| TwError::with_message(code::INVALID_REQUEST, &format!("{key} is required")))
}

pub fn get_str(req: &Value, key: &str) -> Option<String> {
    req.get(key)
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(str::to_string)
}

pub fn get_u64(req: &Value, key: &str) -> Option<u64> {
    req.get(key).and_then(Value::as_u64)
}

pub fn get_bool(req: &Value, key: &str) -> Option<bool> {
    req.get(key).and_then(Value::as_bool)
}

pub fn get_str_list(req: &Value, key: &str) -> Vec<String> {
    req.get(key)
        .and_then(Value::as_array)
        .map(|rows| {
            rows.iter()
                .filter_map(Value::as_str)
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .map(str::to_string)
                .collect()
        })
        .unwrap_or_default()
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn backoff_stays_within_bounds_and_grows() {
        for attempt in 0..8 {
            let low = backoff_ms(attempt, 100, 5_000, 0.0);
            let high = backoff_ms(attempt, 100, 5_000, 1.0);
            let exp = (100u64 << attempt).min(5_000);
            assert_eq!(low, exp / 2);
            assert_eq!(high, exp);
        }
        assert_eq!(backoff_ms(30, 100, 5_000, 1.0), 5_000);
        assert_eq!(backoff_ms(0, 100, 5_000, 7.0), 100);
    }

    #[test]
    fn channel_arguments_are_validated_when_present_and_required_when_asked() {
        let ok = json!({"channel": "  Some_User9 "});
        assert_eq!(
            optional_channel(&ok, "channel").unwrap().as_deref(),
            Some("Some_User9")
        );
        assert_eq!(required_channel(&ok, "channel").unwrap(), "Some_User9");
        // Present but empty, blank or malformed: invalid_channel, never "missing".
        let long = "a".repeat(65);
        for bad in [
            "",
            "   ",
            "a/b",
            "a b",
            "../x",
            "x?y=1",
            "caf\u{e9}",
            long.as_str(),
        ] {
            let req = json!({"channel": bad});
            assert_eq!(
                optional_channel(&req, "channel").unwrap_err().code,
                code::INVALID_CHANNEL,
                "{bad:?}"
            );
            assert_eq!(
                required_channel(&req, "channel").unwrap_err().code,
                code::INVALID_CHANNEL,
                "{bad:?}"
            );
        }
        // Missing or not a string: optional is None, required is invalid_request.
        for req in [
            json!({}),
            json!({"channel": null}),
            json!({"channel": 7}),
            json!({"channel": ["a"]}),
        ] {
            assert_eq!(optional_channel(&req, "channel").unwrap(), None, "{req}");
            assert_eq!(
                required_channel(&req, "channel").unwrap_err().code,
                code::INVALID_REQUEST,
                "{req}"
            );
        }
    }

    #[test]
    fn truncate_is_character_safe() {
        assert_eq!(truncate_chars("こんにちは世界", 3), "こんに");
        assert_eq!(truncate_chars("short", 10), "short");
        assert_eq!(truncate_chars("🙂🙂🙂", 2), "🙂🙂");
    }

    #[test]
    fn login_and_id_validation() {
        assert!(valid_login("Some_User9"));
        assert!(!valid_login(""));
        assert!(!valid_login("a/b"));
        assert!(!valid_login("a?b=1"));
        assert!(!valid_login(&"x".repeat(65)));
        assert!(valid_id("12345"));
        assert!(valid_id("v1:abc-def"));
        assert!(!valid_id("a b"));
        assert!(!valid_id("../x"));
    }

    #[test]
    fn constant_time_compare() {
        assert!(ct_eq("abc", "abc"));
        assert!(!ct_eq("abc", "abd"));
        assert!(!ct_eq("abc", "abcd"));
    }

    #[test]
    fn argument_helpers_trim_and_filter() {
        let req = json!({"a": "  x ", "b": "", "c": 7, "d": true, "e": ["p", " ", "q"]});
        assert_eq!(get_str(&req, "a").as_deref(), Some("x"));
        assert_eq!(get_str(&req, "b"), None);
        assert_eq!(get_u64(&req, "c"), Some(7));
        assert_eq!(get_bool(&req, "d"), Some(true));
        assert_eq!(
            get_str_list(&req, "e"),
            vec!["p".to_string(), "q".to_string()]
        );
    }

    #[test]
    fn random_helpers_have_expected_shape() {
        assert_eq!(random_hex(8).len(), 16);
        let a: [u8; 16] = random_bytes();
        let b: [u8; 16] = random_bytes();
        assert_ne!(a, b);
        let unit = jitter_unit();
        assert!((0.0..1.0).contains(&unit));
    }
}
