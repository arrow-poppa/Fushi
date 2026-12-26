import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:fushi/src/media/video/twitch/twitch_prefs.dart';
import 'package:fushi/src/media/video/twitch/twitch_proxy_presets.dart'
    show kTwitchProxyAutomatic;
import 'package:fushi/src/media/video/twitch/twitch_session_hub.dart';
import 'package:fushi/src/media/video/twitch/twitch_settings_playback.dart';
import 'package:fushi/src/media/video/twitch/twitch_strings.dart';
import 'package:fushi/src/media/video/twitch/twitch_web_sign_in.dart';
import 'package:fushi/src/utils/components/fushi_inline_notice.dart';
import 'package:fushi/src/utils/components/glass/fushi_glass_buttons.dart'
    show FushiFilledButton;
import 'package:material_ui/material_ui.dart';

import 'twitch_hub_rig.dart';

// "Watch with my Twitch account" in the playback settings: when it can be
// started, what is asked first, what each outcome says and how it is removed.
// The browser is replaced, so nothing here opens a page.

const ValueKey<String> _card = ValueKey<String>('twitch-web-session');
const ValueKey<String> _refused = ValueKey<String>(
  'twitch-web-session-refused',
);
const ValueKey<String> _outcome = ValueKey<String>('twitch-web-sign-in-result');

const Map<String, String> _official = <String, String>{
  kTwitchPlaybackSourceKey: '"officialPlayer"',
};
const Map<String, String> _proxy = <String, String>{
  kTwitchPlaybackSourceKey: '"proxyPreset"',
  kTwitchProxyPresetKey: '"$kTwitchProxyAutomatic"',
};

const TwitchWebSignInResult _linked = TwitchWebSignInResult(
  TwitchWebSignInStep.link,
  null,
);

/// Stands in for Twitch's page: answers [result], after linking a session when
/// that is what it says.
final class _Browser {
  TwitchWebSignInResult result = _linked;
  int opened = 0;

  /// While set, the page stays open.
  Completer<void>? gate;

  Future<TwitchWebSignInResult> signIn(
    NavigatorState navigator,
    TwitchSessionHub hub,
  ) async {
    opened++;
    await gate?.future;
    if (result.linked) await hub.linkWebSession('not-a-real-session');
    return result;
  }
}

Future<void> _show(
  WidgetTester tester,
  HubRig rig, {
  _Browser? browser,
  Size size = const Size(420, 3000),
}) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(
    MaterialApp(
      home: Scaffold(
        body: SingleChildScrollView(
          child: Padding(
            padding: const EdgeInsets.all(16),
            child: TwitchPlaybackSection(
              hub: rig.hub,
              webSignIn: (browser ?? _Browser()).signIn,
            ),
          ),
        ),
      ),
    ),
  );
  await tester.pump();
}

Future<void> _tap(WidgetTester tester, String text) async {
  final Finder finder = find.text(text);
  await tester.ensureVisible(finder);
  await tester.pump();
  await tester.tap(finder);
  await tester.pumpAndSettle();
}

/// Taps the sign-in and agrees to it.
Future<void> _signIn(WidgetTester tester) async {
  await _tap(tester, TwitchText.webSessionSignIn);
  await _tap(tester, TwitchText.webSessionConfirm);
}

FushiInlineNotice _noticeOf(WidgetTester tester, Key key) =>
    tester.widget<FushiInlineNotice>(find.byKey(key));

/// A hub whose worker is up and signed in to Fushi's Twitch account.
Future<HubRig> _signedIn({Map<String, String>? prefs}) async {
  final HubRig rig = hubRig(restored: kStoredSession, prefs: prefs);
  await rig.hub.prepare(rig.database);
  await rig.hub.ensureReady();
  return rig;
}

