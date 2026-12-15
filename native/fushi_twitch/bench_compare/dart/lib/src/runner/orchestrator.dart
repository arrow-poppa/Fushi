/// The `verify`, `stress`, `bench`, `vm-heap-probe` and `sizes` modes of `run_compare`.
///
/// Every scenario runs in a freshly spawned worker process (see `worker.dart`). Variant C is
/// served by a second executable (`run_c`) because it needs the generated bridge code: when
/// that executable is missing the other variants still run and C is reported as unavailable
/// (an error only with `--require-c`).
library;

import 'dart:convert';
import 'dart:io';

import '../common/model.dart';
import '../variants/driver.dart';
import 'worker.dart';

/// How to start a worker for a variant: `executable prefix... worker <args>`.
final class WorkerCommand {
  const WorkerCommand(this.executable, this.prefix);
  final String executable;
  final List<String> prefix;
}

typedef CommandProvider =
    WorkerCommand? Function(VariantId variant, {required bool vmProbe});

/// What a finished worker left behind.
final class WorkerOutcome {
  const WorkerOutcome({
    required this.exitCode,
    required this.result,
    required this.stderrTail,
    required this.timedOut,
  });

  final int exitCode;
  final Map<String, Object?>? result;
  final String stderrTail;
  final bool timedOut;

  bool get ok =>
      !timedOut && exitCode == 0 && result != null && result!['ok'] == true;
}

/// Builds the [CommandProvider] from the command line.
///
/// * `--c-exe PATH`: the compiled `run_c` executable (variant C).
/// * `--skip-c`: variant C is not available (its executable could not be built); it is reported
///   as unavailable.
/// * `--dart PATH`: the `dart` binary used for the JIT workers of `vm-heap-probe` (default
///   `dart`); those run `bin/*.dart` of the current directory with `--enable-vm-service=0`.
CommandProvider commandProviderFrom(Map<String, String> options) {
  final compiled = !Platform.script.path.endsWith('.dart');
  final dart = options['dart'] ?? 'dart';
  final cExe = options['c-exe'];
  final project = Directory.current.path;
  final bridgeBuilt = File('$project/lib/src/rust/api.dart').existsSync();
  final skipC = options.containsKey('skip-c');
  return (variant, {required vmProbe}) {
    if (variant == VariantId.c && skipC) return null;
    if (vmProbe) {
      if (variant == VariantId.c && !bridgeBuilt) return null;
      final script = variant == VariantId.c
          ? 'bin/run_c.dart'
          : 'bin/run_compare.dart';
      return WorkerCommand(dart, [
        'run',
        '--enable-vm-service=0',
        script,
        'worker',
      ]);
    }
    if (variant == VariantId.c) {
      if (cExe != null && File(cExe).existsSync())
        return WorkerCommand(cExe, ['worker']);
      if (!compiled && bridgeBuilt) {
        final script = Platform.script.resolve('run_c.dart').toFilePath();
        return WorkerCommand(Platform.resolvedExecutable, [script, 'worker']);
      }
      return null;
    }
    return compiled
        ? WorkerCommand(Platform.resolvedExecutable, ['worker'])
        : WorkerCommand(Platform.resolvedExecutable, [
            Platform.script.toFilePath(),
            'worker',
          ]);
  };
}

Future<WorkerOutcome> runWorker(
  WorkerCommand command,
  List<String> args, {
  required Duration timeout,
}) async {
  final process = await Process.start(command.executable, [
    ...command.prefix,
    ...args,
  ]);
  Map<String, Object?>? result;
  final stdoutDone = process.stdout
      .transform(utf8.decoder)
      .transform(const LineSplitter())
      .forEach((line) {
        if (line.startsWith('RESULT ')) {
          try {
            result = jsonDecode(line.substring(7)) as Map<String, Object?>;
          } on FormatException {
            // A truncated line means the worker died; the exit code reports it.
          }
        }
      });
  final stderrLines = <String>[];
  final stderrDone = process.stderr
      .transform(utf8.decoder)
      .transform(const LineSplitter())
      .forEach((line) {
        stderrLines.add(line);
        if (stderrLines.length > 40) stderrLines.removeAt(0);
      });
  var timedOut = false;
  final exitCode = await process.exitCode.timeout(
    timeout,
    onTimeout: () {
      timedOut = true;
      process.kill(ProcessSignal.sigkill);
      return process.exitCode;
    },
  );
  await Future.wait([stdoutDone, stderrDone]);
  return WorkerOutcome(
    exitCode: exitCode,
    result: result,
    stderrTail: stderrLines.join('\n'),
    timedOut: timedOut,
  );
}

