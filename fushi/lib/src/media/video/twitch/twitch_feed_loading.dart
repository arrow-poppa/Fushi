/// What the Twitch tab shows while the worker that holds the user's session is
/// still starting (or starting again after a crash).
///
/// The session is only known once that worker is ready (it restores the stored
/// sign-in as it starts), so this view claims nothing about it: no sign-in
/// prompt, no "not signed in". It draws the outline of the catalog it is about
/// to be replaced by (the tabs, the heading and a few stream rows) as neutral
/// blocks, the way the official Twitch app does.
///
/// Built from the design system's skeleton blocks under one shared, bounded
/// shimmer; reduced-motion settings keep it still. The blocks take the Twitch
/// surfaces from the ambient [TwitchThemeScope].
library;

import 'package:fushi/src/media/video/twitch/twitch_strings.dart';
import 'package:fushi/src/utils/components/fushi_floating_chrome.dart';
import 'package:fushi/src/utils/components/fushi_m3e_feedback.dart';
import 'package:material_ui/material_ui.dart';

/// Placeholder rows in the outline: enough to fill a phone without more work.
const int kTwitchFeedLoadingRows = 4;

class TwitchFeedLoading extends StatelessWidget {
  const TwitchFeedLoading({super.key});

  /// The feed's tab labels are about this wide.
  static const double _tabWidth = 52;

  @override
  Widget build(BuildContext context) {
    final double chromeInset = FushiFloatingChromeInset.of(context);
    return Semantics(
      key: const ValueKey<String>('twitch-feed-loading'),
      container: true,
      liveRegion: true,
      label: TwitchText.feedLoading,
      child: ExcludeSemantics(
        child: FushiSkeletonShimmer(
          child: ListView(
            physics: const NeverScrollableScrollPhysics(),
            padding: EdgeInsets.only(top: chromeInset, bottom: 100),
            children: <Widget>[
              const _TabsOutline(),
              const SizedBox(height: 14),
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 15),
                child: Align(
                  alignment: AlignmentDirectional.centerStart,
                  child: SizedBox(
                    width: 132,
                    child: FushiSkeleton.line(height: 16),
                  ),
                ),
              ),
              const SizedBox(height: 6),
              for (int row = 0; row < kTwitchFeedLoadingRows; row++)
                const _RowOutline(),
            ],
          ),
        ),
      ),
    );
  }
}

/// The three tab labels of the feed.
class _TabsOutline extends StatelessWidget {
  const _TabsOutline();

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 12),
      child: Row(
        children: <Widget>[
          for (int tab = 0; tab < 3; tab++)
            Padding(
              padding: const EdgeInsetsDirectional.only(end: 22),
              child: SizedBox(
                width: TwitchFeedLoading._tabWidth,
                child: FushiSkeleton.line(height: 14),
              ),
            ),
        ],
      ),
    );
  }
}

/// One stream row: the 16:9 thumbnail and three lines of text beside it.
class _RowOutline extends StatelessWidget {
  const _RowOutline();

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 15, vertical: 8),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          const Expanded(
            flex: 32,
            child: AspectRatio(
              aspectRatio: 16 / 9,
              child: FushiSkeleton(
                borderRadius: BorderRadius.all(Radius.circular(8)),
              ),
            ),
          ),
          const SizedBox(width: 12),
          Expanded(
            flex: 68,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                FushiSkeleton.line(widthFactor: 0.9, height: 14),
                const SizedBox(height: 8),
                FushiSkeleton.line(widthFactor: 0.6, height: 10),
                const SizedBox(height: 8),
                FushiSkeleton.line(widthFactor: 0.4, height: 10),
              ],
            ),
          ),
        ],
      ),
    );
  }
}
