// The live stats card on the picture: every line fits the smallest strip, and
// the picture under it still takes the taps.
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:fushi/src/media/video/video_live_stats.dart';
import 'package:fushi/src/media/video/video_live_stats_overlay.dart';
import 'package:fushi/src/media/video/video_portrait_live_overlay.dart';
import 'package:material_ui/material_ui.dart';

const VideoLiveStatsView _view = VideoLiveStatsView(
  quality: '1080p60 (source)',
  width: 1920,
  height: 1080,
  framesPerSecond: 60,
  bitrate: 6240000,
  averageBitrate: 6110000,
  bufferedSeconds: 4.2,
  latencySeconds: 7.8,
  decoderDroppedFrames: 10,
  outputDroppedFrames: 2,
  bufferEmpties: 1,
  minutesWatched: 12,
);

/// The card over a stand-in video of [size]. Returns the taps the video got.
Future<List<Offset>> _pump(
  WidgetTester tester,
  Size size, {
  double textScale = 1,
  EdgeInsetsGeometry margin = const EdgeInsets.all(8),
  EdgeInsets cutout = EdgeInsets.zero,
  TextDirection direction = TextDirection.ltr,
}) async {
  final List<Offset> taps = <Offset>[];
  await tester.pumpWidget(
    MaterialApp(
      home: Builder(
        builder: (BuildContext context) => MediaQuery(
          data: MediaQuery.of(
            context,
          ).copyWith(textScaler: TextScaler.linear(textScale), padding: cutout),
          child: Directionality(
            textDirection: direction,
            child: Center(
              child: SizedBox.fromSize(
                size: size,
                child: Stack(
                  fit: StackFit.expand,
                  children: <Widget>[
                    GestureDetector(
                      key: const ValueKey<String>('video'),
                      behavior: HitTestBehavior.opaque,
                      onTapUp: (TapUpDetails details) =>
                          taps.add(details.localPosition),
                      child: const ColoredBox(color: Colors.black),
                    ),
                    VideoLiveStatsOverlay(view: _view, margin: margin),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    ),
  );
  return taps;
}

Rect _video(WidgetTester tester) =>
    tester.getRect(find.byKey(const ValueKey<String>('video')));

Rect _card(WidgetTester tester) => tester.getRect(
  find.descendant(
    of: find.byType(VideoLiveStatsOverlay),
    matching: find.byType(DecoratedBox),
  ),
);

void main() {
  for (final (String name, Size size, EdgeInsetsGeometry margin)
      in <(String, Size, EdgeInsetsGeometry)>[
        (
          'portrait strip',
          const Size(360, 202.5),
          VideoPortraitLiveOverlay.cardMarginFor(
            topActions: 2,
            bottomActions: 1,
          ),
        ),
        (
          'portrait strip with a window button',
          const Size(360, 202.5),
          VideoPortraitLiveOverlay.cardMarginFor(
            topActions: 2,
            bottomActions: 2,
          ),
        ),
        ('landscape phone', const Size(640, 360), const EdgeInsets.all(8)),
      ]) {
    for (final double textScale in <double>[1, 1.5]) {
      testWidgets('every line fits the $name at text scale $textScale', (
        WidgetTester tester,
      ) async {
        await _pump(tester, size, textScale: textScale, margin: margin);
        expect(tester.takeException(), isNull);
        final Rect free = margin
            .resolve(TextDirection.ltr)
            .deflateRect(_video(tester))
            .inflate(0.5);
        final List<double> valueEnds = <double>[];
        for (final ({String label, String value}) row in _view.rows) {
          final Rect label = tester.getRect(find.text(row.label));
          final Rect value = tester.getRect(find.text(row.value).last);
          for (final Rect text in <Rect>[label, value]) {
            expect(free.contains(text.topLeft), isTrue, reason: row.label);
            expect(free.contains(text.bottomRight), isTrue, reason: row.label);
          }
          expect(label.right, lessThan(value.left), reason: row.label);
          valueEnds.add(value.right);
        }
        for (final double end in valueEnds) {
          expect(end, closeTo(valueEnds.first, 0.5));
        }
      });
    }
  }

  testWidgets('a tap on the card reaches the player', (
    WidgetTester tester,
  ) async {
    final List<Offset> taps = await _pump(tester, const Size(640, 360));
    await tester.tapAt(_card(tester).center);
    await tester.pump();
    expect(taps, hasLength(1));
  });

  testWidgets('the card starts where the reading does, clear of a cutout', (
    WidgetTester tester,
  ) async {
    const EdgeInsets cutout = EdgeInsets.only(left: 30, right: 20);
    await _pump(tester, const Size(640, 360), cutout: cutout);
    expect(_card(tester).left, closeTo(_video(tester).left + 38, 0.5));
    expect(_card(tester).top, closeTo(_video(tester).top + 8, 0.5));

    await _pump(
      tester,
      const Size(640, 360),
      cutout: cutout,
      direction: TextDirection.rtl,
    );
    expect(_card(tester).right, closeTo(_video(tester).right - 28, 0.5));
  });

  group('on the player page', () {
    String part(String name) => File(
      'lib/src/pages/implementations/video_fushi/$name.part.dart',
    ).readAsStringSync().replaceAll('\r\n', '\n');

    test('the card lies under the controls', () {
      final String layout = part('layout');
      final int card = layout.indexOf(
        '_buildLiveVideoStatsOverlay(controller)',
      );
      expect(card, greaterThan(0));
      expect(card, lessThan(layout.indexOf('AdaptiveVideoControls(state)')));
    });

    test('every layout has its own toggle', () {
      expect(
        part('portrait'),
        contains("ValueKey<String>('video-portrait-live-stats')"),
      );
      expect(part('apple_chrome'), contains('_liveVideoStatsButton('));
      expect(
        File(
          'lib/src/pages/implementations/video_fushi_page.dart',
        ).readAsStringSync(),
        allOf(
          contains('_liveVideoStatsTopBarButton('),
          contains('TwitchText.liveStats, _toggleLiveVideoStats'),
        ),
      );
    });
  });
}
