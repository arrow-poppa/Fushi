//! FrankerFaceZ v1. Both answers hold several sets by number and say elsewhere which ones apply.

use super::{Lenient, Provider, ThirdPartyEmote, cdn_url, good, name_ok, parse, size_of};
use serde::Deserialize;
use std::collections::HashMap;

pub const DEFAULT_BASE_URL: &str = "https://api.frankerfacez.com/v1";
const CDN_HOST: &str = "cdn.frankerfacez.com";
const NAME: &str = "ffz";

pub(super) const PROVIDER: Provider = Provider {
    base: |cfg| cfg.ffz_base_url.as_str(),
    global_path: "set/global",
    channel_path: "room/id/",
    parse_global,
    parse_channel,
};

/// Bit of `modifier_flags`: only the effect on the emote before it is meant to be seen
/// (`ffzSpin`, `ffzRainbow`), never the picture of the modifier itself.
const FLAG_HIDDEN: u64 = 1;

/// The sizes worth loading, best first. A chat line is never as high as `4`.
const SIZES: [&str; 2] = ["2", "1"];

type Sets = HashMap<String, Lenient<RawSet>>;
type Urls = HashMap<String, Lenient<String>>;

/// `/set/global`: `sets` also holds some that are not for everyone.
#[derive(Deserialize)]
struct RawGlobal {
    default_sets: Vec<Lenient<u64>>,
    sets: Sets,
}

/// `/room/id/{id}`.
#[derive(Deserialize)]
struct RawChannel {
    room: RawRoom,
    sets: Sets,
}

#[derive(Deserialize)]
struct RawRoom {
    set: Option<u64>,
}

#[derive(Deserialize)]
struct RawSet {
    emoticons: Vec<Lenient<RawEmote>>,
}

#[derive(Deserialize)]
struct RawEmote {
    id: u64,
    name: String,
    width: Option<u32>,
    height: Option<u32>,
    modifier: Option<bool>,
    modifier_flags: Option<u64>,
    urls: Option<Lenient<Urls>>,
    animated: Option<Lenient<Urls>>,
}

fn best_url(urls: &Option<Lenient<Urls>>) -> Option<String> {
    let Some(Lenient::Good(urls)) = urls else {
        return None;
    };
    SIZES.iter().find_map(|size| match urls.get(*size) {
        Some(Lenient::Good(url)) => cdn_url(url, CDN_HOST),
        _ => None,
    })
}

fn convert(raw: RawEmote) -> Option<ThirdPartyEmote> {
    let modifier = raw.modifier.unwrap_or(false);
    let hidden = modifier && raw.modifier_flags.unwrap_or(0) & FLAG_HIDDEN != 0;
    if hidden || !name_ok(&raw.name) {
        return None;
    }
    let (url, animated) = match best_url(&raw.animated) {
        Some(url) => (url, true),
        None => (best_url(&raw.urls)?, false),
    };
    let (width, height) = size_of(raw.width, raw.height);
    Some(ThirdPartyEmote {
        id: raw.id.to_string(),
        name: raw.name,
        url,
        width,
        height,
        animated,
        zero_width: modifier,
        provider: NAME,
    })
}

/// The emotes of the sets with these numbers, in this order.
fn emotes_of(mut sets: Sets, wanted: impl IntoIterator<Item = u64>) -> Vec<ThirdPartyEmote> {
    let mut rows = Vec::new();
    for id in wanted {
        if let Some(Lenient::Good(set)) = sets.remove(&id.to_string()) {
            rows.extend(set.emoticons);
        }
    }
    good(rows, convert)
}

fn parse_global(body: &[u8]) -> Option<Vec<ThirdPartyEmote>> {
    let raw = parse::<RawGlobal>(body)?;
    let wanted = raw.default_sets.into_iter().filter_map(|id| match id {
        Lenient::Good(id) => Some(id),
        Lenient::Other(_) => None,
    });
    Some(emotes_of(raw.sets, wanted))
}

fn parse_channel(body: &[u8]) -> Option<Vec<ThirdPartyEmote>> {
    parse::<RawChannel>(body).map(|raw| emotes_of(raw.sets, raw.room.set))
}

#[cfg(test)]
pub(super) mod tests {
    use super::super::MAX_EMOTES_PER_SET;
    use super::super::tests::names;
    use super::*;
    use serde_json::{Value, json};

    fn emote(id: u64, name: &str) -> Value {
        let url = |size: u32| format!("https://cdn.frankerfacez.com/emote/{id}/{size}");
        json!({"id": id, "name": name, "width": 33, "height": 28, "public": true,
               "hidden": false, "modifier": false, "modifier_flags": 0, "status": 1,
               "owner": {"name": "someone"}, "css": null,
               "urls": {"1": url(1), "2": url(2), "4": url(4)}})
    }

    fn global(rows: Vec<Value>) -> Vec<u8> {
        json!({"default_sets": [3], "users": {}, "sets": {
            "3": {"id": 3, "title": "Global Emotes", "emoticons": rows},
            "8": {"id": 8, "title": "For some", "emoticons": [emote(80, "NotForEveryone")]},
        }})
        .to_string()
        .into_bytes()
    }

    fn channel(rows: Vec<Value>) -> Vec<u8> {
        json!({"room": {"twitch_id": 42, "id": "somechannel", "set": 7},
               "sets": {"7": {"id": 7, "emoticons": rows}}})
        .to_string()
        .into_bytes()
    }

    pub fn global_of(name: &str) -> Vec<u8> {
        global(vec![emote(1, name)])
    }

