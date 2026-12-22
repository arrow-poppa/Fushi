/// `dart:ffi` bindings of the `bc_*` control ABI and the per-variant `tx_*` data ABI exported
/// by the `bench_compare` transport libraries (see `transport_common/src/abi.rs`).
library;

import 'dart:convert';
import 'dart:ffi';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';

import 'model.dart';

typedef _U64 = Uint64 Function();
typedef _CtxVoid = Void Function(Uint64);
typedef _CtxVoidD = void Function(int);
typedef _CtxU32 = Uint32 Function(Uint64);
typedef _CtxU32D = int Function(int);
typedef _CtxStr = Pointer<Utf8> Function(Uint64);
typedef _CtxStrD = Pointer<Utf8> Function(int);

/// Arguments of `bc_open`.
final class OpenArgs {
  const OpenArgs({
    required this.queueCapacity,
    required this.retainedCapacity,
    required this.windowMs,
    required this.seed,
    this.unclamped = false,
  });

  final int queueCapacity, retainedCapacity, windowMs, seed;

  /// Keep `windowMs` as given (so `0` is possible) instead of the production clamp [16, 50].
  final bool unclamped;
}

final class BenchLib {
  BenchLib(this.path) : _lib = DynamicLibrary.open(path);

  final String path;
  final DynamicLibrary _lib;

  late final int Function() nowUs = _lib.lookupFunction<_U64, int Function()>(
    'bc_now_us',
  );

  late final int Function(int, int, int, int, int) _open = _lib
      .lookupFunction<
        Uint64 Function(Uint32, Uint32, Uint32, Uint64, Uint32),
        int Function(int, int, int, int, int)
      >('bc_open');

  late final _CtxU32D close = _lib.lookupFunction<_CtxU32, _CtxU32D>(
    'bc_close',
  );
  late final void Function(int, int) setActive = _lib
      .lookupFunction<Void Function(Uint64, Uint32), void Function(int, int)>(
        'bc_set_active',
      );
  late final int Function(int, int) goldenPhase = _lib
      .lookupFunction<Uint32 Function(Uint64, Uint32), int Function(int, int)>(
        'bc_golden_phase',
      );
  late final int Function(int, int, int, int, int, int) _producerStart = _lib
      .lookupFunction<
        Uint32 Function(Uint64, Uint32, Uint32, Uint32, Uint64, Uint32),
        int Function(int, int, int, int, int, int)
      >('bc_producer_start');
  late final int Function(int, int, int, int) staggeredStart = _lib
      .lookupFunction<
        Uint32 Function(Uint64, Uint32, Uint32, Uint64),
        int Function(int, int, int, int)
      >('bc_staggered_start');
  late final _CtxVoidD producerStop = _lib.lookupFunction<_CtxVoid, _CtxVoidD>(
    'bc_producer_stop',
  );
  late final _CtxU32D producerRunning = _lib.lookupFunction<_CtxU32, _CtxU32D>(
    'bc_producer_running',
  );
  late final int Function(int, int) pushBurst = _lib
      .lookupFunction<Uint32 Function(Uint64, Uint32), int Function(int, int)>(
        'bc_push_burst',
      );
  late final int Function(int) beginSession = _lib
      .lookupFunction<Uint64 Function(Uint64), int Function(int)>(
        'bc_begin_session',
      );
  late final _CtxVoidD endSession = _lib.lookupFunction<_CtxVoid, _CtxVoidD>(
    'bc_end_session',
  );
  late final _CtxStrD _statsJson = _lib.lookupFunction<_CtxStr, _CtxStrD>(
    'bc_stats_json',
  );
  late final Pointer<Utf8> Function(int, int) _sampleSummary = _lib
      .lookupFunction<
        Pointer<Utf8> Function(Uint64, Uint32),
        Pointer<Utf8> Function(int, int)
      >('bc_sample_summary_json');
  late final _CtxVoidD samplesReset = _lib.lookupFunction<_CtxVoid, _CtxVoidD>(
    'bc_samples_reset',
  );
  late final Pointer<Utf8> Function() _allocJson = _lib
      .lookupFunction<Pointer<Utf8> Function(), Pointer<Utf8> Function()>(
        'bc_alloc_json',
      );
  late final void Function(Pointer<Utf8>) _freeStr = _lib
      .lookupFunction<
        Void Function(Pointer<Utf8>),
        void Function(Pointer<Utf8>)
      >('bc_free_str');

  // ----- data plane (present only in the variants that export it)

