import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:fushi/src/media/video/twitch/twitch_feed_page.dart';
import 'package:fushi/src/media/video/twitch/twitch_following_tab.dart';
import 'package:fushi/src/media/video/twitch/twitch_playback_launcher.dart';
import 'package:fushi/src/media/video/twitch/twitch_prefs.dart';
import 'package:fushi/src/media/video/twitch/twitch_stream_card.dart';
import 'package:fushi/src/media/video/twitch/twitch_strings.dart';
import 'package:fushi/src/media/video/twitch/twitch_theme.dart';
import 'package:fushi/src/media/video/twitch/twitch_video_client.dart';
import 'package:fushi/src/media/video/twitch/twitch_watch_positions.dart';
import 'package:fushi_core/fushi_core.dart' show PrefCodec;
import 'package:fushi_engine/sync/fushi_library_host_service.dart'
    show videoRemotePositionAtPrefKey, videoRemotePositionPrefKey;
import 'package:fushi_twitch/fushi_twitch.dart';
import 'package:material_ui/material_ui.dart';

import 'twitch_fake_client.dart';
import 'twitch_hub_rig.dart';

final DateTime _now = DateTime.utc(2026, 12, 22, 12);

TwitchStream _stream(int i, {String language = 'en'}) =>
    TwitchStream.fromJson(<String, Object?>{
      'id': 's$i',
      'userId': '$i',
      'userLogin': 'chan$i',
      'userName': 'Chan $i',
      'title': 'Title $i',
      'language': language,
      'viewerCount': 100,
    });

TwitchFollowedChannel _channel(int i, {String? name}) =>
    TwitchFollowedChannel.fromJson(<String, Object?>{
      'broadcasterId': '$i',
      'broadcasterLogin': 'chan$i',
      'broadcasterName': name ?? 'Chan$i',
      'profile': <String, Object?>{'id': '$i', 'login': 'chan$i'},
    });

TwitchVod _vod(
  int id, {
  int channel = 20,
  String? streamId,
  String published = '2026-12-22T02:00:00Z',
}) => TwitchVod.fromJson(<String, Object?>{
  'id': '$id',
  'streamId': streamId,
  'userId': '$channel',
  'userLogin': 'chan$channel',
  'userName': 'Chan$channel',
  'title': 'Video $id',
  'createdAt': published,
  'publishedAt': published,
  'durationSeconds': 3600,
  'duration': '1h',
});

TwitchWatchPosition _position(int id, {int minutes = 15, int at = 1}) =>
    TwitchWatchPosition(
      videoId: '$id',
      positionMs: Duration(minutes: minutes).inMilliseconds,
      watchedAtMs: at,
    );

Future<TwitchPage<T>> _page<T>(List<T> items, [String? cursor]) async =>
    TwitchPage<T>(items, cursor);

/// What the tab asks for, and what it is given.
class _Source {
  List<TwitchStream> live = <TwitchStream>[];
  List<TwitchFollowedChannel> channels = <TwitchFollowedChannel>[];
  List<TwitchVod> archives = <TwitchVod>[];
  List<TwitchVod> videos = <TwitchVod>[];
  List<TwitchWatchPosition> positions = <TwitchWatchPosition>[];

  /// Requests with one of these names fail.
  final Set<String> failing = <String>{};

  /// While set, every request waits for it.
  Completer<void>? gate;

  final List<String> calls = <String>[];

  Future<void> _asked(String call) async {
    calls.add(call);
    await gate?.future;
    if (failing.contains(call.split(':').first)) {
      throw const TwitchException('network');
    }
  }

  int count(String name) =>
      calls.where((String call) => call.split(':').first == name).length;
}

void _phone(WidgetTester tester) {
  tester.view.physicalSize = const Size(400, 900);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
}

