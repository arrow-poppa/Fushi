//! Structured error type shared by every module.
//!
//! Codes are stable wire strings consumed by `packages/fushi_twitch`. Messages are
//! sanitized human-readable hints: they never contain URLs with query strings, tokens,
//! authorization codes or cookies.

use serde_json::{Value, json};
use std::fmt;

/// Stable error codes.
pub mod code {
    pub const INVALID_REQUEST: &str = "invalid_request";
    pub const COMMAND: &str = "command";
    pub const SIZE: &str = "size";
    pub const CANCELLED: &str = "cancelled";
    pub const INTERNAL: &str = "internal";
    pub const NETWORK: &str = "network";
    pub const TIMEOUT: &str = "timeout";
    pub const UNAUTHORIZED: &str = "unauthorized";
    pub const FORBIDDEN: &str = "forbidden";
    pub const NOT_FOUND: &str = "not_found";
    pub const CONFLICT: &str = "conflict";
    pub const RATE_LIMITED: &str = "rate_limited";
    pub const SERVER_ERROR: &str = "server_error";
    pub const HTTP_STATUS: &str = "http_status";
    pub const MALFORMED: &str = "malformed";
    pub const TOO_LARGE: &str = "response_too_large";
    pub const INSECURE_URL: &str = "insecure_url";
    pub const REDIRECT_BLOCKED: &str = "redirect_blocked";
    pub const NOT_CONFIGURED: &str = "not_configured";
    pub const NO_PENDING_FLOW: &str = "no_pending_flow";
    pub const STATE_MISMATCH: &str = "state_mismatch";
    pub const ACCESS_DENIED: &str = "access_denied";
    pub const DEVICE_EXPIRED: &str = "device_code_expired";
    pub const UNSUPPORTED_BY_HELIX: &str = "unsupported_by_helix_api";
    pub const AUTHORIZATION_REQUIRED: &str = "authorization_required";
    /// The web session belongs to another account than the one signed in.
    pub const ACCOUNT_MISMATCH: &str = "account_mismatch";
    pub const DIRECT_UNAVAILABLE: &str = "direct_unavailable";
    /// Twitch's internal API asked for a client-integrity proof, which this client cannot give.
    pub const INTEGRITY_REQUIRED: &str = "integrity_required";
    pub const INVALID_CHANNEL: &str = "invalid_channel";
    pub const INVALID_PROFILE: &str = "invalid_profile";
    pub const NO_ENDPOINT: &str = "no_endpoint";
    pub const CIRCUIT_OPEN: &str = "circuit_open";
    pub const ENDPOINT_FAILED: &str = "endpoint_failed";
    pub const UNSUPPORTED_KIND: &str = "unsupported_kind";
    pub const PLAYLIST_INVALID: &str = "playlist_invalid";
    pub const BLOCKED: &str = "blocked_by_filter";
    pub const NOT_JOINED: &str = "not_joined";
    /// The worker is closing or closed and refuses new commands.
    pub const CLOSED: &str = "closed";
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct TwError {
    pub code: &'static str,
    pub message: Option<String>,
    pub status: Option<u16>,
    pub retry_after_ms: Option<u64>,
}

pub type TwResult<T> = Result<T, TwError>;

impl TwError {
    pub fn new(code: &'static str) -> Self {
        Self {
            code,
            message: None,
            status: None,
            retry_after_ms: None,
        }
    }

    /// The message is sanitized before it is stored.
    pub fn with_message(code: &'static str, message: &str) -> Self {
        let clean = sanitize(message);
        Self {
            code,
            message: if clean.is_empty() { None } else { Some(clean) },
            status: None,
            retry_after_ms: None,
        }
    }

    pub fn status(mut self, status: u16) -> Self {
        self.status = Some(status);
        self
    }

    pub fn retry_after(mut self, ms: u64) -> Self {
        self.retry_after_ms = Some(ms);
        self
    }

    pub fn to_json(&self) -> Value {
        let mut out = json!({ "error": self.code });
        if let Some(message) = &self.message {
            out["message"] = json!(message);
        }
        if let Some(status) = self.status {
            out["status"] = json!(status);
        }
        if let Some(ms) = self.retry_after_ms {
            out["retryAfterMs"] = json!(ms);
        }
        out
    }
}

impl fmt::Display for TwError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match &self.message {
            Some(message) => write!(f, "{}: {}", self.code, message),
            None => f.write_str(self.code),
        }
    }
}

impl std::error::Error for TwError {}

/// A JSON body that cannot be parsed never echoes serde's message (it may quote content).
pub fn malformed() -> TwError {
    TwError::new(code::MALFORMED)
}

const MAX_MESSAGE_CHARS: usize = 200;

