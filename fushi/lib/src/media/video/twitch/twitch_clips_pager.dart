/// The Clips tab, styled after the official Twitch app: one clip per page in a
/// vertical pager over a blurred full-bleed backdrop of its thumbnail, with the
/// feed tabs and category chips floating over the top.
///
/// * One clip plays at a time. The page that stays put for [TwitchClipsPager.settle]
///   plays (in libmpv through the pager's single [TwitchInlinePreviewHost]
///   when a clip file can be resolved, in Twitch's official clip embed
///   otherwise); every other page is its thumbnail. Swiping stops the clip at
///   once, and leaving the tab, covering it with a route, a sheet or the app
///   going to the background stops it too.
/// * Clips start muted; the mute button applies to every clip.
/// * "All" interleaves the clips of the first few top categories, newest
///   window first, so one big category cannot fill the feed.
library;

import 'dart:async';
import 'dart:ui' show ImageFilter;

import 'package:fushi/src/media/video/twitch/twitch_clip_player.dart';
import 'package:fushi/src/media/video/twitch/twitch_inline_preview.dart';
import 'package:fushi/src/media/video/twitch/twitch_stream_card.dart';
import 'package:fushi/src/media/video/twitch/twitch_strings.dart';
import 'package:fushi/src/media/video/twitch/twitch_theme.dart';
import 'package:fushi/src/utils/adaptive/adaptive_widgets.dart';
import 'package:fushi/src/utils/components/fushi_material_components.dart';
import 'package:fushi/src/utils/components/glass/fushi_glass_buttons.dart';
import 'package:fushi/src/utils/components/glass/fushi_icon.dart';
import 'package:fushi/src/utils/fushi_icons.dart';
import 'package:fushi/src/utils/misc/fushi_share.dart';
import 'package:fushi_twitch/fushi_twitch.dart';
import 'package:material_ui/material_ui.dart';

/// How far back a clip listing reaches. The feed maps it to Helix `started_at`.
enum TwitchClipsWindow { day, week, all }

/// One page of the clips of [gameId] created within [window].
typedef TwitchClipsFetcher =
    Future<TwitchPage<TwitchClip>> Function(
      String gameId,
      String? cursor,
      TwitchClipsWindow window,
    );

/// How many top categories "All" draws its clips from.
const int kTwitchClipsAllSources = 5;

/// How many consecutive rounds that return nothing new are tried before the
/// pager waits for the user.
const int kTwitchClipsMaxEmptyRounds = 3;

/// What the bottom navigation covers: the pager keeps its controls above it.
const double kTwitchClipsBottomClearance = 100;

/// What the floating chrome covers at the top of a clip page.
const double kTwitchClipsTopClearance = 180;

/// The windows "All" walks, newest first.
const List<TwitchClipsWindow> kTwitchClipsAllWindows = <TwitchClipsWindow>[
  TwitchClipsWindow.day,
  TwitchClipsWindow.week,
];

/// The windows a single category walks, newest first.
const List<TwitchClipsWindow> kTwitchClipsCategoryWindows = <TwitchClipsWindow>[
  TwitchClipsWindow.week,
  TwitchClipsWindow.all,
];

/// The vertical Clips pager.
class TwitchClipsPager extends StatefulWidget {
  const TwitchClipsPager({
    super.key,
    required this.categories,
    required this.clips,
    this.fetchUsers,
    this.fetchLiveStreams,
    this.resolveClipMedia,
    this.previewEngineFactory,
    this.embedBuilder,
    this.onOpenChannel,
    this.onExpandClip,
    this.topChrome,
    this.active = true,
    this.settle = const Duration(milliseconds: 350),
  });

  final Future<TwitchPage<TwitchCategory>> Function() categories;
  final TwitchClipsFetcher clips;
  final Future<List<TwitchUser>> Function(List<String> ids)? fetchUsers;
  final Future<List<TwitchStream>> Function(List<String> userIds)?
  fetchLiveStreams;

