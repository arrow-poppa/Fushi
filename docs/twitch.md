# Native Twitch Client — Phase 0 Repository Audit and ADR

## 1. Repository Baseline and Toolchain Constraints

* **Repository & Branch**: `arrow-poppa/Fushi`, branch `feat/twitch-native-client` branched from `feat/stremio-core-integration` at `ee785e72d5` (`ee785e72d5a873efc84e92d71164edc5de3950a0`). Sibling worktree path: `/home/kaio/Imagens/talking/fushii/fushi-wt/twitch`.
* **License**: `GPL-3.0-only` ([LICENSE](../LICENSE)) with Section 7 Additional Terms ([ADDITIONAL_TERMS.md](../ADDITIONAL_TERMS.md)). Third-party dependencies with their own compatible licenses remain under their respective licenses, and native crate third-party attributions are indexed under `fushi/assets/licenses/native/` via [native_licenses.dart](../fushi/tool/native_licenses.dart).
* **Toolchains**:
  * CI pins **Flutter `3.50.0`** (`.github/workflows/main.yml`, `.github/workflows/native-stremio.yml`, `.github/workflows/android-arm64-artifact.yml`), root workspace Dart SDK `>=3.8.0 <4.0.0`, and pure-Dart FFI package constraint `>=3.10.0 <4.0.0`.
  * Local development host runs **Flutter `3.44.0`** and **`rustc 1.98.1`** under RAM/disk constraints: all full Rust release builds, Android NDK builds, Flutter static analysis, test suites, and artifact builds run **exclusively on GitHub Actions**. Local verification is limited to `dart format`, `cargo fmt`, `cargo generate-lockfile`, and static `rg`/`git` checks.
* **Rendering**: Impeller is mandatory across all five platforms ([CLAUDE.md](../CLAUDE.md)); no Skia fallbacks or Impeller-disabling flags are allowed.

## 2. Existing Reusable Components (Verified Paths)

