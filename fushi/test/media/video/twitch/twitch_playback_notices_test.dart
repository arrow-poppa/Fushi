import 'package:flutter/foundation.dart' show ValueListenable;
import 'package:flutter_test/flutter_test.dart';
import 'package:fushi/src/media/video/twitch/twitch_playback_launcher.dart';
import 'package:fushi/src/media/video/twitch/twitch_strings.dart';
import 'package:fushi/src/media/video/twitch/twitch_video_client.dart';
import 'package:fushi/src/media/video/video_live_chat_controller.dart'
    show VideoLiveChatController;
import 'package:fushi_twitch/fushi_twitch.dart';

// What the player says over the video about its stream: a proxy that did not
// answer, and a web session (docs/agent/decision-board.md, Round 5) the stream
// had to do without.

const String _rejected = 'web_session_rejected';
const String _integrity = 'web_session_failed:integrity_required';
const String _timeout = 'web_session_failed:timeout';

ResolvedPlaybackSource _source({
  String resolver = 'direct',
  String mediaType = 'hls',
  List<String> warnings = const <String>[],
}) => ResolvedPlaybackSource.fromJson(<String, Object?>{
  'sourceUri': 'https://example.org/stream',
  'mediaType': mediaType,
  'recoveryMetadata': <String, Object?>{
    'resolver': resolver,
    'warnings': warnings,
  },
});

/// The hub's side: a refusal is handed out once.
final class _Rejections {
  bool pending = false;
  int asked = 0;

  bool take() {
    asked++;
    final bool was = pending;
    pending = false;
    return was;
  }
}

VideoLiveChatController _noChat(ValueListenable<int?> position) =>
    throw UnimplementedError();

