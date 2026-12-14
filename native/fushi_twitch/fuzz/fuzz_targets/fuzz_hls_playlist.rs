//! HLS master and media playlists, with and without a base URL.
#![no_main]

use fushi_twitch::hls::parse_playlist;
use libfuzzer_sys::fuzz_target;
use url::Url;

fuzz_target!(|data: &[u8]| {
    let Ok(text) = std::str::from_utf8(data) else {
        return;
    };
    let _ = parse_playlist(text, None);
    let base = Url::parse("https://usher.example/api/channel/hls/name.m3u8?sig=a&token=b")
        .expect("the base is valid");
    if let Ok(info) = parse_playlist(text, Some(&base)) {
        let _ = serde_json::to_string(&info).expect("playlists serialize");
    }
});
