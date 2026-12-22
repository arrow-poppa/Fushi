part of '../fushi_twitch.dart';

typedef _CancelC = Void Function(Uint64, Uint64);
typedef _PollC = Pointer<Utf8> Function(Pointer<Void>, Uint32);
typedef _PollD = Pointer<Utf8> Function(Pointer<Void>, int);
typedef _FreeC = Void Function(Pointer<Utf8>);
typedef _FreeD = void Function(Pointer<Utf8>);
typedef _CloseC = Void Function(Pointer<Void>);
typedef _CloseD = void Function(Pointer<Void>);

// ABI v2: the `DartPort` doorbell and the `FTB1` binary poll.
typedef _AttachC = Uint32 Function(Pointer<Void>, Pointer<Void>, Int64);
typedef _AttachD = int Function(Pointer<Void>, Pointer<Void>, int);
typedef _RearmC = Void Function(Pointer<Void>);
typedef _RearmD = void Function(Pointer<Void>);
typedef _PollBinC =
    Pointer<Uint8> Function(Pointer<Void>, Uint32, Pointer<Uint64>);
typedef _PollBinD =
    Pointer<Uint8> Function(Pointer<Void>, int, Pointer<Uint64>);
typedef _FreeBinC = Void Function(Pointer<Uint8>, Uint64);
typedef _FreeBinD = void Function(Pointer<Uint8>, int);

/// The four entry points ABI v2 adds. A library either has all of them or the
/// transport is not available.
const _binaryLaneSymbols = [
  'ftw_attach_port',
  'ftw_rearm_events',
  'ftw_poll_events_bin',
  'ftw_free_bin',
];

/// Sent by the worker after `ftw_close` returned: the only proof that the
/// native handle was released.
const String _workerClosed = 'ftw_closed';

/// Sentinel for a worker that stayed silent for the whole grace.
final Object _noHello = Object();

String _libraryName() => Platform.isWindows
    ? 'fushi_twitch.dll'
    : Platform.isMacOS
    ? 'libfushi_twitch.dylib'
    : 'libfushi_twitch.so';

/// Lifecycle of the bridge to one native handle.
///
/// ```text
/// idle -> starting -> open -> closing -> closed
///                       \-----------------> crashed   (unexpected worker exit)
/// ```
///
/// `closing` also covers a close that timed out: the state only becomes
/// `closed` once the worker confirmed that `ftw_close` returned AND its
/// isolate exited.
enum BridgeLifecycleState { idle, starting, open, closing, closed, crashed }

/// The worker runs every blocking `ftw_call` and the one `ftw_close`, so no
/// command ever blocks the UI isolate. Messages are `(id, jsonText)` in and
/// `(id, decodedJson)` out; the id lets responses be matched without relying
/// on arrival order.
///
/// Handle ownership: the MAIN isolate opens the handle (`ftw_open`, a cheap
/// registry insert) before it spawns this worker and passes the token in, so
/// the bridge always knows every handle that exists: there is no window in
/// which a handle is open and nobody could reclaim it. From then on this
/// isolate is the EXCLUSIVE closer while it lives: `null` in means "close", the
/// worker calls `ftw_close` and then sends [_workerClosed] before it exits. The
/// hello is the worker's own `SendPort`. A worker that dies, or that cannot even
/// start listening, exits WITHOUT [_workerClosed]; the bridge then reaps the
/// handle by its token from a throw-away isolate (see
/// `_Bridge._reapCrashedHandle`): the token is opaque and `ftw_close` is
/// idempotent, so closing it again is harmless.
///
/// The main isolate only BORROWS the handle for `ftw_poll_events` while the
/// bridge is `open`. That call is thread-safe in the core. The main isolate
/// stops polling before it asks the worker to close the handle.
///
/// None of the lookups below is a leaf call: `ftw_call` can run for seconds,
/// and a leaf call would block the isolate's safepoints for all of that time.
void _worker((SendPort, String?, int) args) {
  final (out, path, handleAddress) = args;
  ReceivePort? input;
  try {
    final dylib = DynamicLibrary.open(path ?? _libraryName());
    final call = dylib
        .lookupFunction<
          Pointer<Utf8> Function(Pointer<Void>, Pointer<Utf8>),
          Pointer<Utf8> Function(Pointer<Void>, Pointer<Utf8>)
        >('ftw_call');
    final release = dylib.lookupFunction<_FreeC, _FreeD>('ftw_free');
    final close = dylib.lookupFunction<_CloseC, _CloseD>('ftw_close');
    final opened = Pointer<Void>.fromAddress(handleAddress);
    final port = ReceivePort();
    input = port;
    out.send(port.sendPort);
    port.listen((dynamic message) {
      if (message == null) {
        // The one and only `ftw_close`. It returns after the core drained the
        // calls that were already admitted, so the confirmation below means
        // the handle is gone. If it throws nothing is confirmed: the isolate
        // exits without the proof and the bridge reaps the handle.
        try {
          close(opened);
          out.send(_workerClosed);
        } catch (_) {
          // No confirmation.
        } finally {
          port.close();
        }
        return;
      }
      final (id, text) = message as (int, String);
      Object? reply;
      try {
        final bytes = text.toNativeUtf8();
        try {
          final response = call(opened, bytes);
          if (response == nullptr) throw const FormatException();
          try {
            reply = jsonDecode(response.toDartString());
          } finally {
            release(response);
          }
        } finally {
          malloc.free(bytes);
        }
      } catch (_) {
        reply = const {'error': 'bridge'};
      }
      out.send((id, reply));
    });
  } catch (_) {
    // Nothing is going to listen for a close request. Exit cleanly and WITHOUT
    // [_workerClosed]: the bridge sees an exit it never confirmed and reaps the
    // handle it opened, idempotently.
    input?.close();
  }
}

