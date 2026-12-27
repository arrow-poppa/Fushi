/// The Live tab, styled after the official Twitch app: category chips, the
/// "From channels you follow" carousel and a feed of large live cards.
///
/// The view owns the feed's single [TwitchInlinePreviewHost]. The card that is
/// mostly on screen and nearest the middle of it plays a muted preview, one at
/// a time. Previews stop at once when the tab is not the visible one (another
/// tab, a route on top, the app in the background) or a sheet is open, and a
/// stream that cannot be played inline stays a thumbnail.
///
/// Paging and the choice of the playing card follow the user's scrolling:
/// they run from a coalesced post-frame callback, never from a builder.
///
/// Pulling down loads the categories, the carousel and the feed again in place:
/// what is on screen stays until its replacement has arrived.
library;

import 'dart:async';

import 'package:fushi/src/media/video/twitch/twitch_inline_preview.dart';
import 'package:fushi/src/media/video/twitch/twitch_live_cards.dart';
import 'package:fushi/src/media/video/twitch/twitch_strings.dart';
import 'package:fushi/src/media/video/twitch/twitch_theme.dart';
import 'package:fushi/src/utils/adaptive/adaptive_widgets.dart';
import 'package:fushi/src/utils/components/fushi_floating_chrome.dart';
import 'package:fushi/src/utils/components/fushi_m3e_feedback.dart';
import 'package:fushi/src/utils/components/fushi_material_components.dart';
import 'package:fushi/src/utils/components/fushi_staggered_entrance.dart';
import 'package:fushi/src/utils/components/glass/fushi_glass_buttons.dart';
import 'package:fushi/src/utils/components/glass/fushi_icon.dart';
import 'package:fushi/src/utils/fushi_icons.dart';
import 'package:fushi/src/utils/misc/fushi_share.dart';
import 'package:fushi_twitch/fushi_twitch.dart';
import 'package:material_ui/material_ui.dart';

/// How many consecutive pages that the language filter empties are skipped
/// before the feed waits for the user.
const int kTwitchLiveMaxEmptyPages = 3;

/// The next page is requested once less than this much is left to scroll.
const double kTwitchLivePagingExtent = 900;

/// A card plays only while at least this share of its media is on screen.
const double kTwitchLiveMinVisibleShare = 0.55;

/// The Live tab's feed of live streams.
class TwitchLiveDiscoveryView extends StatefulWidget {
  const TwitchLiveDiscoveryView({
    super.key,
    required this.fetchStreams,
    required this.fetchCategories,
    required this.fetchUsers,
    required this.selectedCategory,
    required this.onCategoryChanged,
    required this.onPlay,
    required this.onProfile,
    this.fetchChannels,
    this.fetchFollowedCarousel,
    this.resolvePreview,
    this.previewEngineFactory,
    this.previewSettle = const Duration(milliseconds: 320),
    this.clock,
    this.headerSlivers = const <Widget>[],
    this.active = true,
  });

  final Future<TwitchPage<TwitchStream>> Function(String? cursor) fetchStreams;
  final Future<TwitchPage<TwitchCategory>> Function() fetchCategories;
  final Future<List<TwitchUser>> Function(List<String> ids) fetchUsers;

  /// Content labels and the branded-content flag of the listed channels; the
  /// matching pills are left out when this is null or fails.
  final Future<List<TwitchChannel>> Function(List<String> ids)? fetchChannels;

  /// The followed channels, live and offline. The section is left out when
  /// this is null.
  final Future<List<TwitchFollowedCarouselItem>> Function()?
  fetchFollowedCarousel;

  /// Resolves a playable source for a channel; null plays nothing inline.
  final TwitchInlineSourceResolver? resolvePreview;
  final TwitchPreviewEngineFactory? previewEngineFactory;

  /// How long a card must stay the chosen one before its preview starts.
  final Duration previewSettle;

  /// The clock behind "Streamed … ago"; the system clock when null.
  final DateTime Function()? clock;

  final TwitchCategory? selectedCategory;
  final ValueChanged<TwitchCategory?> onCategoryChanged;
  final void Function(TwitchStream stream, TwitchUser? user) onPlay;
  final ValueChanged<String> onProfile;
  final List<Widget> headerSlivers;

