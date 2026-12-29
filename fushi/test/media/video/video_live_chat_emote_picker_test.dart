/// The emote picker under a live chat's composer: what a tap writes, how it takes
/// turns with the keyboard, and that its pictures are the ones of the chat.
library;

import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:fushi/i18n/strings.g.dart';
import 'package:fushi/src/media/video/twitch/twitch_chat_emotes.dart';
import 'package:fushi/src/media/video/twitch/twitch_live_chat_controller.dart';
import 'package:fushi/src/media/video/video_live_chat_controller.dart';
import 'package:fushi/src/media/video/video_live_chat_emote.dart';
import 'package:fushi/src/media/video/video_live_chat_emote_picker.dart';
import 'package:fushi/src/media/video/video_live_chat_emote_store.dart';
import 'package:fushi/src/media/video/video_live_chat_panel.dart';
import 'package:fushi/src/utils/components/glass/fushi_glass_buttons.dart';
import 'package:fushi/src/utils/components/glass/fushi_glass_feedback.dart';
import 'package:fushi/src/utils/components/glass/fushi_glass_inputs.dart';
import 'package:fushi_twitch/fushi_twitch.dart';
import 'package:material_ui/material_ui.dart';

import '../../helpers/fake_live_chat_emotes.dart';

String _url(String name) => 'https://emotes.invalid/$name.webp';

LiveChatEmoteSection _section(String title, List<String> names) =>
    LiveChatEmoteSection(
      title: title,
      emotes: <LiveChatEmote>[
        for (final String name in names)
          LiveChatEmote(name: name, url: _url(name)),
      ],
    );

final List<LiveChatEmoteGroup> _groups = <LiveChatEmoteGroup>[
  LiveChatEmoteGroup(
    name: 'Twitch',
    sections: <LiveChatEmoteSection>[
      _section('Mine', <String>['PogYou']),
      _section('Everyone', <String>['Kappa', 'LUL']),
    ],
  ),
  LiveChatEmoteGroup(
    name: '7TV',
    sections: <LiveChatEmoteSection>[
      _section('Here', <String>['KEKW', 'catJAM']),
    ],
  ),
];

final class _Chat extends VideoLiveChatController {
  _Chat({
    this.emotePicker,
    this.canSend = true,
    this.messages = const <LiveChatEntry>[],
  });

  @override
  final LiveChatEmotePickerSource? emotePicker;
  @override
  final bool canSend;
  @override
  final List<LiveChatEntry> messages;
  @override
  final ValueNotifier<int?> position = ValueNotifier<int?>(0);
  @override
  bool get realtime => true;
  @override
  String get videoId => 'twitch:live:picker';
  @override
  LiveChatStatus get status => LiveChatStatus.ready;
  @override
  bool get probeFailed => false;
  @override
  int get positionMs => 0;