/// Closes a native handle by its integer token, from a throw-away isolate.
///
/// A handle is an opaque registry token and `ftw_close` is idempotent (a token
/// that was already closed, or never issued, is a no-op), so this is safe even
/// when the dead worker had in fact closed it. It runs off the UI isolate
/// because `ftw_close` may wait for the core to drain.
bool _reapNativeHandle(String? path, int address) {
  final dylib = DynamicLibrary.open(path ?? _libraryName());
  final close = dylib.lookupFunction<_CloseC, _CloseD>('ftw_close');
  close(Pointer<Void>.fromAddress(address));
  return true;
}

Future<bool> _reapInIsolate(String? path, int address) =>
    Isolate.run(() => _reapNativeHandle(path, address));

/// Reclaims the handle of a worker that never existed (the spawn itself
/// failed). The handle was never used, so `ftw_close` has nothing to drain and
/// returns at once; if even a throw-away isolate cannot be started (the same
/// resource exhaustion that failed the spawn), closing it right here is the
/// only way not to leak it.
Future<bool> _reclaimUnspawnedHandle(String? path, int address) async {
  try {
    return await _reapInIsolate(path, address);
  } catch (_) {
    try {
      return _reapNativeHandle(path, address);
    } catch (_) {
      return false;
    }
  }
}

/// The binary transport's entry points, looked up once per library load.
final class _BinaryLane {
  const _BinaryLane(this.attach, this.rearm, this.poll, this.free);
  final _AttachD attach;
  final _RearmD rearm;
  final _PollBinD poll;
  final _FreeBinD free;
}

/// What [_Bridge._openHandle] hands back: the open handle and the entry points
/// the main isolate keeps for polling and cancellation.
final class _OpenedHandle {
  const _OpenedHandle(
    this.handle,
    this.poll,
    this.free,
    this.cancel,
    this.lane,
  );
  final Pointer<Void> handle;
  final _PollD poll;
  final _FreeD free;
  final void Function(int, int) cancel;

  /// `null` when the library lacks any of the ABI v2 entry points.
  final _BinaryLane? lane;
}

final class _Bridge {
  _Bridge(
    this.path, {
    this.closeGrace = const Duration(seconds: 5),
    this.onCrash,
    this.transport = TwitchEventTransport.auto,
  });
  final String? path;

  /// Which lane the client asked events to travel on.
  final TwitchEventTransport transport;

  /// How long [close] waits for the worker to confirm `ftw_close` and exit.
  final Duration closeGrace;

  /// Called once, synchronously, when an `open` worker dies unexpectedly.
  final void Function(_Bridge)? onCrash;

  /// Test-only: spawn the worker paused, so it can be killed before it ran a
  /// single line (the "pre-hello" crash). Set before [start].
  bool debugPauseBeforeHello = false;

  /// Test-only: make the next [start] behave as if `Isolate.spawn` threw, after
  /// the handle was already opened. Set before [start].
  bool debugFailSpawn = false;

  /// Test-only: pretend the library lacks the ABI v2 entry points (a library
  /// built before the binary transport existed). Set before [start].
  bool debugHideBinaryLane = false;

  /// Test-only: treat this as the ABI version `init` reported. Set before
  /// [start].
  int? debugAbiOverride;

