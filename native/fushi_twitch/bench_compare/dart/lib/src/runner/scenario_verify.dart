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
  for (var phase = 0; phase < phases; phase++) {
    lib.goldenPhase(ctx, phase);
  }

  final collector = Collector(lib)
    ..capture = true
    ..recording = false;
  final driver = env.makeDriver(ctx, collector.onPoll);
  await driver.start();
  final reached = await waitUntil(
    () => collector.sawEnd && (collector.lastMetrics?.queueDepth ?? 1) == 0,
  );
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
