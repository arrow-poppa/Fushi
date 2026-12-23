import 'package:flutter_test/flutter_test.dart';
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
}
