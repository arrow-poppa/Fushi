import 'package:fushi/src/media/video/video_live_chat_controller.dart';
import 'package:fushi_twitch/fushi_twitch.dart';

/// The third-party emotes of one chat. Every message of the chat holds this
/// object, so the ones already on screen get their emotes when these arrive.
final class TwitchChatEmotes {
  Map<String, ThirdPartyEmote> _byName = const <String, ThirdPartyEmote>{};

  /// What the messages read so far are made of. Held here because a message is
  /// immutable, and weakly, so that it goes with a message that leaves the chat.
  Expando<List<LiveChatRun>> _runs = Expando<List<LiveChatRun>>();

  /// By name. Replaced as a whole and never changed in place: another map is what
  /// makes the runs of every message out of date.
  Map<String, ThirdPartyEmote> get byName => _byName;
  set byName(Map<String, ThirdPartyEmote> value) {
    if (identical(_byName, value)) return;
    _byName = value;
    _runs = Expando<List<LiveChatRun>>();
  }

  /// The runs of the message [entry], from [build] the first time they are asked for
  /// and the same list until [byName] is replaced.
  List<LiveChatRun> runsFor(Object entry, List<LiveChatRun> Function() build) =>
      _runs[entry] ??= build();
}

/// [emote] as the chat and its picker show it.
LiveChatEmote liveChatEmoteOf(ThirdPartyEmote emote) => LiveChatEmote(
  name: emote.name,
  url: emote.url,
  width: emote.width,
  height: emote.height,
  animated: emote.animated,
);

final RegExp _word = RegExp(r'\S+');
final RegExp _spaces = RegExp(r'^ +$');

/// The runs of a message made of [fragments].
///
/// Twitch marks its own emotes. A third-party emote is a plain word to Twitch, so
/// the words of the text fragments, and of nothing else, are looked for in
/// [emotes]: exactly as written, and only as a whole.
///
/// A zero-width emote is drawn over the emote before it when only spaces are in
/// between. The run then covers both and the spaces, because the runs of a message
/// always join to its text: lookups and cards count in that.
List<LiveChatRun> twitchChatRuns(
  Iterable<ChatFragment> fragments,
  Map<String, ThirdPartyEmote> emotes,
) {
  final List<LiveChatRun> runs = <LiveChatRun>[];
  // Plain text that is not a run yet, also across fragments: the space between a
  // Twitch emote and the word after it is part of the next fragment.
  final StringBuffer plain = StringBuffer();
  void endPlain() {
    if (plain.isEmpty) return;
    runs.add(LiveChatRun(plain.toString()));
    plain.clear();
  }

  void addMarked(String text, {LiveChatEmote? emote}) {
    endPlain();
    if (text.isEmpty) return;
    runs.add(LiveChatRun(text, emphasized: true, emote: emote));
  }

  void addWord(String word) {
    final ThirdPartyEmote? found = emotes[word];
    if (found == null || !LiveChatEmote.canLoad(found.url)) {
      plain.write(word);
      return;
    }
    final LiveChatEmote emote = liveChatEmoteOf(found);
    final LiveChatRun? before = runs.lastOrNull;
    final LiveChatEmote? base = before?.emote;
    final String between = plain.toString();
    if (!found.zeroWidth || base == null || !_spaces.hasMatch(between)) {
      addMarked(word, emote: emote);
      return;
    }
    plain.clear();
    runs.last = LiveChatRun(
      '${before!.text}$between$word',
      emphasized: true,
      emote: LiveChatEmote(
        name: base.name,
        url: base.url,
        width: base.width,
        height: base.height,
        animated: base.animated,
        overlays: <LiveChatEmote>[...base.overlays, emote],
      ),
    );
  }

  for (final ChatFragment fragment in fragments) {
    final String text = fragment.plainText;
    switch (fragment) {
      case EmoteChatFragment(:final String url, :final bool animated):
        addMarked(
          text,
          emote: LiveChatEmote.canLoad(url)
              ? LiveChatEmote(name: text, url: url, animated: animated)
              : null,
        );
      case CheermoteChatFragment() ||
          MentionChatFragment() ||
          LinkChatFragment():
        addMarked(text);
      case GifChatFragment() || UnknownChatFragment():
        plain.write(text);
      case TextChatFragment() when emotes.isEmpty:
        plain.write(text);
      case TextChatFragment():
        int at = 0;
        for (final RegExpMatch word in _word.allMatches(text)) {
          plain.write(text.substring(at, word.start));
          addWord(word[0]!);
          at = word.end;
        }
        plain.write(text.substring(at));
    }
  }
  endPlain();
  return List<LiveChatRun>.unmodifiable(runs);
}
