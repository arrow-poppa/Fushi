/// The Dart `FTB1` decoder against the grammar documented in
/// `native/fushi_twitch/src/codec.rs`.
///
/// No native library is needed: the frames are built here, by a writer that
/// follows the grammar byte for byte and takes the very JSON-shaped data the
/// timer-driven lane delivers. For every scenario the models built from that
/// JSON and the models decoded from the frame must match field by field (the
/// JSON lane and the binary lane are one behaviour); the other tests pin what a
/// frame may and may not contain and that no rejected frame can leak its
/// payload through an error.
@Timeout(Duration(minutes: 2))
library;

import 'dart:convert';
import 'dart:ffi';
import 'dart:math';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';
import 'package:fushi_twitch/fushi_twitch.dart';
import 'package:test/test.dart';

import 'support/describe.dart';

/// Every reason the decoder can give: static tags, never payload.
const _tags = {
  'magic',
  'version',
  'flags',
  'reserved',
  'bool',
  'opt tag',
  'truncated',
  'overflow',
  'limit',
  'utf8',
  'json',
  'fragment tag',
  'item tag',
  'event tag',
  'trailing bytes',
};

const _secret = 'SECRET-TOKEN-VALUE-0123456789';

void main() {
  group('frame header and metrics', () {
    test('an idle frame is the smallest valid one: 122 bytes', () {
      final frame = _poll();
      expect(frame.length, ftb1MinFrameBytes);
      expect(ftb1MinFrameBytes, 122);
      final poll = decodeFtb1Poll(frame);
      expect(poll.active, isTrue);
      expect(poll.nextPollMs, 33);
      expect(poll.eventCount, 0);
      expect(poll.events, isEmpty);
      expect(poll.auth, Ftb1AuthDelta.unchanged);
      expect(poll.authRecord, isNull);
    });

    test('active, the poll hint and every counter come back in wire order', () {
      final poll = decodeFtb1Poll(
        _poll(active: false, nextPollMs: 0xFFFFFFFF, resyncRequired: true),
      );
      expect(poll.active, isFalse);
      expect(poll.nextPollMs, 0xFFFFFFFF);
      final m = poll.metrics;
      expect([
        m.queueDepth,
        m.maxQueueDepth,
        m.droppedMessages,
        m.droppedRetained,
        m.eventsProcessed,
        m.duplicates,
        m.staleRejected,
        m.batchesEmitted,
        m.delivered,
        m.reconnects,
        m.keepaliveTimeouts,
        m.malformed,
        m.resyncEpochs,
      ], _metrics);
      expect(m.resyncRequired, isTrue);
      expect(
        describeMetrics(m),
        describeMetrics(ChatSessionMetrics.fromJson(_metricsJson(true))),
      );
    });

    test('a counter from the upper half of the unsigned range saturates', () {
      final poll = decodeFtb1Poll(
        _poll(metrics: [-1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0]),
      );
      expect(poll.metrics.queueDepth, 9223372036854775807);
      expect(poll.metrics.maxQueueDepth, 0);
    });
  });

  group('the binary lane is the JSON lane', () {
    test('a message with every fragment kind decodes to the same models', () {
      _expectEquivalent([
        _batch(7, [_richMessage()]),
      ]);
    });

    test('all four item kinds, in order', () {
      _expectEquivalent([
        _batch(9, [
          _message('a', 'first'),
          {
            'kind': 'deletion',
            'messageId': 'a',
            'userId': '7',
            'login': 'alice',
          },
          {'kind': 'deletion', 'messageId': 'b'},
          {'kind': 'clear', 'userId': '7', 'login': 'alice'},
          {'kind': 'clear'},
          {
            'kind': 'notice',
            'noticeType': 'sub',
            'systemMessage': 'Alice subscribed',
            'text': 'thanks',
            'messageId': 'n1',
            'userId': '7',
            'login': 'alice',
            'displayName': 'Alice',
          },
          {
            'kind': 'notice',
            'noticeType': 'announcement',
            'systemMessage': '',
            'text': '',
          },
          _message('z', 'last'),
        ]),
      ]);
    });

    test('every event kind, with credentials, in order', () {
      _expectEquivalent(
        [
          _session(3, 'connecting'),
          _batch(3, [_message('m', 'hi')]),
          {
            'type': 'resyncRequired',
            'sessionId': 'chat-3',
            'generation': 3,
            'epoch': 5,
            'reason': 'retained_overflow',
            'droppedRetained': 4976,
            'replaySupported': false,
          },
          _health(),
          _session(3, 'closed', detail: 'left'),
        ],
        active: false,
        nextPollMs: 250,
        resyncRequired: true,
        authRecord: _authRecord(),
      );
    });

    test('an empty optional string is the same as an absent one', () {
      _expectEquivalent([
        _session(4, 'error', detail: ''),
        _batch(4, [
          _message(
            'm',
            'x',
            extra: {
              'color': '',
              'reply': {
                'parentMessageId': 'p',
                'parentUserId': '',
                'parentUserLogin': '',
                'parentMessageBody': '',
                'threadMessageId': '',
              },
              'fragments': [
                {'type': 'mention', 'userId': '', 'login': '', 'text': '@x'},
                {
                  'type': 'gif',
                  'id': 'g',
                  'asset': 'a',
                  'previewUrl': '',
                  'width': 0,
                  'height': 0,
                },
              ],
            },
          ),
          {'kind': 'deletion', 'messageId': 'd', 'userId': '', 'login': ''},
        ]),
      ]);
      final batch =
          decodeFtb1Poll(
                _poll(
                  events: [
                    _batch(4, [
                      _message('m', 'x', extra: {'color': ''}),
                    ]),
                  ],
                ),
              ).events.single
              as ChatBatchEvent;
      expect((batch.items.single as ChatMessageItem).message.color, isNull);
    });

    test('every text survives byte for byte, and its fragments keep their '
        'offsets in UTF-16 units and in UTF-8 bytes', () {
      for (final text in _corpus) {
        final decoded = _roundTrip(_threeFragments(text));
        expect(decoded.text, text, reason: describeRunes(text));
        expect(decoded.text.codeUnits, text.codeUnits);
        final encoded = utf8.encode(decoded.text);
        expect(encoded, utf8.encode(text));
        // The fragments tile the text. Each one is found where the pieces
        // before it add up to, counted in the units a Dart string is indexed
        // by and in the bytes a native consumer (the Anki exporter, the
        // Immersion Kit lookup) indexes.
        var units = 0;
        var bytes = 0;
        for (final fragment in decoded.fragments) {
          final piece = fragment.plainText;
          final pieceBytes = utf8.encode(piece);
          expect(
            decoded.text.substring(units, units + piece.length),
            piece,
            reason: describeRunes(text),
          );
          expect(encoded.sublist(bytes, bytes + pieceBytes.length), pieceBytes);
          units += piece.length;
          bytes += pieceBytes.length;
        }
        expect(units, text.length);
        expect(bytes, encoded.length);
      }
    });

    test('a leading byte order mark is kept, as the JSON lane keeps it', () {
      final bom = String.fromCharCode(0xFEFF);
      for (final text in [
        bom,
        '${bom}hi',
        'h${bom}i',
        '$bom$bom',
        '$bom$bom${bom}x',
      ]) {
        final decoded = _roundTrip(_message(bom, text));
        expect(decoded.id, bom);
        expect(decoded.text, text);
        expect(decoded.text.codeUnits, text.codeUnits);
      }
      // The same in an optional string, and in a string that is not first.
      final optional = _roundTrip(
        _message('m', 'x', extra: {'color': '${bom}c'}),
      );
      expect(optional.color, '${bom}c');
    });

    test('a timestamp the platform cannot represent is no timestamp', () {
      // `DateTime` ends at 8.64e15 ms. Past it the JSON lane throws; the
      // binary lane keeps the message and leaves it undated.
      for (final ms in [
        0,
        8640000000000001,
        9000000000000000,
        9223372036854775807,
      ]) {
        final poll = decodeFtb1Poll(
          _poll(
            events: [
              _batch(1, [
                _message('m', 'x', extra: {'receivedAtMs': ms}),
              ]),
            ],
          ),
        );
        final message =
            ((poll.events.single as ChatBatchEvent).items.single
                    as ChatMessageItem)
                .message;
        expect(message.receivedAt, isNull, reason: '$ms');
        expect(message.text, 'x');
      }
      // Every representable one is what the JSON lane makes of it
      // (`_roundTrip` compares the two).
      for (final ms in [1, 1700000000123, 8640000000000000]) {
        final at = _roundTrip(
          _message('m', 'x', extra: {'receivedAtMs': ms}),
        ).receivedAt;
        expect(at, DateTime.fromMillisecondsSinceEpoch(ms, isUtc: true));
      }
      expect(
        _roundTrip(
          _message('m', 'x', extra: {'receivedAtMs': 1700000000123}),
        ).receivedAt,
        DateTime.utc(2023, 11, 14, 22, 13, 20, 123),
      );
    });

    test('a health report that is not an object is dropped, as the JSON lane '
        'drops it, and a frame with one is still valid', () {
      final w = _header().u32(2);
      w.u8(4).str('[1,2,3]');
      w.u8(3).u64(5).str('c').str('connected').u8(0);
      final poll = decodeFtb1Poll(w.done());
      expect(poll.eventCount, 2);
      expect(poll.events, hasLength(1));
      expect((poll.events.single as ChatSessionEvent).sessionId, 'chat-5');
    });

    test('credentials: unchanged, cleared and a record', () {
      final unchanged = decodeFtb1Poll(_poll());
      expect(unchanged.auth, Ftb1AuthDelta.unchanged);
      final cleared = decodeFtb1Poll(_poll(authCleared: true));
      expect(cleared.auth, Ftb1AuthDelta.cleared);
      expect(cleared.authRecord, isNull);
      final record = _authRecord();
      final updated = decodeFtb1Poll(_poll(authRecord: record));
      expect(updated.auth, Ftb1AuthDelta.updated);
      expect(updated.authRecord, equals(record));
    });
  });

  group('limits', () {
    test('the documented maxima are accepted', () {
      final events = [for (var i = 0; i < ftb1MaxEvents; i++) _session(1, 's')];
      expect(
        decodeFtb1Poll(_poll(events: events)).events,
        hasLength(ftb1MaxEvents),
      );
      final items = [
        for (var i = 0; i < ftb1MaxItemsPerBatch; i++)
          {'kind': 'deletion', 'messageId': 'd$i'},
      ];
      final batch =
          decodeFtb1Poll(_poll(events: [_batch(1, items)])).events.single
              as ChatBatchEvent;
      expect(batch.items, hasLength(ftb1MaxItemsPerBatch));
      final message = _message(
        'm',
        'x',
        extra: {
          'badges': [
            for (var i = 0; i < ftb1MaxBadges; i++)
              {'setId': 's$i', 'id': '$i', 'info': ''},
          ],
          'fragments': [
            for (var i = 0; i < ftb1MaxFragments; i++)
              {'type': 'text', 'text': ''},
          ],
        },
      );
      final decoded = _roundTrip(message);
      expect(decoded.badges, hasLength(ftb1MaxBadges));
      expect(decoded.fragments, hasLength(ftb1MaxFragments));
      final longest = _roundTrip(_message('m', 'a' * ftb1MaxStringBytes)).text;
      expect(longest.length, ftb1MaxStringBytes);
    });

    test('a count above its limit is refused, and one above the bytes that '
        'remain is refused before anything is reserved', () {
      _expectTag(_header().u32(0xFFFFFFFF).done(), 'limit');
      _expectTag(_header().u32(ftb1MaxEvents + 1).done(), 'limit');
      _expectTag(_header().u32(200).done(), 'truncated');

      _expectTag(
        _header().u32(1).u8(1).u64(7).u32(ftb1MaxItemsPerBatch + 1).done(),
        'limit',
      );
      _expectTag(_header().u32(1).u8(1).u64(7).u32(0xFFFFFFFF).done(), 'limit');
      _expectTag(_header().u32(1).u8(1).u64(7).u32(1000).done(), 'truncated');

      _expectTag((_messageStart()..u16(ftb1MaxBadges + 1)).done(), 'limit');
      _expectTag((_messageStart()..u16(0xFFFF)).done(), 'limit');
      _expectTag((_messageStart()..u16(60)).done(), 'truncated');
      _expectTag(
        (_messageStart()
              ..u16(0)
              ..u16(ftb1MaxFragments + 1))
            .done(),
        'limit',
      );
      _expectTag(
        (_messageStart()
              ..u16(0)
              ..u16(500))
            .done(),
        'truncated',
      );
    });

    test('a string above its limit, or longer than the frame, is refused', () {
      final base = _header().u32(1).u8(3).u64(1);
      _expectTag(
        (_W()
              ..raw(base.bytes)
              ..u32(ftb1MaxStringBytes + 1))
            .done(),
        'limit',
      );
      _expectTag(
        (_W()
              ..raw(base.bytes)
              ..u32(0xFFFFFFFF))
            .done(),
        'limit',
      );
      _expectTag(
        (_W()
              ..raw(base.bytes)
              ..u32(10)
              ..raw([0x61, 0x62, 0x63]))
            .done(),
        'truncated',
      );
      _expectTag(
        _poll(events: [_session(1, 'a' * (ftb1MaxStringBytes + 1))]),
        'limit',
      );
    });

    test('a frame above 16 MiB is refused without being read', () {
      _expectTag(Uint8List(ftb1MaxFrameBytes + 1), 'limit');
      // At the cap it is read like any other frame (and is not one).
      _expectTag(Uint8List(ftb1MaxFrameBytes), 'magic');
    });
  });

  group('rejected frames', () {
    test('the header is checked in wire order', () {
      _expectTag(Uint8List(0), 'truncated');
      _expectTag(Uint8List.fromList([0x46, 0x54, 0x42]), 'truncated');
      _expectTag(_header(magic: 'FTB2'.codeUnits).u32(0).done(), 'magic');
      _expectTag(_header(magic: 'ftb1'.codeUnits).u32(0).done(), 'magic');
      _expectTag(_header(version: 0).u32(0).done(), 'version');
      _expectTag(_header(version: 2).u32(0).done(), 'version');
      for (final flags in [3, 4, 0x10, 0x80, 0xFF]) {
        _expectTag(_header(flags: flags).u32(0).done(), 'flags');
      }
      for (final reserved in [1, 0x0100, 0xFFFF]) {
        _expectTag(_header(reserved: reserved).u32(0).done(), 'reserved');
      }
      _expectTag(_header(active: 2).u32(0).done(), 'bool');
      _expectTag(_header(resyncRequired: 2).u32(0).done(), 'bool');
    });

    test('every boolean and presence byte is 0 or 1', () {
      _expectTag(
        _poll(
          events: [
            {
              'type': 'resyncRequired',
              'generation': 1,
              'epoch': 1,
              'reason': 'r',
              'droppedRetained': 0,
              'replaySupported': false,
            },
          ],
          patch: (bytes) => bytes[bytes.length - 6] = 2,
        ),
        'bool',
      );
      _expectTag(
        _poll(
          events: [_session(1, 's')],
          patch: (bytes) => bytes[bytes.length - 1] = 2,
        ),
        'opt tag',
      );
      final fragment = (_messageStart()
        ..u16(0)
        ..u16(1)
        ..u8(1)
        ..str('i')
        ..str('n')
        ..str('u'));
      _expectTag((fragment..u8(2)).done(), 'bool');
      final reply = (_messageStart()
        ..u16(0)
        ..u16(0)
        ..str('t')
        ..str('text')
        ..u8(2));
      _expectTag(reply.done(), 'opt tag');
      final bits = (_messageStart()
        ..u16(0)
        ..u16(0)
        ..str('t')
        ..str('text')
        ..u8(0)
        ..u8(7));
      _expectTag(bits.done(), 'opt tag');
      final truncated = (_messageStart()
        ..u16(0)
        ..u16(0)
        ..str('t')
        ..str('text')
        ..u8(0)
        ..u8(0)
        ..u64(1)
        ..u8(2));
      _expectTag(truncated.done(), 'bool');
    });

    test('an unknown tag is refused where it appears', () {
      _expectTag(_header().u32(1).u8(0).done(), 'event tag');
      _expectTag(_header().u32(1).u8(5).done(), 'event tag');
      _expectTag(_header().u32(1).u8(255).done(), 'event tag');
      _expectTag(_header().u32(1).u8(1).u64(1).u32(1).u8(4).done(), 'item tag');
      final fragment = _messageStart()
        ..u16(0)
        ..u16(1)
        ..u8(7);
      _expectTag(fragment.done(), 'fragment tag');
    });

    test('text that is not UTF-8 is refused, whatever way it is broken', () {
      for (final broken in <List<int>>[
        [0x80],
        [0xC0, 0x80],
        [0xC1, 0xBF],
        [0xE0, 0x80, 0x80],
        [0xED, 0xA0, 0x80],
        [0xF4, 0x90, 0x80, 0x80],
        [0xF5, 0x80, 0x80, 0x80],
        [0xFF],
        [0xE3, 0x81],
        [0x61, 0xE3],
        [0xF0, 0x9F, 0x99],
      ]) {
        final w = _header().u32(1).u8(3).u64(1);
        w.u32(broken.length).raw(broken);
        _expectTag(w.done(), 'utf8');
      }
    });

    test('health and credential JSON must be JSON of the right shape', () {
      for (final text in ['', '{', '{"a":', 'nope', '{"a":1}}', '[1,']) {
        final w = _header().u32(1).u8(4).str(text);
        _expectTag(w.done(), 'json');
      }
      // Valid JSON that the health model cannot take is refused too: a list
      // that is not a list, and a number that is not a number once converted
      // (`1e999` parses to infinity, which has no integer value).
      for (final text in [
        '{"endpoints": 5}',
        '{"endpoints": "x"}',
        '{"endpoints": {"a": 1}}',
        '{"endpoints": [{"cooldownRemainingMs": 1e999}]}',
        '{"endpoints": [{"priority": -1e999, "successes": 1e999}]}',
      ]) {
        _expectTag(_header().u32(1).u8(4).str(text).done(), 'json');
      }
      for (final text in ['[]', '"x"', '1', 'null', 'true', '', '{', '{"a":']) {
        final w = _header(flags: 2).u32(0).str(text);
        _expectTag(w.done(), 'json');
      }
    });

    test('credential flags and the bytes after the events agree', () {
      // flags 2 promises a record; flags 0 and 1 promise nothing.
      _expectTag(_header(flags: 2).u32(0).done(), 'truncated');
      _expectTag(_header(flags: 1).u32(0).str('{}').done(), 'trailing bytes');
      _expectTag(_header().u32(0).str('{}').done(), 'trailing bytes');
      _expectTag(_header().u32(0).u8(0).done(), 'trailing bytes');
      _expectTag(
        _header(flags: 2).u32(0).str('{}').u8(0).done(),
        'trailing bytes',
      );
      final good = _poll(events: [_session(1, 's')]);
      _expectTag(Uint8List.fromList([...good, 0]), 'trailing bytes');
    });

    test('every strict prefix of a valid frame is refused, and only with '
        'its own error', () {
      final frame = _richPoll();
      decodeFtb1Poll(frame);
      for (var n = 0; n < frame.length; n++) {
        final prefix = Uint8List.sublistView(frame, 0, n);
        try {
          decodeFtb1Poll(prefix);
          fail('a prefix of $n bytes was accepted');
        } on Ftb1FormatException catch (error) {
          expect(_tags, contains(error.tag), reason: 'prefix $n');
        }
      }
    });

    test('a damaged frame is decoded or refused, never anything else', () {
      final frame = _richPoll();
      void attempt(Uint8List bytes) {
        try {
          decodeFtb1Poll(bytes);
        } on Ftb1FormatException catch (error) {
          expect(_tags, contains(error.tag));
          expect(error.toString(), 'ftb1: ${error.tag}');
        }
      }

      for (var i = 0; i < frame.length; i++) {
        for (var bit = 0; bit < 8; bit++) {
          final copy = Uint8List.fromList(frame);
          copy[i] ^= 1 << bit;
          attempt(copy);
        }
      }
      final random = Random(0xF7B1);
      for (var round = 0; round < 3000; round++) {
        final copy = Uint8List.fromList(frame);
        for (var k = 1 + random.nextInt(4); k > 0; k--) {
          copy[random.nextInt(copy.length)] = random.nextInt(256);
        }
        attempt(
          random.nextBool()
              ? copy
              : Uint8List.sublistView(copy, 0, random.nextInt(copy.length)),
        );
      }
    });
  });

  group('secrets', () {
    test('no error ever carries a piece of the frame', () {
      final poisoned = [
        _poll(
          events: [
            _batch(1, [_message('m', 'before $_secret after')]),
            _health(),
          ],
          authRecord: {'accessToken': _secret, 'refreshToken': _secret},
        ),
        // The secret sits in front of the damage in the same string.
        (_header().u32(1)
              ..u8(4)
              ..str('{"x":"$_secret"'))
            .done(),
        (_header(flags: 2).u32(0)..str('{"accessToken":"$_secret"')).done(),
        (_header(flags: 2).u32(0)..str('["$_secret"]')).done(),
        (_header().u32(1)
              ..u8(3)
              ..u64(1)
              ..u32(_secret.length + 2)
              ..raw(utf8.encode(_secret))
              ..raw([0xFF, 0xFE]))
            .done(),
      ];
      var refused = 0;
      for (final frame in poisoned) {
        for (var n = 0; n <= frame.length; n++) {
          try {
            decodeFtb1Poll(Uint8List.sublistView(frame, 0, n));
          } on Ftb1FormatException catch (error) {
            refused++;
            expect(error.toString(), isNot(contains(_secret)));
            expect(error.toString(), isNot(contains('SECRET')));
            expect(error.tag, isNot(contains('SECRET')));
          }
        }
      }
      expect(refused, greaterThan(100));
    });

    test('a decoded poll never prints its credentials', () {
      final poll = decodeFtb1Poll(
        _poll(authRecord: {'accessToken': _secret, 'refreshToken': _secret}),
      );
      expect(poll.authRecord!['accessToken'], _secret);
      expect(poll.toString(), isNot(contains(_secret)));
      expect(poll.toString(), isNot(contains('accessToken')));
    });
  });

  group('copyNativeBytes', () {
    test('copies aligned and unaligned ranges of every awkward size', () {
      final block = calloc<Uint8>(1100);
      try {
        for (var i = 0; i < 1100; i++) {
          block[i] = (i * 37 + 11) & 0xFF;
        }
        for (final shift in const [0, 1, 3, 7]) {
          for (final length in const [0, 1, 2, 7, 8, 9, 15, 16, 17, 64, 1000]) {
            final copy = copyNativeBytes(block + shift, length);
            expect(copy.length, length, reason: 'shift $shift');
            expect(copy.offsetInBytes, 0);
            expect(
              copy,
              orderedEquals([
                for (var i = 0; i < length; i++) ((i + shift) * 37 + 11) & 0xFF,
              ]),
              reason: 'shift $shift, length $length',
            );
          }
        }
      } finally {
        calloc.free(block);
      }
    });

    test('the copy is detached from the native memory', () {
      final block = calloc<Uint8>(64);
      try {
        for (var i = 0; i < 64; i++) {
          block[i] = i;
        }
        final copy = copyNativeBytes(block, 64);
        for (var i = 0; i < 64; i++) {
          block[i] = 0xEE;
        }
        expect(copy, orderedEquals([for (var i = 0; i < 64; i++) i]));
      } finally {
        calloc.free(block);
      }
      expect(() => copyNativeBytes(nullptr, -1), throwsRangeError);
      expect(copyNativeBytes(nullptr, 0), isEmpty);
    });

    test('a frame that went through native memory decodes the same', () {
      final frame = _richPoll();
      final block = calloc<Uint8>(frame.length + 8);
      try {
        for (final shift in const [0, 1, 3]) {
          for (var i = 0; i < frame.length; i++) {
            (block + shift)[i] = frame[i];
          }
          final copy = copyNativeBytes(block + shift, frame.length);
          expect(copy, orderedEquals(frame));
          expect(decodeFtb1Poll(copy).events, hasLength(4));
        }
      } finally {
        calloc.free(block);
      }
    });
  });
}

