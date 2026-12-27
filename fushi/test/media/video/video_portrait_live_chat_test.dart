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

/// The same layout with the line between video and chat to drag, kept as the
/// player page keeps it: [stored] once it is let go, 0 for the video's shape.
class _SplitHost extends StatefulWidget {
  const _SplitHost({
    required this.chat,
    this.stored = 0,
    this.kind = VideoPortraitLayoutKind.stacked,
  });

  final VideoLiveChatController chat;
  final double stored;
  final VideoPortraitLayoutKind kind;

  @override
  State<_SplitHost> createState() => _SplitHostState();
}

class _SplitHostState extends State<_SplitHost> {
  late double stored = widget.stored;
  double? drag;

  /// Where the layout last said the video ends.
  double? videoBottom;

  double? get fraction {
    final double value = drag ?? stored;
    return value > 0 ? value : null;
  }

  void _end(double? value) => setState(() {
    stored = value ?? stored;
    drag = null;
  });

  @override
  Widget build(BuildContext context) => VideoPortraitLayout(
    kind: widget.kind,
    video: const ColoredBox(
      key: ValueKey<String>('video'),
      color: Colors.black,
    ),
    stripFraction: fraction,
    onVideoBottom: (double bottom) => videoBottom = bottom,
    stripResize: VideoPortraitStripResize(
      onChanged: (double value) => setState(() => drag = value),
      onEnd: () => _end(drag),
      onCancel: () => _end(null),
      onReset: () => _end(0),
      label: 'Resize',
      color: Colors.white,
      background: Colors.black,
    ),
    pane: (EdgeInsets insets) => VideoLiveChatPanel(
      chat: widget.chat,
      width: 390,
      colorScheme: const ColorScheme.dark(),
      safeAreaInsets: EdgeInsets.only(bottom: insets.bottom),
      onLookup: (_, _, _) {},
      onSelection: (_, _, _, _) {},
    ),
  );
}

