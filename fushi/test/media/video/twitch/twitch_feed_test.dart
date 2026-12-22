import 'package:flutter_test/flutter_test.dart';
import 'package:fushi/src/media/video/twitch/twitch_feed_page.dart';
import 'package:fushi/src/media/video/twitch/twitch_prefs.dart';
import 'package:fushi/src/media/video/twitch/twitch_stream_card.dart';
import 'package:fushi/src/utils/components/fushi_floating_chrome.dart';
import 'package:fushi_twitch/fushi_twitch.dart';
import 'package:material_ui/material_ui.dart';

void main() {
  test('only HTTPS Twitch destinations can leave the player', () {
    expect(twitchExternalUri('https://clips.twitch.tv/Sample'), isNotNull);
    expect(twitchExternalUri('https://www.twitch.tv/videos/123'), isNotNull);
    for (final url in [
      'http://twitch.tv',
      'https://twitch.tv.example.org/',
      'https://user@twitch.tv',
      'https://eviltwitch.tv',
      'https://twitch.tv:8080',
    ]) {
      expect(twitchExternalUri(url), isNull);
    }
  });

  testWidgets('stream tile separates playing from opening the profile', (
    tester,
  ) async {
    int played = 0, profile = 0;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Align(
            alignment: Alignment.topLeft,
            child: SizedBox(
              width: 340,
              child: TwitchStreamCard(
                stream: TwitchStream.fromJson({
                  'userName': 'Learner',
                  'title': 'Bonsoir',
                  'language': 'fr',
                  'gameName': 'Travel',
                  'viewerCount': 12500,
                  'tags': ['Paris'],
                }),
                onPlay: () => played++,
                onProfile: () => profile++,
              ),
            ),
          ),
        ),
      ),
    );
    final live = find.byKey(const ValueKey('twitch-live-dot'));
    final badge = tester.widget<DecoratedBox>(live).decoration as BoxDecoration;
    expect(badge.shape, BoxShape.circle);
    expect(badge.color, const Color(0xffed101a));
    final preview = tester.getRect(find.byType(AspectRatio).first);
    expect(preview.width / preview.height, closeTo(16 / 9, 0.001));
    expect(preview.width / (340 - 30), closeTo(0.32, 0.015));
    final dot = tester.getCenter(live);
    expect(dot.dx - preview.left, inInclusiveRange(0, 12));
    expect(preview.bottom - dot.dy, inInclusiveRange(0, 12));
    expect(find.text('12.5K'), findsOneWidget);
    expect(find.text('French'), findsOneWidget);
    expect(find.text('Travel'), findsOneWidget);
    expect(find.text('Paris'), findsOneWidget);
    expect(
      tester.getTopLeft(find.text('Learner')).dx,
      greaterThan(preview.right),
    );
    await tester.tap(live);
    await tester.pumpAndSettle();
    expect(played, 1);
    expect(profile, 0);
    await tester.tap(find.text('Learner'));
    await tester.pumpAndSettle();
    expect(profile, 1);
  });

  testWidgets('wide feed stays vertical and loads avatars once per page', (
    tester,
  ) async {
    final requests = <List<String>>[];
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: TwitchLiveList(
            fetch: (_) async => TwitchPage(
              List.generate(
                100,
                (i) => TwitchStream.fromJson({
                  'userId': '${i % 20}',
                  'userName': 'Channel $i',
                  'title': 'Today',
                  'language': 'de',
                  'tags': ['German', 'Learning'],
                }),
              ),
              null,
            ),
            fetchUsers: (ids) async {
              requests.add(ids);
              return [
                TwitchUser.fromJson({'id': '0', 'broadcasterType': 'partner'}),
              ];
            },
            onPlay: (_) {},
            onProfile: (_) {},
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(requests.single, List.generate(20, (i) => '$i'));
    expect(find.text('Channel 99'), findsNothing);
    final cards = find.byType(TwitchStreamCard);
    expect(tester.widget<TwitchStreamCard>(cards.first).profile?.id, '0');
    // Row hit boxes are contiguous. The padding separates the previews.
    final previews = find.descendant(
      of: cards,
      matching: find.byType(AspectRatio),
    );
    final first = tester.getRect(previews.first);
    final second = tester.getRect(previews.at(1));
    expect(second.left, first.left);
    expect(second.top - first.bottom, closeTo(16, 0.01));
    expect(find.text('German'), findsNWidgets(cards.evaluate().length));
    await tester.drag(find.byType(CustomScrollView), const Offset(0, -500));
    await tester.pumpAndSettle();
    expect(requests, hasLength(1));
  });

  testWidgets('feed header keeps the three entry points and filter action', (
    tester,
  ) async {
    var selected = TwitchFeedTab.following;
    var opened = false;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: StatefulBuilder(
            builder: (_, update) => TwitchFeedTabs(
              tab: selected,
              onSelected: (value) => update(() => selected = value),
              onTools: () => opened = true,
            ),
          ),
        ),
      ),
    );
    expect(find.text('Live Now'), findsOneWidget);
    expect(
      tester.getTopLeft(find.text('Following')).dx,
      lessThan(tester.getTopLeft(find.text('Live')).dx),
    );
    await tester.tap(find.text('Clips'));
    await tester.pumpAndSettle();
    expect(selected, TwitchFeedTab.clips);
    expect(find.text('Live Now'), findsNothing);
    await tester.tap(find.byTooltip('Filters and discovery'));
    expect(opened, isTrue);
  });

  testWidgets('clips use the selected category and discard the old results', (
    tester,
  ) async {
    final calls = <String>[];
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: TwitchClipsList(
            categories: () async => TwitchPage([
              TwitchCategory.fromJson({'id': '1', 'name': 'Travel'}),
              TwitchCategory.fromJson({'id': '2', 'name': 'Music'}),
            ], null),
            clips: (gameId, cursor) async {
              calls.add(gameId);
              return TwitchPage([
                TwitchClip.fromJson({
                  'title': 'Clip $gameId',
                  'url': 'https://clips.twitch.tv/Sample',
                }),
              ], null);
            },
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('Clip 1'), findsOneWidget);
    await tester.tap(find.text('Music'));
    await tester.pumpAndSettle();
    expect(calls, ['1', '2']);
    expect(find.text('Clip 1'), findsNothing);
    expect(find.text('Clip 2'), findsOneWidget);
  });

  testWidgets('quick language toggles preserve the other selections', (
    tester,
  ) async {
    Set<String> selected = {};
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: StatefulBuilder(
            builder: (_, update) => TwitchLanguageFilters(
              selected: selected,
              onChanged: (value) => update(() => selected = value),
            ),
          ),
        ),
      ),
    );
    Future<void> choose(String label) async {
      await tester.tap(find.text(label));
      await tester.pumpAndSettle();
    }

    await choose('English');
    await choose('French');
    expect(selected, {'en', 'fr'});
    await choose('English');
    expect(selected, {'fr'});
    await choose('All languages');
    expect(selected, isEmpty);
  });

  testWidgets(
    'feed scrolls under hidden floating chrome with no empty top band',
    (WidgetTester tester) async {
      tester.view.physicalSize = const Size(360, 800);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);

      final FushiFloatingChromeController chrome =
          FushiFloatingChromeController();
      addTearDown(chrome.dispose);
      const double chromeInset = 96;

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: FushiFloatingChromeScope(
              controller: chrome,
              child: FushiFloatingChromeInset(
                top: chromeInset,
                child: NotificationListener<ScrollNotification>(
                  onNotification: chrome.handleScrollNotification,
                  child: Builder(
                    builder: (BuildContext context) => TwitchLiveList(
                      headerSlivers: <Widget>[
                        SliverToBoxAdapter(
                          child: SizedBox(
                            height: FushiFloatingChromeInset.of(context),
                          ),
                        ),
                        SliverToBoxAdapter(
                          child: TwitchFeedTabs(
                            tab: TwitchFeedTab.live,
                            onSelected: (TwitchFeedTab _) {},
                            onTools: () {},
                          ),
                        ),
                      ],
                      fetch: (_) async => TwitchPage<TwitchStream>(
                        List<TwitchStream>.generate(
                          25,
                          (int i) => TwitchStream.fromJson(<String, Object?>{
                            'userId': '$i',
                            'userLogin': 'channel$i',
                            'userName': 'Channel $i',
                            'title': 'Stream title $i',
                            'gameName': 'Just Chatting',
                            'language': 'en',
                            'viewerCount': 1000 - i,
                          }),
                        ),
                        null,
                      ),
                      fetchUsers: (_) async => const <TwitchUser>[],
                      onPlay: (_) {},
                      onProfile: (_) {},
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // At scroll offset 0, the tab strip sits below the floating chrome inset.
      final double tabsTopAtZero = tester
          .getTopLeft(find.byType(TwitchFeedTabs))
          .dy;
      expect(tabsTopAtZero, closeTo(chromeInset, 1));
      expect(chrome.visible, isTrue);

      // Scroll down far enough to hide the floating chrome and push headers offscreen.
      await tester.drag(find.byType(CustomScrollView), const Offset(0, -350));
      await tester.pumpAndSettle();

      expect(chrome.contentUnderTop, isTrue);
      expect(chrome.visible, isFalse);

      // The first visible stream card reaches into the top region where the
      // chrome used to sit — no empty band remains at the top of the viewport.
      final List<double> cardTops = <double>[
        for (final Element e in find.byType(TwitchStreamCard).evaluate())
          (e.renderObject! as RenderBox).localToGlobal(Offset.zero).dy,
      ]..sort();
      final double firstOnScreenTop = cardTops.firstWhere(
        (double top) => top >= -80,
      );
      expect(
        firstOnScreenTop,
        lessThan(chromeInset),
        reason: 'visible feed items must occupy the top region after scroll',
      );
      expect(tester.takeException(), isNull);
    },
  );
}
