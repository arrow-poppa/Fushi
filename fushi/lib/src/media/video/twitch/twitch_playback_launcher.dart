/// Pure playback routing between Twitch's official embedded player (default)
/// and Fushi's libmpv player backed by the native Rust `CustomEndpointResolver`
/// (opt-in proxy preset or custom HTTPS endpoint), with automatic fallback to
/// the official player when resolution fails.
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
/// when [clipId] is not a valid clip slug.
Uri? twitchOfficialClipEmbedUri(String clipId) {
  final String clean = clipId.trim();
  if (!_kClipSlugPattern.hasMatch(clean)) return null;
  return Uri.https(kTwitchOfficialClipsEmbedHost, '/embed', <String, String>{
    'clip': clean,
    'parent': kTwitchOfficialEmbedParent,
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
    this.noEnabledEndpoint = false,
  });

  /// Short value-free error code from the failed proxy/custom attempt, or null
  /// when the official player was chosen directly.
  final String? fallbackErrorCode;

  /// True when custom endpoint mode was selected without any enabled profile.
  final bool noEnabledEndpoint;

  bool get isFallback => noEnabledEndpoint || fallbackErrorCode != null;
}

const Set<String> _kNonFallbackErrorCodes = <String>{
  'cancelled',
  'closed',
  'invalid_channel',
};

/// Decides how to play a live Twitch channel for the active [source].
///
/// * [TwitchPlaybackSource.officialPlayer]: opens the official Twitch embedded
///   player immediately without invoking [resolve].
/// * [TwitchPlaybackSource.customEndpoint] with no enabled profile: falls back
///   directly to the official player with [TwitchOfficialEmbedPlaybackPlan.noEnabledEndpoint].
/// * [TwitchPlaybackSource.proxyPreset] or enabled custom endpoint: invokes
///   [resolve] (Rust `CustomEndpointResolver`), validates the returned HLS
///   source via [isValidTwitchPlaybackSource], and falls back to the official
///   player on failure (re-throwing only cancellation/closed/invalid-channel).
Future<TwitchPlaybackPlan> planTwitchPlayback({
  required TwitchPlaybackSource source,
  required bool hasEnabledCustomEndpoint,
  required Future<ResolvedPlaybackSource> Function() resolve,
}) async {
  if (source == TwitchPlaybackSource.officialPlayer) {
    return const TwitchOfficialEmbedPlaybackPlan();
  }
  if (source == TwitchPlaybackSource.customEndpoint &&
      !hasEnabledCustomEndpoint) {
    return const TwitchOfficialEmbedPlaybackPlan(noEnabledEndpoint: true);
  }
  try {
    final ResolvedPlaybackSource resolved = await resolve();
    if (!isValidTwitchPlaybackSource(resolved)) {
      return const TwitchOfficialEmbedPlaybackPlan(
        fallbackErrorCode: 'invalid_source',
      );
    }
    return TwitchLibmpvPlaybackPlan(resolved);
  } on TwitchException catch (error) {
    if (_kNonFallbackErrorCodes.contains(error.code)) rethrow;
    return TwitchOfficialEmbedPlaybackPlan(fallbackErrorCode: error.code);
  } on Object {
    return const TwitchOfficialEmbedPlaybackPlan(
      fallbackErrorCode: 'endpoint_failed',
    );
  }
}
