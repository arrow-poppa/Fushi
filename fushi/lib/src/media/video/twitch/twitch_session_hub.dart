/// The one warm Twitch session of the app.
///
/// **Strictly lazy.** Nothing here runs at startup. [prepare] only reads the
/// local preferences and the stored endpoint profiles; the native client (the
/// worker isolate, the credential vault read, the network) is created by
/// [ensureReady] and only when all of this holds:
///
/// * [isTwitchSourcesAvailable] (the `FUSHI_TWITCH` build and a platform that
///   may host online sources);
/// * the user has not switched Twitch off;
/// * a saved or build-provided Client ID is available. Otherwise the hub stays in
///   [TwitchHubStatus.needsClientId] and creates nothing: the UI shows the
///   onboarding.
///
/// **One start, one configuration.** Every `initialize()` gives a fresh native
/// handle, so the resolver profiles, the routing policy, the request filter and
/// the provider-active flag are applied right after it succeeds, and the hub is
/// `ready` only once that step finished. A configuration the core refuses
/// (a profile it rejects) does not stop the client: [configErrorCode] reports it.
///
/// **Crash recovery is explicit.** A dead worker moves the hub to
/// [TwitchHubStatus.crashed] and notifies. It is re-initialized only by the
/// next [ensureReady] or by [restart], never in a loop.
///
/// **Reactivity.** The hub notifies on lifecycle, sign-in and configuration
/// changes only, never on a catalog read, so the UI does not rebuild on every
/// Helix call. Read [auth], [status] and [prefs] after a notification.
///
/// Secrets stay out of it: tokens live in the native core and the credential
/// vault; the hub keeps none, logs nothing and reports short error codes only
/// ([describeTwitchError]).
library;

import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:fushi/src/media/video/twitch/twitch_device_login.dart';
import 'package:fushi/src/media/video/twitch/twitch_endpoint_config.dart';
import 'package:fushi/src/media/video/twitch/twitch_endpoint_store.dart';
import 'package:fushi/src/media/video/twitch/twitch_gate.dart';
import 'package:fushi/src/media/video/twitch/twitch_prefs.dart';
import 'package:fushi/src/media/video/twitch/twitch_proxy_presets.dart';
import 'package:fushi/src/media/video/twitch/twitch_secure_vault.dart';
import 'package:fushi/src/media/video/twitch/twitch_strings.dart';
import 'package:fushi_core/fushi_core.dart' show FushiDatabase;
import 'package:fushi_twitch/fushi_twitch.dart';

/// The redirect address of the browser sign-in. The user registers it in their
/// own Twitch application; the device-code sign-in needs none.
const String kTwitchRedirectUri = 'fushi://auth/twitch';

/// Where the hub is. Derived live from the gate, the preferences and the
/// runtime, so it can never disagree with them.
enum TwitchHubStatus {
  /// This build or platform has no Twitch.
  unavailable,

  /// The user switched Twitch off.
  disabled,

  /// No Client ID saved: onboarding; nothing is created.
  needsClientId,

  /// Configured, not started (the hub is lazy).
  idle,

  /// The native client is starting.
  starting,

  /// Started and configured.
  ready,

  /// The last start failed ([TwitchSessionHub.errorCode]).
  failed,

  /// The worker died; [TwitchSessionHub.restart] recovers it.
  crashed,
}

/// What the hub knows about the user's Twitch session.
///
/// Only the native worker reads the session: it restores the stored sign-in
/// while it starts. Until a worker is ready the answer is therefore *not known
/// yet*, which is not the same as signed out, and a signed-in user whose worker
/// is still starting (or restarting after a crash) must never be offered the
/// sign-in. The hub deliberately has no `bool signedIn`: a boolean cannot say
/// "unknown", and every caller has to decide what unknown means for it.
enum TwitchSessionState {
  /// No ready worker has said: Twitch is off or unconfigured, the worker is not
  /// started, is starting, failed or died. Show a neutral state, never a
  /// sign-in prompt.
  unknown,

  /// A ready worker holds no session.
  signedOut,

  /// A ready worker holds a session (the restored one, or a fresh sign-in).
  signedIn,
}

/// The steps of the configuration the hub pushes to a worker, each of which the
/// core can refuse on its own.
enum _ConfigStep { resolvers, filter, direct, provider }

/// What a player session relies on in the worker's configuration, so that its
/// readiness is judged on that alone: a proxy profile the core rejected says
/// nothing about a video that plays straight from Twitch, and a chat needs no
/// configuration at all.
enum TwitchSessionUse {
  /// A live stream resolved by the core: the user's endpoints, then (when the
  /// user switched it on) Twitch's internal API. Relies on the endpoint
  /// profiles, the request filter and the internal-API switch. Not on the
  /// provider flag: that only gates the core's endpoint health probes, and
  /// resolving never reads it.
  liveStream,

  /// A video or a clip straight from Twitch's internal API: no proxy is asked,
  /// so the endpoint profiles do not matter. The request filter and the
  /// internal-API switch do.
  recording,

  /// A live chat: only a ready worker. Nothing of the configuration is used, so
  /// none is applied for it either (a pass rebuilds the resolvers).
  chat,
}

/// The configuration steps [use] relies on.
Set<_ConfigStep> _stepsOf(TwitchSessionUse use) => switch (use) {
  TwitchSessionUse.liveStream => const <_ConfigStep>{
    _ConfigStep.resolvers,
    _ConfigStep.filter,
    _ConfigStep.direct,
  },
  TwitchSessionUse.recording => const <_ConfigStep>{
    _ConfigStep.filter,
    _ConfigStep.direct,
  },
  TwitchSessionUse.chat => const <_ConfigStep>{},
};

/// The steps some session relies on: a refusal of one of these leaves the worker
/// behind, so that the next player session applies the configuration again.
final Set<_ConfigStep> _sessionSteps = <_ConfigStep>{
  for (final TwitchSessionUse use in TwitchSessionUse.values) ..._stepsOf(use),
};

