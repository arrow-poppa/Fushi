import 'dart:async';

import 'package:flutter/rendering.dart' show RenderParagraph;
import 'package:fushi/src/media/video/live_chat_lookup.dart';
import 'package:fushi/src/media/video/video_live_chat_panel.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fushi/src/media/video/twitch/twitch_live_chat_controller.dart';
import 'package:fushi/src/media/video/video_live_chat_controller.dart';
import 'package:fushi_twitch/fushi_twitch.dart';

final class _Transport implements TwitchChatTransport {
  final messages = StreamController<ChatBatchEvent>.broadcast(sync: true);
  final updates = StreamController<ChatSessionEvent>.broadcast(sync: true);
  final gaps = StreamController<ChatResyncEvent>.broadcast(sync: true);
  final refreshed = Completer<String>();
  int joins = 0, leaves = 0, refreshes = 0;
  final List<String> sent = [];

  @override
  bool writable = false;
  @override
  Stream<ChatBatchEvent> get batches => messages.stream;
  @override
  Stream<ChatSessionEvent> get sessions => updates.stream;
  @override
  Stream<ChatResyncEvent> get resyncs => gaps.stream;
  @override
  Future<ChatSession> join(String channel) async => ChatSession.fromJson({
    'sessionId': 's',
    'generation': ++joins,
    'channel': channel,
    'broadcasterId': '42',
  });
  @override
  Future<void> leave(ChatSession session) async {
    leaves++;
  }

  @override
  Future<String> refresh(String channel) {
    refreshes++;
    return refreshed.future;
  }

  @override
  Future<bool> send(String broadcaster, String text) async {
    sent.add('$broadcaster/$text');
    return true;
  }

  void emit(String id, {int generation = 1, bool delete = false}) {
    messages.add(
      ChatBatchEvent.fromJson({
        'sessionId': 's',
        'generation': generation,
        'items': [
          if (delete)
            {'kind': 'deletion', 'messageId': id}
          else
            {
              'kind': 'message',
              'id': id,
              'text': '🇫🇷 Kappa êtes',
              'userId': '11',
            },
        ],
      }),
    );
  }

  Future<void> close() async {
    await messages.close();
    await updates.close();
    await gaps.close();
  }
}

void main() {
  testWidgets(
    'tap and drag use the original chat after an emoji and native emote',
    (tester) async {
      final transport = _Transport();
      final position = ValueNotifier<int?>(0);
      final chat = TwitchLiveChatController(
        transport: transport,
        channel: 'language',
        position: position,
      );
      final hits = VideoLiveChatHitTester();
      LiveChatLookup? result;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Builder(
              builder: (context) => VideoLiveChatPanel(
                chat: chat,
                width: 480,
                colorScheme: Theme.of(context).colorScheme,
                hitTester: hits,
                onLookup: (message, index, _) =>
                    result = LiveChatLookup.at(message.text, index),
                onSelection: (message, start, end, _) =>
                    result = LiveChatLookup.at(message.text, start, end: end),
              ),
            ),
          ),
        ),
      );
      await tester.pump();
      const prefix = '👩🏽‍💻 Kappa ';
      const text = '${prefix}give up привет';
      transport.messages.add(
        ChatBatchEvent.fromJson({
          'sessionId': 's',
          'generation': 1,
          'items': [
            {
              'kind': 'message',
              'id': 'm',
              'text': text,
              'fragments': [
                {'type': 'text', 'text': '👩🏽‍💻 '},
                {'type': 'emote', 'name': 'Kappa'},
                {'type': 'text', 'text': ' give up привет'},
              ],
            },
          ],
        }),
      );
      await tester.pumpAndSettle();
      final paragraph = tester.renderObject<RenderParagraph>(
        find.byWidgetPredicate(
          (widget) => widget is RichText && widget.text.toPlainText() == text,
        ),
      );
      Offset center(int i) {
        final box = paragraph
            .getBoxesForSelection(
              TextSelection(baseOffset: i, extentOffset: i + 1),
            )
            .first;
        return paragraph.localToGlobal(box.toRect().center);
      }

      final point = center(text.indexOf('в'));
      expect(
        hits.hitTest(point, exactOnly: true)?.graphemeIndex,
        '${prefix}give up при'.characters.length,
      );
      await tester.tapAt(point);
      await tester.pumpAndSettle();
      expect(result?.term, 'привет');
      final gesture = await tester.startGesture(center(prefix.length));
      await tester.pump(const Duration(milliseconds: 650));
      transport.emit('later');
      expect(chat.messages.length, 1);
      await gesture.moveTo(center(prefix.length + 6));
      await tester.pump();
      await gesture.up();
      await tester.pumpAndSettle();
      expect(result?.term, 'give up');
      expect(result?.sentence, text);
      expect(result?.utf16Start, prefix.length);
      expect(chat.messages.length, 2);
      await tester.pumpWidget(const SizedBox.shrink());
      chat.dispose();
      position.dispose();
      await transport.close();
    },
  );

  test(
    'shared viewers, concurrent holds, moderation and a non-blocking resync',
    () async {
      final transport = _Transport();
      final position = ValueNotifier<int?>(8192);
      final chat = TwitchLiveChatController(
        transport: transport,
        channel: 'language',
        position: position,
      );
      addTearDown(() async {
        chat.dispose();
        position.dispose();
        await transport.close();
      });
      chat.attachViewer();
      chat.attachViewer();
      await Future<void>.value();
      expect(transport.joins, 1);
      transport.emit('stale', generation: 0);
      transport.emit('first');
      expect(chat.messages.single.offsetMs, 8192);
      expect(await chat.send('hello'), isFalse);
      transport.writable = true;
      expect(await chat.send('こんにちは'), isTrue);
      expect(transport.sent, ['42/こんにちは']);
      final popup = Object(), scroll = Object();
      chat.freeze(popup, true);
      chat.freeze(scroll, true);
      transport.emit('second');
      transport.emit('first', delete: true);
      expect(chat.messages, isEmpty);
      chat.freeze(popup, false);
      expect(chat.messages, isEmpty);
      chat.freeze(scroll, false);
      expect(chat.messages.single.id, 'second');
      for (int i = 0; i < 2; i++) {
        transport.gaps.add(
          ChatResyncEvent.fromJson({
            'sessionId': 's',
            'generation': 1,
            'epoch': i,
          }),
        );
      }
      expect(chat.gap, isTrue);
      expect(transport.refreshes, 1);
      transport.emit('third');
      expect(chat.messages.map((m) => m.id), ['second', 'third']);
      expect(transport.joins, 1);
      transport.refreshed.complete('Updated');
      await Future<void>.value();
      expect(chat.contextTitle, 'Updated');
      transport.updates.add(
        const ChatSessionEvent.local(
          sessionId: 's',
          generation: 1,
          channel: 'language',
          state: 'closed',
          detail: 'worker_crashed',
        ),
      );
      expect(chat.status, LiveChatStatus.failed);
      expect(chat.canSend, isFalse);
      chat.detachViewer();
      expect(transport.leaves, 0);
      chat.detachViewer();
      expect(transport.leaves, 1);
      expect(transport.messages.hasListener, isFalse);
      expect(transport.gaps.hasListener, isFalse);
    },
  );
}
