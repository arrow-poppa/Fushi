/// Pure playback routing between Fushi's libmpv player and Twitch's official
/// embedded player. The video source decides what the native resolver asks (the
/// picked proxy or the user's endpoints first, then Twitch itself); the official
/// player is the last resort when resolution fails. [TwitchLaunchGate] lets the
/// latest tap decide which player opens.
///
/// No Flutter UI, no HTTP client, no credentials.
library;

import 'package:flutter/foundation.dart';
import 'package:fushi/src/media/video/twitch/twitch_prefs.dart';
import 'package:fushi/src/media/video/twitch/twitch_strings.dart';
import 'package:fushi/src/media/video/twitch/twitch_video_client.dart';
import 'package:fushi_twitch/fushi_twitch.dart';

final RegExp _kChannelPattern = RegExp(r'^[a-z0-9_]{1,25}$');
final RegExp _kVodIdPattern = RegExp(r'^[0-9]{1,20}$');
final RegExp _kClipSlugPattern = RegExp(r'^[A-Za-z0-9_-]{1,128}$');

/// Host of Twitch's official embedded player.
const String kTwitchOfficialEmbedHost = 'player.twitch.tv';

/// Host of Twitch's official embedded clip player.
const String kTwitchOfficialClipsEmbedHost = 'clips.twitch.tv';

/// Parent identifier passed to Twitch's embedded player in a top-level WebView.
///
/// In a top-level mobile/desktop WebView (outside an HTML `<iframe>`), Twitch's
/// embed script checks for a non-empty `parent` query parameter without an
/// ancestor frame origin.
const String kTwitchOfficialEmbedParent = 'fushi';

/// Builds the official Twitch embedded live player URL for [channel], or null
/// when [channel] is not a valid Twitch login.
///
/// Never includes OAuth tokens, cookies, or user identifiers.
Uri? twitchOfficialEmbedUri(String channel) {
  final String clean = channel.trim().toLowerCase();
  if (!_kChannelPattern.hasMatch(clean)) return null;
  return Uri.https(kTwitchOfficialEmbedHost, '/', <String, String>{
    'channel': clean,
    'muted': 'false',
    'parent': kTwitchOfficialEmbedParent,
  });
}

/// Builds the official Twitch embedded VOD player URL for [videoId], or null
/// when [videoId] is not a valid numeric VOD identifier.
Uri? twitchOfficialVodEmbedUri(String videoId) {
  final String clean = videoId.trim();
  if (!_kVodIdPattern.hasMatch(clean)) return null;
  return Uri.https(kTwitchOfficialEmbedHost, '/', <String, String>{
    'video': clean,
    'muted': 'false',
    'parent': kTwitchOfficialEmbedParent,
  });
}

/// Builds the official Twitch embedded clip player URL for [clipId], or null
/// when [clipId] is not a valid clip slug. [autoplay] and [muted] are sent only
/// when given, so the plain call keeps the embed's own defaults.
Uri? twitchOfficialClipEmbedUri(String clipId, {bool? autoplay, bool? muted}) {
  final String clean = clipId.trim();
  if (!_kClipSlugPattern.hasMatch(clean)) return null;
  return Uri.https(kTwitchOfficialClipsEmbedHost, '/embed', <String, String>{
    'clip': clean,
    'parent': kTwitchOfficialEmbedParent,
    if (autoplay != null) 'autoplay': autoplay ? 'true' : 'false',
    if (muted != null) 'muted': muted ? 'true' : 'false',
  });
}

/// Whether the official embed WebView should allow navigating to [uri].
///
/// Subframes are allowed so Twitch's player can load its scripts and media;
/// top-level main-frame navigation stays confined to `https://player.twitch.tv`
/// and `https://clips.twitch.tv` (plus `about:blank` during teardown).
bool twitchOfficialEmbedAllowsNavigation(
  Uri? uri, {
  required bool isForMainFrame,
}) {
  if (!isForMainFrame) return true;
  if (uri == null) return false;
  if (uri.scheme == 'about' && uri.path == 'blank') return true;
  final String host = uri.host.toLowerCase();
  return uri.scheme == 'https' &&
      (host == kTwitchOfficialEmbedHost ||
          host == kTwitchOfficialClipsEmbedHost) &&
      uri.userInfo.isEmpty;
}

