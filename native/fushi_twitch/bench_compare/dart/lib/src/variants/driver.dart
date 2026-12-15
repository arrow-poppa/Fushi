/// Consumer side of the four transports.
///
/// A [Driver] owns everything the Dart isolate does to receive poll results from one transport:
/// timers, the `ReceivePort`, the FFI calls and the decoding. Every received poll is handed to
/// [DriverEnv.sink] as a [PollRecord]; the driver never interprets the chat items itself.
library;

import 'dart:async';
import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';

import '../common/binary_codec.dart';
import '../common/model.dart';
import '../common/native.dart';

/// The four transports under comparison.
enum VariantId {
  a('A', 'libtransport_a'),
  b('B', 'libtransport_b'),
  b2('B2', 'libtransport_b2'),
  c('C', 'libtransport_c_frb');

  const VariantId(this.label, this.libStem);

  /// Name used in reports.
  final String label;

  /// File name of the transport library without extension.
  final String libStem;

  String get fileName => Platform.isMacOS
      ? '$libStem.dylib'
      : (Platform.isWindows ? '${libStem.substring(3)}.dll' : '$libStem.so');

  static VariantId parse(String text) {
    final wanted = text.toLowerCase();
    for (final v in values) {
      if (v.name == wanted || v.label.toLowerCase() == wanted) return v;
    }
    throw ArgumentError.value(text, 'variant', 'expected one of a, b, b2, c');
  }
}

/// One received poll, with the cost of each stage on the Dart side.
final class PollRecord {
  const PollRecord({
    required this.poll,
    required this.doneUs,
    required this.transportUs,
    required this.copyUs,
    required this.decodeUs,
    required this.bytes,
  });

  final Poll poll;

  /// Benchmark clock when the decoded model was complete in Dart.
  final int doneUs;

  /// A, B, B2: the FFI call. C: Rust hand-over to the Dart stream callback (conversion to the
  /// bridge DTO, serialisation, port hop and Dart-side deserialisation).
  final int transportUs;

  /// Copy of the native buffer into Dart memory (A, B: string; B2: bytes). Zero for C.
  final int copyUs;

  /// A, B: JSON parse into the models. B2: binary decode. C: DTO to model mapping (a cost the
  /// production UI would not pay when consuming the DTOs directly; reported separately).
  final int decodeUs;

  /// Size of the payload as received (UTF-16 code units for JSON text).
  final int bytes;
}

typedef PollSink = void Function(PollRecord record);

/// `int` clamp with an `int` static type.
int clampMs(int value, int low, int high) =>
    value < low ? low : (value > high ? high : value);

/// Everything a driver needs; shared by all variants.
final class DriverEnv {
  const DriverEnv({
    required this.lib,
    required this.ctx,
    required this.maxEvents,
    required this.sink,
    this.intervalMs = 16,
    this.recordStamps = false,
  });

  final BenchLib lib;
  final int ctx;
  final int maxEvents;
  final PollSink sink;

  /// Variant A only: fixed polling interval; `0` follows the hub's `nextPollMs` hint like the
  /// production `TwitchClient` does.
  final int intervalMs;

  /// Keep the native time stamp of every wakeup / stream event (shutdown checks).
  final bool recordStamps;
}

abstract class Driver {
  Driver(this.env);

  final DriverEnv env;

  /// Messages received on the wakeup port (B, B2) or stream events (C).
  int wakeupsReceived = 0;

  /// Timer expirations that ran a poll (A) or a re-poll (B, B2).
  int timerPolls = 0;

  /// Polls that returned no event.
  int emptyPolls = 0;

  /// Native-side post / emit time (benchmark clock, µs) of each wakeup, when recording.
  final List<int> stamps = [];

  /// Native post time to Dart receive time of each wakeup (B, B2), µs.
  final List<int> wakeupLatenciesUs = [];

  /// Set by the shutdown scenario right after the native context was closed: whatever is
  /// still in flight is counted but no longer polled (the context no longer exists).
  bool sourceClosed = false;

  Future<void> start();

  Future<void> stop();

  void deliver(PollRecord record) {
    if (record.poll.events.isEmpty) emptyPolls++;
    env.sink(record);
  }
}

// ------------------------------------------------------------------------------ variant A

/// Variant A: the production design. Poll the C ABI on a Dart timer and parse JSON.
final class TimerPollDriver extends Driver {
  TimerPollDriver(super.env);

  Timer? _timer;
  bool _stopped = false;

  @override
  Future<void> start() async {
    _schedule(1);
  }

  void _schedule(int ms) {
    if (_stopped) return;
    _timer = Timer(Duration(milliseconds: ms), _tick);
  }

