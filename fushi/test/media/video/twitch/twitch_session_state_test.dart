import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:fushi/src/media/video/twitch/twitch_clips_pager.dart';
import 'package:fushi/src/media/video/twitch/twitch_feed_page.dart';
import 'package:fushi/src/media/video/twitch/twitch_live_tab.dart';
import 'package:fushi/src/media/video/twitch/twitch_prefs.dart';
import 'package:fushi/src/media/video/twitch/twitch_session_hub.dart';
import 'package:fushi/src/media/video/twitch/twitch_settings_account.dart';
import 'package:fushi/src/media/video/twitch/twitch_sign_in_panel.dart';
import 'package:fushi/src/media/video/twitch/twitch_strings.dart';
import 'package:fushi/src/utils/components/glass/fushi_glass_buttons.dart'
    show FushiFilledButton;
import 'package:fushi_twitch/fushi_twitch.dart'
    show TwitchAuthState, TwitchClient;
import 'package:material_ui/material_ui.dart';

import '../../../helpers/source_guard.dart' show maskComments;
import 'twitch_hub_rig.dart';

// The session is read by the native worker while it starts, so until a worker
// is ready it is NOT KNOWN, which is not the same as signed out. These tests pin
// that from the hub (the tri-state) up to what the user sees: the Twitch tab
// must never invite a signed-in user to sign in while their worker is still
// starting (or starting again after a crash).

const ValueKey<String> _loading = ValueKey<String>('twitch-feed-loading');
const ValueKey<String> _signInPanel = ValueKey<String>('twitch-sign-in-panel');
const ValueKey<String> _startFailure = ValueKey<String>(
  'twitch-feed-start-failure',
);

// Another valid Client ID: switching to it shuts the running worker down.
const String _otherClientId = 'zyxwvu9876543210';

Future<void> _noPlay(
  BuildContext context, {
  required TwitchClient client,
  required String channel,
  required String title,
  String? broadcasterId,
  String? thumbnail,
  required String latencyProfile,
  Object? channelInfo,
  VoidCallback? onOpenChannel,
}) async {}

void _phone(WidgetTester tester) {
  tester.view.physicalSize = const Size(400, 900);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
}

Widget _tab(HubRig rig, {bool active = true}) => MaterialApp(
  theme: ThemeData.dark(),
  home: Scaffold(
    body: TwitchFeedPage(
      database: rig.database,
      active: active,
      onPlay: _noPlay,
      hub: rig.hub,
      gate: () => rig.gate,
    ),
  ),
);

/// Nothing on screen invites a sign-in or says "not signed in".
void _expectNoInvitation(String when) {
  expect(find.text(TwitchText.feedSignInTitle), findsNothing, reason: when);
  expect(find.text(TwitchText.feedSignInIntro), findsNothing, reason: when);
  expect(find.text(TwitchText.signIn), findsNothing, reason: when);
  expect(find.text(TwitchText.signedOut), findsNothing, reason: when);
}

/// As [_expectNoInvitation], and the tab does not even mount the sign-in panel.
void _expectNoSignIn(String when) {
  expect(find.byKey(_signInPanel), findsNothing, reason: when);
  _expectNoInvitation(when);
}

/// Pumps [frames] frames, checking [_expectNoSignIn] on every one of them.
Future<void> _pumpWithoutSignIn(
  WidgetTester tester,
  String when, {
  int frames = 12,
}) async {
  for (int frame = 0; frame < frames; frame++) {
    await tester.pump(const Duration(milliseconds: 40));
    _expectNoSignIn('$when (frame $frame)');
  }
}