| Domain | Verified Repository Files | Reusable Primitives |
| --- | --- | --- |
| Native C ABI + `dart:ffi` fat-core | [native/fushi_stremio/Cargo.toml](../native/fushi_stremio/Cargo.toml), [native/fushi_stremio/src/lib.rs](../native/fushi_stremio/src/lib.rs), [build_android_so.sh](../native/fushi_stremio/build_android_so.sh), [build_linux_so.sh](../native/fushi_stremio/build_linux_so.sh), [verify_abi.sh](../native/fushi_stremio/verify_abi.sh), [packages/fushi_stremio/](../packages/fushi_stremio/lib/fushi_stremio.dart), [bridge.dart](../packages/fushi_stremio/lib/src/bridge.dart), `packages/fushi_ffi_view/`, [native/fushi_web_core/src/lib.rs](../native/fushi_web_core/src/lib.rs) | Serialized worker-isolate FFI lane (`*_open`, `*_call`, `*_cancel`, `*_free`, `*_close`), cross-thread atomic/watch cancellation, `FUSHI_WORKTREE_ROOT` fingerprint invariant (`native_crate_worktree_fingerprint_guard_test.dart`). |
| Playback & `libmpv` / `media_kit` | [video_fushi_page.dart](../fushi/lib/src/pages/implementations/video_fushi_page.dart), [remote_video_client.dart](../fushi/lib/src/sync/remote_video_client.dart), [video_player_controller.dart](../fushi/lib/src/media/video/video_player_controller.dart), [video_mpv_config.dart](../fushi/lib/src/media/video/video_mpv_config.dart), [video_watch_tracker.dart](../fushi/lib/src/media/video/video_watch_tracker.dart) | `VideoFushiPage.neutralizedRemote`, `RemoteVideoClient`, `RemoteVideoStreamHeaders`, `RemoteVideoStreamVariants`, `RemoteVideoPlaybackSession`, `RemoteVideoRouteFailover`, `RemoteVideoClientConnections`, `RemoteVideoDurationAware`, `shouldPersistStreamPosition`, `StudyClock`. |
| Live Chat & Immersion Kit | [video_live_chat_panel.dart](../fushi/lib/src/media/video/video_live_chat_panel.dart), [live_chat.part.dart](../fushi/lib/src/pages/implementations/video_fushi/live_chat.part.dart) | `VideoLiveChatPanel`, `VideoLiveChatHitTester`, scroll-up freeze + jump-to-now, `VideoPushAsideRow` landscape split, `VideoPortraitTab.chat`, `VideoControlItem.liveChat`, `_handleLiveChatLookup` → `_lookupAt` dictionary lookup & Anki mining. |
| HLS Utilities | [m3u8_playlist.dart](../packages/fushi_engine/lib/media/video/m3u8_playlist.dart), [hls_master_probe.dart](../packages/fushi_engine/lib/media/video/hls_master_probe.dart), [hls_relay_normalizer.dart](../fushi/lib/src/utils/net/hls_relay_normalizer.dart) | Dart master playlist variant parsing/sorting and disguised segment helpers. |
| OAuth PKCE, Deep Links & Secure Storage | [pkce_oauth.dart](../fushi/lib/src/sync/pkce_oauth.dart), [pkce_oauth_backend_mixin.dart](../fushi/lib/src/sync/pkce_oauth_backend_mixin.dart), `fushi/lib/src/sync/desktop_oauth.dart`, [AndroidManifest.xml](../fushi/android/app/src/main/AndroidManifest.xml), [incoming_fushi_link.dart](../fushi/lib/src/platform/incoming_fushi_link.dart), [main.dart](../fushi/lib/main.dart), [stremio_secure_vault.dart](../fushi/lib/src/media/video/stremio/stremio_secure_vault.dart) | `PkceOAuthFlow`, `runDesktopOAuthLoopback`, `fushi://auth` Android intent filter, `OAuthRedirectIncomingLink` → `_handleOAuthRedirect` (lines 2374–2404), `flutter_secure_storage: 10.3.4`. |
| Request Filtering (`adblock-rust`) | [native/fushi_web_core/Cargo.toml](../native/fushi_web_core/Cargo.toml), [web_adblock_service.dart](../fushi/lib/src/web_adblock/web_adblock_service.dart) | `adblock = "=0.13.3"` (`MPL-2.0`) already compiled and packaged in `fushi_web_core`; `WebAdblockService` and `AdblockCore`. |
| Gestures, Shortcuts, Controllers, Lua & `mpv.conf` | [video_asbplayer_config.dart](../fushi/lib/src/media/video/video_asbplayer_config.dart), `video_horizontal_seek_gesture.dart`, `video_long_press_session_detector.dart`, [video_lua_script_manager.dart](../fushi/lib/src/media/video/video_lua_script_manager.dart), [shortcuts-inventory.md](agent/shortcuts-inventory.md) | `VideoAsbplayerConfig`, `FushiShortcutRegistry`, `gamepads`, `ControllerLookupMode`, `FocusNavigation`, `VideoMpvConfig` (`rawConf`), `VideoLuaScriptManager`. |
| Navigation, Settings, Compliance & UI Guards | [video_library_shell.dart](../fushi/lib/src/pages/implementations/video_library_shell.dart), [video_library_section.dart](../fushi/lib/src/media/video/video_library_section.dart), [media_library_shell.dart](../fushi/lib/src/pages/implementations/media_library_shell.dart), [settings_schema_services.dart](../fushi/lib/src/settings/settings_schema_services.dart), [store_compliance.dart](../fushi/lib/src/models/store_compliance.dart), [stremio_gate.dart](../fushi/lib/src/media/video/stremio/stremio_gate.dart), [stremio_prefs.dart](../fushi/lib/src/media/video/stremio/stremio_prefs.dart), [stremio_session_hub.dart](../fushi/lib/src/media/video/stremio/stremio_session_hub.dart) | `LibrarySectionGroup`, `SettingsNavigationItem`, `StoreRestrictedCapability.onlineVideoSource`, lazy warm session hub pattern, UI guards (`design_widgets_import_guard_test.dart`, `fushi_icons_guard_test.dart`, `ios_store_compliance_guard_test.dart`, `list_card_m3e_guard_test.dart`, `m3e_raw_component_ratchet_guard_test.dart`). |
| Platform Packaging & CI | [.github/workflows/native-stremio.yml](../.github/workflows/native-stremio.yml), [android-arm64-artifact.yml](../.github/workflows/android-arm64-artifact.yml), [linux-x64-artifact.yml](../.github/workflows/linux-x64-artifact.yml), `fushi/android/app/build.gradle`, `fushi/linux/CMakeLists.txt`, `fushi/windows/CMakeLists.txt`, `fushi/macos/bundle_fushi_stremio.sh`, `tool/linux/build_bundle.sh`, [native_licenses.dart](../fushi/tool/native_licenses.dart) | Multi-platform CI native compilation, `cargo-ndk@4.1.2` arm64 `.so` verification, conditional CMake/Gradle/macOS bundling, automated third-party license bundling. |

