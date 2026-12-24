/// Twitch's own sign-in page in Fushi's browser, and the browser side of
/// [TwitchWebSignIn] (`twitch_web_sign_in.dart` has the steps and the reasons).
///
/// The page is Twitch's, unchanged: no script of Fushi runs in it, no field is
/// read, no message channel is opened, the user agent is the browser's own and
/// the header shows the host the page is really on. What Fushi looks at is
/// whether the session cookie is there.
library;

import 'dart:async';

import 'package:flutter/foundation.dart'
    show TargetPlatform, defaultTargetPlatform;
import 'package:flutter_inappwebview/flutter_inappwebview.dart';
import 'package:fushi/i18n/strings.g.dart';
import 'package:fushi/src/media/manga/cookie/manga_web_view_environment.dart';
import 'package:fushi/src/media/video/twitch/twitch_prefs.dart';
import 'package:fushi/src/media/video/twitch/twitch_session_hub.dart';
import 'package:fushi/src/media/video/twitch/twitch_theme.dart';
import 'package:fushi/src/media/video/twitch/twitch_web_sign_in.dart';
import 'package:fushi/src/utils/adaptive/adaptive_widgets.dart';
import 'package:fushi/src/utils/app_ui_scale.dart';
import 'package:fushi/src/utils/components/fushi_inline_notice.dart';
import 'package:fushi/src/utils/components/fushi_loading_view.dart';
import 'package:fushi/src/utils/components/fushi_material_components.dart';
import 'package:fushi/src/utils/components/fushi_staggered_entrance.dart';
import 'package:fushi/src/utils/components/glass/fushi_glass_buttons.dart';
import 'package:fushi/src/utils/components/glass/fushi_icon.dart';
import 'package:fushi/src/utils/fushi_icons.dart';
import 'package:fushi/src/utils/misc/error_log_service.dart';
import 'package:fushi_core/fushi_core.dart' show FushiDatabase;
import 'package:material_ui/material_ui.dart';

/// Signs in on twitch.tv for [hub] and links the session.
Future<TwitchWebSignInResult> signInToTwitchWeb(
  NavigatorState navigator,
  TwitchSessionHub hub,
) => hub.webSignIn.run(_SignInHost(navigator, hub));

/// Removes what a sign-in left in the browser when the app was killed during
/// it. Called once at the start of the app; it reads one preference unless
/// there is something to do.
Future<void> finishInterruptedTwitchWebSignIn(FushiDatabase database) async {
  try {
    await TwitchSessionHub.instance.webSignIn.cleanUpAfterKill(
      _Browser(() => TwitchPrefsStore.forDatabase(database)),
    );
  } on Object catch (error, stack) {
    // The mark is still there: the next start tries again.
    ErrorLogService.instance.log(
      'TwitchWebSignIn.cleanUpAfterKill',
      'clean-up failed: '
          '${error is TwitchWebSignInException ? error.code : error.runtimeType}',
      stack,
    );
  }
}

/// The store of the browser every page of Fushi shares.
class _Browser implements TwitchWebBrowser {
  _Browser(this._prefs);

  final TwitchPrefsStore Function() _prefs;

  /// Windows only: the environment both the page and the cookies belong to.
  WebViewEnvironment? environment;

  @override
  Future<TwitchWebCookieJar> openJar() async {
    environment = await MangaWebViewEnvironment.obtain();
    if (environment == null &&
        defaultTargetPlatform == TargetPlatform.windows) {
      // The page and the cookie manager would each make their own default one,
      // and the cookies of the page could be neither read nor removed.
      throw const TwitchWebSignInException('browser_unavailable');
    }
    return PluginTwitchWebCookieJar(
      CookieManager.instance(webViewEnvironment: environment),
      oneHostHasNoDomain: defaultTargetPlatform == TargetPlatform.android,
    );
  }

  @override
  Future<bool> isMarked() => _prefs().isWebSignInPending();

  @override
  Future<void> setMarked({required bool marked}) =>
      _prefs().setWebSignInPending(pending: marked);
}

final class _SignInHost extends _Browser implements TwitchWebSignInHost {
  _SignInHost(this._navigator, this._hub) : super(() => _hub.prefs!);

  final NavigatorState _navigator;
  final TwitchSessionHub _hub;

