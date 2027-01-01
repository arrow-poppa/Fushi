import 'package:flutter/foundation.dart' show ValueListenable, ValueNotifier;
import 'package:flutter_test/flutter_test.dart';
import 'package:fushi/src/media/video/mpv_cache_snapshot.dart';
import 'package:fushi/src/media/video/video_live_catch_up.dart'
    show liveCompletedSegments;
import 'package:fushi/src/media/video/video_live_chat_controller.dart'
    show VideoLiveChatController;
import 'package:fushi/src/media/video/video_mpv_config.dart'
    show liveMpvLatencyConf;
import 'package:fushi/src/media/video/video_player_controller.dart';
import 'package:fushi/src/media/video/video_watch_tracker.dart'
    show shouldPersistStreamPosition;
import 'package:fushi/src/media/video/twitch/twitch_playback_launcher.dart';
import 'package:fushi/src/media/video/twitch/twitch_prefs.dart';
import 'package:fushi/src/media/video/twitch/twitch_video_client.dart';
import 'package:fushi/src/sync/remote_video_client.dart'
    show RemoteVideoLiveTimingHint;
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
        probe: (url, {timeout}) async =>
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
        probe: (url, {timeout}) async => HlsPlaylistInfo.fromJson({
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
          probe: (_, {timeout}) async =>
              throw const TwitchException('blocked_by_filter'),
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

  group('what a live channel says about the stream it handed out', () {
    final DateTime signedUntil = DateTime.utc(2030);
    final DateTime playlistUntil = DateTime.utc(2030, 1, 2);

    ResolvedPlaybackSource signed({bool variants = true}) =>
        ResolvedPlaybackSource.fromJson({
          'sourceUri': 'https://example.org/master.m3u8',
          'mediaType': 'hls',
          'recoveryMetadata': {'resolver': 'direct'},
          'expiresAtMs': signedUntil.millisecondsSinceEpoch,
          'isLive': true,
          'capabilities': {'isLive': true, 'hasLiveEdge': true},
          'qualityVariants': [
            if (variants)
              {
                'label': '720p60',
                'height': 720,
                'bandwidth': 3000000,
                'uri': 'https://example.org/720.m3u8',
                'isSource': true,
                'audioOnly': false,
              },
          ],
        });

    /// Fifteen two-second segments under a target duration of six, as Twitch
    /// writes them. The newest one ends at [edge].
    HlsPlaylistInfo playlist({
      required DateTime? edge,
      DateTime? serverTime,
      DateTime? expiresAt,
      bool live = true,
    }) => HlsPlaylistInfo.fromJson({
      'kind': 'media',
      'isLive': live,
      'targetDurationSecs': 6.0,
      'liveEdgeHoldbackSecs': 18.0,
      if (serverTime != null)
        'serverTimeSecs': serverTime.millisecondsSinceEpoch / 1000,
      if (expiresAt != null) 'expiresAtMs': expiresAt.millisecondsSinceEpoch,
      'segments': [
        for (int i = 15; i > 0; i--)
          {
            'uri': 'https://example.org/$i.ts',
            'durationSecs': 2.0,
            if (edge != null)
              'programDateTime': edge
                  .subtract(Duration(seconds: 2 * i))
                  .toUtc()
                  .toIso8601String(),
          },
      ],
    });

    Future<TwitchVideoClient> opened(
      TwitchPlaylistProbe probe, {
      ResolvedPlaybackSource? resolved,
      String latencyProfile = 'standard',
    }) async {
      final TwitchVideoClient video = TwitchVideoClient(
        chat: _noChat,
        channel: 'test',
        title: 'Test',
        latencyProfile: latencyProfile,
        resolve: () async => resolved ?? signed(),
        probe: probe,
      );
      addTearDown(video.close);
      await video.remoteVideoStreamUrls(video.info.id);
      return video;
    }

    test(
      'prefetch changes only the low latency URL and counts completed time',
      () async {
        int releases = 0;
        int probes = 0;
        const String local = 'http://127.0.0.1:1234/test/live.m3u8';
        for (final profile in ['standard', 'low_bandwidth', 'low_latency']) {
          final video = TwitchVideoClient(
            chat: _noChat,
            channel: 'test',
            title: 'Test',
            latencyProfile: profile,
            resolve: () async => signed(),
            probe: (url, {timeout}) async => playlist(edge: DateTime.utc(2030)),
            prefetchProbe: (url, {timeout}) async {
              probes++;
              return HlsPlaylistInfo.fromJson(
                {
                  'kind': 'media',
                  'isLive': true,
                  'supportsDvr': true,
                  'segments': [
                    {'durationSecs': 2.0},
                    {
                      'durationSecs': 1.9,
                      'programDateTime': '2030-01-01T00:00:00Z',
                    },
                  ],
                },
                livePlaylist: TwitchLivePlaylist(local, () {
                  releases++;
                }),
              );
            },
          );
          final opened = await video.remoteVideoStreamUrls(video.info.id);
          if (profile == 'low_latency') {
            expect(opened.streamUrl, local);
            expect(video.supportsDvr, isTrue);
            expect(
              video.liveTimingHint!.startOffset,
              const Duration(milliseconds: 3900),
            );
            expect(video.liveBufferTargetSeconds, 3.9);
            expect(video.hasPrefetchSegment, isTrue);
            await video.remoteVideoStreamUrls(video.info.id);
            expect(releases, 1);
          } else {
            expect(opened.streamUrl, 'https://example.org/720.m3u8');
            expect(video.liveBufferTargetSeconds, isNull);
          }
          video.close();
          video.close();
        }
        expect(probes, 2);
        expect(releases, 2);
      },
    );

    test(
      'one fresh address bypasses the stalled prefetch route for this session',
      () async {
        int resolves = 0;
        int releases = 0;
        int prefetches = 0;
        const String local = 'http://127.0.0.1:1234/test/live.m3u8';
        final TwitchVideoClient video = TwitchVideoClient(
          chat: _noChat,
          channel: 'test',
          title: 'Test',
          latencyProfile: kTwitchLatencyLow,
          initialSource: signed(),
          resolve: () async {
            resolves++;
            return signed();
          },
          probe: (_, {timeout}) async => playlist(edge: DateTime.utc(2030)),
          prefetchProbe: (_, {timeout}) async {
            prefetches++;
            return HlsPlaylistInfo.fromJson(
              {'kind': 'media', 'isLive': true},
              livePlaylist: TwitchLivePlaylist(local, () {
                releases++;
              }),
            );
          },
        );
        addTearDown(video.close);
        expect(
          (await video.remoteVideoStreamUrls(video.info.id)).streamUrl,
          local,
        );
        String config() => liveMpvLatencyConf(
          video.latencyProfile,
          hasPrefetchSegment: video.hasPrefetchSegment,
        );
        expect(config(), contains('live_start_index=-3\n'));
        expect(video.livePlaylistRoute, 'Prefetch');
        video.streamVariantIndex = 0;
        expect(video.preparePlaylistRecovery(), isTrue);
        expect(video.preparePlaylistRecovery(), isFalse);
        expect(releases, 0);
        final renewed = await video.remoteVideoStreamUrls(video.info.id);
        expect(renewed.streamUrl, 'https://example.org/720.m3u8');
        expect(video.livePlaylistRoute, 'HLS (refreshed)');
        expect(config(), contains('live_start_index=-2\n'));
        expect(video.liveBufferTargetSeconds, 4);
        expect(video.liveTimingHint!.startOffset, const Duration(seconds: 4));
        expect(resolves, 1);
        expect(prefetches, 1);
        expect(releases, 1);
        expect(video.preparePlaylistRecovery(), isFalse);
        await video.remoteVideoStreamUrls(video.info.id);
        expect(prefetches, 1);
        expect(releases, 1);
      },
    );

    test(
      'short playlists retain real timing but protect the buffer target',
      () async {
        final video = await opened(
          (_, {timeout}) async => HlsPlaylistInfo.fromJson({
            'kind': 'media',
            'isLive': true,
            'segments': [
              {'durationSecs': 1.0, 'programDateTime': '2030-01-01T00:00:00Z'},
            ],
          }),
          latencyProfile: kTwitchLatencyLow,
        );
        expect(video.liveTimingHint!.startOffset, const Duration(seconds: 1));
        expect(video.liveBufferTargetSeconds, 3);
      },
    );

    test('plain HLS also renews only once', () async {
      final TwitchVideoClient video = await opened(
        (_, {timeout}) async => playlist(edge: DateTime.utc(2030)),
      );
      expect(video.livePlaylistRoute, 'HLS');
      expect(video.preparePlaylistRecovery(), isTrue);
      await video.remoteVideoStreamUrls(video.info.id);
      expect(video.livePlaylistRoute, 'HLS (refreshed)');
      expect(video.preparePlaylistRecovery(), isFalse);
    });

    test('the delay comes from the playlist, dated by one clock', () async {
      // The device's clock is years away from the server's here.
      final DateTime edge = DateTime.utc(2040, 1, 1, 12);
      final TwitchVideoClient video = await opened(
        (_, {timeout}) async => playlist(
          edge: edge,
          serverTime: edge.add(const Duration(milliseconds: 1500)),
        ),
      );
      final RemoteVideoLiveTimingHint hint = video.liveTimingHint!;
      expect(hint.edgeTime, edge);
      // The last three segments, not three target durations.
      expect(hint.startOffset, const Duration(seconds: 6));
      expect(hint.startDelay, const Duration(milliseconds: 7500));
    });

    test('low latency starts two segments before the edge', () async {
      final DateTime edge = DateTime.utc(2040);
      for (final (String profile, int seconds) in <(String, int)>[
        (kTwitchLatencyLow, 4),
        (kTwitchLatencyLowBandwidth, 6),
        (kTwitchLatencyStandard, 6),
      ]) {
        final TwitchVideoClient video = await opened(
          (_, {timeout}) async => playlist(edge: edge, serverTime: edge),
          latencyProfile: profile,
        );
        expect(
          video.liveTimingHint!.startOffset,
          Duration(seconds: seconds),
          reason: profile,
        );
      }
    });

    test('the delay counts from where the player is told to start', () {
      expect(
        liveMpvLatencyConf(kTwitchLatencyLow),
        contains(
          'live_start_index=-${liveCompletedSegments(kTwitchLatencyLow)}\n',
        ),
      );
      for (final String profile in <String>[
        kTwitchLatencyStandard,
        kTwitchLatencyLowBandwidth,
      ]) {
        // FFmpeg's own default.
        expect(liveCompletedSegments(profile), 3);
        expect(
          liveMpvLatencyConf(profile),
          isNot(contains('live_start_index')),
        );
      }
    });

    test('without a server clock the device clock dates the edge', () async {
      final TwitchVideoClient video = await opened(
        (_, {timeout}) async =>
            playlist(edge: DateTime.now().subtract(const Duration(seconds: 4))),
      );
      final RemoteVideoLiveTimingHint hint = video.liveTimingHint!;
      expect(hint.serverTime, isNull);
      expect(
        hint.startDelay!.inMilliseconds,
        inInclusiveRange(9900, 12000),
        reason: 'four seconds and three segments',
      );
    });

    test('a clock that cannot be right gives no delay', () {
      final DateTime edge = DateTime.utc(2030);
      Duration? delay(Duration lag) => RemoteVideoLiveTimingHint(
        fetchedAt: edge.add(lag),
        edgeTime: edge,
        startOffset: const Duration(seconds: 6),
      ).startDelay;
      expect(delay(const Duration(seconds: -3)), isNull);
      expect(delay(const Duration(seconds: 121)), isNull);
      // A little early is the newest segment still being written.
      expect(delay(const Duration(seconds: -1)), const Duration(seconds: 6));
      expect(delay(const Duration(seconds: 120)), const Duration(seconds: 126));
    });

    test('undated segments and a playlist that ended give no hint', () async {
      expect(
        (await opened(
          (_, {timeout}) async => playlist(edge: null),
        )).liveTimingHint,
        isNull,
      );
      expect(
        (await opened(
          (_, {timeout}) async => playlist(edge: DateTime.now(), live: false),
        )).liveTimingHint,
        isNull,
      );
    });

    test('the expiry is that of the address being played', () async {
      // The token only signs the master playlist: a variant in play outlives it.
      expect(
        (await opened(
          (_, {timeout}) async =>
              playlist(edge: null, expiresAt: playlistUntil),
        )).streamExpiresAt,
        playlistUntil,
      );
      expect(
        (await opened(
          (_, {timeout}) async => playlist(edge: null),
        )).streamExpiresAt,
        isNull,
        reason: 'the variant was looked at and does not say',
      );
      expect(
        (await opened(
          (_, {timeout}) async =>
              playlist(edge: null, expiresAt: playlistUntil),
          resolved: signed(variants: false),
        )).streamExpiresAt,
        signedUntil,
        reason: 'the master itself is played',
      );
      expect(
        (await opened(
          (_, {timeout}) async => throw const TwitchException('timeout'),
        )).streamExpiresAt,
        signedUntil,
        reason: 'the variant could not be looked at',
      );
    });

    test('the request ends when the player stops waiting for it', () async {
      Duration? asked;
      await opened((_, {timeout}) async {
        asked = timeout;
        return playlist(edge: null);
      });
      expect(asked, TwitchVideoClient.probeTimeout);
      expect(asked, const Duration(milliseconds: 2500));
    });

    test('a refresh replaces both and closing drops them', () async {
      HlsPlaylistInfo answer = playlist(
        edge: DateTime.now(),
        expiresAt: playlistUntil,
      );
      final TwitchVideoClient video = await opened(
        (_, {timeout}) async => answer,
      );
      expect(video.liveTimingHint, isNotNull);
      expect(video.streamExpiresAt, playlistUntil);
      answer = playlist(edge: null);
      await video.remoteVideoStreamUrls(video.info.id);
      expect(video.liveTimingHint, isNull);
      expect(video.streamExpiresAt, isNull);
      answer = playlist(edge: DateTime.now(), expiresAt: playlistUntil);
      await video.remoteVideoStreamUrls(video.info.id);
      video.close();
      expect(video.liveTimingHint, isNull);
      expect(video.streamExpiresAt, isNull);
    });
  });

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
        playbackSource: TwitchPlaybackSource.officialPlayer,
        resolve: () async => source(),
      );
      expect(video.info.id, 'twitch:live:somechannel');
      expect(video.info.id, TwitchVideoClient.liveId(' SomeChannel '));
      expect(video.playbackSource, TwitchPlaybackSource.officialPlayer);
      expect(video.isLive, isTrue);
      video.close();
    });
  });
}
