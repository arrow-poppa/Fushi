import 'package:flutter_test/flutter_test.dart';
import 'package:fushi/src/media/video/twitch/twitch_video_client.dart';
import 'package:fushi/src/media/video/twitch/twitch_watch_positions.dart';
import 'package:fushi_core/fushi_core.dart' show PrefCodec;
import 'package:fushi_engine/sync/fushi_library_host_service.dart'
    show videoRemotePositionAtPrefKey, videoRemotePositionPrefKey;
import 'package:fushi_twitch/fushi_twitch.dart';

/// The rows the player leaves behind for the video [uid].
Map<String, String> _saved(String uid, int positionMs, [int? at]) =>
    <String, String>{
      videoRemotePositionPrefKey(uid): PrefCodec.encode(positionMs),
      if (at != null) videoRemotePositionAtPrefKey(uid): PrefCodec.encode(at),
    };

TwitchVod _vod(String id, {int seconds = 3600, String? streamId}) =>
    TwitchVod.fromJson(<String, Object?>{
      'id': id,
      'streamId': streamId,
      'userId': '1',
      'durationSeconds': seconds,
    });

TwitchWatchPosition _position(String id, Duration at) => TwitchWatchPosition(
  videoId: id,
  positionMs: at.inMilliseconds,
  watchedAtMs: 1,
);

List<TwitchContinueItem> _merge({
  List<TwitchWatchPosition> positions = const <TwitchWatchPosition>[],
  List<TwitchVod> known = const <TwitchVod>[],
  List<TwitchVod> archives = const <TwitchVod>[],
  Set<String> liveStreamIds = const <String>{},
}) => twitchContinueWatching(
  positions: positions,
  known: <String, TwitchVod>{for (final TwitchVod vod in known) vod.id: vod},
  archives: archives,
  liveStreamIds: liveStreamIds,
);

Iterable<String> _ids(List<TwitchContinueItem> items) =>
    items.map((TwitchContinueItem item) => item.vod.id);

void main() {
  test('positions are the ones saved for Twitch videos, newest first', () {
    final String played = TwitchVideoClient.recording(
      kind: TwitchVideoKind.vod,
      mediaId: '100',
      title: 'Video',
      latencyProfile: 'standard',
      resolve: () => throw UnimplementedError(),
    ).info.id;
    final List<TwitchWatchPosition> positions = twitchWatchPositionsFromPrefs(
      <String, String>{
        ..._saved(played, 60000, 5),
        ..._saved('twitch:vod:200', 90000, 9),
        ..._saved('twitch:vod:300', 30000),
        // Neither videos of Twitch nor places to resume from.
        ..._saved('twitch:clip:Slug', 7000, 8),
        ..._saved('twitch:live:someone', 7000, 8),
        ..._saved('twitch:vod:not-a-number', 7000, 8),
        ..._saved('twitch:vod:400', 0, 8),
        ..._saved('/media/film.mkv', 7000, 8),
      },
    );
    expect(
      positions.map(
        (TwitchWatchPosition p) => (p.videoId, p.positionMs, p.watchedAtMs),
      ),
      <(String, int, int)>[
        ('200', 90000, 9),
        ('100', 60000, 5),
        ('300', 30000, 0),
      ],
    );
  });

  test('videos in progress come first, then the archives not among them', () {
    final List<TwitchContinueItem> items = _merge(
      positions: <TwitchWatchPosition>[
        _position('2', const Duration(minutes: 15)),
        _position('1', const Duration(minutes: 30)),
      ],
      known: <TwitchVod>[_vod('1'), _vod('2')],
      archives: <TwitchVod>[_vod('9'), _vod('1'), _vod('8'), _vod('9')],
    );
    expect(_ids(items), <String>['2', '1', '9', '8']);
    expect(items.map((TwitchContinueItem item) => item.progress), <double?>[
      0.25,
      0.5,
      null,
      null,
    ]);
  });

  test('a video Twitch no longer has is not listed', () {
    final List<TwitchContinueItem> items = _merge(
      positions: <TwitchWatchPosition>[
        _position('gone', const Duration(minutes: 5)),
        _position('1', const Duration(minutes: 5)),
      ],
      known: <TwitchVod>[_vod('1')],
    );
    expect(_ids(items), <String>['1']);
  });

  test('a video watched to its end does not come back as an archive', () {
    final List<TwitchContinueItem> items = _merge(
      positions: <TwitchWatchPosition>[
        _position('1', const Duration(minutes: 58)),
        _position('2', const Duration(minutes: 58)),
      ],
      known: <TwitchVod>[_vod('1')],
      archives: <TwitchVod>[_vod('1'), _vod('2'), _vod('3')],
    );
    expect(_ids(items), <String>['3']);
  });

  test('an archive started long ago shows how far it was watched', () {
    final List<TwitchContinueItem> items = _merge(
      positions: <TwitchWatchPosition>[
        _position('1', const Duration(minutes: 30)),
      ],
      archives: <TwitchVod>[_vod('1')],
    );
    expect(items.single.progress, 0.5);
  });

  test('the recording of a broadcast still going on is left out', () {
    final List<TwitchContinueItem> items = _merge(
      archives: <TwitchVod>[
        _vod('2', streamId: 's2'),
        _vod('1'),
      ],
      liveStreamIds: <String>{'s2'},
    );
    expect(_ids(items), <String>['1']);
  });

  test('an unknown length gives no progress and never counts as finished', () {
    final List<TwitchContinueItem> items = _merge(
      positions: <TwitchWatchPosition>[
        _position('1', const Duration(hours: 9)),
      ],
      known: <TwitchVod>[_vod('1', seconds: 0)],
    );
    expect(items.single.progress, isNull);
  });

  test('both halves of the list are bounded', () {
    final List<TwitchContinueItem> items = _merge(
      positions: <TwitchWatchPosition>[
        for (int i = 0; i < 40; i++)
          _position('$i', const Duration(minutes: 5)),
      ],
      known: <TwitchVod>[for (int i = 0; i < 40; i++) _vod('$i')],
      archives: <TwitchVod>[for (int i = 100; i < 140; i++) _vod('$i')],
    );
    expect(
      items,
      hasLength(kTwitchContinueMaxResumable + kTwitchContinueMaxRecent),
    );
    expect(
      items.where((TwitchContinueItem item) => item.positionMs == 0),
      hasLength(kTwitchContinueMaxRecent),
    );
  });
}
