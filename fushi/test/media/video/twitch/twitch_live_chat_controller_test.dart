import 'dart:async';

import 'package:flutter/rendering.dart' show RenderParagraph;
import 'package:fushi/i18n/strings.g.dart';
import 'package:fushi/src/media/video/live_chat_lookup.dart';
import 'package:fushi/src/media/video/video_live_chat_panel.dart';
import 'package:fushi/src/media/video/video_subtitle_jump_panel.dart'
    show formatCueTimestamp;
import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fushi/src/media/video/twitch/twitch_live_chat_controller.dart';
import 'package:fushi/src/media/video/video_live_chat_controller.dart';
import 'package:fushi/src/media/video/video_sidebar_gamepad_host.dart';
import 'package:fushi_twitch/fushi_twitch.dart';

final class _Transport implements TwitchChatTransport {
  final messages = StreamController<ChatBatchEvent>.broadcast(sync: true);
  final updates = StreamController<ChatSessionEvent>.broadcast(sync: true);
  final gaps = StreamController<ChatResyncEvent>.broadcast(sync: true);
  final refreshed = Completer<String>();
  int joins = 0, leaves = 0, refreshes = 0;
  final List<String> sent = [];

  /// When set, `join` fails with it, as the real client does when the worker is gone.
  TwitchException? joinError;

  /// When set, `join` answers once it completes.
  Completer<void>? joinGate;

  /// What the next `send` answers: false is Twitch refusing the message.
  bool sendResult = true;

  @override
  bool writable = false;
  @override
  Stream<ChatBatchEvent> get batches => messages.stream;
  @override
  Stream<ChatSessionEvent> get sessions => updates.stream;
  @override
  Stream<ChatResyncEvent> get resyncs => gaps.stream;
  @override
  Future<ChatSession> join(String channel) async {
    final Completer<void>? gate = joinGate;
    if (gate != null) await gate.future;
    final TwitchException? error = joinError;
    if (error != null) throw error;
    return ChatSession.fromJson({
      'sessionId': 's',
      'generation': ++joins,
      'channel': channel,
      'broadcasterId': '42',
    });
  }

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
    return sendResult;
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

