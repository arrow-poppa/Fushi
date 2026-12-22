/// Twitch-style channel page built on Fushi's design system and Helix native
/// core (`channelPage`, `videos`, `clips`, `schedule`, `follow`, `unfollow`).
///
/// Layout mirrors the official Twitch Android channel screen:
/// full-width banner (degrading cleanly when Helix has no banner image),
/// overlapping avatar, display name + partner badge, LIVE pill + category +
/// viewers, description, follower count, Follow + Subscribe action row, and a
/// pinned 5-tab strip (**Home / About / Clips / Videos / Schedule**) inside a
/// single `CustomScrollView` with no reserved top empty band.
library;

import 'dart:async';

import 'package:flutter/rendering.dart' show SliverConstraints;
import 'package:fushi/src/media/video/twitch/twitch_embed_player_page.dart';
import 'package:fushi/src/media/video/twitch/twitch_gate.dart';
import 'package:fushi/src/media/video/twitch/twitch_languages.dart';
import 'package:fushi/src/media/video/twitch/twitch_playback_launcher.dart';
import 'package:fushi/src/media/video/twitch/twitch_stream_card.dart';
import 'package:fushi/src/media/video/twitch/twitch_strings.dart';
import 'package:fushi/src/media/video/twitch/twitch_theme.dart';
import 'package:fushi/src/utils/adaptive/adaptive_widgets.dart';
import 'package:fushi/src/utils/components/fushi_floating_chrome.dart';
import 'package:fushi/src/utils/components/fushi_hover_lift.dart';
import 'package:fushi/src/utils/components/fushi_inline_notice.dart';
import 'package:fushi/src/utils/components/fushi_material_components.dart';
import 'package:fushi/src/utils/components/fushi_motion_tokens.dart';
import 'package:fushi/src/utils/components/fushi_press_scale.dart';
import 'package:fushi/src/utils/components/fushi_staggered_entrance.dart';
import 'package:fushi/src/utils/components/glass/fushi_glass_buttons.dart';
import 'package:fushi/src/utils/components/glass/fushi_icon.dart';
import 'package:fushi/src/utils/fushi_icons.dart';
import 'package:fushi_twitch/fushi_twitch.dart';
import 'package:material_ui/material_ui.dart';
import 'package:url_launcher/url_launcher.dart';

/// Narrow channel data contract backed by the native Rust Helix core in
/// production and by deterministic offline fixtures in widget/capture tests.
abstract interface class TwitchChannelDataSource {
  bool get hasFollowScope;
  Future<TwitchChannelPageData> loadChannelPage(String login);
  Future<TwitchPage<TwitchVod>> videos(String userId, {String? cursor});
  Future<TwitchPage<TwitchClip>> clips(String broadcasterId, {String? cursor});
  Future<TwitchPage<TwitchScheduleSegment>> schedule(
    String broadcasterId, {
    String? cursor,
  });
  Future<void> follow(String broadcasterId);
  Future<void> unfollow(String broadcasterId);
}

/// Production implementation delegating strictly to [TwitchClient].
final class ClientTwitchChannelDataSource implements TwitchChannelDataSource {
  const ClientTwitchChannelDataSource(this.client);

  final TwitchClient client;

  @override
  bool get hasFollowScope =>
      client.authenticated && client.auth.scopes.contains('user:read:follows');

  @override
  Future<TwitchChannelPageData> loadChannelPage(String login) =>
      client.channelPage(login: login, includeFollow: hasFollowScope);

  @override
  Future<TwitchPage<TwitchVod>> videos(String userId, {String? cursor}) =>
      client.videos(userId: userId, cursor: cursor);

  @override
  Future<TwitchPage<TwitchClip>> clips(
    String broadcasterId, {
    String? cursor,
  }) => client.clips(broadcasterId: broadcasterId, cursor: cursor);

  @override
  Future<TwitchPage<TwitchScheduleSegment>> schedule(
    String broadcasterId, {
    String? cursor,
  }) => client.schedule(broadcasterId, cursor: cursor);

  @override
  Future<void> follow(String broadcasterId) => client.follow(broadcasterId);

  @override
  Future<void> unfollow(String broadcasterId) => client.unfollow(broadcasterId);
}

enum TwitchChannelTab {
  home('Home'),
  about('About'),
  clips('Clips'),
  videos('Videos'),
  schedule('Schedule');

  const TwitchChannelTab(this.label);

  final String label;
}

typedef TwitchChannelPlayLive =
    Future<void> Function(
      BuildContext context,
      String login,
      TwitchStream? stream,
    );

class TwitchChannelPage extends StatefulWidget {
  const TwitchChannelPage({
    super.key,
    required this.login,
    required this.dataSource,
    required this.onPlayLive,
    this.sessionListenable,
    this.isSessionActive,
    this.onOpenSettings,
    this.onPlayVod,
    this.onPlayClip,
    this.tryPlayVod,
    this.tryPlayClip,
    this.onOpenExternal,
    this.gate,
    this.launchGate,
  });

  final String login;
  final TwitchChannelDataSource dataSource;
  final TwitchChannelPlayLive onPlayLive;

  /// Optional session listenable + check so logging out shows the session-ended
  /// notice immediately.
  final Listenable? sessionListenable;
  final bool Function()? isSessionActive;

  /// Optional shortcut to Twitch settings (e.g. to re-sign-in when follow scope
  /// is missing).
  final VoidCallback? onOpenSettings;

  /// Optional override for VOD playback (default: official VOD embed player).
  final Future<void> Function(BuildContext context, TwitchVod vod)? onPlayVod;

  /// Optional override for Clip playback (default: official Clip embed player).
  final Future<void> Function(BuildContext context, TwitchClip clip)?
  onPlayClip;

  /// Plays a video straight from Twitch in Fushi's player, or says why the
  /// official embed should open instead.
  final Future<TwitchRecordingOutcome> Function(
    BuildContext context,
    TwitchVod vod,
  )?
  tryPlayVod;

  /// The same for a clip.
  final Future<TwitchRecordingOutcome> Function(
    BuildContext context,
    TwitchClip clip,
  )?
  tryPlayClip;

  /// Optional override for external Twitch HTTPS links (used in tests).
  final Future<bool> Function(Uri uri)? onOpenExternal;

  /// Optional override for [isTwitchSourcesAvailable] (used in tests).
  final bool Function()? gate;

  /// Optional override for [twitchLaunchGate] (used in tests).
  final TwitchLaunchGate? launchGate;

  @override
  State<TwitchChannelPage> createState() => _TwitchChannelPageState();
}

class _TwitchChannelPageState extends State<TwitchChannelPage> {
  TwitchChannelPageData? _data;
  String? _loadError;
  bool _loading = true;
  TwitchChannelTab _tab = TwitchChannelTab.home;

  bool? _followingOverride;
  bool _followBusy = false;
  String? _actionNotice;
  bool _actionNeedsReSignIn = false;
  bool _actionOfferTwitchLink = false;

  // Paged Clips tab state.
  final List<TwitchClip> _pagedClips = <TwitchClip>[];
  String? _clipsCursor;
  bool _clipsLoaded = false;
  bool _clipsLoading = false;
  String? _clipsError;

  // Paged Videos tab state.
  final List<TwitchVod> _pagedVods = <TwitchVod>[];
  String? _vodsCursor;
  bool _vodsLoaded = false;
  bool _vodsLoading = false;
  String? _vodsError;

  /// Whether a launch this page asked for is still asking Twitch: its other
  /// tiles wait for it.
  bool _asking = false;

  TwitchLaunchGate get _launchGate => widget.launchGate ?? twitchLaunchGate;

  /// The route this page is, read where the framework reports it.
  ModalRoute<Object?>? _route;