/// Codes of [TwitchHubException].
abstract final class TwitchHubCode {
  static const String unavailable = 'unavailable';
  static const String disabled = 'disabled';
  static const String clientIdMissing = 'client_id_missing';
  static const String notAttached = 'not_attached';
  static const String initFailed = 'init_failed';
  static const String crashed = 'crashed';
}

/// Why [TwitchSessionHub.ensureReady] could not hand out a client. [cause] is
/// the short code of the native failure for [TwitchHubCode.initFailed].
final class TwitchHubException implements Exception, TwitchHubFailure {
  const TwitchHubException(this.code, {this.cause});

  final String code;
  final String? cause;

  @override
  String get displayCode => cause ?? code;

  @override
  String toString() =>
      'TwitchHubException($code${cause == null ? '' : ', $cause'})';
}

/// What a `fushi://auth/twitch` redirect led to.
enum TwitchRedirectResult {
  /// Not for Twitch, or Twitch is not available: nothing was done.
  ignored,

  /// Signed in.
  signedIn,

  /// Twitch reported that the user refused.
  denied,

  /// The redirect carried no usable code and state.
  invalid,

  /// The exchange failed ([TwitchSessionHub.lastRedirectErrorCode]).
  failed,
}

/// Builds the native client. The default uses the secure credential vault.
typedef TwitchClientFactory =
    TwitchClient Function(String clientId, TwitchEventTransport transport);

TwitchClient _defaultClientFactory(
  String clientId,
  TwitchEventTransport transport,
) => TwitchClient(
  vault: FlutterSecureTwitchVault(),
  clientId: clientId,
  eventTransport: transport,
);

/// A snapshot of the native client's counters, for the diagnostics section.
final class TwitchDiagnostics {
  const TwitchDiagnostics({
    required this.bridgeState,
    required this.activeTransport,
    required this.usingFallbackTransport,
    required this.negotiatedAbi,
    required this.binaryDecodeFailures,
    required this.binaryPolls,
    required this.wakeupsHandled,
    required this.staleWakeupsIgnored,
    required this.staleEventsDropped,
    required this.closeTimedOut,
    required this.workerCrashed,
    required this.crashCount,
    required this.reclaimedCrashCount,
    required this.pendingRetiredBridges,
    required this.overflowedRetiredBridges,
    required this.crashReclaimed,
    required this.teardownConfirmed,
    this.lastPlaybackFailure,
  });

  factory TwitchDiagnostics.of(
    TwitchClient client, {
    String? lastPlaybackFailure,
  }) => TwitchDiagnostics(
    bridgeState: client.bridgeState,
    activeTransport: client.activeEventTransport,
    usingFallbackTransport: client.usingFallbackTransport,
    negotiatedAbi: client.negotiatedAbi,
    binaryDecodeFailures: client.binaryDecodeFailures,
    binaryPolls: client.binaryPolls,
    wakeupsHandled: client.wakeupsHandled,
    staleWakeupsIgnored: client.staleWakeupsIgnored,
    staleEventsDropped: client.staleEventsDropped,
    closeTimedOut: client.closeTimedOut,
    workerCrashed: client.workerCrashed,
    crashCount: client.crashCount,
    reclaimedCrashCount: client.reclaimedCrashCount,
    pendingRetiredBridges: client.pendingRetiredBridges,
    overflowedRetiredBridges: client.overflowedRetiredBridges,
    crashReclaimed: client.crashReclaimed,
    teardownConfirmed: client.teardownConfirmed,
    lastPlaybackFailure: lastPlaybackFailure,
  );

  final BridgeLifecycleState bridgeState;
  final TwitchEventTransport activeTransport;
  final bool usingFallbackTransport;
  final int negotiatedAbi;
  final int binaryDecodeFailures;
  final int binaryPolls;
  final int wakeupsHandled;
  final int staleWakeupsIgnored;
  final int staleEventsDropped;
  final bool closeTimedOut;
  final bool workerCrashed;
  final int crashCount;
  final int reclaimedCrashCount;
  final int pendingRetiredBridges;
  final int overflowedRetiredBridges;
  final bool crashReclaimed;
  final bool teardownConfirmed;

  /// Short value-free summary of the last proxy/endpoint playback failure
  /// (`endpointId:reason[:status]`), or null when playback succeeded or was not
  /// attempted.
  final String? lastPlaybackFailure;
}

/// Native operations after which the sign-in or the configuration may differ.
const Set<String> kTwitchNotifyingOperations = <String>{
  'initialize',
  'restore',
  'oauth_device_poll',
  'oauth_pkce_exchange',
  'oauth_validate',
  'oauth_refresh',
  'logout',
  'provider_active',
  'resolver_configure',
  'filter_configure',
  'endpoint_select',
};

class TwitchSessionHub extends ChangeNotifier {
  TwitchSessionHub._({
    bool Function()? gate,
    TwitchClientFactory? clientFactory,
    TwitchPrefsStore Function(FushiDatabase database)? prefsFactory,
    TwitchEndpointStore Function()? endpointsFactory,
    TwitchVault Function()? credentialVaultFactory,
  }) : _gate = gate ?? (() => isTwitchSourcesAvailable),
       _clientFactory = clientFactory ?? _defaultClientFactory,
       _prefsFactory = prefsFactory ?? TwitchPrefsStore.forDatabase,
       _endpointsFactory =
           endpointsFactory ??
           (() => TwitchEndpointStore(
             vault: FlutterSecureTwitchVault(key: kTwitchEndpointsVaultKey),
           )),
       _credentialVaultFactory =
           credentialVaultFactory ?? (() => FlutterSecureTwitchVault());

  /// The app's single session. Created on first use, never at startup.
  static final TwitchSessionHub instance = TwitchSessionHub._();

