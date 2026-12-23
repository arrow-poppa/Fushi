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

  /// The service refused the chat sign-in: signing in again is what helps.
  accessRejected,

  /// The sign-in the user holds does not include chat: signing in again is what helps.
  scopeMissing;

  /// True when the way out is signing in again, where retrying cannot help.
  bool get signInRequired => this == accessRejected || this == scopeMissing;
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

  /// Whether the way out of [notice] is signing in again rather than retrying.
  bool get needsReSignIn => notice?.signInRequired ?? false;
  VoidCallback? get onReSignIn => null;
  bool get canSend => false;
  Future<bool> send(String text) async => false;
  void freeze(Object owner, bool frozen) {}
}

abstract interface class VideoLiveChatSource {
  VideoLiveChatController? createLiveChat(ValueListenable<int?> position);
}

/// Optional presentation data. The body remains the original string and is
/// never rebuilt from emote names or rendered placeholders.
abstract interface class RichLiveChatEntry implements LiveChatEntry {
  int? get authorArgb;
  String get reply;

  /// Whether messages may be missing just before this one.
  bool get followsGap;
  Iterable<({String text, bool emphasized})> get runs;
}