void main() {
  group('the session state of the hub', () {
    test(
      'a stored session is unknown while the worker starts, then signed in',
      () async {
        final HubRig rig = hubRig(restored: kStoredSession);
        await rig.hub.prepare(rig.database);
        final List<TwitchSessionState> seen = <TwitchSessionState>[];
        rig.hub.addListener(() => seen.add(rig.hub.sessionState));
        expect(rig.hub.status, TwitchHubStatus.idle);
        expect(rig.hub.sessionState, TwitchSessionState.unknown);

        final Completer<void> restoring = rig.holdStart();
        final Future<TwitchClient> start = rig.hub.ensureReady();
        await pumpEventQueue();
        expect(rig.hub.status, TwitchHubStatus.starting);
        expect(rig.hub.sessionState, TwitchSessionState.unknown);
        expect(rig.hub.holdsSession(rig.client), isFalse);

        restoring.complete();
        await start;
        expect(rig.hub.status, TwitchHubStatus.ready);
        expect(rig.hub.sessionState, TwitchSessionState.signedIn);
        expect(rig.hub.holdsSession(rig.client), isTrue);
        expect(seen.first, TwitchSessionState.unknown);
        expect(seen.last, TwitchSessionState.signedIn);
        expect(
          seen,
          isNot(contains(TwitchSessionState.signedOut)),
          reason: 'a stored session is never reported as signed out on the way',
        );
      },
    );

    test('without a stored session it is unknown, then signed out', () async {
      final HubRig rig = hubRig();
      await rig.hub.prepare(rig.database);
      final List<TwitchSessionState> seen = <TwitchSessionState>[];
      rig.hub.addListener(() => seen.add(rig.hub.sessionState));

      final Completer<void> restoring = rig.holdStart();
      final Future<TwitchClient> start = rig.hub.ensureReady();
      await pumpEventQueue();
      expect(rig.hub.sessionState, TwitchSessionState.unknown);
      restoring.complete();
      await start;
      expect(rig.hub.sessionState, TwitchSessionState.signedOut);
      expect(rig.hub.holdsSession(rig.client), isFalse);
      expect(seen.first, TwitchSessionState.unknown);
      expect(seen.last, TwitchSessionState.signedOut);
    });

    test('a start that failed leaves the session unknown', () async {
      final HubRig rig = hubRig(restored: kStoredSession)..failStarts('native');
      await rig.hub.prepare(rig.database);
      await expectLater(
        rig.hub.ensureReady(),
        throwsA(isA<TwitchHubException>()),
      );
      expect(rig.hub.status, TwitchHubStatus.failed);
      expect(rig.hub.sessionState, TwitchSessionState.unknown);
    });

    test(
      'a crash makes it unknown again until the restart restored it',
      () async {
        final HubRig rig = hubRig(restored: kStoredSession);
        await rig.hub.prepare(rig.database);
        final TwitchClient first = await rig.hub.ensureReady();
        expect(rig.hub.sessionState, TwitchSessionState.signedIn);

        rig.client.crash();
        await pumpEventQueue();
        expect(rig.hub.status, TwitchHubStatus.crashed);
        expect(rig.hub.sessionState, TwitchSessionState.unknown);
        expect(rig.hub.holdsSession(first), isFalse);
        // The client still remembers its last session, which is exactly why the
        // raw state decides nothing: only the hub knows a worker has to answer.
        expect(rig.hub.auth.authenticated, isTrue);

        final Completer<void> restoring = rig.holdStart();
        final Future<TwitchClient> restart = rig.hub.ensureReady();
        await pumpEventQueue();
        expect(rig.hub.status, TwitchHubStatus.starting);
        expect(rig.hub.sessionState, TwitchSessionState.unknown);
        restoring.complete();
        await restart;
        expect(rig.hub.sessionState, TwitchSessionState.signedIn);
      },
    );

    test(
      "a ready worker's sign-in and sign-out are followed as they happen",
      () async {
        final HubRig rig = hubRig();
        await rig.hub.prepare(rig.database);
        final TwitchClient client = await rig.hub.ensureReady();
        expect(rig.hub.sessionState, TwitchSessionState.signedOut);
        rig.client.setAuth(kStoredSession);
        expect(rig.hub.sessionState, TwitchSessionState.signedIn);
        expect(rig.hub.holdsSession(client), isTrue);
        rig.client.setAuth(const TwitchAuthState());
        expect(rig.hub.sessionState, TwitchSessionState.signedOut);
        expect(rig.hub.holdsSession(client), isFalse);
      },
    );

    test(
      'Twitch closed, off or without a Client ID has nothing to ask',
      () async {
        final HubRig closed = hubRig(gate: false);
        expect(closed.hub.status, TwitchHubStatus.unavailable);
        expect(closed.hub.sessionState, TwitchSessionState.unknown);

        final HubRig off = hubRig(
          prefs: <String, String>{kTwitchActiveKey: encodeTwitchBool(false)},
        );
        await off.hub.prepare(off.database);
        expect(off.hub.status, TwitchHubStatus.disabled);
        expect(off.hub.sessionState, TwitchSessionState.unknown);

        final HubRig bare = hubRig(
          prefs: <String, String>{kTwitchClientIdKey: '""'},
        );
        await bare.hub.prepare(bare.database);
        expect(bare.hub.status, TwitchHubStatus.needsClientId);
        expect(bare.hub.sessionState, TwitchSessionState.unknown);
        expect(closed.clients, isEmpty);
        expect(off.clients, isEmpty);
        expect(bare.clients, isEmpty);
      },
    );
  });

  group('the Twitch tab', () {
    testWidgets(
      'a stored session never shows the sign-in while the worker starts',
      (WidgetTester tester) async {
        _phone(tester);
        final HubRig rig = hubRig(restored: kStoredSession);
        final Completer<void> restoring = rig.holdStart();

        await tester.pumpWidget(_tab(rig));
        _expectNoSignIn('the first frame');
        await _pumpWithoutSignIn(tester, 'while the worker starts');
        expect(rig.hub.status, TwitchHubStatus.starting);
        expect(rig.hub.sessionState, TwitchSessionState.unknown);
        expect(find.byKey(_loading), findsOneWidget);
        expect(find.byType(TwitchSignInPanel), findsNothing);

        restoring.complete();
        await _pumpWithoutSignIn(tester, 'as the session is restored');
        expect(rig.hub.sessionState, TwitchSessionState.signedIn);
        expect(find.byKey(_loading), findsNothing);
        expect(find.byType(TwitchFeedTabs), findsOneWidget);
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'without a stored session it is loading first, then the sign-in',
      (WidgetTester tester) async {
        _phone(tester);
        final HubRig rig = hubRig();
        final Completer<void> restoring = rig.holdStart();

        await tester.pumpWidget(_tab(rig));
        await _pumpWithoutSignIn(tester, 'while the worker starts');
        expect(find.byKey(_loading), findsOneWidget);

        restoring.complete();
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 40));
        expect(rig.hub.sessionState, TwitchSessionState.signedOut);
        expect(find.byKey(_loading), findsNothing);
        expect(find.byKey(_signInPanel), findsOneWidget);
        expect(find.text(TwitchText.feedSignInIntro), findsOneWidget);
        expect(find.text(TwitchText.signIn), findsOneWidget);
        await tester.pumpAndSettle();
      },
    );

    testWidgets(
      'a crash while signed in never shows the sign-in; retrying restores it',
      (WidgetTester tester) async {
        _phone(tester);
        final HubRig rig = hubRig(restored: kStoredSession);

        await tester.pumpWidget(_tab(rig));
        await tester.pumpAndSettle();
        expect(rig.hub.sessionState, TwitchSessionState.signedIn);
        expect(find.byType(TwitchFeedTabs), findsOneWidget);
        _expectNoSignIn('the catalog');

        rig.client.crash();
        await _pumpWithoutSignIn(tester, 'after the crash', frames: 4);
        expect(rig.hub.status, TwitchHubStatus.crashed);
        expect(find.byKey(_startFailure), findsOneWidget);
        expect(find.text(TwitchText.feedCrashedTitle), findsOneWidget);
        expect(find.byType(TwitchFeedTabs), findsNothing);

        final Completer<void> restoring = rig.holdStart();
        await tester.tap(find.text(TwitchText.retry));
        await _pumpWithoutSignIn(tester, 'while the worker restarts');
        expect(rig.hub.status, TwitchHubStatus.starting);
        expect(find.byKey(_loading), findsOneWidget);

        restoring.complete();
        await _pumpWithoutSignIn(tester, 'as the session is restored again');
        expect(rig.hub.sessionState, TwitchSessionState.signedIn);
        expect(find.byType(TwitchFeedTabs), findsOneWidget);
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets('a start that fails says why and can be retried', (
      WidgetTester tester,
    ) async {
      _phone(tester);
      final HubRig rig = hubRig(restored: kStoredSession)..failStarts('native');

      await tester.pumpWidget(_tab(rig));
      await tester.pumpAndSettle();
      expect(rig.hub.status, TwitchHubStatus.failed);
      _expectNoSignIn('a failed start');
      expect(find.byKey(_startFailure), findsOneWidget);
      expect(find.text(TwitchText.feedStartFailedTitle), findsOneWidget);
      expect(find.text(TwitchText.errorFor('native')), findsOneWidget);
      expect(find.byKey(_loading), findsNothing);

      rig.failStarts(null);
      await tester.tap(find.text(TwitchText.retry));
      await tester.pumpAndSettle();
      expect(rig.hub.sessionState, TwitchSessionState.signedIn);
      expect(find.byKey(_startFailure), findsNothing);
      expect(find.byType(TwitchFeedTabs), findsOneWidget);
    });

    testWidgets('a failure stays until the user retries: neither a lifecycle '
        'change nor the tab being shown again clears it or tries again', (
      WidgetTester tester,
    ) async {
      _phone(tester);
      final HubRig rig = hubRig(restored: kStoredSession)..failPrepare = true;

      await tester.pumpWidget(_tab(rig));
      await tester.pumpAndSettle();
      expect(find.byKey(_startFailure), findsOneWidget);
      expect(rig.prepareAttempts, 1);

      // An unfocused desktop window, then back: neither is the user's retry.
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      await tester.pumpAndSettle();
      expect(find.byKey(_startFailure), findsOneWidget);
      expect(find.byKey(_loading), findsNothing);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pumpAndSettle();
      expect(find.byKey(_startFailure), findsOneWidget);
      expect(find.byKey(_loading), findsNothing);

      // The tab hidden and shown again: the same.
      await tester.pumpWidget(_tab(rig, active: false));
      await tester.pumpAndSettle();
      expect(find.byKey(_startFailure), findsOneWidget);
      await tester.pumpWidget(_tab(rig));
      await tester.pumpAndSettle();
      expect(find.byKey(_startFailure), findsOneWidget);
      expect(find.byKey(_loading), findsNothing);
      expect(rig.prepareAttempts, 1, reason: 'nobody asked for another try');

      rig.failPrepare = false;
      await tester.tap(find.text(TwitchText.retry));
      await tester.pumpAndSettle();
      expect(rig.prepareAttempts, 2);
      expect(find.byKey(_startFailure), findsNothing);
      expect(rig.hub.sessionState, TwitchSessionState.signedIn);
    });

    testWidgets('a start made elsewhere settles an old failure: the tab goes '
        'on following the hub', (WidgetTester tester) async {
      _phone(tester);
      final HubRig rig = hubRig(restored: kStoredSession)..failStarts('native');

      await tester.pumpWidget(_tab(rig));
      await tester.pumpAndSettle();
      expect(find.byKey(_startFailure), findsOneWidget);
      expect(rig.clients, hasLength(1));

      // The settings page starts the worker; the tab is not asked to retry.
      rig.failStarts(null);
      await rig.hub.restart();
      await tester.pumpAndSettle();
      expect(rig.hub.sessionState, TwitchSessionState.signedIn);
      expect(find.byType(TwitchFeedTabs), findsOneWidget);
      final int started = rig.clients.length;

      // The worker is shut down cleanly (a new Client ID): the tab, which has
      // nothing failed on record any more, starts it again by itself.
      expect(await rig.hub.setClientId(_otherClientId), isTrue);
      await tester.pumpAndSettle();
      expect(rig.clients, hasLength(started + 1));
      expect(find.byKey(_startFailure), findsNothing);
      expect(find.byKey(_loading), findsNothing);
      expect(find.byType(TwitchFeedTabs), findsOneWidget);
    });

    testWidgets('turning Twitch on from the tab starts it', (
      WidgetTester tester,
    ) async {
      _phone(tester);
      final HubRig rig = hubRig(
        restored: kStoredSession,
        prefs: <String, String>{kTwitchActiveKey: encodeTwitchBool(false)},
      );

      await tester.pumpWidget(_tab(rig));
      await tester.pumpAndSettle();
      expect(rig.hub.status, TwitchHubStatus.disabled);
      expect(find.text(TwitchText.feedTurnedOff), findsOneWidget);
      expect(rig.clients, isEmpty);

      await tester.tap(find.text(TwitchText.feedTurnOn));
      await tester.pumpAndSettle();
      // The visible tab wants a worker: it is started without a second tap,
      // and the user, who is signed in, never sees the invitation.
      expect(rig.clients, hasLength(1));
      expect(rig.hub.sessionState, TwitchSessionState.signedIn);
      expect(find.byType(TwitchFeedTabs), findsOneWidget);
      _expectNoSignIn('after turning Twitch on');
    });
  });

  group('the feed follows the video source', () {
    bool resolvesClips(WidgetTester tester) =>
        tester
            .widget<TwitchClipsPager>(find.byType(TwitchClipsPager))
            .resolveClipMedia !=
        null;
    bool resolvesPreviews(WidgetTester tester) =>
        tester
            .widget<TwitchLiveDiscoveryView>(
              find.byType(TwitchLiveDiscoveryView),
            )
            .resolvePreview !=
        null;

    for (final (String startTab, bool Function(WidgetTester) resolves)
        in <(String, bool Function(WidgetTester))>[
          ('clips', resolvesClips),
          ('live', resolvesPreviews),
        ]) {
      testWidgets(
        'the $startTab tab has no resolver under the official player, '
        'and one as soon as the source changes',
        (WidgetTester tester) async {
          _phone(tester);
          final HubRig rig = hubRig(
            restored: kStoredSession,
            prefs: <String, String>{
              kTwitchStartTabKey: '"$startTab"',
              kTwitchPlaybackSourceKey: '"officialPlayer"',
            },
          );
          await tester.pumpWidget(_tab(rig));
          await tester.pumpAndSettle();
          expect(resolves(tester), isFalse);

          await rig.hub.setPlaybackSource(TwitchPlaybackSource.twitch);
          await tester.pumpAndSettle();
          expect(resolves(tester), isTrue);

          await rig.hub.setPlaybackSource(TwitchPlaybackSource.officialPlayer);
          await tester.pumpAndSettle();
          expect(resolves(tester), isFalse);
        },
      );
    }
  });

  group('the Twitch tab under another page', () {
    testWidgets('a hub change starts the worker only while the tab is on top', (
      WidgetTester tester,
    ) async {
      _phone(tester);
      final HubRig rig = hubRig(
        restored: kStoredSession,
        prefs: <String, String>{kTwitchActiveKey: encodeTwitchBool(false)},
      );
      final GlobalKey<NavigatorState> navigator = GlobalKey<NavigatorState>();
      await tester.pumpWidget(
        MaterialApp(
          navigatorKey: navigator,
          theme: ThemeData.dark(),
          home: Scaffold(
            body: TwitchFeedPage(
              database: rig.database,
              active: true,
              onPlay: _noPlay,
              hub: rig.hub,
              gate: () => rig.gate,
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(rig.hub.status, TwitchHubStatus.disabled);

      // A page covers the tab: Twitch is turned on meanwhile (as the settings
      // page does), and the covered tab leaves the worker alone.
      unawaited(
        navigator.currentState!.push(
          MaterialPageRoute<void>(
            builder: (BuildContext _) => const Scaffold(body: Text('covering')),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await rig.hub.setActive(true);
      await tester.pumpAndSettle();
      expect(rig.hub.status, TwitchHubStatus.idle);
      expect(rig.clients, isEmpty, reason: 'the covered tab waits');

      // Back on top, the next change of the hub starts it.
      navigator.currentState!.pop();
      await tester.pumpAndSettle();
      await rig.hub.setActive(false);
      await rig.hub.setActive(true);
      await tester.pumpAndSettle();
      expect(rig.clients, hasLength(1));
      expect(rig.hub.sessionState, TwitchSessionState.signedIn);
    });

    test('no hub listener reads the route', () {
      final String code = maskComments(
        File(
          'lib/src/media/video/twitch/twitch_feed_page.dart',
        ).readAsStringSync(),
      );
      final int start = code.indexOf('void _onHubChanged()');
      expect(start, isNonNegative);
      final String listener = code.substring(
        start,
        code.indexOf('@override', start),
      );
      expect(
        listener,
        isNot(contains('ModalRoute')),
        reason:
            'a listener runs outside any build: the route is read in '
            'didChangeDependencies',
      );
      expect(code, contains('didChangeDependencies'));
    });
  });

  group('the account views', () {
    Widget account(HubRig rig, {bool compact = false}) => MaterialApp(
      home: Scaffold(
        body: SingleChildScrollView(
          child: ListenableBuilder(
            listenable: rig.hub,
            builder: (BuildContext context, Widget? _) =>
                TwitchAccountSection(hub: rig.hub, compact: compact),
          ),
        ),
      ),
    );

    testWidgets(
      'the account section checks first and signs in only once it knows',
      (WidgetTester tester) async {
        _phone(tester);
        final HubRig rig = hubRig();
        await rig.hub.prepare(rig.database);
        final Completer<void> restoring = rig.holdStart();
        await tester.pumpWidget(account(rig));
        await tester.pump();

        // Not started: not checked yet, nothing said about being signed out.
        expect(find.text(TwitchText.accountNotChecked), findsOneWidget);
        expect(find.text(TwitchText.signedOut), findsNothing);
        expect(find.text(TwitchText.signIn), findsNothing);
        expect(find.text(TwitchText.accountCheck), findsOneWidget);

        await tester.tap(find.text(TwitchText.accountCheck));
        await tester.pump();
        await tester.pump();
        // Starting: the neutral line, no headline about the account, no sign-in.
        expect(rig.hub.status, TwitchHubStatus.starting);
        expect(find.text(TwitchText.accountChecking), findsOneWidget);
        expect(find.text(TwitchText.signedOut), findsNothing);
        expect(find.text(TwitchText.signIn), findsNothing);
        expect(find.text(TwitchText.accountCheck), findsNothing);

        restoring.complete();
        await tester.pumpAndSettle();
        expect(find.text(TwitchText.signedOut), findsOneWidget);
        expect(find.text(TwitchText.signIn), findsOneWidget);
        expect(find.text(TwitchText.accountChecking), findsNothing);
      },
    );

    testWidgets(
      'a stored session shows who is signed in once restored, never "not signed in"',
      (WidgetTester tester) async {
        _phone(tester);
        final HubRig rig = hubRig(restored: kStoredSession);
        await rig.hub.prepare(rig.database);
        final Completer<void> restoring = rig.holdStart();
        await tester.pumpWidget(account(rig));
        unawaited(rig.hub.ensureReady());
        await tester.pump();
        await tester.pump();
        expect(rig.hub.status, TwitchHubStatus.starting);
        expect(find.text(TwitchText.accountChecking), findsOneWidget);
        expect(find.text(TwitchText.signedOut), findsNothing);
        expect(find.text(TwitchText.signIn), findsNothing);

        restoring.complete();
        await tester.pumpAndSettle();
        expect(find.text(TwitchText.signedInAs('viewer')), findsOneWidget);
        expect(find.text(TwitchText.signOut), findsOneWidget);
        expect(find.text(TwitchText.signedOut), findsNothing);
      },
    );

    testWidgets(
      'a worker that could not start offers to check again, not to sign in',
      (WidgetTester tester) async {
        _phone(tester);
        final HubRig rig = hubRig()..failStarts('native');
        await rig.hub.prepare(rig.database);
        await tester.pumpWidget(account(rig));
        await tester.tap(find.text(TwitchText.accountCheck));
        await tester.pumpAndSettle();
        expect(rig.hub.status, TwitchHubStatus.failed);
        expect(find.text(TwitchText.statusFailed), findsOneWidget);
        expect(find.text(TwitchText.signedOut), findsNothing);
        expect(find.text(TwitchText.signIn), findsNothing);
        expect(find.text(TwitchText.accountCheck), findsOneWidget);
      },
    );

    testWidgets(
      'the sign-in panel invites only a session known to be signed out',
      (WidgetTester tester) async {
        _phone(tester);
        final HubRig rig = hubRig();
        await rig.hub.prepare(rig.database);
        Widget panel() => MaterialApp(
          home: Scaffold(
            body: SingleChildScrollView(
              child: ListenableBuilder(
                listenable: rig.hub,
                builder: (BuildContext context, Widget? _) => TwitchSignInPanel(
                  hub: rig.hub,
                  onOpenSettings: () {},
                  openExternal: (Uri uri) async => true,
                ),
              ),
            ),
          ),
        );

        await tester.pumpWidget(panel());
        // Whatever mounted the panel, the idle worker has not said anything.
        expect(rig.hub.sessionState, TwitchSessionState.unknown);
        _expectNoInvitation('an idle worker');
        expect(find.byType(TwitchAccountSection), findsOneWidget);
        expect(find.text(TwitchText.accountCheck), findsOneWidget);

        await rig.hub.ensureReady();
        await tester.pumpAndSettle();
        expect(rig.hub.sessionState, TwitchSessionState.signedOut);
        expect(find.text(TwitchText.feedSignInIntro), findsOneWidget);
        expect(
          tester
              .widget<FushiFilledButton>(
                find.widgetWithText(FushiFilledButton, TwitchText.signIn),
              )
              .onPressed,
          isNotNull,
        );
      },
    );
  });

  group('the guard', () {
    test('nothing decides from a boolean that cannot say "unknown"', () {
      final Directory lib = Directory('lib');
      expect(lib.existsSync(), isTrue, reason: 'tests run from fushi/');
      final RegExp rawSession = RegExp(
        r'\b[hH]ub(?:\.instance)?\.(?:signedIn|auth\.authenticated)\b',
      );
      final List<String> offenders = <String>[];
      int scanned = 0;
      for (final FileSystemEntity entity in lib.listSync(recursive: true)) {
        if (entity is! File || !entity.path.endsWith('.dart')) continue;
        scanned++;
        final String code = maskComments(entity.readAsStringSync());
        if (rawSession.hasMatch(code)) offenders.add(entity.path);
      }
      expect(scanned, greaterThan(100), reason: 'the scan must see the app');
      expect(
        offenders,
        isEmpty,
        reason:
            'ask TwitchSessionHub.sessionState (or holdsSession): a boolean '
            'cannot tell "signed out" from "not known yet"',
      );

      final String hub = maskComments(
        File(
          'lib/src/media/video/twitch/twitch_session_hub.dart',
        ).readAsStringSync(),
      );
      expect(hub, isNot(contains('bool get signedIn')));
      expect(hub, contains('TwitchSessionState get sessionState'));
    });
  });
}