  /// A separate hub with injected collaborators, for tests.
  @visibleForTesting
  factory TwitchSessionHub.forTesting({
    bool Function()? gate,
    TwitchClientFactory? clientFactory,
    TwitchPrefsStore Function(FushiDatabase database)? prefsFactory,
    TwitchEndpointStore Function()? endpointsFactory,
    TwitchVault Function()? credentialVaultFactory,
  }) => TwitchSessionHub._(
    gate: gate,
    clientFactory: clientFactory,
    prefsFactory: prefsFactory,
    endpointsFactory: endpointsFactory,
    credentialVaultFactory: credentialVaultFactory,
  );

  final bool Function() _gate;
  final TwitchClientFactory _clientFactory;
  final TwitchPrefsStore Function(FushiDatabase database) _prefsFactory;
  final TwitchEndpointStore Function() _endpointsFactory;
  final TwitchVault Function() _credentialVaultFactory;

  TwitchPrefsStore? _prefs;
  TwitchEndpointStore? _endpoints;
  TwitchClient? _client;
  StreamSubscription<TwitchEvent>? _events;
  StreamSubscription<EndpointHealthEvent>? _healthEvents;
  TwitchHubStatus _runtime = TwitchHubStatus.idle;
  String? _errorCode;

  /// What the core refused in the last configuration pass, by step, in the order
  /// the refusals came in. [TwitchSessionUse] says which steps a session needs.
  final Map<_ConfigStep, String> _configErrors = <_ConfigStep, String>{};

  /// The resolver list could not be emptied in place (the last profile was
  /// removed), so a live stream would still ask the removed profile until a new
  /// worker starts. Nothing else is stale: a video, a clip and a chat never
  /// touch the resolver list.
  bool _resolversStale = false;
  Future<TwitchClient>? _starting;
  Future<void>? _loading;
  TwitchDeviceLogin? _login;
  final Set<Object> _providerOwners = <Object>{};

  /// The provider flag the worker was last told to hold, taken as held as soon
  /// as it is sent (commands reach the worker in order, so the newest one wins).
  /// Null after a refused push: what the worker holds is then unknown, and the
  /// next call sends it again.
  bool? _providerActive = false;
  List<EndpointHealthStatus> _health = const <EndpointHealthStatus>[];
  bool _restartNeeded = false;
  String? _lastRedirectError;
  String? _lastPlaybackFailure;
  int _configVersion = 0;
  int _appliedConfigVersion = -1;
  bool _disposed = false;

  // ── state ────────────────────────────────────────────────────────────────

  /// The preferences; non-null once [attach] or [prepare] ran.
  TwitchPrefsStore? get prefs => _prefs;

  /// The user's endpoint profiles (secure storage); non-null with [prefs].
  TwitchEndpointStore? get endpoints => _endpoints;

  /// The preferences and the profiles have been read.
  bool get prepared =>
      (_prefs?.loaded ?? false) && (_endpoints?.loaded ?? false);

  TwitchHubStatus get status {
    if (!_gate()) return TwitchHubStatus.unavailable;
    final TwitchPrefsStore? prefs = _prefs;
    if (prefs != null && prefs.loaded) {
      if (!prefs.active) return TwitchHubStatus.disabled;
      if (prefs.clientId.isEmpty) return TwitchHubStatus.needsClientId;
    }
    return _runtime;
  }

  /// Whether [ensureReady] may start a worker: the gate, the master switch and
  /// the Client ID allow it. The start itself can still fail ([status] says
  /// so). Screens use this to enable the buttons that start the worker.
  bool get canStart => switch (status) {
    TwitchHubStatus.unavailable ||
    TwitchHubStatus.disabled ||
    TwitchHubStatus.needsClientId => false,
    _ => true,
  };

  /// Short code of why the last start failed (for [describeTwitchError]), or
  /// null.
  String? get errorCode => _errorCode;

  /// Short code of the native core refusing the configuration (a profile, the
  /// filter), or null. The client still works without it.
  String? get configErrorCode =>
      _configErrors.isEmpty ? null : _configErrors.values.first;

  /// The started client, or null unless [status] is `ready`.
  TwitchClient? get client =>
      _runtime == TwitchHubStatus.ready && status == TwitchHubStatus.ready
      ? _client
      : null;

  /// The session's details (the login name). Decide nothing from it: before
  /// the worker is ready it is the empty state of "not signed in", which is
  /// not what the session is, only what is not known yet. Ask [sessionState].
  TwitchAuthState get auth => _client?.auth ?? const TwitchAuthState();

  /// What is known about the session right now. [TwitchSessionState.signedIn]
  /// and [TwitchSessionState.signedOut] come only from a ready worker (which
  /// restored the stored session before it became ready); every other moment is
  /// [TwitchSessionState.unknown]. `signedIn` implies [client] is not null.
  TwitchSessionState get sessionState {
    final TwitchClient? ready = client;
    if (ready == null) return TwitchSessionState.unknown;
    return ready.authenticated
        ? TwitchSessionState.signedIn
        : TwitchSessionState.signedOut;
  }

  /// Whether [expected] is the ready client and it holds a session: what a page
  /// opened with [expected] asks before it offers anything that needs the
  /// account. Not known counts as no.
  bool holdsSession(TwitchClient expected) =>
      identical(client, expected) &&
      sessionState == TwitchSessionState.signedIn;

  /// The sign-in in progress (or the last one), or null.
  TwitchDeviceLogin? get login => _login;

  /// A setting changed that only a new worker picks up (the event transport,
  /// the removal of the last profile).
  bool get restartNeeded => _restartNeeded;

  /// The latest endpoint health the core reported.
  List<EndpointHealthStatus> get health => _health;

  /// Selected live playback source (Automatic libmpv via proxy by default).
  TwitchPlaybackSource get playbackSource =>
      _prefs?.playbackSource ?? TwitchPlaybackSource.automatic;

