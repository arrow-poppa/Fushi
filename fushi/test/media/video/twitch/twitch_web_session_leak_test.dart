import 'package:flutter/services.dart' show PlatformException;
import 'package:flutter_test/flutter_test.dart';
import 'package:fushi/src/media/video/twitch/twitch_playback_launcher.dart';
import 'package:fushi/src/media/video/twitch/twitch_prefs.dart';
import 'package:fushi/src/media/video/twitch/twitch_secure_vault.dart';
import 'package:fushi/src/media/video/twitch/twitch_session_hub.dart';
import 'package:fushi/src/media/video/twitch/twitch_settings_network.dart'
    show twitchDiagnosticsText;
import 'package:fushi/src/media/video/twitch/twitch_settings_playback.dart'
    show describeTwitchWebSignIn;
import 'package:fushi/src/media/video/twitch/twitch_strings.dart';
import 'package:fushi/src/media/video/twitch/twitch_video_client.dart';
import 'package:fushi/src/media/video/twitch/twitch_web_sign_in.dart';
import 'package:fushi/src/media/video/twitch/twitch_web_sign_in_page.dart'
    show finishInterruptedTwitchWebSignIn;
import 'package:fushi/src/models/preference_keys.dart';
import 'package:fushi/src/sync/sync_repository.dart';
import 'package:fushi/src/utils/misc/error_log_service.dart';
import 'package:fushi_core/fushi_core.dart' show FushiDatabase;
import 'package:fushi_twitch/fushi_twitch.dart';

import 'twitch_fake_client.dart';
import 'twitch_hub_rig.dart';

// The user's web session (docs/agent/decision-board.md, Round 5) goes from the
// browser to the native core and nowhere else. A made-up one is sent through
// every step here, also inside the text of each error on the way, and is then
// looked for in everything Fushi stores, shows, logs or opens. What the core
// does with it is tested in `native/fushi_twitch` and `packages/fushi_twitch`.

/// Shaped like a session cookie, so that no check turns it away early.
const String _canary = 'leakcanary4Zq7Wm2Kx9Tb5Rv8Nc3H';

/// Fails when [printed] has the session in it, or either end of it.
void _expectClean(Object? printed, String where) {
  final String text = '$printed'.toLowerCase();
  for (final String part in <String>[
    _canary.substring(0, 10),
    _canary.substring(_canary.length - 10),
  ]) {
    expect(text, isNot(contains(part.toLowerCase())), reason: where);
  }
}

/// Fushi's browser, in which the user signs in on twitch.tv. The mark and the
/// link go to the hub, as those of the real page do.
final class _Host implements TwitchWebSignInHost, TwitchWebCookieJar {
  _Host(this._hub);

  final TwitchSessionHub _hub;

  /// The step that fails, with the session in the text of its error.
  TwitchWebSignInStep? failAt;

  /// Every cookie the sign-in was told about.
  final List<TwitchWebCookie> listed = <TwitchWebCookie>[];

  bool _signedIn = false;
  bool _pageClosed = false;

  void _reach(TwitchWebSignInStep step) {
    if (step == failAt) throw StateError('auth-token=$_canary');
  }

  @override
  Future<void> checkReady() async {
    await _hub.ensureReady();
    _reach(TwitchWebSignInStep.start);
  }

  @override
  Future<TwitchWebCookieJar> openJar() async {
    _reach(TwitchWebSignInStep.browser);
    return this;
  }

  @override
  Future<bool> isMarked() => _hub.prefs!.isWebSignInPending();

  @override
  Future<void> setMarked({required bool marked}) async {
    if (marked) _reach(TwitchWebSignInStep.mark);
    await _hub.prefs!.setWebSignInPending(pending: marked);
  }

  @override
  Future<TwitchWebPageEnd> showPage(TwitchWebCookies cookies) async {
    _signedIn = true;
    _pageClosed = true;
    _reach(TwitchWebSignInStep.page);
    return TwitchWebPageEnd.signedIn;
  }

  @override
  Future<void> link(String token) async {
    _reach(TwitchWebSignInStep.link);
    await _hub.linkWebSession(token);
  }

  @override
  bool get oneHostHasNoDomain => true;

