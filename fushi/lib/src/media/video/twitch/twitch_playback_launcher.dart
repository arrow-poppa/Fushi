/// Pure playback routing between Twitch's official embedded player and Fushi's
/// libmpv player. The native resolver tries the user's proxies first and, only
/// when the user switched Twitch's internal API on, Twitch's own streams next;
/// the official player is the last resort when resolution fails.
///
/// No Flutter UI, no HTTP client, no credentials.
library;

import 'package:fushi/src/media/video/twitch/twitch_prefs.dart';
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
    this.noEnabledEndpoint = false,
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
  /// own internal API (the user's opt-in), not from a proxy or custom endpoint:
  /// the notice then names Twitch, not the proxy.
  final bool fallbackFromTwitch;

  /// True when custom endpoint mode was selected without any enabled profile.
  final bool noEnabledEndpoint;

  bool get isFallback => noEnabledEndpoint || fallbackErrorCode != null;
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

/// The source name the core gives Twitch's internal API in a failure entry
/// (`direct:forbidden:403`). The user's endpoints appear under their own ids.
const String _kDirectSource = 'direct';

/// Reasons only Twitch's internal API can give: with no entry to say where a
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
///   player immediately without invoking [resolve]. Neither a proxy nor the
///   internal API is contacted.
/// * [TwitchPlaybackSource.customEndpoint] with no enabled profile and the
///   internal API [useInternalApi] switched off: falls back directly to the
///   official player with [TwitchOfficialEmbedPlaybackPlan.noEnabledEndpoint].
/// * Everything else invokes [resolve] (the native resolver: the user's
///   endpoints, then Twitch's internal API when it is switched on), validates
///   the returned HLS source via [isValidTwitchPlaybackSource], and falls back
///   to the official player on failure (re-throwing only
///   cancellation/closed/invalid-channel).
Future<TwitchPlaybackPlan> planTwitchPlayback({
  required TwitchPlaybackSource source,
  required bool hasEnabledCustomEndpoint,
  required Future<ResolvedPlaybackSource> Function() resolve,
  bool useInternalApi = false,
}) async {
  if (source == TwitchPlaybackSource.officialPlayer) {
    return const TwitchOfficialEmbedPlaybackPlan();
  }
  if (source == TwitchPlaybackSource.customEndpoint &&
      !hasEnabledCustomEndpoint &&
      !useInternalApi) {
    return const TwitchOfficialEmbedPlaybackPlan(noEnabledEndpoint: true);
  }
  try {
    final ResolvedPlaybackSource resolved = await resolve();
    if (!isValidTwitchPlaybackSource(resolved)) {
      return const TwitchOfficialEmbedPlaybackPlan(
        fallbackErrorCode: 'invalid_source',
        fallbackDetail: 'invalid_source',
      );
    }
    return TwitchLibmpvPlaybackPlan(resolved);
  } on TwitchException catch (error) {
    if (_kNonFallbackErrorCodes.contains(error.code)) rethrow;
    final ({String code, int? httpStatus, String? detail, bool fromTwitch})
    failure = parseTwitchPlaybackFailure(error);
    // With no proxy in play (custom mode, no enabled profile) Twitch's own
    // streams were the only source asked, so whatever failed was Twitch's.
    final bool onlyTwitchAsked =
        source == TwitchPlaybackSource.customEndpoint &&
        !hasEnabledCustomEndpoint &&
        useInternalApi;
    return TwitchOfficialEmbedPlaybackPlan(
      fallbackErrorCode: failure.code,
      fallbackHttpStatus: failure.httpStatus,
      fallbackDetail: failure.detail,
      fallbackFromTwitch: failure.fromTwitch || onlyTwitchAsked,
    );
  } on Object {
    return const TwitchOfficialEmbedPlaybackPlan(
      fallbackErrorCode: 'endpoint_failed',
      fallbackDetail: 'endpoint_failed',
    );
  }
}