  /// Test-only: the next binary frame is damaged right after it was copied and
  /// released, so the decoder rejects it.
  bool debugCorruptNextBinaryPoll = false;

  BridgeLifecycleState _state = BridgeLifecycleState.idle;
  BridgeLifecycleState get state => _state;

  /// True when [close] gave up waiting. It is never reset and never turns the
  /// bridge into `closed` by itself.
  bool closeTimedOut = false;

  /// True when the worker isolate died without closing its handle.
  bool workerCrashed = false;

  /// True once the native handle of a crashed worker was reclaimed by the
  /// reaper (`ftw_close` on its token, after the isolate was gone). It never
  /// turns [teardownConfirmed] on: the worker did not confirm anything.
  bool crashReclaimed = false;
  bool _confirmed = false;

  /// True only after the worker confirmed `ftw_close` AND its isolate exited
  /// (or when no handle was ever opened): never inferred from a timeout, from
  /// an exit alone, or from a reaper.
  bool get teardownConfirmed =>
      _state == BridgeLifecycleState.closed && _confirmed && _exited;

  Isolate? _isolate;
  ReceivePort? _port;
  SendPort? _sender;
  final Completer<Object?> _hello = Completer<Object?>();
  final Completer<bool> _teardown = Completer<bool>();
  final Completer<void> _terminated = Completer<void>();

  /// Completes right after `Isolate.spawn` returned (or failed): from then on
  /// the worker isolate exists, possibly still paused at its first instruction.
  final Completer<void> _spawned = Completer<void>();
  Future<void>? _closingFuture;
  Future<void>? _reapFuture;
  bool _exited = false;

  /// [close] was called: whatever the worker opens is closed, never used.
  bool _closeRequested = false;

  /// The close request (`null`) was sent to the worker: it is sent only once.
  bool _closeSent = false;

  /// Address of the native handle, recorded synchronously by [start] right
  /// after `ftw_open` returned, before anything can await and before any worker
  /// exists. Consumed (and zeroed) by whoever reclaims it: the reaper after an
  /// unconfirmed worker exit, or [start] itself when the spawn fails.
  int _openedHandleAddress = 0;

  /// Native worker id from `init`, kept for cooperative cancellation even
  /// after [_id] was cleared.
  int _openedWorkerId = 0;
  final _pending = <int, Completer<Object?>>{};
  int _nextId = 1, _id = 0, _generation = 0;
  void Function(int, int)? _signal;
  Pointer<Void> _handle = nullptr;
  _PollD? _poll;
  _FreeD? _free;

  // The binary transport. `_lane` exists as soon as the library provides it;
  // `_useBinary` is the negotiated decision once `init` answered.
  _BinaryLane? _lane;
  bool _useBinary = false;
  int _abi = 0;

  // The doorbell: the receive port the library posts to, and what it takes to
  // detach it again even after `_handle` was cleared.
  ReceivePort? _wakeupPort;
  _BinaryLane? _wakeupLane;
  Pointer<Void> _wakeupHandle = nullptr;

  bool get started => _state == BridgeLifecycleState.open;

  /// ABI version the library reported, `0` before `init` answered.
  int get abi => _abi;

  /// True while events are meant to be read through the binary lane: the
  /// library offers it, the transport allows it and the bridge is open.
  bool get usesBinaryLane => _useBinary && _state == BridgeLifecycleState.open;

  /// Completes when the worker isolate is gone (exited, crashed or never
  /// spawned) and, after a crash, once the reaper finished.
  Future<void> get whenWorkerTerminated => _terminated.future;

  /// [whenWorkerTerminated] already completed: nothing of this bridge is left
  /// running or waiting to be reclaimed.
  bool get isTerminated => _terminated.isCompleted;

  /// Completes with `true` when the worker confirmed `ftw_close` before it
  /// exited, and with `false` when it died or exited without that proof.
  Future<bool> get workerExitedCleanly =>
      _terminated.future.then((_) => _confirmed);

