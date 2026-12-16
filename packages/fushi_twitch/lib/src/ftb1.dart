part of '../fushi_twitch.dart';

// `FTB1` v1: the compact, versioned binary form of ONE poll result, the payload
// of the coalesced `DartPort` transport (Variant B2 of the M1.5b benchmark).
// It carries exactly what `ftw_poll_events` carries as JSON, without a JSON
// tree on either side of the boundary.
//
// The native encoder and its reference decoder live in
// `native/fushi_twitch/src/codec.rs`; this file mirrors that decoder rule for
// rule, including every limit, so that a frame is accepted or rejected by both
// for the same reason. The grammar is documented there. In short:
//
//   poll    := "FTB1" version:u8 flags:u8 reserved:u16 active:u8
//              next_poll_ms:u32 metrics event_count:u32 event* [auth:str]
//   metrics := 13 * u64, resync_required:u8
//   str     := len:u32 utf8-bytes        opt_str := present:u8 [str]
//
// Everything is little-endian. A frame is rejected, never repaired.

/// The only frame version this decoder reads.
const int ftb1Version = 1;

/// Size of a frame without events and without credentials: header (8) + active
/// (1) + next poll (4) + metrics (13 * 8 + 1) + event count (4). No valid frame
/// is shorter.
const int ftb1MinFrameBytes = 122;

/// The largest frame the decoder accepts. A longer one is rejected without
/// being copied.
const int ftb1MaxFrameBytes = 16 * 1024 * 1024;
const int ftb1MaxEvents = 256;
const int ftb1MaxItemsPerBatch = 1024;
const int ftb1MaxBadges = 64;
const int ftb1MaxFragments = 512;

/// The longest string (and health or credential JSON text) accepted, in bytes.
const int ftb1MaxStringBytes = 1024 * 1024;

const int _ftb1FlagAuthCleared = 0x01;
const int _ftb1FlagAuthRecord = 0x02;
const int _ftb1Int64Max = 0x7FFFFFFFFFFFFFFF;

/// Largest millisecond count `DateTime` represents.
const int _ftb1MaxDateTimeMs = 8640000000000000;

/// Why a frame was rejected: one of a fixed set of static tags (`magic`,
/// `version`, `flags`, `reserved`, `bool`, `opt tag`, `truncated`, `overflow`,
/// `limit`, `utf8`, `json`, `fragment tag`, `item tag`, `event tag`,
/// `trailing bytes`) and the position in the frame where decoding stopped.
/// Never a piece of the payload: a frame can carry chat text and credentials,
/// and an error text must be safe to log.
final class Ftb1FormatException implements Exception {
  const Ftb1FormatException(this.tag, this.offset);
  final String tag;

  /// Byte position in the frame. A number, never content.
  final int offset;

  @override
  String toString() => 'ftb1: $tag';
}

/// What a poll reports about the credentials, next to the chat events.
enum Ftb1AuthDelta {
  /// Nothing changed.
  unchanged,

  /// The credentials were cleared: wipe the vault.
  cleared,

  /// The credentials changed: persist [Ftb1PollResult.authRecord].
  updated,
}

/// One decoded poll: the typed counterpart of the JSON poll envelope.
final class Ftb1PollResult {
  const Ftb1PollResult._({
    required this.active,
    required this.nextPollMs,
    required this.metrics,
    required this.eventCount,
    required this.events,
    required this.auth,
    required this.authRecord,
  });

  final bool active;

  /// When the core wants to be polled next if more is queued.
  final int nextPollMs;
  final ChatSessionMetrics metrics;

  /// Events the frame carried, including any dropped by the decoder.
  final int eventCount;

  /// [ChatBatchEvent], [ChatResyncEvent], [ChatSessionEvent] and
  /// [EndpointHealthEvent], in arrival order.
  final List<Object> events;
  final Ftb1AuthDelta auth;

  /// The new vault record when [auth] is [Ftb1AuthDelta.updated]. Holds tokens:
  /// never printed.
  final Map<String, dynamic>? authRecord;

  @override
  String toString() =>
      'Ftb1PollResult(events: ${events.length}, auth: ${auth.name})';
}

