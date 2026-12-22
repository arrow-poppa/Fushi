/// One worker process: runs a single scenario for a single variant and prints one result line.
///
/// Protocol: stdout carries exactly one line `RESULT <json>`; anything else goes to stderr.
/// The exit code is `0` when every check passed, `1` when a check failed and `2` when the
/// scenario itself threw. Running every cell in a fresh process keeps RSS, PSS, CPU time and
/// thread counts attributable to one transport.
library;

import 'dart:convert';
import 'dart:io';

import '../variants/driver.dart';
import 'scenario_bench.dart';
import 'scenario_stress.dart';
import 'scenario_verify.dart';
import 'support.dart';

/// Default seed of every deterministic generator (override with `FUSHI_TWITCH_SEED`).
const int defaultSeed = 0x5EEDCAFE20260115;

/// Seed from `FUSHI_TWITCH_SEED` (decimal or `0x` hex), else [defaultSeed].
int seedFromEnvironment() {
  final text = Platform.environment['FUSHI_TWITCH_SEED'];
  if (text == null || text.trim().isEmpty) return defaultSeed;
  return int.tryParse(text.trim()) ?? defaultSeed;
}

/// `--key value` pairs and bare `--flag`s.
Map<String, String> parseOptions(List<String> args) {
  final options = <String, String>{};
  for (var i = 0; i < args.length; i++) {
    final arg = args[i];
    if (!arg.startsWith('--')) continue;
    final key = arg.substring(2);
    final eq = key.indexOf('=');
    if (eq >= 0) {
      options[key.substring(0, eq)] = key.substring(eq + 1);
    } else if (i + 1 < args.length && !args[i + 1].startsWith('--')) {
      options[key] = args[++i];
    } else {
      options[key] = 'true';
    }
  }
  return options;
}

/// Runs the scenario named by `args` (everything after the `worker` command).
Future<int> workerMain(List<String> args, DriverFactory factory) async {
  final options = parseOptions(args);
  final scenario = options['scenario'] ?? '';
  Map<String, Object?> result;
  try {
    final variant = VariantId.parse(options['variant'] ?? '');
    final libDir = options['lib-dir'] ?? '.';
    final env = WorkerEnv(
      variant: variant,
      libPath: '$libDir/${variant.fileName}',
      factory: factory,
      seed: int.tryParse(options['seed'] ?? '') ?? seedFromEnvironment(),
      vmProbe: options.containsKey('vm-probe'),
    );
    final params = options.containsKey('params')
        ? jsonDecode(options['params']!) as Map<String, Object?>
        : <String, Object?>{};
    switch (scenario) {
      case 'verify':
        result = await runVerify(
          env,
          options['out'] ?? 'verify_${variant.name}.json',
        );
      case 'bench':
        result = await runBench(env, params);
      case 'paused':
        result = await runPaused(env);
      case 'burstwaves':
        result = await runBurstWaves(env);
      case 'lostwakeup':
        result = await runLostWakeup(env);
      case 'reopen':
        result = await runReopen(env);
      case 'shutdown':
        result = await runShutdown(env);
      default:
        throw ArgumentError.value(scenario, 'scenario');
    }
  } on Object catch (error, stack) {
    result = {
      'scenario': scenario,
      'variant': options['variant'],
      'ok': false,
      'error': '$error',
      'stack': '$stack',
    };
    stdout.writeln('RESULT ${jsonEncode(result)}');
    await stdout.flush();
    return 2;
  }
  stdout.writeln('RESULT ${jsonEncode(result)}');
  await stdout.flush();
  return result['ok'] == true ? 0 : 1;
}
