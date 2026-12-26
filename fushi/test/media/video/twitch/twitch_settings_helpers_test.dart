import 'package:flutter_test/flutter_test.dart';
import 'package:fushi/src/media/video/twitch/twitch_chat_trace.dart';
import 'package:fushi/src/media/video/twitch/twitch_endpoint_config.dart';
import 'package:fushi/src/media/video/twitch/twitch_prefs.dart';
import 'package:fushi/src/media/video/twitch/twitch_session_hub.dart';
import 'package:fushi/src/media/video/twitch/twitch_settings_account.dart';
import 'package:fushi/src/media/video/twitch/twitch_settings_client_id.dart';
import 'package:fushi/src/media/video/twitch/twitch_settings_common.dart';
import 'package:fushi/src/media/video/twitch/twitch_settings_endpoints.dart';
import 'package:fushi/src/media/video/twitch/twitch_settings_network.dart';
import 'package:fushi/src/media/video/twitch/twitch_settings_page.dart';
import 'package:fushi/src/media/video/twitch/twitch_strings.dart';
import 'package:fushi/src/media/video/twitch/twitch_web_sign_in.dart';
import 'package:fushi_twitch/fushi_twitch.dart'
    show BridgeLifecycleState, TwitchEventTransport;

TwitchDiagnostics _diagnostics({
  bool fallback = false,
  bool? webSessionLinked,
  TwitchWebSignInResult? lastWebSignIn,
  TwitchChatTrace? chat,
}) => TwitchDiagnostics(
  webSessionLinked: webSessionLinked,
  lastWebSignIn: lastWebSignIn,
  chat: chat,
  bridgeState: BridgeLifecycleState.open,
  activeTransport: TwitchEventTransport.dartPortBinary,
  usingFallbackTransport: fallback,
  negotiatedAbi: 2,
  binaryDecodeFailures: 3,
  binaryPolls: 40,
  wakeupsHandled: 50,
  staleWakeupsIgnored: 6,
  staleEventsDropped: 7,
  closeTimedOut: false,
  workerCrashed: false,
  crashCount: 0,
  reclaimedCrashCount: 0,
  pendingRetiredBridges: 0,
  overflowedRetiredBridges: 0,
  crashReclaimed: false,
  teardownConfirmed: true,
);

/// The diagnostics lines about [chat].
List<String> _chatLines(TwitchChatTrace? chat) => twitchDiagnosticsText(
  _diagnostics(chat: chat),
).split('\n').where((String line) => line.startsWith('chat')).toList();