  @override
  Future<List<TwitchWebCookie>> list(Uri address) async {
    _reach(
      _pageClosed
          ? TwitchWebSignInStep.clearAfter
          : TwitchWebSignInStep.clearBefore,
    );
    if (!_signedIn) return const <TwitchWebCookie>[];
    const TwitchWebCookie session = (
      name: 'auth-token',
      domain: '.twitch.tv',
      path: '/',
    );
    listed.add(session);
    return const <TwitchWebCookie>[session];
  }

  @override
  Future<String?> value(Uri address, TwitchWebCookie cookie) async {
    _reach(TwitchWebSignInStep.token);
    return _signedIn ? _canary : null;
  }

  @override
  Future<void> delete(
    Uri address, {
    required String name,
    required String path,
    required String? domain,
  }) async => _signedIn = false;
}

/// An app database whose error quotes the session.
final class _QuotingDatabase extends Fake implements FushiDatabase {
  @override
  Future<String?> getPref(String key) async =>
      throw StateError('auth-token=$_canary');
}

/// A hub whose worker is up and signed in to Fushi's Twitch account.
Future<HubRig> _signedIn() async {
  final HubRig rig = hubRig(restored: kStoredSession);
  await rig.hub.prepare(rig.database);
  await rig.hub.ensureReady();
  return rig;
}

/// Looks for the session in all that is left of a sign-in that gave [result].
void _expectNothingLeft(HubRig rig, TwitchWebSignInResult result, String when) {
  _expectClean(result, '$when: the result');
  _expectClean(result.code, '$when: the code');
  _expectClean(describeTwitchWebSignIn(result).$2, '$when: the settings');
  _expectClean(rig.hub.errorCode, '$when: the error of the hub');
  _expectClean(rig.hub.configErrorCode, '$when: the refusals of the core');
  _expectClean(
    twitchDiagnosticsText(rig.hub.diagnostics!),
    '$when: the diagnostics',
  );
  _expectClean(rig.storedPrefs, '$when: the preferences');
}

ResolvedPlaybackSource _source({
  String uri = 'https://example.org/stream',
  Map<String, String> headers = const <String, String>{},
  List<String> warnings = const <String>[],
}) => ResolvedPlaybackSource.fromJson(<String, Object?>{
  'sourceUri': uri,
  'mediaType': 'hls',
  'headers': headers,
  'recoveryMetadata': <String, Object?>{
    'resolver': 'direct',
    'warnings': warnings,
  },
});

