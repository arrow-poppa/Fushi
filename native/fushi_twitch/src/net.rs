//! URL policy, bounded body reads, error mapping and the injectable HTTP fetcher.

use crate::config::{Ctx, Shared};
use crate::error::{TwError, TwResult, code};
use futures_util::future::BoxFuture;
use serde_json::Value;
use std::net::Ipv4Addr;
use std::sync::Arc;
use std::time::Duration;
use url::{Host, Url};

pub fn is_local_host(url: &Url) -> bool {
    match url.host() {
        Some(Host::Domain(domain)) => domain.eq_ignore_ascii_case("localhost"),
        Some(Host::Ipv4(ip)) => ip.is_loopback(),
        Some(Host::Ipv6(ip)) => ip.is_loopback(),
        None => false,
    }
}

/// `https`/`wss` are always acceptable. `http`/`ws` only for loopback hosts and only when
/// the explicit local override is on. URLs carrying credentials are never acceptable.
pub fn url_allowed(url: &Url, allow_local: bool) -> bool {
    if !url.username().is_empty() || url.password().is_some() {
        return false;
    }
    match url.scheme() {
        "https" | "wss" => url.host().is_some(),
        "http" | "ws" => allow_local && is_local_host(url),
        _ => false,
    }
}

/// An address literal that only means something on this machine or its network.
fn is_private_host(url: &Url) -> bool {
    let private_v4 = |ip: Ipv4Addr| {
        ip.is_private() || ip.is_loopback() || ip.is_link_local() || ip.is_unspecified()
    };
    match url.host() {
        Some(Host::Domain(_)) => is_local_host(url),
        Some(Host::Ipv4(ip)) => private_v4(ip),
        Some(Host::Ipv6(ip)) => match ip.to_ipv4_mapped() {
            Some(ip) => private_v4(ip),
            None => {
                ip.is_loopback()
                    || ip.is_unspecified()
                    || ip.is_unique_local()
                    || ip.is_unicast_link_local()
            }
        },
        None => false,
    }
}

/// [`url_allowed`] for a target the user did not configure but a server named: it must not send
/// a request into the user's own network either. A server that is already there may point at
/// itself. Only address literals are seen here, not what a name resolves to.
pub fn redirect_allowed(from: Option<&Url>, to: &Url, allow_local: bool) -> bool {
    url_allowed(to, allow_local)
        && (allow_local
            || !is_private_host(to)
            || from.is_some_and(|from| from.host() == to.host()))
}

/// Parses and validates a URL. `websocket` selects the `ws`/`wss` family.
pub fn parse_url(raw: &str, allow_local: bool, websocket: bool) -> TwResult<Url> {
    let url = Url::parse(raw.trim())
        .map_err(|_| TwError::with_message(code::INVALID_REQUEST, "invalid url"))?;
    let family_ok = match url.scheme() {
        "http" | "https" => !websocket,
        "ws" | "wss" => websocket,
        _ => false,
    };
    if !family_ok {
        return Err(TwError::with_message(
            code::INSECURE_URL,
            "unsupported url scheme",
        ));
    }
    if !url_allowed(&url, allow_local) {
        return Err(TwError::with_message(
            code::INSECURE_URL,
            "url must use https (plain http is limited to explicit local overrides)",
        ));
    }
    Ok(url)
}

pub fn join_base(base: &str, path: &str) -> String {
    format!(
        "{}/{}",
        base.trim_end_matches('/'),
        path.trim_start_matches('/')
    )
}

/// Maps a transport error to a stable code. The reqwest `Display` output contains the URL
/// (including signed query parameters), so it is never forwarded.
pub fn map_reqwest_error(error: &reqwest::Error) -> TwError {
    if error.is_timeout() {
        TwError::with_message(code::TIMEOUT, "request timed out")
    } else if error.is_redirect() {
        TwError::with_message(code::REDIRECT_BLOCKED, "redirect was blocked")
    } else if error.is_connect() {
        TwError::with_message(code::NETWORK, "connection failed")
    } else if error.is_builder() {
        TwError::with_message(code::INVALID_REQUEST, "request could not be built")
    } else if error.is_decode() {
        TwError::with_message(code::MALFORMED, "response could not be decoded")
    } else {
        TwError::with_message(code::NETWORK, "network error")
    }
}

