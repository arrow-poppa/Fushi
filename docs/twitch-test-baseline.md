# Twitch branch: known test failures

`feat/twitch-personal-main` starts from `personal/main`, which does not pass its
own analyzer or test suite. This file lists what failed on **both** of these
"Build Android APK" runs, so a later run can be compared with it:

| Run | Ref |
| --- | --- |
| 51178528881 | `personal/main`, `9141da3680` |
| 51182519814 | this branch, `3620a53b01` |

Five tests that failed on both runs are fixed on this branch and are **not**
listed, so they must pass from now on: the shortcut icon map, the import closure
over `models`/`utils`/`storage`, bare `Tooltip`, hard-coded `Curves.*` and bare
`fontSize`.

How to compare a run:

1. A failing test that is not in this list is a regression.
2. A listed test can also hide a regression. It stops at its first failing
   expectation, and many of these guards print the whole list of offenders, so
   read the output and look for files this branch owns.

## Analyzer baseline (`build` job)

The `build` job is red on both runs because `dart analyze` reports the same 8
issues. A later run has not regressed if it reports exactly these; compare the
output, not the job colour.

| Level | Rule | File (under `fushi/`) |
| --- | --- | --- |
| info | `cancel_subscriptions` (twice) | `lib/src/media/video/stremio/stremio_dev_page.dart` |
| info | `curly_braces_in_flow_control_structures` | `lib/src/media/video/stremio/stremio_dev_page.dart` |
| info | `cancel_subscriptions` | `lib/src/media/video/stremio/stremio_media_detail_page.dart` |
| info | `curly_braces_in_flow_control_structures` | `test/build/ios_store_compliance_guard_test.dart` |
| info | `prefer_const_declarations` | `test/media/video/stremio/stremio_preferences_and_memory_test.dart` |
| warning | `duplicate_import` | `test/pages/home_dictionary_source_scan_test.dart` |
| warning | `unnecessary_import` | `test/shortcuts/gamepad_analog_math_test.dart` |

## Offenders this branch adds inside tests that also fail on the base

The base is red for these tests with or without this branch, but this branch
adds its own entries. All are open.

| Test | Added by this branch |
| --- | --- |
| `test/build/native_license_registry_guard_test.dart` | `native/fushi_twitch` crates are missing from the licence registry |
| `test/build/pdfium_hook_cache_guard_test.dart` | `native-twitch.yml`: the `native` and `flutter` jobs run `flutter test` without the PDFium cache |
| `test/build/pure_dart_test_import_guard_test.dart` | `twitch_endpoint_config_test.dart`, `twitch_private_api_confinement_guard_test.dart` import `flutter_test` |
| `test/build/workflow_action_sha_pin_guard_test.dart` | `native-twitch.yml`: 11 pinned actions without a version comment |
| `test/build/workflow_pipefail_grep_q_guard_test.dart` | `android-arm64-artifact.yml`: the `FUSHI_TWITCH_CLIENT_ID` check pipes `printf` into `grep -q` |
| `test/settings/m3e_design_system_static_test.dart` | five Twitch files set surface colours or corner radii locally |
| `test/stats/study_char_caliber_guard_test.dart` | `live_chat_lookup.dart`: one unregistered character count |
| `test/tools/bugs_per_file_guard_test.dart` | `BUG-3522-hyphenated-compound-lookup.md` reuses a base bug number |
| `test/utils/net/network_image_proxy_guard_test.dart` | `twitch_stream_card.dart` builds a network image without the proxy-aware provider |
| `test/widgets/horizontal_drag_scroll_guard_test.dart` | horizontal scrollers in six Twitch widgets cannot be dragged with a mouse |

## Player and audiobook tests: stale test or real defect

None of these points at a defect in the app. Each test looks for code that the
base has since reshaped.

