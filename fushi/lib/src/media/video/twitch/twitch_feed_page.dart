import 'dart:async';

import 'package:fushi/src/media/video/twitch/twitch_channel_page.dart';
import 'package:fushi/src/media/video/twitch/twitch_clips_pager.dart';
import 'package:fushi/src/media/video/twitch/twitch_embed_player_page.dart';
import 'package:fushi/src/media/video/twitch/twitch_feed_loading.dart';
import 'package:fushi/src/media/video/twitch/twitch_gate.dart';
import 'package:fushi/src/media/video/twitch/twitch_language_picker.dart';
import 'package:fushi/src/media/video/twitch/twitch_languages.dart';
import 'package:fushi/src/media/video/twitch/twitch_live_chat_controller.dart'
    show TwitchPlayerChannelInfo;
import 'package:fushi/src/media/video/twitch/twitch_live_tab.dart';
import 'package:fushi/src/media/video/twitch/twitch_playback_launcher.dart';
import 'package:fushi/src/media/video/twitch/twitch_prefs.dart';
import 'package:fushi/src/media/video/twitch/twitch_session_hub.dart';
import 'package:fushi/src/media/video/twitch/twitch_settings_page.dart';
import 'package:fushi/src/media/video/twitch/twitch_sign_in_panel.dart';
import 'package:fushi/src/media/video/twitch/twitch_stream_card.dart';
import 'package:fushi/src/media/video/twitch/twitch_strings.dart';
import 'package:fushi/src/media/video/twitch/twitch_theme.dart';
import 'package:fushi/src/media/video/twitch/twitch_video_client.dart'
    show TwitchVideoKind, isValidTwitchPlaybackSource;
import 'package:fushi/src/utils/adaptive/adaptive_widgets.dart';
import 'package:fushi/src/utils/components/fushi_floating_chrome.dart';
import 'package:fushi/src/utils/components/fushi_material_components.dart';
import 'package:fushi/src/utils/components/fushi_staggered_entrance.dart';
import 'package:fushi/src/utils/components/glass/fushi_glass_buttons.dart';
import 'package:fushi/src/utils/components/glass/fushi_glass_inputs.dart';
import 'package:fushi/src/utils/components/glass/fushi_icon.dart';
import 'package:fushi/src/utils/fushi_icons.dart';
import 'package:fushi_core/fushi_core.dart' show FushiDatabase;
import 'package:fushi_twitch/fushi_twitch.dart';
import 'package:material_ui/material_ui.dart';

typedef TwitchPlay =
    Future<void> Function(
      BuildContext context, {
      required TwitchClient client,
      required String channel,
      required String title,
      String? broadcasterId,
      String? thumbnail,
      required String latencyProfile,
      TwitchPlayerChannelInfo? channelInfo,
      VoidCallback? onOpenChannel,
    });

/// Plays a video or a clip straight from Twitch in Fushi's player (the user's
/// opt-in internal API). True when it did; false means the caller opens the
/// official embed instead.
typedef TwitchPlayRecording =
    Future<bool> Function(
      BuildContext context, {
      required TwitchClient client,
      required TwitchVideoKind kind,
      required String id,
      required String title,
      String? thumbnail,
    });

Future<bool> Function(BuildContext, TwitchVod)? _vodHook(
  TwitchPlayRecording? play,
  TwitchClient client,
) => play == null
    ? null
    : (BuildContext context, TwitchVod vod) {
        final String thumbnail = vod.thumbnail(640, 360);
        return play(
          context,
          client: client,
          kind: TwitchVideoKind.vod,
          id: vod.id,
          title: vod.title,
          thumbnail: thumbnail.isEmpty ? null : thumbnail,
        );
      };

