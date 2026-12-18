import 'dart:io';

import 'package:flutter/foundation.dart' show ValueListenable;
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:fushi/src/media/video/twitch/twitch_live_chat_controller.dart';
import 'package:fushi/src/media/video/video_live_chat_controller.dart';
import 'package:fushi/src/models/app_model.dart';
import 'package:fushi/src/pages/implementations/video_fushi_page.dart';
import 'package:fushi/src/sync/remote_video_client.dart';
import 'package:fushi/src/utils/adaptive/adaptive_widgets.dart';
import 'package:fushi_engine/media/video/video_book_repository.dart';
import 'package:fushi_engine/sync/fushi_library_host_service.dart'
    show RemoteVideoInfo, RemoteVideoStreamUrls;
import 'package:fushi_twitch/fushi_twitch.dart';

Future<void> playTwitchLive(
  BuildContext context, {
  required TwitchClient client,
  required String channel,
  required String title,
  String? broadcasterId,
  String? thumbnail,
  required String latencyProfile,
}) async {
  final AppModel app = ProviderScope.containerOf(
    context,
    listen: false,
  ).read(appProvider);
  final TwitchVideoClient video = TwitchVideoClient(
    channel: channel,
    title: title,
    thumbnail: thumbnail,
    latencyProfile: latencyProfile,
    resolve: () => client.resolve(channel: channel, resolver: 'custom'),
    probe: client.fetchPlaylist,
    chat: client.authenticated && client.auth.scopes.contains('user:read:chat')
        ? (ValueListenable<int?> position) => TwitchLiveChatController(
            transport: ClientChatTransport(client),
            channel: channel,
            position: position,
          )
        : null,
  );
  await Navigator.of(context).push(
    adaptivePageRoute<void>(
      context: context,
      builder: (BuildContext context) => VideoFushiPage.neutralizedRemote(
        info: video.info,
        client: video,
        repo: VideoBookRepository(app.database),
        ownsRemoteClient: true,
      ),
    ),
  );
}

/// One channel per player. The session hub retains ownership of the worker.
final class TwitchVideoClient
    implements
        RemoteVideoClient,
        RemoteVideoStreamHeaders,
        RemoteVideoStreamVariants,
        RemoteVideoPlaybackCapabilities,
        RemoteVideoClientConnections,
        VideoLiveChatSource {
  TwitchVideoClient({
    required String channel,
    required String title,
    String? thumbnail,
    required this.latencyProfile,
    required this.resolve,
    this.probe,
    this.chat,
  }) : info = RemoteVideoInfo(
         id: 'twitch:live:${channel.toLowerCase()}',
         title: title,
         hasCover: thumbnail != null,
         coverUrl: thumbnail,
       );

  final RemoteVideoInfo info;
  final Future<ResolvedPlaybackSource> Function() resolve;
  final Future<HlsPlaylistInfo> Function(String)? probe;
  final VideoLiveChatController Function(ValueListenable<int?>)? chat;
  @override
  VideoLiveChatController? createLiveChat(ValueListenable<int?> position) =>
      chat?.call(position);
  @override
  final String latencyProfile;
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
  bool get isLive => _source?.capabilities.isLive ?? true;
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

  static bool _allowed(String url) {
    final Uri? uri = Uri.tryParse(url);
    return uri != null &&
        uri.scheme == 'https' &&
        uri.host.isNotEmpty &&
        uri.userInfo.isEmpty;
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
    // Refresh on each open/retry. Signed playlist URIs never serve as stable IDs.
    final ResolvedPlaybackSource source = await resolve();
    if (source.recovery.resolver != 'custom' ||
        source.mediaType != 'hls' ||
        !_allowed(source.sourceUri) ||
        source.headers.keys.any(
          (key) => !const {
            'user-agent',
            'referer',
            'origin',
            'accept-language',
          }.contains(key.toLowerCase()),
        )) {
      throw const TwitchException('invalid_source');
    }
    final List<QualityVariant> variants = source.qualityVariants
        .where((v) => _allowed(v.uri))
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
        final HlsPlaylistInfo media = await probe!(uri);
        dvr = media.kind == 'media' && media.isLive && media.supportsDvr;
      } on TwitchException catch (error) {
        if (error.code == 'blocked_by_filter' || error.code == 'cancelled') {
          rethrow;
        }
        // The playable source is still usable without optional DVR metadata.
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
    _variants = const [];
    _source = null;
    _preferred = null;
    _selected = -1;
  }
}