  Future<void> start() async {
    if (_state != BridgeLifecycleState.idle) {
      throw const TwitchException('closed');
    }
    _state = BridgeLifecycleState.starting;
    // The handle is opened HERE, synchronously, before the worker exists. From
    // this point the bridge knows every handle there is, so a worker that never
    // says hello (a crash at its first instruction, a failed spawn) can never
    // leave a handle that nobody is able to reclaim. Nothing below awaits until
    // the address is recorded.
    final _OpenedHandle opened;
    try {
      opened = _openHandle();
    } on TwitchException {
      // A library that cannot serve the requested transport (`abi`) is turned
      // away before `ftw_open`: no handle exists, so there is nothing to leak.
      _noHandle();
      rethrow;
    } catch (_) {
      _noHandle();
      throw const TwitchException('native');
    }
    if (opened.handle == nullptr) {
      _noHandle();
      throw const TwitchException('native');
    }
    _openedHandleAddress = opened.handle.address;
    // Kept ready for the borrowed poll and for cancellation; `_handle` stays
    // null until the bridge is `open`, so a poll can never run while starting.
    _poll = opened.poll;
    _free = opened.free;
    _signal = opened.cancel;
    _lane = opened.lane;
    final port = ReceivePort();
    _port = port;
    port.listen(_onMessage);
    try {
      if (debugFailSpawn) throw StateError('injected spawn failure');
      _isolate = await Isolate.spawn(
        _worker,
        (port.sendPort, path, _openedHandleAddress),
        onExit: port.sendPort,
        onError: port.sendPort,
        errorsAreFatal: true,
        paused: debugPauseBeforeHello,
      );
    } catch (_) {
      await _failSpawn();
      throw const TwitchException('native');
    }
    if (!_spawned.isCompleted) _spawned.complete();
    final first = await _hello.future;
    if (first is! SendPort) {
      // The worker died, or could not even start listening, before it said
      // hello. Its exit is what reclaims the handle (see `_onExit`).
      throw TwitchException(
        _state == BridgeLifecycleState.crashed
            ? 'worker_crashed'
            : _closeRequested
            ? 'closed'
            : 'native',
      );
    }
    final sender = first;
    if (_closeRequested || _state != BridgeLifecycleState.starting) {
      // A close raced this start: finish what it began. The worker is the only
      // one allowed to release the handle, and it is asked exactly once.
      if (!_closeSent) {
        _closeSent = true;
        sender.send(null);
      }
      throw TwitchException(
        _state == BridgeLifecycleState.crashed ? 'worker_crashed' : 'closed',
      );
    }
    _sender = sender;
    _handle = Pointer<Void>.fromAddress(opened.handle.address);
    _state = BridgeLifecycleState.open;
    try {
      final init = _asJson(await invoke({'op': 'init'}));
      final data = init['data'];
      final workerId = data is Map ? _i(_asJson(data)['id']) : 0;
      if (workerId != 0) _openedWorkerId = workerId;
      // A close that arrived while `init` was in flight wins: do not publish
      // an id for a handle that is being torn down.
      if (_closeRequested || _state != BridgeLifecycleState.open) {
        throw const TwitchException('closed');
      }
      if (data is! Map) throw const TwitchException('abi');
      _negotiate(_asJson(data));
      _id = workerId;
    } catch (_) {
      await close();
      // The worker said it opened a handle, so a failure here is reported as
      // such. A crash keeps its own error code.
      if (_state == BridgeLifecycleState.crashed) {
        throw const TwitchException('worker_crashed');
      }
      rethrow;
    }
  }

  /// Loads the library, resolves every entry point the bridge and its worker
  /// need (so a library that lacks one is rejected BEFORE a handle exists) and
  /// opens the handle on the calling isolate.
  _OpenedHandle _openHandle() {
    final dylib = DynamicLibrary.open(path ?? _libraryName());
    final open = dylib
        .lookupFunction<Pointer<Void> Function(), Pointer<Void> Function()>(
          'ftw_open',
        );
    final poll = dylib.lookupFunction<_PollC, _PollD>('ftw_poll_events');
    final free = dylib.lookupFunction<_FreeC, _FreeD>('ftw_free');
    final cancel = dylib.lookupFunction<_CancelC, void Function(int, int)>(
      'ftw_cancel',
    );
    // Looked up again by the worker; checked here so that a library without
    // them fails before anything is opened.
    dylib.lookup<
      NativeFunction<Pointer<Utf8> Function(Pointer<Void>, Pointer<Utf8>)>
    >('ftw_call');
    dylib.lookup<NativeFunction<_CloseC>>('ftw_close');
    // ABI v2. A library without all four entry points still serves the JSON
    // lane, unless the caller insisted on the binary one: then it is refused
    // here, before a handle exists.
    final lane = debugHideBinaryLane ? null : _lookupBinaryLane(dylib);
    if (lane == null && transport == TwitchEventTransport.dartPortBinary) {
      throw const TwitchException('abi');
    }
    return _OpenedHandle(open(), poll, free, cancel, lane);
  }

