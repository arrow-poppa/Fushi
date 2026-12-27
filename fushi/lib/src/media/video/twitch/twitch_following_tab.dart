/// The Following tab: the followed channels that are live, the videos to
/// continue, then every other followed channel.
///
/// The sections load side by side and each shows as soon as it has something.
/// A failed one says so in one line with a Retry and never takes the others
/// away. Pulling down loads all of them again in place: what is on screen stays
/// until its replacement has arrived, and stays for good when that fails.
library;

import 'dart:async';

import 'package:fushi/src/media/video/twitch/twitch_live_cards.dart';
import 'package:fushi/src/media/video/twitch/twitch_playback_launcher.dart';
import 'package:fushi/src/media/video/twitch/twitch_recording_opener.dart';
import 'package:fushi/src/media/video/twitch/twitch_stream_card.dart';
import 'package:fushi/src/media/video/twitch/twitch_strings.dart';
import 'package:fushi/src/media/video/twitch/twitch_theme.dart';
import 'package:fushi/src/media/video/twitch/twitch_watch_positions.dart';
import 'package:fushi/src/utils/adaptive/adaptive_widgets.dart';
import 'package:fushi/src/utils/components/fushi_floating_chrome.dart';
import 'package:fushi/src/utils/components/fushi_m3e_feedback.dart';
import 'package:fushi/src/utils/components/fushi_material_components.dart';
import 'package:fushi/src/utils/components/fushi_press_scale.dart';
import 'package:fushi/src/utils/components/fushi_staggered_entrance.dart';
import 'package:fushi/src/utils/components/glass/fushi_glass_buttons.dart';
import 'package:fushi/src/utils/misc/platform_utils.dart';
import 'package:fushi_twitch/fushi_twitch.dart';
import 'package:material_ui/material_ui.dart';

/// Pages of live followed channels read at once, so that no live channel is
/// ever listed as offline. One page holds up to a hundred.
const int kTwitchFollowingMaxLivePages = 10;

/// Pages of followed channels skipped in one go while they hold nothing but
/// channels that are already on screen as live.
const int kTwitchFollowingMaxEmptyPages = 3;

/// Followed channels whose latest broadcasts Continue Watching offers.
const int kTwitchFollowingArchiveChannels = 8;

class TwitchFollowingView extends StatefulWidget {
  const TwitchFollowingView({
    super.key,
    required this.fetchStreams,
    required this.fetchUsers,
    required this.onPlay,
    required this.onProfile,
    this.showStream,
    this.fetchChannels,
    this.fetchArchives,
    this.fetchVideos,
    this.readPositions,
    this.onOpenVideo,
    this.launchGate,
    this.clock,
    this.headerSlivers = const <Widget>[],
    this.active = true,
  });

  /// A page of the followed channels that are live, whatever their language.
  final Future<TwitchPage<TwitchStream>> Function(String? cursor) fetchStreams;

  /// Which of them get a card (the language filter); all of them when null.
  final bool Function(TwitchStream stream)? showStream;

  /// The profiles of up to a hundred channels.
  final Future<List<TwitchUser>> Function(List<String> ids) fetchUsers;

  /// A page of all followed channels. The section is left out when null.
  final Future<TwitchPage<TwitchFollowedChannel>> Function(String? cursor)?
  fetchChannels;

  /// The latest broadcasts of up to [kTwitchFollowingArchiveChannels] channels.
  final Future<List<TwitchVod>> Function(List<String> userIds)? fetchArchives;

  /// The videos with these ids that still exist.
  final Future<List<TwitchVod>> Function(List<String> ids)? fetchVideos;

  /// Where the user stopped in the videos they played, newest first.
  final Future<List<TwitchWatchPosition>> Function()? readPositions;

  final ValueChanged<TwitchVod>? onOpenVideo;

  /// [profile] is the channel's user, or null while it has not arrived.
  final void Function(TwitchStream stream, TwitchUser? profile) onPlay;

  /// Opens the page of the channel with this login.
  final ValueChanged<String> onProfile;

  /// Optional override for [twitchLaunchGate] (used in tests).
  final TwitchLaunchGate? launchGate;

