import 'dart:ui' show Size;

import 'package:flutter/services.dart' show DeviceOrientation;
import 'package:flutter_test/flutter_test.dart';
import 'package:fushi/src/media/video/video_orientation_policy.dart';

/// 拍板台 P9AS-fvjJh：视频页方向策略与竖屏版式判据（纯函数）。
void main() {
  group('VideoEntryOrientation storage', () {
    test('round-trips the frozen storage values', () {
      for (final VideoEntryOrientation v in VideoEntryOrientation.values) {
        expect(VideoEntryOrientation.fromStorage(v.storageValue), v);
      }
      expect(VideoEntryOrientation.videoAspect.storageValue, 'video_aspect');
    });

    test('unknown / empty falls back to landscape (old users unchanged)', () {
      expect(
        VideoEntryOrientation.fromStorage(null),
        VideoEntryOrientation.landscape,
      );
      expect(
        VideoEntryOrientation.fromStorage(''),
        VideoEntryOrientation.landscape,
      );
      expect(
        VideoEntryOrientation.fromStorage('bogus'),
        VideoEntryOrientation.landscape,
      );
    });

    test('remembered orientation only accepts landscape / portrait', () {
      expect(
        VideoOrientationLock.fromRemembered('portrait'),
        VideoOrientationLock.portrait,
      );
      expect(
        VideoOrientationLock.fromRemembered('landscape'),
        VideoOrientationLock.landscape,
      );
      expect(VideoOrientationLock.fromRemembered('sensor'), isNull);
      expect(VideoOrientationLock.fromRemembered(''), isNull);
    });
  });

  group('resolveVideoOrientationLock', () {
    test('default entry is landscape regardless of the video', () {
      expect(
        resolveVideoOrientationLock(
          entry: VideoEntryOrientation.landscape,
          videoAspectRatio: 9 / 16,
        ),
        VideoOrientationLock.landscape,
      );
    });

    test('match-video picks portrait only for vertical videos', () {
      expect(
        resolveVideoOrientationLock(
          entry: VideoEntryOrientation.videoAspect,
          videoAspectRatio: 9 / 16,
        ),
        VideoOrientationLock.portrait,
      );
      expect(
        resolveVideoOrientationLock(
          entry: VideoEntryOrientation.videoAspect,
          videoAspectRatio: 16 / 9,
        ),
        VideoOrientationLock.landscape,
      );
      // 尺寸还没出来：先横屏。
      expect(
        resolveVideoOrientationLock(entry: VideoEntryOrientation.videoAspect),
        VideoOrientationLock.landscape,
      );
    });

    test('auto-rotate follows the sensor', () {
      expect(
        resolveVideoOrientationLock(entry: VideoEntryOrientation.sensor),
        VideoOrientationLock.sensor,
      );
    });

    test('an explicit override (rotate button / remembered) wins', () {
      expect(
        resolveVideoOrientationLock(
          entry: VideoEntryOrientation.sensor,
          override: VideoOrientationLock.portrait,
        ),
        VideoOrientationLock.portrait,
      );
      expect(
        resolveVideoOrientationLock(
          entry: VideoEntryOrientation.videoAspect,
          override: VideoOrientationLock.landscape,
          videoAspectRatio: 9 / 16,
        ),
        VideoOrientationLock.landscape,
      );
    });
  });

  group('videoDeviceOrientationsFor', () {
    test('never empty and never upside down (BUG-221)', () {
      for (final VideoOrientationLock lock in VideoOrientationLock.values) {
        final List<DeviceOrientation> set = videoDeviceOrientationsFor(lock);
        expect(set, isNotEmpty, reason: '$lock');
        expect(set, isNot(contains(DeviceOrientation.portraitDown)));
      }
    });

    test('maps each lock to its orientation set', () {
      expect(
        videoDeviceOrientationsFor(VideoOrientationLock.landscape),
        <DeviceOrientation>[
          DeviceOrientation.landscapeLeft,
          DeviceOrientation.landscapeRight,
        ],
      );
      expect(
        videoDeviceOrientationsFor(VideoOrientationLock.portrait),
        <DeviceOrientation>[DeviceOrientation.portraitUp],
      );
      expect(
        videoDeviceOrientationsFor(VideoOrientationLock.sensor),
        containsAll(<DeviceOrientation>[
          DeviceOrientation.portraitUp,
          DeviceOrientation.landscapeLeft,
          DeviceOrientation.landscapeRight,
        ]),
      );
    });

    test('rotate button flips by the actual screen shape', () {
      expect(
        videoOrientationToggleTarget(screenIsPortrait: true),
        VideoOrientationLock.landscape,
      );
      expect(
        videoOrientationToggleTarget(screenIsPortrait: false),
        VideoOrientationLock.portrait,
      );
    });
  });

  group('resolveVideoPortraitLayout', () {
    VideoPortraitLayoutKind layout({
      bool mobile = true,
      Size screen = const Size(390, 844),
      double? aspect = 16 / 9,
      bool showList = true,
      bool mini = false,
    }) => resolveVideoPortraitLayout(
      mobile: mobile,
      screen: screen,
      videoAspectRatio: aspect,
      showSubtitleList: showList,
      miniSurface: mini,
    );

    test('phone portrait with a landscape video stacks', () {
      expect(layout(), VideoPortraitLayoutKind.stacked);
      // 比例未知按横版处理。
      expect(layout(aspect: null), VideoPortraitLayoutKind.stacked);
    });

    test('tablet portrait (>= 600dp wide) splits left / right', () {
      expect(
        layout(screen: const Size(800, 1280)),
        VideoPortraitLayoutKind.split,
      );
    });

    test(
      'landscape, desktop, mini window, vertical video, list off → none',
      () {
        expect(
          layout(screen: const Size(844, 390)),
          VideoPortraitLayoutKind.none,
        );
        expect(layout(mobile: false), VideoPortraitLayoutKind.none);
        expect(layout(mini: true), VideoPortraitLayoutKind.none);
        expect(layout(aspect: 9 / 16), VideoPortraitLayoutKind.none);
        expect(layout(showList: false), VideoPortraitLayoutKind.none);
      },
    );
  });

  group('live chat only', () {
    bool liveOnly({
      bool chat = true,
      bool cues = false,
      bool selected = false,
    }) => videoPortraitShowsLiveChatOnly(
      hasRealtimeChat: chat,
      hasSubtitleCues: cues,
      subtitleSelected: selected,
    );

    test('a live chat with nothing to study from', () {
      expect(liveOnly(), isTrue);
      expect(liveOnly(chat: false), isFalse);
    });

    test('cues or a chosen track bring the study layout back', () {
      expect(liveOnly(cues: true), isFalse);
      expect(liveOnly(selected: true), isFalse);
    });

    test('does not depend on the subtitle list switch', () {
      expect(
        resolveVideoPortraitLayout(
          mobile: true,
          screen: const Size(390, 844),
          videoAspectRatio: 16 / 9,
          showSubtitleList: false,
          miniSurface: false,
          liveChatOnly: true,
        ),
        VideoPortraitLayoutKind.stacked,
      );
    });
  });

  group('portrait geometry', () {
    test('strip follows the video aspect, clamped and capped', () {
      expect(
        videoPortraitStripHeight(width: 390, availableHeight: 844),
        closeTo(390 * 9 / 16, 0.01),
      );
      // 超宽片夹到 2.4:1。
      expect(
        videoPortraitStripHeight(
          width: 390,
          availableHeight: 844,
          videoAspectRatio: 4,
        ),
        closeTo(390 / 2.4, 0.01),
      );
      // 不超过可用高度的 45%。
      expect(
        videoPortraitStripHeight(
          width: 390,
          availableHeight: 500,
          videoAspectRatio: 1,
        ),
        closeTo(225, 0.01),
      );
    });

    test(
      'video bottom includes the top inset and matches the split column',
      () {
        const Size phone = Size(390, 844);
        expect(
          videoPortraitVideoBottom(
            kind: VideoPortraitLayoutKind.stacked,
            screen: phone,
            topInset: 24,
          ),
          closeTo(24 + 390 * 9 / 16, 0.01),
        );
        const Size tablet = Size(800, 1280);
        final double column = 800 - videoPortraitSplitPaneWidth(800);
        expect(
          videoPortraitVideoBottom(
            kind: VideoPortraitLayoutKind.split,
            screen: tablet,
            topInset: 0,
          ),
          closeTo(column * 9 / 16, 0.01),
        );
        expect(
          videoPortraitVideoBottom(
            kind: VideoPortraitLayoutKind.none,
            screen: phone,
            topInset: 24,
          ),
          0,
        );
      },
    );

    test('lookup sheet: half screen collapsed, video bottom expanded', () {
      const Size phone = Size(390, 844);
      expect(
        videoPortraitLookupSheetHeight(
          screen: phone,
          videoBottom: 240,
          expanded: false,
        ),
        422,
      );
      expect(
        videoPortraitLookupSheetHeight(
          screen: phone,
          videoBottom: 240,
          expanded: true,
        ),
        604,
      );
      // 视频条比半屏还高时，收起态也不盖住视频。
      expect(
        videoPortraitLookupSheetHeight(
          screen: phone,
          videoBottom: 500,
          expanded: false,
        ),
        344,
      );
    });
  });

  group('a strip the user sized', () {
    double strip(double available, double? fraction) =>
        videoPortraitStripHeight(
          width: 390,
          availableHeight: available,
          customFraction: fraction,
        );

    test('is their fraction, whatever the shape of the video', () {
      expect(strip(820, null), closeTo(390 * 9 / 16, 0.01));
      expect(strip(820, 0.4), closeTo(328, 0.01));
      expect(
        videoPortraitStripHeight(
          width: 390,
          availableHeight: 820,
          videoAspectRatio: 2.4,
          customFraction: 0.4,
        ),
        closeTo(328, 0.01),
      );
    });

    test('is kept between 18 and 60 percent', () {
      expect(strip(820, 0.01), closeTo(820 * 0.18, 0.01));
      expect(strip(820, 0.95), closeTo(820 * 0.60, 0.01));
    });

    test('leaves the chat 160 below the handle', () {
      for (double available = 215; available <= 1000; available += 5) {
        for (final double fraction in <double>[0.18, 0.4, 0.6, 1]) {
          final double height = strip(available, fraction);
          expect(
            available - height - kVideoPortraitSplitGap,
            greaterThanOrEqualTo(kVideoPortraitLiveChatMinHeight - 0.01),
            reason: '$fraction of $available',
          );
          expect(height, greaterThanOrEqualTo(available * 0.18 - 0.01));
        }
      }
    });

    test('has a height in a window with room for neither', () {
      expect(strip(120, 0.6), closeTo(120 * 0.18, 0.01));
      expect(strip(0, 0.6), 0);
      expect(strip(-20, 0.6), 0);
    });

    test('moves the top of the lookup card with it, on a phone only', () {
      const Size phone = Size(390, 844);
      double bottom(VideoPortraitLayoutKind kind, Size screen) =>
          videoPortraitVideoBottom(
            kind: kind,
            screen: screen,
            topInset: 24,
            customFraction: 0.5,
          );
      final double video = bottom(VideoPortraitLayoutKind.stacked, phone);
      expect(video, closeTo(24 + 410, 0.01));
      expect(
        VideoLiveLookupHeights(
          screen: phone,
          videoBottom: video,
          remembered: 0,
        ).full,
        closeTo(844 - 434, 0.01),
      );
      const Size tablet = Size(800, 1280);
      expect(
        bottom(VideoPortraitLayoutKind.split, tablet),
        videoPortraitVideoBottom(
          kind: VideoPortraitLayoutKind.split,
          screen: tablet,
          topInset: 24,
        ),
      );
      expect(bottom(VideoPortraitLayoutKind.none, phone), 0);
    });
  });

  group('videoLiveChatPanelWidth', () {
    test('follows the screen until it is set', () {
      expect(videoLiveChatPanelWidth(screenWidth: 640), 240);
      expect(videoLiveChatPanelWidth(screenWidth: 1000), closeTo(280, 0.01));
      expect(videoLiveChatPanelWidth(screenWidth: 2560), 420);
    });

    test('is what the user set, between 200 and 60 percent', () {
      double width(double screen, double custom) =>
          videoLiveChatPanelWidth(screenWidth: screen, customWidth: custom);
      expect(width(844, 300), 300);
      expect(width(844, 50), 200);
      // Dragged past the edge of the screen is as narrow as it gets, not back
      // to following the screen.
      expect(width(844, 0), 200);
      expect(width(844, -30), 200);
      expect(width(844, 900), closeTo(844 * 0.6, 0.01));
      // A window narrower than that still has a chat to read.
      expect(width(300, 900), 240);
    });
  });

  group('lookup card next to a live chat', () {
    VideoLiveLookupHeights heights({
      Size screen = const Size(390, 844),
      double videoBottom = 244,
      double remembered = 0,
    }) => VideoLiveLookupHeights(
      screen: screen,
      videoBottom: videoBottom,
      remembered: remembered,
    );

    test('only a live chat alone leaves the dock to the user', () {
      bool forced({
        bool portrait = true,
        required bool live,
        required bool dock,
      }) => videoPortraitForcesLookupDock(
        portrait: portrait,
        liveLayout: live,
        dockPreferred: dock,
      );
      expect(forced(live: false, dock: false), isTrue);
      expect(forced(live: false, dock: true), isTrue);
      expect(forced(live: true, dock: false), isFalse);
      expect(forced(live: true, dock: true), isTrue);
      expect(forced(portrait: false, live: true, dock: true), isFalse);
      expect(forced(portrait: false, live: false, dock: true), isFalse);
    });

    test('any height between the least one and the video is kept as it is', () {
      expect(heights().at(VideoLiveLookupRest.remembered), 422);
      expect(heights(remembered: 333).at(VideoLiveLookupRest.remembered), 333);
      expect(heights().clamp(451.5), 451.5);
      expect(heights().clamp(20), kVideoLiveLookupMinHeight);
      expect(heights().clamp(5000), 600);
      expect(
        heights(remembered: 5000).at(VideoLiveLookupRest.remembered),
        600,
        reason: 'kept on a taller screen',
      );
      expect(heights().at(VideoLiveLookupRest.full), 600);
    });

    test('a tap goes up to the video and back to the kept height', () {
      final VideoLiveLookupHeights kept = heights(remembered: 333);
      expect(
        kept.afterTap(VideoLiveLookupRest.remembered),
        VideoLiveLookupRest.full,
      );
      expect(
        kept.afterTap(VideoLiveLookupRest.full),
        VideoLiveLookupRest.remembered,
      );

      // Nothing kept: half the screen and the video.
      expect(
        heights().afterTap(VideoLiveLookupRest.remembered),
        VideoLiveLookupRest.full,
      );
      expect(heights().at(heights().afterTap(VideoLiveLookupRest.full)), 422);

      // Left all the way up: a tap still does something.
      final VideoLiveLookupHeights top = heights(remembered: 600);
      final VideoLiveLookupRest down = top.afterTap(
        VideoLiveLookupRest.remembered,
      );
      expect(top.at(down), 422);
      expect(top.at(top.afterTap(down)), 600);
      expect(top.at(top.afterTap(top.afterTap(down))), 422);
    });

    test('a screen without room for the least height gives what it has', () {
      for (final (Size screen, double videoBottom) in <(Size, double)>[
        (const Size(360, 260), 117),
        (const Size(360, 120), 120),
        (const Size(360, 100), 180),
      ]) {
        final VideoLiveLookupHeights tight = heights(
          screen: screen,
          videoBottom: videoBottom,
          remembered: 400,
        );
        for (final VideoLiveLookupRest rest in VideoLiveLookupRest.values) {
          expect(tight.at(rest), inInclusiveRange(0, tight.full));
          expect(tight.at(tight.afterTap(rest)), isNonNegative);
        }
        expect(tight.clamp(0), tight.full);
      }
    });
  });
}