/// Shared settings of one orchestrator run.
final class RunContext {
  RunContext({
    required this.options,
    required this.provider,
    required this.outDir,
    required this.libDir,
    required this.seed,
  });

  final Map<String, String> options;
  final CommandProvider provider;
  final Directory outDir;
  final String libDir;
  final int seed;

  bool get requireC => options.containsKey('require-c');

  List<String> workerArgs(
    VariantId variant,
    String scenario, {
    Map<String, Object?>? params,
  }) => [
    '--variant',
    variant.name,
    '--scenario',
    scenario,
    '--lib-dir',
    libDir,
    '--seed',
    '$seed',
    if (params != null) ...['--params', jsonEncode(params)],
  ];

  void write(String name, Object? json) {
    File(
      '${outDir.path}/$name',
    ).writeAsStringSync(const JsonEncoder.withIndent('  ').convert(json));
  }
}

Future<int> orchestratorMain(String mode, List<String> args) async {
  final options = parseOptions(args);
  final outDir = Directory(options['out'] ?? 'results')
    ..createSync(recursive: true);
  final context = RunContext(
    options: options,
    provider: commandProviderFrom(options),
    outDir: outDir,
    libDir: options['lib-dir'] ?? '../target/release',
    seed: int.tryParse(options['seed'] ?? '') ?? seedFromEnvironment(),
  );
  stderr.writeln(
    'mode=$mode seed=0x${context.seed.toRadixString(16)} out=${outDir.path}',
  );
  switch (mode) {
    case 'verify':
      return _verify(context);
    case 'stress':
      return _stress(context);
    case 'bench':
      return _bench(context);
    case 'vm-heap-probe':
      return _vmHeapProbe(context);
    case 'sizes':
      context.write('sizes.json', binarySizes(context));
      return 0;
    default:
      stderr.writeln(
        'usage: run_compare <verify|stress|bench|vm-heap-probe|sizes> [options]',
      );
      return 64;
  }
}

// ---------------------------------------------------------------------------------- verify

Future<int> _verify(RunContext c) async {
  var ok = true;
  final variants = <String, Object?>{};
  final captures = <VariantId, Map<String, dynamic>>{};
  for (final v in VariantId.values) {
    final command = c.provider(v, vmProbe: false);
    if (command == null) {
      variants[v.label] = {'status': 'unavailable'};
      if (c.requireC || v != VariantId.c) ok = false;
      stderr.writeln('verify ${v.label}: unavailable');
      continue;
    }
    final out = '${c.outDir.path}/verify_${v.name}.json';
    final outcome = await runWorker(command, [
      ...c.workerArgs(v, 'verify'),
      '--out',
      out,
    ], timeout: const Duration(seconds: 90));
    variants[v.label] = {
      'status': outcome.ok ? 'ok' : 'failed',
      'exit_code': outcome.exitCode,
      'timed_out': outcome.timedOut,
      'result': outcome.result,
      if (!outcome.ok) 'stderr': outcome.stderrTail,
    };
    stderr.writeln('verify ${v.label}: ${outcome.ok ? 'ok' : 'FAILED'}');
    if (!outcome.ok) ok = false;
    final file = File(out);
    if (file.existsSync())
      captures[v] = jsonDecode(file.readAsStringSync()) as Map<String, dynamic>;
  }

  // Structural equality of the decoded models; never a byte comparison of the wire formats.
  final comparisons = <String, Object?>{};
  final base = captures[VariantId.a];
  if (base == null) {
    ok = false;
    stderr.writeln('verify: no capture of variant A to compare against');
  } else {
    for (final entry in captures.entries) {
      if (entry.key == VariantId.a) continue;
      final difference = firstDifference(
        _withoutVariant(base),
        _withoutVariant(entry.value),
      );
      comparisons['A vs ${entry.key.label}'] = difference ?? 'identical';
      stderr.writeln(
        'verify A vs ${entry.key.label}: ${difference ?? 'identical'}',
      );
      if (difference != null) ok = false;
    }
  }
  c.write('verify.json', {
    'ok': ok,
    'variants': variants,
    'comparisons': comparisons,
  });
  return ok ? 0 : 1;
}

Map<String, dynamic> _withoutVariant(Map<String, dynamic> capture) =>
    Map<String, dynamic>.of(capture)..remove('variant');

// ---------------------------------------------------------------------------------- stress