// ------------------------------------------------------------------- writer

/// Follows the grammar of `codec.rs` byte for byte.
final class _W {
  final bytes = <int>[];

  _W u8(int v) {
    bytes.add(v & 0xFF);
    return this;
  }

  _W u16(int v) => u8(v).u8(v >> 8);

  _W u32(int v) {
    for (var i = 0; i < 4; i++) {
      u8(v >> (8 * i));
    }
    return this;
  }

  _W u64(int v) {
    for (var i = 0; i < 8; i++) {
      u8(v >> (8 * i));
    }
    return this;
  }

  _W flag(bool v) => u8(v ? 1 : 0);

  _W raw(List<int> data) {
    bytes.addAll(data);
    return this;
  }

  _W str(String v) {
    final data = utf8.encode(v);
    return u32(data.length).raw(data);
  }

  _W optStr(Object? v) => v == null ? u8(0) : u8(1).str(v as String);

  _W optU32(Object? v) => v == null ? u8(0) : u8(1).u32(v as int);

  Uint8List done() => Uint8List.fromList(bytes);
}

const _metrics = [11, 12, 13, 14, 15, 16, 17, 18, 19, 20, 21, 22, 23];

Map<String, Object?> _metricsJson(bool resyncRequired) => {
  'queueDepth': _metrics[0],
  'maxQueueDepth': _metrics[1],
  'droppedMessages': _metrics[2],
  'droppedRetained': _metrics[3],
  'eventsProcessed': _metrics[4],
  'duplicates': _metrics[5],
  'staleRejected': _metrics[6],
  'batchesEmitted': _metrics[7],
  'delivered': _metrics[8],
  'reconnects': _metrics[9],
  'keepaliveTimeouts': _metrics[10],
  'malformed': _metrics[11],
  'resyncEpochs': _metrics[12],
  'resyncRequired': resyncRequired,
};

