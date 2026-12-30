import 'dart:async' show TimeoutException, unawaited;
import 'dart:io';

import 'package:flutter/foundation.dart' show ValueListenable;
import 'package:fushi/src/media/video/twitch/twitch_prefs.dart'
    show TwitchPlaybackSource;
import 'package:fushi/src/media/video/video_live_catch_up.dart';
import 'package:fushi/src/media/video/video_live_chat_controller.dart';
import 'package:fushi/src/sync/remote_video_client.dart';
import 'package:fushi_engine/sync/fushi_library_host_service.dart'
    show RemoteVideoInfo, RemoteVideoStreamUrls;
import 'package:fushi_twitch/fushi_twitch.dart';

const Set<String> _kAllowedPlaybackHeaders = <String>{
  'user-agent',
  'referer',
  'origin',
  'accept-language',
};

bool _isAllowedStreamUrl(String url) {
  final Uri? uri = Uri.tryParse(url);
  return uri != null &&
      uri.scheme == 'https' &&
      uri.host.isNotEmpty &&
      uri.userInfo.isEmpty;
}

/// The native resolvers whose answer may be played: the picked proxy or the
/// user's endpoints, and Twitch's own streams. Anything else (the test fixture
/// resolver) is refused.
const Set<String> _kPlayableResolvers = <String>{'custom', 'direct'};

/// Validates a resolved source returned by the native Rust resolver before
/// handing it to libmpv. [mediaTypes] is what the caller can play: HLS for a
/// stream or a video, `mp4` for a clip.
bool isValidTwitchPlaybackSource(
  ResolvedPlaybackSource source, {
  Set<String> mediaTypes = const <String>{'hls'},
}) =>
    _kPlayableResolvers.contains(source.recovery.resolver) &&
    mediaTypes.contains(source.mediaType) &&
    _isAllowedStreamUrl(source.sourceUri) &&
    !source.headers.keys.any(
      (String key) => !_kAllowedPlaybackHeaders.contains(key.toLowerCase()),
    );

/// Segments between where libmpv starts and the end of a live playlist: the
/// `live_start_index` of FFmpeg's HLS demuxer, which `liveMpvLatencyConf` sets for
/// [latencyProfile] and which is three without it.
int twitchLiveStartSegments(String latencyProfile) =>
    latencyProfile == 'low_latency' ? 2 : 3;

/// The speculative entry does not belong to the dated, completed window.
Duration _completedOffset(HlsPlaylistInfo media, String profile) {
  final int count =
      twitchLiveStartSegments(profile) - (media.livePlaylist == null ? 0 : 1);
  return media.segments.reversed
      .take(count)
      .fold(
        Duration.zero,
        (Duration total, HlsSegment segment) => total + segment.duration,
      );
}

/// Where a player that opens [media] now starts in the broadcast, or null when
/// its newest segment has no date.
RemoteVideoLiveTimingHint? _liveTimingOf(
  HlsPlaylistInfo media,
  DateTime fetchedAt, {
  required String latencyProfile,
}) {
  if (!media.isLive || media.segments.isEmpty) return null;
  final HlsSegment last = media.segments.last;
  final DateTime? start = DateTime.tryParse(last.programDateTime ?? '');
  if (start == null) return null;
  return RemoteVideoLiveTimingHint(
    fetchedAt: fetchedAt,
    serverTime: media.serverTime,
    edgeTime: start.add(last.duration),
    startOffset: _completedOffset(media, latencyProfile),
  );
}

/// Reads one playlist; `FushiTwitch.fetchPlaylist` in the app. [timeout] ends
/// the request itself, not only the wait for it.
typedef TwitchPlaylistProbe =
    Future<HlsPlaylistInfo> Function(String url, {Duration? timeout});

/// What a [TwitchVideoClient] plays.
enum TwitchVideoKind {
  /// A live channel (HLS with a live edge).
  live,

  /// A past broadcast: seekable, no live edge.
  vod,

  /// A clip: one MP4 file per quality.
  clip,
}