/// Copies [length] bytes at [source] into a new Dart-owned list.
///
/// Reads the native memory through typed pointers only and never creates a
/// view onto it, so the result can never alias memory the library frees. When
/// the source is 8-byte aligned (the library's allocator always hands out such
/// memory) it moves a word at a time; any other address falls back to bytes.
Uint8List copyNativeBytes(Pointer<Uint8> source, int length) {
  if (length < 0) throw RangeError.value(length, 'length');
  if (length == 0) return Uint8List(0);
  final copy = Uint8List(length);
  final words = length >> 3;
  var done = 0;
  if (words > 0 && (source.address & 7) == 0 && (copy.offsetInBytes & 7) == 0) {
    final from = source.cast<Uint64>();
    final to = copy.buffer.asUint64List(copy.offsetInBytes, words);
    for (var i = 0; i < words; i++) {
      to[i] = from[i];
    }
    done = words << 3;
  }
  for (var i = done; i < length; i++) {
    copy[i] = source[i];
  }
  return copy;
}

/// Decodes one `FTB1` poll frame. Throws [Ftb1FormatException], and only that,
/// for a frame that does not follow the grammar or exceeds a limit.
Ftb1PollResult decodeFtb1Poll(Uint8List bytes) {
  if (bytes.length > ftb1MaxFrameBytes) {
    throw const Ftb1FormatException('limit', 0);
  }
  final r = _Ftb1Reader(bytes);
  r._magic();
  if (r._u8() != ftb1Version) r._failBack('version', 1);
  final flags = r._u8();
  if (flags != 0 &&
      flags != _ftb1FlagAuthCleared &&
      flags != _ftb1FlagAuthRecord) {
    r._failBack('flags', 1);
  }
  if (r._u16() != 0) r._failBack('reserved', 2);
  final active = r._bool();
  final nextPollMs = r._u32();
  final metrics = r._metrics();
  final count = r._count(r._u32(), ftb1MaxEvents);
  final events = <Object>[];
  for (var i = 0; i < count; i++) {
    final event = r._event();
    if (event != null) events.add(event);
  }
  var delta = Ftb1AuthDelta.unchanged;
  Map<String, dynamic>? record;
  if (flags == _ftb1FlagAuthCleared) {
    delta = Ftb1AuthDelta.cleared;
  } else if (flags == _ftb1FlagAuthRecord) {
    final value = r._json();
    if (value is! Map) r._failBack('json', 0);
    delta = Ftb1AuthDelta.updated;
    record = _asJson(value);
  }
  if (r.remaining != 0) r._fail('trailing bytes');
  return Ftb1PollResult._(
    active: active,
    nextPollMs: nextPollMs,
    metrics: metrics,
    eventCount: count,
    events: List.unmodifiable(events),
    auth: delta,
    authRecord: record,
  );
}

/// Strict on malformed input: it throws where a lenient decoder would repair.
const Utf8Decoder _ftb1StrictUtf8 = Utf8Decoder();

/// U+FEFF, built from its code point so that no invisible character sits in the
/// source. See `_Ftb1Reader._str`.
final String _ftb1Bom = String.fromCharCode(0xFEFF);

String _ftb1SessionId(int generation) => 'chat-$generation';

DateTime? _ftb1Epoch(int ms) => ms > 0 && ms <= _ftb1MaxDateTimeMs
    ? DateTime.fromMillisecondsSinceEpoch(ms, isUtc: true)
    : null;

/// Optional strings follow the JSON lane: an empty one is `null`.
String? _ftb1Optional(String? value) =>
    value == null || value.isEmpty ? null : value;

final class _Ftb1Reader {
  _Ftb1Reader(Uint8List bytes)
    : _bytes = bytes,
      _data = ByteData.sublistView(bytes);

  final Uint8List _bytes;
  final ByteData _data;
  int _pos = 0;

  int get remaining => _bytes.length - _pos;

  Never _fail(String tag) => throw Ftb1FormatException(tag, _pos);

  /// Fails at a position that lies [back] bytes behind the cursor (the field
  /// that was just read).
  Never _failBack(String tag, int back) =>
      throw Ftb1FormatException(tag, _pos - back);

  void _need(int n) {
    if (n > remaining) _fail('truncated');
  }

  void _magic() {
    _need(4);
    if (_bytes[0] != 0x46 ||
        _bytes[1] != 0x54 ||
        _bytes[2] != 0x42 ||
        _bytes[3] != 0x31) {
      throw const Ftb1FormatException('magic', 0);
    }
    _pos = 4;
  }

  int _u8() {
    _need(1);
    return _bytes[_pos++];
  }

  int _u16() {
    _need(2);
    final value = _data.getUint16(_pos, Endian.little);
    _pos += 2;
    return value;
  }

  int _u32() {
    _need(4);
    final value = _data.getUint32(_pos, Endian.little);
    _pos += 4;
    return value;
  }

