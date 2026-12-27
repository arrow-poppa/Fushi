/// Test doubles shared by the Twitch preview, Live tab and Clips pager tests:
/// a player engine that shows its first frame (or fails) when the test says
/// so, so no test loads libmpv.
library;

import 'dart:async';

import 'package:fushi/src/media/video/twitch/twitch_inline_preview.dart';
import 'package:fushi/src/media/video/video_live_mini_player.dart';
import 'package:fushi_twitch/fushi_twitch.dart';
import 'package:material_ui/material_ui.dart';

/// A resolved source whose master playlist is [uri].
ResolvedPlaybackSource previewSource(
  String uri, {
  List<Map<String, Object?>> variants = const <Map<String, Object?>>[],
}) => ResolvedPlaybackSource.fromJson(<String, Object?>{
  'sourceUri': uri,
  'mediaType': 'hls',
  'isLive': true,
  'headers': <String, Object?>{'Referer': 'https://player.example/'},
  'qualityVariants': variants,
});

/// A quality variant of [height] lines.
Map<String, Object?> previewVariant(
  int height, {
  bool audioOnly = false,
  String? uri,
}) => <String, Object?>{
  'label': '${height}p',
  'height': height,
  'bandwidth': height * 1000,
  'uri': uri ?? 'https://media.example/$height.m3u8',
  'isSource': false,
  'audioOnly': audioOnly,
};

/// The key of the video the fake engine draws.
const ValueKey<String> kFakeVideoKey = ValueKey<String>('fake-video');

/// An engine that starts when [firstFrame] completes and fails when it
/// completes with an error.
final class FakePreviewEngine implements TwitchPreviewEngine {
  FakePreviewEngine(this.log);

  final List<String> log;
  final Completer<void> firstFrame = Completer<void>();
  final StreamController<Object> errors = StreamController<Object>.broadcast();
  bool disposed = false;
  bool? muted;
  bool? loop;
  String? uri;
  Map<String, String>? headers;

  @override
  Future<void> start(
    String uri,
    Map<String, String> headers, {
    required bool muted,
    required bool loop,
  }) {
    this.uri = uri;
    this.headers = headers;
    this.muted = muted;
    this.loop = loop;
    log.add('start:$uri');
    return firstFrame.future;
  }

  @override
  Future<void> setMuted(bool muted) async {
    this.muted = muted;
    log.add('muted:$muted');
  }

  @override
  Stream<Object> get failures => errors.stream;

  @override
  Widget buildVideo(BuildContext context, BoxFit fit) =>
      const ColoredBox(key: kFakeVideoKey, color: Colors.red);

  @override
  Future<void> dispose() async {
    disposed = true;
    log.add('dispose');
    await errors.close();
  }
}

/// The engines a feed created and the keys it asked to resolve.
class PreviewEnv {
  final List<String> log = <String>[];
  final List<FakePreviewEngine> engines = <FakePreviewEngine>[];
  final List<String> resolved = <String>[];

  /// The engines that still hold a native player.
  List<FakePreviewEngine> get alive =>
      engines.where((FakePreviewEngine e) => !e.disposed).toList();

  TwitchPreviewEngine createEngine() {
    final FakePreviewEngine engine = FakePreviewEngine(log);
    engines.add(engine);
    return engine;
  }

  /// Resolves every key to `https://media.example/<key>.m3u8`.
  Future<ResolvedPlaybackSource?> resolve(String key) async {
    resolved.add(key);
    return previewSource('https://media.example/$key.m3u8');
  }

  TwitchInlinePreviewHost host({
    Duration settle = const Duration(milliseconds: 300),
    bool loop = false,
    TwitchInlineSourceResolver? resolveSource,
    VideoLiveMiniPlayerManager? miniPlayer,
  }) => TwitchInlinePreviewHost(
    resolveSource: resolveSource ?? resolve,
    engineFactory: createEngine,
    settle: settle,
    loop: loop,
    miniPlayer: miniPlayer,
  );
}