  /// The clock behind the "… ago" lines; the system clock when null.
  final DateTime Function()? clock;

  final List<Widget> headerSlivers;

  /// False while another tab or route covers the feed. The saved positions are
  /// read again when it turns true: the player that closed has moved one.
  final bool active;

  @override
  State<TwitchFollowingView> createState() => _TwitchFollowingViewState();
}

class _TwitchFollowingViewState extends State<TwitchFollowingView> {
  final Map<String, TwitchUser> _profiles = <String, TwitchUser>{};

  List<TwitchStream> _live = const <TwitchStream>[];

  /// Every live followed channel is in [_live].
  bool _liveComplete = false;
  bool _liveLoading = true;
  String? _liveError;

  List<TwitchFollowedChannel> _channels = const <TwitchFollowedChannel>[];
  String? _channelsCursor;
  bool _channelsLoading = true;
  String? _channelsError;

  /// The user asked for the page after the channels on screen: only that shows
  /// a spinner below them. A refresh has the one it was pulled out with.
  bool _channelsMore = false;

  /// The failure behind [_channelsError] was the first page's: Retry starts
  /// over instead of asking for the page after the channels on screen.
  bool _channelsStartOver = false;

  List<TwitchWatchPosition> _positions = const <TwitchWatchPosition>[];
  List<TwitchVod> _archives = const <TwitchVod>[];

  /// The videos of [_positions] as Twitch described them, and those it no
  /// longer has.
  final Map<String, TwitchVod> _videos = <String, TwitchVod>{};
  final Set<String> _goneVideos = <String>{};

  /// Answers of an older round are dropped.
  int _generation = 0;

  bool _stale(int generation) => !mounted || generation != _generation;

  @override
  void initState() {
    super.initState();
    unawaited(_loadAll());
  }