  /// Whether the page is still there to open something over. A popped route
  /// stays mounted while it animates away.
  bool get _onScreen => mounted && (_route?.isActive ?? true);

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _route = ModalRoute.of(context);
  }

  @override
  void initState() {
    super.initState();
    unawaited(_loadPage());
  }

  Future<void> _loadPage() async {
    setState(() {
      _loading = true;
      _loadError = null;
    });
    try {
      final TwitchChannelPageData data = await widget.dataSource
          .loadChannelPage(widget.login);
      if (!mounted) return;
      setState(() {
        _data = data;
        _followingOverride = data.following?.following;
        _loading = false;
      });
    } on Object catch (e) {
      if (!mounted) return;
      setState(() {
        _loadError = describeTwitchError(e);
        _loading = false;
      });
    }
  }

  Future<void> _loadMoreClips() async {
    final TwitchChannelPageData? data = _data;
    if (data == null || _clipsLoading) return;
    setState(() {
      _clipsLoading = true;
      _clipsError = null;
    });
    try {
      final TwitchPage<TwitchClip> page = await widget.dataSource.clips(
        data.user.id,
        cursor: _clipsCursor,
      );
      if (!mounted) return;
      setState(() {
        _pagedClips.addAll(page.items);
        _clipsCursor = page.cursor == _clipsCursor || page.cursor == ''
            ? null
            : page.cursor;
        _clipsLoaded = true;
      });
    } on Object catch (e) {
      if (!mounted) return;
      setState(() => _clipsError = describeTwitchError(e));
    } finally {
      if (mounted) setState(() => _clipsLoading = false);
    }
  }

  Future<void> _loadMoreVods() async {
    final TwitchChannelPageData? data = _data;
    if (data == null || _vodsLoading) return;
    setState(() {
      _vodsLoading = true;
      _vodsError = null;
    });
    try {
      final TwitchPage<TwitchVod> page = await widget.dataSource.videos(
        data.user.id,
        cursor: _vodsCursor,
      );
      if (!mounted) return;
      setState(() {
        _pagedVods.addAll(page.items);
        _vodsCursor = page.cursor == _vodsCursor || page.cursor == ''
            ? null
            : page.cursor;
        _vodsLoaded = true;
      });
    } on Object catch (e) {
      if (!mounted) return;
      setState(() => _vodsError = describeTwitchError(e));
    } finally {
      if (mounted) setState(() => _vodsLoading = false);
    }
  }

  void _selectTab(TwitchChannelTab next) {
    setState(() => _tab = next);
    if (next == TwitchChannelTab.clips && !_clipsLoaded) {
      unawaited(_loadMoreClips());
    } else if (next == TwitchChannelTab.videos && !_vodsLoaded) {
      unawaited(_loadMoreVods());
    }
  }

  Future<void> _openExternalUrl(String rawUrl) async {
    final Uri? uri = Uri.tryParse(rawUrl);
    if (uri == null ||
        uri.scheme != 'https' ||
        uri.userInfo.isNotEmpty ||
        !(uri.host == 'twitch.tv' || uri.host.endsWith('.twitch.tv'))) {
      return;
    }
    final Future<bool> Function(Uri)? override = widget.onOpenExternal;
    if (override != null) {
      await override(uri);
      return;
    }
    await launchUrl(uri, mode: LaunchMode.externalApplication);
  }

  Future<void> _toggleFollow() async {
    final TwitchChannelPageData? data = _data;
    if (data == null || _followBusy) return;
    if (!widget.dataSource.hasFollowScope || data.followScopeMissing) {
      setState(() {
        _actionNotice =
            'Sign in again in Twitch settings to grant follow access.';
        _actionNeedsReSignIn = true;
        _actionOfferTwitchLink = false;
      });
      return;
    }
    final bool currentlyFollowing = _followingOverride ?? false;
    setState(() {
      _followBusy = true;
      _actionNotice = null;
      _actionNeedsReSignIn = false;
      _actionOfferTwitchLink = false;
    });
    try {
      if (currentlyFollowing) {
        await widget.dataSource.unfollow(data.user.id);
      } else {
        await widget.dataSource.follow(data.user.id);
      }
      if (!mounted) return;
      setState(() => _followingOverride = !currentlyFollowing);
    } on TwitchException catch (e) {
      if (!mounted) return;
      if (e.code == 'unsupported_by_helix_api') {
        setState(() {
          _actionNotice =
              'Twitch requires following or unfollowing directly on twitch.tv.';
          _actionOfferTwitchLink = true;
        });
      } else if (e.code == 'unauthorized' || e.code == 'forbidden') {
        setState(() {
          _actionNotice =
              'Sign in again in Twitch settings to update follow status.';
          _actionNeedsReSignIn = true;
        });
      } else {
        setState(() => _actionNotice = describeTwitchError(e));
      }
    } on Object catch (e) {
      if (!mounted) return;
      setState(() => _actionNotice = describeTwitchError(e));
    } finally {
      if (mounted) setState(() => _followBusy = false);
    }
  }

  String _channelLogin(TwitchChannelPageData data) =>
      data.user.login.isNotEmpty ? data.user.login : widget.login;

  void _openLive(String login, TwitchStream stream) {
    if (_asking) return;
    _asking = true;
    unawaited(
      widget
          .onPlayLive(context, login, stream)
          .whenComplete(() => _asking = false),
    );
  }

  Future<void> _openVod(TwitchVod vod) async {
    final Future<void> Function(BuildContext, TwitchVod)? override =
        widget.onPlayVod;
    if (override != null) {
      await override(context, vod);
      return;
    }
    final Future<TwitchRecordingOutcome> Function(BuildContext, TwitchVod)?
    direct = widget.tryPlayVod;
    await _openRecording(
      launchKey: twitchVodLaunchKey(vod.id),
      direct: direct == null ? null : () => direct(context, vod),
      embedUri: twitchOfficialVodEmbedUri(vod.id),
      externalUrl: vod.url,
      channel: vod.userLogin.isNotEmpty ? vod.userLogin : widget.login,
      title: vod.title.isNotEmpty ? vod.title : widget.login,
    );
  }

  Future<void> _openClip(TwitchClip clip) async {
    final Future<void> Function(BuildContext, TwitchClip)? override =
        widget.onPlayClip;
    if (override != null) {
      await override(context, clip);
      return;
    }
    final Future<TwitchRecordingOutcome> Function(BuildContext, TwitchClip)?
    direct = widget.tryPlayClip;
    await _openRecording(
      launchKey: twitchClipLaunchKey(clip.id),
      direct: direct == null ? null : () => direct(context, clip),
      embedUri: twitchOfficialClipEmbedUri(clip.id),
      externalUrl: clip.url,
      channel: widget.login,
      title: clip.title.isNotEmpty ? clip.title : widget.login,
    );
  }

  /// Opens a video or clip: in Fushi's player when [direct] can, else in the
  /// official embed, which says why and offers Retry. While this page's own
  /// launch is asking Twitch, its other taps do nothing.
  Future<void> _openRecording({
    required String launchKey,
    required Future<TwitchRecordingOutcome> Function()? direct,
    required Uri? embedUri,
    required String externalUrl,
    required String channel,
    required String title,
  }) async {
    if (_asking) return;
    bool retry = true;
    while (retry && _onScreen) {
      retry = false;
      TwitchOfficialEmbedPlaybackPlan plan =
          const TwitchOfficialEmbedPlaybackPlan();
      if (direct != null) {
        final TwitchRecordingOutcome? outcome;
        _asking = true;
        try {
          outcome = await _launchGate.run(
            launchKey,
            direct,
            wanted: () => _onScreen,
          );
        } finally {
          _asking = false;
        }
        if (!mounted || !_onScreen || outcome is! TwitchRecordingEmbed) return;
        plan = outcome.plan;
      }
      if (embedUri == null) {
        await _openExternalUrl(externalUrl);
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
            gate: widget.gate,
            channel: channel,
            title: title,
            embedUriOverride: embedUri,
            externalUriOverride: Uri.tryParse(externalUrl),
            onOpenExternal: widget.onOpenExternal,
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

  @override
  Widget build(BuildContext context) {
    final bool available = widget.gate?.call() ?? isTwitchSourcesAvailable;
    if (!available) return const SizedBox.shrink();
    return TwitchThemeScope(
      child: Builder(
        builder: (BuildContext context) {
          final Listenable? listenable = widget.sessionListenable;
          if (listenable != null) {
            return ListenableBuilder(
              listenable: listenable,
              builder: (BuildContext context, Widget? _) => _buildBody(context),
            );
          }
          return _buildBody(context);
        },
      ),
    );
  }

  Widget _buildBody(BuildContext context) {
    final TwitchPalette palette = TwitchPalette.of(context);
    if (widget.isSessionActive != null && !widget.isSessionActive!()) {
      return Scaffold(
        backgroundColor: palette.background,
        body: SafeArea(
          child: Center(
            child: Padding(
              padding: const EdgeInsets.all(24),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: <Widget>[
                  const Text('Session ended. Return to Twitch to sign in.'),
                  const SizedBox(height: 12),
                  FushiOutlinedButton(
                    onPressed: () => Navigator.of(context).maybePop(),
                    child: const Text('Back'),
                  ),
                ],
              ),
            ),
          ),
        ),
      );
    }

    if (_loading && _data == null) {
      return Scaffold(
        backgroundColor: palette.background,
        body: Center(child: adaptiveIndicator(context: context)),
      );
    }

    final TwitchChannelPageData? data = _data;
    if (data == null) {
      return Scaffold(
        backgroundColor: palette.background,
        body: SafeArea(
          child: Center(
            child: Padding(
              padding: const EdgeInsets.all(24),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: <Widget>[
                  Text(
                    _loadError ?? TwitchText.errorFor(TwitchText.unexpected),
                  ),
                  const SizedBox(height: 12),
                  FushiFilledButton(
                    onPressed: _loadPage,
                    child: const Text('Retry'),
                  ),
                ],
              ),
            ),
          ),
        ),
      );
    }

    final double topInset =
        MediaQuery.paddingOf(context).top +
        FushiFloatingChromeInset.of(context);
    final double bottomInset = MediaQuery.paddingOf(context).bottom;

    return Scaffold(
      backgroundColor: palette.background,
      body: FushiEntranceScope(
        child: CustomScrollView(
          key: const ValueKey<String>('twitch-channel-scroll'),
          slivers: <Widget>[
            SliverToBoxAdapter(
              child: _ChannelHeader(
                data: data,
                topInset: topInset,
                following: _followingOverride ?? false,
                followBusy: _followBusy,
                actionNotice: _actionNotice,
                actionNeedsReSignIn: _actionNeedsReSignIn,
                actionOfferTwitchLink: _actionOfferTwitchLink,
                onBack: () => Navigator.of(context).maybePop(),
                onFollow: _toggleFollow,
                onSubscribe: () => _openExternalUrl(
                  'https://www.twitch.tv/${_channelLogin(data)}',
                ),
                onOpenSettings: widget.onOpenSettings,
                onDismissNotice: () => setState(() => _actionNotice = null),
              ),
            ),
            SliverPersistentHeader(
              pinned: true,
              delegate: _PinnedChannelTabBarDelegate(
                topSafePadding: MediaQuery.paddingOf(context).top,
                selected: _tab,
                onSelect: _selectTab,
                palette: palette,
              ),
            ),
            ..._buildTabSlivers(context, data, palette),
            SliverToBoxAdapter(child: SizedBox(height: bottomInset + 32)),
          ],
        ),
      ),
    );
  }

  List<Widget> _buildTabSlivers(
    BuildContext context,
    TwitchChannelPageData data,
    TwitchPalette palette,
  ) => switch (_tab) {
    TwitchChannelTab.home => _buildHomeSlivers(context, data, palette),
    TwitchChannelTab.about => _buildAboutSlivers(context, data, palette),
    TwitchChannelTab.clips => _buildClipsSlivers(context, palette),
    TwitchChannelTab.videos => _buildVideosSlivers(context, palette),
    TwitchChannelTab.schedule => _buildScheduleSlivers(context, data, palette),
  };

  List<Widget> _buildHomeSlivers(
    BuildContext context,
    TwitchChannelPageData data,
    TwitchPalette palette,
  ) {
    final ThemeData theme = Theme.of(context);
    final TwitchStream? stream = data.stream;
    final String displayName = data.user.displayName.isNotEmpty
        ? data.user.displayName
        : widget.login;

    return <Widget>[
      // Big 16:9 Live Preview or Offline card
      SliverToBoxAdapter(
        child: FushiStaggeredEntrance(
          index: 0,
          child: Padding(
            padding: const EdgeInsets.fromLTRB(16, 14, 16, 12),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                if (stream != null)
                  _LivePreviewCard(
                    stream: stream,
                    onPlay: () => _openLive(_channelLogin(data), stream),
                    busy: _TileBusy(
                      gate: _launchGate,
                      target: twitchLiveLaunchKey(_channelLogin(data)),
                    ),
                  )
                else
                  _OfflinePreviewCard(
                    user: data.user,
                    channel: data.channel,
                    palette: palette,
                  ),
                const SizedBox(height: 10),
                Text(
                  stream != null ? 'Live' : 'Offline',
                  style: theme.textTheme.labelLarge?.copyWith(
                    color: stream != null
                        ? palette.accentText
                        : palette.textSecondary,
                    fontWeight: FontWeight.w700,
                  ),
                ),
                if ((stream?.title ?? data.channel.title)
                    .isNotEmpty) ...<Widget>[
                  const SizedBox(height: 2),
                  Text(
                    stream?.title ?? data.channel.title,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.titleMedium?.copyWith(
                      fontWeight: FontWeight.w700,
                      color: palette.textPrimary,
                    ),
                  ),
                ],
                if ((stream?.gameName ?? data.channel.gameName)
                    .isNotEmpty) ...<Widget>[
                  const SizedBox(height: 2),
                  Text(
                    stream?.gameName ?? data.channel.gameName,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.bodyMedium?.copyWith(
                      color: palette.textSecondary,
                    ),
                  ),
                ],
              ],
            ),
          ),
        ),
      ),

      // Recent Videos horizontal carousel
      if (data.recentVideos.isNotEmpty)
        SliverToBoxAdapter(
          child: FushiStaggeredEntrance(
            index: 1,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 8, 16, 8),
                  child: Row(
                    children: <Widget>[
                      Expanded(
                        child: Text(
                          'Recent Broadcasts',
                          style: theme.textTheme.titleMedium?.copyWith(
                            fontWeight: FontWeight.w700,
                            color: palette.textPrimary,
                          ),
                        ),
                      ),
                      FushiTextButton(
                        onPressed: () => _selectTab(TwitchChannelTab.videos),
                        child: const Text('Show All'),
                      ),
                    ],
                  ),
                ),
                SizedBox(
                  height: 162,
                  child: ListView.separated(
                    scrollDirection: Axis.horizontal,
                    padding: const EdgeInsets.symmetric(horizontal: 16),
                    itemCount: data.recentVideos.length,
                    separatorBuilder: (BuildContext _, int __) =>
                        const SizedBox(width: 10),
                    itemBuilder: (BuildContext context, int i) => _HomeVodTile(
                      vod: data.recentVideos[i],
                      palette: palette,
                      onTap: () => unawaited(_openVod(data.recentVideos[i])),
                      busy: _TileBusy(
                        gate: _launchGate,
                        target: twitchVodLaunchKey(data.recentVideos[i].id),
                      ),
                    ),
                  ),
                ),
                const SizedBox(height: 16),
              ],
            ),
          ),
        ),

      // Featured Clips horizontal carousel with "Show All" lead tile
      if (data.featuredClips.isNotEmpty)
        SliverToBoxAdapter(
          child: FushiStaggeredEntrance(
            index: 2,
            child: Padding(
              padding: const EdgeInsets.only(bottom: 20),
              child: SizedBox(
                height: 214,
                child: ListView.separated(
                  scrollDirection: Axis.horizontal,
                  padding: const EdgeInsets.symmetric(horizontal: 16),
                  itemCount: data.featuredClips.length + 1,
                  separatorBuilder: (BuildContext _, int __) =>
                      const SizedBox(width: 10),
                  itemBuilder: (BuildContext context, int i) {
                    if (i == 0) {
                      return _FeaturedClipsLeadTile(
                        onShowAll: () => _selectTab(TwitchChannelTab.clips),
                      );
                    }
                    final TwitchClip clip = data.featuredClips[i - 1];
                    return _FeaturedClipTile(
                      clip: clip,
                      palette: palette,
                      onTap: () => unawaited(_openClip(clip)),
                      busy: _TileBusy(
                        gate: _launchGate,
                        target: twitchClipLaunchKey(clip.id),
                      ),
                    );
                  },
                ),
              ),
            ),
          ),
        ),

      // "<Channel>'s streams by category" grid
      if (data.categories.isNotEmpty) ...<Widget>[
        SliverToBoxAdapter(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(16, 4, 16, 12),
            child: Text(
              "$displayName's streams by category",
              style: theme.textTheme.titleMedium?.copyWith(
                fontWeight: FontWeight.w700,
                color: palette.textPrimary,
              ),
            ),
          ),
        ),
        SliverPadding(
          padding: const EdgeInsets.symmetric(horizontal: 16),
          sliver: SliverLayoutBuilder(
            builder: (BuildContext context, SliverConstraints constraints) {
              final int columns = constraints.crossAxisExtent >= 720 ? 5 : 3;
              return SliverGrid.builder(
                itemCount: data.categories.length,
                gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
                  crossAxisCount: columns,
                  crossAxisSpacing: 10,
                  mainAxisSpacing: 14,
                  childAspectRatio: 0.62,
                ),
                itemBuilder: (BuildContext context, int i) =>
                    _CategoryBoxArtTile(
                      category: data.categories[i],
                      palette: palette,
                    ),
              );
            },
          ),
        ),
      ],
    ];
  }

  List<Widget> _buildAboutSlivers(
    BuildContext context,
    TwitchChannelPageData data,
    TwitchPalette palette,
  ) {
    final ThemeData theme = Theme.of(context);
    final String broadcasterLabel = switch (data.user.broadcasterType) {
      'partner' => 'Twitch Partner',
      'affiliate' => 'Twitch Affiliate',
      _ => '',
    };
    final String language = data.channel.language.isEmpty
        ? ''
        : twitchLanguageName(data.channel.language);
    final DateTime? created = data.user.createdAt;
    return <Widget>[
      SliverPadding(
        padding: const EdgeInsets.all(16),
        sliver: SliverToBoxAdapter(
          child: FushiCard(
            padding: const EdgeInsets.all(16),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Text(
                  'About ${data.user.displayName.isNotEmpty ? data.user.displayName : widget.login}',
                  style: theme.textTheme.titleMedium?.copyWith(
                    fontWeight: FontWeight.w700,
                    color: palette.textPrimary,
                  ),
                ),
                if (data.user.description.isNotEmpty) ...<Widget>[
                  const SizedBox(height: 10),
                  Text(
                    data.user.description,
                    style: theme.textTheme.bodyMedium?.copyWith(
                      color: palette.textPrimary,
                    ),
                  ),
                ],
                const SizedBox(height: 14),
                if (data.followerCount != null)
                  _AboutMetaRow(
                    icon: FushiIcons.group,
                    label:
                        '${twitchFormatCompactCount(context, data.followerCount!)} followers',
                    palette: palette,
                  ),
                if (broadcasterLabel.isNotEmpty)
                  _AboutMetaRow(
                    icon: FushiIcons.verified,
                    label: broadcasterLabel,
                    palette: palette,
                    accentIcon: true,
                  ),
                if (language.isNotEmpty)
                  _AboutMetaRow(
                    icon: FushiIcons.info,
                    label: 'Broadcast language: $language',
                    palette: palette,
                  ),
                if (created != null)
                  _AboutMetaRow(
                    icon: FushiIcons.calendar,
                    label: 'Joined ${created.year}',
                    palette: palette,
                  ),
                if (data.channel.tags.isNotEmpty) ...<Widget>[
                  const SizedBox(height: 10),
                  Wrap(
                    spacing: 6,
                    runSpacing: 6,
                    children: <Widget>[
                      for (final String tag in data.channel.tags)
                        DecoratedBox(
                          decoration: BoxDecoration(
                            color: palette.surfaceButton,
                            borderRadius: const BorderRadius.all(
                              Radius.circular(20),
                            ),
                          ),
                          child: Padding(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 10,
                              vertical: 4,
                            ),
                            child: Text(
                              tag,
                              style: theme.textTheme.labelSmall?.copyWith(
                                color: palette.textPrimary,
                                fontWeight: FontWeight.w700,
                              ),
                            ),
                          ),
                        ),
                    ],
                  ),
                ],
              ],
            ),
          ),
        ),
      ),
    ];
  }

  List<Widget> _buildClipsSlivers(BuildContext context, TwitchPalette palette) {
    if (_clipsLoading && _pagedClips.isEmpty) {
      return <Widget>[
        SliverFillRemaining(
          hasScrollBody: false,
          child: Center(child: adaptiveIndicator(context: context)),
        ),
      ];
    }
    if (_clipsError != null && _pagedClips.isEmpty) {
      return <Widget>[
        SliverFillRemaining(
          hasScrollBody: false,
          child: Center(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: <Widget>[
                Text(_clipsError!),
                const SizedBox(height: 8),
                FushiTextButton(
                  onPressed: _loadMoreClips,
                  child: const Text('Retry'),
                ),
              ],
            ),
          ),
        ),
      ];
    }
    if (_pagedClips.isEmpty) {
      return const <Widget>[
        SliverFillRemaining(
          hasScrollBody: false,
          child: Center(child: Text('No clips yet.')),
        ),
      ];
    }
    return <Widget>[
      SliverPadding(
        padding: const EdgeInsets.all(16),
        sliver: SliverList.builder(
          itemCount: _pagedClips.length + 1,
          itemBuilder: (BuildContext context, int i) {
            if (i == _pagedClips.length) {
              return _PagingFooter(
                loading: _clipsLoading,
                error: _clipsError,
                hasMore: _clipsCursor != null,
                onMore: _loadMoreClips,
              );
            }
            final TwitchClip clip = _pagedClips[i];
            return FushiStaggeredEntrance(
              index: i,
              child: _MediaListRow(
                title: clip.title,
                subtitle: clip.creatorName.isEmpty
                    ? '${twitchFormatCompactCount(context, clip.viewCount)} views'
                    : 'Clipped by ${clip.creatorName} · ${twitchFormatCompactCount(context, clip.viewCount)} views',
                duration: twitchFormatDuration(clip.duration),
                featured: clip.isFeatured,
                thumbnail: (_, _) => clip.thumbnailUrl,
                palette: palette,
                onTap: () => unawaited(_openClip(clip)),
                busy: _TileBusy(
                  gate: _launchGate,
                  target: twitchClipLaunchKey(clip.id),
                ),
              ),
            );
          },
        ),
      ),
    ];
  }

  List<Widget> _buildVideosSlivers(
    BuildContext context,
    TwitchPalette palette,
  ) {
    if (_vodsLoading && _pagedVods.isEmpty) {
      return <Widget>[
        SliverFillRemaining(
          hasScrollBody: false,
          child: Center(child: adaptiveIndicator(context: context)),
        ),
      ];
    }
    if (_vodsError != null && _pagedVods.isEmpty) {
      return <Widget>[
        SliverFillRemaining(
          hasScrollBody: false,
          child: Center(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: <Widget>[
                Text(_vodsError!),
                const SizedBox(height: 8),
                FushiTextButton(
                  onPressed: _loadMoreVods,
                  child: const Text('Retry'),
                ),
              ],
            ),
          ),
        ),
      ];
    }
    if (_pagedVods.isEmpty) {
      return const <Widget>[
        SliverFillRemaining(
          hasScrollBody: false,
          child: Center(child: Text('No recent videos.')),
        ),
      ];
    }
    return <Widget>[
      SliverPadding(
        padding: const EdgeInsets.all(16),
        sliver: SliverList.builder(
          itemCount: _pagedVods.length + 1,
          itemBuilder: (BuildContext context, int i) {
            if (i == _pagedVods.length) {
              return _PagingFooter(
                loading: _vodsLoading,
                error: _vodsError,
                hasMore: _vodsCursor != null,
                onMore: _loadMoreVods,
              );
            }
            final TwitchVod vod = _pagedVods[i];
            return FushiStaggeredEntrance(
              index: i,
              child: _MediaListRow(
                title: vod.title,
                subtitle:
                    '${twitchFormatCompactCount(context, vod.viewCount)} views',
                duration: twitchFormatDuration(vod.duration),
                thumbnail: vod.thumbnail,
                palette: palette,
                onTap: () => unawaited(_openVod(vod)),
                busy: _TileBusy(
                  gate: _launchGate,
                  target: twitchVodLaunchKey(vod.id),
                ),
              ),
            );
          },
        ),
      ),
    ];
  }

  List<Widget> _buildScheduleSlivers(
    BuildContext context,
    TwitchChannelPageData data,
    TwitchPalette palette,
  ) {
    final ThemeData theme = Theme.of(context);
    if (data.schedule.isEmpty) {
      return const <Widget>[
        SliverFillRemaining(
          hasScrollBody: false,
          child: Center(child: Text('No upcoming streams scheduled.')),
        ),
      ];
    }
    return <Widget>[
      SliverPadding(
        padding: const EdgeInsets.all(16),
        sliver: SliverList.builder(
          itemCount: data.schedule.length,
          itemBuilder: (BuildContext context, int i) {
            final TwitchScheduleSegment seg = data.schedule[i];
            final String timeRange = _formatScheduleWindow(
              seg.startTime,
              seg.endTime,
            );
            return FushiStaggeredEntrance(
              index: i,
              child: Padding(
                padding: const EdgeInsets.only(bottom: 10),
                child: FushiCard(
                  padding: const EdgeInsets.all(14),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: <Widget>[
                      Wrap(
                        spacing: 8,
                        runSpacing: 4,
                        crossAxisAlignment: WrapCrossAlignment.center,
                        children: <Widget>[
                          FushiIcon(
                            FushiIcons.schedule,
                            size: 16,
                            color: palette.accentText,
                          ),
                          Text(
                            timeRange,
                            style: theme.textTheme.labelMedium?.copyWith(
                              color: palette.accentText,
                              fontWeight: FontWeight.w700,
                            ),
                          ),
                          if (seg.isRecurring)
                            DecoratedBox(
                              decoration: BoxDecoration(
                                color: palette.surfaceButton,
                                borderRadius: const BorderRadius.all(
                                  Radius.circular(12),
                                ),
                              ),
                              child: Padding(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 8,
                                  vertical: 2,
                                ),
                                child: Text(
                                  'Recurring',
                                  style: theme.textTheme.labelSmall?.copyWith(
                                    color: palette.textSecondary,
                                  ),
                                ),
                              ),
                            ),
                          if (seg.canceledUntil != null)
                            const TwitchLiveBadge(label: 'CANCELED'),
                        ],
                      ),
                      const SizedBox(height: 6),
                      Text(
                        seg.title.isNotEmpty ? seg.title : 'Scheduled stream',
                        style: theme.textTheme.titleSmall?.copyWith(
                          fontWeight: FontWeight.w700,
                          color: palette.textPrimary,
                        ),
                      ),
                      if (seg.categoryName.isNotEmpty) ...<Widget>[
                        const SizedBox(height: 2),
                        Text(
                          seg.categoryName,
                          style: theme.textTheme.bodySmall?.copyWith(
                            color: palette.textSecondary,
                          ),
                        ),
                      ],
                    ],
                  ),
                ),
              ),
            );
          },
        ),
      ),
    ];
  }
}

