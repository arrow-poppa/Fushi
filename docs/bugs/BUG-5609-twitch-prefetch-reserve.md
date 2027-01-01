## BUG-5609 · Twitch Low Latency counts an unfinished segment as buffer
- **报告**：2027-01-01（用户反馈）
- **真实性**：✅ 真 bug — At 323a767, video_mpv_config.dart:987 counted a speculative entry in the two-segment reserve. twitch_video_client.dart:57 subtracted it from the timing estimate, leaving only one complete segment.
- **[x] ① 已修复** — Reserve two completed entries across Prefetch and direct HLS, with bounded rate control.
- **[x] ② 已加自动化测试** — twitch_video_client_test.dart, video_mpv_config_test.dart, video_live_catch_up_test.dart.
- **备注**：Pending real-device playback verification.
