/// Stress and correctness scenarios: paused consumer, burst waves, lost wakeups, recovery after
/// a resync and reopen, concurrent shutdown. Each one returns named pass / fail checks; the
/// orchestrator turns a failed check into a non-zero exit code.
library;

import 'dart:typed_data';

import '../common/metrics.dart';
import '../common/native.dart';
import '../variants/driver.dart';
import 'collector.dart';
import 'support.dart';

int _i(Map<String, dynamic> map, String key) => (map[key] as num).toInt();

/// Memory growth allowed while the consumer is stalled (the queues are bounded, so this is
/// generous; an unbounded buffer would exceed it within a second at 1000 msg/s).
const int _stallGrowthLimitKb = 64 * 1024;

/// Allocator noise tolerated in the second half of the shutdown cycles (a per-cycle leak of
/// 3 KiB or more would exceed it over ten cycles).
const int _liveBytesNoise = 32 * 1024;

/// Sink so the AOT compiler cannot elide [_nudgeDartGc] allocations.
int _nudgeDartGcSink = 0;

/// Allocates and discards short-lived Dart-heap buffers (0 bytes in Rust) so
/// the Dart VM runs GC finalizers on unreachable `ExternalTypedData` buffers
/// (such as FRB's `allo-isolate` zero-copy `Vec<u8>` frames) before reading
/// Rust's global allocator counter. True Rust leaks remain uncollected.
Future<void> _nudgeDartGc() async {
  final ring = List<Uint8List?>.filled(16, null);
  for (var i = 0; i < 96; i++) {
    final chunk = Uint8List(512 * 1024);
    chunk[0] = i & 0xFF;
    ring[i & 15] = chunk;
    _nudgeDartGcSink ^= chunk[0];
  }
  ring.fillRange(0, ring.length, null);
  await Future<void>.delayed(const Duration(milliseconds: 50));
}

// ------------------------------------------------------------------------------- paused