  /// Resolves a playable file for a clip id; null plays every clip in the
  /// official embed.
  final TwitchInlineSourceResolver? resolveClipMedia;
  final TwitchPreviewEngineFactory? previewEngineFactory;
  final TwitchClipEmbedBuilder? embedBuilder;
  final ValueChanged<String>? onOpenChannel;
  final ValueChanged<TwitchClip>? onExpandClip;

  /// The feed tabs, floating over the top of the pager.
  final Widget? topChrome;

  /// False while another tab or route covers the pager.
  final bool active;

  /// How long a page must stay before its clip plays.
  final Duration settle;

  @override
  State<TwitchClipsPager> createState() => _TwitchClipsPagerState();
}

/// One stream of clips behind the pager: a category, walked through its
/// windows newest first.
final class _ClipSource {
  _ClipSource(this.gameId, this.windows);

  final String gameId;
  final List<TwitchClipsWindow> windows;
  int window = 0;
  String? cursor;
  bool done = false;

  /// Clips the current window has returned. A window that returned none is
  /// quiet, and the source widens to the next one instead of ending.
  int returned = 0;
  int failures = 0;

  TwitchClipsWindow get current => windows[window];
}

class _TwitchClipsPagerState extends State<TwitchClipsPager> {
  late final TwitchInlinePreviewHost _host = TwitchInlinePreviewHost(
    resolveSource: widget.resolveClipMedia,
    engineFactory: widget.previewEngineFactory,
    pickUri: pickTwitchClipUri,
    settle: Duration.zero,
    loop: true,
    fit: BoxFit.contain,
  );
  final PageController _pages = PageController();
  final List<TwitchClip> _clips = <TwitchClip>[];
  final Set<String> _seen = <String>{};
  final Map<String, TwitchUser> _users = <String, TwitchUser>{};
  final Map<String, TwitchStream> _live = <String, TwitchStream>{};

  List<_ClipSource> _sources = const <_ClipSource>[];
  List<TwitchCategory> _categories = const <TwitchCategory>[];
  String? _selectedGameId;
  bool _loadingCategories = true;
  bool _loading = false;
  String? _error;
  int _generation = 0;

  /// The page the user is on, and the page whose clip plays (null while the
  /// pager is moving).
  int _page = 0;
  int? _settledPage;
  Timer? _settleTimer;
  bool _muted = true;
  bool _sheetOpen = false;

  @override
  void initState() {
    super.initState();
    _syncPaused();
    unawaited(_loadCategories());
  }

  @override
  void didUpdateWidget(TwitchClipsPager oldWidget) {
    super.didUpdateWidget(oldWidget);
    _host.resolveSource = widget.resolveClipMedia;
    if (oldWidget.active != widget.active) _syncPaused();
  }

  @override
  void dispose() {
    _settleTimer?.cancel();
    _host.dispose();
    _pages.dispose();
    super.dispose();
  }

  void _syncPaused() => _host.setPaused(!widget.active || _sheetOpen);

  // ── data ────────────────────────────────────────────────────────────────

  Future<void> _loadCategories() async {
    setState(() {
      _loadingCategories = true;
      _error = null;
    });
    try {
      final TwitchPage<TwitchCategory> page = await widget.categories();
      if (!mounted) return;
      setState(() {
        _categories = page.items;
        _loadingCategories = false;
        _sources = _buildSources();
      });
      unawaited(_loadMore());
    } on Object catch (error) {
      if (!mounted) return;
      setState(() {
        _loadingCategories = false;
        _error = describeTwitchError(error);
      });
    }
  }

  List<_ClipSource> _buildSources() {
    final String? selected = _selectedGameId;
    if (selected != null) {
      return <_ClipSource>[_ClipSource(selected, kTwitchClipsCategoryWindows)];
    }
    return <_ClipSource>[
      for (final TwitchCategory category in _categories.take(
        kTwitchClipsAllSources,
      ))
        _ClipSource(category.id, kTwitchClipsAllWindows),
    ];
  }

