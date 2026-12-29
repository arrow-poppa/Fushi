/// What a live chat looks like: the clock time before each message, the dark
/// background, and the composer. A replay keeps its own look.
library;

import 'dart:async';

import 'package:cupertino_ui/cupertino_ui.dart' show CupertinoIcons;
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fushi/i18n/strings.g.dart';
import 'package:fushi/src/media/video/live_chat_lookup.dart';
import 'package:fushi/src/media/video/twitch/twitch_embed_player_page.dart';
import 'package:fushi/src/media/video/twitch/twitch_live_chat_controller.dart';
import 'package:fushi/src/media/video/twitch/twitch_theme.dart';
import 'package:fushi/src/media/video/video_live_chat_controller.dart';
import 'package:fushi/src/media/video/video_live_chat_emote_picker.dart';
import 'package:fushi/src/media/video/video_live_chat_emote_store.dart';
import 'package:fushi/src/media/video/video_live_chat_panel.dart';
import 'package:fushi/src/media/video/video_orientation_policy.dart';
import 'package:fushi/src/media/video/video_portrait_layout.dart';
import 'package:fushi/src/media/video/video_subtitle_jump_panel.dart'
    show VideoSubtitleJumpPanel, formatCueTimestamp;
import 'package:fushi/src/models/theme_notifier.dart';
import 'package:fushi/src/utils/adaptive/adaptive_platform.dart';
import 'package:fushi/src/utils/components/glass/fushi_glass_buttons.dart';
import 'package:fushi/src/utils/components/glass/fushi_glass_inputs.dart';
import 'package:fushi/src/utils/components/glass/fushi_glass_scope.dart';
import 'package:fushi_twitch/fushi_twitch.dart';
import 'package:material_ui/material_ui.dart';

import '../../../helpers/fake_live_chat_emotes.dart';

/// A chat that shows the given messages, live or replayed.
final class _Chat extends VideoLiveChatController {
  _Chat(
    this.messages, {
    this.realtime = true,
    this.canSend = false,
    this.emotePicker,
  });

  @override
  final List<LiveChatEntry> messages;
  @override
  final bool realtime;
  @override
  final bool canSend;
  @override
  final LiveChatEmotePickerSource? emotePicker;
  @override
  final ValueNotifier<int?> position = ValueNotifier<int?>(100000);