void main() {
  group('the web session', () {
    TwitchWebSessionFallback? observe(
      TwitchWebSessionWatch watch,
      List<String> warnings, {
      bool rejected = false,
    }) => watch.observe(_source(warnings: warnings), rejected: rejected);

    test('says nothing when it was used, or when there is none', () {
      final TwitchWebSessionWatch watch = TwitchWebSessionWatch();
      expect(observe(watch, const <String>[]), isNull);
      // Warnings about something else, and one that only looks like it.
      expect(
        observe(watch, const <String>[
          'variants_unavailable',
          'web_session',
          'web_session_failed',
          'not_web_session_rejected',
        ]),
        isNull,
      );
    });

    test('that was refused is told apart from one that only failed', () {
      expect(
        observe(TwitchWebSessionWatch(), const <String>[_rejected]),
        TwitchWebSessionFallback.rejected,
      );
      expect(
        observe(TwitchWebSessionWatch(), const <String>[_integrity]),
        TwitchWebSessionFallback.integrityRequired,
      );
      for (final String warning in <String>[
        _timeout,
        'web_session_failed:network',
        // Twitch's playlist service refused, not the session.
        'web_session_failed:unauthorized',
        'web_session_failed:something_new',
        'web_session_failed:',
      ]) {
        expect(
          observe(TwitchWebSessionWatch(), <String>[warning]),
          TwitchWebSessionFallback.failed,
          reason: warning,
        );
      }
    });

    test('is found among the other warnings of a source', () {
      expect(
        observe(TwitchWebSessionWatch(), const <String>[
          'variants_unavailable',
          _timeout,
        ]),
        TwitchWebSessionFallback.failed,
      );
    });

    test('that keeps failing is told once per player', () {
      final TwitchWebSessionWatch watch = TwitchWebSessionWatch();
      expect(
        observe(watch, const <String>[_timeout]),
        TwitchWebSessionFallback.failed,
      );
      expect(observe(watch, const <String>[_timeout]), isNull);
      expect(observe(watch, const <String>[_integrity]), isNull);
      // A stream that works in between does not start it again.
      expect(observe(watch, const <String>[]), isNull);
      expect(observe(watch, const <String>[_timeout]), isNull);
    });

    test('refused where nobody was told is told by the next stream', () {
      final TwitchWebSessionWatch watch = TwitchWebSessionWatch();
      expect(
        observe(watch, const <String>[], rejected: true),
        TwitchWebSessionFallback.rejected,
      );
      expect(observe(watch, const <String>[]), isNull);
    });

    test('refused after it failed is told, and so is the next one refused', () {
      final TwitchWebSessionWatch watch = TwitchWebSessionWatch();
      observe(watch, const <String>[_timeout]);
      expect(
        observe(watch, const <String>[_rejected]),
        TwitchWebSessionFallback.rejected,
      );
      expect(observe(watch, const <String>[]), isNull, reason: 'it is gone');
      expect(
        observe(watch, const <String>[_rejected]),
        TwitchWebSessionFallback.rejected,
        reason: 'only a session linked since can be refused again',
      );
    });
  });

  group('the notice', () {
    test('is about each reason in its own words', () {
      final Set<String> texts = <String>{
        for (final String warning in <String>[_rejected, _integrity, _timeout])
          TwitchPlaybackNotices(
            takeRejection: _Rejections().take,
          ).noticeFor(_source(warnings: <String>[warning]))!,
      };
      expect(texts, <String>{
        TwitchText.webSessionRejectedNotice,
        TwitchText.webSessionIntegrityNotice,
        TwitchText.webSessionFailedNotice,
      });
      for (final String text in texts) {
        // The code is for the diagnostics, and nothing is promised about ads.
        expect(text, isNot(contains('_')));
        expect(text.toLowerCase(), isNot(contains(' ads')));
      }
    });

    test('of one refusal is one, whoever reported it', () {
      final _Rejections rejections = _Rejections()..pending = true;
      final TwitchPlaybackNotices notices = TwitchPlaybackNotices(
        takeRejection: rejections.take,
      );
      // The hub and the source both know.
      expect(
        notices.noticeFor(_source(warnings: const <String>[_rejected])),
        TwitchText.webSessionRejectedNotice,
      );
      expect(notices.noticeFor(_source()), isNull);
      expect(rejections.asked, 2);
    });

    test('of a takeover and a session is one text with both', () {
      final TwitchPlaybackNotices notices = TwitchPlaybackNotices(
        takeRejection: _Rejections().take,
      );
      String? notice(ResolvedPlaybackSource source) =>
          notices.noticeFor(source, asksProxiesFirst: true);

      expect(notice(_source(resolver: 'custom')), isNull);
      expect(
        notice(_source(warnings: const <String>[_timeout])),
        '${TwitchText.takeoverNotice(customEndpoint: false)} '
        '${TwitchText.webSessionFailedNotice}',
      );
      // Still on Twitch, still without the session: nothing new.
      expect(notice(_source(warnings: const <String>[_timeout])), isNull);
      // The proxy came back and stopped again: only that is new.
      expect(notice(_source(resolver: 'custom')), isNull);
      expect(
        notice(_source(warnings: const <String>[_timeout])),
        TwitchText.takeoverNotice(customEndpoint: false),
      );
    });

    test('of a takeover does not leave a refusal behind', () {
      final _Rejections rejections = _Rejections()..pending = true;
      final TwitchPlaybackNotices notices = TwitchPlaybackNotices(
        takeRejection: rejections.take,
      );
      final String text = notices.noticeFor(
        _source(),
        asksProxiesFirst: true,
        customEndpoint: true,
      )!;
      expect(text, contains(TwitchText.takeoverNotice(customEndpoint: true)));
      expect(text, contains(TwitchText.webSessionRejectedNotice));
      expect(rejections.pending, isFalse);
    });
  });

  group('the player', () {
    test('of a live channel hands the notice out with its stream', () async {
      final TwitchPlaybackNotices notices = TwitchPlaybackNotices(
        takeRejection: _Rejections().take,
      );
      List<String> warnings = const <String>[_rejected];
      final TwitchVideoClient video = TwitchVideoClient(
        channel: 'test',
        title: 'Test',
        latencyProfile: 'standard',
        chat: _noChat,
        resolve: () async => _source(warnings: warnings),
        noticeFor: notices.noticeFor,
      );
      addTearDown(video.close);
      expect(video.takeStreamNotice(), isNull, reason: 'nothing loaded yet');
      await video.remoteVideoStreamUrls(video.info.id);
      expect(video.takeStreamNotice(), TwitchText.webSessionRejectedNotice);
      warnings = const <String>[];
      await video.remoteVideoStreamUrls(video.info.id);
      expect(video.takeStreamNotice(), isNull);
    });

    test('of a video or a clip does too, for the source it was opened with '
        'and the ones after it', () async {
      for (final (TwitchVideoKind kind, String mediaType)
          in <(TwitchVideoKind, String)>[
            (TwitchVideoKind.vod, 'hls'),
            (TwitchVideoKind.clip, 'mp4'),
          ]) {
        final TwitchVideoClient video = TwitchVideoClient.recording(
          kind: kind,
          mediaId: 'x1',
          title: 'x',
          latencyProfile: 'standard',
          initialSource: _source(
            mediaType: mediaType,
            warnings: const <String>[_integrity],
          ),
          resolve: () async => _source(
            mediaType: mediaType,
            warnings: const <String>[_integrity],
          ),
          noticeFor: TwitchPlaybackNotices(
            takeRejection: _Rejections().take,
          ).noticeFor,
        );
        addTearDown(video.close);
        await video.remoteVideoStreamUrls(video.info.id);
        expect(
          video.takeStreamNotice(),
          TwitchText.webSessionIntegrityNotice,
          reason: kind.name,
        );
        await video.remoteVideoStreamUrls(video.info.id);
        expect(video.takeStreamNotice(), isNull, reason: kind.name);
      }
    });
  });
}
