/// Winning back the delay that stalls add to a live stream.
///
/// libmpv never plays a live stream faster than the broadcast, so every second
/// it waits for data is a second further behind, for good: only a pause and a
/// reopen at the edge took it back. Playing a little faster while more than
/// [kLiveCatchUpStartMargin] is buffered past where the profile wants to be
/// brings it back without a jump, and stops once the buffer is near that point.
library;

/// The rate used to catch up: 10 percent, which libmpv's pitch correction keeps
/// natural to the ear.
const double kLiveCatchUpRate = 1.1;

/// Buffered seconds past the target before catching up starts.
const double kLiveCatchUpStartMargin = 3;

/// Buffered seconds past the target below which catching up stops.
const double kLiveCatchUpStopMargin = 1;

/// Number of *completed* HLS segments to reserve at open. FFmpeg also
/// counts an in-progress entry, so only its start index needs adjustment.
int liveCompletedSegments(String? profile) => profile == 'low_latency' ? 2 : 3;

/// How many seconds behind the newest downloaded segment a live stream played
/// with [latencyProfile] is meant to be: the segments FFmpeg starts at, about
/// two seconds each on Twitch.
double liveCatchUpTargetSeconds(String? latencyProfile) =>
    liveCompletedSegments(latencyProfile) * 2.0;

/// Whether to play faster now. [cachedSeconds] is libmpv's
/// `demuxer-cache-duration`, [catchingUp] whether the last answer was yes.
bool shouldCatchUpLive({
  required double cachedSeconds,
  required double targetSeconds,
  required bool catchingUp,
}) => catchingUp
    ? cachedSeconds > targetSeconds + kLiveCatchUpStopMargin
    : cachedSeconds > targetSeconds + kLiveCatchUpStartMargin;

/// A live source can report the cushion it actually started with.
abstract interface class LiveBufferTarget {
  double? get liveBufferTargetSeconds;
}

/// A source that can replace a stalled live playlist with a fresh one.
/// The source owns the recovery budget across player reloads.
abstract interface class LivePlaylistRecovery {
  bool preparePlaylistRecovery();
}

/// A stalled live edge is separate from latency correction, which needs
/// packets to play. Only uninterrupted, stationary buffering after startup
/// qualifies. Progress in either playback or forward cache restarts the wait.
final class LiveStallGuard {
  static const Duration _stallWindow = Duration(seconds: 8);
  static const Duration _maxInterval = Duration(seconds: 3);
  Duration? _since;
  Duration? _last;
  int? _positionMs;
  double _highWater = 0;

  void reset() {
    _since = _last = null;
    _positionMs = null;
    _highWater = 0;
  }

  bool sample({
    required Duration now,
    required bool followingLive,
    required bool buffering,
    required int positionMs,
    required double? cached,
  }) {
    if (!followingLive || !buffering || positionMs <= 0) {
      reset();
      return false;
    }
    final double cache = cached != null && cached.isFinite && cached > 0
        ? cached
        : 0;
    final Duration? previous = _last;
    if (previous == null ||
        now - previous > _maxInterval ||
        positionMs != _positionMs ||
        cache > _highWater + 0.1) {
      _since = now;
      _highWater = cache;
    }
    _positionMs = positionMs;
    _last = now;
    return now - _since! >= _stallWindow;
  }
}

/// One sample per second. A large cache alone cannot justify skipping video.
/// Only an observed playback stall permits a single return to live, with
/// consecutive samples and a cooldown to reject noisy demuxer estimates.
final class LiveLatencyControl {
  int _highSamples = 0;
  int _excessSamples = 0;
  int _lowSamples = 0;
  bool _delivering = false;
  bool _stalled = false;
  Duration? _lastJump;
  double _factor = 1;

  void reset({bool newLoad = false}) {
    _highSamples = _excessSamples = _lowSamples = 0;
    _delivering = false;
    _stalled = false;
    _factor = 1;
    if (newLoad) _lastJump = null;
  }

  ({double rate, bool jump}) sample({
    required Duration now,
    required double? cached,
    required double target,
    required bool followingLive,
    required bool buffering,
  }) {
    if (!followingLive) {
      reset();
      return (rate: 1.0, jump: false);
    }
    if (buffering && _delivering) _stalled = true;
    if (buffering || cached == null || !cached.isFinite || cached < 0) {
      _factor = 1;
      _highSamples = _excessSamples = _lowSamples = 0;
      return (rate: 1.0, jump: false);
    }
    _delivering = true;
    final double excess = cached - target;
    if (excess < 1) _stalled = false;
    _highSamples = _stalled && excess > 6 ? _highSamples + 1 : 0;
    if (_highSamples >= 3 &&
        (_lastJump == null || now - _lastJump! >= const Duration(minutes: 1))) {
      reset();
      _lastJump = now;
      return (rate: 1.0, jump: true);
    }
    // A segment arrival is a burst, not evidence of sustained drift.
    // Require two readings before changing direction. Rebuild a depleted
    // reserve gradually, without pausing or seeking on a low reading.
    _lowSamples = cached < target * 0.5 ? _lowSamples + 1 : 0;
    _excessSamples = excess > 1.5 ? _excessSamples + 1 : 0;
    if (_lowSamples >= 2 || (_factor < 1 && excess < -0.75)) {
      _factor = 0.98;
    } else if (_excessSamples >= 2 || (_factor > 1 && excess > 0.5)) {
      _factor = excess > 4 ? 1.08 : 1.04;
    } else {
      _factor = 1;
    }
    return (rate: _factor, jump: false);
  }
}
