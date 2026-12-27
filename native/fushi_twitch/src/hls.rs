//! Lightweight RFC 8216 master and media playlist parser and validator.
//!
//! There is no media relaying or transcoding here: the parsed structure only drives quality
//! selection, DVR/live-edge capability decisions and expiry-aware recovery, while `libmpv`
//! fetches the segments itself.

use crate::config::MAX_PLAYLIST_BYTES;
use crate::error::{TwError, TwResult, code};
use serde::Serialize;
use serde_json::Value;
use url::Url;

pub const MAX_SEGMENTS: usize = 20_000;
pub const MAX_VARIANTS: usize = 256;
/// Only the newest segments are echoed to Dart; `segmentCount` carries the full size.
const SEGMENT_TAIL: usize = 64;
const VIDEO_CODEC_PREFIXES: &[&str] = &[
    "avc1", "avc3", "hvc1", "hev1", "av01", "vp09", "vp08", "dvh1", "dvhe", "mp4v",
];

#[derive(Debug, Clone, Serialize, PartialEq)]
#[serde(rename_all = "camelCase")]
pub struct HlsVariant {
    pub uri: String,
    pub name: String,
    pub bandwidth: u64,
    pub average_bandwidth: Option<u64>,
    pub width: Option<u32>,
    pub height: Option<u32>,
    pub frame_rate: Option<f64>,
    pub codecs: Option<String>,
    pub video_group: Option<String>,
    pub audio_group: Option<String>,
    pub audio_only: bool,
    pub is_source: bool,
}

#[derive(Debug, Clone, Serialize, PartialEq)]
#[serde(rename_all = "camelCase")]
pub struct HlsRendition {
    pub media_type: String,
    pub group_id: String,
    pub name: String,
    pub uri: Option<String>,
    pub language: Option<String>,
    pub is_default: bool,
    pub autoselect: bool,
}

#[derive(Debug, Clone, Serialize, PartialEq)]
#[serde(rename_all = "camelCase")]
pub struct HlsSegment {
    pub uri: String,
    pub duration_secs: f64,
    pub sequence: u64,
    pub discontinuity: bool,
    pub program_date_time: Option<String>,
}

#[derive(Debug, Clone, Serialize, PartialEq)]
#[serde(rename_all = "camelCase")]
pub struct HlsPlaylistInfo {
    /// `"master"` or `"media"`.
    pub kind: String,
    pub version: Option<u32>,
    pub variants: Vec<HlsVariant>,
    pub renditions: Vec<HlsRendition>,
    pub target_duration_secs: Option<f64>,
    pub media_sequence: u64,
    pub segment_count: usize,
    pub segments: Vec<HlsSegment>,
    pub total_duration_secs: f64,
    pub end_sequence: Option<u64>,
    pub is_live: bool,
    pub is_vod: bool,
    pub ended: bool,
    pub playlist_type: Option<String>,
    pub discontinuity_count: usize,
    pub supports_dvr: bool,
    pub live_edge_holdback_secs: f64,
    pub live_edge_start_offset_secs: f64,
    pub expires_at_ms: Option<u64>,
    /// Twitch's own clock when it wrote this media playlist (epoch seconds). Compared with the
    /// segments' program date times it gives the live delay without trusting the device's clock.
    /// `None` for a master playlist, and when the playlist does not say.
    pub server_time_secs: Option<f64>,
    pub warnings: Vec<String>,
}

fn bad(message: &'static str) -> TwError {
    TwError::with_message(code::PLAYLIST_INVALID, message)
}

/// Parses an attribute list such as `BANDWIDTH=1,CODECS="a,b",NAME="x"`. Keys are
/// upper-cased; quoted values keep embedded commas.
pub fn parse_attributes(input: &str) -> Vec<(String, String)> {
    let chars: Vec<char> = input.chars().collect();
    let mut out: Vec<(String, String)> = Vec::new();
    let mut i = 0;
    while i < chars.len() {
        while i < chars.len() && (chars[i] == ',' || chars[i].is_whitespace()) {
            i += 1;
        }
        let start = i;
        while i < chars.len() && chars[i] != '=' && chars[i] != ',' {
            i += 1;
        }
        let key: String = chars[start..i]
            .iter()
            .collect::<String>()
            .trim()
            .to_ascii_uppercase();
        if i >= chars.len() || chars[i] != '=' {
            if !key.is_empty() {
                out.push((key, String::new()));
            }
            continue;
        }
        i += 1;
        let value: String;
        if i < chars.len() && chars[i] == '"' {
            i += 1;
            let value_start = i;
            while i < chars.len() && chars[i] != '"' {
                i += 1;
            }
            value = chars[value_start..i].iter().collect();
            if i < chars.len() {
                i += 1;
            }
        } else {
            let value_start = i;
            while i < chars.len() && chars[i] != ',' {
                i += 1;
            }
            value = chars[value_start..i]
                .iter()
                .collect::<String>()
                .trim()
                .to_string();
        }
        if !key.is_empty() {
            out.push((key, value));
        }
    }
    out
}

fn attr<'a>(attrs: &'a [(String, String)], key: &str) -> Option<&'a str> {
    attrs
        .iter()
        .find(|(name, _)| name == key)
        .map(|(_, value)| value.as_str())
}

fn yes(attrs: &[(String, String)], key: &str) -> bool {
    attr(attrs, key).is_some_and(|v| v.eq_ignore_ascii_case("YES"))
}