/// A consumer that stops draining for 750 ms while 1000 msg/s keep arriving
/// (`queue_capacity = 64`, `retained_capacity = 16`).
Future<Map<String, Object?>> runPaused(WorkerEnv env) async {
  final lib = env.lib;
  final checks = Checks();
  final ctx = lib.open(
    OpenArgs(
      queueCapacity: 64,
      retainedCapacity: 16,
      windowMs: 16,
      seed: env.seed,
      unclamped: false,
    ),
  );
  final collector = Collector(lib);
  final driver = env.makeDriver(ctx, collector.onPoll);
  final before = readProc();
  final sampler = PeakSampler()..start();
  await driver.start();
  // A deletion every 10 messages: retained overflow is what raises `resyncRequired`.
  lib.producerStart(ctx, 1000, retainedEvery: 10);
  await Future<void>.delayed(const Duration(milliseconds: 300));

  final statsBefore = lib.stats(ctx);
  final deliveredBefore = collector.messages;
  stallEventLoop(const Duration(milliseconds: 750));
  // Still no Dart callback has run: this is exactly what the consumer would see on resume.
  final statsStall = lib.stats(ctx);
  checks.expect(
    'the consumer really stalled',
    collector.messages == deliveredBefore,
    'messages before ${deliveredBefore} after ${collector.messages}',
  );
  final postedDuringStall =
      _i(statsStall, 'wakeups_posted') - _i(statsBefore, 'wakeups_posted');
  switch (env.variant) {
    case VariantId.b || VariantId.b2:
      checks.expect(
        'at most one wakeup posted during the stall (coalescing)',
        postedDuringStall <= 1,
        'posted $postedDuringStall, coalesced '
            '${_i(statsStall, 'wakeups_coalesced') - _i(statsBefore, 'wakeups_coalesced')}',
      );
    case VariantId.c:
      checks.expect(
        'at most one batch in flight (credit gate)',
        _i(statsStall, 'max_in_flight') <= 1,
        'max_in_flight ${_i(statsStall, 'max_in_flight')}',
      );
      checks.expect(
        'the emitter waited for the credit',
        _i(statsStall, 'credit_waits') > 0,
        'credit_waits ${_i(statsStall, 'credit_waits')}',
      );
    case VariantId.a:
      break;
  }
  checks.expect(
    'the hub shed messages while the consumer was away',
    _i(statsStall, 'dropped_messages') > 0,
    'dropped_messages ${_i(statsStall, 'dropped_messages')}',
  );

  final resynced = await waitUntil(
    () => collector.resyncEvents >= 1,
    timeout: const Duration(seconds: 5),
  );
  checks.expect('resyncRequired delivered on resume', resynced);

  lib.producerStop(ctx);
  final drained = await waitUntil(() {
    final s = lib.stats(ctx);
    return _i(s, 'queue_depth') == 0 &&
        !(s['resync_required'] as bool) &&
        _i(s, 'in_flight') == 0;
  }, timeout: const Duration(seconds: 5));
  checks.expect('backlog drained and resync latch cleared', drained);

  // Recovery: a clean burst that fits the queue must arrive complete, without new drops.
  final droppedBefore = _i(lib.stats(ctx), 'dropped_messages');
  final resyncsBefore = collector.resyncEvents;
  final messagesBefore = collector.messages;
  lib.pushBurst(ctx, 40);
  final recovered = await waitUntil(
    () => collector.messages >= messagesBefore + 40,
    timeout: const Duration(seconds: 5),
  );
  checks.expect('all 40 messages after the recovery were delivered', recovered);
  checks.expect(
    'no new drop or resync after the recovery',
    _i(lib.stats(ctx), 'dropped_messages') == droppedBefore &&
        collector.resyncEvents == resyncsBefore,
  );

  sampler.stop();
  final end = lib.stats(ctx);
  checks.expect(
    'RSS stayed bounded during the stall',
    sampler.peakRssKb - before.rssKb < _stallGrowthLimitKb,
    'growth ${sampler.peakRssKb - before.rssKb} kB',
  );
  checks.expect(
    'PSS stayed bounded during the stall',
    sampler.peakPssKb - before.pssKb < _stallGrowthLimitKb,
    'growth ${sampler.peakPssKb - before.pssKb} kB',
  );
  await driver.stop();
  lib.close(ctx);
  return {
    'scenario': 'paused',
    'variant': env.variant.label,
    'ok': checks.ok,
    'checks': checks.toJson(),
    'stall_ms': 750,
    'posted_during_stall': postedDuringStall,
    'max_in_flight': _i(end, 'max_in_flight'),
    'credit_waits': _i(end, 'credit_waits'),
    'dropped_messages': _i(end, 'dropped_messages'),
    'dropped_retained': _i(end, 'dropped_retained'),
    'resync_epochs': _i(end, 'resync_epochs'),
    'max_queue_depth': _i(end, 'max_queue_depth'),
    'rss_growth_kb': sampler.peakRssKb - before.rssKb,
    'pss_growth_kb': sampler.peakPssKb - before.pssKb,
    ...collector.toJson(),
  };
}

// ---------------------------------------------------------------------------- burstwaves