/// Reads a body in chunks and fails as soon as `limit` is exceeded (also protects against
/// compression bombs because `chunk()` yields decoded bytes).
pub async fn read_limited(response: &mut reqwest::Response, limit: usize) -> TwResult<Vec<u8>> {
    if let Some(length) = response.content_length() {
        if length > limit as u64 {
            return Err(TwError::new(code::TOO_LARGE));
        }
    }
    let mut body: Vec<u8> = Vec::new();
    loop {
        match response.chunk().await {
            Ok(Some(chunk)) => {
                if body.len().saturating_add(chunk.len()) > limit {
                    return Err(TwError::new(code::TOO_LARGE));
                }
                body.extend_from_slice(&chunk);
            }
            Ok(None) => break,
            Err(error) => return Err(map_reqwest_error(&error)),
        }
    }
    Ok(body)
}

pub fn parse_json_body(bytes: &[u8]) -> TwResult<Value> {
    if bytes.is_empty() {
        return Ok(Value::Null);
    }
    serde_json::from_slice(bytes).map_err(|_| crate::error::malformed())
}

pub fn header_u64(headers: &reqwest::header::HeaderMap, name: &str) -> Option<u64> {
    headers
        .get(name)
        .and_then(|value| value.to_str().ok())
        .and_then(|text| text.trim().parse::<u64>().ok())
}

/// Maps an HTTP status plus Twitch's JSON error body to a stable error.
pub fn status_error(status: u16, body: &Value, retry_after_ms: Option<u64>) -> TwError {
    let message = body
        .get("message")
        .or_else(|| body.get("error_description"))
        .or_else(|| body.get("error"))
        .and_then(Value::as_str)
        .unwrap_or("");
    let error_code = match status {
        400 | 422 => code::INVALID_REQUEST,
        401 => code::UNAUTHORIZED,
        403 => code::FORBIDDEN,
        404 => code::NOT_FOUND,
        409 => code::CONFLICT,
        429 => code::RATE_LIMITED,
        500..=599 => code::SERVER_ERROR,
        _ => code::HTTP_STATUS,
    };
    let mut error = TwError::with_message(error_code, message).status(status);
    if let Some(ms) = retry_after_ms {
        error = error.retry_after(ms);
    }
    error
}

/// Transport-level failures that are worth another attempt.
pub fn is_retryable(error: &TwError) -> bool {
    matches!(
        error.code,
        code::NETWORK | code::TIMEOUT | code::SERVER_ERROR | code::RATE_LIMITED
    )
}

pub struct FetchRequest {
    pub url: Url,
    pub headers: Vec<(String, String)>,
    pub max_bytes: usize,
    pub timeout: Duration,
}

#[derive(Debug, Clone)]
pub struct FetchResponse {
    pub status: u16,
    pub body: Vec<u8>,
    pub content_type: Option<String>,
}

/// Seam between the resolvers / playlist code and the network. The production
/// implementation uses the shared reqwest client; tests script it.
pub trait Fetcher: Send + Sync {
    fn get<'a>(&'a self, request: FetchRequest) -> BoxFuture<'a, TwResult<FetchResponse>>;
}

pub struct ReqwestFetcher {
    shared: Arc<Shared>,
}

impl ReqwestFetcher {
    pub fn new(shared: Arc<Shared>) -> Self {
        Self { shared }
    }
}

