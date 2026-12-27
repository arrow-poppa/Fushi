/// A session hub for the tests of the Twitch tab and its account views:
/// in-memory storage and vaults, and a client factory that hands out a
/// [FakeHubClient], so no native library is loaded and a start can be held open.
library;

import 'dart:async';

import 'package:flutter_test/flutter_test.dart' show Fake, addTearDown;
import 'package:fushi/src/media/video/twitch/twitch_endpoint_store.dart';
import 'package:fushi/src/media/video/twitch/twitch_prefs.dart';
import 'package:fushi/src/media/video/twitch/twitch_session_hub.dart';
import 'package:fushi_core/fushi_core.dart' show FushiDatabase;
import 'package:fushi_twitch/fushi_twitch.dart'
    show TwitchAuthState, TwitchClient, TwitchEventTransport, TwitchVault;

import 'twitch_fake_client.dart';

const String kHubRigClientId = 'abcdef0123456789';

/// A stored session, as the worker would restore it.
const TwitchAuthState kStoredSession = TwitchAuthState(
  authenticated: true,
  userId: '42',
  login: 'viewer',
  scopes: <String>['user:read:follows'],
);

final class _RigDatabase extends Fake implements FushiDatabase {
  _RigDatabase(this.rows);

  final Map<String, String> rows;

  @override
  Future<Map<String, String>> getPrefsByPrefix(String prefix) async =>
      <String, String>{
        for (final MapEntry<String, String> row in rows.entries)
          if (row.key.startsWith(prefix)) row.key: row.value,
      };
}

final class _MemoryVault implements TwitchVault {
  String? value;

  @override
  Future<String?> read() async => value;

  @override
  Future<void> write(String? next) async => value = next;
}

final class HubRig {
  /// [restored] is the session the worker finds in the vault when it starts.
  HubRig({
    this.restored = const TwitchAuthState(),
    Map<String, String>? prefs,
    this.gate = true,
    TwitchClient Function(String, TwitchEventTransport)? make,
  }) : storedPrefs = <String, String>{
         kTwitchClientIdKey: '"$kHubRigClientId"',
         ...?prefs,
       },
       _make = make;

  bool gate;
  TwitchAuthState restored;

  /// While set, the hub cannot open its preferences ([prepare] throws).
  bool failPrepare = false;

  /// How many times the hub tried to open its preferences.
  int prepareAttempts = 0;

  /// Every client the hub asked for, in order (unless [make] says otherwise).
  final List<FakeHubClient> clients = <FakeHubClient>[];

  /// The newest one.
  FakeHubClient get client => clients.last;

  /// Where the hub keeps the web session it handles without a worker.
  final TwitchVault webSessionVault = _MemoryVault();

  /// The preferences as the app database would hold them.
  final Map<String, String> storedPrefs;
  final TwitchClient Function(String, TwitchEventTransport)? _make;

  /// The rows of the app database the Twitch tab reads itself: where the user
  /// stopped in the videos they played.
  final Map<String, String> databaseRows = <String, String>{};
  late final FushiDatabase database = _RigDatabase(databaseRows);
  Completer<void>? _startGate;
  String? _failStart;

  late final TwitchSessionHub hub = TwitchSessionHub.forTesting(
    gate: () => gate,
    clientFactory: (String id, TwitchEventTransport transport) {
      final TwitchClient Function(String, TwitchEventTransport)? make = _make;
      if (make != null) return make(id, transport);
      final FakeHubClient created = FakeHubClient(restored: restored)
        ..initializeGate = _startGate
        ..failInitialize = _failStart;
      clients.add(created);
      return created;
    },
    prefsFactory: (FushiDatabase db) {
      prepareAttempts++;
      if (failPrepare) throw StateError('the preferences cannot be opened');
      return TwitchPrefsStore(
        read: (String key) async => storedPrefs[key],
        write: (String key, String value) async => storedPrefs[key] = value,
      );
    },
    endpointsFactory: () => TwitchEndpointStore(vault: _MemoryVault()),
    credentialVaultFactory: () => _MemoryVault(),
    webSessionVaultFactory: () => webSessionVault,
  );

  /// Holds the next start of the worker open (also a restart of the newest
  /// client) until the returned completer completes.
  Completer<void> holdStart() {
    final Completer<void> held = Completer<void>();
    _startGate = held;
    if (clients.isNotEmpty) clients.last.initializeGate = held;
    return held;
  }

  /// Makes the next starts fail with [code]; null lets them succeed again.
  void failStarts(String? code) {
    _failStart = code;
    if (clients.isNotEmpty) clients.last.failInitialize = code;
  }
}

/// A rig whose hub is disposed when the test ends.
HubRig hubRig({
  TwitchAuthState restored = const TwitchAuthState(),
  Map<String, String>? prefs,
  bool gate = true,
  TwitchClient Function(String, TwitchEventTransport)? make,
}) {
  final HubRig rig = HubRig(
    restored: restored,
    prefs: prefs,
    gate: gate,
    make: make,
  );
  addTearDown(() => rig.hub.dispose());
  return rig;
}