/// One channel, video or clip per player. The session hub retains ownership of
/// the worker.
final class TwitchVideoClient
    implements
        RemoteVideoClient,
        RemoteVideoStreamHeaders,
        RemoteVideoStreamVariants,
        RemoteVideoStreamNotice,
        RemoteVideoPlaybackCapabilities,
        RemoteVideoLiveStreamMetadata,
        LiveBufferTarget,
        LivePlaylistRecovery,
        RemoteVideoClientConnections,
        VideoLiveChatSource {
  /// [noticeFor] says what the player should tell the viewer about a source it
  /// is playing, or null; it keeps track of what it has said.
  ///
  /// [chat] is required: a live channel always has a chat, which says itself
  /// when it cannot be joined, such as when nobody is signed in. A player
  /// without one would show the layout of a seekable video.
  ///
  /// [playbackSource] is the video source setting the stream is opened with.
  TwitchVideoClient({
    required String channel,
    required String title,
    String? thumbnail,
    required String latencyProfile,
    required Future<ResolvedPlaybackSource> Function() resolve,
    TwitchPlaylistProbe? probe,
    TwitchPlaylistProbe? prefetchProbe,
    required VideoLiveChatController Function(ValueListenable<int?>) chat,
    ResolvedPlaybackSource? initialSource,
    String? Function(ResolvedPlaybackSource source)? noticeFor,
    TwitchPlaybackSource? playbackSource,
  }) : this._(
         kind: TwitchVideoKind.live,
         id: liveId(channel),
         title: title,
         thumbnail: thumbnail,
         latencyProfile: latencyProfile,
         resolve: resolve,
         probe: probe,
         prefetchProbe: prefetchProbe,
         chat: chat,
         initialSource: initialSource,
         noticeFor: noticeFor,
         playbackSource: playbackSource,
       );

  /// A past broadcast ([TwitchVideoKind.vod], [mediaId] is the video id) or a
  /// clip ([TwitchVideoKind.clip], [mediaId] is the clip slug). Neither has a
  /// live chat or a live edge to probe, so [kind] is never
  /// [TwitchVideoKind.live] here. [noticeFor] is as for a live channel.
  TwitchVideoClient.recording({
    required TwitchVideoKind kind,
    required String mediaId,
    required String title,
    String? thumbnail,
    required String latencyProfile,
    required Future<ResolvedPlaybackSource> Function() resolve,
    ResolvedPlaybackSource? initialSource,
    String? Function(ResolvedPlaybackSource source)? noticeFor,
  }) : this._(
         kind: kind,
         id: recordingId(kind, mediaId),
         title: title,
         thumbnail: thumbnail,
         latencyProfile: latencyProfile,
         resolve: resolve,
         probe: null,
         chat: null,
         initialSource: initialSource,
         noticeFor: noticeFor,
       );

  TwitchVideoClient._({
    required this.kind,
    required String id,
    required String title,
    String? thumbnail,
    required this.latencyProfile,
    required this.resolve,
    required this.probe,
    this.prefetchProbe,
    required this.chat,
    ResolvedPlaybackSource? initialSource,
    this.noticeFor,
    this.playbackSource,
  }) : _pendingInitialSource = initialSource,
       info = RemoteVideoInfo(
         id: id,
         title: title,
         hasCover: thumbnail != null,
         coverUrl: thumbnail,
       );

  /// How long the start of a live channel may wait for the media playlist that
  /// only adds a DVR window and the delay.
  static const Duration probeTimeout = Duration(milliseconds: 2500);

  /// The id of the live stream of [channel], as [info] carries it.
  static String liveId(String channel) =>
      'twitch:live:${channel.trim().toLowerCase()}';

  /// The id of a video or a clip, as [info] carries it: where the user stopped
  /// is saved under it.
  static String recordingId(TwitchVideoKind kind, String mediaId) =>
      'twitch:${kind.name}:$mediaId';

  final TwitchVideoKind kind;
  final RemoteVideoInfo info;
  final Future<ResolvedPlaybackSource> Function() resolve;
  final TwitchPlaylistProbe? probe;
  final TwitchPlaylistProbe? prefetchProbe;
  TwitchLivePlaylist? _livePlaylist;
  bool _recoveryRequested = false;
  bool _usingRecoveredPlaylist = false;

  /// Report the route handed to the player without disclosing a signed URL.
  String get livePlaylistRoute => _livePlaylist != null
      ? 'Prefetch'
      : _usingRecoveredPlaylist
      ? 'HLS (refreshed)'
      : 'HLS';

  @override
  bool preparePlaylistRecovery() {
    if (_closed || !isLive || !hasLiveEdge || _recoveryRequested) return false;
    // Keep the old lease until its replacement is ready. A new player load
    // must not enable the same failing speculative route or a reload loop.
    _recoveryRequested = true;
    return true;
  }

  double? _bufferTarget;
  @override
  double? get liveBufferTargetSeconds => _bufferTarget;
  final VideoLiveChatController Function(ValueListenable<int?>)? chat;
  final String? Function(ResolvedPlaybackSource source)? noticeFor;

  /// The video source setting a live stream was opened with.
  final TwitchPlaybackSource? playbackSource;
  @override
  String? takeStreamNotice() {
    final ResolvedPlaybackSource? source = _source;
    return source == null ? null : noticeFor?.call(source);
  }

  @override
  VideoLiveChatController? createLiveChat(ValueListenable<int?> position) =>
      chat?.call(position);
  @override
  final String latencyProfile;
  ResolvedPlaybackSource? _pendingInitialSource;
  ResolvedPlaybackSource? _source;
  List<QualityVariant> _variants = const [];
  QualityVariant? _preferred;
  int _selected = -1;
  int _generation = 0;
  bool _closed = false;
  bool _variantDvr = false;
  DateTime? _expiresAt;
  RemoteVideoLiveTimingHint? _timing;

  @override
  String get remoteLibrarySourceId => info.id;
  @override
  Future<List<RemoteVideoInfo>> listRemoteVideos() async => [info];
  @override
  bool get isLive =>
      _source?.capabilities.isLive ?? kind == TwitchVideoKind.live;
  @override
  bool get canSeek => _source?.capabilities.canSeek == true || supportsDvr;
  @override
  bool get canChangeSpeed => _source?.capabilities.canChangeSpeed ?? false;
  @override
  bool get hasLiveEdge => _source?.capabilities.hasLiveEdge ?? false;
  @override
  bool get supportsDvr =>
      isLive && (_variantDvr || _source?.capabilities.supportsDvr == true);
  @override
  bool get supportsAudioOnly => _variants.any((v) => v.audioOnly);
  @override
  DateTime? get streamExpiresAt => _expiresAt;
  @override
  RemoteVideoLiveTimingHint? get liveTimingHint => _timing;
  @override
  Map<String, String> get httpHeaderFields => _source?.headers ?? const {};
  @override
  List<RemoteVideoStreamVariant> get streamVariants => [
    for (final QualityVariant v in _variants)
      RemoteVideoStreamVariant(
        label: v.audioOnly
            ? 'Audio'
            : v.label.isNotEmpty
            ? v.label
            : '${v.height ?? 0}p',
      ),
  ];
  @override
  int get streamVariantIndex => _selected;
  @override
  set streamVariantIndex(int index) {
    _preferred = _variants[index];
    _selected = index;
  }

  @override
  Future<RemoteVideoStreamUrls> remoteVideoStreamUrls(
    String id, {
    int episodeIndex = 0,
  }) async {
    if (_closed || id != info.id || episodeIndex != 0) {
      throw StateError('Invalid live channel');
    }
    final int generation = ++_generation;
    // Consume a freshly pre-resolved source once; subsequent retries/refreshes
    // always re-resolve through the native core.
    final ResolvedPlaybackSource? initial = _pendingInitialSource;
    _pendingInitialSource = null;
    final ResolvedPlaybackSource source = initial ?? await resolve();
    if (!isValidTwitchPlaybackSource(
      source,
      mediaTypes: kind == TwitchVideoKind.clip
          ? const <String>{'mp4'}
          : const <String>{'hls'},
    )) {
      throw const TwitchException('invalid_source');
    }
    final List<QualityVariant> variants = source.qualityVariants
        .where((QualityVariant v) => _isAllowedStreamUrl(v.uri))
        .toList();
    final QualityVariant? preferred = _preferred;
    int index = preferred == null
        ? -1
        : variants.indexWhere(
            (v) =>
                v.audioOnly == preferred.audioOnly &&
                v.label == preferred.label &&
                v.height == preferred.height &&
                v.bandwidth == preferred.bandwidth,
          );
    if (index < 0 && latencyProfile == 'low_bandwidth') {
      for (int i = 0; i < variants.length; i++) {
        final QualityVariant v = variants[i];
        if (!v.audioOnly &&
            v.bandwidth > 0 &&
            (index < 0 || v.bandwidth < variants[index].bandwidth)) {
          index = i;
        }
      }
    }
    if (index < 0) {
      index = variants.indexWhere((v) => v.isSource && !v.audioOnly);
    }
    if (index < 0) index = variants.indexWhere((v) => !v.audioOnly);
    final String uri = index < 0 ? source.sourceUri : variants[index].uri;
    HlsPlaylistInfo? inspected;
    if (generation != _generation) throw const TwitchException('cancelled');
    // The low-latency probe can add one speculative segment. Keep the
    // original remote URI for all other profiles and header-bearing sources.
    final TwitchPlaylistProbe? inspect =
        !_recoveryRequested &&
            latencyProfile == 'low_latency' &&
            kind == TwitchVideoKind.live &&
            source.capabilities.hasLiveEdge
        ? prefetchProbe ?? probe
        : probe;
    // Master playlists alone cannot establish a DVR window. The native probe
    // cannot send endpoint-specific headers, so skip it when those are needed.
    if (source.isLive &&
        uri != source.sourceUri &&
        inspect != null &&
        source.headers.isEmpty) {
      try {
        // The probe gives up by itself. The timeout here also covers the time
        // that it waits behind other commands.
        final Future<HlsPlaylistInfo> pending = inspect(
          uri,
          timeout: probeTimeout,
        );
        final HlsPlaylistInfo media = await pending.timeout(
          probeTimeout,
          onTimeout: () {
            // A probe queued behind another command can complete after its
            // caller has fallen back to the original address.
            unawaited(
              pending.then<void>(
                (lateMedia) => lateMedia.livePlaylist?.close(),
                onError: (Object _) {},
              ),
            );
            throw TimeoutException('Twitch media playlist');
          },
        );
        if (media.kind == 'media') {
          inspected = media;
        } else {
          media.livePlaylist?.close();
        }
      } on TwitchException catch (error) {
        if (error.code == 'blocked_by_filter' || error.code == 'cancelled') {
          rethrow;
        }
        // The playable source is still usable without optional DVR metadata.
      } on TimeoutException {
        // Never delay libmpv startup waiting on optional DVR metadata.
      }
    }
    if (generation != _generation) {
      inspected?.livePlaylist?.close();
      throw const TwitchException('cancelled');
    }
    _livePlaylist?.close();
    _livePlaylist = inspected?.livePlaylist;
    _usingRecoveredPlaylist = _recoveryRequested;
    _bufferTarget = null;
    if (latencyProfile == 'low_latency' &&
        inspected != null &&
        inspected.segments.isNotEmpty) {
      final Duration offset = _completedOffset(inspected, latencyProfile);
      _bufferTarget = (offset.inMilliseconds / 1000).clamp(1.5, 6.0).toDouble();
    }
    _source = source;
    _variants = variants;
    _selected = index;
    _variantDvr =
        inspected != null && inspected.isLive && inspected.supportsDvr;
    _timing = inspected == null
        ? null
        : _liveTimingOf(
            inspected,
            DateTime.now(),
            latencyProfile: latencyProfile,
          );
    // The source's expiry covers its own address and what signed it, such as a
    // token that only the master playlist needs. A variant that was looked at
    // answers for itself, even when the answer is that it does not say.
    _expiresAt = inspected == null ? source.expiresAt : inspected.expiresAt;
    return RemoteVideoStreamUrls(
      streamUrl: _livePlaylist?.url ?? uri,
      streamIsOriginalContainer: false,
    );
  }

  @override
  Future<({int positionMs, int updatedAtMs})> remoteVideoPosition(
    String id, {
    int episodeIndex = 0,
  }) async => (positionMs: 0, updatedAtMs: 0);
  @override
  Future<void> putRemoteVideoPosition(
    String id,
    int positionMs,
    int updatedAtMs, {
    int episodeIndex = 0,
  }) async {}
  @override
  Future<void> downloadRemoteVideo(
    String id,
    File dest, {
    void Function(double)? onProgress,
    void Function(int, int?)? onBytes,
    Future<void>? cancelSignal,
  }) async => throw UnsupportedError('Live recording');
  @override
  Future<void> getRemoteVideoSubtitle(
    String id,
    File dest, {
    int? embeddedStreamIndex,
    int episodeIndex = 0,
    void Function(double)? onProgress,
  }) async => throw UnsupportedError('No remote subtitles');
  @override
  void close() {
    _closed = true;
    _livePlaylist?.close();
    _livePlaylist = null;
    _bufferTarget = null;
    _generation++;
    _pendingInitialSource = null;
    _variants = const [];
    _source = null;
    _preferred = null;
    _selected = -1;
    _expiresAt = null;
    _timing = null;
  }
}
