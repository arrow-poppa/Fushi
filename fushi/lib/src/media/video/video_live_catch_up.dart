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

/// How many seconds behind the newest downloaded segment a live stream played
/// with [latencyProfile] is meant to be: the segments FFmpeg starts at, about
/// two seconds each on Twitch.
double liveCatchUpTargetSeconds(String? latencyProfile) =>
    latencyProfile == 'low_latency' ? 4 : 6;

/// Whether to play faster now. [cachedSeconds] is libmpv's
/// `demuxer-cache-duration`, [catchingUp] whether the last answer was yes.
bool shouldCatchUpLive({
  required double cachedSeconds,
  required double targetSeconds,
  required bool catchingUp,
}) => catchingUp
    ? cachedSeconds > targetSeconds + kLiveCatchUpStopMargin
    : cachedSeconds > targetSeconds + kLiveCatchUpStartMargin;