Future<int> _stress(RunContext c) async {
  const scenarios = [
    'paused',
    'burstwaves',
    'lostwakeup',
    'reopen',
    'shutdown',
  ];
  var ok = true;
  final rows = <Map<String, Object?>>[];
  for (final v in VariantId.values) {
    final command = c.provider(v, vmProbe: false);
    if (command == null) {
      rows.add({'variant': v.label, 'status': 'unavailable'});
      if (c.requireC || v != VariantId.c) ok = false;
      continue;
    }
    for (final scenario in scenarios) {
      final outcome = await runWorker(
        command,
        c.workerArgs(v, scenario),
        timeout: const Duration(seconds: 120),
      );
      final failedChecks = [
        for (final check
            in (outcome.result?['checks'] as List<Object?>? ??
                const <Object?>[]))
          if ((check! as Map<String, Object?>)['ok'] != true) check,
      ];
      rows.add({
        'variant': v.label,
        'scenario': scenario,
        'status': outcome.ok
            ? 'ok'
            : (outcome.result == null ? 'crashed' : 'failed'),
        'exit_code': outcome.exitCode,
        'timed_out': outcome.timedOut,
        'failed_checks': failedChecks,
        'result': outcome.result,
        if (!outcome.ok) 'stderr': outcome.stderrTail,
      });
      stderr.writeln(
        'stress ${v.label} $scenario: ${outcome.ok ? 'ok' : 'FAILED'}'
        '${failedChecks.isEmpty ? '' : ' ${jsonEncode(failedChecks)}'}',
      );
      if (!outcome.ok) ok = false;
    }
  }
  c.write('stress.json', {'ok': ok, 'rows': rows});
  return ok ? 0 : 1;
}

// ----------------------------------------------------------------------------------- bench

/// Counterbalanced variant order of each repetition (cycled when there are more repetitions).
const List<List<VariantId>> _orders = [
  [VariantId.a, VariantId.b, VariantId.b2, VariantId.c],
  [VariantId.c, VariantId.b2, VariantId.b, VariantId.a],
  [VariantId.b, VariantId.c, VariantId.a, VariantId.b2],
];

/// Variant A polling intervals; `0` follows the hub's `nextPollMs` hint (production behaviour).
const List<int> _intervalsA = [16, 33, 50, 0];

final class Cell {
  const Cell(this.load, this.rate, this.window, this.interval, this.seconds);
  final String load;
  final int rate;
  final int window;

  /// Variant A only (`null` for the others).
  final int? interval;
  final double seconds;

  Map<String, Object?> toParams() => {
    'load': load,
    'rate': rate,
    'window': window,
    'seconds': seconds,
    'interval': ?interval,
  };
}

List<Cell> cellsFor(
  VariantId v, {
  required double idleSeconds,
  required double loadSeconds,
  required bool quick,
}) {
  final intervals = v == VariantId.a
      ? (quick ? <int?>[33, 0] : _intervalsA)
      : <int?>[null];
  final windows = quick ? const [16] : const [0, 16, 33];
  final loads = quick
      ? const [('sustained', 100), ('sustained', 1000)]
      : const [
          ('sustained', 100),
          ('sustained', 500),
          ('sustained', 1000),
          ('burst', 1000),
        ];
  return [
    for (final interval in intervals)
      Cell('idle', 0, 16, interval, idleSeconds),
    for (final (load, rate) in loads)
      for (final window in windows)
        for (final interval in intervals)
          Cell(load, rate, window, interval, loadSeconds),
  ];
}

