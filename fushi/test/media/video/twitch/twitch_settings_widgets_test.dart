import 'package:flutter_test/flutter_test.dart';
import 'package:fushi/src/media/video/twitch/twitch_endpoint_config.dart';
import 'package:fushi/src/media/video/twitch/twitch_endpoint_store.dart';
import 'package:fushi/src/media/video/twitch/twitch_prefs.dart';
import 'package:fushi/src/media/video/twitch/twitch_session_hub.dart';
import 'package:fushi/src/media/video/twitch/twitch_settings_account.dart';
import 'package:fushi/src/media/video/twitch/twitch_settings_endpoints.dart';
import 'package:fushi/src/media/video/twitch/twitch_settings_network.dart';
import 'package:fushi/src/media/video/twitch/twitch_settings_page.dart';
import 'package:fushi/src/media/video/twitch/twitch_settings_playback.dart';
import 'package:fushi/src/media/video/twitch/twitch_sign_in_panel.dart';
import 'package:fushi/src/media/video/twitch/twitch_strings.dart';
import 'package:fushi/src/utils/components/fushi_material_components.dart'
    show FushiTextField;
import 'package:fushi/src/utils/components/glass/fushi_glass_buttons.dart'
    show FushiFilledButton, FushiOutlinedButton;
import 'package:fushi/src/utils/components/settings_shared.dart'
    show AdaptiveSettingsSwitchRow;
import 'package:fushi_core/fushi_core.dart' show FushiDatabase;
import 'package:fushi_twitch/fushi_twitch.dart'
    show TwitchClient, TwitchEventTransport, TwitchVault;
import 'package:material_ui/material_ui.dart';

import 'twitch_fake_client.dart';

// The settings are built from the hub only, so these tests give them a hub with
// in-memory storage and a client factory that must not be reached (or fails
// with a message that looks like a secret). The native library is never loaded.

const String _clientId = 'abcdefghij0123456789';
const Map<String, String> _withClientId = <String, String>{
  kTwitchClientIdKey: '"$_clientId"',
};
const String _secretUrl =
    r'https://resolver.example/key-SECRET123/$channelName';
const String _secretMessage = 'secret=hunter2';

class _FakeDatabase extends Fake implements FushiDatabase {}

class _Storage {
  _Storage([Map<String, String>? initial])
    : values = <String, String>{...?initial};

  final Map<String, String> values;
  int reads = 0;
  final List<String> writes = <String>[];

  Future<String?> read(String key) async {
    reads++;
    return values[key];
  }

  Future<void> write(String key, String value) async {
    writes.add(key);
    values[key] = value;
  }
}

class _MemoryVault implements TwitchVault {
  _MemoryVault([this.value]);

  String? value;
  int reads = 0;
  final List<String?> writes = <String?>[];

  @override
  Future<String?> read() async {
    reads++;
    return value;
  }

  @override
  Future<void> write(String? next) async {
    writes.add(next);
    value = next;
  }
}

class _Rig {
  _Rig({
    this.gate = true,
    Map<String, String>? prefs,
    String? profilesJson,
    TwitchClient Function(String, TwitchEventTransport)? make,
  }) : storage = _Storage(prefs),
       profiles = _MemoryVault(profilesJson),
       _make = make;

  final bool gate;
  final TwitchClient Function(String, TwitchEventTransport)? _make;
  final _Storage storage;
  final _MemoryVault profiles;
  final _MemoryVault credentials = _MemoryVault();
  final FushiDatabase database = _FakeDatabase();
  int clientsCreated = 0;

  late final TwitchSessionHub hub = TwitchSessionHub.forTesting(
    gate: () => gate,
    clientFactory: (String id, TwitchEventTransport transport) {
      clientsCreated++;
      final TwitchClient Function(String, TwitchEventTransport)? make = _make;
      if (make != null) return make(id, transport);
      throw StateError(_secretMessage);
    },
    prefsFactory: (FushiDatabase db) =>
        TwitchPrefsStore(read: storage.read, write: storage.write),
    endpointsFactory: () => TwitchEndpointStore(vault: profiles),
    credentialVaultFactory: () => credentials,
  );
}

_Rig _rig({
  bool gate = true,
  Map<String, String>? prefs,
  String? profilesJson,
  TwitchClient Function(String, TwitchEventTransport)? make,
}) {
  final _Rig rig = _Rig(
    gate: gate,
    prefs: prefs,
    profilesJson: profilesJson,
    make: make,
  );
  addTearDown(() => rig.hub.dispose());
  return rig;
}