  /// The user's opt-in to Twitch's internal API for direct playback (default
  /// off). Off, the native core makes no request of that kind at all.
  bool get useInternalApi =>
      _prefs?.useInternalApi ?? kTwitchUseInternalApiDefault;

  /// Whether the direct internal-API path may play something now: the user
  /// switched it on and did not choose the official player, which contacts
  /// nothing but Twitch's own embed.
  bool get internalApiInUse =>
      useInternalApi && playbackSource != TwitchPlaybackSource.officialPlayer;

  /// Whether the active playback source has at least one enabled resolver
  /// profile for the native Rust core.
  bool get hasActiveResolverEndpoints => switch (playbackSource) {
    TwitchPlaybackSource.automatic || TwitchPlaybackSource.proxyPreset => true,
    TwitchPlaybackSource.officialPlayer => false,
    TwitchPlaybackSource.customEndpoint => twitchApplicableProfiles(
      _endpoints?.profiles ?? const <TwitchEndpointProfile>[],
    ).any((TwitchEndpointProfile p) => p.enabled),
  };

  /// The resolver profiles and routing policy currently applied to the native
  /// core for the active playback source.
  ({List<TwitchEndpointProfile> profiles, TwitchEndpointPolicy policy})
  effectiveResolverConfig() {
    final TwitchPrefsStore? prefs = _prefs;
    final TwitchPlaybackSource source =
        prefs?.playbackSource ?? TwitchPlaybackSource.automatic;
    final TwitchEndpointPolicy basePolicy =
        prefs?.policy ?? const TwitchEndpointPolicy();
    if (source == TwitchPlaybackSource.automatic ||
        source == TwitchPlaybackSource.proxyPreset) {
      final String? preferredId = prefs?.selectedProxyPreset?.id;
      final String? lastWorkingId = prefs?.lastWorkingProxyPreset?.id;
      final List<TwitchEndpointProfile> ordered = twitchOrderedProxyProfiles(
        preferredPresetId: preferredId,
        lastWorkingPresetId: lastWorkingId,
      );
      // The remembered preset is only the starting order of a worker (second,
      // after the pinned one). While the worker runs, its resolver remembers
      // what worked last by itself and tries it first, behind the pinned preset
      // only when one is chosen: that is why a pinned preset is the resolver's
      // manual selection, which the memory never overtakes.
      final TwitchEndpointPolicy automatic = basePolicy.copyWith(
        autoFailover: true,
        maxRetries: 0,
        failureThreshold: 2,
        cooldownMs: 30000,
      );
      return (
        profiles: ordered,
        policy: preferredId == null
            ? automatic.copyWith(clearSelectedProfile: true)
            : automatic.copyWith(selectedProfile: preferredId),
      );
    }
    if (source == TwitchPlaybackSource.officialPlayer) {
      return (profiles: const <TwitchEndpointProfile>[], policy: basePolicy);
    }
    return (
      profiles: twitchApplicableProfiles(
        _endpoints?.profiles ?? const <TwitchEndpointProfile>[],
      ),
      policy: basePolicy,
    );
  }

  /// Code of why the last redirect sign-in failed, or null.
  String? get lastRedirectErrorCode => _lastRedirectError;

  /// Short value-free summary of the last proxy/endpoint playback failure, or
  /// null.
  String? get lastPlaybackFailure => _lastPlaybackFailure;

  /// Records a value-free playback failure summary for diagnostics (or clears
  /// it with null on success).
  void recordPlaybackFailure(String? summary) {
    if (_lastPlaybackFailure == summary) return;
    _lastPlaybackFailure = summary;
    _notify();
  }

  /// Counters of the native client, or null while there is none.
  TwitchDiagnostics? get diagnostics {
    final TwitchClient? current = _client;
    return current == null
        ? null
        : TwitchDiagnostics.of(
            current,
            lastPlaybackFailure: _lastPlaybackFailure,
          );
  }

  // ── setup (no native, no network) ────────────────────────────────────────

  /// Binds the hub to the app database. No I/O; idempotent; a no-op when the
  /// gate is off.
  void attach(FushiDatabase database) {
    if (!_gate() || _prefs != null) return;
    final TwitchPrefsStore prefs = _prefsFactory(database);
    prefs.addListener(_notify);
    _prefs = prefs;
    final TwitchEndpointStore store = _endpoints ?? _endpointsFactory();
    store.addListener(_notify);
    _endpoints = store;
  }

  /// [attach] and [loadSettings] in one call. Starts nothing native.
  Future<void> prepare(FushiDatabase database) {
    if (!_gate()) return Future<void>.value();
    attach(database);
    return loadSettings();
  }

  /// Reads the preferences and the endpoint profiles once; concurrent callers
  /// share the read.
  Future<void> loadSettings() {
    if (!_gate()) return Future<void>.value();
    final TwitchPrefsStore? prefs = _prefs;
    final TwitchEndpointStore? endpoints = _endpoints;
    if (prefs == null || endpoints == null) return Future<void>.value();
    final Future<void>? running = _loading;
    if (running != null) return running;
    final Future<void> started = Future.wait<void>(<Future<void>>[
      prefs.load(),
      endpoints.load(),
    ]).then((List<void> _) {}).whenComplete(() => _loading = null);
    _loading = started;
    return started;
  }

  // ── start ────────────────────────────────────────────────────────────────