  void _selectCategory(TwitchCategory? category) {
    if (category?.id == _selectedGameId) return;
    _generation++;
    _settleTimer?.cancel();
    _host.show(null);
    setState(() {
      _selectedGameId = category?.id;
      _clips.clear();
      _seen.clear();
      _error = null;
      _loading = false;
      _page = 0;
      _settledPage = null;
      _sources = _buildSources();
    });
    unawaited(_loadMore());
  }

  /// Loads the next round of clips: one page from every source that has more,
  /// fetched together and interleaved, so every source keeps its own place.
  Future<void> _loadMore() async {
    if (_loading) return;
    final int generation = _generation;
    setState(() {
      _loading = true;
      _error = null;
    });
    final bool first = _clips.isEmpty;
    Object? failure;
    for (int round = 0; round < kTwitchClipsMaxEmptyRounds; round++) {
      final List<_ClipSource> open = <_ClipSource>[
        for (final _ClipSource source in _sources)
          if (!source.done) source,
      ];
      if (open.isEmpty) break;
      final List<({List<TwitchClip> clips, Object? error})> results =
          await Future.wait(open.map(_fetchFrom));
      if (!mounted || generation != _generation) return;
      final List<TwitchClip> merged = _interleave(<List<TwitchClip>>[
        for (final ({List<TwitchClip> clips, Object? error}) result in results)
          result.clips,
      ]);
      for (final ({List<TwitchClip> clips, Object? error}) result in results) {
        failure ??= result.error;
      }
      if (merged.isNotEmpty) {
        _clips.addAll(merged);
        unawaited(_enrich(merged));
        break;
      }
      if (results.every(
        (({List<TwitchClip> clips, Object? error}) r) => r.error != null,
      )) {
        break;
      }
    }
    if (!mounted || generation != _generation) return;
    final Object? lastFailure = failure;
    final String? errorText = _clips.isEmpty && lastFailure != null
        ? describeTwitchError(lastFailure)
        : null;
    setState(() {
      _loading = false;
      _error = errorText;
    });
    if (first && _clips.isNotEmpty) _settle(0);
  }

  Future<({List<TwitchClip> clips, Object? error})> _fetchFrom(
    _ClipSource source,
  ) async {
    try {
      final TwitchPage<TwitchClip> page = await widget.clips(
        source.gameId,
        source.cursor,
        source.current,
      );
      source.failures = 0;
      source.returned += page.items.length;
      final String? next = page.cursor;
      source.cursor = next == null || next.isEmpty || next == source.cursor
          ? null
          : next;
      if (source.cursor == null) {
        if (source.returned == 0 && source.window + 1 < source.windows.length) {
          source.window++;
          source.returned = 0;
        } else {
          source.done = true;
        }
      }
      return (clips: page.items, error: null);
    } on Object catch (error) {
      source.failures++;
      if (source.failures >= 2) source.done = true;
      return (clips: const <TwitchClip>[], error: error);
    }
  }

  /// Round-robin merge of the sources' pages, each clip once.
  List<TwitchClip> _interleave(List<List<TwitchClip>> lists) {
    final List<TwitchClip> merged = <TwitchClip>[];
    for (
      int i = 0;
      lists.any((List<TwitchClip> list) => i < list.length);
      i++
    ) {
      for (final List<TwitchClip> list in lists) {
        if (i >= list.length) continue;
        final TwitchClip clip = list[i];
        if (clip.id.isNotEmpty && _seen.add(clip.id)) merged.add(clip);
      }
    }
    return merged;
  }

  /// Avatars, partner badges and live status arrive after the clips.
  Future<void> _enrich(List<TwitchClip> added) async {
    final List<String> ids = <String>{
      for (final TwitchClip clip in added)
        if (clip.broadcasterId.isNotEmpty) clip.broadcasterId,
    }.take(100).toList();
    if (ids.isEmpty) return;
    await Future.wait(<Future<void>>[_loadUsers(ids), _loadLive(ids)]);
  }