Future<bool> Function(BuildContext, TwitchClip)? _clipHook(
  TwitchPlayRecording? play,
  TwitchClient client,
) => play == null
    ? null
    : (BuildContext context, TwitchClip clip) => play(
        context,
        client: client,
        kind: TwitchVideoKind.clip,
        id: clip.id,
        title: clip.title,
        thumbnail: clip.thumbnailUrl.isEmpty ? null : clip.thumbnailUrl,
      );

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
    this.onPlayRecording,
    this.hub,
    this.gate,
  });
  final FushiDatabase database;
  final bool active;
  final TwitchPlay onPlay;

  /// The session hub; the app-wide one when null (tests pass their own).
  final TwitchSessionHub? hub;

  /// Optional override for [isTwitchSourcesAvailable] (used in tests).
  final bool Function()? gate;

  /// Plays videos and clips in Fushi's player when the user opted into
  /// Twitch's internal API; null always opens the official embed.
  final TwitchPlayRecording? onPlayRecording;

  @override
  State<TwitchFeedPage> createState() => _TwitchFeedPageState();
}

class _TwitchFeedPageState extends State<TwitchFeedPage>
    with WidgetsBindingObserver {
  late final TwitchSessionHub _hub = widget.hub ?? TwitchSessionHub.instance;
  bool get _available => widget.gate?.call() ?? isTwitchSourcesAvailable;
  bool _prepared = false, _busy = false;

  /// The last activation ended in an error (see [_error]): it is not tried again
  /// until the user asks ([_activate] with `retry`), and only a start that
  /// actually begins (the user's retry, or a start by someone else that moves
  /// the hub off idle) settles it. A call that starts nothing (the tab is
  /// hidden, the window is not in the foreground) never clears it.
  bool _activationFailed = false;
  bool _foreground = true;

  /// Whether this page is the one on top of its navigator. It is read where the
  /// framework reports a change ([didChangeDependencies]), never from a hub
  /// listener: a listener runs at arbitrary times, outside any build, and an
  /// inherited-widget lookup there registers a dependency at a random moment.
  bool _onTop = true;
  String? _error;
  bool get _active => widget.active && _foreground;
  @override
  void initState() {
    super.initState();
    if (!_available) return;
    WidgetsBinding.instance.addObserver(this);
    final state = WidgetsBinding.instance.lifecycleState;
    _foreground = state == null || state == AppLifecycleState.resumed;
    _hub.addListener(_onHubChanged);
    unawaited(_activate());
  }

  /// The visible tab wants a started worker (it is what tells whether the user
  /// is signed in). When the hub becomes startable while the tab is showing,
  /// for instance after "Turn on Twitch" in the tab, start it. A tab covered
  /// by another page (the settings) waits: it activates when that page closes.
  void _onHubChanged() {
    if (!mounted || !_prepared) return;
    // A worker that is on its way (started from the sign-in panel or the
    // settings) settles an old failure: the next idle hub is a new situation.
    if (_activationFailed && _hub.status != TwitchHubStatus.idle) {
      _activationFailed = false;
      _error = null;
    }
    if (_busy || _activationFailed) return;
    if (_active && _onTop && _hub.status == TwitchHubStatus.idle) {
      unawaited(_activate());
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _onTop = ModalRoute.of(context)?.isCurrent ?? true;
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

  /// Makes the visible tab ask for a started worker. A failed attempt stays on
  /// screen until [retry] (the user asked); nothing else, no lifecycle change
  /// and no widget update, clears it or starts the worker again.
  Future<void> _activate({bool retry = false}) async {
    if (!_available || _busy) return;
    _busy = true;
    try {
      if (!_prepared) {
        if (_activationFailed && !retry) return;
        _error = null;
        _activationFailed = false;
        await _hub.prepare(widget.database);
        if (!mounted) return;
        _prepared = true;
      }
      await _hub.setProviderInUse(this, inUse: _active);
      if (!mounted || !_active) return;
      if (retry ||
          (_hub.status == TwitchHubStatus.idle && !_activationFailed)) {
        // A start begins here, so whatever the last attempt said is history.
        _error = null;
        _activationFailed = false;
        await _hub.ensureReady();
      }
    } catch (e) {
      _error = describeTwitchError(e);
      _activationFailed = true;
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
    if (_available) _hub.removeListener(_onHubChanged);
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
    // The user has been where what failed can be fixed (the Client ID, the
    // switch): a recorded failure is tried once more, anything else only
    // follows the page being active.
    if (mounted) await _activate(retry: _activationFailed);
  }

  Future<void> _openChannelPage(
    BuildContext from,
    TwitchClient client,
    String login,
  ) async {
    await Navigator.of(from).push(
      adaptivePageRoute<void>(
        context: from,
        builder: (BuildContext _) => TwitchChannelPage(
          login: login,
          dataSource: ClientTwitchChannelDataSource(client),
          onPlayLive: (BuildContext ctx, String ch, TwitchStream? stream) =>
              _play(ctx, ch, stream),
          tryPlayVod: _vodHook(widget.onPlayRecording, client),
          tryPlayClip: _clipHook(widget.onPlayRecording, client),
          sessionListenable: _hub,
          isSessionActive: () => _hub.holdsSession(client),
          onOpenSettings: _settings,
        ),
      ),
    );
  }

  Future<void> _play(
    BuildContext from,
    String login, [
    TwitchStream? stream,
    TwitchUser? profile,
  ]) async {
    final channel = login.trim().toLowerCase();
    if (!RegExp(r'^[a-z0-9_]{1,25}$').hasMatch(channel)) {
      setState(() => _error = 'Enter a Twitch channel name.');
      return;
    }
    try {
      final client = await _hub.ensureReady();
      if (!mounted || !from.mounted || client != _hub.client) return;
      final TwitchPlayerChannelInfo info = TwitchPlayerChannelInfo(
        login: channel,
        displayName: (stream?.userName ?? profile?.displayName ?? channel)
            .trim(),
        title: stream?.title ?? '',
        category: stream?.gameName ?? '',
        viewerCount: stream?.viewerCount,
        avatarUrl: profile?.profileImageUrl ?? '',
        isPartner: profile?.broadcasterType == 'partner',
      );
      await widget.onPlay(
        from,
        client: client,
        channel: channel,
        title: stream?.title ?? channel,
        broadcasterId: stream?.userId,
        thumbnail: stream?.thumbnail(640, 360),
        latencyProfile: _hub.prefs!.latencyProfile,
        channelInfo: info,
        onOpenChannel: _hub.holdsSession(client)
            ? () {
                if (from.mounted) {
                  unawaited(_openChannelPage(from, client, channel));
                }
              }
            : null,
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
    if (!_available) return const SizedBox.shrink();
    // Scroll views reserve [FushiFloatingChromeInset] as their own top spacer /
    // padding instead of wrapping the tab in [FushiFloatingChromeInsetPadding],
    // so content scrolls cleanly under the floating chrome and uses the full
    // viewport height once the chrome hides.
    return TwitchThemeScope(
      child: Builder(
        builder: (BuildContext context) {
          final TwitchPalette palette = TwitchPalette.of(context);
          final double chromeInset = FushiFloatingChromeInset.of(context);
          return ColoredBox(
            color: palette.background,
            child: ListenableBuilder(
              listenable: _hub,
              builder: (BuildContext context, Widget? _) =>
                  _body(context, chromeInset),
            ),
          );
        },
      ),
    );
  }

  /// What the tab shows for what the hub knows.
  ///
  /// The session is read by the worker as it starts, so until a worker is ready
  /// it is not known ([TwitchSessionState.unknown]) and the tab shows a
  /// loading outline (or why the worker is not coming), never the sign-in:
  /// that belongs to a session known to be signed out. Every state of the hub
  /// has exactly one of these screens.
  Widget _body(BuildContext context, double chromeInset) {
    Widget scroll(List<Widget> children) => ListView(
      padding: EdgeInsets.fromLTRB(12, chromeInset + 16, 12, 100),
      children: children,
    );
    if (!_prepared) {
      return _error == null
          ? const TwitchFeedLoading()
          : scroll(<Widget>[
              _StartFailure(
                title: TwitchText.feedStartFailedTitle,
                message: _error!,
                onRetry: () => unawaited(_activate(retry: true)),
                onOpenSettings: _settings,
              ),
            ]);
    }
    final TwitchHubStatus status = _hub.status;
    final bool configured = switch (status) {
      TwitchHubStatus.unavailable ||
      TwitchHubStatus.disabled ||
      TwitchHubStatus.needsClientId => false,
      TwitchHubStatus.idle ||
      TwitchHubStatus.starting ||
      TwitchHubStatus.ready ||
      TwitchHubStatus.failed ||
      TwitchHubStatus.crashed => true,
    };
    if (!configured) {
      // Not about the session: Twitch is missing, off or not set up.
      return scroll(<Widget>[
        if (_error != null) Text(_error!),
        TwitchSignInPanel(hub: _hub, onOpenSettings: _settings),
      ]);
    }
    return switch (_hub.sessionState) {
      // `signedIn` implies there is a ready client.
      TwitchSessionState.signedIn => _catalog(_hub.client!),
      TwitchSessionState.signedOut => scroll(<Widget>[
        if (_error != null) Text(_error!),
        TwitchSignInPanel(hub: _hub, onOpenSettings: _settings),
        _QueryField(
          label: 'Channel name',
          onSubmit: (String login) => _play(context, login),
          play: true,
        ),
      ]),
      TwitchSessionState.unknown => switch (status) {
        TwitchHubStatus.failed ||
        TwitchHubStatus.crashed => scroll(<Widget>[_startFailure(status)]),
        // Nothing is on its way and the last attempt said why: let the user go on.
        TwitchHubStatus.idle when _activationFailed => scroll(<Widget>[
          _startFailure(status),
        ]),
        // Idle without a failure is a start that has not begun yet: it begins
        // once the tab is shown and the window is in the foreground. A failure
        // on record is never turned back into this outline.
        _ => const TwitchFeedLoading(),
      },
    };
  }

  /// Why the worker is not coming, with the way to try again. The hub's own
  /// code explains a failed or dead worker; anything else is the page's last
  /// error.
  Widget _startFailure(TwitchHubStatus status) {
    final bool crashed = status == TwitchHubStatus.crashed;
    final bool dead = crashed || status == TwitchHubStatus.failed;
    final String message = dead
        ? TwitchText.errorFor(
            _hub.errorCode ??
                (crashed ? TwitchHubCode.crashed : TwitchText.unexpected),
          )
        : (_error ?? TwitchText.errorFor(TwitchText.unexpected));
    return _StartFailure(
      title: crashed
          ? TwitchText.feedCrashedTitle
          : TwitchText.feedStartFailedTitle,
      message: message,
      onRetry: () => unawaited(_activate(retry: true)),
      onOpenSettings: _settings,
    );
  }

  Widget _catalog(TwitchClient client) => _Catalog(
    key: ObjectKey(client),
    hub: _hub,
    client: client,
    active: _active,
    settings: _settings,
    initialTab: _hub.prefs!.startTab,
    languages: _hub.prefs!.feedLanguages,
    onPlay: _play,
    onPlayRecording: widget.onPlayRecording,
    updateLanguages: (Set<String> selection) async {
      try {
        await _hub.prefs!.setFeedLanguages(selection);
      } catch (e) {
        if (mounted) setState(() => _error = describeTwitchError(e));
      }
    },
    error: _error,
  );
}

/// The worker could not start (or died): what happened and how to go on.
class _StartFailure extends StatelessWidget {
  const _StartFailure({
    required this.title,
    required this.message,
    required this.onRetry,
    required this.onOpenSettings,
  });

  final String title;
  final String message;
  final VoidCallback onRetry;
  final VoidCallback onOpenSettings;

  @override
  Widget build(BuildContext context) {
    final TextTheme text = Theme.of(context).textTheme;
    return Column(
      key: const ValueKey<String>('twitch-feed-start-failure'),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        Text(title, style: text.titleMedium),
        const SizedBox(height: 8),
        Text(message),
        const SizedBox(height: 12),
        Wrap(
          spacing: 8,
          runSpacing: 8,
          children: <Widget>[
            FushiFilledButton(
              onPressed: onRetry,
              child: const Text(TwitchText.retry),
            ),
            FushiTextButton(
              onPressed: onOpenSettings,
              child: const Text(TwitchText.feedSettings),
            ),
          ],
        ),
      ],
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
    this.languages = const <String>[],
    this.onOpenLanguages,
    this.onRemoveLanguage,
    this.onClearLanguages,
    this.overVideo = false,
  });
  final TwitchFeedTab tab;
  final ValueChanged<TwitchFeedTab> onSelected;
  final VoidCallback onTools;
  final String? section;
  final bool filtered;
  final List<String> languages;
  final VoidCallback? onOpenLanguages;
  final ValueChanged<String>? onRemoveLanguage;
  final VoidCallback? onClearLanguages;

  /// The compact variant that floats over a full-bleed video (the Clips tab):
  /// white labels and underline whatever the theme is, the tools action at the
  /// end of the tab row, and no heading row.
  final bool overVideo;

  Widget _tabs(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final TwitchPalette palette = TwitchPalette.of(context);
    final Color selectedColor = overVideo ? Colors.white : palette.accentText;
    final Color idleColor = overVideo
        ? const Color(0xB3FFFFFF)
        : theme.colorScheme.onSurfaceVariant;
    return SingleChildScrollView(
      scrollDirection: Axis.horizontal,
      padding: const EdgeInsets.symmetric(horizontal: 18),
      child: Row(
        children: <Widget>[
          for (final TwitchFeedTab t in TwitchFeedTab.values)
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
                            width: 2.5,
                            color: t == tab && section == null
                                ? selectedColor
                                : Colors.transparent,
                          ),
                        ),
                      ),
                      child: Padding(
                        padding: const EdgeInsets.only(bottom: 3),
                        child: Text(
                          t.title,
                          style: theme.textTheme.titleMedium?.copyWith(
                            fontWeight: t == tab && section == null
                                ? FontWeight.w700
                                : FontWeight.w500,
                            color: t == tab && section == null
                                ? selectedColor
                                : idleColor,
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
    );
  }

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final TwitchPalette palette = TwitchPalette.of(context);
    final bool hasActiveLanguages = filtered || languages.isNotEmpty;
    if (overVideo) {
      return Row(
        children: <Widget>[
          Expanded(child: _tabs(context)),
          FushiIconButtonControl(
            tooltip: TwitchText.feedToolsTooltip,
            onPressed: onTools,
            icon: const FushiIcon(FushiIcons.settings, color: Colors.white),
          ),
          const SizedBox(width: 4),
        ],
      );
    }
    final bool showLanguageControls =
        section == null && tab != TwitchFeedTab.clips;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        _tabs(context),
        const SizedBox(height: 8),
        Row(
          children: <Widget>[
            const SizedBox(width: 15),
            Expanded(
              child: Text(
                section ??
                    (tab == TwitchFeedTab.clips
                        ? TwitchText.clipsHeading
                        : TwitchText.liveNowHeading),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: theme.textTheme.titleMedium?.copyWith(
                  fontWeight: FontWeight.w700,
                ),
              ),
            ),
            if (showLanguageControls && onOpenLanguages != null) ...<Widget>[
              const SizedBox(width: 8),
              TwitchLanguageFilterButton(
                selected: languages,
                onPressed: onOpenLanguages!,
              ),
            ],
            FushiIconButtonControl(
              tooltip: TwitchText.feedToolsTooltip,
              onPressed: onTools,
              icon: FushiIcon(
                FushiIcons.settings,
                color: hasActiveLanguages ? palette.accentText : null,
              ),
            ),
          ],
        ),
        if (showLanguageControls &&
            languages.isNotEmpty &&
            onRemoveLanguage != null)
          TwitchActiveLanguageChips(
            languages: languages,
            onRemove: onRemoveLanguage!,
            onClearAll: onClearLanguages,
          ),
      ],
    );
  }
}

typedef _Play =
    Future<void> Function(BuildContext, String, [TwitchStream?, TwitchUser?]);

class _Catalog extends StatefulWidget {
  const _Catalog({
    super.key,
    required this.hub,
    required this.client,
    required this.active,
    required this.initialTab,
    required this.languages,
    required this.settings,
    required this.onPlay,
    required this.onPlayRecording,
    required this.updateLanguages,
    required this.error,
  });
  final TwitchSessionHub hub;
  final TwitchClient client;
  final bool active;
  final TwitchFeedTab initialTab;
  final List<String> languages;
  final ValueChanged<Set<String>> updateLanguages;
  final VoidCallback settings;
  final _Play onPlay;
  final TwitchPlayRecording? onPlayRecording;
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
        builder: (BuildContext _) => TwitchChannelPage(
          login: login,
          dataSource: ClientTwitchChannelDataSource(widget.client),
          onPlayLive: (BuildContext ctx, String ch, TwitchStream? stream) =>
              widget.onPlay(ctx, ch, stream),
          tryPlayVod: _vodHook(widget.onPlayRecording, widget.client),
          tryPlayClip: _clipHook(widget.onPlayRecording, widget.client),
          sessionListenable: widget.hub,
          isSessionActive: () => widget.hub.holdsSession(widget.client),
          onOpenSettings: widget.settings,
        ),
      ),
    );
  }

  Future<void> _openLanguagePicker() async {
    await showTwitchLanguagePicker(
      context,
      selected: widget.languages,
      onApply: (List<String> next) {
        if (!mounted) return;
        widget.updateLanguages(next.toSet());
      },
    );
  }

  Future<void> _tools() async {
    bool openLanguagePicker = false;
    final _FeedAction? action = await adaptiveModalSheet<_FeedAction>(
      context: context,
      md3Theme: twitchThemeOf(context),
      builder: (BuildContext sheetContext) => TwitchThemeScope(
        child: SafeArea(
          child: SingleChildScrollView(
            padding: const EdgeInsets.all(16),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              mainAxisSize: MainAxisSize.min,
              children: <Widget>[
                FushiListItem(
                  leading: const FushiIcon(FushiIcons.language),
                  title: const Text(TwitchText.feedLanguagesSheetTitle),
                  subtitle: Text(twitchLanguageFilterSummary(widget.languages)),
                  trailing: const FushiIcon(FushiIcons.chevronRight),
                  onTap: () {
                    openLanguagePicker = true;
                    Navigator.of(sheetContext).pop();
                  },
                ),
                for (final _FeedAction item in _FeedAction.values)
                  FushiListItem(
                    title: Text(item.title),
                    onTap: () => Navigator.of(sheetContext).pop(item),
                  ),
              ],
            ),
          ),
        ),
      ),
    );
    if (!mounted) return;
    if (openLanguagePicker) {
      await _openLanguagePicker();
      return;
    }
    if (action == null) return;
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

  Future<ResolvedPlaybackSource?> _resolveInlinePreview(String channel) async {
    final TwitchSessionHub hub = widget.hub;
    if (hub.playbackSource == TwitchPlaybackSource.officialPlayer ||
        !(hub.hasActiveResolverEndpoints || hub.useInternalApi)) {
      return null;
    }
    try {
      await hub.ensurePlayerSession(widget.client);
      // `auto`: the user's endpoints first and, only with the internal API
      // switched on, Twitch's own streams next. The core decides.
      final ResolvedPlaybackSource source = await widget.client.resolve(
        channel: channel,
        resolver: 'auto',
      );
      unawaited(hub.recordWorkingProxyPreset(source.recovery.endpointId));
      return source;
    } on Object {
      return null;
    }
  }

  /// The playable file of a clip when the user opted into Twitch's internal
  /// API; null plays the clip in the official embed.
  Future<ResolvedPlaybackSource?> _resolveClipMedia(String clipId) async {
    final TwitchSessionHub hub = widget.hub;
    if (!hub.internalApiInUse) return null;
    try {
      await hub.ensurePlayerSession(
        widget.client,
        use: TwitchSessionUse.recording,
      );
      final ResolvedPlaybackSource source = await widget.client.resolve(
        clipId: clipId,
        resolver: 'direct',
      );
      return isValidTwitchPlaybackSource(
            source,
            mediaTypes: const <String>{'mp4'},
          )
          ? source
          : null;
    } on Object {
      return null;
    }
  }

  /// The Helix `started_at` that bounds a clip window; null reaches back
  /// without limit.
  static DateTime? _clipsStart(TwitchClipsWindow window) => switch (window) {
    TwitchClipsWindow.day => DateTime.now().toUtc().subtract(
      const Duration(days: 1),
    ),
    TwitchClipsWindow.week => DateTime.now().toUtc().subtract(
      const Duration(days: 7),
    ),
    TwitchClipsWindow.all => null,
  };

  void _openClipFull(TwitchClip clip) {
    final Uri? embed = twitchOfficialClipEmbedUri(clip.id);
    if (embed == null) return;
    Navigator.of(context).push(
      adaptivePageRoute<void>(
        context: context,
        builder: (BuildContext _) => TwitchEmbedPlayerPage(
          channel: clip.broadcasterName.toLowerCase(),
          title: clip.title.isNotEmpty ? clip.title : clip.broadcasterName,
          embedUriOverride: embed,
          externalUriOverride: twitchExternalUri(clip.url),
          onOpenChannel: () => _profile(clip.broadcasterName.toLowerCase()),
        ),
      ),
    );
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
      tab == TwitchFeedTab.live ? null : game?.id,
      live ? langs.join(',') : '',
      revision,
    ));
    final double chromeInset = FushiFloatingChromeInset.of(context);
    // A route pushed over the feed (a channel, a player, settings) leaves
    // this widget mounted: previews and clips must stop while it covers it.
    final bool active =
        widget.active && (ModalRoute.of(context)?.isCurrent ?? true);
    TwitchFeedTabs tabsFor({bool overVideo = false}) => TwitchFeedTabs(
      tab: tab,
      section: discovery?.title,
      filtered: langs.isNotEmpty,
      languages: langs,
      overVideo: overVideo,
      onOpenLanguages: _openLanguagePicker,
      onRemoveLanguage: (String code) =>
          widget.updateLanguages(<String>{...langs}..remove(code)),
      onClearLanguages: () => widget.updateLanguages(const <String>{}),
      onTools: _tools,
      onSelected: (TwitchFeedTab t) => setState(() {
        tab = t;
        discovery = null;
        category = null;
        query = '';
      }),
    );
    final TwitchFeedTabs feedTabs = tabsFor();
    final List<Widget> headerSlivers = <Widget>[
      if (chromeInset > 0)
        SliverToBoxAdapter(child: SizedBox(height: chromeInset)),
      SliverToBoxAdapter(child: feedTabs),
      if (game != null && tab != TwitchFeedTab.live)
        SliverToBoxAdapter(
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12),
            child: Align(
              alignment: Alignment.centerLeft,
              child: FushiTextButton(
                onPressed: () => setState(() => category = null),
                child: Text('${game.name} ×'),
              ),
            ),
          ),
        ),
      if (search)
        SliverToBoxAdapter(
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
            child: KeyedSubtree(
              key: ValueKey<_FeedAction?>(discovery),
              child: _QueryField(
                label: discovery!.title,
                onSubmit: (String text) => setState(() => query = text.trim()),
              ),
            ),
          ),
        ),
      if (widget.error != null)
        SliverToBoxAdapter(
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 15, vertical: 4),
            child: Text(widget.error!),
          ),
        ),
    ];

    if (search && query.isEmpty) {
      return CustomScrollView(slivers: headerSlivers);
    }
    return switch (discovery) {
      null when tab == TwitchFeedTab.clips => TwitchClipsPager(
        key: key,
        active: active,
        topChrome: Padding(
          padding: EdgeInsets.only(top: chromeInset),
          child: tabsFor(overVideo: true),
        ),
        categories: () => client.topCategories(),
        resolveClipMedia: _resolveClipMedia,
        clips: (String gameId, String? cursor, TwitchClipsWindow window) =>
            client.clips(
              gameId: gameId,
              cursor: cursor,
              startedAt: _clipsStart(window),
            ),
        fetchUsers: (List<String> ids) => client.users(ids: ids),
        fetchLiveStreams: (List<String> ids) async =>
            (await client.streams(userIds: ids)).items,
        onOpenChannel: _profile,
        onExpandClip: _openClipFull,
      ),
      null when tab == TwitchFeedTab.live => TwitchLiveDiscoveryView(
        key: key,
        active: active,
        headerSlivers: headerSlivers,
        selectedCategory: game,
        onCategoryChanged: (TwitchCategory? next) =>
            setState(() => category = next),
        fetchCategories: () => client.topCategories(),
        fetchFollowedCarousel: () => client.followedCarousel(),
        fetchUsers: (List<String> ids) => client.users(ids: ids),
        fetchChannels: (List<String> ids) => client.channels(ids),
        resolvePreview: _resolveInlinePreview,
        fetchStreams: (String? cursor) async {
          final TwitchPage<TwitchStream> page = await client.streams(
            cursor: cursor,
            languages: langs,
            gameIds: game == null ? const <String>[] : <String>[game.id],
          );
          return TwitchPage<TwitchStream>(
            page.items
                .where(
                  (TwitchStream s) => twitchLanguageAllowed(langs, s.language),
                )
                .toList(),
            page.cursor,
          );
        },
        onPlay: (TwitchStream s, TwitchUser? u) =>
            widget.onPlay(context, s.userLogin, s, u),
        onProfile: _profile,
      ),
      null => TwitchLiveList(
        key: key,
        headerSlivers: headerSlivers,
        fetchUsers: (List<String> ids) => client.users(ids: ids),
        fetch: (String? cursor) async {
          final TwitchPage<TwitchStream> page = await client.followedStreams(
            cursor: cursor,
          );
          return TwitchPage<TwitchStream>(
            page.items
                .where(
                  (TwitchStream s) => twitchLanguageAllowed(langs, s.language),
                )
                .toList(),
            page.cursor,
          );
        },
        onPlay: (TwitchStream s) => widget.onPlay(context, s.userLogin, s),
        onProfile: (TwitchStream s) => _profile(s.userLogin),
      ),
      _FeedAction.games || _FeedAction.findGames => _Paged<TwitchCategory>(
        key: key,
        headerSlivers: headerSlivers,
        horizontalPadding: 12,
        fetch: (String? cursor) => search
            ? client.searchCategories(query, cursor: cursor)
            : client.topCategories(cursor: cursor),
        item: (TwitchCategory g) => FushiListItem(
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
        headerSlivers: headerSlivers,
        horizontalPadding: 12,
        fetch: (String? cursor) => client.searchChannels(query, cursor: cursor),
        item: (TwitchSearchChannel c) => FushiListItem(
          title: Text(c.displayName),
          subtitle: Text(c.title),
          trailing: Text(c.isLive ? 'Live' : 'Offline'),
          onTap: () => _profile(c.login),
        ),
      ),
      _FeedAction.refresh ||
      _FeedAction.settings => CustomScrollView(slivers: headerSlivers),
    };
  }
}

