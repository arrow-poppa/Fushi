/// What a Twitch chat offers its emote picker: Twitch's own emotes, asked for only
/// once the picker is open, and those of the other services.
library;

import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fushi/src/media/video/twitch/twitch_emote_picker.dart';
import 'package:fushi/src/media/video/twitch/twitch_live_chat_controller.dart';
import 'package:fushi/src/media/video/twitch/twitch_strings.dart';
import 'package:fushi/src/media/video/video_live_chat_controller.dart';
import 'package:fushi_twitch/fushi_twitch.dart';

/// A chat transport without emotes.
base class _Transport implements TwitchChatTransport {
  final StreamController<ChatSessionEvent> _sessions =
      StreamController<ChatSessionEvent>.broadcast(sync: true);
  int _joins = 0;

  @override
  bool get writable => true;
  @override
  Stream<ChatBatchEvent> get batches => const Stream<ChatBatchEvent>.empty();
  @override
  Stream<ChatSessionEvent> get sessions => _sessions.stream;
  @override
  Stream<ChatResyncEvent> get resyncs => const Stream<ChatResyncEvent>.empty();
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
  Future<bool> send(String broadcaster, String text) async => true;

  void state(String state) => _sessions.add(
    ChatSessionEvent.fromJson(<String, dynamic>{
      'sessionId': 's',
      'generation': _joins,
      'state': state,
    }),
  );
}

final class _EmoteTransport extends _Transport
    implements TwitchChatEmoteSource, TwitchEmoteCatalogSource {
  ChannelEmotes others = ChannelEmotes();
  @override
  bool readsUserEmotes = false;

  /// The channels whose Twitch emotes were asked for, and the answers the test gives.
  final List<String> asked = <String>[];
  final List<Completer<TwitchEmoteCatalog>> answers =
      <Completer<TwitchEmoteCatalog>>[];

  @override
  Future<ChannelEmotes> channelEmotes(String broadcaster) async => others;
  @override
  Future<TwitchEmoteCatalog> twitchChatEmotes(String broadcaster) {
    asked.add(broadcaster);
    answers.add(Completer<TwitchEmoteCatalog>());
    return answers.last.future;
  }
}

TwitchEmote _own(String name, {String? url}) => TwitchEmote(
  id: name,
  name: name,
  url: url ?? 'https://emotes.invalid/$name.webp',
);

ThirdPartyEmote _other(String name, String provider, {String? id}) =>
    ThirdPartyEmote(
      id: id ?? name,
      name: name,
      url: 'https://emotes.invalid/${id ?? name}.webp',
      provider: provider,
    );

/// The sections of [group], as `title: names`.
List<String> _shape(LiveChatEmoteGroup group) => <String>[
  for (final LiveChatEmoteSection section in group.sections)
    '${section.title}: '
        '${section.emotes.map((LiveChatEmote e) => e.name).join(' ')}',
];

