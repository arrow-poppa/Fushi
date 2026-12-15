/// `verify`: the golden corpus through one transport, captured as canonical JSON.
///
/// The orchestrator runs this once per variant (variant C lives in its own executable) and
/// compares the captures. The corpus holds Japanese text, ASCII, ZWJ emoji, combining marks,
/// mixed-direction text, emotes, a native gif, cheermotes, mentions, links, badges, a reply,
/// message deletions, clears, notices, session events, a resync and a health event.
library;

import 'dart:convert';
import 'dart:io';

import '../common/model.dart';
import '../common/native.dart';
import '../variants/driver.dart';
import 'collector.dart';
import 'support.dart';

/// Fragment classes every capture must contain for the corpus to count as covering the model.
const Set<String> _expectedFragments = {
  'TextFragment',
  'EmoteFragment',
  'GifFragment',
  'CheermoteFragment',
  'MentionFragment',
  'LinkFragment',
  'UnknownFragment',
};

const Set<String> _expectedItems = {'message', 'deletion', 'clear', 'notice'};

const Set<String> _expectedEvents = {
  'chatBatch',
  'resyncRequired',
  'session',
  'health',
};

/// Offsets of every fragment inside `Message.text`, in UTF-16 code units and UTF-8 bytes, and
/// the failures of the text invariant `text == fragments.map(plainText).join()`.
///
/// The invariant is scoped to the corpus on purpose: a native gif fragment has no display
/// text, and the corpus is built so that `text` is exactly the concatenation of the fragments'
/// display text.
Map<String, Object?> inspectMessage(Message m) {
  final failures = <String>[];
  final joined = StringBuffer();
  final starts = <List<int>>[];
  var utf16 = 0;
  var utf8Bytes = 0;
  for (final fragment in m.fragments) {
    final text = fragment.plainText;
    starts.add([utf16, utf8Bytes, text.length, utf8.encode(text).length]);
    joined.write(text);
    utf16 += text.length;
    utf8Bytes += utf8.encode(text).length;
  }
  if (joined.toString() != m.text) {
    failures.add('${m.id}: text != fragments.map(plainText).join()');
  } else {
    final bytes = utf8.encode(m.text);
    for (var i = 0; i < m.fragments.length; i++) {
      final text = m.fragments[i].plainText;
      final [s16, s8, n16, n8] = starts[i];
      if (m.text.substring(s16, s16 + n16) != text) {
        failures.add('${m.id}: UTF-16 slice of fragment $i differs');
      }
      if (utf8.decode(bytes.sublist(s8, s8 + n8)) != text) {
        failures.add('${m.id}: UTF-8 slice of fragment $i differs');
      }
    }
  }
  return {'id': m.id, 'offsets': starts, 'failures': failures};
}