  Future<void> _loadUsers(List<String> ids) async {
    final Future<List<TwitchUser>> Function(List<String> ids)? fetch =
        widget.fetchUsers;
    if (fetch == null) return;
    final List<String> missing = <String>[
      for (final String id in ids)
        if (!_users.containsKey(id)) id,
    ];
    if (missing.isEmpty) return;
    try {
      final List<TwitchUser> users = await fetch(missing);
      if (!mounted) return;
      setState(() {
        for (final TwitchUser user in users) {
          _users[user.id] = user;
        }
      });
    } on Object {
      // Avatars are optional.
    }
  }

  Future<void> _loadLive(List<String> ids) async {
    final Future<List<TwitchStream>> Function(List<String> userIds)? fetch =
        widget.fetchLiveStreams;
    if (fetch == null) return;
    try {
      final List<TwitchStream> streams = await fetch(ids);
      if (!mounted) return;
      setState(() {
        for (final TwitchStream stream in streams) {
          _live[stream.userId] = stream;
        }
      });
    } on Object {
      // The live indicator is optional.
    }
  }

  // ── playback ────────────────────────────────────────────────────────────

  void _onPageChanged(int index) {
    _page = index;
    _settleTimer?.cancel();
    _host.show(null);
    if (_settledPage != null) setState(() => _settledPage = null);
    _settleTimer = Timer(widget.settle, () => _settle(index));
    if (index + 2 >= _clips.length) unawaited(_loadMore());
  }

  /// The page [index] has stayed put: its clip plays.
  void _settle(int index) {
    if (!mounted || index != _page || index >= _clips.length) return;
    setState(() => _settledPage = index);
    _host.show(_clips[index].id);
  }

  void _toggleMute() {
    setState(() => _muted = !_muted);
    _host.setMuted(_muted);
  }