/// Resolves a playlist URI against its base. Only `http`/`https` results are accepted;
/// without a base a relative reference is kept as written.
fn resolve(base: Option<&Url>, uri: &str, warnings: &mut Vec<String>) -> Option<String> {
    let uri = uri.trim();
    if uri.is_empty() {
        return None;
    }
    let resolved = match Url::parse(uri) {
        Ok(absolute) => absolute,
        Err(_) => match base {
            Some(base) => base.join(uri).ok()?,
            None => return Some(uri.to_string()),
        },
    };
    match resolved.scheme() {
        "http" | "https" => Some(resolved.into()),
        scheme => {
            let message = format!("unsupported uri scheme '{scheme}'");
            if !warnings.contains(&message) {
                warnings.push(message);
            }
            None
        }
    }
}

fn has_video_codec(codecs: &str) -> bool {
    codecs.split(',').map(str::trim).any(|codec| {
        let lower = codec.to_ascii_lowercase();
        VIDEO_CODEC_PREFIXES
            .iter()
            .any(|prefix| lower.starts_with(prefix))
    })
}

fn parse_resolution(value: &str) -> Option<(u32, u32)> {
    let (w, h) = value.split_once(['x', 'X'])?;
    Some((w.trim().parse().ok()?, h.trim().parse().ok()?))
}

fn variant_label(
    width: Option<u32>,
    height: Option<u32>,
    frame_rate: Option<f64>,
    bandwidth: u64,
    audio_only: bool,
) -> String {
    if audio_only {
        return "audio only".to_string();
    }
    match height {
        Some(height) => match frame_rate {
            Some(fps) if fps > 30.5 => format!("{height}p{}", fps.round() as u32),
            _ => format!("{height}p"),
        },
        None => match width {
            Some(width) => format!("{width}w"),
            None => format!("{}k", bandwidth / 1000),
        },
    }
}

fn parse_master(
    lines: &[&str],
    base: Option<&Url>,
    warnings: &mut Vec<String>,
) -> TwResult<(Vec<HlsVariant>, Vec<HlsRendition>)> {
    let mut variants: Vec<HlsVariant> = Vec::new();
    let mut renditions: Vec<HlsRendition> = Vec::new();
    let mut pending: Option<Vec<(String, String)>> = None;
    for line in lines {
        if let Some(rest) = line.strip_prefix("#EXT-X-STREAM-INF:") {
            if pending.is_some() {
                warnings.push("stream variant without uri".to_string());
            }
            pending = Some(parse_attributes(rest));
        } else if let Some(rest) = line.strip_prefix("#EXT-X-MEDIA:") {
            let attrs = parse_attributes(rest);
            let media_type = attr(&attrs, "TYPE").unwrap_or("").to_ascii_uppercase();
            if media_type.is_empty() {
                warnings.push("media rendition without type".to_string());
                continue;
            }
            let uri = attr(&attrs, "URI").and_then(|uri| resolve(base, uri, warnings));
            renditions.push(HlsRendition {
                media_type,
                group_id: attr(&attrs, "GROUP-ID").unwrap_or("").to_string(),
                name: attr(&attrs, "NAME").unwrap_or("").to_string(),
                uri,
                language: attr(&attrs, "LANGUAGE").map(str::to_string),
                is_default: yes(&attrs, "DEFAULT"),
                autoselect: yes(&attrs, "AUTOSELECT"),
            });
        } else if line.starts_with('#') {
            continue;
        } else if let Some(attrs) = pending.take() {
            if variants.len() >= MAX_VARIANTS {
                return Err(bad("too many variants"));
            }
            let Some(uri) = resolve(base, line, warnings) else {
                warnings.push("variant with an unusable uri was skipped".to_string());
                continue;
            };
            let Some(bandwidth) = attr(&attrs, "BANDWIDTH").and_then(|v| v.parse::<u64>().ok())
            else {
                warnings.push("variant without a valid BANDWIDTH was skipped".to_string());
                continue;
            };
            let resolution = attr(&attrs, "RESOLUTION").and_then(parse_resolution);
            let codecs = attr(&attrs, "CODECS").map(str::to_string);
            let video_group = attr(&attrs, "VIDEO").map(str::to_string);
            let audio_group = attr(&attrs, "AUDIO").map(str::to_string);
            let frame_rate = attr(&attrs, "FRAME-RATE").and_then(|v| v.parse::<f64>().ok());
            let ivs_name = attr(&attrs, "IVS-NAME").filter(|v| !v.is_empty());
            let stable_id = attr(&attrs, "STABLE-VARIANT-ID").filter(|v| !v.is_empty());
            let ivs_source = attr(&attrs, "IVS-VARIANT-SOURCE");
            let group_says_audio = video_group
                .as_deref()
                .is_some_and(|g| g.eq_ignore_ascii_case("audio_only"))
                || ivs_name.is_some_and(|n| n.eq_ignore_ascii_case("audio_only"))
                || stable_id.is_some_and(|id| id.eq_ignore_ascii_case("audio_only"));
            let codecs_say_audio = codecs
                .as_deref()
                .is_some_and(|c| !c.is_empty() && !has_video_codec(c));
            let audio_only = group_says_audio || (resolution.is_none() && codecs_say_audio);
            let rendition_name = video_group.as_deref().and_then(|group| {
                renditions
                    .iter()
                    .find(|r| r.media_type == "VIDEO" && r.group_id == group && !r.name.is_empty())
                    .map(|r| r.name.clone())
            });
            let (width, height) = match resolution {
                Some((w, h)) => (Some(w), Some(h)),
                None => (None, None),
            };
            let name = rendition_name
                .or_else(|| ivs_name.map(str::to_string))
                .unwrap_or_else(|| variant_label(width, height, frame_rate, bandwidth, audio_only));
            let is_source = name.to_ascii_lowercase().contains("source")
                || ivs_source.is_some_and(|v| v.eq_ignore_ascii_case("source"));
            if variants.iter().any(|existing| existing.uri == uri) {
                warnings.push("duplicate variant uri was skipped".to_string());
                continue;
            }
            variants.push(HlsVariant {
                uri,
                name,
                bandwidth,
                average_bandwidth: attr(&attrs, "AVERAGE-BANDWIDTH")
                    .and_then(|v| v.parse::<u64>().ok()),
                width,
                height,
                frame_rate,
                codecs,
                video_group,
                audio_group,
                audio_only,
                is_source,
            });
        } else {
            warnings.push("uri without a preceding tag was ignored".to_string());
        }
    }
    if pending.is_some() {
        warnings.push("stream variant without uri".to_string());
    }
    if variants.is_empty() {
        return Err(bad("master playlist has no usable variants"));
    }
    // Video first (tallest, fastest, highest bitrate), audio-only last.
    variants.sort_by(|a, b| {
        a.audio_only
            .cmp(&b.audio_only)
            .then(b.height.unwrap_or(0).cmp(&a.height.unwrap_or(0)))
            .then(
                b.frame_rate
                    .unwrap_or(0.0)
                    .partial_cmp(&a.frame_rate.unwrap_or(0.0))
                    .unwrap_or(std::cmp::Ordering::Equal),
            )
            .then(b.bandwidth.cmp(&a.bandwidth))
    });
    Ok((variants, renditions))
}

