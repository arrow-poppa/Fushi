import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:fushi/i18n/strings.g.dart';
import 'package:fushi/src/media/video/twitch/twitch_prefs.dart';
import 'package:fushi/src/media/video/twitch/twitch_web_sign_in.dart';
import 'package:fushi/src/media/video/twitch/twitch_web_sign_in_page.dart';
import 'package:material_ui/material_ui.dart';

import 'twitch_hub_rig.dart';

const ValueKey<String> _close = ValueKey<String>('twitch-web-sign-in-close');
const ValueKey<String> _done = ValueKey<String>('twitch-web-sign-in-done');
const ValueKey<String> _host = ValueKey<String>('twitch-web-sign-in-host');
const ValueKey<String> _reload = ValueKey<String>('twitch-web-sign-in-reload');

/// A browser that is signed in or not.
final class _Jar implements TwitchWebCookieJar {
  bool signedIn = false;
  bool broken = false;

  /// The hosts whose cookies were asked for.
  final Set<String> asked = <String>{};

  @override
  bool get oneHostHasNoDomain => true;

  @override
  Future<List<TwitchWebCookie>> list(Uri address) async {
    if (broken) throw StateError('no store');
    asked.add(address.host);
    return <TwitchWebCookie>[
      if (signedIn) (name: 'auth-token', domain: '.twitch.tv', path: '/'),
    ];
  }

  @override
  Future<String?> value(Uri address, TwitchWebCookie cookie) async =>
      signedIn ? 'canary0123456789canary01234567' : null;

  @override
  Future<void> delete(
    Uri address, {
    required String name,
    required String path,
    required String? domain,
  }) async => signedIn = false;
}

/// In place of the platform WebView: says when it is taken down.
class _StubWebView extends StatefulWidget {
  const _StubWebView({required this.onGone});

  final VoidCallback onGone;

  @override
  State<_StubWebView> createState() => _StubWebViewState();
}

class _StubWebViewState extends State<_StubWebView> {
  @override
  void dispose() {
    widget.onGone();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => const SizedBox.expand();
}

/// The page, open on a phone over a home screen.
final class _Rig {
  _Rig(this.navigator, this.jar);

  final NavigatorState navigator;
  final _Jar jar;
  late TwitchWebViewEvents events;

  /// What happened, in order: the WebView gone, then the end of the page.
  final List<Object> log = <Object>[];

  static Future<_Rig> open(WidgetTester tester) async {
    tester.view.physicalSize = const Size(360, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      const MaterialApp(home: Scaffold(body: Text('home'))),
    );
    final _Rig rig = _Rig(
      tester.state<NavigatorState>(find.byType(Navigator)),
      _Jar(),
    );
    unawaited(
      showTwitchWebSignInPage(
        rig.navigator,
        (BuildContext _, ValueChanged<TwitchWebPageEnd> onEnd) =>
            TwitchWebSignInPage(
              cookies: TwitchWebCookies(rig.jar),
              onEnd: onEnd,
              webViewBuilder: (BuildContext _, TwitchWebViewEvents events) {
                rig.events = events;
                return _StubWebView(onGone: () => rig.log.add('gone'));
              },
            ),
      ).then(rig.log.add),
    );
    await tester.pumpAndSettle();
    expect(find.byType(TwitchWebSignInPage), findsOneWidget);
    return rig;
  }
}

final Uri _login = Uri.parse('https://www.twitch.tv/login');
final Uri _passport = Uri.parse('https://passport.twitch.tv/check');

void main() {
  testWidgets('the header shows the host the browser is really on', (
    WidgetTester tester,
  ) async {
    final _Rig rig = await _Rig.open(tester);
    String shown() => tester.widget<Text>(find.byKey(_host)).data!;
    expect(shown(), isEmpty, reason: 'nothing is claimed before it says so.');
    expect(find.text(t.twitch_web_sign_in_hint), findsOneWidget);

    rig.events.moved(_login);
    await tester.pumpAndSettle();
    expect(shown(), 'www.twitch.tv');

    rig.events.moved(_passport);
    await tester.pumpAndSettle();
    expect(shown(), 'passport.twitch.tv');

    // A redirect that only reports its end.
    rig.events.loaded(Uri.parse('https://verify.twitch.tv/check'));
    await tester.pumpAndSettle();
    expect(shown(), 'verify.twitch.tv');
    expect(rig.jar.asked, contains('verify.twitch.tv'));

    // The end of a host says whose it is, so a long one is not cut.
    final double line = tester.getSize(find.byKey(_host)).height;
    rig.events.moved(Uri.parse('https://${'a-long-name.' * 8}twitch.tv/login'));
    await tester.pumpAndSettle();
    expect(tester.getSize(find.byKey(_host)).height, greaterThan(line));
    expect(tester.widget<Text>(find.byKey(_host)).maxLines, isNull);
    expect(tester.takeException(), isNull);
    expect(rig.log, isEmpty);
  });

  testWidgets('it closes by itself once the session is there, the browser '
      'first', (WidgetTester tester) async {
    final _Rig rig = await _Rig.open(tester);
    rig.events
      ..moved(_login)
      ..loaded(_login);
    await tester.pumpAndSettle();
    expect(rig.log, isEmpty);

    rig.jar.signedIn = true;
    rig.events.moved(Uri.parse('https://www.twitch.tv/'));
    await tester.pumpAndSettle();
    expect(rig.log, <Object>['gone', TwitchWebPageEnd.signedIn]);
    expect(find.text('home'), findsOneWidget);
  });

  testWidgets('Done without a session says so and stays', (
    WidgetTester tester,
  ) async {
    final _Rig rig = await _Rig.open(tester);
    rig.events.loaded(_login);
    await tester.tap(find.byKey(_done));
    await tester.pumpAndSettle();
    expect(find.text(t.twitch_web_sign_in_not_yet), findsOneWidget);
    expect(rig.log, isEmpty);

    rig.jar.signedIn = true;
    await tester.tap(find.byKey(_done));
    await tester.pumpAndSettle();
    expect(rig.log, <Object>['gone', TwitchWebPageEnd.signedIn]);
  });

  testWidgets('leaving tells whether a page was ever shown', (
    WidgetTester tester,
  ) async {
    _Rig rig = await _Rig.open(tester);
    await tester.tap(find.byKey(_close));
    await tester.pumpAndSettle();
    expect(rig.log, <Object>['gone', TwitchWebPageEnd.closedBeforeLoad]);

    rig = await _Rig.open(tester);
    rig.events.loaded(_login);
    // The system's back button, on the first page.
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(rig.log, <Object>['gone', TwitchWebPageEnd.closed]);
  });

  testWidgets('a page that did not load is told until the window moves on', (
    WidgetTester tester,
  ) async {
    final _Rig rig = await _Rig.open(tester);
    final Finder notice = find.text(t.twitch_web_sign_in_load_failed);
    // The order Android reports an HTTP error in.
    rig.events
      ..failed(_login)
      ..moved(_login)
      ..loaded(_login);
    await tester.pumpAndSettle();
    expect(notice, findsOneWidget);
    expect(tester.takeException(), isNull);

    await tester.tap(find.byKey(_reload));
    await tester.pumpAndSettle();
    expect(notice, findsNothing);

    rig.events.failed(_login);
    await tester.pumpAndSettle();
    expect(notice, findsOneWidget);
    rig.events.moved(_passport);
    await tester.pumpAndSettle();
    expect(notice, findsNothing);

    rig.events.failed(null);
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(_close));
    await tester.pumpAndSettle();
    expect(rig.log, <Object>['gone', TwitchWebPageEnd.loadFailed]);
  });

