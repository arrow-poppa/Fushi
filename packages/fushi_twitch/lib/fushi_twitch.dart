/// Lazy native Twitch client. No plugin or widget dependency.
///
/// All state (tokens, PKCE verifier, chat queues, resolver circuit breakers)
/// lives in the Rust core. Dart keeps one opaque credential record in the
/// [TwitchVault], thin typed models and the chat poll timer.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';

import 'package:ffi/ffi.dart';

part 'src/models.dart';
part 'src/bridge.dart';

final class TwitchClient {
  TwitchClient({
    required TwitchVault vault,
    required this.clientId,
    String? libraryPath,
    this.allowLocalOverrides = false,
    this.oauthBaseUrl,
    this.helixBaseUrl,
    this.eventsubUrl,
    this.directPlaybackEnabled = false,
    this.options = const {},
    this.closeGrace = const Duration(seconds: 5),
  }) : _vault = vault,
       _libraryPath = libraryPath;

  /// Scopes needed for chat read/write and the followed-streams list.
  static const defaultScopes = [
    'user:read:chat',
    'user:write:chat',
    'user:read:follows',
  ];

  final TwitchVault _vault;
  final String clientId;
  final bool allowLocalOverrides;
  final String? oauthBaseUrl, helixBaseUrl, eventsubUrl;

  /// Off by default. Direct Twitch playback needs written authorization from
  /// Twitch; without it `resolve(resolver: 'direct')` reports
  /// `authorization_required`.
  final bool directPlaybackEnabled;

  /// Extra native settings (`connectTimeoutMs`, `maxRetries`, `queueCapacity`,
  /// `batchWindowMs`, ...), validated by the core.
  final Map<String, Object?> options;

  /// How long [dispose] waits, separately, for the last running command and
  /// for the native worker to confirm that `ftw_close` returned and exit. A
  /// worker that stays busy past it is reported through [closeTimedOut] and
  /// [bridgeState] (`closing`): the handle is then released as soon as the
  /// worker gets to close it, never from another isolate while it lives.
  final Duration closeGrace;

  final String? _libraryPath;

  /// One bridge serves one native handle. After a failed start or a crash the
  /// next [initialize] begins with a new bridge (new worker, new handle).
  late _Bridge _bridge = _newBridge();
  _Bridge _newBridge() =>
      _Bridge(_libraryPath, closeGrace: closeGrace, onCrash: _onBridgeCrashed);

  /// Most retired bridges that may still be running or reclaiming at once.
  /// Every one of them can own a native runtime and an isolate until its
  /// teardown settles, so the number is capped: at the cap [initialize] fails
  /// closed with `busy` instead of letting hung teardowns pile up.
  static const int maxInFlightRetired = 16;

  // Retired bridges are tracked only while they are still in flight (their
  // worker has not terminated). A settled one is folded, in O(1), into the
  // sticky counters below, so the diagnostics stay honest for the lifetime of
  // the client without keeping every bridge it ever had.
  final _inFlightRetired = <_Bridge>[];
  bool _everTimedOut = false;
  int _crashCount = 0;
  int _reclaimedCrashCount = 0;
  int _unreclaimedCrashCount = 0;
  bool _anyUnconfirmedTeardown = false;
  int _overflowedRetiredCount = 0;

  // Test-only one-shot switches, applied to the next bridge that is started.
  bool _debugPauseNextWorker = false;
  bool _debugFailNextSpawn = false;

  final _events = StreamController<TwitchEvent>.broadcast();
  final _batches = StreamController<ChatBatchEvent>.broadcast();
  final _sessions = StreamController<ChatSessionEvent>.broadcast();
  final _health = StreamController<EndpointHealthEvent>.broadcast();
  final _resyncs = StreamController<ChatResyncEvent>.broadcast();
  Stream<TwitchEvent> get events => _events.stream;
  Stream<TwitchEvent> watch(String operation) =>
      events.where((e) => e.operation == operation);

  /// Chat batches for the active session, in arrival order.
  Stream<ChatBatchEvent> get chatBatches => _batches.stream;
  Stream<ChatSessionEvent> get chatSessions => _sessions.stream;

  /// Out-of-band "retained events were lost" signals for the active session.
  /// EventSub does not replay: drop optimistic moderation state for the
  /// channel, refresh channel and stream metadata from Helix and show a
  /// non-destructive gap marker. See `docs/twitch-ffi-safety.md`.
  Stream<ChatResyncEvent> get chatResyncs => _resyncs.stream;

  /// Periodic endpoint health results while the Twitch provider is active.
  Stream<EndpointHealthEvent> get endpointHealth => _health.stream;

