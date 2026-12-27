/// The cards of the Live tab, styled after the official Twitch app: the "From
/// channels you follow" carousel of tall cards and the large 16:9 stream card.
///
/// Presentation only. Which card previews, paging and every request belong to
/// `TwitchLiveDiscoveryView`; the cards take a [TwitchInlinePreviewHost] and
/// show whatever it plays.
library;

import 'package:fushi/src/media/video/twitch/twitch_inline_preview.dart';
import 'package:fushi/src/media/video/twitch/twitch_languages.dart';
import 'package:fushi/src/media/video/twitch/twitch_stream_card.dart';
import 'package:fushi/src/media/video/twitch/twitch_strings.dart';
import 'package:fushi/src/media/video/twitch/twitch_theme.dart';
import 'package:fushi/src/utils/components/fushi_press_scale.dart';
import 'package:fushi/src/utils/components/glass/fushi_glass_buttons.dart';
import 'package:fushi/src/utils/components/glass/fushi_icon.dart';
import 'package:fushi/src/utils/fushi_icons.dart';
import 'package:fushi_twitch/fushi_twitch.dart';
import 'package:material_ui/material_ui.dart';

/// `Streamed 22h ago`, or an empty string when the time is unknown or lies in
/// the future.
String twitchStreamedAgo(DateTime? lastBroadcastAt, DateTime now) {
  if (lastBroadcastAt == null) return '';
  final Duration elapsed = now.toUtc().difference(lastBroadcastAt.toUtc());
  return elapsed.isNegative ? '' : TwitchText.streamedAgo(elapsed);
}

/// One line for a section that could not load, next to the ones that did.
class TwitchRetryRow extends StatelessWidget {
  const TwitchRetryRow({
    super.key,
    required this.message,
    required this.buttonKey,
    required this.onRetry,
  });

  final String message;
  final Key buttonKey;
  final VoidCallback onRetry;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.symmetric(horizontal: 15),
    child: Row(
      children: <Widget>[
        Expanded(
          child: Text(
            message,
            style: Theme.of(context).textTheme.bodyMedium?.copyWith(
              color: TwitchPalette.of(context).textSecondary,
            ),
          ),
        ),
        FushiTextButton(
          key: buttonKey,
          onPressed: onRetry,
          child: const Text(TwitchText.retry),
        ),
      ],
    ),
  );
}

/// One pill under a stream card's title.
final class TwitchStreamPill {
  const TwitchStreamPill(this.label, {this.info = false});

  final String label;

  /// The pill is a disclosure and carries the info glyph.
  final bool info;
}

/// The pills of a live stream, in the official app's order: disclosures
/// first, then the category, the language and the tags.
List<TwitchStreamPill> twitchStreamPills({
  required TwitchStream stream,
  TwitchChannel? channel,
}) {
  final String language = stream.language.isEmpty
      ? ''
      : twitchLanguageName(stream.language);
  final List<TwitchStreamPill> pills = <TwitchStreamPill>[
    if (channel?.isBrandedContent ?? false)
      const TwitchStreamPill(TwitchText.pillPaidPromotion, info: true),
    if ((channel?.contentClassificationLabels.isNotEmpty ?? false) ||
        stream.isMature)
      const TwitchStreamPill(TwitchText.pillCertainAudiences),
    if (stream.gameName.isNotEmpty) TwitchStreamPill(stream.gameName),
    if (language.isNotEmpty) TwitchStreamPill(language),
  ];
  final Set<String> seen = <String>{
    for (final TwitchStreamPill pill in pills) pill.label.toLowerCase(),
  };
  for (final String tag in stream.tags) {
    if (pills.length >= 8) break;
    if (tag.isNotEmpty && seen.add(tag.toLowerCase())) {
      pills.add(TwitchStreamPill(tag));
    }
  }
  return pills;
}

/// Where the carousel's request stands.
enum TwitchFollowedStatus { loading, ready, failed }

/// The "From channels you follow" section: heading and a horizontal strip of
/// tall cards. Hidden once it is known the account follows nobody who can be
/// shown.
class TwitchFollowedCarouselSection extends StatelessWidget {
  const TwitchFollowedCarouselSection({
    super.key,
    required this.status,
    required this.items,
    required this.onPlay,
    required this.onProfile,
    required this.onRetry,
    this.now,
  });

  final TwitchFollowedStatus status;
  final List<TwitchFollowedCarouselItem> items;
  final void Function(TwitchStream stream, TwitchUser user) onPlay;
  final ValueChanged<String> onProfile;
  final VoidCallback onRetry;

  /// The clock the "Streamed … ago" lines read; the system clock when null.
  final DateTime Function()? now;

  static const double _stripHeight =
      _TwitchFollowedCard.height + _TwitchFollowedCard.deckPeek;

