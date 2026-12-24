import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

import '../../../helpers/source_guard.dart';

// Source pins for the Twitch settings row and for the files behind it.
//
// What they protect fails silently otherwise: a row that shows up on iOS or in
// a build without the opt-in, a screen that quietly imports the app model (an
// import cycle), a worker that starts when a page opens, or an address that
// somebody else runs written into the app. Paths are relative to `fushi/`,
// where CI runs `flutter test`.

const String _twitchDir = 'lib/src/media/video/twitch';
const String _schemaPath = 'lib/src/settings/settings_schema_services.dart';

/// The session hub's own files: gate, vault, preferences, presets, profiles,
/// sign-in, shared Twitch theme and text.
const List<String> _hubFiles = <String>[
  'twitch_gate.dart',
  'twitch_secure_vault.dart',
  'twitch_languages.dart',
  'twitch_language_picker.dart',
  'twitch_endpoint_config.dart',
  'twitch_endpoint_store.dart',
  'twitch_proxy_presets.dart',
  'twitch_prefs.dart',
  'twitch_device_login.dart',
  'twitch_strings.dart',
  'twitch_theme.dart',
  'twitch_web_sign_in.dart',
  'twitch_session_hub.dart',
];

/// The settings files that must exist (a new one is scanned too).
const List<String> _settingsFileNames = <String>[
  'twitch_settings_account.dart',
  'twitch_settings_client_id.dart',
  'twitch_settings_common.dart',
  'twitch_settings_endpoints.dart',
  'twitch_settings_network.dart',
  'twitch_settings_page.dart',
  'twitch_settings_playback.dart',
];

/// What a settings or hub file may import from this package.
const List<String> _settingsImportPrefixes = <String>[
  'src/media/video/twitch/',
  'src/utils/',
];
const List<String> _hubImportPrefixes = <String>[
  'src/media/video/twitch/',
  'src/utils/',
  'src/models/store_compliance.dart',
  // Names only; it imports nothing.
  'src/models/preference_keys.dart',
];

/// The Twitch front end (feed, player, chat) and the places that import the
/// settings: importing any of them from the hub or the settings would close an
/// import cycle.
const List<String> _frontEnd = <String>[
  'twitch_feed_page',
  'twitch_channel_page',
  'twitch_embed_player_page',
  'twitch_playback_launcher',
  'twitch_stream_card',
  'twitch_video_client',
  'twitch_live_chat',
  'app_model',
  '/pages/',
  '/settings/',
];

/// Addresses and names that must not appear in code: Twitch's own hosts (the
/// native core owns every request), third-party resolvers and ad-block lists,
/// and a client secret (Fushi never asks for one).
const List<String> _bannedLiterals = <String>[
  'api.twitch.tv',
  'id.twitch.tv',
  'gql.twitch.tv',
  'ttvnw.net',
  'jtvnw.net',
  'ttv.lol',
  'purpletv',
  'rhhhhhhh.live',
  'client_secret',
  'client-secret',
  'clientsecret',
  'adblock',
  'twitch_api',
  'twitch-irc',
];

/// The web sign-in removes the browser's cookies of Twitch's sign-in host, so it
/// names that host. It sends nothing there.
const Map<String, String> _namedForItsCookies = <String, String>{
  'twitch_web_sign_in.dart': 'id.twitch.tv',
};

/// Built-in opt-in third-party proxy preset domains are allowed strictly inside
/// [_presetRegistryFile] per user decision 2026-12-22
/// (`docs/agent/decision-board.md`), and banned in every other file.
const String _presetRegistryFile = 'twitch_proxy_presets.dart';
const List<String> _presetConfinementLiterals = <String>[
  'luminous.dev',
  'cdn-perfprod.com',
];

final RegExp _packageImport = RegExp(r"import\s+'package:fushi/([^']+)'");

/// A Material control used bare, as opposed to its `Fushi*` / `adaptive*`
/// counterpart (the name must not continue a longer one).
final RegExp _bareControl = RegExp(
  r'(?<![A-Za-z0-9_])'
  r'(ElevatedButton|FilledButton|OutlinedButton|TextButton|IconButton|'
  r'SegmentedButton|Switch|Chip|ChoiceChip|FilterChip|ActionChip|'
  r'CircularProgressIndicator|LinearProgressIndicator|ListTile|Card|'
  r'SnackBar|Tooltip|Badge|RefreshIndicator|CircleAvatar|MenuAnchor|'
  r'PopupMenuButton|AlertDialog)\s*(<[^>(]*>)?\s*\(',
);