String _formatScheduleWindow(DateTime? start, DateTime? end) {
  if (start == null) return 'Scheduled';
  final DateTime localStart = start.toLocal();
  String two(int n) => n.toString().padLeft(2, '0');
  final String date =
      '${localStart.year}-${two(localStart.month)}-${two(localStart.day)}';
  final String from = '${two(localStart.hour)}:${two(localStart.minute)}';
  if (end == null) return '$date · $from';
  final DateTime localEnd = end.toLocal();
  final String to = '${two(localEnd.hour)}:${two(localEnd.minute)}';
  return '$date · $from–$to';
}

class _ChannelHeader extends StatelessWidget {
  const _ChannelHeader({
    required this.data,
    required this.topInset,
    required this.following,
    required this.followBusy,
    required this.actionNotice,
    required this.actionNeedsReSignIn,
    required this.actionOfferTwitchLink,
    required this.onBack,
    required this.onFollow,
    required this.onSubscribe,
    required this.onOpenSettings,
    required this.onDismissNotice,
  });

  final TwitchChannelPageData data;
  final double topInset;
  final bool following;
  final bool followBusy;
  final String? actionNotice;
  final bool actionNeedsReSignIn;
  final bool actionOfferTwitchLink;
  final VoidCallback onBack;
  final VoidCallback onFollow;
  final VoidCallback onSubscribe;
  final VoidCallback? onOpenSettings;
  final VoidCallback onDismissNotice;

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final TwitchPalette palette = TwitchPalette.of(context);
    final TwitchUser user = data.user;
    final TwitchStream? stream = data.stream;
    final String displayName = user.displayName.isNotEmpty
        ? user.displayName
        : user.login;
    const double bannerBodyHeight = 112;
    const double avatarSize = 76;
    const double avatarOverlap = 26;
    final double bannerHeight = topInset + bannerBodyHeight;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        // Banner + overlapping avatar row
        SizedBox(
          height: bannerHeight + (avatarSize - avatarOverlap),
          child: Stack(
            clipBehavior: Clip.none,
            children: <Widget>[
              // Banner backdrop
              Positioned(
                top: 0,
                left: 0,
                right: 0,
                height: bannerHeight,
                child: Stack(
                  fit: StackFit.expand,
                  children: <Widget>[
                    if (user.offlineImageUrl.isNotEmpty)
                      TwitchThumbnail(source: (_, _) => user.offlineImageUrl)
                    else
                      DecoratedBox(
                        decoration: BoxDecoration(
                          gradient: LinearGradient(
                            begin: Alignment.topLeft,
                            end: Alignment.bottomRight,
                            colors: <Color>[
                              const Color(0xFF3A1C6E),
                              palette.surface,
                            ],
                          ),
                        ),
                      ),
                    DecoratedBox(
                      decoration: BoxDecoration(
                        gradient: LinearGradient(
                          begin: Alignment.topCenter,
                          end: Alignment.bottomCenter,
                          colors: <Color>[
                            const Color(0x880E0E10),
                            Colors.transparent,
                            palette.background.withValues(alpha: 0.72),
                          ],
                          stops: const <double>[0, 0.45, 1],
                        ),
                      ),
                    ),
                    Positioned(
                      top: topInset + 4,
                      left: 8,
                      child: DecoratedBox(
                        decoration: const BoxDecoration(
                          color: Color(0x990E0E10),
                          shape: BoxShape.circle,
                        ),
                        child: FushiIconButtonControl(
                          tooltip: 'Back',
                          onPressed: onBack,
                          icon: const FushiIcon(
                            FushiIcons.chevronLeft,
                            color: Colors.white,
                          ),
                        ),
                      ),
                    ),
                    Positioned(
                      top: topInset + 4,
                      right: 8,
                      child: DecoratedBox(
                        decoration: const BoxDecoration(
                          color: Color(0x990E0E10),
                          shape: BoxShape.circle,
                        ),
                        child: FushiIconButtonControl(
                          tooltip: TwitchText.embedOpenExternal,
                          onPressed: onSubscribe,
                          icon: const FushiIcon(
                            FushiIcons.openInNew,
                            color: Colors.white,
                          ),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
              // Overlapping circular avatar + name + status
              Positioned(
                top: bannerHeight - avatarOverlap,
                left: 16,
                right: 16,
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.end,
                  children: <Widget>[
                    DecoratedBox(
                      decoration: BoxDecoration(
                        shape: BoxShape.circle,
                        color: palette.background,
                        border: Border.all(
                          color: stream != null
                              ? palette.accent
                              : palette.background,
                          width: 3,
                        ),
                      ),
                      child: Padding(
                        padding: const EdgeInsets.all(2),
                        child: ClipOval(
                          child: SizedBox.square(
                            dimension: avatarSize - 10,
                            child: TwitchThumbnail(
                              source: (_, _) => user.profileImageUrl,
                              placeholder: ColoredBox(
                                color: palette.surfaceButton,
                                child: Center(
                                  child: Text(
                                    displayName.isEmpty
                                        ? '?'
                                        : displayName.characters.first
                                              .toUpperCase(),
                                    style: theme.textTheme.headlineSmall
                                        ?.copyWith(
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
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      child: Padding(
                        padding: const EdgeInsets.only(bottom: 4),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          mainAxisSize: MainAxisSize.min,
                          children: <Widget>[
                            Row(
                              children: <Widget>[
                                Flexible(
                                  child: Text(
                                    displayName,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: theme.textTheme.headlineSmall
                                        ?.copyWith(
                                          fontWeight: FontWeight.w800,
                                          color: palette.textPrimary,
                                        ),
                                  ),
                                ),
                                if (user.broadcasterType ==
                                    'partner') ...<Widget>[
                                  const SizedBox(width: 6),
                                  const TwitchVerifiedBadge(size: 18),
                                ],
                              ],
                            ),
                            const SizedBox(height: 4),
                            if (stream != null)
                              Row(
                                children: <Widget>[
                                  const TwitchLiveBadge(),
                                  const SizedBox(width: 6),
                                  Expanded(
                                    child: Text(
                                      stream.gameName.isNotEmpty
                                          ? '${stream.gameName} with ${twitchFormatCompactCount(context, stream.viewerCount)} viewers'
                                          : '${twitchFormatCompactCount(context, stream.viewerCount)} viewers',
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: theme.textTheme.bodySmall
                                          ?.copyWith(
                                            color: palette.textPrimary,
                                            fontWeight: FontWeight.w600,
                                          ),
                                    ),
                                  ),
                                ],
                              )
                            else
                              Text(
                                data.channel.gameName.isNotEmpty
                                    ? 'Offline · ${data.channel.gameName}'
                                    : 'Offline',
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: theme.textTheme.bodySmall?.copyWith(
                                  color: palette.textSecondary,
                                  fontWeight: FontWeight.w600,
                                ),
                              ),
                          ],
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),

        Padding(
          padding: const EdgeInsets.fromLTRB(16, 12, 16, 12),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              if (user.description.isNotEmpty) ...<Widget>[
                Text(
                  user.description,
                  maxLines: 3,
                  overflow: TextOverflow.ellipsis,
                  style: theme.textTheme.bodyMedium?.copyWith(
                    color: palette.textSecondary,
                  ),
                ),
                const SizedBox(height: 8),
              ],
              if (data.followerCount != null) ...<Widget>[
                Text.rich(
                  TextSpan(
                    children: <InlineSpan>[
                      TextSpan(
                        text: twitchFormatCompactCount(
                          context,
                          data.followerCount!,
                        ),
                        style: theme.textTheme.bodyMedium?.copyWith(
                          fontWeight: FontWeight.w800,
                          color: palette.textPrimary,
                        ),
                      ),
                      TextSpan(
                        text: ' followers',
                        style: theme.textTheme.bodyMedium?.copyWith(
                          color: palette.textSecondary,
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(height: 12),
              ],
              // Action row matching Twitch: Follow pill + wide purple Subscribe button
              Row(
                children: <Widget>[
                  DecoratedBox(
                    decoration: BoxDecoration(
                      color: following
                          ? palette.accentSubtle
                          : palette.surfaceButton,
                      borderRadius: const BorderRadius.all(Radius.circular(8)),
                      border: following
                          ? Border.all(color: palette.accent, width: 1)
                          : null,
                    ),
                    child: FushiPlainButton(
                      key: const ValueKey<String>(
                        'twitch-channel-follow-button',
                      ),
                      onPressed: followBusy ? null : onFollow,
                      borderRadius: const BorderRadius.all(Radius.circular(8)),
                      child: Padding(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 14,
                          vertical: 10,
                        ),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: <Widget>[
                            FushiIcon(
                              FushiIcons.favorite,
                              size: 18,
                              fill: following ? 1 : 0,
                              color: following
                                  ? palette.accentText
                                  : palette.textPrimary,
                            ),
                            const SizedBox(width: 6),
                            Text(
                              following ? 'Following' : 'Follow',
                              style: theme.textTheme.labelLarge?.copyWith(
                                fontWeight: FontWeight.w700,
                                color: following
                                    ? palette.accentText
                                    : palette.textPrimary,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: DecoratedBox(
                      decoration: BoxDecoration(
                        color: palette.accent,
                        borderRadius: const BorderRadius.all(
                          Radius.circular(8),
                        ),
                      ),
                      child: FushiPlainButton(
                        key: const ValueKey<String>(
                          'twitch-channel-subscribe-button',
                        ),
                        onPressed: onSubscribe,
                        borderRadius: const BorderRadius.all(
                          Radius.circular(8),
                        ),
                        child: Padding(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 16,
                            vertical: 10,
                          ),
                          child: Row(
                            mainAxisAlignment: MainAxisAlignment.center,
                            children: <Widget>[
                              const FushiIcon(
                                FushiIcons.star,
                                size: 18,
                                color: Colors.white,
                              ),
                              const SizedBox(width: 6),
                              Flexible(
                                child: Text(
                                  'Subscribe on Twitch',
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: theme.textTheme.labelLarge?.copyWith(
                                    fontWeight: FontWeight.w700,
                                    color: Colors.white,
                                  ),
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
              if (actionNotice != null) ...<Widget>[
                const SizedBox(height: 10),
                FushiInlineNotice(
                  key: const ValueKey<String>('twitch-channel-action-notice'),
                  severity: actionNeedsReSignIn
                      ? FushiNoticeSeverity.warning
                      : FushiNoticeSeverity.info,
                  message: actionNotice!,
                  actions: <Widget>[
                    if (actionNeedsReSignIn && onOpenSettings != null)
                      FushiTextButton(
                        onPressed: onOpenSettings,
                        child: const Text(TwitchText.feedSettings),
                      ),
                    if (actionOfferTwitchLink)
                      FushiTextButton(
                        onPressed: onSubscribe,
                        child: const Text(TwitchText.feedOpenTwitch),
                      ),
                    FushiTextButton(
                      onPressed: onDismissNotice,
                      child: const Text(TwitchText.dismiss),
                    ),
                  ],
                ),
              ],
            ],
          ),
        ),
      ],
    );
  }
}

class _PinnedChannelTabBarDelegate extends SliverPersistentHeaderDelegate {
  const _PinnedChannelTabBarDelegate({
    required this.topSafePadding,
    required this.selected,
    required this.onSelect,
    required this.palette,
  });

  final double topSafePadding;
  final TwitchChannelTab selected;
  final ValueChanged<TwitchChannelTab> onSelect;
  final TwitchPalette palette;

  static const double _barHeight = 46;

  @override
  double get minExtent => _barHeight + topSafePadding;

  @override
  double get maxExtent => _barHeight + topSafePadding;

  @override
  Widget build(
    BuildContext context,
    double shrinkOffset,
    bool overlapsContent,
  ) {
    final ThemeData theme = Theme.of(context);
    return SizedBox.expand(
      child: ColoredBox(
        key: const ValueKey<String>('twitch-channel-tab-bar'),
        color: palette.background,
        child: Padding(
          padding: EdgeInsets.only(top: topSafePadding),
          child: DecoratedBox(
            decoration: BoxDecoration(
              border: Border(
                bottom: BorderSide(color: palette.border, width: 0.75),
              ),
            ),
            child: Align(
              alignment: Alignment.bottomLeft,
              child: SingleChildScrollView(
                scrollDirection: Axis.horizontal,
                padding: const EdgeInsets.symmetric(horizontal: 14),
                child: Row(
                  children: <Widget>[
                    for (int i = 0; i < TwitchChannelTab.values.length; i++)
                      Padding(
                        padding: EdgeInsets.only(
                          right: i == TwitchChannelTab.values.length - 1
                              ? 0
                              : 18,
                        ),
                        child: Semantics(
                          selected: TwitchChannelTab.values[i] == selected,
                          button: true,
                          child: FushiPlainButton(
                            key: ValueKey<String>(
                              'twitch-channel-tab-${TwitchChannelTab.values[i].name}',
                            ),
                            onPressed: () =>
                                onSelect(TwitchChannelTab.values[i]),
                            borderRadius: BorderRadius.zero,
                            child: DecoratedBox(
                              decoration: BoxDecoration(
                                border: Border(
                                  bottom: BorderSide(
                                    width: 2.5,
                                    color:
                                        TwitchChannelTab.values[i] == selected
                                        ? palette.accentText
                                        : Colors.transparent,
                                  ),
                                ),
                              ),
                              child: Padding(
                                padding: const EdgeInsets.symmetric(
                                  vertical: 11,
                                ),
                                child: Text(
                                  TwitchChannelTab.values[i].label,
                                  style: theme.textTheme.titleSmall?.copyWith(
                                    fontWeight:
                                        TwitchChannelTab.values[i] == selected
                                        ? FontWeight.w700
                                        : FontWeight.w600,
                                    color:
                                        TwitchChannelTab.values[i] == selected
                                        ? palette.accentText
                                        : palette.textSecondary,
                                  ),
                                ),
                              ),
                            ),
                          ),
                        ),
                      ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  @override
  bool shouldRebuild(_PinnedChannelTabBarDelegate oldDelegate) =>
      oldDelegate.selected != selected ||
      oldDelegate.topSafePadding != topSafePadding ||
      oldDelegate.palette != palette;
}

class _LivePreviewCard extends StatelessWidget {
  const _LivePreviewCard({
    required this.stream,
    required this.onPlay,
    required this.busy,
  });

  final TwitchStream stream;
  final VoidCallback onPlay;

  /// Shown over the picture while the launch is being asked.
  final Widget busy;

  @override
  Widget build(BuildContext context) {
    final String viewers = twitchFormatCompactCount(
      context,
      stream.viewerCount,
    );
    return FushiPressScale(
      child: FushiHoverLift(
        builder: (BuildContext context, bool _) => FushiPlainButton(
          key: const ValueKey<String>('twitch-channel-live-preview'),
          onPressed: onPlay,
          borderRadius: const BorderRadius.all(Radius.circular(8)),
          semanticLabel: 'Play live stream, $viewers viewers',
          child: ClipRRect(
            borderRadius: const BorderRadius.all(Radius.circular(8)),
            child: AspectRatio(
              aspectRatio: 16 / 9,
              child: Stack(
                fit: StackFit.expand,
                children: <Widget>[
                  TwitchThumbnail(source: stream.thumbnail),
                  const Positioned(top: 10, left: 10, child: TwitchLiveBadge()),
                  Positioned(
                    left: 10,
                    bottom: 10,
                    child: TwitchOverlayBadge('$viewers Viewers'),
                  ),
                  busy,
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _OfflinePreviewCard extends StatelessWidget {
  const _OfflinePreviewCard({
    required this.user,
    required this.channel,
    required this.palette,
  });

  final TwitchUser user;
  final TwitchChannel channel;
  final TwitchPalette palette;

  @override
  Widget build(BuildContext context) {
    return ClipRRect(
      key: const ValueKey<String>('twitch-channel-offline-preview'),
      borderRadius: const BorderRadius.all(Radius.circular(8)),
      child: AspectRatio(
        aspectRatio: 16 / 9,
        child: Stack(
          fit: StackFit.expand,
          children: <Widget>[
            if (user.offlineImageUrl.isNotEmpty)
              TwitchThumbnail(source: (_, _) => user.offlineImageUrl)
            else
              ColoredBox(
                color: palette.surface,
                child: Center(
                  child: FushiIcon(
                    FushiIcons.tv,
                    size: 42,
                    color: palette.textSecondary,
                  ),
                ),
              ),
            const Positioned(
              left: 10,
              bottom: 10,
              child: TwitchOverlayBadge('Offline'),
            ),
          ],
        ),
      ),
    );
  }
}

class _HomeVodTile extends StatelessWidget {
  const _HomeVodTile({
    required this.vod,
    required this.palette,
    required this.onTap,
    required this.busy,
  });

  final TwitchVod vod;
  final TwitchPalette palette;
  final VoidCallback onTap;
  final Widget busy;

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    return SizedBox(
      width: 184,
      child: FushiPressScale(
        child: FushiPlainButton(
          onPressed: onTap,
          borderRadius: const BorderRadius.all(Radius.circular(6)),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              ClipRRect(
                borderRadius: const BorderRadius.all(Radius.circular(6)),
                child: AspectRatio(
                  aspectRatio: 16 / 9,
                  child: Stack(
                    fit: StackFit.expand,
                    children: <Widget>[
                      TwitchThumbnail(source: vod.thumbnail),
                      Positioned(
                        left: 6,
                        bottom: 6,
                        child: TwitchOverlayBadge(
                          twitchFormatDuration(vod.duration),
                        ),
                      ),
                      busy,
                    ],
                  ),
                ),
              ),
              const SizedBox(height: 6),
              Text(
                vod.title,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: theme.textTheme.bodySmall?.copyWith(
                  fontWeight: FontWeight.w700,
                  color: palette.textPrimary,
                ),
              ),
              Text(
                '${twitchFormatCompactCount(context, vod.viewCount)} views',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: theme.textTheme.labelSmall?.copyWith(
                  color: palette.textSecondary,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _FeaturedClipsLeadTile extends StatelessWidget {
  const _FeaturedClipsLeadTile({required this.onShowAll});

  final VoidCallback onShowAll;

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    return SizedBox(
      width: 136,
      child: FushiPressScale(
        child: FushiPlainButton(
          key: const ValueKey<String>('twitch-featured-clips-show-all'),
          onPressed: onShowAll,
          borderRadius: const BorderRadius.all(Radius.circular(8)),
          child: DecoratedBox(
            decoration: const BoxDecoration(
              color: Color(0xFFE91916),
              borderRadius: BorderRadius.all(Radius.circular(8)),
            ),
            child: Padding(
              padding: const EdgeInsets.all(14),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: <Widget>[
                  Text(
                    'Featured\nClips',
                    style: theme.textTheme.titleMedium?.copyWith(
                      fontWeight: FontWeight.w800,
                      color: const Color(0xFF0E0E10),
                      height: 1.2,
                    ),
                  ),
                  DecoratedBox(
                    decoration: const BoxDecoration(
                      color: Colors.white,
                      borderRadius: BorderRadius.all(Radius.circular(6)),
                    ),
                    child: Padding(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 14,
                        vertical: 8,
                      ),
                      child: Center(
                        child: Text(
                          'Show All',
                          style: theme.textTheme.labelLarge?.copyWith(
                            fontWeight: FontWeight.w800,
                            color: const Color(0xFF0E0E10),
                          ),
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _FeaturedClipTile extends StatelessWidget {
  const _FeaturedClipTile({
    required this.clip,
    required this.palette,
    required this.onTap,
    required this.busy,
  });

  final TwitchClip clip;
  final TwitchPalette palette;
  final VoidCallback onTap;
  final Widget busy;

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    return SizedBox(
      width: 144,
      child: FushiPressScale(
        child: FushiPlainButton(
          onPressed: onTap,
          borderRadius: const BorderRadius.all(Radius.circular(8)),
          child: ClipRRect(
            borderRadius: const BorderRadius.all(Radius.circular(8)),
            child: Stack(
              fit: StackFit.expand,
              children: <Widget>[
                TwitchThumbnail(source: (_, _) => clip.thumbnailUrl),
                const DecoratedBox(
                  decoration: BoxDecoration(
                    gradient: LinearGradient(
                      begin: Alignment.topCenter,
                      end: Alignment.bottomCenter,
                      colors: <Color>[Colors.transparent, Color(0xD90E0E10)],
                      stops: <double>[0.45, 1],
                    ),
                  ),
                ),
                if (clip.isFeatured)
                  Positioned(
                    top: 8,
                    left: 8,
                    child: DecoratedBox(
                      decoration: BoxDecoration(
                        color: palette.accent,
                        borderRadius: const BorderRadius.all(
                          Radius.circular(4),
                        ),
                      ),
                      child: Padding(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 6,
                          vertical: 2,
                        ),
                        child: Text(
                          'Featured',
                          style: theme.textTheme.labelSmall?.copyWith(
                            color: Colors.white,
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                      ),
                    ),
                  ),
                Positioned(
                  left: 8,
                  right: 8,
                  bottom: 8,
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: <Widget>[
                      Text(
                        clip.title,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: theme.textTheme.bodySmall?.copyWith(
                          color: Colors.white,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                      const SizedBox(height: 4),
                      Row(
                        children: <Widget>[
                          const FushiIcon(
                            FushiIcons.visibility,
                            size: 14,
                            color: Colors.white,
                          ),
                          const SizedBox(width: 4),
                          Text(
                            twitchFormatCompactCount(context, clip.viewCount),
                            style: theme.textTheme.labelSmall?.copyWith(
                              color: Colors.white,
                              fontWeight: FontWeight.w700,
                            ),
                          ),
                        ],
                      ),
                    ],
                  ),
                ),
                busy,
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _CategoryBoxArtTile extends StatelessWidget {
  const _CategoryBoxArtTile({required this.category, required this.palette});

  final TwitchCategory category;
  final TwitchPalette palette;

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        Expanded(
          child: ClipRRect(
            borderRadius: const BorderRadius.all(Radius.circular(6)),
            child: SizedBox.expand(
              child: TwitchThumbnail(source: category.boxArt),
            ),
          ),
        ),
        const SizedBox(height: 6),
        Text(
          category.name,
          maxLines: 2,
          overflow: TextOverflow.ellipsis,
          style: theme.textTheme.bodySmall?.copyWith(
            fontWeight: FontWeight.w700,
            color: palette.textPrimary,
          ),
        ),
      ],
    );
  }
}

class _AboutMetaRow extends StatelessWidget {
  const _AboutMetaRow({
    required this.icon,
    required this.label,
    required this.palette,
    this.accentIcon = false,
  });

  final IconData icon;
  final String label;
  final TwitchPalette palette;
  final bool accentIcon;

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: Row(
        children: <Widget>[
          FushiIcon(
            icon,
            size: 18,
            color: accentIcon ? palette.accentText : palette.textSecondary,
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Text(
              label,
              style: theme.textTheme.bodyMedium?.copyWith(
                color: palette.textSecondary,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _MediaListRow extends StatelessWidget {
  const _MediaListRow({
    required this.title,
    required this.subtitle,
    required this.duration,
    required this.thumbnail,
    required this.palette,
    required this.onTap,
    required this.busy,
    this.featured = false,
  });

  final String title;
  final String subtitle;
  final String duration;
  final String Function(int width, int height) thumbnail;
  final TwitchPalette palette;
  final VoidCallback onTap;
  final Widget busy;
  final bool featured;

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    return Padding(
      padding: const EdgeInsets.only(bottom: 12),
      child: FushiPressScale(
        child: FushiPlainButton(
          onPressed: onTap,
          borderRadius: const BorderRadius.all(Radius.circular(6)),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              SizedBox(
                width: 136,
                child: ClipRRect(
                  borderRadius: const BorderRadius.all(Radius.circular(6)),
                  child: AspectRatio(
                    aspectRatio: 16 / 9,
                    child: Stack(
                      fit: StackFit.expand,
                      children: <Widget>[
                        TwitchThumbnail(source: thumbnail),
                        Positioned(
                          left: 6,
                          bottom: 6,
                          child: TwitchOverlayBadge(duration),
                        ),
                        busy,
                      ],
                    ),
                  ),
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    if (featured)
                      Padding(
                        padding: const EdgeInsets.only(bottom: 4),
                        child: Text(
                          'Featured',
                          style: theme.textTheme.labelSmall?.copyWith(
                            color: palette.accentText,
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                      ),
                    Text(
                      title,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.titleSmall?.copyWith(
                        fontWeight: FontWeight.w700,
                        color: palette.textPrimary,
                      ),
                    ),
                    const SizedBox(height: 4),
                    Text(
                      subtitle,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: palette.textSecondary,
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// A scrim and spinner over a tile's picture while its launch is asking Twitch.
/// Content layer only, so it does not differ between the design systems.
class _TileBusy extends StatelessWidget {
  const _TileBusy({required this.gate, required this.target});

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

class _PagingFooter extends StatelessWidget {
  const _PagingFooter({
    required this.loading,
    required this.error,
    required this.hasMore,
    required this.onMore,
  });

  final bool loading;
  final String? error;
  final bool hasMore;
  final VoidCallback onMore;

  @override
  Widget build(BuildContext context) {
    return Center(
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 12),
        child: loading
            ? adaptiveIndicator(context: context)
            : Column(
                mainAxisSize: MainAxisSize.min,
                children: <Widget>[
                  if (error != null) Text(error!),
                  if (hasMore || error != null)
                    FushiTextButton(
                      onPressed: onMore,
                      child: Text(error != null ? 'Retry' : 'More'),
                    ),
                ],
              ),
      ),
    );
  }
}