String get _oneProfile =>
    encodeTwitchEndpointProfiles(const <TwitchEndpointProfile>[
      TwitchEndpointProfile(id: 'main', url: _secretUrl, name: 'Main'),
    ]);

/// Shows [child] in a tall window (900 wide unless [size] says otherwise) so
/// every section is on screen. Like the Settings app, it hosts the page in a
/// scroller of its own; the page is a plain column there.
Future<void> _show(
  WidgetTester tester,
  Widget child, {
  Size size = const Size(900, 4000),
}) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(
    MaterialApp(
      home: Scaffold(
        body: SingleChildScrollView(
          child: Padding(padding: const EdgeInsets.all(16), child: child),
        ),
      ),
    ),
  );
  await tester.pump();
  await tester.pumpAndSettle();
}

/// Shows [screen] as the whole app, in a window of [size].
Future<void> _showScreen(
  WidgetTester tester,
  Widget screen, {
  required Size size,
}) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(MaterialApp(home: screen));
  await tester.pump();
  await tester.pumpAndSettle();
}

/// Taps [finder] after scrolling it into view. The page is a plain column in a
/// scroller, so a row far down can lie past the window however tall the window
/// is made: every tap here scrolls to its target first instead of betting on a
/// window size that the next row would outgrow.
Future<void> _tapIn(WidgetTester tester, Finder finder) async {
  await tester.ensureVisible(finder);
  await tester.pump();
  await tester.tap(finder);
  await tester.pumpAndSettle();
}

Future<void> _tapText(WidgetTester tester, String text) =>
    _tapIn(tester, find.text(text));

VoidCallback? _pressOf<T extends Widget>(
  WidgetTester tester,
  String label,
  VoidCallback? Function(T) press,
) => press(tester.widget<T>(find.widgetWithText(T, label)));