  void _tick() {
    if (_stopped || sourceClosed) return;
    timerPolls++;
    final (poll, ffi, copy, decode, bytes) = env.lib.pollJsonDecoded(
      env.ctx,
      env.maxEvents,
    );
    deliver(
      PollRecord(
        poll: poll,
        doneUs: env.lib.nowUs(),
        transportUs: ffi,
        copyUs: copy,
        decodeUs: decode,
        bytes: bytes,
      ),
    );
    _schedule(
      env.intervalMs > 0 ? env.intervalMs : clampMs(poll.nextPollMs, 1, 1000),
    );
  }

  @override
  Future<void> stop() async {
    _stopped = true;
    _timer?.cancel();
    _timer = null;
  }
}

// -------------------------------------------------------------------------- variants B, B2

/// Shared wakeup protocol of B and B2 (see `transport_common/src/driver.rs`).
///
/// Rust posts at most one integer to [ReceivePort] until Dart calls `tx_rearm`. After a poll:
///
/// * the hub still holds data (or the poll was full, or a resync is latched): poll again after
///   the hub's own `nextPollMs` hint. This is what stops a batching window from turning the
///   wakeup into a spin loop, and it never calls `rearm`, so no further wakeup is posted;
/// * the hub is empty: call `rearm`. Rust clears the coalescing flag first and re-checks the
///   queue afterwards, so a message pushed in between is reported with a fresh wakeup.
abstract class WakeupDriver extends Driver {
  WakeupDriver(super.env);

  ReceivePort? _port;
  StreamSubscription<Object?>? _subscription;
  Timer? _timer;
  bool _stopped = false;

  /// One poll through the variant's data plane.
  PollRecord fetch();

  @override
  Future<void> start() async {
    final port = ReceivePort();
    _port = port;
    _subscription = port.listen(_onWakeup);
    final attached = env.lib.attachPort(
      env.ctx,
      NativeApi.postCObject.cast<Void>(),
      port.sendPort.nativePort,
    );
    if (attached == 0) {
      throw StateError('tx_attach_port failed for context ${env.ctx}');
    }
    // Arms the coalescing flag and reports anything queued before the port existed.
    env.lib.rearm(env.ctx);
  }

  void _onWakeup(Object? message) {
    if (_stopped) return;
    wakeupsReceived++;
    if (message is int) {
      wakeupLatenciesUs.add(env.lib.nowUs() - message);
      if (env.recordStamps) stamps.add(message);
    }
    _timer?.cancel();
    _timer = null;
    if (sourceClosed) return;
    _drain();
  }

  void _drain() {
    if (_stopped || sourceClosed) return;
    final record = fetch();
    deliver(record);
    final poll = record.poll;
    final metrics = poll.metrics;
    final full = poll.events.length >= env.maxEvents;
    if (metrics.queueDepth > 0 || metrics.resyncRequired || full) {
      _timer = Timer(
        Duration(milliseconds: full ? 0 : clampMs(poll.nextPollMs, 1, 250)),
        () {
          timerPolls++;
          _drain();
        },
      );
    } else {
      env.lib.rearm(env.ctx);
    }
  }

  @override
  Future<void> stop() async {
    _stopped = true;
    _timer?.cancel();
    _timer = null;
    await _subscription?.cancel();
    _port?.close();
    _port = null;
  }
}

/// Variant B: coalesced wakeup, JSON drain.
final class PortJsonDriver extends WakeupDriver {
  PortJsonDriver(super.env);

  @override
  PollRecord fetch() {
    final (poll, ffi, copy, decode, bytes) = env.lib.pollJsonDecoded(
      env.ctx,
      env.maxEvents,
    );
    return PollRecord(
      poll: poll,
      doneUs: env.lib.nowUs(),
      transportUs: ffi,
      copyUs: copy,
      decodeUs: decode,
      bytes: bytes,
    );
  }
}

/// Variant B2: coalesced wakeup, typed poll, compact binary frame.
///
/// The native buffer is copied into a Dart `Uint8List` and freed before decoding starts (see
/// `BenchLib.pollBinary`); no view of native memory survives the call.
final class PortBinaryDriver extends WakeupDriver {
  PortBinaryDriver(super.env);

  @override
  PollRecord fetch() {
    final (bytes, ffi, copy) = env.lib.pollBinary(env.ctx, env.maxEvents);
    if (bytes.isEmpty) {
      throw StateError('tx_poll_bin returned no buffer for context ${env.ctx}');
    }
    final t0 = env.lib.nowUs();
    final poll = decodePoll(bytes);
    final t1 = env.lib.nowUs();
    return PollRecord(
      poll: poll,
      doneUs: t1,
      transportUs: ffi,
      copyUs: copy,
      decodeUs: t1 - t0,
      bytes: bytes.length,
    );
  }
}
