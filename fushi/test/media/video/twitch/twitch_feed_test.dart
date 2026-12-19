import 'package:flutter_test/flutter_test.dart';
import 'package:fushi/src/media/video/twitch/twitch_feed_page.dart';
import 'package:fushi/src/media/video/twitch/twitch_stream_card.dart';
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
    final live = find.text('LIVE');
    expect(live, findsOneWidget);
    final badge = find
        .ancestor(of: live, matching: find.byType(DecoratedBox))
        .first;
    expect(
      (tester.widget<DecoratedBox>(badge).decoration as BoxDecoration).color,
      const Color(0xffd50922),
    );
    expect(find.text('12.5K viewers'), findsOneWidget);
    expect(find.text('FR'), findsOneWidget);
    expect(find.text('Travel · Paris'), findsOneWidget);
    await tester.tap(live);
    await tester.pumpAndSettle();
    expect(played, 1);
    expect(profile, 0);
    await tester.tap(find.text('Learner'));
    await tester.pumpAndSettle();
    expect(profile, 1);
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
}
