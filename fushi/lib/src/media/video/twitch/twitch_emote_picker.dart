import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:fushi/src/media/video/twitch/twitch_chat_emotes.dart';
import 'package:fushi/src/media/video/twitch/twitch_strings.dart';
import 'package:fushi/src/media/video/video_live_chat_controller.dart';
import 'package:fushi_twitch/fushi_twitch.dart';

/// Lists Twitch's own emotes. Apart from the chat's transport, because a chat is
/// complete without them.
abstract interface class TwitchEmoteCatalogSource {
  Future<TwitchEmoteCatalog> twitchChatEmotes(String broadcaster);

  /// Whether the sign-in may read which emotes the account can use.
  bool get readsUserEmotes;
}

/// What a Twitch chat offers to pick from: Twitch's own emotes, asked for when the
/// picker is first opened, and the 7TV, BTTV and FFZ ones the chat has anyway.
final class TwitchEmotePicker extends ChangeNotifier
    implements LiveChatEmotePickerSource {
  TwitchEmotePicker(this._source, {this.onReSignIn});

  /// The services besides Twitch, by the name their emotes carry and the one
  /// people know.
  static const List<(String, String)> _services = <(String, String)>[
    ('7tv', '7TV'),
    ('bttv', 'BTTV'),
    ('ffz', 'FFZ'),
  ];

  final TwitchEmoteCatalogSource _source;

  /// Opens the place where the user signs in again.
  final VoidCallback? onReSignIn;

  String _broadcaster = '';
  ChannelEmotes _thirdParty = ChannelEmotes();
  TwitchEmoteCatalog? _catalog;
  bool _failed = false;
  bool _disposed = false;

  /// Counts the times the chat was joined. An answer for an earlier one is dropped.
  int _session = 0;

  /// The [_session] whose emotes are being asked for.
  int? _loading;

  List<LiveChatEmoteGroup>? _groups;

  @override
  LiveChatEmotePickerText get text => const (
    tooltip: TwitchText.emotes,
    keyboard: TwitchText.emotesKeyboard,
    empty: TwitchText.emotesNone,
    noMatches: TwitchText.emotesNoMatches,
  );

  @override
  List<LiveChatEmoteGroup> get groups => _groups ??= <LiveChatEmoteGroup>[
    _twitch(),
    for (final (String service, String name) in _services)
      if (_sectionsOf(service) case final List<LiveChatEmoteSection> sections
          when sections.isNotEmpty)
        LiveChatEmoteGroup(name: name, sections: sections),
  ];

  /// The chat was joined, maybe by another account than before.
  void joined(String broadcaster) {
    _session++;
    _broadcaster = broadcaster;
    _catalog = null;
    _failed = false;
    _changed();
    if (hasListeners) open();
  }

  /// The emotes the chat shows of the other services.
  void showThirdParty(ChannelEmotes emotes) {
    _thirdParty = emotes;
    _changed();
  }

  /// The user is back from where one signs in. A chat that kept running is not
  /// joined again, so this is where a new scope is noticed.
  void signInMayHaveChanged() {
    final TwitchEmoteCatalog? known = _catalog;
    if (known != null && !known.hasUserScope && _source.readsUserEmotes) {
      joined(_broadcaster);
    }
  }

  @override
  void open() {
    if (_broadcaster.isEmpty || _loading == _session) return;
    final TwitchEmoteCatalog? known = _catalog;
    if (known == null || known.partial) unawaited(_load());
  }

  Future<void> _load() async {
    final int session = _session;
    _loading = session;
    _failed = false;
    _changed();
    TwitchEmoteCatalog? answer;
    try {
      answer = await _source.twitchChatEmotes(_broadcaster);
    } on TwitchException {
      // The picker says so and offers to try again.
    }
    if (_disposed || session != _session) return;
    _loading = null;
    _catalog = answer ?? _catalog;
    _failed = answer == null;
    _changed();
  }

  void _changed() {
    _groups = null;
    notifyListeners();
  }

  LiveChatEmoteGroup _twitch() {
    final TwitchEmoteCatalog? catalog = _catalog;
    final bool loading = _loading == _session || (catalog == null && !_failed);
    // What is left of the channel's emotes when every one the account can use is
    // known are the ones it cannot.
    final bool locked =
        catalog != null && catalog.hasUserScope && catalog.userComplete;
    return LiveChatEmoteGroup(
      name: TwitchText.name,
      loading: loading,
      notice: loading ? null : _notice(),
      sections: catalog == null
          ? const <LiveChatEmoteSection>[]
          : _filled(<String, Iterable<LiveChatEmote>>{
              TwitchText.emotesYours: catalog.user.map(_ofTwitch),
              if (locked)
                TwitchText.emotesChannelLocked: catalog.channel.map(_ofTwitch)
              else
                TwitchText.emotesChannel: catalog.channel.map(_ofTwitch),
              TwitchText.emotesGlobal: catalog.global.map(_ofTwitch),
            }),
    );
  }

  LiveChatEmoteNotice? _notice() {
    final TwitchEmoteCatalog? catalog = _catalog;
    if (_failed || catalog == null || catalog.partial) {
      return LiveChatEmoteNotice(
        text: TwitchText.emotesFailed,
        action: TwitchText.retry,
        onAction: open,
      );
    }
    final VoidCallback? signIn = onReSignIn;
    if (catalog.hasUserScope || signIn == null) return null;
    return LiveChatEmoteNotice(
      text: TwitchText.emotesNeedSignIn,
      action: TwitchText.emotesSignIn,
      onAction: signIn,
    );
  }

  /// The emotes of [service] that a message with their name would show, so not
  /// the ones another service or the channel has taken the name from.
  List<LiveChatEmoteSection> _sectionsOf(String service) {
    Iterable<LiveChatEmote> shown(List<ThirdPartyEmote> emotes) => emotes
        .where(
          (ThirdPartyEmote emote) =>
              emote.provider == service &&
              identical(_thirdParty.byName[emote.name], emote),
        )
        .map(liveChatEmoteOf);
    return _filled(<String, Iterable<LiveChatEmote>>{
      TwitchText.emotesChannel: shown(_thirdParty.channel),
      TwitchText.emotesGlobal: shown(_thirdParty.global),
    });
  }

  static LiveChatEmote _ofTwitch(TwitchEmote emote) =>
      LiveChatEmote(name: emote.name, url: emote.url, animated: emote.animated);

  static List<LiveChatEmoteSection> _filled(
    Map<String, Iterable<LiveChatEmote>> byTitle,
  ) => <LiveChatEmoteSection>[
    for (final MapEntry<String, Iterable<LiveChatEmote>> entry
        in byTitle.entries)
      if (<LiveChatEmote>[
            for (final LiveChatEmote emote in entry.value)
              if (LiveChatEmote.canLoad(emote.url)) emote,
          ]
          case final List<LiveChatEmote> emotes when emotes.isNotEmpty)
        LiveChatEmoteSection(title: entry.key, emotes: emotes),
  ];

  @override
  void dispose() {
    _disposed = true;
    super.dispose();
  }
}