  @override
  Future<void> checkReady() async {
    // First, because it also reads the settings the next line asks about.
    await _hub.ensureReady();
    if (!_hub.directPlaybackAllowed) {
      throw const TwitchWebSignInException('official_player');
    }
    if (_hub.sessionState != TwitchSessionState.signedIn) {
      throw const TwitchWebSignInException('signed_out');
    }
  }

  @override
  Future<TwitchWebPageEnd> showPage(TwitchWebCookies cookies) =>
      showTwitchWebSignInPage(
        _navigator,
        (BuildContext _, ValueChanged<TwitchWebPageEnd> onEnd) =>
            TwitchWebSignInPage(
              cookies: cookies,
              environment: environment,
              onEnd: onEnd,
            ),
      );

  @override
  Future<void> link(String token) => _hub.linkWebSession(token);
}

/// Shows [builder]'s page and answers what the page told its `onEnd`.
///
/// It completes when the route is gone from the screen, not when it was told to
/// close: while it slides out its WebView is still alive. That also covers a
/// route taken away from outside, which says nothing.
Future<TwitchWebPageEnd> showTwitchWebSignInPage(
  NavigatorState navigator,
  Widget Function(BuildContext context, ValueChanged<TwitchWebPageEnd> onEnd)
  builder,
) async {
  if (!navigator.mounted) return TwitchWebPageEnd.closedBeforeLoad;
  TwitchWebPageEnd? end;
  final Route<void> route = adaptivePageRoute<void>(
    context: navigator.context,
    fullscreenDialog: true,
    // A WebView under the app's scale is stretched and blurred.
    builder: (BuildContext _) => FushiAppUiScaleNeutralizer(
      child: TwitchThemeScope(
        child: Builder(
          builder: (BuildContext context) =>
              builder(context, (TwitchWebPageEnd value) => end = value),
        ),
      ),
    ),
  );
  final Future<void> popped = navigator.push(route);
  await (route is TransitionRoute<void> ? route.completed : popped);
  return end ?? TwitchWebPageEnd.closed;
}

/// The plugin's cookie manager. Its [Cookie] prints the value, so none leaves
/// this class.
final class PluginTwitchWebCookieJar implements TwitchWebCookieJar {
  PluginTwitchWebCookieJar(this._manager, {required this.oneHostHasNoDomain});

  final CookieManager _manager;

  @override
  final bool oneHostHasNoDomain;

  @override
  Future<List<TwitchWebCookie>> list(Uri address) async => <TwitchWebCookie>[
    for (final Cookie cookie in await _cookies(address))
      if (cookie.name.isNotEmpty) _named(cookie),
  ];

  @override
  Future<String?> value(Uri address, TwitchWebCookie cookie) async {
    for (final Cookie stored in await _cookies(address)) {
      if (_named(stored) == cookie) return stored.value?.toString();
    }
    return null;
  }

  @override
  Future<void> delete(
    Uri address, {
    required String name,
    required String path,
    required String? domain,
  }) => _manager.deleteCookie(
    url: WebUri.uri(address),
    name: name,
    path: path,
    domain: domain,
  );

  Future<List<Cookie>> _cookies(Uri address) =>
      _manager.getCookies(url: WebUri.uri(address));

  static TwitchWebCookie _named(Cookie cookie) => (
    name: cookie.name,
    domain: _orNull(cookie.domain),
    path: _orNull(cookie.path) ?? '/',
  );

  static String? _orNull(String? text) =>
      text == null || text.isEmpty ? null : text;
}

/// What the page learns from its WebView.
abstract interface class TwitchWebViewEvents {
  /// The window went to [address].
  void moved(Uri? address);

  /// The page at [address] finished loading, an error page included.
  void loaded(Uri? address);

  /// The page at [address] did not load.
  void failed(Uri? address);

  /// The browser's process died.
  void crashed();
}

/// Stands in for the platform WebView in widget tests.
typedef TwitchWebViewBuilder =
    Widget Function(BuildContext context, TwitchWebViewEvents events);

class TwitchWebSignInPage extends StatefulWidget {
  const TwitchWebSignInPage({
    required this.cookies,
    required this.onEnd,
    this.environment,
    this.webViewBuilder,
    super.key,
  });

  /// The cookies of the browser the page is shown in.
  final TwitchWebCookies cookies;

