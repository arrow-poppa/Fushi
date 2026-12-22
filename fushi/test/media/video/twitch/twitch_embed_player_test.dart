import 'package:flutter_test/flutter_test.dart';
import 'package:fushi/src/media/video/live_chat_lookup.dart';
import 'package:fushi/src/media/video/twitch/twitch_embed_player_page.dart';
import 'package:fushi/src/media/video/twitch/twitch_strings.dart';
import 'package:fushi/src/media/video/video_live_chat_controller.dart';
import 'package:fushi/src/media/video/video_live_chat_panel.dart';
import 'package:material_ui/material_ui.dart';

final class _FakeLiveChatController extends VideoLiveChatController {
  _FakeLiveChatController(this._messages);

  final List<LiveChatEntry> _messages;
  final ValueNotifier<int?> _position = ValueNotifier<int?>(0);
  int viewers = 0;
  bool disposed = false;
  final Set<Object> frozenBy = Set<Object>.identity();

  @override
  String get videoId => 'twitch:live:demo';
  @override
  List<LiveChatEntry> get messages => _messages;
  @override
  LiveChatStatus get status => LiveChatStatus.ready;
  @override
  bool get probeFailed => false;
  @override
  ValueNotifier<int?> get position => _position;
  @override
  int get positionMs => 0;
  @override
  bool get realtime => true;
  @override
  void attachViewer() => viewers++;
  @override
  void detachViewer() {
    if (viewers > 0) viewers--;
  }

  @override
  void retry() {}
  @override
  void freeze(Object owner, bool frozen) {
    if (frozen) {
      frozenBy.add(owner);
    } else {
      frozenBy.remove(owner);
    }
  }

  @override
  void dispose() {
    disposed = true;
    _position.dispose();
    super.dispose();
  }
}

final class _ClosedSignal extends ChangeNotifier {
  void fire() => notifyListeners();
}

void main() {
  testWidgets(
    'official embed player renders player.twitch.tv URI, fallback notice and live chat',
    (WidgetTester tester) async {
      tester.view.physicalSize = const Size(400, 800);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);

      Uri? loadedUri;
      int? lastGen;
      Uri? openedExternal;
      LiveChatLookup? lastLookup;
      int retryProxyCalls = 0;
      final _ClosedSignal closed = _ClosedSignal();
      addTearDown(closed.dispose);

      final _FakeLiveChatController chat = _FakeLiveChatController(
        <LiveChatEntry>[
          const LiveChatEntry(
            id: 'm1',
            offsetMs: 0,
            author: 'Viewer',
            text: 'Hello world',
          ),
        ],
      );

      await tester.pumpWidget(
        MaterialApp(
          home: TwitchEmbedPlayerPage(
            gate: () => true,
            channel: 'Demo_Channel',
            title: 'Live coding session',
            chat: chat,
            fallbackNotice: TwitchText.fallbackNotice(
              customEndpoint: false,
              noEnabledEndpoint: false,
              errorCode: 'timeout',
            ),
            onRetryWithProxy: () => retryProxyCalls++,
            onChatLookup: (LiveChatLookup lookup, Rect _) =>
                lastLookup = lookup,
            lookupClosed: closed,
            onOpenExternal: (Uri uri) async {
              openedExternal = uri;
              return true;
            },
            webViewBuilder:
                (BuildContext _, Uri uri, int generation, VoidCallback __) {
                  loadedUri = uri;
                  lastGen = generation;
                  return const ColoredBox(
                    key: ValueKey<String>('stub-webview'),
                    color: Colors.black,
                  );
                },
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(loadedUri, isNotNull);
      expect(loadedUri!.host, 'player.twitch.tv');
      expect(loadedUri!.queryParameters['channel'], 'demo_channel');
      expect(loadedUri!.queryParameters['parent'], 'fushi');
      expect(lastGen, 0);
      expect(
        find.byKey(const ValueKey<String>('stub-webview')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey<String>('twitch-embed-fallback-notice')),
        findsOneWidget,
      );
      expect(find.byType(VideoLiveChatPanel), findsOneWidget);
      expect(chat.viewers, 1);

      // Retry with proxy invokes callback before dismissal.
      await tester.tap(
        find.byKey(const ValueKey<String>('twitch-embed-retry-proxy')),
      );
      await tester.pumpAndSettle();
      expect(retryProxyCalls, 1);

      // Dismiss fallback notice.
      await tester.tap(find.text(TwitchText.dismiss));
      await tester.pumpAndSettle();
      expect(
        find.byKey(const ValueKey<String>('twitch-embed-fallback-notice')),
        findsNothing,
      );

      // Reload bumps generation.
      await tester.tap(find.byTooltip(TwitchText.embedReload));
      await tester.pumpAndSettle();
      expect(lastGen, 1);

      // External open uses HTTPS twitch.tv URL.
      await tester.tap(find.byTooltip(TwitchText.embedOpenExternal));
      await tester.pumpAndSettle();
      expect(openedExternal, Uri.parse('https://www.twitch.tv/demo_channel'));

      // Lookup callback freezes chat and lookupClosed unfreezes it.
      final VideoLiveChatPanel panel = tester.widget<VideoLiveChatPanel>(
        find.byType(VideoLiveChatPanel),
      );
      panel.onLookup(
        chat.messages.single,
        0,
        const Rect.fromLTWH(10, 10, 8, 16),
      );
      expect(lastLookup?.term, isNotEmpty);
      expect(chat.frozenBy, isNotEmpty);
      closed.fire();
      expect(chat.frozenBy, isEmpty);

      // Unmounting disposes owned chat controller.
      await tester.pumpWidget(const MaterialApp(home: SizedBox.shrink()));
      expect(chat.disposed, isTrue);
    },
  );

  testWidgets(
    'landscape layout places chat beside the embedded player and toggles it',
    (WidgetTester tester) async {
      tester.view.physicalSize = const Size(1000, 600);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);

      final _FakeLiveChatController chat = _FakeLiveChatController(
        const <LiveChatEntry>[],
      );

      await tester.pumpWidget(
        MaterialApp(
          home: TwitchEmbedPlayerPage(
            gate: () => true,
            channel: 'demo',
            title: 'Demo',
            chat: chat,
            webViewBuilder:
                (BuildContext _, Uri __, int ___, VoidCallback ____) =>
                    const ColoredBox(
                      key: ValueKey<String>('stub-webview'),
                      color: Colors.black,
                    ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      final Rect playerRect = tester.getRect(
        find.byKey(const ValueKey<String>('stub-webview')),
      );
      final Rect chatRect = tester.getRect(find.byType(VideoLiveChatPanel));
      expect(chatRect.left, greaterThanOrEqualTo(playerRect.right - 1));
      expect(tester.takeException(), isNull);

      await tester.tap(find.byTooltip(TwitchText.embedToggleChat));
      await tester.pumpAndSettle();
      expect(find.byType(VideoLiveChatPanel), findsNothing);
    },
  );

  testWidgets('closed gate renders nothing', (WidgetTester tester) async {
    await tester.pumpWidget(
      MaterialApp(
        home: TwitchEmbedPlayerPage(
          gate: () => false,
          channel: 'demo',
          title: 'Demo',
        ),
      ),
    );
    expect(find.byType(VideoLiveChatPanel), findsNothing);
    expect(find.text('Demo'), findsNothing);
  });
}