/// The poll header: magic, version, flags, reserved, active, next poll, the 13
/// counters and `resync_required`. The event count and what follows are left to
/// the caller.
_W _header({
  List<int> magic = const [0x46, 0x54, 0x42, 0x31],
  int version = 1,
  int flags = 0,
  int reserved = 0,
  int active = 1,
  int nextPollMs = 33,
  List<int> metrics = _metrics,
  int resyncRequired = 0,
}) {
  final w = _W()
    ..raw(magic)
    ..u8(version)
    ..u8(flags)
    ..u16(reserved)
    ..u8(active)
    ..u32(nextPollMs);
  for (final value in metrics) {
    w.u64(value);
  }
  return w..u8(resyncRequired);
}

/// A whole poll from JSON-shaped events (what the JSON lane delivers).
Uint8List _poll({
  List<Map<String, Object?>> events = const [],
  bool active = true,
  int nextPollMs = 33,
  List<int> metrics = _metrics,
  bool resyncRequired = false,
  bool authCleared = false,
  Map<String, Object?>? authRecord,
  void Function(Uint8List bytes)? patch,
}) {
  final w = _header(
    flags: authRecord != null
        ? 2
        : authCleared
        ? 1
        : 0,
    active: active ? 1 : 0,
    nextPollMs: nextPollMs,
    metrics: metrics,
    resyncRequired: resyncRequired ? 1 : 0,
  )..u32(events.length);
  for (final event in events) {
    _putEvent(w, event);
  }
  if (authRecord != null) w.str(jsonEncode(authRecord));
  final bytes = w.done();
  patch?.call(bytes);
  return bytes;
}