  @override
  String get videoId => 'twitch:live:look';
  @override
  LiveChatStatus get status => LiveChatStatus.ready;
  @override
  bool get probeFailed => false;
  @override
  int get positionMs => 100000;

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

TwitchChatEntry _entry({
  String text = 'hello',
  String name = 'mika',
  String? color,
  DateTime? receivedAt,
  int offsetMs = 0,
}) => TwitchChatEntry(
  NormalizedChatMessage.fromJson(<String, dynamic>{
    'id': 'm',
    'text': text,
    'displayName': name,
    'color': ?color,
    'receivedAtMs': ?receivedAt?.millisecondsSinceEpoch,
  }),
  offsetMs,
);

ThemeData _theme(
  Brightness brightness, {
  bool glass = false,
  bool eink = false,
}) => buildFushiThemeData(
  scheme: ColorScheme.fromSeed(seedColor: Colors.teal, brightness: brightness),
  textTheme: brightness == Brightness.dark
      ? Typography.material2021().white
      : Typography.material2021().black,
  glass: glass ? FushiGlassMaterial.premium : FushiGlassMaterial.off,
  glassDesign: glass,
  eink: eink,
);

Future<void> _pumpPanel(
  WidgetTester tester,
  _Chat chat, {
  ThemeData? theme,
  double width = 360,
  bool showAuthor = true,
  VideoLiveChatHitTester? hitTester,
  void Function(LiveChatLookup?)? onResult,
}) async {
  addTearDown(chat.dispose);
  await tester.pumpWidget(
    MaterialApp(
      theme: theme ?? _theme(Brightness.dark),
      home: Scaffold(
        body: Builder(
          builder: (BuildContext context) => VideoLiveChatPanel(
            chat: chat,
            width: width,
            colorScheme: Theme.of(context).colorScheme,
            showAuthor: showAuthor,
            hitTester: hitTester,
            onLookup: (LiveChatEntry message, int index, Rect _) =>
                onResult?.call(LiveChatLookup.at(message.text, index)),
            onSelection: (LiveChatEntry message, int start, int end, Rect _) =>
                onResult?.call(
                  LiveChatLookup.at(message.text, start, end: end),
                ),
          ),
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
}

RenderParagraph _paragraph(WidgetTester tester, String line) =>
    tester.renderObject<RenderParagraph>(
      find.byWidgetPredicate(
        (Widget w) => w is RichText && w.text.toPlainText() == line,
      ),
    );

/// The style given to the span of [root] that is exactly [text].
TextStyle? _styleOf(InlineSpan root, String text) {
  TextStyle? style;
  root.visitChildren((InlineSpan span) {
    if (span is! TextSpan || span.text != text) return true;
    style = span.style;
    return false;
  });
  return style;
}

/// The colours the panel was given.
ColorScheme _schemeOf(WidgetTester tester) => tester
    .widget<VideoLiveChatPanel>(find.byType(VideoLiveChatPanel))
    .colorScheme;

/// The colour the panel paints behind its messages.
Color _painted(WidgetTester tester) => tester
    .widget<Container>(
      find
          .descendant(
            of: find.byType(VideoLiveChatPanel),
            matching: find.byWidgetPredicate(
              (Widget w) => w is Container && w.color != null,
            ),
          )
          .first,
    )
    .color!;

double _contrast(Color a, Color b) {
  final double la = a.computeLuminance() + 0.05;
  final double lb = b.computeLuminance() + 0.05;
  return la > lb ? la / lb : lb / la;
}

void main() {
  group('the time of a live message', () {
    test('is the hour and minute of the device, on a 24 hour clock', () {
      expect(liveChatClockTime(DateTime(2026, 1, 2, 9, 5)), '09:05');
      expect(liveChatClockTime(DateTime(2026, 1, 2, 20, 25)), '20:25');
      expect(liveChatClockTime(DateTime(2026, 1, 2)), '00:00');
      // The core reports UTC.
      expect(liveChatClockTime(DateTime(2026, 1, 2, 9, 5).toUtc()), '09:05');
    });

    testWidgets('comes before the name, small and quiet', (
      WidgetTester tester,
    ) async {
      await _pumpPanel(
        tester,
        _Chat(<LiveChatEntry>[
          _entry(receivedAt: DateTime(2026, 1, 2, 20, 25)),
        ]),
      );
      final InlineSpan line = _paragraph(tester, '20:25 mika: hello').text;
      final TextStyle time = _styleOf(line, '20:25 ')!;
      expect(time.color, _schemeOf(tester).onSurfaceVariant);
      expect(time.fontSize, 12);
      expect(time.fontWeight, isNull);
      expect(time.fontFeatures, contains(const FontFeature.tabularFigures()));
    });

    testWidgets('stays when names are hidden or there is no text', (
      WidgetTester tester,
    ) async {
      final DateTime at = DateTime(2026, 1, 2, 20, 25);
      await _pumpPanel(
        tester,
        _Chat(<LiveChatEntry>[_entry(receivedAt: at)]),
        showAuthor: false,
      );
      expect(_paragraph(tester, '20:25 hello').attached, isTrue);
      await _pumpPanel(
        tester,
        _Chat(<LiveChatEntry>[_entry(text: '', receivedAt: at)]),
      );
      expect(_paragraph(tester, '20:25 mika: ').attached, isTrue);
    });

    testWidgets('is left out when the source does not say it', (
      WidgetTester tester,
    ) async {
      await _pumpPanel(tester, _Chat(<LiveChatEntry>[_entry()]));
      expect(_paragraph(tester, 'mika: hello').attached, isTrue);
    });

    testWidgets('does not replace the video time of a replay', (
      WidgetTester tester,
    ) async {
      await _pumpPanel(
        tester,
        _Chat(<LiveChatEntry>[
          _entry(receivedAt: DateTime(2026, 1, 2, 20, 25), offsetMs: 61000),
        ], realtime: false),
      );
      expect(find.text(formatCueTimestamp(61000)), findsOneWidget);
      expect(find.textContaining('20:25', findRichText: true), findsNothing);
      expect(_paragraph(tester, 'hello').attached, isTrue);
    });

    testWidgets('is not part of what is looked up, on any line of a message', (
      WidgetTester tester,
    ) async {
      // Surrogate pairs in the name and in the message, which wraps.
      const String name = '𝓜ika';
      const String text = '👍🏽 give up привет';
      const String line = '09:05 $name: $text';
      final VideoLiveChatHitTester hits = VideoLiveChatHitTester();
      LiveChatLookup? result;
      await _pumpPanel(
        tester,
        _Chat(<LiveChatEntry>[
          _entry(
            text: text,
            name: name,
            receivedAt: DateTime(2026, 1, 2, 9, 5),
          ),
        ]),
        width: 320,
        hitTester: hits,
        onResult: (LiveChatLookup? value) => result = value,
      );
      final RenderParagraph paragraph = _paragraph(tester, line);
      Offset center(int i) => paragraph.localToGlobal(
        paragraph
            .getBoxesForSelection(
              TextSelection(baseOffset: i, extentOffset: i + 1),
            )
            .first
            .toRect()
            .center,
      );

      // Its upper half, out of reach of the line below.
      final Offset time = center(1).translate(0, -4);
      expect(hits.hitTest(time, exactOnly: true), isNull);
      await tester.tapAt(time);
      await tester.pumpAndSettle();
      expect(result, isNull);

      final Offset wrapped = center(line.indexOf('в'));
      expect(wrapped.dy, greaterThan(time.dy + 10));
      expect(
        hits.hitTest(wrapped, exactOnly: true)?.graphemeIndex,
        text.substring(0, text.indexOf('в')).characters.length,
      );
      await tester.tapAt(wrapped);
      await tester.pumpAndSettle();
      expect(result?.term, 'привет');

      final TestGesture drag = await tester.startGesture(
        center(line.indexOf('give')),
      );
      await tester.pump(const Duration(milliseconds: 650));
      await drag.moveTo(center(line.indexOf('up') + 1));
      await tester.pump();
      await drag.up();
      await tester.pumpAndSettle();
      expect(result?.term, 'give up');
      expect(result?.sentence, text);
      expect(result?.utf16Start, text.indexOf('give'));
    });
  });

  group('the background of a live chat', () {
    testWidgets('is the darkest of a dark theme, and names read on it', (
      WidgetTester tester,
    ) async {
      const Color blue = Color(0xFF0000FF);
      await _pumpPanel(
        tester,
        _Chat(<LiveChatEntry>[_entry(color: '#0000FF')]),
      );
      final ColorScheme scheme = _schemeOf(tester);
      final Color painted = _painted(tester);
      expect(painted, scheme.surfaceContainerLowest);
      expect(
        painted.computeLuminance(),
        lessThan(scheme.surfaceContainer.computeLuminance()),
      );

      final Color name = _styleOf(
        _paragraph(tester, 'mika: hello').text,
        'mika',
      )!.color!;
      expect(_contrast(blue, painted), lessThan(4.5));
      expect(_contrast(name, painted), greaterThanOrEqualTo(4.5));
    });

    testWidgets('is Twitch\'s own dark under the Twitch theme', (
      WidgetTester tester,
    ) async {
      final _Chat chat = _Chat(<LiveChatEntry>[_entry()]);
      addTearDown(chat.dispose);
      await tester.pumpWidget(
        MaterialApp(
          theme: _theme(Brightness.dark),
          home: Scaffold(
            body: TwitchThemeScope(
              child: Builder(
                builder: (BuildContext context) => VideoLiveChatPanel(
                  chat: chat,
                  width: 360,
                  colorScheme: Theme.of(context).colorScheme,
                  onLookup: (_, _, _) {},
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(_painted(tester), TwitchPalette.dark.background);
    });

    for (final (String what, Brightness brightness, bool realtime)
        in <(String, Brightness, bool)>[
          ('a light theme', Brightness.light, true),
          ('a replay', Brightness.dark, false),
        ]) {
      testWidgets('is the subtitle list\'s in $what', (
        WidgetTester tester,
      ) async {
        await _pumpPanel(
          tester,
          _Chat(<LiveChatEntry>[_entry()], realtime: realtime),
          theme: _theme(brightness),
        );
        final BuildContext context = tester.element(
          find.byType(VideoLiveChatPanel),
        );
        expect(
          _painted(tester),
          VideoSubtitleJumpPanel.columnSurfaceColor(
            context,
            colorScheme: Theme.of(context).colorScheme,
          ),
        );
      });
    }
  });

  /// Beside the video on a small phone on its side, at the least width the panel can
  /// be dragged to.
  Future<_Chat> pumpNarrow(
    WidgetTester tester, {
    required bool glass,
    bool channelBar = true,
    LiveChatEmotePickerSource? emotePicker,
    LiveChatEmoteStore? emoteStore,
  }) async {
    tester.view.physicalSize = const Size(640, 360);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final double width = videoLiveChatPanelWidth(
      screenWidth: 640,
      customWidth: 1,
    );
    expect(width, 200);
    final _Chat chat = _Chat(
      <LiveChatEntry>[
        _entry(
          text: 'averyveryverylongwordwithoutanyspaceinit and some more',
          receivedAt: DateTime(2026, 1, 2, 20, 25),
        ),
      ],
      canSend: true,
      emotePicker: emotePicker,
    );
    addTearDown(chat.dispose);
    await tester.pumpWidget(
      MaterialApp(
        theme: _theme(Brightness.dark, glass: glass),
        home: FushiGlassScope(
          child: Scaffold(
            body: Align(
              alignment: Alignment.centerRight,
              child: Builder(
                builder: (BuildContext context) => VideoLiveChatPanel(
                  chat: chat,
                  emoteStore: emoteStore,
                  width: width,
                  colorScheme: Theme.of(context).colorScheme,
                  headerBanner: !channelBar
                      ? null
                      : TwitchThemeScope(
                          child: TwitchPlayerChannelHeader(
                            info: const TwitchPlayerChannelInfo(
                              login: 'a_channel_with_a_long_name',
                              displayName: 'A_Channel_With_A_Long_Name',
                              title: 'A title that does not fit either',
                              category: 'Just Chatting',
                              viewerCount: 12345,
                              isPartner: true,
                            ),
                            onTap: () {},
                          ),
                        ),
                  onClose: () {},
                  onLookup: (_, _, _) {},
                ),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(tester.getSize(find.byType(VideoLiveChatPanel)).width, 200);
    expect(tester.takeException(), isNull);
    return chat;
  }

  for (final bool glass in <bool>[false, true]) {
    testWidgets('there is room to pick emotes on a small phone on its side, '
        '${glass ? 'Apple' : 'MD3'}', (WidgetTester tester) async {
      final LiveChatEmoteStore store = FakeEmoteServer().store(
        now: fakeEmoteTime(tester),
      );
      addTearDown(store.didHaveMemoryPressure);
      LiveChatEmoteGroup group(String name, {LiveChatEmoteNotice? notice}) =>
          LiveChatEmoteGroup(
            name: name,
            notice: notice,
            sections: <LiveChatEmoteSection>[
              LiveChatEmoteSection(
                title: 'A title that needs more than one line here',
                emotes: <LiveChatEmote>[
                  for (int i = 0; i < 200; i++)
                    LiveChatEmote(
                      name: '${name}ALongEmoteName$i',
                      url: 'https://emotes.invalid/$name$i.webp',
                    ),
                ],
              ),
            ],
          );
      final _Chat chat = await pumpNarrow(
        tester,
        glass: glass,
        emoteStore: store,
        emotePicker: FakeEmotePicker(<LiveChatEmoteGroup>[
          group(
            'Twitch',
            notice: LiveChatEmoteNotice(
              text: 'To see the emotes you have, sign in again.',
              action: 'Somewhere in the settings',
              onAction: () {},
            ),
          ),
          for (final String name in <String>['7TV', 'BTTV', 'FFZ']) group(name),
        ]),
      );
      final Finder composer = find.byType(FushiTextFieldControl).first;
      final Finder toggle = find.byKey(
        const ValueKey<String>('video-live-chat-emote-toggle'),
      );
      final Finder picker = find.byType(LiveChatEmotePicker);
      // Both buttons are inside of the field, and there is room to type beside them.
      final Rect field = tester.getRect(composer);
      final Finder buttons = find.descendant(
        of: composer,
        matching: find.byType(FushiIconButtonControl),
      );
      expect(buttons, findsNWidgets(2));
      for (int i = 0; i < 2; i++) {
        final Rect button = tester.getRect(buttons.at(i));
        expect(button.left, greaterThanOrEqualTo(field.left));
        expect(button.right, lessThanOrEqualTo(field.right));
      }
      expect(
        tester
            .getSize(
              find.descendant(
                of: composer,
                matching: find.byType(EditableText),
              ),
            )
            .width,
        greaterThan(48),
      );

      await tester.tap(toggle);
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(tester.getRect(picker).bottom, 360);
      expect(tester.getSize(picker).height, greaterThan(140));

      // Down to the emotes, past the search box and the chips.
      await tester.drag(picker, const Offset(0, -250));
      await tester.pumpAndSettle();
      final Finder tiles = find.byWidgetPredicate(
        (Widget widget) => switch (widget.key) {
          ValueKey<String>(:final String value) => value.startsWith(
            'video-live-chat-emote-Twitch',
          ),
          _ => false,
        },
      );
      expect(tester.getSize(tiles.first).width, greaterThanOrEqualTo(44));
      await tester.tapAt(tester.getCenter(picker));
      await tester.pumpAndSettle();
      expect(chat.draft, startsWith('TwitchALongEmoteName'));

      // With the keyboard of the search there is hardly anything left.
      await tester.drag(picker, const Offset(0, 900));
      await tester.pumpAndSettle();
      await tester.showKeyboard(
        find.byKey(const ValueKey<String>('video-live-chat-emote-search')),
      );
      tester.view.viewInsets = const FakeViewPadding(bottom: 200);
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(tester.getRect(picker).bottom, 160);
      await tester.enterText(
        find.byKey(const ValueKey<String>('video-live-chat-emote-search')),
        'name1',
      );
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
    });
  }

  for (final (String look, bool glass, bool channelBar)
      in <(String, bool, bool)>[
        ('MD3', false, true),
        ('Apple', true, true),
        ('Apple without a channel bar', true, false),
      ]) {
    testWidgets('fits the least width it can be dragged to in landscape, '
        '$look', (WidgetTester tester) async {
      await pumpNarrow(tester, glass: glass, channelBar: channelBar);
      // Apple's word for closing takes the room the channel bar needs.
      expect(
        find.text(t.video_live_chat_done),
        glass && !channelBar ? findsOneWidget : findsNothing,
      );
      expect(
        find.byKey(const ValueKey<String>('video-live-chat-close')),
        findsOneWidget,
      );
    });
  }

  group('the composer', () {
    final Finder field = find.byType(FushiTextFieldControl);
    final Finder send = find.descendant(
      of: field,
      matching: find.byType(FushiIconButtonControl),
    );
    bool canPress(WidgetTester tester) =>
        tester.widget<FushiIconButtonControl>(send).onPressed != null;

    /// The portrait live layout on a narrow phone.
    Future<_Chat> pump(
      WidgetTester tester, {
      required Brightness brightness,
      bool glass = false,
      bool eink = false,
    }) async {
      tester.view.physicalSize = const Size(360, 800);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final _Chat chat = _Chat(<LiveChatEntry>[
        _entry(receivedAt: DateTime(2026, 1, 2, 20, 25)),
      ], canSend: true);
      addTearDown(chat.dispose);
      await tester.pumpWidget(
        MaterialApp(
          theme: _theme(brightness, glass: glass, eink: eink),
          home: FushiGlassScope(
            child: Scaffold(
              body: Builder(
                builder: (BuildContext context) => VideoPortraitLayout(
                  kind: VideoPortraitLayoutKind.stacked,
                  video: const ColoredBox(color: Colors.black),
                  pane: (EdgeInsets insets) => VideoLiveChatPanel(
                    chat: chat,
                    width: 360,
                    colorScheme: Theme.of(context).colorScheme,
                    safeAreaInsets: EdgeInsets.only(bottom: insets.bottom),
                    onLookup: (_, _, _) {},
                  ),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      return chat;
    }

    testWidgets('keeps the outlined box of e-ink in every state', (
      WidgetTester tester,
    ) async {
      final _Chat chat = await pump(
        tester,
        brightness: Brightness.light,
        eink: true,
      );
      final InputBorder box = Theme.of(
        tester.element(field),
      ).inputDecorationTheme.enabledBorder!;
      void expectBox() {
        // A disabled or failed field has no border of its own here and takes
        // the plain one.
        final InputDecoration decoration = tester
            .widget<InputDecorator>(find.byType(InputDecorator))
            .decoration;
        expect(decoration.enabledBorder, box);
        expect(decoration.disabledBorder, isNull);
        expect(decoration.errorBorder, isNull);
        expect(decoration.border, box);
      }

      expectBox();
      await tester.enterText(field, 'hello');
      await tester.pump();
      await tester.tap(send);
      await tester.pump();
      expect(tester.widget<FushiTextFieldControl>(field).enabled, isFalse);
      expectBox();
      chat.pending!.complete(false);
      await tester.pumpAndSettle();
      expect(find.text(t.video_live_chat_send_failed), findsOneWidget);
      expectBox();
      expect(tester.takeException(), isNull);
    });

    for (final Brightness brightness in Brightness.values) {
      for (final bool glass in <bool>[false, true]) {
        final String look = '${brightness.name} ${glass ? 'Apple' : 'MD3'}';

        testWidgets('is a filled capsule on a narrow phone, $look', (
          WidgetTester tester,
        ) async {
          await pump(tester, brightness: brightness, glass: glass);
          if (glass) {
            final Finder shell = find.descendant(
              of: field,
              matching: find.byType(AnimatedContainer),
            );
            final BoxDecoration box =
                tester
                        .widgetList<AnimatedContainer>(shell)
                        .firstWhere(
                          (AnimatedContainer c) =>
                              c.foregroundDecoration != null,
                        )
                        .decoration!
                    as BoxDecoration;
            expect(box.borderRadius, BorderRadius.circular(18));
            expect(box.border, isNull);
            expect(box.color!.a, greaterThan(0));
            // The capsule of a search field, without its magnifier.
            expect(find.byIcon(CupertinoIcons.search), findsNothing);
          } else {
            final Finder capsuleBox = find.byType(InputDecorator);
            final InputDecorator decorator = tester.widget<InputDecorator>(
              capsuleBox,
            );
            // Centred next to the 48 high send button, like a search field.
            expect(decorator.textAlignVertical, TextAlignVertical.center);
            final Rect box = tester.getRect(capsuleBox);
            final Rect hint = tester.getRect(
              find.text(t.video_live_chat_input_hint),
            );
            expect(
              (hint.center.dy - box.center.dy).abs(),
              lessThanOrEqualTo(1.5),
            );
            final InputDecoration decoration = decorator.decoration;
            expect(decoration.filled, isTrue);
            expect(
              decoration.fillColor,
              _schemeOf(tester).surfaceContainerHigh,
            );
            for (final InputBorder? border in <InputBorder?>[
              decoration.enabledBorder,
              decoration.disabledBorder,
            ]) {
              final OutlineInputBorder capsule = border! as OutlineInputBorder;
              expect(capsule.borderRadius, BorderRadius.circular(999));
              expect(capsule.borderSide, BorderSide.none);
            }
          }
          final Rect bar = tester.getRect(field);
          expect(bar.left, greaterThanOrEqualTo(0));
          expect(bar.right, lessThanOrEqualTo(360));
          expect(bar.height, lessThanOrEqualTo(56));
          expect(find.text(t.video_live_chat_input_hint), findsOneWidget);
          expect(tester.takeException(), isNull);
        });

        testWidgets('sends, waits and says when it failed, $look', (
          WidgetTester tester,
        ) async {
          final _Chat chat = await pump(
            tester,
            brightness: brightness,
            glass: glass,
          );
          expect(canPress(tester), isFalse);
          await tester.enterText(field, '   ');
          await tester.pump();
          expect(canPress(tester), isFalse);
          await tester.enterText(field, 'hello');
          await tester.pump();
          expect(canPress(tester), isTrue);

          await tester.tap(send);
          await tester.pump();
          expect(chat.sent, <String>['hello']);
          expect(tester.widget<FushiTextFieldControl>(field).enabled, isFalse);
          expect(canPress(tester), isFalse);

          chat.pending!.complete(false);
          await tester.pumpAndSettle();
          expect(find.text(t.video_live_chat_send_failed), findsOneWidget);
          expect(chat.draft, 'hello');
          expect(canPress(tester), isTrue);
          expect(
            tester.getRect(find.text(t.video_live_chat_send_failed)).bottom,
            lessThanOrEqualTo(800),
          );
          expect(tester.takeException(), isNull);

          await tester.tap(send);
          await tester.pump();
          chat.pending!.complete(true);
          await tester.pumpAndSettle();
          expect(chat.sent, <String>['hello', 'hello']);
          expect(chat.draft, isEmpty);
          expect(canPress(tester), isFalse);
          expect(find.text(t.video_live_chat_send_failed), findsNothing);
          expect(tester.takeException(), isNull);
        });
      }
    }
  });
}
