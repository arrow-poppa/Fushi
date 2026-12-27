//! 7TV v3. The active set of a channel is one field of its connection to Twitch.

use super::{Lenient, Provider, ThirdPartyEmote, cdn_url, good, name_ok, parse, size_of};
use crate::net::join_base;
use crate::util::valid_id;
use serde::Deserialize;

pub const DEFAULT_BASE_URL: &str = "https://7tv.io/v3";
const CDN_HOST: &str = "cdn.7tv.app";
const NAME: &str = "7tv";

pub(super) const PROVIDER: Provider = Provider {
    base: |cfg| cfg.seventv_base_url.as_str(),
    global_path: "emote-sets/global",
    channel_path: "users/twitch/",
    parse_global,
    parse_channel,
};

/// Bit of an emote's own `data.flags`: it was made to be drawn over the emote before it.
const FLAG_ZERO_WIDTH: u64 = 1 << 8;
/// The same meaning in `flags` of the set's entry, where it is another bit: a channel can mark
/// an emote of its set this way whatever the emote itself says.
const ENTRY_FLAG_ZERO_WIDTH: u64 = 1;

/// The files worth loading, best first. AVIF is left out because not every platform decodes it,
/// and the larger sizes because a chat line is never that high.
const FILES: [&str; 6] = ["2x.webp", "1x.webp", "2x.png", "1x.png", "2x.gif", "1x.gif"];

#[derive(Deserialize)]
struct RawSet {
    emotes: Option<Vec<Lenient<RawEmote>>>,
}

/// `/users/twitch/{id}`: the set is null when the channel has none.
#[derive(Deserialize)]
struct RawConnection {
    emote_set: Option<RawSet>,
}

#[derive(Deserialize)]
struct RawEmote {
    id: String,
    name: String,
    flags: Option<u64>,
    data: RawData,
}

#[derive(Deserialize)]
struct RawData {
    flags: Option<u64>,
    animated: Option<bool>,
    host: RawHost,
}

#[derive(Deserialize)]
struct RawHost {
    url: String,
    #[serde(default)]
    files: Vec<Lenient<RawFile>>,
}

#[derive(Deserialize)]
struct RawFile {
    name: String,
    format: Option<String>,
    width: Option<u32>,
    height: Option<u32>,
}

fn best_file(files: &[Lenient<RawFile>]) -> Option<&RawFile> {
    FILES.iter().find_map(|wanted| {
        files.iter().find_map(|file| match file {
            Lenient::Good(file)
                if file.name == *wanted
                    && !file
                        .format
                        .as_deref()
                        .is_some_and(|format| format.eq_ignore_ascii_case("AVIF")) =>
            {
                Some(file)
            }
            _ => None,
        })
    })
}

fn convert(raw: RawEmote) -> Option<ThirdPartyEmote> {
    if !valid_id(&raw.id) || !name_ok(&raw.name) {
        return None;
    }
    let file = best_file(&raw.data.host.files)?;
    let url = cdn_url(&join_base(&raw.data.host.url, &file.name), CDN_HOST)?;
    let (width, height) = size_of(file.width, file.height);
    Some(ThirdPartyEmote {
        id: raw.id,
        name: raw.name,
        url,
        width,
        height,
        animated: raw.data.animated.unwrap_or(false) && !file.name.ends_with(".png"),
        zero_width: raw.flags.unwrap_or(0) & ENTRY_FLAG_ZERO_WIDTH != 0
            || raw.data.flags.unwrap_or(0) & FLAG_ZERO_WIDTH != 0,
        provider: NAME,
    })
}

fn emotes_of(set: RawSet) -> Vec<ThirdPartyEmote> {
    good(set.emotes.unwrap_or_default(), convert)
}

fn parse_global(body: &[u8]) -> Option<Vec<ThirdPartyEmote>> {
    parse::<RawSet>(body).map(emotes_of)
}

