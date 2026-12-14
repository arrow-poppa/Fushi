part of '../fushi_twitch.dart';

typedef _CancelC = Void Function(Uint64, Uint64);
typedef _PollC = Pointer<Utf8> Function(Pointer<Void>, Uint32);
typedef _PollD = Pointer<Utf8> Function(Pointer<Void>, int);
typedef _FreeC = Void Function(Pointer<Utf8>);
typedef _FreeD = void Function(Pointer<Utf8>);
typedef _CloseC = Void Function(Pointer<Void>);
typedef _CloseD = void Function(Pointer<Void>);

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
/// `closed` once the worker confirmed that `ftw_close` returned AND its
/// isolate exited.
enum BridgeLifecycleState { idle, starting, open, closing, closed, crashed }

/// The worker owns the native handle and runs every blocking `ftw_call`, so no
/// command ever blocks the UI isolate. Messages are `(id, jsonText)` in and
/// `(id, decodedJson)` out; the id lets responses be matched without relying
/// on arrival order.
///
/// Handle ownership: this isolate is the EXCLUSIVE owner of `ftw_open` and
/// `ftw_close` while it lives. `null` in means "close": the worker calls
/// `ftw_close` and then sends [_workerClosed] before it exits. [_workerFailed]
/// out means the worker could not start; `null` is only ever sent by the VM
/// when the isolate exits. A worker that dies without confirming is reaped by
/// the bridge afterwards (see `_Bridge._reapCrashedHandle`): the native handle
/// is an opaque token, so closing it again is harmless.
///
/// Besides the cancel entry point, the worker hands the native handle's address
/// to the main isolate, which only BORROWS it for `ftw_poll_events` while the
/// bridge is `open`. That call is thread-safe in the core. The main isolate
/// stops polling before it asks the worker to close the handle.
///
/// None of the lookups below is a leaf call: `ftw_call` can run for seconds,
/// and a leaf call would block the isolate's safepoints for all of that time.
void _worker((SendPort, String?) args) {
  final (out, path) = args;
  // Hoisted so the failure path can release a handle that was opened but never
  // reached the listener that normally closes it.
  Pointer<Void> handle = nullptr;
  _CloseD? closeFn;
  var listening = false;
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
    final close = dylib.lookupFunction<_CloseC, _CloseD>('ftw_close');
    closeFn = close;
    final cancel = dylib.lookup<NativeFunction<_CancelC>>('ftw_cancel').address;
    // Fail closed on a library that lacks the poll entry point.
    dylib.lookup<NativeFunction<_PollC>>('ftw_poll_events');
    handle = open();
    if (handle == nullptr) {
      out.send(_workerFailed);
      return;
    }
    final opened = handle;
    final input = ReceivePort();
    out.send((input.sendPort, cancel, opened.address));
    input.listen((dynamic message) {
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
          input.close();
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
    listening = true;
  } catch (_) {
    if (!listening && handle != nullptr) {
      // Opened, but nothing is going to listen for the close request.
      try {
        closeFn?.call(handle);
      } catch (_) {
        // The bridge reaps it by address if it learned the address.
      }
    }
    out.send(_workerFailed);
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

final class _Bridge {
  _Bridge(
    this.path, {
    this.closeGrace = const Duration(seconds: 5),
    this.onCrash,
  });
  final String? path;

  /// How long [close] waits for the worker to confirm `ftw_close` and exit.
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
  Future<void>? _closingFuture;
  Future<void>? _reapFuture;
  bool _exited = false;

  /// [close] was called: whatever the worker opens is closed, never used.
  bool _closeRequested = false;

  /// The close request (`null`) was sent to the worker: it is sent only once.
  bool _closeSent = false;

  /// Address of the native handle, recorded synchronously when the hello
  /// arrives (before anything can await). Consumed by the reaper.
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

  bool get started => _state == BridgeLifecycleState.open;

  /// Completes when the worker isolate is gone (exited, crashed or never
  /// spawned) and, after a crash, once the reaper finished.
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
      final data = init['data'];
      final workerId = data is Map ? _i(_asJson(data)['id']) : 0;
      if (workerId != 0) _openedWorkerId = workerId;
      // A close that arrived while `init` was in flight wins: do not publish
      // an id for a handle that is being torn down.
      if (_closeRequested || _state != BridgeLifecycleState.open) {
        throw const TwitchException('closed');
      }
      if (data is! Map || _asJson(data)['abi'] != 1) {
        throw const TwitchException('abi');
      }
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

  /// No handle exists (the worker never opened one): nothing is left to close.
  void _noHandle() {
    _state = BridgeLifecycleState.closed;
    _confirmed = true;
    _failPending(const {'error': 'closed'});
    if (_isolate == null || _exited) {
      _exited = true;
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
        // Recorded before anything can await, so a reaper always knows the
        // handle that exists.
        _openedHandleAddress = message.$3;
        _hello.complete(message);
        return;
      }
      _hello.complete(null);
      if (message == null) {
        _onExit();
      } else if (message is List<Object?>) {
        _crash();
      } else if (message == _workerFailed) {
        _noHandle();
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
      if (hello is (SendPort, int, int)) {
        if (_state == BridgeLifecycleState.starting) {
          _openedHandleAddress = hello.$3;
          _state = BridgeLifecycleState.closing;
          if (!_closeSent) {
            _closeSent = true;
            hello.$1.send(null);
          }
          // Fall through: the confirmation and the exit are awaited below,
          // exactly like for an open bridge.
        }
      } else if (_state == BridgeLifecycleState.starting) {
        // The worker failed before it had a handle.
        _noHandle();
      }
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
        // The reaper runs once the exit is observed; wait for it, boundedly.
        _failPending(const {'error': 'closed'});
        await (_reapFuture ?? _terminated.future).timeout(
          remaining(),
          onTimeout: () {},
        );
        return;
      case BridgeLifecycleState.starting:
        return;
      case BridgeLifecycleState.closing:
        break;
      case BridgeLifecycleState.open:
        // From here on nothing can start a new call or poll. Clearing the
        // pointers only blocks use: it neither frees the handle nor claims
        // that it was freed.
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

  /// Test-only: forcefully terminates the worker isolate without calling
  /// close(). The native handle is deliberately left allocated, exactly as in
  /// a real crash; the reaper reclaims it once the exit is observed, and this
  /// completes after that.
  Future<void> debugTerminateWorkerForTest() async {
    final isolate = _isolate;
    if (isolate == null || _state != BridgeLifecycleState.open) {
      throw StateError('no open worker isolate to terminate');
    }
    isolate.kill(priority: Isolate.immediate);
    await _terminated.future;
  }
}