  /// Starts the client once and hands it out. Concurrent callers share one
  /// start; a failed start is retried by the next call.
  ///
  /// Throws [TwitchHubException]: `unavailable`, `disabled`,
  /// `client_id_missing` and `not_attached` before anything is created;
  /// `init_failed` (with the native code as `cause`) when the start failed;
  /// `crashed` when the worker died while configuring.
  Future<TwitchClient> ensureReady() async {
    if (!_gate()) throw const TwitchHubException(TwitchHubCode.unavailable);
    final TwitchPrefsStore? prefs = _prefs;
    if (prefs == null) {
      throw const TwitchHubException(TwitchHubCode.notAttached);
    }
    await loadSettings();
    if (!prefs.active) throw const TwitchHubException(TwitchHubCode.disabled);
    final String clientId = prefs.clientId;
    if (clientId.isEmpty) {
      throw const TwitchHubException(TwitchHubCode.clientIdMissing);
    }
    final TwitchClient? current = _client;
    if (current != null && _runtime == TwitchHubStatus.ready) return current;
    final Future<TwitchClient>? running = _starting;
    if (running != null) return running;
    final Future<TwitchClient> started = _start(
      clientId,
      prefs.eventTransportMode,
    ).whenComplete(() => _starting = null);
    _starting = started;
    return started;
  }

  /// Explicit retries from an open player can recover the same worker. Never
  /// reconnect a stale player to a different account or a replaced client.
  ///
  /// [use] says what the session relies on: only that part of the worker's
  /// configuration has to be applied and accepted. A live stream (the default)
  /// asks for the endpoint profiles, the request filter and the internal-API
  /// switch, a video or a clip for the last two, a chat for nothing.
  ///
  /// Throws [TwitchException]: `closed` for a client that is not the hub's,
  /// `worker_crashed` when it cannot be started, `configuration_required` when
  /// the core refused a step this [use] relies on (or, for a live stream, the
  /// last endpoint profile could not be removed from the running worker).
  Future<void> ensurePlayerSession(
    TwitchClient expected, {
    TwitchSessionUse use = TwitchSessionUse.liveStream,
  }) async {
    if (!identical(_client, expected) || !canStart) {
      throw const TwitchException('closed');
    }
    try {
      if (!identical(await ensureReady(), expected) || client != expected) {
        throw const TwitchException('closed');
      }
    } on TwitchHubException {
      throw const TwitchException('worker_crashed');
    }
    // A pass pushes the whole configuration, which rebuilds the resolvers: a
    // session that uses none of it leaves it alone.
    if (_stepsOf(use).isNotEmpty && _appliedConfigVersion != _configVersion) {
      await _applyConfig(expected, clearIfEmpty: false);
    }
    if (!_isConfiguredFor(use)) {
      throw const TwitchException('configuration_required');
    }
  }

  /// Whether the core accepted every step [use] relies on.
  bool _isConfiguredFor(TwitchSessionUse use) {
    final Set<_ConfigStep> steps = _stepsOf(use);
    for (final _ConfigStep step in steps) {
      if (_configErrors.containsKey(step)) return false;
    }
    return !(steps.contains(_ConfigStep.resolvers) && _resolversStale);
  }

  Future<TwitchClient> _start(
    String clientId,
    TwitchEventTransport transport,
  ) async {
    _errorCode = null;
    _setRuntime(TwitchHubStatus.starting);
    final bool fresh = _client == null;
    TwitchClient client;
    try {
      client = _client ?? _createClient(clientId, transport);
      await client.initialize();
      // A change that lands while the worker configures (the user flips a
      // switch) moves the version, and one more pass picks it up. Only that
      // moves the loop. Asking whether the applied version is current would
      // never end for a step the core always refuses: it leaves
      // [_appliedConfigVersion] behind for good. That refusal is reported in
      // [configErrorCode] and applied again by the next player session.
      int passed = await _applyConfig(client, clearIfEmpty: false);
      while (passed != _configVersion &&
          identical(client, _client) &&
          _runtime != TwitchHubStatus.crashed) {
        passed = await _applyConfig(client, clearIfEmpty: false);
      }
      if (_runtime == TwitchHubStatus.crashed) {
        throw const TwitchHubException(TwitchHubCode.crashed);
      }
      if (!identical(client, _client)) {
        // Torn down (a Client ID change, a switch-off) while it was starting.
        throw const TwitchException('closed');
      }
    } on TwitchHubException {
      _fail(TwitchHubCode.crashed, discard: false);
      rethrow;
    } on TwitchException catch (e) {
      _fail(e.code, discard: fresh);
      throw TwitchHubException(TwitchHubCode.initFailed, cause: e.code);
    } on Object {
      _fail('bridge', discard: fresh);
      throw const TwitchHubException(TwitchHubCode.initFailed, cause: 'bridge');
    }
    _restartNeeded = false;
    _resolversStale = false;
    _setRuntime(TwitchHubStatus.ready);
    return client;
  }

  TwitchClient _createClient(String clientId, TwitchEventTransport transport) {
    final TwitchClient client = _clientFactory(clientId, transport);
    _client = client;
    _events = client.events.listen(_onEvent);
    _healthEvents = client.endpointHealth.listen(_onHealth);
    return client;
  }

  void _fail(String code, {required bool discard}) {
    _errorCode = code;
    if (discard) {
      final TwitchClient? client = _detachClient();
      if (client != null) {
        unawaited(client.dispose().catchError((Object _) {}));
      }
    }
    _setRuntime(
      code == TwitchHubCode.crashed
          ? TwitchHubStatus.crashed
          : TwitchHubStatus.failed,
    );
  }

  TwitchClient? _detachClient() {
    final TwitchClient? client = _client;
    _client = null;
    unawaited(_events?.cancel());
    unawaited(_healthEvents?.cancel());
    _events = null;
    _healthEvents = null;
    _providerActive = false;
    _appliedConfigVersion = -1;
    return client;
  }

