/// Emotes as pictures in a live chat: the room they take, what shows while they
/// load and when they cannot, and that the words around them are looked up and
/// mined from the message as it was written.
library;

import 'dart:async';
import 'dart:ui' as ui;

import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fushi/src/media/video/twitch/twitch_chat_emotes.dart';
import 'package:fushi/src/media/video/twitch/twitch_live_chat_controller.dart';
import 'package:fushi/src/media/video/video_live_chat_controller.dart';
import 'package:fushi/src/media/video/video_live_chat_emote.dart';
import 'package:fushi/src/media/video/video_live_chat_panel.dart';
import 'package:fushi/src/media/video/video_sidebar_gamepad_host.dart';
import 'package:fushi/src/utils/net/app_http_image.dart';
import 'package:fushi_twitch/fushi_twitch.dart';
import 'package:material_ui/material_ui.dart';

String _url(String name) => 'https://emotes.invalid/$name.webp';

final Map<String, ThirdPartyEmote> _thirdParty = <String, ThirdPartyEmote>{
  'KEKW': ThirdPartyEmote(
    id: 'KEKW',
    name: 'KEKW',
    url: _url('KEKW'),
    width: 64,
    height: 32,
    animated: true,
  ),
  'Rain': ThirdPartyEmote(
    id: 'Rain',
    name: 'Rain',
    url: _url('Rain'),
    width: 128,
    height: 32,
    zeroWidth: true,
  ),
};

/// `Kappa` is Twitch's own, `KEKW` is not, and `Rain` is drawn over the emote before.
const String _text = '見て KEKW 日本語 Kappa Rain 食べた 👍 end';
const String _drawn = '見て \uFFFC 日本語 \uFFFC 食べた 👍 end';
const List<String> _words = <String>['見て', '日本語', '食べた', '👍', 'end'];

int _graphemeOf(String word) =>
    _text.substring(0, _text.indexOf(word)).characters.length;

TwitchChatEntry _entry(
  TwitchChatEmotes emotes, {
  String id = 'm',
  String text = _text,
}) => TwitchChatEntry(
  NormalizedChatMessage.fromJson(<String, dynamic>{
    'id': id,
    'text': text,
    'displayName': 'mika',
    'fragments': <Map<String, String>>[
      for (final (int i, String part) in text.split('Kappa').indexed) ...[
        if (i > 0)
          <String, String>{
            'type': 'emote',
            'id': '25',
            'name': 'Kappa',
            'url': _url('Kappa'),
          },
        <String, String>{'type': 'text', 'text': part},
      ],
    ],
  }),
  0,
  emotes: emotes,
);

final class _Chat extends VideoLiveChatController {
  _Chat(this.messages);

  @override
  final List<LiveChatEntry> messages;
  @override
  final ValueNotifier<int?> position = ValueNotifier<int?>(0);
  @override
  bool get realtime => true;
  @override
  String get videoId => 'twitch:live:emotes';
  @override
  LiveChatStatus get status => LiveChatStatus.ready;
  @override
  bool get probeFailed => false;
  @override
  int get positionMs => 0;

  /// What every batch of messages does.
  void changed() => notifyListeners();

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

/// Answers for the pictures, so that nothing asks the network.
final class _Pictures {
  _Pictures() {
    for (final String name in <String>['KEKW', 'Kappa', 'Rain']) {
      final Completer<ImageInfo> answer = _answers[name] =
          Completer<ImageInfo>();
      imageCache.putIfAbsent(
        AppHttpImage(_url(name)),
        () => OneFrameImageStreamCompleter(answer.future),
      );
    }
    addTearDown(() {
      imageCache
        ..clear()
        ..clearLiveImages();
    });
  }

  final Map<String, Completer<ImageInfo>> _answers =
      <String, Completer<ImageInfo>>{};

  void fail(String name) => _answers[name]!.completeError(StateError('gone'));