/// The start of a poll with one batch with one message item, up to (excluding)
/// the badge count.
_W _messageStart() => _header().u32(1)
  ..u8(1)
  ..u64(7)
  ..u32(1)
  ..u8(0)
  ..str('id')
  ..str('100')
  ..str('chan')
  ..str('7')
  ..str('alice')
  ..str('Alice')
  ..u8(0);

void _putFragment(_W w, Map<String, Object?> f) {
  switch (f['type']) {
    case 'text':
      w.u8(0).str(f['text'] as String);
    case 'emote':
      w
          .u8(1)
          .str(f['id'] as String)
          .str(f['name'] as String)
          .str(f['url'] as String)
          .flag(f['animated'] as bool);
    case 'gif':
      w
          .u8(2)
          .str(f['id'] as String)
          .str(f['asset'] as String)
          .optU32(f['width'])
          .optU32(f['height'])
          .optStr(f['previewUrl']);
    case 'cheermote':
      w
          .u8(3)
          .str(f['prefix'] as String)
          .u64(f['bits'] as int)
          .u64(f['tier'] as int)
          .str(f['text'] as String);
    case 'mention':
      w
          .u8(4)
          .optStr(f['userId'])
          .optStr(f['login'])
          .optStr(f['name'])
          .str(f['text'] as String);
    case 'link':
      w.u8(5).str(f['url'] as String).str(f['text'] as String);
    default:
      w.u8(6).str(f['rawType'] as String).str(f['fallbackText'] as String);
  }
}

