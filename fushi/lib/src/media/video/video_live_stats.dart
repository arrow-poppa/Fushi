/// What the live stats card shows, worked out from the player's own state and
/// libmpv's numbers. No player and no widgets here, so the sums can be tested
/// with plain values.
library;

import 'dart:math' as math;

import 'package:fushi/src/diagnostics/video_diag_stats.dart';

/// The delay behind the broadcast at one moment, in seconds, and that moment on
/// both clocks. Every second the player does not play adds one from there.
typedef _LatencyAnchor = ({double delay, DateTime at, int positionMs});

/// Follows one live stream for as long as it is open.
///
/// [observe] takes the player state that Dart already has and is cheap enough
/// for every position update, so the stalls and the minutes before the card is
/// opened count too. [addSample] takes what libmpv has to be asked for, which
/// happens only while the card is on screen.
final class VideoLiveStatsTracker {
  VideoLiveStatsTracker({DateTime Function()? now})
    : _now = now ?? DateTime.now;

  final DateTime Function() _now;

  /// A step back this large without a seek is the stream restarting its clock.
  static const int _clockResetMs = 1000;

  /// So is a jump ahead this large. A smaller one is the player skipping
  /// segments that are gone, which does bring it closer to the broadcast.
  static const int _clockJumpMs = 3600 * 1000;

  DateTime? _openedAt;
  DateTime? _observedAt;
  int _positionMs = 0;
  int _seekGeneration = 0;

  /// The picture is moving. False until the first frames after an open or a
  /// seek, where waiting for data is expected and not a stall.
  bool _delivering = false;

  _LatencyAnchor? _anchor;

  VideoMpvStatsSnapshot? _sample;
  int _bitrateSamples = 0;
  double _bitrateMean = 0;

  int _bufferEmpties = 0;
  Duration _watched = Duration.zero;

  /// [openedAt] is when the player opened the address it is playing: another
  /// time means another stream, quality or live edge. [startDelay] is how far
  /// behind the broadcast playback starts there, when that is known.
  void observe({
    required DateTime? openedAt,
    required Duration? startDelay,
    required bool playing,
    required bool buffering,
    required int? positionMs,
    required int seekGeneration,
  }) {
    if (openedAt == null) return;
    final DateTime now = _now();
    if (openedAt != _openedAt) _restart(openedAt, seekGeneration);
    final int position = positionMs ?? 0;
    final bool seeked = seekGeneration != _seekGeneration;
    final int advancedMs = position - _positionMs;
    final DateTime? before = _observedAt;

    if (seeked) {
      _delivering = false;
    } else if (_delivering) {
      if (playing && buffering) {
        _bufferEmpties++;
        _delivering = false;
      }
      if (before != null && advancedMs > 0) {
        // The smaller of the two clocks: neither a skipped segment nor a
        // suspended app is time spent watching.
        _watched += Duration(
          milliseconds: math.max(
            0,
            math.min(advancedMs, now.difference(before).inMilliseconds),
          ),
        );
      }
    }

    final _LatencyAnchor? anchor = _anchor;
    if (anchor != null &&
        before != null &&
        !seeked &&
        (advancedMs < -_clockResetMs || advancedMs > _clockJumpMs)) {
      // The same picture under another number: the delay goes on from there.
      _anchor = (
        delay: _delayAt(anchor, before),
        at: before,
        positionMs: position,
      );
    }
    _observedAt = now;
    _positionMs = position;
    _seekGeneration = seekGeneration;

    if (playing && !buffering && position > 0) {
      _delivering = true;
      if (_anchor == null && startDelay != null) {
        // Opening the stream took time too, and the broadcast did not wait.
        // What was played before the first look here is not delay. A position
        // past the time since the opening does not count from the start, and
        // then says nothing about that.
        final Duration open = now.difference(openedAt);
        final Duration played = Duration(milliseconds: position);
        _anchorAt(
          _seconds(startDelay + (played <= open ? open - played : open)),
          now,
        );
      }
    }
  }

  /// Takes the libmpv numbers. The same snapshot twice counts once, so a widget
  /// may pass what it has on every build.
  void addSample(VideoMpvStatsSnapshot? sample) {
    if (sample == null || identical(sample, _sample)) return;
    _sample = sample;
    final int bitrate = _bitrateOf(sample) ?? 0;
    if (bitrate > 0) {
      _bitrateSamples++;
      _bitrateMean += (bitrate - _bitrateMean) / _bitrateSamples;
    }
    // A cache size is useful on its own, but cannot establish the clock
    // of the broadcast. Leave latency unknown until we have a dated anchor.
  }