/// Playback plan produced by [planTwitchPlayback].
sealed class TwitchPlaybackPlan {
  const TwitchPlaybackPlan();
}

/// Play the resolved HLS manifest in Fushi's libmpv player.
final class TwitchLibmpvPlaybackPlan extends TwitchPlaybackPlan {
  const TwitchLibmpvPlaybackPlan(this.initialSource);

  final ResolvedPlaybackSource initialSource;
}

/// Play in Twitch's official embedded player (either because it is selected as
/// default or as an automatic fallback after proxy/custom resolution failed).
final class TwitchOfficialEmbedPlaybackPlan extends TwitchPlaybackPlan {
  const TwitchOfficialEmbedPlaybackPlan({
    this.fallbackErrorCode,
    this.fallbackHttpStatus,
    this.fallbackDetail,
    this.fallbackFromTwitch = false,
  });

  /// Short value-free error code from the failed proxy/custom attempt (resolved
  /// from underlying per-endpoint failures when `endpoint_failed` wraps them),
  /// or null when the official player was chosen directly.
  final String? fallbackErrorCode;

  /// Optional HTTP status code reported by the failed proxy/custom attempt
  /// (for example `403` for a region/WAF block or `502` for a gateway error).
  final int? fallbackHttpStatus;

  /// Short value-free diagnostic summary (`endpointId:reason[:status]`), never
  /// carrying URLs, tokens, or response bodies.
  final String? fallbackDetail;

  /// True when the failure that decided [fallbackErrorCode] came from Twitch's
  /// own stream, not from a proxy or custom endpoint: the notice then names
  /// Twitch, not the proxy.
  final bool fallbackFromTwitch;

  bool get isFallback => fallbackErrorCode != null;
}

const Set<String> _kNonFallbackErrorCodes = <String>{
  'cancelled',
  'closed',
  'invalid_channel',
};

const Set<String> _kKnownFailureReasons = <String>{
  'integrity_required',
  'direct_unavailable',
  'forbidden',
  'timeout',
  'network',
  'playlist_invalid',
  'malformed',
  'server_error',
  'http_status',
  'rate_limited',
  'blocked_by_filter',
  'circuit_open',
  'response_too_large',
  'redirect_blocked',
  'not_found',
  'no_endpoint',
  'unauthorized',
  'invalid_source',
  'configuration_required',
};

const List<String> _kFailureReasonPriority = <String>[
  'integrity_required',
  'direct_unavailable',
  'forbidden',
  'blocked_by_filter',
  'playlist_invalid',
  'malformed',
  'timeout',
  'network',
  'rate_limited',
  'server_error',
  'http_status',
  'response_too_large',
  'redirect_blocked',
  'not_found',
  'circuit_open',
];

final RegExp _kFailureEntryPattern = RegExp(
  r'^([A-Za-z0-9_.-]+):([a-z_]+)(?::([0-9]{3}))?$',
);

/// The source name the core gives Twitch's own stream in a failure entry
/// (`direct:forbidden:403`). The user's endpoints appear under their own ids.
const String _kDirectSource = 'direct';

/// Reasons only Twitch's own stream can give: with no entry to say where a
/// failure came from, these still name it.
const Set<String> _kTwitchOnlyReasons = <String>{
  'integrity_required',
  'direct_unavailable',
  'authorization_required',
};

