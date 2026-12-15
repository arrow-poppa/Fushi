/// Process metrics (Linux `/proc`), percentile summaries and the optional VM-service heap probe.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:developer' as developer;
import 'dart:io';

/// Exact nearest-rank percentile summary of integer samples (same method as the Rust side).
Map<String, Object?> summarize(List<int> samples) {
  if (samples.isEmpty) {
    return {
      'count': 0,
      'min': 0,
      'p50': 0,
      'p95': 0,
      'p99': 0,
      'max': 0,
      'mean': 0.0,
    };
  }
  final sorted = List<int>.of(samples)..sort();
  final n = sorted.length;
  int rank(int p) {
    final raw = (p * n + 99) ~/ 100;
    final index = (raw < 1 ? 1 : (raw > n ? n : raw)) - 1;
    return sorted[index];
  }

  var total = 0;
  for (final v in sorted) {
    total += v;
  }
  return {
    'count': n,
    'min': sorted.first,
    'p50': rank(50),
    'p95': rank(95),
    'p99': rank(99),
    'max': sorted.last,
    'mean': total / n,
  };
}

/// One reading of this process's CPU, memory and thread counts.
final class ProcSample {
  const ProcSample({
    required this.cpuUserMs,
    required this.cpuSysMs,
    required this.rssKb,
    required this.hwmKb,
    required this.pssKb,
    required this.threads,
  });

  final int cpuUserMs, cpuSysMs, rssKb, hwmKb, pssKb, threads;

  Map<String, Object?> toJson() => {
    'cpu_user_ms': cpuUserMs,
    'cpu_sys_ms': cpuSysMs,
    'rss_kb': rssKb,
    'rss_hwm_kb': hwmKb,
    'pss_kb': pssKb,
    'os_threads': threads,
  };
}

int _statusKb(String status, String key) {
  for (final line in const LineSplitter().convert(status)) {
    if (line.startsWith('$key:')) {
      final digits = RegExp(r'\d+').firstMatch(line.substring(key.length + 1));
      return digits == null ? 0 : int.parse(digits.group(0)!);
    }
  }
  return 0;
}

/// Reads `/proc/self`. Everything is zero on platforms without it.
ProcSample readProc() {
  if (!Platform.isLinux) {
    return const ProcSample(
      cpuUserMs: 0,
      cpuSysMs: 0,
      rssKb: 0,
      hwmKb: 0,
      pssKb: 0,
      threads: 0,
    );
  }
  var user = 0, sys = 0;
  try {
    final stat = File('/proc/self/stat').readAsStringSync();
    // The command name may contain spaces: fields restart after the last ')'.
    final rest = stat.substring(stat.lastIndexOf(')') + 2).split(' ');
    // `rest[0]` is field 3 (state); utime and stime are fields 14 and 15.
    user = int.parse(rest[11]) * 10; // 100 clock ticks per second
    sys = int.parse(rest[12]) * 10;
  } on Object {
    // Leave the zeros: a missing counter must not fail a benchmark.
  }
  var rss = 0, hwm = 0, threads = 0, pss = 0;
  try {
    final status = File('/proc/self/status').readAsStringSync();
    rss = _statusKb(status, 'VmRSS');
    hwm = _statusKb(status, 'VmHWM');
    threads = _statusKb(status, 'Threads');
  } on Object {
    // see above
  }
  try {
    pss = _statusKb(File('/proc/self/smaps_rollup').readAsStringSync(), 'Pss');
  } on Object {
    // smaps_rollup needs a recent kernel; PSS stays 0 when it is missing.
  }
  return ProcSample(
    cpuUserMs: user,
    cpuSysMs: sys,
    rssKb: rss,
    hwmKb: hwm,
    pssKb: pss,
    threads: threads,
  );
}

/// Thread counts by `comm` name (`/proc/self/task/*/comm`); empty where `/proc` is missing.
Map<String, int> threadNames() {
  final counts = <String, int>{};
  if (!Platform.isLinux) return counts;
  try {
    for (final entry in Directory('/proc/self/task').listSync()) {
      try {
        final name = File('${entry.path}/comm').readAsStringSync().trim();
        counts[name] = (counts[name] ?? 0) + 1;
      } on Object {
        // The thread exited between the listing and the read.
      }
    }
  } on Object {
    // No /proc: leave the map as it is.
  }
  return counts;
}

