/// One Twitch device-code sign-in, from the code request to the answer.
///
/// The user is shown a short code and an address; they confirm on any device
/// while this controller polls the native core at the pace Twitch asks for
/// (`interval`, slowed down on `slow_down`) until the code is authorized,
/// denied or expired, or the user cancels. No redirect is involved, so it works
/// on every platform.
///
/// The controller owns only the loop. The two calls and the clock are injected,
/// so the whole state machine is testable without the native library. It never
/// holds a token (the core keeps them) and its error is a short code.
library;

import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:fushi_twitch/fushi_twitch.dart'
    show DeviceAuthChallenge, DeviceAuthPoll, DeviceAuthStatus, TwitchException;

/// Where a sign-in is.
enum TwitchDeviceLoginState {
  /// Not started.
  idle,

  /// Asking Twitch for a code.
  starting,

  /// The code is on screen; polling for the user's confirmation.
  waiting,

  /// Signed in.
  authorized,

  /// The user refused on the Twitch page.
  denied,

  /// The code ran out before it was confirmed.
  expired,

  /// A request failed (see [TwitchDeviceLogin.errorCode]).
  failed,

  /// The user cancelled.
  cancelled,
}

typedef TwitchDeviceStart = Future<DeviceAuthChallenge> Function();
typedef TwitchDevicePoll = Future<DeviceAuthPoll> Function();
typedef TwitchWait = Future<void> Function(Duration duration);

/// Shortest and longest pause between two polls.
const Duration kTwitchDevicePollMin = Duration(seconds: 1);
const Duration kTwitchDevicePollMax = Duration(seconds: 60);

/// How much `slow_down` adds when Twitch gives no new interval.
const Duration kTwitchDeviceSlowDownStep = Duration(seconds: 5);

/// Consecutive network failures tolerated before the sign-in gives up.
const int kTwitchDeviceMaxTransientFailures = 5;

const Set<String> _transientCodes = <String>{
  'network',
  'timeout',
  'server_error',
  'http_status',
};

class TwitchDeviceLogin extends ChangeNotifier {
  TwitchDeviceLogin({
    required TwitchDeviceStart start,
    required TwitchDevicePoll poll,
    TwitchWait? wait,
    DateTime Function()? now,
  }) : _start = start,
       _poll = poll,
       _wait = wait ?? ((Duration d) => Future<void>.delayed(d)),
       _now = now ?? DateTime.now;

  final TwitchDeviceStart _start;
  final TwitchDevicePoll _poll;
  final TwitchWait _wait;
  final DateTime Function() _now;

  TwitchDeviceLoginState _state = TwitchDeviceLoginState.idle;
  DeviceAuthChallenge? _challenge;
  String? _errorCode;
  bool _cancelled = false;
  bool _disposed = false;
  Future<void>? _running;

  TwitchDeviceLoginState get state => _state;

  /// The code and address to show while [state] is `waiting`.
  DeviceAuthChallenge? get challenge => _challenge;

  /// Short code of what failed (`network`, `rate_limited`, ...), or null.
  String? get errorCode => _errorCode;

  /// A sign-in is in progress.
  bool get active =>
      _state == TwitchDeviceLoginState.starting ||
      _state == TwitchDeviceLoginState.waiting;

  /// Starts the sign-in. A second call while one runs shares it.
  Future<void> run() {
    final Future<void>? running = _running;
    if (running != null) return running;
    final Future<void> started = _loop().whenComplete(() => _running = null);
    _running = started;
    return started;
  }

  /// Stops the sign-in; the loop ends at its next step.
  void cancel() {
    if (_cancelled || !active) return;
    _cancelled = true;
    _set(TwitchDeviceLoginState.cancelled);
  }

  @override
  void dispose() {
    _cancelled = true;
    _disposed = true;
    super.dispose();
  }

  void _set(TwitchDeviceLoginState next, {String? errorCode}) {
    _state = next;
    _errorCode = errorCode;
    if (!_disposed) notifyListeners();
  }

  Duration _clamp(Duration value) {
    if (value < kTwitchDevicePollMin) return kTwitchDevicePollMin;
    if (value > kTwitchDevicePollMax) return kTwitchDevicePollMax;
    return value;
  }

  Future<void> _loop() async {
    _cancelled = false;
    _set(TwitchDeviceLoginState.starting);
    final DeviceAuthChallenge challenge;
    try {
      challenge = await _start();
    } on TwitchException catch (e) {
      if (!_cancelled) _set(TwitchDeviceLoginState.failed, errorCode: e.code);
      return;
    } on Object {
      if (!_cancelled) {
        _set(TwitchDeviceLoginState.failed, errorCode: 'malformed');
      }
      return;
    }
    if (_cancelled) return;
    _challenge = challenge;
    _set(TwitchDeviceLoginState.waiting);
    Duration interval = _clamp(challenge.interval);
    int transient = 0;
    while (!_cancelled) {
      await _wait(interval);
      if (_cancelled) return;
      if (!_now().isBefore(challenge.expiresAt)) {
        _set(TwitchDeviceLoginState.expired);
        return;
      }
      try {
        final DeviceAuthPoll result = await _poll();
        if (_cancelled) return;
        transient = 0;
        switch (result.status) {
          case DeviceAuthStatus.authorized:
            _set(TwitchDeviceLoginState.authorized);
            return;
          case DeviceAuthStatus.denied:
            _set(TwitchDeviceLoginState.denied);
            return;
          case DeviceAuthStatus.expired:
            _set(TwitchDeviceLoginState.expired);
            return;
          case DeviceAuthStatus.slowDown:
            // Twitch asked for a slower pace: never faster than before.
            final Duration asked =
                result.interval ?? interval + kTwitchDeviceSlowDownStep;
            interval = _clamp(
              asked > interval ? asked : interval + kTwitchDeviceSlowDownStep,
            );
          case DeviceAuthStatus.pending:
            final Duration? next = result.interval;
            if (next != null) interval = _clamp(next);
        }
      } on TwitchException catch (e) {
        if (_cancelled) return;
        if (e.code == 'cancelled') continue;
        if (e.code == 'rate_limited') {
          final Duration retry = e.retryAfter ?? Duration.zero;
          interval = _clamp(
            Duration(
              milliseconds: math.max(
                interval.inMilliseconds * 2,
                retry.inMilliseconds,
              ),
            ),
          );
          continue;
        }
        if (_transientCodes.contains(e.code) &&
            ++transient <= kTwitchDeviceMaxTransientFailures) {
          continue;
        }
        _set(TwitchDeviceLoginState.failed, errorCode: e.code);
        return;
      } on Object {
        if (_cancelled) return;
        _set(TwitchDeviceLoginState.failed, errorCode: 'malformed');
        return;
      }
    }
  }
}
