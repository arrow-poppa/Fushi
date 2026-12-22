import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:fushi/src/media/video/twitch/twitch_channel_page.dart';
import 'package:fushi/src/media/video/twitch/twitch_embed_player_page.dart';
import 'package:fushi/src/media/video/twitch/twitch_live_chat_controller.dart';
import 'package:fushi/src/media/video/twitch/twitch_playback_launcher.dart';
import 'package:fushi/src/media/video/twitch/twitch_strings.dart';
import 'package:fushi/src/utils/components/fushi_motion_tokens.dart';
import 'package:fushi_twitch/fushi_twitch.dart';
import 'package:material_ui/material_ui.dart';

import '../../../helpers/fake_inappwebview_platform.dart';

final class _FakeChannelDataSource implements TwitchChannelDataSource {
  _FakeChannelDataSource({
    required this.pageData,
    this.hasFollowScope = true,
    this.videosPages = const <TwitchVod>[],
    this.clipsPages = const <TwitchClip>[],
    this.followError,
  });

  final TwitchChannelPageData pageData;
  @override
  final bool hasFollowScope;
  final List<TwitchVod> videosPages;
  final List<TwitchClip> clipsPages;
  final Exception? followError;

  int followCalls = 0;
  int unfollowCalls = 0;
  int videosCalls = 0;
  int clipsCalls = 0;

  @override
  Future<TwitchChannelPageData> loadChannelPage(String login) async => pageData;

  @override
  Future<TwitchPage<TwitchVod>> videos(String userId, {String? cursor}) async {
    videosCalls++;
    return TwitchPage<TwitchVod>(videosPages, null);
  }

  @override
  Future<TwitchPage<TwitchClip>> clips(
    String broadcasterId, {
    String? cursor,
  }) async {
    clipsCalls++;
    return TwitchPage<TwitchClip>(clipsPages, null);
  }

  @override
  Future<TwitchPage<TwitchScheduleSegment>> schedule(
    String broadcasterId, {
    String? cursor,
  }) async => TwitchPage<TwitchScheduleSegment>(pageData.schedule, null);

  @override
  Future<void> follow(String broadcasterId) async {
    followCalls++;
    if (followError != null) throw followError!;
  }

  @override
  Future<void> unfollow(String broadcasterId) async {
    unfollowCalls++;
    if (followError != null) throw followError!;
  }
}

TwitchChannelPageData _liveData({
  bool following = false,
  bool followScopeMissing = false,
}) => TwitchChannelPageData.fromJson(<String, Object?>{
  'user': <String, Object?>{
    'id': '100',
    'login': 'creator',
    'displayName': 'CreatorLive',
    'broadcasterType': 'partner',
    'description': 'Daily immersion streams in Japanese and English.',
    'profileImageUrl': '',
    'offlineImageUrl': '',
    'createdAt': '2021-03-10T00:00:00Z',
  },
  'channel': <String, Object?>{
    'broadcasterId': '100',
    'broadcasterLogin': 'creator',
    'broadcasterName': 'CreatorLive',
    'language': 'ja',
    'gameId': '509658',
    'gameName': 'IRL',
    'title': 'Tokyo evening walk',
    'tags': <String>['Japanese', 'IRL'],
  },
  'stream': <String, Object?>{
    'id': 's1',
    'userId': '100',
    'userLogin': 'creator',
    'userName': 'CreatorLive',
    'gameId': '509658',
    'gameName': 'IRL',
    'title': 'Tokyo evening walk',
    'viewerCount': 4900,
    'language': 'ja',
  },
  'isLive': true,
  'following': <String, Object?>{'following': following},
  'followScopeMissing': followScopeMissing,
  'followerCount': 2500000,
  'recentVideos': <Map<String, Object?>>[
    <String, Object?>{
      'id': '9001',
      'userId': '100',
      'userLogin': 'creator',
      'userName': 'CreatorLive',
      'title': 'Day 3 archive',
      'durationSeconds': 1850,
      'viewCount': 12000,
      'url': 'https://www.twitch.tv/videos/9001',
    },
  ],
  'featuredClips': <Map<String, Object?>>[
    <String, Object?>{
      'id': 'BestMomentClip',
      'title': 'Unexpected encounter',
      'creatorName': 'ClipFan',
      'viewCount': 5500,
      'durationSeconds': 24.0,
      'url': 'https://clips.twitch.tv/BestMomentClip',
      'isFeatured': true,
    },
  ],
  'categories': <Map<String, Object?>>[
    <String, Object?>{'id': '509658', 'name': 'IRL', 'boxArtUrl': ''},
    <String, Object?>{'id': '1001', 'name': 'Just Chatting', 'boxArtUrl': ''},
    <String, Object?>{'id': '2002', 'name': 'Music', 'boxArtUrl': ''},
  ],
  'schedule': <Map<String, Object?>>[
    <String, Object?>{
      'id': 'seg1',
      'startTime': '2026-12-23T18:00:00Z',
      'endTime': '2026-12-23T21:00:00Z',
      'title': 'Morning study session',
      'categoryId': '509658',
      'categoryName': 'Just Chatting',
      'isRecurring': true,
    },
  ],
});