  testWidgets('a dead browser and an unreadable store close it', (
    WidgetTester tester,
  ) async {
    _Rig rig = await _Rig.open(tester);
    rig.events.crashed();
    await tester.pumpAndSettle();
    expect(rig.log, <Object>['gone', TwitchWebPageEnd.crashed]);

    rig = await _Rig.open(tester);
    rig.jar.broken = true;
    rig.events.loaded(_login);
    await tester.pumpAndSettle();
    expect(rig.log, <Object>['gone', TwitchWebPageEnd.failed]);
  });

  testWidgets('it ends under another page, and when somebody closes it', (
    WidgetTester tester,
  ) async {
    _Rig rig = await _Rig.open(tester);
    unawaited(
      rig.navigator.push(
        MaterialPageRoute<void>(
          builder: (BuildContext _) => const Scaffold(body: Text('above')),
        ),
      ),
    );
    await tester.pumpAndSettle();
    rig.jar.signedIn = true;
    rig.events.loaded(_login);
    await tester.pumpAndSettle();
    expect(rig.log, <Object>['gone', TwitchWebPageEnd.signedIn]);
    expect(find.text('above'), findsOneWidget, reason: 'only its own route.');

    rig = await _Rig.open(tester);
    rig.navigator.popUntil((Route<dynamic> route) => route.isFirst);
    await tester.pumpAndSettle();
    expect(rig.log, <Object>['gone', TwitchWebPageEnd.closed]);
  });

  testWidgets('no page opens when the sign-in would lead nowhere', (
    WidgetTester tester,
  ) async {
    await tester.pumpWidget(const MaterialApp(home: Text('home')));
    final NavigatorState navigator = tester.state<NavigatorState>(
      find.byType(Navigator),
    );
    Future<String?> refusal(HubRig rig, {bool attach = true}) async {
      if (attach) await rig.hub.prepare(rig.database);
      TwitchWebSignInResult? result;
      unawaited(
        signInToTwitchWeb(
          navigator,
          rig.hub,
        ).then((TwitchWebSignInResult value) => result = value),
      );
      await tester.pumpAndSettle();
      expect(find.byType(TwitchWebSignInPage), findsNothing);
      expect(result!.step, TwitchWebSignInStep.start);
      expect(rig.hub.webSignIn.lastResult, same(result));
      return result!.code;
    }

    expect(await refusal(hubRig(), attach: false), 'not_attached');
    expect(await refusal(hubRig()), 'signed_out');
    expect(
      await refusal(
        hubRig(
          restored: kStoredSession,
          prefs: <String, String>{
            kTwitchPlaybackSourceKey: encodeTwitchString(
              TwitchPlaybackSource.officialPlayer.storageName,
            ),
          },
        ),
      ),
      'official_player',
    );
  });
}
