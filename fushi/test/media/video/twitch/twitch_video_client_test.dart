import 'package:flutter_test/flutter_test.dart';
import 'package:fushi/src/media/video/mpv_cache_snapshot.dart';
import 'package:fushi/src/media/video/video_watch_tracker.dart'
    show shouldPersistStreamPosition;
import 'package:fushi/src/media/video/twitch/twitch_video_client.dart';
import 'package:fushi_twitch/fushi_twitch.dart';

void main() {
  test(
    'DVR targets stay within mpv ranges including gaps and expired windows',
    () {
      final ranges = parseMpvSeekableRanges(
        '{"seekable-ranges":[{"start":60.0002,"end":79.99},{"start":90,"end":110}]}',
      );
      expect(nearestDvrTargetMs([], 1000), isNull);
      expect(nearestDvrTargetMs(ranges, 0), 60001);
      expect(nearestDvrTargetMs(ranges, 81000), 79990);
      expect(nearestDvrTargetMs(ranges, 88000), 90000);
      expect(nearestDvrTargetMs(ranges, 99001), 99001);
      expect(nearestDvrTargetMs(ranges, 120000), 110000);
    },
  );
  ResolvedPlaybackSource source({
    String resolver = 'custom',
    bool unsafe = false,
  }) => ResolvedPlaybackSource.fromJson({
    'sourceUri': 'https://example.org/master.m3u8',
    'mediaType': 'hls',
    'recoveryMetadata': {'resolver': resolver},
    'headers': unsafe ? {'cookie': 'invalid'} : {},
    'isLive': true,
    'capabilities': {'isLive': true, 'hasLiveEdge': true},
    'qualityVariants': [
      for (final int height in [1080, 360, 0])
        {
          'label': '$height',
          'height': height,
          'bandwidth': height * 1000,
          'uri': 'https://example.org/$height.m3u8',
          'isSource': height == 1080,
          'audioOnly': height == 0,
        },
    ],
  });

  test(
    'live master probes selected media, supports DVR independently of rate',
    () async {
      final TwitchVideoClient video = TwitchVideoClient(
        channel: 'test',
        title: 'Test',
        latencyProfile: 'low_bandwidth',
        resolve: () async => source(),
        probe: (url) async => HlsPlaylistInfo.fromJson({
          'kind': 'media',
          'isLive': true,
          'supportsDvr': true,
        }),
      );
      expect(video.canSeek, isFalse);
      expect(
        (await video.remoteVideoStreamUrls(video.info.id)).streamUrl,
        endsWith('/360.m3u8'),
      );
      expect(video.supportsDvr, isTrue);
      expect(video.canSeek, isTrue);
      expect(
        shouldPersistStreamPosition(
          isLiveChannel: false,
          confirmedLive: video.isLive,
          durationMs: 60000,
        ),
        isFalse,
      );
      expect(video.canChangeSpeed, isFalse);
      expect(video.supportsAudioOnly, isTrue);
      video.streamVariantIndex = 2;
      expect(
        (await video.remoteVideoStreamUrls(video.info.id)).streamUrl,
        endsWith('/0.m3u8'),
      );
      video.close();
      await expectLater(
        video.remoteVideoStreamUrls(video.info.id),
        throwsStateError,
      );
    },
  );

  test(
    'fixtures, credential headers and blocked variants fail closed',
    () async {
      for (final value in [
        source(resolver: 'fixture'),
        source(unsafe: true),
        source(),
      ]) {
        final TwitchVideoClient video = TwitchVideoClient(
          channel: 'test',
          title: 'Test',
          latencyProfile: 'standard',
          resolve: () async => value,
          probe: (_) async => throw const TwitchException('blocked_by_filter'),
        );
        await expectLater(
          video.remoteVideoStreamUrls(video.info.id),
          throwsA(isA<TwitchException>()),
        );
        expect(video.httpHeaderFields, isEmpty);
        video.close();
      }
    },
  );

  test(
    'initialSource is consumed once without duplicating the first resolve call',
    () async {
      int calls = 0;
      final TwitchVideoClient video = TwitchVideoClient(
        channel: 'test',
        title: 'Test',
        latencyProfile: 'standard',
        initialSource: source(),
        resolve: () async {
          calls++;
          return source();
        },
      );
      expect(
        (await video.remoteVideoStreamUrls(video.info.id)).streamUrl,
        endsWith('/1080.m3u8'),
      );
      expect(calls, 0);
      // A subsequent refresh always calls resolve fresh.
      await video.remoteVideoStreamUrls(video.info.id);
      expect(calls, 1);
      video.close();
    },
  );
}
