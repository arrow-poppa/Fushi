/// Worker entry point of variant C (`flutter_rust_bridge` stream). Separate from `run_compare`
/// so that the generated bridge code (`lib/src/rust/`) is only needed here.
///
/// ```text
/// run_c worker --variant c --scenario bench ...
/// ```
library;

import 'dart:io';

import 'package:ftw_bench_compare/src/runner/support.dart';
import 'package:ftw_bench_compare/src/runner/worker.dart';
import 'package:ftw_bench_compare/src/variants/driver.dart';
import 'package:ftw_bench_compare/src/variants/variant_c.dart';

Driver _create(VariantId variant, DriverEnv env, String libPath) {
  if (variant != VariantId.c) {
    throw UnsupportedError('run_c only serves variant C');
  }
  return FrbStreamDriver(env, libPath);
}

Future<void> main(List<String> args) async {
  if (args.isEmpty || args.first != 'worker') {
    stderr.writeln(
      'usage: run_c worker --variant c --scenario <name> [options]',
    );
    exitCode = 64;
    return;
  }
  final DriverFactory factory = _create;
  // exit(): the bridge runtime may keep ports open after the scenario finished.
  exit(await workerMain(args.sublist(1), factory));
}
