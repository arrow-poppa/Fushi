/// Official Twitch embedded player screen (`https://player.twitch.tv`) hosted
/// inside Fushi's `flutter_inappwebview`, paired with Fushi's native
/// [VideoLiveChatPanel] for Immersion Kit dictionary lookup and Anki mining.
///
/// Security & platform invariants:
/// * Gated strictly by [isTwitchSourcesAvailable] (never branches on iOS directly).
/// * Never injects Twitch OAuth tokens, cookies, or user identifiers into the
///   WebView, and never enables Android `incognito` (which clears global WebView
///   cookies).
/// * Protects process stability with [WebViewDeathGuard], providing non-null
///   `onRenderProcessGone` and `onWebContentProcessDidTerminate` callbacks.
/// * Uses Fushi design-system widgets, `material_ui`, `FushiIcons`, and motion
///   tokens exclusively.
library;

import 'dart:async';

import 'package:flutter_inappwebview/flutter_inappwebview.dart';
import 'package:fushi/src/media/video/live_chat_lookup.dart';
import 'package:fushi/src/media/video/twitch/twitch_gate.dart';
import 'package:fushi/src/media/video/twitch/twitch_live_chat_controller.dart'
    show TwitchPlayerChannelInfo;
import 'package:fushi/src/media/video/twitch/twitch_playback_launcher.dart';
import 'package:fushi/src/media/video/twitch/twitch_stream_card.dart';
import 'package:fushi/src/media/video/twitch/twitch_strings.dart';
import 'package:fushi/src/media/video/twitch/twitch_theme.dart';
import 'package:fushi/src/media/video/video_live_chat_controller.dart';
import 'package:fushi/src/media/video/video_live_chat_panel.dart';
import 'package:fushi/src/media/video/video_push_aside_column.dart';
import 'package:fushi/src/utils/adaptive/adaptive_widgets.dart';
import 'package:fushi/src/utils/components/fushi_icon_button.dart';
import 'package:fushi/src/utils/components/fushi_inline_notice.dart';
import 'package:fushi/src/utils/components/fushi_material_components.dart';
import 'package:fushi/src/utils/components/fushi_motion_tokens.dart';
import 'package:fushi/src/utils/components/glass/fushi_glass_buttons.dart';
import 'package:fushi/src/utils/components/glass/fushi_icon.dart';
import 'package:fushi/src/utils/fushi_icons.dart';
import 'package:fushi/src/webview/webview_death_guard.dart';
import 'package:material_ui/material_ui.dart';
import 'package:url_launcher/url_launcher.dart';

/// Builder hook allowing widget tests to substitute a stub surface for the
/// platform WebView while verifying the exact [embedUri] and reload lifecycle.
typedef TwitchEmbedWebViewBuilder =
    Widget Function(
      BuildContext context,
      Uri embedUri,
      int reloadGeneration,
      VoidCallback onLoaded,
    );

/// Callback fired when the user taps or drag-selects text in live chat to open
/// Fushi's dictionary lookup / Anki mining popup.
typedef TwitchEmbedChatLookup =
    void Function(LiveChatLookup lookup, Rect charRect);

/// Compact Twitch-style channel bar that opens the channel page on tap.
class TwitchPlayerChannelHeader extends StatelessWidget {
  const TwitchPlayerChannelHeader({super.key, required this.info, this.onTap});