  /// False while another tab or route covers the feed.
  final bool active;

  @override
  State<TwitchLiveDiscoveryView> createState() =>
      _TwitchLiveDiscoveryViewState();
}

class _TwitchLiveDiscoveryViewState extends State<TwitchLiveDiscoveryView> {
  late final TwitchInlinePreviewHost _host = TwitchInlinePreviewHost(
    resolveSource: widget.resolvePreview,
    engineFactory: widget.previewEngineFactory,
    settle: widget.previewSettle,
  );
  final List<TwitchStream> _streams = <TwitchStream>[];
  final Map<String, TwitchUser> _users = <String, TwitchUser>{};
  final Map<String, TwitchChannel> _channels = <String, TwitchChannel>{};
  final Map<String, GlobalKey> _mediaKeys = <String, GlobalKey>{};

  List<TwitchCategory> _categories = const <TwitchCategory>[];
  List<TwitchFollowedCarouselItem> _followed =
      const <TwitchFollowedCarouselItem>[];
  late TwitchFollowedStatus _followedStatus =
      widget.fetchFollowedCarousel == null
      ? TwitchFollowedStatus.ready
      : TwitchFollowedStatus.loading;
  String? _cursor;
  String? _error;
  bool _loading = true;
  bool _done = false;
  int _generation = 0;

  /// The feed is being loaded again under the cards on screen, which are not
  /// paged on meanwhile.
  bool _refreshing = false;

  /// Why the last refresh left something as it was, or null.
  String? _refreshError;

  String? _activeLogin;
  bool _sheetOpen = false;
  bool _scrollWorkQueued = false;
  bool _userScrolled = false;
  double _extentAfter = double.infinity;
  double _topInset = 0;

  @override
  void initState() {
    super.initState();
    unawaited(_loadCategories());
    unawaited(_loadFollowed());
    unawaited(_fetchPages());
    _syncPreview();
  }

  @override
  void didUpdateWidget(TwitchLiveDiscoveryView oldWidget) {
    super.didUpdateWidget(oldWidget);
    _host.resolveSource = widget.resolvePreview;
    if (oldWidget.selectedCategory?.id != widget.selectedCategory?.id) {
      _resetStreams();
    }
    if (oldWidget.active != widget.active) {
      _syncPreview();
      if (widget.active) _scheduleScrollWork();
    }
  }

  @override
  void dispose() {
    _host.dispose();
    super.dispose();
  }

  // ── data ────────────────────────────────────────────────────────────────

  void _resetStreams() {
    _generation++;
    _streams.clear();
    _mediaKeys.clear();
    _cursor = null;
    _error = null;
    _refreshing = false;
    _refreshError = null;
    _done = false;
    _loading = true;
    _activeLogin = null;
    _host.show(null);
    unawaited(_fetchPages());
  }

  /// Loads everything again. The streams of a category stay those of that
  /// category; a page still on its way is dropped.
  Future<void> _refresh() {
    setState(() {
      _generation++;
      _refreshing = true;
      _refreshError = null;
    });
    return Future.wait<void>(<Future<void>>[
      _loadCategories(),
      _loadFollowed(),
      _fetchPages(startOver: true),
    ]);
  }

  Future<void> _loadCategories() async {
    try {
      final TwitchPage<TwitchCategory> page = await widget.fetchCategories();
      if (!mounted) return;
      setState(() => _categories = page.items);
    } on Object {
      // The chip strip degrades to "All" alone.
    }
  }

  /// Loads the carousel. One that is on screen stays there until the answer,
  /// and when there is none.
  Future<void> _loadFollowed() async {
    final Future<List<TwitchFollowedCarouselItem>> Function()? fetch =
        widget.fetchFollowedCarousel;
    if (fetch == null) return;
    if (_followedStatus == TwitchFollowedStatus.failed) {
      setState(() => _followedStatus = TwitchFollowedStatus.loading);
    }
    try {
      final List<TwitchFollowedCarouselItem> items = await fetch();
      if (!mounted) return;
      setState(() {
        _followed = items;
        _followedStatus = TwitchFollowedStatus.ready;
      });
    } on Object catch (error) {
      if (!mounted) return;
      setState(() {
        if (_followedStatus == TwitchFollowedStatus.ready) {
          _refreshError = describeTwitchError(error);
        } else {
          _followedStatus = TwitchFollowedStatus.failed;
        }
      });
    }
  }

