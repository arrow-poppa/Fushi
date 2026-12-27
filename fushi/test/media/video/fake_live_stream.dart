/// Test doubles of a live stream in play, for the mini-player and for whatever
/// has to make room for it: a real controller on a stand-in player, so that no
/// test loads libmpv.
library;

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fushi/src/media/video/video_live_chat_controller.dart';
import 'package:fushi/src/media/video/video_live_mini_player.dart';
import 'package:fushi/src/media/video/video_player_controller.dart';
import 'package:fushi/src/sync/remote_video_client.dart';
import 'package:fushi_engine/sync/fushi_library_host_service.dart'
    show RemoteVideoInfo, RemoteVideoStreamUrls;
import 'package:media_kit/media_kit.dart';

/// The address a [FakeLiveStream] plays, and the one it gets when it asks again.
const String kFakeLiveAddress = 'http://video.example:8080/live.m3u8';
const String kFakeRenewedAddress = 'http://video.example:8080/renewed.m3u8';

/// The player below the controller. It does what it is told at once.
final class FakeLiveMpv extends PlatformPlayer {
  FakeLiveMpv() : super(configuration: const PlayerConfiguration());

  /// What the controller asked for, in order.
  final List<String> calls = <String>[];
  final List<Media> opened = <Media>[];
  bool disposed = false;

  void emit({
    bool? playing,
    bool? buffering,
    bool? completed,
    Duration? position,
  }) {
    state = state.copyWith(
      playing: playing,
      buffering: buffering,
      completed: completed,
      position: position,
    );
    if (playing != null) playingController.add(playing);
    if (buffering != null) bufferingController.add(buffering);
    if (completed != null) completedController.add(completed);
    if (position != null) positionController.add(position);
  }

  @override
  Future<void> open(Playable playable, {bool play = true}) async {
    calls.add('open');
    opened.add(playable as Media);
    emit(playing: play, position: Duration.zero, completed: false);
  }

  @override
  Future<void> play() async {
    calls.add('play');
    emit(playing: true);
  }

  @override
  Future<void> pause() async {
    calls.add('pause');
    emit(playing: false);
  }

  Future<void> setProperty(String property, String value) async {
    calls.add('$property=$value');
  }

  Future<int> setPropertyWithResult(String property, String value) async => 0;

  @override
  Future<void> dispose() async {
    disposed = true;
    await super.dispose();
  }
}

/// The source of the stream.
final class FakeLiveClient extends Fake
    implements
        RemoteVideoClient,
        RemoteVideoStreamHeaders,
        RemoteVideoLiveStreamMetadata,
        RemoteVideoClientConnections {
  /// The ids it was asked for an address of.
  final List<String> asked = <String>[];

  /// Answers the next requests in place of [kFakeRenewedAddress].
  Future<String> Function()? answer;
  bool closed = false;

  @override
  DateTime? streamExpiresAt;

  @override
  RemoteVideoLiveTimingHint? get liveTimingHint => null;

  @override
  Map<String, String> get httpHeaderFields => const <String, String>{
    'Referer': 'https://player.example/',
  };

  @override
  Future<RemoteVideoStreamUrls> remoteVideoStreamUrls(
    String id, {
    int episodeIndex = 0,
  }) async {
    asked.add(id);
    return RemoteVideoStreamUrls(
      streamUrl:
          await (answer?.call() ?? Future<String>.value(kFakeRenewedAddress)),
    );
  }

  @override
  void close() => closed = true;
}

/// The chat, which only has to be there and to be left once.
final class FakeLiveChat extends VideoLiveChatController {
  bool disposed = false;

  @override
  final ValueNotifier<int?> position = ValueNotifier<int?>(0);
  @override
  String get videoId => 'fake:live';
  @override
  List<LiveChatEntry> get messages => const <LiveChatEntry>[];
  @override
  LiveChatStatus get status => LiveChatStatus.ready;
  @override
  bool get probeFailed => false;
  @override
  int get positionMs => 0;
  @override
  bool get realtime => true;
  @override
  void attachViewer() {}
  @override
  void detachViewer() {}
  @override
  void retry() {}

  @override
  void dispose() {
    disposed = true;
    position.dispose();
    super.dispose();
  }
}

final class _Live implements RemoteVideoPlaybackCapabilities {
  const _Live();

  @override
  bool get isLive => true;
  @override
  bool get hasLiveEdge => true;
  @override
  bool get canSeek => true;
  @override
  bool get canChangeSpeed => true;
  @override
  bool get supportsDvr => true;
  @override
  bool get supportsAudioOnly => false;
  @override
  String get latencyProfile => 'normal';
}

/// A stream that plays, as its page hands it over in [session].
///
/// The controller has a timer of its own, so a widget test has to end every
/// stream before it is over: with the manager's `close`, or with [dispose].
final class FakeLiveStream {
  FakeLiveStream([this.id = 'fake:live:alpha']) {
    controller = VideoPlayerController()
      ..mediaCapabilities = const _Live()
      ..debugAttachPlaybackStreamsForTesting(Player(platformPlayer: mpv))
      ..debugSetOpenedMediaForTesting(kFakeLiveAddress);
    mpv.emit(playing: true, position: const Duration(seconds: 40));
  }

  final String id;
  final FakeLiveMpv mpv = FakeLiveMpv();
  final FakeLiveClient client = FakeLiveClient();
  final FakeLiveChat chat = FakeLiveChat();
  late final VideoPlayerController controller;

  /// Where the page of the stream was opened again.
  final List<NavigatorState> reopenedOn = <NavigatorState>[];

  late final VideoLiveMiniPlayerSession session = VideoLiveMiniPlayerSession(
    controller: controller,
    info: RemoteVideoInfo(id: id, title: 'Alpha plays'),
    client: client,
    liveChat: chat,
    title: 'Alpha plays',
    chatVisible: true,
    openPage: (NavigatorState navigator, VideoLiveMiniPlayerSession _) =>
        reopenedOn.add(navigator),
  );

  /// Whether every part of the stream was let go of.
  bool get ended => mpv.disposed && client.closed && chat.disposed;

  /// Ends a stream that nobody holds any more.
  void dispose() {
    if (!mpv.disposed) controller.dispose();
    if (!chat.disposed) chat.dispose();
  }
}
