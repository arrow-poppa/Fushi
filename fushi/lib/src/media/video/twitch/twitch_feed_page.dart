import 'dart:async';

import 'package:fushi/src/media/video/twitch/twitch_gate.dart';
import 'package:fushi/src/media/video/twitch/twitch_languages.dart';
import 'package:fushi/src/media/video/twitch/twitch_prefs.dart';
import 'package:fushi/src/media/video/twitch/twitch_session_hub.dart';
import 'package:fushi/src/media/video/twitch/twitch_settings_page.dart';
import 'package:fushi/src/media/video/twitch/twitch_stream_card.dart';
import 'package:fushi/src/media/video/twitch/twitch_strings.dart';
import 'package:fushi/src/utils/adaptive/adaptive_widgets.dart';
import 'package:fushi/src/utils/components/fushi_floating_chrome.dart';
import 'package:fushi/src/utils/components/fushi_material_components.dart';
import 'package:fushi/src/utils/components/fushi_staggered_entrance.dart';
import 'package:fushi/src/utils/components/glass/fushi_glass_buttons.dart';
import 'package:fushi/src/utils/components/glass/fushi_glass_chips.dart';
import 'package:fushi/src/utils/components/glass/fushi_glass_inputs.dart';
import 'package:fushi/src/utils/components/glass/fushi_icon.dart';
import 'package:fushi/src/utils/fushi_icons.dart';
import 'package:fushi_core/fushi_core.dart' show FushiDatabase;
import 'package:fushi_twitch/fushi_twitch.dart';
import 'package:material_ui/material_ui.dart';
import 'package:url_launcher/url_launcher.dart';

typedef TwitchPlay =
    Future<void> Function(
      BuildContext context, {
      required TwitchClient client,
      required String channel,
      required String title,
      String? broadcasterId,
      String? thumbnail,
      required String latencyProfile,
    });

/// Only an explicit action on a Twitch link may leave the app.
Uri? twitchExternalUri(String url) {
  final uri = Uri.tryParse(url);
  if (uri == null ||
      uri.scheme != 'https' ||
      uri.userInfo.isNotEmpty ||
      uri.port != 443 ||
      !(uri.host == 'twitch.tv' || uri.host.endsWith('.twitch.tv'))) {
    return null;
  }
  return uri;
}

class TwitchFeedPage extends StatefulWidget {
  const TwitchFeedPage({
    super.key,
    required this.database,
    required this.active,
    required this.onPlay,
  });
  final FushiDatabase database;
  final bool active;
  final TwitchPlay onPlay;

  @override
  State<TwitchFeedPage> createState() => _TwitchFeedPageState();
}

