/// Shared plumbing of the worker scenarios.
library;

import 'dart:io';

import '../common/metrics.dart';
import '../common/native.dart';
import '../variants/driver.dart';

/// Builds the driver of `variant` (`libPath` is the transport library it runs on).
typedef DriverFactory =
    Driver Function(VariantId variant, DriverEnv env, String libPath);

/// Everything a scenario needs to run one variant inside this process.
final class WorkerEnv {
  WorkerEnv({
    required this.variant,
    required this.libPath,
    required this.factory,
    required this.seed,
    this.vmProbe = false,
  }) : lib = BenchLib(libPath);

  final VariantId variant;
  final String libPath;
  final DriverFactory factory;
  final int seed;

  /// Sample the Dart heap through the VM service (needs `--enable-vm-service`).
  final bool vmProbe;

  final BenchLib lib;

  Driver makeDriver(
    int ctx,
    PollSink sink, {
    int maxEvents = 64,
    int intervalMs = 16,
    bool recordStamps = false,
  }) => factory(
    variant,
    DriverEnv(
      lib: lib,
      ctx: ctx,
      maxEvents: maxEvents,
      sink: sink,
      intervalMs: intervalMs,
      recordStamps: recordStamps,
    ),
    libPath,
  );
}

/// Named pass / fail assertions of a scenario.
final class Checks {
  final List<Map<String, Object?>> items = [];

  bool get ok => items.every((c) => c['ok'] == true);

  void expect(String name, bool condition, [String detail = '']) {
    items.add({'name': name, 'ok': condition, 'detail': detail});
  }

  List<Map<String, Object?>> toJson() => items;
}

/// Polls `condition` every few milliseconds on the event loop; `false` after `timeout`.
Future<bool> waitUntil(
  bool Function() condition, {
  Duration timeout = const Duration(seconds: 10),
  Duration step = const Duration(milliseconds: 5),
}) async {
  final deadline = Stopwatch()..start();
  while (!condition()) {
    if (deadline.elapsed > timeout) return false;
    await Future<void>.delayed(step);
  }
  return true;
}

/// Blocks the isolate's event loop (a consumer that is not draining) for `duration`.
void stallEventLoop(Duration duration) {
  final watch = Stopwatch()..start();
  while (watch.elapsed < duration) {
    // Busy wait on purpose: nothing may run on this isolate meanwhile.
  }
}

/// Tiny deterministic generator for scenario choices (not for the corpus).
final class SplitMix {
  SplitMix(this._state);

  int _state;

  int next() {
    _state = (_state + 0x1E3779B97F4A7C15) & 0x7FFFFFFFFFFFFFFF;
    var z = _state;
    z = ((z ^ (z >> 30)) * 0x3F58476D1CE4E5B9) & 0x7FFFFFFFFFFFFFFF;
    z = ((z ^ (z >> 27)) * 0x14D049BB133111EB) & 0x7FFFFFFFFFFFFFFF;
    return z ^ (z >> 31);
  }

  int below(int bound) => next() % bound;
}

/// `/proc` reading plus a settle delay, so thread and memory numbers are not mid-teardown.
Future<ProcSample> settledProc([
  Duration settle = const Duration(milliseconds: 300),
]) async {
  await Future<void>.delayed(settle);
  return readProc();
}

void logLine(String text) => stderr.writeln(text);
