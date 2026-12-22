import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

import '../../../helpers/source_guard.dart' show compactCode;

// Twitch's internal web services (the GraphQL endpoint with its persisted
// queries, the usher playlist service and the web player's public client id) are
// used for one opt-in feature: direct playback behind the "Use Twitch's internal
// API" switch (docs/agent/decision-board.md, 2026-12-22). The user's approval
// covers ONE module. Everything that names those services lives in
// `native/fushi_twitch/src/gql.rs`; nothing else, in Rust or Dart, may spell
// their hosts, operation names, hashes or client id, so the next place that
// quietly starts talking to them fails here first.
//
// Paths are relative to `fushi/`, where CI runs `flutter test`.

const String _nativeSrc = '../native/fushi_twitch/src';
const String _allowed = 'gql.rs';

/// The directories whose sources are scanned: the crate, the Dart package that
/// wraps it and the whole app.
const List<String> _scanned = <String>[
  _nativeSrc,
  '../packages/fushi_twitch/lib',
  'lib',
];

/// What only the confined module may write. Hosts are compared in lower case,
/// the rest as written.
const List<String> _hostNeedles = <String>['gql.twitch.tv', 'ttvnw.net'];
const List<String> _exactNeedles = <String>[
  // Operation names of the web player's playback-token requests.
  'PlaybackAccessToken',
  'VideoAccessToken',
  // The persisted-query envelope.
  'persistedQuery',
  // The public client id of the web player.
  'kimne78kx3ncx6brgo4mv6wki5h1ko',
];

List<File> _sources() {
  final List<File> files = <File>[];
  for (final String root in _scanned) {
    final Directory directory = Directory(root);
    expect(
      directory.existsSync(),
      isTrue,
      reason: '$root is missing, so the scan below would pass on nothing.',
    );
    for (final FileSystemEntity entity in directory.listSync(recursive: true)) {
      if (entity is! File) continue;
      if (entity.path.endsWith('.rs') || entity.path.endsWith('.dart')) {
        files.add(entity);
      }
    }
  }
  files.sort((File a, File b) => a.path.compareTo(b.path));
  return files;
}

String _name(File file) => file.path.replaceAll('\\', '/');

bool _isConfined(File file) => _name(file) == '$_nativeSrc/$_allowed';

/// The whole text, comments included: a comment that names the services
/// belongs next to the code that talks to them, so it is confined as well.
String _code(File file) => file.readAsStringSync();

void main() {
  group("Twitch's internal API stays inside gql.rs", () {
    test('the confined module is there and does name the services', () {
      final File module = File('$_nativeSrc/$_allowed');
      expect(module.existsSync(), isTrue);
      final String code = _code(module);
      for (final String host in _hostNeedles) {
        expect(code.toLowerCase(), contains(host), reason: '$host in gql.rs');
      }
      for (final String needle in _exactNeedles) {
        expect(code, contains(needle), reason: '$needle in gql.rs');
      }
    });

    test('no other Rust or Dart source of the crate, the package or the app '
        'names a host, an operation, a hash or the client id', () {
      final List<File> files = _sources();
      expect(
        files.length,
        greaterThan(50),
        reason: 'the scan reaches the crate, the package and the app',
      );
      for (final File file in files) {
        if (_isConfined(file)) continue;
        final String code = _code(file);
        final String lower = code.toLowerCase();
        for (final String host in _hostNeedles) {
          expect(
            lower.contains(host),
            isFalse,
            reason:
                '${_name(file)} names $host. Twitch\'s internal API lives in '
                '$_allowed only (decision board, 2026-12-22).',
          );
        }
        for (final String needle in _exactNeedles) {
          expect(
            code.contains(needle),
            isFalse,
            reason:
                '${_name(file)} contains "$needle". Twitch\'s internal API '
                'lives in $_allowed only (decision board, 2026-12-22).',
          );
        }
      }
    });

    test('no build flag can switch it on', () {
      // The switch is the user's: a preference handed to the core at run time.
      final RegExp define = RegExp(
        r"(?:bool|String|int)\.fromEnvironment\(\s*'([^']+)'",
      );
      final Set<String> allowed = <String>{
        'FUSHI_TWITCH',
        'FUSHI_TWITCH_CLIENT_ID',
      };
      for (final File file in _sources()) {
        final String name = _name(file);
        if (!name.contains('twitch') && !name.contains('video_fushi_page')) {
          continue;
        }
        for (final RegExpMatch match in define.allMatches(_code(file))) {
          expect(
            allowed,
            contains(match.group(1)),
            reason:
                '${_name(file)} reads the build define ${match.group(1)}. '
                'Twitch\'s internal API is a runtime switch, not a build flag.',
          );
        }
      }
      final String prefs = File(
        'lib/src/media/video/twitch/twitch_prefs.dart',
      ).readAsStringSync();
      expect(
        compactCode(prefs),
        contains('kTwitchUseInternalApiDefault=false;'),
        reason: 'the switch is off until the user turns it on.',
      );
    });
  });
}
