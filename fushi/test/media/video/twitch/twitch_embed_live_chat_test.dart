/// The official player's page with the real chat controller: whatever the chat
/// is doing, the page says so, in every layout.
library;

import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:fushi/i18n/strings.g.dart';
import 'package:fushi/src/media/video/twitch/twitch_embed_player_page.dart';
import 'package:fushi/src/media/video/twitch/twitch_live_chat_controller.dart';
import 'package:fushi/src/media/video/twitch/twitch_prefs.dart';
import 'package:fushi/src/media/video/twitch/twitch_session_hub.dart';
import 'package:fushi/src/media/video/video_live_chat_controller.dart';
import 'package:fushi/src/media/video/video_live_chat_panel.dart';
import 'package:fushi/src/utils/misc/error_log_service.dart';
import 'package:fushi_twitch/fushi_twitch.dart';
import 'package:material_ui/material_ui.dart';

import 'twitch_fake_client.dart';
import 'twitch_hub_rig.dart';

const Size _portrait = Size(400, 800);
const Size _landscape = Size(900, 420);
const Size _smallLandscape = Size(640, 360);

/// A transport whose joins the test can hold open or make fail.
final class _Transport implements TwitchChatTransport {
  final StreamController<ChatBatchEvent> messages =
      StreamController<ChatBatchEvent>.broadcast(sync: true);
  final StreamController<ChatSessionEvent> updates =
      StreamController<ChatSessionEvent>.broadcast(sync: true);
  final StreamController<ChatResyncEvent> gaps =
      StreamController<ChatResyncEvent>.broadcast(sync: true);

  /// While set, joins wait for it.
  Completer<void>? held;

  /// What joins end with; null lets them succeed.
  Object? joinError;
  int joins = 0;

  @override
  bool get writable => false;
  @override
  Stream<ChatBatchEvent> get batches => messages.stream;
  @override
  Stream<ChatSessionEvent> get sessions => updates.stream;
  @override
  Stream<ChatResyncEvent> get resyncs => gaps.stream;

  @override
  Future<ChatSession> join(String channel) async {
    joins++;
    await held?.future;
    final Object? error = joinError;
    if (error is Exception) throw error;
    if (error is Error) throw error;
    return ChatSession.fromJson(<String, dynamic>{
      'sessionId': 's',
      'generation': joins,
      'channel': channel,
      'broadcasterId': '42',
    });
  }

  @override
  Future<void> leave(ChatSession session) async {}

  @override
  Future<String> refresh(String channel) async => '';

  @override
  Future<bool> send(String broadcaster, String text) async => true;
}

ChatBatchEvent _batch(String sessionId, int generation, String text) =>
    ChatBatchEvent.fromJson(<String, dynamic>{
      'sessionId': sessionId,
      'generation': generation,
      'items': <Object>[
        <String, dynamic>{
          'kind': 'message',
          'id': 'm-$text',
          'displayName': 'Viewer',
          'text': text,
          'userId': '11',
        },
      ],
    });

ChatSessionEvent _connected(String sessionId, int generation) =>
    ChatSessionEvent.local(
      sessionId: sessionId,
      generation: generation,
      channel: 'demo',
      state: 'connected',
    );

TwitchLiveChatController _controller(
  TwitchChatTransport transport, {
  LiveChatNotice? blockedBy,
  VoidCallback? onReSignIn,
}) => TwitchLiveChatController(
  transport: transport,
  channel: 'demo',
  position: ValueNotifier<int?>(0),
  blockedBy: () => blockedBy,
  onReSignIn: onReSignIn,
);

Widget _page(VideoLiveChatController? chat, {Uri? embedUriOverride}) =>
    MaterialApp(
      home: TwitchEmbedPlayerPage(
        gate: () => true,
        channel: 'demo',
        title: 'Demo',
        chat: chat,
        embedUriOverride: embedUriOverride,
        webViewBuilder: (BuildContext _, Uri __, int ___, VoidCallback ____) =>
            const ColoredBox(
              key: ValueKey<String>('stub-webview'),
              color: Colors.black,
            ),
      ),
    );

void _view(WidgetTester tester, Size size) {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
}

/// The panel's texts are up as soon as they are built; its spinner never stops,
/// so these tests advance by frames instead of settling.
Future<void> _frames(WidgetTester tester) async {
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 500));
}

Finder _message(String text) => find.textContaining(text, findRichText: true);

