import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:fushi/src/media/video/twitch/twitch_live_cards.dart';
import 'package:fushi/src/media/video/twitch/twitch_live_tab.dart';
import 'package:fushi/src/media/video/twitch/twitch_strings.dart';
import 'package:fushi/src/media/video/twitch/twitch_theme.dart';
import 'package:fushi_twitch/fushi_twitch.dart';
import 'package:material_ui/material_ui.dart';

import 'twitch_preview_fakes.dart';

const Duration _settle = Duration(milliseconds: 100);

TwitchStream _stream(
  int i, {
  int viewers = 1200,
  String language = 'en',
  List<String> tags = const <String>[],
  bool mature = false,
}) => TwitchStream.fromJson(<String, Object?>{
  'id': 's$i',
  'userId': '$i',
  'userLogin': 'chan$i',
  'userName': 'Chan $i',
  'title': 'Title $i',
  'gameName': 'Game',
  'language': language,
  'viewerCount': viewers,
  'tags': tags,
  'isMature': mature,
});

TwitchFollowedCarouselItem _followedLive() =>
    TwitchFollowedCarouselItem.fromJson(<String, dynamic>{
      'user': <String, Object?>{
        'id': '10',
        'login': 'livefriend',
        'displayName': 'LiveFriend',
      },
      'channel': <String, Object?>{
        'broadcasterId': '10',
        'broadcasterLogin': 'livefriend',
        'broadcasterName': 'LiveFriend',
        'title': 'Playing now',
      },
      'stream': <String, Object?>{
        'id': 'x10',
        'userId': '10',
        'userLogin': 'livefriend',
        'userName': 'LiveFriend',
        'title': 'Playing now',
        'viewerCount': 4500,
      },
    });

TwitchFollowedCarouselItem _followedOffline() =>
    TwitchFollowedCarouselItem.fromJson(<String, dynamic>{
      'user': <String, Object?>{
        'id': '11',
        'login': 'sleeper',
        'displayName': 'Sleeper',
      },
      'channel': <String, Object?>{
        'broadcasterId': '11',
        'broadcasterLogin': 'sleeper',
        'broadcasterName': 'Sleeper',
        'title': 'Last stream',
      },
      'lastStream': <String, Object?>{
        'startedAt': '2026-12-21T10:00:00Z',
        'durationSeconds': 14400,
      },
    });

final DateTime _now = DateTime.utc(2026, 12, 22, 12);

void _phone(WidgetTester tester) {
  tester.view.physicalSize = const Size(400, 900);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
}

Widget _app(Widget child) => MaterialApp(
  theme: ThemeData.dark(),
  home: Scaffold(body: TwitchThemeScope(child: child)),
);

Widget _view({
  Key? key,
  required Future<TwitchPage<TwitchStream>> Function(String? cursor)
  fetchStreams,
  Future<TwitchPage<TwitchCategory>> Function()? fetchCategories,
  Future<List<TwitchUser>> Function(List<String> ids)? fetchUsers,
  Future<List<TwitchChannel>> Function(List<String> ids)? fetchChannels,
  Future<List<TwitchFollowedCarouselItem>> Function()? fetchFollowedCarousel,
  TwitchCategory? selectedCategory,
  ValueChanged<TwitchCategory?>? onCategoryChanged,
  void Function(TwitchStream stream, TwitchUser? user)? onPlay,
  ValueChanged<String>? onProfile,
  PreviewEnv? env,
  bool active = true,
}) => TwitchLiveDiscoveryView(
  key: key,
  active: active,
  fetchStreams: fetchStreams,
  fetchCategories:
      fetchCategories ??
      () async => TwitchPage<TwitchCategory>(<TwitchCategory>[
        TwitchCategory.fromJson(<String, Object?>{'id': '1', 'name': 'Travel'}),
        TwitchCategory.fromJson(<String, Object?>{'id': '2', 'name': 'Music'}),
      ], null),
  fetchUsers: fetchUsers ?? (List<String> ids) async => const <TwitchUser>[],
  fetchChannels: fetchChannels,
  fetchFollowedCarousel: fetchFollowedCarousel,
  selectedCategory: selectedCategory,
  onCategoryChanged: onCategoryChanged ?? (TwitchCategory? _) {},
  onPlay: onPlay ?? (TwitchStream stream, TwitchUser? user) {},
  onProfile: onProfile ?? (String login) {},
  resolvePreview: env?.resolve,
  previewEngineFactory: env?.createEngine,
  previewSettle: _settle,
  clock: () => _now,
);

Future<TwitchPage<TwitchStream>> _page(
  List<TwitchStream> streams, [
  String? cursor,
]) async => TwitchPage<TwitchStream>(streams, cursor);