  /// A counter or id. Dart's `int` is signed, so a value from the upper half of
  /// the unsigned range saturates instead of turning negative.
  int _u64() {
    _need(8);
    final value = _data.getUint64(_pos, Endian.little);
    _pos += 8;
    return value < 0 ? _ftb1Int64Max : value;
  }

  bool _bool() {
    final value = _u8();
    if (value > 1) _failBack('bool', 1);
    return value == 1;
  }

  /// A presence byte: `0` absent, `1` present.
  bool _present() {
    final value = _u8();
    if (value > 1) _failBack('opt tag', 1);
    return value == 1;
  }

  /// Validates an element count BEFORE anything is reserved for it: it must
  /// respect [max], and every element takes at least one byte, so it cannot
  /// exceed what is left.
  int _count(int count, int max) {
    if (count > max) _failBack('limit', 0);
    if (count > remaining) _failBack('truncated', 0);
    return count;
  }

  String _str() {
    final length = _u32();
    if (length > ftb1MaxStringBytes) _failBack('limit', 4);
    _need(length);
    final start = _pos;
    _pos += length;
    if (length == 0) return '';
    final String text;
    try {
      text = _ftb1StrictUtf8.convert(_bytes, start, _pos);
    } on FormatException {
      throw Ftb1FormatException('utf8', start);
    }
    // `Utf8Decoder` drops a leading byte order mark. Chat text may legitimately
    // start with U+FEFF, and the JSON lane keeps it, so put it back.
    if (length >= 3 &&
        _bytes[start] == 0xEF &&
        _bytes[start + 1] == 0xBB &&
        _bytes[start + 2] == 0xBF) {
      return _ftb1Bom + text;
    }
    return text;
  }

  String? _optStr() => _present() ? _ftb1Optional(_str()) : null;

  int? _optU32() => _present() ? _u32() : null;

  /// A string that must hold valid JSON.
  Object? _json() {
    final text = _str();
    try {
      return jsonDecode(text);
    } on FormatException {
      throw Ftb1FormatException('json', _pos);
    }
  }

  ChatSessionMetrics _metrics() {
    final queueDepth = _u64();
    final maxQueueDepth = _u64();
    final droppedMessages = _u64();
    final droppedRetained = _u64();
    final eventsProcessed = _u64();
    final duplicates = _u64();
    final staleRejected = _u64();
    final batchesEmitted = _u64();
    final delivered = _u64();
    final reconnects = _u64();
    final keepaliveTimeouts = _u64();
    final malformed = _u64();
    final resyncEpochs = _u64();
    final resyncRequired = _bool();
    return ChatSessionMetrics._(
      queueDepth: queueDepth,
      maxQueueDepth: maxQueueDepth,
      droppedMessages: droppedMessages,
      droppedRetained: droppedRetained,
      eventsProcessed: eventsProcessed,
      duplicates: duplicates,
      staleRejected: staleRejected,
      batchesEmitted: batchesEmitted,
      delivered: delivered,
      reconnects: reconnects,
      keepaliveTimeouts: keepaliveTimeouts,
      malformed: malformed,
      resyncEpochs: resyncEpochs,
      resyncRequired: resyncRequired,
    );
  }

  ChatFragment _fragment() {
    switch (_u8()) {
      case 0:
        return TextChatFragment(_str());
      case 1:
        final id = _str();
        final name = _str();
        final url = _str();
        final animated = _bool();
        return EmoteChatFragment(
          id: id,
          name: name,
          url: url,
          animated: animated,
        );
      case 2:
        final id = _str();
        final asset = _str();
        final width = _optU32();
        final height = _optU32();
        final previewUrl = _optStr();
        return GifChatFragment(
          id: id,
          asset: asset,
          width: width,
          height: height,
          previewUrl: previewUrl,
        );
      case 3:
        final prefix = _str();
        final bits = _u64();
        final tier = _u64();
        final text = _str();
        return CheermoteChatFragment(
          prefix: prefix,
          bits: bits,
          tier: tier,
          text: text,
        );
      case 4:
        final userId = _optStr();
        final login = _optStr();
        final name = _optStr();
        final text = _str();
        return MentionChatFragment(
          userId: userId,
          login: login,
          name: name,
          text: text,
        );
      case 5:
        final url = _str();
        final text = _str();
        return LinkChatFragment(url: url, text: text);
      case 6:
        final rawType = _str();
        final fallbackText = _str();
        return UnknownChatFragment(
          rawType: rawType,
          fallbackText: fallbackText,
        );
      default:
        _failBack('fragment tag', 1);
    }
  }