  Future<void> _more() async {
    if (_loading || _refreshing || _done) return;
    setState(() {
      _loading = true;
      _error = null;
    });
    await _fetchPages();
  }

  /// Loads the next page, and up to [kTwitchLiveMaxEmptyPages] more while the
  /// language filter leaves a page empty. The caller has set [_loading], or
  /// [_refreshing] to [startOver]: that reads from the first page on and puts
  /// it in the place of the cards on screen, which a failure leaves alone.
  Future<void> _fetchPages({bool startOver = false}) async {
    final int generation = _generation;
    final Set<String> known = <String>{
      if (!startOver)
        for (final TwitchStream stream in _streams) stream.userLogin,
    };
    final List<TwitchStream> added = <TwitchStream>[];
    String? cursor = startOver ? null : _cursor;
    bool done = false;
    String? error;
    try {
      for (int attempt = 0; attempt < kTwitchLiveMaxEmptyPages; attempt++) {
        final TwitchPage<TwitchStream> page = await widget.fetchStreams(cursor);
        if (!mounted || generation != _generation) return;
        for (final TwitchStream stream in page.items) {
          if (stream.userLogin.isNotEmpty && known.add(stream.userLogin)) {
            added.add(stream);
          }
        }
        final String? next = page.cursor;
        cursor = next == null || next.isEmpty || next == cursor ? null : next;
        done = cursor == null;
        if (added.isNotEmpty || done) break;
      }
    } on Object catch (e) {
      if (!mounted || generation != _generation) return;
      error = describeTwitchError(e);
    }
    setState(() {
      _loading = false;
      _refreshing = false;
      if (startOver && error != null && _streams.isNotEmpty) {
        _refreshError = error;
        return;
      }
      if (startOver) {
        _streams.clear();
        _mediaKeys.removeWhere((String login, GlobalKey _) {
          return !known.contains(login);
        });
      }
      _streams.addAll(added);
      _cursor = cursor;
      _done = done;
      _error = error;
    });
    if (added.isNotEmpty) unawaited(_loadMetadata(added, again: startOver));
    _scheduleScrollWork();
  }

  /// Avatars and channel labels arrive after the cards; the cards are laid
  /// out without them and fill in when they land. The labels are asked for
  /// [again] with a refresh: a channel can change them while it is live.
  Future<void> _loadMetadata(
    List<TwitchStream> page, {
    required bool again,
  }) async {
    final List<String> ids = <String>{
      for (final TwitchStream stream in page)
        if (stream.userId.isNotEmpty) stream.userId,
    }.take(100).toList();
    if (ids.isEmpty) return;
    await Future.wait(<Future<void>>[
      _loadUsers(ids),
      _loadChannels(ids, again: again),
    ]);
  }