  _BinaryLane? _lookupBinaryLane(DynamicLibrary dylib) {
    if (!_binaryLaneSymbols.every(dylib.providesSymbol)) return null;
    return _BinaryLane(
      dylib.lookupFunction<_AttachC, _AttachD>('ftw_attach_port'),
      dylib.lookupFunction<_RearmC, _RearmD>('ftw_rearm_events'),
      dylib.lookupFunction<_PollBinC, _PollBinD>('ftw_poll_events_bin'),
      dylib.lookupFunction<_FreeBinC, _FreeBinD>('ftw_free_bin'),
    );
  }

  /// Reads what `init` says the library can do and settles the transport.
  ///
  /// ABI v1 (JSON lane only) and v2 (JSON lane plus the binary lane) are both
  /// accepted; anything else is `abi`. The binary lane is used only when the
  /// library advertises `dart_port_v1` and `ftb1_v1`, speaks `FTB1` version 1
  /// and provided every entry point. `auto` quietly settles for the JSON lane
  /// otherwise; an explicit `dartPortBinary` fails with `abi`; an explicit
  /// `timerJsonFallback` never looks.
  void _negotiate(_Json info) {
    final Object? reported = debugAbiOverride ?? info['abi'];
    if (reported is! int || (reported != 1 && reported != 2)) {
      throw const TwitchException('abi');
    }
    final capabilities = info['capabilities'];
    final capable =
        reported == 2 &&
        _lane != null &&
        capabilities is List &&
        capabilities.contains('dart_port_v1') &&
        capabilities.contains('ftb1_v1') &&
        info['ftb1Version'] == ftb1Version;
    switch (transport) {
      case TwitchEventTransport.timerJsonFallback:
        _useBinary = false;
      case TwitchEventTransport.auto:
        _useBinary = capable;
      case TwitchEventTransport.dartPortBinary:
        if (!capable) throw const TwitchException('abi');
        _useBinary = true;
    }
    _abi = reported;
  }

  /// `Isolate.spawn` failed after the handle was opened: no worker exists, so
  /// nobody else can close it. Reclaim it off this isolate and settle the
  /// bridge as closed; the confirmation is the reclamation itself.
  Future<void> _failSpawn() async {
    final address = _openedHandleAddress;
    _openedHandleAddress = 0;
    var reclaimed = false;
    if (address != 0) {
      try {
        reclaimed = await _reclaimUnspawnedHandle(path, address);
      } catch (_) {
        reclaimed = false;
      }
    }
    _exited = true;
    _state = BridgeLifecycleState.closed;
    _confirmed = reclaimed;
    _poll = null;
    _free = null;
    _signal = null;
    _releasePort();
    _failPending(const {'error': 'closed'});
    if (!_teardown.isCompleted) _teardown.complete(reclaimed);
    if (!_hello.isCompleted) _hello.complete(null);
    if (!_spawned.isCompleted) _spawned.complete();
    if (!_terminated.isCompleted) _terminated.complete();
  }

  /// No handle exists (the library could not be loaded or `ftw_open` answered
  /// null): nothing is left to close.
  void _noHandle() {
    _state = BridgeLifecycleState.closed;
    _confirmed = true;
    // No isolate was ever spawned either.
    _exited = true;
    _failPending(const {'error': 'closed'});
    _releasePort();
    if (!_teardown.isCompleted) _teardown.complete(true);
    if (!_spawned.isCompleted) _spawned.complete();
    if (!_terminated.isCompleted) _terminated.complete();
  }

  void _onMessage(dynamic message) {
    if (!_hello.isCompleted) {
      // The first message decides the start: the hello is the worker's own
      // port, and an exit or an error before it is a worker that died while
      // starting (its handle is reclaimed from the exit, see `_onExit`).
      if (message is SendPort) {
        _hello.complete(message);
        return;
      }
      _hello.complete(null);
      if (message == null) {
        _onExit();
      } else if (message is List<Object?>) {
        _crash();
      }
      return;
    }
    switch (message) {
      case null:
        _onExit();
      case List<Object?>():
        // `onError` with `errorsAreFatal`: the isolate is dying. The text is
        // dropped on purpose, it can carry request data.
        _crash();
      case String() when message == _workerClosed:
        _onWorkerClosed();
      case (final int id, final Object? payload):
        _pending.remove(id)?.complete(payload);
      case _:
        break;
    }
  }

  void _onWorkerClosed() {
    _confirmed = true;
    if (!_teardown.isCompleted) _teardown.complete(true);
    _maybeSettleClosed();
  }

