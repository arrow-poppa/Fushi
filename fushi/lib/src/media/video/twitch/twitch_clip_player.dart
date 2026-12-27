/// The player surface of one Clips pager slide.
///
/// A clip plays in libmpv through the pager's [TwitchInlinePreviewHost] when a
/// clip file can be resolved, and in Twitch's official clip embed otherwise.
/// Only the active slide shows a player (the pager has one host and at most
/// one embed at a time); every other slide is its thumbnail.
///
/// The embed is a `flutter_inappwebview` surface protected by
/// [WebViewDeathGuard] (a renderer death rebuilds it, within a budget). It
/// loads only the official embed address, allows no other navigation, and is
/// given the clip id and the mute state: no credential, cookie or user
/// identifier ever reaches it.
library;

import 'dart:async';

import 'package:flutter_inappwebview/flutter_inappwebview.dart';
import 'package:fushi/src/media/video/twitch/twitch_inline_preview.dart';
import 'package:fushi/src/media/video/twitch/twitch_playback_launcher.dart';
import 'package:fushi/src/media/video/twitch/twitch_stream_card.dart';
import 'package:fushi/src/webview/webview_death_guard.dart';
import 'package:fushi_twitch/fushi_twitch.dart';
import 'package:material_ui/material_ui.dart';

/// Test hook replacing the official embed's platform WebView.
typedef TwitchClipEmbedBuilder =
    Widget Function(BuildContext context, Uri embedUri, bool muted);

/// The player of a clip slide: the thumbnail while the slide is not [active]
/// or while its file is being started, the host's video once it plays, and the
/// official embed when no file can be played.
class TwitchClipPlayerSurface extends StatelessWidget {
  const TwitchClipPlayerSurface({
    super.key,
    required this.clip,
    required this.active,
    required this.muted,
    required this.host,
    this.embedBuilder,
  });

  final TwitchClip clip;
  final bool active;
  final bool muted;
  final TwitchInlinePreviewHost host;
  final TwitchClipEmbedBuilder? embedBuilder;

  @override
  Widget build(BuildContext context) {
    final Widget thumbnail = TwitchThumbnail(
      source: (_, _) => clip.thumbnailUrl,
      placeholder: const ColoredBox(color: Color(0xFF18181B)),
    );
    if (!active) return thumbnail;
    return ListenableBuilder(
      listenable: host,
      builder: (BuildContext context, Widget? _) {
        if (host.isPlaying(clip.id)) {
          return Stack(
            fit: StackFit.expand,
            children: <Widget>[thumbnail, host.buildVideo(context)],
          );
        }
        final bool needsEmbed =
            !host.suppressed &&
            (!host.canPlay ||
                host.phaseOf(clip.id) == TwitchPreviewPhase.failed);
        if (!needsEmbed) return thumbnail;
        final Uri? embedUri = twitchOfficialClipEmbedUri(
          clip.id,
          autoplay: true,
          muted: muted,
        );
        if (embedUri == null) return thumbnail;
        final TwitchClipEmbedBuilder? custom = embedBuilder;
        return custom != null
            ? custom(context, embedUri, muted)
            : _TwitchClipEmbed(
                key: ValueKey<String>('twitch-clip-embed-${clip.id}'),
                clipId: clip.id,
                muted: muted,
              );
      },
    );
  }
}

/// The official clip embed. The mute state is applied in the page when the
/// user toggles it (a reload would restart the clip); a page that has no video
/// element to mute is reloaded with the new setting instead.
class _TwitchClipEmbed extends StatefulWidget {
  const _TwitchClipEmbed({
    super.key,
    required this.clipId,
    required this.muted,
  });

  final String clipId;
  final bool muted;

  @override
  State<_TwitchClipEmbed> createState() => _TwitchClipEmbedState();
}

class _TwitchClipEmbedState extends State<_TwitchClipEmbed> {
  InAppWebViewController? _controller;
  int _reloadGeneration = 0;

  late final WebViewDeathGuard _deathGuard = WebViewDeathGuard(
    surface: 'twitch_clip_pager',
    flushBeforeRebuild: () async {
      _controller = null;
    },
    afterRebuild: () {
      if (mounted) setState(() {});
    },
    reporter: (String _, String _) {},
  );

  @override
  void didUpdateWidget(_TwitchClipEmbed oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.muted != widget.muted) unawaited(_applyMute(widget.muted));
  }

  Future<void> _applyMute(bool muted) async {
    final InAppWebViewController? controller = _controller;
    Object? changed;
    if (controller != null) {
      try {
        changed = await controller.evaluateJavascript(
          source:
              "(function () { var videos = document.querySelectorAll('video');"
              ' videos.forEach(function (video) { video.muted = $muted; });'
              ' return videos.length; })()',
        );
      } on Object {
        changed = null;
      }
    }
    if (!mounted || (changed is num && changed > 0)) return;
    setState(() => _reloadGeneration++);
  }

  @override
  Widget build(BuildContext context) {
    final Uri? embedUri = twitchOfficialClipEmbedUri(
      widget.clipId,
      autoplay: true,
      muted: widget.muted,
    );
    if (embedUri == null) return const SizedBox.shrink();
    return KeyedSubtree(
      key: _deathGuard.rebuildKey,
      child: InAppWebView(
        key: ValueKey<String>(
          'twitch-clip-webview-${widget.clipId}-$_reloadGeneration',
        ),
        initialUrlRequest: URLRequest(url: WebUri(embedUri.toString())),
        initialSettings: InAppWebViewSettings(
          javaScriptEnabled: true,
          domStorageEnabled: true,
          mediaPlaybackRequiresUserGesture: false,
          allowsInlineMediaPlayback: true,
          transparentBackground: false,
          supportMultipleWindows: false,
          javaScriptCanOpenWindowsAutomatically: false,
          // The WebView history is the player's, not the user's: an edge swipe on iOS
          // must leave the page, never step back inside the embed.
          allowsBackForwardNavigationGestures: false,
        ),
        onWebViewCreated: (InAppWebViewController controller) {
          _controller = controller;
        },
        shouldOverrideUrlLoading:
            (InAppWebViewController _, NavigationAction action) async {
              final bool isMain = action.isForMainFrame != false;
              return twitchOfficialEmbedAllowsNavigation(
                    action.request.url,
                    isForMainFrame: isMain,
                  )
                  ? NavigationActionPolicy.ALLOW
                  : NavigationActionPolicy.CANCEL;
            },
        onWebContentProcessDidTerminate: (InAppWebViewController _) =>
            unawaited(_deathGuard.handleWebContentTerminated()),
        onRenderProcessGone:
            (InAppWebViewController _, RenderProcessGoneDetail detail) =>
                unawaited(
                  _deathGuard.handleDeath(
                    didCrash: detail.didCrash,
                    rendererPriorityAtExit: detail.rendererPriorityAtExit,
                  ),
                ),
      ),
    );
  }
}