  ChatReply _reply() {
    final parentMessageId = _str();
    final parentUserId = _optStr();
    final parentUserLogin = _optStr();
    final parentMessageBody = _optStr();
    final threadMessageId = _optStr();
    return ChatReply._(
      parentMessageId: parentMessageId,
      parentUserId: parentUserId,
      parentUserLogin: parentUserLogin,
      parentMessageBody: parentMessageBody,
      threadMessageId: threadMessageId,
    );
  }

  NormalizedChatMessage _message() {
    final id = _str();
    final channelId = _str();
    final channelLogin = _str();
    final userId = _str();
    final login = _str();
    final displayName = _str();
    final color = _optStr();
    final badgeCount = _count(_u16(), ftb1MaxBadges);
    final badges = <ChatBadge>[];
    for (var i = 0; i < badgeCount; i++) {
      final setId = _str();
      final badgeId = _str();
      final info = _str();
      badges.add(ChatBadge._(setId, badgeId, info));
    }
    final fragmentCount = _count(_u16(), ftb1MaxFragments);
    final fragments = <ChatFragment>[];
    for (var i = 0; i < fragmentCount; i++) {
      fragments.add(_fragment());
    }
    final text = _str();
    final messageType = _str();
    final reply = _present() ? _reply() : null;
    final bits = _present() ? _u64() : null;
    final receivedAtMs = _u64();
    final truncated = _bool();
    return NormalizedChatMessage._(
      id: id,
      channelId: channelId,
      channelLogin: channelLogin,
      userId: userId,
      login: login,
      displayName: displayName,
      color: color,
      badges: List.unmodifiable(badges),
      fragments: List.unmodifiable(fragments),
      text: text,
      messageType: messageType,
      reply: reply,
      bits: bits,
      receivedAt: _ftb1Epoch(receivedAtMs),
      truncated: truncated,
    );
  }

  ChatItem _item() {
    switch (_u8()) {
      case 0:
        return ChatMessageItem(_message());
      case 1:
        final messageId = _str();
        final userId = _optStr();
        final login = _optStr();
        return ChatDeletionItem(
          messageId: messageId,
          userId: userId,
          login: login,
        );
      case 2:
        final userId = _optStr();
        final login = _optStr();
        return ChatClearItem(userId: userId, login: login);
      case 3:
        final noticeType = _str();
        final systemMessage = _str();
        final text = _str();
        final messageId = _optStr();
        _optStr(); // the notice's user id: the JSON lane's model has no field
        final login = _optStr();
        final displayName = _optStr();
        return ChatNoticeItem(
          noticeType: noticeType,
          systemMessage: systemMessage,
          text: text,
          messageId: messageId,
          login: login,
          displayName: displayName,
        );
      default:
        _failBack('item tag', 1);
    }
  }

  /// One event, or `null` for a health report that is not a JSON object (the
  /// JSON lane ignores those too).
  Object? _event() {
    switch (_u8()) {
      case 1:
        final generation = _u64();
        final count = _count(_u32(), ftb1MaxItemsPerBatch);
        final items = <ChatItem>[];
        for (var i = 0; i < count; i++) {
          items.add(_item());
        }
        return ChatBatchEvent._(
          sessionId: _ftb1SessionId(generation),
          generation: generation,
          items: List.unmodifiable(items),
        );
      case 2:
        final generation = _u64();
        final epoch = _u64();
        final droppedRetained = _u64();
        final replaySupported = _bool();
        final reason = _str();
        return ChatResyncEvent._(
          sessionId: _ftb1SessionId(generation),
          generation: generation,
          epoch: epoch,
          reason: reason,
          droppedRetained: droppedRetained,
          replaySupported: replaySupported,
        );
      case 3:
        final generation = _u64();
        final channel = _str();
        final state = _str();
        final detail = _optStr();
        return ChatSessionEvent._(
          sessionId: _ftb1SessionId(generation),
          generation: generation,
          channel: channel,
          state: state,
          detail: detail,
        );
      case 4:
        final value = _json();
        if (value is! Map) return null;
        try {
          return EndpointHealthEvent.fromJson(_asJson(value));
        } catch (_) {
          // Valid JSON of a shape or a magnitude the model does not accept (its
          // list fields are casts, its numbers are converted, and `1e999` is
          // infinity): a rejected frame, like any other malformed one. The
          // decoder promises to throw `Ftb1FormatException` and nothing else.
          throw Ftb1FormatException('json', _pos);
        }
      default:
        _failBack('event tag', 1);
    }
  }
}
