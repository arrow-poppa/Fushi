/// `bench`: one measurement cell (variant x batching window x polling interval x load).
///
/// Every cell runs in its own worker process so RSS, PSS, CPU time and thread counts belong to
/// that transport alone. The producer is a native thread inside the same library (no Dart
/// work, no socket), so the cell measures the transport and not a mock.
library;

import 'dart:async';

import '../common/metrics.dart';
import '../common/native.dart';
import '../variants/driver.dart';
import 'collector.dart';
import 'support.dart';

/// Load shapes of the comparison.
///
/// * `idle`: nothing is pushed; measures the cost of waiting.
/// * `sustained`: `rate` msg/s, evenly spaced.
/// * `burst`: `rate` msg/s for 100 ms, then 400 ms of silence.
const int burstOnMs = 100;
const int burstOffMs = 400;

Future<Map<String, Object?>> runBench(
  WorkerEnv env,
  Map<String, Object?> params,
) async {
  final lib = env.lib;
  final checks = Checks();
  final load = params['load']! as String;
  final rate = (params['rate'] as num?)?.toInt() ?? 0;
  final window = (params['window']! as num).toInt();
  final interval = (params['interval'] as num?)?.toInt() ?? 16;
  final measureMs = ((params['seconds']! as num) * 1000).round();
  final warmupMs =
      (params['warmup_ms'] as num?)?.toInt() ?? (load == 'idle' ? 300 : 500);

  final ctx = lib.open(
    OpenArgs(
      queueCapacity: 1024,
      retainedCapacity: 256,
      windowMs: window,
      seed: env.seed,
      unclamped: window == 0,
    ),
  );
  checks.expect('context opened', ctx != 0);

  final collector = Collector(lib);
  final driver = env.makeDriver(ctx, collector.onPoll, intervalMs: interval);

  final before = readProc();
  final allocBefore = lib.processAlloc();
  final sampler = PeakSampler()..start();
  VmHeapProbe? probe;
  Timer? probeTimer;
  if (env.vmProbe) {
    probe = await VmHeapProbe.connect();
    final active = probe;
    if (active != null) {
      probeTimer = Timer.periodic(const Duration(milliseconds: 250), (_) {
        unawaited(active.sample().then((_) {}, onError: (Object _) {}));
      });
    }
  }

  await driver.start();
  if (load != 'idle') {
    final started = lib.producerStart(
      ctx,
      rate,
      burstOnMs: load == 'burst' ? burstOnMs : 0,
      burstOffMs: load == 'burst' ? burstOffMs : 0,
    );
    checks.expect('producer started', started);
  }
  await Future<void>.delayed(Duration(milliseconds: warmupMs));

  // ---- measurement window
  collector.resetSamples();
  collector.recording = true;
  lib.samplesReset(ctx);
  final cpu0 = readProc();
  final stats0 = lib.stats(ctx);
  final dartPolls0 = collector.polls;
  final timerPolls0 = driver.timerPolls;
  final wakeupsReceived0 = driver.wakeupsReceived;
  final emptyPolls0 = driver.emptyPolls;
  final t0 = lib.nowUs();
  await Future<void>.delayed(Duration(milliseconds: measureMs));
  final t1 = lib.nowUs();
  final cpu1 = readProc();
  final stats1 = lib.stats(ctx);
  collector.recording = false;
  final dartPolls = collector.polls - dartPolls0;
  final timerPolls = driver.timerPolls - timerPolls0;
  final wakeupsReceived = driver.wakeupsReceived - wakeupsReceived0;
  final emptyPolls = driver.emptyPolls - emptyPolls0;
  final hubPoll = nsSummaryToUs(lib.sampleSummary(ctx, 0));
  final encode = nsSummaryToUs(lib.sampleSummary(ctx, 1));

  // ---- drain: stop the producer and let the consumer catch up
  lib.producerStop(ctx);
  final drained = await waitUntil(
    () {
      final s = lib.stats(ctx);
      return (s['queue_depth'] as num).toInt() == 0 &&
          (s['in_flight'] as num).toInt() == 0;
    },
    timeout: const Duration(seconds: 3),
    step: const Duration(milliseconds: 20),
  );
  await Future<void>.delayed(const Duration(milliseconds: 100));
  final end = lib.stats(ctx);
  final wakeupLatency = summarize(driver.wakeupLatenciesUs);
  await driver.stop();
  sampler.stop();
  probeTimer?.cancel();
  Map<String, int> heapEnd = const {};
  if (probe != null) {
    try {
      heapEnd = await probe.sample();
    } on Object {
      heapEnd = const {};
    }
  }
  final after = readProc();
  final pushedTotal = (end['pushed']! as num).toInt();
  final droppedTotal = (end['dropped_messages']! as num).toInt();
  checks.expect('backlog drained after the load stopped', drained);
  checks.expect(
    'every pushed message was delivered or counted as dropped',
    collector.messages + droppedTotal == pushedTotal,
    'pushed $pushedTotal = delivered ${collector.messages} + dropped $droppedTotal',
  );
  lib.close(ctx);
  final closed = await settledProc();
  final allocAfter = lib.processAlloc();
  await probe?.close();

  final seconds = (t1 - t0) / 1e6;
  final cpuUser = cpu1.cpuUserMs - cpu0.cpuUserMs;
  final cpuSys = cpu1.cpuSysMs - cpu0.cpuSysMs;
  int stat(Map<String, dynamic> m, String key) => (m[key] as num).toInt();
  final variant = env.variant;
  final postedInWindow = switch (variant) {
    VariantId.a => timerPolls,
    VariantId.b || VariantId.b2 =>
      stat(stats1, 'wakeups_posted') - stat(stats0, 'wakeups_posted'),
    VariantId.c =>
      stat(stats1, 'emitter_wakeups') - stat(stats0, 'emitter_wakeups'),
  };

  return {
    'scenario': 'bench',
    'variant': variant.label,
    'params': params,
    'ok': checks.ok,
    'checks': checks.toJson(),
    'window_seconds': seconds,
    'offered_per_s':
        (stat(stats1, 'pushed') - stat(stats0, 'pushed')) / seconds,
    'delivered_per_s': collector.messagesRecorded / seconds,
    'pushed_total': pushedTotal,
    'delivered_total': collector.messages,
    'dropped_messages': droppedTotal,
    'dropped_retained': stat(end, 'dropped_retained'),
    'resync_epochs': stat(end, 'resync_epochs'),
    'max_queue_depth': stat(end, 'max_queue_depth'),
    'max_in_flight': stat(end, 'max_in_flight'),
    'credit_waits': stat(end, 'credit_waits'),
    'cpu_user_ms': cpuUser,
    'cpu_sys_ms': cpuSys,
    'cpu_pct': seconds > 0 ? (cpuUser + cpuSys) / (seconds * 1000) * 100 : 0.0,
    'rss_kb_before': before.rssKb,
    'rss_kb_after': after.rssKb,
    'rss_peak_kb': sampler.peakRssKb,
    'pss_kb': after.pssKb,
    'pss_peak_kb': sampler.peakPssKb,
    'os_threads_baseline': before.threads,
    'os_threads_peak': sampler.peakThreads,
    'os_threads_after': closed.threads,
    'polls_or_wakeups_posted': postedInWindow,
    'wakeups_coalesced':
        stat(stats1, 'wakeups_coalesced') - stat(stats0, 'wakeups_coalesced'),
    'wakeups_received': wakeupsReceived,
    'dart_polls': dartPolls,
    'dart_empty_polls': emptyPolls,
    'timer_polls': timerPolls,
    'rust_polls': stat(stats1, 'polls') - stat(stats0, 'polls'),
    'rearm_reposts': stat(end, 'rearm_reposts'),
    'wakeup_latency_us': wakeupLatency,
    'poll_us': hubPoll,
    'encode_us': encode,
    ...collector.toJson(),
    'rust_alloc_count':
        stat(allocAfter, 'alloc_count') - stat(allocBefore, 'alloc_count'),
    'rust_bytes_allocated':
        stat(allocAfter, 'bytes_allocated') -
        stat(allocBefore, 'bytes_allocated'),
    'rust_live_bytes_after': stat(allocAfter, 'live_bytes'),
    'rust_peak_live_bytes': stat(allocAfter, 'peak_live_bytes'),
    if (probe != null) ...{
      'dart_heap_used_bytes': probe.peak['dart_heap_used_bytes'] ?? 0,
      'dart_heap_capacity_bytes': probe.peak['dart_heap_capacity_bytes'] ?? 0,
      'dart_external_bytes': probe.peak['dart_external_bytes'] ?? 0,
      'dart_heap_end': heapEnd,
    },
  };
}