  /// Applies the resolver profiles, the routing policy, the request filter and
  /// the provider flag to a freshly initialized (or running) client. A step the
  /// core refuses is recorded in [configErrorCode]; the others still run.
  ///
  /// Returns the configuration version this pass applied. A caller that wants
  /// the worker current compares it with [_configVersion] (changes that landed
  /// while the pass ran), never with whether the pass succeeded.
  Future<int> _applyConfig(
    TwitchClient client, {
    required bool clearIfEmpty,
  }) async {
    final int targetVersion = _configVersion;
    final String? before = configErrorCode;
    _configErrors.clear();
    final TwitchPrefsStore? prefs = _prefs;
    final ({List<TwitchEndpointProfile> profiles, TwitchEndpointPolicy policy})
    resolved = effectiveResolverConfig();
    final List<TwitchEndpointProfile> profiles = resolved.profiles;
    if (profiles.isNotEmpty || clearIfEmpty) {
      try {
        await client.configureResolvers(
          endpoints: <ResolverEndpointProfile>[
            for (final TwitchEndpointProfile profile in profiles)
              profile.toResolver(),
          ],
          policy: resolved.policy.toResolver(
            availableIds: <String>[
              for (final TwitchEndpointProfile profile in profiles) profile.id,
            ],
          ),
        );
      } on TwitchException catch (e) {
        if (!identical(client, _client)) {
          // A replaced worker has no say in what the current one holds.
        } else if (profiles.isEmpty) {
          // The core cannot clear its list in place: a new worker will.
          _restartNeeded = true;
          _resolversStale = true;
        } else {
          _configErrors[_ConfigStep.resolvers] = e.code;
        }
      }
    }
    await _runStep(
      client,
      _ConfigStep.filter,
      () => client.configureFilter(
        (prefs?.filter ?? const TwitchFilterSettings()).toConfig(),
      ),
    );
    await _runStep(
      client,
      _ConfigStep.direct,
      () => _pushDirectPlayback(client),
    );
    await _pushProvider(client);
    // Written on both outcomes: a restarted worker keeps its client object, and
    // what was applied to the previous one says nothing about this one.
    if (identical(client, _client)) {
      final bool behind = _configErrors.keys.any(_sessionSteps.contains);
      _appliedConfigVersion = behind ? -1 : targetVersion;
    }
    if (configErrorCode != before) _notify();
    return targetVersion;
  }

  /// Runs one configuration step on [client] and keeps the core's verdict under
  /// [step]: a refusal is recorded, and a later success of the same step clears
  /// it. A [client] that has been replaced meanwhile has no say. Returns whether
  /// the step was accepted; the caller announces a changed [configErrorCode].
  Future<bool> _runStep(
    TwitchClient client,
    _ConfigStep step,
    Future<void> Function() call,
  ) async {
    String? refusal;
    try {
      await call();
    } on TwitchException catch (e) {
      refusal = e.code;
    }
    if (identical(client, _client)) {
      if (refusal == null) {
        _configErrors.remove(step);
      } else {
        _configErrors[step] = refusal;
      }
    }
    return refusal == null;
  }

  /// Tells [client] whether anything needs the provider (the flag gates the
  /// core's endpoint health probes, nothing else).
  Future<void> _pushProvider(TwitchClient client) async {
    final bool wantActive = _providerOwners.isNotEmpty;
    _providerActive = wantActive;
    final bool accepted = await _runStep(
      client,
      _ConfigStep.provider,
      () => client.setProviderActive(wantActive),
    );
    if (!accepted && identical(client, _client)) _providerActive = null;
  }

  /// What the core is told about Twitch's internal API: [internalApiInUse], not
  /// the stored switch. The switch alone is not the answer (with the official
  /// player chosen nothing but Twitch's own embed may be contacted), and the
  /// core must refuse by itself, not only because each caller here asks first.
  /// Every change of either input ends in this call: the switch
  /// ([setUseInternalApi]) and the playback source (the configuration pass).
  Future<void> _pushDirectPlayback(TwitchClient client) =>
      client.setDirectPlayback(internalApiInUse);

  Future<void> _reapplyConfig({bool clearIfEmpty = true}) async {
    _configVersion++;
    final TwitchClient? current = client;
    if (current == null) return;
    await _applyConfig(current, clearIfEmpty: clearIfEmpty);
    _notify();
  }

  // ── events ───────────────────────────────────────────────────────────────

  void _onEvent(TwitchEvent event) {
    if (_disposed) return;
    if (event.operation == 'worker') {
      if (!event.loading && event.error == 'worker_crashed') {
        _errorCode = TwitchHubCode.crashed;
        _setRuntime(TwitchHubStatus.crashed);
      }
      return;
    }
    if (event.loading) return;
    if (kTwitchNotifyingOperations.contains(event.operation)) _notify();
  }

  void _onHealth(EndpointHealthEvent event) {
    _health = event.endpoints;
    _notify();
  }

  void _setRuntime(TwitchHubStatus next) {
    _runtime = next;
    _notify();
  }

  void _notify() {
    if (!_disposed) notifyListeners();
  }

  // ── tab activation ───────────────────────────────────────────────────────

  /// Tells the hub that [owner] (a visible Twitch tab, an open player) does or
  /// does not need the provider. The core runs endpoint health checks only
  /// while at least one owner is in use.
  Future<void> setProviderInUse(Object owner, {required bool inUse}) async {
    final bool changed = inUse
        ? _providerOwners.add(owner)
        : _providerOwners.remove(owner);
    // A repeated call changes nothing, unless a refused push left what the
    // worker holds unknown.
    if (!changed && _providerActive != null) return;
    final TwitchClient? current = client;
    if (current == null || _providerOwners.isNotEmpty == _providerActive) {
      return;
    }
    final String? before = configErrorCode;
    await _pushProvider(current);
    if (configErrorCode != before) _notify();
  }

  // ── account ──────────────────────────────────────────────────────────────