  TwitchAuthState _auth = const TwitchAuthState();
  TwitchAuthState get auth => _auth;
  bool get authenticated => _auth.authenticated;
  ChatSession? _chatSession;
  ChatSession? get chatSession => _chatSession;
  ChatSessionMetrics? _lastMetrics;

  /// Metrics from the most recent poll; see [chatMetrics] for a fresh read.
  ChatSessionMetrics? get lastMetrics => _lastMetrics;

  /// Batches and session events dropped because they belonged to a session
  /// that is no longer the active one.
  int get staleEventsDropped => _staleDropped;
  int _staleDropped = 0;

  // ------------------------------------------------------------- diagnostics

  /// Lifecycle of the bridge to the current native handle.
  BridgeLifecycleState get bridgeState => _bridge.state;

  /// True once a close gave up waiting for the worker. Sticky, and never a
  /// claim that the handle was released.
  bool get closeTimedOut =>
      _everTimedOut ||
      _bridge.closeTimedOut ||
      _inFlightRetired.any((bridge) => bridge.closeTimedOut);

  /// True once a worker isolate died without closing its handle. Sticky for
  /// the lifetime of this client, also after a clean recovery.
  bool get workerCrashed => crashCount > 0;

  /// Number of worker isolates that died without closing their handle: the
  /// settled ones (folded) plus the retired ones still being reclaimed plus the
  /// current bridge. A bridge is in exactly one of those places, so nothing is
  /// counted twice.
  int get crashCount =>
      _crashCount +
      _inFlightRetired.where((bridge) => bridge.workerCrashed).length +
      (_bridge.workerCrashed && !_inFlightRetired.contains(_bridge) ? 1 : 0);

  /// How many of the [crashCount] crashed workers had their native handle
  /// reclaimed after the isolate exited.
  int get reclaimedCrashCount =>
      _reclaimedCrashCount +
      [
        _bridge,
        ..._inFlightRetired,
      ].where((bridge) => bridge.workerCrashed && bridge.crashReclaimed).length;

  /// Retired bridges whose worker has not terminated yet (a hung close, or a
  /// crash whose handle is still being reclaimed). Never more than
  /// [maxInFlightRetired].
  int get pendingRetiredBridges => _inFlightRetired.length;

  /// Retired bridges that had to be given up on because the in-flight list was
  /// full. Always `0` unless teardowns hang. Those are counted conservatively:
  /// unconfirmed, and (when they crashed) not reclaimed.
  int get overflowedRetiredBridges => _overflowedRetiredCount;

  /// True when at least one worker crashed and the native handle of EVERY
  /// crashed worker was reclaimed after its isolate exited (the bridge closes
  /// it by token from a throw-away isolate). It does not make
  /// [teardownConfirmed] true: no worker confirmed that close, and the
  /// reclamation is reported separately so a crash is never masked. `false`
  /// when nothing crashed, and `false` when a handle could not be reclaimed.
  bool get crashReclaimed {
    if (crashCount == 0 || _unreclaimedCrashCount != 0) return false;
    return [_bridge, ..._inFlightRetired]
        .where((bridge) => bridge.workerCrashed)
        .every((bridge) => bridge.crashReclaimed);
  }

  /// True only when every native handle this client opened was confirmed
  /// closed by its worker (`ftw_close` returned) and that worker exited. A
  /// timeout or a crash never turns this on, not even after the reaper
  /// reclaimed the handle, and a bridge that was given up on stays unconfirmed.
  bool get teardownConfirmed =>
      !_anyUnconfirmedTeardown &&
      _inFlightRetired.every((bridge) => bridge.teardownConfirmed) &&
      _bridge.teardownConfirmed;

  /// Completes when the current worker isolate is gone.
  Future<void> get whenWorkerTerminated => _bridge.whenWorkerTerminated;

  /// Completes with `true` when the current worker confirmed `ftw_close`
  /// before it exited, `false` when it died or exited without that proof.
  Future<bool> get workerExitedCleanly => _bridge.workerExitedCleanly;

  /// Id of the open native worker, `0` while there is none. A recovery after a
  /// crash always gets a new one.
  int get workerId => _bridge._id;

  /// Test-only: forcefully terminates the worker isolate without calling
  /// close(), while it is starting or open. The native handle stays allocated
  /// until the reaper reclaims it (see [crashReclaimed]), as after a real
  /// crash; this completes after that.
  Future<void> debugTerminateWorkerForTest() =>
      _bridge.debugTerminateWorkerForTest();

  /// Test-only: the worker of the next [initialize] is spawned paused, so it
  /// sits at its first instruction until it is killed (the "pre-hello crash").
  void debugPauseNextWorkerBeforeHelloForTest() => _debugPauseNextWorker = true;

