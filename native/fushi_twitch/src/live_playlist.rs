//! Twitch advertises an in-progress segment in a comment libavformat ignores.
//! Expose the first such segment as the next media sequence. Keep the completed
//! window intact for DVR. libmpv opens the original HTTPS media URLs itself.
//! Only the small playlist passes through this worker, never the audio/video.

use crate::filter::RequestFilter;
use crate::net::{Fetcher, redirect_allowed};
use crate::resolver::{ACCEPT_HEADER, fetch_text};
use crate::util::random_hex;
use std::collections::HashMap;
use std::io;
use std::sync::{Arc, Mutex};
use std::time::Duration;
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::{TcpListener, TcpStream};
use tokio::task::JoinHandle;
use tokio::time::{Instant, timeout, timeout_at};
use url::Url;

#[derive(Default)]
pub(crate) struct Playlists(Mutex<HashMap<String, JoinHandle<()>>>);

impl Playlists {
    pub async fn open(
        &self,
        source: Url,
        text: &str,
        fetcher: Arc<dyn Fetcher>,
        filter: Arc<RequestFilter>,
    ) -> Option<String> {
        if source.scheme() != "https" || !redirect_allowed(None, &source, false) {
            return None;
        }
        let first = adapt(text, &source, &filter)?;
        if !first.1 {
            return None;
        }
        let listener = TcpListener::bind(("127.0.0.1", 0)).await.ok()?;
        let path = format!("/{}/live.m3u8", random_hex(24));
        let address = format!("http://{}{path}", listener.local_addr().ok()?);
        let mut active = self.0.lock().ok()?;
        active.retain(|_, task| !task.is_finished());
        if active.len() >= 8 {
            return None;
        }
        let service = Playlist {
            source,
            fetcher,
            filter,
            first: Some((Instant::now(), first.0)),
        };
        active.insert(address.clone(), tokio::spawn(service.serve(listener, path)));
        Some(address)
    }

    pub fn release(&self, address: &str) {
        if let Ok(mut active) = self.0.lock() {
            if let Some(task) = active.remove(address) {
                task.abort();
            }
        }
    }
}

impl Drop for Playlists {
    fn drop(&mut self) {
        if let Ok(active) = self.0.get_mut() {
            for task in active.values() {
                task.abort();
            }
        }
    }
}

struct Playlist {
    source: Url,
    fetcher: Arc<dyn Fetcher>,
    filter: Arc<RequestFilter>,
    first: Option<(Instant, String)>,
}

impl Playlist {
    async fn serve(mut self, listener: TcpListener, path: String) {
        // An abandoned probe (cancelled load or expired Dart timeout) cannot
        // keep a listener alive. Only a request for the opaque route renews it.
        let mut deadline = Instant::now() + Duration::from_secs(30);
        while let Ok(Ok((mut socket, _))) = timeout_at(deadline, listener.accept()).await {
            let Ok(Ok(head)) = timeout(Duration::from_secs(2), request(&mut socket, &path)).await
            else {
                continue;
            };
            deadline = Instant::now() + Duration::from_secs(180);
            let _ = timeout(Duration::from_secs(8), self.respond(&mut socket, head)).await;
        }
    }

    async fn respond(&mut self, socket: &mut TcpStream, head: bool) -> io::Result<()> {
        if !self.filter.evaluate(&self.source).allowed {
            return socket
                .write_all(b"HTTP/1.1 403 Forbidden\r\nConnection: close\r\n\r\n")
                .await;
        }
        let body = match self.first.take() {
            Some((at, body)) if at.elapsed() < Duration::from_millis(750) => body,
            _ => {
                let answer = fetch_text(
                    self.fetcher.as_ref(),
                    &self.filter,
                    &self.source,
                    vec![("accept".into(), ACCEPT_HEADER.into())],
                    Duration::from_secs(5),
                )
                .await;
                let Some((body, _)) = answer
                    .ok()
                    .and_then(|text| adapt(&text, &self.source, &self.filter))
                else {
                    // Let FFmpeg resolve complex playlists against their real base.
                    // A transient failure must not strand the viewer on loopback.
                    let redirect = format!(
                        "HTTP/1.1 307 Temporary Redirect\r\nLocation: {}\r\nCache-Control: no-store\r\nConnection: close\r\nContent-Length: 0\r\n\r\n",
                        self.source
                    );
                    return socket.write_all(redirect.as_bytes()).await;
                };
                body
            }
        };
        let headers = format!(
            "HTTP/1.1 200 OK\r\nContent-Type: application/vnd.apple.mpegurl\r\nCache-Control: no-store\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
            body.len()
        );
        socket.write_all(headers.as_bytes()).await?;
        if !head {
            socket.write_all(body.as_bytes()).await?;
        }
        socket.shutdown().await
    }
}