  @override
  void didUpdateWidget(TwitchFollowingView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.active && !oldWidget.active) {
      unawaited(_loadPositions(_generation));
    }
  }

  // ── data ────────────────────────────────────────────────────────────────

  Future<void> _loadAll() {
    final int generation = _generation;
    return Future.wait<void>(<Future<void>>[
      _loadLive(generation),
      _loadChannels(generation),
      _loadPositions(generation, again: true),
    ]);
  }

  Future<void> _refresh() {
    setState(() {
      _generation++;
      _liveLoading = true;
      _liveError = null;
      _channelsLoading = true;
      _channelsMore = false;
      _channelsError = null;
    });
    return _loadAll();
  }

  void _retryLive() {
    setState(() {
      _liveLoading = true;
      _liveError = null;
    });
    unawaited(_loadLive(_generation));
  }

  void _moreChannels() {
    if (_channelsLoading) return;
    setState(() {
      _channelsLoading = true;
      _channelsMore = true;
      _channelsError = null;
    });
    unawaited(
      _loadChannels(
        _generation,
        more: !_channelsStartOver && _channels.isNotEmpty,
      ),
    );
  }

  Future<void> _loadLive(int generation) async {
    final List<TwitchStream> found = <TwitchStream>[];
    final Set<String> known = <String>{};
    String? cursor;
    String? error;
    bool complete = false;
    try {
      for (int page = 0; page < kTwitchFollowingMaxLivePages; page++) {
        final TwitchPage<TwitchStream> answer = await widget.fetchStreams(
          cursor,
        );
        if (_stale(generation)) return;
        for (final TwitchStream stream in answer.items) {
          if (stream.userId.isNotEmpty && known.add(stream.userId)) {
            found.add(stream);
          }
        }
        final String? next = _nextCursor(answer.cursor, cursor);
        if (next == null) {
          complete = true;
          break;
        }
        cursor = next;
        if (_live.isEmpty) {
          setState(() => _live = List<TwitchStream>.of(found));
        }
      }
    } on Object catch (e) {
      if (_stale(generation)) return;
      error = describeTwitchError(e);
    }
    setState(() {
      _liveLoading = false;
      _liveError = error;
      if (error == null || found.isNotEmpty) {
        _live = found;
        _liveComplete = complete;
      }
    });
    unawaited(
      _loadProfiles(<String>[
        for (final TwitchStream stream in found) stream.userId,
      ]),
    );
  }

  /// Loads the first page of the followed channels, or with [more] the page
  /// after the ones shown.
  Future<void> _loadChannels(int generation, {bool more = false}) async {
    final Future<TwitchPage<TwitchFollowedChannel>> Function(String? cursor)?
    fetch = widget.fetchChannels;
    if (fetch == null) {
      _channelsLoading = false;
      return;
    }
    final List<TwitchFollowedChannel> found = <TwitchFollowedChannel>[
      if (more) ..._channels,
    ];
    final Set<String> known = <String>{
      for (final TwitchFollowedChannel channel in found) channel.broadcasterId,
    };
    String? cursor = more ? _channelsCursor : null;
    String? error;
    try {
      for (int page = 0; page < kTwitchFollowingMaxEmptyPages; page++) {
        final TwitchPage<TwitchFollowedChannel> answer = await fetch(cursor);
        if (_stale(generation)) return;
        final Set<String> cards = _cardIds();
        bool shown = false;
        for (final TwitchFollowedChannel channel in answer.items) {
          final String id = channel.broadcasterId;
          if (id.isEmpty || !known.add(id)) continue;
          found.add(channel);
          shown = shown || !cards.contains(id);
          final TwitchUser? profile = channel.profile;
          if (profile != null) _profiles[id] = profile;
        }
        cursor = _nextCursor(answer.cursor, cursor);
        if (shown || cursor == null) break;
      }
    } on Object catch (e) {
      if (_stale(generation)) return;
      error = describeTwitchError(e);
    }
    setState(() {
      _channelsLoading = false;
      _channelsError = error;
      _channelsStartOver = error != null && found.isEmpty;
      if (_channelsStartOver) return;
      _channels = found;
      _channelsCursor = cursor;
      if (found.isEmpty) _archives = const <TwitchVod>[];
    });
    if (!more && found.isNotEmpty) await _loadArchives(generation, found);
  }

  /// The page after [current], or null when there is none.
  static String? _nextCursor(String? next, String? current) =>
      next == null || next.isEmpty || next == current ? null : next;

  Future<void> _loadArchives(
    int generation,
    List<TwitchFollowedChannel> channels,
  ) async {
    final Future<List<TwitchVod>> Function(List<String> userIds)? fetch =
        widget.fetchArchives;
    if (fetch == null) return;
    try {
      final List<TwitchVod> archives = await fetch(<String>[
        for (final TwitchFollowedChannel channel in channels.take(
          kTwitchFollowingArchiveChannels,
        ))
          channel.broadcasterId,
      ]);
      if (_stale(generation)) return;
      setState(() => _archives = archives);
    } on Object {
      // The recent broadcasts are an offer: the tab goes on without them.
    }
  }

  /// Reads the saved positions and asks Twitch about their videos: about those
  /// not known yet, or [again] about all of them. One request at most.
  Future<void> _loadPositions(int generation, {bool again = false}) async {
    final Future<List<TwitchWatchPosition>> Function()? read =
        widget.readPositions;
    final Future<List<TwitchVod>> Function(List<String> ids)? fetch =
        widget.fetchVideos;
    if (read == null || fetch == null) return;
    try {
      final List<TwitchWatchPosition> positions = await read();
      if (_stale(generation)) return;
      final List<String> wanted = <String>[
        for (final TwitchWatchPosition position in positions.take(
          kTwitchContinueMaxResumable,
        ))
          if (again ||
              !_videos.containsKey(position.videoId) &&
                  !_goneVideos.contains(position.videoId))
            position.videoId,
      ];
      final List<TwitchVod>? videos = wanted.isEmpty
          ? const <TwitchVod>[]
          : await _videosOrNull(fetch, wanted);
      if (_stale(generation)) return;
      setState(() {
        _positions = positions;
        if (videos == null) return;
        for (final String id in wanted) {
          _videos.remove(id);
          _goneVideos.add(id);
        }
        for (final TwitchVod video in videos) {
          _videos[video.id] = video;
          _goneVideos.remove(video.id);
        }
      });
      unawaited(
        _loadProfiles(<String>[
          for (final TwitchVod video in videos ?? const <TwitchVod>[])
            video.userId,
        ]),
      );
    } on Object {
      // Nothing to continue, or no telling: the section keeps what it has.
    }
  }

  /// The videos that still exist, or null when Twitch did not say.
  static Future<List<TwitchVod>?> _videosOrNull(
    Future<List<TwitchVod>> Function(List<String> ids) fetch,
    List<String> ids,
  ) async {
    try {
      return await fetch(ids);
    } on TwitchException catch (e) {
      return e.code == 'not_found' ? const <TwitchVod>[] : null;
    }
  }

  /// Pictures arrive after the rows and cards, which show initials until then.
  Future<void> _loadProfiles(Iterable<String> ids) async {
    final List<String> missing = <String>{
      for (final String id in ids)
        if (id.isNotEmpty && !_profiles.containsKey(id)) id,
    }.toList();
    try {
      for (int start = 0; start < missing.length; start += 100) {
        final List<TwitchUser> users = await widget.fetchUsers(
          missing.skip(start).take(100).toList(),
        );
        if (!mounted) return;
        if (users.isEmpty) continue;
        setState(() {
          for (final TwitchUser user in users) {
            _profiles[user.id] = user;
          }
        });
      }
    } on Object {
      // Keep the initials when the optional profile request fails.
    }
  }

  // ── build ───────────────────────────────────────────────────────────────

  List<TwitchStream> _cards() {
    final bool Function(TwitchStream stream)? show = widget.showStream;
    return show == null ? _live : _live.where(show).toList();
  }

  Set<String> _cardIds() => <String>{
    for (final TwitchStream stream in _cards()) stream.userId,
  };

  @override
  Widget build(BuildContext context) {
    return FushiEntranceScope(
      child: FushiRefreshIndicator(
        onRefresh: _refresh,
        edgeOffset: FushiFloatingChromeInset.of(context),
        child: CustomScrollView(
          // A short or empty list can still be pulled.
          physics: const AlwaysScrollableScrollPhysics(),
          slivers: <Widget>[...widget.headerSlivers, ..._sections(context)],
        ),
      ),
    );
  }

  List<Widget> _sections(BuildContext context) {
    final List<TwitchStream> cards = _cards();
    final Set<String> cardIds = _cardIds();
    final List<TwitchFollowedChannel> rows = <TwitchFollowedChannel>[
      for (final TwitchFollowedChannel channel in _channels)
        if (!cardIds.contains(channel.broadcasterId)) channel,
    ];
    final List<TwitchContinueItem> continuing = widget.onOpenVideo == null
        ? const <TwitchContinueItem>[]
        : twitchContinueWatching(
            positions: _positions,
            known: _videos,
            archives: _archives,
            liveStreamIds: <String>{
              for (final TwitchStream stream in _live) stream.id,
            },
          );
    if (cards.isEmpty && rows.isEmpty && continuing.isEmpty) {
      return <Widget>[
        SliverFillRemaining(
          hasScrollBody: false,
          child: Center(child: _emptyStatus(context)),
        ),
      ];
    }
    final DateTime now = (widget.clock ?? DateTime.now)();
    return <Widget>[
      if (cards.isNotEmpty) _liveCards(cards),
      if (_liveError != null)
        SliverToBoxAdapter(
          child: _RetryRow(
            message: _liveError!,
            buttonKey: const ValueKey<String>('twitch-following-live-retry'),
            onRetry: _retryLive,
          ),
        ),
      if (continuing.isNotEmpty) ...<Widget>[
        const SliverToBoxAdapter(
          child: _SectionTitle(TwitchText.continueWatchingTitle),
        ),
        SliverToBoxAdapter(
          child: _ContinueStrip(
            items: continuing,
            profiles: _profiles,
            now: now,
            gate: widget.launchGate ?? twitchLaunchGate,
            onOpen: widget.onOpenVideo!,
          ),
        ),
      ],
      if (rows.isNotEmpty || _channelsError != null) ...<Widget>[
        const SliverToBoxAdapter(
          child: _SectionTitle(TwitchText.followedChannelsTitle),
        ),
        _channelRows(rows, now),
      ],
      SliverToBoxAdapter(
        child: Padding(
          padding: const EdgeInsets.only(bottom: 100),
          child: _channelsFooter(context),
        ),
      ),
    ];
  }

  Widget _liveCards(List<TwitchStream> cards) => SliverList.builder(
    itemCount: cards.length,
    itemBuilder: (BuildContext context, int index) {
      final TwitchStream stream = cards[index];
      final TwitchUser? profile = _profiles[stream.userId];
      return FushiStaggeredEntrance(
        key: ValueKey<String>('twitch-following-live-${stream.userId}'),
        index: index,
        child: TwitchStreamCard(
          stream: stream,
          profile: profile,
          onPlay: () => widget.onPlay(stream, profile),
          onProfile: () => widget.onProfile(stream.userLogin),
        ),
      );
    },
  );

  Widget _channelRows(List<TwitchFollowedChannel> rows, DateTime now) {
    final Set<String> live = <String>{
      for (final TwitchStream stream in _live) stream.userId,
    };
    // The archives are newest first: the first one of a channel dates it.
    final Map<String, DateTime> lastBroadcasts = <String, DateTime>{};
    for (final TwitchVod vod in _archives) {
      final DateTime? started = vod.createdAt ?? vod.publishedAt;
      if (started != null) {
        lastBroadcasts.putIfAbsent(vod.userId, () => started.add(vod.duration));
      }
    }
    return SliverList.builder(
      itemCount: rows.length,
      itemBuilder: (BuildContext context, int index) {
        final TwitchFollowedChannel channel = rows[index];
        final String id = channel.broadcasterId;
        return FushiStaggeredEntrance(
          key: ValueKey<String>('twitch-following-row-$id'),
          index: index,
          child: _ChannelRow(
            channel: channel,
            profile: _profiles[id],
            live: live.contains(id),
            detail: live.contains(id)
                ? TwitchText.channelLive
                : !_liveComplete
                ? ''
                : switch (twitchStreamedAgo(lastBroadcasts[id], now)) {
                    '' => TwitchText.channelOffline,
                    final String streamed => streamed,
                  },
            onTap: channel.broadcasterLogin.isEmpty
                ? null
                : () => widget.onProfile(channel.broadcasterLogin),
          ),
        );
      },
    );
  }

  Widget _channelsFooter(BuildContext context) {
    if (_channelsError != null) {
      return _RetryRow(
        message: TwitchText.followedCarouselError,
        buttonKey: const ValueKey<String>('twitch-following-channels-retry'),
        onRetry: _moreChannels,
      );
    }
    if (_channelsLoading && (_channelsMore || _channels.isEmpty)) {
      return Padding(
        padding: const EdgeInsets.all(16),
        child: Center(child: adaptiveIndicator(context: context)),
      );
    }
    if (_channelsCursor == null) return const SizedBox.shrink();
    return Center(
      child: FushiTextButton(
        key: const ValueKey<String>('twitch-following-more'),
        onPressed: _moreChannels,
        child: const Text(TwitchText.loadMore),
      ),
    );
  }

  /// What the tab shows while no section has anything.
  Widget _emptyStatus(BuildContext context) {
    if (_liveLoading || _channelsLoading) {
      return adaptiveIndicator(context: context);
    }
    final TwitchPalette palette = TwitchPalette.of(context);
    final String? error = _liveError ?? _channelsError;
    return Padding(
      padding: const EdgeInsets.all(24),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          Text(
            error ??
                (widget.fetchChannels == null
                    ? TwitchText.liveEmpty
                    : TwitchText.followingEmpty),
            textAlign: TextAlign.center,
            style: Theme.of(
              context,
            ).textTheme.bodyMedium?.copyWith(color: palette.textSecondary),
          ),
          if (error != null)
            FushiTextButton(
              key: const ValueKey<String>('twitch-following-retry'),
              onPressed: () => unawaited(_refresh()),
              child: const Text(TwitchText.retry),
            ),
        ],
      ),
    );
  }
}

