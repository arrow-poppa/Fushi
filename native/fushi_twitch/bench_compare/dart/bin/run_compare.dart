/// Entry point of the A / B / B2 transport comparison (variants A, B and B2; variant C runs in
/// `run_c`, which needs the generated bridge code).
///
/// ```text
/// run_compare verify|stress|bench|vm-heap-probe|sizes [options]
/// run_compare worker --variant a --scenario bench ...      (spawned by the modes above)
/// ```
library;

import 'dart:io';

import 'package:ftw_bench_compare/src/runner/orchestrator.dart';
import 'package:ftw_bench_compare/src/runner/support.dart';
import 'package:ftw_bench_compare/src/runner/worker.dart';
import 'package:ftw_bench_compare/src/variants/driver.dart';

Driver _create(VariantId variant, DriverEnv env, String libPath) =>
    switch (variant) {
      VariantId.a => TimerPollDriver(env),
      VariantId.b => PortJsonDriver(env),
      VariantId.b2 => PortBinaryDriver(env),
      VariantId.c => throw UnsupportedError('variant C is served by run_c'),
    };

Future<void> main(List<String> args) async {
  if (args.isEmpty) {
    stderr.writeln(
      'usage: run_compare <verify|stress|bench|vm-heap-probe|sizes|worker> [options]',
    );
    exitCode = 64;
    return;
  }
  final DriverFactory factory = _create;
  if (args.first == 'worker') {
    // A worker leaves through exit(): a leftover port or timer must not keep the process alive.
    exit(await workerMain(args.sublist(1), factory));
  }
  exitCode = await orchestratorMain(args.first, args.sublist(1));
}