void main() {
  late _EmoteTransport transport;
  late ValueNotifier<int?> position;
  late TwitchLiveChatController chat;
  late int signIns;

  TwitchLiveChatController chatOn(TwitchChatTransport transport) =>
      TwitchLiveChatController(
        transport: transport,
        channel: 'demo',
        position: position,
        onReSignIn: () => signIns++,
      );

  setUp(() {
    transport = _EmoteTransport();
    position = ValueNotifier<int?>(0);
    signIns = 0;
    chat = chatOn(transport);
  });
  tearDown(() {
    chat.dispose();
    position.dispose();
  });

  Future<LiveChatEmotePickerSource> joined() async {
    chat.attachViewer();
    await pumpEventQueue();
    transport.state('connected');
    return chat.emotePicker!;
  }

  Future<void> answer(TwitchEmoteCatalog catalog) async {
    transport.answers.last.complete(catalog);
    await pumpEventQueue();
  }

  test('a chat that cannot list Twitch emotes has no picker', () {
    final TwitchLiveChatController plain = chatOn(_Transport());
    addTearDown(plain.dispose);
    expect(plain.emotePicker, isNull);
  });

  test('Twitch is asked once the picker is open, and once', () async {
    final LiveChatEmotePickerSource picker = await joined();
    expect(chat.canSend, isTrue);
    expect(transport.asked, isEmpty);

    int changes = 0;
    int chatChanges = 0;
    picker.addListener(() => changes++);
    chat.addListener(() => chatChanges++);
    picker.open();
    expect(transport.asked, <String>['42']);
    expect(picker.groups.single.loading, isTrue);
    expect(picker.groups.single.notice, isNull);
    picker.open();
    expect(transport.asked, hasLength(1), reason: 'still on its way');

    changes = 0;
    await answer(
      TwitchEmoteCatalog(
        hasUserScope: true,
        user: <TwitchEmote>[
          _own('subHi'),
          _own('Bad', url: 'http://a.b/c'),
        ],
        channel: <TwitchEmote>[_own('chanBits')],
        global: <TwitchEmote>[_own('Kappa'), _own('LUL')],
      ),
    );
    expect(changes, 1);
    expect(chatChanges, 0, reason: 'the chat has nothing to do with it');
    final LiveChatEmoteGroup twitch = picker.groups.single;
    expect(twitch.name, 'Twitch');
    expect(twitch.loading, isFalse);
    expect(twitch.notice, isNull);
    expect(_shape(twitch), <String>[
      '${TwitchText.emotesYours}: subHi',
      '${TwitchText.emotesChannel}: chanBits',
      '${TwitchText.emotesGlobal}: Kappa LUL',
    ]);
    expect(picker.groups, same(picker.groups));

    picker.open();
    expect(transport.asked, hasLength(1));
  });

  test('what is not unlocked is only called so when that is known', () async {
    final LiveChatEmotePickerSource picker = await joined();
    for (final (bool scope, bool complete) in <(bool, bool)>[
      (false, false),
      (true, false),
      (true, true),
    ]) {
      transport.state('error');
      chat.retry();
      await pumpEventQueue();
      picker.open();
      await answer(
        TwitchEmoteCatalog(
          hasUserScope: scope,
          userComplete: complete,
          channel: <TwitchEmote>[_own('chanHi')],
        ),
      );
      final String title = complete
          ? TwitchText.emotesChannelLocked
          : TwitchText.emotesChannel;
      expect(_shape(picker.groups.first), <String>[
        '$title: chanHi',
      ], reason: '$scope $complete');
    }
  });

  test('a sign-in without the scope is told how to get its emotes', () async {
    final LiveChatEmotePickerSource picker = await joined();
    picker.open();
    await answer(TwitchEmoteCatalog(global: <TwitchEmote>[_own('Kappa')]));
    final LiveChatEmoteNotice notice = picker.groups.first.notice!;
    expect(notice.text, TwitchText.emotesNeedSignIn);
    expect(
      _shape(picker.groups.first),
      hasLength(1),
      reason: 'and still works',
    );
    notice.onAction();
    expect(signIns, 1);

    // Back without having changed anything.
    chat.retry();
    expect(transport.asked, hasLength(1));

    // Signed in again, while the chat kept running and the picker is on screen.
    void listener() {}
    picker.addListener(listener);
    transport.readsUserEmotes = true;
    chat.retry();
    expect(transport.asked, hasLength(2));
    await answer(
      TwitchEmoteCatalog(
        hasUserScope: true,
        user: <TwitchEmote>[_own('subHi')],
        global: <TwitchEmote>[_own('Kappa')],
      ),
    );
    expect(picker.groups.first.notice, isNull);
    expect(_shape(picker.groups.first).first, endsWith(': subHi'));
    picker.removeListener(listener);
    chat.retry();
    expect(transport.asked, hasLength(2));
  });

  test('a failure and a short answer can be tried again', () async {
    final LiveChatEmotePickerSource picker = await joined();
    picker.open();
    transport.answers.last.completeError(const TwitchException('network'));
    await pumpEventQueue();
    LiveChatEmoteNotice notice() => picker.groups.first.notice!;
    expect(picker.groups.first.loading, isFalse);
    expect(notice().text, TwitchText.emotesFailed);
    expect(notice().action, TwitchText.retry);

    notice().onAction();
    expect(transport.asked, hasLength(2));
    expect(picker.groups.first.loading, isTrue);
    await answer(
      TwitchEmoteCatalog(
        hasUserScope: true,
        partial: true,
        global: <TwitchEmote>[_own('Kappa')],
      ),
    );
    expect(notice().text, TwitchText.emotesFailed);
    expect(_shape(picker.groups.first), hasLength(1));

    // Opening it again tries as well. What there was stays when that fails.
    picker.open();
    expect(transport.asked, hasLength(3));
    transport.answers.last.completeError(const TwitchException('cancelled'));
    await pumpEventQueue();
    expect(_shape(picker.groups.first), hasLength(1));
    picker.open();
    await answer(
      TwitchEmoteCatalog(
        hasUserScope: true,
        global: <TwitchEmote>[_own('Kappa')],
      ),
    );
    expect(picker.groups.first.notice, isNull);
    picker.open();
    expect(transport.asked, hasLength(4));
  });

  test('an answer for the chat before is dropped', () async {
    final LiveChatEmotePickerSource picker = await joined();
    picker.open();
    transport.state('error');
    chat.retry();
    await pumpEventQueue();
    // The picker is closed, so nobody asks for the new chat yet.
    expect(transport.asked, hasLength(1));
    await answer(TwitchEmoteCatalog(user: <TwitchEmote>[_own('subHi')]));
    expect(_shape(picker.groups.first), isEmpty);
    picker.open();
    expect(transport.asked, hasLength(2));

    // Nor is one that comes after the chat is gone a mistake.
    final TwitchLiveChatController other = chatOn(transport);
    other.attachViewer();
    await pumpEventQueue();
    other.emotePicker!.open();
    other.dispose();
    await answer(const TwitchEmoteCatalog());
  });

  test('the other services are there with what their names show', () async {
    transport.others = ChannelEmotes(
      global: <ThirdPartyEmote>[
        _other('EZ', '7tv'),
        _other('catJAM', 'bttv', id: 'global'),
        _other('monkaS', 'bttv'),
      ],
      channel: <ThirdPartyEmote>[
        _other('catJAM', 'ffz', id: 'ffz'),
        _other('catJAM', '7tv', id: '7tv'),
        _other('KEKW', '7tv'),
      ],
    );
    final LiveChatEmotePickerSource picker = await joined();
    expect(transport.asked, isEmpty);
    // FFZ has nothing left: 7TV took the only name it had.
    expect(picker.groups.map((LiveChatEmoteGroup g) => g.name), <String>[
      'Twitch',
      '7TV',
      'BTTV',
    ]);
    expect(_shape(picker.groups[1]), <String>[
      '${TwitchText.emotesChannel}: catJAM KEKW',
      '${TwitchText.emotesGlobal}: EZ',
    ]);
    expect(
      picker.groups[1].sections.first.emotes.first.url,
      'https://emotes.invalid/7tv.webp',
    );
    expect(_shape(picker.groups[2]), <String>[
      '${TwitchText.emotesGlobal}: monkaS',
    ]);
  });
}
