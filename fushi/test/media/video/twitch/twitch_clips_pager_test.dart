import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:fushi/src/media/video/twitch/twitch_clips_pager.dart';
import 'package:fushi/src/media/video/twitch/twitch_inline_preview.dart';
import 'package:fushi/src/media/video/twitch/twitch_strings.dart';
import 'package:fushi/src/media/video/twitch/twitch_theme.dart';
import 'package:fushi/src/media/video/video_live_mini_player.dart';
import 'package:fushi/src/utils/components/glass/fushi_glass_buttons.dart';
import 'package:fushi_twitch/fushi_twitch.dart';
import 'package:material_ui/material_ui.dart';

import '../fake_live_stream.dart';
import 'twitch_preview_fakes.dart';

const Duration _settle = Duration(milliseconds: 100);
const ValueKey<String> _pagerKey = ValueKey<String>('twitch-clips-pager');

TwitchClip _clip(
  String id, {
  String gameId = '1',
  String broadcasterId = '5',
  String broadcaster = 'Streamer',
  int views = 3400,
}) => TwitchClip.fromJson(<String, Object?>{
  'id': id,
  'url': 'https://clips.twitch.tv/$id',
  'embedUrl': 'https://clips.twitch.tv/embed?clip=$id',
  'broadcasterId': broadcasterId,
  'broadcasterName': broadcaster,
  'gameId': gameId,
  'title': 'Title $id',
  'viewCount': views,
});

TwitchCategory _category(String id, String name) =>
    TwitchCategory.fromJson(<String, Object?>{'id': id, 'name': name});

Future<TwitchPage<TwitchCategory>> _twoCategories() async =>
    TwitchPage<TwitchCategory>(<TwitchCategory>[
      _category('1', 'Travel'),
      _category('2', 'Music'),
    ], null);

Future<TwitchPage<TwitchCategory>> _oneCategory() async =>
    TwitchPage<TwitchCategory>(<TwitchCategory>[
      _category('1', 'Travel'),
    ], null);

Future<TwitchPage<TwitchClip>> _clipsPage(
  List<TwitchClip> clips, [
  String? cursor,
]) async => TwitchPage<TwitchClip>(clips, cursor);

/// Every game answers with the same two clips.
Future<TwitchPage<TwitchClip>> _twoClips(
  String gameId,
  String? cursor,
  TwitchClipsWindow window,
) => _clipsPage(<TwitchClip>[_clip('ClipA'), _clip('ClipB')]);

Widget _embedStub(BuildContext context, Uri uri, bool muted) => Text(
  'embed ${uri.queryParameters['clip']} muted=$muted',
  key: const ValueKey<String>('fake-embed'),
);

void _phone(WidgetTester tester) {
  tester.view.physicalSize = const Size(400, 900);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
}

/// A pager in a dark app. Clip files resolve through [env] (or [resolve]);
/// without either, or with [native] off, every clip plays in the embed stub.
Widget _pager({
  required TwitchClipsFetcher clips,
  Future<TwitchPage<TwitchCategory>> Function()? categories,
  Future<List<TwitchUser>> Function(List<String> ids)? fetchUsers,
  Future<List<TwitchStream>> Function(List<String> userIds)? fetchLiveStreams,
  PreviewEnv? env,
  TwitchInlineSourceResolver? resolve,
  ValueChanged<String>? onOpenChannel,
  ValueChanged<TwitchClip>? onExpandClip,
  bool active = true,
  bool native = true,
  Duration settle = _settle,
}) => MaterialApp(
  theme: ThemeData.dark(),
  home: Scaffold(
    body: TwitchThemeScope(
      child: TwitchClipsPager(
        key: const ValueKey<String>('pager'),
        active: active,
        categories: categories ?? _twoCategories,
        clips: clips,
        fetchUsers: fetchUsers,
        fetchLiveStreams: fetchLiveStreams,
        resolveClipMedia: native ? resolve ?? env?.resolve : null,
        previewEngineFactory: env?.createEngine,
        embedBuilder: _embedStub,
        onOpenChannel: onOpenChannel,
        onExpandClip: onExpandClip,
        topChrome: const Text('feed tabs'),
        settle: settle,
      ),
    ),
  ),
);

