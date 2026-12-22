import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:fushi/src/media/video/twitch/twitch_device_login.dart';
import 'package:fushi/src/media/video/twitch/twitch_endpoint_config.dart';
import 'package:fushi/src/media/video/twitch/twitch_endpoint_store.dart';
import 'package:fushi/src/media/video/twitch/twitch_prefs.dart';
import 'package:fushi/src/media/video/twitch/twitch_proxy_presets.dart';
import 'package:fushi/src/media/video/twitch/twitch_session_hub.dart';
import 'package:fushi/src/media/video/twitch/twitch_strings.dart';
import 'package:fushi_core/fushi_core.dart' show FushiDatabase;
import 'package:fushi_twitch/fushi_twitch.dart'
    show
        ResolverEndpointProfile,
        TwitchClient,
        TwitchEventTransport,
        TwitchException,
        TwitchVault;

import 'twitch_fake_client.dart';

// The isolated tests never start the native client: the hub's whole point is that the
// paths below (gate closed, no Client ID, switched off, a failing start) create
// nothing. A client factory that is reached unexpectedly is counted and fails
// the start, so the assertions on `clientsCreated` catch it.

const String _clientId = 'abcdef0123456789';
const String _otherClientId = 'zyxwvu9876543210';
const Map<String, String> _withClientId = <String, String>{
  kTwitchClientIdKey: '"$_clientId"',
};

class _FakeDatabase extends Fake implements FushiDatabase {}

class _MemoryVault implements TwitchVault {
  _MemoryVault([this.value]);

  String? value;
  bool failRead = false;
  bool failWrite = false;
  int reads = 0;
  final List<String?> writes = <String?>[];

  @override
  Future<String?> read() async {
    reads++;
    if (failRead) throw StateError('locked');
    return value;
  }

  @override
  Future<void> write(String? next) async {
    // The message deliberately looks like something that must never surface.
    if (failWrite) throw StateError('secret=hunter2');
    writes.add(next);
    value = next;
  }
}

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

class _Rig {
  _Rig({
    this.gate = true,
    Map<String, String>? prefs,
    String? profilesJson,
    String? credential,
    TwitchClient Function(String, TwitchEventTransport)? clientFactory,
  }) : storage = _Storage(prefs),
       profiles = _MemoryVault(profilesJson),
       credentials = _MemoryVault(credential),
       _make = clientFactory;

  bool gate;
  final _Storage storage;
  final _MemoryVault profiles;
  final _MemoryVault credentials;
  final TwitchClient Function(String, TwitchEventTransport)? _make;
  final FushiDatabase database = _FakeDatabase();
  int clientsCreated = 0;
  int prefsCreated = 0;
  int storesCreated = 0;

  late final TwitchSessionHub hub = TwitchSessionHub.forTesting(
    gate: () => gate,
    clientFactory: (String id, TwitchEventTransport transport) {
      clientsCreated++;
      final TwitchClient Function(String, TwitchEventTransport)? make = _make;
      if (make == null) {
        throw StateError('the native client must not be created here');
      }
      return make(id, transport);
    },
    prefsFactory: (FushiDatabase db) {
      prefsCreated++;
      return TwitchPrefsStore(read: storage.read, write: storage.write);
    },
    endpointsFactory: () {
      storesCreated++;
      return TwitchEndpointStore(vault: profiles);
    },
    credentialVaultFactory: () => credentials,
  );
}

/// A rig whose hub is disposed when the test ends.
_Rig _rig({
  bool gate = true,
  Map<String, String>? prefs,
  String? profilesJson,
  String? credential,
  TwitchClient Function(String, TwitchEventTransport)? clientFactory,
}) {
  final _Rig rig = _Rig(
    gate: gate,
    prefs: prefs,
    profilesJson: profilesJson,
    credential: credential,
    clientFactory: clientFactory,
  );
  addTearDown(() => rig.hub.dispose());
  return rig;
}

/// A client factory that always hands out [client].
TwitchClient Function(String, TwitchEventTransport) lend(
  FakeHubClient client,
) =>
    (String id, TwitchEventTransport transport) => client;

Matcher _hubError(String code) => throwsA(
  isA<TwitchHubException>().having(
    (TwitchHubException e) => e.code,
    'code',
    code,
  ),
);

Matcher _storeError(String code) => throwsA(
  isA<TwitchEndpointStoreException>().having(
    (TwitchEndpointStoreException e) => e.code,
    'code',
    code,
  ),
);

