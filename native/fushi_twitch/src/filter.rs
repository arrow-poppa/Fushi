//! Lightweight native request filter.
//!
//! Opt-in (disabled by default) and lazy: nothing is allocated for the built-in rules until
//! they are switched on. Explicit domain rules, user rules and allowlist overrides are
//! matched with hash lookups on the host and its parent domains (no regex engine, no filter
//! list files, no `adblock-rust` copy; that engine already ships in `fushi_web_core`).
//!
//! Scope: requests made by this crate (playlist fetches, resolver endpoints, later emote and
//! asset fetches). It does not see the segment requests `libmpv` issues itself.

use serde_json::{Value, json};
use std::collections::HashSet;
use std::sync::RwLock;
use std::sync::atomic::{AtomicU64, Ordering};
use url::Url;

pub const MAX_RULES: usize = 5_000;
const MAX_RULE_LEN: usize = 253;

/// A deliberately small set of well-known advertising and tracking hosts. It is only
/// materialized when `builtin` is switched on.
const BUILTIN_DOMAINS: &[&str] = &[
    "doubleclick.net",
    "googlesyndication.com",
    "googleadservices.com",
    "google-analytics.com",
    "googletagmanager.com",
    "googletagservices.com",
    "adservice.google.com",
    "scorecardresearch.com",
    "adsrvr.org",
    "amazon-adsystem.com",
    "criteo.com",
    "criteo.net",
    "taboola.com",
    "outbrain.com",
    "moatads.com",
    "quantserve.com",
    "hotjar.com",
    "adnxs.com",
    "rubiconproject.com",
    "pubmatic.com",
    "openx.net",
    "casalemedia.com",
    "2mdn.net",
    "serving-sys.com",
    "ads-twitter.com",
    "facebook.net",
    "connect.facebook.net",
];

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Rule {
    /// The host or any subdomain of it.
    Domain(String),
    /// Case-insensitive substring of the full URL.
    UrlContains(String),
}

/// Parses one rule line. Supported forms: `example.com`, `||example.com^`, `*.example.com`,
/// `url:/tracking/pixel`, and any token containing `/` (treated as a URL substring).
/// Blank lines and `!` / `#` comments yield `None`.
pub fn parse_rule(line: &str) -> Option<Rule> {
    let text = line.trim();
    if text.is_empty() || text.starts_with('!') || text.starts_with('#') {
        return None;
    }
    if text.len() > MAX_RULE_LEN {
        return None;
    }
    if let Some(rest) = text.strip_prefix("url:") {
        let rest = rest.trim().to_ascii_lowercase();
        return if rest.is_empty() {
            None
        } else {
            Some(Rule::UrlContains(rest))
        };
    }
    let text = text.strip_prefix("||").unwrap_or(text);
    let text = text.strip_suffix('^').unwrap_or(text);
    let text = text.strip_prefix("*.").unwrap_or(text);
    let lower = text.to_ascii_lowercase();
    if lower.contains('/') {
        return Some(Rule::UrlContains(lower));
    }
    let valid_host = !lower.is_empty()
        && lower
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b == b'.' || b == b'-')
        && !lower.starts_with('.')
        && !lower.ends_with('.');
    if valid_host {
        Some(Rule::Domain(lower))
    } else {
        None
    }
}

/// True when `host` equals an entry or is a subdomain of one. Bare TLDs never match.
fn host_matches(host: &str, set: &HashSet<String>) -> bool {
    if set.is_empty() {
        return false;
    }
    let mut candidate = host;
    loop {
        if set.contains(candidate) {
            return true;
        }
        match candidate.split_once('.') {
            Some((_, rest)) if rest.contains('.') => candidate = rest,
            _ => return false,
        }
    }
}

#[derive(Debug, Default)]
struct FilterState {
    enabled: bool,
    builtin: bool,
    block_domains: HashSet<String>,
    block_urls: Vec<String>,
    allow_domains: HashSet<String>,
    allow_urls: Vec<String>,
    builtin_domains: HashSet<String>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Decision {
    pub allowed: bool,
    /// `disabled`, `allowlist`, `blocked_domain`, `blocked_rule`, `builtin` or `no_match`.
    pub reason: &'static str,
}

#[derive(Debug, Default)]
pub struct RequestFilter {
    state: RwLock<FilterState>,
    blocked: AtomicU64,
    allowed: AtomicU64,
}

fn sort_rules(lines: &[String]) -> (HashSet<String>, Vec<String>) {
    let mut domains = HashSet::new();
    let mut urls = Vec::new();
    for rule in lines.iter().take(MAX_RULES).filter_map(|l| parse_rule(l)) {
        match rule {
            Rule::Domain(domain) => {
                domains.insert(domain);
            }
            Rule::UrlContains(part) => urls.push(part),
        }
    }
    (domains, urls)
}

impl RequestFilter {
    pub fn new() -> Self {
        Self::default()
    }