## 3. Missing Infrastructure and Architectural Reconciliations

1. **FFI Mechanism — C ABI + `dart:ffi` over `flutter_rust_bridge` (ADR)**:
   * Fushi standardizes on thin C ABI crates (`native/fushi_*`, `panic = "unwind"`, `catch_unwind` at every exported symbol) paired with pure-Dart `dart:ffi` worker isolates (`packages/fushi_*`), not `flutter_rust_bridge`.
   * Decision: Milestone 1 created `native/fushi_twitch` with the six ABI v1 symbols (`ftw_open`, `ftw_call`, `ftw_poll_events`, `ftw_cancel`, `ftw_free`, `ftw_close`) and pure-Dart `packages/fushi_twitch`, matching `fushi_stremio` and `fushi_web_core`. In Milestone 1.5c (`57bc5f7264`), after benchmark comparisons formally rejected `flutter_rust_bridge`, **Variant B2** (coalesced `DartPort` doorbell + compact `FTB1` binary codec) was promoted additively to **ABI v2** (ten symbols total, adding `ftw_attach_port`, `ftw_rearm_events`, `ftw_poll_events_bin`, `ftw_free_bin`), keeping timer-driven JSON polling as a runtime/ABI fallback.
2. **Playback Capability Model**:
   * `VideoFushiPage` currently detects live streams only via `isIptvChannelBookUid`.
   * Decision: introduce an optional non-breaking capability interface `RemoteVideoPlaybackCapabilities` in `fushi/lib/src/sync/remote_video_client.dart` exposing `isLive`, `canSeek`, `canChangeSpeed`, `hasLiveEdge`, `supportsDvr`, `supportsAudioOnly`, and `latencyProfile`. Existing clients remain untouched; capability checks prevent invalid seeks, speed changes, or subtitle-jump actions on live streams.
3. **Provider-Independent Chat Host Slot**:
   * `VideoLiveChatPanel` and `live_chat.part.dart` are currently typed directly to `YoutubeChatMessage` and `VideoLiveChatReplay`.
   * Decision: in Milestone 2, abstract a provider-independent chat surface / model adapter so YouTube live chat replay and Twitch live chat share the same push-aside landscape sidebar, portrait tab, control-bar button, scroll-freeze/jump-to-now UX, and Immersion Kit dictionary/Anki mining chain without duplicating UI shells.
4. **Input / Gesture Configuration Integration**:
   * Fushi does not use standalone `input.conf` or `gestures.config` files; it uses `VideoAsbplayerConfig`, `FushiShortcutRegistry`, `VideoMpvConfig` (`rawConf`), `VideoLuaScriptManager`, and `ControllerLookupMode`.
   * Decision: integrate Twitch player capabilities directly with these existing systems rather than inventing parallel config parsers.
5. **UI Design System Compliance**:
   * All Flutter UI under `fushi/lib/` must import `package:material_ui/material_ui.dart` / `package:cupertino_ui/cupertino_ui.dart` (never `package:flutter/material.dart` or `cupertino.dart`), use `FushiIcons`, `FushiMotion` / `fushiMotionDuration`, `FushiEntranceScope` / `FushiStaggeredEntrance`, `FushiPressScale` / `FushiHoverLift`, and existing adaptive/glass Fushi components instead of raw Material widgets (`Card`, `ListTile`, `IconButton`, `AlertDialog`, `SnackBar`, `Tooltip`, `Badge`, `SegmentedButton`) or direct `Platform.isIOS` checks.

## 4. External Repository, Dependency, Licensing and Decoder Audit

