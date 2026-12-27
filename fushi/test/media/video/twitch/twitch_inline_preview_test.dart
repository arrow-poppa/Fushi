import 'package:flutter_test/flutter_test.dart';
import 'package:fushi/src/anki/source_review_navigation.dart';
import 'package:fushi/src/media/playback_route_marks.dart';
import 'package:fushi/src/media/video/twitch/twitch_inline_preview.dart';
import 'package:fushi/src/media/video/video_live_mini_player.dart';
import 'package:fushi_twitch/fushi_twitch.dart';
import 'package:material_ui/material_ui.dart';

import '../fake_live_stream.dart';
import 'twitch_preview_fakes.dart';

const Duration _settle = Duration(milliseconds: 300);

void main() {
  group('TwitchInlinePreviewHost', () {
    testWidgets('plays the shown key once it has settled, never before', (
      WidgetTester tester,
    ) async {
      final PreviewEnv env = PreviewEnv();
      final TwitchInlinePreviewHost host = env.host();
      addTearDown(host.dispose);
      int notified = 0;
      host.addListener(() => notified++);

      host.show('alpha');
      expect(host.phaseOf('alpha'), TwitchPreviewPhase.starting);
      expect(notified, 0, reason: 'listeners are told in a microtask');
      await tester.pump(const Duration(milliseconds: 299));
      expect(env.resolved, isEmpty);
      expect(env.engines, isEmpty);

      await tester.pump(const Duration(milliseconds: 2));
      expect(env.resolved, <String>['alpha']);
      expect(env.engines, hasLength(1));
      expect(env.engines.single.uri, 'https://media.example/alpha.m3u8');
      expect(env.engines.single.headers, <String, String>{
        'Referer': 'https://player.example/',
      });
      expect(env.engines.single.muted, isTrue, reason: 'previews start muted');
      expect(
        host.isPlaying('alpha'),
        isFalse,
        reason: 'nothing is shown before the first rendered frame',
      );

      env.engines.single.firstFrame.complete();
      await tester.pump();
      expect(host.isPlaying('alpha'), isTrue);
      expect(host.phaseOf('beta'), TwitchPreviewPhase.idle);
      expect(notified, greaterThan(0));
    });

    testWidgets('a key that is replaced before it settles is never resolved', (
      WidgetTester tester,
    ) async {
      final PreviewEnv env = PreviewEnv();
      final TwitchInlinePreviewHost host = env.host();
      addTearDown(host.dispose);

      host.show('a');
      await tester.pump(const Duration(milliseconds: 200));
      host.show('b');
      await tester.pump(const Duration(milliseconds: 200));
      host.show('c');
      await tester.pump(_settle + const Duration(milliseconds: 10));

      expect(env.resolved, <String>['c']);
      expect(env.engines, hasLength(1));
    });

    testWidgets('only one native player exists whatever the feed shows', (
      WidgetTester tester,
    ) async {
      final PreviewEnv env = PreviewEnv();
      final TwitchInlinePreviewHost host = env.host();
      addTearDown(host.dispose);

      host.show('a');
      await tester.pump(_settle + const Duration(milliseconds: 10));
      env.engines.single.firstFrame.complete();
      await tester.pump();
      expect(host.isPlaying('a'), isTrue);

      host.show('b');
      await tester.pump();
      expect(
        env.engines.first.disposed,
        isTrue,
        reason: 'the old player is released as soon as another key is wanted',
      );
      expect(host.phaseOf('a'), TwitchPreviewPhase.idle);
      expect(host.phaseOf('b'), TwitchPreviewPhase.starting);

      await tester.pump(_settle + const Duration(milliseconds: 10));
      expect(env.engines, hasLength(2));
      env.engines.last.firstFrame.complete();
      await tester.pump();
      expect(host.isPlaying('b'), isTrue);
      expect(env.alive, hasLength(1));
    });

    testWidgets('a source that cannot be resolved fails to the thumbnail', (
      WidgetTester tester,
    ) async {
      final PreviewEnv env = PreviewEnv();
      final TwitchInlinePreviewHost none = env.host(
        resolveSource: (String key) async => null,
      );
      addTearDown(none.dispose);
      none.show('a');
      await tester.pump(_settle + const Duration(milliseconds: 10));
      expect(none.phaseOf('a'), TwitchPreviewPhase.failed);
      expect(env.engines, isEmpty);

      final TwitchInlinePreviewHost throwing = env.host(
        resolveSource: (String key) => throw StateError('proxy down'),
      );
      addTearDown(throwing.dispose);
      throwing.show('a');
      await tester.pump(_settle + const Duration(milliseconds: 10));
      expect(throwing.phaseOf('a'), TwitchPreviewPhase.failed);
      expect(env.engines, isEmpty);

      final TwitchInlinePreviewHost insecure = env.host(
        resolveSource: (String key) async =>
            previewSource('http://media.example/a.m3u8'),
      );
      addTearDown(insecure.dispose);
      insecure.show('a');
      await tester.pump(_settle + const Duration(milliseconds: 10));
      expect(
        insecure.phaseOf('a'),
        TwitchPreviewPhase.failed,
        reason: 'only https media is handed to the player',
      );
      expect(env.engines, isEmpty);
    });

    testWidgets('an engine that fails to start is released and not retried', (
      WidgetTester tester,
    ) async {
      final PreviewEnv env = PreviewEnv();
      final TwitchInlinePreviewHost host = env.host();
      addTearDown(host.dispose);

      host.show('a');
      await tester.pump(_settle + const Duration(milliseconds: 10));
      env.engines.single.firstFrame.completeError(StateError('no frame'));
      await tester.pump();
      expect(host.phaseOf('a'), TwitchPreviewPhase.failed);
      expect(host.isPlaying('a'), isFalse);
      expect(env.engines.single.disposed, isTrue);

      host.show('a');
      await tester.pump(_settle * 2);
      expect(env.engines, hasLength(1), reason: 'the same key is not retried');

      // Asking for another key and coming back is a new attempt.
      host.show('b');
      await tester.pump(_settle + const Duration(milliseconds: 10));
      host.show('a');
      await tester.pump(_settle + const Duration(milliseconds: 10));
      expect(env.resolved, <String>['a', 'b', 'a']);
      expect(env.engines, hasLength(3));
    });

    testWidgets('a stream that dies after its first frame falls back', (
      WidgetTester tester,
    ) async {
      final PreviewEnv env = PreviewEnv();
      final TwitchInlinePreviewHost host = env.host();
      addTearDown(host.dispose);

      host.show('a');
      await tester.pump(_settle + const Duration(milliseconds: 10));
      env.engines.single.firstFrame.complete();
      await tester.pump();
      expect(host.isPlaying('a'), isTrue);

      env.engines.single.errors.add('stream ended');
      await tester.pump();
      expect(host.phaseOf('a'), TwitchPreviewPhase.failed);
      expect(env.engines.single.disposed, isTrue);
    });

    testWidgets('pausing releases the player at once and resuming restarts', (
      WidgetTester tester,
    ) async {
      final PreviewEnv env = PreviewEnv();
      final TwitchInlinePreviewHost host = env.host();
      addTearDown(host.dispose);

      host.show('a');
      await tester.pump(_settle + const Duration(milliseconds: 10));
      env.engines.single.firstFrame.complete();
      await tester.pump();
      expect(host.isPlaying('a'), isTrue);

      host.setPaused(true);
      await tester.pump();
      expect(env.engines.single.disposed, isTrue);
      expect(host.phaseOf('a'), TwitchPreviewPhase.idle);
      expect(env.alive, isEmpty);

      // A paused feed starts nothing, even when it is told what to show.
      host.show('b');
      await tester.pump(_settle * 2);
      expect(env.engines, hasLength(1));

      host.setPaused(false);
      await tester.pump(_settle + const Duration(milliseconds: 10));
      expect(env.engines, hasLength(2));
      expect(env.engines.last.uri, 'https://media.example/b.m3u8');
    });

    testWidgets('a live stream in the mini-player leaves no preview running', (
      WidgetTester tester,
    ) async {
      final VideoLiveMiniPlayerManager miniPlayer =
          VideoLiveMiniPlayerManager.forTesting(
            marks: PlaybackRouteMarks(),
            navigation: ExternalMediaNavigation.forTesting(),
          );
      final PreviewEnv env = PreviewEnv();
      final TwitchInlinePreviewHost host = env.host(miniPlayer: miniPlayer);
      addTearDown(host.dispose);
      host.show('a');
      await tester.pump(_settle + const Duration(milliseconds: 10));
      env.engines.single.firstFrame.complete();
      await tester.pump();
      expect(host.isPlaying('a'), isTrue);

      int notified = 0;
      host.addListener(() => notified++);
      miniPlayer.start(FakeLiveStream().session);
      await tester.pump();
      expect(host.suppressed, isTrue);
      expect(notified, greaterThan(0));
      expect(env.alive, isEmpty);
      host.show('b');
      await tester.pump(_settle * 2);
      expect(env.engines, hasLength(1));

      // A feed that opens meanwhile knows from the start.
      final TwitchInlinePreviewHost later = env.host(miniPlayer: miniPlayer);
      later.show('c');
      await tester.pump(_settle * 2);
      expect(later.suppressed, isTrue);
      expect(env.engines, hasLength(1));
      later.dispose();

      miniPlayer.close();
      await tester.pump();
      await tester.pump(_settle + const Duration(milliseconds: 10));
      expect(host.suppressed, isFalse);
      expect(env.engines, hasLength(2));
      expect(env.engines.last.uri, 'https://media.example/b.m3u8');
    });

    testWidgets('the mute state reaches the playing and the next engine', (
      WidgetTester tester,
    ) async {
      final PreviewEnv env = PreviewEnv();
      final TwitchInlinePreviewHost host = env.host();
      addTearDown(host.dispose);
      expect(host.muted, isTrue);

      host.show('a');
      await tester.pump(_settle + const Duration(milliseconds: 10));
      env.engines.single.firstFrame.complete();
      await tester.pump();

      host.setMuted(false);
      await tester.pump();
      expect(host.muted, isFalse);
      expect(env.engines.single.muted, isFalse);

      host.show('b');
      await tester.pump(_settle + const Duration(milliseconds: 10));
      expect(env.engines.last.muted, isFalse);
    });

    testWidgets('a clip host loops and starts at once', (
      WidgetTester tester,
    ) async {
      final PreviewEnv env = PreviewEnv();
      final TwitchInlinePreviewHost host = env.host(
        settle: Duration.zero,
        loop: true,
      );
      addTearDown(host.dispose);

      host.show('clip');
      await tester.pump();
      expect(env.engines, hasLength(1));
      expect(env.engines.single.loop, isTrue);
    });

    testWidgets('a host without a resolver cannot play and says so', (
      WidgetTester tester,
    ) async {
      final TwitchInlinePreviewHost host = TwitchInlinePreviewHost(
        resolveSource: null,
        engineFactory: () => throw StateError('no engine without a source'),
      );
      addTearDown(host.dispose);
      expect(host.canPlay, isFalse);
      host.show('a');
      await tester.pump(_settle * 2);
      expect(host.phaseOf('a'), TwitchPreviewPhase.idle);
    });

    testWidgets('a resolver that arrives or goes is followed at once', (
      WidgetTester tester,
    ) async {
      final PreviewEnv env = PreviewEnv();
      final TwitchInlinePreviewHost host = TwitchInlinePreviewHost(
        resolveSource: null,
        engineFactory: env.createEngine,
        settle: _settle,
      );
      addTearDown(host.dispose);
      host.show('a');
      await tester.pump(_settle * 2);
      expect(env.engines, isEmpty);

      host.resolveSource = env.resolve;
      await tester.pump(_settle * 2);
      expect(env.resolved, <String>['a']);
      env.engines.single.firstFrame.complete();
      await tester.pump();
      expect(host.isPlaying('a'), isTrue);

      host.resolveSource = null;
      await tester.pump();
      expect(env.alive, isEmpty);
      expect(host.phaseOf('a'), TwitchPreviewPhase.idle);
    });

    testWidgets('disposing mid-session releases the player and stays quiet', (
      WidgetTester tester,
    ) async {
      final PreviewEnv env = PreviewEnv();
      final TwitchInlinePreviewHost host = env.host();
      int notified = 0;
      host.addListener(() => notified++);

      host.show('a');
      await tester.pump(_settle + const Duration(milliseconds: 10));
      final FakePreviewEngine engine = env.engines.single;
      await tester.pump();
      final int before = notified;

      host.dispose();
      expect(engine.disposed, isTrue);
      engine.firstFrame.complete();
      await tester.pump(_settle);
      expect(notified, before, reason: 'a disposed host never notifies');
    });

    testWidgets('disposing during the settle time leaves no timer behind', (
      WidgetTester tester,
    ) async {
      final PreviewEnv env = PreviewEnv();
      final TwitchInlinePreviewHost host = env.host();
      host.show('a');
      await tester.pump(const Duration(milliseconds: 100));
      host.dispose();
      // The test binding fails the test if a timer is still pending.
      expect(env.resolved, isEmpty);
      expect(env.engines, isEmpty);
    });
  });

  group('TwitchInlineLivePreview', () {
    testWidgets('shows the video over the thumbnail after the first frame', (
      WidgetTester tester,
    ) async {
      final PreviewEnv env = PreviewEnv();
      final TwitchInlinePreviewHost host = env.host();
      addTearDown(host.dispose);

      await tester.pumpWidget(
        MaterialApp(
          home: SizedBox(
            width: 320,
            height: 180,
            child: TwitchInlineLivePreview(
              host: host,
              channel: 'alpha',
              thumbnail: const ColoredBox(
                key: ValueKey<String>('thumb'),
                color: Colors.blue,
              ),
            ),
          ),
        ),
      );
      expect(find.byKey(const ValueKey<String>('thumb')), findsOneWidget);
      expect(find.byKey(kFakeVideoKey), findsNothing);

      host.show('alpha');
      await tester.pump(_settle + const Duration(milliseconds: 10));
      expect(find.byKey(kFakeVideoKey), findsNothing);

      env.engines.single.firstFrame.complete();
      await tester.pump();
      await tester.pump();
      expect(find.byKey(const ValueKey<String>('thumb')), findsOneWidget);
      expect(find.byKey(kFakeVideoKey), findsOneWidget);

      host.show(null);
      await tester.pump();
      await tester.pump();
      expect(find.byKey(kFakeVideoKey), findsNothing);
    });

    testWidgets('another channel on the same host shows only its thumbnail', (
      WidgetTester tester,
    ) async {
      final PreviewEnv env = PreviewEnv();
      final TwitchInlinePreviewHost host = env.host();
      addTearDown(host.dispose);

      await tester.pumpWidget(
        MaterialApp(
          home: Column(
            children: <Widget>[
              for (final String channel in <String>['a', 'b'])
                SizedBox(
                  width: 160,
                  height: 90,
                  child: TwitchInlineLivePreview(
                    host: host,
                    channel: channel,
                    thumbnail: ColoredBox(
                      key: ValueKey<String>('thumb-$channel'),
                      color: Colors.blue,
                    ),
                  ),
                ),
            ],
          ),
        ),
      );
      host.show('b');
      await tester.pump(_settle + const Duration(milliseconds: 10));
      env.engines.single.firstFrame.complete();
      await tester.pump();
      await tester.pump();
      expect(find.byKey(kFakeVideoKey), findsOneWidget);
      expect(
        find.descendant(
          of: find.byType(TwitchInlineLivePreview).first,
          matching: find.byKey(kFakeVideoKey),
        ),
        findsNothing,
      );
    });
  });

  group('source picking', () {
    test('a live preview prefers the best variant up to 480p', () {
      final ResolvedPlaybackSource source = previewSource(
        'https://media.example/master.m3u8',
        variants: <Map<String, Object?>>[
          previewVariant(1080),
          previewVariant(720),
          previewVariant(480),
          previewVariant(360),
          previewVariant(
            0,
            audioOnly: true,
            uri: 'https://media.example/audio.m3u8',
          ),
        ],
      );
      expect(
        pickTwitchInlinePreviewUri(source),
        'https://media.example/480.m3u8',
      );
    });

    test('it falls back to the lowest video variant, then to the master', () {
      expect(
        pickTwitchInlinePreviewUri(
          previewSource(
            'https://media.example/master.m3u8',
            variants: <Map<String, Object?>>[
              previewVariant(1080),
              previewVariant(720),
            ],
          ),
        ),
        'https://media.example/720.m3u8',
      );
      expect(
        pickTwitchInlinePreviewUri(
          previewSource('https://media.example/m.m3u8'),
        ),
        'https://media.example/m.m3u8',
      );
    });

    test('an insecure variant is never picked', () {
      expect(
        pickTwitchInlinePreviewUri(
          previewSource(
            'https://media.example/master.m3u8',
            variants: <Map<String, Object?>>[
              previewVariant(480, uri: 'http://media.example/480.m3u8'),
            ],
          ),
        ),
        'https://media.example/master.m3u8',
      );
    });

    test('a clip plays the file it resolved', () {
      expect(
        pickTwitchClipUri(previewSource('https://clips.example/file.mp4')),
        'https://clips.example/file.mp4',
      );
    });
  });
}