struct MediaParts {
    version: Option<u32>,
    target_duration: f64,
    media_sequence: u64,
    segments: Vec<HlsSegment>,
    ended: bool,
    playlist_type: Option<String>,
    server_time_secs: Option<f64>,
}

fn parse_media(
    lines: &[&str],
    base: Option<&Url>,
    warnings: &mut Vec<String>,
) -> TwResult<MediaParts> {
    let mut version = None;
    let mut target: Option<f64> = None;
    let mut media_sequence: u64 = 0;
    let mut ended = false;
    let mut playlist_type: Option<String> = None;
    let mut server_time_secs: Option<f64> = None;
    let mut segments: Vec<HlsSegment> = Vec::new();
    let mut pending_duration: Option<f64> = None;
    let mut pending_discontinuity = false;
    let mut pending_program_time: Option<String> = None;
    let mut long_segment_warned = false;
    for line in lines {
        if let Some(rest) = line.strip_prefix("#EXT-X-TARGETDURATION:") {
            target = rest.trim().parse::<f64>().ok().filter(|v| *v > 0.0);
        } else if let Some(rest) = line.strip_prefix("#EXT-X-MEDIA-SEQUENCE:") {
            media_sequence = rest.trim().parse::<u64>().unwrap_or(0);
        } else if let Some(rest) = line.strip_prefix("#EXT-X-VERSION:") {
            version = rest.trim().parse::<u32>().ok();
        } else if let Some(rest) = line.strip_prefix("#EXT-X-PLAYLIST-TYPE:") {
            playlist_type = Some(rest.trim().to_ascii_uppercase());
        } else if let Some(rest) = line.strip_prefix("#EXT-X-TWITCH-INFO:") {
            server_time_secs = attr(&parse_attributes(rest), "SERVER-TIME")
                .and_then(|v| v.trim().parse::<f64>().ok())
                .filter(|v| v.is_finite() && *v > 0.0);
        } else if *line == "#EXT-X-ENDLIST" {
            ended = true;
        } else if *line == "#EXT-X-DISCONTINUITY" {
            pending_discontinuity = true;
        } else if let Some(rest) = line.strip_prefix("#EXT-X-PROGRAM-DATE-TIME:") {
            pending_program_time = Some(rest.trim().to_string());
        } else if let Some(rest) = line.strip_prefix("#EXTINF:") {
            let duration_text = rest.split(',').next().unwrap_or("").trim();
            match duration_text.parse::<f64>() {
                Ok(duration) if duration >= 0.0 && duration.is_finite() => {
                    pending_duration = Some(duration);
                }
                _ => warnings.push("segment with an invalid EXTINF duration".to_string()),
            }
        } else if line.starts_with('#') {
            continue;
        } else {
            let Some(duration) = pending_duration.take() else {
                warnings.push("uri without EXTINF was ignored".to_string());
                continue;
            };
            if segments.len() >= MAX_SEGMENTS {
                return Err(bad("too many segments"));
            }
            let Some(uri) = resolve(base, line, warnings) else {
                warnings.push("segment with an unusable uri was skipped".to_string());
                pending_discontinuity = false;
                pending_program_time = None;
                continue;
            };
            if let Some(target) = target {
                if duration > target + 0.5 && !long_segment_warned {
                    long_segment_warned = true;
                    warnings.push("segment is longer than the target duration".to_string());
                }
            }
            let sequence = media_sequence.saturating_add(segments.len() as u64);
            segments.push(HlsSegment {
                uri,
                duration_secs: duration,
                sequence,
                discontinuity: std::mem::take(&mut pending_discontinuity),
                program_date_time: pending_program_time.take(),
            });
        }
    }
    let target_duration = target.ok_or_else(|| bad("missing target duration"))?;
    if segments.is_empty() {
        return Err(bad("media playlist has no segments"));
    }
    Ok(MediaParts {
        version,
        target_duration,
        media_sequence,
        segments,
        ended,
        playlist_type,
        server_time_secs,
    })
}

