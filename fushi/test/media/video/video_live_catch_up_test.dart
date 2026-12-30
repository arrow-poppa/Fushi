import 'package:flutter_test/flutter_test.dart';
import 'package:fushi/src/media/video/video_live_catch_up.dart';

void main() {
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