    /// Replaces the whole configuration. `block` merges explicit domain rules and user rules.
    pub fn configure(&self, enabled: bool, builtin: bool, block: &[String], allow: &[String]) {
        let (block_domains, block_urls) = sort_rules(block);
        let (allow_domains, allow_urls) = sort_rules(allow);
        let builtin_domains: HashSet<String> = if enabled && builtin {
            BUILTIN_DOMAINS.iter().map(|d| (*d).to_string()).collect()
        } else {
            HashSet::new()
        };
        let mut state = self.state.write().unwrap_or_else(|e| e.into_inner());
        *state = FilterState {
            enabled,
            builtin,
            block_domains,
            block_urls,
            allow_domains,
            allow_urls,
            builtin_domains,
        };
    }

    pub fn is_enabled(&self) -> bool {
        self.state.read().unwrap_or_else(|e| e.into_inner()).enabled
    }

    /// Allowlist entries win over every block rule. Counters only move while enabled.
    pub fn evaluate(&self, url: &Url) -> Decision {
        let state = self.state.read().unwrap_or_else(|e| e.into_inner());
        if !state.enabled {
            return Decision {
                allowed: true,
                reason: "disabled",
            };
        }
        let host = url.host_str().unwrap_or("").to_ascii_lowercase();
        let lowered = url.as_str().to_ascii_lowercase();
        let verdict = if host_matches(&host, &state.allow_domains)
            || state.allow_urls.iter().any(|part| lowered.contains(part))
        {
            Decision {
                allowed: true,
                reason: "allowlist",
            }
        } else if host_matches(&host, &state.block_domains) {
            Decision {
                allowed: false,
                reason: "blocked_domain",
            }
        } else if host_matches(&host, &state.builtin_domains) {
            Decision {
                allowed: false,
                reason: "builtin",
            }
        } else if state.block_urls.iter().any(|part| lowered.contains(part)) {
            Decision {
                allowed: false,
                reason: "blocked_rule",
            }
        } else {
            Decision {
                allowed: true,
                reason: "no_match",
            }
        };
        if verdict.allowed {
            self.allowed.fetch_add(1, Ordering::Relaxed);
        } else {
            self.blocked.fetch_add(1, Ordering::Relaxed);
        }
        verdict
    }

    pub fn reset_counters(&self) {
        self.blocked.store(0, Ordering::Relaxed);
        self.allowed.store(0, Ordering::Relaxed);
    }