fn epoch_ms(value: u64) -> Option<u64> {
    if value == 0 {
        None
    } else if value >= 1_000_000_000_000 {
        Some(value)
    } else {
        Some(value.saturating_mul(1000))
    }
}

fn days_from_civil(year: i64, month: u32, day: u32) -> i64 {
    let year = if month <= 2 { year - 1 } else { year };
    let era = (if year >= 0 { year } else { year - 399 }) / 400;
    let year_of_era = year - era * 400;
    let month_index = (i64::from(month) + 9) % 12;
    let day_of_year = (153 * month_index + 2) / 5 + i64::from(day) - 1;
    let day_of_era = year_of_era * 365 + year_of_era / 4 - year_of_era / 100 + day_of_year;
    era * 146_097 + day_of_era - 719_468
}

/// Parses `20260102T030405Z` (the `X-Amz-Date` format) to epoch seconds.
pub fn parse_amz_date(value: &str) -> Option<u64> {
    let bytes = value.as_bytes();
    if bytes.len() != 16 || bytes[8] != b'T' || bytes[15] != b'Z' {
        return None;
    }
    let number = |range: std::ops::Range<usize>| -> Option<i64> { value.get(range)?.parse().ok() };
    let (year, month, day) = (number(0..4)?, number(4..6)?, number(6..8)?);
    let (hour, minute, second) = (number(9..11)?, number(11..13)?, number(13..15)?);
    if !(1..=12).contains(&month)
        || !(1..=31).contains(&day)
        || hour > 23
        || minute > 59
        || second > 60
    {
        return None;
    }
    let days = days_from_civil(year, month as u32, day as u32);
    let seconds = days * 86_400 + hour * 3_600 + minute * 60 + second;
    u64::try_from(seconds).ok()
}

/// Earliest expiry (epoch ms) advertised by a URL: `expires`/`exp` style parameters, the
/// AWS-style `X-Amz-Date` + `X-Amz-Expires` pair, or an `expires` field inside a JSON `token`
/// parameter.
pub fn extract_expiry_ms(url: &Url) -> Option<u64> {
    let mut best: Option<u64> = None;
    let mut amz_date: Option<u64> = None;
    let mut amz_expires: Option<u64> = None;
    let mut consider = |candidate: Option<u64>| {
        if let Some(candidate) = candidate {
            best = Some(best.map_or(candidate, |current| current.min(candidate)));
        }
    };
    for (key, value) in url.query_pairs() {
        match key.to_ascii_lowercase().as_str() {
            "expires" | "expire" | "exp" | "expiry" | "expires_at" | "expiration" => {
                consider(value.trim().parse::<u64>().ok().and_then(epoch_ms));
            }
            "x-amz-date" => amz_date = parse_amz_date(&value),
            "x-amz-expires" => amz_expires = value.trim().parse::<u64>().ok(),
            "token" => {
                let parsed = serde_json::from_str::<Value>(&value).ok();
                consider(
                    parsed
                        .as_ref()
                        .and_then(|json| json.get("expires"))
                        .and_then(Value::as_u64)
                        .and_then(epoch_ms),
                );
            }
            _ => {}
        }
    }
    if let (Some(date), Some(expires)) = (amz_date, amz_expires) {
        consider(Some(date.saturating_add(expires).saturating_mul(1000)));
    }
    best
}