Future<int> _bench(RunContext c) async {
  final reps = int.tryParse(c.options['reps'] ?? '') ?? 3;
  final idleSeconds = double.tryParse(c.options['idle-seconds'] ?? '') ?? 60;
  final loadSeconds = double.tryParse(c.options['load-seconds'] ?? '') ?? 4;
  final quick = c.options['matrix'] == 'quick';
  final results = <Map<String, Object?>>[];
  final log = File('${c.outDir.path}/bench_results.jsonl')
    ..writeAsStringSync('');
  var failed = 0;
  var skippedC = false;
  for (var rep = 1; rep <= reps; rep++) {
    final order = _orders[(rep - 1) % _orders.length];
    for (var position = 0; position < order.length; position++) {
      final v = order[position];
      final command = c.provider(v, vmProbe: false);
      if (command == null) {
        if (!skippedC) stderr.writeln('bench: ${v.label} unavailable, skipped');
        skippedC = true;
        if (c.requireC || v != VariantId.c) failed++;
        continue;
      }
      for (final cell in cellsFor(
        v,
        idleSeconds: idleSeconds,
        loadSeconds: loadSeconds,
        quick: quick,
      )) {
        final outcome = await runWorker(
          command,
          c.workerArgs(v, 'bench', params: cell.toParams()),
          timeout: Duration(seconds: (cell.seconds + 40).ceil()),
        );
        final row = <String, Object?>{
          'rep': rep,
          'order_position': position,
          ...(outcome.result ??
              {'variant': v.label, 'params': cell.toParams()}),
          'status': outcome.ok
              ? 'ok'
              : (outcome.result == null ? 'crashed' : 'failed'),
          if (!outcome.ok && outcome.result == null)
            'stderr': outcome.stderrTail,
        };
        results.add(row);
        log.writeAsStringSync('${jsonEncode(row)}\n', mode: FileMode.append);
        if (!outcome.ok) {
          failed++;
          stderr.writeln(
            'bench rep $rep ${v.label} ${jsonEncode(cell.toParams())}: ${row['status']}',
          );
        }
      }
      stderr.writeln('bench rep $rep: ${v.label} done');
    }
  }
  c.write('bench_results.json', {
    'reps': reps,
    'seed': c.seed,
    'failed_cells': failed,
    'results': results,
  });
  File('${c.outDir.path}/bench_results.csv').writeAsStringSync(toCsv(results));
  File(
    '${c.outDir.path}/bench_summary.md',
  ).writeAsStringSync(summaryMarkdown(results));
  c.write('sizes.json', binarySizes(c));
  return failed == 0 ? 0 : 1;
}

// ---------------------------------------------------------------------------- vm-heap-probe

/// The Dart-heap pass: JIT workers (`dart run --enable-vm-service=0`), because the VM service
/// does not exist in AOT executables. One idle cell and the 1000 msg/s cell per variant.
Future<int> _vmHeapProbe(RunContext c) async {
  final idleSeconds = double.tryParse(c.options['idle-seconds'] ?? '') ?? 10;
  var ok = true;
  final rows = <Map<String, Object?>>[];
  for (final v in VariantId.values) {
    final command = c.provider(v, vmProbe: true);
    if (command == null) {
      rows.add({'variant': v.label, 'status': 'unavailable'});
      if (c.requireC || v != VariantId.c) ok = false;
      continue;
    }
    final interval = v == VariantId.a ? 33 : null;
    for (final cell in [
      Cell(
        'idle',
        0,
        16,
        interval,
        (idleSeconds < 2 ? 2.0 : (idleSeconds > 10 ? 10.0 : idleSeconds)),
      ),
      Cell('sustained', 1000, 33, interval, 6),
    ]) {
      final outcome = await runWorker(command, [
        ...c.workerArgs(v, 'bench', params: cell.toParams()),
        '--vm-probe',
        'true',
      ], timeout: Duration(seconds: (cell.seconds + 90).ceil()));
      rows.add({
        ...(outcome.result ?? {'variant': v.label, 'params': cell.toParams()}),
        'status': outcome.ok ? 'ok' : 'failed',
        if (!outcome.ok && outcome.result == null) 'stderr': outcome.stderrTail,
      });
      if (!outcome.ok) ok = false;
      final used = outcome.result?['dart_heap_used_bytes'];
      stderr.writeln(
        'vm-heap-probe ${v.label} ${cell.load}: heap used ${used ?? 'n/a'}',
      );
    }
  }
  c.write('vm_heap_probe.json', {'ok': ok, 'rows': rows});
  File('${c.outDir.path}/vm_heap_probe.csv').writeAsStringSync(toCsv(rows));
  return ok ? 0 : 1;
}

// ------------------------------------------------------------------------------- sizes

/// File sizes of the transport libraries, the production library and the AOT executables.
Map<String, Object?> binarySizes(RunContext c) {
  int? size(String path) {
    final file = File(path);
    return file.existsSync() ? file.lengthSync() : null;
  }

  final prodPath = c.options['prod-lib'];
  final prod = prodPath == null ? null : size(prodPath);
  final libs = <String, Object?>{
    for (final v in VariantId.values)
      v.label: {
        'file': v.fileName,
        'bytes': size('${c.libDir}/${v.fileName}'),
        if (prod != null && size('${c.libDir}/${v.fileName}') != null)
          'delta_vs_production_bytes':
              size('${c.libDir}/${v.fileName}')! - prod,
      },
  };
  final compiled = !Platform.script.path.endsWith('.dart');
  return {
    'production_lib': {'path': prodPath, 'bytes': prod},
    'transport_libs': libs,
    'aot_executables': {
      if (compiled) 'run_compare': size(Platform.resolvedExecutable),
      if (c.options['c-exe'] != null) 'run_c': size(c.options['c-exe']!),
    },
  };
}

