import 'package:flutter_test/flutter_test.dart';
import 'package:fushi/src/media/video/video_live_catch_up.dart';

void main() {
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
      expect(tick(7).rate, 1.18);
      expect(tick(4).rate, 1.08);
      expect(tick(3).rate, 1.04);
      expect(tick(2.4).rate, 1);
      expect(tick(3).rate, 1);
      expect(tick(12).rate, 1.18);
      expect(tick(null).rate, 1);
      expect(tick(double.nan).rate, 1);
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
