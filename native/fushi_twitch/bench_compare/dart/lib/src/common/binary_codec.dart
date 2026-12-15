/// Decoder of the compact binary poll format (variant B2).
///
/// Mirrors `bench_compare/transport_common/src/codec.rs` field for field (see the grammar at
/// the top of that file). It builds the same model classes the JSON path builds, directly from
/// the bytes, without an intermediate `Map`.
library;

import 'dart:convert';
import 'dart:typed_data';

import 'model.dart';

const List<int> _magic = [0x46, 0x54, 0x42, 0x31]; // "FTB1"
const int _version = 1;

final class BinaryFormatException implements Exception {
  const BinaryFormatException(this.message);
  final String message;
  @override
  String toString() => 'BinaryFormatException: $message';
}

final class _Reader {
  _Reader(this.bytes) : data = ByteData.sublistView(bytes);

  final Uint8List bytes;
  final ByteData data;
  int pos = 0;

  int u8() => data.getUint8(pos++);

  bool boolean() => u8() != 0;

  int u16() {
    final v = data.getUint16(pos, Endian.little);
    pos += 2;
    return v;
  }

  int u32() {
    final v = data.getUint32(pos, Endian.little);
    pos += 4;
    return v;
  }

  int u64() {
    final v = data.getUint64(pos, Endian.little);
    pos += 8;
    return v;
  }

  String str() {
    final length = u32();
    final text = utf8.decode(Uint8List.sublistView(bytes, pos, pos + length));
    pos += length;
    return text;
  }

  String? optStr() => u8() == 0 ? null : str();

  int? optU32() => u8() == 0 ? null : u32();
}

Fragment _fragment(_Reader r) {
  switch (r.u8()) {
    case 0:
      return TextFragment(r.str());
    case 1:
      return EmoteFragment(
        id: r.str(),
        name: r.str(),
        url: r.str(),
        animated: r.boolean(),
      );
    case 2:
      return GifFragment(
        id: r.str(),
        asset: r.str(),
        width: r.optU32(),
        height: r.optU32(),
        previewUrl: r.optStr(),
      );
    case 3:
      return CheermoteFragment(
        prefix: r.str(),
        bits: r.u64(),
        tier: r.u64(),
        text: r.str(),
      );
    case 4:
      return MentionFragment(
        userId: r.optStr(),
        login: r.optStr(),
        name: r.optStr(),
        text: r.str(),
      );
    case 5:
      return LinkFragment(url: r.str(), text: r.str());
    case 6:
      return UnknownFragment(rawType: r.str(), fallbackText: r.str());
    default:
      throw const BinaryFormatException('fragment tag');
  }
}

Message _message(_Reader r) {
  final id = r.str();
  final channelId = r.str();
  final channelLogin = r.str();
  final userId = r.str();
  final login = r.str();
  final displayName = r.str();
  final color = r.optStr();
  final badgeCount = r.u16();
  final badges = <Badge>[
    for (var i = 0; i < badgeCount; i++) Badge(r.str(), r.str(), r.str()),
  ];
  final fragmentCount = r.u16();
  final fragments = <Fragment>[
    for (var i = 0; i < fragmentCount; i++) _fragment(r),
  ];
  final text = r.str();
  final messageType = r.str();
  final Reply? reply = r.u8() == 0
      ? null
      : Reply(
          parentMessageId: r.str(),
          parentUserId: r.optStr(),
          parentUserLogin: r.optStr(),
          parentMessageBody: r.optStr(),
          threadMessageId: r.optStr(),
        );
  final int? bits = r.u8() == 0 ? null : r.u64();
  final receivedAtMs = r.u64();
  final truncated = r.boolean();
  return Message(
    id: id,
    channelId: channelId,
    channelLogin: channelLogin,
    userId: userId,
    login: login,
    displayName: displayName,
    color: color,
    badges: badges,
    fragments: fragments,
    text: text,
    messageType: messageType,
    reply: reply,
    bits: bits,
    receivedAtMs: receivedAtMs,
    truncated: truncated,
  );
}

Item _item(_Reader r) {
  switch (r.u8()) {
    case 0:
      return MessageItem(_message(r));
    case 1:
      return DeletionItem(
        messageId: r.str(),
        userId: r.optStr(),
        login: r.optStr(),
      );
    case 2:
      return ClearItem(userId: r.optStr(), login: r.optStr());
    case 3:
      return NoticeItem(
        noticeType: r.str(),
        systemMessage: r.str(),
        text: r.str(),
        messageId: r.optStr(),
        userId: r.optStr(),
        login: r.optStr(),
        displayName: r.optStr(),
      );
    default:
      throw const BinaryFormatException('item tag');
  }
}

PollEvent _event(_Reader r) {
  switch (r.u8()) {
    case 1:
      final generation = r.u64();
      final count = r.u32();
      return BatchEvent(
        generation: generation,
        items: <Item>[for (var i = 0; i < count; i++) _item(r)],
      );
    case 2:
      final generation = r.u64();
      final epoch = r.u64();
      final droppedRetained = r.u64();
      final replaySupported = r.boolean();
      return ResyncEvent(
        generation: generation,
        epoch: epoch,
        reason: r.str(),
        droppedRetained: droppedRetained,
        replaySupported: replaySupported,
      );
    case 3:
      final generation = r.u64();
      return SessionEvent(
        generation: generation,
        channel: r.str(),
        state: r.str(),
        detail: r.optStr(),
      );
    case 4:
      return HealthEvent(jsonDecode(r.str()) as Json);
    default:
      throw const BinaryFormatException('event tag');
  }
}

/// Decodes one poll buffer. `bytes` must be a copy that Dart owns (never a view of native
/// memory).
Poll decodePoll(Uint8List bytes) {
  final r = _Reader(bytes);
  for (final expected in _magic) {
    if (r.u8() != expected) throw const BinaryFormatException('magic');
  }
  if (r.u8() != _version) throw const BinaryFormatException('version');
  r.u8(); // flags
  r.u16(); // reserved
  final active = r.boolean();
  final nextPollMs = r.u32();
  final metrics = Metrics(
    queueDepth: r.u64(),
    maxQueueDepth: r.u64(),
    droppedMessages: r.u64(),
    droppedRetained: r.u64(),
    eventsProcessed: r.u64(),
    duplicates: r.u64(),
    staleRejected: r.u64(),
    batchesEmitted: r.u64(),
    delivered: r.u64(),
    reconnects: r.u64(),
    keepaliveTimeouts: r.u64(),
    malformed: r.u64(),
    resyncEpochs: r.u64(),
    resyncRequired: r.boolean(),
  );
  final count = r.u32();
  final events = <PollEvent>[for (var i = 0; i < count; i++) _event(r)];
  if (r.pos != bytes.length)
    throw const BinaryFormatException('trailing bytes');
  return Poll(
    events: events,
    metrics: metrics,
    nextPollMs: nextPollMs,
    active: active,
  );
}