void _putMessage(_W w, Map<String, Object?> m) {
  w
      .str(m['id'] as String)
      .str(m['channelId'] as String)
      .str(m['channelLogin'] as String)
      .str(m['userId'] as String)
      .str(m['login'] as String)
      .str(m['displayName'] as String)
      .optStr(m['color']);
  final badges = (m['badges'] as List).cast<Map<String, Object?>>();
  w.u16(badges.length);
  for (final b in badges) {
    w.str(b['setId'] as String).str(b['id'] as String).str(b['info'] as String);
  }
  final fragments = (m['fragments'] as List).cast<Map<String, Object?>>();
  w.u16(fragments.length);
  for (final f in fragments) {
    _putFragment(w, f);
  }
  w.str(m['text'] as String).str(m['messageType'] as String);
  final reply = m['reply'] as Map<String, Object?>?;
  if (reply == null) {
    w.u8(0);
  } else {
    w
        .u8(1)
        .str(reply['parentMessageId'] as String)
        .optStr(reply['parentUserId'])
        .optStr(reply['parentUserLogin'])
        .optStr(reply['parentMessageBody'])
        .optStr(reply['threadMessageId']);
  }
  final bits = m['bits'] as int?;
  if (bits == null) {
    w.u8(0);
  } else {
    w.u8(1).u64(bits);
  }
  w.u64(m['receivedAtMs'] as int).flag(m['truncated'] as bool);
}