  @override
  Widget build(BuildContext context) {
    if (status == TwitchFollowedStatus.ready && items.isEmpty) {
      return const SizedBox.shrink();
    }
    final ThemeData theme = Theme.of(context);
    final TwitchPalette palette = TwitchPalette.of(context);
    final DateTime current = (now ?? DateTime.now)();
    return Column(
      key: const ValueKey<String>('twitch-followed-carousel'),
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        Padding(
          padding: const EdgeInsets.fromLTRB(14, 12, 14, 10),
          child: Text(
            TwitchText.followedCarouselTitle,
            style: theme.textTheme.titleMedium?.copyWith(
              fontWeight: FontWeight.w800,
              color: palette.textPrimary,
            ),
          ),
        ),
        switch (status) {
          TwitchFollowedStatus.loading => SizedBox(
            height: _stripHeight,
            child: SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              physics: const NeverScrollableScrollPhysics(),
              padding: const EdgeInsets.fromLTRB(
                14,
                _TwitchFollowedCard.deckPeek,
                14,
                0,
              ),
              child: Row(
                children: <Widget>[
                  for (int i = 0; i < 4; i++)
                    Padding(
                      padding: const EdgeInsets.only(right: 10),
                      child: SizedBox(
                        width: _TwitchFollowedCard.width,
                        height: _TwitchFollowedCard.height,
                        child: DecoratedBox(
                          decoration: BoxDecoration(
                            color: palette.surface,
                            borderRadius: const BorderRadius.all(
                              Radius.circular(_TwitchFollowedCard.radius),
                            ),
                          ),
                        ),
                      ),
                    ),
                ],
              ),
            ),
          ),
          TwitchFollowedStatus.failed => Padding(
            padding: const EdgeInsets.symmetric(horizontal: 14),
            child: Row(
              children: <Widget>[
                Expanded(
                  child: Text(
                    TwitchText.followedCarouselError,
                    style: theme.textTheme.bodyMedium?.copyWith(
                      color: palette.textSecondary,
                    ),
                  ),
                ),
                FushiTextButton(
                  key: const ValueKey<String>('twitch-followed-retry'),
                  onPressed: onRetry,
                  child: const Text(TwitchText.retry),
                ),
              ],
            ),
          ),
          TwitchFollowedStatus.ready => SizedBox(
            height: _stripHeight,
            child: ListView.separated(
              scrollDirection: Axis.horizontal,
              padding: const EdgeInsets.symmetric(horizontal: 14),
              itemCount: items.length,
              separatorBuilder: (BuildContext _, int _) =>
                  const SizedBox(width: 10),
              itemBuilder: (BuildContext context, int index) {
                final TwitchFollowedCarouselItem item = items[index];
                return _TwitchFollowedCard(
                  item: item,
                  now: current,
                  onTap: () {
                    final TwitchStream? stream = item.stream;
                    if (stream == null) {
                      onProfile(item.user.login);
                    } else {
                      onPlay(stream, item.user);
                    }
                  },
                );
              },
            ),
          ),
        },
        const SizedBox(height: 14),
        SizedBox(height: 1, child: ColoredBox(color: palette.border)),
      ],
    );
  }
}

/// A tall card of the strip: the stream (or the offline banner) behind the
/// avatar and name, with a second card peeking out above it like a deck.
class _TwitchFollowedCard extends StatelessWidget {
  const _TwitchFollowedCard({
    required this.item,
    required this.now,
    required this.onTap,
  });

  static const double width = 118;
  static const double height = 177;
  static const double deckPeek = 11;
  static const double radius = 10;

