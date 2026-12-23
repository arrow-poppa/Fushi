//! The user's own twitch.tv web session, which they can opt into for direct playback
//! (docs/agent/decision-board.md, Round 5).
//!
//! The token is what a browser keeps in its session cookie, so it stands for the whole signed-in
//! account on the site. What holds for it:
//!
//! * It is taken only when Twitch's validate endpoint says that it belongs to the account signed
//!   in to Fushi. Apart from that question, only the playback-token request in `gql.rs` carries
//!   it. It leaves the process only while direct playback is allowed, and no redirect is followed
//!   with it.
//! * It lives inside [`AuthManager`], under the same lock as the account session, and is dropped
//!   with it. The host keeps its own copy in its vault and is told to delete it
//!   (`webSessionDropped` in the reply envelope).
//! * No reply, error or `Debug` output repeats it.

use crate::auth::{AuthManager, Secret};
use crate::config::Ctx;
use crate::error::{TwError, TwResult, code, malformed};
use crate::gql::{build_client, send};
use crate::net::{join_base, parse_json_body, parse_url, status_error};
use reqwest::header::{AUTHORIZATION, HeaderValue};
use serde_json::{Value, json};

/// The version of the record the host stores: `{v, token, userId, login}`.
const RECORD_VERSION: u64 = 1;
/// Longer than any token Twitch issues; a value past it is not one.
const MAX_TOKEN_BYTES: usize = 256;
const MAX_VALIDATE_BYTES: usize = 64 * 1024;

/// The warning of a source resolved anonymously because Twitch refused the web session.
pub const WARNING_REJECTED: &str = "web_session_rejected";
/// Followed by `:<code>`: the request with the web session failed and the anonymous one did not.
pub const WARNING_FAILED: &str = "web_session_failed";

/// A web session of the signed-in account.
#[derive(Debug, Clone)]
pub struct WebSession {
    pub(crate) token: Secret,
    pub(crate) user_id: String,
    pub(crate) login: String,
}

/// Why the core let go of a web session. The host deletes its stored copy in every case.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Dropped {
    /// Twitch refused it.
    Rejected,
    /// The account it belongs to is no longer the signed-in one.
    AccountChanged,
    /// The user switched it off.
    Removed,
}

impl Dropped {
    /// The wire value of `webSessionDropped`.
    pub fn as_str(self) -> &'static str {
        match self {
            Self::Rejected => "rejected",
            Self::AccountChanged => "account",
            Self::Removed => "removed",
        }
    }
}

/// `OAuth <token>` as a header value that HTTP/2 does not index and `Debug` does not print.
pub(crate) fn authorization(token: &Secret) -> TwResult<HeaderValue> {
    let mut value =
        HeaderValue::from_str(&format!("OAuth {}", token.expose())).map_err(|_| unusable())?;
    value.set_sensitive(true);
    Ok(value)
}

pub(crate) fn not_signed_in() -> TwError {
    TwError::with_message(
        code::AUTHORIZATION_REQUIRED,
        "sign in to Twitch in Fushi first",
    )
}

fn unusable() -> TwError {
    TwError::with_message(code::INVALID_REQUEST, "the web session is not usable")
}

/// A token is printable ASCII without spaces. Anything else never reaches a header.
fn usable_token(text: Option<&str>) -> TwResult<Secret> {
    text.filter(|token| {
        !token.is_empty()
            && token.len() <= MAX_TOKEN_BYTES
            && token.bytes().all(|byte| byte.is_ascii_graphic())
    })
    .map(Secret::new)
    .ok_or_else(unusable)
}

/// Hands `session` to the account session and answers whose it is, never the token.
fn keep(auth: &AuthManager, session: WebSession) -> TwResult<Value> {
    let reply = json!({"userId": session.user_id, "login": session.login});
    auth.keep_web_session(session)?;
    Ok(reply)
}