class _SectionTitle extends StatelessWidget {
  const _SectionTitle(this.title);

  final String title;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.fromLTRB(15, 16, 15, 8),
    child: Text(
      title,
      style: Theme.of(context).textTheme.titleMedium?.copyWith(
        fontWeight: FontWeight.w800,
        color: TwitchPalette.of(context).textPrimary,
      ),
    ),
  );
}

/// One line for a section that could not load, next to the ones that did.
class _RetryRow extends StatelessWidget {
  const _RetryRow({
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

/// A channel's round picture, or its initial. Content only, the same in both
/// design systems.
class _ChannelAvatar extends StatelessWidget {
  const _ChannelAvatar({
    required this.profile,
    required this.name,
    required this.size,
  });

  final TwitchUser? profile;
  final String name;
  final double size;

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    return ExcludeSemantics(
      child: ClipOval(
        child: SizedBox.square(
          dimension: size,
          child: TwitchThumbnail(
            source: (int _, int _) => profile?.profileImageUrl ?? '',
            placeholder: ColoredBox(
              color: theme.colorScheme.secondaryContainer,
              child: Center(
                child: FittedBox(
                  fit: BoxFit.scaleDown,
                  child: Text(
                    name.isEmpty ? '?' : name.characters.first.toUpperCase(),
                    style: theme.textTheme.labelLarge?.copyWith(
                      color: theme.colorScheme.onSecondaryContainer,
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _ChannelRow extends StatelessWidget {
  const _ChannelRow({
    required this.channel,
    required this.profile,
    required this.live,
    required this.detail,
    required this.onTap,
  });

  final TwitchFollowedChannel channel;
  final TwitchUser? profile;
  final bool live;
  final String detail;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final TwitchPalette palette = TwitchPalette.of(context);
    final String login = channel.broadcasterLogin;
    final String name = channel.broadcasterName.isEmpty
        ? login
        : channel.broadcasterName;
    final bool showLogin =
        login.isNotEmpty && login.toLowerCase() != name.toLowerCase();
    return FushiListItem(
      leading: _ChannelAvatar(profile: profile, name: name, size: 40),
      title: Text.rich(
        TextSpan(
          text: name,
          children: <InlineSpan>[
            if (showLogin)
              TextSpan(
                text: ' ($login)',
                style: TextStyle(color: palette.textSecondary),
              ),
          ],
        ),
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
      ),
      subtitle: detail.isEmpty
          ? null
          : Text(
              detail,
              style: TextStyle(
                color: live ? palette.accentText : palette.textSecondary,
              ),
            ),
      onTap: onTap,
    );
  }
}

/// The horizontal strip of videos to continue.
class _ContinueStrip extends StatelessWidget {
  const _ContinueStrip({
    required this.items,
    required this.profiles,
    required this.now,
    required this.gate,
    required this.onOpen,
  });

  final List<TwitchContinueItem> items;
  final Map<String, TwitchUser> profiles;
  final DateTime now;
  final TwitchLaunchGate gate;
  final ValueChanged<TwitchVod> onOpen;

  @override
  Widget build(BuildContext context) => SizedBox(
    height: _ContinueCard.heightOf(context),
    child: HorizontalDragScrollable(
      child: ListView.separated(
        key: const ValueKey<String>('twitch-continue-strip'),
        scrollDirection: Axis.horizontal,
        padding: const EdgeInsets.symmetric(horizontal: 15),
        itemCount: items.length,
        separatorBuilder: (BuildContext _, int _) => const SizedBox(width: 10),
        itemBuilder: (BuildContext context, int index) {
          final TwitchContinueItem item = items[index];
          return FushiStaggeredEntrance(
            key: ValueKey<String>('twitch-continue-${item.vod.id}'),
            index: index,
            child: _ContinueCard(
              item: item,
              profile: profiles[item.vod.userId],
              now: now,
              gate: gate,
              onOpen: () => onOpen(item.vod),
            ),
          );
        },
      ),
    ),
  );
}

/// A video as a card: its picture with the length and how much of it has been
/// watched, then the channel and the age of the broadcast.
class _ContinueCard extends StatelessWidget {
  const _ContinueCard({
    required this.item,
    required this.profile,
    required this.now,
    required this.gate,
    required this.onOpen,
  });

  static const double _width = 200;
  static const double _avatar = 28;
  static const double _gap = 8;
  static const double _lineHeight = 1.25;
  static const BorderRadius _radius = BorderRadius.all(Radius.circular(6));

  static TextStyle? _nameStyle(ThemeData theme) => theme.textTheme.bodySmall
      ?.copyWith(fontWeight: FontWeight.w700, height: _lineHeight);

  static TextStyle? _ageStyle(ThemeData theme) =>
      theme.textTheme.labelSmall?.copyWith(height: _lineHeight);

  /// The strip needs a height of its own; it follows the user's text size.
  static double heightOf(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final TextScaler scaler = MediaQuery.textScalerOf(context);
    double line(TextStyle? style) =>
        (scaler.scale(style?.fontSize ?? 14) * _lineHeight).ceilToDouble();
    final double text = line(_nameStyle(theme)) + line(_ageStyle(theme));
    return _width * 9 / 16 + _gap + (text > _avatar ? text : _avatar) + 4;
  }

  final TwitchContinueItem item;
  final TwitchUser? profile;
  final DateTime now;
  final TwitchLaunchGate gate;
  final VoidCallback onOpen;

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final TwitchPalette palette = TwitchPalette.of(context);
    final TwitchVod vod = item.vod;
    final double? progress = item.progress;
    final String name = vod.userName.isEmpty ? vod.userLogin : vod.userName;
    final DateTime? published = vod.publishedAt ?? vod.createdAt;
    final Duration? age = published == null
        ? null
        : now.toUtc().difference(published.toUtc());
    final String ago = age == null || age.isNegative
        ? ''
        : TwitchText.timeAgo(age);
    return SizedBox(
      width: _width,
      child: FushiPressScale(
        child: FushiPlainButton(
          onPressed: onOpen,
          borderRadius: _radius,
          semanticLabel: TwitchText.playVideo(
            vod.title,
            name,
            progress == null
                ? ago
                : TwitchText.watchedShare((progress * 100).round()),
          ),
          child: ExcludeSemantics(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                ClipRRect(
                  borderRadius: _radius,
                  child: AspectRatio(
                    aspectRatio: 16 / 9,
                    child: Stack(
                      fit: StackFit.expand,
                      children: <Widget>[
                        TwitchThumbnail(source: vod.thumbnail),
                        Positioned(
                          left: 6,
                          bottom: progress == null ? 6 : 10,
                          child: TwitchOverlayBadge(
                            twitchFormatDuration(vod.duration),
                          ),
                        ),
                        if (progress != null)
                          Align(
                            alignment: Alignment.bottomCenter,
                            child: _WatchedBar(
                              key: ValueKey<String>(
                                'twitch-continue-progress-${vod.id}',
                              ),
                              progress: progress,
                            ),
                          ),
                        TwitchTileBusy(
                          gate: gate,
                          target: twitchVodLaunchKey(vod.id),
                        ),
                      ],
                    ),
                  ),
                ),
                const SizedBox(height: _gap),
                Row(
                  children: <Widget>[
                    _ChannelAvatar(profile: profile, name: name, size: _avatar),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: <Widget>[
                          Text(
                            name,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: _nameStyle(
                              theme,
                            )?.copyWith(color: palette.textPrimary),
                          ),
                          if (ago.isNotEmpty)
                            Text(
                              ago,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: _ageStyle(
                                theme,
                              )?.copyWith(color: palette.textSecondary),
                            ),
                        ],
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// How much of a video has been watched, along the bottom of its picture. Part
/// of the picture, so the same in both design systems.
class _WatchedBar extends StatelessWidget {
  const _WatchedBar({super.key, required this.progress});

  final double progress;

  @override
  Widget build(BuildContext context) => SizedBox(
    height: 4,
    width: double.infinity,
    child: ColoredBox(
      color: const Color(0x80FFFFFF),
      child: FractionallySizedBox(
        alignment: AlignmentDirectional.centerStart,
        widthFactor: progress,
        child: const ColoredBox(color: TwitchPalette.purple),
      ),
    ),
  );
}