/// The stream listing carries channel IDs but no avatars. Load profiles in
/// one batch per page without delaying the rows or changing their geometry.
class TwitchLiveList extends StatefulWidget {
  const TwitchLiveList({
    super.key,
    required this.fetch,
    required this.fetchUsers,
    required this.onPlay,
    required this.onProfile,
    this.headerSlivers = const <Widget>[],
  });
  final Future<TwitchPage<TwitchStream>> Function(String? cursor) fetch;
  final Future<List<TwitchUser>> Function(List<String> ids) fetchUsers;
  final ValueChanged<TwitchStream> onPlay, onProfile;
  final List<Widget> headerSlivers;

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
    headerSlivers: widget.headerSlivers,
    fetch: _fetch,
    item: (TwitchStream s) => TwitchStreamCard(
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
    this.headerSlivers = const <Widget>[],
    this.horizontalPadding = 0,
  });
  final Future<TwitchPage<T>> Function(String? cursor) fetch;
  final Widget Function(T item) item;
  final bool live;
  final List<Widget> headerSlivers;
  final double horizontalPadding;
  @override
  State<_Paged<T>> createState() => _PagedState<T>();
}

class _PagedState<T> extends State<_Paged<T>> {
  final List<T> _items = <T>[];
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
      final TwitchPage<T> page = await widget.fetch(_cursor);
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
      child: CustomScrollView(
        slivers: <Widget>[
          ...widget.headerSlivers,
          SliverPadding(
            padding: EdgeInsets.fromLTRB(
              widget.horizontalPadding,
              widget.live ? 0 : 8,
              widget.horizontalPadding,
              100,
            ),
            sliver: SliverList.builder(
              itemCount: _items.length + 1,
              itemBuilder: (BuildContext context, int offset) {
                if (offset == _items.length) {
                  return Center(
                    child: Column(
                      children: <Widget>[
                        if (_loading)
                          adaptiveIndicator(context: context)
                        else ...<Widget>[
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
          ),
        ],
      ),
    );
  }
}