  /// Told once how the page ended, before it closes itself.
  final ValueChanged<TwitchWebPageEnd> onEnd;
  final WebViewEnvironment? environment;

  /// Test override for the platform WebView.
  final TwitchWebViewBuilder? webViewBuilder;

  @override
  State<TwitchWebSignInPage> createState() => _TwitchWebSignInPageState();
}

class _TwitchWebSignInPageState extends State<TwitchWebSignInPage>
    implements TwitchWebViewEvents {
  InAppWebViewController? _controller;

  /// Where the window is, from the browser itself. Empty until it says so.
  String _host = '';
  bool _everLoaded = false;

  /// The page that did not load, while the window is on it. Android reports an
  /// HTTP error before it reports the move to that page.
  Uri? _failedAt;

  /// The user said they were done and nobody was signed in.
  bool _notYet = false;
  bool _closing = false;

  /// The window is on [address]: the header says its host, and the cookies of
  /// that host count.
  void _arrived(Uri? address) {
    final String host = address?.host ?? '';
    if (host.isEmpty) return;
    widget.cookies.visited(host);
    if (host != _host) setState(() => _host = host);
  }

  @override
  void moved(Uri? address) {
    if (!mounted || _closing || address == null || address.host.isEmpty) return;
    _arrived(address);
    // As text: the plugin's address type is only equal to its own kind.
    if ('$address' != '$_failedAt') setState(() => _failedAt = null);
    // Twitch signs in without loading another page.
    unawaited(_look());
  }

  @override
  void loaded(Uri? address) {
    if (!mounted || _closing) return;
    // A redirect can end here without a move to its last host.
    _arrived(address);
    if (_failedAt == null) setState(() => _everLoaded = true);
    unawaited(_look());
  }

  @override
  void failed(Uri? address) {
    if (!mounted || _closing) return;
    setState(() => _failedAt = address ?? kTwitchWebSignInUri);
  }

  @override
  void crashed() => unawaited(_close(TwitchWebPageEnd.crashed));

  /// Closes the page once the session cookie is there. [asked] is the user
  /// saying they are done.
  Future<void> _look({bool asked = false}) async {
    final bool signedIn;
    try {
      signedIn = await widget.cookies.hasToken();
    } on Object {
      return _close(TwitchWebPageEnd.failed);
    }
    if (signedIn) return _close(TwitchWebPageEnd.signedIn);
    if (asked && mounted && !_closing) setState(() => _notYet = true);
  }

  /// The WebView leaves the tree first, which stops the page, and the route
  /// follows. Only the first end counts.
  Future<void> _close(TwitchWebPageEnd end) async {
    if (_closing || !mounted) return;
    setState(() {
      _closing = true;
      _controller = null;
    });
    widget.onEnd(end);
    await WidgetsBinding.instance.endOfFrame;
    if (!mounted) return;
    final ModalRoute<Object?>? route = ModalRoute.of(context);
    // Taken away from outside already: popping would close the page below.
    if (route == null || !route.isActive) return;
    final NavigatorState navigator = Navigator.of(context);
    if (route.isCurrent) {
      navigator.pop();
    } else {
      navigator.removeRoute(route);
    }
  }

  Future<void> _leave() => _close(
    _failedAt != null
        ? TwitchWebPageEnd.loadFailed
        : _everLoaded
        ? TwitchWebPageEnd.closed
        : TwitchWebPageEnd.closedBeforeLoad,
  );

  Future<void> _reload() async {
    setState(() => _failedAt = null);
    await _controller?.reload();
  }

  /// Back goes through Twitch's pages first.
  Future<void> _back() async {
    final InAppWebViewController? controller = _controller;
    if (controller != null && await controller.canGoBack()) {
      await controller.goBack();
      return;
    }
    await _leave();
  }

  @override
  Widget build(BuildContext context) {
    return PopScope<Object?>(
      canPop: false,
      onPopInvokedWithResult: (bool didPop, Object? _) {
        if (!didPop) unawaited(_back());
      },
      child: FushiPageScaffold(
        title: t.twitch_web_sign_in_title,
        // The body is a WebView: nothing can scroll under the header, and the
        // host below it must not be covered.
        extendBodyBehindHeader: false,
        leading: FushiIconButtonControl(
          key: const ValueKey<String>('twitch-web-sign-in-close'),
          icon: const FushiIcon(FushiIcons.close),
          tooltip: MaterialLocalizations.of(context).closeButtonTooltip,
          onPressed: () => unawaited(_leave()),
        ),
        actions: <Widget>[
          FushiTextButton(
            key: const ValueKey<String>('twitch-web-sign-in-done'),
            onPressed: _closing ? null : () => unawaited(_look(asked: true)),
            child: Text(t.twitch_web_sign_in_done),
          ),
        ],
        body: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            _header(context),
            if (_failedAt != null)
              _notice(
                FushiNoticeSeverity.error,
                t.twitch_web_sign_in_load_failed,
                action: FushiTextButton(
                  key: const ValueKey<String>('twitch-web-sign-in-reload'),
                  onPressed: () => unawaited(_reload()),
                  child: Text(t.refresh),
                ),
              )
            else if (_notYet)
              _notice(FushiNoticeSeverity.info, t.twitch_web_sign_in_not_yet),
            Expanded(
              child: _closing ? const FushiLoadingView() : _webView(context),
            ),
          ],
        ),
      ),
    );
  }

  /// The host, as an address bar shows it, and whose page this is.
  Widget _header(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 8, 16, 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          Row(
            children: <Widget>[
              FushiIcon(
                FushiIcons.lock,
                size: 16,
                color: theme.colorScheme.onSurfaceVariant,
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  _host,
                  key: const ValueKey<String>('twitch-web-sign-in-host'),
                  // Never cut: its end is the part that says whose it is.
                  style: theme.textTheme.titleSmall,
                ),
              ),
            ],
          ),
          const SizedBox(height: 4),
          Text(t.twitch_web_sign_in_hint, style: theme.textTheme.bodySmall),
        ],
      ),
    );
  }

  Widget _notice(
    FushiNoticeSeverity severity,
    String message, {
    Widget? action,
  }) => Padding(
    padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
    child: FushiStaggeredEntrance(
      index: 0,
      child: FushiInlineNotice(
        severity: severity,
        message: message,
        actions: <Widget>[?action],
      ),
    ),
  );

  Widget _webView(BuildContext context) {
    final TwitchWebViewBuilder? stub = widget.webViewBuilder;
    if (stub != null) return stub(context, this);
    return InAppWebView(
      key: const ValueKey<String>('twitch-web-sign-in-webview'),
      webViewEnvironment: widget.environment,
      initialUrlRequest: URLRequest(url: WebUri.uri(kTwitchWebSignInUri)),
      initialSettings: InAppWebViewSettings(
        javaScriptEnabled: true,
        domStorageEnabled: true,
        supportMultipleWindows: false,
        javaScriptCanOpenWindowsAutomatically: false,
        useShouldOverrideUrlLoading: true,
      ),
      onWebViewCreated: (InAppWebViewController controller) =>
          _controller = controller,
      onLoadStart: (InAppWebViewController _, WebUri? url) => moved(url),
      onUpdateVisitedHistory:
          (InAppWebViewController _, WebUri? url, bool? _) => moved(url),
      onLoadStop: (InAppWebViewController _, WebUri? url) => loaded(url),
      onReceivedError:
          (
            InAppWebViewController _,
            WebResourceRequest request,
            WebResourceError error,
          ) {
            // Going elsewhere before a page has loaded is no failure.
            if (error.type == WebResourceErrorType.CANCELLED) return;
            if (request.isForMainFrame ?? false) failed(request.url);
          },
      onReceivedHttpError:
          (
            InAppWebViewController _,
            WebResourceRequest request,
            WebResourceResponse _,
          ) {
            if (request.isForMainFrame ?? false) failed(request.url);
          },
      shouldOverrideUrlLoading:
          (InAppWebViewController _, NavigationAction action) async =>
              twitchWebSignInAllowsNavigation(
                action.request.url,
                isForMainFrame: action.isForMainFrame,
              )
              ? NavigationActionPolicy.ALLOW
              : NavigationActionPolicy.CANCEL,
      // A callback at all is what keeps Android from killing the app with it.
      // The half-filled form is gone, so the page closes instead of coming back
      // empty.
      onWebContentProcessDidTerminate: (InAppWebViewController _) => crashed(),
      onRenderProcessGone:
          (InAppWebViewController _, RenderProcessGoneDetail _) => crashed(),
    );
  }
}
