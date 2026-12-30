/// Lazy native Twitch client. No plugin or widget dependency.
///
/// All state (tokens, PKCE verifier, chat queues, resolver circuit breakers)
/// lives in the Rust core. Dart keeps one opaque credential record in the
/// [TwitchVault] (and, when the user opted into it, their web session in a
/// second one), thin typed models and the chat poll timer.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';

part 'src/models.dart';
part 'src/bridge.dart';
part 'src/ftb1.dart';
part 'src/vault.dart';

/// How chat and health events travel from the native core to Dart. The choice
/// changes the transport only: the events, their order and the models are the
/// same on every lane.
enum TwitchEventTransport {
  /// The coalesced `DartPort` doorbell and the compact binary `FTB1` poll when
  /// the library offers them, the timer-driven JSON poll otherwise (a library
  /// built before ABI v2, or one that cannot attach the doorbell). The default.
  auto,

  /// Requires the `DartPort` + `FTB1` transport. [TwitchClient.initialize]
  /// fails with `abi` against a library that does not provide it, and a frame
  /// that cannot be decoded is reported (and the lane stops) instead of
  /// silently switching to another one.
  dartPortBinary,

  /// The timer-driven JSON poll: the only lane of ABI v1, and the lane [auto]
  /// falls back to. Never uses the binary entry points.
  timerJsonFallback,
}

/// The native Twitch client. It is an `interface class`: the app's tests stand
/// in for it (a held-open start, a refused step) without a native library, but
/// nothing outside this library can subclass it.
interface class TwitchClient {
  TwitchClient({
    required TwitchVault vault,
    required this.clientId,
    TwitchVault? webSessionVault,
    String? libraryPath,
    this.allowLocalOverrides = false,
    this.oauthBaseUrl,
    this.helixBaseUrl,
    this.eventsubUrl,
    this.directPlaybackEnabled = false,
    this.options = const {},
    this.closeGrace = const Duration(seconds: 5),
    this.eventTransport = TwitchEventTransport.auto,
  }) : _vault = vault,
       _webSessionVault = webSessionVault,
       _libraryPath = libraryPath;

  /// Scopes needed for chat read/write, the followed-streams list and the user's
  /// own emotes. A session from before a scope was added stays signed in and only
  /// lacks what the scope is for.
  static const defaultScopes = [
    'user:read:chat',
    'user:write:chat',
    'user:read:follows',
    'user:read:emotes',
  ];

  final TwitchVault _vault;

  /// Where the user's web session is kept; null when this client cannot use one.
  final TwitchVault? _webSessionVault;
  final String clientId;
  final bool allowLocalOverrides;
  final String? oauthBaseUrl, helixBaseUrl, eventsubUrl;

  /// The start-up value of the direct-playback gate (closed unless the host
  /// opens it). While it is closed, `resolve(resolver: 'direct')` and the
  /// direct step of `resolve(resolver: 'auto')` report
  /// `authorization_required` without making any request. A running client
  /// follows the gate through [setDirectPlayback].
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

  /// The lane events travel on. See [TwitchEventTransport]; what is actually
  /// in use is reported by [activeEventTransport].
  final TwitchEventTransport eventTransport;

  final String? _libraryPath;

  /// One bridge serves one native handle. After a failed start or a crash the
  /// next [initialize] begins with a new bridge (new worker, new handle).
  late _Bridge _bridge = _newBridge();
  _Bridge _newBridge() => _Bridge(
    _libraryPath,
    closeGrace: closeGrace,
    onCrash: _onBridgeCrashed,
    transport: eventTransport,
  );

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
  bool _debugHideBinaryLane = false;
  int? _debugAbiOverride;
  bool _debugFailNextAttach = false;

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

  /// The lane events travel on right now: [TwitchEventTransport.dartPortBinary]
  /// or [TwitchEventTransport.timerJsonFallback] once [initialize] succeeded,
  /// [TwitchEventTransport.auto] while no lane has been settled (before the
  /// first [initialize], and after a worker crash until the next one). Decided
  /// per native handle: a recovery negotiates again.
  TwitchEventTransport get activeEventTransport => _activeTransport;

