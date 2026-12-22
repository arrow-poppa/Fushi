import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:fushi/src/media/video/twitch/twitch_gate.dart';
import 'package:fushi/src/models/store_compliance.dart';

import '../../../helpers/source_guard.dart';

/// The Twitch front end exists only in builds with `FUSHI_TWITCH=true`, and
/// never where `StoreRestrictedCapability.onlineVideoSource` is unavailable
/// (iOS). These pins keep that decision written once and checked before
/// anything native is created.
void main() {
  const String dir = 'lib/src/media/video/twitch';

  String read(String path) {
    final File file = File(path);
    expect(
      file.existsSync(),
      isTrue,
      reason: 'expected file at ${file.absolute.path}',
    );
    return file.readAsStringSync();
  }

  List<File> allTwitchFiles() => <File>[
    for (final FileSystemEntity e in Directory(dir).listSync())
      if (e is File && e.path.endsWith('.dart')) e,
  ];

  /// The files of the session, sign-in and settings (the player, the media
  /// client, the chat controller, the channel page and the feed are written
  /// separately and are not scanned here).
  List<File> ownFiles() => <File>[
    for (final File file in allTwitchFiles())
      if (!file.path.contains('twitch_video_client') &&
          !file.path.contains('twitch_live_chat') &&
          !file.path.contains('twitch_feed') &&
          !file.path.contains('twitch_channel_page') &&
          !file.path.contains('twitch_embed_player') &&
          !file.path.contains('twitch_playback_launcher'))
        file,
  ];

  group('gate', () {
    test('is written once: build opt-in AND onlineVideoSource', () {
      final String gate = compactCode(read('$dir/twitch_gate.dart'));
      expect(
        gate,
        contains(
          "constboolkTwitchBuildEnabled=bool.fromEnvironment('FUSHI_TWITCH');",
        ),
      );
      expect(
        gate,
        contains(
          'onlineVideoSourceAvailable:'
          'StoreRestrictedCapability.onlineVideoSource.isAvailable,',
        ),
      );
      expect(gate, isNot(contains('Platform.isIOS')));
    });

    test('iOS never gets Twitch, a build without the flag neither', () {
      expect(
        twitchAvailableOn(
          buildEnabled: true,
          onlineVideoSourceAvailable: StoreRestrictedCapability
              .onlineVideoSource
              .availableOn(isIOS: true),
        ),
        isFalse,
        reason: 'iOS never gets Twitch, even in a build with the flag.',
      );
      expect(
        twitchAvailableOn(
          buildEnabled: false,
          onlineVideoSourceAvailable: StoreRestrictedCapability
              .onlineVideoSource
              .availableOn(isIOS: false),
        ),
        isFalse,
        reason: 'no flag, no Twitch.',
      );
      expect(
        twitchAvailableOn(
          buildEnabled: true,
          onlineVideoSourceAvailable: StoreRestrictedCapability
              .onlineVideoSource
              .availableOn(isIOS: false),
        ),
        isTrue,
      );
    });
  });

  group('sources', () {
    test('no Twitch file branches on the iOS platform itself', () {
      final List<String> offenders = <String>[
        for (final File file in allTwitchFiles())
          if (compactCode(file.readAsStringSync()).contains('Platform.isIOS'))
            file.path,
      ];
      expect(
        offenders,
        isEmpty,
        reason: 'the gate in twitch_gate.dart is the only decision.',
      );
    });

    test('the native client is created in exactly one place', () {
      final List<String> creators = <String>[];
      for (final FileSystemEntity e in Directory(
        'lib',
      ).listSync(recursive: true)) {
        if (e is! File || !e.path.endsWith('.dart')) continue;
        final String code = compactCode(e.readAsStringSync());
        final int count = RegExp(
          r'(?<![A-Za-z0-9_])TwitchClient\(',
        ).allMatches(code).length;
        if (count > 0) {
          creators.add('${e.path.replaceAll('\\', '/')}:$count');
        }
      }
      expect(creators, <String>['$dir/twitch_session_hub.dart:1']);
    });

    test('the hub checks the gate before it touches anything', () {
      final String hub = compactCode(read('$dir/twitch_session_hub.dart'));
      expect(
        hub,
        contains(
          'Future<TwitchClient>ensureReady()async{'
          'if(!_gate())throwconstTwitchHubException(TwitchHubCode.unavailable);',
        ),
      );
      expect(
        hub,
        contains(
          'voidattach(FushiDatabasedatabase){if(!_gate()||_prefs!=null)return;',
        ),
      );
      expect(
        hub.indexOf('if(!_gate())throwconstTwitchHubException'),
        lessThan(hub.indexOf('awaitloadSettings();')),
      );
      expect(
        hub.indexOf('awaitloadSettings();'),
        lessThan(hub.indexOf('_start(clientId,')),
        reason: 'settings first, then the lazy start.',
      );
    });

    test('a missing Client ID stops the start before anything is created', () {
      final String hub = compactCode(read('$dir/twitch_session_hub.dart'));
      final int missing = hub.indexOf(
        'throwconstTwitchHubException(TwitchHubCode.clientIdMissing);',
      );
      expect(missing, greaterThan(0));
      expect(
        missing,
        lessThan(hub.indexOf('_start(clientId,')),
        reason: 'no Client ID, no worker, no vault read.',
      );
    });

    test('the Twitch redirect is handled before the cloud-sync code check', () {
      final String main = compactCode(read('lib/main.dart'));
      final int branch = main.indexOf(
        "if(provider=='twitch'){await_handleTwitchRedirect(uri);return;}",
      );
      expect(branch, greaterThan(0));
      expect(
        branch,
        lessThan(main.indexOf("finalString?code=uri.queryParameters['code'];")),
        reason: 'a refusal arrives with error= and no code.',
      );
      expect(
        main,
        contains(
          'Future<void>_handleTwitchRedirect(Uriuri)async{'
          'if(!isTwitchSourcesAvailable)return;',
        ),
      );
    });

    test('no third-party endpoint or credential is written in the code', () {
      // User decision (2026-12-22, docs/agent/decision-board.md): opt-in
      // third-party proxy preset hostnames are confined strictly to
      // `twitch_proxy_presets.dart`. Every other forbidden host, credential,
      // and proxy domain stays banned everywhere in Twitch Dart code.
      const List<String> globallyForbidden = <String>[
        'purpletv',
        'ttv.lol',
        'jtvnw.net',
        'usher.ttvnw',
        'gql.twitch',
        'api.twitch',
        'id.twitch',
        'client_secret',
        'client-secret',
        'rhhhhhhh.live',
      ];
      const List<String> presetHostLiterals = <String>[
        'luminous.dev',
        'cdn-perfprod.com',
      ];
      const String presetRegistryFile = 'twitch_proxy_presets.dart';
      final List<String> offenders = <String>[];
      for (final File file in allTwitchFiles()) {
        final String name = file.uri.pathSegments.last;
        final String code = maskComments(file.readAsStringSync()).toLowerCase();
        for (final String needle in globallyForbidden) {
          if (code.contains(needle)) offenders.add('${file.path}: $needle');
        }
        if (name != presetRegistryFile) {
          for (final String needle in presetHostLiterals) {
            if (code.contains(needle)) offenders.add('${file.path}: $needle');
          }
        }
      }
      expect(offenders, isEmpty);
    });
  });
}