Future<_SplitHostState> _pumpSplit(
  WidgetTester tester, {
  Size screen = const Size(390, 844),
  double stored = 0,
  VideoPortraitLayoutKind kind = VideoPortraitLayoutKind.stacked,
}) async {
  tester.view.physicalSize = screen;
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
            body: _SplitHost(chat: chat, stored: stored, kind: kind),
          ),
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
  return tester.state<_SplitHostState>(find.byType(_SplitHost));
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

  group('the line between video and chat', () {
    final Finder video = find.byKey(const ValueKey<String>('video'));
    final Finder handle = find.byKey(
      const ValueKey<String>('video-portrait-split-handle'),
    );
    final Finder panel = find.byType(VideoLiveChatPanel);
    Rect videoOf(WidgetTester tester) => tester.getRect(video);
    Rect chatOf(WidgetTester tester) => tester.getRect(panel);

    /// A finger on the handle that is recognized as dragging it.
    Future<TestGesture> grab(WidgetTester tester) async {
      final TestGesture finger = await tester.startGesture(
        tester.getCenter(handle),
      );
      await finger.moveBy(const Offset(0, 30));
      return finger;
    }

    testWidgets('is only there for a layout that asks for it', (
      WidgetTester tester,
    ) async {
      await _pumpLive(tester);
      expect(handle, findsNothing);
      expect(chatOf(tester).top, videoOf(tester).bottom);
    });

    testWidgets('gives the video what it takes from the chat', (
      WidgetTester tester,
    ) async {
      final _SplitHostState host = await _pumpSplit(tester);
      final double natural = 24 + 390 * 9 / 16;
      expect(videoOf(tester).bottom, closeTo(natural, 0.01));
      expect(chatOf(tester).top, closeTo(natural + 16, 0.01));
      final Rect writing = tester.getRect(composer);

      final TestGesture finger = await grab(tester);
      await finger.moveBy(const Offset(0, 60));
      await finger.moveBy(const Offset(0, 40));
      await tester.pump();
      expect(videoOf(tester).bottom, closeTo(natural + 100, 0.01));
      expect(chatOf(tester).top, closeTo(natural + 116, 0.01));
      expect(tester.getRect(composer), writing);
      // Where the page stops the lookup card.
      expect(host.videoBottom, closeTo(videoOf(tester).bottom, 0.01));
      expect(
        videoPortraitVideoBottom(
          kind: VideoPortraitLayoutKind.stacked,
          screen: const Size(390, 844),
          topInset: 24,
          customFraction: host.fraction,
        ),
        closeTo(videoOf(tester).bottom, 0.01),
      );
      expect(host.stored, 0);

      await finger.up();
      await tester.pumpAndSettle();
      expect(host.stored, closeTo((natural - 24 + 100) / 820, 0.0001));
      expect(videoOf(tester).bottom, closeTo(natural + 100, 0.01));

      final Offset grip = tester.getCenter(handle);
      await tester.tapAt(grip);
      await tester.pump(const Duration(milliseconds: 60));
      await tester.tapAt(grip);
      await tester.pumpAndSettle();
      expect(host.stored, 0);
      expect(videoOf(tester).bottom, closeTo(natural, 0.01));
    });

    testWidgets('stops short of hiding either of them', (
      WidgetTester tester,
    ) async {
      final _SplitHostState host = await _pumpSplit(tester);
      TestGesture finger = await grab(tester);
      await finger.moveBy(const Offset(0, 2000));
      await tester.pump();
      expect(videoOf(tester).height, closeTo(820 * 0.6, 0.01));
      await finger.up();
      await tester.pumpAndSettle();
      expect(host.stored, closeTo(0.6, 0.0001));

      finger = await grab(tester);
      await finger.moveBy(const Offset(0, -2000));
      await finger.up();
      await tester.pumpAndSettle();
      expect(videoOf(tester).height, closeTo(820 * 0.18, 0.01));
      expect(host.stored, closeTo(0.18, 0.0001));
      expect(tester.takeException(), isNull);
    });

    testWidgets('leaves a short window its chat, and stays in reach', (
      WidgetTester tester,
    ) async {
      final _SplitHostState host = await _pumpSplit(
        tester,
        screen: const Size(360, 400),
        stored: 0.6,
      );
      expect(chatOf(tester).height, closeTo(160, 0.01));
      final double before = videoOf(tester).height;
      final TestGesture finger = await grab(tester);
      await finger.moveBy(const Offset(0, -50));
      await finger.up();
      await tester.pumpAndSettle();
      expect(videoOf(tester).height, closeTo(before - 50, 0.01));
      expect(host.stored, closeTo((before - 50) / 376, 0.0001));
      expect(tester.takeException(), isNull);
    });

    testWidgets('gives way to the keyboard and comes back', (
      WidgetTester tester,
    ) async {
      final _SplitHostState host = await _pumpSplit(tester, stored: 0.6);
      final Rect before = videoOf(tester);
      expect(host.videoBottom, closeTo(before.bottom, 0.01));

      tester.view.viewInsets = const FakeViewPadding(bottom: 300);
      await tester.pumpAndSettle();
      expect(videoOf(tester).height, lessThan(before.height));
      // The lookup card can use the room this makes: the page does not go on
      // with the height from before.
      expect(host.videoBottom, closeTo(videoOf(tester).bottom, 0.01));
      expect(chatOf(tester).height, greaterThanOrEqualTo(160));
      expect(tester.getRect(composer).bottom, lessThanOrEqualTo(844 - 300));
      expect(tester.takeException(), isNull);

      tester.view.viewInsets = FakeViewPadding.zero;
      await tester.pumpAndSettle();
      expect(videoOf(tester), before);
      expect(host.videoBottom, closeTo(before.bottom, 0.01));
      expect(host.stored, 0.6);
    });

    testWidgets('is put away where the chat is short of room as it is', (
      WidgetTester tester,
    ) async {
      await _pumpSplit(tester, screen: const Size(360, 640));
      expect(handle, findsOneWidget);
      final Rect before = videoOf(tester);
      final State<StatefulWidget> chat = tester.state(panel);

      tester.view.viewInsets = const FakeViewPadding(bottom: 260);
      await tester.pumpAndSettle();
      expect(handle, findsNothing);
      expect(videoOf(tester), before);
      expect(chatOf(tester).top, before.bottom);
      // It is the same chat, with what was being written and its place.
      expect(tester.state(panel), same(chat));

      tester.view.viewInsets = FakeViewPadding.zero;
      await tester.pumpAndSettle();
      expect(handle, findsOneWidget);
      expect(tester.state(panel), same(chat));
      expect(tester.takeException(), isNull);
    });

    testWidgets('is not in the tablet layout, which has them side by side', (
      WidgetTester tester,
    ) async {
      await _pumpSplit(
        tester,
        screen: const Size(800, 1280),
        stored: 0.6,
        kind: VideoPortraitLayoutKind.split,
      );
      expect(handle, findsNothing);
      final double column = 800 - videoPortraitSplitPaneWidth(800);
      expect(videoOf(tester).height, closeTo(column * 9 / 16, 0.01));
    });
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