  /// `closing -> closed` needs BOTH proofs: the worker confirmed `ftw_close`
  /// and its isolate is gone. Either may arrive first, also after a timeout.
  void _maybeSettleClosed() {
    if (_state == BridgeLifecycleState.closing && _confirmed && _exited) {
      _state = BridgeLifecycleState.closed;
    }
  }

  void _onExit() {
    _exited = true;
    detachWakeup();
    switch (_state) {
      case BridgeLifecycleState.open || BridgeLifecycleState.starting:
        _crash();
      case BridgeLifecycleState.closing:
        if (_confirmed) {
          _maybeSettleClosed();
        } else {
          _crash();
        }
      case BridgeLifecycleState.idle ||
          BridgeLifecycleState.closed ||
          BridgeLifecycleState.crashed:
        break;
    }
    _releasePort();
    // The isolate is gone, so no native frame of it is left and the handle it
    // never confirmed can be reclaimed without racing a call it was running.
    if (!_confirmed && _openedHandleAddress != 0) {
      final address = _openedHandleAddress;
      _openedHandleAddress = 0;
      _reapFuture = _reapCrashedHandle(address);
    }
    final reaping = _reapFuture;
    if (reaping == null) {
      if (!_terminated.isCompleted) _terminated.complete();
    } else {
      unawaited(
        reaping.whenComplete(() {
          if (!_terminated.isCompleted) _terminated.complete();
        }),
      );
    }
  }

  /// Closes the native handle of a worker that died without confirming, from a
  /// throw-away isolate. Never throws.
  Future<void> _reapCrashedHandle(int address) async {
    try {
      crashReclaimed = await _reapInIsolate(path, address);
    } catch (_) {
      crashReclaimed = false;
    }
  }

  /// Unexpected worker death. The handle is not freed from here and the
  /// worker never confirmed anything, so [teardownConfirmed] stays `false`; the
  /// reaper reclaims the handle once the isolate has actually exited, which
  /// [crashReclaimed] reports. The port stays open until that exit arrives,
  /// also when this was triggered by `onError`.
  void _crash() {
    if (_state == BridgeLifecycleState.crashed ||
        _state == BridgeLifecycleState.closed) {
      return;
    }
    final wasOpen = _state == BridgeLifecycleState.open;
    // Cooperative cancellation of whatever the native side is still running
    // for this worker, before the pointers are dropped.
    final signal = _signal;
    final worker = _openedWorkerId != 0 ? _openedWorkerId : _id;
    if (signal != null && worker != 0) {
      try {
        signal(worker, ++_generation);
      } catch (_) {
        // Best effort: the reaper closes the handle anyway.
      }
    }
    // The doorbell goes first, so nothing is posted to a port that is closed
    // from here on.
    detachWakeup();
    _state = BridgeLifecycleState.crashed;
    workerCrashed = true;
    _handle = nullptr;
    _poll = null;
    _sender = null;
    _signal = null;
    _id = 0;
    if (!_teardown.isCompleted) _teardown.complete(false);
    _failPending(const TwitchException('worker_crashed'));
    if (wasOpen) onCrash?.call(this);
  }

  void _releasePort() {
    _port?.close();
    _port = null;
  }

  /// Completes every waiter: with a result envelope, or with an error when the
  /// reason is an exception.
  void _failPending(Object reason) {
    final waiters = _pending.values.toList();
    _pending.clear();
    for (final waiter in waiters) {
      if (waiter.isCompleted) continue;
      if (reason is TwitchException) {
        waiter.completeError(reason);
      } else {
        waiter.complete(reason);
      }
    }
  }

  /// Sends one command and returns the whole envelope (`data` or `error`, plus
  /// the optional credential echo `auth`).
  Future<Map<String, dynamic>> invoke(Map<String, Object?> request) async {
    if (_state == BridgeLifecycleState.crashed) {
      throw const TwitchException('worker_crashed');
    }
    final sender = _sender;
    if (_state != BridgeLifecycleState.open || sender == null) {
      throw const TwitchException('closed');
    }
    final id = _nextId++;
    final waiter = Completer<Object?>();
    _pending[id] = waiter;
    sender.send((id, jsonEncode(request)));
    return _asJson(await waiter.future);
  }

