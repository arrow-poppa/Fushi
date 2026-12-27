/// Where the user stopped in the Twitch videos they played in Fushi, and the
/// Continue Watching list made from it. Pure data: the positions are the ones
/// the player itself saves and resumes from.
library;

import 'package:fushi/src/media/video/twitch/twitch_video_client.dart';
import 'package:fushi_core/fushi_core.dart' show FushiDatabase, PrefCodec;
import 'package:fushi_engine/media/video/episode_near_end.dart';
import 'package:fushi_engine/sync/fushi_library_host_service.dart'
    show
        videoRemotePositionAtPrefKey,
        videoRemotePositionPrefKey,
        videoUidFromRemotePositionPrefKey;
import 'package:fushi_twitch/fushi_twitch.dart' show TwitchVod;

/// Videos in progress that Continue Watching looks up and shows, newest first.
const int kTwitchContinueMaxResumable = 20;

/// Recent broadcasts that Continue Watching adds after them.
const int kTwitchContinueMaxRecent = 12;

/// The place a video was left at.
final class TwitchWatchPosition {
  const TwitchWatchPosition({
    required this.videoId,
    required this.positionMs,
    required this.watchedAtMs,
  });

  final String videoId;
  final int positionMs;

  /// When the position was saved (epoch milliseconds); 0 when not known.
  final int watchedAtMs;
}

/// The identity a video's position is saved under, up to the video id.
final String _vodUidPrefix = TwitchVideoClient.recordingId(
  TwitchVideoKind.vod,
  '',
);

final RegExp _vodId = RegExp(r'^[0-9]{1,20}$');

/// The positions of Twitch videos among [prefs], most recently watched first.
List<TwitchWatchPosition> twitchWatchPositionsFromPrefs(
  Map<String, String> prefs,
) {
  final List<TwitchWatchPosition> positions = <TwitchWatchPosition>[];
  for (final MapEntry<String, String> entry in prefs.entries) {
    final String? uid = videoUidFromRemotePositionPrefKey(entry.key);
    if (uid == null || !uid.startsWith(_vodUidPrefix)) continue;
    final String videoId = uid.substring(_vodUidPrefix.length);
    final int positionMs = PrefCodec.decode<int>(entry.value, 0);
    if (!_vodId.hasMatch(videoId) || positionMs <= 0) continue;
    final String? watchedAt = prefs[videoRemotePositionAtPrefKey(uid)];
    positions.add(
      TwitchWatchPosition(
        videoId: videoId,
        positionMs: positionMs,
        watchedAtMs: watchedAt == null
            ? 0
            : PrefCodec.decode<int>(watchedAt, 0),
      ),
    );
  }
  return positions..sort((TwitchWatchPosition a, TwitchWatchPosition b) {
    final int byTime = b.watchedAtMs.compareTo(a.watchedAtMs);
    return byTime != 0 ? byTime : b.videoId.compareTo(a.videoId);
  });
}

/// Reads [twitchWatchPositionsFromPrefs] from the database: the player writes
/// there, past the preferences the app keeps in memory.
Future<List<TwitchWatchPosition>> readTwitchWatchPositions(
  FushiDatabase database,
) async => twitchWatchPositionsFromPrefs(<String, String>{
  ...await database.getPrefsByPrefix(videoRemotePositionPrefKey(_vodUidPrefix)),
  ...await database.getPrefsByPrefix(
    videoRemotePositionAtPrefKey(_vodUidPrefix),
  ),
});

/// One video of Continue Watching.
final class TwitchContinueItem {
  const TwitchContinueItem(this.vod, {this.positionMs = 0});

  final TwitchVod vod;

  /// Where the player will resume; 0 for a video not started here.
  final int positionMs;

  /// The watched share, or null when nothing was watched or the length is not
  /// known.
  double? get progress {
    final int length = vod.duration.inMilliseconds;
    if (positionMs <= 0 || length <= 0) return null;
    return (positionMs / length).clamp(0.0, 1.0);
  }

  bool get _finished => isEpisodePositionNearEnd(
    savedMs: positionMs,
    durationMs: vod.duration.inMilliseconds,
  );
}

/// The videos to continue: those left in the middle, most recently watched
/// first, then the recent [archives] in their own order. Each video is listed
/// once, one watched to its end not at all.
///
/// [positions] are all the saved ones, newest first; [known] holds what Twitch
/// said about their videos, and a video it no longer has is not listed. The
/// recording of a broadcast that is still going on ([liveStreamIds]) is left
/// to the live card.
List<TwitchContinueItem> twitchContinueWatching({
  required List<TwitchWatchPosition> positions,
  required Map<String, TwitchVod> known,
  required List<TwitchVod> archives,
  required Set<String> liveStreamIds,
}) {
  final Map<String, int> saved = <String, int>{
    for (final TwitchWatchPosition position in positions)
      position.videoId: position.positionMs,
  };
  final Set<String> listed = <String>{};
  final List<TwitchContinueItem> resumable = <TwitchContinueItem>[];
  for (final TwitchWatchPosition position in positions) {
    if (resumable.length >= kTwitchContinueMaxResumable) break;
    final TwitchVod? vod = known[position.videoId];
    if (vod == null) continue;
    final TwitchContinueItem item = TwitchContinueItem(
      vod,
      positionMs: position.positionMs,
    );
    if (!item._finished && listed.add(vod.id)) resumable.add(item);
  }
  final List<TwitchContinueItem> recent = <TwitchContinueItem>[];
  for (final TwitchVod vod in archives) {
    if (recent.length >= kTwitchContinueMaxRecent) break;
    if (vod.id.isEmpty || liveStreamIds.contains(vod.streamId)) continue;
    final TwitchContinueItem item = TwitchContinueItem(
      vod,
      positionMs: saved[vod.id] ?? 0,
    );
    if (!item._finished && listed.add(vod.id)) recent.add(item);
  }
  return <TwitchContinueItem>[...resumable, ...recent];
}