void _putItem(_W w, Map<String, Object?> item) {
  switch (item['kind']) {
    case 'message':
      w.u8(0);
      _putMessage(w, item);
    case 'deletion':
      w
          .u8(1)
          .str(item['messageId'] as String)
          .optStr(item['userId'])
          .optStr(item['login']);
    case 'clear':
      w.u8(2).optStr(item['userId']).optStr(item['login']);
    case 'notice':
      w
          .u8(3)
          .str(item['noticeType'] as String)
          .str(item['systemMessage'] as String)
          .str(item['text'] as String)
          .optStr(item['messageId'])
          .optStr(item['userId'])
          .optStr(item['login'])
          .optStr(item['displayName']);
    default:
      throw ArgumentError('no such item: ${item['kind']}');
  }
}

void _putEvent(_W w, Map<String, Object?> e) {
  switch (e['type']) {
    case 'chatBatch':
      final items = (e['items'] as List).cast<Map<String, Object?>>();
      w.u8(1).u64(e['generation'] as int).u32(items.length);
      for (final item in items) {
        _putItem(w, item);
      }
    case 'resyncRequired':
      w
          .u8(2)
          .u64(e['generation'] as int)
          .u64(e['epoch'] as int)
          .u64(e['droppedRetained'] as int)
          .flag(e['replaySupported'] as bool)
          .str(e['reason'] as String);
    case 'session':
      w
          .u8(3)
          .u64(e['generation'] as int)
          .str(e['channel'] as String)
          .str(e['state'] as String)
          .optStr(e['detail']);
    case 'health':
      w.u8(4).str(jsonEncode(e));
    default:
      throw ArgumentError('no such event: ${e['type']}');
  }
}