Future<Map<String, Object?>> runVerify(WorkerEnv env, String outPath) async {
  final lib = env.lib;
  final checks = Checks();
  final ctx = lib.open(
    OpenArgs(
      queueCapacity: 256,
      retainedCapacity: 8,
      windowMs: 0,
      seed: env.seed,
      unclamped: true,
    ),
  );
  checks.expect('context opened', ctx != 0);
  final phases = (lib.processAlloc()['golden_phases'] as num).toInt();
  checks.expect('golden corpus has 3 phases', phases == 3, 'phases: $phases');
  // Push phase 0 before starting the driver so all 17 phase-0 entries enter atomically.
  lib.goldenPhase(ctx, 0);

  final collector = Collector(lib)
    ..capture = true
    ..recording = false;
  final driver = env.makeDriver(ctx, collector.onPoll);
  await driver.start();

  Future<bool> waitPhaseDrained(
    bool Function() phaseSeen, {
    required int pollsBefore,
    required int nonEmptyBefore,
  }) => waitUntil(() {
    if (!phaseSeen()) return false;
    if ((collector.lastMetrics?.queueDepth ?? 1) != 0) return false;
    final stats = lib.stats(ctx);
    if ((stats['queue_depth'] as num).toInt() != 0) return false;
    if ((stats['resync_required'] as bool?) ?? true) return false;
    if (env.variant == VariantId.c) {
      final inFlight = (stats['in_flight'] as num).toInt();
      final polls = (stats['polls'] as num).toInt();
      final nonEmptyDelta = collector.nonEmptyPolls - nonEmptyBefore;
      // After the last non-empty poll is acknowledged, emitter.rs runs one
      // trailing empty poll and parks on gate.wake.notified(). Waiting for
      // that empty poll ensures the next phase enters the hub atomically.
      return inFlight == 0 && polls >= pollsBefore + nonEmptyDelta + 1;
    }
    return true;
  });

  final phase0Done = await waitPhaseDrained(
    () => collector.healthEvents >= 1,
    pollsBefore: 0,
    nonEmptyBefore: 0,
  );
  checks.expect('phase 0 (content) delivered and drained', phase0Done);

  final pollsBeforeP1 = (lib.stats(ctx)['polls'] as num).toInt();
  final nonEmptyBeforeP1 = collector.nonEmptyPolls;
  lib.goldenPhase(ctx, 1);
  final phase1Done = await waitPhaseDrained(
    () => collector.resyncEvents >= 1,
    pollsBefore: pollsBeforeP1,
    nonEmptyBefore: nonEmptyBeforeP1,
  );
  checks.expect(
    'phase 1 (retained overflow) delivered and drained',
    phase1Done,
  );

  lib.goldenPhase(ctx, 2);
  final reached = await waitUntil(() {
    if (!collector.sawEnd || (collector.lastMetrics?.queueDepth ?? 1) != 0) {
      return false;
    }
    final stats = lib.stats(ctx);
    return (stats['queue_depth'] as num).toInt() == 0 &&
        (stats['in_flight'] as num).toInt() == 0;
  });
  checks.expect('golden flow delivered through the real driver', reached);
  // Extra quiet time: a duplicate or a late event would show up in the capture.
  await Future<void>.delayed(const Duration(milliseconds: 200));
  await driver.stop();
  final stats = lib.stats(ctx);
  lib.close(ctx);

  final inspections = [
    for (final m in collector.capturedMessages) inspectMessage(m),
  ];
  final failures = [
    for (final i in inspections) ...(i['failures']! as List<Object?>),
  ];
  checks.expect(
    'text and offset invariants',
    failures.isEmpty,
    failures.join('; '),
  );

  final fragmentKinds = {
    for (final m in collector.capturedMessages)
      for (final f in m.fragments) f.runtimeType.toString(),
  };
  final itemKinds = <String>{};
  final eventKinds = <String>{};
  for (final event in collector.captured) {
    eventKinds.add(event['type']! as String);
    if (event['type'] == 'chatBatch') {
      for (final item in event['items']! as List<Object?>) {
        itemKinds.add((item! as Map<String, Object?>)['kind']! as String);
      }
    }
  }
  checks.expect(
    'corpus covers every fragment class',
    fragmentKinds.containsAll(_expectedFragments),
    'seen: ${fragmentKinds.toList()..sort()}',
  );
  checks.expect(
    'corpus covers every item kind',
    itemKinds.containsAll(_expectedItems),
    'seen: ${itemKinds.toList()..sort()}',
  );
  checks.expect(
    'corpus covers every event kind',
    eventKinds.containsAll(_expectedEvents),
    'seen: ${eventKinds.toList()..sort()}',
  );
  checks.expect(
    'resync delivered',
    collector.resyncEvents >= 1,
    'resync events: ${collector.resyncEvents}',
  );
  final droppedRetained = collector.lastMetrics?.droppedRetained ?? -1;
  checks.expect(
    'phase 1 shed exactly 4 retained entries (12 into cap 8)',
    droppedRetained == 4,
    'droppedRetained: $droppedRetained',
  );

  final lastMetrics = collector.capturedMetrics.isEmpty
      ? null
      : collector.capturedMetrics.last;
  final capture = <String, Object?>{
    'variant': env.variant.label,
    'events': collector.captured,
    'final_metrics': lastMetrics,
    'offsets': {for (final i in inspections) i['id']! as String: i['offsets']},
  };
  File(outPath).writeAsStringSync(canonicalString(capture));
  return {
    'scenario': 'verify',
    'variant': env.variant.label,
    'ok': checks.ok,
    'checks': checks.toJson(),
    'capture_file': outPath,
    'events_captured': collector.captured.length,
    'messages_checked': inspections.length,
    'final_stats': stats,
  };
}