  /// Test-only: the next [initialize] behaves as if `Isolate.spawn` threw after
  /// the native handle was opened.
  void debugFailNextSpawnForTest() => _debugFailNextSpawn = true;

  /// Test-only: completes once a worker isolate of an [initialize] that is
  /// running now exists (possibly paused). The bridge it belongs to can still
  /// be created by that [initialize], so this waits for one that is starting.
  Future<void> debugWaitForWorkerSpawnedForTest({
    Duration timeout = const Duration(seconds: 30),
  }) async {
    final clock = Stopwatch()..start();
    while (clock.elapsed < timeout) {
      final bridge = _bridge;
      if (bridge.state == BridgeLifecycleState.starting) {
        await bridge.debugWaitForWorkerSpawned();
        if (identical(bridge, _bridge)) return;
      }
      await Future<void>.delayed(const Duration(milliseconds: 2));
    }
    throw StateError('no worker was spawned within $timeout');
  }

  /// Test-only: closes the current bridge right now, bypassing the command
  /// queue, so a test can race a close against a running [initialize]. Reports
  /// the final diagnostics of THAT bridge once its close returned.
  Future<({bool teardownConfirmed, bool closeTimedOut, bool terminated})>
  debugCloseBridgeForTest() async {
    final bridge = _bridge;
    await bridge.close();
    return (
      teardownConfirmed: bridge.teardownConfirmed,
      closeTimedOut: bridge.closeTimedOut,
      terminated: bridge.isTerminated,
    );
  }

  void _emit(TwitchEvent event) {
    if (!_events.isClosed) _events.add(event);
  }

  /// Takes [old] out of service. A bridge whose worker already terminated is
  /// folded into the sticky counters right away; one that is still running or
  /// reclaiming is tracked (boundedly) until it terminates, then folded.
  void _retire(_Bridge old) {
    if (old.state == BridgeLifecycleState.idle) return;
    _everTimedOut = _everTimedOut || old.closeTimedOut;
    if (old.isTerminated) {
      _foldSettled(old);
      return;
    }
    if (_inFlightRetired.length >= maxInFlightRetired) {
      // Only reachable when teardowns hang: [initialize] refuses to start a new
      // bridge at the cap. Give up on the oldest, and never claim anything
      // good about it.
      _foldOverflowed(_inFlightRetired.removeAt(0));
    }
    _inFlightRetired.add(old);
    unawaited(
      old.whenWorkerTerminated.whenComplete(() {
        // Already folded (and removed) when it was given up on.
        if (_inFlightRetired.remove(old)) _foldSettled(old);
      }),
    );
  }

  /// Records what a settled bridge proved, once, in O(1).
  void _foldSettled(_Bridge old) {
    _everTimedOut = _everTimedOut || old.closeTimedOut;
    if (old.workerCrashed) {
      _crashCount++;
      if (old.crashReclaimed) {
        _reclaimedCrashCount++;
      } else {
        _unreclaimedCrashCount++;
      }
    }
    if (!old.teardownConfirmed) _anyUnconfirmedTeardown = true;
  }

  /// A bridge that never settled but had to leave the in-flight list.
  void _foldOverflowed(_Bridge old) {
    _overflowedRetiredCount++;
    _everTimedOut = _everTimedOut || old.closeTimedOut;
    _anyUnconfirmedTeardown = true;
    if (old.workerCrashed) {
      _crashCount++;
      _unreclaimedCrashCount++;
    }
  }

  void _replaceBridge() {
    _retire(_bridge);
    _bridge = _newBridge();
  }

  /// The worker died under an open bridge. Everything that depended on the
  /// native handle is dropped; the public streams stay open so listeners can
  /// follow a recovery through [initialize].
  void _onBridgeCrashed(_Bridge bridge) {
    if (!identical(bridge, _bridge)) return;
    _pollTimer?.cancel();
    _pollTimer = null;
    final session = _chatSession;
    _ready = false;
    _restored = false;
    _chatSession = null;
    _emit(const TwitchEvent('worker', loading: false, error: 'worker_crashed'));
    if (session != null && !_sessions.isClosed) {
      _sessions.add(
        ChatSessionEvent.local(
          sessionId: session.sessionId,
          generation: session.generation,
          channel: session.channel,
          state: 'closed',
          detail: 'worker_crashed',
        ),
      );
    }
  }

  bool _ready = false, _closing = false, _restored = false;
  Future<void> _tail = Future.value();
  Future<void> _authTail = Future.value();
  int _queued = 0;
  Future<void>? _disposed;

  // The credential record is the only thing the core asks Dart to remember.
  bool _hasPendingAuth = false;
  Object? _pendingAuth;

  // -------------------------------------------------------------- scheduling

