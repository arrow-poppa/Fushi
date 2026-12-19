import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:fushi/src/media/video/twitch/twitch_device_login.dart';
import 'package:fushi_twitch/fushi_twitch.dart'
    show
        DeviceAuthChallenge,
        DeviceAuthPoll,
        DeviceAuthStatus,
        TwitchAuthState,
        TwitchException;

final DateTime _t0 = DateTime.utc(2030, 1, 1);

DeviceAuthChallenge _challenge({
  Duration interval = const Duration(seconds: 5),
  Duration lifetime = const Duration(minutes: 10),
}) => DeviceAuthChallenge(
  userCode: 'ABCD-EFGH',
  verificationUri: 'https://verify.example/activate',
  expiresAt: _t0.add(lifetime),
  interval: interval,
);

DeviceAuthPoll _pending([Duration? interval]) =>
    DeviceAuthPoll(status: DeviceAuthStatus.pending, interval: interval);

const DeviceAuthPoll _authorized = DeviceAuthPoll(
  status: DeviceAuthStatus.authorized,
  auth: TwitchAuthState(authenticated: true, userId: '1', login: 'someone'),
);

/// A login whose time is virtual: every wait advances the clock and is recorded.
class _Harness {
  _Harness({
    required this.polls,
    DeviceAuthChallenge? challenge,
    Future<DeviceAuthChallenge> Function()? start,
  }) {
    login = TwitchDeviceLogin(
      start: start ?? () async => challenge ?? _challenge(),
      poll: () async {
        pollCount++;
        final Object next = polls.removeAt(0);
        if (next is DeviceAuthPoll) return next;
        if (next is Exception) throw next;
        if (next is Error) throw next;
        throw StateError('Unexpected poll fixture');
      },
      wait: (Duration d) async {
        waits.add(d);
        clock = clock.add(d);
      },
      now: () => clock,
    );
    login.addListener(() => states.add(login.state));
  }

  /// Each entry is a [DeviceAuthPoll] to return or an error to throw.
  final List<Object> polls;
  final List<Duration> waits = <Duration>[];
  final List<TwitchDeviceLoginState> states = <TwitchDeviceLoginState>[];
  late final TwitchDeviceLogin login;
  DateTime clock = _t0;
  int pollCount = 0;
}

