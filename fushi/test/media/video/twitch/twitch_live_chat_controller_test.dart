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

  test(
    'early session events emitted during join are captured and missing chat scope prompts re-sign-in',
    () async {
      final transport = _Transport();
      final position = ValueNotifier<int?>(0);
      final List<ChatSessionEvent> emitted = <ChatSessionEvent>[];
      // Simulate TwitchClient.joinChat flushing 'connected' before returning.
      final _EarlySessionTransport earlyTransport = _EarlySessionTransport(
        transport,
        emitted,
      );
      final chat = TwitchLiveChatController(
        transport: earlyTransport,
        channel: 'livechan',
        position: position,
      );
      addTearDown(() async {
        chat.dispose();
        position.dispose();
        await transport.close();
      });

      chat.attachViewer();
      await Future<void>.value();
      expect(chat.status, LiveChatStatus.ready);
      expect(chat.statusMessage, isNull);
      expect(emitted, hasLength(1));

      // Unauthorized fatal EventSub rejection sets needsReSignIn.
      transport.updates.add(
        const ChatSessionEvent.local(
          sessionId: 's',
          generation: 1,
          channel: 'livechan',
          state: 'error',
          detail: 'unauthorized: chat subscription was rejected',
        ),
      );
      expect(chat.status, LiveChatStatus.failed);
      expect(chat.needsReSignIn, isTrue);
      expect(chat.statusMessage, contains('Sign in again'));

      // Missing chat scope fails immediately without joining EventSub.
      int reSignInCalls = 0;
      final missingScopeChat = TwitchLiveChatController(
        transport: transport,
        channel: 'livechan',
        position: position,
        missingChatScope: true,
        onReSignIn: () => reSignInCalls++,
      );
      addTearDown(missingScopeChat.dispose);
      missingScopeChat.attachViewer();
      expect(transport.joins, 1);
      expect(missingScopeChat.status, LiveChatStatus.failed);
      expect(missingScopeChat.needsReSignIn, isTrue);
      missingScopeChat.onReSignIn?.call();
      expect(reSignInCalls, 1);
    },
  );

  testWidgets(
    'realtime VideoLiveChatPanel shows live connecting copy and re-sign-in button instead of replay copy',
    (WidgetTester tester) async {
      final transport = _Transport();
      final position = ValueNotifier<int?>(0);
      int reSignInTapped = 0;
      final chat = TwitchLiveChatController(
        transport: transport,
        channel: 'livechan',
        position: position,
        onReSignIn: () => reSignInTapped++,
      );
      addTearDown(() async {
        chat.dispose();
        position.dispose();
        await transport.close();
      });

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Builder(
              builder: (BuildContext context) => VideoLiveChatPanel(
                chat: chat,
                width: 400,
                colorScheme: Theme.of(context).colorScheme,
                onLookup: (_, _, _) {},
              ),
            ),
          ),
        ),
      );
      await tester.pump();
      expect(find.textContaining('Connecting to live chat'), findsOneWidget);
      expect(find.textContaining('replay'), findsNothing);

      transport.updates.add(
        const ChatSessionEvent.local(
          sessionId: 's',
          generation: 1,
          channel: 'livechan',
          state: 'connected',
        ),
      );
      await tester.pump();
      expect(find.textContaining('Connected to live chat'), findsOneWidget);

      transport.updates.add(
        const ChatSessionEvent.local(
          sessionId: 's',
          generation: 1,
          channel: 'livechan',
          state: 'error',
          detail: 'unauthorized: sign in again',
        ),
      );
      await tester.pump();
      expect(
        find.byKey(const ValueKey<String>('video-live-chat-resign-in')),
        findsOneWidget,
      );
      await tester.tap(
        find.byKey(const ValueKey<String>('video-live-chat-resign-in')),
      );
      await tester.pump();
      expect(reSignInTapped, 1);
    },
  );
}

final class _EarlySessionTransport implements TwitchChatTransport {
  _EarlySessionTransport(this.inner, this.recorded);

  final _Transport inner;
  final List<ChatSessionEvent> recorded;

  @override
  Stream<ChatBatchEvent> get batches => inner.batches;
  @override
  Stream<ChatSessionEvent> get sessions => inner.sessions;
  @override
  Stream<ChatResyncEvent> get resyncs => inner.resyncs;
  @override
  bool get writable => inner.writable;

  @override
  Future<ChatSession> join(String channel) async {
    final ChatSession session = await inner.join(channel);
    final ChatSessionEvent connected = ChatSessionEvent.local(
      sessionId: session.sessionId,
      generation: session.generation,
      channel: session.channel,
      state: 'connected',
    );
    recorded.add(connected);
    inner.updates.add(connected);
    return session;
  }

  @override
  Future<void> leave(ChatSession session) => inner.leave(session);
  @override
  Future<String> refresh(String channel) => inner.refresh(channel);
  @override
  Future<bool> send(String broadcaster, String text) =>
      inner.send(broadcaster, text);
}