  Future<void> arrive(WidgetTester tester) async {
    for (final Completer<ImageInfo> answer in _answers.values) {
      if (answer.isCompleted) continue;
      final ui.Image? image = await tester.runAsync<ui.Image>(
        () => createTestImage(width: 64, height: 32, cache: false),
      );
      answer.complete(ImageInfo(image: image!));
    }
    await tester.pumpAndSettle();
  }
}

/// What the panel asked for: the position looked up, or the text selected.
typedef _Asked = List<Object>;

Future<_Asked> _pump(
  WidgetTester tester,
  _Chat chat, {
  VideoLiveChatHitTester? hitTester,
  VideoSidebarGamepadController? gamepad,
  ({int start, int count})? highlight,
}) async {
  addTearDown(chat.dispose);
  final _Asked asked = <Object>[];
  await tester.pumpWidget(
    MaterialApp(
      home: Scaffold(
        body: Builder(
          builder: (BuildContext context) => VideoLiveChatPanel(
            chat: chat,
            width: 640,
            colorScheme: Theme.of(context).colorScheme,
            hitTester: hitTester,
            gamepadController: gamepad,
            lookupHighlightOf: (LiveChatEntry _) => highlight,
            onLookup: (LiveChatEntry _, int index, Rect _) => asked.add(index),
            onSelection: (LiveChatEntry message, int start, int end, Rect _) =>
                asked.add(message.text.characters.getRange(start, end).string),
          ),
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
  return asked;
}

/// The paragraph that shows [line]; a picture is `\uFFFC` in it.
RenderParagraph _paragraph(WidgetTester tester, String line) =>
    tester.renderObject<RenderParagraph>(
      find.byWidgetPredicate(
        (Widget w) => w is RichText && w.text.toPlainText() == 'mika: $line',
      ),
    );

/// The picture that stands for [text].
Finder _picture(String text) => find.byWidgetPredicate(
  (Widget w) => w is LiveChatEmotePicture && w.label == text,
);

/// The middle of the first and the last character of [word] on the screen.
({Offset first, Offset last}) _ends(RenderParagraph line, String word) {
  final int start = 'mika: '.length + _drawn.indexOf(word);
  final int end = start + word.length;
  Offset center(int from, int to) => line.localToGlobal(
    line
        .getBoxesForSelection(TextSelection(baseOffset: from, extentOffset: to))
        .first
        .toRect()
        .center,
  );
  return (
    first: center(start, start + word.characters.first.length),
    last: center(end - word.characters.last.length, end),
  );
}

void main() {
  test('the room of an emote follows its shape, within limits', () {
    LiveChatEmote emote(int? width, int? height) =>
        LiveChatEmote(name: 'a', url: _url('a'), width: width, height: height);
    // Twitch does not say the size of its own.
    expect(liveChatEmoteSize(emote(null, null), 14), const Size(22, 22));
    expect(liveChatEmoteSize(emote(64, null), 14), const Size(22, 22));
    expect(liveChatEmoteSize(emote(0, 0), 14), const Size(22, 22));
    expect(liveChatEmoteSize(emote(64, 64), 14), const Size(22, 22));
    expect(liveChatEmoteSize(emote(96, 64), 20), const Size(48, 32));
    expect(liveChatEmoteSize(emote(900, 64), 20), const Size(112, 32));
    expect(liveChatEmoteSize(emote(8, 64), 20), const Size(16, 32));
  });

  testWidgets('words around emotes are looked up, emotes are not', (
    WidgetTester tester,
  ) async {
    final _Pictures pictures = _Pictures();
    final VideoLiveChatHitTester hits = VideoLiveChatHitTester();
    final _Asked asked = await _pump(
      tester,
      _Chat(<LiveChatEntry>[_entry(TwitchChatEmotes()..byName = _thirdParty)]),
      hitTester: hits,
    );
    await pictures.arrive(tester);
    final RenderParagraph line = _paragraph(tester, _drawn);
    for (final String word in _words) {
      final Offset point = _ends(line, word).first;
      asked.clear();
      await tester.tapAt(point);
      await tester.pumpAndSettle();
      expect(asked, <Object>[_graphemeOf(word)], reason: word);
      final LiveChatHit hit = hits.hitTest(point, exactOnly: true)!;
      expect(hit.graphemeIndex, _graphemeOf(word), reason: word);
      expect(hit.message.text, _text);
    }
    asked.clear();
    for (final String emote in <String>['KEKW', 'Kappa Rain']) {
      final Offset point = tester.getCenter(_picture(emote));
      await tester.tapAt(point);
      await tester.pumpAndSettle();
      expect(asked, isEmpty, reason: emote);
      expect(hits.hitTest(point), isNull, reason: emote);
      expect(hits.hitTest(point, exactOnly: true), isNull, reason: emote);
    }
    expect(tester.takeException(), isNull);
  });

  testWidgets('a selection over emotes has their names', (
    WidgetTester tester,
  ) async {
    _Pictures();
    final _Asked asked = await _pump(
      tester,
      _Chat(<LiveChatEntry>[_entry(TwitchChatEmotes()..byName = _thirdParty)]),
    );
    final RenderParagraph line = _paragraph(tester, _drawn);
    final TestGesture drag = await tester.startGesture(
      _ends(line, '日本語').first,
    );
    await tester.pump(const Duration(milliseconds: 650));
    await drag.moveTo(_ends(line, '食べた').last);
    await tester.pump();
    expect(
      find.byKey(
        const ValueKey<String>('subtitle-transcript-lookup-highlight'),
      ),
      findsOneWidget,
    );
    await drag.up();
    await tester.pumpAndSettle();
    expect(asked, <Object>['日本語 Kappa Rain 食べた']);
    expect(tester.takeException(), isNull);
  });

  testWidgets('the word being looked up is marked behind the emotes', (
    WidgetTester tester,
  ) async {
    _Pictures();
    await _pump(
      tester,
      _Chat(<LiveChatEntry>[_entry(TwitchChatEmotes()..byName = _thirdParty)]),
      highlight: (start: _graphemeOf('食べた'), count: 3),
    );
    final RenderParagraph line = _paragraph(tester, _drawn);
    final List<RRect> bands = <RRect>[];
    expect(
      find.byKey(
        const ValueKey<String>('subtitle-transcript-lookup-highlight'),
      ),
      paints..everything((Symbol method, List<dynamic> arguments) {
        if (method == #drawRRect) bands.add(arguments.first as RRect);
        return true;
      }),
    );
    final ({Offset first, Offset last}) word = _ends(line, '食べた');
    final RRect band = bands.single;
    expect(band.outerRect.contains(line.globalToLocal(word.first)), isTrue);
    expect(band.outerRect.contains(line.globalToLocal(word.last)), isTrue);
    expect(
      band.outerRect.overlaps(
        line.globalToLocal(tester.getTopLeft(_picture('Kappa Rain'))) &
            tester.getSize(_picture('Kappa Rain')),
      ),
      isFalse,
    );
  });

  testWidgets('a line does not move when its pictures arrive', (
    WidgetTester tester,
  ) async {
    final _Pictures pictures = _Pictures();
    await _pump(
      tester,
      _Chat(<LiveChatEntry>[_entry(TwitchChatEmotes()..byName = _thirdParty)]),
    );
    Iterable<ui.Image?> images() => tester
        .widgetList<RawImage>(find.byType(RawImage))
        .map((RawImage raw) => raw.image);
    final Size before = _paragraph(tester, _drawn).size;
    expect(images(), <Object?>[null, null, null]);

    await pictures.arrive(tester);
    expect(images(), everyElement(isNotNull));
    expect(images(), hasLength(3));
    expect(_paragraph(tester, _drawn).size, before);

    // The one that is drawn over another takes no room of its own.
    expect(tester.getSize(_picture('KEKW')), const Size(44, 22));
    expect(tester.getSize(_picture('Kappa Rain')), const Size(22, 22));
    // Only what moves is painted apart from its line.
    Finder layers(String text) => find.descendant(
      of: _picture(text),
      matching: find.byType(RepaintBoundary),
    );
    expect(layers('KEKW'), findsOneWidget);
    expect(layers('Kappa Rain'), findsNothing);
    final Semantics spoken = tester.widget<Semantics>(
      find
          .descendant(
            of: _picture('Kappa Rain'),
            matching: find.byType(Semantics),
          )
          .first,
    );
    expect(spoken.properties.label, 'Kappa Rain');
    expect(spoken.properties.image, isTrue);
  });

  testWidgets('an emote that cannot be loaded is its name again', (
    WidgetTester tester,
  ) async {
    final _Pictures pictures = _Pictures();
    final TwitchChatEmotes emotes = TwitchChatEmotes()..byName = _thirdParty;
    final _Chat chat = _Chat(<LiveChatEntry>[
      _entry(emotes, id: 'a', text: 'KEKW hi'),
      _entry(emotes),
    ]);
    final _Asked asked = await _pump(tester, chat);
    expect(_paragraph(tester, '\uFFFC hi').attached, isTrue);

    pictures
      ..fail('KEKW')
      ..fail('Rain');
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    // In every message, and only that emote: one that is drawn over another is
    // simply left out.
    final RenderParagraph line = _paragraph(tester, 'KEKW hi');
    expect(
      _paragraph(tester, _drawn.replaceFirst('\uFFFC', 'KEKW')).attached,
      isTrue,
    );
    expect(_picture('Kappa Rain'), findsOneWidget);
    TextStyle? style;
    line.text.visitChildren((InlineSpan span) {
      if (span is TextSpan && span.text == 'KEKW') style = span.style;
      return style == null;
    });
    expect(
      style?.color,
      tester
          .widget<VideoLiveChatPanel>(find.byType(VideoLiveChatPanel))
          .colorScheme
          .primary,
    );
    const int at = 'mika: '.length;
    await tester.tapAt(
      line.localToGlobal(
        line
            .getBoxesForSelection(
              TextSelection(baseOffset: at, extentOffset: at + 1),
            )
            .single
            .toRect()
            .center,
      ),
    );
    await tester.pumpAndSettle();
    expect(asked, <Object>[0]);

    // The next message does not ask for it again right away.
    chat.messages.add(_entry(emotes, id: 'c', text: 'more KEKW'));
    chat.changed();
    await tester.pumpAndSettle();
    expect(_paragraph(tester, 'more KEKW').attached, isTrue);
  });

  testWidgets('emotes that become known show in the messages already there', (
    WidgetTester tester,
  ) async {
    _Pictures();
    final TwitchChatEmotes emotes = TwitchChatEmotes();
    final _Chat chat = _Chat(<LiveChatEntry>[_entry(emotes)]);
    await _pump(tester, chat);
    expect(
      _paragraph(tester, _text.replaceFirst('Kappa', '\uFFFC')).attached,
      isTrue,
    );
    emotes.byName = _thirdParty;
    chat.changed();
    await tester.pumpAndSettle();
    expect(_paragraph(tester, _drawn).attached, isTrue);
  });

  testWidgets('a new message leaves the lines that are there alone', (
    WidgetTester tester,
  ) async {
    _Pictures();
    final TwitchChatEmotes emotes = TwitchChatEmotes()..byName = _thirdParty;
    final _Chat chat = _Chat(<LiveChatEntry>[_entry(emotes)]);
    await _pump(tester, chat);
    final Widget before = tester.widget(_picture('KEKW'));
    chat.messages.add(_entry(emotes, id: 'b', text: 'hi'));
    chat.changed();
    await tester.pumpAndSettle();
    expect(_paragraph(tester, 'hi').attached, isTrue);
    expect(tester.widget(_picture('KEKW')), same(before));
  });

  testWidgets('the gamepad looks up the first word and not an emote', (
    WidgetTester tester,
  ) async {
    _Pictures();
    final TwitchChatEmotes emotes = TwitchChatEmotes()..byName = _thirdParty;
    final VideoSidebarGamepadController gamepad =
        VideoSidebarGamepadController();
    addTearDown(gamepad.dispose);
    final _Chat chat = _Chat(<LiveChatEntry>[
      _entry(emotes, id: 'a', text: 'KEKW Rain  Kappa 日本語'),
    ]);
    final _Asked asked = await _pump(tester, chat, gamepad: gamepad);
    expect(gamepad.openSelectionAction(), isTrue);
    expect(asked, <Object>['KEKW Rain  Kappa '.length]);

    chat.messages.add(_entry(emotes, id: 'b', text: 'KEKW Kappa'));
    chat.changed();
    await tester.pumpAndSettle();
    asked.clear();
    expect(gamepad.openSelectionAction(), isFalse);
    expect(asked, isEmpty);
    await tester.pumpAndSettle();
  });
}