void main() {
  group('the page', () {
    testWidgets(
      'a closed gate shows the not-available text and reads nothing',
      (WidgetTester tester) async {
        final _Rig rig = _rig(gate: false, prefs: _withClientId);
        await _show(
          tester,
          TwitchSettingsPage(
            database: rig.database,
            standalone: false,
            hub: rig.hub,
          ),
        );
        expect(find.text(TwitchText.settingsNotAvailable), findsOneWidget);
        expect(find.byType(FushiTextField), findsNothing);
        expect(rig.storage.reads, 0);
        expect(rig.profiles.reads, 0);
        expect(rig.clientsCreated, 0);
      },
    );

    testWidgets('opening it reads the settings and starts nothing', (
      WidgetTester tester,
    ) async {
      final _Rig rig = _rig(prefs: _withClientId);
      await _show(
        tester,
        TwitchSettingsPage(
          database: rig.database,
          standalone: false,
          hub: rig.hub,
        ),
      );
      expect(
        find.byKey(const ValueKey<String>('twitch-settings')),
        findsOneWidget,
      );
      expect(rig.hub.prepared, isTrue);
      expect(rig.hub.status, TwitchHubStatus.idle);
      expect(find.text(TwitchText.statusIdle), findsOneWidget);
      expect(rig.clientsCreated, 0);
      expect(rig.credentials.reads, 0);
    });

    testWidgets('without a Client ID it asks for one and cannot start', (
      WidgetTester tester,
    ) async {
      final _Rig rig = _rig();
      await _show(
        tester,
        TwitchSettingsPage(
          database: rig.database,
          standalone: false,
          hub: rig.hub,
        ),
      );
      expect(rig.hub.status, TwitchHubStatus.needsClientId);
      expect(rig.hub.canStart, isFalse);
      expect(find.text(TwitchText.statusNeedsClientId), findsOneWidget);
      expect(find.text(TwitchText.settingsNeedsClientId), findsOneWidget);
      expect(find.text(TwitchText.accountNeedsSetup), findsOneWidget);
      expect(find.text(TwitchText.signIn), findsNothing);
      expect(
        _pressOf<FushiFilledButton>(
          tester,
          TwitchText.startWorker,
          (FushiFilledButton b) => b.onPressed,
        ),
        isNull,
      );
      expect(rig.clientsCreated, 0);
    });

    testWidgets('a saved Client ID is shown shortened and starts nothing', (
      WidgetTester tester,
    ) async {
      final _Rig rig = _rig();
      await _show(
        tester,
        TwitchSettingsPage(
          database: rig.database,
          standalone: false,
          hub: rig.hub,
        ),
      );
      await tester.enterText(find.byType(FushiTextField).first, _clientId);
      await tester.pump();
      await _tapText(tester, TwitchText.clientIdSave);
      expect(rig.hub.prefs!.clientId, _clientId);
      expect(rig.storage.values[kTwitchClientIdKey], contains(_clientId));
      // The whole value is never on screen, not even in the field.
      expect(find.textContaining(_clientId), findsNothing);
      expect(find.text(TwitchText.clientIdStored('abcd…6789')), findsOneWidget);
      expect(find.text(TwitchText.clientIdSaved), findsOneWidget);
      expect(rig.hub.status, TwitchHubStatus.idle);
      expect(rig.clientsCreated, 0);
    });

    testWidgets('something that is not a Client ID is refused', (
      WidgetTester tester,
    ) async {
      final _Rig rig = _rig();
      await _show(
        tester,
        TwitchSettingsPage(
          database: rig.database,
          standalone: false,
          hub: rig.hub,
        ),
      );
      await tester.enterText(
        find.byType(FushiTextField).first,
        'not a client id!',
      );
      await tester.pump();
      await _tapText(tester, TwitchText.clientIdSave);
      expect(find.text(TwitchText.clientIdInvalid), findsOneWidget);
      expect(rig.hub.prefs!.clientId, isEmpty);
      expect(rig.storage.writes, isEmpty);
    });

    testWidgets('every section fits a narrow phone without overflowing', (
      WidgetTester tester,
    ) async {
      final _Rig rig = _rig(prefs: _withClientId, profilesJson: _oneProfile);
      await _show(
        tester,
        TwitchSettingsPage(
          database: rig.database,
          standalone: false,
          hub: rig.hub,
        ),
        size: const Size(360, 4000),
      );
      for (final String section in <String>[
        'overview',
        'client-id',
        'account',
        'feed',
        'playback',
        'health',
        'filter',
        'diagnostics',
      ]) {
        expect(
          find.byKey(ValueKey<String>('twitch-section-$section')),
          findsOneWidget,
          reason: section,
        );
      }
      expect(
        find.byKey(const ValueKey<String>('twitch-section-endpoints')),
        findsNothing,
      );
      expect(tester.takeException(), isNull);

      // Automatic mode (default) shows the proxy picker and persists preferred
      // preset selection without starting worker.
      expect(
        find.byKey(const ValueKey<String>('twitch-proxy-presets')),
        findsOneWidget,
      );
      expect(find.text(TwitchText.proxyThirdPartyTag), findsOneWidget);
      await _tapIn(
        tester,
        find.byKey(const ValueKey<String>('twitch-proxy-row-preset.pp_na')),
      );
      expect(rig.hub.playbackSource, TwitchPlaybackSource.automatic);
      expect(rig.hub.prefs!.proxyPresetId, 'preset.pp_na');
      expect(tester.takeException(), isNull);

      // Tapping Automatic row clears pinned preset back to automatic order.
      await _tapIn(
        tester,
        find.byKey(const ValueKey<String>('twitch-proxy-row-auto')),
      );
      expect(rig.hub.prefs!.proxyPresetId, isEmpty);

      // Official player mode hides proxy picker and shows official card.
      await _tapText(tester, TwitchText.playbackSourceOfficial);
      expect(
        find.byKey(const ValueKey<String>('twitch-playback-official-card')),
        findsOneWidget,
      );
      expect(rig.hub.playbackSource, TwitchPlaybackSource.officialPlayer);

      // Custom endpoint mode reveals custom profiles and routing sections.
      await _tapText(tester, TwitchText.playbackSourceCustom);
      for (final String section in <String>['endpoints', 'routing']) {
        expect(
          find.byKey(ValueKey<String>('twitch-section-$section')),
          findsOneWidget,
          reason: section,
        );
      }
      expect(rig.hub.playbackSource, TwitchPlaybackSource.customEndpoint);
      expect(rig.clientsCreated, 0);
      // A RenderFlex that overflowed is reported as an exception.
      expect(tester.takeException(), isNull);
    });

    testWidgets('as a screen it scrolls by itself down to the last section', (
      WidgetTester tester,
    ) async {
      final _Rig rig = _rig(prefs: _withClientId);
      await _showScreen(
        tester,
        TwitchSettingsPage(database: rig.database, hub: rig.hub),
        size: const Size(402, 700),
      );
      expect(find.byType(ListView), findsWidgets);
      await tester.ensureVisible(
        find.byKey(const ValueKey<String>('twitch-section-diagnostics')),
      );
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(rig.clientsCreated, 0);
    });
  });

  group('the account', () {
    testWidgets(
      'checking the account starts the worker only when asked, and fails by code',
      (WidgetTester tester) async {
        final _Rig rig = _rig(prefs: _withClientId);
        await rig.hub.prepare(rig.database);
        await _show(tester, TwitchAccountSection(hub: rig.hub));
        expect(rig.clientsCreated, 0);
        // Nothing has asked the worker, so the session is not known: the one
        // thing offered is to check it, not to sign in.
        expect(find.text(TwitchText.signIn), findsNothing);
        await _tapText(tester, TwitchText.accountCheck);
        expect(rig.clientsCreated, 1);
        // A start that failed says why by its code, never by what it said.
        expect(find.text(TwitchText.errorFor('bridge')), findsOneWidget);
        expect(find.textContaining('hunter2'), findsNothing);
        expect(rig.hub.status, TwitchHubStatus.failed);
      },
    );
  });

  group('the live resolver', () {
    testWidgets('a stored address is never shown again', (
      WidgetTester tester,
    ) async {
      final _Rig rig = _rig(prefs: _withClientId, profilesJson: _oneProfile);
      await rig.hub.prepare(rig.database);
      await _show(tester, TwitchEndpointsSection(hub: rig.hub));
      expect(find.text('Main'), findsOneWidget);
      expect(
        find.text(TwitchText.profileSummary('https://resolver.example', 100)),
        findsOneWidget,
      );
      expect(find.textContaining('SECRET123'), findsNothing);
      expect(find.textContaining('key-'), findsNothing);

      await _tapText(tester, TwitchText.endpointEdit);
      expect(find.textContaining('SECRET123'), findsNothing);
      for (final EditableText field in tester.widgetList<EditableText>(
        find.byType(EditableText),
      )) {
        expect(field.controller.text, isNot(contains('SECRET123')));
      }
    });

    testWidgets('saving without retyping the address keeps the stored one', (
      WidgetTester tester,
    ) async {
      final _Rig rig = _rig(prefs: _withClientId, profilesJson: _oneProfile);
      await rig.hub.prepare(rig.database);
      await _show(tester, TwitchEndpointsSection(hub: rig.hub));
      await _tapText(tester, TwitchText.endpointEdit);
      await _tapText(tester, TwitchText.endpointSave);
      expect(find.text(TwitchText.endpointSaved), findsOneWidget);
      expect(find.text(TwitchText.endpointSave), findsNothing);
      expect(rig.hub.endpoints!.profiles, hasLength(1));
      expect(rig.hub.endpoints!.profiles.single.url, _secretUrl);
      expect(rig.profiles.value, contains('SECRET123'));
      expect(find.textContaining('SECRET123'), findsNothing);
      expect(rig.clientsCreated, 0);
    });

    testWidgets('an address that is not https is explained and not saved', (
      WidgetTester tester,
    ) async {
      final _Rig rig = _rig(prefs: _withClientId);
      await rig.hub.prepare(rig.database);
      await _show(tester, TwitchEndpointsSection(hub: rig.hub));
      await _tapText(tester, TwitchText.endpointAdd);
      await tester.enterText(find.byType(FushiTextField).at(0), 'Bad');
      await tester.enterText(
        find.byType(FushiTextField).at(1),
        'http://insecure.example/x',
      );
      await _tapText(tester, TwitchText.endpointSave);
      expect(
        find.text(TwitchText.endpointIssue(TwitchEndpointIssue.urlNotHttps)),
        findsOneWidget,
      );
      expect(rig.profiles.writes, isEmpty);
      expect(rig.hub.endpoints!.profiles, isEmpty);
    });

    testWidgets('a new profile gets an identifier from its name', (
      WidgetTester tester,
    ) async {
      final _Rig rig = _rig(prefs: _withClientId);
      await rig.hub.prepare(rig.database);
      await _show(tester, TwitchEndpointsSection(hub: rig.hub));
      await _tapText(tester, TwitchText.endpointAdd);
      await tester.enterText(find.byType(FushiTextField).at(0), 'My resolver');
      await tester.enterText(
        find.byType(FushiTextField).at(1),
        'https://resolver.example',
      );
      await _tapText(tester, TwitchText.endpointSave);
      final TwitchEndpointProfile saved = rig.hub.endpoints!.profiles.single;
      expect(saved.id, 'my-resolver');
      expect(saved.name, 'My resolver');
      expect(saved.url, 'https://resolver.example');
      expect(saved.priority, kTwitchEndpointDefaultPriority);
      expect(find.text('My resolver'), findsOneWidget);
      expect(rig.clientsCreated, 0);
    });

    testWidgets('deleting asks for a second tap', (WidgetTester tester) async {
      final _Rig rig = _rig(prefs: _withClientId, profilesJson: _oneProfile);
      await rig.hub.prepare(rig.database);
      await _show(tester, TwitchEndpointsSection(hub: rig.hub));
      await _tapText(tester, TwitchText.endpointDelete);
      expect(rig.hub.endpoints!.profiles, hasLength(1));
      expect(find.text(TwitchText.endpointDeleteConfirm), findsOneWidget);

      await _tapText(tester, TwitchText.endpointKeep);
      expect(find.text(TwitchText.endpointDeleteConfirm), findsNothing);
      expect(rig.hub.endpoints!.profiles, hasLength(1));

      await _tapText(tester, TwitchText.endpointDelete);
      await _tapText(tester, TwitchText.endpointDeleteConfirm);
      expect(rig.hub.endpoints!.profiles, isEmpty);
      expect(rig.profiles.value, isNull);
      expect(find.text(TwitchText.endpointDeleted), findsOneWidget);
    });

    testWidgets('routing is a draft until it is applied', (
      WidgetTester tester,
    ) async {
      final _Rig rig = _rig(prefs: _withClientId);
      await rig.hub.prepare(rig.database);
      await _show(tester, TwitchRoutingSection(hub: rig.hub));
      expect(
        _pressOf<FushiFilledButton>(
          tester,
          TwitchText.policyApply,
          (FushiFilledButton b) => b.onPressed,
        ),
        isNull,
      );
      expect(find.text(TwitchText.policyDirty), findsNothing);

      await _tapText(tester, '15 s');
      expect(find.text(TwitchText.policyDirty), findsOneWidget);
      expect(rig.hub.prefs!.policy.healthIntervalMs, 0);

      await _tapText(tester, TwitchText.policyReset);
      expect(find.text(TwitchText.policyDirty), findsNothing);

      await _tapText(tester, '15 s');
      await _tapText(tester, TwitchText.policyApply);
      expect(rig.hub.prefs!.policy.healthIntervalMs, 15000);
      expect(find.text(TwitchText.policySaved), findsOneWidget);
      expect(find.text(TwitchText.policyDirty), findsNothing);
      expect(rig.clientsCreated, 0);
    });
  });

  group("Twitch's internal API switch", () {
    const ValueKey<String> rowGroup = ValueKey<String>('twitch-internal-api');
    const ValueKey<String> switchRow = ValueKey<String>(
      'twitch-internal-api-switch',
    );
    const ValueKey<String> warning = ValueKey<String>(
      'twitch-internal-api-notice',
    );

    bool isOn(WidgetTester tester) =>
        tester.widget<AdaptiveSettingsSwitchRow>(find.byKey(switchRow)).value;

    testWidgets('it is off by default, explained, and starts nothing', (
      WidgetTester tester,
    ) async {
      final _Rig rig = _rig(prefs: _withClientId);
      await rig.hub.prepare(rig.database);
      await _show(tester, TwitchPlaybackSection(hub: rig.hub));
      expect(find.byKey(rowGroup), findsOneWidget);
      expect(find.text(TwitchText.internalApiTitle), findsOneWidget);
      expect(find.text(TwitchText.internalApiHint), findsOneWidget);
      expect(isOn(tester), isFalse);
      expect(find.byKey(warning), findsNothing);
      expect(find.text(TwitchText.internalApiOnNotice), findsNothing);
      expect(rig.hub.useInternalApi, isFalse);
      expect(rig.storage.writes, isEmpty);
      expect(rig.clientsCreated, 0);
    });

    testWidgets('turning it on warns about ads and is stored, nothing starts', (
      WidgetTester tester,
    ) async {
      final _Rig rig = _rig(prefs: _withClientId);
      await rig.hub.prepare(rig.database);
      await _show(tester, TwitchPlaybackSection(hub: rig.hub));
      await _tapText(tester, TwitchText.internalApiTitle);
      expect(rig.hub.useInternalApi, isTrue);
      expect(rig.hub.prefs!.useInternalApi, isTrue);
      expect(rig.storage.values[kTwitchUseInternalApiKey], 'true');
      expect(isOn(tester), isTrue);
      // The warning appears with the switch, and says what it costs.
      expect(find.byKey(warning), findsOneWidget);
      expect(find.text(TwitchText.internalApiOnNotice), findsOneWidget);
      expect(TwitchText.internalApiOnNotice, contains(' ads'));
      // Turning the switch on must not start a worker by itself.
      expect(rig.clientsCreated, 0);
      expect(rig.hub.client, isNull);

      // And off again: the warning goes with it and the choice is stored.
      await _tapText(tester, TwitchText.internalApiTitle);
      expect(rig.hub.useInternalApi, isFalse);
      expect(rig.storage.values[kTwitchUseInternalApiKey], 'false');
      expect(isOn(tester), isFalse);
      expect(find.byKey(warning), findsNothing);
      expect(rig.clientsCreated, 0);
    });

    testWidgets('a stored choice is shown again with its warning', (
      WidgetTester tester,
    ) async {
      final _Rig rig = _rig(
        prefs: <String, String>{
          ..._withClientId,
          kTwitchUseInternalApiKey: 'true',
        },
      );
      await rig.hub.prepare(rig.database);
      await _show(tester, TwitchPlaybackSection(hub: rig.hub));
      expect(rig.hub.useInternalApi, isTrue);
      expect(isOn(tester), isTrue);
      expect(find.byKey(warning), findsOneWidget);
      expect(rig.storage.writes, isEmpty, reason: 'reading changes nothing');
    });

    testWidgets('the official player never uses it, so its row is hidden', (
      WidgetTester tester,
    ) async {
      final _Rig rig = _rig(
        prefs: <String, String>{
          ..._withClientId,
          kTwitchUseInternalApiKey: 'true',
        },
      );
      await rig.hub.prepare(rig.database);
      await _show(tester, TwitchPlaybackSection(hub: rig.hub));
      expect(find.byKey(rowGroup), findsOneWidget);

      await _tapText(tester, TwitchText.playbackSourceOfficial);
      expect(rig.hub.playbackSource, TwitchPlaybackSource.officialPlayer);
      expect(find.byKey(rowGroup), findsNothing);
      expect(find.byKey(warning), findsNothing);
      expect(
        find.byKey(const ValueKey<String>('twitch-playback-official-card')),
        findsOneWidget,
      );
      // Hiding the row does not change the choice, it is only not in use.
      expect(rig.hub.useInternalApi, isTrue);
      expect(rig.hub.internalApiInUse, isFalse);

      await _tapText(tester, TwitchText.playbackSourceCustom);
      expect(find.byKey(rowGroup), findsOneWidget);
      expect(isOn(tester), isTrue);
      expect(rig.hub.internalApiInUse, isTrue);
      await _tapText(tester, TwitchText.playbackSourceAutomatic);
      expect(find.byKey(rowGroup), findsOneWidget);
      expect(rig.clientsCreated, 0);
    });

    testWidgets('with its warning it fits a narrow phone', (
      WidgetTester tester,
    ) async {
      final _Rig rig = _rig(
        prefs: <String, String>{
          ..._withClientId,
          kTwitchUseInternalApiKey: 'true',
        },
      );
      await rig.hub.prepare(rig.database);
      await _show(
        tester,
        TwitchPlaybackSection(hub: rig.hub),
        size: const Size(360, 4000),
      );
      expect(find.byKey(warning), findsOneWidget);
      // A RenderFlex that overflowed is reported as an exception.
      expect(tester.takeException(), isNull);
    });
  });

  group('the network', () {
    testWidgets('rules are trimmed and deduplicated when applied', (
      WidgetTester tester,
    ) async {
      final _Rig rig = _rig(prefs: _withClientId);
      await rig.hub.prepare(rig.database);
      await _show(tester, TwitchFilterSection(hub: rig.hub));
      await tester.enterText(
        find.byType(FushiTextField).at(0),
        'ads.example\n  ads.example  \n||track.example^\n\n',
      );
      await _tapText(tester, TwitchText.filterApply);
      expect(rig.hub.prefs!.filter.block, <String>[
        'ads.example',
        '||track.example^',
      ]);
      expect(rig.hub.prefs!.filter.allow, isEmpty);
      expect(find.text(TwitchText.filterApplied), findsOneWidget);
      final EditableText area = tester.widget<EditableText>(
        find.descendant(
          of: find.byType(FushiTextField).at(0),
          matching: find.byType(EditableText),
        ),
      );
      expect(area.controller.text, 'ads.example\n||track.example^');
      expect(rig.clientsCreated, 0);
    });

    testWidgets('statistics need a worker that may start', (
      WidgetTester tester,
    ) async {
      final _Rig rig = _rig();
      await rig.hub.prepare(rig.database);
      await _show(tester, TwitchFilterSection(hub: rig.hub));
      expect(
        _pressOf<FushiOutlinedButton>(
          tester,
          TwitchText.filterRefreshStats,
          (FushiOutlinedButton b) => b.onPressed,
        ),
        isNull,
      );
      expect(find.text(TwitchText.filterStatsNone), findsOneWidget);
    });

    testWidgets('checking health starts the worker once and fails by code', (
      WidgetTester tester,
    ) async {
      final _Rig rig = _rig(prefs: _withClientId, profilesJson: _oneProfile);
      await rig.hub.prepare(rig.database);
      await _show(tester, TwitchHealthSection(hub: rig.hub));
      expect(find.text(TwitchText.healthNotChecked), findsOneWidget);
      expect(rig.clientsCreated, 0);
      await _tapText(tester, TwitchText.healthCheck);
      expect(rig.clientsCreated, 1);
      expect(find.text(TwitchText.errorFor('bridge')), findsOneWidget);
      expect(find.textContaining('hunter2'), findsNothing);
    });

    testWidgets('the event transport is saved and needs no restart yet', (
      WidgetTester tester,
    ) async {
      final _Rig rig = _rig(prefs: _withClientId);
      await rig.hub.prepare(rig.database);
      await _show(tester, TwitchDiagnosticsSection(hub: rig.hub));
      expect(find.text(TwitchText.diagnosticsEmpty), findsOneWidget);
      await _tapText(tester, TwitchText.transportJson);
      expect(rig.hub.prefs!.eventTransport, kTwitchTransportJson);
      expect(rig.hub.restartNeeded, isFalse);
      expect(rig.clientsCreated, 0);
    });
  });

  group('the feed', () {
    testWidgets(
      'language selector opens picker, persists selection, and chips remove items',
      (WidgetTester tester) async {
        final _Rig rig = _rig(prefs: _withClientId);
        await rig.hub.prepare(rig.database);
        await _show(tester, TwitchFeedSettingsSection(hub: rig.hub));
        expect(rig.hub.prefs!.feedLanguages, isEmpty);
        expect(find.text(TwitchText.feedLanguagesAll), findsOneWidget);

        await tester.tap(
          find.byKey(const ValueKey<String>('twitch-settings-languages-row')),
        );
        await tester.pumpAndSettle();
        expect(find.text(TwitchText.feedLanguagesSheetTitle), findsOneWidget);

        await tester.enterText(
          find.byKey(const ValueKey<String>('twitch-language-search')),
          'japanese',
        );
        await tester.pumpAndSettle();
        await tester.tap(
          find.byKey(const ValueKey<String>('twitch-language-row-ja')),
        );
        await tester.pumpAndSettle();

        await tester.enterText(
          find.byKey(const ValueKey<String>('twitch-language-search')),
          'french',
        );
        await tester.pumpAndSettle();
        await tester.tap(
          find.byKey(const ValueKey<String>('twitch-language-row-fr')),
        );
        await tester.pumpAndSettle();

        await tester.tap(
          find.byKey(const ValueKey<String>('twitch-language-apply')),
        );
        await tester.pumpAndSettle();

        expect(rig.hub.prefs!.feedLanguages, <String>['fr', 'ja']);
        expect(find.text('French, Japanese'), findsOneWidget);
        expect(
          find.byKey(const ValueKey<String>('twitch-active-lang-fr')),
          findsOneWidget,
        );
        expect(
          find.byKey(const ValueKey<String>('twitch-active-lang-ja')),
          findsOneWidget,
        );

        await tester.tap(
          find.byKey(const ValueKey<String>('twitch-active-lang-fr')),
        );
        await tester.pumpAndSettle();
        expect(rig.hub.prefs!.feedLanguages, <String>['ja']);

        await tester.tap(
          find.byKey(const ValueKey<String>('twitch-active-lang-ja')),
        );
        await tester.pumpAndSettle();
        expect(rig.hub.prefs!.feedLanguages, isEmpty);
        expect(find.text(TwitchText.feedLanguagesAll), findsOneWidget);
      },
    );

    testWidgets('opening tab changes without starting the client', (
      tester,
    ) async {
      final rig = _rig(prefs: _withClientId);
      await rig.hub.prepare(rig.database);
      await _show(tester, TwitchFeedSettingsSection(hub: rig.hub));
      expect(rig.hub.prefs!.startTab, TwitchFeedTab.live);
      for (final tab in TwitchFeedTab.values) {
        await _tapText(tester, tab.title);
        expect(rig.hub.prefs!.startTab, tab);
        expect(rig.hub.client, isNull);
      }
    });

    testWidgets('the latency profile is chosen from three', (
      WidgetTester tester,
    ) async {
      final _Rig rig = _rig(prefs: _withClientId);
      await rig.hub.prepare(rig.database);
      await _show(tester, TwitchFeedSettingsSection(hub: rig.hub));
      expect(rig.hub.prefs!.latencyProfile, kTwitchLatencyStandard);
      await _tapText(tester, TwitchText.latencyLow);
      expect(rig.hub.prefs!.latencyProfile, kTwitchLatencyLow);
      await _tapText(tester, TwitchText.latencyLowBandwidth);
      expect(rig.hub.prefs!.latencyProfile, kTwitchLatencyLowBandwidth);
    });
  });

  group('the Twitch tab before the catalog', () {
    Future<void> showPanel(
      WidgetTester tester,
      _Rig rig, {
      TwitchExternalOpener? open,
      VoidCallback? onOpenSettings,
    }) async {
      await rig.hub.prepare(rig.database);
      await _show(
        tester,
        ListenableBuilder(
          listenable: rig.hub,
          builder: (BuildContext context, Widget? _) => TwitchSignInPanel(
            hub: rig.hub,
            onOpenSettings: onOpenSettings ?? () {},
            openExternal: open ?? (Uri uri) async => true,
          ),
        ),
      );
    }

    testWidgets('a signed-out user is offered the sign-in in the tab itself', (
      WidgetTester tester,
    ) async {
      // A worker that started and found no stored session.
      final _Rig rig = _rig(
        prefs: _withClientId,
        make: (String id, TwitchEventTransport transport) => FakeHubClient(),
      );
      await rig.hub.prepare(rig.database);
      await rig.hub.ensureReady();
      expect(rig.hub.sessionState, TwitchSessionState.signedOut);
      await showPanel(tester, rig);
      expect(find.text(TwitchText.feedSignInIntro), findsOneWidget);
      expect(find.byType(TwitchAccountSection), findsOneWidget);
      expect(
        _pressOf<FushiFilledButton>(
          tester,
          TwitchText.signIn,
          (FushiFilledButton b) => b.onPressed,
        ),
        isNotNull,
      );
      expect(find.text(TwitchText.feedNoAppTitle), findsNothing);
      // One way in: no settings-style header and no browser sign-in, which
      // Twitch cannot accept (its redirect addresses must be HTTPS).
      expect(find.text(TwitchText.accountSection), findsNothing);
      expect(find.text(TwitchText.signedOut), findsNothing);
      expect(find.textContaining('fushi://'), findsNothing);
      expect(find.byType(FushiFilledButton), findsOneWidget);
      expect(rig.credentials.reads, 0);
    });

    testWidgets('a build without an application says so and opens Twitch', (
      WidgetTester tester,
    ) async {
      final _Rig rig = _rig();
      final List<Uri> opened = <Uri>[];
      int settings = 0;
      await showPanel(
        tester,
        rig,
        open: (Uri uri) async {
          opened.add(uri);
          return true;
        },
        onOpenSettings: () => settings++,
      );
      expect(rig.hub.status, TwitchHubStatus.needsClientId);
      expect(find.text(TwitchText.feedNoAppTitle), findsOneWidget);
      expect(find.text(TwitchText.signIn), findsNothing);
      await _tapText(tester, TwitchText.feedOpenTwitch);
      expect(opened, <Uri>[kTwitchHomeUri]);
      expect(find.text(TwitchText.signInOpenFailed), findsNothing);
      await _tapText(tester, TwitchText.feedSettings);
      expect(settings, 1);
      expect(rig.clientsCreated, 0);
    });

    testWidgets('a failed launch is reported without an address', (
      WidgetTester tester,
    ) async {
      final _Rig rig = _rig();
      await showPanel(tester, rig, open: (Uri uri) async => false);
      await _tapText(tester, TwitchText.feedOpenTwitch);
      expect(find.text(TwitchText.signInOpenFailed), findsOneWidget);
      expect(find.textContaining('https://'), findsNothing);
    });

    testWidgets('Twitch turned off is turned on from the tab', (
      WidgetTester tester,
    ) async {
      final _Rig rig = _rig(
        prefs: <String, String>{
          ..._withClientId,
          kTwitchActiveKey: encodeTwitchBool(false),
        },
      );
      await showPanel(tester, rig);
      expect(rig.hub.status, TwitchHubStatus.disabled);
      await _tapText(tester, TwitchText.feedTurnOn);
      expect(rig.hub.prefs!.active, isTrue);
      // Turned on, not started: nothing is known about the account yet, so the
      // panel offers to check it and does not invite anyone to sign in.
      expect(find.text(TwitchText.accountCheck), findsOneWidget);
      expect(find.text(TwitchText.signIn), findsNothing);
      expect(find.text(TwitchText.feedSignInIntro), findsNothing);
      expect(rig.clientsCreated, 0);
    });
  });
}