// ---------------------------------------------------------------------------- reporting

const Set<String> _csvSkip = {
  'checks',
  'params',
  'stack',
  'error',
  'stderr',
  'dart_heap_end',
  'scenario',
};

Map<String, Object?> flattenRow(Map<String, Object?> row) {
  final flat = <String, Object?>{};
  final params = row['params'];
  if (params is Map) {
    for (final e in params.entries) {
      flat['p_${e.key}'] = e.value;
    }
  }
  for (final entry in row.entries) {
    if (_csvSkip.contains(entry.key)) continue;
    final value = entry.value;
    if (value is Map) {
      for (final sub in value.entries) {
        if (sub.value is! Map && sub.value is! List)
          flat['${entry.key}_${sub.key}'] = sub.value;
      }
    } else if (value is! List) {
      flat[entry.key] = value;
    }
  }
  return flat;
}

String toCsv(List<Map<String, Object?>> rows) {
  final flat = [for (final r in rows) flattenRow(r)];
  final columns = <String>[];
  for (final row in flat) {
    for (final key in row.keys) {
      if (!columns.contains(key)) columns.add(key);
    }
  }
  String cell(Object? v) {
    final text = v == null ? '' : '$v';
    return text.contains(RegExp(r'[",\n]'))
        ? '"${text.replaceAll('"', '""')}"'
        : text;
  }

  final out = StringBuffer(columns.map(cell).join(','))..writeln();
  for (final row in flat) {
    out
      ..write(columns.map((k) => cell(row[k])).join(','))
      ..writeln();
  }
  return out.toString();
}

double _median(List<num> values) {
  if (values.isEmpty) return double.nan;
  final sorted = List<num>.of(values)..sort();
  final mid = sorted.length ~/ 2;
  return sorted.length.isOdd
      ? sorted[mid].toDouble()
      : (sorted[mid - 1] + sorted[mid]) / 2;
}

num? _path(Map<String, Object?> row, String key, [String? sub]) {
  final value = row[key];
  if (sub == null) return value is num ? value : null;
  return value is Map && value[sub] is num ? value[sub] as num : null;
}

/// Median over repetitions, one table per load.
String summaryMarkdown(List<Map<String, Object?>> rows) {
  final groups = <String, List<Map<String, Object?>>>{};
  for (final row in rows) {
    final p = row['params'];
    if (p is! Map || row['status'] == 'crashed') continue;
    final key =
        '${p['load']}|${p['rate']}|${p['window']}|${row['variant']}|${p['interval'] ?? '-'}';
    (groups[key] ??= []).add(row);
  }
  String f(num? v, [int digits = 0]) =>
      v == null || (v is double && v.isNaN) ? '-' : v.toStringAsFixed(digits);
  String med(
    List<Map<String, Object?>> g,
    String key, [
    String? sub,
    int digits = 0,
  ]) {
    final values = [
      for (final r in g)
        if (_path(r, key, sub) case final num n) n,
    ];
    return values.isEmpty ? '-' : f(_median(values), digits);
  }

  final out = StringBuffer()
    ..writeln(
      '| load | rate | window ms | variant | A interval | reps | e2e p50 us | e2e p95 us | e2e p99 us | cpu % | rss peak kB | delivered/s | dropped | resync | wakeups/polls |',
    )
    ..writeln('|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|');
  final keys = groups.keys.toList()..sort();
  for (final key in keys) {
    final g = groups[key]!;
    final parts = key.split('|');
    out.writeln(
      '| ${parts[0]} | ${parts[1]} | ${parts[2]} | ${parts[3]} | ${parts[4]} | ${g.length} '
      '| ${med(g, 'e2e_us', 'p50')} | ${med(g, 'e2e_us', 'p95')} | ${med(g, 'e2e_us', 'p99')} '
      '| ${med(g, 'cpu_pct', null, 1)} | ${med(g, 'rss_peak_kb')} | ${med(g, 'delivered_per_s', null, 1)} '
      '| ${med(g, 'dropped_messages')} | ${med(g, 'resync_epochs')} | ${med(g, 'polls_or_wakeups_posted')} |',
    );
  }
  return out.toString();
}