// ---------------------------------------------------------------- scenarios

Map<String, Object?> _session(int generation, String state, {String? detail}) =>
    {
      'type': 'session',
      'sessionId': 'chat-$generation',
      'generation': generation,
      'channel': 'somechannel',
      'state': state,
      'detail': detail,
    };

Map<String, Object?> _batch(int generation, List<Map<String, Object?>> items) =>
    {
      'type': 'chatBatch',
      'sessionId': 'chat-$generation',
      'generation': generation,
      'items': items,
    };

Map<String, Object?> _health() => {
  'type': 'health',
  'endpoints': [
    {
      'id': 'e1',
      'name': 'Primary',
      'priority': 1,
      'enabled': true,
      'state': 'healthy',
      'consecutiveFailures': 0,
      'cooldownRemainingMs': 0,
      'lastLatencyMs': 120,
      'successes': 9,
      'failures': 1,
    },
    {
      'id': 'e2',
      'name': 'Backup',
      'priority': 2,
      'enabled': false,
      'state': 'cooling_down',
      'consecutiveFailures': 3,
      'cooldownRemainingMs': 30000,
      'lastError': 'timeout',
      'successes': 0,
      'failures': 3,
    },
  ],
};

Map<String, Object?> _authRecord() => {
  'v': 9,
  'userId': '42',
  'login': 'viewer',
  'scopes': ['user:read:chat', 'user:write:chat'],
  'expiresAtMs': 1893456000000,
  'nested': {
    'list': [1, 2.5, null, true, 'x'],
  },
};

/// A chat message in the JSON shape of the timer-driven lane.
Map<String, Object?> _message(
  String id,
  String text, {
  Map<String, Object?> extra = const {},
}) => {
  'kind': 'message',
  'id': id,
  'channelId': '100',
  'channelLogin': 'somechannel',
  'userId': '7',
  'login': 'alice',
  'displayName': 'Alice',
  'color': '#FF0000',
  'badges': const <Map<String, Object?>>[],
  'fragments': [
    {'type': 'text', 'text': text},
  ],
  'text': text,
  'messageType': 'text',
  'reply': null,
  'bits': null,
  'receivedAtMs': 1700000000000,
  'truncated': false,
  ...extra,
};

Map<String, Object?> _richMessage() => _message(
  'rich',
  'こんにちは Kappa @bob https://example.org/x ??',
  extra: {
    'color': '#00FF7F',
    'badges': [
      {'setId': 'moderator', 'id': '1', 'info': ''},
      {'setId': 'subscriber', 'id': '12', 'info': '14'},
    ],
    'fragments': [
      {'type': 'text', 'text': 'こんにちは '},
      {
        'type': 'emote',
        'id': '25',
        'name': 'Kappa',
        'url': 'https://static-cdn.example/emoticons/v2/25/static/dark/2.0',
        'animated': false,
      },
      {'type': 'text', 'text': ' '},
      {
        'type': 'mention',
        'userId': '8',
        'login': 'bob',
        'name': 'Bob',
        'text': '@bob',
      },
      {
        'type': 'mention',
        'userId': null,
        'login': null,
        'name': null,
        'text': '@nobody',
      },
      {'type': 'link', 'url': 'https://example.org/x', 'text': 'example.org/x'},
      {
        'type': 'gif',
        'id': 'g1',
        'asset': 'https://cdn.example/g1.gif',
        'width': 64,
        'height': 48,
        'previewUrl': 'https://cdn.example/g1.png',
      },
      {'type': 'gif', 'id': 'g2', 'asset': 'https://cdn.example/g2.gif'},
      {
        'type': 'cheermote',
        'prefix': 'Cheer',
        'bits': 100,
        'tier': 1,
        'text': 'Cheer100',
      },
      {'type': 'future_thing', 'rawType': 'future_thing', 'fallbackText': '??'},
    ],
    'reply': {
      'parentMessageId': 'p1',
      'parentUserId': '9',
      'parentUserLogin': 'carol',
      'parentMessageBody': 'the parent',
      'threadMessageId': 't1',
    },
    'bits': 100,
    'truncated': true,
  },
);

/// A frame with the four event kinds and a credential record.
Uint8List _richPoll() => _poll(
  events: [
    _session(7, 'connected'),
    _batch(7, [
      _richMessage(),
      {'kind': 'deletion', 'messageId': 'a', 'userId': '7', 'login': 'alice'},
      {'kind': 'clear'},
      {
        'kind': 'notice',
        'noticeType': 'sub',
        'systemMessage': 'Alice subscribed',
        'text': '',
        'messageId': 'n',
        'userId': '7',
        'login': 'alice',
        'displayName': 'Alice',
      },
    ]),
    {
      'type': 'resyncRequired',
      'sessionId': 'chat-7',
      'generation': 7,
      'epoch': 1,
      'reason': 'retained_overflow',
      'droppedRetained': 12,
      'replaySupported': false,
    },
    _health(),
  ],
  authRecord: _authRecord(),
);