TwitchChannelPageData _offlineMinimalData() =>
    TwitchChannelPageData.fromJson(<String, Object?>{
      'user': <String, Object?>{
        'id': '200',
        'login': 'quiet',
        'displayName': 'QuietHost',
        'broadcasterType': '',
        'description': '',
        'profileImageUrl': '',
        'offlineImageUrl': '',
      },
      'channel': <String, Object?>{
        'broadcasterId': '200',
        'broadcasterLogin': 'quiet',
        'broadcasterName': 'QuietHost',
        'title': 'Last broadcast',
        'gameName': '',
      },
      'isLive': false,
    });

const ValueKey<String> _vodBusy = ValueKey<String>('twitch-tile-busy-vod:9001');
const ValueKey<String> _clipBusy = ValueKey<String>(
  'twitch-tile-busy-clip:BestMomentClip',
);
const ValueKey<String> _liveBusy = ValueKey<String>(
  'twitch-tile-busy-live:creator',
);
const ValueKey<String> _fallbackNotice = ValueKey<String>(
  'twitch-embed-fallback-notice',
);
const ValueKey<String> _retry = ValueKey<String>('twitch-embed-retry');

/// The channel page in a window tall enough to show every Home tile.
Route<void> _channelRoute({
  required TwitchLaunchGate launches,
  Future<TwitchRecordingOutcome> Function(BuildContext, TwitchVod)? tryPlayVod,
  Future<TwitchRecordingOutcome> Function(BuildContext, TwitchClip)?
  tryPlayClip,
  TwitchChannelPlayLive? onPlayLive,
}) => MaterialPageRoute<void>(
  builder: (_) => TwitchChannelPage(
    gate: () => true,
    login: 'creator',
    dataSource: _FakeChannelDataSource(pageData: _liveData()),
    launchGate: launches,
    tryPlayVod: tryPlayVod,
    tryPlayClip: tryPlayClip,
    onPlayLive: onPlayLive ?? (_, _, _) async {},
  ),
);

/// Pushes the channel page over an empty one, so that it can be popped.
Future<NavigatorState> _showChannel(
  WidgetTester tester, {
  required TwitchLaunchGate launches,
  Future<TwitchRecordingOutcome> Function(BuildContext, TwitchVod)? tryPlayVod,
  Future<TwitchRecordingOutcome> Function(BuildContext, TwitchClip)?
  tryPlayClip,
  TwitchChannelPlayLive? onPlayLive,
}) async {
  tester.view.physicalSize = const Size(390, 2400);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(const MaterialApp(home: SizedBox()));
  final NavigatorState navigator = tester.state<NavigatorState>(
    find.byType(Navigator),
  );
  unawaited(
    navigator.push(
      _channelRoute(
        launches: launches,
        tryPlayVod: tryPlayVod,
        tryPlayClip: tryPlayClip,
        onPlayLive: onPlayLive,
      ),
    ),
  );
  await tester.pumpAndSettle();
  return navigator;
}

/// Lets a pushed or popped route finish. The embed's spinner never settles.
Future<void> _pumpRoute(WidgetTester tester) async {
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 500));
  await tester.pump();
}