  Future<void> _loadUsers(List<String> ids) async {
    final List<String> missing = <String>[
      for (final String id in ids)
        if (!_users.containsKey(id)) id,
    ];
    if (missing.isEmpty) return;
    try {
      final List<TwitchUser> users = await widget.fetchUsers(missing);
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

  Future<void> _loadChannels(List<String> ids, {required bool again}) async {
    final Future<List<TwitchChannel>> Function(List<String> ids)? fetch =
        widget.fetchChannels;
    if (fetch == null) return;
    final List<String> missing = <String>[
      for (final String id in ids)
        if (again || !_channels.containsKey(id)) id,
    ];
    if (missing.isEmpty) return;
    try {
      final List<TwitchChannel> channels = await fetch(missing);
      if (!mounted) return;
      setState(() {
        for (final TwitchChannel channel in channels) {
          _channels[channel.broadcasterId] = channel;
        }
      });
    } on Object {
      // Content labels are optional.
    }
  }

  // ── previews ────────────────────────────────────────────────────────────

  void _syncPreview() {
    _host.setPaused(!widget.active || _sheetOpen);
    _host.show(_activeLogin);
  }

  bool _onScroll(ScrollNotification notification) {
    if (notification.depth == 0 && notification.metrics.axis == Axis.vertical) {
      _extentAfter = notification.metrics.extentAfter;
      _scheduleScrollWork(userScroll: true);
    }
    return false;
  }

  void _scheduleScrollWork({bool userScroll = false}) {
    _userScrolled = _userScrolled || userScroll;
    if (_scrollWorkQueued || !mounted) return;
    _scrollWorkQueued = true;
    WidgetsBinding.instance.addPostFrameCallback((Duration _) {
      _scrollWorkQueued = false;
      final bool scrolled = _userScrolled;
      _userScrolled = false;
      if (!mounted) return;
      if (scrolled &&
          !_loading &&
          !_done &&
          _error == null &&
          _extentAfter < kTwitchLivePagingExtent) {
        unawaited(_more());
      }
      _pickActiveCard();
    });
  }

  /// The card whose media is mostly on screen and nearest the middle of the
  /// part of the feed the floating chrome leaves visible, or none.
  void _pickActiveCard() {
    final RenderObject? self = context.findRenderObject();
    if (self is! RenderBox || !self.attached || !self.hasSize) return;
    final Offset origin = self.localToGlobal(Offset.zero);
    final Rect visible = Rect.fromLTRB(
      origin.dx,
      origin.dy + _topInset,
      origin.dx + self.size.width,
      origin.dy + self.size.height,
    );
    String? best;
    double bestDistance = double.infinity;
    for (final MapEntry<String, GlobalKey> entry in _mediaKeys.entries) {
      final RenderObject? media = entry.value.currentContext
          ?.findRenderObject();
      if (media is! RenderBox || !media.attached || !media.hasSize) continue;
      final Rect rect = media.localToGlobal(Offset.zero) & media.size;
      final Rect shown = rect.intersect(visible);
      if (shown.isEmpty ||
          shown.height < rect.height * kTwitchLiveMinVisibleShare) {
        continue;
      }
      final double distance = (rect.center.dy - visible.center.dy).abs();
      if (distance < bestDistance) {
        bestDistance = distance;
        best = entry.key;
      }
    }
    if (best == _activeLogin) return;
    _activeLogin = best;
    _host.show(best);
  }

  // ── actions ─────────────────────────────────────────────────────────────

  Future<void> _openCardMenu(TwitchStream stream, TwitchUser? user) async {
    _sheetOpen = true;
    _syncPreview();
    try {
      await adaptiveModalSheet<void>(
        context: context,
        md3Theme: twitchThemeOf(context),
        builder: (BuildContext sheetContext) => TwitchThemeScope(
          child: SafeArea(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: <Widget>[
                FushiListItem(
                  key: const ValueKey<String>('twitch-live-menu-watch'),
                  leading: const FushiIcon(FushiIcons.play),
                  title: const Text(TwitchText.menuWatchStream),
                  onTap: () {
                    Navigator.of(sheetContext).pop();
                    widget.onPlay(stream, user);
                  },
                ),
                FushiListItem(
                  key: const ValueKey<String>('twitch-live-menu-channel'),
                  leading: const FushiIcon(FushiIcons.person),
                  title: Text(
                    TwitchText.menuGoToChannel(
                      stream.userName.isEmpty
                          ? stream.userLogin
                          : stream.userName,
                    ),
                  ),
                  onTap: () {
                    Navigator.of(sheetContext).pop();
                    widget.onProfile(stream.userLogin);
                  },
                ),
                FushiListItem(
                  key: const ValueKey<String>('twitch-live-menu-share'),
                  leading: const FushiIcon(FushiIcons.share),
                  title: const Text(TwitchText.menuShareStream),
                  onTap: () {
                    Navigator.of(sheetContext).pop();
                    unawaited(
                      FushiShare.shareText(
                        'https://www.twitch.tv/${stream.userLogin}',
                        subject: stream.title,
                      ),
                    );
                  },
                ),
              ],
            ),
          ),
        ),
      );
    } finally {
      _sheetOpen = false;
      if (mounted) _syncPreview();
    }
  }

  // ── build ───────────────────────────────────────────────────────────────

  /// The categories on offer. The chosen one is among them even when it is no
  /// longer one of the top categories, so that its chip never goes missing.
  List<TwitchCategory> _chips() {
    final TwitchCategory? selected = widget.selectedCategory;
    return <TwitchCategory>[
      if (selected != null &&
          !_categories.any((TwitchCategory c) => c.id == selected.id))
        selected,
      ..._categories,
    ];
  }

  @override
  Widget build(BuildContext context) {
    _topInset = FushiFloatingChromeInset.of(context);
    return FushiEntranceScope(
      child: FushiRefreshIndicator(
        onRefresh: _refresh,
        edgeOffset: _topInset,
        child: NotificationListener<ScrollNotification>(
          onNotification: _onScroll,
          child: CustomScrollView(
            // A short or empty feed can still be pulled.
            physics: const AlwaysScrollableScrollPhysics(),
            slivers: <Widget>[
              ...widget.headerSlivers,
              SliverToBoxAdapter(
                child: TwitchCategoryChipStrip(
                  categories: _chips(),
                  selectedCategoryId: widget.selectedCategory?.id,
                  onSelected: widget.onCategoryChanged,
                ),
              ),
              if (_refreshError != null)
                SliverToBoxAdapter(
                  child: TwitchRetryRow(
                    message: _refreshError!,
                    buttonKey: const ValueKey<String>(
                      'twitch-live-refresh-retry',
                    ),
                    onRetry: () => unawaited(_refresh()),
                  ),
                ),
              if (widget.selectedCategory == null &&
                  widget.fetchFollowedCarousel != null)
                SliverToBoxAdapter(
                  child: TwitchFollowedCarouselSection(
                    status: _followedStatus,
                    items: _followed,
                    onPlay: widget.onPlay,
                    onProfile: widget.onProfile,
                    onRetry: () => unawaited(_loadFollowed()),
                    now: widget.clock,
                  ),
                ),
              ..._feedSlivers(context),
            ],
          ),
        ),
      ),
    );
  }

  List<Widget> _feedSlivers(BuildContext context) {
    if (_streams.isEmpty) {
      return <Widget>[
        SliverFillRemaining(
          hasScrollBody: false,
          child: Center(child: _status(context)),
        ),
      ];
    }
    return <Widget>[
      SliverList.builder(
        itemCount: _streams.length,
        itemBuilder: (BuildContext context, int index) {
          final TwitchStream stream = _streams[index];
          final TwitchUser? user = _users[stream.userId];
          return FushiStaggeredEntrance(
            key: ValueKey<String>('twitch-live-entry-${stream.userLogin}'),
            index: index,
            child: TwitchLargeLiveCard(
              stream: stream,
              user: user,
              channel: _channels[stream.userId],
              host: _host,
              mediaKey: _mediaKeys.putIfAbsent(
                stream.userLogin,
                () => GlobalKey(),
              ),
              onPlay: () => widget.onPlay(stream, user),
              onProfile: () => widget.onProfile(stream.userLogin),
              onMore: () => unawaited(_openCardMenu(stream, user)),
            ),
          );
        },
      ),
      SliverToBoxAdapter(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(0, 4, 0, 100),
          child: Center(child: _status(context)),
        ),
      ),
    ];
  }