/// Keeps error text safe to log and to hand to Dart: control characters are removed,
/// query strings are cut, long token-like runs are replaced and the length is bounded.
pub fn sanitize(text: &str) -> String {
    let mut words: Vec<String> = Vec::new();
    for raw in text.split_whitespace() {
        let mut word: String = raw.chars().filter(|c| !c.is_control()).collect();
        if word.is_empty() {
            continue;
        }
        if let Some(index) = word.find('?') {
            word.truncate(index);
        }
        if let Some(index) = word.find('#') {
            word.truncate(index);
        }
        let trimmed = word.trim_matches(|c: char| !c.is_ascii_alphanumeric());
        let token_like = trimmed.chars().count() >= 24
            && trimmed
                .chars()
                .all(|c| c.is_ascii_alphanumeric() || c == '_' || c == '-');
        if token_like {
            words.push("[redacted]".to_string());
        } else if !word.is_empty() {
            words.push(word);
        }
    }
    let joined = words.join(" ");
    crate::util::truncate_chars(&joined, MAX_MESSAGE_CHARS)
}

/// The longest closed-vocabulary code that [`sanitize_code`] hands on untouched, in bytes.
const MAX_CODE_BYTES: usize = 64;

/// True for a closed-vocabulary code: lower-case ASCII words joined by `_`, so `unauthorized`
/// or `client_sent_inbound_traffic`. Prose has spaces or punctuation and is never a code.
pub fn is_code(text: &str) -> bool {
    !text.is_empty()
        && text.len() <= MAX_CODE_BYTES
        && text
            .bytes()
            .all(|b| b.is_ascii_lowercase() || b.is_ascii_digit() || b == b'_')
}

/// [`sanitize`] for a value that is a code, not prose. A code comes from a closed vocabulary
/// and cannot hold a secret, but `sanitize` reads any 24-character run of letters, digits and
/// `_` as a token and would replace a long code (`client_sent_inbound_traffic`) with
/// `[redacted]`. A code-shaped value therefore passes untouched; anything else is scrubbed
/// like every other text that leaves the core.
pub fn sanitize_code(text: &str) -> String {
    if is_code(text) {
        text.to_string()
    } else {
        sanitize(text)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn sanitize_code_keeps_a_long_code_and_still_scrubs_prose() {
        // 27 and 30 characters: `sanitize` alone reads both as a token.
        for code in [
            "client_sent_inbound_traffic",
            "optional_subscriptions_missing",
        ] {
            assert_eq!(sanitize(code), "[redacted]", "the premise: {code}");
            assert!(is_code(code), "{code}");
            assert_eq!(sanitize_code(code), code);
        }
        assert_eq!(sanitize_code("unauthorized"), "unauthorized");
        // Not code-shaped: spaces, punctuation, upper case, empty or too long.
        let too_long = "a".repeat(MAX_CODE_BYTES + 1);
        for prose in [
            "socket closed",
            "https://id.example/oauth?access_token=abcdef0123456789abcdef",
            "Unauthorized",
            "",
            too_long.as_str(),
        ] {
            assert!(!is_code(prose), "{prose}");
        }
        assert!(is_code(&"a".repeat(MAX_CODE_BYTES)));
        let scrubbed =
            sanitize_code("https://id.example/oauth?access_token=abcdef0123456789abcdef");
        assert!(!scrubbed.contains("access_token"), "{scrubbed}");
        assert_eq!(
            sanitize_code("abcdefghijklmnopqrstuvwxyz0123 and more"),
            "[redacted] and more"
        );
    }

    #[test]
    fn sanitize_cuts_query_strings_and_token_like_runs() {
        let text = "failed https://x.example/a?token=abcdefghijklmnopqrstuvwxyz0123 Bearer abcdefghijklmnopqrstuvwxyz012345";
        let clean = sanitize(text);
        assert!(!clean.contains("token="), "{clean}");
        assert!(!clean.contains("abcdefghijklmnopqrstuvwxyz"), "{clean}");
        assert!(clean.contains("[redacted]"));
        assert!(clean.contains("https://x.example/a"));
    }

    #[test]
    fn sanitize_removes_control_characters_and_bounds_length() {
        let long = "word ".repeat(200);
        let clean = sanitize(&format!("a\u{0}b\r\n{long}"));
        assert!(clean.chars().count() <= MAX_MESSAGE_CHARS);
        assert!(!clean.contains('\u{0}'));
    }

    #[test]
    fn to_json_carries_optional_fields() {
        let error = TwError::with_message(code::RATE_LIMITED, "slow down")
            .status(429)
            .retry_after(1500);
        let value = error.to_json();
        assert_eq!(value["error"], "rate_limited");
        assert_eq!(value["status"], 429);
        assert_eq!(value["retryAfterMs"], 1500);
        assert_eq!(value["message"], "slow down");
        assert_eq!(
            TwError::new(code::CANCELLED).to_json(),
            json!({"error":"cancelled"})
        );
    }
}
