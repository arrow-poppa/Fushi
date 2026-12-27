// The live stats card and libmpv: nothing is read while no card listens, and a
// reading is never shown for a stream it was not taken from.
import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:fushi/src/diagnostics/video_diag_stats.dart';
import 'package:fushi/src/media/video/video_player_controller.dart';
import 'package:media_kit/media_kit.dart';

class _FakeMpv extends PlatformPlayer {
  _FakeMpv(this.props) : super(configuration: const PlayerConfiguration());

  final Map<String, String> props;

  /// The stats properties asked for, in order.
  final List<String> reads = <String>[];

  /// Holds every answer back until it completes.
  Completer<void>? gate;

  Future<String> getPropertyAsync(
    String property, {
    bool waitForInitialization = true,
  }) async {
    if (VideoMpvStatsSnapshot.properties.contains(property)) {
      reads.add(property);
    }
    await gate?.future;
    return props[property] ?? '';
  }
}

/// Longer than two ticks of the controller, shorter than two samples.
Future<void> _ticks() =>
    Future<void>.delayed(const Duration(milliseconds: 400));

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late _FakeMpv mpv;
  late VideoPlayerController controller;
  bool disposed = false;

  setUp(() {
    disposed = false;
    mpv = _FakeMpv(<String, String>{
      'width': '1920',
      'height': '1080',
      'video-bitrate': '6000000',
      'demuxer-cache-duration': '4.5',
    });
    controller = VideoPlayerController()
      ..debugAttachPlaybackStreamsForTesting(Player(platformPlayer: mpv));
  });

  tearDown(() {
    if (!disposed) controller.dispose();
  });

  test('libmpv is not asked for anything while the card is closed', () async {
    await _ticks();
    expect(mpv.reads, isEmpty);
    expect(controller.mpvStatsSnapshot.value, isNull);
  });

  test('a listener gets one full reading, and closing stops them', () async {
    void listener() {}
    controller.mpvStatsSnapshot.addListener(listener);
    await _ticks();
    expect(mpv.reads, VideoMpvStatsSnapshot.properties);
    final VideoMpvStatsSnapshot? sample = controller.mpvStatsSnapshot.value;
    expect(sample?.videoWidth, 1920);
    expect(sample?.videoBitrate, 6000000);
    expect(sample?.demuxerCacheSeconds, 4.5);

    controller.mpvStatsSnapshot.removeListener(listener);
    controller.requestImmediateMpvStatsSample();
    await _ticks();
    expect(mpv.reads, hasLength(VideoMpvStatsSnapshot.properties.length));
  });

  test('a card just opened does not wait out the second', () async {
    controller.mpvStatsSnapshot.addListener(() {});
    await _ticks();
    controller.requestImmediateMpvStatsSample();
    await _ticks();
    expect(mpv.reads, hasLength(2 * VideoMpvStatsSnapshot.properties.length));
  });

  test('a reading of the stream before is thrown away', () async {
    final List<VideoMpvStatsSnapshot?> seen = <VideoMpvStatsSnapshot?>[];
    controller.mpvStatsSnapshot.addListener(
      () => seen.add(controller.mpvStatsSnapshot.value),
    );
    mpv.gate = Completer<void>();
    await _ticks();
    expect(mpv.reads, isNotEmpty);

    await controller.debugReleaseMediaHandlesForTesting();
    final _FakeMpv next = _FakeMpv(<String, String>{})
      ..gate = Completer<void>();
    controller.debugAttachPlaybackStreamsForTesting(
      Player(platformPlayer: next),
    );
    mpv.gate!.complete();
    await _ticks();
    expect(seen, isEmpty);
  });

  test('a reading that arrives after the page is gone is harmless', () async {
    controller.mpvStatsSnapshot.addListener(() {});
    mpv.gate = Completer<void>();
    await _ticks();
    expect(mpv.reads, isNotEmpty);
    controller.dispose();
    disposed = true;
    // Writing to the disposed notifier would throw here.
    mpv.gate!.complete();
    await _ticks();
    expect(controller.mpvStatsSnapshot.value, isNull);
  });
}
