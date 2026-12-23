// `fushi://twitch` opens the Twitch section, like `fushi://stremio`, and must
// not take the sign-in redirect `fushi://auth/twitch` away from its handler.
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:fushi/src/anki/source_review_navigation.dart';
import 'package:fushi/src/models/home_tab.dart';
import 'package:fushi/src/models/module_id.dart';
import 'package:fushi/src/models/subtab_domain.dart';
import 'package:fushi/src/pages/implementations/browse_page.dart'
    show BrowseTab;
import 'package:fushi/src/platform/app_deep_link.dart';
import 'package:fushi/src/platform/incoming_fushi_link.dart';
import 'package:material_ui/material_ui.dart';

const AppDeepLinkTab _twitchTab = AppDeepLinkTab(
  HomeTab.video,
  module: ModuleId.video,
  subtabDomain: SubtabDomain.video,
  subtabToken: kSubtabGroupTwitch,
);

void main() {
  test('parses the twitch routes', () {
    for (final String scheme in kAppDeepLinkSchemes) {
      for (final String route in <String>['twitch', 'video/twitch']) {
        expect(AppDeepLink.tryParse('$scheme://$route'), _twitchTab);
      }
      expect(AppDeepLink.tryParse('$scheme://twitch/somechannel'), isNull);
    }
  });

  test('leaves the Twitch sign-in redirect to the OAuth handler', () {
    for (final String url in <String>[
      'fushi://auth/twitch?code=abc&state=def',
      'fushi://auth/twitch?error=access_denied&state=def',
    ]) {
      expect(AppDeepLink.tryParse(url), isNull);
      expect(FushiIncomingLink.classify(url), isA<OAuthRedirectIncomingLink>());
    }
  });

  test('the Android manifest registers the twitch host', () {
    expect(
      File('android/app/src/main/AndroidManifest.xml').readAsStringSync(),
      contains(
        r'<data android:scheme="${fushiDeepLinkScheme}" '
        'android:host="twitch" />',
      ),
    );
  });

  Future<(List<HomeTab>, List<(SubtabDomain, String)>)> run(
    WidgetTester tester, {
    required bool twitchAvailable,
  }) async {
    final GlobalKey<NavigatorState> navigator = GlobalKey<NavigatorState>();
    await tester.pumpWidget(
      MaterialApp(
        navigatorKey: navigator,
        home: const Scaffold(body: Text('home')),
      ),
    );
    final List<HomeTab> tabs = <HomeTab>[];
    final List<(SubtabDomain, String)> subtabs = <(SubtabDomain, String)>[];
    await runAppDeepLink(
      _twitchTab,
      visibility: const ModuleVisibility(<ModuleId>{ModuleId.video}),
      onboardingCompleted: true,
      stremioAvailable: false,
      twitchAvailable: twitchAvailable,
      navigator: navigator.currentState,
      selectHomeTab: tabs.add,
      selectSubtab: (SubtabDomain d, String t) => subtabs.add((d, t)),
      selectBrowseTab: (BrowseTab _) {},
      focusDictionarySearch: () {},
      resolveResume: (_) async => null,
      media: ExternalMediaNavigation.forTesting(),
    );
    await tester.pumpAndSettle();
    return (tabs, subtabs);
  }

  testWidgets('opens the Twitch section', (WidgetTester tester) async {
    final (List<HomeTab> tabs, List<(SubtabDomain, String)> subtabs) =
        await run(tester, twitchAvailable: true);
    expect(tabs, <HomeTab>[HomeTab.video]);
    expect(subtabs, <(SubtabDomain, String)>[
      (SubtabDomain.video, kSubtabGroupTwitch),
    ]);
  });

  testWidgets('falls back to the library in a build without Twitch', (
    WidgetTester tester,
  ) async {
    final (List<HomeTab> tabs, List<(SubtabDomain, String)> subtabs) =
        await run(tester, twitchAvailable: false);
    expect(tabs, <HomeTab>[HomeTab.video]);
    expect(subtabs, <(SubtabDomain, String)>[
      (SubtabDomain.video, kSubtabGroupLibrary),
    ]);
  });
}