void main() {
  group('header lines', () {
    test('one Name: value per line, names lower-cased', () {
      expect(
        parseTwitchHeaderLines(
          'User-Agent: Fushi\nREFERER: https://a.example/',
        ),
        <String, String>{
          'user-agent': 'Fushi',
          // Only the first colon splits: the value keeps its own.
          'referer': 'https://a.example/',
        },
      );
    });

    test('blank lines are ignored and nothing is a valid empty list', () {
      expect(parseTwitchHeaderLines(''), isEmpty);
      expect(parseTwitchHeaderLines('\n  \n'), isEmpty);
      expect(parseTwitchHeaderLines('\nOrigin: o\n\n'), <String, String>{
        'origin': 'o',
      });
    });

    test('a line without a name before its colon is refused', () {
      expect(parseTwitchHeaderLines('no colon here'), isNull);
      expect(parseTwitchHeaderLines(': value'), isNull);
      expect(parseTwitchHeaderLines('  : value'), isNull);
      expect(parseTwitchHeaderLines('Origin: o\nbroken'), isNull);
    });

    test('a repeated name keeps the last value', () {
      expect(parseTwitchHeaderLines('Origin: a\norigin: b'), <String, String>{
        'origin': 'b',
      });
    });

    test('format is the inverse of parse', () {
      const Map<String, String> headers = <String, String>{
        'user-agent': 'Fushi',
        'accept-language': 'fr',
      };
      expect(
        formatTwitchHeaderLines(headers),
        'user-agent: Fushi\n'
        'accept-language: fr',
      );
      expect(parseTwitchHeaderLines(formatTwitchHeaderLines(headers)), headers);
      expect(formatTwitchHeaderLines(const <String, String>{}), '');
    });
  });

  group('issue text', () {
    const Set<TwitchEndpointIssue> urlIssues = <TwitchEndpointIssue>{
      TwitchEndpointIssue.urlInvalid,
      TwitchEndpointIssue.urlNotHttps,
    };

    test('is null when nothing belongs to the field', () {
      expect(twitchIssueText(const <TwitchEndpointIssue>[], urlIssues), isNull);
      expect(
        twitchIssueText(<TwitchEndpointIssue>[
          TwitchEndpointIssue.priorityOutOfRange,
        ], urlIssues),
        isNull,
      );
    });

    test('is the sentence of the first issue of the field', () {
      expect(
        twitchIssueText(<TwitchEndpointIssue>[
          TwitchEndpointIssue.priorityOutOfRange,
          TwitchEndpointIssue.urlNotHttps,
          TwitchEndpointIssue.urlInvalid,
        ], urlIssues),
        TwitchText.endpointIssue(TwitchEndpointIssue.urlNotHttps),
      );
    });

    test('every issue has its own sentence', () {
      final Set<String> sentences = <String>{
        for (final TwitchEndpointIssue issue in TwitchEndpointIssue.values)
          TwitchText.endpointIssue(issue),
      };
      expect(sentences, hasLength(TwitchEndpointIssue.values.length));
      expect(sentences, isNot(contains('')));
    });
  });

  group('sign-in address', () {
    test('only plain https with a host and no credentials may be opened', () {
      expect(
        isOpenableTwitchSignInAddress('https://www.twitch.tv/activate?c=1'),
        isTrue,
      );
      expect(isOpenableTwitchSignInAddress('  https://id.example/x  '), isTrue);
      for (final String raw in <String>[
        '',
        'twitch.tv/activate',
        'http://www.twitch.tv/activate',
        'https://user:pw@www.twitch.tv/',
        'https://user@www.twitch.tv/',
        'https:///path',
        'javascript:alert(1)',
        'file:///etc/passwd',
        'fushi://auth/twitch',
      ]) {
        expect(isOpenableTwitchSignInAddress(raw), isFalse, reason: raw);
      }
    });
  });

  group('presets', () {
    test('the current value joins the presets in order', () {
      expect(twitchPresetsWith(const <int>[1, 2, 3], 5), <int>[1, 2, 3, 5]);
      expect(twitchPresetsWith(const <int>[1, 3, 5], 2), <int>[1, 2, 3, 5]);
      expect(twitchPresetsWith(const <int>[1, 2, 3], 2), <int>[1, 2, 3]);
      expect(twitchPresetsWith(const <int>[3, 1], 0), <int>[0, 1, 3]);
    });

    test('the result cannot be changed by a caller', () {
      final List<int> presets = twitchPresetsWith(const <int>[1], 2);
      expect(() => presets.add(3), throwsUnsupportedError);
    });
  });

  group('Client ID', () {
    test('is shown shortened', () {
      expect(twitchMaskClientId(''), '');
      expect(twitchMaskClientId('   '), '');
      expect(twitchMaskClientId('abcdefgh'), 'ab…');
      expect(twitchMaskClientId('abcdefghijklmnopqrstuvwxyz0123'), 'abcd…0123');
      expect(
        twitchMaskClientId('abcdefghijklmnopqrstuvwxyz0123'),
        isNot(contains('mnop')),
      );
    });
  });

  group('status', () {
    test('every status has its own label', () {
      final Set<String> labels = <String>{
        for (final TwitchHubStatus status in TwitchHubStatus.values)
          twitchStatusLabel(status),
      };
      expect(labels, hasLength(TwitchHubStatus.values.length));
      expect(labels, isNot(contains('')));
    });

    test('the tone follows how healthy the status is', () {
      expect(twitchStatusTone(TwitchHubStatus.ready), TwitchPillTone.good);
      expect(twitchStatusTone(TwitchHubStatus.failed), TwitchPillTone.bad);
      expect(twitchStatusTone(TwitchHubStatus.crashed), TwitchPillTone.bad);
      expect(
        twitchStatusTone(TwitchHubStatus.needsClientId),
        TwitchPillTone.warning,
      );
      expect(twitchStatusTone(TwitchHubStatus.idle), TwitchPillTone.neutral);
    });

    test('a failure is explained by its code, never by its value', () {
      expect(
        twitchStatusDetail(TwitchHubStatus.failed, errorCode: 'network'),
        TwitchText.errorFor('network'),
      );
      expect(
        twitchStatusDetail(
          TwitchHubStatus.failed,
          errorCode: 'token=abc123 https://x.example/key',
        ),
        TwitchText.errorFor(TwitchText.unexpected),
      );
      expect(
        twitchStatusDetail(TwitchHubStatus.failed),
        TwitchText.errorFor(TwitchText.unexpected),
      );
      expect(
        twitchStatusDetail(TwitchHubStatus.crashed),
        TwitchText.errorFor('crashed'),
      );
    });

    test('statuses that say it all have no detail', () {
      for (final TwitchHubStatus status in <TwitchHubStatus>[
        TwitchHubStatus.unavailable,
        TwitchHubStatus.disabled,
        TwitchHubStatus.starting,
      ]) {
        expect(twitchStatusDetail(status), isNull, reason: '$status');
      }
    });

    test('health tones', () {
      expect(twitchHealthTone('healthy'), TwitchPillTone.good);
      expect(twitchHealthTone('degraded'), TwitchPillTone.warning);
      expect(twitchHealthTone('cooling_down'), TwitchPillTone.bad);
      expect(twitchHealthTone('open'), TwitchPillTone.bad);
      expect(twitchHealthTone('unknown'), TwitchPillTone.neutral);
      expect(twitchHealthTone(''), TwitchPillTone.neutral);
    });
  });

  group('diagnostics text', () {
    test('lists the counters, one per line, without any address', () {
      final String text = twitchDiagnosticsText(_diagnostics());
      expect(text, contains('bridge: open'));
      expect(text, contains('event transport: dartPortBinary'));
      expect(text, isNot(contains('(fallback)')));
      expect(text, contains('abi: 2'));
      expect(text, contains('binary lane: polls 40, decode failures 3'));
      expect(text, contains('teardown: confirmed true'));
      expect(text.split('\n'), hasLength(10));
      expect(text, contains('chat: none since the app started'));
      expect(text, isNot(contains('http')));
    });

    test('says whether a web session is linked and how the last sign-in on '
        'twitch.tv went', () {
      List<String> lines({bool? linked, TwitchWebSignInResult? last}) =>
          twitchDiagnosticsText(
            _diagnostics(webSessionLinked: linked, lastWebSignIn: last),
          ).split('\n').where((String l) => l.startsWith('web ')).toList();

      expect(lines(), <String>['web session: unknown']);
      expect(lines(linked: false), <String>['web session: not linked']);
      expect(
        lines(
          linked: true,
          last: const TwitchWebSignInResult(
            TwitchWebSignInStep.link,
            null,
            cookiesLeft: 2,
          ),
        ),
        <String>['web session: linked', 'web sign-in: link ok, cookies left 2'],
      );
      // Every step says its own name and code, so one report is enough.
      for (final TwitchWebSignInStep step in TwitchWebSignInStep.values) {
        expect(
          lines(linked: false, last: TwitchWebSignInResult(step, 'some_code')),
          <String>[
            'web session: not linked',
            'web sign-in: ${step.name} some_code, cookies left 0',
          ],
        );
      }
    });

    test('says why a chat was not joined', () {
      final TwitchChatTrace signedOut = TwitchChatTrace(
        TwitchChatPlayer.official,
      )..signedOut();
      expect(_chatLines(signedOut)[1], 'chat session: not joined (signed_out)');
      final TwitchChatTrace refused = TwitchChatTrace(TwitchChatPlayer.native)
        ..viewerAttached = true
        ..scopeMissing();
      expect(_chatLines(refused), <String>[
        'chat: native player, panel attached true, joins 0 started, '
            '0 succeeded, 0 failed, last join -',
        'chat session: not joined (scope_missing)',
        'chat counts: messages 0, resyncs 0, sends failed 0, '
            'other sessions: 0 messages, 0 events',
      ]);
    });

    test('tells a chat that never joined from one that got nothing', () {
      DateTime now = DateTime(2026);
      final TwitchChatTrace chat = TwitchChatTrace(
        TwitchChatPlayer.official,
        clock: () => now,
      );
      expect(_chatLines(chat), <String>[
        'chat: official player, panel attached false, joins 0 started, '
            '0 succeeded, 0 failed, last join -',
        'chat session: none',
        'chat counts: messages 0, resyncs 0, sends failed 0, '
            'other sessions: 0 messages, 0 events',
      ]);

      chat
        ..viewerAttached = true
        ..joinStarted();
      now = now.add(const Duration(seconds: 42));
      chat
        ..joined(current: true)
        ..sessionChanged('connected', null)
        ..messages = 3
        ..otherSessionMessages = 2
        ..resyncs = 1
        ..sendFailures = 4;
      expect(_chatLines(chat), <String>[
        'chat: official player, panel attached true, joins 1 started, '
            '1 succeeded, 0 failed, last join 42 s ago',
        'chat session: connected',
        'chat counts: messages 3, resyncs 1, sends failed 4, '
            'other sessions: 2 messages, 0 events',
      ]);
    });

    test('two overlapping joins: the older one is counted, the newer one says '
        'the state', () {
      final TwitchChatTrace chat = TwitchChatTrace(TwitchChatPlayer.native)
        ..joinStarted()
        ..joinStarted()
        ..joined(current: false);
      expect(chat.state, 'joining', reason: 'the newer one has not answered');
      chat.joinFailed('forbidden', current: true);
      expect(_chatLines(chat).take(2), <Matcher>[
        contains('joins 2 started, 1 succeeded, 1 failed'),
        equals('chat session: join failed (forbidden)'),
      ]);

      chat
        ..joinStarted()
        ..joinStarted()
        ..joined(current: true)
        ..joinFailed('network', current: false);
      expect(_chatLines(chat).take(2), <Matcher>[
        contains('joins 4 started, 2 succeeded, 2 failed'),
        equals('chat session: joined'),
      ]);
    });

    test('prints only codes it knows', () {
      final TwitchChatTrace chat = TwitchChatTrace(TwitchChatPlayer.native)
        ..joinStarted()
        ..joinFailed('forbidden', current: true);
      expect(_chatLines(chat)[1], 'chat session: join failed (forbidden)');
      // A login is shaped like a code, so an unknown one is never copied.
      chat.sessionChanged('some_state', 'some_streamer_name');
      expect(_chatLines(chat)[1], 'chat session: other (other)');
      expect(_chatLines(chat).join(), isNot(contains('some_')));
    });

    test('says when the fallback lane is used', () {
      expect(
        twitchDiagnosticsText(_diagnostics(fallback: true)),
        contains('event transport: dartPortBinary (fallback)'),
      );
    });
  });

  group('text', () {
    test('durations use the largest whole unit', () {
      expect(TwitchText.durationLabel(0), '0 s');
      expect(TwitchText.durationLabel(-5), '0 s');
      expect(TwitchText.durationLabel(500), '500 ms');
      expect(TwitchText.durationLabel(10000), '10 s');
      expect(TwitchText.durationLabel(60000), '1 min');
      expect(TwitchText.durationLabel(90000), '90 s');
      expect(TwitchText.durationLabel(900000), '15 min');
      expect(TwitchText.durationLabel(1500), '1.5 s');
    });

    test('the health interval is off at zero', () {
      expect(TwitchText.healthIntervalLabel(0), 'Off');
      expect(TwitchText.healthIntervalLabel(30000), '30 s');
    });

    test('the kept address is named by its host only', () {
      expect(
        TwitchText.endpointKeepAddress('https://r.example'),
        contains('https://r.example'),
      );
      expect(TwitchText.endpointKeepAddress(''), isNot(contains('(')));
    });

    test('the channel placeholders are the ones the core understands', () {
      expect(
        twitchUrlHasChannelPlaceholder(TwitchText.placeholderDollar),
        true,
      );
      expect(twitchUrlHasChannelPlaceholder(TwitchText.placeholderBrace), true);
    });

    test('every latency profile and event transport has its own label', () {
      expect(<String>{
        for (final String profile in kTwitchLatencyProfiles)
          TwitchText.latencyLabel(profile),
      }, hasLength(kTwitchLatencyProfiles.length));
      expect(<String>{
        for (final String transport in kTwitchEventTransports)
          TwitchText.transportLabel(transport),
      }, hasLength(kTwitchEventTransports.length));
      expect(
        TwitchText.latencyLabel(kTwitchLatencyStandard),
        TwitchText.latencyStandard,
      );
      expect(TwitchText.latencyLabel(kTwitchLatencyLow), TwitchText.latencyLow);
      expect(
        TwitchText.latencyLabel(kTwitchLatencyLowBandwidth),
        TwitchText.latencyLowBandwidth,
      );
      expect(
        TwitchText.transportLabel(kTwitchTransportAuto),
        TwitchText.transportAuto,
      );
      expect(
        TwitchText.transportLabel(kTwitchTransportBinary),
        TwitchText.transportBinary,
      );
      expect(
        TwitchText.transportLabel(kTwitchTransportJson),
        TwitchText.transportJson,
      );
    });

    test('the profile limit sentence names the limit', () {
      expect(
        TwitchText.errorFor('too_many_profiles'),
        contains('$kTwitchMaxEndpointProfiles'),
      );
    });
  });
}