  /// Serializes commands: the native worker has one command lane, credential
  /// writes must not interleave, and a login must not race a logout.
  Future<T> _schedule<T>(
    String op,
    Future<T> Function() body, {
    bool read = false,
  }) {
    if (_closing) return Future.error(const TwitchException('closed'));
    if (_queued >= 32) return Future.error(const TwitchException('busy'));
    _queued++;
    final generation = _bridge._generation;
    final result = Completer<T>();
    _tail = _tail.then((_) async {
      String? error;
      _emit(TwitchEvent(op, loading: true));
      try {
        if (!_ready && op != 'initialize') {
          throw const TwitchException('not_ready');
        }
        if (read && generation != _bridge._generation) {
          throw const TwitchException('cancelled');
        }
        final value = await body();
        if (read && generation != _bridge._generation) {
          throw const TwitchException('cancelled');
        }
        result.complete(value);
      } catch (e, st) {
        error = e is TwitchException ? e.code : 'malformed';
        result.completeError(
          e is TwitchException ? e : TwitchException(error),
          st,
        );
      } finally {
        _queued--;
        _emit(TwitchEvent(op, loading: false, error: error));
      }
    });
    return result.future;
  }

  /// Runs one native command and returns its `data`. A credential echo (`auth`)
  /// on the envelope is persisted on success and on error alike: refresh tokens
  /// rotate, so a failed call may still have changed them.
  Future<Object?> _call(
    String op, [
    Map<String, Object?> fields = const {},
    bool strictAuth = false,
  ]) async {
    final envelope = await _bridge.invoke({
      'op': op,
      ...fields,
      'generation': _bridge._generation,
    });
    if (envelope.containsKey('auth')) {
      _noteAuth(envelope['auth']);
      try {
        await _persist(envelope['auth']);
      } on TwitchException {
        if (strictAuth && envelope['error'] == null) rethrow;
      }
    } else if (_hasPendingAuth) {
      try {
        await _persist(_pendingAuth);
      } on TwitchException {
        // Retried again on the next envelope and at dispose.
      }
    }
    if (envelope['error'] != null) {
      throw TwitchException.fromEnvelope(envelope);
    }
    return envelope['data'];
  }

  void _noteAuth(Object? record) {
    if (record is Map) {
      final data = _asJson(record);
      _auth = TwitchAuthState(
        authenticated: true,
        userId: _s(data['userId']),
        login: _s(data['login']),
        scopes: _strings(data['scopes']),
        expiresAt: _epoch(data['expiresAtMs']),
        validated: _auth.validated,
      );
    } else {
      _auth = const TwitchAuthState();
    }
  }

  Future<void> _persist(Object? auth) {
    _hasPendingAuth = true;
    _pendingAuth = auth;
    final done = _authTail.then((_) => _flushAuth());
    _authTail = done.catchError((_) {});
    return done;
  }

  Future<void> _flushAuth() async {
    if (!_hasPendingAuth) return;
    final value = _pendingAuth;
    try {
      await _vault.write(value == null ? null : jsonEncode(value));
    } catch (_) {
      _emit(const TwitchEvent('storage', loading: false, error: 'storage'));
      throw const TwitchException('storage');
    }
    if (identical(value, _pendingAuth)) {
      _hasPendingAuth = false;
      _pendingAuth = null;
    }
  }

  Future<T> _read<T>(
    String op,
    Map<String, Object?> fields,
    T Function(_Json) decode,
  ) => _schedule(
    op,
    () async => decode(_asJson(await _call(op, fields))),
    read: true,
  );

  TwitchPage<T> _page<T>(_Json data, T Function(_Json) decode) => TwitchPage(
    List.unmodifiable(_rows(data['items']).map(decode)),
    _so(data['cursor']),
  );

  // --------------------------------------------------------------- lifecycle