void main() {
  group('outcomes', () {
    test('pending, pending, authorized', () async {
      final _Harness h = _Harness(
        polls: <Object>[_pending(), _pending(), _authorized],
      );
      expect(h.login.state, TwitchDeviceLoginState.idle);
      expect(h.login.active, isFalse);
      await h.login.run();
      expect(h.states, <TwitchDeviceLoginState>[
        TwitchDeviceLoginState.starting,
        TwitchDeviceLoginState.waiting,
        TwitchDeviceLoginState.authorized,
      ]);
      expect(h.waits, const <Duration>[
        Duration(seconds: 5),
        Duration(seconds: 5),
        Duration(seconds: 5),
      ]);
      expect(h.login.challenge?.userCode, 'ABCD-EFGH');
      expect(h.login.errorCode, isNull);
      expect(h.login.active, isFalse);
    });

    test('denied and expired answers end the sign-in', () async {
      final _Harness denied = _Harness(
        polls: <Object>[const DeviceAuthPoll(status: DeviceAuthStatus.denied)],
      );
      await denied.login.run();
      expect(denied.login.state, TwitchDeviceLoginState.denied);

      final _Harness expired = _Harness(
        polls: <Object>[const DeviceAuthPoll(status: DeviceAuthStatus.expired)],
      );
      await expired.login.run();
      expect(expired.login.state, TwitchDeviceLoginState.expired);
    });

    test('the code expiring by the clock stops before another poll', () async {
      final _Harness h = _Harness(
        challenge: _challenge(lifetime: const Duration(seconds: 12)),
        polls: <Object>[_pending(), _pending(), _pending()],
      );
      await h.login.run();
      expect(h.login.state, TwitchDeviceLoginState.expired);
      expect(h.pollCount, 2, reason: 'polled at 5 s and 10 s, not at 15 s');
    });

    test(
      'a failed start reports its code, anything else is malformed',
      () async {
        final _Harness twitch = _Harness(
          polls: <Object>[],
          start: () async => throw const TwitchException('network'),
        );
        await twitch.login.run();
        expect(twitch.login.state, TwitchDeviceLoginState.failed);
        expect(twitch.login.errorCode, 'network');
        expect(twitch.pollCount, 0);

        final _Harness other = _Harness(
          polls: <Object>[],
          start: () async => throw StateError('boom'),
        );
        await other.login.run();
        expect(other.login.state, TwitchDeviceLoginState.failed);
        expect(other.login.errorCode, 'malformed');
      },
    );

    test('a poll that throws something else fails as malformed', () async {
      final _Harness h = _Harness(polls: <Object>[StateError('boom')]);
      await h.login.run();
      expect(h.login.state, TwitchDeviceLoginState.failed);
      expect(h.login.errorCode, 'malformed');
    });

    test('a second run while one is active shares it', () async {
      int starts = 0;
      final _Harness h = _Harness(
        polls: <Object>[_authorized],
        start: () async {
          starts++;
          return _challenge();
        },
      );
      final Future<void> first = h.login.run();
      final Future<void> second = h.login.run();
      expect(identical(first, second), isTrue);
      await first;
      expect(starts, 1);
    });
  });

  group('pace', () {
    test(
      'the interval asked by the answer is used, within 1 s to 60 s',
      () async {
        final _Harness h = _Harness(
          polls: <Object>[
            _pending(const Duration(seconds: 2)),
            _pending(const Duration(milliseconds: 100)),
            _pending(const Duration(minutes: 5)),
            _authorized,
          ],
        );
        await h.login.run();
        expect(h.waits, const <Duration>[
          Duration(seconds: 5),
          Duration(seconds: 2),
          Duration(seconds: 1),
          Duration(seconds: 60),
        ]);
      },
    );

    test('the challenge interval is clamped too', () async {
      final _Harness fast = _Harness(
        challenge: _challenge(interval: Duration.zero),
        polls: <Object>[_authorized],
      );
      await fast.login.run();
      expect(fast.waits.single, const Duration(seconds: 1));
    });

    test('slow_down never speeds up', () async {
      final _Harness h = _Harness(
        polls: <Object>[
          const DeviceAuthPoll(status: DeviceAuthStatus.slowDown),
          // Asks for less than the current pace: still slower than before.
          const DeviceAuthPoll(
            status: DeviceAuthStatus.slowDown,
            interval: Duration(seconds: 3),
          ),
          // Asks for more than the current pace: that is taken.
          const DeviceAuthPoll(
            status: DeviceAuthStatus.slowDown,
            interval: Duration(seconds: 30),
          ),
          _authorized,
        ],
      );
      await h.login.run();
      expect(h.waits, const <Duration>[
        Duration(seconds: 5),
        Duration(seconds: 10),
        Duration(seconds: 15),
        Duration(seconds: 30),
      ]);
    });
  });

  group('errors while waiting', () {
    test('a cancelled poll is simply asked again', () async {
      final _Harness h = _Harness(
        polls: <Object>[const TwitchException('cancelled'), _authorized],
      );
      await h.login.run();
      expect(h.login.state, TwitchDeviceLoginState.authorized);
      expect(h.pollCount, 2);
    });

    test('rate limiting doubles the pace or follows Retry-After', () async {
      final _Harness doubled = _Harness(
        polls: <Object>[const TwitchException('rate_limited'), _authorized],
      );
      await doubled.login.run();
      expect(doubled.waits, const <Duration>[
        Duration(seconds: 5),
        Duration(seconds: 10),
      ]);

      final _Harness told = _Harness(
        polls: <Object>[
          const TwitchException(
            'rate_limited',
            retryAfter: Duration(seconds: 30),
          ),
          const TwitchException(
            'rate_limited',
            retryAfter: Duration(minutes: 10),
          ),
          _authorized,
        ],
      );
      await told.login.run();
      expect(told.waits, const <Duration>[
        Duration(seconds: 5),
        Duration(seconds: 30),
        Duration(seconds: 60),
      ]);
    });

    test('a few network failures in a row are tolerated', () async {
      final _Harness h = _Harness(
        polls: <Object>[
          for (int i = 0; i < kTwitchDeviceMaxTransientFailures; i++)
            const TwitchException('network'),
          _authorized,
        ],
      );
      await h.login.run();
      expect(h.login.state, TwitchDeviceLoginState.authorized);
    });

    test('too many in a row fail with the last code', () async {
      final _Harness h = _Harness(
        polls: <Object>[
          for (int i = 0; i <= kTwitchDeviceMaxTransientFailures; i++)
            const TwitchException('timeout'),
          _authorized,
        ],
      );
      await h.login.run();
      expect(h.login.state, TwitchDeviceLoginState.failed);
      expect(h.login.errorCode, 'timeout');
      expect(h.pollCount, kTwitchDeviceMaxTransientFailures + 1);
    });

    test('an answer in between resets the failure count', () async {
      final _Harness h = _Harness(
        polls: <Object>[
          for (int i = 0; i < kTwitchDeviceMaxTransientFailures; i++)
            const TwitchException('server_error'),
          _pending(),
          for (int i = 0; i < kTwitchDeviceMaxTransientFailures; i++)
            const TwitchException('server_error'),
          _authorized,
        ],
      );
      await h.login.run();
      expect(h.login.state, TwitchDeviceLoginState.authorized);
    });

    test('any other error code fails at once and is kept', () async {
      final _Harness h = _Harness(
        polls: <Object>[const TwitchException('invalid_client'), _authorized],
      );
      await h.login.run();
      expect(h.login.state, TwitchDeviceLoginState.failed);
      expect(h.login.errorCode, 'invalid_client');
      expect(h.pollCount, 1);
    });
  });

  group('cancel', () {
    test(
      'while waiting: no further poll and the state stays cancelled',
      () async {
        final Completer<void> gate = Completer<void>();
        int polls = 0;
        final TwitchDeviceLogin login = TwitchDeviceLogin(
          start: () async => _challenge(),
          poll: () async {
            polls++;
            return _pending();
          },
          wait: (Duration d) => gate.future,
          now: () => _t0,
        );
        final Future<void> running = login.run();
        await Future<void>.delayed(Duration.zero);
        expect(login.state, TwitchDeviceLoginState.waiting);
        expect(login.active, isTrue);
        login.cancel();
        expect(login.state, TwitchDeviceLoginState.cancelled);
        expect(login.active, isFalse);
        gate.complete();
        await running;
        expect(polls, 0);
        expect(login.state, TwitchDeviceLoginState.cancelled);
        login.dispose();
      },
    );

    test('while asking for the code: the late answer is ignored', () async {
      final Completer<DeviceAuthChallenge> gate =
          Completer<DeviceAuthChallenge>();
      int polls = 0;
      final TwitchDeviceLogin login = TwitchDeviceLogin(
        start: () => gate.future,
        poll: () async {
          polls++;
          return _authorized;
        },
        wait: (Duration d) async {},
        now: () => _t0,
      );
      final Future<void> running = login.run();
      expect(login.state, TwitchDeviceLoginState.starting);
      login.cancel();
      gate.complete(_challenge());
      await running;
      expect(login.state, TwitchDeviceLoginState.cancelled);
      expect(login.challenge, isNull);
      expect(polls, 0);
      login.dispose();
    });

    test(
      'an error that arrives after the cancel does not replace it',
      () async {
        final Completer<DeviceAuthChallenge> gate =
            Completer<DeviceAuthChallenge>();
        final TwitchDeviceLogin login = TwitchDeviceLogin(
          start: () => gate.future,
          poll: () async => _authorized,
          wait: (Duration d) async {},
          now: () => _t0,
        );
        final Future<void> running = login.run();
        login.cancel();
        gate.completeError(const TwitchException('network'));
        await running;
        expect(login.state, TwitchDeviceLoginState.cancelled);
        expect(login.errorCode, isNull);
        login.dispose();
      },
    );

    test('cancelling a finished sign-in changes nothing', () async {
      final _Harness h = _Harness(polls: <Object>[_authorized]);
      await h.login.run();
      h.login.cancel();
      expect(h.login.state, TwitchDeviceLoginState.authorized);
    });

    test('a new run after a cancel starts again', () async {
      int polls = 0;
      final Completer<void> gate = Completer<void>();
      bool first = true;
      final TwitchDeviceLogin login = TwitchDeviceLogin(
        start: () async => _challenge(),
        poll: () async {
          polls++;
          return _authorized;
        },
        wait: (Duration d) {
          if (first) {
            first = false;
            return gate.future;
          }
          return Future<void>.value();
        },
        now: () => _t0,
      );
      final Future<void> one = login.run();
      await Future<void>.delayed(Duration.zero);
      login.cancel();
      gate.complete();
      await one;
      await login.run();
      expect(login.state, TwitchDeviceLoginState.authorized);
      expect(polls, 1);
      login.dispose();
    });

    test('disposing mid-loop ends it quietly', () async {
      final Completer<void> gate = Completer<void>();
      final TwitchDeviceLogin login = TwitchDeviceLogin(
        start: () async => _challenge(),
        poll: () async => _authorized,
        wait: (Duration d) => gate.future,
        now: () => _t0,
      );
      final Future<void> running = login.run();
      await Future<void>.delayed(Duration.zero);
      login.dispose();
      gate.complete();
      await running;
    });
  });
}