impl Fetcher for ReqwestFetcher {
    fn get<'a>(&'a self, request: FetchRequest) -> BoxFuture<'a, TwResult<FetchResponse>> {
        Box::pin(async move {
            let ctx: Ctx = self.shared.ctx();
            let mut builder = ctx.http.get(request.url.clone()).timeout(request.timeout);
            for (name, value) in &request.headers {
                builder = builder.header(name.as_str(), value.as_str());
            }
            let mut response = builder
                .send()
                .await
                .map_err(|error| map_reqwest_error(&error))?;
            let status = response.status().as_u16();
            let content_type = response
                .headers()
                .get(reqwest::header::CONTENT_TYPE)
                .and_then(|value| value.to_str().ok())
                .map(str::to_string);
            let body = read_limited(&mut response, request.max_bytes).await?;
            Ok(FetchResponse {
                status,
                body,
                content_type,
            })
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn https_is_always_allowed_and_http_only_for_loopback_override() {
        let https = Url::parse("https://api.twitch.tv/helix").unwrap();
        assert!(url_allowed(&https, false));
        let local = Url::parse("http://127.0.0.1:8080/x").unwrap();
        assert!(!url_allowed(&local, false));
        assert!(url_allowed(&local, true));
        let localhost = Url::parse("http://localhost:8080/x").unwrap();
        assert!(url_allowed(&localhost, true));
        let v6 = Url::parse("http://[::1]:8080/x").unwrap();
        assert!(url_allowed(&v6, true));
        let remote = Url::parse("http://example.com/x").unwrap();
        assert!(!url_allowed(&remote, true));
        let lookalike = Url::parse("http://127.0.0.1.example.com/x").unwrap();
        assert!(!url_allowed(&lookalike, true));
        let creds = Url::parse("https://user:pw@example.com/").unwrap();
        assert!(!url_allowed(&creds, true));
        let file = Url::parse("file:///etc/passwd").unwrap();
        assert!(!url_allowed(&file, true));
    }

    #[test]
    fn a_redirect_never_leads_into_the_private_network() {
        let public = Url::parse("https://api.example.com/a").unwrap();
        let allowed = |from: &Url, to: &str, allow_local: bool| {
            redirect_allowed(Some(from), &Url::parse(to).unwrap(), allow_local)
        };
        for to in [
            "https://other.example.com/b",
            "https://93.184.216.34/b",
            "https://[2606:4700::1111]/b",
        ] {
            assert!(allowed(&public, to, false), "{to}");
        }
        for to in [
            "http://other.example.com/b",
            "https://user@other.example.com/b",
            "https://localhost/b",
            "https://127.0.0.1/b",
            "https://10.0.0.8/b",
            "https://172.16.0.1/b",
            "https://192.168.1.1/b",
            "https://169.254.169.254/latest",
            "https://0.0.0.0/b",
            "https://[::1]/b",
            "https://[fe80::1]/b",
            "https://[fd00::1]/b",
            "https://[::ffff:10.0.0.8]/b",
        ] {
            assert!(!allowed(&public, to, false), "{to}");
            assert!(!redirect_allowed(None, &Url::parse(to).unwrap(), false));
        }
        // An endpoint the user runs at home may still redirect to itself, and to nothing else.
        let home = Url::parse("https://192.168.1.5/a").unwrap();
        assert!(allowed(&home, "https://192.168.1.5/b", false));
        assert!(!allowed(&home, "https://192.168.1.1/b", false));
        assert!(allowed(&public, "http://127.0.0.1:8080/b", true));
    }

    #[test]
    fn parse_url_respects_the_websocket_family() {
        assert!(parse_url("wss://eventsub.wss.twitch.tv/ws", false, true).is_ok());
        assert!(parse_url("ws://127.0.0.1:9/ws", true, true).is_ok());
        assert_eq!(
            parse_url("ws://127.0.0.1:9/ws", false, true)
                .unwrap_err()
                .code,
            code::INSECURE_URL
        );
        assert_eq!(
            parse_url("https://example.com", true, true)
                .unwrap_err()
                .code,
            code::INSECURE_URL
        );
        assert_eq!(
            parse_url("wss://example.com", true, false)
                .unwrap_err()
                .code,
            code::INSECURE_URL
        );
        assert_eq!(
            parse_url("not a url", true, false).unwrap_err().code,
            code::INVALID_REQUEST
        );
    }

    #[test]
    fn join_base_handles_slashes() {
        assert_eq!(join_base("https://a/b/", "/c"), "https://a/b/c");
        assert_eq!(join_base("https://a/b", "c"), "https://a/b/c");
    }

    #[test]
    fn status_errors_map_to_stable_codes_without_leaking_tokens() {
        let body = json!({"status": 401, "message": "Invalid OAuth token"});
        let error = status_error(401, &body, None);
        assert_eq!(error.code, code::UNAUTHORIZED);
        assert_eq!(error.status, Some(401));
        assert_eq!(
            status_error(429, &json!({}), Some(2000)).retry_after_ms,
            Some(2000)
        );
        assert_eq!(status_error(404, &json!({}), None).code, code::NOT_FOUND);
        assert_eq!(status_error(503, &json!({}), None).code, code::SERVER_ERROR);
        assert_eq!(status_error(418, &json!({}), None).code, code::HTTP_STATUS);
        let leaky = json!({"message": "bad token abcdefghijklmnopqrstuvwxyz0123456789"});
        let message = status_error(400, &leaky, None).message.unwrap();
        assert!(!message.contains("abcdefghijklmnopqrstuvwxyz"));
    }

    #[test]
    fn only_transient_failures_are_retryable() {
        assert!(is_retryable(&TwError::new(code::NETWORK)));
        assert!(is_retryable(&TwError::new(code::TIMEOUT)));
        assert!(is_retryable(&TwError::new(code::SERVER_ERROR)));
        assert!(!is_retryable(&TwError::new(code::UNAUTHORIZED)));
        assert!(!is_retryable(&TwError::new(code::NOT_FOUND)));
    }

    #[test]
    fn json_body_parsing_never_echoes_content() {
        assert_eq!(parse_json_body(b"").unwrap(), Value::Null);
        assert_eq!(parse_json_body(b"{\"a\":1}").unwrap()["a"], 1);
        let error = parse_json_body(b"{secret-token-value").unwrap_err();
        assert_eq!(error.code, code::MALFORMED);
        assert!(error.message.is_none());
    }
}