void main() {
  // Also run this file in the Linux release job, where the production .so is
  // available. A stored profile with no health URL requires no live network.
  final library = Platform.environment['FUSHI_TWITCH_LIBRARY'];
  if (library != null) {
    // A restarted worker must come back with the endpoints of the ACTIVE
    // playback source: the saved profile for a custom endpoint, the built-in
    // presets (in their failover order) for the default automatic source.
    for (final json in [false, true]) {
      for (final source in [
        TwitchPlaybackSource.customEndpoint,
        TwitchPlaybackSource.automatic,
      ]) {
        test('release ABI recovers on player retry and restores endpoints '
            '(json=$json, source=${source.name})', () async {
          final vault = _MemoryVault();
          final rig = _rig(
            prefs: {
              ..._withClientId,
              kTwitchPlaybackSourceKey: '"${source.name}"',
              if (json) kTwitchEventTransportKey: '"json"',
            },
            clientFactory: (id, transport) => TwitchClient(
              vault: vault,
              clientId: id,
              eventTransport: transport,
              libraryPath: library,
            ),
          );
          final hub = rig.hub;
          await hub.prepare(rig.database);
          await hub.saveEndpointProfile(
            const TwitchEndpointProfile(
              id: 'main',
              url: 'https://resolver.example',
            ),
          );
          final client = await hub.ensureReady();
          final lane = json
              ? TwitchEventTransport.timerJsonFallback
              : TwitchEventTransport.dartPortBinary;
          expect(client.activeEventTransport, lane);
          expect(client.negotiatedAbi, 2);
          final crashed = Completer<void>();
          hub.addListener(() {
            if (hub.status == TwitchHubStatus.crashed && !crashed.isCompleted) {
              crashed.complete();
            }
          });
          await client.debugTerminateWorkerForTest();
          await crashed.future.timeout(const Duration(seconds: 10));
          expect(hub.client, isNull);
          expect(rig.clientsCreated, 1);
          await hub.ensurePlayerSession(client);
          expect(hub.client, same(client));
          expect(client.activeEventTransport, lane);
          final restored = [
            for (final endpoint in (await client.checkEndpoints()).endpoints)
              endpoint.id,
          ];
          expect(restored, switch (source) {
            TwitchPlaybackSource.customEndpoint => ['main'],
            _ => [
              for (final profile in twitchOrderedProxyProfiles()) profile.id,
            ],
          });
          expect(vault.reads, 2);
          await hub.setActive(false);
          await expectLater(
            hub.ensurePlayerSession(client),
            throwsA(isA<TwitchException>()),
          );
          expect(rig.clientsCreated, 1);
        });
      }
    }
  }

  group('closed gate', () {
    test('creates, reads and writes nothing', () async {
      final _Rig rig = _rig(gate: false, prefs: _withClientId);
      final TwitchSessionHub hub = rig.hub;
      hub.attach(rig.database);
      await hub.prepare(rig.database);
      await hub.loadSettings();
      expect(hub.status, TwitchHubStatus.unavailable);
      expect(hub.prefs, isNull);
      expect(hub.endpoints, isNull);
      expect(hub.prepared, isFalse);
      await expectLater(
        hub.ensureReady(),
        _hubError(TwitchHubCode.unavailable),
      );
      expect(hub.startDeviceLogin, throwsA(isA<TwitchHubException>()));
      expect(
        await hub.handlePkceRedirect(
          Uri.parse('fushi://auth/twitch?code=abc&state=xyz'),
          database: rig.database,
        ),
        TwitchRedirectResult.ignored,
      );
      expect(await hub.setClientId(_otherClientId), isFalse);
      await hub.setActive(false);
      await hub.setEventTransport('json');
      await hub.setProviderInUse(Object(), inUse: true);
      await hub.restart();
      expect(rig.prefsCreated, 0);
      expect(rig.storesCreated, 0);
      expect(rig.clientsCreated, 0);
      expect(rig.storage.reads, 0);
      expect(rig.storage.writes, isEmpty);
      expect(rig.profiles.reads, 0);
      expect(rig.credentials.reads, 0);
      expect(rig.credentials.writes, isEmpty);
    });

    test('the status follows the gate live', () async {
      final _Rig rig = _rig(prefs: _withClientId);
      await rig.hub.prepare(rig.database);
      expect(rig.hub.status, TwitchHubStatus.idle);
      rig.gate = false;
      expect(rig.hub.status, TwitchHubStatus.unavailable);
      rig.gate = true;
      expect(rig.hub.status, TwitchHubStatus.idle);
    });

    test('canStart follows the gate, the switch and the Client ID', () async {
      final _Rig rig = _rig(prefs: _withClientId);
      await rig.hub.prepare(rig.database);
      expect(rig.hub.canStart, isTrue);

      await rig.hub.setActive(false);
      expect(rig.hub.status, TwitchHubStatus.disabled);
      expect(rig.hub.canStart, isFalse);
      await rig.hub.setActive(true);
      expect(rig.hub.canStart, isTrue);

      rig.gate = false;
      expect(rig.hub.canStart, isFalse);
      rig.gate = true;
      expect(rig.hub.canStart, isTrue);

      expect(await rig.hub.setClientId(''), isTrue);
      expect(rig.hub.status, TwitchHubStatus.needsClientId);
      expect(rig.hub.canStart, isFalse);
      expect(rig.clientsCreated, 0);
    });
  });

  group('lazy', () {
    test('a hub nobody asked anything has done nothing', () {
      final _Rig rig = _rig();
      final TwitchSessionHub hub = rig.hub;
      expect(hub.status, TwitchHubStatus.idle);
      expect(hub.prefs, isNull);
      expect(hub.prepared, isFalse);
      expect(hub.client, isNull);
      expect(hub.diagnostics, isNull);
      expect(hub.auth.authenticated, isFalse);
      expect(
        hub.sessionState,
        TwitchSessionState.unknown,
        reason: 'nothing started, so nothing is known about the session',
      );
      expect(hub.login, isNull);
      expect(hub.health, isEmpty);
      expect(hub.restartNeeded, isFalse);
      expect(hub.errorCode, isNull);
      expect(hub.configErrorCode, isNull);
      expect(rig.prefsCreated + rig.storesCreated + rig.clientsCreated, 0);
    });

    test('attach binds the stores without any read, and only once', () {
      final _Rig rig = _rig();
      rig.hub.attach(rig.database);
      rig.hub.attach(rig.database);
      expect(rig.prefsCreated, 1);
      expect(rig.storesCreated, 1);
      expect(rig.hub.prefs, isNotNull);
      expect(rig.hub.endpoints, isNotNull);
      expect(rig.hub.prepared, isFalse);
      expect(rig.storage.reads, 0);
      expect(rig.profiles.reads, 0);
      expect(rig.credentials.reads, 0);
      expect(rig.clientsCreated, 0);
    });

    test(
      'prepare reads the settings once, shared by concurrent callers',
      () async {
        final _Rig rig = _rig();
        await Future.wait(<Future<void>>[
          rig.hub.prepare(rig.database),
          rig.hub.prepare(rig.database),
        ]);
        expect(rig.hub.prepared, isTrue);
        expect(rig.storage.reads, kTwitchPrefKeys.length);
        expect(rig.profiles.reads, 1);
        expect(
          rig.credentials.reads,
          0,
          reason: 'the session record belongs to the native client',
        );
        expect(rig.clientsCreated, 0);
      },
    );

    test('a Client ID alone starts nothing', () async {
      final _Rig rig = _rig(prefs: _withClientId);
      await rig.hub.prepare(rig.database);
      expect(rig.hub.status, TwitchHubStatus.idle);
      expect(rig.hub.client, isNull);
      expect(rig.clientsCreated, 0);
    });

    test('before attach there is nothing to start', () async {
      final _Rig rig = _rig(prefs: _withClientId);
      await expectLater(
        rig.hub.ensureReady(),
        _hubError(TwitchHubCode.notAttached),
      );
      expect(rig.clientsCreated, 0);
    });

    test(
      'without a Client ID the onboarding shows and nothing starts',
      () async {
        final _Rig rig = _rig();
        await rig.hub.prepare(rig.database);
        expect(rig.hub.status, TwitchHubStatus.needsClientId);
        await expectLater(
          rig.hub.ensureReady(),
          _hubError(TwitchHubCode.clientIdMissing),
        );
        expect(rig.hub.errorCode, isNull);
        expect(rig.hub.client, isNull);
        expect(rig.clientsCreated, 0);
      },
    );

    test(
      'switched off, nothing starts and that wins over the missing ID',
      () async {
        final _Rig rig = _rig(
          prefs: const <String, String>{
            kTwitchClientIdKey: '"$_clientId"',
            kTwitchActiveKey: 'false',
          },
        );
        await rig.hub.prepare(rig.database);
        expect(rig.hub.status, TwitchHubStatus.disabled);
        await expectLater(
          rig.hub.ensureReady(),
          _hubError(TwitchHubCode.disabled),
        );
        expect(rig.clientsCreated, 0);

        final _Rig noId = _rig(
          prefs: const <String, String>{kTwitchActiveKey: 'false'},
        );
        await noId.hub.prepare(noId.database);
        expect(noId.hub.status, TwitchHubStatus.disabled);
      },
    );
  });

  group('a start that fails', () {
    test(
      'is reported with the native code and retried by the next call',
      () async {
        int attempts = 0;
        final _Rig rig = _rig(
          prefs: _withClientId,
          clientFactory: (String id, TwitchEventTransport transport) {
            attempts++;
            throw const TwitchException('native');
          },
        );
        await rig.hub.prepare(rig.database);
        int notified = 0;
        rig.hub.addListener(() => notified++);
        await expectLater(
          rig.hub.ensureReady(),
          throwsA(
            isA<TwitchHubException>()
                .having(
                  (TwitchHubException e) => e.code,
                  'code',
                  TwitchHubCode.initFailed,
                )
                .having((TwitchHubException e) => e.cause, 'cause', 'native'),
          ),
        );
        expect(rig.hub.status, TwitchHubStatus.failed);
        expect(rig.hub.errorCode, 'native');
        expect(rig.hub.client, isNull);
        expect(notified, greaterThan(0));
        await expectLater(
          rig.hub.ensureReady(),
          throwsA(isA<TwitchHubException>()),
        );
        expect(attempts, 2);
      },
    );

    test('any other failure is a bridge failure', () async {
      final _Rig rig = _rig(
        prefs: _withClientId,
        clientFactory: (String id, TwitchEventTransport transport) =>
            throw StateError('boom'),
      );
      await rig.hub.prepare(rig.database);
      await expectLater(
        rig.hub.ensureReady(),
        throwsA(
          isA<TwitchHubException>().having(
            (TwitchHubException e) => e.cause,
            'cause',
            'bridge',
          ),
        ),
      );
      expect(rig.hub.errorCode, 'bridge');
      expect(rig.hub.status, TwitchHubStatus.failed);
    });

    test('leaves the user able to try again', () async {
      final _Rig rig = _rig(
        prefs: _withClientId,
        clientFactory: (String id, TwitchEventTransport transport) =>
            throw const TwitchException('native'),
      );
      await rig.hub.prepare(rig.database);
      await expectLater(
        rig.hub.ensureReady(),
        throwsA(isA<TwitchHubException>()),
      );
      expect(rig.hub.status, TwitchHubStatus.failed);
      expect(rig.hub.canStart, isTrue);
    });

    test('the client gets the stored Client ID and event transport', () async {
      String? seenId;
      TwitchEventTransport? seenTransport;
      final _Rig rig = _rig(
        prefs: const <String, String>{
          kTwitchClientIdKey: '"$_clientId"',
          kTwitchEventTransportKey: '"json"',
        },
        clientFactory: (String id, TwitchEventTransport transport) {
          seenId = id;
          seenTransport = transport;
          throw const TwitchException('native');
        },
      );
      await rig.hub.prepare(rig.database);
      await expectLater(
        rig.hub.ensureReady(),
        throwsA(isA<TwitchHubException>()),
      );
      expect(seenId, _clientId);
      expect(seenTransport, TwitchEventTransport.timerJsonFallback);
    });
  });

  group('settings', () {
    test(
      'the Client ID is validated, saved, and the old session forgotten only when it changes',
      () async {
        final _Rig rig = _rig(credential: 'stored-session-record');
        await rig.hub.prepare(rig.database);

        expect(await rig.hub.setClientId('short'), isFalse);
        expect(rig.storage.writes, isEmpty);
        expect(rig.credentials.writes, isEmpty);
        expect(rig.credentials.value, 'stored-session-record');

        expect(await rig.hub.setClientId('  $_clientId '), isTrue);
        expect(rig.hub.prefs!.clientId, _clientId);
        expect(rig.storage.values[kTwitchClientIdKey], '"$_clientId"');
        expect(rig.credentials.writes, <String?>[null]);
        expect(rig.credentials.value, isNull);
        expect(rig.hub.status, TwitchHubStatus.idle);

        expect(await rig.hub.setClientId(_clientId), isTrue);
        expect(
          rig.credentials.writes,
          hasLength(1),
          reason: 'same application',
        );

        expect(await rig.hub.setClientId(_otherClientId), isTrue);
        expect(rig.credentials.writes, hasLength(2));

        expect(await rig.hub.setClientId(''), isTrue);
        expect(rig.hub.status, TwitchHubStatus.needsClientId);
        expect(rig.credentials.writes, hasLength(3));
        expect(rig.clientsCreated, 0);
      },
    );

    test('a Client ID cannot be saved before the hub is attached', () async {
      final _Rig rig = _rig();
      expect(await rig.hub.setClientId(_clientId), isFalse);
      expect(rig.credentials.writes, isEmpty);
      expect(rig.storage.writes, isEmpty);
    });

    test('the master switch is stored and moves the hub to disabled', () async {
      final _Rig rig = _rig(prefs: _withClientId);
      await rig.hub.prepare(rig.database);
      await rig.hub.setActive(false);
      expect(rig.hub.status, TwitchHubStatus.disabled);
      expect(rig.storage.values[kTwitchActiveKey], 'false');
      await rig.hub.setActive(true);
      expect(rig.hub.status, TwitchHubStatus.idle);
      expect(rig.storage.values[kTwitchActiveKey], 'true');
      expect(rig.clientsCreated, 0);
    });

    test(
      'the event transport is stored; no worker, no restart needed',
      () async {
        final _Rig rig = _rig(prefs: _withClientId);
        await rig.hub.prepare(rig.database);
        await rig.hub.setEventTransport('json');
        expect(rig.storage.values[kTwitchEventTransportKey], '"json"');
        expect(
          rig.hub.prefs!.eventTransportMode,
          TwitchEventTransport.timerJsonFallback,
        );
        expect(rig.hub.restartNeeded, isFalse);
      },
    );

    test(
      'the routing policy and the request filter are saved clamped and clean',
      () async {
        final _Rig rig = _rig();
        await rig.hub.prepare(rig.database);
        await rig.hub.savePolicy(
          const TwitchEndpointPolicy(selectedProfile: 'main', maxRetries: 9),
        );
        expect(
          rig.hub.prefs!.policy.maxRetries,
          TwitchEndpointPolicy.maxRetriesLimit,
        );
        final TwitchEndpointPolicy storedPolicy = TwitchEndpointPolicy.decode(
          rig.storage.values[kTwitchPolicyKey],
        );
        expect(storedPolicy.selectedProfile, 'main');
        expect(storedPolicy.maxRetries, TwitchEndpointPolicy.maxRetriesLimit);

        await rig.hub.saveFilter(
          const TwitchFilterSettings(
            enabled: true,
            block: <String>[' ads.example ', 'ads.example', ''],
          ),
        );
        expect(rig.hub.prefs!.filter.enabled, isTrue);
        expect(rig.hub.prefs!.filter.block, <String>['ads.example']);
        expect(
          TwitchFilterSettings.decode(
            rig.storage.values[kTwitchFilterKey],
          ).block,
          <String>['ads.example'],
        );
        expect(rig.clientsCreated, 0);
      },
    );

    test('policy, filter and profiles need the hub to be attached', () async {
      final _Rig rig = _rig();
      await expectLater(
        rig.hub.setPlaybackSource(TwitchPlaybackSource.proxyPreset),
        _hubError(TwitchHubCode.notAttached),
      );
      await expectLater(
        rig.hub.setProxyPreset('preset.pp_eu'),
        _hubError(TwitchHubCode.notAttached),
      );
      await expectLater(
        rig.hub.savePolicy(const TwitchEndpointPolicy()),
        _hubError(TwitchHubCode.notAttached),
      );
      await expectLater(
        rig.hub.saveFilter(const TwitchFilterSettings()),
        _hubError(TwitchHubCode.notAttached),
      );
      await expectLater(
        rig.hub.saveEndpointProfile(
          const TwitchEndpointProfile(
            id: 'main',
            url: 'https://resolver.example',
          ),
        ),
        _hubError(TwitchHubCode.notAttached),
      );
      await expectLater(
        rig.hub.removeEndpointProfile('main'),
        _hubError(TwitchHubCode.notAttached),
      );
    });

    test(
      'playback source and proxy preset persist and build resolver config without starting worker',
      () async {
        final _Rig rig = _rig(prefs: _withClientId);
        await rig.hub.prepare(rig.database);
        expect(rig.hub.playbackSource, TwitchPlaybackSource.automatic);
        expect(rig.hub.hasActiveResolverEndpoints, isTrue);
        final ({
          List<TwitchEndpointProfile> profiles,
          TwitchEndpointPolicy policy,
        })
        autoCfg = rig.hub.effectiveResolverConfig();
        expect(autoCfg.profiles.length, greaterThan(1));
        expect(autoCfg.profiles.first.id, 'preset.luminous_eu');
        expect(autoCfg.policy.autoFailover, isTrue);
        expect(autoCfg.policy.maxRetries, 0);

        await rig.hub.recordWorkingProxyPreset('preset.pp_sa');
        expect(rig.hub.prefs!.lastWorkingProxyPresetId, 'preset.pp_sa');
        expect(
          rig.hub.effectiveResolverConfig().profiles.first.id,
          'preset.pp_sa',
        );

        await rig.hub.setProxyPreset('preset.pp_na');
        expect(rig.hub.playbackSource, TwitchPlaybackSource.automatic);
        expect(rig.hub.prefs!.proxyPresetId, 'preset.pp_na');
        expect(rig.hub.hasActiveResolverEndpoints, isTrue);
        final ({
          List<TwitchEndpointProfile> profiles,
          TwitchEndpointPolicy policy,
        })
        cfg = rig.hub.effectiveResolverConfig();
        expect(cfg.profiles.first.id, 'preset.pp_na');
        expect(cfg.profiles[1].id, 'preset.pp_sa');
        expect(cfg.profiles.first.headers, isEmpty);
        expect(cfg.policy.autoFailover, isTrue);

        await rig.hub.setPlaybackSource(TwitchPlaybackSource.customEndpoint);
        expect(rig.hub.playbackSource, TwitchPlaybackSource.customEndpoint);
        expect(rig.hub.hasActiveResolverEndpoints, isFalse);

        await rig.hub.setPlaybackSource(TwitchPlaybackSource.officialPlayer);
        expect(rig.hub.playbackSource, TwitchPlaybackSource.officialPlayer);
        expect(rig.hub.hasActiveResolverEndpoints, isFalse);
        expect(rig.hub.restartNeeded, isFalse);
        expect(rig.clientsCreated, 0);
      },
    );
  });

  group('endpoint profiles', () {
    const TwitchEndpointProfile profile = TwitchEndpointProfile(
      id: 'main',
      url: r'https://resolver.example/private-key/$channelName',
    );

    test('go to the secure entry only and need no worker', () async {
      final _Rig rig = _rig();
      await rig.hub.prepare(rig.database);
      await rig.hub.saveEndpointProfile(profile);
      expect(rig.hub.endpoints!.profiles.single.id, 'main');
      expect(rig.profiles.value, contains('resolver.example'));
      await rig.hub.savePolicy(
        const TwitchEndpointPolicy(selectedProfile: 'main'),
      );
      await rig.hub.saveFilter(const TwitchFilterSettings(enabled: true));
      expect(rig.storage.values, isNotEmpty);
      for (final String stored in rig.storage.values.values) {
        expect(stored, isNot(contains('resolver.example')));
        expect(stored, isNot(contains('private-key')));
      }
      expect(rig.credentials.writes, isEmpty);
      expect(rig.clientsCreated, 0);

      await rig.hub.saveEndpointProfile(profile.copyWith(name: 'Renamed'));
      expect(rig.hub.endpoints!.profiles, hasLength(1));
      expect(rig.hub.endpoints!.profiles.single.name, 'Renamed');

      await rig.hub.removeEndpointProfile('main');
      expect(rig.hub.endpoints!.profiles, isEmpty);
      expect(
        rig.profiles.value,
        isNull,
        reason: 'an empty list deletes the entry',
      );
    });

    test('saved before the first read, the stored ones are kept', () async {
      final _Rig rig = _rig(
        profilesJson: encodeTwitchEndpointProfiles(
          const <TwitchEndpointProfile>[
            TwitchEndpointProfile(id: 'old', url: 'https://old.example'),
          ],
        ),
      );
      rig.hub.attach(rig.database);
      await rig.hub.saveEndpointProfile(profile);
      expect(
        <String>[
          for (final TwitchEndpointProfile p in rig.hub.endpoints!.profiles)
            p.id,
        ],
        <String>['old', 'main'],
      );
    });

    test('an unreadable entry is never overwritten', () async {
      final _Rig rig = _rig(
        profilesJson: encodeTwitchEndpointProfiles(
          const <TwitchEndpointProfile>[
            TwitchEndpointProfile(id: 'old', url: 'https://old.example'),
          ],
        ),
      );
      rig.profiles.failRead = true;
      await rig.hub.prepare(rig.database);
      expect(rig.hub.endpoints!.loadFailed, isTrue);
      expect(rig.hub.endpoints!.profiles, isEmpty);
      await expectLater(
        rig.hub.saveEndpointProfile(profile),
        _storeError(TwitchEndpointStoreException.storage),
      );
      expect(rig.profiles.writes, isEmpty);
      expect(rig.profiles.value, contains('old.example'));
    });

    test('a refused write is reported by code and changes nothing', () async {
      final _Rig rig = _rig();
      await rig.hub.prepare(rig.database);
      rig.profiles.failWrite = true;
      Object? caught;
      try {
        await rig.hub.saveEndpointProfile(profile);
      } on Object catch (e) {
        caught = e;
      }
      expect(caught, isA<TwitchEndpointStoreException>());
      expect(
        (caught! as TwitchEndpointStoreException).code,
        TwitchEndpointStoreException.storage,
      );
      // Nothing the storage said reaches the text shown to the user.
      expect(caught.toString(), isNot(contains('hunter2')));
      expect(describeTwitchError(caught), TwitchText.errorFor('storage'));
      expect(rig.hub.endpoints!.profiles, isEmpty);
      // The failed write does not poison the next one.
      rig.profiles.failWrite = false;
      await rig.hub.saveEndpointProfile(profile);
      expect(rig.hub.endpoints!.profiles, hasLength(1));
    });

    test('more profiles than the limit are refused', () async {
      final _Rig rig = _rig();
      await rig.hub.prepare(rig.database);
      final List<TwitchEndpointProfile> many = <TwitchEndpointProfile>[
        for (int i = 0; i <= kTwitchMaxEndpointProfiles; i++)
          TwitchEndpointProfile(id: 'p$i', url: 'https://p$i.example'),
      ];
      await expectLater(
        rig.hub.endpoints!.save(many),
        _storeError(TwitchEndpointStoreException.tooManyProfiles),
      );
      expect(rig.profiles.writes, isEmpty);
      expect(rig.hub.endpoints!.profiles, isEmpty);
      expect(
        describeTwitchError(
          const TwitchEndpointStoreException(
            TwitchEndpointStoreException.tooManyProfiles,
          ),
        ),
        contains('$kTwitchMaxEndpointProfiles'),
      );
    });
  });

  group('sign-in', () {
    Future<TwitchRedirectResult> redirect(_Rig rig, String query) =>
        rig.hub.handlePkceRedirect(
          Uri.parse('fushi://auth/twitch$query'),
          database: rig.database,
        );

    test('a redirect is classified before anything is started', () async {
      final _Rig rig = _rig(prefs: _withClientId);
      expect(
        await redirect(rig, '?error=access_denied&error_description=no'),
        TwitchRedirectResult.denied,
      );
      expect(
        await redirect(rig, '?error=access_denied&code=abc&state=xyz'),
        TwitchRedirectResult.denied,
      );
      for (final String query in <String>[
        '',
        '?code=abc',
        '?state=xyz',
        '?code=&state=',
      ]) {
        expect(
          await redirect(rig, query),
          TwitchRedirectResult.invalid,
          reason: query,
        );
      }
      expect(rig.clientsCreated, 0);
      expect(rig.hub.lastRedirectErrorCode, isNull);
    });

    test(
      'a redirect that cannot start the worker fails with the reason',
      () async {
        final _Rig noId = _rig();
        expect(
          await redirect(noId, '?code=abc&state=xyz'),
          TwitchRedirectResult.failed,
        );
        expect(noId.hub.lastRedirectErrorCode, TwitchHubCode.clientIdMissing);
        expect(noId.clientsCreated, 0);

        final _Rig broken = _rig(
          prefs: _withClientId,
          clientFactory: (String id, TwitchEventTransport transport) =>
              throw const TwitchException('native'),
        );
        expect(
          await redirect(broken, '?code=abc&state=xyz'),
          TwitchRedirectResult.failed,
        );
        expect(broken.hub.lastRedirectErrorCode, 'native');

        final _Rig detached = _rig(prefs: _withClientId);
        expect(
          await detached.hub.handlePkceRedirect(
            Uri.parse('fushi://auth/twitch?code=abc&state=xyz'),
          ),
          TwitchRedirectResult.failed,
        );
        expect(detached.hub.lastRedirectErrorCode, TwitchHubCode.notAttached);
        expect(detached.prefsCreated, 0);
      },
    );

    test(
      'the redirect that opened the app binds the hub to the database',
      () async {
        final _Rig rig = _rig();
        await redirect(rig, '?error=access_denied');
        expect(rig.prefsCreated, 1);
        expect(rig.hub.prefs, isNotNull);
      },
    );

    test(
      'a device sign-in without a Client ID ends with that reason',
      () async {
        final _Rig rig = _rig();
        await rig.hub.prepare(rig.database);
        final TwitchDeviceLogin login = rig.hub.startDeviceLogin();
        expect(login.state, TwitchDeviceLoginState.starting);
        expect(rig.hub.login, same(login));
        expect(
          rig.hub.startDeviceLogin(),
          same(login),
          reason: 'one sign-in at a time',
        );
        await login.run();
        expect(login.state, TwitchDeviceLoginState.failed);
        expect(login.errorCode, TwitchHubCode.clientIdMissing);
        expect(rig.clientsCreated, 0);

        final TwitchDeviceLogin again = rig.hub.startDeviceLogin();
        expect(again, isNot(same(login)), reason: 'a finished one is replaced');
        await again.run();
        expect(again.state, TwitchDeviceLoginState.failed);
      },
    );

    test(
      'a native failure while starting the sign-in keeps its code',
      () async {
        final _Rig rig = _rig(
          prefs: _withClientId,
          clientFactory: (String id, TwitchEventTransport transport) =>
              throw const TwitchException('native'),
        );
        await rig.hub.prepare(rig.database);
        final TwitchDeviceLogin login = rig.hub.startDeviceLogin();
        await login.run();
        expect(login.state, TwitchDeviceLoginState.failed);
        expect(login.errorCode, 'native');
      },
    );

    test(
      'signing out without a worker deletes the stored credential record',
      () async {
        final _Rig rig = _rig(credential: 'stored-session-record');
        await rig.hub.prepare(rig.database);
        await rig.hub.signOut();
        expect(rig.credentials.value, isNull);
        expect(rig.credentials.writes, <String?>[null]);
        expect(rig.clientsCreated, 0);

        final _Rig broken = _rig(
          prefs: _withClientId,
          credential: 'stored-session-record',
          clientFactory: (String id, TwitchEventTransport transport) =>
              throw const TwitchException('native'),
        );
        await broken.hub.prepare(broken.database);
        await broken.hub.signOut();
        expect(broken.credentials.value, isNull);
        expect(broken.clientsCreated, 1);
      },
    );
  });

  group('misc', () {
    test(
      'the provider flag and a restart are harmless without a worker',
      () async {
        final _Rig rig = _rig();
        await rig.hub.prepare(rig.database);
        final Object owner = Object();
        await rig.hub.setProviderInUse(owner, inUse: true);
        await rig.hub.setProviderInUse(owner, inUse: false);
        await rig.hub.restart();
        expect(rig.hub.status, TwitchHubStatus.needsClientId);
        expect(rig.clientsCreated, 0);
      },
    );

    test(
      'preference changes notify the listeners, and not after dispose',
      () async {
        final _Rig rig = _Rig();
        await rig.hub.prepare(rig.database);
        int notified = 0;
        rig.hub.addListener(() => notified++);
        await rig.hub.prefs!.toggleFeedLanguage('en');
        expect(notified, greaterThan(0));
        final TwitchPrefsStore prefs = rig.hub.prefs!;
        rig.hub.dispose();
        await prefs.toggleFeedLanguage('fr');
        expect(prefs.feedLanguages, <String>['en', 'fr']);
      },
    );

    test('errors are described by their short code only', () {
      expect(
        describeTwitchError(
          const TwitchHubException(TwitchHubCode.initFailed, cause: 'network'),
        ),
        TwitchText.errorFor('network'),
      );
      expect(
        describeTwitchError(const TwitchHubException(TwitchHubCode.disabled)),
        TwitchText.errorFor('disabled'),
      );
      expect(
        describeTwitchError(
          const TwitchException('rate_limited', message: 'secret detail'),
        ),
        TwitchText.errorFor('rate_limited'),
      );
      final String other = describeTwitchError(StateError('token=abc123'));
      expect(other, TwitchText.errorFor(TwitchText.unexpected));
      expect(other, isNot(contains('abc123')));
      expect(
        const TwitchHubException(
          TwitchHubCode.initFailed,
          cause: 'x',
        ).displayCode,
        'x',
      );
      expect(
        const TwitchHubException(TwitchHubCode.crashed).displayCode,
        TwitchHubCode.crashed,
      );
    });

    test('every hub code has its own sentence', () {
      final Set<String> sentences = <String>{
        for (final String code in <String>[
          TwitchHubCode.unavailable,
          TwitchHubCode.disabled,
          TwitchHubCode.clientIdMissing,
          TwitchHubCode.notAttached,
          TwitchHubCode.crashed,
        ])
          TwitchText.errorFor(code),
      };
      expect(sentences, hasLength(5));
      expect(
        sentences,
        isNot(contains(TwitchText.errorFor(TwitchText.unexpected))),
      );
    });

    test(
      'proxy preset selection wires resolver config and clears last playback failure',
      () async {
        final _Rig rig = _rig(prefs: _withClientId);
        await rig.hub.prepare(rig.database);
        await rig.hub.setProxyPreset('preset.pp_sa');
        expect(rig.hub.playbackSource, TwitchPlaybackSource.automatic);
        final config = rig.hub.effectiveResolverConfig();
        expect(config.profiles, isNotEmpty);
        expect(config.profiles.first.id, 'preset.pp_sa');
        expect(config.profiles.first.enabled, isTrue);

        rig.hub.recordPlaybackFailure('preset.pp_sa:forbidden:403');
        expect(rig.hub.lastPlaybackFailure, 'preset.pp_sa:forbidden:403');
        await rig.hub.setProxyPreset('preset.luminous_eu');
        expect(rig.hub.lastPlaybackFailure, isNull);
        expect(
          rig.hub.effectiveResolverConfig().profiles.first.id,
          'preset.luminous_eu',
        );
      },
    );
  });

  group("Twitch's internal API switch", () {
    test(
      'is off until the user turns it on, and the choice is stored',
      () async {
        final _Rig rig = _rig(prefs: _withClientId);
        await rig.hub.prepare(rig.database);
        expect(rig.hub.useInternalApi, isFalse);
        expect(rig.hub.internalApiInUse, isFalse);

        await rig.hub.setUseInternalApi(true);
        expect(rig.hub.useInternalApi, isTrue);
        expect(rig.hub.internalApiInUse, isTrue);
        expect(rig.storage.values[kTwitchUseInternalApiKey], 'true');
        expect(rig.clientsCreated, 0, reason: 'saving it starts no worker');

        await rig.hub.setPlaybackSource(TwitchPlaybackSource.officialPlayer);
        expect(rig.hub.useInternalApi, isTrue, reason: 'the choice is kept');
        expect(
          rig.hub.internalApiInUse,
          isFalse,
          reason: 'the official player never uses it',
        );
      },
    );

    test('needs the hub to be attached', () async {
      final _Rig rig = _rig();
      await expectLater(
        rig.hub.setUseInternalApi(true),
        _hubError(TwitchHubCode.notAttached),
      );
    });

    test(
      'a fresh worker is told the switch, off included, once configured',
      () async {
        final FakeHubClient client = FakeHubClient();
        final _Rig rig = _rig(
          prefs: _withClientId,
          clientFactory: lend(client),
        );
        await rig.hub.prepare(rig.database);
        await rig.hub.ensureReady();
        expect(client.calls, <String>[
          'initialize',
          'resolvers:${kTwitchProxyPresets.length}',
          'filter',
          'direct:off',
          'provider:off',
        ]);
        expect(client.directPlayback, isFalse);
      },
    );

    test('a stored "on" reaches the worker before it is ready, and a restarted '
        'worker gets it again', () async {
      final List<FakeHubClient> clients = <FakeHubClient>[];
      final _Rig rig = _rig(
        prefs: <String, String>{
          ..._withClientId,
          kTwitchUseInternalApiKey: 'true',
        },
        clientFactory: (String id, TwitchEventTransport transport) {
          final FakeHubClient client = FakeHubClient();
          clients.add(client);
          return client;
        },
      );
      await rig.hub.prepare(rig.database);
      await rig.hub.ensureReady();
      expect(clients.single.directPlayback, isTrue);

      await rig.hub.restart();
      expect(clients, hasLength(2));
      expect(
        clients.last.directPlayback,
        isTrue,
        reason: 'the new worker starts off: the hub turns it on again',
      );
    });

    test('a running worker learns a change on its own: nothing else in its '
        'configuration is pushed again', () async {
      final FakeHubClient client = FakeHubClient();
      final _Rig rig = _rig(prefs: _withClientId, clientFactory: lend(client));
      await rig.hub.prepare(rig.database);
      await rig.hub.ensureReady();
      expect(client.countPrefix('resolvers:'), 1);
      final int started = client.calls.length;

      await rig.hub.setUseInternalApi(true);
      expect(client.calls.sublist(started), <String>['direct:on']);
      expect(client.directPlayback, isTrue);
      await rig.hub.setUseInternalApi(true);
      expect(client.calls.sublist(started), <String>[
        'direct:on',
      ], reason: 'no change, no call');
      await rig.hub.setUseInternalApi(false);
      expect(client.calls.sublist(started), <String>[
        'direct:on',
        'direct:off',
      ]);
      expect(client.directPlayback, isFalse);
      expect(
        client.countPrefix('resolvers:'),
        1,
        reason:
            'only the start configured the resolvers, so they keep their health',
      );
    });

    test('the core is told what may play now, not the stored switch: the '
        'official player keeps it off', () async {
      final FakeHubClient client = FakeHubClient();
      final _Rig rig = _rig(
        prefs: <String, String>{
          ..._withClientId,
          kTwitchUseInternalApiKey: 'true',
          kTwitchPlaybackSourceKey: '"officialPlayer"',
        },
        clientFactory: lend(client),
      );
      await rig.hub.prepare(rig.database);
      expect(rig.hub.useInternalApi, isTrue);
      expect(rig.hub.internalApiInUse, isFalse);
      await rig.hub.ensureReady();
      expect(
        client.directPlayback,
        isFalse,
        reason: 'the switch is on, but the official player is chosen',
      );

      // Leaving the official player turns it on, going back turns it off.
      await rig.hub.setPlaybackSource(TwitchPlaybackSource.automatic);
      expect(client.directPlayback, isTrue);
      await rig.hub.setPlaybackSource(TwitchPlaybackSource.officialPlayer);
      expect(client.directPlayback, isFalse);

      // Turning the switch off or on while the official player is chosen
      // leaves the core off.
      await rig.hub.setUseInternalApi(false);
      await rig.hub.setUseInternalApi(true);
      expect(client.directPlayback, isFalse);
      await rig.hub.setPlaybackSource(TwitchPlaybackSource.customEndpoint);
      expect(client.directPlayback, isTrue);
    });

    test('a change made while the worker is configuring reaches it before it '
        'is ready', () async {
      final FakeHubClient client = FakeHubClient()
        ..providerGate = Completer<void>();
      final _Rig rig = _rig(prefs: _withClientId, clientFactory: lend(client));
      await rig.hub.prepare(rig.database);
      final Future<TwitchClient> starting = rig.hub.ensureReady();
      for (int i = 0; i < 100 && client.count('provider:off') == 0; i++) {
        await Future<void>.delayed(Duration.zero);
      }
      expect(client.count('provider:off'), 1, reason: 'held on the last step');
      expect(client.directPlayback, isFalse);

      await rig.hub.setUseInternalApi(true);
      client.providerGate!.complete();
      await starting;
      expect(rig.hub.status, TwitchHubStatus.ready);
      expect(client.directPlayback, isTrue);
    });

    test(
      'a refusal is reported and the next player session applies it again',
      () async {
        final FakeHubClient client = FakeHubClient();
        final _Rig rig = _rig(
          prefs: _withClientId,
          clientFactory: lend(client),
        );
        await rig.hub.prepare(rig.database);
        await rig.hub.ensureReady();

        client.failDirect = 'invalid_request';
        await rig.hub.setUseInternalApi(true);
        expect(rig.hub.configErrorCode, 'invalid_request');
        expect(client.directPlayback, isFalse);

        client.failDirect = null;
        await rig.hub.ensurePlayerSession(client);
        expect(rig.hub.configErrorCode, isNull);
        expect(client.directPlayback, isTrue);
      },
    );

    test('changing it clears the last playback failure', () async {
      final _Rig rig = _rig(prefs: _withClientId);
      await rig.hub.prepare(rig.database);
      rig.hub.recordPlaybackFailure('direct:integrity_required');
      expect(rig.hub.lastPlaybackFailure, isNotNull);
      await rig.hub.setUseInternalApi(true);
      expect(rig.hub.lastPlaybackFailure, isNull);
    });
  });

  // What worked last is a fact of the running resolver, not a setting: the
  // resolver remembers it and tries it first. The hub only stores it for the
  // next worker. It used to bump the configuration version, so the next player
  // session pushed the whole resolver configuration again in the middle of
  // playback, which rebuilds the resolver and resets every circuit breaker.
  group('the proxy preset that worked last', () {
    test('is stored for the next worker and pushes nothing to the running '
        'one', () async {
      final FakeHubClient client = FakeHubClient();
      final _Rig rig = _rig(prefs: _withClientId, clientFactory: lend(client));
      await rig.hub.prepare(rig.database);
      await rig.hub.ensureReady();
      expect(client.countPrefix('resolvers:'), 1);
      final int configured = client.calls.length;

      await rig.hub.recordWorkingProxyPreset('preset.pp_sa');
      expect(rig.hub.prefs!.lastWorkingProxyPresetId, 'preset.pp_sa');
      await rig.hub.ensurePlayerSession(client);
      // A different preset answers later in the same playback.
      await rig.hub.recordWorkingProxyPreset('preset.pp_na');
      expect(rig.hub.prefs!.lastWorkingProxyPresetId, 'preset.pp_na');
      await rig.hub.ensurePlayerSession(client);

      expect(
        client.calls.sublist(configured),
        isEmpty,
        reason:
            'nothing is pushed to the running worker: a new resolver '
            'would forget its circuit breakers',
      );
      expect(rig.hub.status, TwitchHubStatus.ready);
    });

    test('is the first preset of the next worker', () async {
      final List<FakeHubClient> clients = <FakeHubClient>[];
      final _Rig rig = _rig(
        prefs: _withClientId,
        clientFactory: (String id, TwitchEventTransport transport) {
          final FakeHubClient client = FakeHubClient();
          clients.add(client);
          return client;
        },
      );
      await rig.hub.prepare(rig.database);
      await rig.hub.ensureReady();
      expect(clients.single.pushedEndpoints!.first.id, 'preset.luminous_eu');

      await rig.hub.recordWorkingProxyPreset('preset.pp_sa');
      await rig.hub.restart();
      expect(clients, hasLength(2));
      expect(clients.last.pushedEndpoints!.first.id, 'preset.pp_sa');
      expect(
        clients.last.pushedPolicy!.selectedProfile,
        isNull,
        reason: 'nothing is pinned: the worker orders by what worked last',
      );
    });

    test('never overtakes a pinned preset, which is the resolver\'s manual '
        'selection', () async {
      final FakeHubClient client = FakeHubClient();
      final _Rig rig = _rig(prefs: _withClientId, clientFactory: lend(client));
      await rig.hub.prepare(rig.database);
      await rig.hub.setProxyPreset('preset.pp_na');
      await rig.hub.recordWorkingProxyPreset('preset.pp_sa');
      await rig.hub.ensureReady();

      expect(client.pushedPolicy!.selectedProfile, 'preset.pp_na');
      expect(client.pushedPolicy!.autoFailover, isTrue);
      expect(
        client.pushedEndpoints!
            .map((ResolverEndpointProfile e) => e.id)
            .take(2),
        <String>['preset.pp_na', 'preset.pp_sa'],
        reason: 'the pinned one, then the one that worked last',
      );

      // Unpinned again: no manual selection, the remembered one goes first.
      await rig.hub.setProxyPreset('');
      expect(client.pushedPolicy!.selectedProfile, isNull);
      expect(client.pushedEndpoints!.first.id, 'preset.pp_sa');
    });
  });

  // The start applies the configuration again only when a change landed while
  // it was applying. It used to ask "is the applied version current?", which is
  // never true for a step the core always refuses, so such a start never ended.
  // The fake worker throws past its call limit, so a hub that loops again fails
  // these tests instead of hanging the run.
  group('the configuration of a worker that is starting', () {
    Future<void> waitFor(FakeHubClient client, String call) async {
      for (int i = 0; i < 200 && client.count(call) == 0; i++) {
        await Future<void>.delayed(Duration.zero);
      }
      expect(client.count(call), greaterThan(0), reason: 'never sent: $call');
    }

    test('a step the core always refuses does not keep the start from '
        'finishing', () async {
      final FakeHubClient client = FakeHubClient()
        ..failFilter = 'invalid_request';
      final _Rig rig = _rig(prefs: _withClientId, clientFactory: lend(client));
      await rig.hub.prepare(rig.database);

      await rig.hub.ensureReady();
      expect(rig.hub.status, TwitchHubStatus.ready);
      expect(rig.hub.configErrorCode, 'invalid_request');
      expect(client.count('filter'), 1, reason: 'one pass, not a loop');
      expect(client.countPrefix('resolvers:'), 1);
      expect(client.count('provider:off'), 1, reason: 'the other steps ran');
    });

    test('every step refused still ends in one pass', () async {
      final FakeHubClient client = FakeHubClient()
        ..failResolvers = 'invalid_request'
        ..failFilter = 'invalid_request'
        ..failDirect = 'invalid_request'
        ..failProvider = 'invalid_request';
      final _Rig rig = _rig(prefs: _withClientId, clientFactory: lend(client));
      await rig.hub.prepare(rig.database);

      await rig.hub.ensureReady();
      expect(rig.hub.status, TwitchHubStatus.ready);
      expect(rig.hub.configErrorCode, 'invalid_request');
      expect(client.calls, <String>[
        'initialize',
        'resolvers:${kTwitchProxyPresets.length}',
        'filter',
        'direct:off',
        'provider:off',
      ]);
    });

    test('a change that lands while it configures gets one more pass, '
        'whether or not the first pass succeeded', () async {
      final FakeHubClient client = FakeHubClient()
        ..failFilter = 'invalid_request'
        ..providerGate = Completer<void>();
      final _Rig rig = _rig(prefs: _withClientId, clientFactory: lend(client));
      await rig.hub.prepare(rig.database);
      final Future<TwitchClient> starting = rig.hub.ensureReady();
      await waitFor(client, 'provider:off');

      await rig.hub.setUseInternalApi(true);
      client.providerGate!.complete();
      await starting;
      expect(rig.hub.status, TwitchHubStatus.ready);
      expect(client.directPlayback, isTrue, reason: 'the change arrived');
      expect(
        client.count('filter'),
        2,
        reason: 'the first pass, then one more',
      );
      expect(rig.hub.configErrorCode, 'invalid_request');
    });

    test('a change that lands while it configures still converges when '
        'nothing is refused', () async {
      final FakeHubClient client = FakeHubClient()
        ..providerGate = Completer<void>();
      final _Rig rig = _rig(prefs: _withClientId, clientFactory: lend(client));
      await rig.hub.prepare(rig.database);
      final Future<TwitchClient> starting = rig.hub.ensureReady();
      await waitFor(client, 'provider:off');

      await rig.hub.setUseInternalApi(true);
      client.providerGate!.complete();
      await starting;
      expect(client.directPlayback, isTrue);
      expect(client.count('filter'), 2);
      expect(rig.hub.configErrorCode, isNull);
    });

    test('a refusal that stays is applied again by each player session, and '
        'ends when the core accepts it', () async {
      final FakeHubClient client = FakeHubClient()
        ..failFilter = 'invalid_request';
      final _Rig rig = _rig(prefs: _withClientId, clientFactory: lend(client));
      await rig.hub.prepare(rig.database);
      await rig.hub.ensureReady();
      expect(client.count('filter'), 1);

      await expectLater(
        rig.hub.ensurePlayerSession(client),
        throwsA(
          isA<TwitchException>().having(
            (TwitchException e) => e.code,
            'code',
            'configuration_required',
          ),
        ),
      );
      expect(client.count('filter'), 2, reason: 'asked again, once');

      client.failFilter = null;
      await rig.hub.ensurePlayerSession(client);
      expect(client.count('filter'), 3);
      expect(rig.hub.configErrorCode, isNull);
      await rig.hub.ensurePlayerSession(client);
      expect(client.count('filter'), 3, reason: 'applied: nothing to redo');
    });
  });

  // A player session is ready when the core accepted what *that* session uses.
  // The check used to ask for the whole configuration, so one rejected proxy
  // profile made a video or a clip that never asks a proxy fall back to the
  // official player, and the internal-API opt-in looked broken.
  group('what a player session needs of the worker configuration', () {
    final Matcher refused = throwsA(
      isA<TwitchException>().having(
        (TwitchException e) => e.code,
        'code',
        'configuration_required',
      ),
    );

    test(
      'a proxy profile the core rejected stops a live stream only',
      () async {
        final FakeHubClient client = FakeHubClient()
          ..failResolvers = 'invalid_request';
        final _Rig rig = _rig(
          prefs: _withClientId,
          clientFactory: lend(client),
        );
        await rig.hub.prepare(rig.database);
        await rig.hub.ensureReady();
        expect(rig.hub.configErrorCode, 'invalid_request');

        await expectLater(rig.hub.ensurePlayerSession(client), refused);
        await rig.hub.ensurePlayerSession(
          client,
          use: TwitchSessionUse.recording,
        );
        await rig.hub.ensurePlayerSession(client, use: TwitchSessionUse.chat);
      },
    );

    test('the request filter and the internal-API step stop a video, never '
        'a chat', () async {
      final FakeHubClient client = FakeHubClient()
        ..failFilter = 'invalid_request';
      final _Rig rig = _rig(prefs: _withClientId, clientFactory: lend(client));
      await rig.hub.prepare(rig.database);
      await rig.hub.ensureReady();
      await expectLater(
        rig.hub.ensurePlayerSession(client, use: TwitchSessionUse.recording),
        refused,
      );
      await rig.hub.ensurePlayerSession(client, use: TwitchSessionUse.chat);

      client
        ..failFilter = null
        ..failDirect = 'invalid_request';
      await expectLater(
        rig.hub.ensurePlayerSession(client, use: TwitchSessionUse.recording),
        refused,
      );
      await rig.hub.ensurePlayerSession(client, use: TwitchSessionUse.chat);

      client.failDirect = null;
      await rig.hub.ensurePlayerSession(
        client,
        use: TwitchSessionUse.recording,
      );
    });

    test('removing the last profile stops a live stream until a new worker '
        'starts, and nothing else', () async {
      final FakeHubClient client = FakeHubClient();
      final _Rig rig = _rig(
        prefs: <String, String>{
          ..._withClientId,
          kTwitchPlaybackSourceKey: '"customEndpoint"',
        },
        clientFactory: lend(client),
      );
      await rig.hub.prepare(rig.database);
      await rig.hub.saveEndpointProfile(
        const TwitchEndpointProfile(
          id: 'main',
          url: 'https://resolver.example',
        ),
      );
      await rig.hub.ensureReady();
      // The core cannot empty its resolver list in place.
      client.failResolvers = 'invalid_request';
      await rig.hub.removeEndpointProfile('main');
      expect(rig.hub.restartNeeded, isTrue);

      await expectLater(rig.hub.ensurePlayerSession(client), refused);
      await rig.hub.ensurePlayerSession(
        client,
        use: TwitchSessionUse.recording,
      );
      await rig.hub.ensurePlayerSession(client, use: TwitchSessionUse.chat);
    });

    test('a provider toggle refused once never blocks a live stream, and the '
        'same owner turning it on again clears the error', () async {
      final FakeHubClient client = FakeHubClient();
      final _Rig rig = _rig(prefs: _withClientId, clientFactory: lend(client));
      await rig.hub.prepare(rig.database);
      await rig.hub.ensureReady();
      final Object tab = Object();
      await rig.hub.setProviderInUse(tab, inUse: true);
      expect(client.count('provider:on'), 1);

      // The tab is hidden and the worker does not answer in time.
      client.failProvider = 'timeout';
      await rig.hub.setProviderInUse(tab, inUse: false);
      expect(rig.hub.configErrorCode, 'timeout');

      final int pushes = client.countPrefix('resolvers:');
      await rig.hub.ensurePlayerSession(client);
      expect(
        client.countPrefix('resolvers:'),
        pushes,
        reason: 'no pass for a flag that no session uses',
      );

      client.failProvider = null;
      await rig.hub.setProviderInUse(tab, inUse: true);
      expect(
        client.count('provider:on'),
        2,
        reason: 'what the worker holds is unknown, so it is sent again',
      );
      expect(rig.hub.configErrorCode, isNull);
    });

    test(
      'a provider step refused at start does not make every live stream push '
      'the configuration again, and any later call sends it again',
      () async {
        final FakeHubClient client = FakeHubClient()..failProvider = 'timeout';
        final _Rig rig = _rig(
          prefs: _withClientId,
          clientFactory: lend(client),
        );
        await rig.hub.prepare(rig.database);
        await rig.hub.ensureReady();
        expect(rig.hub.configErrorCode, 'timeout');

        await rig.hub.ensurePlayerSession(client);
        await rig.hub.ensurePlayerSession(client);
        expect(client.countPrefix('resolvers:'), 1);

        client.failProvider = null;
        await rig.hub.setProviderInUse(Object(), inUse: false);
        expect(client.count('provider:off'), 2);
        expect(rig.hub.configErrorCode, isNull);
      },
    );

    test('the internal-API step clears its refusal as soon as it is '
        'accepted', () async {
      final FakeHubClient client = FakeHubClient();
      final _Rig rig = _rig(prefs: _withClientId, clientFactory: lend(client));
      await rig.hub.prepare(rig.database);
      await rig.hub.ensureReady();

      client.failDirect = 'invalid_request';
      await rig.hub.setUseInternalApi(true);
      expect(rig.hub.configErrorCode, 'invalid_request');

      client.failDirect = null;
      await rig.hub.setUseInternalApi(false);
      expect(rig.hub.configErrorCode, isNull);
    });

    test('a step refused while a crashed worker restarts is applied again by '
        'the next session', () async {
      final FakeHubClient client = FakeHubClient();
      final _Rig rig = _rig(prefs: _withClientId, clientFactory: lend(client));
      await rig.hub.prepare(rig.database);
      await rig.hub.ensureReady();

      // The restart reuses the client object, and what the dead worker had
      // applied says nothing about the new one.
      client.crash();
      expect(rig.hub.status, TwitchHubStatus.crashed);
      client.failFilter = 'invalid_request';
      await rig.hub.ensureReady();
      expect(rig.hub.configErrorCode, 'invalid_request');

      client.failFilter = null;
      final int filters = client.count('filter');
      await rig.hub.ensurePlayerSession(client);
      expect(client.count('filter'), filters + 1);
      expect(rig.hub.configErrorCode, isNull);
    });

    test('a changed event transport waits for the restart without stopping '
        'any session', () async {
      final FakeHubClient client = FakeHubClient();
      final _Rig rig = _rig(prefs: _withClientId, clientFactory: lend(client));
      await rig.hub.prepare(rig.database);
      await rig.hub.ensureReady();
      await rig.hub.setEventTransport('json');
      expect(rig.hub.restartNeeded, isTrue);
      for (final TwitchSessionUse use in TwitchSessionUse.values) {
        await rig.hub.ensurePlayerSession(client, use: use);
      }
    });

    test(
      'a chat pushes no configuration, a video does when it is behind',
      () async {
        final FakeHubClient client = FakeHubClient()
          ..failDirect = 'invalid_request';
        final _Rig rig = _rig(
          prefs: _withClientId,
          clientFactory: lend(client),
        );
        await rig.hub.prepare(rig.database);
        await rig.hub.ensureReady();
        await rig.hub.setUseInternalApi(true);
        expect(rig.hub.configErrorCode, 'invalid_request');
        client.failDirect = null;

        final int before = client.calls.length;
        await rig.hub.ensurePlayerSession(client, use: TwitchSessionUse.chat);
        expect(
          client.calls.length,
          before,
          reason: 'a pass rebuilds the resolvers: a chat leaves them alone',
        );

        await rig.hub.ensurePlayerSession(
          client,
          use: TwitchSessionUse.recording,
        );
        expect(client.calls.length, greaterThan(before));
        expect(client.directPlayback, isTrue);
        expect(rig.hub.configErrorCode, isNull);
      },
    );
  });
}