/// Extracts the most actionable underlying error code, HTTP status, and
/// value-free diagnostic summary from a native resolver [TwitchException].
///
/// [fromTwitch] says the reason that was picked is Twitch's own: the `direct`
/// source reported it (the proxies' entries stay in the same message, so a
/// geoblock by Twitch is not worded as a proxy's refusal), or it is a reason
/// only Twitch can give.
({String code, int? httpStatus, String? detail, bool fromTwitch})
parseTwitchPlaybackFailure(TwitchException error) {
  String primaryCode = error.code;
  int? httpStatus = error.status;
  final List<String> safeEntries = <String>[];
  final List<(String, String, int?)> parsed = <(String, String, int?)>[];
  final String? rawMessage = error.message;
  if (rawMessage != null && rawMessage.isNotEmpty) {
    for (final String token in rawMessage.split(RegExp(r'\s+'))) {
      final RegExpMatch? match = _kFailureEntryPattern.firstMatch(token);
      if (match == null) continue;
      final String reason = match.group(2)!;
      if (!_kKnownFailureReasons.contains(reason)) continue;
      final String? statusText = match.group(3);
      final int? status = statusText == null ? null : int.tryParse(statusText);
      safeEntries.add(token);
      parsed.add((match.group(1)!, reason, status));
    }
  }
  if (primaryCode == 'endpoint_failed' && parsed.isNotEmpty) {
    final Set<String> distinct = <String>{
      for (final (String _, String reason, int? _) in parsed) reason,
    };
    if (distinct.length == 1) {
      primaryCode = parsed.first.$2;
      httpStatus ??= parsed.first.$3;
    } else {
      for (final String candidate in _kFailureReasonPriority) {
        if (distinct.contains(candidate)) {
          primaryCode = candidate;
          for (final (String _, String reason, int? status) in parsed) {
            if (reason == candidate && status != null) {
              httpStatus ??= status;
              break;
            }
          }
          break;
        }
      }
    }
  }
  if (httpStatus == null && primaryCode == 'forbidden') {
    httpStatus = 403;
  }
  final String detail = safeEntries.isNotEmpty
      ? safeEntries.take(4).join(' ')
      : httpStatus != null
      ? '$primaryCode:$httpStatus'
      : primaryCode;
  final bool fromTwitch =
      _kTwitchOnlyReasons.contains(primaryCode) ||
      parsed.any(
        ((String, String, int?) entry) =>
            entry.$1 == _kDirectSource && entry.$2 == primaryCode,
      );
  return (
    code: primaryCode,
    httpStatus: httpStatus,
    detail: detail,
    fromTwitch: fromTwitch,
  );
}

/// Decides how to play a live Twitch channel for the active [source].
///
/// * [TwitchPlaybackSource.officialPlayer]: opens the official Twitch embedded
///   player at once, without invoking [resolve].
/// * Everything else invokes [resolve] (the native resolver), validates the
///   returned HLS source via [isValidTwitchPlaybackSource], and falls back to
///   the official player on failure (re-throwing only cancellation, closed and
///   invalid channel).
///
/// [asksProxiesFirst] says the source puts a proxy or an endpoint before Twitch
/// itself; without one, whatever failed was Twitch's. [mediaTypes] are those the
/// player takes: HLS for a live channel and a video, MP4 for a clip.
Future<TwitchPlaybackPlan> planTwitchPlayback({
  required TwitchPlaybackSource source,
  required bool asksProxiesFirst,
  required Future<ResolvedPlaybackSource> Function() resolve,
  Set<String> mediaTypes = const <String>{'hls'},
}) async {
  if (source == TwitchPlaybackSource.officialPlayer) {
    return const TwitchOfficialEmbedPlaybackPlan();
  }
  try {
    final ResolvedPlaybackSource resolved = await resolve();
    if (!isValidTwitchPlaybackSource(resolved, mediaTypes: mediaTypes)) {
      return TwitchOfficialEmbedPlaybackPlan(
        fallbackErrorCode: 'invalid_source',
        fallbackDetail: 'invalid_source',
        fallbackFromTwitch: !asksProxiesFirst,
      );
    }
    return TwitchLibmpvPlaybackPlan(resolved);
  } on TwitchException catch (error) {
    if (_kNonFallbackErrorCodes.contains(error.code)) rethrow;
    final ({String code, int? httpStatus, String? detail, bool fromTwitch})
    failure = parseTwitchPlaybackFailure(error);
    return TwitchOfficialEmbedPlaybackPlan(
      fallbackErrorCode: failure.code,
      fallbackHttpStatus: failure.httpStatus,
      fallbackDetail: failure.detail,
      fallbackFromTwitch: failure.fromTwitch || !asksProxiesFirst,
    );
  } on Object {
    return TwitchOfficialEmbedPlaybackPlan(
      fallbackErrorCode: 'endpoint_failed',
      fallbackDetail: 'endpoint_failed',
      fallbackFromTwitch: !asksProxiesFirst,
    );
  }
}