  /// True while events travel on the timer-driven JSON poll, whether it was
  /// requested, the library has no binary lane or the binary lane gave up (see
  /// [binaryDecodeFailures]).
  bool get usingFallbackTransport =>
      _activeTransport == TwitchEventTransport.timerJsonFallback;

  /// ABI version the current native library reported (`1` or `2`), `0` before
  /// the first successful [initialize].
  int get negotiatedAbi => _bridge.abi;

  /// Binary frames that were rejected, for the lifetime of this client. Each
  /// one lost the events it carried: the client reports that as a
  /// [ChatResyncEvent] with `epoch == 0`, re-reads the credentials from the
  /// core, and (unless the binary lane was required) moves to the JSON poll.
  int get binaryDecodeFailures => _binaryDecodeFailures;

  /// Binary frames decoded, doorbell rings acted on and rings ignored because
  /// they arrived after the lane was gone, for the lifetime of this client.
  int get binaryPolls => _binaryPolls;
  int get wakeupsHandled => _wakeupsHandled;
  int get staleWakeupsIgnored => _staleWakeups;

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

  /// Test-only: the library of the next [initialize] reports [abi] from `init`
  /// instead of its own ABI version (`null` clears it). It lets a test play an
  /// older or a newer library, for example `1` or `99`.
  void debugOverrideNegotiatedAbiForTest(int? abi) => _debugAbiOverride = abi;

  /// Test-only: the library of the next [initialize] looks as if it lacked the
  /// ABI v2 entry points (a library built before the binary transport).
  void debugHideBinaryEntryPointsForTest([bool hide = true]) =>
      _debugHideBinaryLane = hide;

  /// Test-only: the library refuses to attach the doorbell on the next
  /// [initialize], as if it had been closed under the client.
  void debugFailNextAttachPortForTest() => _debugFailNextAttach = true;

  /// Test-only: the next binary frame is damaged after it was copied and
  /// released, so the decoder rejects it (a codec bug or a corrupted buffer).
  void debugCorruptNextBinaryPollForTest() =>
      _bridge.debugCorruptNextBinaryPoll = true;

