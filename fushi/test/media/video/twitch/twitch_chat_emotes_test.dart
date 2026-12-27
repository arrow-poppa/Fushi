/// Which parts of a Twitch message are emotes, and how a chat gets the ones that
/// Twitch does not know.
library;

import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fushi/src/media/video/twitch/twitch_chat_emotes.dart';
import 'package:fushi/src/media/video/twitch/twitch_live_chat_controller.dart';
import 'package:fushi/src/media/video/video_live_chat_controller.dart';
import 'package:fushi_twitch/fushi_twitch.dart';

ThirdPartyEmote _emote(String name, {bool zeroWidth = false, String? url}) =>
    ThirdPartyEmote(
      id: name,
      name: name,
      url: url ?? 'https://emotes.invalid/$name.webp',
      width: 64,
      height: 32,
      zeroWidth: zeroWidth,
    );

final Map<String, ThirdPartyEmote> _emotes = ChannelEmotes(
  global: <ThirdPartyEmote>[
    _emote('Clap'),
    _emote('KEKW', url: 'https://emotes.invalid/global.webp'),
    _emote('Plain', url: 'http://emotes.invalid/plain.webp'),
  ],
  channel: <ThirdPartyEmote>[
    _emote('KEKW'),
    _emote('Rain', zeroWidth: true),
    _emote('Snow', zeroWidth: true),
  ],
).byName;

const EmoteChatFragment _kappa = EmoteChatFragment(
  id: '25',
  name: 'Kappa',
  url: 'https://emotes.invalid/25.png',
  animated: false,
);

/// The runs of [fragments] in one line: `<a>` is a picture, `<a+b>` has b drawn over
/// a, and `{a}` is marked text. They always join to what was written.
String _shape(
  List<ChatFragment> fragments, [
  Map<String, ThirdPartyEmote>? emotes,
]) {
  final List<LiveChatRun> runs = twitchChatRuns(fragments, emotes ?? _emotes);
  expect(
    runs.map((LiveChatRun run) => run.text).join(),
    fragments.map((ChatFragment fragment) => fragment.plainText).join(),
  );
  return runs.map(_shapeOf).join('|');
}

String _shapeOf(LiveChatRun run) {
  final LiveChatEmote? emote = run.emote;
  if (emote == null) return run.emphasized ? '{${run.text}}' : run.text;
  expect(run.emphasized, isTrue, reason: 'marked when it is shown as text');
  return '<${<LiveChatEmote>[emote, ...emote.overlays].map((LiveChatEmote e) => e.name).join('+')}>';
}

String _shapeOfText(String text) =>
    _shape(<ChatFragment>[TextChatFragment(text)]);

final class _Transport implements TwitchChatTransport, TwitchChatEmoteSource {
  final StreamController<ChatBatchEvent> _batches =
      StreamController<ChatBatchEvent>.broadcast(sync: true);
  final StreamController<ChatSessionEvent> _sessions =
      StreamController<ChatSessionEvent>.broadcast(sync: true);
  final StreamController<ChatResyncEvent> _resyncs =
      StreamController<ChatResyncEvent>.broadcast(sync: true);
  int _joins = 0;

  /// The channels whose emotes were asked for, and the answers the test gives.
  final List<String> asked = <String>[];
  final List<Completer<ChannelEmotes>> answers = <Completer<ChannelEmotes>>[];

  @override
  Future<ChannelEmotes> channelEmotes(String broadcaster) {
    asked.add(broadcaster);
    answers.add(Completer<ChannelEmotes>());
    return answers.last.future;
  }

  @override
  bool get writable => false;
  @override
  Stream<ChatBatchEvent> get batches => _batches.stream;
  @override
  Stream<ChatSessionEvent> get sessions => _sessions.stream;
  @override
  Stream<ChatResyncEvent> get resyncs => _resyncs.stream;
  @override
  Future<ChatSession> join(String channel) async =>
      ChatSession.fromJson(<String, dynamic>{
        'sessionId': 's',
        'generation': ++_joins,
        'channel': channel,
        'broadcasterId': '42',
      });
  @override
  Future<void> leave(ChatSession session) async {}
  @override
  Future<String> refresh(String channel) async => channel;
  @override
  Future<bool> send(String broadcaster, String text) async => false;