  /// What sits below (or instead of) the cards: the spinner while a page
  /// loads, the error with a retry, or a button when more can be asked for.
  Widget _status(BuildContext context) {
    final TwitchPalette palette = TwitchPalette.of(context);
    if (_loading) return adaptiveIndicator(context: context);
    if (_error != null) {
      return Column(
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          Text(_error!, style: TextStyle(color: palette.textSecondary)),
          FushiTextButton(
            key: const ValueKey<String>('twitch-live-retry'),
            onPressed: () => unawaited(_more()),
            child: const Text(TwitchText.retry),
          ),
        ],
      );
    }
    if (_streams.isEmpty) {
      return Column(
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          Text(
            TwitchText.liveEmpty,
            style: Theme.of(
              context,
            ).textTheme.bodyMedium?.copyWith(color: palette.textSecondary),
          ),
          if (!_done)
            FushiTextButton(
              key: const ValueKey<String>('twitch-live-retry'),
              onPressed: () => unawaited(_more()),
              child: const Text(TwitchText.retry),
            ),
        ],
      );
    }
    if (_done) return const SizedBox.shrink();
    return FushiTextButton(
      key: const ValueKey<String>('twitch-live-more'),
      onPressed: () => unawaited(_more()),
      child: const Text(TwitchText.loadMore),
    );
  }
}