/// Things the settings files must not use, by what to use instead.
final Map<String, RegExp> _bannedInSettings = <String, RegExp>{
  'a Flutter material / cupertino import (use material_ui / cupertino_ui)':
      RegExp(r'package:flutter/(material|cupertino)\.dart'),
  'a raw Icons glyph (use FushiIcons)': RegExp(r'(?<![A-Za-z0-9_])Icons\.'),
  'a Curves curve (use the motion tokens)': RegExp(
    r'(?<![A-Za-z0-9_])Curves\.',
  ),
  'a literal fontSize (use the text theme)': RegExp(r'fontSize:\s*\d'),
  'a bare Material control (use the Fushi / adaptive widgets)': _bareControl,
};

String _read(String path) {
  final File file = File(path);
  expect(
    file.existsSync(),
    isTrue,
    reason: 'expected file at ${file.absolute.path}',
  );
  return file.readAsStringSync();
}

String _name(File file) => file.uri.pathSegments.last;

/// The source without its comments (string literals stay).
String _code(File file) => maskComments(_read(file.path));

List<File> _settingsFiles() {
  final List<File> files = <File>[
    for (final FileSystemEntity entity in Directory(_twitchDir).listSync())
      if (entity is File &&
          RegExp(r'twitch_settings_\w+\.dart$').hasMatch(entity.path))
        entity,
  ];
  files.sort((File a, File b) => a.path.compareTo(b.path));
  return files;
}

List<File> _ownedFiles() => <File>[
  for (final String name in _hubFiles) File('$_twitchDir/$name'),
  ..._settingsFiles(),
];

List<String> _importedPaths(String code) => <String>[
  for (final RegExpMatch match in _packageImport.allMatches(code))
    match.group(1)!,
];

String _schemaCode() => compactCode(_read(_schemaPath));

