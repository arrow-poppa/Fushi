// The sums behind the live stats card: what each line means, and that the
// numbers stay true through stalls, pauses, seeks and a jump back to live.
import 'package:flutter_test/flutter_test.dart';
import 'package:fushi/src/diagnostics/video_diag_stats.dart';
import 'package:fushi/src/media/video/video_live_stats.dart';

/// A stream on a clock the test moves by hand.
class _Stream {
  _Stream({this.startDelay});

  DateTime now = DateTime.utc(2026, 12, 27, 20);
  Duration? startDelay;
  bool playing = true;
  bool buffering = true;
  int positionMs = 0;
  int seekGeneration = 0;

  late DateTime openedAt = now;
  late final VideoLiveStatsTracker tracker = VideoLiveStatsTracker(
    now: () => now,
  );

  void observe() => tracker.observe(
    openedAt: openedAt,
    startDelay: startDelay,
    playing: playing,
    buffering: buffering,
    positionMs: positionMs,
    seekGeneration: seekGeneration,
  );

  /// The first picture, [after] the player was told to open the stream.
  void start({Duration after = Duration.zero, int atMs = 1}) {
    observe();
    now = now.add(after);
    buffering = false;
    positionMs = atMs;
    observe();
  }

  /// Plays without trouble, one update a second.
  void play(int seconds) {
    for (int i = 0; i < seconds; i++) {
      now = now.add(const Duration(seconds: 1));
      positionMs += 1000;
      observe();
    }
  }

  /// Time passes and the picture does not move.
  void hold(int seconds) {
    for (int i = 0; i < seconds; i++) {
      now = now.add(const Duration(seconds: 1));
      observe();
    }
  }

  /// The player opens the live edge again.
  void reopen() {
    now = now.add(const Duration(milliseconds: 1));
    openedAt = now;
    buffering = true;
    playing = true;
    positionMs = 0;
    observe();
  }

  double? get latency => tracker.view().latencySeconds;
}

VideoMpvStatsSnapshot _sample({
  int? videoBitrate,
  int? audioBitrate,
  double? buffered,
}) => VideoMpvStatsSnapshot(
  videoBitrate: videoBitrate,
  audioBitrate: audioBitrate,
  demuxerCacheSeconds: buffered,
);

Map<String, String> _rows(VideoLiveStatsView view) => <String, String>{
  for (final ({String label, String value}) row in view.rows)
    row.label: row.value,
};