  /// What every batch of messages does.
  void changed() => notifyListeners();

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

Finder _key(String key) => find.byKey(ValueKey<String>(key));

final Finder _toggle = _key('video-live-chat-emote-toggle');
final Finder _picker = find.byType(LiveChatEmotePicker);
final Finder _search = _key('video-live-chat-emote-search');
final Finder _composer = find.ancestor(
  of: _toggle,
  matching: find.byType(FushiTextFieldControl),
);

Finder _tile(String name) => _key('video-live-chat-emote-$name');

EditableText _editor(WidgetTester tester, Finder field) => tester.widget(
  find.descendant(of: field, matching: find.byType(EditableText)),
);

/// The names of the emotes there are tiles for, in order.
List<String> _tiles(WidgetTester tester) => <String>[
  for (final FushiTooltip tile in tester.widgetList<FushiTooltip>(
    find.descendant(of: _picker, matching: find.byType(FushiTooltip)),
  ))
    if (tile.key case ValueKey<String>(
      :final String value,
    ) when value == 'video-live-chat-emote-${tile.message}')
      tile.message!,
];

/// Pictures for [names]; the other emotes cannot be loaded.
Future<(FakeEmoteServer, LiveChatEmoteStore)> _pictures(
  WidgetTester tester,
  Iterable<String> names, {
  int frames = 1,
}) async {
  final FakeEmoteServer server = FakeEmoteServer();
  for (final String name in names) {
    server.emotes[_url(name)] = FakeEmote(
      await fakeEmoteFrames(tester, frames),
    );
  }
  final LiveChatEmoteStore store = server.store(now: fakeEmoteTime(tester));
  addTearDown(store.didHaveMemoryPressure);
  return (server, store);
}

Future<void> _pump(
  WidgetTester tester,
  _Chat chat,
  LiveChatEmoteStore store,
) async {
  tester.view.physicalSize = const Size(360, 800);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  addTearDown(chat.dispose);
  await tester.pumpWidget(
    MaterialApp(
      home: Scaffold(
        body: Builder(
          builder: (BuildContext context) => VideoLiveChatPanel(
            chat: chat,
            emoteStore: store,
            width: 360,
            colorScheme: Theme.of(context).colorScheme,
            onLookup: (_, _, _) {},
          ),
        ),
      ),
    ),
  );
  await _settle(tester);
}

/// Lets everything arrive that only takes time. What moves on its own never settles.
Future<void> _settle(WidgetTester tester) async {
  await tester.pump();
  await tester.pump(const Duration(seconds: 1));
  await tester.pump(const Duration(seconds: 1));
}

Future<void> _tap(WidgetTester tester, Finder what) async {
  await tester.tap(what);
  await _settle(tester);
}

void main() {
  group('an emote is written', () {
    void check(
      String text,
      TextSelection selection,
      String expected,
      int cursor,
    ) {
      final TextEditingValue written = insertLiveChatEmote(
        TextEditingValue(
          text: text,
          selection: selection,
          composing: TextRange(start: 0, end: text.length),
        ),
        'Kappa',
      );
      expect(written.text, expected);
      expect(written.selection, TextSelection.collapsed(offset: cursor));
      expect(written.composing, TextRange.empty);
    }

    TextSelection at(int offset) => TextSelection.collapsed(offset: offset);

    test('at the end when there is no cursor', () {
      check('', at(-1), 'Kappa ', 6);
      check('hi', at(-1), 'hi Kappa ', 9);
      check('hi ', at(-1), 'hi Kappa ', 9);
      check('hi　', at(-1), 'hi　Kappa ', 9);
      // The text became shorter and its selection did not follow.
      check('hi', at(5), 'hi Kappa ', 9);
    });

    test('at the cursor, one space from the words around it', () {
      check('', at(0), 'Kappa ', 6);
      check('hi', at(0), 'Kappa hi', 6);
      check('hithere', at(2), 'hi Kappa there', 9);
      check('hi there', at(2), 'hi Kappa there', 9);
      check('hi there', at(3), 'hi Kappa there', 9);
    });

    test('in place of what is selected, either way round', () {
      for (final (int from, int to) in <(int, int)>[(4, 5), (5, 4)]) {
        final TextSelection one = TextSelection(
          baseOffset: from,
          extentOffset: to,
        );
        check('say X now', one, 'say Kappa now', 10);
      }
      const TextSelection all = TextSelection(baseOffset: 0, extentOffset: 9);
      check('all of it', all, 'Kappa ', 6);
    });

    test('after the one before', () {
      TextEditingValue value = TextEditingValue.empty;
      for (final String name in <String>['Kappa', 'LUL', 'Kappa']) {
        value = insertLiveChatEmote(value, name);
      }
      expect(value.text, 'Kappa LUL Kappa ');
      expect(value.selection.baseOffset, value.text.length);
    });
  });

  testWidgets('a chat that cannot pick has no button', (
    WidgetTester tester,
  ) async {
    final LiveChatEmoteStore store = (await _pictures(
      tester,
      const <String>[],
    )).$2;
    await _pump(tester, _Chat(), store);
    expect(find.byType(FushiTextFieldControl), findsOneWidget);
    expect(_toggle, findsNothing);
    await _pump(
      tester,
      _Chat(emotePicker: FakeEmotePicker(_groups), canSend: false),
      store,
    );
    expect(find.byType(FushiTextFieldControl), findsNothing);
    expect(_toggle, findsNothing);
  });

  testWidgets('the picker and the keyboard take turns', (
    WidgetTester tester,
  ) async {
    final FakeEmotePicker source = FakeEmotePicker(_groups);
    final LiveChatEmoteStore store = (await _pictures(
      tester,
      const <String>[],
    )).$2;
    await _pump(tester, _Chat(emotePicker: source), store);
    bool typing() => _editor(tester, _composer).focusNode.hasFocus;
    String hint() => tester.widget<FushiIconButtonControl>(_toggle).tooltip!;

    await _tap(tester, _composer);
    expect(typing(), isTrue);
    expect(_picker, findsNothing);
    expect(source.opened, 0, reason: 'nothing is loaded before it is open');
    expect(hint(), 'Emotes');
    expect(find.byType(LiveChatEmoteIcon), findsOneWidget);

    await _tap(tester, _toggle);
    expect(typing(), isFalse);
    expect(source.opened, 1);
    expect(hint(), 'Keyboard');
    expect(find.byType(LiveChatEmoteIcon), findsNothing);
    expect(
      tester.getRect(_picker).top,
      greaterThanOrEqualTo(tester.getRect(_composer).bottom),
    );
    expect(tester.getRect(_picker).bottom, 800);
    expect(tester.getSize(_picker).height, greaterThan(300));

    // Typing is what closes it, by the field as well as by the button.
    await _tap(tester, _composer);
    expect(typing(), isTrue);
    expect(_picker, findsNothing);
    await _tap(tester, _toggle);
    expect(_picker, findsOneWidget);
    await _tap(tester, _toggle);
    expect(_picker, findsNothing);
    expect(typing(), isTrue);
    expect(tester.takeException(), isNull);
  });

  testWidgets('shows one service at a time and searches all of them', (
    WidgetTester tester,
  ) async {
    final LiveChatEmoteStore store = (await _pictures(
      tester,
      const <String>[],
    )).$2;
    await _pump(tester, _Chat(emotePicker: FakeEmotePicker(_groups)), store);
    await _tap(tester, _toggle);
    expect(_tiles(tester), <String>['PogYou', 'Kappa', 'LUL']);
    expect(find.text('Mine'), findsOneWidget);
    expect(find.text('Everyone'), findsOneWidget);

    await _tap(tester, _key('video-live-chat-emotes-7TV'));
    expect(_tiles(tester), <String>['KEKW', 'catJAM']);
    expect(find.text('Mine'), findsNothing);

    final double before = tester.getSize(_picker).height;
    await tester.enterText(_search, ' kA');
    await _settle(tester);
    expect(_tiles(tester), <String>['Kappa']);
    await tester.enterText(_search, 'k');
    await _settle(tester);
    expect(_tiles(tester), <String>['Kappa', 'KEKW']);
    // The services are titles now, not something to choose.
    expect(_key('video-live-chat-emotes-7TV'), findsNothing);
    expect(find.text('7TV'), findsOneWidget);
    // The keyboard is open for it, so the list gives up its room.
    expect(tester.getSize(_picker).height, greaterThan(before));

    await tester.enterText(_search, 'nothing');
    await _settle(tester);
    expect(_tiles(tester), isEmpty);
    expect(find.text('None found'), findsOneWidget);
    await _tap(tester, _key('video-live-chat-emote-search-clear'));
    expect(_tiles(tester), <String>['KEKW', 'catJAM']);
    expect(tester.takeException(), isNull);
  });

  testWidgets('a name is there once for each service', (
    WidgetTester tester,
  ) async {
    LiveChatEmote face(String picture) =>
        LiveChatEmote(name: ':)', url: _url(picture));
    final LiveChatEmote hi = LiveChatEmote(name: 'Hi', url: _url('hi'));
    final LiveChatEmoteStore store = (await _pictures(tester, <String>[
      'robot',
      'monkey',
      'plain',
      '7tv',
      'hi',
    ])).$2;
    final _Chat chat = _Chat(
      emotePicker: FakeEmotePicker(<LiveChatEmoteGroup>[
        LiveChatEmoteGroup(
          name: 'Twitch',
          sections: <LiveChatEmoteSection>[
            LiveChatEmoteSection(
              title: 'Mine',
              emotes: <LiveChatEmote>[face('robot'), hi, face('monkey')],
            ),
            LiveChatEmoteSection(
              title: 'Everyone',
              emotes: <LiveChatEmote>[face('plain')],
            ),
          ],
        ),
        LiveChatEmoteGroup(
          name: '7TV',
          sections: <LiveChatEmoteSection>[
            LiveChatEmoteSection(
              title: 'Here',
              emotes: <LiveChatEmote>[face('7tv')],
            ),
          ],
        ),
      ]),
    );
    await _pump(tester, chat, store);
    await _tap(tester, _toggle);
    List<String> pictures() => <String>[
      for (final LiveChatEmotePicture picture
          in tester.widgetList<LiveChatEmotePicture>(
            find.descendant(
              of: _picker,
              matching: find.byType(LiveChatEmotePicture),
            ),
          ))
        picture.emote.url,
    ];
    // Twice in one section is once, the first of them. Another section has its own.
    expect(_tiles(tester), <String>[':)', 'Hi', ':)']);
    expect(pictures(), <String>[_url('robot'), _url('hi'), _url('plain')]);

    // A search puts the sections of a service together, but not the services.
    await tester.enterText(_search, ':');
    await _settle(tester);
    expect(find.text('Twitch'), findsOneWidget);
    expect(find.text('7TV'), findsOneWidget);
    expect(_tiles(tester), <String>[':)', ':)']);
    expect(pictures(), <String>[_url('robot'), _url('7tv')]);
    await _tap(tester, _tile(':)').first);
    await _tap(tester, _tile(':)').last);
    expect(chat.draft, ':) :) ');
    expect(tester.takeException(), isNull);
  });

  testWidgets('a tap writes the name, and what is written can be sent', (
    WidgetTester tester,
  ) async {
    final LiveChatEmoteStore store = (await _pictures(tester, <String>[
      'Kappa',
    ])).$2;
    final _Chat chat = _Chat(emotePicker: FakeEmotePicker(_groups));
    await _pump(tester, chat, store);
    final Finder send = find.descendant(
      of: _composer,
      matching: find.byWidgetPredicate(
        (Widget w) => w is FushiIconButtonControl && w.tooltip == t.send,
      ),
    );
    bool canPress() =>
        tester.widget<FushiIconButtonControl>(send).onPressed != null;
    await _tap(tester, _toggle);
    expect(canPress(), isFalse);

    await _tap(tester, _tile('Kappa'));
    // An emote that has no picture is its name, and works all the same.
    expect(
      find.descendant(of: _tile('LUL'), matching: find.text('LUL')),
      findsOneWidget,
    );
    expect(
      find.descendant(of: _tile('Kappa'), matching: find.text('Kappa')),
      findsNothing,
    );
    await _tap(tester, _tile('LUL'));
    expect(_editor(tester, _composer).controller.text, 'Kappa LUL ');
    expect(chat.draft, 'Kappa LUL ');
    expect(canPress(), isTrue);

    await _tap(tester, send);
    expect(chat.sent, <String>['Kappa LUL ']);
    // The message on its way is not written to.
    await _tap(tester, _tile('Kappa'));
    expect(chat.draft, 'Kappa LUL ');
    chat.pending!.complete(true);
    await _settle(tester);
    expect(_editor(tester, _composer).controller.text, isEmpty);
    expect(_picker, findsOneWidget, reason: 'the next one is a tap away');
    await _tap(tester, _tile('Kappa'));
    expect(chat.draft, 'Kappa ');
    expect(tester.takeException(), isNull);
  });

  testWidgets('its pictures are the ones of the chat', (
    WidgetTester tester,
  ) async {
    final (FakeEmoteServer server, LiveChatEmoteStore store) = await _pictures(
      tester,
      <String>['Kappa', 'LUL', 'PogYou'],
      frames: 2,
    );
    final TwitchChatEmotes emotes = TwitchChatEmotes()
      ..byName = <String, ThirdPartyEmote>{
        'Kappa': ThirdPartyEmote(id: 'k', name: 'Kappa', url: _url('Kappa')),
      };
    final _Chat chat = _Chat(
      emotePicker: FakeEmotePicker(_groups),
      messages: <LiveChatEntry>[
        TwitchChatEntry(
          NormalizedChatMessage.fromJson(<String, dynamic>{
            'id': 'm',
            'text': 'Kappa',
            'displayName': 'mika',
            'fragments': <Map<String, String>>[
              <String, String>{'type': 'text', 'text': 'Kappa'},
            ],
          }),
          0,
          emotes: emotes,
        ),
      ],
    );
    await _pump(tester, chat, store);
    expect(server.reads, <String>[_url('Kappa')]);
    expect(store.idlePictures, 0);

    await _tap(tester, _toggle);
    expect(find.byType(LiveChatEmotePicture), findsNWidgets(4));
    expect(
      server.reads,
      unorderedEquals(<String>[_url('Kappa'), _url('LUL'), _url('PogYou')]),
      reason: 'the one the chat shows is not read again',
    );
    expect(server.codecs[_url('Kappa')], hasLength(1));

    // A batch of messages has nothing to do with it.
    final Widget built = tester.widget(_picker);
    chat.changed();
    await tester.pump();
    expect(tester.widget(_picker), same(built));

    await _tap(tester, _toggle);
    expect(find.byType(LiveChatEmotePicture), findsOneWidget);
    expect(store.idlePictures, 2, reason: 'only first frames are kept');
    for (final String name in <String>['LUL', 'PogYou']) {
      expect(server.codecs[_url(name)]!.single.disposed, isTrue, reason: name);
    }
    expect(server.codecs[_url('Kappa')]!.single.disposed, isFalse);

    await tester.pumpWidget(const SizedBox());
    expect(store.clock.running, isFalse);
    expect(tester.takeException(), isNull);
  });

  testWidgets('says why emotes are missing', (WidgetTester tester) async {
    final LiveChatEmoteStore store = (await _pictures(
      tester,
      const <String>[],
    )).$2;
    int helped = 0;
    LiveChatEmoteGroup group({
      bool loading = false,
      LiveChatEmoteNotice? notice,
    }) => LiveChatEmoteGroup(
      name: 'Twitch',
      sections: const <LiveChatEmoteSection>[],
      loading: loading,
      notice: notice,
    );
    final FakeEmotePicker source = FakeEmotePicker(<LiveChatEmoteGroup>[
      group(loading: true),
    ]);
    await _pump(tester, _Chat(emotePicker: source), store);
    await _tap(tester, _toggle);
    final Finder spinner = find.byType(FushiCircularProgressIndicator);
    expect(spinner, findsOneWidget);
    expect(find.text('None'), findsNothing);

    source.groups = <LiveChatEmoteGroup>[
      group(
        notice: LiveChatEmoteNotice(
          text: 'Something is missing',
          action: 'Help',
          onAction: () => helped++,
        ),
      ),
    ];
    await _settle(tester);
    expect(spinner, findsNothing);
    expect(find.text('Something is missing'), findsOneWidget);
    expect(find.text('None'), findsNothing);
    await _tap(tester, _key('video-live-chat-emotes-notice-action'));
    expect(helped, 1);

    source.groups = <LiveChatEmoteGroup>[group()];
    await _settle(tester);
    expect(find.text('Something is missing'), findsNothing);
    expect(find.text('None'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}
