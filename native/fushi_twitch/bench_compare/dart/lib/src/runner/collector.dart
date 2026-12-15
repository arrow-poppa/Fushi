/// Collects what a driver delivers: per-operation costs, end-to-end latency, delivery counts
/// and (for the verify scenario) the canonical event sequence.
library;

import '../common/metrics.dart';
import '../common/model.dart';
import '../common/native.dart';
import '../variants/driver.dart';

final class Collector {
  Collector(this.lib);

  final BenchLib lib;

  /// Samples are only added while this is set (warm-up and drain are excluded); counters
  /// that prove delivery are always updated.
  bool recording = false;

  /// Keep every canonical event (verify scenario only).
  bool capture = false;

  final List<int> transportUs = [];
  final List<int> copyUs = [];
  final List<int> decodeUs = [];
  final List<int> dartPollUs = [];
  final List<int> payloadBytes = [];
  final List<int> e2eUs = [];
  final List<int> batchEvents = [];

  int polls = 0;
  int nonEmptyPolls = 0;

  /// Messages received over the whole run, and the subset received while [recording].
  int messages = 0;
  int messagesRecorded = 0;
  int deletions = 0;
  int resyncEvents = 0;
  int sessionEvents = 0;
  int healthEvents = 0;
  int maxEventsInPoll = 0;
  int lastNonEmptyUs = 0;
  Metrics? lastMetrics;
  bool sawEnd = false;

  /// Canonical events in delivery order, and the metrics of every non-empty poll.
  final List<Map<String, Object?>> captured = [];
  final List<Map<String, Object?>> capturedMetrics = [];

  /// Every message received while [capture] is set.
  final List<Message> capturedMessages = [];

  /// Called by the driver for every received poll.
  void onPoll(PollRecord record) {
    final poll = record.poll;
    polls++;
    lastMetrics = poll.metrics;
    if (poll.events.isEmpty) {
      if (recording) {
        transportUs.add(record.transportUs);
        copyUs.add(record.copyUs);
        decodeUs.add(record.decodeUs);
        dartPollUs.add(record.transportUs + record.copyUs + record.decodeUs);
      }
      return;
    }
    nonEmptyPolls++;
    lastNonEmptyUs = record.doneUs;
    if (poll.events.length > maxEventsInPoll)
      maxEventsInPoll = poll.events.length;
    if (recording) {
      transportUs.add(record.transportUs);
      copyUs.add(record.copyUs);
      decodeUs.add(record.decodeUs);
      dartPollUs.add(record.transportUs + record.copyUs + record.decodeUs);
      payloadBytes.add(record.bytes);
      batchEvents.add(poll.events.length);
    }
    if (capture) capturedMetrics.add(poll.metrics.toCanonical());
    for (final event in poll.events) {
      if (capture) captured.add(event.toCanonical());
      switch (event) {
        case BatchEvent(:final items):
          for (final item in items) {
            switch (item) {
              case MessageItem(:final message):
                messages++;
                if (capture) capturedMessages.add(message);
                if (recording) {
                  messagesRecorded++;
                  e2eUs.add(record.doneUs - message.receivedAtMs);
                }
              case DeletionItem():
                deletions++;
              case ClearItem() || NoticeItem():
                break;
            }
          }
        case ResyncEvent():
          resyncEvents++;
        case SessionEvent(:final detail):
          sessionEvents++;
          if (detail == 'bye') sawEnd = true;
        case HealthEvent():
          healthEvents++;
      }
    }
  }

  void resetSamples() {
    transportUs.clear();
    copyUs.clear();
    decodeUs.clear();
    dartPollUs.clear();
    payloadBytes.clear();
    e2eUs.clear();
    batchEvents.clear();
    messagesRecorded = 0;
  }

  Map<String, Object?> toJson() => {
    'polls': polls,
    'non_empty_polls': nonEmptyPolls,
    'messages_received': messages,
    'messages_received_in_window': messagesRecorded,
    'deletions_received': deletions,
    'resync_events': resyncEvents,
    'session_events': sessionEvents,
    'health_events': healthEvents,
    'max_events_in_poll': maxEventsInPoll,
    'transport_us': summarize(transportUs),
    'copy_us': summarize(copyUs),
    'decode_us': summarize(decodeUs),
    'dart_poll_us': summarize(dartPollUs),
    'payload_bytes': summarize(payloadBytes),
    'events_per_poll': summarize(batchEvents),
    'e2e_us': summarize(e2eUs),
  };
}

/// Converts a Rust-side nanosecond summary into microseconds (floats).
Map<String, Object?> nsSummaryToUs(Map<String, dynamic> summary) => {
  for (final entry in summary.entries)
    entry.key: entry.key == 'count'
        ? entry.value
        : (entry.value as num) / 1000.0,
};