Widget _tab(
  _Source source, {
  Future<TwitchPage<TwitchStream>> Function(String? cursor)? fetchStreams,
  Future<TwitchPage<TwitchFollowedChannel>> Function(String? cursor)?
  fetchChannels,
  bool Function(TwitchStream stream)? showStream,
  ValueChanged<TwitchVod>? onOpenVideo,
  ValueChanged<String>? onProfile,
  TwitchLaunchGate? gate,
  bool active = true,
}) => MaterialApp(
  theme: ThemeData.dark(),
  home: Scaffold(
    body: TwitchThemeScope(
      child: TwitchFollowingView(
        active: active,
        clock: () => _now,
        launchGate: gate,
        showStream: showStream,
        fetchStreams:
            fetchStreams ??
            (String? cursor) async {
              await source._asked('live');
              return _page(source.live);
            },
        fetchChannels:
            fetchChannels ??
            (String? cursor) async {
              await source._asked('channels');
              return _page(source.channels);
            },
        fetchArchives: (List<String> ids) async {
          await source._asked('archives:${ids.join(',')}');
          return source.archives;
        },
        fetchVideos: (List<String> ids) async {
          await source._asked('videos:${ids.join(',')}');
          return <TwitchVod>[
            for (final TwitchVod vod in source.videos)
              if (ids.contains(vod.id)) vod,
          ];
        },
        readPositions: () async => source.positions,
        fetchUsers: (List<String> ids) async => const <TwitchUser>[],
        onOpenVideo: onOpenVideo ?? (TwitchVod _) {},
        onPlay: (TwitchStream _, TwitchUser? _) {},
        onProfile: onProfile ?? (String _) {},
      ),
    ),
  ),
);

/// Pulls the list down and lets go. The indicator then runs until the refresh
/// is over, so a refresh that is held open must not be settled.
Future<void> _pull(WidgetTester tester) async {
  await tester.fling(find.byType(CustomScrollView), const Offset(0, 400), 1000);
  for (int i = 0; i < 4; i++) {
    await tester.pump(const Duration(milliseconds: 400));
  }
}

Finder _progress(int id) =>
    find.byKey(ValueKey<String>('twitch-continue-progress-$id'));

Finder _card(int id) => find.byKey(ValueKey<String>('twitch-continue-$id'));

Finder _row(int id) => find.byKey(ValueKey<String>('twitch-following-row-$id'));

final Finder _more = find.byKey(
  const ValueKey<String>('twitch-following-more'),
);