/// The login of the card whose media is mostly on screen and nearest the
/// middle of the view, worked out from what is on screen.
String? _nearestMiddle(WidgetTester tester) {
  const String prefix = 'twitch-live-media-';
  final Finder media = find.byWidgetPredicate(
    (Widget w) =>
        w.key is ValueKey<String> &&
        (w.key! as ValueKey<String>).value.startsWith(prefix),
  );
  final Rect view = tester.getRect(find.byType(TwitchLiveDiscoveryView));
  String? best;
  double bestDistance = double.infinity;
  for (int i = 0; i < media.evaluate().length; i++) {
    final Rect rect = tester.getRect(media.at(i));
    final Rect shown = rect.intersect(view);
    if (shown.isEmpty || shown.height < rect.height * 0.55) continue;
    final double distance = (rect.center.dy - view.center.dy).abs();
    if (distance < bestDistance) {
      bestDistance = distance;
      best = (media.at(i).evaluate().single.widget.key! as ValueKey<String>)
          .value
          .substring(prefix.length);
    }
  }
  return best;
}

/// Pulls the feed down and lets go. The indicator then runs until the refresh
/// is over, so a refresh that is held open must not be settled.
Future<void> _pull(WidgetTester tester) async {
  await tester.fling(find.byType(CustomScrollView), const Offset(0, 400), 1000);
  for (int i = 0; i < 4; i++) {
    await tester.pump(const Duration(milliseconds: 400));
  }
}

final Finder _spinner = find.byType(RefreshProgressIndicator);

Finder _chip(String id) =>
    find.byKey(ValueKey<String>('twitch-category-chip-$id'));

final Finder _refreshRetry = find.byKey(
  const ValueKey<String>('twitch-live-refresh-retry'),
);

