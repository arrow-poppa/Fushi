import 'package:flutter/foundation.dart';
import 'package:fushi_engine/media/video/live_chat_entry.dart';

export 'package:fushi_engine/media/video/live_chat_entry.dart';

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
  String? get statusMessage => null;
  bool get needsReSignIn => false;
  VoidCallback? get onReSignIn => null;
  bool get gap => false;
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
  String get prefix;
  String get reply;
  Iterable<({String text, bool emphasized})> get runs;
}