| Test | Verdict |
| --- | --- |
| `test/pages/video_speed_follow_static_test.dart` (`_setSpeed`) | Stale: it wants `await _controller?.setSpeed(clamped);`. The setter starts the call, rebuilds, then awaits it, which keeps the order the test protects. |
| `test/media/audiobook/image_pause_resume_reveal_test.dart` (manual play during image pause) | Stale: it slices `play()` up to `Future<void> pause()`, but `pause` now takes a parameter, so it reads only 600 characters. `play()` still calls `_invalidateImageChapterPause()`. |
| `test/media/audiobook/audiobook_background_resync_test.dart` (`playActivationSettled`) | Stale: same anchor, `Future<void> pause()`. `_activateMainPlayer` still ends on `playActivationSettled`. |
| `test/media/video/video_subtitle_anchor_drag_test.dart` (④, top anchor) | Stale: it looks for `AnimatedPadding`; subtitle avoidance is instant by default now and renders `Padding`. |
| `test/media/video/video_subtitle_top_reserve_test.dart` (②, secondary subtitle) | Stale: same cause. |
| `test/media/video/video_keyboard_editable_focus_test.dart` (press-edge-only actions) | Stale: it lists 10 actions; the base added more one-shot actions, which belong in the set. |

## All listed tests

67 tests. Names are quoted as the runner prints them.