// One HTTP request per connection. Neither the path nor any supplied headers
// can select a destination, change upstream headers or start another feed.
async fn request(socket: &mut TcpStream, path: &str) -> io::Result<bool> {
    let mut buf = [0u8; 8192];
    let mut used = 0;
    while !buf[..used].windows(4).any(|chunk| chunk == b"\r\n\r\n") {
        let n = socket.read(&mut buf[used..]).await?;
        if n == 0 {
            return Err(io::ErrorKind::InvalidData.into());
        }
        used += n;
    }
    let mut fields = buf[..used].split(|b| *b == b' ');
    let method = fields.next();
    if fields.next() == Some(path.as_bytes()) {
        match method {
            Some(b"GET") => return Ok(false),
            Some(b"HEAD") => return Ok(true),
            _ => {}
        }
    }
    socket
        .write_all(b"HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
        .await?;
    Err(io::ErrorKind::InvalidInput.into())
}

// The preview is deliberately absent from HlsPlaylistInfo. Its duration is
// provisional, so counting it there would corrupt DVR length and server time.
// Keep a single speculative sequence, with one completed segment for startup
// at live_start_index=-2. Never synthesize across a gap or discontinuity.
fn adapt(text: &str, base: &Url, filter: &RequestFilter) -> Option<(String, bool)> {
    let mut out = String::with_capacity(text.len());
    let mut pending = None;
    let mut duration = None;
    let mut next = None;
    let mut last = None;
    let mut ended = false;
    let mut sequence = None;
    let mut target = None;
    let mut lines = text.trim_start_matches('\u{feff}').lines().map(str::trim);
    if lines.next()? != "#EXTM3U" {
        return None;
    }
    out.push_str("#EXTM3U\n");
    for line in lines {
        if let Some(value) = line.strip_prefix("#EXT-X-TWITCH-PREFETCH:") {
            if next.is_none() && duration.is_some() && pending.is_none() {
                next = Some(value);
            }
            continue;
        }
        if line.starts_with("#EXT-X-KEY:")
            || line.starts_with("#EXT-X-MAP:")
            || line.starts_with("#EXT-X-BYTERANGE:")
            || line.starts_with("#EXT-X-STREAM-INF:")
            || line.starts_with("#EXT-X-PART:")
            || line.starts_with("#EXT-X-SKIP:")
            || line.starts_with("#EXT-X-PRELOAD-HINT:")
            || line.starts_with("#EXT-X-DEFINE:")
            || line.starts_with("#EXT-X-GAP")
        {
            return None;
        }
        if let Some(value) = line.strip_prefix("#EXT-X-MEDIA-SEQUENCE:") {
            sequence = Some(value.parse::<u64>().ok()?);
        }
        if let Some(value) = line.strip_prefix("#EXT-X-TARGETDURATION:") {
            target = Some(value.parse::<u32>().ok()?);
        }
        if line == "#EXT-X-ENDLIST" {
            ended = true;
        }
        if line == "#EXT-X-DISCONTINUITY" {
            duration = None;
            next = None;
        }
        if let Some(value) = line.strip_prefix("#EXTINF:") {
            let secs = value.split(',').next()?.parse::<f64>().ok()?;
            if !secs.is_finite() || secs <= 0.0 || pending.is_some() {
                return None;
            }
            pending = Some(secs);
            next = None;
        }
        if !line.starts_with('#') && !line.is_empty() {
            duration = Some(pending.take()?);
            let url = media_url(base, line)?;
            out.push_str(url.as_str());
            last = Some(url);
        } else {
            out.push_str(line);
        }
        out.push('\n');
        if out.len() > crate::config::MAX_PLAYLIST_BYTES {
            return None;
        }
    }
    sequence?;
    if target? == 0 {
        return None;
    }
    let last = last?;
    if pending.is_some() {
        return None;
    }
    if !ended {
        if let (Some(raw), Some(secs)) = (next, duration) {
            let url = media_url(base, raw)?;
            if url != last && filter.evaluate(&url).allowed {
                out.push_str(&format!("#EXTINF:{secs:.6},live\n{url}\n"));
                return Some((out, true));
            }
        }
    }
    Some((out, false))
}

fn media_url(base: &Url, value: &str) -> Option<Url> {
    if value.is_empty() || value.chars().any(char::is_control) {
        return None;
    }
    let url = base.join(value).ok()?;
    (url.scheme() == "https" && redirect_allowed(None, &url, false)).then_some(url)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::error::TwResult;
    use crate::net::{FetchRequest, FetchResponse};
    use futures_util::future::BoxFuture;
    use std::sync::atomic::{AtomicUsize, Ordering};

    const BASE: &str = "https://cdn.example/watch/index.m3u8?sig=private";
    const FIRST: &str = "#EXTM3U\n#EXT-X-TARGETDURATION:2\n#EXT-X-MEDIA-SEQUENCE:10\n#EXTINF:1.95,live\n10.ts\n#EXTINF:2.05,live\n11.ts\n";
    const HINTS: &str = "#EXT-X-TWITCH-PREFETCH:12.ts?x=1\n#EXT-X-TWITCH-PREFETCH:13.ts\n";

    fn rewrite(s: &str) -> Option<(String, bool)> {
        adapt(s, &Url::parse(BASE).unwrap(), &RequestFilter::new())
    }

    #[test]
    fn advances_one_sequence_without_inflating_real_dvr_metadata() {
        let base = Url::parse(BASE).unwrap();
        let input = format!("{FIRST}{HINTS}");
        let original = crate::hls::parse_playlist(&input, Some(&base)).unwrap();
        assert_eq!(original.end_sequence, Some(11));
        let (body, active) = rewrite(&input).unwrap();
        assert!(active);
        assert!(!body.contains("PREFETCH"));
        assert!(!body.contains("13.ts"));
        assert!(body.ends_with("#EXTINF:2.050000,live\nhttps://cdn.example/watch/12.ts?x=1\n"));
        let exposed = crate::hls::parse_playlist(&body, None).unwrap();
        assert_eq!(exposed.end_sequence, Some(12));
        assert_eq!(exposed.segments[..2], original.segments);
        let later = format!("{FIRST}#EXTINF:1.99,live\n12.ts?x=2\n#EXT-X-TWITCH-PREFETCH:13.ts\n");
        let (body, _) = rewrite(&later).unwrap();
        assert_eq!(body.matches("/12.ts").count(), 1);
        assert!(body.contains("12.ts?x=2"));
        assert_eq!(
            crate::hls::parse_playlist(&body, None)
                .unwrap()
                .end_sequence,
            Some(13)
        );
    }

    #[test]
    fn no_speculation_when_unsupported_or_not_live() {
        assert!(
            rewrite(&format!("{FIRST}{HINTS}").replace("#EXT-X-MEDIA-SEQUENCE:10", "")).is_none()
        );
        for tag in [
            "#EXT-X-KEY:METHOD=AES-128,URI=\"key\"",
            "#EXT-X-MAP:URI=\"init.mp4\"",
            "#EXT-X-GAP",
            "#EXT-X-BYTERANGE:300",
        ] {
            assert!(rewrite(&format!("{FIRST}{tag}\n{HINTS}")).is_none());
        }
        for hint in [
            "file:///tmp/x",
            "http://cdn.example/12.ts",
            "https://127.0.0.1/foo",
            "https://a:b@x.example/foo",
            "https://[::1]/x",
        ] {
            assert!(rewrite(&format!("{FIRST}#EXT-X-TWITCH-PREFETCH:{hint}")).is_none());
        }
        for tail in [
            "",
            "#EXT-X-DISCONTINUITY\n#EXT-X-TWITCH-PREFETCH:12.ts",
            "#EXT-X-TWITCH-PREFETCH:11.ts",
            "#EXT-X-TWITCH-PREFETCH:12.ts\n#EXT-X-ENDLIST",
        ] {
            assert!(!rewrite(&format!("{FIRST}{tail}")).unwrap().1);
        }
    }

    struct Reload(AtomicUsize);

    impl Fetcher for Reload {
        fn get<'a>(&'a self, request: FetchRequest) -> BoxFuture<'a, TwResult<FetchResponse>> {
            assert_eq!(request.url.as_str(), BASE);
            assert_eq!(request.headers.len(), 1);
            assert_eq!(request.headers[0].0, "accept");
            let i = self.0.fetch_add(1, Ordering::SeqCst);
            Box::pin(async move {
                Ok(FetchResponse {
                    status: if i == 0 { 200 } else { 503 },
                    body: FIRST.as_bytes().to_vec(),
                    content_type: None,
                })
            })
        }
    }

    #[tokio::test]
    async fn private_route_reuses_probe_reloads_falls_back_and_closes() {
        let pool = Playlists::default();
        let fetcher = Arc::new(Reload(AtomicUsize::new(0)));
        let filter = Arc::new(RequestFilter::new());
        let base = Url::parse(BASE).unwrap();
        assert!(
            pool.open(base.clone(), FIRST, fetcher.clone(), filter.clone())
                .await
                .is_none()
        );
        let address = pool
            .open(base, &format!("{FIRST}{HINTS}"), fetcher.clone(), filter)
            .await
            .unwrap();
        let client = reqwest::Client::builder()
            .no_proxy()
            .redirect(reqwest::redirect::Policy::none())
            .build()
            .unwrap();
        let wrong = format!("{address}?url=elsewhere");
        assert_eq!(client.get(wrong).send().await.unwrap().status(), 404);
        let body = client
            .get(&address)
            .send()
            .await
            .unwrap()
            .text()
            .await
            .unwrap();
        assert!(body.contains("12.ts"));
        assert_eq!(fetcher.0.load(Ordering::SeqCst), 0);
        let body = client
            .get(&address)
            .header("cookie", "private")
            .send()
            .await
            .unwrap()
            .text()
            .await
            .unwrap();
        assert!(!body.contains("12.ts"));
        assert!(body.contains("https://cdn.example/watch/11.ts"));
        let fallback = client.get(&address).send().await.unwrap();
        assert_eq!(fallback.status(), 307);
        assert_eq!(fallback.headers()["location"], BASE);
        pool.release(&address);
        pool.release(&address);
        tokio::task::yield_now().await;
        assert!(client.get(&address).send().await.is_err());
    }
}
