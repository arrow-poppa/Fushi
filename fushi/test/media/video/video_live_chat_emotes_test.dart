/// Emotes as pictures in a live chat: the room they take, what shows while they
/// load and when they cannot, and that the words around them are looked up and
/// mined from the message as it was written.
library;

import 'dart:async';

import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fushi/src/media/video/twitch/twitch_chat_emotes.dart';
import 'package:fushi/src/media/video/twitch/twitch_live_chat_controller.dart';
import 'package:fushi/src/media/video/video_live_chat_controller.dart';
import 'package:fushi/src/media/video/video_live_chat_emote.dart';
import 'package:fushi/src/media/video/video_live_chat_emote_store.dart';
import 'package:fushi/src/media/video/video_live_chat_panel.dart';
import 'package:fushi/src/media/video/video_sidebar_gamepad_host.dart';
import 'package:fushi_twitch/fushi_twitch.dart';
import 'package:material_ui/material_ui.dart';

import '../../helpers/fake_live_chat_emotes.dart';

String _url(String name) => 'https://emotes.invalid/$name.webp';

/// One of each service, the overlays from two of them.
final Map<String, ThirdPartyEmote> _thirdParty = ChannelEmotes(
  global: <ThirdPartyEmote>[
    ThirdPartyEmote(
      id: 'cvMask',
      name: 'cvMask',
      url: _url('cvMask'),
      zeroWidth: true,
      provider: 'bttv',
    ),
    ThirdPartyEmote(
      id: 'LUL',
      name: 'LUL',
      url: _url('LUL'),
      width: 28,
      height: 28,
      provider: 'ffz',
    ),
  ],
  channel: <ThirdPartyEmote>[
    ThirdPartyEmote(
      id: 'KEKW',
      name: 'KEKW',
      url: _url('KEKW'),
      width: 64,
      height: 32,
      animated: true,
      provider: '7tv',
    ),
    ThirdPartyEmote(
      id: 'Rain',
      name: 'Rain',
      url: _url('Rain'),
      width: 128,
      height: 32,
      zeroWidth: true,
      provider: '7tv',
    ),
  ],
).byName;

/// `Kappa` is Twitch's own, `KEKW` and `LUL` are not, and `Rain` and `cvMask` are drawn
/// over the emote before them.
const String _text = '見て KEKW 日本語 Kappa Rain cvMask 食べた 👍 LUL end';
const String _drawn = '見て \uFFFC 日本語 \uFFFC 食べた 👍 \uFFFC end';
const List<String> _words = <String>['見て', '日本語', '食べた', '👍', 'end'];

/// What the second picture stands for.
const String _stacked = 'Kappa Rain cvMask';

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

/// The pictures of every emote, so that nothing asks the network.
final class _Pictures {
  _Pictures._(this.server, this.store);

  /// Every emote has one frame, or as many as [frames] says.
  static Future<_Pictures> serve(
    WidgetTester tester, {
    Map<String, int> frames = const <String, int>{},
    Set<String> missing = const <String>{},
  }) async {
    final FakeEmoteServer server = FakeEmoteServer();
    for (final String name in <String>['Kappa', ..._thirdParty.keys]) {
      if (missing.contains(name)) continue;
      server.emotes[_url(name)] = FakeEmote(
        await fakeEmoteFrames(tester, frames[name] ?? 1),
      );
    }
    final LiveChatEmoteStore store = server.store(now: fakeEmoteTime(tester));
    addTearDown(store.didHaveMemoryPressure);
    return _Pictures._(server, store);
  }

  final FakeEmoteServer server;
  final LiveChatEmoteStore store;

  FakeEmoteCodec codec(String name) => server.codecs[_url(name)]!.single;
}

/// What the panel asked for: the position looked up, or the text selected.
typedef _Asked = List<Object>;