/// Waves between silence and 1000 msg/s; then a synchronous burst larger than the queue.
Future<Map<String, Object?>> runBurstWaves(WorkerEnv env) async {
  final lib = env.lib;
  final checks = Checks();
  final ctx = lib.open(
    OpenArgs(
      queueCapacity: 512,
      retainedCapacity: 128,
      windowMs: 16,
      seed: env.seed,
      unclamped: false,
    ),
  );
  final collector = Collector(lib);
  final driver = env.makeDriver(ctx, collector.onPoll);
  await driver.start();

  // 250 ms on / 250 ms off: 250 messages per wave, below the queue capacity.
  lib.producerStart(ctx, 1000, burstOnMs: 250, burstOffMs: 250);
  await Future<void>.delayed(const Duration(milliseconds: 3000));
  lib.producerStop(ctx);
  final pushedWaves = _i(lib.stats(ctx), 'pushed');
  final wavesDone = await waitUntil(
    () =>
        collector.messages + _i(lib.stats(ctx), 'dropped_messages') >=
        pushedWaves,
    timeout: const Duration(seconds: 5),
  );
  checks.expect('waves fully accounted for', wavesDone);
  checks.expect(
    'waves below the queue capacity were delivered without a drop',
    collector.messages == pushedWaves &&
        _i(lib.stats(ctx), 'dropped_messages') == 0,
    'pushed $pushedWaves delivered ${collector.messages} '
        'dropped ${_i(lib.stats(ctx), 'dropped_messages')}',
  );

  // One synchronous spike far above the capacity: the hub sheds the oldest, nothing strands.
  final messagesBefore = collector.messages;
  final pushedBefore = _i(lib.stats(ctx), 'pushed');
  final droppedBefore = _i(lib.stats(ctx), 'dropped_messages');
  lib.pushBurst(ctx, 2000);
  final quiet = await waitUntil(
    () =>
        _i(lib.stats(ctx), 'queue_depth') == 0 &&
        collector.messages -
                messagesBefore +
                (_i(lib.stats(ctx), 'dropped_messages') - droppedBefore) ==
            2000,
    timeout: const Duration(seconds: 5),
  );
  final end = lib.stats(ctx);
  checks.expect(
    'spike: delivered + dropped == pushed and the queue is empty',
    quiet,
    'pushed ${_i(end, 'pushed') - pushedBefore} delivered ${collector.messages - messagesBefore} '
        'dropped ${_i(end, 'dropped_messages') - droppedBefore} depth ${_i(end, 'queue_depth')}',
  );
  checks.expect(
    'spike: the hub shed messages',
    _i(end, 'dropped_messages') - droppedBefore > 0,
  );
  await driver.stop();
  lib.close(ctx);
  return {
    'scenario': 'burstwaves',
    'variant': env.variant.label,
    'ok': checks.ok,
    'checks': checks.toJson(),
    'pushed_waves': pushedWaves,
    'max_queue_depth': _i(end, 'max_queue_depth'),
    'dropped_messages': _i(end, 'dropped_messages'),
    'wakeups_posted': _i(end, 'wakeups_posted'),
    'wakeups_coalesced': _i(end, 'wakeups_coalesced'),
    'rearm_reposts': _i(end, 'rearm_reposts'),
    ...collector.toJson(),
  };
}

// --------------------------------------------------------------------------- lostwakeup

/// 2000 single-message arrivals separated by sub-millisecond random gaps. The consumer polls
/// right after every wakeup and re-arms, which is exactly the window in which a lost wakeup
/// would strand a message. Every message must arrive and nothing may stay queued.
Future<Map<String, Object?>> runLostWakeup(WorkerEnv env) async {
  const count = 2000;
  final lib = env.lib;
  final checks = Checks();
  final ctx = lib.open(
    OpenArgs(
      queueCapacity: 4096,
      retainedCapacity: 256,
      windowMs: 0,
      seed: env.seed,
      unclamped: true,
    ),
  );
  final collector = Collector(lib);
  final driver = env.makeDriver(ctx, collector.onPoll);
  await driver.start();
  final started = lib.staggeredStart(ctx, count, 900, env.seed);
  checks.expect('staggered producer started', started != 0);
  final finished = await waitUntil(
    () => lib.producerRunning(ctx) == 0,
    timeout: const Duration(seconds: 10),
  );
  checks.expect('producer finished', finished);
  final delivered = await waitUntil(
    () => collector.messages >= count,
    timeout: const Duration(seconds: 5),
  );
  await Future<void>.delayed(const Duration(milliseconds: 200));
  final end = lib.stats(ctx);
  final stranded =
      _i(end, 'pushed') - collector.messages - _i(end, 'dropped_messages');
  checks.expect(
    '100% of $count messages delivered',
    delivered && collector.messages == count,
  );
  checks.expect(
    'no message stranded in the hub',
    stranded == 0 && _i(end, 'queue_depth') == 0,
    'stranded $stranded depth ${_i(end, 'queue_depth')}',
  );
  checks.expect('nothing dropped', _i(end, 'dropped_messages') == 0);
  await driver.stop();
  lib.close(ctx);
  return {
    'scenario': 'lostwakeup',
    'variant': env.variant.label,
    'ok': checks.ok,
    'checks': checks.toJson(),
    'messages': count,
    'stranded': stranded,
    'wakeups_posted': _i(end, 'wakeups_posted'),
    'wakeups_coalesced': _i(end, 'wakeups_coalesced'),
    'rearm_reposts': _i(end, 'rearm_reposts'),
    'wakeups_received': driver.wakeupsReceived,
    'wakeup_latency_us': summarize(driver.wakeupLatenciesUs),
    ...collector.toJson(),
  };
}

