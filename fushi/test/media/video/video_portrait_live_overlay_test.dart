import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:fushi/src/media/video/video_controls_density.dart';
import 'package:fushi/src/media/video/video_orientation_policy.dart';
import 'package:fushi/src/media/video/video_portrait_layout.dart';
import 'package:fushi/src/media/video/video_portrait_live_overlay.dart';

const double _statusBar = 24;
const List<Size> _phones = <Size>[Size(360, 800), Size(400, 800)];

/// Whether the player would put the corner controls on the strip of a source
/// with or without a realtime chat, decided as the page decides it.
bool _showsOverlay(Size screen, {required bool realtimeChat}) {
  final bool liveChatOnly = videoPortraitShowsLiveChatOnly(
    hasRealtimeChat: realtimeChat,
    hasSubtitleCues: false,
    subtitleSelected: false,
  );
  final VideoPortraitLayoutKind kind = resolveVideoPortraitLayout(
    mobile: true,
    screen: screen,
    videoAspectRatio: 16 / 9,
    showSubtitleList: true,
    miniSurface: false,
    liveChatOnly: liveChatOnly,
  );
  final double width = kind == VideoPortraitLayoutKind.split
      ? screen.width - videoPortraitSplitPaneWidth(screen.width)
      : screen.width;
  final VideoControlsDensitySpec density = resolveVideoControlsDensity(
    playerSize: Size(
      width,
      videoPortraitStripHeight(
        width: width,
        availableHeight: screen.height - _statusBar,
        videoAspectRatio: 16 / 9,
      ),
    ),
    surface: VideoMiniSurface.none,
  );
  return videoPortraitShowsLiveOverlay(
    kind: kind,
    liveChatOnly: liveChatOnly,
    playerDrawsBars: !density.showCenterTransport,
  );
}