Future<_Asked> _pump(
  WidgetTester tester,
  _Chat chat,
  _Pictures pictures, {
  VideoLiveChatHitTester? hitTester,
  VideoSidebarGamepadController? gamepad,
  ({int start, int count})? highlight,
  Widget Function(Widget panel)? wrap,
  bool settle = true,
}) async {
  addTearDown(chat.dispose);
  final _Asked asked = <Object>[];
  await tester.pumpWidget(
    MaterialApp(
      home: Scaffold(
        body: Builder(
          builder: (BuildContext context) {
            final Widget panel = VideoLiveChatPanel(
              chat: chat,
              emoteStore: pictures.store,
              width: 640,
              colorScheme: Theme.of(context).colorScheme,
              hitTester: hitTester,
              gamepadController: gamepad,
              lookupHighlightOf: (LiveChatEntry _) => highlight,
              onLookup: (LiveChatEntry _, int index, Rect _) =>
                  asked.add(index),
              onSelection:
                  (LiveChatEntry message, int start, int end, Rect _) => asked
                      .add(message.text.characters.getRange(start, end).string),
            );
            return wrap?.call(panel) ?? panel;
          },
        ),
      ),
    ),
  );
  if (settle) {
    await tester.pumpAndSettle();
  } else {
    // What moves never settles; the entrance of the lines is over after this.
    await tester.pump();
    await tester.pump(const Duration(seconds: 2));
    await tester.pump();
  }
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

/// What the picture that stands for [text] paints on.
Finder _canvas(String text) =>
    find.descendant(of: _picture(text), matching: find.byType(CustomPaint));

/// Draws this many images: the emote and what is over it, as far as they are there.
Matcher _paintsImages(int count) =>
    paintsExactlyCountTimes(#drawImageRect, count);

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
    expect(liveChatEmoteSize(emote(900, 64), 20), const Size(128, 32));
    expect(liveChatEmoteSize(emote(8, 64), 20), const Size(16, 32));
  });

  testWidgets('words around emotes are looked up, emotes are not', (
    WidgetTester tester,
  ) async {
    final _Pictures pictures = await _Pictures.serve(tester);
    final VideoLiveChatHitTester hits = VideoLiveChatHitTester();
    final _Asked asked = await _pump(
      tester,
      _Chat(<LiveChatEntry>[_entry(TwitchChatEmotes()..byName = _thirdParty)]),
      pictures,
      hitTester: hits,
    );
    expect(_canvas(_stacked), _paintsImages(3));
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
    for (final String emote in <String>['KEKW', _stacked, 'LUL']) {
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
    final _Asked asked = await _pump(
      tester,
      _Chat(<LiveChatEntry>[_entry(TwitchChatEmotes()..byName = _thirdParty)]),
      await _Pictures.serve(tester),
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
    expect(asked, <Object>['日本語 $_stacked 食べた']);
    expect(tester.takeException(), isNull);
  });

  testWidgets('the word being looked up is marked behind the emotes', (
    WidgetTester tester,
  ) async {
    await _pump(
      tester,
      _Chat(<LiveChatEntry>[_entry(TwitchChatEmotes()..byName = _thirdParty)]),
      await _Pictures.serve(tester),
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
        line.globalToLocal(tester.getTopLeft(_picture(_stacked))) &
            tester.getSize(_picture(_stacked)),
      ),
      isFalse,
    );
  });

  testWidgets('a line does not move when its pictures arrive', (
    WidgetTester tester,
  ) async {
    final _Pictures pictures = await _Pictures.serve(tester);
    pictures.server.hold = Completer<void>();
    await _pump(
      tester,
      _Chat(<LiveChatEntry>[_entry(TwitchChatEmotes()..byName = _thirdParty)]),
      pictures,
    );
    final Size before = _paragraph(tester, _drawn).size;
    expect(_canvas('KEKW'), _paintsImages(0));
    expect(_canvas(_stacked), _paintsImages(0));

    pictures.server.hold!.complete();
    await tester.pumpAndSettle();
    expect(_canvas('KEKW'), _paintsImages(1));
    expect(_canvas(_stacked), _paintsImages(3));
    expect(_canvas('LUL'), _paintsImages(1));
    expect(_paragraph(tester, _drawn).size, before);

    // Those that are drawn over another take no room of their own.
    expect(tester.getSize(_picture('KEKW')), const Size(44, 22));
    expect(tester.getSize(_picture(_stacked)), const Size(22, 22));
    // Only what moves is painted apart from its line.
    Finder layers(String text) => find.descendant(
      of: _picture(text),
      matching: find.byType(RepaintBoundary),
    );
    expect(layers('KEKW'), findsOneWidget);
    expect(layers(_stacked), findsNothing);
    final Semantics spoken = tester.widget<Semantics>(
      find
          .descendant(of: _picture(_stacked), matching: find.byType(Semantics))
          .first,
    );
    expect(spoken.properties.label, _stacked);
    expect(spoken.properties.image, isTrue);
  });

  testWidgets('an emote that cannot be loaded is its name again', (
    WidgetTester tester,
  ) async {
    final _Pictures pictures = await _Pictures.serve(
      tester,
      missing: <String>{'KEKW', 'Rain'},
    );
    final TwitchChatEmotes emotes = TwitchChatEmotes()..byName = _thirdParty;
    final _Chat chat = _Chat(<LiveChatEntry>[
      _entry(emotes, id: 'a', text: 'KEKW hi'),
      _entry(emotes),
    ]);
    pictures.server.hold = Completer<void>();
    final _Asked asked = await _pump(tester, chat, pictures);
    expect(_paragraph(tester, '\uFFFC hi').attached, isTrue);

    pictures.server.hold!.complete();
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    // In every message, and only that emote: one that is drawn over another is
    // simply left out.
    final RenderParagraph line = _paragraph(tester, 'KEKW hi');
    expect(
      _paragraph(tester, _drawn.replaceFirst('\uFFFC', 'KEKW')).attached,
      isTrue,
    );
    expect(_canvas(_stacked), _paintsImages(2));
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
    Iterable<String> asks() =>
        pictures.server.reads.where((String url) => url == _url('KEKW'));
    expect(asks(), hasLength(1));

    // A minute later one does, and has it when the service is back.
    pictures.server.emotes[_url('KEKW')] = FakeEmote(
      await fakeEmoteFrames(tester, 1),
    );
    await tester.pump(LiveChatEmoteStore.retryAfter);
    chat.messages.add(_entry(emotes, id: 'd', text: 'now KEKW'));
    chat.changed();
    await tester.pumpAndSettle();
    expect(_paragraph(tester, 'now \uFFFC').attached, isTrue);
    expect(_canvas('KEKW'), _paintsImages(1));
    expect(asks(), hasLength(2));
  });

  testWidgets('emotes that become known show in the messages already there', (
    WidgetTester tester,
  ) async {
    final TwitchChatEmotes emotes = TwitchChatEmotes();
    final _Chat chat = _Chat(<LiveChatEntry>[_entry(emotes)]);
    await _pump(tester, chat, await _Pictures.serve(tester));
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
    final _Pictures pictures = await _Pictures.serve(tester);
    final TwitchChatEmotes emotes = TwitchChatEmotes()..byName = _thirdParty;
    final _Chat chat = _Chat(<LiveChatEntry>[
      _entry(emotes, id: 'old', text: 'hi KEKW'),
      _entry(emotes, id: 'second', text: 'LUL'),
    ]);
    await _pump(tester, chat, pictures);
    Finder row(String id) => find.byKey(ValueKey<String>(id));
    final State before = tester.state(row('old'));
    final State picture = tester.state(_picture('KEKW'));
    final Widget widget = tester.widget(_picture('KEKW'));
    final RenderParagraph line = _paragraph(tester, 'hi \uFFFC');
    final double at = tester.getTopLeft(row('old')).dy;
    final int reads = pictures.server.reads.length;

    // One message, then a batch of them.
    for (final int batch in <int>[1, 3]) {
      for (int i = 0; i < batch; i++) {
        chat.messages.add(_entry(emotes, id: 'new $batch $i', text: 'LUL'));
      }
      chat.changed();
      await tester.pumpAndSettle();
      expect(tester.state(row('old')), same(before));
      expect(tester.state(_picture('KEKW')), same(picture));
      expect(tester.widget(_picture('KEKW')), same(widget));
      expect(_paragraph(tester, 'hi \uFFFC'), same(line));
    }
    expect(tester.getTopLeft(row('old')).dy, lessThan(at));
    expect(
      tester.getTopLeft(row('new 1 0')).dy,
      greaterThan(tester.getTopLeft(row('second')).dy),
    );
    expect(_picture('LUL'), findsNWidgets(5));
    expect(pictures.server.reads, hasLength(reads));

    // The same when moderation takes one away in between.
    chat.messages.removeWhere((LiveChatEntry m) => m.id == 'second');
    chat.changed();
    await tester.pumpAndSettle();
    expect(row('second'), findsNothing);
    expect(tester.state(row('old')), same(before));
    expect(tester.state(_picture('KEKW')), same(picture));
    expect(tester.takeException(), isNull);
  });

  testWidgets('a moving emote paints itself again and nothing else', (
    WidgetTester tester,
  ) async {
    final _Pictures pictures = await _Pictures.serve(
      tester,
      frames: <String, int>{'KEKW': 4},
    );
    final TwitchChatEmotes emotes = TwitchChatEmotes()..byName = _thirdParty;
    final _Chat chat = _Chat(<LiveChatEntry>[
      _entry(emotes),
      _entry(emotes, id: 'b', text: List<String>.filled(9, 'KEKW').join(' ')),
    ]);
    await _pump(tester, chat, pictures, settle: false);
    expect(_picture('KEKW'), findsNWidgets(10));
    // One download, one codec and each frame once, for all ten.
    expect(
      pictures.server.reads.where((String url) => url == _url('KEKW')),
      hasLength(1),
    );
    final FakeEmoteCodec codec = pictures.codec('KEKW');
    final int decoded = codec.decoded;
    final int ticks = pictures.store.clock.ticks;
    expect(decoded, ticks + 1);

    final List<Widget> built = <Widget>[];
    final List<RenderObject> painted = <RenderObject>[];
    debugOnRebuildDirtyWidget = (Element element, bool _) =>
        built.add(element.widget);
    debugOnProfilePaint = painted.add;
    try {
      while (codec.decoded < decoded + 5) {
        await tester.pump(LiveChatEmoteClock.step);
      }
    } finally {
      debugOnRebuildDirtyWidget = null;
      debugOnProfilePaint = null;
    }
    expect(built, isEmpty);
    // A line that is laid out again is painted again, so none was.
    expect(painted, hasLength(10 * 5));
    expect(painted, everyElement(isA<RenderCustomPaint>()));

    // The clock belongs to what is on screen.
    expect(pictures.store.clock.running, isTrue);
    await tester.pumpWidget(const SizedBox.shrink());
    expect(pictures.store.clock.running, isFalse);
    expect(codec.disposed, isTrue);
  });

  for (final (String name, Widget Function(bool still, Widget panel) wrap)
      in <(String, Widget Function(bool, Widget))>[
        (
          'animations are turned off',
          (bool still, Widget panel) => Builder(
            builder: (BuildContext context) => MediaQuery(
              data: MediaQuery.of(context).copyWith(disableAnimations: still),
              child: panel,
            ),
          ),
        ),
        (
          'the page is covered',
          (bool still, Widget panel) =>
              TickerMode(enabled: !still, child: panel),
        ),
      ]) {
    testWidgets('emotes stand still while $name', (WidgetTester tester) async {
      final _Pictures pictures = await _Pictures.serve(
        tester,
        frames: <String, int>{'KEKW': 4},
      );
      final ValueNotifier<bool> still = ValueNotifier<bool>(true);
      addTearDown(still.dispose);
      final TwitchChatEmotes emotes = TwitchChatEmotes()..byName = _thirdParty;
      await _pump(
        tester,
        _Chat(<LiveChatEntry>[_entry(emotes)]),
        pictures,
        settle: false,
        wrap: (Widget panel) => ValueListenableBuilder<bool>(
          valueListenable: still,
          builder: (BuildContext _, bool value, Widget? _) =>
              wrap(value, panel),
        ),
      );
      final FakeEmoteCodec codec = pictures.codec('KEKW');
      expect(_canvas('KEKW'), _paintsImages(1));
      expect(pictures.store.clock.running, isFalse);
      expect(pictures.store.clock.ticks, 0);
      expect(codec.decoded, 1);

      still.value = false;
      await tester.pump();
      expect(pictures.store.clock.running, isTrue);
      await tester.pump(const Duration(seconds: 1));
      final int decoded = codec.decoded;
      expect(decoded, greaterThan(5));

      still.value = true;
      await tester.pump();
      expect(pictures.store.clock.running, isFalse);
      await tester.pump(const Duration(seconds: 1));
      expect(codec.decoded, decoded);
    });
  }

  testWidgets('the gamepad looks up the first word and not an emote', (
    WidgetTester tester,
  ) async {
    final TwitchChatEmotes emotes = TwitchChatEmotes()..byName = _thirdParty;
    final VideoSidebarGamepadController gamepad =
        VideoSidebarGamepadController();
    addTearDown(gamepad.dispose);
    final _Chat chat = _Chat(<LiveChatEntry>[
      _entry(emotes, id: 'a', text: 'KEKW Rain  Kappa 日本語'),
    ]);
    final _Asked asked = await _pump(
      tester,
      chat,
      await _Pictures.serve(tester),
      gamepad: gamepad,
    );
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