void main() {
  group('rows', () {
    test('what is not known yet is a dash, never a zero', () {
      expect(_rows(const VideoLiveStatsView()), <String, String>{
        'Quality': '-',
        'Resolution': '-',
        'Est. Bitrate': '-',
        'Avg Bitrate': '-',
        'Buffer Size': '-',
        'HLS Latency': '-',
        'Dropped Frames': '-',
        'Buffer Empties': '0',
        'Minutes logged': '0',
      });
    });

    test('the selected playlist route is independent of measured latency', () {
      final tracker = VideoLiveStatsTracker();
      final rows = _rows(tracker.view(playlist: 'Prefetch'));
      expect(rows['Playlist'], 'Prefetch');
      expect(rows['HLS Latency'], '-');
      expect(_rows(tracker.view()).containsKey('Playlist'), isFalse);
    });

    test('every number carries its unit', () {
      expect(
        _rows(
          const VideoLiveStatsView(
            quality: '1080p60 (source)',
            width: 1920,
            height: 1080,
            framesPerSecond: 60.004,
            bitrate: 6123456,
            averageBitrate: 812400,
            bufferedSeconds: 4.26,
            latencySeconds: 7.04,
            decoderDroppedFrames: 10,
            outputDroppedFrames: 2,
            bufferEmpties: 3,
            minutesWatched: 12,
          ),
        ),
        <String, String>{
          'Quality': '1080p60 (source)',
          'Resolution': '1920x1080 · 60 fps',
          'Est. Bitrate': '6.12 Mbps',
          'Avg Bitrate': '812 kbps',
          'Buffer Size': '4.3 sec',
          'HLS Latency': '7.0 sec',
          'Dropped Frames': '12 (dec 10 / vo 2)',
          'Buffer Empties': '3',
          'Minutes logged': '12',
        },
      );
    });

    test('a frame rate that is not whole keeps one decimal', () {
      const VideoLiveStatsView view = VideoLiveStatsView(
        width: 1280,
        height: 720,
        framesPerSecond: 29.4,
      );
      expect(_rows(view)['Resolution'], '1280x720 · 29.4 fps');
      expect(
        _rows(const VideoLiveStatsView(width: 1280, height: 720))['Resolution'],
        '1280x720',
      );
    });

    test('no dropped frames is a plain zero', () {
      expect(
        _rows(
          const VideoLiveStatsView(decoderDroppedFrames: 0),
        )['Dropped Frames'],
        '0',
      );
    });
  });

  group('samples', () {
    test('the measured frame rate wins over the one in the container', () {
      final VideoLiveStatsTracker tracker = VideoLiveStatsTracker()
        ..addSample(
          const VideoMpvStatsSnapshot(estimatedVfFps: 58.7, containerFps: 60),
        );
      expect(tracker.view().framesPerSecond, 58.7);
      tracker.addSample(const VideoMpvStatsSnapshot(containerFps: 60));
      expect(tracker.view().framesPerSecond, 60);
      tracker.addSample(
        const VideoMpvStatsSnapshot(estimatedVfFps: 0, containerFps: 30),
      );
      expect(tracker.view().framesPerSecond, 30);
    });

    test('the bitrate is picture and sound together', () {
      final VideoLiveStatsTracker tracker = VideoLiveStatsTracker()
        ..addSample(_sample(videoBitrate: 6000000, audioBitrate: 160000));
      expect(tracker.view().bitrate, 6160000);
      tracker.addSample(_sample(audioBitrate: 160000));
      expect(tracker.view().bitrate, 160000);
      tracker.addSample(_sample(videoBitrate: 0));
      expect(tracker.view().bitrate, isNull);
    });

    test('the average leaves out samples without a bitrate', () {
      final VideoLiveStatsTracker tracker = VideoLiveStatsTracker()
        ..addSample(_sample(videoBitrate: 4000000))
        ..addSample(_sample())
        ..addSample(_sample(videoBitrate: 6000000));
      expect(tracker.view().averageBitrate, 5000000);
    });

    test('the same sample twice counts once', () {
      final VideoMpvStatsSnapshot first = _sample(videoBitrate: 4000000);
      final VideoLiveStatsTracker tracker = VideoLiveStatsTracker()
        ..addSample(first)
        ..addSample(first)
        ..addSample(first)
        ..addSample(_sample(videoBitrate: 6000000));
      expect(tracker.view().averageBitrate, 5000000);
    });

    test('another stream starts its own average', () {
      final _Stream stream = _Stream()..start();
      stream.tracker.addSample(_sample(videoBitrate: 4000000, buffered: 3));
      stream.reopen();
      expect(stream.tracker.view().averageBitrate, isNull);
      expect(stream.tracker.view().bufferedSeconds, isNull);
      stream.tracker.addSample(_sample(videoBitrate: 8000000));
      expect(stream.tracker.view().averageBitrate, 8000000);
    });
  });

  group('latency', () {
    test('is the start delay plus the time it took to open', () {
      final _Stream stream = _Stream(startDelay: const Duration(seconds: 6))
        ..start(after: const Duration(milliseconds: 1500));
      expect(stream.latency, closeTo(7.5, 0.01));
    });

    test('leaves out what was played before the first look', () {
      final _Stream late = _Stream(startDelay: const Duration(seconds: 6))
        ..start(after: const Duration(seconds: 5), atMs: 4000);
      expect(late.latency, closeTo(7, 0.001));
      // This stream does not count from zero, so nothing can be left out.
      final _Stream odd = _Stream(startDelay: const Duration(seconds: 6))
        ..start(after: const Duration(seconds: 1), atMs: 7200000);
      expect(odd.latency, closeTo(7, 0.001));
    });

    test('stays put while the stream plays at its own speed', () {
      final _Stream stream = _Stream(startDelay: const Duration(seconds: 6))
        ..start()
        ..play(300);
      expect(stream.latency, closeTo(6, 0.001));
    });

    test('climbs through a stall and through a pause', () {
      final _Stream stream = _Stream(startDelay: const Duration(seconds: 6))
        ..start()
        ..play(10);
      stream
        ..buffering = true
        ..hold(4);
      expect(stream.latency, closeTo(10, 0.001));
      stream
        ..buffering = false
        ..play(10);
      expect(stream.latency, closeTo(10, 0.001));
      stream
        ..playing = false
        ..hold(30);
      expect(stream.latency, closeTo(40, 0.001));
    });

    test('is up to date between two updates of the player', () {
      final _Stream stream = _Stream(startDelay: const Duration(seconds: 6))
        ..start()
        ..playing = false
        ..observe();
      stream.now = stream.now.add(const Duration(seconds: 20));
      expect(stream.latency, closeTo(26, 0.001));
    });

    test('drops when the live edge is opened again', () {
      final _Stream stream = _Stream(startDelay: const Duration(seconds: 6))
        ..start()
        ..play(10)
        ..playing = false
        ..hold(60);
      expect(stream.latency, closeTo(66, 0.001));
      stream
        ..reopen()
        ..start(after: const Duration(seconds: 1));
      expect(stream.latency, closeTo(7, 0.01));
    });

    test('does not go below what is buffered', () {
      final _Stream stream = _Stream(startDelay: const Duration(seconds: 2))
        ..start();
      stream.tracker.addSample(_sample(buffered: 9));
      expect(stream.latency, 9);
    });

    test('keeps cache separate when the playlist has no dates', () {
      final _Stream stream = _Stream();
      stream.tracker.addSample(_sample(buffered: 1));
      expect(stream.latency, isNull);
      expect(stream.tracker.view().bufferedSeconds, 1);
      stream.start();
      stream.tracker.addSample(_sample(buffered: 4));
      stream
        ..playing = false
        ..hold(5);
      expect(stream.latency, isNull);
      expect(stream.tracker.view().bufferedSeconds, 4);
    });

    test('is unknown before the first picture and the first sample', () {
      final _Stream stream = _Stream(startDelay: const Duration(seconds: 6))
        ..observe();
      expect(stream.latency, isNull);
    });

    test('goes on when the stream restarts its own clock', () {
      final _Stream stream = _Stream(startDelay: const Duration(seconds: 6))
        ..start()
        ..play(100)
        ..playing = false
        ..hold(4)
        ..playing = true
        ..positionMs = 0
        ..play(1);
      expect(stream.latency, closeTo(11, 0.001));
      stream
        ..positionMs = 30 * 3600 * 1000
        ..play(5);
      expect(stream.latency, closeTo(12, 0.001));
    });

    test('grows by what a seek back gives up', () {
      final _Stream stream = _Stream(startDelay: const Duration(seconds: 6))
        ..start()
        ..play(100);
      stream
        ..seekGeneration += 1
        ..positionMs -= 20000
        ..observe()
        ..play(5);
      expect(stream.latency, closeTo(26, 0.001));
    });
  });

  group('buffer empties', () {
    int empties(_Stream stream) => stream.tracker.view().bufferEmpties;

    test('the wait for the first picture is not one', () {
      final _Stream stream = _Stream()
        ..observe()
        ..hold(5)
        ..start()
        ..play(5);
      expect(empties(stream), 0);
    });

    test('each stall counts once, however long it is', () {
      final _Stream stream = _Stream()
        ..start()
        ..play(5)
        ..buffering = true
        ..hold(5)
        ..buffering = false
        ..play(5)
        ..buffering = true
        ..hold(1);
      expect(empties(stream), 2);
    });

    test('a pause, a seek and a jump to live are not one', () {
      final _Stream stream = _Stream()
        ..start()
        ..play(5)
        ..playing = false
        ..buffering = true
        ..hold(5)
        ..playing = true
        ..buffering = false
        ..play(5)
        ..seekGeneration += 1
        ..buffering = true
        ..hold(2)
        ..buffering = false
        ..play(5)
        ..reopen()
        ..hold(2)
        ..start();
      expect(empties(stream), 0);
    });

    test('the count survives a jump to live', () {
      final _Stream stream = _Stream()
        ..start()
        ..play(5)
        ..buffering = true
        ..hold(1)
        ..reopen()
        ..start();
      expect(empties(stream), 1);
    });
  });

  group('minutes', () {
    int minutes(_Stream stream) => stream.tracker.view().minutesWatched;

    test('count what was played, without the pauses', () {
      final _Stream stream = _Stream()
        ..start()
        ..play(90)
        ..playing = false
        ..hold(600)
        ..playing = true
        ..play(45);
      expect(minutes(stream), 2);
    });

    test('go on across a jump to live', () {
      final _Stream stream = _Stream()
        ..start()
        ..play(50)
        ..reopen()
        ..start()
        ..play(50);
      expect(minutes(stream), 1);
    });

    test('do not grow when the stream skips ahead', () {
      final _Stream stream = _Stream()
        ..start()
        ..play(10)
        ..positionMs += 600000
        ..play(1);
      expect(minutes(stream), 0);
    });
  });

  test('an update with nothing open changes nothing', () {
    final _Stream stream = _Stream(startDelay: const Duration(seconds: 6))
      ..start()
      ..play(60);
    stream.tracker.observe(
      openedAt: null,
      startDelay: null,
      playing: false,
      buffering: false,
      positionMs: null,
      seekGeneration: 9,
    );
    expect(stream.tracker.view().minutesWatched, 1);
    expect(stream.latency, closeTo(6, 0.001));
  });
}