fn parse_channel(body: &[u8]) -> Option<Vec<ThirdPartyEmote>> {
    parse::<RawConnection>(body).map(|raw| raw.emote_set.map(emotes_of).unwrap_or_default())
}

#[cfg(test)]
pub(super) mod tests {
    use super::super::tests::names;
    use super::super::{MAX_EMOTES_PER_SET, MAX_NAME_CHARS};
    use super::*;
    use serde_json::{Value, json};

    /// One file as the service lists it.
    fn file(name: &str, format: &str) -> Value {
        json!({"name": name, "static_name": name, "width": 64, "height": 32,
               "frame_count": 1, "size": 900, "format": format})
    }

    fn emote(name: &str, entry_flags: u64, data_flags: u64) -> Value {
        json!({
            "id": format!("id-{name}"), "name": name, "flags": entry_flags,
            "timestamp": 1, "actor_id": null,
            "data": {
                "id": format!("id-{name}"), "name": "its original name", "flags": data_flags,
                "listed": true, "animated": true, "tags": [], "owner": {"username": "someone"},
                "host": {"url": format!("//cdn.7tv.app/emote/id-{name}"), "files": [
                    file("1x.avif", "AVIF"),
                    file("2x.avif", "AVIF"),
                    file("1x.webp", "WEBP"),
                    file("2x.webp", "WEBP"),
                    file("4x.webp", "WEBP"),
                    file("2x.gif", "GIF")
                ]}
            }
        })
    }

    fn global(emotes: Vec<Value>) -> Vec<u8> {
        json!({"id": "g", "name": "Global", "emotes": emotes})
            .to_string()
            .into_bytes()
    }

    fn channel(emotes: Vec<Value>) -> Vec<u8> {
        json!({"id": "42", "platform": "TWITCH", "username": "somechannel",
               "emote_set": {"id": "c", "emotes": emotes}, "user": {"id": "u"}})
        .to_string()
        .into_bytes()
    }

    pub fn global_of(name: &str) -> Vec<u8> {
        global(vec![emote(name, 0, 0)])
    }

    pub fn channel_of(name: &str) -> Vec<u8> {
        channel(vec![emote(name, 0, 0)])
    }

    #[test]
    fn both_payloads_are_read_with_the_name_the_channel_gave() {
        let set = parse_global(&global_of("Clap")).unwrap();
        assert_eq!(
            set,
            vec![ThirdPartyEmote {
                id: "id-Clap".to_string(),
                name: "Clap".to_string(),
                url: "https://cdn.7tv.app/emote/id-Clap/2x.webp".to_string(),
                width: Some(64),
                height: Some(32),
                animated: true,
                zero_width: false,
                provider: "7tv",
            }]
        );
        let set = parse_channel(&channel_of("KEKW")).unwrap();
        assert_eq!(names(&set), ["KEKW"]);
        assert_eq!(
            json!(set[0]),
            json!({"id": "id-KEKW", "name": "KEKW", "animated": true, "zeroWidth": false,
                   "url": "https://cdn.7tv.app/emote/id-KEKW/2x.webp",
                   "width": 64, "height": 32, "provider": "7tv"})
        );
        // A linked channel without an active set, and one that never made one.
        for body in [
            json!({"id": "42", "emote_set": null}),
            json!({"id": "42"}),
            json!({"id": "42", "emote_set": {"id": "c", "emotes": null}}),
            json!({"id": "42", "emote_set": {"id": "c"}}),
        ] {
            assert_eq!(parse_channel(body.to_string().as_bytes()), Some(vec![]));
        }
    }