/// A player for a video that resolves to [source].
TwitchVideoClient _player(ResolvedPlaybackSource source) {
  final TwitchPlaybackNotices notices = TwitchPlaybackNotices(
    takeRejection: () => false,
  );
  return TwitchVideoClient.recording(
    kind: TwitchVideoKind.vod,
    mediaId: '123',
    title: 'A video',
    latencyProfile: kTwitchLatencyStandard,
    resolve: () async => source,
    noticeFor: notices.noticeFor,
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('the check finds the session, whole or cut, in any case', () {
    for (final String leak in <String>[
      'Authorization: OAuth $_canary',
      _canary.toLowerCase(),
      '${_canary.substring(0, 12)}…',
      '…${_canary.substring(18)}',
    ]) {
      expect(
        () => _expectClean(leak, 'a leak'),
        throwsA(isA<TestFailure>()),
        reason: leak,
      );
    }
  });

  group('signing in', () {
    test('gives the session to the core and leaves it nowhere else', () async {
      final HubRig rig = await _signedIn();
      final _Host host = _Host(rig.hub);

      final TwitchWebSignInResult result = await rig.hub.webSignIn.run(host);

      expect(result.linked, isTrue);
      expect(rig.client.receivedWebToken, _canary);
      _expectNothingLeft(rig, result, 'linked');
      expect(host.listed, isNotEmpty);
      _expectClean(host.listed, 'the cookies');
      // The sign-in did write a preference: its mark, taken back by now.
      expect(rig.storedPrefs[kTwitchWebSignInPendingPrefKey], 'false');
      expect(
        twitchDiagnosticsText(rig.hub.diagnostics!),
        contains('web session: linked'),
      );
    });

    test('says nothing of the errors on the way but a code', () async {
      for (final TwitchWebSignInStep step in TwitchWebSignInStep.values) {
        final HubRig rig = await _signedIn();
        final _Host host = _Host(rig.hub)..failAt = step;

        final TwitchWebSignInResult result = await rig.hub.webSignIn.run(host);

        // The session is read while the page is still being dealt with.
        final bool onPage =
            step == TwitchWebSignInStep.page ||
            step == TwitchWebSignInStep.token;
        expect(result.step, onPage ? TwitchWebSignInStep.page : step);
        expect(result.code, onPage ? 'page_failed' : 'internal');
        expect(rig.client.receivedWebToken, isNull, reason: step.name);
        _expectNothingLeft(rig, result, step.name);
      }
    });

    test('that the core refuses does not repeat what was refused', () async {
      final List<(Object, String)> refusals = <(Object, String)>[
        (
          const TwitchException(
            'unauthorized',
            message: 'OAuth $_canary',
            status: 401,
          ),
          'unauthorized',
        ),
        (
          const TwitchException('account_mismatch', message: _canary),
          'account_mismatch',
        ),
        (
          PlatformException(
            code: 'write',
            message: 'cannot store $_canary',
            details: _canary,
          ),
          'internal',
        ),
        (StateError('OAuth $_canary'), 'internal'),
      ];
      for (final (Object failure, String code) in refusals) {
        final HubRig rig = await _signedIn();
        rig.client.failWebLink = failure;

        final TwitchWebSignInResult result = await rig.hub.webSignIn.run(
          _Host(rig.hub),
        );

        expect(rig.client.receivedWebToken, _canary, reason: code);
        expect(result.step, TwitchWebSignInStep.link);
        expect(result.code, code);
        _expectNothingLeft(rig, result, code);
        _expectClean(describeTwitchError(failure), '$code: the error text');
      }
    });

    test('is not in the error log when its clean-up fails', () async {
      await ErrorLogService.instance.clear();
      addTearDown(ErrorLogService.instance.clear);

      await finishInterruptedTwitchWebSignIn(_QuotingDatabase());

      final ErrorLogEntry entry = ErrorLogService.instance.entries.single;
      expect(entry.source, 'TwitchWebSignIn.cleanUpAfterKill');
      expect(entry.error, contains('StateError'));
      _expectClean(entry.format(), 'the entry');
      _expectClean(ErrorLogService.instance.getFullLog(), 'the whole log');
    });
  });

  test(
    'a start that fails over the stored session does not repeat it',
    () async {
      for (final Object failure in <Object>[
        const TwitchException('storage', message: 'cannot read $_canary'),
        StateError('cannot read $_canary'),
      ]) {
        final HubRig rig = hubRig(
          make: (String _, TwitchEventTransport _) =>
              FakeHubClient()..failStart = failure,
        );
        await rig.hub.prepare(rig.database);

        Object? thrown;
        try {
          await rig.hub.ensureReady();
        } on Object catch (error) {
          thrown = error;
        }

        expect(thrown, isA<TwitchHubException>());
        _expectClean(thrown, 'the exception');
        _expectClean(describeTwitchError(thrown!), 'its text');
        expect(rig.hub.errorCode, isNotNull);
        _expectClean(rig.hub.errorCode, 'the error of the hub');
      }
    },
  );

  group('playback', () {
    test('that fails opens the official player without the session', () async {
      final List<(Object, String)> failures = <(Object, String)>[
        (
          const TwitchException(
            'endpoint_failed',
            message:
                'direct:forbidden:403 OAuth $_canary direct:$_canary '
                'direct:unauthorized:$_canary',
          ),
          'direct:forbidden:403',
        ),
        (
          const TwitchException(
            'unauthorized',
            message: 'OAuth $_canary',
            status: 401,
          ),
          'unauthorized:401',
        ),
        (StateError('OAuth $_canary'), 'endpoint_failed'),
      ];
      final HubRig rig = await _signedIn();
      for (final (Object failure, String detail) in failures) {
        final TwitchPlaybackPlan plan = await planTwitchPlayback(
          source: TwitchPlaybackSource.twitch,
          asksProxiesFirst: false,
          resolve: () async =>
              Error.throwWithStackTrace(failure, StackTrace.current),
        );

        final TwitchOfficialEmbedPlaybackPlan embed =
            plan as TwitchOfficialEmbedPlaybackPlan;
        expect(embed.fallbackDetail, detail);
        _expectClean(embed.fallbackErrorCode, '$detail: the code');
        _expectClean(
          TwitchText.fallbackNotice(
            customEndpoint: false,
            errorCode: embed.fallbackErrorCode,
            httpStatus: embed.fallbackHttpStatus,
            fromTwitch: embed.fallbackFromTwitch,
          ),
          '$detail: the notice',
        );
        rig.hub.recordPlaybackFailure(embed.fallbackDetail);
        final String diagnostics = twitchDiagnosticsText(rig.hub.diagnostics!);
        expect(diagnostics, contains('last playback failure: $detail'));
        _expectClean(diagnostics, '$detail: the diagnostics');
      }
    });

    test('never says why in the words of a warning', () async {
      final TwitchVideoClient player = _player(
        _source(
          headers: const <String, String>{'referer': 'https://www.twitch.tv/'},
          warnings: const <String>['web_session_failed:$_canary'],
        ),
      );
      await player.remoteVideoStreamUrls(player.info.id);

      expect(player.takeStreamNotice(), TwitchText.webSessionFailedNotice);
      expect(player.httpHeaderFields.keys, <String>['referer']);
      for (final String notice in <String>[
        TwitchText.webSessionRejectedNotice,
        TwitchText.webSessionIntegrityNotice,
        TwitchText.webSessionFailedNotice,
      ]) {
        _expectClean(notice, 'a notice');
      }
    });

    test('refuses a source that would send the session on', () async {
      for (final ResolvedPlaybackSource source in <ResolvedPlaybackSource>[
        _source(
          headers: const <String, String>{'Authorization': 'OAuth $_canary'},
        ),
        _source(
          headers: const <String, String>{'cookie': 'auth-token=$_canary'},
        ),
        _source(uri: 'https://$_canary@example.org/stream'),
      ]) {
        expect(isValidTwitchPlaybackSource(source), isFalse);

        final TwitchVideoClient player = _player(source);
        Object? thrown;
        try {
          await player.remoteVideoStreamUrls(player.info.id);
        } on Object catch (error) {
          thrown = error;
        }
        expect(
          thrown,
          isA<TwitchException>().having(
            (TwitchException e) => e.code,
            'code',
            'invalid_source',
          ),
        );
        _expectClean(thrown, 'the exception');
        expect(player.httpHeaderFields, isEmpty);
        expect(player.takeStreamNotice(), isNull);

        final TwitchPlaybackPlan plan = await planTwitchPlayback(
          source: TwitchPlaybackSource.twitch,
          asksProxiesFirst: false,
          resolve: () async => source,
        );
        expect(
          (plan as TwitchOfficialEmbedPlaybackPlan).fallbackDetail,
          'invalid_source',
        );
      }
    });

    test('in the official player names what to play and nothing else', () {
      expect(
        '${twitchOfficialEmbedUri('some_channel')}',
        'https://player.twitch.tv/?channel=some_channel&muted=false'
            '&parent=fushi',
      );
      expect(
        '${twitchOfficialVodEmbedUri('123')}',
        'https://player.twitch.tv/?video=123&muted=false&parent=fushi',
      );
      expect(
        '${twitchOfficialClipEmbedUri('SomeClip', autoplay: true, muted: true)}',
        'https://clips.twitch.tv/embed?clip=SomeClip&parent=fushi'
            '&autoplay=true&muted=true',
      );
      // A session in the wrong place is no channel and no video.
      expect(twitchOfficialEmbedUri(_canary), isNull);
      expect(twitchOfficialVodEmbedUri(_canary), isNull);
    });
  });

  test('no preference, backup or sync key is the one it is stored under', () {
    for (final String vaultKey in <String>[
      kTwitchWebSessionVaultKey,
      kTwitchVaultKey,
    ]) {
      expect(kTwitchPrefKeys, isNot(contains(vaultKey)));
      expect(kKnownPreferenceKeys, isNot(contains(vaultKey)));
      expect(SyncRepository.deviceLocalPrefKeys, isNot(contains(vaultKey)));
    }
    expect(kTwitchWebSessionVaultKey, isNot(kTwitchVaultKey));
  });
}