  /// Test-only: delivers a doorbell ring now, as one that was already queued
  /// when the lane went away would arrive. It must be ignored then.
  void debugTriggerWakeupForTest() => _onWakeup();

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
    _deferredWakeup = false;
    _laneHalted = false;
    _activeTransport = TwitchEventTransport.auto;
    final session = _chatSession;
    _ready = false;
    _restored = false;
    _chatSession = null;
    // The next start restores it from its vault.
    _webSession = null;
    _emit(const TwitchEvent('worker', loading: false, error: 'worker_crashed'));
    if (session != null && !_sessions.isClosed) {
      _sessions.add(
        ChatSessionEvent.local(
          sessionId: session.sessionId,
          generation: session.generation,
          channel: session.channel,
          state: 'closed',
          code: 'worker_crashed',
        ),
      );
    }
  }

  bool _ready = false, _closing = false, _restored = false;
  Future<void> _tail = Future.value();
  int _queued = 0;
  Future<void>? _disposed;

  // What the core asks Dart to remember: the account record and, when the user
  // opted into it, the web session.
  late final _VaultSlot _account = _VaultSlot(_vault, _storageFailed);
  late final _VaultSlot? _web = _webSessionVault == null
      ? null
      : _VaultSlot(_webSessionVault, _storageFailed);
  TwitchWebSession? _webSession;

  /// How many times the web session was let go of: a link compares it, so that a
  /// session dropped while it was being linked is never stored.
  int _webDrops = 0;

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
    // Before the error check: a failed command can still have dropped it.
    if (envelope.containsKey('webSessionDropped')) {
      await _forgetWebSession(_s(envelope['webSessionDropped']));
    } else if (_web?.hasPending ?? false) {
      try {
        await _web!.retry();
      } on TwitchException {
        // Retried again on the next envelope and at dispose.
      }
    }
    if (envelope.containsKey('auth')) {
      _noteAuth(envelope['auth']);
      try {
        await _account.store(envelope['auth']);
      } on TwitchException {
        if (strictAuth && envelope['error'] == null) rethrow;
      }
    } else if (_account.hasPending) {
      try {
        await _account.retry();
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
      // As in the core: the web session never outlives the account it was
      // linked for. An account not identified yet says nothing either way.
      final linked = _webSession;
      if (linked != null &&
          _auth.userId.isNotEmpty &&
          _auth.userId != linked.userId) {
        unawaited(_forgetWebSession('account'));
      }
    } else {
      _auth = const TwitchAuthState();
      unawaited(_forgetWebSession('account'));
    }
  }

  void _storageFailed() =>
      _emit(const TwitchEvent('storage', loading: false, error: 'storage'));

  /// Lets go of the web session and deletes its stored copy. A delete the vault
  /// refuses stays pending and is retried, so this never fails its caller.
  Future<void> _forgetWebSession(String why) async {
    _webDrops++;
    final had = _webSession != null;
    _webSession = null;
    if (had) {
      _emit(TwitchEvent('web_session', loading: false, error: why));
    }
    try {
      await _web?.store(null);
    } on TwitchException {
      // Reported as a storage event.
    }
  }

  /// Hands the stored web session back to the core, or deletes it when it can no
  /// longer be the signed-in account's. An offline start keeps the account, so it
  /// keeps this too, and nothing here fails the start.
  Future<void> _restoreWebSession() async {
    final web = _web;
    if (web == null) return;
    final String? saved;
    try {
      // A write still pending, such as a delete the vault refused, comes first.
      await web.retry();
      await web.settled;
      saved = await web.vault.read();
    } on TwitchException {
      return;
    } catch (_) {
      _storageFailed();
      return;
    }
    if (saved == null) return;
    // Signed out: the core holds nothing to report as dropped.
    if (!_auth.authenticated) return _forgetWebSession('account');
    try {
      _webSession = TwitchWebSession.fromJson(
        _asJson(await _call('web_session_restore', {'record': saved})),
      );
    } on TwitchException catch (e) {
      // Anything else leaves the entry for the next start.
      if (e.code == 'account_mismatch') await _forgetWebSession('account');
      if (e.code == 'invalid_request') await _forgetWebSession('unusable');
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
      _bridge.debugHideBinaryLane = _debugHideBinaryLane;
      _bridge.debugAbiOverride = _debugAbiOverride;
      _debugPauseNextWorker = false;
      _debugFailNextSpawn = false;
      _debugHideBinaryLane = false;
      _debugAbiOverride = null;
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
      await _restoreWebSession();
      // That waits for a vault and never throws, so a worker that died
      // meanwhile has not stopped the start yet.
      if (_bridge.state == BridgeLifecycleState.crashed) {
        throw const TwitchException('worker_crashed');
      }
      // Settles the event lane. Everything from here to `_ready` runs in one
      // synchronous step, so no ring of the doorbell can be handled before the
      // client is ready for it.
      _startEventLane();
      _ready = true;
      _restored = true;
    } catch (_) {
      _webSession = null;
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
    _deferredWakeup = false;
    // The doorbell stops here, before anything below can yield: the library is
    // told to forget the port and the port is closed, so no ring can arrive
    // while the client is being torn down.
    _bridge.detachWakeup();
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
        if (envelope.containsKey('webSessionDropped')) {
          await _forgetWebSession(_s(envelope['webSessionDropped']));
        }
        if (envelope.containsKey('auth')) {
          _noteAuth(envelope['auth']);
          await _account.store(envelope['auth']);
        }
      } catch (_) {}
    }
    try {
      await _account.retry();
    } catch (_) {}
    try {
      await _web?.retry();
    } catch (_) {}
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
    await _account.settled;
    await _web?.settled;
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
        // First, because it never throws: a failed account delete must not
        // skip it.
        await _forgetWebSession('account');
        await _account.store(null);
      }
    });
  }

  // ------------------------------------------------------------- web session

  /// The twitch.tv web session direct playback uses, or null when the user has
  /// not switched that on. It says whose it is, never the token.
  TwitchWebSession? get webSession => _webSession;

  /// Checks that [token], the session cookie of a twitch.tv sign-in, belongs to
  /// the signed-in account, then stores it and hands it to the core. Throws
  /// `authorization_required` (not signed in, or direct playback off),
  /// `account_mismatch`, `unauthorized`, `storage`, `unsupported` without a
  /// vault, and what the validation request reports. On any failure nothing is
  /// kept.
  Future<TwitchWebSession> linkWebSession(String token) => _schedule(
    'web_session_link',
    () async {
      final web = _web;
      if (web == null) throw const TwitchException('unsupported');
      final drops = _webDrops;
      final session = TwitchWebSession.fromJson(
        _asJson(await _call('web_session_link', {'token': token})),
      );
      bool stillTheirs() =>
          drops == _webDrops &&
          _auth.authenticated &&
          (_auth.userId.isEmpty || _auth.userId == session.userId);
      if (!stillTheirs()) {
        await _clearCoreWebSession();
        throw const TwitchException('account_mismatch');
      }
      try {
        await web.store({
          'v': 1,
          'token': token,
          'userId': session.userId,
          'login': session.login,
        });
      } on TwitchException {
        await _undoWebLink(web);
        rethrow;
      }
      // The vault takes its time, and neither the account nor the worker waits
      // for it: a background poll can sign out, and the worker can die.
      if (!stillTheirs()) {
        await _undoWebLink(web);
        throw const TwitchException('account_mismatch');
      }
      if (!_ready) {
        await _undoWebLink(web);
        throw const TwitchException('worker_crashed');
      }
      _webSession = session;
      return session;
    },
  );

  /// Switches the web session off. The stored copy is deleted whether or not the
  /// core answers; Twitch is not asked to revoke anything.
  Future<void> removeWebSession() => _schedule('web_session_clear', () async {
    try {
      await _call('web_session_clear');
    } finally {
      _webSession = null;
      await _web?.store(null);
    }
  });

  /// Takes back a link that failed at or after the write to the vault. The
  /// delete replaces a write still pending, so a retry never writes the token.
  Future<void> _undoWebLink(_VaultSlot web) async {
    unawaited(web.store(null).catchError((_) {}));
    await _clearCoreWebSession();
  }

  Future<void> _clearCoreWebSession() async {
    try {
      await _call('web_session_clear');
    } on TwitchException {
      // The stored copy is gone either way.
    }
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

  Future<List<TwitchChannel>> channels(List<String> broadcasterIds) => _read(
    'channels',
    {'broadcasterIds': broadcasterIds},
    (d) => List.unmodifiable(_rows(d['items']).map(TwitchChannel.fromJson)),
  );

  /// The Live tab's "From channels you follow" strip in one native call: the
  /// live followed channels first, then the offline ones, each with its profile,
  /// channel metadata and, when it is offline, the end of its last broadcast.
  /// A failed request is thrown, never shown as an offline channel.
  Future<List<TwitchFollowedCarouselItem>> followedCarousel({int first = 12}) =>
      _read('followed_carousel', {
        'first': first,
      }, (d) => _list(d['items'], TwitchFollowedCarouselItem.fromJson));

  /// One page of the channels the signed-in user follows, newest follow first,
  /// each with its profile when Twitch gives it.
  Future<TwitchPage<TwitchFollowedChannel>> followedChannels({
    int first = 20,
    String? cursor,
  }) => _read('followed_channels', {
    'first': first,
    if (cursor != null) 'cursor': cursor,
  }, (d) => _page(d, TwitchFollowedChannel.fromJson));

  /// The latest archived broadcasts of up to eight channels, newest first, in
  /// one native call that asks Twitch about all of them at once. A channel that
  /// cannot be read is left out; it throws only when none can.
  Future<List<TwitchVod>> recentArchives(
    List<String> userIds, {
    int perChannel = 1,
  }) => _read('recent_archives', {
    'userIds': userIds,
    'perChannel': perChannel,
  }, (d) => _list(d['items'], TwitchVod.fromJson));

  /// Coarse-grained channel page query returning profile, follower total,
  /// follow status, recent videos, featured clips, categories, and schedule in
  /// a single native call.
  Future<TwitchChannelPageData> channelPage({
    String? login,
    String? id,
    bool includeFollow = true,
  }) => _read('channel_page', {
    if (login != null) 'login': login,
    if (id != null) 'id': id,
    'includeFollow': includeFollow,
  }, TwitchChannelPageData.fromJson);

  Future<TwitchPage<TwitchScheduleSegment>> schedule(
    String broadcasterId, {
    int first = 10,
    String? cursor,
  }) => _read('schedule', {
    'broadcasterId': broadcasterId,
    'first': first,
    if (cursor != null) 'cursor': cursor,
  }, (d) => _page(d, TwitchScheduleSegment.fromJson));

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

  /// Videos by id, or of one user or game. With [ids] alone the page size, the
  /// cursor and the filters do not apply, and videos that no longer exist are
  /// left out of the answer; a single missing id throws `not_found`.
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
    bool? isFeatured,
  }) => _read('clips', {
    'ids': ids,
    if (broadcasterId != null) 'broadcasterId': broadcasterId,
    if (gameId != null) 'gameId': gameId,
    'first': first,
    if (cursor != null) 'cursor': cursor,
    if (startedAt != null) 'startedAt': startedAt.toUtc().toIso8601String(),
    if (endedAt != null) 'endedAt': endedAt.toUtc().toIso8601String(),
    if (isFeatured != null) 'isFeatured': isFeatured,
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
  ///
  /// [timeout] ends the native request early, at 500 ms or later. Commands run
  /// one after the other, so a caller that only waits a moment for an optional
  /// playlist passes that moment here: a `Future.timeout` alone would leave a
  /// hanging server in front of every command behind it.
  Future<HlsPlaylistInfo> fetchPlaylist(String url, {Duration? timeout}) =>
      _read('hls_fetch', {
        'url': url,
        if (timeout != null) 'timeoutMs': timeout.inMilliseconds,
      }, HlsPlaylistInfo.fromJson);

  // --------------------------------------------------------------- resolvers

  /// Replaces the supplied sections (`fixtures`, `endpoints` with `policy`).
  /// The `endpoints` list is replaced as a whole: an empty one leaves none, and
  /// so does one the core refuses.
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

  /// Opens or closes the direct-playback gate in the running core and returns
  /// the gate as the core now holds it. Closed, the core makes no request to
  /// Twitch's internal services at all.
  Future<bool> setDirectPlayback(bool enabled) => _schedule(
    'configure',
    () async => _b(
      _asJson(
        await _call('configure', {'directPlaybackEnabled': enabled}),
      )['directPlaybackEnabled'],
    ),
  );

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
              code: 'switched',
            ),
          );
        }
        _chatSession = session;
        return session;
      } finally {
        _pollPaused = false;
        if (_chatSession != null) _startPolling();
        // A doorbell ring that came in while the join was running was held
        // back: answer it now, also when the join failed, or the doorbell
        // would stay disarmed with nobody left to drain it.
        _flushDeferredWakeup();
      }
    },
  );

  /// Leaves the chat. With [only], leaves only if that session is still the
  /// current one when the command runs: a join queued earlier replaces it, and
  /// the new session must not be the one that is left.
  Future<void> leaveChat({ChatSession? only}) =>
      _schedule('chat_leave', () async {
        if (only != null && !identical(_chatSession, only)) return;
        await _call('chat_leave');
        _drain();
        _chatSession = null;
      });

  /// The third-party emotes of a channel's chat. The service being away is an
  /// empty (or the last known) set, not an error, and the core keeps what it
  /// read, so asking again is cheap. Needs no sign-in and sends none.
  Future<ChannelEmotes> channelEmotes(String broadcasterId) => _read(
    'chat_emotes',
    {'broadcasterId': broadcasterId},
    ChannelEmotes.fromJson,
  );

  /// Twitch's own emotes for a channel's chat: the global ones, the channel's, and
  /// with the `user:read:emotes` scope what the account can use there. One of them
  /// failing makes the answer [TwitchEmoteCatalog.partial]; all of them, an error.
  Future<TwitchEmoteCatalog> twitchChatEmotes(String broadcasterId) => _read(
    'twitch_chat_emotes',
    {'broadcasterId': broadcasterId},
    TwitchEmoteCatalog.fromJson,
  );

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

  /// Events one poll may carry, on both lanes.
  static const int _pollBatch = 64;

  /// The lane [initialize] settled; see [activeEventTransport].
  TwitchEventTransport _activeTransport = TwitchEventTransport.auto;

  // The binary lane. A ring of the doorbell that arrives while a join holds
  // polling back is remembered here and answered when the join ends.
  bool _deferredWakeup = false;

  // The binary lane stopped on purpose (it was required, and a frame was
  // rejected): no ring is answered until the next `initialize`.
  bool _laneHalted = false;
  int _binaryDecodeFailures = 0;
  int _binaryPolls = 0;
  int _wakeupsHandled = 0;
  int _staleWakeups = 0;

  /// The poll itself never blocks (the core answers from memory), so at most
  /// one poll is in flight by construction.
  ///
  /// On the JSON lane this (re)starts the poll timer. The binary lane is never
  /// kicked: the library rings its doorbell for every change, and a poll that
  /// leaves work behind schedules its own follow-up.
  void _startPolling() {
    if (_closing || !_ready || _pollTimer != null) return;
    if (_activeTransport == TwitchEventTransport.dartPortBinary) return;
    _pollTimer = Timer(Duration.zero, _pollTick);
  }

  void _pollTick() {
    _pollTimer = null;
    if (_closing || !_ready) return;
    if (_pollPaused) {
      _pollTimer = Timer(const Duration(milliseconds: 5), _pollTick);
      return;
    }
    final out = _bridge.poll(_pollBatch);
    if (out == null) return;
    _handlePoll(out);
    if (out['active'] != true) return; // restarted by join / provider_active
    final next = _i(out['nextPollMs'], 33).clamp(0, 1000).toInt();
    _pollTimer = Timer(Duration(milliseconds: next), _pollTick);
  }

  /// One poll right now, on whichever lane is active: no timer, no follow-up.
  /// On the binary lane it does not touch the doorbell either; the ring that
  /// the caller's own change set off (if any) is still on its way and finishes
  /// the drain.
  void _drain() {
    if (_activeTransport == TwitchEventTransport.dartPortBinary) {
      if (!_laneHalted) _pollBinaryOnce();
      return;
    }
    final out = _bridge.poll(_pollBatch);
    if (out != null) _handlePoll(out);
  }

  void _handlePoll(_Json out) {
    if (out.containsKey('auth')) {
      _noteAuth(out['auth']);
      unawaited(_account.store(out['auth']).catchError((_) {}));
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

  // ------------------------------------------------------------ binary lane

  /// Settles the event lane once the worker is configured and restored: the
  /// binary lane with its doorbell when the library offers it, the JSON poll
  /// otherwise. Throws only when the binary lane was required and could not be
  /// attached.
  void _startEventLane() {
    final refuse = _debugFailNextAttach;
    _debugFailNextAttach = false;
    _deferredWakeup = false;
    _laneHalted = false;
    if (!_bridge.usesBinaryLane) {
      _activeTransport = TwitchEventTransport.timerJsonFallback;
      return;
    }
    if (!_bridge.attachWakeup(_onWakeup, debugRefuse: refuse)) {
      if (eventTransport == TwitchEventTransport.dartPortBinary) {
        throw const TwitchException('native');
      }
      _activeTransport = TwitchEventTransport.timerJsonFallback;
      return;
    }
    _activeTransport = TwitchEventTransport.dartPortBinary;
    // Announces whatever is already waiting. From here on every change rings.
    _bridge.rearmEvents();
  }

  /// The doorbell rang: something changed in the core since it was last armed.
  void _onWakeup() {
    if (_closing ||
        !_ready ||
        _laneHalted ||
        _activeTransport != TwitchEventTransport.dartPortBinary) {
      // A ring that was already on its way when the lane went away.
      _staleWakeups++;
      return;
    }
    _wakeupsHandled++;
    _pumpBinary();
  }

  void _flushDeferredWakeup() {
    if (!_deferredWakeup) return;
    _deferredWakeup = false;
    _pumpBinary();
  }

  /// One step of the binary lane: poll, decode, dispatch, then either schedule
  /// the next step or hand the doorbell back.
  ///
  /// While work is left (a full poll, a non-empty queue, a latched resync) the
  /// doorbell stays disarmed on purpose: it could only ring for what the next
  /// step reads anyway, and the core says when that is worth doing
  /// (`nextPollMs`). Once a poll leaves nothing behind, [_Bridge.rearmEvents]
  /// re-enables it and announces whatever arrived in between, so no change is
  /// ever left without a ring or a scheduled step.
  void _pumpBinary() {
    // Checked before the timer is touched: `_pollTimer` is shared with the JSON
    // lane, and a step that is not this lane's business must not cancel it.
    if (_closing ||
        !_ready ||
        _laneHalted ||
        _activeTransport != TwitchEventTransport.dartPortBinary) {
      return;
    }
    _pollTimer?.cancel();
    _pollTimer = null;
    if (_pollPaused) {
      _deferredWakeup = true;
      return;
    }
    final result = _pollBinaryOnce();
    if (result == null) {
      // Nothing usable came back. While the lane is up that is a poll the core
      // could not answer; try again shortly, because the doorbell stays
      // disarmed until somebody drains it.
      if (!_laneHalted &&
          _activeTransport == TwitchEventTransport.dartPortBinary &&
          _bridge.usesBinaryLane) {
        _pollTimer = Timer(const Duration(milliseconds: 250), _pumpBinary);
      }
      return;
    }
    final full = result.eventCount >= _pollBatch;
    if (full ||
        result.metrics.queueDepth > 0 ||
        result.metrics.resyncRequired) {
      final delay = full
          ? Duration.zero
          : Duration(milliseconds: result.nextPollMs.clamp(1, 250).toInt());
      _pollTimer = Timer(delay, _pumpBinary);
      return;
    }
    _bridge.rearmEvents();
  }

  /// One binary poll, decoded and delivered. `null` when there was nothing to
  /// deliver, or when the frame was rejected (see [_binaryDecodeFailed]).
  Ftb1PollResult? _pollBinaryOnce() {
    final Ftb1PollResult? result;
    try {
      result = _bridge.pollBinary(_pollBatch);
    } catch (_) {
      // `Ftb1FormatException`, or anything else the decoder did not survive:
      // the frame is gone either way, the core hands every event out once.
      _binaryDecodeFailed();
      return null;
    }
    if (result == null) return null;
    _binaryPolls++;
    _dispatchTyped(result);
    return result;
  }

  /// The typed twin of [_handlePoll]: same filters, same order, same streams.
  void _dispatchTyped(Ftb1PollResult result) {
    switch (result.auth) {
      case Ftb1AuthDelta.unchanged:
        break;
      case Ftb1AuthDelta.cleared:
        _noteAuth(null);
        unawaited(_account.store(null).catchError((_) {}));
      case Ftb1AuthDelta.updated:
        final record = result.authRecord;
        _noteAuth(record);
        unawaited(_account.store(record).catchError((_) {}));
    }
    _lastMetrics = result.metrics;
    final active = _chatSession?.sessionId;
    for (final event in result.events) {
      switch (event) {
        case ChatBatchEvent batch:
          if (active != null && batch.sessionId == active) {
            _batches.add(batch);
          } else {
            _staleDropped++;
          }
        case ChatSessionEvent update:
          if (active != null && update.sessionId == active) {
            _sessions.add(update);
            // The core ended the session on its own (fatal error, left).
            if (update.state == 'closed') _chatSession = null;
          } else {
            _staleDropped++;
          }
        case ChatResyncEvent resync:
          if (active != null && resync.sessionId == active) {
            _resyncs.add(resync);
          } else {
            _staleDropped++;
          }
        case EndpointHealthEvent health:
          _health.add(health);
        default:
          break;
      }
    }
  }

  /// A binary frame could not be decoded. The core hands every event out once,
  /// so whatever that frame carried is lost: chat messages, but also
  /// moderation events and a credential change that nobody persisted.
  ///
  /// The doorbell is detached first, so nothing else is posted. The loss is
  /// then reported as a [ChatResyncEvent] with `epoch == 0` (the core's own
  /// epochs start at 1) so the app re-synchronizes exactly like after an
  /// overflow, and the credentials are re-read from the core. With
  /// [TwitchEventTransport.auto] the client then moves to the JSON poll; with
  /// [TwitchEventTransport.dartPortBinary] it does not switch lanes behind the
  /// caller's back: the lane stops and the failure is reported instead.
  void _binaryDecodeFailed() {
    _binaryDecodeFailures++;
    _bridge.detachWakeup();
    _pollTimer?.cancel();
    _pollTimer = null;
    _deferredWakeup = false;
    final strict = eventTransport == TwitchEventTransport.dartPortBinary;
    final session = _chatSession;
    if (session != null && !_resyncs.isClosed) {
      _resyncs.add(
        ChatResyncEvent._(
          sessionId: session.sessionId,
          generation: session.generation,
          epoch: 0,
          reason: strict ? 'binary_decode_error' : 'binary_decode_fallback',
          droppedRetained: 0,
          replaySupported: false,
        ),
      );
    }
    unawaited(_resyncAuth());
    if (strict) {
      _laneHalted = true;
      _emit(
        const TwitchEvent(
          'chat_transport',
          loading: false,
          error: 'binary_decode_error',
        ),
      );
      return;
    }
    _activeTransport = TwitchEventTransport.timerJsonFallback;
    _emit(
      const TwitchEvent(
        'chat_transport',
        loading: false,
        error: 'binary_decode_fallback',
      ),
    );
    _startPolling();
  }

  /// The rejected frame may have carried a credential change (refresh tokens
  /// rotate): ask the core for its current credentials. `auth_snapshot` always
  /// answers with them, and [_call] persists that echo.
  Future<void> _resyncAuth() async {
    try {
      await _schedule('auth_snapshot', () => _call('auth_snapshot'));
    } catch (_) {
      // The next credential change, or dispose, persists them again.
    }
  }
}

/// A local manifest belongs to one playback generation. Its URL is a private
/// capability and must never be persisted, logged or shared.
final class TwitchLivePlaylist {
  TwitchLivePlaylist(this.url, this._release);

  final String url;
  final void Function() _release;
  bool _closed = false;

  void close() {
    if (_closed) return;
    _closed = true;
    _release();
  }
}

/// Uses the existing cancellable playlist probe, including its time budget.
/// Older libraries omit livePlaylistUrl and retain normal HLS playback.
extension TwitchLivePrefetch on TwitchClient {
  Future<HlsPlaylistInfo> fetchLivePlaylist(String url, {Duration? timeout}) =>
      _read(
        'hls_fetch',
        {
          'url': url,
          'prefetch': true,
          if (timeout != null) 'timeoutMs': timeout.inMilliseconds,
        },
        (data) {
          final String? address = _so(data['livePlaylistUrl']);
          final bool local =
              address != null &&
              RegExp(
                r'^http://127\.0\.0\.1:[0-9]{1,5}/[a-f0-9]{48}/live\.m3u8$',
              ).hasMatch(address);
          return HlsPlaylistInfo.fromJson(
            data,
            livePlaylist: local
                ? TwitchLivePlaylist(
                    address,
                    () => unawaited(_releaseLivePlaylist(address)),
                  )
                : null,
          );
        },
      );

  Future<void> _releaseLivePlaylist(String address) async {
    try {
      await _schedule<void>('hls_release', () async {
        await _call('hls_release', {'url': address});
      });
    } on TwitchException {
      // The native worker also ends leases on inactivity and worker shutdown.
    }
  }
}