/// Parses a master or media playlist. `base` resolves relative URIs and is checked for an
/// expiry; pass the URL the playlist was fetched from.
pub fn parse_playlist(text: &str, base: Option<&Url>) -> TwResult<HlsPlaylistInfo> {
    if text.len() > MAX_PLAYLIST_BYTES {
        return Err(TwError::new(code::TOO_LARGE));
    }
    let text = text.trim_start_matches('\u{feff}');
    let lines: Vec<&str> = text
        .lines()
        .map(str::trim)
        .filter(|line| !line.is_empty())
        .collect();
    if lines.first().copied() != Some("#EXTM3U") {
        return Err(bad("missing #EXTM3U header"));
    }
    let body = &lines[1..];
    let is_master = body.iter().any(|l| l.starts_with("#EXT-X-STREAM-INF:"));
    let is_media = body
        .iter()
        .any(|l| l.starts_with("#EXTINF:") || l.starts_with("#EXT-X-TARGETDURATION:"));
    if is_master && is_media {
        return Err(bad("playlist mixes master and media tags"));
    }
    if !is_master && !is_media {
        return Err(bad("unrecognized playlist"));
    }
    let mut warnings: Vec<String> = Vec::new();
    let mut expiry = base.and_then(extract_expiry_ms);
    let mut note = |url: &str| {
        if let Ok(parsed) = Url::parse(url) {
            if let Some(found) = extract_expiry_ms(&parsed) {
                expiry = Some(expiry.map_or(found, |current| current.min(found)));
            }
        }
    };
    if is_master {
        let (variants, renditions) = parse_master(body, base, &mut warnings)?;
        for variant in variants.iter().take(8) {
            note(&variant.uri);
        }
        return Ok(HlsPlaylistInfo {
            kind: "master".to_string(),
            version: None,
            variants,
            renditions,
            target_duration_secs: None,
            media_sequence: 0,
            segment_count: 0,
            segments: Vec::new(),
            total_duration_secs: 0.0,
            end_sequence: None,
            is_live: false,
            is_vod: false,
            ended: false,
            playlist_type: None,
            discontinuity_count: 0,
            supports_dvr: false,
            live_edge_holdback_secs: 0.0,
            live_edge_start_offset_secs: 0.0,
            expires_at_ms: expiry,
            server_time_secs: None,
            warnings,
        });
    }
    let media = parse_media(body, base, &mut warnings)?;
    for segment in media.segments.iter().take(4) {
        note(&segment.uri);
    }
    for segment in media.segments.iter().rev().take(4) {
        note(&segment.uri);
    }
    let total: f64 = media.segments.iter().map(|s| s.duration_secs).sum();
    let segment_count = media.segments.len();
    let is_vod = media.ended || media.playlist_type.as_deref() == Some("VOD");
    let is_live = !is_vod;
    let holdback = media.target_duration * 3.0;
    let supports_dvr =
        is_live && (media.playlist_type.as_deref() == Some("EVENT") || total > holdback);
    let discontinuity_count = media.segments.iter().filter(|s| s.discontinuity).count();
    let tail_start = segment_count.saturating_sub(SEGMENT_TAIL);
    Ok(HlsPlaylistInfo {
        kind: "media".to_string(),
        version: media.version,
        variants: Vec::new(),
        renditions: Vec::new(),
        target_duration_secs: Some(media.target_duration),
        media_sequence: media.media_sequence,
        segment_count,
        end_sequence: Some(
            media
                .media_sequence
                .saturating_add(segment_count as u64 - 1),
        ),
        segments: media.segments[tail_start..].to_vec(),
        total_duration_secs: total,
        is_live,
        is_vod,
        ended: media.ended,
        playlist_type: media.playlist_type,
        discontinuity_count,
        supports_dvr,
        live_edge_holdback_secs: if is_live { holdback } else { 0.0 },
        live_edge_start_offset_secs: if is_live {
            (total - holdback).max(0.0)
        } else {
            0.0
        },
        expires_at_ms: expiry,
        server_time_secs: media.server_time_secs,
        warnings,
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    const TWITCH_STYLE_MASTER: &str = "#EXTM3U\n\
#EXT-X-TWITCH-INFO:NODE=\"video-edge\"\n\
#EXT-X-MEDIA:TYPE=VIDEO,GROUP-ID=\"chunked\",NAME=\"1080p60 (source)\",AUTOSELECT=YES,DEFAULT=YES\n\
#EXT-X-STREAM-INF:BANDWIDTH=8000000,AVERAGE-BANDWIDTH=7000000,RESOLUTION=1920x1080,CODECS=\"avc1.64002A,mp4a.40.2\",VIDEO=\"chunked\",FRAME-RATE=60.000\n\
https://cdn.example/v/1080p60/index.m3u8?expires=2000000000\n\
#EXT-X-MEDIA:TYPE=VIDEO,GROUP-ID=\"720p30\",NAME=\"720p\",AUTOSELECT=YES,DEFAULT=NO\n\
#EXT-X-STREAM-INF:BANDWIDTH=2500000,RESOLUTION=1280x720,CODECS=\"avc1.4D401F,mp4a.40.2\",VIDEO=\"720p30\",FRAME-RATE=30.000\n\
720p/index.m3u8\n\
#EXT-X-MEDIA:TYPE=VIDEO,GROUP-ID=\"audio_only\",NAME=\"audio_only\",AUTOSELECT=NO,DEFAULT=NO\n\
#EXT-X-STREAM-INF:BANDWIDTH=160000,CODECS=\"mp4a.40.2\",VIDEO=\"audio_only\"\n\
audio/index.m3u8\n";

    fn base() -> Url {
        Url::parse("https://cdn.example/v/master.m3u8").unwrap()
    }

    #[test]
    fn attribute_lists_keep_quoted_commas() {
        let attrs = parse_attributes("BANDWIDTH=100,CODECS=\"avc1.4d,mp4a.40\",name=\"a b\",FLAG");
        assert_eq!(attr(&attrs, "BANDWIDTH"), Some("100"));
        assert_eq!(attr(&attrs, "CODECS"), Some("avc1.4d,mp4a.40"));
        assert_eq!(attr(&attrs, "NAME"), Some("a b"));
        assert_eq!(attr(&attrs, "FLAG"), Some(""));
        assert!(parse_attributes("").is_empty());
        assert_eq!(parse_attributes("=,==\"x\",A=").len(), 1);
    }

    #[test]
    fn master_playlist_variants_are_sorted_and_resolved() {
        let info = parse_playlist(TWITCH_STYLE_MASTER, Some(&base())).unwrap();
        assert_eq!(info.kind, "master");
        let names: Vec<_> = info.variants.iter().map(|v| v.name.as_str()).collect();
        assert_eq!(names, vec!["1080p60 (source)", "720p", "audio_only"]);
        let source = &info.variants[0];
        assert!(source.is_source);
        assert_eq!((source.width, source.height), (Some(1920), Some(1080)));
        assert_eq!(source.frame_rate, Some(60.0));
        assert_eq!(source.average_bandwidth, Some(7_000_000));
        assert_eq!(source.video_group.as_deref(), Some("chunked"));
        assert_eq!(
            info.variants[1].uri,
            "https://cdn.example/v/720p/index.m3u8"
        );
        assert!(info.variants[2].audio_only);
        assert!(!info.variants[0].audio_only);
        assert_eq!(info.renditions.len(), 3);
        assert!(info.renditions[0].is_default);
        assert_eq!(info.expires_at_ms, Some(2_000_000_000_000));
    }

    #[test]
    fn master_variants_without_names_get_derived_labels() {
        let text = "#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=3000000,RESOLUTION=1280x720,FRAME-RATE=60\nhttps://a/x.m3u8\n#EXT-X-STREAM-INF:BANDWIDTH=900000,RESOLUTION=640x360\nhttps://a/y.m3u8\n#EXT-X-STREAM-INF:BANDWIDTH=128000,CODECS=\"mp4a.40.2\"\nhttps://a/z.m3u8\n";
        let info = parse_playlist(text, None).unwrap();
        let names: Vec<_> = info.variants.iter().map(|v| v.name.as_str()).collect();
        assert_eq!(names, vec!["720p60", "360p", "audio only"]);
    }

    #[test]
    fn malformed_master_entries_are_recovered_with_warnings() {
        let text = "\u{feff}#EXTM3U\r\n#EXT-X-STREAM-INF:RESOLUTION=1280x720\r\nhttps://a/no-bandwidth.m3u8\r\n#EXT-X-STREAM-INF:BANDWIDTH=1000000,RESOLUTION=1280x720\r\nfile:///etc/passwd\r\n#EXT-X-STREAM-INF:BANDWIDTH=1000000,RESOLUTION=1280x720\r\nhttps://a/good.m3u8\r\n#EXT-X-STREAM-INF:BANDWIDTH=5\r\n";
        let info = parse_playlist(text, None).unwrap();
        assert_eq!(info.variants.len(), 1);
        assert_eq!(info.variants[0].uri, "https://a/good.m3u8");
        assert!(info.warnings.iter().any(|w| w.contains("BANDWIDTH")));
        assert!(
            info.warnings
                .iter()
                .any(|w| w.contains("unsupported uri scheme"))
        );
        assert!(info.warnings.iter().any(|w| w.contains("without uri")));
    }

    #[test]
    fn invalid_playlists_are_rejected_with_structured_errors() {
        for text in [
            "",
            "hello",
            "#EXT-X-VERSION:3\n#EXTINF:2,\nhttps://a/1.ts",
            "#EXTM3U\n#EXT-X-VERSION:3\n",
            "#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=1\nhttps://a/v.m3u8\n#EXTINF:2,\nhttps://a/1.ts",
            "#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=1\n",
            "#EXTM3U\n#EXTINF:2,\nhttps://a/1.ts\n",
            "#EXTM3U\n#EXT-X-TARGETDURATION:2\n",
        ] {
            let error = parse_playlist(text, None).unwrap_err();
            assert_eq!(error.code, code::PLAYLIST_INVALID, "{text:?}");
        }
        let huge = "x".repeat(MAX_PLAYLIST_BYTES + 1);
        assert_eq!(
            parse_playlist(&huge, None).unwrap_err().code,
            code::TOO_LARGE
        );
    }

    #[test]
    fn live_media_playlist_reports_live_edge_and_dvr() {
        let mut text = String::from(
            "#EXTM3U\n#EXT-X-VERSION:3\n#EXT-X-TARGETDURATION:2\n#EXT-X-MEDIA-SEQUENCE:1000\n",
        );
        for i in 0..10 {
            if i == 4 {
                text.push_str("#EXT-X-DISCONTINUITY\n");
            }
            text.push_str(&format!(
                "#EXT-X-PROGRAM-DATE-TIME:2026-01-01T00:00:{i:02}Z\n#EXTINF:2.000,live\nseg{i}.ts?exp=2000000{i:03}\n"
            ));
        }
        let info = parse_playlist(&text, Some(&base())).unwrap();
        assert_eq!(info.kind, "media");
        assert!(info.is_live && !info.is_vod && !info.ended);
        assert_eq!(info.media_sequence, 1000);
        assert_eq!(info.end_sequence, Some(1009));
        assert_eq!(info.segment_count, 10);
        assert!((info.total_duration_secs - 20.0).abs() < 1e-9);
        assert_eq!(info.target_duration_secs, Some(2.0));
        assert!((info.live_edge_holdback_secs - 6.0).abs() < 1e-9);
        assert!((info.live_edge_start_offset_secs - 14.0).abs() < 1e-9);
        assert!(info.supports_dvr);
        assert_eq!(info.discontinuity_count, 1);
        assert!(info.segments[4].discontinuity);
        assert!(!info.segments[3].discontinuity);
        assert_eq!(info.segments[0].sequence, 1000);
        assert_eq!(
            info.segments[0].uri,
            "https://cdn.example/v/seg0.ts?exp=2000000000"
        );
        assert_eq!(
            info.segments[2].program_date_time.as_deref(),
            Some("2026-01-01T00:00:02Z")
        );
        assert_eq!(info.version, Some(3));
        assert_eq!(info.expires_at_ms, Some(2_000_000_000_000));
    }

    #[test]
    fn server_time_is_read_from_the_twitch_info_of_a_media_playlist() {
        let media = |info: &str| {
            let text = format!(
                "#EXTM3U\n#EXT-X-TARGETDURATION:6\n{info}#EXT-X-PROGRAM-DATE-TIME:2026-01-01T00:00:00Z\n#EXTINF:2.000,live\nhttps://a/0.ts\n"
            );
            parse_playlist(&text, None).unwrap()
        };
        for info in [
            "#EXT-X-TWITCH-INFO:NODE=\"video-edge\",SERVER-TIME=\"1767225606.54\",FUTURE=\"true\"\n",
            "#EXT-X-TWITCH-INFO:SERVER-TIME=1767225606.54\n",
        ] {
            let parsed = media(info);
            assert_eq!(parsed.server_time_secs, Some(1_767_225_606.54), "{info}");
            assert_eq!(parsed.segment_count, 1);
            assert!(parsed.warnings.is_empty());
        }
        for info in [
            "",
            "#EXT-X-TWITCH-INFO:NODE=\"video-edge\"\n",
            "#EXT-X-TWITCH-INFO:SERVER-TIME=\"soon\"\n",
            "#EXT-X-TWITCH-INFO:SERVER-TIME=\"0\"\n",
            "#EXT-X-TWITCH-INFO:SERVER-TIME=\"-5\"\n",
            "#EXT-X-TWITCH-INFO:SERVER-TIME=\"inf\"\n",
            "#EXT-X-TWITCH-INFO:SERVER-TIME=\"NaN\"\n",
        ] {
            assert_eq!(media(info).server_time_secs, None, "{info}");
        }
        let json = serde_json::to_value(media("#EXT-X-TWITCH-INFO:SERVER-TIME=\"1.5\"\n")).unwrap();
        assert_eq!(json["serverTimeSecs"], 1.5);
    }

    #[test]
    fn a_master_playlist_has_no_server_time() {
        let text = TWITCH_STYLE_MASTER.replace(
            "NODE=\"video-edge\"",
            "NODE=\"video-edge\",SERVER-TIME=\"1767225606.54\"",
        );
        let info = parse_playlist(&text, None).unwrap();
        assert_eq!(info.kind, "master");
        assert_eq!(info.server_time_secs, None);
    }

    #[test]
    fn vod_playlist_with_endlist_is_not_live() {
        let text = "#EXTM3U\n#EXT-X-PLAYLIST-TYPE:VOD\n#EXT-X-TARGETDURATION:10\n#EXTINF:10.0,\nhttps://a/0.ts\n#EXTINF:4.5,\nhttps://a/1.ts\n#EXT-X-ENDLIST\n";
        let info = parse_playlist(text, None).unwrap();
        assert!(info.is_vod && !info.is_live && info.ended);
        assert!(!info.supports_dvr);
        assert_eq!(info.live_edge_holdback_secs, 0.0);
        assert!((info.total_duration_secs - 14.5).abs() < 1e-9);
        assert_eq!(info.playlist_type.as_deref(), Some("VOD"));
        assert_eq!(info.end_sequence, Some(1));
    }

    #[test]
    fn short_live_windows_do_not_claim_dvr_and_long_playlists_are_tail_trimmed() {
        let short = "#EXTM3U\n#EXT-X-TARGETDURATION:2\n#EXTINF:2,\nhttps://a/0.ts\n#EXTINF:2,\nhttps://a/1.ts\n";
        let info = parse_playlist(short, None).unwrap();
        assert!(info.is_live && !info.supports_dvr);
        assert_eq!(info.live_edge_start_offset_secs, 0.0);
        let mut long = String::from("#EXTM3U\n#EXT-X-TARGETDURATION:1\n#EXT-X-MEDIA-SEQUENCE:5\n");
        for i in 0..200 {
            long.push_str(&format!("#EXTINF:1,\nhttps://a/{i}.ts\n"));
        }
        let info = parse_playlist(&long, None).unwrap();
        assert_eq!(info.segment_count, 200);
        assert_eq!(info.segments.len(), SEGMENT_TAIL);
        assert_eq!(info.segments.last().unwrap().sequence, 204);
    }

    #[test]
    fn invalid_extinf_and_orphan_uris_only_warn() {
        let text = "#EXTM3U\n#EXT-X-TARGETDURATION:4\nhttps://a/orphan.ts\n#EXTINF:abc,\nhttps://a/bad.ts\n#EXTINF:3,\nhttps://a/ok.ts\n#EXTINF:9,\nhttps://a/long.ts\n";
        let info = parse_playlist(text, None).unwrap();
        assert_eq!(info.segment_count, 2);
        assert!(info.warnings.iter().any(|w| w.contains("without EXTINF")));
        assert!(info.warnings.iter().any(|w| w.contains("invalid EXTINF")));
        assert!(
            info.warnings
                .iter()
                .any(|w| w.contains("longer than the target"))
        );
    }

    #[test]
    fn expiry_is_read_from_common_url_shapes() {
        let url = |s: &str| Url::parse(s).unwrap();
        assert_eq!(
            extract_expiry_ms(&url("https://a/x?expires=1700000000")),
            Some(1_700_000_000_000)
        );
        assert_eq!(
            extract_expiry_ms(&url("https://a/x?exp=1700000000123")),
            Some(1_700_000_000_123)
        );
        assert_eq!(extract_expiry_ms(&url("https://a/x?Expires=0")), None);
        assert_eq!(extract_expiry_ms(&url("https://a/x?nothing=1")), None);
        let amz = url("https://a/x?X-Amz-Date=20260102T030405Z&X-Amz-Expires=3600");
        assert_eq!(
            extract_expiry_ms(&amz),
            Some((1_767_323_045 + 3_600) * 1000)
        );
        let token =
            url("https://a/x?token=%7B%22expires%22%3A1800000000%2C%22adblock%22%3Afalse%7D");
        assert_eq!(extract_expiry_ms(&token), Some(1_800_000_000_000));
        let earliest = url("https://a/x?expires=1900000000&exp=1800000000");
        assert_eq!(extract_expiry_ms(&earliest), Some(1_800_000_000_000));
    }

    #[test]
    fn amz_dates_convert_to_epoch_seconds() {
        assert_eq!(parse_amz_date("19700101T000000Z"), Some(0));
        assert_eq!(parse_amz_date("20000229T120000Z"), Some(951_825_600));
        assert_eq!(parse_amz_date("20260102T030405Z"), Some(1_767_323_045));
        assert_eq!(parse_amz_date("2026-01-02"), None);
        assert_eq!(parse_amz_date("20261302T030405Z"), None);
    }

    #[test]
    fn relative_uris_without_a_base_are_kept_and_other_schemes_dropped() {
        let mut warnings = Vec::new();
        assert_eq!(
            resolve(None, "a/b.m3u8", &mut warnings).as_deref(),
            Some("a/b.m3u8")
        );
        assert_eq!(resolve(None, "javascript:alert(1)", &mut warnings), None);
        assert_eq!(resolve(None, "data:text/plain,x", &mut warnings), None);
        assert_eq!(warnings.len(), 2);
        assert_eq!(resolve(None, "  ", &mut warnings), None);
    }

    #[test]
    fn ivs_session_data_master_playlist_is_parsed() {
        // Sanitized synthetic fixture mirroring a real proxy master playlist:
        // #EXT-X-SESSION-DATA tags, no #EXT-X-MEDIA tags, IVS-* attributes, and
        // long variant URIs on an edge playlist host.
        let long_token = "a".repeat(512);
        let text = format!(
            "#EXTM3U\n\
#EXT-X-SESSION-DATA:DATA-ID=\"NODE\",VALUE=\"video-edge-synthetic\"\n\
#EXT-X-SESSION-DATA:DATA-ID=\"CLUSTER\",VALUE=\"synthetic-cluster\"\n\
#EXT-X-SESSION-DATA:DATA-ID=\"USER-COUNTRY\",VALUE=\"ZZ\"\n\
#EXT-X-STREAM-INF:BANDWIDTH=7966580,RESOLUTION=1920x1080,CODECS=\"avc1.64002A,mp4a.40.2\",FRAME-RATE=60.000,STABLE-VARIANT-ID=\"1080p60\",IVS-NAME=\"1080p60\",IVS-VARIANT-SOURCE=\"source\"\n\
https://edge.playlist.example/v1/playlist/{long_token}_1080.m3u8\n\
#EXT-X-STREAM-INF:BANDWIDTH=3422999,RESOLUTION=1280x720,CODECS=\"avc1.4D4020,mp4a.40.2\",FRAME-RATE=60.000,STABLE-VARIANT-ID=\"720p60\",IVS-NAME=\"720p60\",IVS-VARIANT-SOURCE=\"transcode\"\n\
https://edge.playlist.example/v1/playlist/{long_token}_720.m3u8\n\
#EXT-X-STREAM-INF:BANDWIDTH=1427999,RESOLUTION=852x480,CODECS=\"avc1.4D401F,mp4a.40.2\",FRAME-RATE=30.000,STABLE-VARIANT-ID=\"480p30\",IVS-NAME=\"480p\",IVS-VARIANT-SOURCE=\"transcode\"\n\
https://edge.playlist.example/v1/playlist/{long_token}_480.m3u8\n\
#EXT-X-STREAM-INF:BANDWIDTH=630000,RESOLUTION=640x360,CODECS=\"avc1.4D401E,mp4a.40.2\",FRAME-RATE=30.000,STABLE-VARIANT-ID=\"360p30\",IVS-NAME=\"360p\",IVS-VARIANT-SOURCE=\"transcode\"\n\
https://edge.playlist.example/v1/playlist/{long_token}_360.m3u8\n\
#EXT-X-STREAM-INF:BANDWIDTH=230000,RESOLUTION=284x160,CODECS=\"avc1.4D400C,mp4a.40.2\",FRAME-RATE=30.000,STABLE-VARIANT-ID=\"160p30\",IVS-NAME=\"160p\",IVS-VARIANT-SOURCE=\"transcode\"\n\
https://edge.playlist.example/v1/playlist/{long_token}_160.m3u8\n\
#EXT-X-STREAM-INF:BANDWIDTH=160000,CODECS=\"mp4a.40.2\",STABLE-VARIANT-ID=\"audio_only\",IVS-NAME=\"audio_only\",IVS-VARIANT-SOURCE=\"transcode\"\n\
https://edge.playlist.example/v1/playlist/{long_token}_audio.m3u8\n"
        );
        let base = Url::parse(
            "https://proxy.example/live/sample_channel?allow_source=true&allow_audio_only=true&fast_bread=true",
        )
        .unwrap();
        let info = parse_playlist(&text, Some(&base)).unwrap();
        assert_eq!(info.kind, "master");
        assert_eq!(info.variants.len(), 6);
        assert!(info.variants[0].is_source);
        assert_eq!(info.variants[0].name, "1080p60");
        assert_eq!(info.variants[0].height, Some(1080));
        assert!(!info.variants[1].is_source);
        assert_eq!(info.variants[5].name, "audio_only");
        assert!(info.variants[5].audio_only);
        assert!(info.warnings.is_empty());
    }
}