// ------------------------------------------------------------------------------ reopen

/// Recovery after a resync and a close: a second context in the same process must start
/// clean, and the stale id of the first must be inert.
Future<Map<String, Object?>> runReopen(WorkerEnv env) async {
  final lib = env.lib;
  final checks = Checks();
  final first = lib.open(
    OpenArgs(
      queueCapacity: 8,
      retainedCapacity: 4,
      windowMs: 16,
      seed: env.seed,
      unclamped: false,
    ),
  );
  final firstCollector = Collector(lib);
  final firstDriver = env.makeDriver(first, firstCollector.onPoll);
  await firstDriver.start();
  lib.producerStart(first, 1000, retainedEvery: 1, total: 400);
  stallEventLoop(const Duration(milliseconds: 150));
  final resynced = await waitUntil(
    () => firstCollector.resyncEvents >= 1,
    timeout: const Duration(seconds: 5),
  );
  checks.expect('first context raised a resync', resynced);
  lib.producerStop(first);
  lib.endSession(first);
  await Future<void>.delayed(const Duration(milliseconds: 100));
  await firstDriver.stop();
  checks.expect('first context closed', lib.close(first) != 0);
  checks.expect('closing twice is harmless', lib.close(first) == 0);
  checks.expect('stale id is inert', lib.pushBurst(first, 5) == 0);

  final second = lib.open(
    OpenArgs(
      queueCapacity: 256,
      retainedCapacity: 64,
      windowMs: 16,
      seed: env.seed,
      unclamped: false,
    ),
  );
  checks.expect('a new id was issued', second != first);
  final collector = Collector(lib);
  final driver = env.makeDriver(second, collector.onPoll);
  await driver.start();
  lib.pushBurst(second, 100);
  final delivered = await waitUntil(
    () => collector.messages >= 100,
    timeout: const Duration(seconds: 5),
  );
  await Future<void>.delayed(const Duration(milliseconds: 150));
  final end = lib.stats(second);
  checks.expect(
    'all 100 messages of the new context delivered',
    delivered && collector.messages == 100,
  );
  checks.expect(
    'new context is clean (no resync, no drop)',
    collector.resyncEvents == 0 && _i(end, 'dropped_messages') == 0,
  );
  await driver.stop();
  lib.close(second);
  return {
    'scenario': 'reopen',
    'variant': env.variant.label,
    'ok': checks.ok,
    'checks': checks.toJson(),
    'first_resync_events': firstCollector.resyncEvents,
    ...collector.toJson(),
  };
}

// ----------------------------------------------------------------------------- shutdown