  /// Starts a device-code sign-in (or returns the one in progress). The
  /// returned controller starts the worker itself when needed.
  TwitchDeviceLogin startDeviceLogin() {
    if (!_gate()) throw const TwitchHubException(TwitchHubCode.unavailable);
    final TwitchDeviceLogin? current = _login;
    if (current != null && current.active) return current;
    // The finished one is only dropped, not disposed: a page that still holds
    // it must not find a disposed notifier.
    current?.removeListener(_notify);
    final TwitchDeviceLogin next = TwitchDeviceLogin(
      start: () async {
        try {
          final TwitchClient client = await ensureReady();
          return await client.startDeviceLogin();
        } on TwitchHubException catch (e) {
          throw TwitchException(e.displayCode);
        }
      },
      poll: () async {
        final TwitchClient? client = _client;
        if (client == null) throw const TwitchException('not_ready');
        return client.pollDeviceLogin();
      },
    );
    next.addListener(_notify);
    _login = next;
    unawaited(next.run());
    _notify();
    return next;
  }

  /// Starts the browser sign-in and returns the Twitch address to open in the
  /// system browser. The answer comes back as [kTwitchRedirectUri] and is
  /// completed by [handlePkceRedirect].
  Future<String> beginPkceLogin() async {
    final TwitchClient client = await ensureReady();
    final PkceChallenge challenge = await client.beginPkceLogin(
      redirectUri: kTwitchRedirectUri,
    );
    return challenge.authorizeUrl;
  }

  /// Completes a browser sign-in from the `fushi://auth/twitch?...` redirect.
  /// The core checks `state` against the one it issued. [database] binds the
  /// hub when the redirect is what started the app. Nothing of [uri] is kept or
  /// logged.
  Future<TwitchRedirectResult> handlePkceRedirect(
    Uri uri, {
    FushiDatabase? database,
  }) async {
    _lastRedirectError = null;
    if (!_gate()) return TwitchRedirectResult.ignored;
    if (database != null) attach(database);
    final Map<String, String> query;
    try {
      query = uri.queryParameters;
    } on FormatException {
      return TwitchRedirectResult.invalid;
    }
    final String? error = query['error'];
    if (error != null && error.isNotEmpty) return TwitchRedirectResult.denied;
    final String? code = query['code'];
    final String? state = query['state'];
    if (code == null || code.isEmpty || state == null || state.isEmpty) {
      return TwitchRedirectResult.invalid;
    }
    try {
      final TwitchClient client = await ensureReady();
      await client.completePkceLogin(code: code, state: state);
      _notify();
      return TwitchRedirectResult.signedIn;
    } on TwitchHubException catch (e) {
      _lastRedirectError = e.displayCode;
      return TwitchRedirectResult.failed;
    } on TwitchException catch (e) {
      _lastRedirectError = e.code;
      return TwitchRedirectResult.failed;
    } on Object {
      _lastRedirectError = 'bridge';
      return TwitchRedirectResult.failed;
    }
  }

  /// Signs out: asks the core (which revokes and forgets the session) or, when
  /// it cannot start, deletes the stored credential record.
  Future<void> signOut() async {
    _login?.cancel();
    TwitchClient? current = client;
    if (current == null && _gate()) {
      try {
        current = await ensureReady();
      } on TwitchHubException {
        current = null;
      }
    }
    if (current != null) {
      await current.logout();
    } else {
      await _credentialVaultFactory().write(null);
    }
    _notify();
  }

  // ── settings ─────────────────────────────────────────────────────────────

  /// Saves the user's Client ID (empty removes it). A different ID is a
  /// different Twitch application: the running client is shut down and the
  /// stored session, which belongs to the old one, is deleted. Returns false
  /// for a value that is not a Client ID.
  Future<bool> setClientId(String value) async {
    final TwitchPrefsStore? prefs = _prefs;
    if (!_gate() || prefs == null) return false;
    await loadSettings();
    final String previous = prefs.clientId;
    final bool saved = await prefs.setClientId(value);
    if (saved && prefs.clientId != previous) {
      await _teardown();
      try {
        await _credentialVaultFactory().write(null);
      } on Object {
        // The record is unreadable by the new application anyway.
      }
    }
    return saved;
  }

  /// The master switch. Off shuts the worker down; the settings and the
  /// sign-in are kept.
  Future<void> setActive(bool value) async {
    final TwitchPrefsStore? prefs = _prefs;
    if (!_gate() || prefs == null) return;
    await loadSettings();
    await prefs.setActive(value);
    if (!value) await _teardown();
    _notify();
  }

  /// Saves the event transport. A running worker keeps its lane until
  /// [restart] ([restartNeeded] says so).
  Future<void> setEventTransport(String value) async {
    final TwitchPrefsStore? prefs = _prefs;
    if (!_gate() || prefs == null) return;
    await loadSettings();
    final String previous = prefs.eventTransport;
    await prefs.setEventTransport(value);
    if (_client != null && prefs.eventTransport != previous) {
      _restartNeeded = true;
      _notify();
    }
  }

  /// Switches how live channels are played and updates the running worker's
  /// resolver configuration when needed.
  Future<void> setPlaybackSource(TwitchPlaybackSource source) async {
    final TwitchPrefsStore? prefs = _prefs;
    if (prefs == null) {
      throw const TwitchHubException(TwitchHubCode.notAttached);
    }
    await loadSettings();
    final TwitchPlaybackSource previous = prefs.playbackSource;
    await prefs.setPlaybackSource(source);
    if (previous != prefs.playbackSource) {
      _health = const <EndpointHealthStatus>[];
      _lastPlaybackFailure = null;
      await _reapplyConfig(clearIfEmpty: false);
      _notify();
    }
  }

  /// The opt-in to Twitch's internal API for direct playback (default off).
  /// Saved, then handed to the running worker on its own: nothing else in the
  /// worker's configuration is rebuilt, so the resolvers keep their health. A
  /// worker that is not ready yet picks the saved value up when it configures.
  Future<void> setUseInternalApi(bool value) async {
    final TwitchPrefsStore? prefs = _prefs;
    if (prefs == null) {
      throw const TwitchHubException(TwitchHubCode.notAttached);
    }
    await loadSettings();
    final bool previous = prefs.useInternalApi;
    await prefs.setUseInternalApi(value);
    if (previous == prefs.useInternalApi) return;
    _lastPlaybackFailure = null;
    final TwitchClient? running = client;
    if (running == null) {
      // A worker that is still starting re-applies its configuration when the
      // version moved; a later one starts with the saved value.
      _configVersion++;
    } else if (!await _runStep(
      running,
      _ConfigStep.direct,
      () => _pushDirectPlayback(running),
    )) {
      _configVersion++;
    }
    _notify();
  }