class _TwitchFeedPageState extends State<TwitchFeedPage>
    with WidgetsBindingObserver {
  final _hub = TwitchSessionHub.instance;
  bool _prepared = false, _busy = false;
  bool _foreground = true;
  String? _error;
  bool get _active => widget.active && _foreground;
  @override
  void initState() {
    super.initState();
    if (!isTwitchSourcesAvailable) return;
    WidgetsBinding.instance.addObserver(this);
    final state = WidgetsBinding.instance.lifecycleState;
    _foreground = state == null || state == AppLifecycleState.resumed;
    unawaited(_activate());
  }

  @override
  void didUpdateWidget(TwitchFeedPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.active != widget.active) unawaited(_activate());
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _foreground = state == AppLifecycleState.resumed;
    unawaited(_activate());
  }

  Future<void> _activate({bool retry = false}) async {
    if (!isTwitchSourcesAvailable || _busy) return;
    _busy = true;
    _error = null;
    try {
      if (!_prepared) {
        await _hub.prepare(widget.database);
        if (!mounted) return;
        _prepared = true;
      }
      await _hub.setProviderInUse(this, inUse: _active);
      if (!mounted || !_active) return;
      if (retry || _hub.status == TwitchHubStatus.idle) {
        await _hub.ensureReady();
      }
    } catch (e) {
      _error = describeTwitchError(e);
    } finally {
      _busy = false;
      if (mounted) {
        setState(() {});
        if (_prepared) unawaited(_hub.setProviderInUse(this, inUse: _active));
      }
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    if (_prepared) unawaited(_hub.setProviderInUse(this, inUse: false));
    super.dispose();
  }

  Future<void> _settings() async {
    await Navigator.of(context).push(
      adaptivePageRoute<void>(
        context: context,
        builder: (_) => TwitchSettingsPage(database: widget.database),
      ),
    );
    if (mounted) await _activate();
  }

  Future<void> _play(
    BuildContext from,
    String login, [
    TwitchStream? stream,
  ]) async {
    final channel = login.trim().toLowerCase();
    if (!RegExp(r'^[a-z0-9_]{1,25}$').hasMatch(channel)) {
      setState(() => _error = 'Enter a Twitch channel name.');
      return;
    }
    try {
      final client = await _hub.ensureReady();
      await _hub.ensurePlayerSession(client);
      final report = await client.checkEndpoints();
      if (!mounted || !from.mounted || client != _hub.client) return;
      if (!report.endpoints.any((e) => e.enabled)) {
        await Navigator.of(from).push(
          adaptivePageRoute<void>(
            context: from,
            builder: (context) => FushiPageScaffold(
              title: channel,
              extendBodyBehindHeader: false,
              body: ListView(
                padding: const EdgeInsets.all(16),
                children: [
                  const Text(
                    'To play a live stream in Fushi, add an authorized HTTPS endpoint in Twitch settings.',
                  ),
                  FushiFilledButton(
                    onPressed: _settings,
                    child: const Text('Twitch settings'),
                  ),
                  _ExternalLink(url: 'https://www.twitch.tv/$channel'),
                ],
              ),
            ),
          ),
        );
        return;
      }
      await widget.onPlay(
        from,
        client: client,
        channel: channel,
        title: stream?.title ?? channel,
        broadcasterId: stream?.userId,
        thumbnail: stream?.thumbnail(640, 360),
        latencyProfile: _hub.prefs!.latencyProfile,
      );
    } catch (e) {
      if (mounted) {
        setState(
          () => _error = _hub.restartNeeded
              ? 'Restart Twitch in settings to apply the changes.'
              : describeTwitchError(e),
        );
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    if (!isTwitchSourcesAvailable) return const SizedBox.shrink();
    return FushiFloatingChromeInsetPadding(
      child: ListenableBuilder(
        listenable: _hub,
        builder: (context, _) {
          final status = _hub.status;
          final client = _hub.client;
          if (_prepared && client != null && _hub.signedIn) {
            return _Catalog(
              key: ObjectKey(client),
              client: client,
              settings: _settings,
              initialTab: _hub.prefs!.startTab,
              languages: _hub.prefs!.feedLanguages,
              onPlay: _play,
              updateLanguages: (selection) async {
                try {
                  await _hub.prefs!.setFeedLanguages(selection);
                } catch (e) {
                  if (mounted) {
                    setState(() => _error = describeTwitchError(e));
                  }
                }
              },
              error: _error,
            );
          }
          final String hint = switch (status) {
            TwitchHubStatus.disabled =>
              'Enable Twitch in settings to browse live streams.',
            TwitchHubStatus.needsClientId =>
              'Enter your Twitch application Client ID in settings, then sign in to browse channels and use chat.',
            TwitchHubStatus.ready =>
              'Sign in to browse streams and use chat. With an authorized live endpoint you can also play a channel by name.',
            TwitchHubStatus.crashed =>
              'Twitch disconnected. Retry to restore your session.',
            TwitchHubStatus.failed =>
              'Twitch could not start. Check your settings and retry.',
            _ => 'Start Twitch to browse channels.',
          };
          return ListView(
            padding: const EdgeInsets.symmetric(vertical: 20, horizontal: 12),
            children: [
              Text('Twitch', style: Theme.of(context).textTheme.headlineSmall),
              const SizedBox(height: 12),
              if (_busy || status == TwitchHubStatus.starting)
                Center(child: adaptiveIndicator(context: context))
              else ...[
                Text(hint),
                if (_error != null) Text(_error!),
                Wrap(
                  spacing: 8,
                  children: [
                    FushiFilledButton(
                      onPressed: _settings,
                      child: const Text('Twitch settings'),
                    ),
                    if (!_prepared ||
                        status == TwitchHubStatus.failed ||
                        status == TwitchHubStatus.crashed ||
                        status == TwitchHubStatus.idle)
                      FushiTextButton(
                        onPressed: () => _activate(retry: true),
                        child: const Text('Retry'),
                      ),
                  ],
                ),
                if (client != null)
                  _QueryField(
                    label: 'Channel name',
                    onSubmit: (login) => _play(context, login),
                    play: true,
                  ),
              ],
            ],
          );
        },
      ),
    );
  }
}

class _QueryField extends StatefulWidget {
  const _QueryField({
    required this.label,
    required this.onSubmit,
    this.play = false,
  });
  final String label;
  final ValueChanged<String> onSubmit;
  final bool play;
  @override
  State<_QueryField> createState() => _QueryFieldState();
}

class _QueryFieldState extends State<_QueryField> {
  final _input = TextEditingController();
  @override
  void dispose() {
    _input.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Row(
    children: [
      Expanded(
        child: FushiTextFieldControl(
          controller: _input,
          decoration: InputDecoration(hintText: widget.label),
          textInputAction: TextInputAction.search,
          onSubmitted: widget.onSubmit,
        ),
      ),
      FushiIconButtonControl(
        tooltip: widget.play ? 'Play' : 'Search',
        icon: FushiIcon(widget.play ? FushiIcons.play : FushiIcons.search),
        onPressed: () => widget.onSubmit(_input.text),
      ),
    ],
  );
}

enum _FeedAction {
  games('Categories'),
  channels('Find channels'),
  findGames('Find categories'),
  refresh('Refresh'),
  settings('Twitch settings');

  const _FeedAction(this.title);
  final String title;
}

class TwitchFeedTabs extends StatelessWidget {
  const TwitchFeedTabs({
    super.key,
    required this.tab,
    required this.onSelected,
    required this.onTools,
    this.section,
    this.filtered = false,
  });
  final TwitchFeedTab tab;
  final ValueChanged<TwitchFeedTab> onSelected;
  final VoidCallback onTools;
  final String? section;
  final bool filtered;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        SingleChildScrollView(
          scrollDirection: Axis.horizontal,
          padding: const EdgeInsets.symmetric(horizontal: 18),
          child: Row(
            children: [
              for (final t in TwitchFeedTab.values)
                Padding(
                  padding: const EdgeInsets.only(right: 22),
                  child: Semantics(
                    selected: t == tab && section == null,
                    child: FushiPlainButton(
                      onPressed: () => onSelected(t),
                      borderRadius: BorderRadius.zero,
                      child: Padding(
                        padding: const EdgeInsets.symmetric(vertical: 9),
                        child: DecoratedBox(
                          decoration: BoxDecoration(
                            border: Border(
                              bottom: BorderSide(
                                width: 2,
                                color: t == tab && section == null
                                    ? theme.colorScheme.onSurface
                                    : Colors.transparent,
                              ),
                            ),
                          ),
                          child: Padding(
                            padding: const EdgeInsets.only(bottom: 3),
                            child: Text(
                              t.title,
                              style: theme.textTheme.titleMedium?.copyWith(
                                fontWeight: FontWeight.w500,
                              ),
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
        const SizedBox(height: 8),
        Row(
          children: [
            const SizedBox(width: 15),
            Expanded(
              child: Text(
                section ?? (tab == TwitchFeedTab.clips ? 'Clips' : 'Live Now'),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: theme.textTheme.titleMedium?.copyWith(
                  fontWeight: FontWeight.w700,
                ),
              ),
            ),
            FushiIconButtonControl(
              tooltip: 'Filters and discovery',
              onPressed: onTools,
              icon: FushiIcon(
                FushiIcons.settings,
                color: filtered ? theme.colorScheme.primary : null,
              ),
            ),
          ],
        ),
      ],
    );
  }
}

typedef _Play = Future<void> Function(BuildContext, String, [TwitchStream?]);

class _Catalog extends StatefulWidget {
  const _Catalog({
    super.key,
    required this.client,
    required this.initialTab,
    required this.languages,
    required this.settings,
    required this.onPlay,
    required this.updateLanguages,
    required this.error,
  });
  final TwitchClient client;
  final TwitchFeedTab initialTab;
  final List<String> languages;
  final ValueChanged<Set<String>> updateLanguages;
  final VoidCallback settings;
  final _Play onPlay;
  final String? error;
  @override
  State<_Catalog> createState() => _CatalogState();
}

class _CatalogState extends State<_Catalog> {
  // Read once per signed-in catalog. Returning from settings must not
  // interrupt the current channel list or the user's search.
  late TwitchFeedTab tab = widget.initialTab;
  _FeedAction? discovery;
  String query = '';
  TwitchCategory? category;
  int revision = 0;

  void _profile(String login) {
    Navigator.of(context).push(
      adaptivePageRoute<void>(
        context: context,
        builder: (_) => _Profile(
          login: login,
          client: widget.client,
          onPlay: widget.onPlay,
        ),
      ),
    );
  }

  Future<void> _tools() async {
    var selected = widget.languages.toSet();
    final action = await adaptiveModalSheet<_FeedAction>(
      context: context,
      builder: (sheetContext) => SafeArea(
        child: SingleChildScrollView(
          padding: const EdgeInsets.all(16),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                TwitchText.feedLanguagesTitle,
                style: Theme.of(sheetContext).textTheme.titleMedium,
              ),
              StatefulBuilder(
                builder: (_, update) => TwitchLanguageFilters(
                  selected: selected,
                  onChanged: (next) {
                    if (!mounted) return;
                    update(() => selected = next);
                    widget.updateLanguages(next);
                  },
                ),
              ),
              for (final item in _FeedAction.values)
                FushiListItem(
                  title: Text(item.title),
                  onTap: () => Navigator.of(sheetContext).pop(item),
                ),
            ],
          ),
        ),
      ),
    );
    if (!mounted || action == null) return;
    if (action == _FeedAction.settings) {
      widget.settings();
    } else if (action == _FeedAction.refresh) {
      setState(() => revision++);
    } else {
      setState(() {
        discovery = action;
        category = null;
        query = '';
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final bool search =
        discovery == _FeedAction.channels || discovery == _FeedAction.findGames;
    final bool live = discovery == null && tab != TwitchFeedTab.clips;
    final client = widget.client;
    final langs = widget.languages;
    final game = category;
    final key = ValueKey((
      tab,
      discovery,
      query,
      game?.id,
      live ? langs.join(',') : '',
      revision,
    ));
    return Column(
      children: [
        TwitchFeedTabs(
          tab: tab,
          section: discovery?.title,
          filtered: langs.isNotEmpty,
          onTools: _tools,
          onSelected: (t) => setState(() {
            tab = t;
            discovery = null;
            category = null;
            query = '';
          }),
        ),
        if (game != null)
          Align(
            alignment: Alignment.centerLeft,
            child: FushiTextButton(
              onPressed: () => setState(() => category = null),
              child: Text('${game.name} ×'),
            ),
          ),
        if (search)
          KeyedSubtree(
            key: ValueKey(discovery),
            child: _QueryField(
              label: discovery!.title,
              onSubmit: (text) => setState(() => query = text.trim()),
            ),
          ),
        if (widget.error != null) Text(widget.error!),
        Expanded(
          child: Padding(
            padding: EdgeInsets.symmetric(horizontal: live ? 0 : 12),
            child: search && query.isEmpty
                ? const SizedBox.shrink()
                : switch (discovery) {
                    null when tab == TwitchFeedTab.clips => TwitchClipsList(
                      key: key,
                      categories: () => client.topCategories(),
                      clips: (gameId, cursor) =>
                          client.clips(gameId: gameId, cursor: cursor),
                    ),
                    null => TwitchLiveList(
                      key: key,
                      fetchUsers: (ids) => client.users(ids: ids),
                      fetch: (cursor) async {
                        final page = tab == TwitchFeedTab.following
                            ? await client.followedStreams(cursor: cursor)
                            : await client.streams(
                                cursor: cursor,
                                languages: langs,
                                gameIds: game == null ? const [] : [game.id],
                              );
                        return TwitchPage(
                          page.items
                              .where(
                                (s) => twitchLanguageAllowed(langs, s.language),
                              )
                              .toList(),
                          page.cursor,
                        );
                      },
                      onPlay: (s) => widget.onPlay(context, s.userLogin, s),
                      onProfile: (s) => _profile(s.userLogin),
                    ),
                    _FeedAction.games ||
                    _FeedAction.findGames => _Paged<TwitchCategory>(
                      key: key,
                      fetch: (cursor) => search
                          ? client.searchCategories(query, cursor: cursor)
                          : client.topCategories(cursor: cursor),
                      item: (g) => FushiListItem(
                        title: Text(g.name),
                        leading: SizedBox(
                          width: 40,
                          height: 56,
                          child: TwitchThumbnail(source: g.boxArt),
                        ),
                        onTap: () => setState(() {
                          category = g;
                          tab = TwitchFeedTab.live;
                          discovery = null;
                          query = '';
                        }),
                      ),
                    ),
                    _FeedAction.channels => _Paged<TwitchSearchChannel>(
                      key: key,
                      fetch: (cursor) =>
                          client.searchChannels(query, cursor: cursor),
                      item: (c) => FushiListItem(
                        title: Text(c.displayName),
                        subtitle: Text(c.title),
                        trailing: Text(c.isLive ? 'Live' : 'Offline'),
                        onTap: () => _profile(c.login),
                      ),
                    ),
                    _FeedAction.refresh ||
                    _FeedAction.settings => const SizedBox.shrink(),
                  },
          ),
        ),
      ],
    );
  }
}

/// The Helix clip listing requires a broadcaster or game. Make the chosen
/// category explicit and keep playback in the existing external-link flow.
class TwitchClipsList extends StatefulWidget {
  const TwitchClipsList({
    super.key,
    required this.categories,
    required this.clips,
  });
  final Future<TwitchPage<TwitchCategory>> Function() categories;
  final Future<TwitchPage<TwitchClip>> Function(String gameId, String? cursor)
  clips;

  @override
  State<TwitchClipsList> createState() => _TwitchClipsListState();
}

class _TwitchClipsListState extends State<TwitchClipsList> {
  late Future<TwitchPage<TwitchCategory>> _categories = widget.categories();
  String? _selected;

  @override
  Widget build(BuildContext context) =>
      FutureBuilder<TwitchPage<TwitchCategory>>(
        future: _categories,
        builder: (context, snapshot) {
          if (snapshot.hasError) {
            return Center(
              child: FushiTextButton(
                onPressed: () =>
                    setState(() => _categories = widget.categories()),
                child: const Text('Retry'),
              ),
            );
          }
          final games = snapshot.data?.items;
          if (games == null) {
            return Center(child: adaptiveIndicator(context: context));
          }
          if (games.isEmpty) {
            return const Center(child: Text('No categories available.'));
          }
          final id = _selected ?? games.first.id;
          return Column(
            children: [
              SingleChildScrollView(
                scrollDirection: Axis.horizontal,
                child: Row(
                  children: [
                    for (final game in games)
                      Padding(
                        padding: const EdgeInsets.only(right: 6),
                        child: FushiFilterChip(
                          label: Text(game.name),
                          selected: id == game.id,
                          onSelected: (_) =>
                              setState(() => _selected = game.id),
                        ),
                      ),
                  ],
                ),
              ),
              Expanded(
                child: _Paged<TwitchClip>(
                  key: ValueKey(id),
                  fetch: (cursor) => widget.clips(id, cursor),
                  item: _clipLink,
                ),
              ),
            ],
          );
        },
      );
}

Widget _clipLink(TwitchClip c) => _ExternalLink(
  url: c.url,
  title: c.title,
  duration: c.duration,
  views: c.viewCount,
  thumbnail: (_, _) => c.thumbnailUrl,
);

/// The stream listing carries channel IDs but no avatars. Load profiles in
/// one batch per page without delaying the rows or changing their geometry.
class TwitchLiveList extends StatefulWidget {
  const TwitchLiveList({
    super.key,
    required this.fetch,
    required this.fetchUsers,
    required this.onPlay,
    required this.onProfile,
  });
  final Future<TwitchPage<TwitchStream>> Function(String? cursor) fetch;
  final Future<List<TwitchUser>> Function(List<String> ids) fetchUsers;
  final ValueChanged<TwitchStream> onPlay, onProfile;

  @override
  State<TwitchLiveList> createState() => _TwitchLiveListState();
}

class _TwitchLiveListState extends State<TwitchLiveList> {
  final Map<String, TwitchUser> _profiles = {};

  Future<TwitchPage<TwitchStream>> _fetch(String? cursor) async {
    final page = await widget.fetch(cursor);
    if (mounted) {
      final ids = page.items
          .map((s) => s.userId)
          .where((id) => id.isNotEmpty && !_profiles.containsKey(id))
          .toSet();
      if (ids.isNotEmpty) unawaited(_loadProfiles(ids.toList()));
    }
    return page;
  }

  Future<void> _loadProfiles(List<String> ids) async {
    try {
      final users = await widget.fetchUsers(ids);
      if (!mounted || users.isEmpty) return;
      setState(() {
        for (final user in users) {
          _profiles[user.id] = user;
        }
      });
    } on TwitchException {
      // Keep initials when the optional profile request fails.
    }
  }

  @override
  Widget build(BuildContext context) => _Paged<TwitchStream>(
    live: true,
    fetch: _fetch,
    item: (s) => TwitchStreamCard(
      stream: s,
      profile: _profiles[s.userId],
      onPlay: () => widget.onPlay(s),
      onProfile: () => widget.onProfile(s),
    ),
  );
}

/// A query change replaces this state. Late responses cannot populate another
/// language, category, account or search. Paging only follows a user request.
class _Paged<T> extends StatefulWidget {
  const _Paged({
    super.key,
    required this.fetch,
    required this.item,
    this.live = false,
  });
  final Future<TwitchPage<T>> Function(String? cursor) fetch;
  final Widget Function(T item) item;
  final bool live;
  @override
  State<_Paged<T>> createState() => _PagedState<T>();
}

class _PagedState<T> extends State<_Paged<T>> {
  final List<T> _items = [];
  String? _cursor, _error;
  bool _loading = false;
  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  Future<void> _load() async {
    if (_loading) return;
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final page = await widget.fetch(_cursor);
      if (!mounted) return;
      _items.addAll(page.items);
      _cursor = page.cursor == _cursor || page.cursor == ''
          ? null
          : page.cursor;
    } catch (e) {
      _error = describeTwitchError(e);
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    return FushiEntranceScope(
      child: ListView.builder(
        padding: EdgeInsets.only(top: widget.live ? 0 : 8, bottom: 100),
        itemCount: _items.length + 1,
        itemBuilder: (context, offset) {
          if (offset == _items.length) {
            return Center(
              child: Column(
                children: [
                  if (_loading)
                    adaptiveIndicator(context: context)
                  else ...[
                    if (_error != null)
                      Text(_error!)
                    else if (_items.isEmpty)
                      const Text('No matches on this page.'),
                    if (_cursor != null || _error != null)
                      FushiTextButton(
                        onPressed: _load,
                        child: Text(_error != null ? 'Retry' : 'More'),
                      ),
                  ],
                ],
              ),
            );
          }
          return FushiStaggeredEntrance(
            index: offset,
            child: Padding(
              padding: widget.live
                  ? EdgeInsets.zero
                  : const EdgeInsets.fromLTRB(4, 0, 4, 14),
              child: widget.item(_items[offset]),
            ),
          );
        },
      ),
    );
  }
}

class _Profile extends StatefulWidget {
  const _Profile({
    required this.login,
    required this.client,
    required this.onPlay,
  });
  final String login;
  final TwitchClient client;
  final _Play onPlay;
  @override
  State<_Profile> createState() => _ProfileState();
}

class _ProfileState extends State<_Profile> {
  late Future<TwitchChannelProfile> profile = widget.client.channelProfile(
    login: widget.login,
  );
  bool clips = false;
  @override
  Widget build(BuildContext context) => FushiPageScaffold(
    title: widget.login,
    extendBodyBehindHeader: false,
    body: ListenableBuilder(
      listenable: TwitchSessionHub.instance,
      builder: (context, _) {
        final hub = TwitchSessionHub.instance;
        if (hub.client != widget.client || !hub.signedIn) {
          return const Center(
            child: Text('Session ended. Return to Twitch to sign in.'),
          );
        }
        return FutureBuilder<TwitchChannelProfile>(
          future: profile,
          builder: (context, snapshot) {
            if (snapshot.hasError) {
              return Center(
                child: FushiTextButton(
                  onPressed: () => setState(() {
                    profile = widget.client.channelProfile(login: widget.login);
                  }),
                  child: Text('${describeTwitchError(snapshot.error!)} Retry'),
                ),
              );
            }
            final data = snapshot.data;
            if (data == null) {
              return Center(child: adaptiveIndicator(context: context));
            }
            final user = data.user;
            final stream = data.stream;
            return Column(
              children: [
                FushiListItem(
                  title: Text(user.displayName),
                  leading: SizedBox.square(
                    dimension: 48,
                    child: TwitchThumbnail(
                      source: (_, _) => user.profileImageUrl,
                    ),
                  ),
                  subtitle: Text(
                    data.isLive
                        ? 'Live · ${data.channel.title}'
                        : 'Offline · ${user.description}',
                  ),
                  trailing: stream == null
                      ? null
                      : FushiIconButtonControl(
                          tooltip: 'Play live',
                          icon: const FushiIcon(FushiIcons.play),
                          onPressed: () =>
                              widget.onPlay(context, user.login, stream),
                        ),
                ),
                Row(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    FushiFilterChip(
                      label: const Text('VODs'),
                      selected: !clips,
                      onSelected: (_) => setState(() => clips = false),
                    ),
                    const SizedBox(width: 8),
                    FushiFilterChip(
                      label: const Text('Clips'),
                      selected: clips,
                      onSelected: (_) => setState(() => clips = true),
                    ),
                  ],
                ),
                Expanded(
                  child: clips
                      ? _Paged<TwitchClip>(
                          key: ValueKey((user.id, true)),
                          fetch: (cursor) => widget.client.clips(
                            broadcasterId: user.id,
                            cursor: cursor,
                          ),
                          item: _clipLink,
                        )
                      : _Paged<TwitchVod>(
                          key: ValueKey((user.id, false)),
                          fetch: (cursor) => widget.client.videos(
                            userId: user.id,
                            cursor: cursor,
                          ),
                          item: (v) => _ExternalLink(
                            url: v.url,
                            title: v.title,
                            duration: v.duration,
                            views: v.viewCount,
                            thumbnail: (w, h) => v
                                .thumbnail(w, h)
                                .replaceAll('{%width}', '$w')
                                .replaceAll('{%height}', '$h'),
                          ),
                        ),
                ),
              ],
            );
          },
        );
      },
    ),
  );
}

class _ExternalLink extends StatefulWidget {
  const _ExternalLink({
    required this.url,
    this.title,
    this.duration,
    this.views,
    this.thumbnail,
  });
  final String url;
  final String? title;
  final Duration? duration;
  final int? views;
  final String Function(int, int)? thumbnail;
  @override
  State<_ExternalLink> createState() => _ExternalLinkState();
}

class _ExternalLinkState extends State<_ExternalLink> {
  bool failed = false;
  Future<void> _open(Uri target) async {
    bool launched = false;
    try {
      launched = await launchUrl(target, mode: LaunchMode.externalApplication);
    } catch (_) {
      // Do not display URL or platform details.
    }
    if (mounted) setState(() => failed = !launched);
  }

  @override
  Widget build(BuildContext context) {
    final uri = twitchExternalUri(widget.url);
    final thumb = widget.thumbnail;
    return FushiListItem(
      leading: thumb == null
          ? null
          : SizedBox(
              width: 80,
              height: 45,
              child: TwitchThumbnail(source: thumb),
            ),
      title: Text(widget.title ?? 'Open on Twitch'),
      subtitle: Text(
        [
          if (widget.duration != null)
            widget.duration.toString().split('.').first,
          if (widget.views != null) '${widget.views} views',
          if (uri == null)
            'Unavailable'
          else if (failed)
            'Could not open Twitch'
          else if (widget.title != null)
            'Open on Twitch',
        ].join(' · '),
      ),
      trailing: const FushiIcon(FushiIcons.openInNew),
      onTap: uri == null ? null : () => _open(uri),
    );
  }
}