| Candidate | Verified Commit / Version | License | Decision & Rationale |
| --- | --- | --- | --- |
| `tommyxchow/frosty` | `3ea6ccd435` | **AGPL-3.0** | UX/architecture reference only. **Zero code copied** (AGPL-3.0 incompatible with Fushi `GPL-3.0-only`). |
| `ONSET-TWITCH/ONSET` | `3d0d49f113` | **AGPL-3.0** | Session/UX architecture reference only. **Zero code copied**; no second video engine adopted. |
| `crackededed/Xtra` | `aceb1efb02` | **AGPL-3.0** | Android lifecycle/UX inspiration only. **Zero code copied**. |
| `azorkai/glint` | `e00db822ea` | **GPL-3.0** | Architectural study only (Rust + libmpv resource lifecycle). |
| `frankischilling/crust` | `bc620315f1` | `NOASSERTION` (non-standard GPLv3 header) | Architectural study only (chat/overlay emote structure). **Zero code copied**. |
| `Chatterino/chatterino2` | `e9fe713ef9` | **MIT** | Architectural reference for shared animation clocks, ref-counted emote assets, high-throughput chat batching. |
| `twitch-rs/twitch_api` & `robotty/twitch-irc-rs` | `705b9b3bbb` (`0.8.0`, **MIT OR Apache-2.0**) / `534effc22c` (**MIT**) | MIT / Apache-2.0 | Evaluated; instead of pulling full upstream Helix/IRC dependency trees and risking upstream lag on newer EventSub fields (e.g. `channel.chat.message` `gif` fragments `{id, asset}`), implement lean typed Helix/EventSub structs in `native/fushi_twitch` over `reqwest` (`rustls-tls`) + `tokio-tungstenite` + `serde`. Keeps `.so` footprint small and dependencies audited. |
| `2bc4/twitch-hls-client` & Morphe patches (`ryykitty/twitch-patched`, `Overhypedcat/overhypedcat-twitch-patches`, `Jonas8274/lurk-morphe-patches`, `arandomhooman/hoomans-morphe-patches`) | `350cf48ee1`, `96813381fa`, `ec5075a5f1`, `97ab6312b9`, `045ce7eafd` | **GPL-3.0** | Architectural boundary study only. **Zero** APK patches, Android bytecode modifications, Amazon IVS code, or ad/entitlement circumvention incorporated. |
| `brave/adblock-rust` | `=0.13.3` (`9e7edab16b` on upstream master) | **MPL-2.0** | **Already bundled** in `native/fushi_web_core`. Do NOT duplicate `adblock-rust` in `fushi_twitch`. Provide a zero-bloat lightweight native domain/allowlist filter in `fushi_twitch`, plus optional delegation to `WebAdblockService` (`fushi_web_core`) if full EasyList/EasyPrivacy filtering is enabled. |
| `Lingyan000/native_animated_image` | `0.3.2` | **MIT** | **Rejected** after inspecting `crates/native_animated_image_codec/src/lib.rs` and `Cargo.toml`: `DecodedImage` materializes *every* animation frame upfront as full RGBA `Vec<Frame>` buffers (`width * height * 4 * frame_count`, e.g., ~24.5 MiB for a single 320x240 80-frame GIF), AVIF was removed in v0.3.0 due to a `rav1d` ARM SIMD out-of-bounds panic (`mc_arm.rs:5905`), and it ships prebuilt platform binaries duplicating Fushi's native toolchain. |

### Selected Animated Media Engine (Approach A)