void main() {
  testWidgets('a join in progress says it is connecting, then shows the chat', (
    WidgetTester tester,
  ) async {
    _view(tester, _portrait);
    final _Transport transport = _Transport()..held = Completer<void>();
    await tester.pumpWidget(_page(_controller(transport)));
    await _frames(tester);
    expect(find.text(t.video_live_chat_connecting), findsOneWidget);
    expect(transport.joins, 1);

    // A rotation mounts another panel over the same controller.
    tester.view.physicalSize = _landscape;
    await _frames(tester);
    expect(find.text(t.video_live_chat_connecting), findsOneWidget);
    expect(transport.joins, 1);

    transport.held!.complete();
    await _frames(tester);
    transport.updates.add(_connected('s', 1));
    await _frames(tester);
    expect(find.text(t.video_live_chat_waiting), findsOneWidget);

    transport.messages.add(_batch('s', 1, 'hello there'));
    await _frames(tester);
    expect(_message('hello there'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('a join that fails says why and can be retried', (
    WidgetTester tester,
  ) async {
    _view(tester, _portrait);
    final _Transport transport = _Transport()
      ..joinError = const TwitchException('timeout');
    await tester.pumpWidget(_page(_controller(transport)));
    await _frames(tester);
    expect(find.text(t.video_live_chat_timed_out), findsOneWidget);

    transport.joinError = null;
    await tester.tap(
      find.byKey(const ValueKey<String>('video-live-chat-retry')),
    );
    await _frames(tester);
    expect(transport.joins, 2);
    transport.messages.add(_batch('s', 2, 'back again'));
    await _frames(tester);
    expect(_message('back again'), findsOneWidget);
  });

  testWidgets('a refused sign-in says so instead of loading for good', (
    WidgetTester tester,
  ) async {
    _view(tester, _portrait);
    final _Transport transport = _Transport()
      ..joinError = const TwitchException('unauthorized');
    await tester.pumpWidget(_page(_controller(transport)));
    await _frames(tester);
    expect(find.text(t.video_live_chat_access_rejected), findsOneWidget);
    expect(find.text(t.video_live_chat_connecting), findsNothing);
  });

  testWidgets('an unexpected error fails the join and logs only its type', (
    WidgetTester tester,
  ) async {
    _view(tester, _portrait);
    final _Transport transport = _Transport()
      ..joinError = StateError('https://example.test/?key=secret');
    await tester.pumpWidget(_page(_controller(transport)));
    await _frames(tester);
    expect(find.text(t.video_live_chat_connect_failed), findsOneWidget);
    expect(
      find.byKey(const ValueKey<String>('video-live-chat-retry')),
      findsOneWidget,
    );
    final ErrorLogEntry entry = ErrorLogService.instance.entries.lastWhere(
      (ErrorLogEntry e) => e.source == 'TwitchLiveChat.join',
    );
    expect(entry.error, contains('StateError'));
    expect(entry.error, isNot(contains('secret')));
    expect(tester.takeException(), isNull);
  });

  testWidgets('a session without the chat scope says so without joining', (
    WidgetTester tester,
  ) async {
    _view(tester, _portrait);
    final _Transport transport = _Transport();
    await tester.pumpWidget(
      _page(_controller(transport, blockedBy: LiveChatNotice.scopeMissing)),
    );
    await _frames(tester);
    expect(find.text(t.video_live_chat_scope_missing), findsOneWidget);
    expect(transport.joins, 0);
  });

  testWidgets('without a signed-in account every layout offers the sign-in in '
      'the chat', (WidgetTester tester) async {
    _view(tester, _portrait);
    final _Transport transport = _Transport();
    int signIns = 0;
    final Finder signIn = find.text(t.video_live_chat_sign_in);
    for (final Size size in <Size>[_portrait, _landscape, _smallLandscape]) {
      tester.view.physicalSize = size;
      await tester.pumpWidget(
        _page(
          _controller(
            transport,
            blockedBy: LiveChatNotice.signedOut,
            onReSignIn: () => signIns++,
          ),
        ),
      );
      await _frames(tester);
      expect(
        find.text(t.video_live_chat_signed_out),
        findsOneWidget,
        reason: '$size',
      );
      await tester.tap(signIn);
      expect(tester.takeException(), isNull, reason: '$size');
    }
    expect(signIns, 3);
    expect(transport.joins, 0);

    // A video or a clip has no chat to miss.
    await tester.pumpWidget(
      _page(null, embedUriOverride: Uri.parse('https://player.twitch.tv/?v=1')),
    );
    await _frames(tester);
    expect(signIn, findsNothing);
    expect(find.byType(VideoLiveChatPanel), findsNothing);
  });

  testWidgets('a small landscape window keeps the chat beside the player', (
    WidgetTester tester,
  ) async {
    _view(tester, _smallLandscape);
    final _Transport transport = _Transport();
    await tester.pumpWidget(_page(_controller(transport)));
    await _frames(tester);
    final Rect player = tester.getRect(
      find.byKey(const ValueKey<String>('stub-webview')),
    );
    final Rect chat = tester.getRect(find.byType(VideoLiveChatPanel));
    expect(chat.left, greaterThanOrEqualTo(player.right - 1));
    // Stacked under the player it would get nothing; the page header's height
    // is the only thing taken from the window here.
    expect(chat.height, greaterThan(150));
    expect(tester.takeException(), isNull);
  });

  testWidgets('the official player joins the chat through the session hub', (
    WidgetTester tester,
  ) async {
    _view(tester, _portrait);
    final HubRig rig = hubRig(
      restored: const TwitchAuthState(
        authenticated: true,
        userId: '42',
        login: 'viewer',
        scopes: <String>['user:read:chat'],
      ),
      prefs: <String, String>{kTwitchPlaybackSourceKey: '"officialPlayer"'},
    );
    await rig.hub.prepare(rig.database);
    final TwitchClient client = await rig.hub.ensureReady();
    // As `playTwitchLive` wires it for the official player: nothing resolves a
    // stream first, so the chat's own session check is all that runs.
    final TwitchLiveChatController chat = _controller(
      ClientChatTransport(
        client,
        ensureSession: () =>
            rig.hub.ensurePlayerSession(client, use: TwitchSessionUse.chat),
      ),
    );
    await tester.pumpWidget(_page(chat));
    await _frames(tester);
    final FakeHubClient worker = rig.client;
    expect(worker.count('chat_join:demo'), 1);
    expect(worker.count('chat_emotes:99'), 1);
    // Twitch's own are for the picker, which nobody opened.
    expect(worker.count('twitch_chat_emotes:99'), 0);
    expect(chat.emotePicker, isNotNull);
    expect(worker.countPrefix('resolve:'), 0);

    worker.sessions.add(_connected('fake', 1));
    worker.batches.add(_batch('fake', 1, 'through the hub'));
    await _frames(tester);
    expect(_message('through the hub'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}