  /// Selects a preferred built-in third-party proxy preset (or empty string
  /// for automatic order), enables Automatic proxy playback, and applies it to
  /// the running worker.
  Future<void> setProxyPreset(String presetId) async {
    final TwitchPrefsStore? prefs = _prefs;
    if (prefs == null) {
      throw const TwitchHubException(TwitchHubCode.notAttached);
    }
    await loadSettings();
    final String previousPreset = prefs.proxyPresetId;
    final TwitchPlaybackSource previousSource = prefs.playbackSource;
    await prefs.setProxyPresetId(presetId);
    await prefs.setPlaybackSource(TwitchPlaybackSource.automatic);
    if (previousPreset != prefs.proxyPresetId ||
        previousSource != prefs.playbackSource) {
      _health = const <EndpointHealthStatus>[];
      _lastPlaybackFailure = null;
      await _reapplyConfig(clearIfEmpty: false);
      _notify();
    }
  }

  /// Remembers the last built-in proxy preset that successfully resolved a
  /// live stream, for the next worker: it starts with that preset first.
  ///
  /// It is not a configuration change. The running worker's resolver already
  /// remembers what worked last and tries it first, so nothing is pushed to it:
  /// pushing the new order would rebuild the resolver in the middle of playback
  /// and reset every circuit breaker and counter it had learned.
  Future<void> recordWorkingProxyPreset(String? presetId) async {
    final TwitchPrefsStore? prefs = _prefs;
    if (prefs == null || presetId == null || presetId.isEmpty) return;
    final TwitchProxyPreset? preset = twitchProxyPresetById(presetId);
    if (preset == null) return;
    await loadSettings();
    if (prefs.lastWorkingProxyPresetId == preset.id) return;
    await prefs.setLastWorkingProxyPresetId(preset.id);
    _notify();
  }

  /// Saves (adds or replaces) an endpoint profile and applies it. Throws when
  /// the secure storage refuses it.
  Future<void> saveEndpointProfile(TwitchEndpointProfile profile) async {
    final TwitchEndpointStore? store = _endpoints;
    if (store == null) {
      throw const TwitchHubException(TwitchHubCode.notAttached);
    }
    await store.upsert(profile);
    await _reapplyConfig(
      clearIfEmpty: playbackSource == TwitchPlaybackSource.customEndpoint,
    );
  }

  Future<void> removeEndpointProfile(String id) async {
    final TwitchEndpointStore? store = _endpoints;
    if (store == null) {
      throw const TwitchHubException(TwitchHubCode.notAttached);
    }
    await store.remove(id);
    await _reapplyConfig(
      clearIfEmpty: playbackSource == TwitchPlaybackSource.customEndpoint,
    );
  }

  /// Saves the routing policy and applies it.
  Future<void> savePolicy(TwitchEndpointPolicy policy) async {
    final TwitchPrefsStore? prefs = _prefs;
    if (prefs == null) {
      throw const TwitchHubException(TwitchHubCode.notAttached);
    }
    await prefs.setPolicy(policy);
    await _reapplyConfig();
  }

  /// Saves the request filter and applies it.
  Future<void> saveFilter(TwitchFilterSettings filter) async {
    final TwitchPrefsStore? prefs = _prefs;
    if (prefs == null) {
      throw const TwitchHubException(TwitchHubCode.notAttached);
    }
    await prefs.setFilter(filter);
    await _reapplyConfig();
  }

  /// Asks the core for the health of every profile; [probe] makes it call the
  /// profiles' health addresses now. Starts the worker when needed.
  Future<EndpointHealthReport> checkHealth({bool probe = true}) async {
    final TwitchClient client = await ensureReady();
    final EndpointHealthReport report = await client.checkEndpoints(
      probe: probe,
    );
    _health = report.endpoints;
    _notify();
    return report;
  }

  /// The request filter's counters. Starts the worker when needed.
  Future<RequestFilterStats> filterStats() async {
    final TwitchClient client = await ensureReady();
    return client.filterStats();
  }

  /// Shuts the worker down and starts a fresh one: the recovery after a crash
  /// and the way to pick up a changed event transport. Does nothing the gate,
  /// the switch or the Client ID forbids.
  Future<void> restart() async {
    if (!_gate()) return;
    await _teardown();
    try {
      await ensureReady();
    } on TwitchHubException {
      // [status] and [errorCode] carry the reason.
    }
  }

  Future<void> _teardown() async {
    _login?.cancel();
    final Future<TwitchClient>? starting = _starting;
    if (starting != null) {
      try {
        await starting;
      } on Object {
        // The start's own failure is already recorded.
      }
    }
    final TwitchClient? client = _detachClient();
    _runtime = TwitchHubStatus.idle;
    _errorCode = null;
    _configErrors.clear();
    _resolversStale = false;
    _restartNeeded = false;
    _health = const <EndpointHealthStatus>[];
    _notify();
    if (client != null) {
      try {
        await client.dispose();
      } on Object {
        // Bounded by the client; its flags report a stuck teardown.
      }
    }
  }

  @override
  void dispose() {
    _disposed = true;
    _login?.dispose();
    unawaited(_events?.cancel());
    unawaited(_healthEvents?.cancel());
    final TwitchClient? current = _client;
    _client = null;
    if (current != null) {
      unawaited(current.dispose().catchError((Object _) {}));
    }
    _prefs?.removeListener(_notify);
    _endpoints?.removeListener(_notify);
    super.dispose();
  }
}