void main() {
  group('helpers', () {
    test('"streamed ago" uses the largest whole unit and hides odd times', () {
      expect(twitchStreamedAgo(null, _now), '');
      expect(
        twitchStreamedAgo(_now.subtract(const Duration(seconds: 20)), _now),
        'Streamed 1m ago',
      );
      expect(
        twitchStreamedAgo(_now.subtract(const Duration(minutes: 5)), _now),
        'Streamed 5m ago',
      );
      expect(
        twitchStreamedAgo(_now.subtract(const Duration(hours: 22)), _now),
        'Streamed 22h ago',
      );
      expect(
        twitchStreamedAgo(_now.subtract(const Duration(days: 3)), _now),
        'Streamed 3d ago',
      );
      expect(
        twitchStreamedAgo(_now.subtract(const Duration(days: 45)), _now),
        'Streamed 1mo ago',
      );
      expect(
        twitchStreamedAgo(_now.subtract(const Duration(days: 900)), _now),
        'Streamed 12mo ago',
      );
      expect(twitchStreamedAgo(_now.add(const Duration(hours: 1)), _now), '');
    });

    test('pills put disclosures first and never repeat a label', () {
      final List<TwitchStreamPill> pills = twitchStreamPills(
        stream: TwitchStream.fromJson(<String, Object?>{
          'gameName': 'Travel',
          'language': 'fr',
          'tags': <String>['Paris', 'French', 'travel'],
          'isMature': true,
        }),
        channel: TwitchChannel.fromJson(<String, Object?>{
          'isBrandedContent': true,
        }),
      );
      expect(pills.map((TwitchStreamPill p) => p.label), <String>[
        TwitchText.pillPaidPromotion,
        TwitchText.pillCertainAudiences,
        'Travel',
        'French',
        'Paris',
      ]);
      expect(pills.first.info, isTrue);
      expect(pills.skip(1).any((TwitchStreamPill p) => p.info), isFalse);
    });

    test(
      'a channel with a content label is intended for certain audiences',
      () {
        final List<TwitchStreamPill> pills = twitchStreamPills(
          stream: TwitchStream.fromJson(<String, Object?>{'language': 'en'}),
          channel: TwitchChannel.fromJson(<String, Object?>{
            'contentClassificationLabels': <String>['MatureGame'],
          }),
        );
        expect(pills.map((TwitchStreamPill p) => p.label), <String>[
          TwitchText.pillCertainAudiences,
          'English',
        ]);
      },
    );
  });

  group('large live cards', () {
    testWidgets('show each stream with its details and load profiles once', (
      WidgetTester tester,
    ) async {
      _phone(tester);
      final List<List<String>> userCalls = <List<String>>[];
      final List<List<String>> channelCalls = <List<String>>[];
      await tester.pumpWidget(
        _app(
          _view(
            fetchStreams: (String? cursor) => _page(<TwitchStream>[
              _stream(0, tags: <String>['Cozy']),
              _stream(1),
              _stream(2),
            ]),
            fetchUsers: (List<String> ids) async {
              userCalls.add(ids);
              return <TwitchUser>[
                TwitchUser.fromJson(<String, Object?>{
                  'id': '0',
                  'broadcasterType': 'partner',
                }),
              ];
            },
            fetchChannels: (List<String> ids) async {
              channelCalls.add(ids);
              return <TwitchChannel>[
                TwitchChannel.fromJson(<String, Object?>{
                  'broadcasterId': '0',
                  'isBrandedContent': true,
                  'contentClassificationLabels': <String>['MatureGame'],
                }),
              ];
            },
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(userCalls.single, <String>['0', '1', '2']);
      expect(channelCalls.single, <String>['0', '1', '2']);
      expect(
        find.byKey(const ValueKey<String>('twitch-large-live-card-chan0')),
        findsOneWidget,
      );
      expect(find.text('Chan 0'), findsOneWidget);
      expect(find.text('Title 0'), findsOneWidget);
      expect(find.text('1.2K viewers'), findsWidgets);
      expect(find.text(TwitchText.pillPaidPromotion), findsOneWidget);
      expect(find.text(TwitchText.pillCertainAudiences), findsOneWidget);
      expect(find.text('English'), findsWidgets);
      expect(find.text('Cozy'), findsOneWidget);
      expect(find.byType(TwitchVerifiedBadge), findsOneWidget);
      // The media is a 16:9 frame as wide as the view.
      final Rect media = tester.getRect(
        find.byKey(const ValueKey<String>('twitch-live-media-chan0')),
      );
      expect(media.width, 400);
      expect(media.width / media.height, closeTo(16 / 9, 0.01));
    });

    testWidgets('tapping the media plays, the avatar opens the channel', (
      WidgetTester tester,
    ) async {
      _phone(tester);
      final List<String> events = <String>[];
      await tester.pumpWidget(
        _app(
          _view(
            fetchStreams: (String? cursor) => _page(<TwitchStream>[_stream(0)]),
            onPlay: (TwitchStream stream, TwitchUser? user) =>
                events.add('play:${stream.userLogin}'),
            onProfile: (String login) => events.add('profile:$login'),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(
        find.byKey(const ValueKey<String>('twitch-live-media-chan0')),
      );
      await tester.pump();
      await tester.tap(
        find.byKey(const ValueKey<String>('twitch-live-avatar-chan0')),
      );
      await tester.pump();
      expect(events, <String>['play:chan0', 'profile:chan0']);
    });

    testWidgets('the options sheet offers watch and the channel', (
      WidgetTester tester,
    ) async {
      _phone(tester);
      final List<String> events = <String>[];
      await tester.pumpWidget(
        _app(
          _view(
            fetchStreams: (String? cursor) => _page(<TwitchStream>[_stream(0)]),
            onPlay: (TwitchStream stream, TwitchUser? user) =>
                events.add('play:${stream.userLogin}'),
            onProfile: (String login) => events.add('profile:$login'),
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(
        find.byKey(const ValueKey<String>('twitch-live-more-chan0')),
      );
      await tester.pumpAndSettle();
      expect(find.text(TwitchText.menuWatchStream), findsOneWidget);
      expect(find.text(TwitchText.menuGoToChannel('Chan 0')), findsOneWidget);
      expect(find.text(TwitchText.menuShareStream), findsOneWidget);

      await tester.tap(find.text(TwitchText.menuGoToChannel('Chan 0')));
      await tester.pumpAndSettle();
      expect(events, <String>['profile:chan0']);
      expect(find.text(TwitchText.menuWatchStream), findsNothing);
    });
  });

  group('inline previews', () {
    testWidgets('one muted preview plays on the card nearest the middle', (
      WidgetTester tester,
    ) async {
      _phone(tester);
      final PreviewEnv env = PreviewEnv();
      await tester.pumpWidget(
        _app(
          _view(
            env: env,
            fetchStreams: (String? cursor) =>
                _page(<TwitchStream>[for (int i = 0; i < 6; i++) _stream(i)]),
          ),
        ),
      );
      await tester.pumpAndSettle();
      final String? expected = _nearestMiddle(tester);
      expect(expected, isNotNull);

      await tester.pump(_settle + const Duration(milliseconds: 20));
      expect(env.resolved, <String>[expected!]);
      expect(env.engines, hasLength(1));
      expect(env.engines.single.muted, isTrue);
      expect(find.byKey(kFakeVideoKey), findsNothing, reason: 'no frame yet');

      env.engines.single.firstFrame.complete();
      await tester.pump();
      await tester.pump();
      expect(find.byKey(kFakeVideoKey), findsOneWidget);
      expect(
        find.descendant(
          of: find.byKey(ValueKey<String>('twitch-large-live-card-$expected')),
          matching: find.byKey(kFakeVideoKey),
        ),
        findsOneWidget,
      );
    });

    testWidgets('the mute button reaches the playing preview', (
      WidgetTester tester,
    ) async {
      _phone(tester);
      final PreviewEnv env = PreviewEnv();
      await tester.pumpWidget(
        _app(
          _view(
            env: env,
            fetchStreams: (String? cursor) =>
                _page(<TwitchStream>[for (int i = 0; i < 3; i++) _stream(i)]),
          ),
        ),
      );
      await tester.pumpAndSettle();
      final String expected = _nearestMiddle(tester)!;
      await tester.pump(_settle + const Duration(milliseconds: 20));
      env.engines.single.firstFrame.complete();
      await tester.pump();
      expect(env.engines.single.muted, isTrue);

      await tester.tap(
        find.byKey(ValueKey<String>('twitch-live-mute-$expected')),
      );
      await tester.pump();
      expect(env.engines.single.muted, isFalse);
      await tester.tap(
        find.byKey(ValueKey<String>('twitch-live-mute-$expected')),
      );
      await tester.pump();
      expect(env.engines.single.muted, isTrue);
    });

    testWidgets('scrolling moves the preview and never doubles it', (
      WidgetTester tester,
    ) async {
      _phone(tester);
      final PreviewEnv env = PreviewEnv();
      await tester.pumpWidget(
        _app(
          _view(
            env: env,
            fetchStreams: (String? cursor) =>
                _page(<TwitchStream>[for (int i = 0; i < 8; i++) _stream(i)]),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.pump(_settle + const Duration(milliseconds: 20));
      env.engines.single.firstFrame.complete();
      await tester.pump();
      final String first = env.resolved.single;

      await tester.drag(find.byType(CustomScrollView), const Offset(0, -900));
      await tester.pumpAndSettle();
      await tester.pump(_settle + const Duration(milliseconds: 20));
      final String? now = _nearestMiddle(tester);
      expect(now, isNotNull);
      expect(now, isNot(first));
      expect(env.resolved.last, now);
      expect(
        env.alive.length,
        lessThanOrEqualTo(1),
        reason: 'at most one native player at any time',
      );
      expect(env.engines.first.disposed, isTrue);
    });

    testWidgets('a feed that is not visible plays nothing and resumes later', (
      WidgetTester tester,
    ) async {
      _phone(tester);
      final PreviewEnv env = PreviewEnv();
      Widget build({required bool active}) => _app(
        _view(
          key: const ValueKey<String>('live'),
          env: env,
          active: active,
          fetchStreams: (String? cursor) =>
              _page(<TwitchStream>[for (int i = 0; i < 3; i++) _stream(i)]),
        ),
      );
      await tester.pumpWidget(build(active: true));
      await tester.pumpAndSettle();
      await tester.pump(_settle + const Duration(milliseconds: 20));
      env.engines.single.firstFrame.complete();
      await tester.pump();
      await tester.pump();
      expect(find.byKey(kFakeVideoKey), findsOneWidget);

      await tester.pumpWidget(build(active: false));
      await tester.pump();
      await tester.pump();
      expect(env.alive, isEmpty, reason: 'another tab releases the player');
      expect(find.byKey(kFakeVideoKey), findsNothing);

      await tester.pumpWidget(build(active: true));
      await tester.pump();
      await tester.pump(_settle + const Duration(milliseconds: 20));
      expect(env.engines, hasLength(2));
      expect(env.alive, hasLength(1));
    });

    testWidgets('an open sheet pauses the preview until it closes', (
      WidgetTester tester,
    ) async {
      _phone(tester);
      final PreviewEnv env = PreviewEnv();
      await tester.pumpWidget(
        _app(
          _view(
            env: env,
            fetchStreams: (String? cursor) =>
                _page(<TwitchStream>[for (int i = 0; i < 3; i++) _stream(i)]),
          ),
        ),
      );
      await tester.pumpAndSettle();
      final String login = _nearestMiddle(tester)!;
      await tester.pump(_settle + const Duration(milliseconds: 20));
      env.engines.single.firstFrame.complete();
      await tester.pump();
      await tester.pump();
      expect(env.alive, hasLength(1));
      expect(find.byKey(kFakeVideoKey), findsOneWidget);

      await tester.tap(find.byKey(ValueKey<String>('twitch-live-more-$login')));
      await tester.pumpAndSettle();
      expect(find.text(TwitchText.menuWatchStream), findsOneWidget);
      expect(env.alive, isEmpty, reason: 'nothing plays behind the sheet');
      expect(find.byKey(kFakeVideoKey), findsNothing);

      // Choosing the channel closes the sheet; the card plays again with a
      // fresh player once it has settled.
      await tester.tap(
        find.byKey(const ValueKey<String>('twitch-live-menu-channel')),
      );
      await tester.pumpAndSettle();
      expect(find.text(TwitchText.menuWatchStream), findsNothing);
      await tester.pump(_settle + const Duration(milliseconds: 20));
      expect(env.resolved, <String>[login, login]);
      expect(env.engines, hasLength(2));
      expect(env.alive, hasLength(1));
    });

    testWidgets('a stream that cannot play stays a thumbnail', (
      WidgetTester tester,
    ) async {
      _phone(tester);
      final PreviewEnv env = PreviewEnv();
      await tester.pumpWidget(
        _app(
          _view(
            env: env,
            fetchStreams: (String? cursor) =>
                _page(<TwitchStream>[for (int i = 0; i < 3; i++) _stream(i)]),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.pump(_settle + const Duration(milliseconds: 20));
      env.engines.single.firstFrame.completeError(StateError('no frame'));
      await tester.pump();
      await tester.pump();
      expect(find.byKey(kFakeVideoKey), findsNothing);
      expect(env.alive, isEmpty);
      expect(find.byType(TwitchLiveDiscoveryView), findsOneWidget);
    });
  });

  group('followed channels', () {
    testWidgets('live and offline channels are shown as tall cards', (
      WidgetTester tester,
    ) async {
      _phone(tester);
      final List<String> events = <String>[];
      await tester.pumpWidget(
        _app(
          _view(
            fetchStreams: (String? cursor) => _page(<TwitchStream>[_stream(0)]),
            fetchFollowedCarousel: () async => <TwitchFollowedCarouselItem>[
              _followedLive(),
              _followedOffline(),
            ],
            onPlay: (TwitchStream stream, TwitchUser? user) =>
                events.add('play:${stream.userLogin}:${user?.login}'),
            onProfile: (String login) => events.add('profile:$login'),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text(TwitchText.followedCarouselTitle), findsOneWidget);
      expect(find.text('LIVE'), findsOneWidget);
      expect(find.text('Playing now'), findsOneWidget);
      expect(find.text('4.5K viewers'), findsOneWidget);
      expect(find.text('OFFLINE | Last stream'), findsOneWidget);
      expect(find.text('Streamed 22h ago'), findsOneWidget);
      final Rect card = tester.getRect(
        find.byKey(const ValueKey<String>('twitch-followed-card-livefriend')),
      );
      expect(card.width, 118);
      expect(card.height, 177);

      await tester.tap(
        find.byKey(const ValueKey<String>('twitch-followed-card-livefriend')),
      );
      await tester.pump();
      await tester.tap(
        find.byKey(const ValueKey<String>('twitch-followed-card-sleeper')),
      );
      await tester.pump();
      expect(events, <String>['play:livefriend:livefriend', 'profile:sleeper']);
    });

    testWidgets('the section is left out when nobody is followed', (
      WidgetTester tester,
    ) async {
      _phone(tester);
      await tester.pumpWidget(
        _app(
          _view(
            fetchStreams: (String? cursor) => _page(<TwitchStream>[_stream(0)]),
            fetchFollowedCarousel: () async =>
                const <TwitchFollowedCarouselItem>[],
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(
        find.byKey(const ValueKey<String>('twitch-followed-carousel')),
        findsNothing,
      );
    });

    testWidgets('a category replaces the section', (WidgetTester tester) async {
      _phone(tester);
      await tester.pumpWidget(
        _app(
          _view(
            selectedCategory: TwitchCategory.fromJson(<String, Object?>{
              'id': '1',
              'name': 'Travel',
            }),
            fetchStreams: (String? cursor) => _page(<TwitchStream>[_stream(0)]),
            fetchFollowedCarousel: () async => <TwitchFollowedCarouselItem>[
              _followedLive(),
            ],
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(
        find.byKey(const ValueKey<String>('twitch-followed-carousel')),
        findsNothing,
      );
    });

    testWidgets('a failed request says so and can be retried', (
      WidgetTester tester,
    ) async {
      _phone(tester);
      int calls = 0;
      await tester.pumpWidget(
        _app(
          _view(
            fetchStreams: (String? cursor) => _page(<TwitchStream>[_stream(0)]),
            fetchFollowedCarousel: () async {
              calls++;
              if (calls == 1) throw const TwitchException('network');
              return <TwitchFollowedCarouselItem>[_followedLive()];
            },
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text(TwitchText.followedCarouselError), findsOneWidget);
      expect(find.text('LIVE'), findsNothing);

      await tester.tap(
        find.byKey(const ValueKey<String>('twitch-followed-retry')),
      );
      await tester.pumpAndSettle();
      expect(calls, 2);
      expect(find.text(TwitchText.followedCarouselError), findsNothing);
      expect(find.text('LIVE'), findsOneWidget);
    });
  });

  group('categories and paging', () {
    testWidgets('choosing a category reloads the feed and drops old results', (
      WidgetTester tester,
    ) async {
      _phone(tester);
      TwitchCategory? selected;
      final List<String?> calls = <String?>[];
      final Completer<TwitchPage<TwitchStream>> slow =
          Completer<TwitchPage<TwitchStream>>();
      await tester.pumpWidget(
        _app(
          StatefulBuilder(
            builder: (BuildContext context, StateSetter setState) => _view(
              key: const ValueKey<String>('live'),
              selectedCategory: selected,
              onCategoryChanged: (TwitchCategory? next) =>
                  setState(() => selected = next),
              fetchStreams: (String? cursor) {
                final String? id = selected?.id;
                calls.add(id);
                if (id == null) return slow.future;
                return _page(<TwitchStream>[_stream(5)]);
              },
            ),
          ),
        ),
      );
      await tester.pump();
      expect(calls, <String?>[null]);
      expect(
        find.byKey(const ValueKey<String>('twitch-category-chip-2')),
        findsOneWidget,
      );

      await tester.tap(
        find.byKey(const ValueKey<String>('twitch-category-chip-2')),
      );
      await tester.pumpAndSettle();
      expect(calls, <String?>[null, '2']);
      expect(find.text('Title 5'), findsOneWidget);

      // The answer of the earlier request arrives late and is ignored.
      slow.complete(TwitchPage<TwitchStream>(<TwitchStream>[_stream(0)], null));
      await tester.pumpAndSettle();
      expect(find.text('Title 0'), findsNothing);
      expect(find.text('Title 5'), findsOneWidget);

      await tester.tap(
        find.byKey(const ValueKey<String>('twitch-category-chip-all')),
      );
      await tester.pumpAndSettle();
      expect(calls, <String?>[null, '2', null]);
    });

    testWidgets('the next page is asked for once, near the end', (
      WidgetTester tester,
    ) async {
      _phone(tester);
      final List<String?> calls = <String?>[];
      await tester.pumpWidget(
        _app(
          _view(
            fetchStreams: (String? cursor) {
              calls.add(cursor);
              return cursor == null
                  ? _page(<TwitchStream>[
                      for (int i = 0; i < 12; i++) _stream(i),
                    ], 'c1')
                  : _page(<TwitchStream>[
                      for (int i = 12; i < 15; i++) _stream(i),
                    ]);
            },
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(calls, <String?>[null], reason: 'nothing is asked for early');

      await tester.dragUntilVisible(
        find.byKey(const ValueKey<String>('twitch-large-live-card-chan11')),
        find.byType(CustomScrollView),
        const Offset(0, -300),
      );
      await tester.pumpAndSettle();
      expect(calls, <String?>[null, 'c1']);

      await tester.dragUntilVisible(
        find.byKey(const ValueKey<String>('twitch-large-live-card-chan14')),
        find.byType(CustomScrollView),
        const Offset(0, -300),
      );
      await tester.pumpAndSettle();
      expect(calls, <String?>[null, 'c1'], reason: 'the last page is the end');
    });

    testWidgets('a failed page shows the error and a retry', (
      WidgetTester tester,
    ) async {
      _phone(tester);
      final List<String?> calls = <String?>[];
      bool fail = true;
      await tester.pumpWidget(
        _app(
          _view(
            fetchStreams: (String? cursor) {
              calls.add(cursor);
              if (cursor == null) {
                return _page(<TwitchStream>[
                  for (int i = 0; i < 12; i++) _stream(i),
                ], 'c1');
              }
              if (fail) throw const TwitchException('network');
              return _page(<TwitchStream>[_stream(12)]);
            },
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.dragUntilVisible(
        find.byKey(const ValueKey<String>('twitch-large-live-card-chan11')),
        find.byType(CustomScrollView),
        const Offset(0, -300),
      );
      await tester.pumpAndSettle();
      expect(calls, <String?>[null, 'c1']);
      await tester.dragUntilVisible(
        find.byKey(const ValueKey<String>('twitch-live-retry')),
        find.byType(CustomScrollView),
        const Offset(0, -300),
      );
      expect(find.text(TwitchText.errorFor('network')), findsOneWidget);

      fail = false;
      await tester.tap(find.byKey(const ValueKey<String>('twitch-live-retry')));
      await tester.pumpAndSettle();
      expect(calls, <String?>[null, 'c1', 'c1']);
      expect(find.text(TwitchText.errorFor('network')), findsNothing);
    });

    testWidgets('pages the language filter empties are skipped, up to three', (
      WidgetTester tester,
    ) async {
      _phone(tester);
      final List<String?> calls = <String?>[];
      await tester.pumpWidget(
        _app(
          _view(
            fetchStreams: (String? cursor) {
              calls.add(cursor);
              return switch (cursor) {
                null => _page(const <TwitchStream>[], 'a'),
                'a' => _page(const <TwitchStream>[], 'b'),
                'b' => _page(const <TwitchStream>[], 'c'),
                _ => _page(<TwitchStream>[_stream(0)]),
              };
            },
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(calls, <String?>[null, 'a', 'b']);
      expect(find.text(TwitchText.liveEmpty), findsOneWidget);

      await tester.tap(find.byKey(const ValueKey<String>('twitch-live-retry')));
      await tester.pumpAndSettle();
      expect(calls, <String?>[null, 'a', 'b', 'c']);
      expect(find.text(TwitchText.liveEmpty), findsNothing);
      expect(find.text('Title 0'), findsOneWidget);
    });

    testWidgets('a failing first page can be retried', (
      WidgetTester tester,
    ) async {
      _phone(tester);
      int calls = 0;
      await tester.pumpWidget(
        _app(
          _view(
            fetchStreams: (String? cursor) {
              calls++;
              if (calls == 1) throw const TwitchException('timeout');
              return _page(<TwitchStream>[_stream(0)]);
            },
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text(TwitchText.errorFor('timeout')), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey<String>('twitch-live-retry')));
      await tester.pumpAndSettle();
      expect(calls, 2);
      expect(find.text('Title 0'), findsOneWidget);
    });
  });

  group('pulling down', () {
    testWidgets('loads everything again under what is on screen', (
      WidgetTester tester,
    ) async {
      _phone(tester);
      Completer<void>? held;
      bool again = false;
      final List<String> calls = <String>[];
      Future<T> answer<T>(String call, T first, T second) async {
        calls.add(call);
        final T given = again ? second : first;
        await held?.future;
        return given;
      }

      final PreviewEnv env = PreviewEnv();
      await tester.pumpWidget(
        _app(
          _view(
            env: env,
            fetchStreams: (String? cursor) => answer(
              'streams:$cursor',
              TwitchPage<TwitchStream>(<TwitchStream>[
                _stream(0),
                _stream(1),
              ], 'c1'),
              TwitchPage<TwitchStream>(<TwitchStream>[
                _stream(2),
                _stream(0),
              ], 'c2'),
            ),
            fetchCategories: () => answer(
              'categories',
              TwitchPage<TwitchCategory>(<TwitchCategory>[
                TwitchCategory.fromJson(<String, Object?>{
                  'id': '1',
                  'name': 'Travel',
                }),
              ], null),
              TwitchPage<TwitchCategory>(<TwitchCategory>[
                TwitchCategory.fromJson(<String, Object?>{
                  'id': '3',
                  'name': 'Chess',
                }),
              ], null),
            ),
            fetchFollowedCarousel: () => answer(
              'followed',
              <TwitchFollowedCarouselItem>[_followedLive()],
              <TwitchFollowedCarouselItem>[_followedOffline()],
            ),
          ),
        ),
      );
      await tester.pump(const Duration(seconds: 1));
      await tester.pump(const Duration(seconds: 1));

      calls.clear();
      again = true;
      held = Completer<void>();
      await _pull(tester);
      expect(
        calls.where((String call) => call != 'streams:c1'),
        unorderedEquals(<String>['categories', 'followed', 'streams:null']),
      );
      expect(_spinner, findsOneWidget);
      expect(find.text('Title 0'), findsOneWidget);
      expect(_chip('1'), findsOneWidget);
      expect(find.text('LiveFriend'), findsOneWidget);

      held.complete();
      for (int i = 0; i < 4; i++) {
        await tester.pump(const Duration(milliseconds: 400));
      }
      expect(_spinner, findsNothing);
      expect(find.text('Title 2'), findsOneWidget);
      expect(_chip('1'), findsNothing);
      expect(_chip('3'), findsOneWidget);
      expect(find.text('LiveFriend'), findsNothing);
      expect(find.text('Sleeper'), findsOneWidget);
      expect(_refreshRetry, findsNothing);
      expect(env.alive.length, lessThanOrEqualTo(1));
      expect(tester.takeException(), isNull);
    });

    testWidgets('the chosen category stays, also when it left the top list', (
      WidgetTester tester,
    ) async {
      _phone(tester);
      int categoryCalls = 0;
      final TwitchCategory travel = TwitchCategory.fromJson(<String, Object?>{
        'id': '1',
        'name': 'Travel',
      });
      final TwitchCategory music = TwitchCategory.fromJson(<String, Object?>{
        'id': '2',
        'name': 'Music',
      });
      final List<TwitchCategory?> changes = <TwitchCategory?>[];
      await tester.pumpWidget(
        _app(
          _view(
            selectedCategory: travel,
            onCategoryChanged: changes.add,
            fetchStreams: (String? cursor) => _page(<TwitchStream>[_stream(0)]),
            fetchCategories: () async => TwitchPage<TwitchCategory>(
              categoryCalls++ == 0
                  ? <TwitchCategory>[music, travel]
                  : <TwitchCategory>[music],
              null,
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(_chip('1'), findsOneWidget);

      await _pull(tester);
      await tester.pumpAndSettle();
      expect(categoryCalls, 2);
      expect(changes, isEmpty);
      expect(_chip('1'), findsOneWidget);
      expect(_chip('2'), findsOneWidget);
      expect(find.text('Title 0'), findsOneWidget);
    });

    testWidgets('choosing a category ends a refresh of the one before', (
      WidgetTester tester,
    ) async {
      _phone(tester);
      TwitchCategory? selected;
      int unfiltered = 0;
      final Completer<TwitchPage<TwitchStream>> slow =
          Completer<TwitchPage<TwitchStream>>();
      await tester.pumpWidget(
        _app(
          StatefulBuilder(
            builder: (BuildContext context, StateSetter setState) => _view(
              key: const ValueKey<String>('live'),
              selectedCategory: selected,
              onCategoryChanged: (TwitchCategory? next) =>
                  setState(() => selected = next),
              fetchStreams: (String? cursor) => selected != null
                  ? _page(<TwitchStream>[_stream(5)])
                  : unfiltered++ == 0
                  ? _page(<TwitchStream>[_stream(0)])
                  : slow.future,
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await _pull(tester);
      expect(_spinner, findsOneWidget);

      await tester.tap(_chip('2'));
      await tester.pump(const Duration(milliseconds: 400));
      await tester.pump(const Duration(milliseconds: 400));
      expect(find.text('Title 5'), findsOneWidget);

      slow.complete(TwitchPage<TwitchStream>(<TwitchStream>[_stream(1)], null));
      await tester.pumpAndSettle();
      expect(_spinner, findsNothing);
      expect(find.text('Title 5'), findsOneWidget);
      expect(find.text('Title 1'), findsNothing);
    });

    testWidgets('a failure leaves the feed as it was and can be retried', (
      WidgetTester tester,
    ) async {
      _phone(tester);
      bool fail = false;
      final List<String?> calls = <String?>[];
      await tester.pumpWidget(
        _app(
          _view(
            fetchFollowedCarousel: () async {
              if (fail) throw const TwitchException('network');
              return <TwitchFollowedCarouselItem>[_followedLive()];
            },
            fetchStreams: (String? cursor) async {
              calls.add(cursor);
              if (fail) throw const TwitchException('network');
              return _page(<TwitchStream>[
                for (int i = 0; i < 12; i++)
                  _stream(cursor == null ? i : i + 9),
              ], cursor == null ? 'c1' : null);
            },
          ),
        ),
      );
      await tester.pumpAndSettle();

      fail = true;
      await _pull(tester);
      await tester.pumpAndSettle();
      expect(_spinner, findsNothing);
      expect(_refreshRetry, findsOneWidget);
      expect(find.text(TwitchText.errorFor('network')), findsOneWidget);
      expect(find.text('LiveFriend'), findsOneWidget);
      expect(find.text('Title 0'), findsOneWidget);

      fail = false;
      await tester.tap(_refreshRetry);
      await tester.pumpAndSettle();
      expect(_refreshRetry, findsNothing);
      expect(calls, <String?>[null, null, null]);

      // The feed goes on from the page it has.
      await tester.dragUntilVisible(
        find.byKey(const ValueKey<String>('twitch-large-live-card-chan14')),
        find.byType(CustomScrollView),
        const Offset(0, -300),
      );
      await tester.pumpAndSettle();
      expect(calls, <String?>[null, null, null, 'c1']);
    });

    testWidgets('an empty feed can be pulled too', (WidgetTester tester) async {
      _phone(tester);
      int calls = 0;
      await tester.pumpWidget(
        _app(
          _view(
            fetchStreams: (String? cursor) =>
                _page(<TwitchStream>[if (calls++ > 0) _stream(0)]),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text(TwitchText.liveEmpty), findsOneWidget);

      await _pull(tester);
      await tester.pumpAndSettle();
      expect(calls, 2);
      expect(find.text(TwitchText.liveEmpty), findsNothing);
      expect(find.text('Title 0'), findsOneWidget);
    });
  });
}
