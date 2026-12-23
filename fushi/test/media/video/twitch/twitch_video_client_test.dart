import 'package:flutter/foundation.dart' show ValueListenable, ValueNotifier;
import 'package:flutter_test/flutter_test.dart';
import 'package:fushi/src/media/video/mpv_cache_snapshot.dart';
import 'package:fushi/src/media/video/video_live_chat_controller.dart'
    show VideoLiveChatController;
import 'package:fushi/src/media/video/video_player_controller.dart';
import 'package:fushi/src/media/video/video_watch_tracker.dart'
    show shouldPersistStreamPosition;
import 'package:fushi/src/media/video/twitch/twitch_playback_launcher.dart';
import 'package:fushi/src/media/video/twitch/twitch_video_client.dart';
import 'package:fushi_twitch/fushi_twitch.dart';

/// These tests drive the source, not its chat.
VideoLiveChatController _noChat(ValueListenable<int?> position) =>
    throw UnimplementedError();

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
    'the player refuses a speed change and a seek on a live source',
    () async {
      final TwitchVideoClient video = TwitchVideoClient(
        chat: _noChat,
        channel: 'test',
        title: 'Test',
        latencyProfile: 'low_latency',
        resolve: () async => source(),
        probe: (url) async =>
            HlsPlaylistInfo.fromJson({'kind': 'media', 'isLive': true}),
      );
      final VideoPlayerController controller = VideoPlayerController()
        ..mediaCapabilities = video;
      addTearDown(() {
        controller.dispose();
        video.close();
      });
      await video.remoteVideoStreamUrls(video.info.id);
      expect(video.isLive, isTrue);
      await controller.setSpeed(2.0);
      expect(controller.speed, 1.0);
      expect(controller.allowedSeekTarget(1000), isNull);
    },
  );

  test(
    'live master probes selected media, supports DVR independently of rate',
    () async {
      final TwitchVideoClient video = TwitchVideoClient(
        chat: _noChat,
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
    'a load where Twitch took over from a proxy has one notice to give',
    () async {
      String resolver = 'custom';
      final TwitchTakeoverWatch takeover = TwitchTakeoverWatch();
      final TwitchVideoClient video = TwitchVideoClient(
        chat: _noChat,
        channel: 'test',
        title: 'Test',
        latencyProfile: 'standard',
        resolve: () async => source(resolver: resolver),
        noticeFor: (ResolvedPlaybackSource resolved) =>
            takeover.observe(resolved, asksProxiesFirst: true)
            ? 'taken over'
            : null,
      );
      expect(video.takeStreamNotice(), isNull, reason: 'nothing loaded yet');
      await video.remoteVideoStreamUrls(video.info.id);
      expect(video.takeStreamNotice(), isNull);
      resolver = 'direct';
      await video.remoteVideoStreamUrls(video.info.id);
      expect(video.takeStreamNotice(), 'taken over');
      await video.remoteVideoStreamUrls(video.info.id);
      expect(video.takeStreamNotice(), isNull);
      video.close();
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
          chat: _noChat,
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
        chat: _noChat,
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

  group("videos and clips from Twitch's own streams", () {
    ResolvedPlaybackSource recording({
      required String mediaType,
      required bool live,
      String resolver = 'direct',
      List<String> uris = const <String>[],
    }) => ResolvedPlaybackSource.fromJson({
      'sourceUri': uris.isEmpty
          ? 'https://example.org/master.m3u8'
          : uris.first,
      'mediaType': mediaType,
      'recoveryMetadata': {'resolver': resolver},
      'headers': <String, String>{},
      'isLive': live,
      'capabilities': {
        'isLive': live,
        'canSeek': !live,
        'canChangeSpeed': !live,
        'hasLiveEdge': live,
      },
      'qualityVariants': [
        for (final (int index, String uri) in uris.indexed)
          {
            'label': index == 0 ? '720p60' : '480p',
            'height': index == 0 ? 720 : 480,
            'bandwidth': index == 0 ? 5000000 : 2000000,
            'uri': uri,
            'isSource': index == 0,
            'audioOnly': false,
          },
      ],
    });

    test('a video is seekable, has no live edge and no chat', () async {
      final TwitchVideoClient video = TwitchVideoClient.recording(
        kind: TwitchVideoKind.vod,
        mediaId: '123456',
        title: 'Past broadcast',
        latencyProfile: 'standard',
        resolve: () async => recording(
          mediaType: 'hls',
          live: false,
          uris: const <String>[
            'https://example.org/720.m3u8',
            'https://example.org/480.m3u8',
          ],
        ),
      );
      expect(video.info.id, 'twitch:vod:123456');
      expect(video.isLive, isFalse, reason: 'known before the first resolve');
      expect(video.createLiveChat(ValueNotifier<int?>(0)), isNull);
      expect(
        (await video.remoteVideoStreamUrls(video.info.id)).streamUrl,
        endsWith('/720.m3u8'),
      );
      expect(video.isLive, isFalse);
      expect(video.canSeek, isTrue);
      expect(video.canChangeSpeed, isTrue);
      expect(video.hasLiveEdge, isFalse);
      expect(video.supportsDvr, isFalse);
      video.close();
    });

    test('a clip plays one of its signed files and keeps the case of its '
        'slug', () async {
      final TwitchVideoClient video = TwitchVideoClient.recording(
        kind: TwitchVideoKind.clip,
        mediaId: 'FunnyClip-AbC',
        title: 'A clip',
        latencyProfile: 'standard',
        resolve: () async => recording(
          mediaType: 'mp4',
          live: false,
          uris: const <String>[
            'https://example.org/clip-720.mp4',
            'https://example.org/clip-480.mp4',
          ],
        ),
      );
      expect(video.info.id, 'twitch:clip:FunnyClip-AbC');
      expect(
        (await video.remoteVideoStreamUrls(video.info.id)).streamUrl,
        endsWith('/clip-720.mp4'),
      );
      expect(video.streamVariants, hasLength(2));
      video.streamVariantIndex = 1;
      expect(
        (await video.remoteVideoStreamUrls(video.info.id)).streamUrl,
        endsWith('/clip-480.mp4'),
        reason: 'the chosen quality is kept across a refresh',
      );
      video.close();
    });

    test('only the media a kind can play is accepted', () async {
      // A clip is a file: an HLS answer is refused, and a stream or a video
      // refuses a file.
      final Map<TwitchVideoKind, ResolvedPlaybackSource> wrong = {
        TwitchVideoKind.clip: recording(mediaType: 'hls', live: false),
        TwitchVideoKind.vod: recording(
          mediaType: 'mp4',
          live: false,
          uris: const <String>['https://example.org/a.mp4'],
        ),
      };
      for (final MapEntry<TwitchVideoKind, ResolvedPlaybackSource> entry
          in wrong.entries) {
        final TwitchVideoClient video = TwitchVideoClient.recording(
          kind: entry.key,
          mediaId: 'x1',
          title: 'x',
          latencyProfile: 'standard',
          resolve: () async => entry.value,
        );
        await expectLater(
          video.remoteVideoStreamUrls(video.info.id),
          throwsA(
            isA<TwitchException>().having(
              (TwitchException e) => e.code,
              'code',
              'invalid_source',
            ),
          ),
          reason: entry.key.name,
        );
        video.close();
      }
    });

    test('a live channel keeps its own id and its live defaults', () {
      final TwitchVideoClient video = TwitchVideoClient(
        chat: _noChat,
        channel: 'SomeChannel',
        title: 'Live',
        latencyProfile: 'standard',
        resolve: () async => source(),
      );
      expect(video.info.id, 'twitch:live:somechannel');
      expect(video.isLive, isTrue);
      video.close();
    });
  });
}