  /// Synchronous, so at most one poll is ever in flight. Returns `null` when the
  /// bridge is not open or the core answered with garbage. It never runs while
  /// a close is in progress: [close] clears the handle first.
  Map<String, dynamic>? poll(int maxEvents) {
    if (_state != BridgeLifecycleState.open) return null;
    final poll = _poll, release = _free;
    final handle = _handle;
    if (poll == null || release == null || handle == nullptr) return null;
    final raw = poll(handle, maxEvents);
    if (raw == nullptr) return null;
    try {
      return _asJson(jsonDecode(raw.toDartString()));
    } catch (_) {
      return null;
    } finally {
      release(raw);
    }
  }

  /// The binary twin of [poll]: one `FTB1` frame, copied and released, then
  /// decoded. Synchronous too, so at most one poll is ever in flight.
  ///
  /// Returns `null` when the bridge is not open, the binary lane is not in use
  /// or the core answered with nothing. Throws [Ftb1FormatException] for a frame
  /// that must be rejected; by then the native buffer is already released, and
  /// it is released on every path, also when the frame is too large to copy.
  Ftb1PollResult? pollBinary(int maxEvents) {
    if (_state != BridgeLifecycleState.open || !_useBinary) return null;
    final lane = _lane;
    final handle = _handle;
    if (lane == null || handle == nullptr) return null;
    final length = calloc<Uint64>();
    try {
      final frame = lane.poll(handle, maxEvents, length);
      if (frame == nullptr) return null;
      final reported = length.value;
      final Uint8List bytes;
      try {
        if (reported < 0 || reported > ftb1MaxFrameBytes) {
          throw const Ftb1FormatException('limit', 0);
        }
        bytes = copyNativeBytes(frame, reported);
      } finally {
        lane.free(frame, reported);
      }
      if (debugCorruptNextBinaryPoll) {
        debugCorruptNextBinaryPoll = false;
        if (bytes.isNotEmpty) bytes[0] ^= 0xFF;
      }
      return decodeFtb1Poll(bytes);
    } finally {
      calloc.free(length);
    }
  }

  /// Registers the coalescing doorbell: from now on the library posts one
  /// message to a port of this isolate per burst of changes, and [onWakeup]
  /// runs for it. Nothing is announced by the attach itself; [rearmEvents]
  /// does that. Returns `false` when the library refused (no port is left
  /// open then) or the binary lane is not in use. [debugRefuse] makes it
  /// refuse, for tests.
  bool attachWakeup(void Function() onWakeup, {bool debugRefuse = false}) {
    final lane = _lane;
    final handle = _handle;
    if (_state != BridgeLifecycleState.open ||
        !_useBinary ||
        lane == null ||
        handle == nullptr) {
      return false;
    }
    detachWakeup();
    final port = ReceivePort();
    _wakeupPort = port;
    port.listen((Object? _) {
      // A message that was queued before the port was replaced or closed must
      // not wake a lane that is gone.
      if (identical(_wakeupPort, port)) onWakeup();
    });
    final accepted = debugRefuse
        ? 0
        : lane.attach(
            handle,
            NativeApi.postCObject.cast<Void>(),
            port.sendPort.nativePort,
          );
    if (accepted != 1) {
      _wakeupPort = null;
      port.close();
      return false;
    }
    _wakeupLane = lane;
    _wakeupHandle = handle;
    return true;
  }

  /// Stops the doorbell, synchronously and idempotently: the library forgets
  /// the port first (it holds a lock while it posts, so nothing is in flight
  /// once this returns), then the port is closed. Safe after the handle was
  /// closed: the token is only looked up.
  void detachWakeup() {
    final port = _wakeupPort;
    final lane = _wakeupLane;
    final handle = _wakeupHandle;
    _wakeupPort = null;
    _wakeupLane = null;
    _wakeupHandle = nullptr;
    if (lane != null && handle != nullptr) {
      try {
        lane.attach(handle, nullptr, 0);
      } catch (_) {
        // The port is closed below either way: a post to it is just dropped.
      }
    }
    port?.close();
  }

  /// "Everything delivered so far was drained": re-enables the doorbell and
  /// announces whatever arrived meanwhile. Call it only after a poll that left
  /// nothing queued.
  void rearmEvents() {
    final lane = _lane;
    final handle = _handle;
    if (_state != BridgeLifecycleState.open ||
        !_useBinary ||
        lane == null ||
        handle == nullptr) {
      return;
    }
    lane.rearm(handle);
  }

  /// Marks every read issued before now as stale and interrupts the one that is
  /// running, without waiting for the worker isolate.
  void cancel() {
    _generation++;
    if (_id != 0) _signal?.call(_id, _generation);
  }