  final TwitchFollowedCarouselItem item;
  final DateTime now;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final TwitchPalette palette = TwitchPalette.of(context);
    final TwitchStream? stream = item.stream;
    final String name = item.user.displayName.isNotEmpty
        ? item.user.displayName
        : (item.channel.broadcasterName.isNotEmpty
              ? item.channel.broadcasterName
              : item.user.login);
    final String count = stream == null
        ? ''
        : twitchFormatCompactCount(context, stream.viewerCount);
    final String title = stream == null
        ? TwitchText.offlineTitle(item.channel.title)
        : stream.title;
    final String detail = stream == null
        ? twitchStreamedAgo(item.lastBroadcastAt, now)
        : TwitchText.viewers(count);
    final String Function(int, int) backdropSource = stream == null
        ? ((int _, int _) => item.user.offlineImageUrl)
        : stream.thumbnail;
    final Widget backdrop = TwitchThumbnail(
      source: backdropSource,
      placeholder: ColoredBox(color: palette.surfaceElevated),
    );
    final TextStyle? line = theme.textTheme.labelSmall?.copyWith(
      color: Colors.white,
      height: 1.2,
    );
    return SizedBox(
      width: width,
      height: height + deckPeek,
      child: Stack(
        children: <Widget>[
          Positioned(
            top: 0,
            left: 12,
            right: 12,
            height: 28,
            child: DecoratedBox(
              decoration: BoxDecoration(
                color: palette.surfaceButton,
                borderRadius: const BorderRadius.vertical(
                  top: Radius.circular(radius),
                ),
              ),
            ),
          ),
          Positioned(
            top: deckPeek,
            left: 0,
            right: 0,
            bottom: 0,
            child: FushiPressScale(
              child: ClipRRect(
                borderRadius: const BorderRadius.all(Radius.circular(radius)),
                child: FushiPlainButton(
                  key: ValueKey<String>(
                    'twitch-followed-card-${item.user.login}',
                  ),
                  onPressed: onTap,
                  borderRadius: const BorderRadius.all(Radius.circular(radius)),
                  semanticLabel: stream == null
                      ? TwitchText.openChannel(name)
                      : TwitchText.watchChannel(name, count),
                  child: Stack(
                    fit: StackFit.expand,
                    children: <Widget>[
                      backdrop,
                      const DecoratedBox(
                        decoration: BoxDecoration(
                          gradient: LinearGradient(
                            begin: Alignment.topCenter,
                            end: Alignment.bottomCenter,
                            colors: <Color>[
                              Color(0x4D000000),
                              Color(0x1A000000),
                              Color(0xE6000000),
                            ],
                            stops: <double>[0, 0.35, 1],
                          ),
                        ),
                      ),
                      Padding(
                        padding: const EdgeInsets.all(8),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: <Widget>[
                            if (stream != null) const TwitchLiveBadge(),
                            const Spacer(),
                            Row(
                              children: <Widget>[
                                ClipOval(
                                  child: SizedBox.square(
                                    dimension: 24,
                                    child: TwitchThumbnail(
                                      source: (int _, int _) =>
                                          item.user.profileImageUrl,
                                      placeholder: ColoredBox(
                                        color: palette.surfaceButton,
                                      ),
                                    ),
                                  ),
                                ),
                                const SizedBox(width: 6),
                                Expanded(
                                  child: Text(
                                    name,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: theme.textTheme.labelLarge?.copyWith(
                                      color: Colors.white,
                                      fontWeight: FontWeight.w700,
                                    ),
                                  ),
                                ),
                              ],
                            ),
                            const SizedBox(height: 6),
                            Text(
                              title,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: line,
                            ),
                            if (detail.isNotEmpty)
                              Text(
                                detail,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: line?.copyWith(
                                  color: const Color(0xB3FFFFFF),
                                ),
                              ),
                          ],
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// A live stream as a large edge-to-edge card (the official Live feed): the
/// 16:9 media with the viewer count and the mute and options controls, then
/// the avatar, the name, the title and a scrolling row of pills.
///
/// The media is the thumbnail, covered by the [host]'s video while this
/// channel is the one the host plays. [mediaKey] lets the feed measure how
/// much of the media is on screen.
class TwitchLargeLiveCard extends StatelessWidget {
  const TwitchLargeLiveCard({
    super.key,
    required this.stream,
    required this.host,
    required this.mediaKey,
    required this.onPlay,
    required this.onProfile,
    required this.onMore,
    this.user,
    this.channel,
  });

  final TwitchStream stream;
  final TwitchUser? user;
  final TwitchChannel? channel;
  final TwitchInlinePreviewHost host;
  final GlobalKey mediaKey;
  final VoidCallback onPlay;
  final VoidCallback onProfile;
  final VoidCallback onMore;

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final TwitchPalette palette = TwitchPalette.of(context);
    final String count = twitchFormatCompactCount(context, stream.viewerCount);
    final String name = stream.userName.isEmpty
        ? stream.userLogin
        : stream.userName;
    final List<TwitchStreamPill> pills = twitchStreamPills(
      stream: stream,
      channel: channel,
    );
    final String login = stream.userLogin;
    return Column(
      key: ValueKey<String>('twitch-large-live-card-$login'),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        AspectRatio(
          key: mediaKey,
          aspectRatio: 16 / 9,
          child: Stack(
            fit: StackFit.expand,
            children: <Widget>[
              FushiPlainButton(
                key: ValueKey<String>('twitch-live-media-$login'),
                onPressed: onPlay,
                borderRadius: BorderRadius.zero,
                semanticLabel: TwitchText.watchChannel(name, count),
                child: TwitchInlineLivePreview(
                  host: host,
                  channel: login,
                  thumbnail: TwitchThumbnail(
                    source: stream.thumbnail,
                    placeholder: ColoredBox(color: palette.surfaceElevated),
                  ),
                ),
              ),
              const IgnorePointer(
                child: DecoratedBox(
                  decoration: BoxDecoration(
                    gradient: LinearGradient(
                      begin: Alignment.topCenter,
                      end: Alignment.bottomCenter,
                      colors: <Color>[Color(0x00000000), Color(0x8C000000)],
                      stops: <double>[0.6, 1],
                    ),
                  ),
                ),
              ),
              Positioned(
                left: 10,
                bottom: 10,
                child: IgnorePointer(
                  child: TwitchOverlayBadge(TwitchText.viewers(count)),
                ),
              ),
              Positioned(
                right: 2,
                bottom: 2,
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: <Widget>[
                    ListenableBuilder(
                      listenable: host,
                      builder: (BuildContext context, Widget? _) =>
                          _TwitchOverlayAction(
                            key: ValueKey<String>('twitch-live-mute-$login'),
                            icon: host.muted
                                ? FushiIcons.volumeOff
                                : FushiIcons.volumeUp,
                            label: host.muted
                                ? TwitchText.previewUnmute
                                : TwitchText.previewMute,
                            onTap: () => host.setMuted(!host.muted),
                          ),
                    ),
                    _TwitchOverlayAction(
                      key: ValueKey<String>('twitch-live-more-$login'),
                      icon: FushiIcons.more,
                      label: TwitchText.moreOptions,
                      onTap: onMore,
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(12, 10, 12, 0),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              Row(
                children: <Widget>[
                  FushiPlainButton(
                    key: ValueKey<String>('twitch-live-avatar-$login'),
                    onPressed: onProfile,
                    borderRadius: const BorderRadius.all(Radius.circular(999)),
                    semanticLabel: TwitchText.openChannel(name),
                    child: ClipOval(
                      child: SizedBox.square(
                        dimension: 32,
                        child: TwitchThumbnail(
                          source: (int _, int _) => user?.profileImageUrl ?? '',
                          placeholder: ColoredBox(
                            color: palette.surfaceButton,
                            child: Center(
                              child: Text(
                                name.isEmpty
                                    ? '?'
                                    : name.characters.first.toUpperCase(),
                                style: theme.textTheme.labelMedium?.copyWith(
                                  fontWeight: FontWeight.w700,
                                  color: palette.textPrimary,
                                ),
                              ),
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                  const SizedBox(width: 8),
                  Flexible(
                    child: Text(
                      name,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.titleSmall?.copyWith(
                        fontWeight: FontWeight.w800,
                        color: palette.textPrimary,
                      ),
                    ),
                  ),
                  if (user?.broadcasterType == 'partner') ...<Widget>[
                    const SizedBox(width: 4),
                    const TwitchVerifiedBadge(size: 15),
                  ],
                ],
              ),
              if (stream.title.isNotEmpty) ...<Widget>[
                const SizedBox(height: 8),
                Text(
                  stream.title,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: theme.textTheme.bodyMedium?.copyWith(
                    color: palette.textPrimary,
                  ),
                ),
              ],
            ],
          ),
        ),
        if (pills.isNotEmpty)
          Padding(
            padding: const EdgeInsets.only(top: 10),
            child: SingleChildScrollView(
              key: ValueKey<String>('twitch-live-pills-$login'),
              scrollDirection: Axis.horizontal,
              padding: const EdgeInsets.symmetric(horizontal: 12),
              child: Row(
                children: <Widget>[
                  for (final TwitchStreamPill pill in pills)
                    Padding(
                      padding: const EdgeInsets.only(right: 6),
                      child: _TwitchPill(pill: pill),
                    ),
                ],
              ),
            ),
          ),
        const SizedBox(height: 18),
      ],
    );
  }
}

class _TwitchPill extends StatelessWidget {
  const _TwitchPill({required this.pill});

  final TwitchStreamPill pill;

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final TwitchPalette palette = TwitchPalette.of(context);
    return DecoratedBox(
      decoration: BoxDecoration(
        color: palette.surfaceButton,
        borderRadius: const BorderRadius.all(Radius.circular(999)),
      ),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            if (pill.info) ...<Widget>[
              FushiIcon(FushiIcons.info, size: 14, color: palette.textPrimary),
              const SizedBox(width: 4),
            ],
            Text(
              pill.label,
              maxLines: 1,
              style: theme.textTheme.labelMedium?.copyWith(
                color: palette.textPrimary,
                fontWeight: FontWeight.w600,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// A bare white icon over the media (the official card has no button chrome).
class _TwitchOverlayAction extends StatelessWidget {
  const _TwitchOverlayAction({
    super.key,
    required this.icon,
    required this.label,
    required this.onTap,
  });

  final IconData icon;
  final String label;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) => FushiPlainButton(
    onPressed: onTap,
    semanticLabel: label,
    borderRadius: const BorderRadius.all(Radius.circular(999)),
    child: Padding(
      padding: const EdgeInsets.all(10),
      child: FushiIcon(icon, size: 22, color: Colors.white),
    ),
  );
}