/// Samples RSS / threads periodically so the peak of a run is known, not only its end points.
final class PeakSampler {
  PeakSampler([this.interval = const Duration(milliseconds: 50)]);

  final Duration interval;
  Timer? _timer;
  int peakRssKb = 0;
  int peakThreads = 0;
  int peakPssKb = 0;

  void start() {
    _sample();
    _timer = Timer.periodic(interval, (_) => _sample());
  }

  void _sample() {
    final s = readProc();
    if (s.rssKb > peakRssKb) peakRssKb = s.rssKb;
    if (s.threads > peakThreads) peakThreads = s.threads;
    if (s.pssKb > peakPssKb) peakPssKb = s.pssKb;
  }

  void stop() {
    _sample();
    _timer?.cancel();
    _timer = null;
  }
}

/// Minimal JSON-RPC client for the VM service WebSocket.
final class _VmRpc {
  _VmRpc(this._socket) {
    _socket.listen(_onMessage, onError: (Object _) {}, cancelOnError: false);
  }

  final WebSocket _socket;
  int _nextId = 0;
  final Map<String, Completer<Map<String, dynamic>>> _pending = {};

  void _onMessage(dynamic raw) {
    if (raw is! String) return;
    final message = jsonDecode(raw) as Map<String, dynamic>;
    final id = message['id'];
    if (id is! String) return;
    final completer = _pending.remove(id);
    if (completer == null) return;
    final result = message['result'];
    completer.complete(
      result is Map<String, dynamic> ? result : <String, dynamic>{},
    );
  }

  Future<Map<String, dynamic>> call(
    String method,
    Map<String, Object?> params,
  ) {
    final id = '${_nextId++}';
    final completer = Completer<Map<String, dynamic>>();
    _pending[id] = completer;
    _socket.add(
      jsonEncode({
        'jsonrpc': '2.0',
        'id': id,
        'method': method,
        'params': params,
      }),
    );
    return completer.future.timeout(
      const Duration(seconds: 5),
      onTimeout: () => <String, dynamic>{},
    );
  }

  Future<void> close() async {
    try {
      await _socket.close();
    } on Object {
      // already closed
    }
  }
}

/// Reads this isolate's Dart heap through the VM service. Only available when the process was
/// started with `--enable-vm-service` (JIT `dart run`); AOT executables return `null` from
/// [connect], which is why the heap columns come from the dedicated `vm-heap-probe` pass.
final class VmHeapProbe {
  VmHeapProbe._(this._rpc, this._isolateId);

  final _VmRpc _rpc;
  final String _isolateId;

  /// Largest value seen per key across every [sample].
  final Map<String, int> peak = {};

  static Future<VmHeapProbe?> connect() async {
    try {
      final info = await developer.Service.getInfo();
      final uri = info.serverUri;
      if (uri == null) return null;
      final socketUri = uri.replace(
        scheme: 'ws',
        path: uri.path.endsWith('/') ? '${uri.path}ws' : '${uri.path}/ws',
      );
      final rpc = _VmRpc(await WebSocket.connect(socketUri.toString()));
      final vm = await rpc.call('getVM', const {});
      final isolates = (vm['isolates'] as List<dynamic>? ?? const <dynamic>[])
          .cast<Map<String, dynamic>>();
      if (isolates.isEmpty) {
        await rpc.close();
        return null;
      }
      final main = isolates.firstWhere(
        (i) => i['name'] == 'main',
        orElse: () => isolates.first,
      );
      return VmHeapProbe._(rpc, main['id'] as String);
    } on Object {
      return null;
    }
  }

  /// `dart_heap_used_bytes`, `dart_heap_capacity_bytes`, `dart_external_bytes` right now.
  Future<Map<String, int>> sample() async {
    final usage = await _rpc.call('getMemoryUsage', {'isolateId': _isolateId});
    final reading = <String, int>{
      'dart_heap_used_bytes': (usage['heapUsage'] as num?)?.toInt() ?? 0,
      'dart_heap_capacity_bytes': (usage['heapCapacity'] as num?)?.toInt() ?? 0,
      'dart_external_bytes': (usage['externalUsage'] as num?)?.toInt() ?? 0,
    };
    for (final entry in reading.entries) {
      final previous = peak[entry.key] ?? 0;
      if (entry.value > previous) peak[entry.key] = entry.value;
    }
    return reading;
  }

  Future<void> close() => _rpc.close();
}