  VideoLiveStatsView view({String? quality, String? playlist}) {
    final VideoMpvStatsSnapshot? sample = _sample;
    final double? measured = sample?.estimatedVfFps;
    return VideoLiveStatsView(
      quality: quality,
      playlist: playlist,
      width: sample?.videoWidth,
      height: sample?.videoHeight,
      framesPerSecond: measured != null && measured > 0
          ? measured
          : sample?.containerFps,
      bitrate: sample == null ? null : _bitrateOf(sample),
      averageBitrate: _bitrateSamples == 0 ? null : _bitrateMean.round(),
      bufferedSeconds: sample?.demuxerCacheSeconds,
      latencySeconds: _latencySeconds(),
      decoderDroppedFrames: sample?.decoderDroppedFrames,
      outputDroppedFrames: sample?.voDroppedFrames,
      bufferEmpties: _bufferEmpties,
      minutesWatched: _watched.inMinutes,
    );
  }

  void _restart(DateTime openedAt, int seekGeneration) {
    _openedAt = openedAt;
    _observedAt = null;
    _positionMs = 0;
    _seekGeneration = seekGeneration;
    _delivering = false;
    _anchor = null;
    _sample = null;
    _bitrateSamples = 0;
    _bitrateMean = 0;
  }

  void _anchorAt(double delay, DateTime at) =>
      _anchor = (delay: delay, at: at, positionMs: _positionMs);

  double? _latencySeconds() {
    final double? buffered = _sample?.demuxerCacheSeconds;
    final _LatencyAnchor? anchor = _anchor;
    if (anchor == null) return null;
    // What is buffered has been broadcast, so the delay cannot be less.
    return math.max(_delayAt(anchor, _now()), buffered ?? 0);
  }

  double _delayAt(_LatencyAnchor anchor, DateTime now) =>
      anchor.delay +
      _seconds(now.difference(anchor.at)) -
      (_positionMs - anchor.positionMs) / 1000;

  static double _seconds(Duration duration) => duration.inMilliseconds / 1000;

  static int? _bitrateOf(VideoMpvStatsSnapshot sample) {
    final int total = (sample.videoBitrate ?? 0) + (sample.audioBitrate ?? 0);
    return total > 0 ? total : null;
  }
}

/// One reading of [VideoLiveStatsTracker]. A null is a number the player does
/// not have yet, which the card shows as [unknown] and never as zero.
final class VideoLiveStatsView {
  const VideoLiveStatsView({
    this.quality,
    this.playlist,
    this.width,
    this.height,
    this.framesPerSecond,
    this.bitrate,
    this.averageBitrate,
    this.bufferedSeconds,
    this.latencySeconds,
    this.decoderDroppedFrames,
    this.outputDroppedFrames,
    this.bufferEmpties = 0,
    this.minutesWatched = 0,
  });

  static const String unknown = '-';

  final String? quality;
  final String? playlist;
  final int? width;
  final int? height;
  final double? framesPerSecond;

  /// Bits per second, picture and sound together.
  final int? bitrate;
  final int? averageBitrate;
  final double? bufferedSeconds;
  final double? latencySeconds;
  final int? decoderDroppedFrames;
  final int? outputDroppedFrames;
  final int bufferEmpties;
  final int minutesWatched;

  /// The lines of the card, in order.
  List<({String label, String value})> get rows =>
      <({String label, String value})>[
        (label: 'Quality', value: quality ?? unknown),
        if (playlist != null) (label: 'Playlist', value: playlist!),
        (label: 'Resolution', value: _resolution()),
        (label: 'Est. Bitrate', value: _formatBitrate(bitrate)),
        (label: 'Avg Bitrate', value: _formatBitrate(averageBitrate)),
        (label: 'Buffer Size', value: _formatSeconds(bufferedSeconds)),
        (label: 'HLS Latency', value: _formatSeconds(latencySeconds)),
        (label: 'Dropped Frames', value: _droppedFrames()),
        (label: 'Buffer Empties', value: '$bufferEmpties'),
        (label: 'Minutes logged', value: '$minutesWatched'),
      ];

  String _resolution() {
    final int width = this.width ?? 0;
    final int height = this.height ?? 0;
    if (width <= 0 || height <= 0) return unknown;
    final double fps = framesPerSecond ?? 0;
    if (fps <= 0) return '${width}x$height';
    final String rate = (fps - fps.round()).abs() < 0.05
        ? '${fps.round()}'
        : fps.toStringAsFixed(1);
    return '${width}x$height · $rate fps';
  }

  String _droppedFrames() {
    if (decoderDroppedFrames == null && outputDroppedFrames == null) {
      return unknown;
    }
    final int decoder = decoderDroppedFrames ?? 0;
    final int output = outputDroppedFrames ?? 0;
    final int total = decoder + output;
    return total == 0 ? '0' : '$total (dec $decoder / vo $output)';
  }

  static String _formatBitrate(int? bitsPerSecond) {
    if (bitsPerSecond == null || bitsPerSecond <= 0) return unknown;
    return bitsPerSecond >= 1000000
        ? '${(bitsPerSecond / 1000000).toStringAsFixed(2)} Mbps'
        : '${(bitsPerSecond / 1000).round()} kbps';
  }

  static String _formatSeconds(double? seconds) => seconds == null
      ? unknown
      : '${math.max(0, seconds).toStringAsFixed(1)} sec';
}
