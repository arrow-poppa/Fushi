import 'package:flutter/foundation.dart';
import 'package:fushi_engine/media/video/live_chat_entry.dart';

export 'package:fushi_engine/media/video/live_chat_entry.dart';

/// Why a realtime chat has nothing to show yet, or stopped. A controller only says what
/// happened; `VideoLiveChatPanel` owns the wording and its translation, so no controller keeps
/// a sentence and none compares one.
enum LiveChatNotice {
  /// The first connection is being made.
  connecting,

  /// The connection dropped and is being made again.
  reconnecting,

  /// The connection could not be made, and nothing more specific is known.
  failed,

  /// The connection took too long.
  timedOut,

  /// The connection stopped underneath the chat (the background worker died).
  connectionStopped,

  /// Nobody is signed in to the service: signing in is what helps.
  signedOut,

  /// The service refused the chat sign-in: signing in again is what helps.
  accessRejected,

  /// The sign-in the user holds does not include chat: signing in again is what helps.
  scopeMissing;

  /// True when the way out is signing in, where retrying alone cannot help.
  bool get signInRequired =>
      this == signedOut || this == accessRejected || this == scopeMissing;
}

/// Sessions belong to the player. Overlapping landscape and portrait views
/// attach independently while the same transport remains joined.
abstract class VideoLiveChatController extends ChangeNotifier {
  String get videoId;
  List<LiveChatEntry> get messages;
  LiveChatStatus get status;
  bool get probeFailed;
  ValueListenable<int?> get position;
  int get positionMs;
  void attachViewer();
  void detachViewer();
  void retry();
  bool get realtime => false;
  String? get contextTitle => null;

  /// How many were watching the live source when it was opened, if known. It is
  /// not refreshed.
  int? get viewerCount => null;

  /// Why there is nothing to show yet, or why the chat stopped; null while it is neither.
  LiveChatNotice? get notice => null;

  /// Whether the way out of [notice] is signing in rather than retrying.
  bool get needsReSignIn => notice?.signInRequired ?? false;
  VoidCallback? get onReSignIn => null;
  bool get canSend => false;
  Future<bool> send(String text) async => false;

  /// The emotes there are to write with, or null when the chat has no picker.
  LiveChatEmotePickerSource? get emotePicker => null;
  void freeze(Object owner, bool frozen) {}

  /// What is typed and not sent yet. A plain field, so that typing rebuilds
  /// nothing: each panel keeps its own text and writes it here, and a panel
  /// mounted later, as after a rotation, starts from it. Never stored.
  String draft = '';
  bool _sending = false, _sendFailed = false, _disposed = false;

  /// A message is on its way.
  bool get sending => _sending;

  /// The last message was not sent.
  bool get sendFailed => _sendFailed;

  /// Sends [draft]. The outcome stays on the chat, so it also reaches a panel
  /// mounted after the send started. A draft that was sent unchanged is cleared.
  Future<void> sendDraft() async {
    final String text = draft;
    if (_sending || text.trim().isEmpty) return;
    _sending = true;
    notifyListeners();
    bool sent = false;
    try {
      sent = await send(text);
    } finally {
      if (!_disposed) {
        if (sent && draft == text) draft = '';
        _sending = false;
        _sendFailed = !sent;
        notifyListeners();
      }
    }
  }

  @override
  void dispose() {
    _disposed = true;
    super.dispose();
  }
}

abstract interface class VideoLiveChatSource {
  VideoLiveChatController? createLiveChat(ValueListenable<int?> position);
}

/// An emote as a picture. Its place in the text is that of the run it belongs to.
@immutable
final class LiveChatEmote {
  const LiveChatEmote({
    required this.name,
    required this.url,
    this.width,
    this.height,
    this.animated = false,
    this.overlays = const <LiveChatEmote>[],
  });

  final String name;
  final String url;

  /// The size of the picture at [url], if the source says it.
  final int? width, height;
  final bool animated;

  /// Emotes drawn over this one, first to last, in the room it takes.
  final List<LiveChatEmote> overlays;

  /// Whether a chat may load a picture from [url]: nothing but plain https.
  static bool canLoad(String url) {
    final Uri? uri = Uri.tryParse(url);
    return uri != null &&
        uri.isScheme('https') &&
        uri.host.isNotEmpty &&
        uri.userInfo.isEmpty;
  }
}

/// What a chat offers its emote picker. A [Listenable] of its own: the chat notifies
/// for every batch of messages, and none of them changes this.
abstract interface class LiveChatEmotePickerSource implements Listenable {
  LiveChatEmotePickerText get text;

  /// One for each service, never empty, the one shown first at the start. A new list
  /// whenever something in it changed.
  List<LiveChatEmoteGroup> get groups;

  /// The picker is on screen: load what is not there yet. Nothing is before that.
  void open();
}

/// The wording of a picker that depends on whose emotes it shows.
typedef LiveChatEmotePickerText = ({
  /// What the button that opens it does, and the one that goes back to typing.
  String tooltip,
  String keyboard,

  /// In place of the emotes, when a service has none and when a search finds none.
  String empty,
  String noMatches,
});

/// The emotes of one service.
@immutable
final class LiveChatEmoteGroup {
  const LiveChatEmoteGroup({
    required this.name,
    required this.sections,
    this.loading = false,
    this.notice,
  });

  /// What the service is called. No two groups have the same.
  final String name;

  /// In the order shown, none of them empty.
  final List<LiveChatEmoteSection> sections;
  final bool loading;
  final LiveChatEmoteNotice? notice;
}

/// Emotes under one title.
@immutable
final class LiveChatEmoteSection {
  const LiveChatEmoteSection({required this.title, required this.emotes});

  final String title;
  final List<LiveChatEmote> emotes;
}

/// Why emotes are missing from a group, and the button that helps.
@immutable
final class LiveChatEmoteNotice {
  const LiveChatEmoteNotice({
    required this.text,
    required this.action,
    required this.onAction,
  });

  final String text;
  final String action;
  final VoidCallback onAction;
}

/// One piece of a message. The [text] of all of them, joined, is the message.
@immutable
final class LiveChatRun {
  const LiveChatRun(this.text, {this.emphasized = false, this.emote});

  final String text;

  /// Something other than plain writing: a mention, a link or an emote.
  final bool emphasized;

  /// Shown in place of [text], which stays what is looked up and mined.
  final LiveChatEmote? emote;
}

/// Optional presentation data. The body remains the original string and is
/// never rebuilt from emote names or rendered placeholders.
abstract interface class RichLiveChatEntry implements LiveChatEntry {
  int? get authorArgb;
  String get reply;

  /// Whether messages may be missing just before this one.
  bool get followsGap;

  /// When the message was received, or null if the source does not say.
  DateTime? get receivedAt;

  /// The same list while nothing about the message changed, so that a panel can
  /// keep what it built from it.
  List<LiveChatRun> get runs;
}