/// The clip whose slide is the only one on screen, or null while the pager
/// is between two pages.
String? _currentClip(WidgetTester tester) {
  const String prefix = 'twitch-clip-slide-';
  final List<Element> slides = find
      .byWidgetPredicate(
        (Widget w) =>
            w.key is ValueKey<String> &&
            (w.key! as ValueKey<String>).value.startsWith(prefix),
      )
      .evaluate()
      .toList();
  if (slides.length != 1) return null;
  return (slides.single.widget.key! as ValueKey<String>).value.substring(
    prefix.length,
  );
}

/// Swipes to the next clip and waits for it to settle.
Future<void> _swipeUp(WidgetTester tester) async {
  await tester.drag(find.byKey(_pagerKey), const Offset(0, -600));
  await tester.pumpAndSettle();
  await tester.pump(_settle + const Duration(milliseconds: 20));
}

/// Lets the first frame of the newest engine appear.
Future<void> _showFirstFrame(WidgetTester tester, PreviewEnv env) async {
  env.engines.last.firstFrame.complete();
  await tester.pump();
  await tester.pump();
}

void main() {
  group('playback', () {
    testWidgets('the first clip plays muted and looped in the native player', (
      WidgetTester tester,
    ) async {
      _phone(tester);
      final PreviewEnv env = PreviewEnv();
      await tester.pumpWidget(
        _pager(env: env, categories: _oneCategory, clips: _twoClips),
      );
      await tester.pumpAndSettle();

      expect(env.resolved, <String>['ClipA']);
      expect(env.engines, hasLength(1));
      expect(env.engines.single.uri, 'https://media.example/ClipA.m3u8');
      expect(env.engines.single.muted, isTrue);
      expect(env.engines.single.loop, isTrue);
      expect(find.byKey(kFakeVideoKey), findsNothing, reason: 'no frame yet');

      await _showFirstFrame(tester, env);
      expect(find.byKey(kFakeVideoKey), findsOneWidget);
      expect(_currentClip(tester), 'ClipA');
    });

    testWidgets('swiping stops the clip at once and the next one plays', (
      WidgetTester tester,
    ) async {
      _phone(tester);
      final PreviewEnv env = PreviewEnv();
      await tester.pumpWidget(
        _pager(env: env, categories: _oneCategory, clips: _twoClips),
      );
      await tester.pumpAndSettle();
      await _showFirstFrame(tester, env);
      expect(env.alive, hasLength(1));

      // Half way through the swipe, before the finger is lifted: the drag
      // slop first, as a finger does, then more than half a page.
      final TestGesture gesture = await tester.startGesture(
        tester.getCenter(find.byKey(_pagerKey)),
      );
      await gesture.moveBy(const Offset(0, -20));
      await tester.pump();
      await gesture.moveBy(const Offset(0, -600));
      await tester.pump();
      expect(env.alive, isEmpty, reason: 'the old clip stops at once');
      expect(find.byKey(kFakeVideoKey), findsNothing);
      await gesture.up();
      await tester.pumpAndSettle();
      await tester.pump(_settle + const Duration(milliseconds: 20));

      expect(_currentClip(tester), 'ClipB');
      expect(env.resolved, <String>['ClipA', 'ClipB']);
      expect(env.engines, hasLength(2));
      expect(env.engines.first.disposed, isTrue);
      expect(env.alive, hasLength(1), reason: 'one native player at a time');
    });

    testWidgets('a page that is only passed through never starts a player', (
      WidgetTester tester,
    ) async {
      _phone(tester);
      final PreviewEnv env = PreviewEnv();
      const Duration settle = Duration(seconds: 5);
      await tester.pumpWidget(
        _pager(
          env: env,
          settle: settle,
          categories: _oneCategory,
          clips: (String gameId, String? cursor, TwitchClipsWindow window) =>
              _clipsPage(<TwitchClip>[
                _clip('ClipA'),
                _clip('ClipB'),
                _clip('ClipC'),
              ]),
        ),
      );
      await tester.pumpAndSettle();

      // Two swipes before the first page has stayed put for the settle time.
      await tester.drag(find.byKey(_pagerKey), const Offset(0, -600));
      await tester.pumpAndSettle();
      await tester.drag(find.byKey(_pagerKey), const Offset(0, -600));
      await tester.pumpAndSettle();
      expect(env.alive, isEmpty, reason: 'nothing plays while it is moving');
      await tester.pump(settle + const Duration(milliseconds: 100));

      expect(_currentClip(tester), 'ClipC');
      expect(env.resolved, <String>['ClipA', 'ClipC']);
      expect(env.alive, hasLength(1));
    });

    testWidgets('the mute button reaches the playing clip and the next one', (
      WidgetTester tester,
    ) async {
      _phone(tester);
      final PreviewEnv env = PreviewEnv();
      await tester.pumpWidget(
        _pager(env: env, categories: _oneCategory, clips: _twoClips),
      );
      await tester.pumpAndSettle();
      await _showFirstFrame(tester, env);
      expect(env.engines.single.muted, isTrue);

      await tester.tap(
        find.byKey(const ValueKey<String>('twitch-clip-mute-ClipA')),
      );
      await tester.pump();
      expect(env.engines.single.muted, isFalse);

      await _swipeUp(tester);
      expect(env.engines, hasLength(2));
      expect(
        env.engines.last.muted,
        isFalse,
        reason: 'the choice applies to every clip',
      );

      await tester.tap(
        find.byKey(const ValueKey<String>('twitch-clip-mute-ClipB')),
      );
      await tester.pump();
      expect(env.engines.last.muted, isTrue);
    });

    testWidgets('without a clip file the embed plays and follows the mute', (
      WidgetTester tester,
    ) async {
      _phone(tester);
      await tester.pumpWidget(
        _pager(categories: _oneCategory, clips: _twoClips),
      );
      await tester.pumpAndSettle();
      expect(find.text('embed ClipA muted=true'), findsOneWidget);
      expect(find.textContaining('embed ClipB'), findsNothing);

      await tester.tap(
        find.byKey(const ValueKey<String>('twitch-clip-mute-ClipA')),
      );
      await tester.pump();
      expect(find.text('embed ClipA muted=false'), findsOneWidget);

      await _swipeUp(tester);
      expect(find.text('embed ClipB muted=false'), findsOneWidget);
      expect(find.textContaining('embed ClipA'), findsNothing);
    });

    testWidgets('clips are still pictures while a live stream plays on', (
      WidgetTester tester,
    ) async {
      _phone(tester);
      final VideoLiveMiniPlayerManager miniPlayer =
          VideoLiveMiniPlayerManager.instance;
      miniPlayer.start(FakeLiveStream().session);
      await tester.pumpWidget(
        _pager(categories: _oneCategory, clips: _twoClips),
      );
      await tester.pumpAndSettle();
      expect(_currentClip(tester), 'ClipA');
      expect(find.textContaining('embed Clip'), findsNothing);

      miniPlayer.close();
      await tester.pumpAndSettle();
      expect(find.text('embed ClipA muted=true'), findsOneWidget);
    });

    testWidgets('the shown clip follows a resolver that arrives or goes', (
      WidgetTester tester,
    ) async {
      _phone(tester);
      final PreviewEnv env = PreviewEnv();
      Widget pager({required bool native}) => _pager(
        env: env,
        native: native,
        categories: _oneCategory,
        clips: _twoClips,
      );
      await tester.pumpWidget(pager(native: false));
      await tester.pumpAndSettle();
      expect(find.text('embed ClipA muted=true'), findsOneWidget);
      expect(env.engines, isEmpty);

      await tester.pumpWidget(pager(native: true));
      await tester.pumpAndSettle();
      expect(env.resolved, <String>['ClipA']);
      expect(find.textContaining('embed Clip'), findsNothing);
      await _showFirstFrame(tester, env);
      expect(find.byKey(kFakeVideoKey), findsOneWidget);

      await tester.pumpWidget(pager(native: false));
      await tester.pumpAndSettle();
      expect(env.alive, isEmpty);
      expect(find.text('embed ClipA muted=true'), findsOneWidget);
    });

    testWidgets('a clip file that cannot be resolved plays in the embed', (
      WidgetTester tester,
    ) async {
      _phone(tester);
      final PreviewEnv env = PreviewEnv();
      await tester.pumpWidget(
        _pager(
          env: env,
          resolve: (String key) async => null,
          categories: _oneCategory,
          clips: _twoClips,
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('embed ClipA muted=true'), findsOneWidget);
      expect(env.engines, isEmpty);
      expect(find.byKey(kFakeVideoKey), findsNothing);
    });

    testWidgets('a pager that is not visible plays nothing and resumes', (
      WidgetTester tester,
    ) async {
      _phone(tester);
      final PreviewEnv env = PreviewEnv();
      Widget build({required bool active}) => _pager(
        env: env,
        active: active,
        categories: _oneCategory,
        clips: _twoClips,
      );
      await tester.pumpWidget(build(active: true));
      await tester.pumpAndSettle();
      await _showFirstFrame(tester, env);
      expect(find.byKey(kFakeVideoKey), findsOneWidget);

      await tester.pumpWidget(build(active: false));
      await tester.pump();
      await tester.pump();
      expect(env.alive, isEmpty, reason: 'another tab releases the player');
      expect(find.byKey(kFakeVideoKey), findsNothing);

      await tester.pumpWidget(build(active: true));
      await tester.pump();
      await tester.pump();
      expect(env.engines, hasLength(2));
      expect(env.alive, hasLength(1));
      expect(env.resolved, <String>['ClipA', 'ClipA']);
    });

    testWidgets('an open sheet pauses the clip until it closes', (
      WidgetTester tester,
    ) async {
      _phone(tester);
      final PreviewEnv env = PreviewEnv();
      final List<String> opened = <String>[];
      await tester.pumpWidget(
        _pager(
          env: env,
          categories: _oneCategory,
          clips: _twoClips,
          onOpenChannel: opened.add,
        ),
      );
      await tester.pumpAndSettle();
      await _showFirstFrame(tester, env);
      expect(env.alive, hasLength(1));

      await tester.tap(
        find.byKey(const ValueKey<String>('twitch-clip-more-ClipA')),
      );
      await tester.pumpAndSettle();
      expect(
        find.byKey(const ValueKey<String>('twitch-clip-menu-share')),
        findsOneWidget,
      );
      expect(env.alive, isEmpty, reason: 'nothing plays behind the sheet');

      await tester.tap(
        find.byKey(const ValueKey<String>('twitch-clip-menu-channel')),
      );
      await tester.pumpAndSettle();
      expect(opened, <String>['streamer']);
      expect(
        find.byKey(const ValueKey<String>('twitch-clip-menu-share')),
        findsNothing,
      );
      expect(env.engines, hasLength(2));
      expect(env.alive, hasLength(1), reason: 'the clip plays again');
      expect(env.resolved, <String>['ClipA', 'ClipA']);
    });
  });

  group('slide', () {
    testWidgets('shows the broadcaster, title, category and the rail', (
      WidgetTester tester,
    ) async {
      _phone(tester);
      await tester.pumpWidget(
        _pager(
          categories: _twoCategories,
          fetchUsers: (List<String> ids) async => <TwitchUser>[
            TwitchUser.fromJson(<String, Object?>{
              'id': '5',
              'login': 'streamer',
              'displayName': 'Streamer',
              'broadcasterType': 'partner',
            }),
          ],
          clips: (String gameId, String? cursor, TwitchClipsWindow window) =>
              gameId == '1'
              ? _clipsPage(<TwitchClip>[_clip('ClipA', views: 3400)])
              : _clipsPage(const <TwitchClip>[]),
        ),
      );
      await tester.pumpAndSettle();

      final Finder slide = find.byKey(
        const ValueKey<String>('twitch-clip-slide-ClipA'),
      );
      expect(slide, findsOneWidget);
      expect(find.text('feed tabs'), findsOneWidget);
      expect(
        find.byKey(const ValueKey<String>('twitch-category-chip-all')),
        findsOneWidget,
      );
      expect(find.text('Streamer'), findsOneWidget);
      expect(find.text('Title ClipA'), findsOneWidget);
      expect(
        find.descendant(of: slide, matching: find.text('Travel')),
        findsOneWidget,
        reason: 'the category pill of the clip',
      );
      expect(find.text('3.4K'), findsOneWidget);
      expect(find.byType(TwitchVerifiedBadge), findsOneWidget);
      for (final String action in <String>[
        'avatar',
        'views',
        'share',
        'mute',
        'expand',
        'more',
      ]) {
        expect(
          find.byKey(ValueKey<String>('twitch-clip-$action-ClipA')),
          findsOneWidget,
          reason: action,
        );
      }
      // The clip is a 16:9 frame as wide as the pager.
      final Rect frame = tester.getRect(
        find.descendant(of: slide, matching: find.byType(AspectRatio)).first,
      );
      expect(frame.width, 400);
      expect(frame.width / frame.height, closeTo(16 / 9, 0.01));
    });

    testWidgets('a live broadcaster shows the LIVE badge and its viewers', (
      WidgetTester tester,
    ) async {
      _phone(tester);
      final List<List<String>> asked = <List<String>>[];
      await tester.pumpWidget(
        _pager(
          categories: _oneCategory,
          clips: _twoClips,
          fetchLiveStreams: (List<String> ids) async {
            asked.add(ids);
            return <TwitchStream>[
              TwitchStream.fromJson(<String, Object?>{
                'userId': '5',
                'userLogin': 'streamer',
                'viewerCount': 12500,
              }),
            ];
          },
        ),
      );
      await tester.pumpAndSettle();

      expect(asked.single, <String>['5']);
      expect(find.text('LIVE'), findsOneWidget);
      final Finder viewers = find.byKey(
        const ValueKey<String>('twitch-clip-live-viewers'),
      );
      expect(tester.widget<Text>(viewers).data, '12.5K');
    });

    testWidgets('an offline broadcaster has a plain avatar', (
      WidgetTester tester,
    ) async {
      _phone(tester);
      await tester.pumpWidget(
        _pager(
          categories: _oneCategory,
          clips: _twoClips,
          fetchLiveStreams: (List<String> ids) async => const <TwitchStream>[],
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('LIVE'), findsNothing);
      expect(
        find.byKey(const ValueKey<String>('twitch-clip-live-viewers')),
        findsNothing,
      );
    });

    testWidgets('a failing live lookup leaves the clips as they are', (
      WidgetTester tester,
    ) async {
      _phone(tester);
      await tester.pumpWidget(
        _pager(
          categories: _oneCategory,
          clips: _twoClips,
          fetchUsers: (List<String> ids) async =>
              throw const TwitchException('network'),
          fetchLiveStreams: (List<String> ids) async =>
              throw const TwitchException('network'),
        ),
      );
      await tester.pumpAndSettle();
      expect(_currentClip(tester), 'ClipA');
      expect(find.text('LIVE'), findsNothing);
    });

    testWidgets('views are a read-out, expand and the channel call back', (
      WidgetTester tester,
    ) async {
      _phone(tester);
      final List<String> events = <String>[];
      await tester.pumpWidget(
        _pager(
          categories: _oneCategory,
          clips: _twoClips,
          onOpenChannel: (String login) => events.add('channel:$login'),
          onExpandClip: (TwitchClip clip) => events.add('expand:${clip.id}'),
        ),
      );
      await tester.pumpAndSettle();

      final Finder views = find.byKey(
        const ValueKey<String>('twitch-clip-views-ClipA'),
      );
      expect(
        find.descendant(of: views, matching: find.byType(FushiPlainButton)),
        findsNothing,
        reason: 'a read-out has nothing to press',
      );
      await tester.tap(views, warnIfMissed: false);
      await tester.pump();
      expect(events, isEmpty);

      await tester.tap(
        find.byKey(const ValueKey<String>('twitch-clip-expand-ClipA')),
      );
      await tester.pump();
      await tester.tap(
        find.byKey(const ValueKey<String>('twitch-clip-channel-ClipA')),
      );
      await tester.pump();
      await tester.tap(
        find.byKey(const ValueKey<String>('twitch-clip-avatar-ClipA')),
      );
      await tester.pump();
      expect(events, <String>[
        'expand:ClipA',
        'channel:streamer',
        'channel:streamer',
      ]);
    });
  });

  group('feed', () {
    testWidgets('All interleaves the top categories and drops duplicates', (
      WidgetTester tester,
    ) async {
      _phone(tester);
      final List<String> calls = <String>[];
      await tester.pumpWidget(
        _pager(
          categories: () async => TwitchPage<TwitchCategory>(<TwitchCategory>[
            _category('1', 'Travel'),
            _category('2', 'Music'),
            _category('3', 'Art'),
          ], null),
          clips:
              (String gameId, String? cursor, TwitchClipsWindow window) async {
                calls.add('$gameId:${cursor ?? '-'}:${window.name}');
                return switch (gameId) {
                  '1' => TwitchPage<TwitchClip>(<TwitchClip>[
                    _clip('A1', gameId: '1'),
                    _clip('A2', gameId: '1'),
                  ], null),
                  '2' => TwitchPage<TwitchClip>(<TwitchClip>[
                    _clip('B1', gameId: '2'),
                    _clip('A1', gameId: '2'),
                    _clip('B2', gameId: '2'),
                  ], null),
                  _ => TwitchPage<TwitchClip>(<TwitchClip>[
                    _clip('C1', gameId: '3'),
                  ], null),
                };
              },
        ),
      );
      await tester.pumpAndSettle();
      expect(calls, <String>['1:-:day', '2:-:day', '3:-:day']);

      final List<String?> order = <String?>[_currentClip(tester)];
      for (int i = 0; i < 4; i++) {
        await _swipeUp(tester);
        order.add(_currentClip(tester));
      }
      expect(order, <String?>['A1', 'B1', 'C1', 'A2', 'B2']);
      expect(calls, hasLength(3), reason: 'every source had said it was done');
    });

    testWidgets('a quiet window widens to the next one', (
      WidgetTester tester,
    ) async {
      _phone(tester);
      final List<String> calls = <String>[];
      await tester.pumpWidget(
        _pager(
          categories: _oneCategory,
          clips:
              (String gameId, String? cursor, TwitchClipsWindow window) async {
                calls.add(window.name);
                return window == TwitchClipsWindow.day
                    ? const TwitchPage<TwitchClip>(<TwitchClip>[], null)
                    : TwitchPage<TwitchClip>(<TwitchClip>[
                        _clip('ClipA'),
                      ], null);
              },
        ),
      );
      await tester.pumpAndSettle();
      expect(calls, <String>['day', 'week']);
      expect(_currentClip(tester), 'ClipA');
    });

    testWidgets('the next page is requested near the end, once', (
      WidgetTester tester,
    ) async {
      _phone(tester);
      final List<String> calls = <String>[];
      await tester.pumpWidget(
        _pager(
          categories: _oneCategory,
          clips:
              (String gameId, String? cursor, TwitchClipsWindow window) async {
                calls.add('$gameId:${cursor ?? '-'}:${window.name}');
                return cursor == null
                    ? TwitchPage<TwitchClip>(<TwitchClip>[
                        _clip('A1'),
                        _clip('A2'),
                        _clip('A3'),
                      ], 'next')
                    : TwitchPage<TwitchClip>(<TwitchClip>[_clip('A4')], null);
              },
        ),
      );
      await tester.pumpAndSettle();
      expect(calls, <String>['1:-:day'], reason: 'nothing is asked early');

      await _swipeUp(tester);
      expect(calls, <String>['1:-:day', '1:next:day']);
      await _swipeUp(tester);
      await _swipeUp(tester);
      expect(_currentClip(tester), 'A4');
      expect(calls, hasLength(2), reason: 'the last page is the end');
    });

    testWidgets('choosing a category discards the old results', (
      WidgetTester tester,
    ) async {
      _phone(tester);
      final List<String> calls = <String>[];
      final Completer<TwitchPage<TwitchClip>> slow =
          Completer<TwitchPage<TwitchClip>>();
      await tester.pumpWidget(
        _pager(
          clips: (String gameId, String? cursor, TwitchClipsWindow window) {
            calls.add('$gameId:${window.name}');
            if (window == TwitchClipsWindow.day) return slow.future;
            return _clipsPage(<TwitchClip>[_clip('M1', gameId: '2')]);
          },
        ),
      );
      await tester.pump();
      await tester.pump();
      expect(calls, <String>['1:day', '2:day']);

      await tester.tap(
        find.byKey(const ValueKey<String>('twitch-category-chip-2')),
      );
      await tester.pumpAndSettle();
      expect(calls, <String>['1:day', '2:day', '2:week']);
      expect(_currentClip(tester), 'M1');

      // The earlier request answers late and is ignored.
      slow.complete(TwitchPage<TwitchClip>(<TwitchClip>[_clip('OLD')], null));
      await tester.pumpAndSettle();
      expect(_currentClip(tester), 'M1');
      expect(find.text('Title OLD'), findsNothing);

      await tester.tap(
        find.byKey(const ValueKey<String>('twitch-category-chip-all')),
      );
      await tester.pump();
      await tester.pump();
      expect(calls.skip(3), <String>['1:day', '2:day']);
    });

    testWidgets('a failing category list can be retried', (
      WidgetTester tester,
    ) async {
      _phone(tester);
      int calls = 0;
      await tester.pumpWidget(
        _pager(
          clips: _twoClips,
          categories: () async {
            calls++;
            if (calls == 1) throw const TwitchException('network');
            return _oneCategory();
          },
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text(TwitchText.errorFor('network')), findsOneWidget);

      await tester.tap(
        find.byKey(const ValueKey<String>('twitch-clips-retry')),
      );
      await tester.pumpAndSettle();
      expect(calls, 2);
      expect(find.text(TwitchText.errorFor('network')), findsNothing);
      expect(_currentClip(tester), 'ClipA');
    });

    testWidgets('failing clips say so and can be retried', (
      WidgetTester tester,
    ) async {
      _phone(tester);
      int calls = 0;
      await tester.pumpWidget(
        _pager(
          categories: _oneCategory,
          clips:
              (String gameId, String? cursor, TwitchClipsWindow window) async {
                calls++;
                if (calls == 1) throw const TwitchException('timeout');
                return TwitchPage<TwitchClip>(<TwitchClip>[
                  _clip('ClipA'),
                ], null);
              },
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text(TwitchText.errorFor('timeout')), findsOneWidget);

      await tester.tap(
        find.byKey(const ValueKey<String>('twitch-clips-retry')),
      );
      await tester.pumpAndSettle();
      expect(calls, 2);
      expect(_currentClip(tester), 'ClipA');
    });

    testWidgets('no clips at all says so', (WidgetTester tester) async {
      _phone(tester);
      await tester.pumpWidget(
        _pager(
          categories: _oneCategory,
          clips: (String gameId, String? cursor, TwitchClipsWindow window) =>
              _clipsPage(const <TwitchClip>[]),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text(TwitchText.clipsEmpty), findsOneWidget);
      expect(
        find.byKey(const ValueKey<String>('twitch-clips-retry')),
        findsNothing,
      );
    });
  });
}