    pub fn channel_of(name: &str) -> Vec<u8> {
        channel(vec![emote(2, name)])
    }

    fn one(raw: Value) -> Option<ThirdPartyEmote> {
        parse_channel(&channel(vec![raw])).unwrap().pop()
    }

    #[test]
    fn both_payloads_are_read_from_the_sets_that_apply() {
        assert_eq!(
            parse_global(&global_of("ZreknarF")).unwrap(),
            vec![ThirdPartyEmote {
                id: "1".to_string(),
                name: "ZreknarF".to_string(),
                url: "https://cdn.frankerfacez.com/emote/1/2".to_string(),
                width: Some(33),
                height: Some(28),
                animated: false,
                zero_width: false,
                provider: "ffz",
            }]
        );
        assert_eq!(
            json!(one(emote(2, "LUL"))),
            json!({"id": "2", "name": "LUL", "animated": false, "zeroWidth": false,
                   "url": "https://cdn.frankerfacez.com/emote/2/2",
                   "width": 33, "height": 28, "provider": "ffz"})
        );
        // A number without a set, and a room without a number.
        for body in [
            json!({"room": {"set": 9}, "sets": {"7": {"emoticons": [emote(1, "x")]}}}),
            json!({"room": {"set": null}, "sets": {}}),
            json!({"room": {}, "sets": {}}),
        ] {
            assert_eq!(parse_channel(body.to_string().as_bytes()), Some(vec![]));
        }
    }

    #[test]
    fn the_moving_picture_comes_first_and_the_largest_size_never() {
        let at = |tail: &str| format!("https://cdn.frankerfacez.com/emote/5/{tail}");
        let pick = |animated: Value, urls: Value| {
            let mut raw = emote(5, "x");
            raw["animated"] = animated;
            raw["urls"] = urls;
            one(raw).map(|e| (e.url, e.animated))
        };
        let moving = json!({"1": at("animated/1"), "2": at("animated/2"), "4": at("animated/4")});
        let still = json!({"1": at("1"), "2": at("2"), "4": at("4")});
        assert_eq!(pick(moving, still.clone()), Some((at("animated/2"), true)));
        assert_eq!(
            pick(json!({"1": at("animated/1"), "2": null}), still.clone()),
            Some((at("animated/1"), true))
        );
        for none in [json!(null), json!(false), json!({}), json!({"4": at("4")})] {
            assert_eq!(pick(none, still.clone()), Some((at("2"), false)));
        }
        // The older answers leave the scheme out.
        let bare = json!({"1": "//cdn.frankerfacez.com/emote/5/1"});
        assert_eq!(pick(json!(null), bare), Some((at("1"), false)));
        assert_eq!(pick(json!(null), json!({"4": at("4")})), None);
        assert_eq!(pick(json!(null), json!(null)), None);
    }

    #[test]
    fn a_picture_from_elsewhere_is_passed_over() {
        let mut raw = emote(5, "x");
        raw["animated"] = json!({"2": "https://evil.example/emote/5/2",
                                 "1": "https://cdn.frankerfacez.com/emote/5/animated/1.avif"});
        raw["urls"] = json!({"2": "http://cdn.frankerfacez.com/emote/5/2",
                             "1": "https://cdn.frankerfacez.com/emote/5/1"});
        let read = one(raw).unwrap();
        assert_eq!(read.url, "https://cdn.frankerfacez.com/emote/5/1");
        assert!(!read.animated);
    }

    #[test]
    fn a_modifier_is_an_overlay_unless_only_its_effect_is_shown() {
        let read = |modifier: Value, flags: Value| {
            let mut raw = emote(5, "x");
            raw["modifier"] = modifier;
            raw["modifier_flags"] = flags;
            one(raw).map(|e| e.zero_width)
        };
        assert_eq!(read(json!(true), json!(0)), Some(true));
        assert_eq!(read(json!(true), json!(null)), Some(true));
        assert_eq!(read(json!(true), json!(2)), Some(true));
        assert_eq!(read(json!(false), json!(0)), Some(false));
        assert_eq!(read(json!(null), json!(null)), Some(false));
        // What the service really sends for `ffzX`, `ffzSpin` and `ffzRainbow`.
        for flags in [3, 129, 2049] {
            assert_eq!(read(json!(true), json!(flags)), None, "{flags}");
        }
    }

    #[test]
    fn an_odd_row_is_left_out_and_the_rest_of_the_set_stays() {
        let mut bad_size = emote(6, "BadSize");
        bad_size["width"] = json!(1_000_000);
        let set = parse_channel(&channel(vec![
            json!(null),
            json!({"id": "text", "name": "TextId", "urls": {}}),
            json!({"id": 4, "urls": {}}),
            emote(4, "two words"),
            bad_size,
            emote(7, "Good"),
        ]))
        .unwrap();
        assert_eq!(names(&set), ["BadSize", "Good"]);
        assert_eq!((set[0].width, set[0].height), (None, None));
        for body in ["", "<html>", "[]", "7", "{}", "{\"sets\": {}}"] {
            assert_eq!(parse_global(body.as_bytes()), None, "{body}");
            assert_eq!(parse_channel(body.as_bytes()), None, "{body}");
        }
    }

    #[test]
    fn a_set_is_bounded() {
        let many = (0..MAX_EMOTES_PER_SET as u64 + 5)
            .map(|n| emote(n, &format!("e{n}")))
            .collect();
        assert_eq!(
            parse_channel(&channel(many)).unwrap().len(),
            MAX_EMOTES_PER_SET
        );
    }
}