/// Text a chat can carry, as code points where a character is invisible.
final _corpus = <String>[
  'hello chat, this is a plain ASCII message',
  'こんばんは！今日の配信も楽しみです',
  '初見です。よろしくお願いします🙏',
  '漢字とかなと한국어와 ไทย',
  'مرحبا بالجميع في هذا البث الرائع',
  'שלום לכולם, איזה סטרים מדהים',
  'mixed العربية and English و日本語 in one line',
  // e + combining acute, a + keycap, a family joined with zero width joiners,
  // flags, a skin tone and a variation selector.
  String.fromCharCodes([0x65, 0x301, 0x6C, 0x65, 0x300, 0x76, 0x65]),
  String.fromCharCodes([0x61, 0x20E3, 0x20, 0x31, 0xFE0F, 0x20E3]),
  String.fromCharCodes([
    0x1F468,
    0x200D,
    0x1F469,
    0x200D,
    0x1F467,
    0x200D,
    0x1F466,
  ]),
  String.fromCharCodes([0x1F1EF, 0x1F1F5, 0x1F1FA, 0x1F1F8]),
  String.fromCharCodes([0x1F44D, 0x1F3FD, 0x2764, 0xFE0F]),
  // Controls, separators and directional marks.
  String.fromCharCodes([0, 0x41, 0]),
  String.fromCharCodes([0x2028, 0x2029, 0x200F, 0x202E, 0x41]),
  // The edges of the code point space.
  String.fromCharCodes([0x10FFFF, 0xFFFF, 0xE000, 0x7F, 0x80, 0x7FF, 0x800]),
  '',
  'x' * 5000,
  '日本語' * 1000,
];

String describeRunes(String text) =>
    text.runes.take(24).map((r) => 'U+${r.toRadixString(16)}').join(' ');

// ---------------------------------------------------------------- helpers

/// Decodes [frame] and expects it to be refused with exactly [tag].
void _expectTag(Uint8List frame, String tag) {
  expect(_tags, contains(tag));
  expect(
    () => decodeFtb1Poll(frame),
    throwsA(
      isA<Ftb1FormatException>()
          .having((e) => e.tag, 'tag', tag)
          .having((e) => e.toString(), 'text', 'ftb1: $tag')
          .having((e) => e.offset, 'offset', greaterThanOrEqualTo(0)),
    ),
  );
}

Object _viaJsonEvent(Map<String, Object?> event) {
  final json = event.cast<String, dynamic>();
  return switch (event['type']) {
    'chatBatch' => ChatBatchEvent.fromJson(json),
    'resyncRequired' => ChatResyncEvent.fromJson(json),
    'session' => ChatSessionEvent.fromJson(json),
    'health' => EndpointHealthEvent.fromJson(json),
    _ => throw ArgumentError('no such event'),
  };
}

NormalizedChatMessage _viaJson(Map<String, Object?> message) =>
    NormalizedChatMessage.fromJson(message.cast<String, dynamic>());

NormalizedChatMessage _roundTrip(Map<String, Object?> message) {
  final poll = decodeFtb1Poll(
    _poll(
      events: [
        _batch(1, [message]),
      ],
    ),
  );
  final decoded =
      ((poll.events.single as ChatBatchEvent).items.single as ChatMessageItem)
          .message;
  // The same message through the JSON models, to the last field.
  expect(
    describeMessage(decoded, withTime: true),
    describeMessage(_viaJson(message), withTime: true),
  );
  return decoded;
}

/// The binary lane and the JSON lane deliver the same models for [events].
void _expectEquivalent(
  List<Map<String, Object?>> events, {
  bool active = true,
  int nextPollMs = 33,
  bool resyncRequired = false,
  Map<String, Object?>? authRecord,
}) {
  final poll = decodeFtb1Poll(
    _poll(
      events: events,
      active: active,
      nextPollMs: nextPollMs,
      resyncRequired: resyncRequired,
      authRecord: authRecord,
    ),
  );
  expect(poll.active, active);
  expect(poll.nextPollMs, nextPollMs);
  expect(poll.eventCount, events.length);
  expect(
    describeMetrics(poll.metrics),
    describeMetrics(ChatSessionMetrics.fromJson(_metricsJson(resyncRequired))),
  );
  expect(poll.events, hasLength(events.length));
  for (var i = 0; i < events.length; i++) {
    expect(
      describeEvent(poll.events[i]),
      describeEvent(_viaJsonEvent(events[i])),
      reason: 'event $i (${events[i]['type']})',
    );
  }
  if (authRecord == null) {
    expect(poll.auth, Ftb1AuthDelta.unchanged);
  } else {
    expect(poll.auth, Ftb1AuthDelta.updated);
    expect(poll.authRecord, equals(authRecord));
  }
}

/// [text] cut into [parts] pieces at code point boundaries (a piece may be
/// empty).
List<String> _split(String text, int parts) {
  final runes = text.runes.toList();
  return [
    for (var i = 0; i < parts; i++)
      String.fromCharCodes(
        runes.sublist(
          runes.length * i ~/ parts,
          runes.length * (i + 1) ~/ parts,
        ),
      ),
  ];
}

/// A message whose fragments (text, link, mention) tile [text].
Map<String, Object?> _threeFragments(String text) {
  final pieces = _split(text, 3);
  return _message(
    'm',
    text,
    extra: {
      'fragments': [
        {'type': 'text', 'text': pieces[0]},
        {'type': 'link', 'url': 'https://example.org/', 'text': pieces[1]},
        {
          'type': 'mention',
          'userId': '1',
          'login': 'a',
          'name': 'A',
          'text': pieces[2],
        },
      ],
    },
  );
}