| Suite (under `fushi/`) | Test |
| --- | --- |
| (workflow job) | CI：跑 Dart / Flutter 测试的 job 先编好 fushi_compute native-stremio.yml/player |
| `test/anki/pitch_positions_inline_marker_test.dart` | constructPitchPositionInlineHtml joins entries on one line (executes popup.js via node) |
| `test/anki/single_frequency_mining_test.dart` | popup.js ships per-dictionary frequencies in the mining payload (executes popup.js via node) |
| `test/build/animated_size_guard_test.dart` | raw AnimatedSize calls do not grow beyond exact existing sites |
| `test/build/fushi_corpus_hard_dependency_guard_test.dart` | CI：用 setup-fushi-compute 的 job 也编 fushi_corpus linux-x64-artifact.yml/lookup-and-ocr |
| `test/build/fushi_music_hard_dependency_guard_test.dart` | CI：用 setup-fushi-compute 的 job 也编 fushi_music linux-x64-artifact.yml/lookup-and-ocr |
| `test/build/fushi_rwkv_hard_dependency_guard_test.dart` | CI：用 setup-fushi-compute 的 job 也编 fushi_rwkv linux-x64-artifact.yml/lookup-and-ocr |
| `test/build/native_crate_worktree_fingerprint_guard_test.dart` | 每个 native crate 的入口文件都读一次 FUSHI_WORKTREE_ROOT |
| `test/build/native_license_registry_guard_test.dart` | 生成产物与当前 Cargo.lock / Cargo.toml / 手写清单一致 |
| `test/build/pdfium_hook_cache_guard_test.dart` | 每个跑 app Flutter 测试 / 非 iOS 构建的 job 都先挂 PDFium 缓存 |
| `test/build/pure_dart_test_import_guard_test.dart` | 闭包不碰 dart:ui 的测试用 package:test，不用 flutter_test |
| `test/build/shader_bundle_analyze_guard_test.dart` | 每个在 fushi/ 跑 flutter analyze 的 workflow job 都先调 gen-shader-bundles |
| `test/build/workflow_action_sha_pin_guard_test.dart` | .github 下所有外部 action 都钉 40 位 SHA 并注明版本 |
| `test/build/workflow_pipefail_grep_q_guard_test.dart` | 所有 workflow 都不把变量 printf 进 grep -q |
| `test/dictionary/fushidicts_scan_window_test.dart` | 接线守卫：查词请求与结果缓存键用同一个扫描窗口 app_model 两条引擎入口都把同一个 scanLength 交给请求与缓存键 |
| `test/dictionary/popup_instant_scroll_step_guard_test.dart` | popup instant-scroll step (executes popup.js via node) |
| `test/dictionary/popup_touch_instant_scroll_guard_test.dart` | BUG-2877 touchmove passive gate (executes popup.js via node) |
| `test/media/audiobook/audiobook_background_resync_test.dart` | 装配守卫 播放激活串行尾按 playActivationSettled 结束，不押 play() 的 Future |
| `test/media/audiobook/image_pause_resume_reveal_test.dart` | manual play during image-pause cancels the pause timer and snaps back |
| `test/media/video/video_keyboard_editable_focus_test.dart` | 长按不连发 kVideoPressEdgeOnlyActions 的成员就是这 10 个（直测，不经 resolver） |
| `test/media/video/video_subtitle_anchor_drag_test.dart` | ④ overlay 真几何：主字幕顶锚 mainAnchor=top + 控制条可见：避让 controlsTopReserve（取下限） |
| `test/media/video/video_subtitle_top_reserve_test.dart` | ② 副字幕（置顶）在控制条可见时顶部 padding 避让顶栏、隐藏时落回基线 |
| `test/pages/dictionary_child_popup_close_guard_test.dart` | TODO-869 parent-tap closes child via __hasChildPopup gate popup.js gates the card-body tapOutside on __hasChildPopup |
| `test/pages/home_dictionary_source_scan_test.dart` | 结果往下滚时源文本条跟着滚走，回到顶部再出现；通知继续冒到外壳 |
| `test/pages/manga_library_page_split_test.dart` | 书架/漫画书架条目分流 漫画库页的书架视图接的是 mangaOnly: true 的书架实现（没接反） |
| `test/pages/media_server/user_media_servers_view_test.dart` | 漫画库页：未配置 Kavita 时没有「媒体服务器」页签，配置后出现、删掉后消失 |
| `test/pages/popup_auto_expand_dictionaries_test.dart` | popup auto-expands leading N dictionaries (executes createGlossarySection via node) |
| `test/pages/popup_custom_css_diff_test.dart` | applyCustomCSS diffs custom style nodes (executes popup.js via node) |
| `test/pages/popup_dict_columns_coarse_test.dart` | coarse landscape popup lays out two columns (executes popup.js) |
| `test/pages/popup_dict_link_query_furigana_test.dart` | dict-body link with furigana sends base text as the query (node) |
| `test/pages/popup_dict_unified_style_test.dart` | popup.js unifies dictionary colours by semantics (executes via node) |
| `test/pages/popup_empty_entry_card_test.dart` | popup skips empty (all-hidden) entry cards and keeps incremental alignment (executes popup.js via node) |
| `test/pages/popup_glossary_export_parity_test.dart` | mining glossary matches Yomitan (no ordinal, Yomitan-sized images) (executes popup.js via node) |
| `test/pages/popup_glossary_link_scope_test.dart` | popup glossary text link stays inline, image link untouched (node) |
| `test/pages/popup_glossary_ruby_element_base_test.dart` | element-base glossary ruby (<rb>/<span>/nested) still gets a per-base .ruby-unit so furigana never collapses onto the base (executes popup.js via node, BUG-733) |
| `test/pages/popup_glossary_ruby_touching_units_test.dart` | touching ruby units get .ruby-tight while units separated by plain text keep BUG-1778 overhang (executes popup.js via node, BUG-1898) |
| `test/pages/popup_headword_drag_copy_test.dart` | popup.js behavior harness passes, incl. headword drag-selection keeps the selection |
| `test/pages/popup_hidden_dictionary_filter_test.dart` | popup excludes disabled dictionaries (executes createGlossarySectionWrapper via node) |
| `test/pages/popup_image_lightbox_session_test.dart` | popup image lightbox closes across lookups (executes popup.js via node) |
| `test/pages/popup_kanji_collapse_test.dart` | kanji block is a collapsed-by-default <details> (executes popup.js via node) |
| `test/pages/popup_lookup_perf_bug3274_test.dart` | BUG-3274 popup idle placeholder + lazy entries (executes popup.js via node) |
| `test/pages/popup_mine_audio_fresh_resolve_static_test.dart` | mining JS behavior executes via node (fresh resolve on cache hit) |
| `test/pages/popup_mining_hidden_dictionary_test.dart` | mining payload excludes disabled dictionaries (executes constructGlossaryHtml / constructSingleGlossaryHtml via node) |
| `test/pages/popup_pending_scroll_restore_test.dart` | popup pending scroll restore (executes popup.js via node) |
| `test/pages/popup_pitch_dedup_patterns_ipa_test.dart` | pattern accents and IPA transcriptions are deduplicated across dictionaries (executes createPitchSection via node) |
| `test/pages/popup_pitch_hl_pattern_test.dart` | H/L pitch patterns are drawn and normalized to downsteps (executes popup.js via node) |
| `test/pages/popup_pitch_merge_identical_test.dart` | identical pitch accents from several dictionaries merge into one row (executes createPitchSection via node) |
| `test/pages/popup_pitch_transcriptions_test.dart` | popup renders IPA transcriptions in the pitch group (executes createPitchSection via node) |
| `test/pages/popup_redirect_entry_filter_test.dart` | popup hides redirect-only glossaries using their data shape |
| `test/pages/popup_selected_dictionary_oneshot_test.dart` | popup dictionary selection is one-shot (executes buildMinePayload via node) |
| `test/pages/reader_chapter_html_cache_test.dart` | cross-chapter HTML cache wiring (BUG-270) HTML 资源分支经缓存提供，而非每次原地重建 |
| `test/pages/reader_focus_nav_switch_static_test.dart` | BUG-161 · 源码守卫：阅读器焦点导航分支门控在开关上 阅读内容焦点环门控在开关上 |
| `test/pages/video_speed_follow_static_test.dart` | _setSpeed updates UI before controller and only debounces persistence |
| `test/reader/popup_wheel_scroll_behavior_test.dart` | popup wheel handler scrolls on synthetic touchpad + mouse events (node) |
| `test/reader/reader_follow_scroll_jump_test.dart` | scrollToTarget 行为（node） |
| `test/second_screen/companion_controller_input_test.dart` | R1 + A activates the focused tab button |
| `test/second_screen/reader_companion_panel_test.dart` | AudiobookCompanionPanel transcript, position and transport at 470x540 |
| `test/settings/m3e_design_system_static_test.dart` | ordinary page chrome does not reopen local M3E decisions |
| `test/shortcuts/context_menu_binding_test.dart` | 源码守卫：右键菜单不得再硬绑次按钮 lib/ 里不再有 onSecondaryTapDown / onSecondaryTapUp 的手势入口 |
| `test/shortcuts/context_menu_binding_test.dart` | 源码守卫：右键菜单不得再硬绑次按钮 lib/ 里没有任何裸手势 widget 直接消费次按钮 |
| `test/shortcuts/popup_mine_key_binding_test.dart` | popupKeyBindingsJson 三个动作全在表里——通道是按 scope 开的，漏一个就造出死绑定 |
| `test/stats/study_char_caliber_guard_test.dart` | B. 裸码点/字素计数的全仓白名单 lib/ 与 packages/*/lib 下没有未登记的裸码点计数 |
| `test/tools/bugs_per_file_guard_test.dart` | bug 跟踪 per-file 不变式 docs/bugs/ 每个文件可解析 BUG-NNN 且号唯一 |
| `test/tools/integration_test_no_tester_tap_guard_test.dart` | integration_test uses focus driving, never tester.tap/longPress |
| `test/utils/net/network_image_proxy_guard_test.dart` | network image constructors must use the app proxy-aware providers |
| `test/widgets/glass/bare_material_controls_guard_test.dart` | lib/ 不新增裸 Material / Cupertino 交互控件 |
| `test/widgets/horizontal_drag_scroll_guard_test.dart` | 每个横向滚动区都放开了鼠标拖动（或在豁免清单里说明了原因） |