void main() {
  testWidgets('live channels, videos to continue and the others, in order', (
    WidgetTester tester,
  ) async {
    _phone(tester);
    final _Source source = _Source()
      ..live = <TwitchStream>[_stream(1)]
      ..channels = <TwitchFollowedChannel>[
        _channel(1),
        _channel(2),
        _channel(3, name: '配信者'),
      ]
      ..archives = <TwitchVod>[_vod(900, channel: 2)]
      ..videos = <TwitchVod>[_vod(100)]
      ..positions = <TwitchWatchPosition>[_position(100)];
    final List<String> opened = <String>[];
    await tester.pumpWidget(_tab(source, onProfile: opened.add));
    await tester.pumpAndSettle();

    final double live = tester.getTopLeft(find.byType(TwitchStreamCard)).dy;
    final double heading = tester
        .getTopLeft(find.text(TwitchText.continueWatchingTitle))
        .dy;
    final double strip = tester.getTopLeft(_card(100)).dy;
    final double others = tester
        .getTopLeft(find.text(TwitchText.followedChannelsTitle))
        .dy;
    expect(live, lessThan(heading));
    expect(heading, lessThan(strip));
    expect(strip, lessThan(others));
    expect(others, lessThan(tester.getTopLeft(_row(2)).dy));

    // The live channel is a card and nothing else.
    expect(find.byType(TwitchStreamCard), findsOneWidget);
    expect(_row(1), findsNothing);
    // One is dated by its broadcast that is in memory anyway (it began at 2:00
    // and lasted an hour); nothing is known of the other but that it is off.
    expect(
      find.descendant(of: _row(2), matching: find.text('Streamed 9h ago')),
      findsOneWidget,
    );
    expect(
      find.descendant(
        of: _row(3),
        matching: find.text(TwitchText.channelOffline),
      ),
      findsOneWidget,
    );
    // The login is spelled out where the name does not already say it.
    expect(find.text('Chan2'), findsWidgets);
    expect(find.text('配信者 (chan3)', findRichText: true), findsOneWidget);
    expect(source.calls, hasLength(4), reason: 'no request per channel');
    expect(source.calls, contains('archives:1,2,3'));

    await tester.tap(_row(3));
    expect(opened, <String>['chan3']);
    expect(tester.takeException(), isNull);
  });

  testWidgets('a video to continue shows its channel, age and progress', (
    WidgetTester tester,
  ) async {
    _phone(tester);
    final TwitchLaunchGate gate = TwitchLaunchGate();
    addTearDown(gate.dispose);
    final _Source source = _Source()
      ..videos = <TwitchVod>[
        _vod(100),
        _vod(200, published: '2026-12-19T12:00:00Z'),
        _vod(300),
      ]
      // 300 was watched to its end; Twitch no longer has 400.
      ..positions = <TwitchWatchPosition>[
        _position(400, at: 9),
        _position(200, minutes: 45, at: 8),
        _position(300, minutes: 59, at: 7),
        _position(100, at: 6),
      ]
      ..channels = <TwitchFollowedChannel>[_channel(20)]
      ..archives = <TwitchVod>[_vod(300), _vod(100), _vod(500)];
    final List<String> opened = <String>[];
    await tester.pumpWidget(
      _tab(
        source,
        gate: gate,
        onOpenVideo: (TwitchVod vod) => opened.add(vod.id),
      ),
    );
    await tester.pumpAndSettle();

    expect(_card(400), findsNothing);
    expect(_card(300), findsNothing);
    expect(
      tester.getTopLeft(_card(200)).dx,
      lessThan(tester.getTopLeft(_card(100)).dx),
    );
    Finder inCard(int id, String text) =>
        find.descendant(of: _card(id), matching: find.text(text));
    expect(inCard(200, 'Chan20'), findsOneWidget);
    expect(inCard(200, '3 days ago'), findsOneWidget);
    expect(inCard(200, '1:00:00'), findsOneWidget);
    expect(inCard(100, '10 hours ago'), findsOneWidget);

    // Three quarters of the picture's width, in Twitch's purple.
    final Finder watched = find.descendant(
      of: _progress(200),
      matching: find.byWidgetPredicate(
        (Widget w) => w is ColoredBox && w.color == TwitchPalette.purple,
      ),
    );
    final Rect bar = tester.getRect(_progress(200));
    expect(tester.getSize(watched).width, closeTo(bar.width * 0.75, 0.01));

    await tester.tap(_card(200));
    expect(opened, <String>['200']);

    // The archive nobody started comes last, without a bar.
    await tester.drag(
      find.byKey(const ValueKey<String>('twitch-continue-strip')),
      const Offset(-300, 0),
    );
    await tester.pumpAndSettle();
    expect(_card(500), findsOneWidget);
    expect(_progress(500), findsNothing);

    // The tile says that its launch is asking Twitch.
    final Completer<TwitchRecordingOutcome> answer =
        Completer<TwitchRecordingOutcome>();
    unawaited(gate.run(twitchVodLaunchKey('500'), () => answer.future));
    await tester.pump(const Duration(milliseconds: 400));
    expect(
      find.byKey(const ValueKey<String>('twitch-tile-busy-vod:500')),
      findsOneWidget,
    );
    answer.complete(const TwitchRecordingAbandoned());
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
  });

  testWidgets('the cards keep their text at a large text size', (
    WidgetTester tester,
  ) async {
    _phone(tester);
    tester.platformDispatcher.textScaleFactorTestValue = 2;
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
    final _Source source = _Source()
      ..videos = <TwitchVod>[_vod(100)]
      ..positions = <TwitchWatchPosition>[_position(100)];
    await tester.pumpWidget(_tab(source));
    await tester.pumpAndSettle();
    expect(_card(100), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('More pages through the channels without repeating one', (
    WidgetTester tester,
  ) async {
    _phone(tester);
    final List<String?> cursors = <String?>[];
    final Map<String?, (List<TwitchFollowedChannel>, String?)> pages =
        <String?, (List<TwitchFollowedChannel>, String?)>{
          null: (<TwitchFollowedChannel>[_channel(1), _channel(2)], 'p2'),
          // Everything on this page is on screen already.
          'p2': (<TwitchFollowedChannel>[_channel(2), _channel(9)], 'p3'),
          'p3': (<TwitchFollowedChannel>[_channel(3)], null),
        };
    final _Source source = _Source()..live = <TwitchStream>[_stream(9)];
    await tester.pumpWidget(
      _tab(
        source,
        fetchChannels: (String? cursor) async {
          cursors.add(cursor);
          final (List<TwitchFollowedChannel> items, String? next) =
              pages[cursor]!;
          return TwitchPage<TwitchFollowedChannel>(items, next);
        },
      ),
    );
    await tester.pumpAndSettle();
    expect(cursors, <String?>[null]);
    expect(_row(2), findsOneWidget);

    await tester.tap(_more);
    await tester.pumpAndSettle();
    expect(cursors, <String?>[null, 'p2', 'p3']);
    expect(_row(2), findsOneWidget);
    expect(_row(3), findsOneWidget);
    expect(_row(9), findsNothing, reason: 'it is live');
    expect(_more, findsNothing);
    expect(source.count('archives'), 1, reason: 'only for the first page');
  });

  testWidgets('a channel live on a later page is never listed as offline', (
    WidgetTester tester,
  ) async {
    _phone(tester);
    final _Source source = _Source()
      ..channels = <TwitchFollowedChannel>[_channel(1), _channel(2)];
    final Completer<TwitchPage<TwitchStream>> second =
        Completer<TwitchPage<TwitchStream>>();
    await tester.pumpWidget(
      _tab(
        source,
        fetchStreams: (String? cursor) => cursor == null
            ? _page(<TwitchStream>[_stream(1)], 'p2')
            : second.future,
      ),
    );
    await tester.pumpAndSettle();
    // The first page shows, and what is not known yet is not claimed.
    expect(find.byType(TwitchStreamCard), findsOneWidget);
    expect(_row(2), findsOneWidget);
    expect(find.text(TwitchText.channelOffline), findsNothing);

    second.complete(
      TwitchPage<TwitchStream>(<TwitchStream>[_stream(1), _stream(2)], null),
    );
    await tester.pumpAndSettle();
    expect(find.byType(TwitchStreamCard), findsNWidgets(2));
    expect(_row(2), findsNothing);
  });

  testWidgets('a live channel the language filter hides is listed as live', (
    WidgetTester tester,
  ) async {
    _phone(tester);
    final _Source source = _Source()
      ..live = <TwitchStream>[_stream(1), _stream(2, language: 'pt')]
      ..channels = <TwitchFollowedChannel>[_channel(1), _channel(2)];
    await tester.pumpWidget(
      _tab(source, showStream: (TwitchStream s) => s.language == 'pt'),
    );
    await tester.pumpAndSettle();
    expect(find.byType(TwitchStreamCard), findsOneWidget);
    expect(
      find.descendant(of: _row(1), matching: find.text(TwitchText.channelLive)),
      findsOneWidget,
    );
    expect(find.text(TwitchText.channelOffline), findsNothing);
  });

  testWidgets('a failed channel list leaves the live channels and a retry', (
    WidgetTester tester,
  ) async {
    _phone(tester);
    final _Source source = _Source()
      ..live = <TwitchStream>[_stream(1)]
      ..channels = <TwitchFollowedChannel>[_channel(2)]
      ..failing.add('channels');
    await tester.pumpWidget(_tab(source));
    await tester.pumpAndSettle();
    expect(find.byType(TwitchStreamCard), findsOneWidget);
    expect(find.text(TwitchText.followedCarouselError), findsOneWidget);

    source.failing.clear();
    await tester.tap(
      find.byKey(const ValueKey<String>('twitch-following-channels-retry')),
    );
    await tester.pumpAndSettle();
    expect(find.text(TwitchText.followedCarouselError), findsNothing);
    expect(_row(2), findsOneWidget);
    expect(source.count('live'), 1);
  });

  testWidgets('failed archives and video lookups leave the rest alone', (
    WidgetTester tester,
  ) async {
    _phone(tester);
    final _Source source = _Source()
      ..live = <TwitchStream>[_stream(1)]
      ..channels = <TwitchFollowedChannel>[_channel(2)]
      ..positions = <TwitchWatchPosition>[_position(100)]
      ..failing.addAll(<String>['archives', 'videos']);
    await tester.pumpWidget(_tab(source));
    await tester.pumpAndSettle();
    expect(find.byType(TwitchStreamCard), findsOneWidget);
    expect(_row(2), findsOneWidget);
    expect(find.text(TwitchText.continueWatchingTitle), findsNothing);
    expect(find.text(TwitchText.retry), findsNothing);
  });

  testWidgets('pulling down loads every section again without a blank', (
    WidgetTester tester,
  ) async {
    _phone(tester);
    final _Source source = _Source()
      ..live = <TwitchStream>[_stream(1)]
      ..channels = <TwitchFollowedChannel>[_channel(2)]
      ..videos = <TwitchVod>[_vod(100), _vod(200)]
      ..positions = <TwitchWatchPosition>[_position(100)];
    await tester.pumpWidget(_tab(source));
    await tester.pumpAndSettle();

    source
      ..calls.clear()
      ..gate = Completer<void>()
      ..live = <TwitchStream>[_stream(3)]
      ..channels = <TwitchFollowedChannel>[_channel(4)]
      ..positions = <TwitchWatchPosition>[_position(200, minutes: 30)];
    await _pull(tester);
    expect(source.count('live'), 1);
    expect(source.count('channels'), 1);
    expect(source.calls, contains('videos:200'));
    // Nothing has answered: everything is still there, under the spinner.
    expect(find.text('Chan 1'), findsOneWidget);
    expect(_row(2), findsOneWidget);
    expect(_card(100), findsOneWidget);
    expect(find.byType(RefreshProgressIndicator), findsOneWidget);

    source.gate!.complete();
    await tester.pumpAndSettle();
    expect(find.byType(RefreshProgressIndicator), findsNothing);
    expect(find.text('Chan 1'), findsNothing);
    expect(find.text('Chan 3'), findsOneWidget);
    expect(_row(2), findsNothing);
    expect(_row(4), findsOneWidget);
    expect(_card(100), findsNothing);
    expect(_card(200), findsOneWidget);
  });

  testWidgets('a refresh that fails keeps what was there and says so', (
    WidgetTester tester,
  ) async {
    _phone(tester);
    final _Source source = _Source()
      ..live = <TwitchStream>[_stream(1)]
      ..channels = <TwitchFollowedChannel>[_channel(2)];
    await tester.pumpWidget(_tab(source));
    await tester.pumpAndSettle();

    source.failing.addAll(<String>['live', 'channels']);
    await _pull(tester);
    await tester.pumpAndSettle();
    expect(find.byType(RefreshProgressIndicator), findsNothing);
    expect(find.text('Chan 1'), findsOneWidget);
    expect(_row(2), findsOneWidget);
    expect(
      find.byKey(const ValueKey<String>('twitch-following-live-retry')),
      findsOneWidget,
    );

    // Retry asks for the first page again, not for one after the old list.
    source
      ..failing.clear()
      ..channels = <TwitchFollowedChannel>[_channel(5)];
    await tester.tap(
      find.byKey(const ValueKey<String>('twitch-following-channels-retry')),
    );
    await tester.pumpAndSettle();
    expect(_row(2), findsNothing);
    expect(_row(5), findsOneWidget);
  });

  testWidgets('an empty tab says so and can still be pulled', (
    WidgetTester tester,
  ) async {
    _phone(tester);
    final _Source source = _Source();
    await tester.pumpWidget(_tab(source));
    await tester.pumpAndSettle();
    expect(find.text(TwitchText.followingEmpty), findsOneWidget);
    expect(source.calls, <String>[
      'live',
      'channels',
    ], reason: 'nothing to look up, so nothing more is asked');

    source.live = <TwitchStream>[_stream(1)];
    await _pull(tester);
    await tester.pumpAndSettle();
    expect(find.text(TwitchText.followingEmpty), findsNothing);
    expect(find.byType(TwitchStreamCard), findsOneWidget);
  });

  testWidgets('with nothing to show, the reason and one Retry for all of it', (
    WidgetTester tester,
  ) async {
    _phone(tester);
    final _Source source = _Source()
      ..failing.addAll(<String>['live', 'channels']);
    await tester.pumpWidget(_tab(source));
    await tester.pumpAndSettle();
    expect(find.text(TwitchText.retry), findsOneWidget);

    source
      ..failing.clear()
      ..live = <TwitchStream>[_stream(1)]
      ..channels = <TwitchFollowedChannel>[_channel(2)];
    await tester.tap(find.text(TwitchText.retry));
    await tester.pumpAndSettle();
    expect(find.byType(TwitchStreamCard), findsOneWidget);
    expect(_row(2), findsOneWidget);
  });

  testWidgets('back from the player, only new positions are looked up', (
    WidgetTester tester,
  ) async {
    _phone(tester);
    final _Source source = _Source()
      ..videos = <TwitchVod>[_vod(100), _vod(200)]
      ..positions = <TwitchWatchPosition>[
        _position(100),
        _position(400, at: 0),
      ];
    await tester.pumpWidget(_tab(source));
    await tester.pumpAndSettle();
    expect(source.calls, contains('videos:100,400'));

    source
      ..calls.clear()
      ..positions = <TwitchWatchPosition>[
        _position(100, minutes: 30, at: 5),
        _position(400, at: 0),
      ];
    await tester.pumpWidget(_tab(source, active: false));
    await tester.pumpWidget(_tab(source));
    await tester.pumpAndSettle();
    expect(source.calls, isEmpty, reason: 'both answers are known already');
    final Finder watched = find.descendant(
      of: _progress(100),
      matching: find.byType(FractionallySizedBox),
    );
    expect(tester.widget<FractionallySizedBox>(watched).widthFactor, 0.5);

    source.positions = <TwitchWatchPosition>[
      _position(200, at: 6),
      ...source.positions,
    ];
    await tester.pumpWidget(_tab(source, active: false));
    await tester.pumpWidget(_tab(source));
    await tester.pumpAndSettle();
    expect(source.calls, <String>['videos:200']);
    expect(
      tester.getTopLeft(_card(200)).dx,
      lessThan(tester.getTopLeft(_card(100)).dx),
    );
  });

  testWidgets('the Twitch tab fills it from the client and the saved places', (
    WidgetTester tester,
  ) async {
    _phone(tester);
    final FakeHubClient client = FakeHubClient(restored: kStoredSession)
      ..followedLive = <TwitchStream>[_stream(1)]
      ..followed = <TwitchFollowedChannel>[_channel(1), _channel(2)]
      ..archives = <TwitchVod>[
        _vod(901, channel: 1, streamId: 's1'),
        _vod(900, channel: 2),
      ]
      ..recordings = <TwitchVod>[_vod(100)];
    final HubRig rig = hubRig(
      restored: kStoredSession,
      prefs: <String, String>{
        kTwitchStartTabKey: encodeTwitchString(TwitchFeedTab.following.name),
      },
      make: (String _, TwitchEventTransport _) => client,
    );
    const String uid = 'twitch:vod:100';
    rig.databaseRows.addAll(<String, String>{
      videoRemotePositionPrefKey(uid): PrefCodec.encode(900000),
      videoRemotePositionAtPrefKey(uid): PrefCodec.encode(7),
    });
    final List<(TwitchVideoKind, String)> played =
        <(TwitchVideoKind, String)>[];
    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData.dark(),
        home: Scaffold(
          body: TwitchFeedPage(
            database: rig.database,
            active: true,
            hub: rig.hub,
            gate: () => rig.gate,
            onPlay:
                (
                  BuildContext context, {
                  required TwitchClient client,
                  required String channel,
                  required String title,
                  String? broadcasterId,
                  String? thumbnail,
                  required String latencyProfile,
                  Object? channelInfo,
                  VoidCallback? onOpenChannel,
                }) async {},
            onPlayRecording:
                (
                  BuildContext context, {
                  required TwitchClient client,
                  required TwitchVideoKind kind,
                  required String id,
                  required String title,
                  String? thumbnail,
                }) async {
                  played.add((kind, id));
                  return const TwitchRecordingPlayed();
                },
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.byType(TwitchStreamCard), findsOneWidget);
    expect(_progress(100), findsOneWidget);
    expect(_card(900), findsOneWidget);
    expect(_card(901), findsNothing, reason: 'that broadcast is still live');
    expect(_row(2), findsOneWidget);
    expect(client.calls, contains('recent_archives:1,2'));
    expect(client.count('videos:100'), 1);

    await tester.tap(_card(100));
    await tester.pumpAndSettle();
    expect(played, <(TwitchVideoKind, String)>[(TwitchVideoKind.vod, '100')]);
    expect(tester.takeException(), isNull);
  });
}