/// [planTwitchPlayback] for a video or clip, which only Twitch holds. Null when
/// the session or the call closed under the request: there is nothing to open,
/// and the page that asked shows the ended session by itself.
Future<TwitchPlaybackPlan?> planTwitchRecording({
  required TwitchPlaybackSource source,
  required Set<String> mediaTypes,
  required Future<ResolvedPlaybackSource> Function() resolve,
}) async {
  try {
    return await planTwitchPlayback(
      source: source,
      asksProxiesFirst: false,
      resolve: resolve,
      mediaTypes: mediaTypes,
    );
  } on TwitchException {
    // Only `closed`, `cancelled` and a bad channel name are let through, and a
    // video or clip is not asked for by channel name.
    return null;
  }
}

/// Tells when a live stream's proxy or endpoints stopped answering and Twitch
/// itself took over, so that the player can say so once per takeover and not
/// again for every re-resolve that stays on Twitch.
final class TwitchTakeoverWatch {
  bool _takenOver = false;

  /// Whether to announce [resolved] now. [asksProxiesFirst] says the source
  /// puts a proxy or an endpoint before Twitch itself.
  bool observe(
    ResolvedPlaybackSource resolved, {
    required bool asksProxiesFirst,
  }) {
    final bool takenOver =
        asksProxiesFirst && resolved.recovery.resolver == _kDirectSource;
    final bool announce = takenOver && !_takenOver;
    _takenOver = takenOver;
    return announce;
  }
}

/// The warnings of a source that Twitch gave without the user's web session
/// after one was tried (`WARNING_REJECTED` and `WARNING_FAILED` in
/// `native/fushi_twitch/src/web_session.rs`). An error code follows the second.
const String _kWebSessionRejected = 'web_session_rejected';
const String _kWebSessionFailed = 'web_session_failed:';

/// Why a stream plays without the user's web session.
enum TwitchWebSessionFallback {
  /// Twitch refused the session, which is gone now.
  rejected,

  /// Twitch asked for an integrity check. The session is kept.
  integrityRequired,

  /// The request with the session failed for another reason. It is kept.
  failed,
}

/// Tells when a stream had to do without the user's web session.
///
/// A rejection is new every time: the core tries a refused session once, so
/// another one means that the user has linked again. A session that is kept
/// fails again for as long as the reason lasts, which one player says once.
final class TwitchWebSessionWatch {
  bool _failureTold = false;

  /// What to announce about [resolved] now. [rejected] says that a session was
  /// refused where nobody could be told, such as in a preview; it and the
  /// source's own warning are one rejection.
  TwitchWebSessionFallback? observe(
    ResolvedPlaybackSource resolved, {
    required bool rejected,
  }) {
    final List<String> warnings = resolved.recovery.warnings;
    if (rejected || warnings.contains(_kWebSessionRejected)) {
      return TwitchWebSessionFallback.rejected;
    }
    if (_failureTold) return null;
    for (final String warning in warnings) {
      if (!warning.startsWith(_kWebSessionFailed)) continue;
      _failureTold = true;
      return warning.substring(_kWebSessionFailed.length) ==
              'integrity_required'
          ? TwitchWebSessionFallback.integrityRequired
          : TwitchWebSessionFallback.failed;
    }
    return null;
  }
}

/// Everything one player says over the video about where its stream came from.
/// It remembers what it has said, so a stream that resolves again is quiet.
final class TwitchPlaybackNotices {
  TwitchPlaybackNotices({required this.takeRejection});

  /// The hub's `takeWebSessionRejection`.
  final bool Function() takeRejection;

  final TwitchTakeoverWatch _takeover = TwitchTakeoverWatch();
  final TwitchWebSessionWatch _webSession = TwitchWebSessionWatch();