  /// Starts the native worker, configures it and restores the saved session.
  /// Safe to call again after a failure.
  Future<void> initialize() => _schedule('initialize', () async {
    if (_ready) return;
    // Every retired bridge may still own a native runtime and an isolate until
    // its teardown settles: at the cap, fail closed rather than add another.
    if (_inFlightRetired.length >= maxInFlightRetired) {
      throw const TwitchException('busy');
    }
    // After a crash (or any earlier use) this is a new worker and a new handle.
    if (_bridge.state != BridgeLifecycleState.idle) {
      await _bridge.close();
      _replaceBridge();
      if (_inFlightRetired.length >= maxInFlightRetired) {
        throw const TwitchException('busy');
      }
    }
    try {
      _bridge.debugPauseBeforeHello = _debugPauseNextWorker;
      _bridge.debugFailSpawn = _debugFailNextSpawn;
      _debugPauseNextWorker = false;
      _debugFailNextSpawn = false;
      await _bridge.start();
      await _call('configure', {
        ...options,
        'clientId': clientId,
        'allowLocalOverrides': allowLocalOverrides,
        'directPlaybackEnabled': directPlaybackEnabled,
        if (oauthBaseUrl != null) 'oauthBaseUrl': oauthBaseUrl,
        if (helixBaseUrl != null) 'helixBaseUrl': helixBaseUrl,
        if (eventsubUrl != null) 'eventsubUrl': eventsubUrl,
      });
      Object? record;
      try {
        final saved = await _vault.read();
        if (saved != null) {
          try {
            record = jsonDecode(saved);
          } catch (_) {
            record = null;
          }
        }
      } catch (_) {
        throw const TwitchException('storage');
      }
      final restored = TwitchAuthState.fromJson(
        _asJson(await _call('restore', {'record': record}, true)),
      );
      _auth = restored;
      _ready = true;
      _restored = true;
    } catch (_) {
      await _bridge.close();
      _replaceBridge();
      rethrow;
    }
  });

  /// Interrupts the running read and marks every queued read as stale.
  void cancel() => _bridge.cancel();

  /// Idempotent and bounded: concurrent and repeated calls share one teardown,
  /// and it returns within about twice [closeGrace] even when a native command
  /// is stuck. Check [closeTimedOut] and [teardownConfirmed] for what actually
  /// happened to the native handle.
  Future<void> dispose() => _disposed ??= _close();
  Future<void> _close() async {
    _closing = true;
    cancel();
    _pollTimer?.cancel();
    _pollTimer = null;
    // A command that ignores cancellation keeps the worker busy: stop waiting
    // for it after the grace instead of hanging the caller.
    var drained = true;
    await _tail.timeout(
      closeGrace,
      onTimeout: () {
        drained = false;
      },
    );
    if (drained && _restored && _bridge.started) {
      // The core may have rotated credentials after its last reply (a refresh
      // that finished in the background): ask for the final state.
      try {
        final envelope = await _bridge
            .invoke({'op': 'auth_snapshot'})
            .timeout(closeGrace);
        if (envelope.containsKey('auth')) await _persist(envelope['auth']);
      } catch (_) {}
    }
    if (_hasPendingAuth) {
      try {
        await _persist(_pendingAuth);
      } catch (_) {}
    }
    await _bridge.close();
    if (_bridge.closeTimedOut) {
      _emit(
        const TwitchEvent('worker', loading: false, error: 'close_timeout'),
      );
    }
    // Earlier crashed workers may still be waiting for their handle to be
    // reclaimed; give them the same bounded chance to finish.
    await Future.wait([
      for (final old in List.of(_inFlightRetired))
        if (old.workerCrashed)
          old.whenWorkerTerminated.timeout(closeGrace, onTimeout: () {}),
    ]);
    await _authTail;
    _chatSession = null;
    await _events.close();
    await _batches.close();
    await _sessions.close();
    await _health.close();
    await _resyncs.close();
  }

  // -------------------------------------------------------------------- auth

  /// Device-code login: show [DeviceAuthChallenge.userCode] and the
  /// verification uri, then call [pollDeviceLogin] every
  /// [DeviceAuthChallenge.interval].
  Future<DeviceAuthChallenge> startDeviceLogin({List<String>? scopes}) =>
      _schedule(
        'oauth_device_start',
        () async => DeviceAuthChallenge.fromJson(
          _asJson(
            await _call('oauth_device_start', {
              'scopes': scopes ?? defaultScopes,
            }),
          ),
        ),
      );

  Future<DeviceAuthPoll> pollDeviceLogin() =>
      _schedule('oauth_device_poll', () async {
        final result = DeviceAuthPoll.fromJson(
          _asJson(await _call('oauth_device_poll', const {}, true)),
        );
        final status = result.auth;
        if (status != null) _auth = status;
        return result;
      });

  /// Authorization-code + PKCE login for apps that can receive a redirect.
  Future<PkceChallenge> beginPkceLogin({
    required String redirectUri,
    List<String>? scopes,
    bool forceVerify = false,
  }) => _schedule(
    'oauth_pkce_begin',
    () async => PkceChallenge.fromJson(
      _asJson(
        await _call('oauth_pkce_begin', {
          'redirectUri': redirectUri,
          'scopes': scopes ?? defaultScopes,
          'forceVerify': forceVerify,
        }),
      ),
    ),
  );

  Future<TwitchAuthState> completePkceLogin({
    required String code,
    required String state,
  }) => _schedule('oauth_pkce_exchange', () async {
    final status = TwitchAuthState.fromJson(
      _asJson(
        await _call('oauth_pkce_exchange', {
          'code': code,
          'state': state,
        }, true),
      ),
    );
    _auth = status;
    return status;
  });