  final TwitchPlayerChannelInfo info;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final TwitchPalette palette = TwitchPalette.of(context);
    final int? viewers = info.viewerCount;
    final String meta = <String>[
      if (info.category.isNotEmpty) info.category,
      if (viewers != null)
        '${twitchFormatCompactCount(context, viewers)} viewers',
    ].join(' · ');
    return DecoratedBox(
      key: const ValueKey<String>('twitch-player-channel-header'),
      decoration: BoxDecoration(
        color: palette.surface,
        border: Border(bottom: BorderSide(color: palette.border, width: 0.5)),
      ),
      child: FushiPlainButton(
        onPressed: onTap,
        borderRadius: BorderRadius.zero,
        semanticLabel: 'Open ${info.displayName} channel',
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
          child: Row(
            children: <Widget>[
              ClipOval(
                child: SizedBox.square(
                  dimension: 36,
                  child: TwitchThumbnail(
                    source: (_, _) => info.avatarUrl,
                    placeholder: ColoredBox(
                      color: palette.surfaceButton,
                      child: Center(
                        child: Text(
                          info.displayName.isEmpty
                              ? '?'
                              : info.displayName.characters.first.toUpperCase(),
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
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: <Widget>[
                    Row(
                      children: <Widget>[
                        Flexible(
                          child: Text(
                            info.displayName,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: theme.textTheme.titleSmall?.copyWith(
                              fontWeight: FontWeight.w700,
                              color: palette.textPrimary,
                            ),
                          ),
                        ),
                        if (info.isPartner) ...<Widget>[
                          const SizedBox(width: 4),
                          const TwitchVerifiedBadge(size: 14),
                        ],
                      ],
                    ),
                    if (info.title.isNotEmpty)
                      Text(
                        info.title,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: theme.textTheme.bodySmall?.copyWith(
                          color: palette.textPrimary,
                        ),
                      ),
                    if (meta.isNotEmpty)
                      Text(
                        meta,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: theme.textTheme.labelSmall?.copyWith(
                          color: palette.textSecondary,
                        ),
                      ),
                  ],
                ),
              ),
              if (onTap != null) ...<Widget>[
                const SizedBox(width: 6),
                FushiIcon(
                  FushiIcons.chevronRight,
                  size: 18,
                  color: palette.textSecondary,
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}

class TwitchEmbedPlayerPage extends StatefulWidget {
  const TwitchEmbedPlayerPage({
    super.key,
    required this.channel,
    required this.title,
    this.chat,
    this.ownsChat = true,
    this.fallbackNotice,
    this.onRetry,
    this.channelInfo,
    this.onOpenChannel,
    this.embedUriOverride,
    this.externalUriOverride,
    this.onChatLookup,
    this.lookupClosed,
    this.webViewBuilder,
    this.onOpenExternal,
    this.gate,
  });

  final String channel;
  final String title;
  final VideoLiveChatController? chat;
  final bool ownsChat;

  /// Optional plain-language notice shown when the video source failed and the
  /// official Twitch player took over.
  final String? fallbackNotice;

  /// Optional action shown in the fallback banner: try the video source again,
  /// in Fushi's libmpv player.
  final VoidCallback? onRetry;

  /// Optional compact channel bar shown with the player/chat; tapping calls
  /// [onOpenChannel].
  final TwitchPlayerChannelInfo? channelInfo;
  final VoidCallback? onOpenChannel;

  /// Optional override embed URI (used for VODs and Clips).
  final Uri? embedUriOverride;

  /// Optional override external Twitch URI (used for VODs and Clips).
  final Uri? externalUriOverride;

  /// Optional lookup handler wiring live chat taps/selections into Fushi's
  /// shared dictionary lookup & Anki mining popup.
  final TwitchEmbedChatLookup? onChatLookup;

  /// Notifies when the dictionary lookup stack closes so live chat resumes.
  final Listenable? lookupClosed;

  /// Test override for the embedded WebView surface.
  final TwitchEmbedWebViewBuilder? webViewBuilder;

  /// Test override for opening the channel externally on Twitch.
  final Future<bool> Function(Uri uri)? onOpenExternal;

  /// Test override for [isTwitchSourcesAvailable].
  final bool Function()? gate;

  @override
  State<TwitchEmbedPlayerPage> createState() => _TwitchEmbedPlayerPageState();
}

class _TwitchEmbedPlayerPageState extends State<TwitchEmbedPlayerPage> {
  /// The least height a chat stacked under the player is worth: a header, a few
  /// lines and the composer.
  static const double _minStackedChatHeight = 200;

  final VideoLiveChatHitTester _chatHitTester = VideoLiveChatHitTester();
  InAppWebViewController? _webController;
  late final WebViewDeathGuard _deathGuard = WebViewDeathGuard(
    surface: 'twitch_embed_player',
    flushBeforeRebuild: _clearWebController,
    afterRebuild: () {
      if (mounted) setState(() => _loading = true);
    },
    reporter: (String _, String _) {},
  );

  bool _chatVisible = true;
  bool _noticeDismissed = false;
  bool _loading = true;
  int _reloadGeneration = 0;

  @override
  void initState() {
    super.initState();
    widget.lookupClosed?.addListener(_onLookupClosed);
  }

  @override
  void didUpdateWidget(TwitchEmbedPlayerPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.lookupClosed, widget.lookupClosed)) {
      oldWidget.lookupClosed?.removeListener(_onLookupClosed);
      widget.lookupClosed?.addListener(_onLookupClosed);
    }
    if (!identical(oldWidget.chat, widget.chat)) {
      oldWidget.chat?.freeze(_chatHitTester, false);
    }
  }

  @override
  void dispose() {
    widget.lookupClosed?.removeListener(_onLookupClosed);
    widget.chat?.freeze(_chatHitTester, false);
    if (widget.ownsChat) {
      widget.chat?.dispose();
    }
    _webController = null;
    super.dispose();
  }

  Future<void> _clearWebController() async {
    _webController = null;
  }

  void _onLookupClosed() {
    widget.chat?.freeze(_chatHitTester, false);
  }

  void _reloadPlayer() {
    final InAppWebViewController? controller = _webController;
    setState(() {
      _loading = true;
      _reloadGeneration++;
    });
    if (controller != null) {
      unawaited(controller.reload());
    }
  }

  Future<void> _openExternal() async {
    final Uri? uri =
        widget.externalUriOverride ??
        Uri.tryParse(
          'https://www.twitch.tv/${widget.channel.trim().toLowerCase()}',
        );
    if (uri == null || uri.scheme != 'https') return;
    final Future<bool> Function(Uri)? override = widget.onOpenExternal;
    if (override != null) {
      await override(uri);
      return;
    }
    await launchUrl(uri, mode: LaunchMode.externalApplication);
  }

  void _handleChatLookup(
    LiveChatEntry message,
    int graphemeIndex,
    Rect charRect, {
    int? end,
  }) {
    final TwitchEmbedChatLookup? handler = widget.onChatLookup;
    if (handler == null || message.text.trim().isEmpty) return;
    final LiveChatLookup? lookup = LiveChatLookup.at(
      message.text,
      graphemeIndex,
      end: end,
      includePhrases: true,
    );
    if (lookup == null) return;
    widget.chat?.freeze(_chatHitTester, true);
    handler(lookup, charRect);
  }

  Widget _buildDefaultWebView(Uri embedUri) {
    return KeyedSubtree(
      key: _deathGuard.rebuildKey,
      child: InAppWebView(
        key: ValueKey<String>(
          'twitch-embed-webview-${widget.channel}-$_reloadGeneration',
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
          _webController = controller;
        },
        onLoadStart: (InAppWebViewController _, WebUri? __) {
          if (mounted && !_loading) setState(() => _loading = true);
        },
        onLoadStop: (InAppWebViewController _, WebUri? __) {
          if (mounted && _loading) setState(() => _loading = false);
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

  Widget _buildPlayerSurface(BuildContext context, Uri embedUri) {
    final TwitchEmbedWebViewBuilder? customBuilder = widget.webViewBuilder;
    final Widget surface = customBuilder != null
        ? customBuilder(context, embedUri, _reloadGeneration, () {
            if (mounted && _loading) setState(() => _loading = false);
          })
        : _buildDefaultWebView(embedUri);
    return ColoredBox(
      color: Colors.black,
      child: Stack(
        fit: StackFit.expand,
        children: <Widget>[
          surface,
          if (_loading && customBuilder == null)
            Center(child: adaptiveIndicator(context: context)),
        ],
      ),
    );
  }

  Widget? _buildFallbackBanner() {
    final String? notice = widget.fallbackNotice;
    if (notice == null || notice.isEmpty || _noticeDismissed) return null;
    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 8, 12, 8),
      child: FushiInlineNotice(
        key: const ValueKey<String>('twitch-embed-fallback-notice'),
        severity: FushiNoticeSeverity.info,
        message: notice,
        actions: <Widget>[
          if (widget.onRetry != null)
            FushiFilledButton(
              key: const ValueKey<String>('twitch-embed-retry'),
              onPressed: widget.onRetry,
              child: const Text(TwitchText.embedRetry),
            ),
          FushiTextButton(
            onPressed: () => setState(() => _noticeDismissed = true),
            child: const Text(TwitchText.dismiss),
          ),
        ],
      ),
    );
  }

  Widget _buildChatPanel(
    BuildContext context, {
    required VideoLiveChatController chat,
    required double width,
    required EdgeInsets safeInsets,
    Widget? channelBar,
    VoidCallback? onClose,
  }) {
    final ColorScheme colorScheme = Theme.of(context).colorScheme;
    return VideoLiveChatPanel(
      key: const ValueKey<String>('twitch-embed-live-chat'),
      chat: chat,
      onLookup: _handleChatLookup,
      onSelection: (LiveChatEntry message, int start, int end, Rect rect) =>
          _handleChatLookup(message, start, rect, end: end),
      colorScheme: colorScheme,
      width: width,
      safeAreaInsets: safeInsets,
      showAuthor: true,
      headerBanner: channelBar,
      onClose: onClose,
      hitTester: _chatHitTester,
    );
  }

  Widget _buildSignedOutChatHint(
    BuildContext context, {
    EdgeInsets padding = const EdgeInsets.all(24),
  }) {
    final ThemeData theme = Theme.of(context);
    return Center(
      child: Padding(
        padding: padding,
        child: Text(
          TwitchText.embedChatSignInHint,
          textAlign: TextAlign.center,
          style: theme.textTheme.bodyMedium?.copyWith(
            color: theme.colorScheme.onSurfaceVariant,
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final bool available = widget.gate?.call() ?? isTwitchSourcesAvailable;
    if (!available) return const SizedBox.shrink();
    return TwitchThemeScope(child: Builder(builder: _buildThemed));
  }

  Widget _buildThemed(BuildContext context) {
    final Uri? embedUri =
        widget.embedUriOverride ?? twitchOfficialEmbedUri(widget.channel);
    final VideoLiveChatController? chat = widget.chat;
    final ThemeData theme = Theme.of(context);
    final Widget? banner = _buildFallbackBanner();
    final TwitchPlayerChannelInfo? info = widget.channelInfo;
    final Widget? channelBar = info == null
        ? null
        : TwitchPlayerChannelHeader(info: info, onTap: widget.onOpenChannel);

    return FushiPageScaffold(
      title: widget.title.isNotEmpty ? widget.title : widget.channel,
      subtitle: widget.title.isNotEmpty && widget.title != widget.channel
          ? widget.channel
          : null,
      // Stacked below the header: a fixed player that must not be covered, and a
      // chat that scrolls on its own, leave nothing to scroll under it.
      extendBodyBehindHeader: false,
      actions: <Widget>[
        if (chat != null)
          FushiIconButton(
            tooltip: TwitchText.embedToggleChat,
            selected: _chatVisible,
            enabledColor: _chatVisible ? theme.colorScheme.primary : null,
            onTap: () => setState(() => _chatVisible = !_chatVisible),
            icon: FushiIcons.forum,
          ),
        FushiIconButton(
          tooltip: TwitchText.embedReload,
          enabled: embedUri != null,
          onTap: embedUri == null ? null : _reloadPlayer,
          icon: FushiIcons.refresh,
        ),
        FushiIconButton(
          tooltip: TwitchText.embedOpenExternal,
          enabled: embedUri != null,
          onTap: embedUri == null ? null : _openExternal,
          icon: FushiIcons.openInNew,
        ),
      ],
      body: embedUri == null
          ? const Center(child: Text(TwitchText.embedInvalidChannel))
          : LayoutBuilder(
              builder: (BuildContext context, BoxConstraints constraints) {
                // The window's orientation, not the constraints': the keyboard
                // over a portrait phone must not turn the layout sideways.
                // Side by side on a wide window, and also where a full-width
                // 16:9 player would leave the chat below it no room.
                final bool sideBySide =
                    MediaQuery.orientationOf(context) ==
                        Orientation.landscape &&
                    (constraints.maxWidth >= 720 ||
                        constraints.maxHeight - constraints.maxWidth * 9 / 16 <
                            _minStackedChatHeight);
                final EdgeInsets padding = MediaQuery.paddingOf(context);
                // A live channel without a chat controller: nobody is signed
                // in. Videos and clips have no chat to miss.
                final bool signedOutOfChat =
                    chat == null && widget.embedUriOverride == null;
                if (sideBySide) {
                  final double chatWidth = (constraints.maxWidth * 0.30).clamp(
                    260.0,
                    420.0,
                  );
                  final Widget playerColumn = Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: <Widget>[
                      if (banner != null) banner,
                      Expanded(child: _buildPlayerSurface(context, embedUri)),
                      if (channelBar != null && (chat == null || !_chatVisible))
                        channelBar,
                      if (signedOutOfChat)
                        _buildSignedOutChatHint(
                          context,
                          padding: EdgeInsets.fromLTRB(
                            16,
                            8,
                            16,
                            8 + padding.bottom,
                          ),
                        ),
                    ],
                  );
                  if (chat == null) return playerColumn;
                  return VideoPushAsideRow(
                    open: _chatVisible,
                    width: chatWidth + padding.right,
                    duration: fushiMotionDuration(context, FushiMotion.short),
                    curve: FushiMotion.standard,
                    gapColor: theme.colorScheme.surfaceContainerLow,
                    content: playerColumn,
                    builder: (BuildContext _) => _buildChatPanel(
                      context,
                      chat: chat,
                      width: chatWidth,
                      safeInsets: EdgeInsets.only(
                        right: padding.right,
                        bottom: padding.bottom,
                      ),
                      channelBar: channelBar,
                      onClose: () => setState(() => _chatVisible = false),
                    ),
                  );
                }
                return Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: <Widget>[
                    if (banner != null) banner,
                    AspectRatio(
                      aspectRatio: 16 / 9,
                      child: _buildPlayerSurface(context, embedUri),
                    ),
                    // A visible chat shows the channel bar as its title.
                    if (channelBar != null && !(chat != null && _chatVisible))
                      channelBar,
                    if (chat != null && _chatVisible)
                      Expanded(
                        child: _buildChatPanel(
                          context,
                          chat: chat,
                          width: constraints.maxWidth,
                          safeInsets: EdgeInsets.only(bottom: padding.bottom),
                          channelBar: channelBar,
                        ),
                      )
                    else if (signedOutOfChat)
                      Expanded(child: _buildSignedOutChatHint(context)),
                  ],
                );
              },
            ),
    );
  }
}
