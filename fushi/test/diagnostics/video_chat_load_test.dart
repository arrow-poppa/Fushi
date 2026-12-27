import 'package:flutter_test/flutter_test.dart';
import 'package:fushi/src/diagnostics/video_chat_load.dart';

void main() {
  test('a first reading has no interval', () {
    expect(
      const VideoChatLoadReading(
        panels: 1,
        updates: 7,
        rows: 40,
        emoteFrames: 5,
      ).describeSince(null),
      'chat=1 chat-updates=- chat-rows=- chat-emote-frames=-',
    );
  });

  test('a later reading gives what happened in between', () {
    expect(
      const VideoChatLoadReading(
        panels: 0,
        updates: 30,
        rows: 500,
        emoteFrames: 65,
      ).describeSince(
        const VideoChatLoadReading(
          panels: 1,
          updates: 7,
          rows: 40,
          emoteFrames: 5,
        ),
      ),
      'chat=0 chat-updates=23 chat-rows=460 chat-emote-frames=60',
    );
  });
}
