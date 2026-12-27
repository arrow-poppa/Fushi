//! BetterTTV v3. The lists hold ids only; the address of a picture is made from one.

use super::{Lenient, Provider, ThirdPartyEmote, cdn_url, good, name_ok, parse, size_of};
use crate::util::valid_id;
use serde::Deserialize;

pub const DEFAULT_BASE_URL: &str = "https://api.betterttv.net/3";
const CDN_HOST: &str = "cdn.betterttv.net";
const NAME: &str = "bttv";

pub(super) const PROVIDER: Provider = Provider {
    base: |cfg| cfg.bttv_base_url.as_str(),
    global_path: "cached/emotes/global",
    channel_path: "cached/users/twitch/",
    parse_global,
    parse_channel,
};

/// The global emotes made to be drawn over the one before them. The answer has no field for it.
/// Most are seasonal, so only some of them are in the list at a time.
const ZERO_WIDTH: [&str; 9] = [
    "SoSnowy",
    "IceCold",
    "SantaHat",
    "TopHat",
    "ReinDeer",
    "CandyCane",
    "cvMask",
    "cvHazmat",
    "cvL",
];

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct RawChannel {
    channel_emotes: Option<Vec<Lenient<RawEmote>>>,
    shared_emotes: Option<Vec<Lenient<RawEmote>>>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct RawEmote {
    id: String,
    code: String,
    image_type: String,
    animated: Option<bool>,
    /// Only given for an emote that is not square.
    width: Option<u32>,
    height: Option<u32>,
    modifier: Option<bool>,
}

fn convert(raw: RawEmote, global: bool) -> Option<ThirdPartyEmote> {
    // A modifier (`w!`, `h!`) stands before an emote and changes how that one is drawn. It is
    // not a picture of its own, so the word stays a word.
    if raw.modifier.unwrap_or(false) || !valid_id(&raw.id) || !name_ok(&raw.code) {
        return None;
    }
    let format = raw.image_type.to_ascii_lowercase();
    if !["webp", "gif", "png"].contains(&format.as_str()) {
        return None;
    }
    let url = format!("https://{CDN_HOST}/emote/{}/2x.{format}", raw.id);
    let (width, height) = size_of(raw.width, raw.height);
    Some(ThirdPartyEmote {
        url: cdn_url(&url, CDN_HOST)?,
        width,
        height,
        animated: format == "gif" || (raw.animated.unwrap_or(false) && format != "png"),
        // A channel may use one of these names for an ordinary emote of its own.
        zero_width: global && ZERO_WIDTH.contains(&raw.code.as_str()),
        id: raw.id,
        name: raw.code,
        provider: NAME,
    })
}

fn parse_global(body: &[u8]) -> Option<Vec<ThirdPartyEmote>> {
    parse::<Vec<Lenient<RawEmote>>>(body).map(|rows| good(rows, |raw| convert(raw, true)))
}

/// The channel's own emotes come first, so they are the ones the cap keeps.
fn parse_channel(body: &[u8]) -> Option<Vec<ThirdPartyEmote>> {
    let raw = parse::<RawChannel>(body)?;
    let mut rows = raw.channel_emotes.unwrap_or_default();
    rows.extend(raw.shared_emotes.unwrap_or_default());
    Some(good(rows, |raw| convert(raw, false)))
}

#[cfg(test)]
pub(super) mod tests {
    use super::super::MAX_EMOTES_PER_SET;
    use super::super::tests::names;
    use super::*;
    use serde_json::{Value, json};

    fn emote(code: &str, image_type: &str) -> Value {
        json!({"id": format!("id-{code}").replace('!', ""), "code": code,
               "imageType": image_type, "animated": image_type == "gif", "userId": "u"})
    }

    fn global(rows: Vec<Value>) -> Vec<u8> {
        json!(rows).to_string().into_bytes()
    }

    fn channel(own: Vec<Value>, shared: Vec<Value>) -> Vec<u8> {
        json!({"id": "c", "bots": [], "avatar": "https://pictures.example/a.png",
               "channelEmotes": own, "sharedEmotes": shared})
        .to_string()
        .into_bytes()
    }

    pub fn global_of(name: &str) -> Vec<u8> {
        global(vec![emote(name, "png")])
    }

    pub fn channel_of(name: &str) -> Vec<u8> {
        channel(vec![], vec![emote(name, "png")])
    }

    #[test]
    fn both_payloads_are_read_and_the_address_is_made_from_the_id() {
        let mut wide = emote("Wide", "gif");
        wide["width"] = json!(84);
        wide["height"] = json!(28);
        let set = parse_global(&global(vec![emote(":tf:", "png"), wide])).unwrap();
        assert_eq!(
            set[0],
            ThirdPartyEmote {
                id: "id-:tf:".to_string(),
                name: ":tf:".to_string(),
                url: "https://cdn.betterttv.net/emote/id-:tf:/2x.png".to_string(),
                width: None,
                height: None,
                animated: false,
                zero_width: false,
                provider: "bttv",
            }
        );
        assert_eq!(
            json!(set[1]),
            json!({"id": "id-Wide", "name": "Wide", "animated": true, "zeroWidth": false,
                   "url": "https://cdn.betterttv.net/emote/id-Wide/2x.gif",
                   "width": 84, "height": 28, "provider": "bttv"})
        );

        let own = vec![emote("Own", "png")];
        let shared = vec![emote("Shared", "gif")];
        let set = parse_channel(&channel(own, shared)).unwrap();
        assert_eq!(names(&set), ["Own", "Shared"]);
        // Either list may be missing.
        for body in [
            json!({}),
            json!({"channelEmotes": null, "sharedEmotes": []}),
        ] {
            assert_eq!(parse_channel(body.to_string().as_bytes()), Some(vec![]));
        }
    }

    #[test]
    fn the_file_follows_the_image_type_and_only_known_ones_count() {
        let read = |image_type: Value, animated: Value| {
            let mut raw = emote("x", "png");
            raw["imageType"] = image_type;
            raw["animated"] = animated;
            parse_global(&global(vec![raw]))
                .unwrap()
                .first()
                .map(|e| (e.url.rsplit('/').next().unwrap().to_string(), e.animated))
        };
        let file = |name: &str, animated: bool| Some((name.to_string(), animated));
        assert_eq!(read(json!("gif"), json!(null)), file("2x.gif", true));
        assert_eq!(read(json!("GIF"), json!(false)), file("2x.gif", true));
        assert_eq!(read(json!("webp"), json!(true)), file("2x.webp", true));
        assert_eq!(read(json!("webp"), json!(null)), file("2x.webp", false));
        // A PNG is one still picture whatever the row says.
        assert_eq!(read(json!("png"), json!(true)), file("2x.png", false));
        for other in ["avif", "svg", "", "png/../../x", "png?x="] {
            assert_eq!(read(json!(other), json!(true)), None, "{other}");
        }
        assert_eq!(read(json!(null), json!(true)), None);
    }

    #[test]
    fn overlays_are_known_by_name_among_the_global_ones_only() {
        for code in ZERO_WIDTH {
            let row = || vec![emote(code, "png")];
            assert!(
                parse_global(&global(row())).unwrap()[0].zero_width,
                "{code}"
            );
            let set = parse_channel(&channel(row(), row())).unwrap();
            assert!(set.iter().all(|e| !e.zero_width), "{code}");
        }
        assert!(!parse_global(&global(vec![emote("cvl", "png")])).unwrap()[0].zero_width);
    }

    #[test]
    fn a_modifier_and_an_odd_row_are_left_out() {
        let mut modifier = emote("w!", "png");
        modifier["modifier"] = json!(true);
        let mut plain = emote("Plain", "png");
        plain["modifier"] = json!(false);
        let mut bad_id = emote("BadId", "png");
        bad_id["id"] = json!("../../x");
        let mut bad_size = emote("BadSize", "png");
        bad_size["width"] = json!(0);
        bad_size["height"] = json!(28);
        let set = parse_global(&global(vec![
            json!(null),
            json!({"code": "NoId", "imageType": "png"}),
            json!({"id": 5, "code": "NumberId", "imageType": "png"}),
            emote("two words", "png"),
            modifier,
            bad_id,
            plain,
            bad_size,
        ]))
        .unwrap();
        assert_eq!(names(&set), ["Plain", "BadSize"]);
        assert_eq!((set[1].width, set[1].height), (None, None));
        for body in ["", "<html>", "{}", "7", "{\"message\": \"no\"}"] {
            assert_eq!(parse_global(body.as_bytes()), None, "{body}");
        }
        for body in ["", "<html>", "[]", "7", "{\"channelEmotes\": 7}"] {
            assert_eq!(parse_channel(body.as_bytes()), None, "{body}");
        }
    }

    #[test]
    fn the_cap_keeps_the_channels_own_emotes() {
        let shared = (0..MAX_EMOTES_PER_SET)
            .map(|n| emote(&format!("s{n}"), "png"))
            .collect();
        let set = parse_channel(&channel(vec![emote("Own", "png")], shared)).unwrap();
        assert_eq!(set.len(), MAX_EMOTES_PER_SET);
        assert_eq!(set[0].name, "Own");
    }
}