void main() {
  testWidgets('the tapped tile is busy and no other tap starts a launch', (
    WidgetTester tester,
  ) async {
    final TwitchLaunchGate launches = TwitchLaunchGate();
    final Completer<TwitchRecordingOutcome> answer =
        Completer<TwitchRecordingOutcome>();
    int asked = 0;
    Future<TwitchRecordingOutcome> ask() {
      asked++;
      return answer.future;
    }

    await _showChannel(
      tester,
      launches: launches,
      tryPlayVod: (_, _) => ask(),
      tryPlayClip: (_, _) => ask(),
    );
    expect(find.byKey(_vodBusy), findsNothing);
    await tester.tap(find.text('Day 3 archive'));
    await tester.pump();
    await tester.pump(FushiMotion.short);
    expect(find.byKey(_vodBusy), findsOneWidget);
    expect(find.byKey(_clipBusy), findsNothing);
    expect(find.byKey(_liveBusy), findsNothing);

    await tester.tap(find.text('Day 3 archive'));
    await tester.tap(find.text('Unexpected encounter'));
    await tester.pump();
    expect(asked, 1);

    answer.complete(const TwitchRecordingPlayed());
    await tester.pumpAndSettle();
    expect(find.byKey(_vodBusy), findsNothing);
    expect(launches.value, isNull);
    expect(find.byType(TwitchEmbedPlayerPage), findsNothing);
  });

  testWidgets(
    'a video Twitch cannot play opens the embed with the reason, and Retry '
    'asks again',
    (WidgetTester tester) async {
      installFakeInAppWebViewPlatform();
      int asked = 0;
      await _showChannel(
        tester,
        launches: TwitchLaunchGate(),
        tryPlayVod: (_, _) async {
          asked++;
          return const TwitchRecordingEmbed(
            TwitchOfficialEmbedPlaybackPlan(
              fallbackErrorCode: 'timeout',
              fallbackFromTwitch: true,
            ),
          );
        },
      );
      await tester.tap(find.text('Day 3 archive'));
      await _pumpRoute(tester);
      expect(find.byKey(_fallbackNotice), findsOneWidget);
      expect(
        find.text(
          TwitchText.fallbackNotice(
            customEndpoint: false,
            errorCode: 'timeout',
            fromTwitch: true,
            recording: true,
          ),
        ),
        findsOneWidget,
      );
      expect(asked, 1);

      await tester.tap(find.byKey(_retry));
      await _pumpRoute(tester);
      expect(asked, 2);
      // It failed again, so the embed is back with its reason.
      expect(find.byKey(_fallbackNotice), findsOneWidget);
    },
  );

  testWidgets('the official player opens with no notice and no Retry', (
    WidgetTester tester,
  ) async {
    installFakeInAppWebViewPlatform();
    await _showChannel(
      tester,
      launches: TwitchLaunchGate(),
      tryPlayClip: (_, _) async =>
          const TwitchRecordingEmbed(TwitchOfficialEmbedPlaybackPlan()),
    );
    await tester.tap(find.text('Unexpected encounter'));
    await _pumpRoute(tester);
    expect(find.byType(TwitchEmbedPlayerPage), findsOneWidget);
    expect(find.byKey(_fallbackNotice), findsNothing);
    expect(find.byKey(_retry), findsNothing);
  });

  testWidgets('the live preview is busy while its launch asks', (
    WidgetTester tester,
  ) async {
    final TwitchLaunchGate launches = TwitchLaunchGate();
    final Completer<bool> answer = Completer<bool>();
    int asked = 0;
    await _showChannel(
      tester,
      launches: launches,
      // As `playTwitchLive` does: it asks under the launch gate.
      onPlayLive: (_, String login, _) async {
        await launches.run(twitchLiveLaunchKey(login), () {
          asked++;
          return answer.future;
        });
      },
    );
    final Finder preview = find.byKey(
      const ValueKey<String>('twitch-channel-live-preview'),
    );
    await tester.tap(preview);
    await tester.pump();
    await tester.pump(FushiMotion.short);
    expect(find.byKey(_liveBusy), findsOneWidget);
    await tester.tap(preview);
    await tester.pump();
    expect(asked, 1);

    answer.complete(true);
    await tester.pumpAndSettle();
    expect(find.byKey(_liveBusy), findsNothing);
  });

  testWidgets('a page popped while Twitch is asked opens nothing', (
    WidgetTester tester,
  ) async {
    installFakeInAppWebViewPlatform();
    final TwitchLaunchGate launches = TwitchLaunchGate();
    final Completer<TwitchRecordingOutcome> answer =
        Completer<TwitchRecordingOutcome>();
    final NavigatorState navigator = await _showChannel(
      tester,
      launches: launches,
      tryPlayVod: (_, _) => answer.future,
    );
    await tester.tap(find.text('Day 3 archive'));
    await tester.pump();

    navigator.pop();
    // Still mounted: the route is animating away.
    await tester.pump(const Duration(milliseconds: 100));
    answer.complete(
      const TwitchRecordingEmbed(
        TwitchOfficialEmbedPlaybackPlan(
          fallbackErrorCode: 'timeout',
          fallbackFromTwitch: true,
        ),
      ),
    );
    await _pumpRoute(tester);
    expect(find.byType(TwitchEmbedPlayerPage), findsNothing);
    expect(launches.value, isNull);
    expect(tester.takeException(), isNull);
  });

  testWidgets('a page that left does not hold up the next one', (
    WidgetTester tester,
  ) async {
    final TwitchLaunchGate launches = TwitchLaunchGate();
    final Completer<TwitchRecordingOutcome> first =
        Completer<TwitchRecordingOutcome>();
    final Completer<TwitchRecordingOutcome> second =
        Completer<TwitchRecordingOutcome>();
    int asked = 0;
    Future<TwitchRecordingOutcome> ask() =>
        ++asked == 1 ? first.future : second.future;

    final NavigatorState navigator = await _showChannel(
      tester,
      launches: launches,
      tryPlayVod: (_, _) => ask(),
    );
    await tester.tap(find.text('Day 3 archive'));
    await tester.pump();
    navigator.pop();
    await _pumpRoute(tester);

    // Opened again while the first answer is still out: nothing shows busy, and
    // the same video can be asked for.
    unawaited(
      navigator.push(
        _channelRoute(launches: launches, tryPlayVod: (_, _) => ask()),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.byKey(_vodBusy), findsNothing);
    await tester.tap(find.text('Day 3 archive'));
    await tester.pump();
    await tester.pump(FushiMotion.short);
    expect(asked, 2);
    expect(find.byKey(_vodBusy), findsOneWidget);

    first.complete(const TwitchRecordingPlayed());
    second.complete(const TwitchRecordingPlayed());
    await tester.pumpAndSettle();
    expect(find.byKey(_vodBusy), findsNothing);
    expect(launches.value, isNull);
  });

  testWidgets('an abandoned launch opens nothing and leaves the page ready', (
    WidgetTester tester,
  ) async {
    final TwitchLaunchGate launches = TwitchLaunchGate();
    int asked = 0;
    await _showChannel(
      tester,
      launches: launches,
      tryPlayVod: (_, _) async {
        asked++;
        return const TwitchRecordingAbandoned();
      },
    );
    await tester.tap(find.text('Day 3 archive'));
    await tester.pumpAndSettle();
    expect(find.byType(TwitchEmbedPlayerPage), findsNothing);
    expect(launches.value, isNull);
    await tester.tap(find.text('Day 3 archive'));
    await tester.pumpAndSettle();
    expect(asked, 2);
  });

  testWidgets(
    'live channel page displays header, pins tab strip after scroll, and plays live preview',
    (WidgetTester tester) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);

      String? playedChannel;
      TwitchVod? playedVod;
      TwitchClip? playedClip;
      Uri? openedExternal;
      final _FakeChannelDataSource ds = _FakeChannelDataSource(
        pageData: _liveData(),
        videosPages: _liveData().recentVideos,
        clipsPages: _liveData().featuredClips,
      );

      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData.dark(),
          home: TwitchChannelPage(
            gate: () => true,
            login: 'creator',
            dataSource: ds,
            onPlayLive: (BuildContext _, String login, TwitchStream? __) async {
              playedChannel = login;
            },
            onPlayVod: (BuildContext _, TwitchVod vod) async {
              playedVod = vod;
            },
            onPlayClip: (BuildContext _, TwitchClip clip) async {
              playedClip = clip;
            },
            onOpenExternal: (Uri uri) async {
              openedExternal = uri;
              return true;
            },
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('CreatorLive'), findsOneWidget);
      expect(find.text('LIVE'), findsWidgets);
      expect(find.textContaining('4.9K viewers'), findsOneWidget);
      expect(find.textContaining('2.5M'), findsOneWidget);
      expect(find.text('Tokyo evening walk'), findsOneWidget);

      // Tap Subscribe on Twitch (visible in header at scroll offset 0).
      await tester.tap(
        find.byKey(const ValueKey<String>('twitch-channel-subscribe-button')),
      );
      await tester.pumpAndSettle();
      expect(openedExternal, Uri.parse('https://www.twitch.tv/creator'));

      // Tap live preview -> plays through Task 1 playback chain.
      await tester.tap(
        find.byKey(const ValueKey<String>('twitch-channel-live-preview')),
      );
      await tester.pumpAndSettle();
      expect(playedChannel, 'creator');

      // Scroll down past the channel header: tab strip stays pinned at top!
      await tester.drag(
        find.byKey(const ValueKey<String>('twitch-channel-scroll')),
        const Offset(0, -450),
      );
      await tester.pumpAndSettle();
      final double tabBarTop = tester
          .getTopLeft(
            find.byKey(const ValueKey<String>('twitch-channel-tab-bar')),
          )
          .dy;
      expect(tabBarTop, closeTo(0, 1));

      // Scroll further to reveal streams-by-category section on Home tab.
      await tester.scrollUntilVisible(
        find.text("CreatorLive's streams by category"),
        250,
        scrollable: find
            .descendant(
              of: find.byKey(const ValueKey<String>('twitch-channel-scroll')),
              matching: find.byType(Scrollable),
            )
            .first,
      );
      await tester.pumpAndSettle();
      expect(find.text("CreatorLive's streams by category"), findsOneWidget);

      // Tap "Show All" on Featured Clips -> switches to Clips tab and loads clips.
      await tester.tap(
        find.byKey(const ValueKey<String>('twitch-featured-clips-show-all')),
      );
      await tester.pumpAndSettle();
      expect(ds.clipsCalls, 1);
      expect(find.text('Unexpected encounter'), findsOneWidget);
      await tester.tap(find.text('Unexpected encounter'));
      await tester.pumpAndSettle();
      expect(playedClip?.id, 'BestMomentClip');

      Future<void> tapTab(String keyName) async {
        final Finder tabFinder = find.byKey(ValueKey<String>(keyName));
        await tester.ensureVisible(tabFinder);
        await tester.pumpAndSettle();
        await tester.tap(tabFinder);
        await tester.pumpAndSettle();
      }

      // Switch to Videos tab -> loads and taps VOD.
      await tapTab('twitch-channel-tab-videos');
      expect(ds.videosCalls, 1);
      expect(find.text('Day 3 archive'), findsOneWidget);
      await tester.tap(find.text('Day 3 archive'));
      await tester.pumpAndSettle();
      expect(playedVod?.id, '9001');

      // Switch to Schedule tab -> displays upcoming stream.
      await tapTab('twitch-channel-tab-schedule');
      expect(find.text('Morning study session'), findsOneWidget);
      expect(find.text('Recurring'), findsOneWidget);

      // Switch to About tab -> displays bio and Partner status.
      await tapTab('twitch-channel-tab-about');
      expect(find.text('Twitch Partner'), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'offline channel hides degraded fields cleanly and shows empty schedule state',
    (WidgetTester tester) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);

      final _FakeChannelDataSource ds = _FakeChannelDataSource(
        pageData: _offlineMinimalData(),
      );

      await tester.pumpWidget(
        MaterialApp(
          home: TwitchChannelPage(
            gate: () => true,
            login: 'quiet',
            dataSource: ds,
            onPlayLive: (_, _, _) async {},
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('QuietHost'), findsOneWidget);
      expect(
        find.byKey(const ValueKey<String>('twitch-channel-offline-preview')),
        findsOneWidget,
      );
      expect(find.text('LIVE'), findsNothing);
      expect(find.textContaining('followers'), findsNothing);
      expect(find.text('Recent Broadcasts'), findsNothing);
      expect(
        find.byKey(const ValueKey<String>('twitch-featured-clips-show-all')),
        findsNothing,
      );

      final Finder scheduleTab = find.byKey(
        const ValueKey<String>('twitch-channel-tab-schedule'),
      );
      await tester.ensureVisible(scheduleTab);
      await tester.pumpAndSettle();
      await tester.tap(scheduleTab);
      await tester.pumpAndSettle();
      expect(find.text('No upcoming streams scheduled.'), findsOneWidget);
    },
  );

  testWidgets(
    'follow button calls core, handles Helix unsupported error, and prompts on missing scope',
    (WidgetTester tester) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);

      // 1. Core follow/unfollow succeeds.
      final _FakeChannelDataSource okDs = _FakeChannelDataSource(
        pageData: _liveData(following: false),
      );
      await tester.pumpWidget(
        MaterialApp(
          home: TwitchChannelPage(
            gate: () => true,
            login: 'creator',
            dataSource: okDs,
            onPlayLive: (_, _, _) async {},
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('Follow'), findsOneWidget);
      await tester.tap(
        find.byKey(const ValueKey<String>('twitch-channel-follow-button')),
      );
      await tester.pumpAndSettle();
      expect(okDs.followCalls, 1);
      expect(find.text('Following'), findsOneWidget);
      await tester.tap(
        find.byKey(const ValueKey<String>('twitch-channel-follow-button')),
      );
      await tester.pumpAndSettle();
      expect(okDs.unfollowCalls, 1);
      expect(find.text('Follow'), findsOneWidget);

      // 2. Helix unsupported_by_helix_api surfaces notice with Open Twitch link.
      final _FakeChannelDataSource unsupportedDs = _FakeChannelDataSource(
        pageData: _liveData(following: false),
        followError: const TwitchException('unsupported_by_helix_api'),
      );
      await tester.pumpWidget(
        MaterialApp(
          home: TwitchChannelPage(
            gate: () => true,
            login: 'creator',
            dataSource: unsupportedDs,
            onPlayLive: (_, _, _) async {},
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(
        find.byKey(const ValueKey<String>('twitch-channel-follow-button')),
      );
      await tester.pumpAndSettle();
      expect(unsupportedDs.followCalls, 1);
      expect(
        find.byKey(const ValueKey<String>('twitch-channel-action-notice')),
        findsOneWidget,
      );
      expect(find.text(TwitchText.feedOpenTwitch), findsOneWidget);

      // 3. Missing scope asks for re-sign-in without calling follow.
      int settingsOpened = 0;
      final _FakeChannelDataSource noScopeDs = _FakeChannelDataSource(
        pageData: _liveData(followScopeMissing: true),
        hasFollowScope: false,
      );
      await tester.pumpWidget(
        MaterialApp(
          home: TwitchChannelPage(
            gate: () => true,
            login: 'creator',
            dataSource: noScopeDs,
            onPlayLive: (_, _, _) async {},
            onOpenSettings: () => settingsOpened++,
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(
        find.byKey(const ValueKey<String>('twitch-channel-follow-button')),
      );
      await tester.pumpAndSettle();
      expect(noScopeDs.followCalls, 0);
      expect(find.textContaining('Sign in again'), findsOneWidget);
      await tester.tap(find.text(TwitchText.feedSettings));
      await tester.pumpAndSettle();
      expect(settingsOpened, 1);
    },
  );

  testWidgets(
    'session ended state and compact player channel header work cleanly',
    (WidgetTester tester) async {
      await tester.pumpWidget(
        MaterialApp(
          home: TwitchChannelPage(
            gate: () => true,
            login: 'creator',
            dataSource: _FakeChannelDataSource(pageData: _liveData()),
            onPlayLive: (_, _, _) async {},
            isSessionActive: () => false,
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(
        find.text('Session ended. Return to Twitch to sign in.'),
        findsOneWidget,
      );

      int tapped = 0;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: TwitchPlayerChannelHeader(
              info: const TwitchPlayerChannelInfo(
                login: 'creator',
                displayName: 'CreatorLive',
                title: 'Tokyo evening walk',
                category: 'IRL',
                viewerCount: 4900,
                isPartner: true,
              ),
              onTap: () => tapped++,
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('CreatorLive'), findsOneWidget);
      expect(find.textContaining('4.9K viewers'), findsOneWidget);
      await tester.tap(
        find.byKey(const ValueKey<String>('twitch-player-channel-header')),
      );
      expect(tapped, 1);
    },
  );
}