/// The overlay over a stand-in video in the portrait layout. Returns the names
/// of what was tapped, `video` for a tap that reached the player.
Future<List<String>> _pump(
  WidgetTester tester,
  Size screen, {
  bool stats = false,
  String status = 'LIVE 12K viewers',
}) async {
  tester.view.physicalSize = screen;
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  final List<String> taps = <String>[];
  VideoPortraitLiveAction action(String name, IconData icon) => (
    key: ValueKey<String>(name),
    icon: icon,
    tooltip: name,
    onPressed: () => taps.add(name),
  );
  await tester.pumpWidget(
    MaterialApp(
      home: Builder(
        builder: (BuildContext context) => MediaQuery(
          data: MediaQuery.of(context).copyWith(
            padding: const EdgeInsets.only(top: _statusBar, bottom: 16),
          ),
          child: Scaffold(
            body: VideoPortraitLayout(
              kind: VideoPortraitLayoutKind.stacked,
              video: Stack(
                fit: StackFit.expand,
                children: <Widget>[
                  GestureDetector(
                    key: const ValueKey<String>('video'),
                    behavior: HitTestBehavior.opaque,
                    onTap: () => taps.add('video'),
                    child: const ColoredBox(color: Colors.black),
                  ),
                  VideoPortraitLiveOverlay(
                    apple: false,
                    back: action('back', Icons.arrow_back),
                    actions: <VideoPortraitLiveAction>[
                      action('quality', Icons.high_quality),
                      action('settings', Icons.tune),
                    ],
                    bottomActions: <VideoPortraitLiveAction>[
                      if (stats) action('stats', Icons.info),
                    ],
                    fullscreen: action('fullscreen', Icons.fullscreen),
                    status: Text(status, key: const ValueKey<String>('status')),
                  ),
                ],
              ),
              pane: (EdgeInsets insets) => const SizedBox.shrink(),
            ),
          ),
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
  return taps;
}

Finder _find(String key) => find.byKey(ValueKey<String>(key));

void main() {
  test('only a live source on a phone gets the corner controls', () {
    for (final Size screen in _phones) {
      expect(_showsOverlay(screen, realtimeChat: true), isTrue);
      // A seekable source keeps the layout it had.
      expect(_showsOverlay(screen, realtimeChat: false), isFalse);
    }
  });

  test('a strip wide enough for the player bars gets no second set', () {
    expect(_showsOverlay(const Size(900, 1400), realtimeChat: true), isFalse);
  });

  for (final Size screen in _phones) {
    testWidgets('the corners sit inside the strip at ${screen.width}', (
      WidgetTester tester,
    ) async {
      await _pump(tester, screen);
      final Rect strip = tester.getRect(_find('video'));
      final Rect back = tester.getRect(_find('back'));
      final Rect quality = tester.getRect(_find('quality'));
      final Rect settings = tester.getRect(_find('settings'));
      final Rect fullscreen = tester.getRect(_find('fullscreen'));
      final Rect status = tester.getRect(_find('status'));

      expect(strip.top, _statusBar);
      for (final Rect button in <Rect>[back, quality, settings, fullscreen]) {
        expect(button.width, greaterThanOrEqualTo(48));
        expect(button.height, greaterThanOrEqualTo(48));
        expect(strip.contains(button.topLeft), isTrue);
        expect(strip.contains(button.bottomRight - const Offset(1, 1)), isTrue);
      }
      expect(back.left, closeTo(strip.left + 4, 1));
      expect(back.top, closeTo(strip.top + 4, 1));
      expect(settings.right, closeTo(strip.right - 4, 1));
      expect(settings.top, closeTo(strip.top + 4, 1));
      expect(quality.right, lessThanOrEqualTo(settings.left + 1));
      expect(fullscreen.right, closeTo(strip.right - 4, 1));
      expect(fullscreen.bottom, closeTo(strip.bottom - 4, 1));
      expect(status.left, closeTo(strip.left + 12, 1));
      expect(status.center.dy, closeTo(fullscreen.center.dy, 1));
      expect(tester.takeException(), isNull);
    });
  }

  for (final Size screen in _phones) {
    testWidgets('the stats button sits beside rotation at ${screen.width}', (
      WidgetTester tester,
    ) async {
      final List<String> taps = await _pump(
        tester,
        screen,
        stats: true,
        status: 'LIVE 1.2M viewers ' * 5,
      );
      final Rect strip = tester.getRect(_find('video'));
      final Rect stats = tester.getRect(_find('stats'));
      final Rect fullscreen = tester.getRect(_find('fullscreen'));
      expect(stats.width, greaterThanOrEqualTo(48));
      expect(stats.height, greaterThanOrEqualTo(48));
      expect(stats.right, closeTo(fullscreen.left, 1));
      expect(stats.center.dy, closeTo(fullscreen.center.dy, 1));
      expect(fullscreen.right, closeTo(strip.right - 4, 1));
      // However long the status is, it ends before the buttons.
      expect(
        tester.getRect(_find('status')).right,
        lessThanOrEqualTo(stats.left),
      );
      await tester.tap(_find('stats'));
      await tester.tap(_find('fullscreen'));
      await tester.pumpAndSettle();
      expect(taps, <String>['stats', 'fullscreen']);
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('only the buttons take taps from the player', (
    WidgetTester tester,
  ) async {
    final List<String> taps = await _pump(tester, _phones.first);
    for (final String name in <String>[
      'back',
      'quality',
      'settings',
      'fullscreen',
    ]) {
      await tester.tap(_find(name));
    }
    // The centre belongs to the play button the player draws, and the badge is
    // not a button.
    await tester.tapAt(tester.getCenter(_find('video')));
    await tester.tapAt(tester.getCenter(_find('status')));
    await tester.pumpAndSettle();
    expect(taps, <String>[
      'back',
      'quality',
      'settings',
      'fullscreen',
      'video',
      'video',
    ]);
  });
}
