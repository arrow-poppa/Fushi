part of '../fushi_twitch.dart';

typedef _CancelC = Void Function(Uint64, Uint64);
typedef _PollC = Pointer<Utf8> Function(Pointer<Void>, Uint32);
typedef _PollD = Pointer<Utf8> Function(Pointer<Void>, int);
typedef _FreeC = Void Function(Pointer<Utf8>);
typedef _FreeD = void Function(Pointer<Utf8>);

String _libraryName() => Platform.isWindows
    ? 'fushi_twitch.dll'
    : Platform.isMacOS
    ? 'libfushi_twitch.dylib'
    : 'libfushi_twitch.so';

/// The worker owns the native handle and runs every blocking `ftw_call`, so no
/// command ever blocks the UI isolate. Messages are `(id, jsonText)` in and
/// `(id, decodedJson)` out; the id lets responses be matched without relying
/// on arrival order. `null` in means close, `null` out means closed or failed.
///
/// Besides the cancel entry point, the worker hands the native handle's address
/// to the main isolate, which uses it only for `ftw_poll_events`. That call is
/// thread-safe in the core. The main isolate must stop polling before it asks
/// the worker to close the handle.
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
      out.send(null);
      return;
    }
    final input = ReceivePort();
    out.send((input.sendPort, cancel, handle.address));
    input.listen((dynamic message) {
      if (message == null) {
        close(handle);
        input.close();
        out.send(null);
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
    out.send(null);
  }
}

final class _Bridge {
  _Bridge(this.path);
  final String? path;
  ReceivePort? _port;
  SendPort? _sender;
  Completer<void>? _closed;
  final _pending = <int, Completer<Object?>>{};
  int _nextId = 1, _id = 0, _generation = 0;
  void Function(int, int)? _signal;
  Pointer<Void> _handle = nullptr;
  _PollD? _poll;
  _FreeD? _free;

  bool get started => _sender != null;

  Future<void> start() async {
    final port = ReceivePort();
    _port = port;
    final hello = Completer<Object?>();
    _closed = Completer<void>();
    port.listen((dynamic message) {
      if (!hello.isCompleted) {
        hello.complete(message);
        return;
      }
      if (message == null) {
        _onClosed();
        return;
      }
      final (id, payload) = message as (int, Object?);
      _pending.remove(id)?.complete(payload);
    });
    try {
      await Isolate.spawn(_worker, (
        port.sendPort,
        path,
      ), onExit: port.sendPort);
    } catch (_) {
      port.close();
      _port = null;
      throw const TwitchException('native');
    }
    final first = await hello.future;
    if (first == null) {
      port.close();
      _port = null;
      throw const TwitchException('native');
    }
    final (sender, cancelAddress, handleAddress) =
        first as (SendPort, int, int);
    try {
      final dylib = DynamicLibrary.open(path ?? _libraryName());
      _poll = dylib.lookupFunction<_PollC, _PollD>('ftw_poll_events');
      _free = dylib.lookupFunction<_FreeC, _FreeD>('ftw_free');
    } catch (_) {
      sender.send(null);
      port.close();
      _port = null;
      throw const TwitchException('native');
    }
    _sender = sender;
    _signal = Pointer<NativeFunction<_CancelC>>.fromAddress(
      cancelAddress,
    ).asFunction<void Function(int, int)>();
    _handle = Pointer<Void>.fromAddress(handleAddress);
    try {
      final init = _asJson(await invoke({'op': 'init'}));
      if (init['data'] is! Map || _asJson(init['data'])['abi'] != 1) {
        throw const TwitchException('abi');
      }
      _id = _i(_asJson(init['data'])['id']);
    } catch (_) {
      await close();
      rethrow;
    }
  }

  void _onClosed() {
    for (final waiter in _pending.values) {
      waiter.complete(const {'error': 'closed'});
    }
    _pending.clear();
    final closed = _closed;
    if (closed != null && !closed.isCompleted) closed.complete();
  }

  /// Sends one command and returns the whole envelope (`data` or `error`, plus
  /// the optional credential echo `auth`).
  Future<Map<String, dynamic>> invoke(Map<String, Object?> request) async {
    final sender = _sender;
    if (sender == null) throw const TwitchException('closed');
    final id = _nextId++;
    final waiter = Completer<Object?>();
    _pending[id] = waiter;
    sender.send((id, jsonEncode(request)));
    return _asJson(await waiter.future);
  }

  /// Synchronous, so at most one poll is ever in flight. Returns `null` when the
  /// worker is closed or the core answered with garbage.
  Map<String, dynamic>? poll(int maxEvents) {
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

  Future<void> close() async {
    // Polling stops first: after this line no poll can touch the handle, and the
    // handle is only freed by the worker after the message below.
    _handle = nullptr;
    _poll = null;
    _id = 0;
    final sender = _sender;
    _sender = null;
    if (sender != null) {
      sender.send(null);
      await _closed?.future.timeout(
        const Duration(seconds: 5),
        onTimeout: () {},
      );
    }
    _onClosed();
    _port?.close();
    _port = null;
  }
}