    pub fn stats(&self) -> Value {
        let state = self.state.read().unwrap_or_else(|e| e.into_inner());
        json!({
            "enabled": state.enabled,
            "builtin": state.builtin,
            "blockedCount": self.blocked.load(Ordering::Relaxed),
            "allowedCount": self.allowed.load(Ordering::Relaxed),
            "domainRules": state.block_domains.len(),
            "urlRules": state.block_urls.len(),
            "allowRules": state.allow_domains.len() + state.allow_urls.len(),
            "builtinRules": state.builtin_domains.len(),
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn url(text: &str) -> Url {
        Url::parse(text).unwrap()
    }

    fn lines(items: &[&str]) -> Vec<String> {
        items.iter().map(|s| (*s).to_string()).collect()
    }

    #[test]
    fn disabled_filter_allows_everything_and_counts_nothing() {
        let filter = RequestFilter::new();
        assert!(!filter.is_enabled());
        filter.configure(false, true, &lines(&["ads.example.com"]), &[]);
        let decision = filter.evaluate(&url("https://ads.example.com/x"));
        assert_eq!(
            decision,
            Decision {
                allowed: true,
                reason: "disabled"
            }
        );
        assert_eq!(filter.stats()["allowedCount"], 0);
        assert_eq!(
            filter.stats()["builtinRules"],
            0,
            "lazy: nothing built while disabled"
        );
    }

    #[test]
    fn rule_syntax_is_parsed_into_domain_and_url_rules() {
        assert_eq!(
            parse_rule("||Ads.Example.com^"),
            Some(Rule::Domain("ads.example.com".into()))
        );
        assert_eq!(
            parse_rule("*.tracker.net"),
            Some(Rule::Domain("tracker.net".into()))
        );
        assert_eq!(
            parse_rule("example.org"),
            Some(Rule::Domain("example.org".into()))
        );
        assert_eq!(
            parse_rule("url:/Pixel.GIF"),
            Some(Rule::UrlContains("/pixel.gif".into()))
        );
        assert_eq!(
            parse_rule("example.com/ads/"),
            Some(Rule::UrlContains("example.com/ads/".into()))
        );
        assert_eq!(parse_rule("! comment"), None);
        assert_eq!(parse_rule("# comment"), None);
        assert_eq!(parse_rule("   "), None);
        assert_eq!(parse_rule("bad host!"), None);
        assert_eq!(parse_rule(".leading.dot"), None);
        assert_eq!(parse_rule(&"a".repeat(300)), None);
    }

    #[test]
    fn domain_rules_match_subdomains_but_not_lookalikes() {
        let filter = RequestFilter::new();
        filter.configure(true, false, &lines(&["tracker.example"]), &[]);
        assert!(!filter.evaluate(&url("https://tracker.example/a")).allowed);
        assert!(
            !filter
                .evaluate(&url("https://cdn.eu.tracker.example/a"))
                .allowed
        );
        assert!(
            filter
                .evaluate(&url("https://nottracker.example/a"))
                .allowed
        );
        assert!(
            filter
                .evaluate(&url("https://tracker.example.org/a"))
                .allowed
        );
        assert!(filter.evaluate(&url("https://example/a")).allowed);
    }

    #[test]
    fn allowlist_wins_over_block_rules() {
        let filter = RequestFilter::new();
        filter.configure(
            true,
            true,
            &lines(&["example.com", "url:/telemetry"]),
            &lines(&["cdn.example.com", "url:/telemetry/allowed"]),
        );
        assert!(!filter.evaluate(&url("https://example.com/")).allowed);
        let allowed = filter.evaluate(&url("https://cdn.example.com/lib.js"));
        assert_eq!(
            allowed,
            Decision {
                allowed: true,
                reason: "allowlist"
            }
        );
        assert!(
            !filter
                .evaluate(&url("https://other.test/telemetry/x"))
                .allowed
        );
        assert!(
            filter
                .evaluate(&url("https://other.test/telemetry/allowed/x"))
                .allowed
        );
        // An allowlisted host beats the built-in tracker list too.
        filter.configure(true, true, &[], &lines(&["googletagmanager.com"]));
        assert!(
            filter
                .evaluate(&url("https://www.googletagmanager.com/gtm.js"))
                .allowed
        );
    }

    #[test]
    fn builtin_rules_are_optional_and_lightweight() {
        let filter = RequestFilter::new();
        filter.configure(true, false, &[], &[]);
        assert!(
            filter
                .evaluate(&url("https://ad.doubleclick.net/x"))
                .allowed
        );
        filter.configure(true, true, &[], &[]);
        let decision = filter.evaluate(&url("https://ad.doubleclick.net/x"));
        assert_eq!(
            decision,
            Decision {
                allowed: false,
                reason: "builtin"
            }
        );
        assert!(
            filter
                .evaluate(&url(&format!(
                    "{}/api/channel/hls/x.m3u8",
                    crate::gql::DEFAULT_USHER_BASE_URL
                )))
                .allowed,
            "the built-in rules never block the hosts of Twitch's own streams"
        );
        assert!(
            filter
                .evaluate(&url("https://static-cdn.jtvnw.net/x.png"))
                .allowed
        );
        assert!(
            filter
                .evaluate(&url("https://api.twitch.tv/helix/users"))
                .allowed
        );
        assert_eq!(filter.stats()["builtinRules"], BUILTIN_DOMAINS.len());
    }

    #[test]
    fn counters_track_blocked_and_allowed_and_can_be_reset() {
        let filter = RequestFilter::new();
        filter.configure(true, false, &lines(&["blocked.test"]), &[]);
        filter.evaluate(&url("https://blocked.test/a"));
        filter.evaluate(&url("https://blocked.test/b"));
        filter.evaluate(&url("https://fine.test/a"));
        let stats = filter.stats();
        assert_eq!(stats["blockedCount"], 2);
        assert_eq!(stats["allowedCount"], 1);
        assert_eq!(stats["domainRules"], 1);
        filter.reset_counters();
        assert_eq!(filter.stats()["blockedCount"], 0);
    }

    #[test]
    fn rule_count_is_capped() {
        let many: Vec<String> = (0..MAX_RULES + 50)
            .map(|i| format!("host{i}.test"))
            .collect();
        let filter = RequestFilter::new();
        filter.configure(true, false, &many, &[]);
        assert_eq!(filter.stats()["domainRules"], MAX_RULES);
    }

    #[test]
    fn host_matching_stops_before_bare_tlds() {
        let mut set = HashSet::new();
        set.insert("com".to_string());
        assert!(
            !host_matches("example.com", &set),
            "a bare TLD rule must not block a whole TLD"
        );
        set.insert("example.com".to_string());
        assert!(host_matches("a.b.example.com", &set));
        assert!(!host_matches("", &HashSet::new()));
    }
}