  testWidgets('the gamepad cursor stays on its message while batches arrive', (
    tester,
  ) async {
    final transport = _Transport();
    final position = ValueNotifier<int?>(0);
    final chat = TwitchLiveChatController(
      transport: transport,
      channel: 'language',
      position: position,
    );
    final gamepad = VideoSidebarGamepadController();
    final looked = <String>[];
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Builder(
            builder: (context) => VideoLiveChatPanel(
              chat: chat,
              width: 480,
              colorScheme: Theme.of(context).colorScheme,
              gamepadController: gamepad,
              onLookup: (message, _, _) => looked.add(message.id),
            ),
          ),
        ),
      ),
    );
    await tester.pump();
    for (final id in ['a', 'b', 'c']) {
      transport.emit(id);
    }
    await tester.pumpAndSettle();
    // Entering selects the newest message; one step up is the one before it.
    gamepad.moveSelection(-1);
    gamepad.moveSelection(-1);
    await tester.pumpAndSettle();
    transport.emit('d');
    transport.emit('e');
    transport.emit('a', delete: true);
    await tester.pumpAndSettle();
    expect(gamepad.openSelectionAction(), isTrue);
    expect(looked, ['b']);
    // Back on the newest row the list follows again and shows the held batch.
    gamepad.moveSelection(1);
    await tester.pumpAndSettle();
    expect(gamepad.openSelectionAction(), isTrue);
    expect(looked, ['b', 'e']);
    await tester.pumpWidget(const SizedBox.shrink());
    gamepad.dispose();
    chat.dispose();
    position.dispose();
    await transport.close();
  });

  test(
    'the chat keeps counts of what reached it for the diagnostics',
    () async {
      final transport = _Transport();
      final position = ValueNotifier<int?>(0);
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
      expect(chat.trace.viewerAttached, isFalse);
      expect(chat.trace.joinsStarted, 0);
      chat.attachViewer();
      await Future<void>.value();
      expect(chat.trace.viewerAttached, isTrue);
      expect(chat.trace.joinsStarted, 1);
      expect(chat.trace.joinsSucceeded, 1);
      expect(chat.trace.state, 'joined');
      transport.emit('old', generation: 0);
      transport.emit('first');
      // A send Twitch refuses, while the chat can still write.
      transport
        ..writable = true
        ..sendResult = false;
      expect(await chat.send('hello'), isFalse);
      expect(chat.trace.sendFailures, 1);
      transport.updates.add(
        const ChatSessionEvent.local(
          sessionId: 's',
          generation: 1,
          channel: 'language',
          state: 'reconnecting',
          code: 'network_error',
        ),
      );
      transport.gaps.add(
        ChatResyncEvent.fromJson({
          'sessionId': 's',
          'generation': 1,
          'epoch': 0,
        }),
      );
      expect(chat.trace.messages, 1);
      expect(chat.trace.otherSessionMessages, 1);
      expect(chat.trace.resyncs, 1);
      expect(chat.trace.state, 'reconnecting');
      expect(chat.trace.code, 'network_error');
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
          code: 'worker_crashed',
        ),
      );
      expect(chat.status, LiveChatStatus.failed);
      expect(chat.notice, LiveChatNotice.connectionStopped);
      expect(chat.canSend, isFalse);
      // The viewers going away is not the chat closing: see the remount test.
      chat.detachViewer();
      chat.detachViewer();
      expect(transport.leaves, 0);
      expect(transport.messages.hasListener, isTrue);
    },
  );

  test(
    'a panel that remounts finds the channel joined; a failed one is joined again',
    () async {
      final transport = _Transport();
      final position = ValueNotifier<int?>(0);
      final chat = TwitchLiveChatController(
        transport: transport,
        channel: 'language',
        position: position,
      );
      addTearDown(() async {
        position.dispose();
        await transport.close();
      });

      // A rotation swaps one panel for another, here before the join is done.
      chat.attachViewer();
      chat.detachViewer();
      chat.attachViewer();
      await Future<void>.value();
      expect(transport.joins, 1);

      transport.emit('before');
      chat.detachViewer();
      transport.emit('while-away');
      chat.attachViewer();
      await Future<void>.value();
      transport.emit('after');
      expect(transport.joins, 1);
      expect(transport.leaves, 0);
      expect(chat.messages.map((m) => m.id), ['before', 'while-away', 'after']);
      expect(chat.gap, isFalse);

      // A connection that died is made again by the next viewer, and only the
      // messages after the break are marked.
      transport.updates.add(
        const ChatSessionEvent.local(
          sessionId: 's',
          generation: 1,
          channel: 'language',
          state: 'error',
          code: 'network_timeout',
        ),
      );
      chat.detachViewer();
      chat.attachViewer();
      await Future<void>.value();
      expect(transport.joins, 2);
      expect(transport.leaves, 1);
      transport.emit('rejoined', generation: 2);
      expect(chat.messages.map((m) => (m as TwitchChatEntry).followsGap), [
        false,
        false,
        false,
        true,
      ]);

      chat.dispose();
      expect(transport.leaves, 2);
      expect(transport.messages.hasListener, isFalse);
      expect(transport.updates.hasListener, isFalse);
      expect(transport.gaps.hasListener, isFalse);
    },
  );

  test('the mark of a loss outlives the message that carries it', () {
    final window = TwitchChatWindow();
    void apply(List<Map<String, Object?>> items, {bool frozen = false}) =>
        window.apply(
          ChatBatchEvent.fromJson({
            'sessionId': 's',
            'generation': 1,
            'items': items,
          }).items,
          frozen: frozen,
          positionMs: 0,
        );
    Map<String, Object?> message(String id) => {
      'kind': 'message',
      'id': id,
      'text': id,
      'userId': id,
    };
    Map<String, Object?> delete(String id) => {
      'kind': 'deletion',
      'messageId': id,
    };
    Iterable<bool> marks() => window.messages.map((e) => e.followsGap);

    apply([message('a')]);
    window.markGap();
    apply([message('b'), message('c')]);
    expect(marks(), [false, true, false]);

    apply([delete('b')]);
    expect(window.messages.map((e) => e.id), ['a', 'c']);
    expect(marks(), [false, true]);

    // With nothing left after it, the next message takes the mark.
    apply([delete('c')]);
    apply([message('d')]);
    expect(window.messages.map((e) => e.id), ['a', 'd']);
    expect(marks(), [false, true]);

    // A cleared chat has nothing before the next message to be missing.
    apply([
      {'kind': 'clear'},
    ]);
    apply([message('e')]);
    expect(marks(), [false]);

    // The mark also moves onto a message still waiting behind a held list.
    window.markGap();
    apply([message('f')]);
    apply([message('g')], frozen: true);
    apply([delete('f')]);
    window.resume();
    expect(window.messages.map((e) => e.id), ['e', 'g']);
    expect(marks(), [false, true]);
  });

  test('a message that is delivered twice is there once', () {
    final window = TwitchChatWindow();
    bool say(String id, {bool frozen = false}) => window.apply(
      [
        ChatItem.fromJson({
          'kind': 'message',
          'id': id,
          'text': id,
          'userId': id,
        }),
      ],
      frozen: frozen,
      positionMs: 0,
    );
    expect(say('a'), isTrue);
    expect(say('a'), isFalse);
    expect(say('a', frozen: true), isFalse);
    say('b', frozen: true);
    say('b', frozen: true);
    expect(window.pendingCount, 1);
    window
      ..resume()
      // What follows a loss is the next new message.
      ..markGap();
    say('b');
    say('c');
    expect(window.messages.map((e) => e.id), ['a', 'b', 'c']);
    expect(window.messages.map((e) => e.followsGap), [false, false, true]);
  });

  testWidgets('a live line is "name: message" and looks up the message only', (
    tester,
  ) async {
    final transport = _Transport();
    final position = ValueNotifier<int?>(0);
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

    // Surrogate pairs in the name and in the message.
    const String name = '𝓜ika';
    const String text = '👍🏽 give up привет';
    const String line = '$name: $text';
    transport.messages.add(
      ChatBatchEvent.fromJson({
        'sessionId': 's',
        'generation': 1,
        'items': [
          {
            'kind': 'message',
            'id': 'm',
            'text': text,
            'displayName': name,
            'color': '#1E90FF',
            'badges': [
              {'setId': 'subscriber', 'id': '12'},
            ],
            'reply': {'parentMessageId': 'p', 'parentUserLogin': 'someone'},
          },
        ],
      }),
    );
    await tester.pumpAndSettle();
    final RenderParagraph paragraph = tester.renderObject<RenderParagraph>(
      find.byWidgetPredicate(
        (widget) => widget is RichText && widget.text.toPlainText() == line,
      ),
    );
    expect(find.text('↪ @someone'), findsOneWidget);
    expect(find.textContaining('subscriber', findRichText: true), findsNothing);
    expect(find.text(formatCueTimestamp(0)), findsNothing);

    Offset center(int i) => paragraph.localToGlobal(
      paragraph
          .getBoxesForSelection(
            TextSelection(baseOffset: i, extentOffset: i + 1),
          )
          .first
          .toRect()
          .center,
    );

    final Offset point = center(line.indexOf('в'));
    expect(
      hits.hitTest(point, exactOnly: true)?.graphemeIndex,
      text.substring(0, text.indexOf('в')).characters.length,
    );
    await tester.tapAt(point);
    await tester.pumpAndSettle();
    expect(result?.term, 'привет');

    final gesture = await tester.startGesture(center(line.indexOf('give')));
    await tester.pump(const Duration(milliseconds: 650));
    await gesture.moveTo(center(line.indexOf('up') + 1));
    await tester.pump();
    await gesture.up();
    await tester.pumpAndSettle();
    expect(result?.term, 'give up');
    expect(result?.sentence, text);
    expect(result?.utf16Start, text.indexOf('give'));
  });

  testWidgets('a loss is one quiet line at its place in the chat', (
    tester,
  ) async {
    final transport = _Transport();
    final position = ValueNotifier<int?>(0);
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
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Builder(
            builder: (context) => VideoLiveChatPanel(
              chat: chat,
              width: 480,
              colorScheme: Theme.of(context).colorScheme,
              onLookup: (_, _, _) {},
              onSelection: (_, _, _, _) {},
            ),
          ),
        ),
      ),
    );
    await tester.pump();
    transport.emit('before');
    transport.gaps.add(
      ChatResyncEvent.fromJson({'sessionId': 's', 'generation': 1, 'epoch': 1}),
    );
    transport.emit('after');
    await tester.pumpAndSettle();

    final Finder marker = find.text(t.video_live_chat_gap);
    expect(marker, findsOneWidget);
    double top(Finder finder) => tester.getTopLeft(finder).dy;
    Finder row(String id) =>
        find.byKey(ValueKey<String>('video-live-chat-row-$id'));
    expect(top(row('before')), lessThan(top(marker)));
    expect(top(marker), lessThan(top(row('after'))));
  });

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
      expect(chat.notice, isNull);
      expect(emitted, hasLength(1));

      // Unauthorized fatal EventSub rejection sets needsReSignIn.
      transport.updates.add(
        const ChatSessionEvent.local(
          sessionId: 's',
          generation: 1,
          channel: 'livechan',
          state: 'error',
          code: 'unauthorized',
        ),
      );
      expect(chat.status, LiveChatStatus.failed);
      expect(chat.needsReSignIn, isTrue);
      expect(chat.notice, LiveChatNotice.accessRejected);

      // Missing chat scope fails immediately without joining EventSub.
      int reSignInCalls = 0;
      final missingScopeChat = TwitchLiveChatController(
        transport: transport,
        channel: 'livechan',
        position: position,
        blockedBy: () => LiveChatNotice.scopeMissing,
        onReSignIn: () => reSignInCalls++,
      );
      addTearDown(missingScopeChat.dispose);
      missingScopeChat.attachViewer();
      expect(transport.joins, 1);
      expect(missingScopeChat.status, LiveChatStatus.failed);
      expect(missingScopeChat.notice, LiveChatNotice.scopeMissing);
      expect(missingScopeChat.needsReSignIn, isTrue);
      missingScopeChat.onReSignIn?.call();
      expect(reSignInCalls, 1);
    },
  );

  group('the notice of a live chat that is not showing messages', () {
    late _Transport transport;
    late ValueNotifier<int?> position;
    late TwitchLiveChatController chat;

    Future<void> settle() => Future<void>.delayed(Duration.zero);

    ChatSessionEvent session(
      String state, {
      String? code,
      int generation = 1,
    }) => ChatSessionEvent.local(
      sessionId: 's',
      generation: generation,
      channel: 'livechan',
      state: state,
      code: code,
    );

    /// A controller that has joined, with its session `connected`.
    Future<void> joined() async {
      chat.attachViewer();
      await settle();
      transport.updates.add(session('connected'));
      expect(chat.status, LiveChatStatus.ready);
      expect(chat.notice, isNull);
    }

    setUp(() {
      transport = _Transport();
      position = ValueNotifier<int?>(0);
      chat = TwitchLiveChatController(
        transport: transport,
        channel: 'livechan',
        position: position,
      );
    });
    tearDown(() async {
      chat.dispose();
      position.dispose();
      await transport.close();
    });

    test('is connecting until the session says it is connected', () async {
      chat.attachViewer();
      expect(chat.status, LiveChatStatus.loading);
      expect(chat.notice, LiveChatNotice.connecting);
      await settle();
      transport.updates.add(session('connecting'));
      expect(chat.notice, LiveChatNotice.connecting);
      transport.updates.add(session('connected'));
      expect(chat.status, LiveChatStatus.ready);
      expect(chat.notice, isNull);
    });

    test(
      'is reconnecting while the connection is made again, whatever dropped it',
      () async {
        await joined();
        for (final String code in <String>[
          'keepalive_timeout',
          'socket_error',
          'unauthorized',
        ]) {
          transport.updates.add(session('reconnecting', code: code));
          expect(chat.status, LiveChatStatus.loading, reason: code);
          expect(chat.notice, LiveChatNotice.reconnecting, reason: code);
          expect(chat.needsReSignIn, isFalse, reason: code);
        }
        transport.updates.add(session('connected', code: 'reconnect_handoff'));
        expect(chat.notice, isNull);
      },
    );

    // The vocabulary is the one the native core speaks (the fatal codes and `reason`s of
    // eventsub.rs, plus the two the Dart client adds) and the `code` of a TwitchException. Each is
    // compared exactly.
    const Map<String, LiveChatNotice> byCode = <String, LiveChatNotice>{
      'unauthorized': LiveChatNotice.accessRejected,
      'forbidden': LiveChatNotice.accessRejected,
      'not_configured': LiveChatNotice.accessRejected,
      'timeout': LiveChatNotice.timedOut,
      'connect_timeout': LiveChatNotice.timedOut,
      'welcome_timeout': LiveChatNotice.timedOut,
      'subscribe_timeout': LiveChatNotice.timedOut,
      'handoff_timeout': LiveChatNotice.timedOut,
      'keepalive_timeout': LiveChatNotice.timedOut,
      'network_timeout': LiveChatNotice.timedOut,
      'worker_crashed': LiveChatNotice.connectionStopped,
      'invalid_request': LiveChatNotice.failed,
      'insecure_url': LiveChatNotice.failed,
      'socket_error': LiveChatNotice.failed,
      'connect_failed': LiveChatNotice.failed,
      'server_error': LiveChatNotice.failed,
      'client_sent_inbound_traffic': LiveChatNotice.failed,
      'left': LiveChatNotice.failed,
      'switched': LiveChatNotice.failed,
      'a_code_a_newer_core_adds': LiveChatNotice.failed,
    };

    for (final MapEntry<String, LiveChatNotice> entry in byCode.entries) {
      for (final String state in <String>['error', 'closed']) {
        test('a ${entry.key} ($state) says ${entry.value.name}', () async {
          await joined();
          transport.updates.add(session(state, code: entry.key));
          expect(chat.status, LiveChatStatus.failed);
          expect(chat.notice, entry.value);
          expect(chat.needsReSignIn, entry.value.signInRequired);
        });
      }
    }

    test('an error and the closed after it say the same thing', () async {
      await joined();
      for (final String code in <String>['forbidden', 'keepalive_timeout']) {
        transport.updates.add(session('error', code: code));
        final LiveChatNotice? first = chat.notice;
        transport.updates.add(session('closed', code: code));
        expect(chat.notice, first, reason: code);
        expect(chat.status, LiveChatStatus.failed);
        transport.updates.add(session('connected'));
      }
    });

    test(
      'a code is compared, never searched: prose and a missing code are a plain failure',
      () async {
        await joined();
        for (final String? code in <String?>[
          null,
          '',
          'Unauthorized',
          'unauthorized: chat subscription was rejected',
          'please sign in again',
          'the authorization was revoked',
          'forbidden by the server',
          'a timeout happened',
          'worker_crashed twice',
        ]) {
          transport.updates.add(session('error', code: code));
          expect(chat.notice, LiveChatNotice.failed, reason: '$code');
          expect(chat.needsReSignIn, isFalse, reason: '$code');
          transport.updates.add(session('connected'));
        }
      },
    );

    test('a worker that died leaves a gap in what was read', () async {
      await joined();
      transport.emit('before');
      expect(chat.gap, isFalse);
      transport.updates.add(session('closed', code: 'worker_crashed'));
      expect(chat.notice, LiveChatNotice.connectionStopped);
      expect(chat.gap, isTrue);
    });

    test('retrying after a failure starts over from connecting', () async {
      await joined();
      transport.updates.add(session('error', code: 'connect_timeout'));
      expect(chat.notice, LiveChatNotice.timedOut);
      chat.retry();
      expect(chat.status, LiveChatStatus.loading);
      expect(chat.notice, LiveChatNotice.connecting);
      await settle();
      expect(transport.joins, 2);
      transport.updates.add(session('connected', generation: 2));
      expect(chat.notice, isNull);
      expect(chat.status, LiveChatStatus.ready);
    });

    test('a first batch of messages means the chat is up', () async {
      chat.attachViewer();
      await settle();
      expect(chat.notice, LiveChatNotice.connecting);
      transport.emit('first');
      expect(chat.status, LiveChatStatus.ready);
      expect(chat.notice, isNull);
    });

    const Map<String, LiveChatNotice> byJoinError = <String, LiveChatNotice>{
      'unauthorized': LiveChatNotice.accessRejected,
      'forbidden': LiveChatNotice.accessRejected,
      'not_configured': LiveChatNotice.accessRejected,
      'timeout': LiveChatNotice.timedOut,
      'worker_crashed': LiveChatNotice.connectionStopped,
      'network': LiveChatNotice.failed,
      'not_ready': LiveChatNotice.failed,
      'closed': LiveChatNotice.failed,
    };

    for (final MapEntry<String, LiveChatNotice> entry in byJoinError.entries) {
      test(
        'a join that fails with ${entry.key} says ${entry.value.name}',
        () async {
          transport.joinError = TwitchException(entry.key);
          chat.attachViewer();
          await settle();
          expect(chat.status, LiveChatStatus.failed);
          expect(chat.notice, entry.value);
          expect(chat.needsReSignIn, entry.value.signInRequired);
        },
      );
    }

    test(
      'a sign-in without chat access is missing its scope and never joins',
      () async {
        final TwitchLiveChatController noScope = TwitchLiveChatController(
          transport: transport,
          channel: 'livechan',
          position: position,
          blockedBy: () => LiveChatNotice.scopeMissing,
        );
        addTearDown(noScope.dispose);
        noScope.attachViewer();
        await settle();
        expect(noScope.status, LiveChatStatus.failed);
        expect(noScope.notice, LiveChatNotice.scopeMissing);
        expect(noScope.needsReSignIn, isTrue);
        noScope.retry();
        expect(noScope.notice, LiveChatNotice.scopeMissing);
        expect(transport.joins, 0);
      },
    );

    for (final String? error in <String?>[null, 'network']) {
      test('a join that ends after the chat closed is counted and says nothing '
          'about it (${error ?? 'success'})', () async {
        transport
          ..joinGate = Completer<void>()
          ..joinError = error == null ? null : TwitchException(error);
        final TwitchLiveChatController closed = TwitchLiveChatController(
          transport: transport,
          channel: 'livechan',
          position: position,
        );
        closed.attachViewer();
        await settle();
        expect(closed.trace.state, 'joining');
        closed.dispose();
        transport.joinGate!.complete();
        await settle();
        expect(closed.trace.state, 'joining');
        expect(closed.trace.code, isNull);
        expect(closed.trace.joinsStarted, 1);
        expect(closed.trace.joinsSucceeded, error == null ? 1 : 0);
        expect(closed.trace.joinsFailed, error == null ? 0 : 1);
        expect(transport.leaves, error == null ? 1 : 0);
      });
    }

    test('a chat nobody is signed in for joins once they are', () async {
      LiveChatNotice? blocked = LiveChatNotice.signedOut;
      final TwitchLiveChatController chat = TwitchLiveChatController(
        transport: transport,
        channel: 'livechan',
        position: position,
        blockedBy: () => blocked,
      );
      addTearDown(chat.dispose);
      chat.attachViewer();
      await settle();
      expect(chat.realtime, isTrue, reason: 'it keeps the live layout');
      expect(chat.notice, LiveChatNotice.signedOut);
      expect(chat.needsReSignIn, isTrue);
      expect(chat.trace.code, 'signed_out');

      // Back from the settings without a sign-in, then with one.
      chat.retry();
      await settle();
      expect(chat.notice, LiveChatNotice.signedOut);
      expect(transport.joins, 0);
      blocked = null;
      chat.retry();
      await settle();
      expect(transport.joins, 1);
      expect(chat.notice, isNot(LiveChatNotice.signedOut));
    });
  });

  group('the panel words each notice in the language of the app', () {
    // Chinese: were the panel to keep an English sentence of its own, none of these would match.
    setUp(() => LocaleSettings.setLocale(AppLocale.zhCn));
    tearDown(() => LocaleSettings.setLocale(AppLocale.en));

    Future<void> show(WidgetTester tester, VideoLiveChatController chat) async {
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
    }

    String wordsOf(LiveChatNotice notice) => switch (notice) {
      LiveChatNotice.connecting => t.video_live_chat_connecting,
      LiveChatNotice.reconnecting => t.video_live_chat_reconnecting,
      LiveChatNotice.failed => t.video_live_chat_connect_failed,
      LiveChatNotice.timedOut => t.video_live_chat_timed_out,
      LiveChatNotice.connectionStopped => t.video_live_chat_stopped,
      LiveChatNotice.signedOut => t.video_live_chat_signed_out,
      LiveChatNotice.accessRejected => t.video_live_chat_access_rejected,
      LiveChatNotice.scopeMissing => t.video_live_chat_scope_missing,
    };

    bool isEnglish(String text) => RegExp('[A-Za-z]{3,}').hasMatch(text);

    test('the words are the app\'s language, not English', () {
      expect(t.video_live_chat_sign_in_again, '重新登录');
      for (final LiveChatNotice notice in LiveChatNotice.values) {
        expect(isEnglish(wordsOf(notice)), isFalse, reason: notice.name);
      }
      expect(isEnglish(t.video_live_chat_waiting), isFalse);
      expect(isEnglish(t.video_live_chat_sign_in_again), isFalse);
      expect(isEnglish(t.video_live_chat_sign_in), isFalse);
    });

    for (final LiveChatNotice notice in LiveChatNotice.values) {
      testWidgets('${notice.name} is shown in the app\'s language', (
        tester,
      ) async {
        final bool loading =
            notice == LiveChatNotice.connecting ||
            notice == LiveChatNotice.reconnecting;
        int signIns = 0;
        final _NoticeChat chat = _NoticeChat(
          status: loading ? LiveChatStatus.loading : LiveChatStatus.failed,
          notice: notice,
          onReSignIn: () => signIns++,
        );
        addTearDown(chat.dispose);
        await show(tester, chat);
        expect(find.text(wordsOf(notice)), findsOneWidget);
        const ValueKey<String> resignIn = ValueKey<String>(
          'video-live-chat-resign-in',
        );
        const ValueKey<String> retry = ValueKey<String>(
          'video-live-chat-retry',
        );
        if (notice.signInRequired) {
          expect(find.byKey(resignIn), findsOneWidget);
          expect(find.byKey(retry), findsNothing);
          expect(
            find.text(
              notice == LiveChatNotice.signedOut
                  ? t.video_live_chat_sign_in
                  : t.video_live_chat_sign_in_again,
            ),
            findsOneWidget,
          );
          await tester.tap(find.byKey(resignIn));
          await tester.pump();
          expect(signIns, 1);
        } else if (loading) {
          expect(find.byKey(resignIn), findsNothing);
          expect(find.byKey(retry), findsNothing);
        } else {
          expect(find.byKey(resignIn), findsNothing);
          expect(find.byKey(retry), findsOneWidget);
          expect(find.text(t.retry), findsOneWidget);
        }
      });
    }

    testWidgets('a connected chat with no messages yet says it is waiting', (
      tester,
    ) async {
      final _NoticeChat chat = _NoticeChat(status: LiveChatStatus.ready);
      addTearDown(chat.dispose);
      await show(tester, chat);
      expect(find.text(t.video_live_chat_waiting), findsOneWidget);
    });

    testWidgets(
      'a chat that fails without saying why says it could not connect',
      (tester) async {
        final _NoticeChat chat = _NoticeChat(status: LiveChatStatus.failed);
        addTearDown(chat.dispose);
        await show(tester, chat);
        expect(find.text(t.video_live_chat_connect_failed), findsOneWidget);
      },
    );

    testWidgets(
      'a chat that is being connected says so before the session speaks',
      (tester) async {
        final _NoticeChat chat = _NoticeChat(status: LiveChatStatus.idle);
        addTearDown(chat.dispose);
        await show(tester, chat);
        expect(find.text(t.video_live_chat_connecting), findsOneWidget);
      },
    );

    testWidgets(
      'the real controller drives the panel from connecting to re-sign-in',
      (tester) async {
        final _Transport transport = _Transport();
        final ValueNotifier<int?> position = ValueNotifier<int?>(0);
        int reSignInTapped = 0;
        final TwitchLiveChatController chat = TwitchLiveChatController(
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

        await show(tester, chat);
        expect(find.text(t.video_live_chat_connecting), findsOneWidget);
        // Not the words of a chat replay, which has its own.
        expect(find.text(t.video_live_chat_loading), findsNothing);

        transport.updates.add(
          const ChatSessionEvent.local(
            sessionId: 's',
            generation: 1,
            channel: 'livechan',
            state: 'reconnecting',
            code: 'keepalive_timeout',
          ),
        );
        await tester.pump();
        expect(find.text(t.video_live_chat_reconnecting), findsOneWidget);

        transport.updates.add(
          const ChatSessionEvent.local(
            sessionId: 's',
            generation: 1,
            channel: 'livechan',
            state: 'connected',
          ),
        );
        await tester.pump();
        expect(find.text(t.video_live_chat_waiting), findsOneWidget);

        transport.updates.add(
          const ChatSessionEvent.local(
            sessionId: 's',
            generation: 1,
            channel: 'livechan',
            state: 'error',
            code: 'unauthorized',
          ),
        );
        await tester.pump();
        expect(find.text(t.video_live_chat_access_rejected), findsOneWidget);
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

    testWidgets(
      'messages already on screen keep their list under a banner that says why it stopped',
      (tester) async {
        final _Transport transport = _Transport();
        final ValueNotifier<int?> position = ValueNotifier<int?>(0);
        final TwitchLiveChatController chat = TwitchLiveChatController(
          transport: transport,
          channel: 'livechan',
          position: position,
          onReSignIn: () {},
        );
        addTearDown(() async {
          chat.dispose();
          position.dispose();
          await transport.close();
        });

        await show(tester, chat);
        transport.emit('first');
        await tester.pump();
        expect(find.text(t.video_live_chat_access_rejected), findsNothing);

        transport.updates.add(
          const ChatSessionEvent.local(
            sessionId: 's',
            generation: 1,
            channel: 'livechan',
            state: 'closed',
            code: 'forbidden',
          ),
        );
        await tester.pump();
        expect(find.text(t.video_live_chat_access_rejected), findsOneWidget);
        expect(find.text(t.video_live_chat_sign_in_again), findsOneWidget);
        expect(
          find.byKey(const ValueKey<String>('video-live-chat-list')),
          findsOneWidget,
        );
      },
    );
  });
}

/// A chat that only reports a status and a notice, so that the panel's wording is tested
/// without any transport.
final class _NoticeChat extends VideoLiveChatController {
  _NoticeChat({required this.status, this.notice, this.onReSignIn});

  @override
  final LiveChatStatus status;
  @override
  final LiveChatNotice? notice;
  @override
  final VoidCallback? onReSignIn;
  @override
  final ValueNotifier<int?> position = ValueNotifier<int?>(0);

  @override
  String get videoId => 'twitch:live:notice';
  @override
  List<LiveChatEntry> get messages => const <LiveChatEntry>[];
  @override
  bool get probeFailed => false;
  @override
  int get positionMs => 0;
  @override
  bool get realtime => true;
  @override
  void attachViewer() {}
  @override
  void detachViewer() {}
  @override
  void retry() {}

  @override
  void dispose() {
    position.dispose();
    super.dispose();
  }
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
