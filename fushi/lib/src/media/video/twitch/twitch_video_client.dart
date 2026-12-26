import 'dart:async' show TimeoutException;
import 'dart:io';

import 'package:flutter/foundation.dart' show ValueListenable;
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
        RemoteVideoClientConnections,
        VideoLiveChatSource {
  /// [noticeFor] says what the player should tell the viewer about a source it
  /// is playing, or null; it keeps track of what it has said.
  ///
  /// [chat] is required: a live channel always has a chat, which says itself
  /// when it cannot be joined, such as when nobody is signed in. A player
  /// without one would show the layout of a seekable video.
  TwitchVideoClient({
    required String channel,
    required String title,
    String? thumbnail,
    required String latencyProfile,
    required Future<ResolvedPlaybackSource> Function() resolve,
    Future<HlsPlaylistInfo> Function(String)? probe,
    required VideoLiveChatController Function(ValueListenable<int?>) chat,
    ResolvedPlaybackSource? initialSource,
    String? Function(ResolvedPlaybackSource source)? noticeFor,
  }) : this._(
         kind: TwitchVideoKind.live,
         id: 'twitch:live:${channel.toLowerCase()}',
         title: title,
         thumbnail: thumbnail,
         latencyProfile: latencyProfile,
         resolve: resolve,
         probe: probe,
         chat: chat,
         initialSource: initialSource,
         noticeFor: noticeFor,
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
         id: 'twitch:${kind.name}:$mediaId',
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
    required this.chat,
    ResolvedPlaybackSource? initialSource,
    this.noticeFor,
  }) : _pendingInitialSource = initialSource,
       info = RemoteVideoInfo(
         id: id,
         title: title,
         hasCover: thumbnail != null,
         coverUrl: thumbnail,
       );

  final TwitchVideoKind kind;
  final RemoteVideoInfo info;
  final Future<ResolvedPlaybackSource> Function() resolve;
  final Future<HlsPlaylistInfo> Function(String)? probe;
  final VideoLiveChatController Function(ValueListenable<int?>)? chat;
  final String? Function(ResolvedPlaybackSource source)? noticeFor;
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
    bool dvr = false;
    if (generation != _generation) throw const TwitchException('cancelled');
    // Master playlists alone cannot establish a DVR window. The native probe
    // cannot send endpoint-specific headers, so skip it when those are needed.
    if (source.isLive &&
        uri != source.sourceUri &&
        probe != null &&
        source.headers.isEmpty) {
      try {
        final HlsPlaylistInfo media = await probe!(
          uri,
        ).timeout(const Duration(milliseconds: 2500));
        dvr = media.kind == 'media' && media.isLive && media.supportsDvr;
      } on TwitchException catch (error) {
        if (error.code == 'blocked_by_filter' || error.code == 'cancelled') {
          rethrow;
        }
        // The playable source is still usable without optional DVR metadata.
      } on TimeoutException {
        // Never delay libmpv startup waiting on optional DVR metadata.
      }
    }
    if (generation != _generation) throw const TwitchException('cancelled');
    _source = source;
    _variants = variants;
    _selected = index;
    _variantDvr = dvr;
    return RemoteVideoStreamUrls(
      streamUrl: uri,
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
    _generation++;
    _pendingInitialSource = null;
    _variants = const [];
    _source = null;
    _preferred = null;
    _selected = -1;
  }
}