  late final Pointer<Utf8> Function(int, int) pollJson = _lib
      .lookupFunction<
        Pointer<Utf8> Function(Uint64, Uint32),
        Pointer<Utf8> Function(int, int)
      >('tx_poll_json');
  late final Pointer<Uint8> Function(int, int, Pointer<Uint64>) pollBin = _lib
      .lookupFunction<
        Pointer<Uint8> Function(Uint64, Uint32, Pointer<Uint64>),
        Pointer<Uint8> Function(int, int, Pointer<Uint64>)
      >('tx_poll_bin');
  late final void Function(Pointer<Uint8>, int) freeBin = _lib
      .lookupFunction<
        Void Function(Pointer<Uint8>, Uint64),
        void Function(Pointer<Uint8>, int)
      >('tx_free_bin');
  late final int Function(int, Pointer<Void>, int) attachPort = _lib
      .lookupFunction<
        Uint32 Function(Uint64, Pointer<Void>, Int64),
        int Function(int, Pointer<Void>, int)
      >('tx_attach_port');
  late final _CtxVoidD rearm = _lib.lookupFunction<_CtxVoid, _CtxVoidD>(
    'tx_rearm',
  );

  // ----- helpers

  int open(OpenArgs a) => _open(
    a.queueCapacity,
    a.retainedCapacity,
    a.windowMs,
    a.seed,
    a.unclamped ? 1 : 0,
  );

  /// Starts the rate producer: `rate` msg/s sustained (`burstOnMs == 0`) or in waves of
  /// `burstOnMs` on / `burstOffMs` off; `retainedEvery` adds a deletion after every N-th
  /// message (0 = none); `total` stops after that many messages (0 = until stopped).
  bool producerStart(
    int ctx,
    int rate, {
    int burstOnMs = 0,
    int burstOffMs = 0,
    int total = 0,
    int retainedEvery = 0,
  }) =>
      _producerStart(ctx, rate, burstOnMs, burstOffMs, total, retainedEvery) !=
      0;

  String _takeString(Pointer<Utf8> pointer) {
    if (pointer == nullptr) return '{}';
    final text = pointer.toDartString();
    _freeStr(pointer);
    return text;
  }

  Map<String, dynamic> stats(int ctx) =>
      jsonDecode(_takeString(_statsJson(ctx))) as Map<String, dynamic>;

  /// Summary of the Rust-side per-poll samples (`kind` 0 = hub poll, 1 = encode), nanoseconds.
  Map<String, dynamic> sampleSummary(int ctx, int kind) =>
      jsonDecode(_takeString(_sampleSummary(ctx, kind)))
          as Map<String, dynamic>;

  Map<String, dynamic> processAlloc() =>
      jsonDecode(_takeString(_allocJson())) as Map<String, dynamic>;

  /// One JSON poll: `(text, ffiMicros, copyMicros)`. The native string is copied into a Dart
  /// string and freed before this returns.
  (String, int, int) pollJsonText(int ctx, int maxEvents) {
    final t0 = nowUs();
    final pointer = pollJson(ctx, maxEvents);
    final t1 = nowUs();
    final text = _takeString(pointer);
    return (text, t1 - t0, nowUs() - t1);
  }

  /// One binary poll: `(bytes, ffiMicros, copyMicros)`. The bytes are copied into a fresh
  /// Dart-owned `Uint8List` BEFORE the native buffer is freed, without using `Pointer.asTypedList`.
  (Uint8List, int, int) pollBinary(int ctx, int maxEvents) {
    final length = calloc<Uint64>();
    try {
      final t0 = nowUs();
      final pointer = pollBin(ctx, maxEvents, length);
      final t1 = nowUs();
      if (pointer == nullptr) return (Uint8List(0), t1 - t0, 0);
      final n = length.value;
      final copy = Uint8List(n);
      final words = n ~/ 8;
      if (words > 0 && (pointer.address & 7) == 0) {
        final src64 = pointer.cast<Uint64>();
        final dst64 = copy.buffer.asUint64List(0, words);
        for (var i = 0; i < words; i++) {
          dst64[i] = src64[i];
        }
        for (var i = words * 8; i < n; i++) {
          copy[i] = pointer[i];
        }
      } else {
        for (var i = 0; i < n; i++) {
          copy[i] = pointer[i];
        }
      }
      freeBin(pointer, n);
      return (copy, t1 - t0, nowUs() - t1);
    } finally {
      calloc.free(length);
    }
  }

  /// Poll result of the variants that ship JSON: `(poll, ffiMicros, copyMicros, decodeMicros,
  /// bytes)`.
  (Poll, int, int, int, int) pollJsonDecoded(int ctx, int maxEvents) {
    final (text, ffi, copy) = pollJsonText(ctx, maxEvents);
    final t0 = nowUs();
    final poll = Poll.fromJson(jsonDecode(text) as Json);
    return (poll, ffi, copy, nowUs() - t0, text.length);
  }
}
