import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:fushi/src/media/video/twitch/twitch_playback_launcher.dart';
import 'package:fushi/src/media/video/twitch/twitch_prefs.dart';
import 'package:fushi/src/media/video/twitch/twitch_strings.dart';
import 'package:fushi_twitch/fushi_twitch.dart';

ResolvedPlaybackSource _mp4() =>
    ResolvedPlaybackSource.fromJson(<String, Object?>{
      'sourceUri': 'https://clips.example/a.mp4',
      'mediaType': 'mp4',
      'recoveryMetadata': <String, Object?>{'resolver': 'direct'},
    });

void main() {
  test('one launch of a thing at a time, free again however it ends', () async {
    final TwitchLaunchGate gate = TwitchLaunchGate();
    final Completer<int> first = Completer<int>();
    final Future<int?> running = gate.run('vod:1', () => first.future);
    expect(gate.value, 'vod:1');

    int asked = 0;
    expect(await gate.run('vod:1', () async => ++asked), isNull);
    expect(asked, 0);
    first.complete(7);
    expect(await running, 7);
    expect(gate.value, isNull);

    await expectLater(
      gate.run<int>('vod:2', () async => throw const TwitchException('closed')),
      throwsA(isA<TwitchException>()),
    );
    expect(gate.value, isNull);
  });

  test('the latest tap wins, and what it replaces opens nothing', () async {
    final TwitchLaunchGate gate = TwitchLaunchGate();
    final Completer<int> first = Completer<int>();
    final Completer<int> second = Completer<int>();
    final Completer<int> third = Completer<int>();
    final Future<int?> replaced = gate.run('live:a', () => first.future);
    final Future<int?> failed = gate.run('live:b', () => second.future);
    final Future<int?> latest = gate.run('live:c', () => third.future);
    expect(gate.value, 'live:c');

    first.complete(1);
    second.completeError(const TwitchException('timeout'));
    expect(await replaced, isNull);
    expect(await failed, isNull);
    expect(gate.value, 'live:c');
    third.complete(3);
    expect(await latest, 3);
    expect(gate.value, isNull);
  });

  test('what opens without asking replaces a launch on its way', () async {
    final TwitchLaunchGate gate = TwitchLaunchGate();
    final Completer<int> asked = Completer<int>();
    final Future<int?> replaced = gate.run('live:a', () => asked.future);
    gate.supersede();
    expect(gate.value, isNull);
    asked.complete(1);
    expect(await replaced, isNull);
    expect(await gate.run('live:a', () async => 2), 2);
  });

  test('a launch nobody waits for any more is asked again', () async {
    final TwitchLaunchGate gate = TwitchLaunchGate();
    final Completer<int> left = Completer<int>();
    bool waiting = true;
    final Future<int?> abandoned = gate.run(
      'vod:1',
      () => left.future,
      wanted: () => waiting,
    );
    waiting = false;
    expect(await gate.run('vod:1', () async => 2), 2);
    left.complete(1);
    expect(await abandoned, isNull);
    expect(gate.value, isNull);
  });

  test('a clip plays its MP4 file, which a stream may not be', () async {
    final TwitchPlaybackPlan clip = await planTwitchPlayback(
      source: TwitchPlaybackSource.twitch,
      asksProxiesFirst: false,
      resolve: () async => _mp4(),
      mediaTypes: const <String>{'mp4'},
    );
    expect(clip, isA<TwitchLibmpvPlaybackPlan>());

    final TwitchPlaybackPlan stream = await planTwitchPlayback(
      source: TwitchPlaybackSource.twitch,
      asksProxiesFirst: false,
      resolve: () async => _mp4(),
    );
    expect(
      stream,
      isA<TwitchOfficialEmbedPlaybackPlan>()
          .having((p) => p.fallbackErrorCode, 'code', 'invalid_source')
          .having((p) => p.fallbackFromTwitch, 'from Twitch', isTrue),
    );
  });

  test('a video asked for as the session closes opens nothing', () async {
    Future<TwitchPlaybackPlan?> plan(String code) => planTwitchRecording(
      source: TwitchPlaybackSource.twitch,
      mediaTypes: const <String>{'hls'},
      resolve: () async => throw TwitchException(code),
    );
    expect(await plan('closed'), isNull);
    expect(await plan('cancelled'), isNull);
    expect(
      await plan('timeout'),
      isA<TwitchOfficialEmbedPlaybackPlan>().having(
        (p) => p.fallbackErrorCode,
        'code',
        'timeout',
      ),
    );
  });

  test('the reason over a video or clip does not speak of a channel', () {
    String notice(String code) => TwitchText.fallbackNotice(
      customEndpoint: false,
      errorCode: code,
      fromTwitch: true,
      recording: true,
    );
    expect(notice('not_found'), contains('video or clip'));
    expect(notice('not_found'), isNot(contains('channel')));
    expect(notice('forbidden'), contains('subscribers only'));
    expect(notice('forbidden'), contains('blocked in your region'));
  });
}
