part of '../fushi_twitch.dart';

typedef _CancelC = Void Function(Uint64, Uint64);
typedef _PollC = Pointer<Utf8> Function(Pointer<Void>, Uint32);
typedef _PollD = Pointer<Utf8> Function(Pointer<Void>, int);
typedef _FreeC = Void Function(Pointer<Utf8>);
typedef _FreeD = void Function(Pointer<Utf8>);

/// Sent by the worker after `ftw_close` returned: the only proof that the
/// native handle was released.
const String _workerClosed = 'ftw_closed';

/// Sent instead of the hello when the worker could not load the library or
/// open a handle: there is nothing to close in that case.
const String _workerFailed = 'ftw_failed';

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
/// `closed` once the worker confirmed that `ftw_close` returned.
enum BridgeLifecycleState { idle, starting, open, closing, closed, crashed }

/// The worker owns the native handle and runs every blocking `ftw_call`, so no
/// command ever blocks the UI isolate. Messages are `(id, jsonText)` in and
/// `(id, decodedJson)` out; the id lets responses be matched without relying
/// on arrival order.
///
/// Handle ownership: this isolate is the EXCLUSIVE owner of `ftw_open` and
/// `ftw_close`. `null` in means "close": the worker calls `ftw_close` and then
/// sends [_workerClosed] before it exits. [_workerFailed] out means the worker
/// could not start; `null` is only ever sent by the VM when the isolate exits.
///
/// Besides the cancel entry point, the worker hands the native handle's address
/// to the main isolate, which only BORROWS it for `ftw_poll_events` while the
/// bridge is `open`. That call is thread-safe in the core. The main isolate
/// stops polling before it asks the worker to close the handle.
///
/// None of the lookups below is `isLeaf`: `ftw_call` can run for seconds, and a
/// leaf call would block the isolate's safepoints for all of that time.
void _worker((SendPort, String?) args) {
  final (out, path) = args;
  try {
    final dylib = DynamicLibrary.open(path ?? _libraryName());
    final open = dylib
        .lookupFunction<Pointer<Void> Function(), Pointer<Void> Function()>(
          'ftw_open',
        );
    final call = dylib
        .lookupFunction<
          Pointer<Utf8> Function(Pointer<Void>, Pointer<Utf8>),
          Pointer<Utf8> Function(Pointer<Void>, Pointer<Utf8>)
        >('ftw_call');
    final release = dylib.lookupFunction<_FreeC, _FreeD>('ftw_free');
    final close = dylib
        .lookupFunction<
          Void Function(Pointer<Void>),
          void Function(Pointer<Void>)
        >('ftw_close');
    final cancel = dylib.lookup<NativeFunction<_CancelC>>('ftw_cancel').address;
    // Fail closed on a library that lacks the poll entry point.
    dylib.lookup<NativeFunction<_PollC>>('ftw_poll_events');
    final handle = open();
    if (handle == nullptr) {
      out.send(_workerFailed);
      return;
    }
    final input = ReceivePort();
    out.send((input.sendPort, cancel, handle.address));
    input.listen((dynamic message) {
      if (message == null) {
        // The one and only `ftw_close`. It returns after the core drained the
        // calls that were already admitted, so the confirmation below means
        // the handle is gone.
        close(handle);
        out.send(_workerClosed);
        input.close();
        return;
      }
      final (id, text) = message as (int, String);
      Object? reply;
      try {
        final bytes = text.toNativeUtf8();
        try {
          final response = call(handle, bytes);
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
    out.send(_workerFailed);
  }
}

final class _Bridge {
  _Bridge(
    this.path, {
    this.closeGrace = const Duration(seconds: 5),
    this.onCrash,
  });
  final String? path;

  /// How long [close] waits for the worker to confirm `ftw_close`.
  final Duration closeGrace;

  /// Called once, synchronously, when an `open` worker dies unexpectedly.
  final void Function(_Bridge)? onCrash;

  BridgeLifecycleState _state = BridgeLifecycleState.idle;
  BridgeLifecycleState get state => _state;

  /// True when [close] gave up waiting. It is never reset and never turns the
  /// bridge into `closed` by itself.
  bool closeTimedOut = false;

  /// True when the worker isolate died without closing its handle.
  bool workerCrashed = false;
  bool _confirmed = false;

  /// True only after the worker confirmed `ftw_close` (or when no handle was
  /// ever opened): never inferred from a timeout or from an exit.
  bool get teardownConfirmed =>
      _state == BridgeLifecycleState.closed && _confirmed;

  Isolate? _isolate;
  ReceivePort? _port;
  SendPort? _sender;
  final Completer<Object?> _hello = Completer<Object?>();
  final Completer<bool> _teardown = Completer<bool>();
  final Completer<void> _terminated = Completer<void>();
  Future<void>? _closingFuture;
  bool _exited = false;
  final _pending = <int, Completer<Object?>>{};
  int _nextId = 1, _id = 0, _generation = 0;
  void Function(int, int)? _signal;
  Pointer<Void> _handle = nullptr;
  _PollD? _poll;
  _FreeD? _free;

  bool get started => _state == BridgeLifecycleState.open;

  /// Completes when the worker isolate is gone (exited, crashed or never
  /// spawned).
  Future<void> get whenWorkerTerminated => _terminated.future;

  /// Completes with `true` when the worker confirmed `ftw_close` before it
  /// exited, and with `false` when it died or exited without that proof.
  Future<bool> get workerExitedCleanly =>
      _terminated.future.then((_) => _confirmed);

  Future<void> start() async {
    if (_state != BridgeLifecycleState.idle) {
      throw const TwitchException('closed');
    }
    _state = BridgeLifecycleState.starting;
    final port = ReceivePort();
    _port = port;
    port.listen(_onMessage);
    try {
      _isolate = await Isolate.spawn(
        _worker,
        (port.sendPort, path),
        onExit: port.sendPort,
        onError: port.sendPort,
        errorsAreFatal: true,
      );
    } catch (_) {
      _noHandle();
      throw const TwitchException('native');
    }
    final first = await _hello.future;
    if (first is! (SendPort, int, int)) {
      // The worker could not load the library or open a handle; it exits by
      // itself and there is nothing to close.
      if (_state == BridgeLifecycleState.starting) _noHandle();
      throw const TwitchException('native');
    }
    final (sender, cancelAddress, handleAddress) = first;
    if (_state != BridgeLifecycleState.starting) {
      // A close gave up on this start (its grace expired): finish what it
      // began, the worker is the only one allowed to release the handle.
      sender.send(null);
      throw const TwitchException('closed');
    }
    _sender = sender;
    _signal = Pointer<NativeFunction<_CancelC>>.fromAddress(
      cancelAddress,
    ).asFunction<void Function(int, int)>();
    _handle = Pointer<Void>.fromAddress(handleAddress);
    _state = BridgeLifecycleState.open;
    try {
      final dylib = DynamicLibrary.open(path ?? _libraryName());
      _poll = dylib.lookupFunction<_PollC, _PollD>('ftw_poll_events');
      _free = dylib.lookupFunction<_FreeC, _FreeD>('ftw_free');
      final init = _asJson(await invoke({'op': 'init'}));
      if (init['data'] is! Map || _asJson(init['data'])['abi'] != 1) {
        throw const TwitchException('abi');
      }
      _id = _i(_asJson(init['data'])['id']);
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

  /// No handle exists (the worker never opened one): nothing is left to close.
  void _noHandle() {
    _state = BridgeLifecycleState.closed;
    _confirmed = true;
    _failPending(const {'error': 'closed'});
    if (_isolate == null || _exited) {
      _releasePort();
      if (!_terminated.isCompleted) _terminated.complete();
    }
    // Otherwise the port stays until the failed worker's exit is observed.
    if (!_teardown.isCompleted) _teardown.complete(true);
  }

  void _onMessage(dynamic message) {
    if (!_hello.isCompleted) {
      // The first message decides the start: a hello carries the handle, a
      // failure tag means no handle exists, and an exit or an error before the
      // hello is a worker that died while starting.
      if (message is (SendPort, int, int)) {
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
    // A confirmation that arrives after the grace expired finally settles it.
    if (closeTimedOut && _state == BridgeLifecycleState.closing) {
      _state = BridgeLifecycleState.closed;
    }
  }

  void _onExit() {
    _exited = true;
    switch (_state) {
      case BridgeLifecycleState.open || BridgeLifecycleState.starting:
        _crash();
        return;
      case BridgeLifecycleState.closing:
        if (_confirmed) {
          _state = BridgeLifecycleState.closed;
        } else {
          _crash();
          return;
        }
      case BridgeLifecycleState.idle ||
          BridgeLifecycleState.closed ||
          BridgeLifecycleState.crashed:
        break;
    }
    _releasePort();
    if (!_terminated.isCompleted) _terminated.complete();
  }

  /// Unexpected worker death. The native handle is NOT freed from here: only
  /// the worker may call `ftw_close`, so it stays allocated and
  /// [teardownConfirmed] stays `false`.
  void _crash() {
    if (_state == BridgeLifecycleState.crashed ||
        _state == BridgeLifecycleState.closed) {
      return;
    }
    final wasOpen = _state == BridgeLifecycleState.open;
    _state = BridgeLifecycleState.crashed;
    workerCrashed = true;
    _handle = nullptr;
    _poll = null;
    _sender = null;
    _signal = null;
    _id = 0;
    if (!_teardown.isCompleted) _teardown.complete(false);
    _failPending(const TwitchException('worker_crashed'));
    _releasePort();
    if (wasOpen) onCrash?.call(this);
    if (!_terminated.isCompleted) _terminated.complete();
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

  /// Marks every read issued before now as stale and interrupts the one that is
  /// running, without waiting for the worker isolate.
  void cancel() {
    _generation++;
    if (_id != 0) _signal?.call(_id, _generation);
  }

  /// Idempotent: concurrent and repeated calls share one teardown.
  ///
  /// The handle is released by the worker, never from here. If the worker does
  /// not confirm within [grace] this returns anyway with [closeTimedOut] set,
  /// the state stays `closing` and the late confirmation (or the isolate exit)
  /// is still honoured when it arrives.
  Future<void> close({Duration? grace}) =>
      _closingFuture ??= _close(grace ?? closeGrace);

  Future<void> _close(Duration grace) async {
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
    }
    switch (_state) {
      case BridgeLifecycleState.idle:
        _state = BridgeLifecycleState.closed;
        _confirmed = true; // no handle was ever opened
        _releasePort();
        if (!_terminated.isCompleted) _terminated.complete();
        return;
      case BridgeLifecycleState.closed || BridgeLifecycleState.crashed:
        _failPending(const {'error': 'closed'});
        return;
      case BridgeLifecycleState.starting || BridgeLifecycleState.closing:
        return;
      case BridgeLifecycleState.open:
        break;
    }
    // From here on nothing can start a new call or poll. Clearing the
    // pointers only blocks use: it neither frees the handle nor claims that it
    // was freed.
    _state = BridgeLifecycleState.closing;
    final sender = _sender;
    _sender = null;
    _handle = nullptr;
    _poll = null;
    _signal = null;
    _id = 0;
    sender?.send(null);
    final confirmed = await _teardown.future
        .then<bool?>((v) => v)
        .timeout(grace, onTimeout: () => null);
    if (confirmed == null) {
      // Honest timeout: keep the port so the late confirmation still lands.
      closeTimedOut = true;
      _failPending(const {'error': 'closed'});
      return;
    }
    if (confirmed && _state == BridgeLifecycleState.closing) {
      _state = BridgeLifecycleState.closed;
    }
    _failPending(const {'error': 'closed'});
    if (confirmed) {
      // The isolate exits right after it confirmed; wait for that, briefly.
      await _terminated.future.timeout(grace, onTimeout: () {});
    }
  }

  /// Test-only: forcefully terminates the worker isolate without calling
  /// close(). The native handle is deliberately left allocated, exactly as in
  /// a real crash.
  Future<void> debugTerminateWorkerForTest() async {
    final isolate = _isolate;
    if (isolate == null || _state != BridgeLifecycleState.open) {
      throw StateError('no open worker isolate to terminate');
    }
    isolate.kill(priority: Isolate.immediate);
    await _terminated.future;
  }
}
