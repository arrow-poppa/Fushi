/// Variant C: `flutter_rust_bridge` 2.13.0 `StreamSink` over `poll_typed`.
///
/// This is the only file (besides `bin/run_c.dart`) that imports the generated bridge code
/// (`lib/src/rust/`, produced by `flutter_rust_bridge_codegen generate` in CI). Everything else
/// compiles without it, so a codegen failure removes variant C and nothing more.
///
/// FRB streams have no back-pressure of their own: the Rust side only emits while it holds the
/// single credit, and this driver hands the credit back with `ackBatch` after the consumer
/// callback returned. That keeps at most one batch in flight, and the hub keeps shedding
/// like it does for A, B and B2 while the credit is out.
library;

import 'dart:async';
import 'dart:convert';

import 'package:flutter_rust_bridge/flutter_rust_bridge_for_generated.dart';

import '../common/model.dart';
import '../rust/api.dart' as rust;
import '../rust/frb_generated.dart';
import 'driver.dart';

/// `RustLib.init` may run once per process: every driver of a worker uses the same library path,
/// so the first call wins and later drivers (the `reopen` and `shutdown` scenarios create many)
/// reuse it.
Future<void>? _frbReady;

Future<void> _ensureBridge(String path) =>
    _frbReady ??= RustLib.init(externalLibrary: ExternalLibrary.open(path));

final class FrbStreamDriver extends Driver {
  FrbStreamDriver(super.env, this.libraryPath);

  final String libraryPath;
  StreamSubscription<rust.PollDto>? _subscription;
  bool _stopped = false;

  /// Errors raised by the stream (reported by the scenarios).
  final List<Object> errors = [];

  @override
  Future<void> start() async {
    await _ensureBridge(libraryPath);
    final stream = rust.startStream(ctx: env.ctx, maxEvents: env.maxEvents);
    _subscription = stream.listen(
      _onPoll,
      onError: (Object error, StackTrace _) => errors.add(error),
      cancelOnError: false,
    );
  }

  void _onPoll(rust.PollDto dto) {
    final receivedUs = env.lib.nowUs();
    wakeupsReceived++;
    if (env.recordStamps) stamps.add(dto.emitUs);
    try {
      if (_stopped || sourceClosed) return;
      final poll = _toPoll(dto);
      final doneUs = env.lib.nowUs();
      deliver(
        PollRecord(
          poll: poll,
          doneUs: doneUs,
          transportUs: receivedUs - dto.emitUs,
          copyUs: 0,
          decodeUs: doneUs - receivedUs,
          bytes: 0,
        ),
      );
    } finally {
      if (!_stopped && !sourceClosed) rust.ackBatch(ctx: env.ctx);
    }
  }

  @override
  Future<void> stop() async {
    _stopped = true;
    try {
      rust.stopStream(ctx: env.ctx);
    } on Object {
      // The context may already be closed.
    }
    await _subscription?.cancel();
    _subscription = null;
  }
}

// ------------------------------------------------------------------- DTO to model mapping

Poll _toPoll(rust.PollDto dto) => Poll(
  events: [for (final e in dto.events) _event(e)],
  metrics: _metrics(dto.metrics),
  nextPollMs: dto.nextPollMs,
  active: dto.active,
);

Metrics _metrics(rust.MetricsDto m) => Metrics(
  queueDepth: m.queueDepth,
  maxQueueDepth: m.maxQueueDepth,
  droppedMessages: m.droppedMessages,
  droppedRetained: m.droppedRetained,
  eventsProcessed: m.eventsProcessed,
  duplicates: m.duplicates,
  staleRejected: m.staleRejected,
  batchesEmitted: m.batchesEmitted,
  delivered: m.delivered,
  reconnects: m.reconnects,
  keepaliveTimeouts: m.keepaliveTimeouts,
  malformed: m.malformed,
  resyncEpochs: m.resyncEpochs,
  resyncRequired: m.resyncRequired,
);

PollEvent _event(rust.EventDto e) {
  switch (e.kind) {
    case 1:
      return BatchEvent(
        generation: e.generation,
        items: [for (final i in e.items) _item(i)],
      );
    case 2:
      return ResyncEvent(
        generation: e.generation,
        epoch: e.epoch,
        reason: e.reason,
        droppedRetained: e.droppedRetained,
        replaySupported: e.replaySupported,
      );
    case 3:
      return SessionEvent(
        generation: e.generation,
        channel: e.channel,
        state: e.state,
        detail: e.detail,
      );
    case 4:
      return HealthEvent(jsonDecode(e.healthJson) as Json);
    default:
      throw StateError('unknown event kind ${e.kind}');
  }
}

Item _item(rust.ItemDto i) {
  switch (i.kind) {
    case 0:
      return MessageItem(_message(i.message!));
    case 1:
      return DeletionItem(
        messageId: i.messageId ?? '',
        userId: i.userId,
        login: i.login,
      );
    case 2:
      return ClearItem(userId: i.userId, login: i.login);
    case 3:
      return NoticeItem(
        noticeType: i.noticeType,
        systemMessage: i.systemMessage,
        text: i.text,
        messageId: i.messageId,
        userId: i.userId,
        login: i.login,
        displayName: i.displayName,
      );
    default:
      throw StateError('unknown item kind ${i.kind}');
  }
}

Message _message(rust.MessageDto m) => Message(
  id: m.id,
  channelId: m.channelId,
  channelLogin: m.channelLogin,
  userId: m.userId,
  login: m.login,
  displayName: m.displayName,
  color: m.color,
  badges: [for (final b in m.badges) Badge(b.setId, b.id, b.info)],
  fragments: [for (final f in m.fragments) _fragment(f)],
  text: m.text,
  messageType: m.messageType,
  reply: m.reply == null ? null : _reply(m.reply!),
  bits: m.bits,
  receivedAtMs: m.receivedAtMs,
  truncated: m.truncated,
);

Reply _reply(rust.ReplyDto r) => Reply(
  parentMessageId: r.parentMessageId,
  parentUserId: r.parentUserId,
  parentUserLogin: r.parentUserLogin,
  parentMessageBody: r.parentMessageBody,
  threadMessageId: r.threadMessageId,
);

Fragment _fragment(rust.FragmentDto f) {
  switch (f.kind) {
    case 0:
      return TextFragment(f.text);
    case 1:
      return EmoteFragment(
        id: f.id,
        name: f.name,
        url: f.url,
        animated: f.animated,
      );
    case 2:
      return GifFragment(
        id: f.id,
        asset: f.asset,
        width: f.width,
        height: f.height,
        previewUrl: f.previewUrl,
      );
    case 3:
      return CheermoteFragment(
        prefix: f.prefix,
        bits: f.bits,
        tier: f.tier,
        text: f.text,
      );
    case 4:
      return MentionFragment(
        userId: f.userId,
        login: f.login,
        name: f.mentionName,
        text: f.text,
      );
    case 5:
      return LinkFragment(url: f.url, text: f.text);
    case 6:
      return UnknownFragment(rawType: f.rawType, fallbackText: f.text);
    default:
      throw StateError('unknown fragment kind ${f.kind}');
  }
}