1. **Rust Asset & Safety Layer (`fushi_twitch`, Phases 4–5)**: concurrent download deduplication, response size caps, magic-byte/dimension/frame-count validation (decompression-bomb protection), compressed byte cache, and canonical identity (`provider + asset_id + revision + format + requested_scale + animated_flag + content_hash`).
2. **Flutter Incremental Decoding & Resource Sharing**: `ui.instantiateImageCodec(..., targetWidth:, targetHeight:)` decodes only the active frame at DPR-capped dimensions into `ui.Image`, stored in a ref-counted, byte-budgeted LRU `SharedAnimatedMediaCache` and driven by a single shared `AnimationScheduler` (enforcing preset FPS caps while preserving the animation's original total duration, pausing animations offscreen/in background, and reacting to platform memory pressure via `MemoryBudgetManager`).

## 5. Authorization Boundary, PurpleTV Evaluation, and Networking Ownership

* **Twitch Developer Agreement Boundary**:
  * Twitch's Developer Services Agreement mandates Twitch's official embeddable player for displaying Twitch video unless prior written permission is obtained; direct HLS playback without authorization violates Twitch terms even though `libmpv` can demux HLS natively.
  * **Feature Gates**:
    * General Twitch feature gate (`FUSHI_TWITCH`): `--dart-define=FUSHI_TWITCH=true` **and** `StoreRestrictedCapability.onlineVideoSource.isAvailable` (excludes iOS cleanly in one central gate).
    * Direct playback gate (`FUSHI_TWITCH_DIRECT_PLAYBACK`, default `false`): isolates any direct Twitch stream resolution adapter until authorization is established. Controlled local/test HLS fixtures and user-configured authorized resolvers allow full player, HLS parser, chat, emote, and Immersion Kit development and CI validation without silent WebView fallbacks or a second video engine.
* **PurpleTV / External Proxy Endpoints**:
  * Treated as **unverified external infrastructure**. Never hardcoded in distributed binaries; never receive Twitch OAuth tokens, private session cookies, or unrelated user identifiers.
  * Supported only as optional, user-configured HTTPS endpoint profiles in `CustomEndpointResolver` (manual selection, priority ordering, configurable timeouts, optional failover, bounded retries + exponential backoff, circuit breaker + temporary cooldown, and lightweight health checks strictly suspended whenever the Twitch provider is inactive).
* **Explicit Networking Ownership**:
  * **Rust (`native/fushi_twitch`, single current-thread/multi-thread Tokio runtime + shared `reqwest` `rustls-tls` pool + `tokio-tungstenite`)**: Twitch OAuth (DCF + PKCE), Twitch Helix API, EventSub WebSocket chat, third-party emote/badge APIs & compressed asset fetches (Phases 4–5), HLS master/media playlist fetch/parsing/validation, optional `CustomEndpointResolver` profiles, and lightweight request filtering.
  * **`libmpv` / FFmpeg**: direct HLS media segment downloads and hardware/software decoding (no intermediate Rust full-stream HTTP relay or extra frame copies). Note explicitly: Rust request filters do not intercept `libmpv`'s internal segment HTTP requests.
  * **Flutter / Dart (`createAppHttpClient` / `ImageProvider`)**: catalog thumbnails with DPR-capped `cacheWidth`/`cacheHeight` and bounded `ImageCache` (and optional `WebAdblockService` bridge).

### Milestone 2 playback and learning

Enable the native library in the target build and pass `--dart-define=FUSHI_TWITCH=true`. The central online-video capability excludes iOS. The Dart application always requests the custom live resolver. No direct provider is installed, including in a build with a direct-playback define.

| State | Available behavior |
| --- | --- |
| No application Client ID | The Twitch tab says the build has no Twitch application and offers the official Twitch app or website and the settings. No worker, credential read, or Helix request. A public `FUSHI_TWITCH_CLIENT_ID` build default is optional; the Android artifact workflow reads it from the repository variable of the same name. An explicitly cleared ID stays cleared. |
| Client ID, signed out | The Twitch tab itself shows the device-code sign-in (also in Settings → Services → Twitch → Account) and manual channel entry. Browser PKCE on Android requires registration of `fushi://auth/twitch` and a matching pending flow. |
| Twitch turned off | The Twitch tab turns it back on with one tap. |
| Signed in | Helix discovery, followed streams with the appropriate scope, channel profiles, VOD and clip lists. Read and write chat require their respective scopes. |
| Live channel with an authorized custom HTTPS profile | Resolve HLS in the existing Rust core, then open the selected variant in Fushi's libmpv player. Quality, audio-only tracks and DVR depend on the response. DVR seeking is limited to known mpv seekable ranges. Live windows have no resume position. |
| No enabled profile | Offer setup or a user-initiated external Twitch link. |
| VOD or clip | Open a valid Twitch HTTPS link externally on request. M2 has no embedded playback or replay chat for these entries. |
| Controlled fixtures | Test-only inputs. The production player rejects non-custom sources. |

#### Validating a real live stream on Android

1. Install the arm64-v8a APK built with the Android artifact workflow's `twitch=true` input. It packages `libfushi_twitch.so` and enables the Dart gate. The build provides neither a stream service nor access credentials.
2. Open the Twitch tab and sign in with the device code. If the build has no default Client ID, enter your Twitch application's public Client ID in **Settings → Services → Twitch** first. To give artifact builds a default, register one application in the Twitch Developer Console (client type **Public**, redirect `http://localhost`) and store its Client ID in the repository variable `FUSHI_TWITCH_CLIENT_ID`. The Client ID is public; no client secret is ever used. To test playback while signed out, enter the login of a currently live channel manually (1–25 ASCII letters, digits or underscores, without a URL).
3. Add and enable an HTTPS resolver profile you are authorized to use for that channel. A bare base URL without query or fragment expands to `{base}/live/{channel}?allow_source=true&allow_audio_only=true&fast_bread=true`. For a custom path or query, put `{channelName}` or `$channelName` in the template. Apply any pending restart. Login alone does not resolve a stream.
4. The endpoint must return a UTF-8 HLS playlist beginning with `#EXTM3U`, or JSON pointing to an HTTPS playlist through one of `url`, `playlist`, `source`, `hls`, `m3u8`, `stream` or `uri`. The device must be able to fetch the playlist, variants, segments and any keys. Only `User-Agent`, `Referer`, `Origin` and `Accept-Language` are accepted as profile headers. Never paste OAuth tokens or cookies into the profile or diagnostic reports.
5. Tap the thumbnail to play or tap the channel details to open the profile. Check moving video and audio on the device. A successful health check only tests reachability. If playback fails, check channel availability, resolver permissions, URL expiry and device connectivity to the media hosts.

The Twitch CI comparison renders the approved M2 card and the current list with the same offline fixtures at 360 × 800 logical pixels in both themes. It requires no Twitch account and exercises no live playback.

#### Feed and learning

Choose **Settings → Services → Twitch → Feed → Opening tab** to start on Following, Live (default) or Clips. A warm catalog keeps its current selection. The preference applies on the next fresh Twitch session and does not change Fushi's startup module. Clips start with the first top category. Select another category to change the listing. Clips open externally.

The feed alone uses Twitch-style live cards. Tap the sliders next to **Live Now** for language filters, search, categories, refresh and settings. The accent stripe indicates hover or keyboard focus. The current stream response provides no list of co-streamers. An empty language selection allows all streams. Top and category queries pass the selected codes to Helix. Following applies the same selection locally and retains pagination even when a page has no matches. The selection affects neither the UI locale nor learning and dictionary preferences.

A tap runs the shared `subtitleTranscriptLookupSpan` and `latin_word_lookup.dart` on the original text. Latin, Cyrillic and Greek taps rewind to the word start. Probes for connected words and preceding phrase components must cover the tap. They use the installed dictionaries and the existing Yomitan transformations. Automatic phrase probes are limited to 64 graphemes and three preceding spaces. Hold and drag within a message to bound a longer expression manually. Japanese keeps the tapped grapheme as its starting point. The query and full mining sentence remain separate, including UTF-8, UTF-16 and grapheme offsets. No parsing runs on message receipt. Subtitle and ASR acquisition are outside this milestone.

The displayed window and frozen backlog are each bounded to 300 entries and 64,000 UTF-16 code units. Deletions and clears affect both immediately. Overflow and transport resync show a gap without clearing readable context. M2 uses styled text for static emotes. Animated assets and third-party emote sources remain in M3.

CI exercises the native dictionary, Flutter widgets, worker recovery and existing YouTube regressions. These checks cannot establish availability of any user's endpoint, OAuth registration, real-world playback quality or physical Android behavior.

## 6. Phased Implementation Sequence

1. **Milestone 1 — Core Native Foundation (`native/fushi_twitch` + `packages/fushi_twitch` + CI)**:
   * `native/fushi_twitch` originally exposed ABI v1 (`ftw_open`, `ftw_call`, `ftw_poll_events`, `ftw_cancel`, `ftw_free`, `ftw_close`), Tokio runtime + shared `reqwest` pool, OAuth DCF/PKCE + Helix client, RFC 8216 HLS parser/validator, modular `StreamResolver` (`ControlledFixtureResolver`, `CustomEndpointResolver` with circuit breaker/health monitor, gated `AuthorizedDirectResolver`), lightweight request filter, Rust Chat Core (EventSub WebSocket + generation isolation + dedup ring + bounded backpressure + 33 ms batching + normalized `ChatMessage` including native `gif` fragments `{id, asset}` + deterministic stress generator for 10/50/100/250/500 msg/s), Rust unit tests.
   * `packages/fushi_twitch`: pure-Dart FFI package (`TwitchClient`, `TwitchVault`, immutable typed models, worker isolate + batched event stream) and localhost HTTP/WS/HLS integration tests (`test/client_test.dart`).
   * CI & Packaging: `.github/workflows/native-twitch.yml` plus optional `FUSHI_TWITCH` packaging hooks across Android, Linux, macOS, and Windows.
2. **Milestone 1.5 — Native FFI Safety, Lifecycle, Concurrency, Benchmarks & Validation**:
   * Formal FFI lifecycle state machine with unambiguous handle ownership, idempotent shutdown, in-flight control, and unexpected worker isolate termination recovery; out-of-band `resyncRequired` recovery policy immune to queue saturation; `unsafe` Clippy lints and documented ABI contract.
   * Sanitizer (ASan/LSan, TSan), Miri subset, selective Loom, bounded `cargo-fuzz`, and 10k-iteration C ABI & Dart FFI lifecycle stress suites on pinned CI toolchains (isolated from release artifacts).
   * Criterion.rs + real Dart↔Rust FFI benchmarks separating Dart polling intervals (`16`/`33`/`50`/`100 ms`) from Rust batching windows across deterministic local fixtures with recorded seeds (`10`–`1,000 msg/s`), memory profiling, and verification that release artifacts exclude `ffi-audit`/panic-injection hooks while loading and passing real ABI checks.
   * Milestones 1.5a (safety/lifecycle), 1.5b (A/B/B2/C benchmarks rejecting FRB and selecting B2), and 1.5c (production ABI v2 B2 promotion + real-client B2 vs A verification at commit `57bc5f7264`) are **VERIFIED ON CI**: see [`docs/twitch-ffi-safety.md`](twitch-ffi-safety.md) and [`docs/twitch-ffi-benchmarks.md`](twitch-ffi-benchmarks.md).
3. **Milestone 2 — Flutter Twitch Provider UI, Generalized Chat Host & Player Integration**:
   * `twitch_gate.dart`, `twitch_secure_vault.dart`, `twitch_prefs.dart`, `twitch_session_hub.dart`, native mobile catalog/search/profile/VOD/clip UI, `TwitchVideoClient` + `RemoteVideoPlaybackCapabilities`, `VideoLibraryShell` / `settings_schema_services.dart` / `main.dart` OAuth redirect wiring, generalized `VideoLiveChatPanel` host with Immersion Kit click-to-dictionary / Anki mining, latency profiles, and capability-aware gestures/shortcuts.
4. **Milestone 3 — Universal Emote Engine, Animated Media Engine, Native GIFs & Low Memory Mode**:
   * Rust 7TV/BTTV/FFZ/Twitch emote & badge aggregator + disk LRU, Flutter `SharedAnimatedMediaCache` + incremental `ui.Codec` + `AnimationScheduler` + `MemoryBudgetManager` (Ultra Lite / Low Memory / Balanced / Maximum Quality + adaptive degradation), inline native GIF rendering, high-throughput virtualized chat renderer, full `TwitchSettingsPage`, and versioned TOML/JSON settings import/export (excluding credentials).
5. **Milestone 4 — Profiling, Stress Validation, License Attribution & Release Readiness**:
   * **End-to-End Physical Android Benchmarks** (Fushi `libmpv` playback, live chat, GIFs/emotes + Shared Animation Runtime, Immersion Kit, frame pacing, and energy consumption), memory preset measurements, leak validation across foreground/background and channel switches, `native_licenses.dart` updates, final CI Android arm64 APK & Linux x64 artifact verification, and final engineering deliverables report.

## 7. Frosty-First Integration Strategy and Shared Animation Runtime Audit

1. **License Compatibility (`tommyxchow/frosty@3ea6ccd435`)**:
   * Verified repository license: GNU Affero General Public License v3 (`AGPL-3.0`).
   * Because Fushi is licensed under `GPL-3.0-only` + Section 7 Additional Terms, verbatim source copying from Frosty is not compatible without converting distribution to `AGPL-3.0`.
   * **Policy ("Reuse first. Adapt second. Optimize third. Rewrite only when justified.")**: Use Frosty as the **primary functional, API-contract, and UX reference** for Milestones 2–3, implemented clean-room inside Fushi's Riverpod/`ChangeNotifier`, `material_ui`/`cupertino_ui`, and Milestone 1 Rust EventSub Core architecture. Preserve the Milestone 1 C ABI and EventSub backend intact — do not import MobX, Firebase, WebView chat/playback, or a duplicate Dart chat connection.
2. **Frosty Component & Provider Audit (Inspected Files)**:
   * **7TV v3** (`lib/apis/seventv_api.dart`, `lib/models/emotes.dart`): `https://7tv.io/v3/emote-sets/global` and `/users/twitch/{id}`; filters out `AVIF` files (`format != 'AVIF'`) and detects zero-width overlays via `(flags & 256) == 256`. Fushi adapts this with preset-adaptive `1x`/`2x`/`3x`/`4x` scale selection rather than always pulling `last`/highest.
   * **BTTV v3** (`lib/apis/bttv_api.dart`): `https://api.betterttv.net/3/cached/emotes/global`, `/users/twitch/{id}` (`channelEmotes` + `sharedEmotes`), `/badges`, CDN `https://cdn.betterttv.net/emote/{id}/{1x|2x|3x}`, and `zeroWidthEmotes` overlay set.
   * **FFZ v1** (`lib/apis/ffz_api.dart`): `https://api.frankerfacez.com/v1/set/global`, `/room/id/{id}` (custom mod/VIP badges + room emote set), `/badges/ids`, preferring `animated` URLs over static `urls`.
   * **Chat UX & Sync** (`lib/screens/channel/chat/chat.dart`, `chat_message.dart`, `chat_store.dart`, `chat_assets_store.dart`, `lib/models/irc.dart`): reverse-scan consecutive zero-width overlay stacking (`_processZeroWidthEmoteStack`), stationary pointer-hold freeze (`onMessageListPointerDown`/`Move`/`Up`) so long-press / Immersion Kit dictionary lookup never loses its target mid-press, applying chat delay only to displayable chat/moderation events while bypassing control/notice/rejection feedback, recent-emotes & emote-picker composition, and orphan cache cleanup (`CustomCacheManager.removeOrphanedCacheFiles`).
3. **Frosty Image Caching vs. Shared Animation Runtime Ownership**:
   * Inspected `lib/cache_manager.dart` (`flutter_cache_manager`: `maxNrOfCacheObjects: 10000`, 30-day `stalePeriod`) and `lib/widgets/frosty_cached_network_image.dart` (`CachedNetworkImage` with 500 ms fade).
   * **Finding**: Frosty provides **shared disk caching**, NOT **shared decoded animation runtime ownership**. It downloads 3x/4x assets without DPR resolution capping, has no FPS cap or genuine Low Memory Mode, no viewport-aware pause, no byte-budgeted decoded frame LRU, and no shared animation clock or reference counting across repeated instances.
   * **Fushi Runtime Requirement (Milestones 2–3)**: Identical compatible assets (repeated native Twitch GIFs and animated 7TV/BTTV/FFZ emotes) must share downloads, compressed bytes, incremental `ui.Codec` decoders, decoded `ui.Image` frames / GPU textures where supported, and FPS-capped animation clocks **across all presets including Maximum Quality**, while each visual occurrence keeps independent layout, visibility, and interaction state. Benchmark Flutter's incremental codec under this shared runtime before evaluating native frame decoders (`chatterino2`, `crust`, `native_animated_image`).

## 8. Architectural Boundaries for Milestones 1.5 and 2–4

1. **Rust vs. Flutter Division of Responsibilities**:
   * **Rust (`native/fushi_twitch`)** owns networking, event processing, asset downloads, deduplication, and persistent disk caching.
   * **Flutter (`fushi` / `packages/fushi_twitch`)** owns UI presentation, visual image decoding, animated frame rendering, and decoded image/texture caches, reusing existing Fushi cache mechanisms where appropriate.
   * Avoid redundant FFI transfers, duplicated caches across layers, and **never transport images over FFI as Base64**.
2. **Mandatory Immersion Kit & Lookup Integration (Milestones 2–4)**:
   * Word lookup and mining inside Twitch chat is mandatory and must fully reuse Fushi's existing popup dictionary, morphological analysis, sentence mining, Anki integration, player infrastructure, and immersion tools (no reimplementation).
   * `ChatMessage` fragments must strictly preserve exact Unicode offsets and original message text across native emotes, third-party emotes, native GIFs, and Japanese text so token/span extraction stays accurate.
3. **Future Compatibility with `fushi-layout` (`https://github.com/hajisensai/fushi-layout`)**:
   * Do not introduce WebView, DOM, or JavaScript dependencies into Twitch chat.
   * Decouple Immersion Kit lookup and mining contracts cleanly from the chat rendering widget/layout mechanism.
   * Keep `packages/fushi_twitch` and `native/fushi_twitch` completely independent of `fushi-layout`, without anticipating upstream migration or adding speculative abstraction layers.
4. **End-to-End Physical Android & CI Validation Boundaries**:
   * CI validation and synthetic FFI benchmarks run strictly on GitHub Actions using deterministic local fixtures and recorded RNG seeds.
   * Milestones 2–4 must plan and execute end-to-end physical Android benchmarks running the Fushi player (`libmpv`), live chat, animated emotes/GIFs, and Immersion Kit lookup simultaneously, measuring CPU, RAM, p50/p95/p99 latencies, frame pacing, jank, energy consumption, and cache growth — always distinguishing CI measurements from physical Android device measurements.