    #[test]
    fn avif_is_never_picked_and_the_rest_follows_the_order() {
        let pick = |files: Value| {
            let mut raw = emote("x", 0, 0);
            raw["data"]["host"]["files"] = files;
            parse_global(&global(vec![raw]))
                .unwrap()
                .first()
                .map(|e| (e.url.rsplit('/').next().unwrap().to_string(), e.animated))
        };
        let mut left: Vec<(&str, &str)> = vec![
            ("2x.webp", "WEBP"),
            ("1x.webp", "WEBP"),
            ("2x.png", "PNG"),
            ("1x.png", "PNG"),
            ("2x.gif", "GIF"),
            ("1x.gif", "GIF"),
        ];
        while let Some((best, _)) = left.first().copied() {
            // Listed worst first, with AVIF in front: the order of the answer does not matter.
            let mut files = vec![file("2x.avif", "AVIF"), file("4x.webp", "WEBP")];
            files.extend(left.iter().rev().map(|(name, format)| file(name, format)));
            // A PNG is the still version of an animated emote.
            assert_eq!(
                pick(json!(files)),
                Some((best.to_string(), !best.ends_with(".png")))
            );
            left.remove(0);
        }
        assert_eq!(pick(json!([file("1x.avif", "AVIF")])), None);
        assert_eq!(pick(json!([file("2x.webp", "avif")])), None);
        assert_eq!(pick(json!([])), None);
    }

    #[test]
    fn either_zero_width_flag_counts_and_other_bits_do_not() {
        let zero = |entry: u64, data: u64| {
            parse_global(&global(vec![emote("x", entry, data)])).unwrap()[0].zero_width
        };
        // What the service really sends for such an emote.
        assert!(zero(1, 256));
        assert!(zero(0, 256));
        assert!(zero(0, 256 | (1 << 16)));
        // Marked by the channel only.
        assert!(zero(1, 0));
        assert!(!zero(0, 0));
        // Bit 0 of the emote itself means private.
        assert!(!zero(0, 1));
        assert!(!zero(1 << 16, 1 << 1));
    }

    #[test]
    fn an_emote_whose_host_is_elsewhere_is_left_out() {
        for host in [
            "//evil.example/emote/a",
            "http://cdn.7tv.app/emote/a",
            "//cdn.7tv.app/emote/a?next=",
            "/emote/a",
            "",
        ] {
            let mut raw = emote("x", 0, 0);
            raw["data"]["host"]["url"] = json!(host);
            assert_eq!(parse_global(&global(vec![raw])), Some(vec![]), "{host}");
        }
    }

    #[test]
    fn an_odd_row_is_left_out_and_the_rest_of_the_set_stays() {
        let named = |name: &str| {
            let mut raw = emote("ok", 0, 0);
            raw["name"] = json!(name);
            raw
        };
        let longest = "x".repeat(MAX_NAME_CHARS);
        let mut no_size = named("NoSize");
        no_size["data"]["host"]["files"] = json!([7, {"name": "1x.webp"}]);
        let mut bad_id = named("BadId");
        bad_id["id"] = json!("a/b");
        let set = parse_global(&global(vec![
            json!(null),
            json!("text"),
            json!({"id": "a", "name": "NoData"}),
            json!({"id": 5, "name": "NumberId", "data": {}}),
            bad_id,
            named(""),
            named("two words"),
            named("ideographic\u{3000}space"),
            named("bell\u{7}"),
            named(&format!("{longest}x")),
            no_size,
            named("表情"),
            named(&longest),
        ]))
        .unwrap();
        assert_eq!(names(&set), ["NoSize", "表情", longest.as_str()]);
        assert_eq!((set[0].width, set[0].height), (None, None));
        for body in ["", "not json", "[]", "7", "{\"emotes\": 7}"] {
            assert_eq!(parse_global(body.as_bytes()), None, "{body}");
            assert_eq!(
                parse_channel(format!("{{\"emote_set\": {body}}}").as_bytes()),
                None,
                "{body}"
            );
        }
    }

    #[test]
    fn a_set_is_bounded() {
        let many = (0..MAX_EMOTES_PER_SET + 5)
            .map(|n| emote(&format!("e{n}"), 0, 0))
            .collect();
        assert_eq!(
            parse_global(&global(many)).unwrap().len(),
            MAX_EMOTES_PER_SET
        );
    }
}
