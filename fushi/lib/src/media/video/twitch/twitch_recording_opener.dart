/// Opening a Twitch video or clip from a tile, wherever the tile is: the
/// channel page and the Following tab share this one launch, its fallback to
/// the official player and the busy cover of the tile that asked.
library;

import 'package:fushi/src/media/video/twitch/twitch_embed_player_page.dart';
import 'package:fushi/src/media/video/twitch/twitch_playback_launcher.dart';
import 'package:fushi/src/media/video/twitch/twitch_strings.dart';
import 'package:fushi/src/utils/adaptive/adaptive_widgets.dart';
import 'package:fushi/src/utils/components/fushi_motion_tokens.dart';
import 'package:material_ui/material_ui.dart';

/// Opens a video or clip: in Fushi's player when [direct] can, else in the
/// official embed at [embedUri], which says why and offers Retry. Without an
/// embed the recording's own page is handed to [openExternal].
///
/// [onScreen] says whether the page that asked is still there to open
/// something over; [onAsking] reports the time spent asking Twitch.
Future<void> openTwitchRecording(
  BuildContext context, {
  required String launchKey,
  required Future<TwitchRecordingOutcome> Function()? direct,
  required Uri? embedUri,
  required String externalUrl,
  required String channel,
  required String title,
  required bool Function() onScreen,
  required Future<void> Function(String url) openExternal,
  required TwitchLaunchGate launchGate,
  void Function(bool asking)? onAsking,
  bool Function()? gate,
  Future<bool> Function(Uri uri)? onOpenExternal,
}) async {
  bool retry = true;
  while (retry && context.mounted && onScreen()) {
    retry = false;
    TwitchOfficialEmbedPlaybackPlan plan =
        const TwitchOfficialEmbedPlaybackPlan();
    if (direct != null) {
      final TwitchRecordingOutcome? outcome;
      onAsking?.call(true);
      try {
        outcome = await launchGate.run(launchKey, direct, wanted: onScreen);
      } finally {
        onAsking?.call(false);
      }
      if (!context.mounted || !onScreen() || outcome is! TwitchRecordingEmbed) {
        return;
      }
      plan = outcome.plan;
    }
    if (embedUri == null) {
      await openExternal(externalUrl);
      return;
    }
    final String? notice = plan.isFallback
        ? TwitchText.fallbackNotice(
            customEndpoint: false,
            errorCode: plan.fallbackErrorCode,
            httpStatus: plan.fallbackHttpStatus,
            fromTwitch: true,
            recording: true,
          )
        : null;
    final bool? again = await Navigator.of(context).push<bool>(
      adaptivePageRoute<bool>(
        context: context,
        builder: (BuildContext pageContext) => TwitchEmbedPlayerPage(
          gate: gate,
          channel: channel,
          title: title,
          embedUriOverride: embedUri,
          externalUriOverride: Uri.tryParse(externalUrl),
          onOpenExternal: onOpenExternal,
          fallbackNotice: notice,
          onRetry: plan.isFallback
              ? () => Navigator.of(pageContext).pop(true)
              : null,
        ),
      ),
    );
    retry = again == true;
  }
}

/// A scrim and spinner over a tile's picture while [gate] is asking Twitch for
/// its [target]. Content layer only, so it does not differ between the design
/// systems.
class TwitchTileBusy extends StatelessWidget {
  const TwitchTileBusy({super.key, required this.gate, required this.target});

  final TwitchLaunchGate gate;
  final String target;

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<String?>(
      valueListenable: gate,
      builder: (BuildContext context, String? _, Widget? _) => AnimatedSwitcher(
        duration: fushiMotionDuration(context, FushiMotion.short),
        child: gate.asking(target)
            ? ColoredBox(
                key: ValueKey<String>('twitch-tile-busy-$target'),
                color: const Color(0x99000000),
                child: Center(child: adaptiveIndicator(context: context)),
              )
            : const SizedBox.shrink(),
      ),
    );
  }
}