  Future<void> _openMenu(TwitchClip clip, TwitchUser? user) async {
    setState(() => _sheetOpen = true);
    _syncPaused();
    final String login = user?.login ?? clip.broadcasterName.toLowerCase();
    try {
      await adaptiveModalSheet<void>(
        context: context,
        md3Theme: twitchThemeOf(context),
        builder: (BuildContext sheetContext) => TwitchThemeScope(
          child: SafeArea(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: <Widget>[
                if (widget.onOpenChannel != null && login.isNotEmpty)
                  FushiListItem(
                    key: const ValueKey<String>('twitch-clip-menu-channel'),
                    leading: const FushiIcon(FushiIcons.person),
                    title: Text(
                      TwitchText.menuGoToChannel(
                        clip.broadcasterName.isEmpty
                            ? login
                            : clip.broadcasterName,
                      ),
                    ),
                    onTap: () {
                      Navigator.of(sheetContext).pop();
                      widget.onOpenChannel?.call(login);
                    },
                  ),
                FushiListItem(
                  key: const ValueKey<String>('twitch-clip-menu-share'),
                  leading: const FushiIcon(FushiIcons.share),
                  title: const Text(TwitchText.clipShare),
                  onTap: () {
                    Navigator.of(sheetContext).pop();
                    unawaited(
                      FushiShare.shareText(clip.url, subject: clip.title),
                    );
                  },
                ),
              ],
            ),
          ),
        ),
      );
    } finally {
      if (mounted) {
        setState(() => _sheetOpen = false);
        _syncPaused();
      }
    }
  }

  // ── build ───────────────────────────────────────────────────────────────

  String _categoryName(String gameId) {
    for (final TwitchCategory category in _categories) {
      if (category.id == gameId) return category.name;
    }
    return '';
  }

  @override
  Widget build(BuildContext context) {
    return ColoredBox(
      color: TwitchPalette.dark.background,
      child: Stack(
        fit: StackFit.expand,
        children: <Widget>[
          _body(context),
          Positioned(
            top: 0,
            left: 0,
            right: 0,
            child: DecoratedBox(
              decoration: const BoxDecoration(
                gradient: LinearGradient(
                  begin: Alignment.topCenter,
                  end: Alignment.bottomCenter,
                  colors: <Color>[Color(0xB3000000), Color(0x00000000)],
                ),
              ),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: <Widget>[
                  if (widget.topChrome != null) widget.topChrome!,
                  TwitchCategoryChipStrip(
                    categories: _categories,
                    selectedCategoryId: _selectedGameId,
                    onSelected: _selectCategory,
                    overVideo: true,
                  ),
                  const SizedBox(height: 12),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _body(BuildContext context) {
    final TextStyle? message = Theme.of(
      context,
    ).textTheme.bodyMedium?.copyWith(color: TwitchPalette.dark.textSecondary);
    if (_loadingCategories || (_clips.isEmpty && _loading)) {
      return Center(child: adaptiveIndicator(context: context));
    }
    if (_clips.isEmpty && _error != null) {
      return Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            Text(_error!, style: message),
            FushiTextButton(
              key: const ValueKey<String>('twitch-clips-retry'),
              onPressed: () => unawaited(
                _categories.isEmpty ? _loadCategories() : _loadMore(),
              ),
              child: const Text(TwitchText.retry),
            ),
          ],
        ),
      );
    }
    if (_clips.isEmpty) {
      return Center(child: Text(TwitchText.clipsEmpty, style: message));
    }
    return PageView.builder(
      key: const ValueKey<String>('twitch-clips-pager'),
      controller: _pages,
      scrollDirection: Axis.vertical,
      itemCount: _clips.length,
      onPageChanged: _onPageChanged,
      itemBuilder: (BuildContext context, int index) {
        final TwitchClip clip = _clips[index];
        final TwitchUser? user = _users[clip.broadcasterId];
        final String login = user?.login ?? clip.broadcasterName.toLowerCase();
        return _TwitchClipSlide(
          key: ValueKey<String>(clip.id),
          clip: clip,
          user: user,
          liveStream: _live[clip.broadcasterId],
          categoryName: _categoryName(clip.gameId),
          active: widget.active && !_sheetOpen && index == _settledPage,
          muted: _muted,
          host: _host,
          embedBuilder: widget.embedBuilder,
          onToggleMute: _toggleMute,
          onShare: () =>
              unawaited(FushiShare.shareText(clip.url, subject: clip.title)),
          onOpenChannel: login.isEmpty || widget.onOpenChannel == null
              ? null
              : () => widget.onOpenChannel!(login),
          onExpand: widget.onExpandClip == null
              ? null
              : () => widget.onExpandClip!(clip),
          onMore: () => unawaited(_openMenu(clip, user)),
        );
      },
    );
  }
}

/// One page of the pager: the blurred backdrop, the 16:9 clip, the broadcaster
/// and title bottom-left and the action rail on the right.
class _TwitchClipSlide extends StatelessWidget {
  const _TwitchClipSlide({
    super.key,
    required this.clip,
    required this.user,
    required this.liveStream,
    required this.categoryName,
    required this.active,
    required this.muted,
    required this.host,
    required this.embedBuilder,
    required this.onToggleMute,
    required this.onShare,
    required this.onOpenChannel,
    required this.onExpand,
    required this.onMore,
  });

  final TwitchClip clip;
  final TwitchUser? user;
  final TwitchStream? liveStream;
  final String categoryName;
  final bool active;
  final bool muted;
  final TwitchInlinePreviewHost host;
  final TwitchClipEmbedBuilder? embedBuilder;
  final VoidCallback onToggleMute;
  final VoidCallback onShare;
  final VoidCallback? onOpenChannel;
  final VoidCallback? onExpand;
  final VoidCallback onMore;

  static const List<Shadow> _shadow = <Shadow>[
    Shadow(blurRadius: 6, color: Color(0x99000000)),
  ];

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final String views = twitchFormatCompactCount(context, clip.viewCount);
    return Stack(
      key: ValueKey<String>('twitch-clip-slide-${clip.id}'),
      fit: StackFit.expand,
      children: <Widget>[
        ImageFiltered(
          imageFilter: ImageFilter.blur(sigmaX: 28, sigmaY: 28),
          child: TwitchThumbnail(
            source: (int _, int _) => clip.thumbnailUrl,
            placeholder: const ColoredBox(color: Color(0xFF0E0E10)),
          ),
        ),
        const DecoratedBox(decoration: BoxDecoration(color: Color(0x8C000000))),
        Center(
          child: AspectRatio(
            aspectRatio: 16 / 9,
            child: ColoredBox(
              color: Colors.black,
              child: TwitchClipPlayerSurface(
                clip: clip,
                active: active,
                muted: muted,
                host: host,
                embedBuilder: embedBuilder,
              ),
            ),
          ),
        ),
        Positioned(
          left: 14,
          right: 84,
          bottom: kTwitchClipsBottomClearance,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              FushiPlainButton(
                key: ValueKey<String>('twitch-clip-channel-${clip.id}'),
                onPressed: onOpenChannel,
                borderRadius: const BorderRadius.all(Radius.circular(4)),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: <Widget>[
                    Flexible(
                      child: Text(
                        clip.broadcasterName,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: theme.textTheme.titleMedium?.copyWith(
                          color: Colors.white,
                          fontWeight: FontWeight.w800,
                        ),
                      ),
                    ),
                    if (user?.broadcasterType == 'partner') ...<Widget>[
                      const SizedBox(width: 5),
                      const TwitchVerifiedBadge(size: 16),
                    ],
                  ],
                ),
              ),
              if (clip.title.isNotEmpty) ...<Widget>[
                const SizedBox(height: 6),
                Text(
                  clip.title,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: theme.textTheme.bodyMedium?.copyWith(
                    color: Colors.white,
                  ),
                ),
              ],
              if (categoryName.isNotEmpty) ...<Widget>[
                const SizedBox(height: 10),
                DecoratedBox(
                  decoration: const BoxDecoration(
                    color: Color(0x99000000),
                    borderRadius: BorderRadius.all(Radius.circular(999)),
                  ),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 10,
                      vertical: 5,
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: <Widget>[
                        const FushiIcon(
                          FushiIcons.collections,
                          size: 15,
                          color: Colors.white,
                        ),
                        const SizedBox(width: 6),
                        Flexible(
                          child: Text(
                            categoryName,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: theme.textTheme.labelMedium?.copyWith(
                              color: Colors.white,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ],
            ],
          ),
        ),
        Positioned(
          left: 0,
          right: 8,
          top: kTwitchClipsTopClearance,
          bottom: kTwitchClipsBottomClearance,
          child: Align(
            alignment: Alignment.bottomRight,
            child: FittedBox(
              fit: BoxFit.scaleDown,
              alignment: Alignment.bottomRight,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: <Widget>[
                  _TwitchClipAvatar(
                    key: ValueKey<String>('twitch-clip-avatar-${clip.id}'),
                    name: clip.broadcasterName,
                    avatarUrl: user?.profileImageUrl ?? '',
                    liveStream: liveStream,
                    onTap: onOpenChannel,
                  ),
                  const SizedBox(height: 14),
                  _TwitchClipRailAction(
                    key: ValueKey<String>('twitch-clip-views-${clip.id}'),
                    icon: FushiIcons.visibility,
                    label: views,
                    semanticLabel: TwitchText.clipViews(views),
                    onTap: null,
                  ),
                  const SizedBox(height: 10),
                  _TwitchClipRailAction(
                    key: ValueKey<String>('twitch-clip-share-${clip.id}'),
                    icon: FushiIcons.share,
                    semanticLabel: TwitchText.clipShare,
                    onTap: onShare,
                  ),
                  const SizedBox(height: 10),
                  _TwitchClipRailAction(
                    key: ValueKey<String>('twitch-clip-mute-${clip.id}'),
                    icon: muted ? FushiIcons.volumeOff : FushiIcons.volumeUp,
                    semanticLabel: muted
                        ? TwitchText.clipUnmute
                        : TwitchText.clipMute,
                    onTap: onToggleMute,
                  ),
                  const SizedBox(height: 10),
                  _TwitchClipRailAction(
                    key: ValueKey<String>('twitch-clip-expand-${clip.id}'),
                    icon: FushiIcons.fullscreen,
                    semanticLabel: TwitchText.clipExpand,
                    onTap: onExpand,
                  ),
                  const SizedBox(height: 10),
                  _TwitchClipRailAction(
                    key: ValueKey<String>('twitch-clip-more-${clip.id}'),
                    icon: FushiIcons.more,
                    semanticLabel: TwitchText.moreOptions,
                    onTap: onMore,
                  ),
                ],
              ),
            ),
          ),
        ),
      ],
    );
  }
}

/// The broadcaster's avatar. While the channel is live it sits in a
/// translucent panel with the LIVE badge and the viewer count.
class _TwitchClipAvatar extends StatelessWidget {
  const _TwitchClipAvatar({
    super.key,
    required this.name,
    required this.avatarUrl,
    required this.liveStream,
    required this.onTap,
  });

  final String name;
  final String avatarUrl;
  final TwitchStream? liveStream;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final TwitchStream? live = liveStream;
    final Widget avatar = DecoratedBox(
      decoration: BoxDecoration(
        shape: BoxShape.circle,
        border: Border.all(
          color: live == null
              ? const Color(0xCCFFFFFF)
              : TwitchPalette.liveRedColor,
          width: 2,
        ),
      ),
      child: Padding(
        padding: const EdgeInsets.all(2),
        child: ClipOval(
          child: SizedBox.square(
            dimension: 44,
            child: TwitchThumbnail(
              source: (int _, int _) => avatarUrl,
              placeholder: ColoredBox(
                color: TwitchPalette.dark.surfaceButton,
                child: Center(
                  child: Text(
                    name.isEmpty ? '?' : name.characters.first.toUpperCase(),
                    style: theme.textTheme.labelLarge?.copyWith(
                      color: Colors.white,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
    final Widget content = live == null
        ? avatar
        : DecoratedBox(
            decoration: const BoxDecoration(
              color: Color(0x73000000),
              borderRadius: BorderRadius.all(Radius.circular(16)),
            ),
            child: Padding(
              padding: const EdgeInsets.fromLTRB(6, 6, 6, 8),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: <Widget>[
                  Stack(
                    clipBehavior: Clip.none,
                    alignment: Alignment.bottomCenter,
                    children: <Widget>[
                      avatar,
                      const Positioned(bottom: -7, child: TwitchLiveBadge()),
                    ],
                  ),
                  const SizedBox(height: 12),
                  Text(
                    twitchFormatCompactCount(context, live.viewerCount),
                    key: const ValueKey<String>('twitch-clip-live-viewers'),
                    style: theme.textTheme.labelMedium?.copyWith(
                      color: Colors.white,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                ],
              ),
            ),
          );
    return FushiPlainButton(
      onPressed: onTap,
      borderRadius: const BorderRadius.all(Radius.circular(16)),
      semanticLabel: TwitchText.openChannel(name),
      child: content,
    );
  }
}

/// A bare white icon on the rail, with an optional count under it. An action
/// without an [onTap] is a read-out, not a button.
class _TwitchClipRailAction extends StatelessWidget {
  const _TwitchClipRailAction({
    super.key,
    required this.icon,
    required this.semanticLabel,
    required this.onTap,
    this.label,
  });

  final IconData icon;
  final String semanticLabel;
  final VoidCallback? onTap;
  final String? label;

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final Widget content = Padding(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          FushiIcon(
            icon,
            size: 28,
            color: Colors.white,
            shadows: _TwitchClipSlide._shadow,
          ),
          if (label != null && label!.isNotEmpty) ...<Widget>[
            const SizedBox(height: 2),
            Text(
              label!,
              style: theme.textTheme.labelMedium?.copyWith(
                color: Colors.white,
                fontWeight: FontWeight.w700,
                shadows: _TwitchClipSlide._shadow,
              ),
            ),
          ],
        ],
      ),
    );
    if (onTap == null && label != null) {
      return Semantics(label: semanticLabel, child: content);
    }
    return FushiPlainButton(
      onPressed: onTap,
      semanticLabel: semanticLabel,
      borderRadius: const BorderRadius.all(Radius.circular(12)),
      child: content,
    );
  }
}