  /// Idempotent: concurrent and repeated calls share one teardown.
  ///
  /// The handle is released by the worker, never from here while the worker
  /// lives. This returns after the worker confirmed `ftw_close` AND exited; if
  /// that does not happen within [grace] it returns anyway with
  /// [closeTimedOut] set, the state stays `closing` and a late confirmation or
  /// exit is still honoured when it arrives.
  Future<void> close({Duration? grace}) =>
      _closingFuture ??= _close(grace ?? closeGrace);

  Future<void> _close(Duration grace) async {
    _closeRequested = true;
    // One budget for the whole close: the confirmation and the exit share it.
    final clock = Stopwatch()..start();
    Duration remaining() {
      final left = grace - clock.elapsed;
      return left.isNegative ? Duration.zero : left;
    }

    if (_state == BridgeLifecycleState.starting) {
      final hello = await _hello.future.timeout(
        grace,
        onTimeout: () => _noHello,
      );
      if (identical(hello, _noHello)) {
        // The worker never said hello within the grace. Whatever it opens
        // later is closed by `start`; until then the teardown is unconfirmed.
        closeTimedOut = true;
        _state = BridgeLifecycleState.closing;
        _failPending(const {'error': 'closed'});
        return;
      }
      if (hello is SendPort && _state == BridgeLifecycleState.starting) {
        _state = BridgeLifecycleState.closing;
        if (!_closeSent) {
          _closeSent = true;
          hello.send(null);
        }
        // Fall through: the confirmation and the exit are awaited below,
        // exactly like for an open bridge.
      }
      // Otherwise the worker died before it said hello (the state is already
      // `crashed`), or the spawn failed (`closed`): handled below.
    }
    switch (_state) {
      case BridgeLifecycleState.idle:
        _state = BridgeLifecycleState.closed;
        _confirmed = true; // no handle was ever opened
        _exited = true; // and no isolate either
        _releasePort();
        if (!_terminated.isCompleted) _terminated.complete();
        return;
      case BridgeLifecycleState.closed:
        _failPending(const {'error': 'closed'});
        await _terminated.future.timeout(remaining(), onTimeout: () {});
        return;
      case BridgeLifecycleState.crashed:
        // The reaper runs once the exit is observed; wait for it (and
        // `_terminated`, which settles immediately after it finishes),
        // boundedly.
        _failPending(const {'error': 'closed'});
        await _terminated.future.timeout(remaining(), onTimeout: () {});
        return;
      case BridgeLifecycleState.starting:
        return;
      case BridgeLifecycleState.closing:
        break;
      case BridgeLifecycleState.open:
        // From here on nothing can start a new call or poll. Clearing the
        // pointers only blocks use: it neither frees the handle nor claims
        // that it was freed. The doorbell is detached first, while the handle
        // is still there to detach it from, and its port is closed right away.
        detachWakeup();
        _state = BridgeLifecycleState.closing;
        final sender = _sender;
        _sender = null;
        _handle = nullptr;
        _poll = null;
        _signal = null;
        _id = 0;
        if (sender != null && !_closeSent) {
          _closeSent = true;
          sender.send(null);
        }
    }
    final confirmed = await _teardown.future
        .then<bool?>((v) => v)
        .timeout(remaining(), onTimeout: () => null);
    if (confirmed == null) {
      // Honest timeout: keep the port so the late confirmation still lands.
      closeTimedOut = true;
      _failPending(const {'error': 'closed'});
      return;
    }
    _failPending(const {'error': 'closed'});
    // The isolate exits right after it confirmed (or died); `closed` needs
    // that exit too, and after a crash the reaper has to finish first.
    var exited = true;
    await _terminated.future.timeout(
      remaining(),
      onTimeout: () {
        exited = false;
      },
    );
    if (!exited) closeTimedOut = true;
  }

  /// Test-only: waits until the worker isolate exists (it may still be paused
  /// at its first instruction, see [debugPauseBeforeHello]).
  Future<void> debugWaitForWorkerSpawned() => _spawned.future;

  /// Test-only: forcefully terminates the worker isolate without calling
  /// close(), while it is `starting` (also paused before its first line) or
  /// `open`. The native handle is deliberately left allocated, exactly as in
  /// a real crash; the reaper reclaims it once the exit is observed, and this
  /// completes after that.
  Future<void> debugTerminateWorkerForTest() async {
    final isolate = _isolate;
    if (isolate == null ||
        (_state != BridgeLifecycleState.open &&
            _state != BridgeLifecycleState.starting)) {
      throw StateError('no starting or open worker isolate to terminate');
    }
    isolate.kill(priority: Isolate.immediate);
    await _terminated.future;
  }
}
