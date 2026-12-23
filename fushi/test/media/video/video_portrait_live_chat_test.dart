import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:fushi/i18n/strings.g.dart';
import 'package:material_ui/material_ui.dart';
import 'package:fushi/src/media/video/video_live_chat_controller.dart';
import 'package:fushi/src/media/video/video_live_chat_panel.dart';
import 'package:fushi/src/media/video/video_orientation_policy.dart';
import 'package:fushi/src/media/video/video_portrait_layout.dart';
import 'package:fushi/src/utils/components/fushi_floating_toolbar.dart';
import 'package:fushi/src/utils/components/glass/fushi_glass_inputs.dart';

/// A signed-in live chat: it can send, so the panel shows the composer.
final class _OpenChat extends VideoLiveChatController {
  @override
  final ValueNotifier<int?> position = ValueNotifier<int?>(0);
  @override
  String get videoId => 'twitch:live:layout';
  @override
  List<LiveChatEntry> get messages => const <LiveChatEntry>[];
  @override
  LiveChatStatus get status => LiveChatStatus.ready;
  @override
  bool get probeFailed => false;
  @override
  int get positionMs => 0;
  @override
  bool get realtime => true;
  @override
  bool get canSend => true;

  final List<String> sent = <String>[];

  /// The last send, answered by the test.
  Completer<bool>? pending;
  @override
  Future<bool> send(String text) {
    sent.add(text);
    return (pending = Completer<bool>()).future;
  }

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

/// The portrait layout with the chat as its pane, on a 390x844 phone with a
/// 24px status bar and a 16px navigation bar.
Future<void> _pumpLive(WidgetTester tester, {Widget? toolbar}) async {
  tester.view.physicalSize = const Size(390, 844);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  final _OpenChat chat = _OpenChat();
  addTearDown(chat.dispose);
  await tester.pumpWidget(
    MaterialApp(
      home: Builder(
        builder: (BuildContext context) => MediaQuery(
          data: MediaQuery.of(
            context,
          ).copyWith(padding: const EdgeInsets.only(top: 24, bottom: 16)),
          child: Scaffold(
            body: VideoPortraitLayout(
              kind: VideoPortraitLayoutKind.stacked,
              video: const ColoredBox(
                key: ValueKey<String>('video'),
                color: Colors.black,
              ),
              toolbar: toolbar,
              pane: (EdgeInsets insets) => VideoLiveChatPanel(
                chat: chat,
                width: 390,
                colorScheme: const ColorScheme.dark(),
                safeAreaInsets: EdgeInsets.only(bottom: insets.bottom),
                onLookup: (_, _, _) {},
                onSelection: (_, _, _, _) {},
              ),
            ),
          ),
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
}

void main() {
  final Finder composer = find.byType(FushiTextFieldControl);
  final Finder toolbar = find.byKey(
    const ValueKey<String>('video-portrait-toolbar'),
  );

  testWidgets('a live layout is video and chat, with no line or toolbar', (
    WidgetTester tester,
  ) async {
    await _pumpLive(tester);
    expect(
      find.byKey(const ValueKey<String>('video-portrait-current-cue')),
      findsNothing,
    );
    expect(toolbar, findsNothing);
    // Nothing is reserved under the composer but the navigation bar.
    expect(tester.getRect(composer).bottom, closeTo(844 - 16 - 4, 1));
  });

  testWidgets('a toolbar does not cover the composer', (
    WidgetTester tester,
  ) async {
    await _pumpLive(
      tester,
      toolbar: videoPortraitToolbar(
        items: <FushiToolbarItem>[
          FushiToolbarItem(
            icon: Icons.play_arrow,
            label: 'Play',
            onPressed: () {},
          ),
        ],
      ),
    );
    expect(
      tester.getRect(composer).bottom,
      lessThanOrEqualTo(tester.getRect(toolbar).top),
    );
  });

  testWidgets('the keyboard leaves the video and the composer on screen', (
    WidgetTester tester,
  ) async {
    await _pumpLive(tester);
    final Finder video = find.byKey(const ValueKey<String>('video'));
    final Rect before = tester.getRect(video);

    tester.view.viewInsets = const FakeViewPadding(bottom: 300);
    await tester.pumpAndSettle();

    expect(tester.getRect(video), before);
    expect(tester.getRect(composer).bottom, lessThanOrEqualTo(844 - 300));
    expect(tester.takeException(), isNull);
  });

  testWidgets('an unsent draft and a send in flight outlive the panel', (
    WidgetTester tester,
  ) async {
    final _OpenChat chat = _OpenChat();
    addTearDown(chat.dispose);
    // A rotation mounts another panel of the same chat.
    Future<void> mount(String orientation) => tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: VideoLiveChatPanel(
            key: ValueKey<String>(orientation),
            chat: chat,
            width: 390,
            colorScheme: const ColorScheme.dark(),
            onLookup: (_, _, _) {},
          ),
        ),
      ),
    );
    FushiTextFieldControl field() =>
        tester.widget<FushiTextFieldControl>(composer);
    Future<void> submit() async {
      await tester.showKeyboard(composer);
      await tester.testTextInput.receiveAction(TextInputAction.send);
      await tester.pump();
    }

    await mount('portrait');
    await tester.enterText(composer, 'hello');
    await mount('landscape');
    expect(field().controller!.text, 'hello');

    await submit();
    expect(chat.sent, <String>['hello']);
    await mount('portrait');
    expect(field().controller!.text, 'hello');
    expect(field().enabled, isFalse);

    chat.pending!.complete(true);
    // The send finishes in a microtask: an elapsing pump runs it before it
    // draws, where a bare one could draw nothing.
    await tester.pump(Duration.zero);
    expect(field().controller!.text, isEmpty);
    expect(field().enabled, isTrue);
    expect(chat.draft, isEmpty);

    await tester.enterText(composer, 'again');
    await submit();
    chat.pending!.complete(false);
    await tester.pumpAndSettle();
    await mount('landscape');
    expect(find.text(t.video_live_chat_send_failed), findsOneWidget);
    expect(field().controller!.text, 'again');
  });

  test('a send that ends after the chat closed changes nothing', () async {
    final _OpenChat chat = _OpenChat()..draft = 'bye';
    final Future<void> sending = chat.sendDraft();
    chat.dispose();
    chat.pending!.complete(true);
    await sending;
    expect(chat.draft, 'bye');
  });
}
