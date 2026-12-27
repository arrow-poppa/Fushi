// Pause and play on a live stream: play goes back to the live edge, once, and
// asks for a new address only when the one in play is no good. Everything that
// is not live resumes where it stopped.
import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:fushi/src/diagnostics/video_diag_stats.dart';
import 'package:fushi/src/media/video/video_background_media_session.dart';
import 'package:fushi/src/media/video/video_player_controller.dart';
import 'package:fushi/src/sync/remote_video_client.dart';
import 'package:media_kit/media_kit.dart';

const String _address = 'http://video.example:8080/live.m3u8';

class _Media implements RemoteVideoPlaybackCapabilities {
  const _Media({this.isLive = true, this.hasLiveEdge = true});

  @override
  final bool isLive;
  @override
  final bool hasLiveEdge;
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

class _FakeMpv extends PlatformPlayer {
  _FakeMpv() : super(configuration: const PlayerConfiguration());

  /// What the controller asked for, in order.
  final List<String> calls = <String>[];
  final List<Media> opened = <Media>[];
  final Map<String, String> written = <String, String>{};

  /// Hold the next open, or the statistics, back until they complete.
  Completer<void>? openGate;
  Completer<void>? readGate;

  void emit({bool? playing, Duration? position, bool? completed}) {
    state = state.copyWith(
      playing: playing,
      position: position,
      completed: completed,
    );
    if (playing != null) playingController.add(playing);
    if (position != null) positionController.add(position);
    if (completed != null) completedController.add(completed);
  }

  @override
  Future<void> open(Playable playable, {bool play = true}) async {
    calls.add('open');
    opened.add(playable as Media);
    emit(playing: false, position: Duration.zero, completed: false);
    await openGate?.future;
    if (play) emit(playing: true);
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

  @override
  Future<void> playOrPause() async {
    calls.add('playOrPause');
    emit(playing: !state.playing);
  }

  Future<int> setPropertyWithResult(String property, String value) async {
    written[property] = value;
    return 0;
  }

  Future<String> getPropertyAsync(
    String property, {
    bool waitForInitialization = true,
  }) async {
    await readGate?.future;
    return property == 'width' ? '1920' : '';
  }
}

/// Longer than two ticks of the controller.
Future<void> _ticks() =>
    Future<void>.delayed(const Duration(milliseconds: 400));

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late _FakeMpv mpv;
  late VideoPlayerController controller;

  void attach({
    RemoteVideoPlaybackCapabilities? media = const _Media(),
    Map<String, String> headers = const <String, String>{},
  }) {
    mpv = _FakeMpv();
    controller = VideoPlayerController()
      ..mediaCapabilities = media
      ..debugAttachPlaybackStreamsForTesting(Player(platformPlayer: mpv))
      ..debugSetOpenedMediaForTesting(_address, httpHeaders: headers);
    addTearDown(controller.dispose);
    mpv.emit(playing: false, position: const Duration(seconds: 40));
  }

  group('a paused live stream', () {
    test('opens its address again and plays from the edge', () async {
      attach(headers: const <String, String>{'Referer': 'https://a.example/'});
      await controller.playOrPause();
      expect(mpv.calls, <String>['open']);
      expect(mpv.opened.single.uri, _address);
      expect(mpv.opened.single.httpHeaders, <String, String>{
        'Referer': 'https://a.example/',
      });
      expect(mpv.written['http-header-fields'], contains('a.example'));
      expect(controller.isPlaying, isTrue);
      expect(controller.liveEdgeReopenRevision, 1);
      expect(controller.streamOpenedAt, isNotNull);
    });

    test('is paused at once by the same button', () async {
      attach();
      mpv.emit(playing: true);
      await controller.playOrPause();
      expect(mpv.calls, <String>['pause']);
      expect(controller.liveEdgeReopenRevision, 0);

      await Future<void>.delayed(const Duration(milliseconds: 600));
      await controller.playOrPause();
      expect(mpv.calls, <String>['pause', 'open']);
    });

    test('goes on in place after the two clicks of full screen', () async {
      attach();
      mpv.emit(playing: true);
      await controller.playOrPause();
      await controller.playOrPause();
      expect(mpv.calls, <String>['pause', 'play']);
      expect(controller.liveEdgeReopenRevision, 0);
    });

    test('is opened once however often play is pressed', () async {
      attach();
      mpv.openGate = Completer<void>();
      final Future<void> first = controller.playOrPause();
      await controller.playOrPause();
      await controller.playOrPause();
      expect(mpv.calls, <String>['open']);

      mpv.openGate!.complete();
      await first;
      expect(controller.liveEdgeReopenRevision, 1);

      // And the button works again afterwards.
      await controller.playOrPause();
      expect(mpv.calls, <String>['open', 'pause']);
    });

    test('leaves the resume to a page that renews the address', () async {
      attach();
      final Completer<bool> renewed = Completer<bool>();
      int asked = 0;
      controller.onResumeLive = () {
        asked++;
        return renewed.future;
      };
      final Future<void> first = controller.playOrPause();
      await controller.playOrPause();
      renewed.complete(true);
      await first;
      expect(asked, 1);
      expect(mpv.calls, isEmpty);
      expect(controller.liveEdgeReopenRevision, 0);
    });

    test('is opened again when the page says the address is good', () async {
      attach();
      controller.onResumeLive = () async => false;
      await controller.playOrPause();
      expect(mpv.calls, <String>['open']);
    });

    test('is not opened for a page that moved on meanwhile', () async {
      attach();
      final Completer<bool> renewed = Completer<bool>();
      controller.onResumeLive = () => renewed.future;
      final Future<void> resume = controller.playOrPause();
      await controller.debugReleaseMediaHandlesForTesting();
      renewed.complete(false);
      await resume;
      expect(mpv.calls, isEmpty);
    });

    test('resumes in place after a lookup', () async {
      attach();
      controller.onResumeLive = () async =>
          fail('asked for a new address after a lookup');
      expect(await controller.resumePlayback(), isTrue);
      expect(mpv.calls, <String>['play']);
      expect(controller.liveEdgeReopenRevision, 0);
    });
  });