void main() {
  group('off', () {
    testWidgets('is the default: it says what it is, what it risks and what it '
        'does to the browser', (WidgetTester tester) async {
      final HubRig rig = await _signedIn();
      await _show(tester, rig);
      expect(
        find.descendant(
          of: find.byKey(_card),
          matching: find.text(TwitchText.webSessionTitle),
        ),
        findsOneWidget,
      );
      expect(find.text(TwitchText.webSessionOff), findsOneWidget);
      expect(find.text(TwitchText.webSessionOn), findsNothing);
      for (final String text in <String>[
        TwitchText.webSessionAbout,
        TwitchText.webSessionRisk,
        TwitchText.webSessionBrowserNote,
      ]) {
        expect(find.text(text), findsOneWidget);
      }
      expect(find.text(TwitchText.webSessionSignIn), findsOneWidget);
      expect(find.text(TwitchText.webSessionRemove), findsNothing);
      expect(rig.client.count('web_session_link'), 0);
    });

    test('is described without promising that the ads go away', () {
      expect(TwitchText.webSessionAbout, startsWith('Optional, and off'));
      expect(TwitchText.webSessionAbout, contains('may play without ads'));
      expect(TwitchText.webSessionAbout, contains('Twitch decides that'));
      expect(TwitchText.webSessionAbout, contains('not confirmed'));
      expect(TwitchText.webSessionRisk, contains('in a browser'));
      expect(TwitchText.webSessionRisk, contains('stop working at any time'));
      expect(TwitchText.webSessionRisk, contains('never to a proxy'));
    });

    testWidgets('needs the account in Fushi first', (
      WidgetTester tester,
    ) async {
      final HubRig rig = hubRig();
      await rig.hub.prepare(rig.database);
      await rig.hub.ensureReady();
      await _show(tester, rig);
      expect(rig.hub.sessionState, TwitchSessionState.signedOut);
      expect(find.text(TwitchText.webSessionNeedsAccount), findsOneWidget);
      expect(find.text(TwitchText.webSessionSignIn), findsNothing);
    });

    testWidgets('cannot be started under the official player, and can again '
        'under another source', (WidgetTester tester) async {
      final HubRig rig = await _signedIn(prefs: _official);
      await _show(tester, rig);
      expect(find.text(TwitchText.webSessionOfficialNote), findsOneWidget);
      expect(find.text(TwitchText.webSessionSignIn), findsNothing);

      await rig.hub.setPlaybackSource(TwitchPlaybackSource.twitch);
      await tester.pumpAndSettle();
      expect(find.text(TwitchText.webSessionOfficialNote), findsNothing);
      expect(find.text(TwitchText.webSessionSignIn), findsOneWidget);
    });
  });

  group('not known', () {
    testWidgets('while no worker has read what is saved: neither on nor off, '
        'and nothing is started by itself', (WidgetTester tester) async {
      final HubRig rig = hubRig(restored: kStoredSession);
      await rig.hub.prepare(rig.database);
      await _show(tester, rig);
      expect(rig.clients, isEmpty);
      expect(find.text(TwitchText.webSessionUnknown), findsOneWidget);
      expect(find.text(TwitchText.webSessionOff), findsNothing);
      expect(find.text(TwitchText.webSessionOn), findsNothing);
      expect(find.text(TwitchText.webSessionNeedsAccount), findsNothing);
      expect(find.text(TwitchText.webSessionSignIn), findsNothing);

      final Completer<void> starting = rig.holdStart();
      await tester.tap(find.text(TwitchText.webSessionCheck));
      await tester.pump();
      await tester.pump();
      expect(rig.hub.status, TwitchHubStatus.starting);
      expect(find.text(TwitchText.webSessionChecking), findsOneWidget);
      expect(find.text(TwitchText.webSessionNeedsAccount), findsNothing);
      expect(find.text(TwitchText.webSessionSignIn), findsNothing);

      starting.complete();
      await tester.pumpAndSettle();
      expect(find.text(TwitchText.webSessionOff), findsOneWidget);
      expect(find.text(TwitchText.webSessionSignIn), findsOneWidget);
    });

    testWidgets('because Twitch could not start: what is saved can still be '
        'removed', (WidgetTester tester) async {
      final HubRig rig = hubRig()..failStarts('native');
      await rig.webSessionVault.write('saved');
      await rig.hub.prepare(rig.database);
      await _show(tester, rig);
      await _tap(tester, TwitchText.webSessionCheck);
      expect(rig.hub.status, TwitchHubStatus.failed);
      expect(find.text(TwitchText.errorFor('native')), findsOneWidget);
      expect(find.text(TwitchText.webSessionUnknown), findsOneWidget);

      await _tap(tester, TwitchText.webSessionRemoveSaved);
      expect(await rig.webSessionVault.read(), isNull);
      expect(find.text(TwitchText.webSessionRemoved), findsOneWidget);
      expect(find.text(TwitchText.errorFor('native')), findsNothing);
    });

    testWidgets('because Twitch is turned off: there is nothing to check, and '
        'removing starts nothing', (WidgetTester tester) async {
      final HubRig rig = hubRig(
        prefs: const <String, String>{kTwitchActiveKey: 'false'},
      );
      await rig.webSessionVault.write('saved');
      await rig.hub.prepare(rig.database);
      await _show(tester, rig);
      expect(rig.hub.canStart, isFalse);
      expect(find.text(TwitchText.webSessionNeedsTwitch), findsOneWidget);
      expect(find.text(TwitchText.webSessionCheck), findsNothing);
      expect(find.text(TwitchText.webSessionSignIn), findsNothing);

      await _tap(tester, TwitchText.webSessionRemoveSaved);
      expect(await rig.webSessionVault.read(), isNull);
      expect(rig.clients, isEmpty);
    });
  });

  group('signing in', () {
    testWidgets('asks first, and does nothing when the answer is no', (
      WidgetTester tester,
    ) async {
      final HubRig rig = await _signedIn();
      final _Browser browser = _Browser();
      await _show(tester, rig, browser: browser);
      await _tap(tester, TwitchText.webSessionSignIn);
      expect(find.text(TwitchText.webSessionConfirmTitle), findsOneWidget);
      expect(find.text(TwitchText.webSessionConfirmBody), findsOneWidget);
      expect(browser.opened, 0, reason: 'the question comes first');

      await _tap(tester, TwitchText.webSessionConfirmCancel);
      expect(find.text(TwitchText.webSessionConfirmTitle), findsNothing);
      expect(browser.opened, 0);
      expect(find.byKey(_outcome), findsNothing);
      expect(find.text(TwitchText.webSessionOff), findsOneWidget);
    });

    test('is asked about with what it deletes, who gets the session and how to '
        'undo it', () {
      expect(
        TwitchText.webSessionConfirmBody,
        allOf(
          contains('built-in browser'),
          contains('cookies are deleted'),
          contains('only to Twitch'),
          contains('remove it at any time'),
        ),
      );
    });

    testWidgets('that succeeds turns it on', (WidgetTester tester) async {
      final HubRig rig = await _signedIn();
      final _Browser browser = _Browser();
      await _show(tester, rig, browser: browser);
      await _signIn(tester);
      expect(browser.opened, 1);
      expect(rig.hub.webSession, isNotNull);
      expect(find.text(TwitchText.webSessionOn), findsOneWidget);
      expect(
        find.text(TwitchText.webSessionLinkedAs('viewer')),
        findsOneWidget,
      );
      final FushiInlineNotice notice = _noticeOf(tester, _outcome);
      expect(notice.severity, FushiNoticeSeverity.success);
      expect(notice.message, TwitchText.webSignInLinked);
      expect(find.text(TwitchText.webSessionSignIn), findsNothing);
    });

    testWidgets('runs one at a time, and outlives its page', (
      WidgetTester tester,
    ) async {
      final HubRig rig = await _signedIn();
      final Completer<void> open = Completer<void>();
      final _Browser browser = _Browser()..gate = open;
      await _show(tester, rig, browser: browser);
      await _tap(tester, TwitchText.webSessionSignIn);
      await tester.tap(find.text(TwitchText.webSessionConfirm));
      // The page is open: the card is busy, so this cannot settle.
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));
      expect(browser.opened, 1);
      expect(
        tester
            .widget<FushiFilledButton>(
              find.widgetWithText(
                FushiFilledButton,
                TwitchText.webSessionSignIn,
              ),
            )
            .onPressed,
        isNull,
      );

      // The settings are left before it answers.
      await tester.pumpWidget(const SizedBox.shrink());
      open.complete();
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(rig.hub.webSession, isNotNull);
    });

    testWidgets('that fails says why, and can be tried again', (
      WidgetTester tester,
    ) async {
      final HubRig rig = await _signedIn();
      final _Browser browser = _Browser();
      await _show(tester, rig, browser: browser);
      const List<TwitchWebSignInResult> results = <TwitchWebSignInResult>[
        TwitchWebSignInResult(
          TwitchWebSignInStep.clearAfter,
          'cookies_not_cleared',
        ),
        TwitchWebSignInResult(TwitchWebSignInStep.link, 'account_mismatch'),
        TwitchWebSignInResult(TwitchWebSignInStep.page, 'cancelled'),
        TwitchWebSignInResult(
          TwitchWebSignInStep.page,
          'cancelled_before_load',
        ),
        TwitchWebSignInResult(TwitchWebSignInStep.page, 'page_load_failed'),
      ];
      for (final TwitchWebSignInResult result in results) {
        browser.result = result;
        await _signIn(tester);
        final (FushiNoticeSeverity severity, String text) =
            describeTwitchWebSignIn(result);
        expect(find.text(text), findsOneWidget, reason: '$result');
        expect(_noticeOf(tester, _outcome).severity, severity);
        expect(find.text(TwitchText.webSessionOff), findsOneWidget);
        expect(find.text(TwitchText.webSessionSignIn), findsOneWidget);
      }
      expect(browser.opened, results.length);

      await _tap(tester, TwitchText.dismiss);
      expect(find.byKey(_outcome), findsNothing);
    });
  });

  group('each outcome', () {
    String textOf(
      TwitchWebSignInStep step,
      String? code, {
      int cookiesLeft = 0,
    }) => describeTwitchWebSignIn(
      TwitchWebSignInResult(step, code, cookiesLeft: cookiesLeft),
    ).$2;

    test('has words of its own, with the step and the code for a report', () {
      const List<(TwitchWebSignInStep, String)> failures =
          <(TwitchWebSignInStep, String)>[
            (TwitchWebSignInStep.start, 'official_player'),
            (TwitchWebSignInStep.start, 'signed_out'),
            (TwitchWebSignInStep.start, 'busy'),
            (TwitchWebSignInStep.browser, 'browser_unavailable'),
            (TwitchWebSignInStep.clearBefore, 'cookies_not_cleared'),
            (TwitchWebSignInStep.mark, 'internal'),
            (TwitchWebSignInStep.page, 'cancelled'),
            (TwitchWebSignInStep.page, 'cancelled_before_load'),
            (TwitchWebSignInStep.page, 'page_load_failed'),
            (TwitchWebSignInStep.page, 'page_crashed'),
            (TwitchWebSignInStep.page, 'page_failed'),
            (TwitchWebSignInStep.token, 'token_missing'),
            (TwitchWebSignInStep.token, 'token_unusable'),
            (TwitchWebSignInStep.clearAfter, 'cookies_not_cleared'),
            (TwitchWebSignInStep.link, 'account_mismatch'),
            (TwitchWebSignInStep.link, 'authorization_required'),
            (TwitchWebSignInStep.link, 'unauthorized'),
            (TwitchWebSignInStep.link, 'worker_crashed'),
            (TwitchWebSignInStep.link, 'storage'),
            (TwitchWebSignInStep.link, 'timeout'),
          ];
      final Set<String> sentences = <String>{};
      for (final (TwitchWebSignInStep step, String code) in failures) {
        final String text = textOf(step, code);
        final String where = ' (${step.name}: $code)';
        if (code == 'cancelled') {
          expect(text, isNot(contains('(')), reason: 'nothing went wrong');
        } else {
          expect(text, endsWith(where));
        }
        sentences.add(text.replaceFirst(where, ''));
      }
      expect(sentences, hasLength(failures.length));
      expect(
        sentences,
        isNot(contains(TwitchText.errorFor(TwitchText.unexpected))),
      );
    });

    test('of a clean-up says what is known: after the page the sign-in may '
        'still be there and is tried again, before it there was no page', () {
      for (final String code in <String>['cookies_not_cleared', 'internal']) {
        final (
          FushiNoticeSeverity severity,
          String text,
        ) = describeTwitchWebSignIn(
          TwitchWebSignInResult(TwitchWebSignInStep.clearAfter, code),
        );
        expect(severity, FushiNoticeSeverity.warning);
        expect(text, startsWith(TwitchText.webSignInNotCleared));

        final String before = textOf(TwitchWebSignInStep.clearBefore, code);
        expect(before, startsWith(TwitchText.webSignInNotOpened));
        expect(before, isNot(contains('next time')));
      }
      expect(TwitchText.webSignInNotCleared, contains('was not used'));
      expect(TwitchText.webSignInNotCleared, contains('next time'));
    });

    test('counts the cookies that stayed, whether it worked or not', () {
      expect(
        textOf(TwitchWebSignInStep.link, null, cookiesLeft: 1),
        '${TwitchText.webSignInLinked} ${TwitchText.webSignInCookiesLeft(1)}',
      );
      expect(
        textOf(TwitchWebSignInStep.page, 'cancelled', cookiesLeft: 3),
        contains(TwitchText.webSignInCookiesLeft(3)),
      );
      expect(TwitchText.webSignInCookiesLeft(3), startsWith('3 '));
      expect(textOf(TwitchWebSignInStep.link, null), isNot(contains('cookie')));
    });

    test('that is the user leaving is no error', () {
      FushiNoticeSeverity of(String code) => describeTwitchWebSignIn(
        TwitchWebSignInResult(TwitchWebSignInStep.page, code),
      ).$1;
      expect(of('cancelled'), FushiNoticeSeverity.info);
      expect(of('cancelled_before_load'), FushiNoticeSeverity.info);
      expect(of('page_load_failed'), FushiNoticeSeverity.error);
    });
  });

  group('on', () {
    testWidgets('it can be removed', (WidgetTester tester) async {
      final HubRig rig = await _signedIn();
      await rig.hub.linkWebSession('not-a-real-session');
      await _show(tester, rig);
      expect(find.text(TwitchText.webSessionOn), findsOneWidget);
      expect(find.text(TwitchText.webSessionRemoveNote), findsOneWidget);
      expect(find.text(TwitchText.webSessionProxyNote), findsNothing);

      await _tap(tester, TwitchText.webSessionRemove);
      expect(rig.client.count('web_session_clear'), 1);
      expect(rig.hub.webSession, isNull);
      expect(find.text(TwitchText.webSessionOff), findsOneWidget);
      expect(find.text(TwitchText.webSessionRemoved), findsOneWidget);
    });

    testWidgets('it can be removed under the official player too', (
      WidgetTester tester,
    ) async {
      final HubRig rig = await _signedIn(prefs: _official);
      await rig.hub.linkWebSession('not-a-real-session');
      await _show(tester, rig);
      expect(
        find.text(TwitchText.webSessionOfficialLinkedNote),
        findsOneWidget,
      );
      expect(find.text(TwitchText.webSessionSignIn), findsNothing);
      await _tap(tester, TwitchText.webSessionRemove);
      expect(rig.client.count('web_session_clear'), 1);
      expect(find.text(TwitchText.webSessionOff), findsOneWidget);
      expect(find.text(TwitchText.webSessionSignIn), findsNothing);
    });

    testWidgets('behind a proxy it says when it is used', (
      WidgetTester tester,
    ) async {
      final HubRig rig = await _signedIn(prefs: _proxy);
      await rig.hub.linkWebSession('not-a-real-session');
      await _show(tester, rig, size: const Size(420, 6000));
      expect(find.text(TwitchText.webSessionProxyNote), findsOneWidget);
    });
  });

  group('refused by Twitch', () {
    testWidgets('it says so, until it is dismissed', (
      WidgetTester tester,
    ) async {
      final HubRig rig = await _signedIn();
      await _show(tester, rig);
      await _signIn(tester);
      expect(find.text(TwitchText.webSignInLinked), findsOneWidget);

      rig.client.dropWebSession('rejected');
      await tester.pumpAndSettle();
      expect(_noticeOf(tester, _refused).message, TwitchText.webSessionRefused);
      expect(find.text(TwitchText.webSessionOff), findsOneWidget);
      expect(
        find.byKey(_outcome),
        findsNothing,
        reason: 'the sign-in that worked is over',
      );
      expect(find.text(TwitchText.webSessionSignIn), findsOneWidget);

      await _tap(tester, TwitchText.dismiss);
      expect(find.byKey(_refused), findsNothing);
      expect(
        rig.hub.takeWebSessionRejection(),
        isFalse,
        reason: 'whoever read it here need not be told by a player',
      );
    });

    testWidgets('it still says so after a player did, and until a sign-in '
        'works', (WidgetTester tester) async {
      final HubRig rig = await _signedIn();
      await rig.hub.linkWebSession('not-a-real-session');
      rig.client.dropWebSession('rejected');
      expect(rig.hub.takeWebSessionRejection(), isTrue);

      final _Browser browser = _Browser()
        ..result = const TwitchWebSignInResult(
          TwitchWebSignInStep.page,
          'cancelled',
        );
      await _show(tester, rig, browser: browser);
      expect(find.byKey(_refused), findsOneWidget);
      await _signIn(tester);
      expect(find.byKey(_refused), findsOneWidget);
      expect(find.byKey(_outcome), findsOneWidget);

      browser.result = _linked;
      await _signIn(tester);
      expect(find.byKey(_refused), findsNothing);
      expect(find.text(TwitchText.webSessionOn), findsOneWidget);
    });

    testWidgets('a session the account took with it is not reported as '
        'refused', (WidgetTester tester) async {
      final HubRig rig = await _signedIn();
      await rig.hub.linkWebSession('not-a-real-session');
      await _show(tester, rig);
      rig.client.dropWebSession('account');
      await tester.pumpAndSettle();
      expect(find.byKey(_refused), findsNothing);
      expect(find.text(TwitchText.webSessionOff), findsOneWidget);
    });
  });

  testWidgets('everything fits a narrow phone', (WidgetTester tester) async {
    const Size phone = Size(360, 640);
    final HubRig rig = await _signedIn();
    final _Browser browser = _Browser()
      ..result = const TwitchWebSignInResult(
        TwitchWebSignInStep.clearAfter,
        'cookies_not_cleared',
        cookiesLeft: 12,
      );
    await _show(tester, rig, browser: browser, size: phone);
    // An overflow is reported as an exception.
    await _tap(tester, TwitchText.webSessionSignIn);
    expect(tester.takeException(), isNull, reason: 'the question');
    await _tap(tester, TwitchText.webSessionConfirm);
    expect(find.byKey(_outcome), findsOneWidget);
    expect(tester.takeException(), isNull, reason: 'the longest outcome');
    browser.result = _linked;
    await _signIn(tester);
    expect(find.text(TwitchText.webSessionOn), findsOneWidget);
    expect(tester.takeException(), isNull, reason: 'on');
  });
}