/// Asks Twitch whose `token` is, and keeps it when the answer is the signed-in account.
pub async fn link(auth: &AuthManager, ctx: &Ctx, token: Option<&str>) -> TwResult<Value> {
    if !ctx.cfg.direct_playback_enabled {
        return Err(TwError::with_message(
            code::AUTHORIZATION_REQUIRED,
            "direct playback is switched off",
        ));
    }
    let token = usable_token(token)?;
    // With nobody signed in there is nothing to compare with, and nothing is sent.
    if auth.user_id().is_none() {
        return Err(not_signed_in());
    }
    let url = parse_url(
        &join_base(&ctx.cfg.oauth_base_url, "validate"),
        ctx.allow_local(),
        false,
    )?;
    let request = build_client(&ctx.cfg)?
        .get(url)
        .header(AUTHORIZATION, authorization(&token)?);
    let reply = send(request, MAX_VALIDATE_BYTES).await?;
    match reply.status {
        200 => {}
        401 => {
            return Err(TwError::with_message(
                code::UNAUTHORIZED,
                "Twitch does not accept this web session",
            )
            .status(401));
        }
        status => return Err(status_error(status, &Value::Null, reply.retry_after_ms)),
    }
    let body = parse_json_body(&reply.body)?;
    let text = |key: &str| body.get(key).and_then(Value::as_str).unwrap_or("");
    let user_id = text("user_id");
    if user_id.is_empty() {
        return Err(malformed());
    }
    let session = WebSession {
        token,
        user_id: user_id.to_string(),
        login: text("login").to_string(),
    };
    keep(auth, session)
}