  test('a stream goes on at another address of it, with its headers', () async {
    attach(headers: const <String, String>{'Referer': 'https://a.example/'});
    const String renewed = 'http://video.example:8080/renewed.m3u8';
    await controller.reopenLiveEdgeAt(
      renewed,
      httpHeaderFields: const <String, String>{'Referer': 'https://b.example/'},
    );
    expect(mpv.calls, <String>['open']);
    expect(mpv.opened.single.uri, renewed);
    expect(mpv.opened.single.httpHeaders, <String, String>{
      'Referer': 'https://b.example/',
    });
    expect(controller.mediaUri, renewed);
    expect(controller.liveEdgeReopenRevision, 1);

    // And that is the address a pause goes back to.
    mpv.emit(playing: false);
    await controller.playOrPause();
    expect(mpv.opened.last.uri, renewed);
  });

  // The play key of a headset or keyboard, the lock screen and the companion
  // remote say play, not toggle.
  group('an explicit play', () {
    test('opens a paused live stream again at the edge', () async {
      attach();
      await controller.play();
      expect(mpv.calls, <String>['open']);
      expect(controller.liveEdgeReopenRevision, 1);
    });

    test('leaves an expiring address to the page', () async {
      attach();
      int asked = 0;
      controller.onResumeLive = () async {
        asked++;
        return true;
      };
      await controller.play();
      expect(asked, 1);
      expect(mpv.calls, isEmpty);
    });

    test('together with the button opens the stream once', () async {
      attach();
      mpv.openGate = Completer<void>();
      final Future<void> first = controller.play();
      await controller.playOrPause();
      await controller.play();
      mpv.openGate!.complete();
      await first;
      expect(mpv.calls, <String>['open']);
    });

    test('does not reopen a live stream that is playing', () async {
      attach();
      mpv.emit(playing: true);
      await controller.play();
      expect(mpv.calls, isNot(contains('open')));
      expect(controller.isPlaying, isTrue);
      expect(controller.liveEdgeReopenRevision, 0);
    });

    test('on a recording goes on where it stopped', () async {
      attach(media: const _Media(isLive: false));
      await controller.play();
      expect(mpv.calls, <String>['play']);
      expect(controller.liveEdgeReopenRevision, 0);
    });

    test(
      'from the lock screen goes to the edge, an ended call does not',
      () async {
        attach();
        final VideoControllerMediaSessionTarget session =
            VideoControllerMediaSessionTarget(
              controller,
              skipSeekSeconds: () => 5,
            );
        await session.resume();
        expect(mpv.calls, <String>['play']);

        await controller.pause();
        await session.play();
        expect(mpv.calls, <String>['play', 'pause', 'open']);
      },
    );

    test('from the lock screen does not restart what ended', () async {
      attach(media: null);
      mpv.emit(completed: true);
      await VideoControllerMediaSessionTarget(
        controller,
        skipSeekSeconds: () => 5,
      ).play();
      expect(mpv.calls, isEmpty);
    });
  });

  group('anything else resumes where it stopped', () {
    for (final (String name, RemoteVideoPlaybackCapabilities? media)
        in <(String, RemoteVideoPlaybackCapabilities?)>[
          ('a file', null),
          ('a recording', const _Media(isLive: false)),
          ('a live stream without an edge', const _Media(hasLiveEdge: false)),
        ]) {
      test(name, () async {
        attach(media: media);
        controller.onResumeLive = () async =>
            fail('asked for a new address of $name');
        await controller.playOrPause();
        await controller.playOrPause();
        expect(mpv.calls, <String>['playOrPause', 'playOrPause']);
        expect(controller.liveEdgeReopenRevision, 0);
      });
    }
  });

