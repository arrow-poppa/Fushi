import 'package:flutter_test/flutter_test.dart';
import 'package:fushi/src/media/video/twitch/twitch_feed_page.dart';
import 'package:fushi/src/media/video/twitch/twitch_language_picker.dart';
import 'package:fushi/src/media/video/twitch/twitch_languages.dart';
import 'package:fushi/src/media/video/twitch/twitch_prefs.dart';
import 'package:fushi/src/media/video/twitch/twitch_stream_card.dart';
import 'package:fushi/src/media/video/twitch/twitch_theme.dart';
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
    final List<(String, TwitchUser?)> played = <(String, TwitchUser?)>[];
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
            onPlay: (TwitchStream s, TwitchUser? u) =>
                played.add((s.userName, u)),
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
    // Playing hands over the profile loaded for the card.
    await tester.tap(previews.first);
    await tester.pumpAndSettle();
    expect(played.single.$1, 'Channel 0');
    expect(played.single.$2?.id, '0');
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

  testWidgets('the Clips header floats over the video as one compact row', (
    tester,
  ) async {
    var selected = TwitchFeedTab.clips;
    var tools = 0;
    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData.light(),
        home: Scaffold(
          backgroundColor: Colors.black,
          body: StatefulBuilder(
            builder: (_, update) => TwitchFeedTabs(
              tab: selected,
              overVideo: true,
              onSelected: (value) => update(() => selected = value),
              onTools: () => tools++,
            ),
          ),
        ),
      ),
    );
    // No heading row: "Clips" is only the selected tab.
    expect(find.text('Clips'), findsOneWidget);
    expect(find.text('Live Now'), findsNothing);
    // White labels whatever the app theme is.
    expect(tester.widget<Text>(find.text('Clips')).style?.color, Colors.white);
    expect(
      tester.widget<Text>(find.text('Live')).style?.color,
      const Color(0xB3FFFFFF),
    );
    // The tools action ends the same row.
    final action = find.byTooltip('Filters and discovery');
    expect(
      tester.getCenter(action).dy,
      closeTo(tester.getCenter(find.text('Clips')).dy, 8),
    );
    expect(
      tester.getCenter(action).dx,
      greaterThan(tester.getCenter(find.text('Clips')).dx),
    );
    await tester.tap(action);
    expect(tools, 1);
    await tester.tap(find.text('Live'));
    await tester.pumpAndSettle();
    expect(selected, TwitchFeedTab.live);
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
      await tester.ensureVisible(find.text(label));
      await tester.pumpAndSettle();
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
                      onPlay: (_, _) {},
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

  testWidgets(
    'language picker sheet searches, pins selected languages, clears and applies',
    (WidgetTester tester) async {
      tester.view.physicalSize = const Size(420, 820);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);

      List<String>? applied;
      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData.dark(),
          home: Scaffold(
            body: TwitchThemeScope(
              child: TwitchLanguagePickerSheet(
                initialSelected: const <String>['pt'],
                onApply: (List<String> next) => applied = next,
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // Portuguese starts pinned in the Selected section above the main list.
      expect(
        find.byKey(const ValueKey<String>('twitch-language-selected-section')),
        findsOneWidget,
      );
      final double selectedTop = tester
          .getTopLeft(
            find.byKey(const ValueKey<String>('twitch-language-row-pt')),
          )
          .dy;
      final double arabicTop = tester
          .getTopLeft(
            find.byKey(const ValueKey<String>('twitch-language-row-ar')),
          )
          .dy;
      expect(
        selectedTop,
        lessThan(arabicTop),
        reason:
            'selected languages must stay pinned above alphabetical entries',
      );

      // Search by native name or code and select Japanese.
      await tester.enterText(
        find.byKey(const ValueKey<String>('twitch-language-search')),
        '日本語',
      );
      await tester.pumpAndSettle();
      expect(
        find.byKey(const ValueKey<String>('twitch-language-row-ja')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey<String>('twitch-language-row-ar')),
        findsNothing,
      );
      await tester.tap(
        find.byKey(const ValueKey<String>('twitch-language-row-ja')),
      );
      await tester.pumpAndSettle();

      // Clear search and verify both Japanese and Portuguese are pinned at top.
      await tester.enterText(
        find.byKey(const ValueKey<String>('twitch-language-search')),
        '',
      );
      await tester.pumpAndSettle();
      final double jaPinnedTop = tester
          .getTopLeft(
            find.byKey(const ValueKey<String>('twitch-language-row-ja')),
          )
          .dy;
      final double bgTop = tester
          .getTopLeft(
            find.byKey(const ValueKey<String>('twitch-language-row-bg')),
          )
          .dy;
      expect(jaPinnedTop, lessThan(bgTop));

      // Apply returns normalized catalog-ordered codes.
      await tester.tap(
        find.byKey(const ValueKey<String>('twitch-language-apply')),
      );
      await tester.pumpAndSettle();
      expect(applied, <String>['ja', 'pt']);

      // Clear resets the draft to All languages and Apply commits empty list.
      await tester.tap(
        find.byKey(const ValueKey<String>('twitch-language-clear')),
      );
      await tester.pumpAndSettle();
      expect(
        find.byKey(const ValueKey<String>('twitch-language-selected-section')),
        findsNothing,
      );
      await tester.tap(
        find.byKey(const ValueKey<String>('twitch-language-apply')),
      );
      await tester.pumpAndSettle();
      expect(applied, isEmpty);
    },
  );

  testWidgets('feed header shows language summary and removable pill chips', (
    WidgetTester tester,
  ) async {
    List<String> selected = <String>['en', 'pt', 'ja', 'es'];
    bool pickerOpened = false;
    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData.dark(),
        home: Scaffold(
          body: TwitchThemeScope(
            child: StatefulBuilder(
              builder: (BuildContext context, StateSetter update) =>
                  TwitchFeedTabs(
                    tab: TwitchFeedTab.live,
                    languages: selected,
                    onSelected: (TwitchFeedTab _) {},
                    onTools: () {},
                    onOpenLanguages: () => pickerOpened = true,
                    onRemoveLanguage: (String code) => update(
                      () => selected = selected
                          .where((String c) => c != code)
                          .toList(),
                    ),
                    onClearLanguages: () =>
                        update(() => selected = const <String>[]),
                  ),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('English, Portuguese +2'), findsOneWidget);
    expect(
      find.byKey(const ValueKey<String>('twitch-active-lang-en')),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey<String>('twitch-active-lang-pt')),
      findsOneWidget,
    );

    // Tapping the header language pill opens the picker.
    await tester.tap(
      find.byKey(const ValueKey<String>('twitch-language-filter-button')),
    );
    expect(pickerOpened, isTrue);

    // Tapping an active language pill removes only that language.
    await tester.tap(
      find.byKey(const ValueKey<String>('twitch-active-lang-pt')),
    );
    await tester.pumpAndSettle();
    expect(selected, <String>['en', 'ja', 'es']);
    expect(find.text('English, Japanese +1'), findsOneWidget);

    // Tapping Clear all resets back to All languages and hides the chip row.
    await tester.tap(
      find.byKey(const ValueKey<String>('twitch-active-lang-clear-all')),
    );
    await tester.pumpAndSettle();
    expect(selected, isEmpty);
    expect(find.text('All languages'), findsOneWidget);
    expect(
      find.byKey(const ValueKey<String>('twitch-active-language-chips')),
      findsNothing,
    );
  });

  testWidgets(
    'Following filters locally across pages while retaining cursor on empty pages',
    (WidgetTester tester) async {
      const List<String> langs = <String>['pt'];
      final List<String?> cursors = <String?>[];
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: TwitchLiveList(
              fetch: (String? cursor) async {
                cursors.add(cursor);
                final TwitchPage<TwitchStream> raw = cursor == null
                    ? TwitchPage<TwitchStream>(<TwitchStream>[
                        TwitchStream.fromJson(<String, Object?>{
                          'userId': '1',
                          'userLogin': 'english_stream',
                          'userName': 'EnglishStream',
                          'title': 'English broadcast',
                          'language': 'en',
                        }),
                      ], 'page-2')
                    : TwitchPage<TwitchStream>(<TwitchStream>[
                        TwitchStream.fromJson(<String, Object?>{
                          'userId': '2',
                          'userLogin': 'brasil_stream',
                          'userName': 'BrasilStream',
                          'title': 'Transmissao ao vivo',
                          'language': 'pt',
                        }),
                      ], null);
                return TwitchPage<TwitchStream>(
                  raw.items
                      .where(
                        (TwitchStream s) =>
                            twitchLanguageAllowed(langs, s.language),
                      )
                      .toList(),
                  raw.cursor,
                );
              },
              fetchUsers: (_) async => const <TwitchUser>[],
              onPlay: (_, _) {},
              onProfile: (_) {},
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // Page 1 had no Portuguese streams, yet pagination cursor is retained.
      expect(cursors, <String?>[null]);
      expect(find.text('EnglishStream'), findsNothing);
      expect(find.text('No matches on this page.'), findsOneWidget);
      expect(find.text('More'), findsOneWidget);

      await tester.tap(find.text('More'));
      await tester.pumpAndSettle();

      expect(cursors, <String?>[null, 'page-2']);
      expect(find.text('BrasilStream'), findsOneWidget);
    },
  );
}