  Future<TwitchAuthState> validateSession() =>
      _schedule('oauth_validate', () async {
        final status = TwitchAuthState.fromJson(
          _asJson(await _call('oauth_validate')),
        );
        _auth = status;
        return status;
      });

  Future<TwitchAuthState> refreshSession() =>
      _schedule('oauth_refresh', () async {
        final status = TwitchAuthState.fromJson(
          _asJson(await _call('oauth_refresh')),
        );
        _auth = status;
        return status;
      });

  Future<void> logout() {
    cancel();
    return _schedule('logout', () async {
      if (_chatSession != null) {
        try {
          await _call('chat_leave');
          _drain();
        } catch (_) {}
        _chatSession = null;
      }
      try {
        await _call('logout');
      } finally {
        _auth = const TwitchAuthState();
        await _persist(null);
      }
    });
  }

  // ------------------------------------------------------------------- helix

  Future<TwitchUser> currentUser() =>
      _read('current_user', const {}, TwitchUser.fromJson);

  Future<List<TwitchUser>> users({
    List<String> ids = const [],
    List<String> logins = const [],
  }) => _read('users', {
    'ids': ids,
    'logins': logins,
  }, (d) => List.unmodifiable(_rows(d['items']).map(TwitchUser.fromJson)));

  Future<TwitchPage<TwitchStream>> followedStreams({
    int first = 20,
    String? cursor,
  }) => _read('followed_streams', {
    'first': first,
    if (cursor != null) 'cursor': cursor,
  }, (d) => _page(d, TwitchStream.fromJson));

  Future<TwitchPage<TwitchStream>> streams({
    int first = 20,
    String? cursor,
    List<String> languages = const [],
    List<String> gameIds = const [],
    List<String> userIds = const [],
    List<String> userLogins = const [],
  }) => _read('streams', {
    'first': first,
    if (cursor != null) 'cursor': cursor,
    'languages': languages,
    'gameIds': gameIds,
    'userIds': userIds,
    'userLogins': userLogins,
  }, (d) => _page(d, TwitchStream.fromJson));

  Future<TwitchPage<TwitchCategory>> topCategories({
    int first = 20,
    String? cursor,
  }) => _read('top_categories', {
    'first': first,
    if (cursor != null) 'cursor': cursor,
  }, (d) => _page(d, TwitchCategory.fromJson));

  Future<TwitchPage<TwitchSearchChannel>> searchChannels(
    String query, {
    int first = 20,
    String? cursor,
    bool liveOnly = false,
  }) => _read('search_channels', {
    'query': query,
    'first': first,
    if (cursor != null) 'cursor': cursor,
    'liveOnly': liveOnly,
  }, (d) => _page(d, TwitchSearchChannel.fromJson));

  Future<TwitchPage<TwitchCategory>> searchCategories(
    String query, {
    int first = 20,
    String? cursor,
  }) => _read('search_categories', {
    'query': query,
    'first': first,
    if (cursor != null) 'cursor': cursor,
  }, (d) => _page(d, TwitchCategory.fromJson));

  Future<TwitchChannelProfile> channelProfile({
    String? login,
    String? id,
    bool includeFollow = false,
  }) => _read('channel_profile', {
    if (login != null) 'login': login,
    if (id != null) 'id': id,
    'includeFollow': includeFollow,
  }, TwitchChannelProfile.fromJson);

  Future<FollowRelation> followStatus(String broadcasterId) => _read(
    'follow_status',
    {'broadcasterId': broadcasterId},
    FollowRelation.fromJson,
  );

  /// Twitch removed the public follow endpoint in 2023; this always fails with
  /// `unsupported_by_helix_api`. Use [followStatus] to read the relationship.
  Future<void> follow(String broadcasterId) => _schedule('follow', () async {
    await _call('follow', {'broadcasterId': broadcasterId});
  });

  Future<void> unfollow(String broadcasterId) =>
      _schedule('unfollow', () async {
        await _call('unfollow', {'broadcasterId': broadcasterId});
      });

  Future<TwitchPage<TwitchVod>> videos({
    List<String> ids = const [],
    String? userId,
    String? gameId,
    int first = 20,
    String? cursor,
    String? type,
    String? sort,
    String? period,
    String? language,
  }) => _read('videos', {
    'ids': ids,
    if (userId != null) 'userId': userId,
    if (gameId != null) 'gameId': gameId,
    'first': first,
    if (cursor != null) 'cursor': cursor,
    if (type != null) 'type': type,
    if (sort != null) 'sort': sort,
    if (period != null) 'period': period,
    if (language != null) 'language': language,
  }, (d) => _page(d, TwitchVod.fromJson));