void main() {
  group('the Settings row', () {
    test('comes after the Stremio row and shows only where the gate says', () {
      final String schema = _schemaCode();
      final int stremio = schema.indexOf("id:'services.stremio'");
      final int twitch = schema.indexOf("id:'services.twitch'");
      expect(stremio, greaterThanOrEqualTo(0));
      expect(
        twitch,
        greaterThan(stremio),
        reason: 'appended after the Stremio row, never before it.',
      );
      expect(
        "id:'services.twitch'".allMatches(schema).length,
        1,
        reason: 'one row.',
      );
      final String row = schema.substring(twitch);
      expect(
        row.substring(0, row.indexOf('body:')),
        contains(
          'visible:(_)=>isTwitchSourcesAvailable,'
          'child:()=>SettingsDestination(',
        ),
        reason:
            'the row is shown only where the Twitch gate says so, '
            'so iOS and a build without the opt-in never list it.',
      );
    });

    test(
      'knows the gate, the page and the text, and nothing of the session',
      () {
        final String schema = _schemaCode();
        final Set<String> twitchImports = <String>{
          for (final RegExpMatch match in RegExp(
            r"import'package:fushi/src/media/video/twitch/(\w+\.dart)'",
          ).allMatches(schema))
            match.group(1)!,
        };
        expect(twitchImports, <String>{
          'twitch_gate.dart',
          'twitch_settings_page.dart',
          'twitch_strings.dart',
        });
        expect(schema, isNot(contains('package:fushi_twitch')));
        expect(schema, isNot(contains('TwitchSessionHub')));
        expect(schema, isNot(contains('TwitchClient(')));
        expect(
          RegExp(
            r'TwitchSettingsPage\(database:c\.appModel\.database,'
            r'standalone:false,?\)',
          ).hasMatch(schema),
          isTrue,
          reason: 'inside the Settings app the page is a body, not a screen.',
        );
      },
    );
  });

  group('the settings files', () {
    test('are all there, so the scans below cannot pass on nothing', () {
      expect(_settingsFiles().map(_name), containsAll(_settingsFileNames));
    });

    test('use design-system widgets only', () {
      for (final File file in _settingsFiles()) {
        final String code = _code(file);
        _bannedInSettings.forEach((String what, RegExp pattern) {
          expect(
            pattern.hasMatch(code),
            isFalse,
            reason: '${_name(file)} uses $what.',
          );
        });
      }
    });

    test('import the Twitch leaves and the design system only', () {
      for (final File file in _settingsFiles()) {
        for (final String path in _importedPaths(_code(file))) {
          expect(
            _settingsImportPrefixes.any(path.startsWith),
            isTrue,
            reason:
                '${_name(file)} imports $path. A settings file imports the '
                'Twitch files and src/utils only: never the app model, a page '
                'or src/settings, so it cannot join an import cycle.',
          );
        }
      }
    });

    test(
      'the page enters with the shared motion and is a screen by default',
      () {
        final String page = _code(
          File('$_twitchDir/twitch_settings_page.dart'),
        );
        expect(page, contains('FushiEntranceScope('));
        expect(page, contains('FushiStaggeredEntrance('));
        expect(
          compactCode(page),
          contains('this.standalone=true,'),
          reason: 'the Twitch tab pushes TwitchSettingsPage(database:) as is.',
        );
      },
    );
  });

  group('the session hub files', () {
    test('write no third-party address, credential or Twitch host', () {
      for (final File file in _ownedFiles()) {
        final String name = _name(file);
        final String code = _code(file).toLowerCase();
        for (final String banned in _bannedLiterals) {
          if (_namedForItsCookies[name] == banned) continue;
          expect(
            code.contains(banned),
            isFalse,
            reason:
                '$name contains "$banned". Credentials, Twitch API hosts and '
                'unverified third-party hosts stay out of Dart code.',
          );
        }
        if (name != _presetRegistryFile) {
          for (final String confined in _presetConfinementLiterals) {
            expect(
              code.contains(confined),
              isFalse,
              reason:
                  '$name contains "$confined". Built-in proxy preset hosts '
                  '(user decision 2026-12-22) are confined strictly to '
                  '$_presetRegistryFile.',
            );
          }
        }
      }
    });

    test('import the gate, the design system and their own leaves only', () {
      for (final File file in _ownedFiles()) {
        for (final String path in _importedPaths(_code(file))) {
          expect(
            _hubImportPrefixes.any(path.startsWith),
            isTrue,
            reason: '${_name(file)} imports $path.',
          );
          for (final String front in _frontEnd) {
            expect(
              path.contains(front),
              isFalse,
              reason:
                  '${_name(file)} imports $path: the hub and the settings '
                  'sit under the feed and the player, never over them.',
            );
          }
        }
      }
    });

    test('only the gate looks at the platform', () {
      for (final File file in _ownedFiles()) {
        if (_name(file) == 'twitch_gate.dart') continue;
        expect(
          RegExp(r'\bPlatform\.is\w+|\bisIOS\b').hasMatch(_code(file)),
          isFalse,
          reason:
              '${_name(file)} tests the platform itself. The decision is '
              'written once, in twitch_gate.dart (StoreRestrictedCapability).',
        );
      }
    });

    test('write nothing to a log', () {
      final RegExp logging = RegExp(
        r'(?<![A-Za-z0-9_.])(print|debugPrint|debugPrintStack)\s*\(|'
        r'developer\.log|FlutterError\.reportError',
      );
      for (final File file in _ownedFiles()) {
        expect(
          logging.hasMatch(_code(file)),
          isFalse,
          reason:
              '${_name(file)} logs. The sign-in, the profile addresses and '
              'the Client ID must not reach a log, even by accident.',
        );
      }
    });

    test('read no build flag for direct playback (the video source only)', () {
      // The source is the user's: `twitch_prefs.dart` stores it and the hub
      // tells the core. The compile-time flag of earlier builds must not come
      // back; `twitch_private_api_confinement_guard_test.dart` pins the rest.
      for (final File file in _ownedFiles()) {
        expect(
          _code(file).toLowerCase().contains('direct_playback'),
          isFalse,
          reason:
              '${_name(file)} mentions a direct-playback build flag. '
              'What plays a stream is chosen in the settings only.',
        );
      }
    });
  });
}