  group('a reopened address', () {
    late int renewals;
    late int completions;

    Future<void> reopen() async {
      attach();
      renewals = 0;
      completions = 0;
      controller
        ..onLiveReopenFailed = (() => renewals++)
        ..setOnCompleted(() => completions++);
      await controller.playOrPause();
    }

    test('that is refused is renewed once', () async {
      await reopen();
      controller
        ..debugLiveReopenErrorForTesting('Failed to open $_address.')
        ..debugLiveReopenErrorForTesting('Failed to recognize file format.')
        ..debugHandleCompletedForTesting(true);
      expect(renewals, 1);
      expect(completions, 1, reason: 'the net is used up, so this is an end');
    });

    test('that ends right away is renewed and not taken as an end', () async {
      await reopen();
      mpv.emit(position: const Duration(seconds: 1));
      await _ticks();
      mpv.emit(completed: true);
      await _ticks();
      expect(renewals, 1);
      expect(completions, 0);
    });

    test('that plays is not given up for a later error', () async {
      await reopen();
      mpv.emit(position: const Duration(seconds: 1));
      await _ticks();
      controller.debugLiveReopenErrorForTesting('Failed to open $_address.');
      expect(renewals, 0);
    });

    test('is not given up for the errors of healthy playback', () async {
      await reopen();
      controller
        ..debugLiveReopenErrorForTesting('Could not open codec.')
        ..debugLiveReopenErrorForTesting('Can not open external file a.srt.')
        ..debugLiveReopenErrorForTesting('hls: Failed to open segment 7');
      expect(renewals, 0);
    });

    test('is no longer judged once something else is opened', () async {
      await reopen();
      await controller.debugReleaseMediaHandlesForTesting();
      controller.debugLiveReopenErrorForTesting('Failed to open $_address.');
      expect(renewals, 0);
    });

    test('has ten seconds in which an end is a failure', () {
      bool failed({bool unconfirmed = false, bool ended = true, int s = 5}) =>
          VideoPlayerController.liveReopenFailed(
            unconfirmed: unconfirmed,
            ended: ended,
            sinceReopen: Duration(seconds: s),
          );
      expect(failed(), isTrue);
      expect(failed(s: 11), isFalse);
      expect(failed(ended: false), isFalse);
      expect(failed(unconfirmed: true, ended: false, s: 30), isTrue);
    });
  });

  test('an error without a reopen before it changes nothing', () {
    attach();
    int renewals = 0;
    controller
      ..onLiveReopenFailed = (() => renewals++)
      ..debugLiveReopenErrorForTesting('Failed to open $_address.')
      ..debugHandleCompletedForTesting(true);
    expect(renewals, 0);
  });

  test('statistics read before the reopen are not shown after it', () async {
    attach();
    final List<VideoMpvStatsSnapshot?> seen = <VideoMpvStatsSnapshot?>[];
    controller.mpvStatsSnapshot.addListener(
      () => seen.add(controller.mpvStatsSnapshot.value),
    );
    final Completer<void> before = mpv.readGate = Completer<void>();
    await _ticks();
    await controller.playOrPause();
    before.complete();
    await Future<void>.delayed(Duration.zero);
    expect(seen, isEmpty);

    // The next reading is of the new stream, and it does arrive.
    mpv.readGate = null;
    await _ticks();
    expect(seen.single?.videoWidth, 1920);
  });

  test('an address is renewed from a minute before it runs out', () {
    final DateTime now = DateTime.utc(2026, 1, 1, 12);
    bool expiring(Duration left) =>
        liveAddressIsExpiring(now.add(left), now: now);
    expect(liveAddressIsExpiring(null, now: now), isFalse);
    expect(expiring(const Duration(minutes: 5)), isFalse);
    expect(expiring(const Duration(seconds: 61)), isFalse);
    expect(expiring(const Duration(seconds: 60)), isTrue);
    expect(expiring(const Duration(minutes: -5)), isTrue);
  });

  test('every play button of the page goes through the controller', () {
    const String pages = 'lib/src/pages/implementations';
    final String page = File('$pages/video_fushi_page.dart').readAsStringSync();
    final String theme = File(
      '$pages/video_fushi/controls_theme.part.dart',
    ).readAsStringSync();
    // media_kit's own buttons toggle the player directly.
    expect(page, isNot(contains('PlayOrPauseButton(')));
    expect(
      theme,
      contains('onPlayOrPause: () => unawaited(controller.playOrPause())'),
    );
    expect(page, contains('controller.onResumeLive ='));
    expect(page, contains('controller.onLiveReopenFailed ='));
  });
}