  void say(String id, String text) => _batches.add(
    ChatBatchEvent.fromJson(<String, dynamic>{
      'sessionId': 's',
      'generation': _joins,
      'items': <Map<String, Object?>>[
        <String, Object?>{
          'kind': 'message',
          'id': id,
          'text': text,
          'userId': '11',
          'fragments': <Map<String, String>>[
            <String, String>{'type': 'text', 'text': text},
          ],
        },
      ],
    }),
  );

  void fail() => _sessions.add(
    ChatSessionEvent.fromJson(<String, dynamic>{
      'sessionId': 's',
      'generation': _joins,
      'state': 'error',
      'code': 'socket_error',
    }),
  );

  void resync() => _resyncs.add(
    ChatResyncEvent.fromJson(<String, dynamic>{
      'sessionId': 's',
      'generation': _joins,
      'epoch': 1,
    }),
  );

  Future<void> close() async {
    await _batches.close();
    await _sessions.close();
    await _resyncs.close();
  }
}

void main() {
  group('the emotes of a message', () {
    test('are whole words, written exactly as their name', () {
      expect(_shapeOfText('so KEKW that'), 'so |<KEKW>| that');
      expect(
        _shapeOfText('kekw KEKW! xKEKW (KEKW) KEKW'),
        'kekw KEKW! xKEKW (KEKW) |<KEKW>',
      );
      expect(_shapeOfText('KEKW\tKEKW　Clap'), '<KEKW>|\t|<KEKW>|　|<Clap>');
      expect(_shapeOfText('👩🏽‍💻  Clap 食べた '), '👩🏽‍💻  |<Clap>| 食べた ');
      expect(_shapeOfText('nothing here'), 'nothing here');
    });

    test('of the channel come before the global ones of that name', () {
      final LiveChatEmote emote = twitchChatRuns(<ChatFragment>[
        const TextChatFragment('KEKW'),
      ], _emotes).single.emote!;
      expect(emote.url, 'https://emotes.invalid/KEKW.webp');
      expect((emote.width, emote.height), (64, 32));
    });

    test('of Twitch need no other emotes', () {
      expect(
        _shape(const <ChatFragment>[
          TextChatFragment('hi KEKW '),
          _kappa,
          TextChatFragment(' Rain'),
        ], const <String, ThirdPartyEmote>{}),
        'hi KEKW |<Kappa>| Rain',
      );
    });

    test('of Twitch are never replaced by another of that name', () {
      final Map<String, ThirdPartyEmote> emotes = ChannelEmotes(
        channel: <ThirdPartyEmote>[_emote('Kappa')],
      ).byName;
      final List<LiveChatRun> runs = twitchChatRuns(const <ChatFragment>[
        _kappa,
        TextChatFragment(' Kappa'),
      ], emotes);
      expect(runs.map(_shapeOf).join('|'), '<Kappa>| |<Kappa>');
      expect(runs.first.emote!.url, _kappa.url);
      // Twitch says which words are its own. This one it did not.
      expect(runs.last.emote!.url, 'https://emotes.invalid/Kappa.webp');
    });

    test('are never looked for in mentions, links and cheers', () {
      expect(
        _shape(const <ChatFragment>[
          MentionChatFragment(text: 'KEKW'),
          TextChatFragment(' '),
          LinkChatFragment(url: 'https://a.invalid', text: 'KEKW'),
          TextChatFragment(' '),
          CheermoteChatFragment(prefix: 'KEKW', bits: 1, tier: 1, text: 'KEKW'),
          TextChatFragment(' '),
          UnknownChatFragment(rawType: 'new', fallbackText: 'KEKW'),
        ]),
        '{KEKW}| |{KEKW}| |{KEKW}| KEKW',
      );
    });

    test('stay text when their picture has no plain https address', () {
      expect(_shapeOfText('a Plain b'), 'a Plain b');
      expect(
        _shape(const <ChatFragment>[
          EmoteChatFragment(id: '1', name: 'Old', url: '', animated: false),
          TextChatFragment(' Rain'),
        ]),
        '{Old}| |<Rain>',
      );
      expect(LiveChatEmote.canLoad('https://a.invalid/b.webp'), isTrue);
      for (final String url in <String>[
        '',
        'https://',
        'https:///b.webp',
        'http://a.invalid/b.webp',
        'https://user@a.invalid/b.webp',
        'data:image/png;base64,AA',
        'file:///b.webp',
        '/b.webp',
      ]) {
        expect(LiveChatEmote.canLoad(url), isFalse, reason: url);
      }
    });
  });

  group('the runs of a message are the same list', () {
    TwitchChatEntry entry([TwitchChatEmotes? emotes]) => TwitchChatEntry(
      NormalizedChatMessage.fromJson(<String, dynamic>{
        'id': 'a',
        'text': 'hi KEKW',
        'fragments': <Map<String, String>>[
          <String, String>{'type': 'text', 'text': 'hi KEKW'},
        ],
      }),
      0,
      emotes: emotes,
    );
    String shape(TwitchChatEntry entry) => entry.runs.map(_shapeOf).join('|');

    test('until the chat has other emotes', () {
      final TwitchChatEmotes emotes = TwitchChatEmotes();
      final TwitchChatEntry message = entry(emotes);
      final List<LiveChatRun> before = message.runs;
      expect(shape(message), 'hi KEKW');
      expect(message.runs, same(before));

      emotes.byName = _emotes;
      final List<LiveChatRun> after = message.runs;
      expect(after, isNot(same(before)));
      expect(shape(message), 'hi |<KEKW>');
      expect(after.last.emote!.url, 'https://emotes.invalid/KEKW.webp');
      // The same map again is no news.
      emotes.byName = _emotes;
      expect(message.runs, same(after));

      emotes.byName = <String, ThirdPartyEmote>{
        'KEKW': _emote('KEKW', url: 'https://emotes.invalid/new.webp'),
      };
      expect(message.runs.last.emote!.url, 'https://emotes.invalid/new.webp');
      // The entry that takes a mark over is another one of the same chat.
      expect(shape(message.afterGap()), 'hi |<KEKW>');
    });

    test('also outside of a chat', () {
      final TwitchChatEntry message = entry();
      expect(shape(message), 'hi KEKW');
      expect(message.runs, same(message.runs));
    });
  });

  group('a zero-width emote', () {
    test('is drawn over the emote before it, spaces included', () {
      final List<LiveChatRun> runs = twitchChatRuns(<ChatFragment>[
        const TextChatFragment('a KEKW Rain  Snow b'),
      ], _emotes);
      expect(runs.map(_shapeOf).join('|'), 'a |<KEKW+Rain+Snow>| b');
      expect(runs[1].text, 'KEKW Rain  Snow');
      expect(runs[1].emote!.url, 'https://emotes.invalid/KEKW.webp');
    });

    test('also over a Twitch emote, which is a fragment of its own', () {
      expect(
        _shape(const <ChatFragment>[
          _kappa,
          TextChatFragment(' Rain hi '),
          _kappa,
          TextChatFragment(' '),
          TextChatFragment('Snow'),
        ]),
        '<Kappa+Rain>| hi |<Kappa+Snow>',
      );
    });

    test('is an emote like any other without one before it', () {
      expect(_shapeOfText('Rain KEKW'), '<Rain>| |<KEKW>');
      expect(_shapeOfText('KEKW hi Rain'), '<KEKW>| hi |<Rain>');
      expect(_shapeOfText('KEKW\tRain'), '<KEKW>|\t|<Rain>');
      expect(
        _shape(const <ChatFragment>[
          MentionChatFragment(text: '@mika'),
          TextChatFragment(' Rain'),
        ]),
        '{@mika}| |<Rain>',
      );
    });
  });

  group('a live chat', () {
    late _Transport transport;
    late ValueNotifier<int?> position;
    late TwitchLiveChatController chat;
    late int changes;

    setUp(() async {
      transport = _Transport();
      position = ValueNotifier<int?>(0);
      changes = 0;
      chat = TwitchLiveChatController(
        transport: transport,
        channel: 'mika',
        position: position,
      )..addListener(() => changes++);
      chat.attachViewer();
      await pumpEventQueue();
    });
    tearDown(() async {
      position.dispose();
      await transport.close();
    });

    String shown() => <String>[
      for (final LiveChatEntry message in chat.messages)
        (message as RichLiveChatEntry).runs.map(_shapeOf).join('|'),
    ].join('\n');

    test('asks for its emotes when joined and does not wait for them', () async {
      addTearDown(chat.dispose);
      expect(transport.asked, <String>['42']);
      transport.say('a', 'KEKW one');
      expect(shown(), 'KEKW one');
      final LiveChatEntry first = chat.messages.single;

      final int before = changes;
      transport.answers.single.complete(
        ChannelEmotes(channel: <ThirdPartyEmote>[_emote('KEKW')]),
      );
      await pumpEventQueue();
      expect(changes, before + 1);
      // The message that was there shows it too, and is still the same message.
      expect(chat.messages.single, same(first));
      expect(shown(), '<KEKW>| one');
      transport.say('b', 'two KEKW');
      expect(shown(), '<KEKW>| one\ntwo |<KEKW>');
      final RichLiveChatEntry rich = first as RichLiveChatEntry;
      expect(rich.runs, same(rich.runs));
      expect(first.text, 'KEKW one');
    });

    test('keeps the names when there is no answer', () async {
      addTearDown(chat.dispose);
      transport.say('a', 'KEKW');
      final int before = changes;
      transport.answers.single.completeError(const TwitchException('timeout'));
      await pumpEventQueue();
      expect(changes, before);
      expect(chat.status, LiveChatStatus.ready);
      expect(chat.notice, isNull);
      expect(shown(), 'KEKW');
    });

    test('asks again after a lost connection and never loses them', () async {
      addTearDown(chat.dispose);
      transport.say('a', 'KEKW Clap');
      transport.answers.single.complete(
        ChannelEmotes(channel: <ThirdPartyEmote>[_emote('KEKW')]),
      );
      await pumpEventQueue();
      transport.resync();
      expect(transport.asked, <String>['42', '42']);
      transport.answers.last.complete(ChannelEmotes());
      await pumpEventQueue();
      expect(shown(), '<KEKW>| Clap');
      transport.resync();
      transport.answers.last.complete(
        ChannelEmotes(channel: <ThirdPartyEmote>[_emote('Clap')]),
      );
      await pumpEventQueue();
      expect(shown(), 'KEKW |<Clap>');
    });

    test(
      'has one request on its way however often the connection drops',
      () async {
        addTearDown(chat.dispose);
        for (int i = 0; i < 40; i++) {
          transport.resync();
        }
        expect(transport.asked, <String>['42']);
        transport.answers.single.completeError(
          const TwitchException('timeout'),
        );
        await pumpEventQueue();
        transport.resync();
        expect(transport.asked, <String>['42', '42']);
      },
    );

    test('takes no answer that was meant for an earlier join', () async {
      addTearDown(chat.dispose);
      transport.say('a', 'KEKW Clap');
      transport.fail();
      chat.retry();
      await pumpEventQueue();
      expect(transport.asked, <String>['42', '42']);
      transport.answers.first.complete(
        ChannelEmotes(channel: <ThirdPartyEmote>[_emote('Clap')]),
      );
      await pumpEventQueue();
      expect(shown(), 'KEKW Clap');
      transport.answers.last.complete(
        ChannelEmotes(channel: <ThirdPartyEmote>[_emote('KEKW')]),
      );
      await pumpEventQueue();
      expect(shown(), '<KEKW>| Clap');
    });

    test('is not told anything once it is closed', () async {
      chat.dispose();
      final int before = changes;
      transport.answers.single.complete(
        ChannelEmotes(channel: <ThirdPartyEmote>[_emote('KEKW')]),
      );
      await pumpEventQueue();
      expect(changes, before);
    });
  });
}
