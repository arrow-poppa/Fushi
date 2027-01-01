import 'package:flutter_test/flutter_test.dart';
import 'package:fushi/src/media/video/video_live_catch_up.dart';

void main() {
  group('stalled live playlist', () {
    late LiveStallGuard guard;
    setUp(() => guard = LiveStallGuard());
    bool sample(
      int second, {
      int position = 5000,
      double? cache = 0,
      bool live = true,
      bool buffering = true,
    }) => guard.sample(
      now: Duration(seconds: second),
      positionMs: position,
      cached: cache,
      followingLive: live,
      buffering: buffering,
    );

    test('stationary empty buffer triggers even with missing readings', () {
      for (int i = 0; i < 8; i++) {
        expect(sample(i, cache: i.isEven ? null : double.nan), isFalse);
      }
      expect(sample(8), isTrue);
      guard.reset();
      expect(sample(9), isFalse);
    });

    test('pause, DVR, startup and normal playback cannot trigger recovery', () {
      for (int i = 0; i < 20; i++) {
        expect(sample(i, position: 0), isFalse);
      }
      for (int i = 20; i < 40; i++) {
        expect(sample(i, live: false), isFalse);
      }
      for (int i = 40; i < 60; i++) {
        expect(sample(i, buffering: false), isFalse);
      }
      expect(sample(60), isFalse);
    });

    test('progress or suspended polling breaks the observation window', () {
      for (int i = 0; i < 8; i++) {
        expect(sample(i), isFalse);
      }
      expect(sample(8, cache: 0.5), isFalse);
      for (int i = 9; i < 16; i++) {
        expect(sample(i, cache: 0.5), isFalse);
      }
      expect(sample(16, position: 5200), isFalse);
      expect(sample(55, position: 5200), isFalse);
      expect(sample(56, live: false), isFalse);
      for (int i = 57; i < 65; i++) {
        expect(sample(i), isFalse);
      }
      expect(sample(65), isTrue);
    });
  });

  group('live latency control', () {
    late LiveLatencyControl control;
    int seconds = 0;
    setUp(() {
      control = LiveLatencyControl();
      seconds = 0;
    });

    ({double rate, bool jump}) tick(
      double? cache, {
      bool following = true,
      bool stall = false,
    }) => control.sample(
      now: Duration(seconds: ++seconds),
      cached: cache,
      target: 2,
      followingLive: following,
      buffering: stall,
    );

    test('rate tapers and a missing sample restores normal playback', () {
      expect(tick(2).rate, 1);
      expect(tick(7).rate, 1);
      expect(tick(7).rate, 1.08);
      expect(tick(4).rate, 1.04);
      expect(tick(3).rate, 1.04);
      expect(tick(2.4).rate, 1);
      expect(tick(3).rate, 1);
      expect(tick(12).rate, 1);
      expect(tick(12).rate, 1.08);
      expect(tick(null).rate, 1);
      expect(tick(double.nan).rate, 1);
    });

    test('single segment spikes cannot start catch-up', () {
      for (final double cache in <double>[4, 2, 4, 2, 5, 1, 9, 2]) {
        expect(tick(cache), (rate: 1.0, jump: false));
      }
    });

    test('rebuild a low reserve gently and stop before catching up', () {
      expect(tick(0.7).rate, 1);
      expect(tick(0.6), (rate: 0.98, jump: false));
      expect(tick(1.1).rate, 0.98);
      expect(tick(1.5).rate, 1);
      expect(tick(0.8).rate, 1);
      expect(tick(0.4).rate, 0.98);
      expect(tick(0, stall: true).rate, 1);
      expect(tick(0.4).rate, 1);
      expect(tick(null).rate, 1);
      expect(tick(0.4).rate, 1);
      expect(tick(0.4).rate, 0.98);
      expect(tick(0.4, following: false).rate, 1);
      expect(tick(0.4).rate, 1);
    });

    test('a large cache alone never jumps and DVR cancels recovery', () {
      for (int i = 0; i < 10; i++) {
        expect(tick(14).jump, isFalse);
      }
      expect(tick(0, stall: true).rate, 1);
      expect(tick(12).jump, isFalse);
      expect(tick(12, following: false), (rate: 1.0, jump: false));
      for (int i = 0; i < 4; i++) {
        expect(tick(12).jump, isFalse);
      }
    });

    test('jump requires a stall, consecutive high samples and a cooldown', () {
      tick(2);
      tick(0, stall: true);
      expect(tick(11).jump, isFalse);
      expect(tick(5).jump, isFalse);
      expect(tick(11).jump, isFalse);
      expect(tick(11).jump, isFalse);
      expect(tick(11), (rate: 1.0, jump: true));
      tick(2);
      tick(0, stall: true);
      for (int i = 0; i < 5; i++) {
        expect(tick(11).jump, isFalse);
      }
      seconds += 60;
      expect(tick(11).jump, isTrue);
    });
  });

  group('shouldCatchUpLive', () {
    test('starts only well past the target', () {
      expect(
        shouldCatchUpLive(
          cachedSeconds: 8,
          targetSeconds: 6,
          catchingUp: false,
        ),
        isFalse,
      );
      expect(
        shouldCatchUpLive(
          cachedSeconds: 9.5,
          targetSeconds: 6,
          catchingUp: false,
        ),
        isTrue,
      );
    });

    test('goes on until the buffer is near the target', () {
      expect(
        shouldCatchUpLive(
          cachedSeconds: 7.5,
          targetSeconds: 6,
          catchingUp: true,
        ),
        isTrue,
      );
      expect(
        shouldCatchUpLive(
          cachedSeconds: 6.8,
          targetSeconds: 6,
          catchingUp: true,
        ),
        isFalse,
      );
    });
  });

  test('the target follows the segments the profile starts at', () {
    expect(liveCatchUpTargetSeconds('low_latency'), 4);
    expect(liveCatchUpTargetSeconds('standard'), 6);
    expect(liveCatchUpTargetSeconds('low_bandwidth'), 6);
    expect(liveCatchUpTargetSeconds(null), 6);
  });
}