  Future<TwitchPage<TwitchClip>> clips({
    List<String> ids = const [],
    String? broadcasterId,
    String? gameId,
    int first = 20,
    String? cursor,
    DateTime? startedAt,
    DateTime? endedAt,
  }) => _read('clips', {
    'ids': ids,
    if (broadcasterId != null) 'broadcasterId': broadcasterId,
    if (gameId != null) 'gameId': gameId,
    'first': first,
    if (cursor != null) 'cursor': cursor,
    if (startedAt != null) 'startedAt': startedAt.toUtc().toIso8601String(),
    if (endedAt != null) 'endedAt': endedAt.toUtc().toIso8601String(),
  }, (d) => _page(d, TwitchClip.fromJson));

  Future<SendChatResult> sendChatMessage({
    required String broadcasterId,
    required String message,
    String? replyParentMessageId,
  }) => _schedule(
    'send_chat_message',
    () async => SendChatResult.fromJson(
      _asJson(
        await _call('send_chat_message', {
          'broadcasterId': broadcasterId,
          'message': message,
          if (replyParentMessageId != null)
            'replyParentMessageId': replyParentMessageId,
        }),
      ),
    ),
  );

  // --------------------------------------------------------------- playlists

  Future<HlsPlaylistInfo> parsePlaylist(String text, {String? baseUrl}) =>
      _schedule(
        'hls_parse',
        () async => HlsPlaylistInfo.fromJson(
          _asJson(
            await _call('hls_parse', {
              'text': text,
              if (baseUrl != null) 'baseUrl': baseUrl,
            }),
          ),
        ),
      );

  /// Fetches and validates a playlist through the native request filter.
  Future<HlsPlaylistInfo> fetchPlaylist(String url) =>
      _read('hls_fetch', {'url': url}, HlsPlaylistInfo.fromJson);

  // --------------------------------------------------------------- resolvers

  /// Replaces the supplied sections (`fixtures`, `endpoints` with `policy`).
  Future<ResolverSummary> configureResolvers({
    List<ResolverFixture>? fixtures,
    List<ResolverEndpointProfile>? endpoints,
    ResolverPolicy policy = const ResolverPolicy(),
  }) => _schedule(
    'resolver_configure',
    () async => ResolverSummary.fromJson(
      _asJson(
        await _call('resolver_configure', {
          if (fixtures != null)
            'fixtures': [for (final f in fixtures) f.toJson()],
          if (endpoints != null) ...{
            'endpoints': [for (final e in endpoints) e.toJson()],
            'policy': policy.toJson(),
          },
        }),
      ),
    ),
  );

  /// Resolves a playable source. [resolver] is `auto`, `fixture`, `custom` or
  /// `direct`. Exactly one of [channel], [videoId] or [clipId] is required.
  Future<ResolvedPlaybackSource> resolve({
    String? channel,
    String? videoId,
    String? clipId,
    String resolver = 'auto',
    String? quality,
    bool audioOnly = false,
  }) => _read('resolve', {
    if (channel != null) 'channel': channel,
    if (videoId != null) 'videoId': videoId,
    if (clipId != null) 'clipId': clipId,
    'resolver': resolver,
    if (quality != null) 'quality': quality,
    'audioOnly': audioOnly,
  }, ResolvedPlaybackSource.fromJson);

  /// Tells the core whether the Twitch provider is in use. While inactive the
  /// core performs no endpoint health checks at all.
  Future<ResolverSummary> setProviderActive(bool active) =>
      _schedule('provider_active', () async {
        final summary = ResolverSummary.fromJson(
          _asJson(await _call('provider_active', {'active': active})),
        );
        if (active) _startPolling();
        return summary;
      });

  Future<EndpointHealthReport> checkEndpoints({bool probe = false}) =>
      _read('endpoint_health', {'check': probe}, EndpointHealthReport.fromJson);

  Future<ResolverSummary> selectEndpoint(String? profileId) => _schedule(
    'endpoint_select',
    () async => ResolverSummary.fromJson(
      _asJson(
        await _call('endpoint_select', {
          if (profileId != null) 'profile': profileId,
        }),
      ),
    ),
  );

  // ---------------------------------------------------------- request filter

  Future<RequestFilterStats> configureFilter(RequestFilterConfig config) =>
      _schedule(
        'filter_configure',
        () async => RequestFilterStats.fromJson(
          _asJson(await _call('filter_configure', config.toJson())),
        ),
      );

  Future<FilterDecision> checkFilter(String url) => _schedule(
    'filter_check',
    () async => FilterDecision.fromJson(
      _asJson(await _call('filter_check', {'url': url})),
    ),
  );