/// Closes the context while the producer thread is still pushing, 20 times per variant.
///
/// After `bc_close` returns, no wakeup may be posted and no batch may be emitted: every time
/// stamp the driver received must be at or before the moment `bc_close` returned. Threads and
/// the Rust heap must settle back to where they were.
Future<Map<String, Object?>> runShutdown(
  WorkerEnv env, {
  int cycles = 20,
}) async {
  final lib = env.lib;
  final checks = Checks();
  final random = SplitMix(env.seed);
  final errors = <String>[];
  var lateCount = 0;
  var received = 0;

  Future<void> cycle() async {
    final ctx = lib.open(
      OpenArgs(
        queueCapacity: 256,
        retainedCapacity: 64,
        windowMs: 16,
        seed: env.seed,
        unclamped: false,
      ),
    );
    final collector = Collector(lib);
    final driver = env.makeDriver(ctx, collector.onPoll, recordStamps: true);
    try {
      await driver.start();
      lib.producerStart(ctx, 1000);
      await Future<void>.delayed(Duration(milliseconds: 5 + random.below(25)));
      lib.close(ctx);
      driver.sourceClosed = true;
      final closedAtUs = lib.nowUs();
      await Future<void>.delayed(const Duration(milliseconds: 60));
      received += driver.wakeupsReceived;
      lateCount += driver.stamps.where((stamp) => stamp > closedAtUs).length;
    } on Object catch (error) {
      errors.add('$error');
    } finally {
      try {
        await driver.stop();
      } on Object catch (error) {
        errors.add('stop: $error');
      }
    }
  }

  // One cycle outside the measurement: lazy runtimes and caches create their threads here.
  await cycle();
  lateCount = 0;
  received = 0;
  errors.clear();
  final baseline = await settledProc();
  final namedBaseline = threadNames();
  final allocBaselinePreGc = lib.processAlloc();
  await _nudgeDartGc();
  final allocBaseline = lib.processAlloc();
  final half = cycles ~/ 2;
  for (var i = 0; i < half; i++) {
    await cycle();
  }
  final allocMidPreGc = lib.processAlloc();
  await _nudgeDartGc();
  final allocMid = lib.processAlloc();
  for (var i = half; i < cycles; i++) {
    await cycle();
  }
  final settled = await settledProc(const Duration(milliseconds: 500));
  final namedEnd = threadNames();
  final allocEndPreGc = lib.processAlloc();
  await _nudgeDartGc();
  final allocEnd = lib.processAlloc();
  final liveGrowthPreGc =
      _i(allocEndPreGc, 'live_bytes') - _i(allocBaselinePreGc, 'live_bytes');
  final liveGrowthSecondHalfPreGc =
      _i(allocEndPreGc, 'live_bytes') - _i(allocMidPreGc, 'live_bytes');
  final liveGrowth =
      _i(allocEnd, 'live_bytes') - _i(allocBaseline, 'live_bytes');
  // The second half only: capacity growth of registries happens in the warm-up and the first
  // cycles, a real per-cycle leak keeps growing.
  final liveGrowthSecondHalf =
      _i(allocEnd, 'live_bytes') - _i(allocMid, 'live_bytes');
  final activeContextsAfter = _i(allocEnd, 'active_contexts');

  checks.expect(
    'no exception in $cycles cycles',
    errors.isEmpty,
    errors.join('; '),
  );
  if (env.variant != VariantId.a) {
    checks.expect(
      'no notification after bc_close returned',
      lateCount == 0,
      '$lateCount late of $received received',
    );
  }
  // Exact accounting of the threads this benchmark creates: one named producer thread per
  // context, and the shared bridge runtime (variant C), which exists from the warm-up cycle on.
  // The total OS thread count includes Dart VM helper threads whose number is not ours to
  // control, so it is reported, not asserted.
  checks.expect(
    'no producer thread left behind',
    (namedEnd['bench-producer'] ?? 0) == 0,
    'bench-producer threads: ${namedEnd['bench-producer'] ?? 0}',
  );
  checks.expect(
    'the bridge runtime threads did not grow',
    (namedEnd['bench-frb'] ?? 0) == (namedBaseline['bench-frb'] ?? 0),
    'bench-frb threads: ${namedBaseline['bench-frb'] ?? 0} -> ${namedEnd['bench-frb'] ?? 0}',
  );
  checks.expect(
    'Rust live bytes settled (second half of the cycles)',
    liveGrowthSecondHalf <= _liveBytesNoise,
    'post-GC second half grew $liveGrowthSecondHalf bytes, all cycles $liveGrowth bytes '
        '(pre-GC second half $liveGrowthSecondHalfPreGc, all $liveGrowthPreGc bytes)',
  );
  checks.expect(
    'no benchmark context left registered',
    activeContextsAfter == 0,
    'active_contexts: $activeContextsAfter',
  );
  return {
    'scenario': 'shutdown',
    'variant': env.variant.label,
    'ok': checks.ok,
    'checks': checks.toJson(),
    'cycles': cycles,
    'late_notifications': lateCount,
    'notifications_received': received,
    'os_threads_baseline': baseline.threads,
    'os_threads_after': settled.threads,
    'named_threads_baseline': namedBaseline,
    'named_threads_after': namedEnd,
    'rust_live_bytes_growth': liveGrowth,
    'rust_live_bytes_growth_second_half': liveGrowthSecondHalf,
    'rust_live_bytes_growth_pre_gc': liveGrowthPreGc,
    'rust_live_bytes_growth_second_half_pre_gc': liveGrowthSecondHalfPreGc,
    'active_contexts_after': activeContextsAfter,
    'errors': errors,
  };
}