  /// The notice for [resolved], or null. The player has room for one, so what
  /// happened together is said together. A recording asks no proxy.
  String? noticeFor(
    ResolvedPlaybackSource resolved, {
    bool asksProxiesFirst = false,
    bool customEndpoint = false,
  }) {
    // Both look at every source: each keeps track of what it has seen.
    final bool takenOver = _takeover.observe(
      resolved,
      asksProxiesFirst: asksProxiesFirst,
    );
    final TwitchWebSessionFallback? fallback = _webSession.observe(
      resolved,
      rejected: takeRejection(),
    );
    final String? withoutSession = switch (fallback) {
      TwitchWebSessionFallback.rejected => TwitchText.webSessionRejectedNotice,
      TwitchWebSessionFallback.integrityRequired =>
        TwitchText.webSessionIntegrityNotice,
      TwitchWebSessionFallback.failed => TwitchText.webSessionFailedNotice,
      null => null,
    };
    final List<String> parts = <String>[
      if (takenOver) TwitchText.takeoverNotice(customEndpoint: customEndpoint),
      ?withoutSession,
    ];
    return parts.isEmpty ? null : parts.join(' ');
  }
}

/// What `playTwitchRecording` did with a video or clip, for the page that asked.
sealed class TwitchRecordingOutcome {
  const TwitchRecordingOutcome();
}

/// Fushi's player was opened.
final class TwitchRecordingPlayed extends TwitchRecordingOutcome {
  const TwitchRecordingPlayed();
}

/// The page is to open Twitch's official embed, saying [plan]'s reason, if it has
/// one, for not playing straight from Twitch.
final class TwitchRecordingEmbed extends TwitchRecordingOutcome {
  const TwitchRecordingEmbed(this.plan);

  final TwitchOfficialEmbedPlaybackPlan plan;
}

/// Nothing is to be opened: the page that asked has gone, or the session closed
/// under the call, which the page shows by itself.
final class TwitchRecordingAbandoned extends TwitchRecordingOutcome {
  const TwitchRecordingAbandoned();
}

/// The launch that asks Twitch what to play, from the tap until there is a page
/// to push. [value] names the one the app is waiting for (see the
/// `twitch…LaunchKey` functions), so that its tile can show it is busy. The
/// latest tap wins: a launch of something else takes over, and the one it
/// replaces opens nothing. A second tap on the same thing asks nothing more,
/// unless whoever asked first no longer waits for it.
final class TwitchLaunchGate extends ValueNotifier<String?> {
  TwitchLaunchGate() : super(null);

  int _latest = 0;
  bool Function()? _wanted;

  /// Something that needed no asking has been opened: a launch still on its way
  /// opens nothing over it.
  void supersede() {
    _latest++;
    _wanted = null;
    value = null;
  }

  /// Whether [target] is being asked for someone who still waits for it.
  bool asking(String target) => value == target && (_wanted?.call() ?? true);

  /// Runs [ask] as the launch of [target] and returns what it gave. Null means
  /// the caller is to open nothing: [target] is being asked already, in which
  /// case [ask] is not run, or a later launch has taken over. [wanted] says
  /// whether the caller still waits for the answer.
  Future<T?> run<T extends Object>(
    String target,
    Future<T> Function() ask, {
    bool Function()? wanted,
  }) async {
    if (asking(target)) return null;
    final int launch = ++_latest;
    _wanted = wanted;
    if (value == target) {
      // Taken over from a caller that left: the new one's tile has to show it.
      notifyListeners();
    } else {
      value = target;
    }
    try {
      final T answer = await ask();
      return launch == _latest ? answer : null;
    } on Object {
      // The failure of a launch that was replaced concerns nobody.
      if (launch == _latest) rethrow;
      return null;
    } finally {
      if (launch == _latest) {
        _wanted = null;
        value = null;
      }
    }
  }
}

/// The app's launch gate.
final TwitchLaunchGate twitchLaunchGate = TwitchLaunchGate();

String twitchLiveLaunchKey(String channel) =>
    'live:${channel.trim().toLowerCase()}';

String twitchVodLaunchKey(String videoId) => 'vod:$videoId';

String twitchClipLaunchKey(String clipId) => 'clip:$clipId';