  Future<RequestFilterStats> filterStats() => _schedule(
    'filter_stats',
    () async =>
        RequestFilterStats.fromJson(_asJson(await _call('filter_stats'))),
  );

  // -------------------------------------------------------------------- chat

  /// Joins [channel]'s chat (leaving the current one first). Events arrive on
  /// [chatBatches] and [chatSessions]. A failed join keeps the current session.
  Future<ChatSession> joinChat(String channel) => _schedule(
    'chat_join',
    () async {
      final previous = _chatSession;
      // Events of the new session may be queued before the reply arrives here;
      // they stay queued until the session id is known.
      _pollPaused = true;
      try {
        final session = ChatSession.fromJson(
          _asJson(await _call('chat_join', {'channel': channel})),
        );
        if (previous != null) {
          _sessions.add(
            ChatSessionEvent.local(
              sessionId: previous.sessionId,
              generation: previous.generation,
              channel: previous.channel,
              state: 'closed',
              detail: 'switched',
            ),
          );
        }
        _chatSession = session;
        return session;
      } finally {
        _pollPaused = false;
        if (_chatSession != null) _startPolling();
      }
    },
  );

  Future<void> leaveChat() => _schedule('chat_leave', () async {
    await _call('chat_leave');
    _drain();
    _chatSession = null;
  });

  Future<ChatSessionMetrics> chatMetrics() => _schedule(
    'chat_metrics',
    () async =>
        ChatSessionMetrics.fromJson(_asJson(await _call('chat_metrics'))),
  );

  /// Injects [count] deterministic synthetic messages (Japanese, emoji, RTL,
  /// links, emotes) into the active session. For load and UI testing only.
  Future<int> injectSyntheticChat(int count) =>
      _schedule('chat_synthetic', () async {
        final data = _asJson(await _call('chat_synthetic', {'count': count}));
        _startPolling();
        return _i(data['injected']);
      });

  /// Runs the native virtual-clock load scenario (no sockets, no session).
  Future<ChatLoadReport> runChatLoadTest({
    required int ratePerSecond,
    Duration duration = const Duration(seconds: 10),
  }) => _schedule(
    'chat_load_test',
    () async => ChatLoadReport.fromJson(
      _asJson(
        await _call('chat_load_test', {
          'rate': ratePerSecond,
          'durationMs': duration.inMilliseconds,
        }),
      ),
    ),
  );

  // ----------------------------------------------------------------- polling

  Timer? _pollTimer;
  bool _pollPaused = false;

  /// One synchronous drain: the poll itself never blocks (the core answers from
  /// memory), so at most one poll is in flight by construction.
  void _startPolling() {
    if (_closing || !_ready || _pollTimer != null) return;
    _pollTimer = Timer(Duration.zero, _pollTick);
  }

  void _pollTick() {
    _pollTimer = null;
    if (_closing || !_ready) return;
    if (_pollPaused) {
      _pollTimer = Timer(const Duration(milliseconds: 5), _pollTick);
      return;
    }
    final out = _bridge.poll(64);
    if (out == null) return;
    _handlePoll(out);
    if (out['active'] != true) return; // restarted by join / provider_active
    final next = _i(out['nextPollMs'], 33).clamp(0, 1000).toInt();
    _pollTimer = Timer(Duration(milliseconds: next), _pollTick);
  }

  void _drain() {
    final out = _bridge.poll(64);
    if (out != null) _handlePoll(out);
  }

  void _handlePoll(_Json out) {
    if (out.containsKey('auth')) {
      _noteAuth(out['auth']);
      unawaited(_persist(out['auth']).catchError((_) {}));
    }
    if (out['metrics'] is Map) {
      _lastMetrics = ChatSessionMetrics.fromJson(_asJson(out['metrics']));
    }
    final active = _chatSession?.sessionId;
    for (final event in _rows(out['events'])) {
      switch (_s(event['type'])) {
        case 'chatBatch':
          if (active != null && _s(event['sessionId']) == active) {
            _batches.add(ChatBatchEvent.fromJson(event));
          } else {
            _staleDropped++;
          }
        case 'session':
          if (active != null && _s(event['sessionId']) == active) {
            final update = ChatSessionEvent.fromJson(event);
            _sessions.add(update);
            // The core ended the session on its own (fatal error, left).
            if (update.state == 'closed') _chatSession = null;
          } else {
            _staleDropped++;
          }
        case 'resyncRequired':
          if (active != null && _s(event['sessionId']) == active) {
            _resyncs.add(ChatResyncEvent.fromJson(event));
          } else {
            _staleDropped++;
          }
        case 'health':
          _health.add(EndpointHealthEvent.fromJson(event));
      }
    }
  }
}