/// Puts back the record the host stored. Nothing is sent: a token Twitch no longer accepts is
/// found out by the first playback request that carries it.
pub fn restore(auth: &AuthManager, record: &Value) -> TwResult<Value> {
    let parsed = match record {
        Value::String(text) => serde_json::from_str::<Value>(text).map_err(|_| unusable())?,
        other => other.clone(),
    };
    if parsed.get("v").and_then(Value::as_u64) != Some(RECORD_VERSION) {
        return Err(unusable());
    }
    let text = |key: &str| parsed.get(key).and_then(Value::as_str).unwrap_or("");
    let user_id = text("userId");
    if user_id.is_empty() {
        return Err(unusable());
    }
    let session = WebSession {
        token: usable_token(Some(text("token")))?,
        user_id: user_id.to_string(),
        login: text("login").to_string(),
    };
    keep(auth, session)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::config::Shared;
    use crate::test_server::{Mock, Recorded, Reply};
    use std::sync::Arc;

    /// Shaped like a real web session token (30 letters and digits), and not one.
    const TOKEN: &str = "websessiontoken0123456789abcde";

    fn signed_in(user_id: &str) -> Arc<AuthManager> {
        let auth = AuthManager::new();
        let record = json!({
            "v": 1,
            "clientId": "abc123",
            "accessToken": "account-access",
            "userId": user_id,
            "login": "someone",
        });
        assert!(auth.import_record(&record, "abc123"));
        auth
    }

    fn ctx_for(oauth: &Mock, direct: bool) -> Ctx {
        let shared = Shared::new().unwrap();
        shared
            .configure(&json!({
                "clientId": "abc123",
                "allowLocalOverrides": true,
                "oauthBaseUrl": format!("{}/oauth2", oauth.base()),
                "directPlaybackEnabled": direct,
            }))
            .unwrap();
        shared.ctx()
    }

    /// The validate endpoint, answering that a token is `user_id`'s.
    fn validates_as(user_id: &'static str) -> Mock {
        Mock::start(move |_: &Recorded| {
            let body = json!({"client_id": "site", "user_id": user_id, "login": "someone"});
            Reply::json(200, &body)
        })
    }

    #[tokio::test]
    async fn a_token_of_the_signed_in_account_is_kept_and_never_repeated() {
        let oauth = validates_as("42");
        let auth = signed_in("42");
        let reply = link(&auth, &ctx_for(&oauth, true), Some(TOKEN))
            .await
            .unwrap();
        assert_eq!(reply, json!({"userId": "42", "login": "someone"}));
        let kept = auth.web_session_token().unwrap();
        assert_eq!(kept.expose(), TOKEN);
        assert!(!format!("{kept:?}").contains(TOKEN));
        let debug = format!(
            "{:?}",
            WebSession {
                token: Secret::new(TOKEN),
                user_id: "42".to_string(),
                login: "someone".to_string(),
            }
        );
        assert!(!debug.contains(TOKEN), "{debug}");
        assert!(
            !auth.export_record().unwrap().to_string().contains(TOKEN),
            "the account record does not carry it"
        );
        assert!(!auth.status().to_string().contains(TOKEN));

        let seen = oauth.requests();
        assert_eq!(seen.len(), 1);
        assert_eq!(seen[0].method, "GET");
        assert_eq!(seen[0].path(), "/oauth2/validate");
        assert_eq!(
            seen[0].header("authorization"),
            Some(format!("OAuth {TOKEN}").as_str())
        );
        assert!(!seen[0].target.contains(TOKEN) && !seen[0].body.contains(TOKEN));
    }

    #[tokio::test]
    async fn another_accounts_token_and_a_refused_one_are_not_kept() {
        let oauth = validates_as("43");
        let auth = signed_in("42");
        let error = link(&auth, &ctx_for(&oauth, true), Some(TOKEN))
            .await
            .unwrap_err();
        assert_eq!(error.code, code::ACCOUNT_MISMATCH);
        assert!(!error.to_json().to_string().contains(TOKEN));
        assert!(auth.web_session_token().is_none());

        let refused = Mock::start(|_: &Recorded| {
            Reply::json(
                401,
                &json!({"status": 401, "message": "invalid access token"}),
            )
        });
        let error = link(&auth, &ctx_for(&refused, true), Some(TOKEN))
            .await
            .unwrap_err();
        assert_eq!(error.code, code::UNAUTHORIZED);
        assert!(!error.to_json().to_string().contains(TOKEN));

        let broken = Mock::start(|_: &Recorded| Reply::json(200, &json!({"login": "someone"})));
        let error = link(&auth, &ctx_for(&broken, true), Some(TOKEN))
            .await
            .unwrap_err();
        assert_eq!(error.code, code::MALFORMED);
        assert!(auth.web_session_token().is_none());
        assert!(auth.take_web_dropped().is_none(), "nothing was ever held");
    }

    #[tokio::test]
    async fn a_redirected_validation_takes_the_token_nowhere() {
        let elsewhere = Mock::start(|_: &Recorded| Reply::json(200, &json!({"user_id": "42"})));
        let target = format!("{}/collect", elsewhere.base());
        let oauth = Mock::start(move |_: &Recorded| Reply::redirect(&target));
        let auth = signed_in("42");
        let error = link(&auth, &ctx_for(&oauth, true), Some(TOKEN))
            .await
            .unwrap_err();
        assert_eq!(error.code, code::REDIRECT_BLOCKED);
        assert_eq!(elsewhere.count(), 0);
        assert!(auth.web_session_token().is_none());
    }

    #[tokio::test]
    async fn nothing_is_sent_without_an_account_or_with_direct_playback_off() {
        let oauth = validates_as("42");
        let signed_out = AuthManager::new();
        let error = link(&signed_out, &ctx_for(&oauth, true), Some(TOKEN))
            .await
            .unwrap_err();
        assert_eq!(error.code, code::AUTHORIZATION_REQUIRED);
        let auth = signed_in("42");
        let error = link(&auth, &ctx_for(&oauth, false), Some(TOKEN))
            .await
            .unwrap_err();
        assert_eq!(error.code, code::AUTHORIZATION_REQUIRED);
        assert_eq!(oauth.count(), 0);
        assert!(auth.web_session_token().is_none());
    }

    #[tokio::test]
    async fn a_value_that_cannot_be_a_token_is_refused_before_anything_is_sent() {
        let oauth = validates_as("42");
        let auth = signed_in("42");
        let too_long = "a".repeat(MAX_TOKEN_BYTES + 1);
        for bad in [
            None,
            Some(""),
            Some("two words"),
            Some("line\nbreak"),
            Some("caf\u{e9}"),
            Some(too_long.as_str()),
        ] {
            let error = link(&auth, &ctx_for(&oauth, true), bad).await.unwrap_err();
            assert_eq!(error.code, code::INVALID_REQUEST, "{bad:?}");
        }
        assert_eq!(oauth.count(), 0);
    }

    #[test]
    fn a_stored_record_is_put_back_only_for_its_own_account() {
        let record = json!({"v": 1, "token": TOKEN, "userId": "42", "login": "someone"});
        let auth = signed_in("42");
        let reply = restore(&auth, &record).unwrap();
        assert_eq!(reply, json!({"userId": "42", "login": "someone"}));
        assert_eq!(auth.web_session_token().unwrap().expose(), TOKEN);
        let text = Value::String(record.to_string());
        assert!(
            restore(&signed_in("42"), &text).is_ok(),
            "a JSON string too"
        );

        let other = signed_in("43");
        let error = restore(&other, &record).unwrap_err();
        assert_eq!(error.code, code::ACCOUNT_MISMATCH);
        assert!(other.web_session_token().is_none());
        let error = restore(&AuthManager::new(), &record).unwrap_err();
        assert_eq!(error.code, code::AUTHORIZATION_REQUIRED);

        for unusable in [
            Value::Null,
            json!("not json"),
            json!({"v": 2, "token": TOKEN, "userId": "42"}),
            json!({"v": 1, "userId": "42"}),
            json!({"v": 1, "token": TOKEN}),
            json!({"v": 1, "token": "two words", "userId": "42"}),
        ] {
            let error = restore(&signed_in("42"), &unusable).unwrap_err();
            assert_eq!(error.code, code::INVALID_REQUEST, "{unusable}");
            assert!(!error.to_json().to_string().contains(TOKEN));
        }
    }
}
