import 'package:flutter_test/flutter_test.dart';
import 'package:fushi/src/media/video/twitch/twitch_channel_page.dart';
import 'package:fushi/src/media/video/twitch/twitch_embed_player_page.dart';
import 'package:fushi/src/media/video/twitch/twitch_live_chat_controller.dart';
import 'package:fushi/src/media/video/twitch/twitch_strings.dart';
import 'package:fushi_twitch/fushi_twitch.dart';
import 'package:material_ui/material_ui.dart';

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

void main() {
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

      // Tap live preview -> plays through Task 1 playback chain.
      await tester.ensureVisible(
        find.byKey(const ValueKey<String>('twitch-channel-live-preview')),
      );
      await tester.pumpAndSettle();
      await tester.tap(
        find.byKey(const ValueKey<String>('twitch-channel-live-preview')),
      );
      await tester.pumpAndSettle();
      expect(playedChannel, 'creator');

      // Tap Subscribe on Twitch -> opens https://www.twitch.tv/creator externally.
      await tester.ensureVisible(
        find.byKey(const ValueKey<String>('twitch-channel-subscribe-button')),
      );
      await tester.pumpAndSettle();
      await tester.tap(
        find.byKey(const ValueKey<String>('twitch-channel-subscribe-button')),
      );
      await tester.pumpAndSettle();
      expect(openedExternal, Uri.parse('https://www.twitch.tv/creator'));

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
        scrollable: find.descendant(
          of: find.byKey(const ValueKey<String>('twitch-channel-scroll')),
          matching: find.byType(Scrollable),
        ).first,
      );
      await tester.pumpAndSettle();
      expect(find.text("CreatorLive's streams by category"), findsOneWidget);

      // Tap "Show All" on Featured Clips -> switches to Clips tab and loads clips.
      await tester.ensureVisible(
        find.byKey(const ValueKey<String>('twitch-featured-clips-show-all')),
      );
      await tester.pumpAndSettle();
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

  testWidgets('follow button calls core, handles Helix unsupported error, and prompts on missing scope', (
    WidgetTester tester,
  ) async {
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
  });

  testWidgets('session ended state and compact player channel header work cleanly', (
    WidgetTester tester,
  ) async {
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
  });
}
