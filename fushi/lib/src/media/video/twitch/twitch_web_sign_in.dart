/// Signing in on twitch.tv inside Fushi's browser, for direct playback with the
/// user's own web session (docs/agent/decision-board.md, Round 5).
///
/// This file is the order of the steps and the rules for the cookies, with the
/// browser behind interfaces. The page and the WebView plugin are in
/// `twitch_web_sign_in_page.dart`.
///
/// The browser's cookie store is shared by everything Fushi opens in it, so the
/// sign-in must not stay there: every twitch.tv cookie is removed before the
/// page opens and again after it closed, however it closed, and a mark in the
/// preferences lets the next start of the app finish what a killed process
/// could not. The session cookie leaves the browser once, for the native core.
///
/// Nothing here prints a cookie value: a cookie is handled by its name, domain
/// and path, and what comes out are steps, codes and counts.
library;

import 'package:fushi/src/media/video/twitch/twitch_strings.dart'
    show TwitchHubFailure;
import 'package:fushi_twitch/fushi_twitch.dart' show TwitchException;

/// Twitch's own sign-in page.
final Uri kTwitchWebSignInUri = Uri.https('www.twitch.tv', '/login');

/// Whether [host] is twitch.tv or one of its subdomains.
bool isTwitchWebHost(String host) {
  final String name = host.toLowerCase();
  return name == 'twitch.tv' || name.endsWith('.twitch.tv');
}

/// Whether the sign-in page may go to [uri]. What fills the window stays on
/// twitch.tv over HTTPS, so the host in the header is always Twitch's. Frames
/// inside the page are Twitch's business (its captcha is one).
bool twitchWebSignInAllowsNavigation(Uri? uri, {required bool isForMainFrame}) {
  if (!isForMainFrame) return true;
  if (uri == null) return false;
  if (uri.scheme == 'about' && uri.path == 'blank') return true;
  return uri.scheme == 'https' &&
      isTwitchWebHost(uri.host) &&
      uri.port == 443 &&
      uri.userInfo.isEmpty;
}

/// A cookie by what names it. It has no field for the value on purpose. [domain]
/// is what the store reported, or null when it does not say.
typedef TwitchWebCookie = ({String name, String? domain, String path});

/// The cookie store of the browser the sign-in page is shown in.
abstract interface class TwitchWebCookieJar {
  /// The cookies the browser would send to [address].
  Future<List<TwitchWebCookie>> list(Uri address);

  /// The value of [cookie], as [list] named it for [address], or null.
  Future<String?> value(Uri address, TwitchWebCookie cookie);

  /// Deletes the cookie with exactly this [name], [path] and [domain]. A null
  /// domain is only ever passed when [oneHostHasNoDomain].
  Future<void> delete(
    Uri address, {
    required String name,
    required String path,
    required String? domain,
  });

  /// How the store names a cookie that belongs to one host only. True: by
  /// leaving the domain out (Android, which takes a deletion as a `Set-Cookie`
  /// line, where any domain means "and its subdomains"). False: by that host,
  /// and leaving it out would let the store pick a domain, perhaps of another
  /// site.
  bool get oneHostHasNoDomain;
}

/// The twitch.tv cookies of one [TwitchWebCookieJar], and no others.
final class TwitchWebCookies {
  TwitchWebCookies(this._jar);

  static const String _session = 'auth-token';

  final TwitchWebCookieJar _jar;

  /// A store lists the cookies of one address at a time, so a cookie of one
  /// host is only seen through that host.
  final Set<String> _hosts = <String>{
    'www.twitch.tv',
    'twitch.tv',
    'm.twitch.tv',
    'id.twitch.tv',
    'passport.twitch.tv',
    'player.twitch.tv',
    'clips.twitch.tv',
  };

  /// The sign-in went through [host]: its cookies count too.
  void visited(String host) {
    if (isTwitchWebHost(host)) _hosts.add(host.toLowerCase());
  }

  /// `/login` also lists what is set for the whole host. A copy: the page can
  /// reach another host while the store is still answering.
  List<Uri> get _addresses => <Uri>[
    for (final String host in _hosts) Uri.https(host, '/login'),
  ];

  /// The session cookie, or null while nobody is signed in.
  Future<String?> readToken() async {
    for (final (Uri address, TwitchWebCookie cookie)
        in (await _list()).values) {
      if (cookie.name != _session) continue;
      final String? value = await _jar.value(address, cookie);
      if (value != null && value.isNotEmpty) return value;
    }
    return null;
  }

  Future<bool> hasToken() async => await readToken() != null;

  /// Deletes every twitch.tv cookie and answers how many are still there.
  /// Throws [TwitchWebSignInException] when the session cookie is one of them.
  ///
  /// A store drops the cookie of exactly the name, path and domain it is given
  /// and says nothing useful otherwise, so what a deletion answers is ignored:
  /// each way of naming the domain is tried on what is still listed, and the
  /// last list decides.
  Future<int> clear() async {
    for (final String? Function(Uri address, String? reported) domainOf
        in <String? Function(Uri, String?)>[
          (Uri _, String? reported) => reported,
          (Uri _, String? _) => null,
          (Uri address, String? _) => address.host,
          (Uri _, String? _) => '.twitch.tv',
        ]) {
      final Map<String, (Uri, TwitchWebCookie)> found = await _list();
      if (found.isEmpty) return 0;
      for (final (Uri address, TwitchWebCookie cookie) in found.values) {
        final String? domain = domainOf(address, cookie.domain);
        if (domain == null && !_jar.oneHostHasNoDomain) continue;
        await _jar.delete(
          address,
          name: cookie.name,
          path: cookie.path,
          domain: domain,
        );
      }
    }
    final Iterable<(Uri, TwitchWebCookie)> left = (await _list()).values;
    if (left.any(((Uri, TwitchWebCookie) entry) => entry.$2.name == _session)) {
      throw const TwitchWebSignInException('cookies_not_cleared');
    }
    return left.length;
  }

  /// What is there, once each: a cookie of a whole domain is listed under every
  /// host of it. One without a reported domain may be a different cookie per
  /// host, so it stays apart.
  Future<Map<String, (Uri, TwitchWebCookie)>> _list() async {
    final Map<String, (Uri, TwitchWebCookie)> found =
        <String, (Uri, TwitchWebCookie)>{};
    for (final Uri address in _addresses) {
      for (final TwitchWebCookie cookie in await _jar.list(address)) {
        final String? domain = cookie.domain;
        if (domain != null &&
            !isTwitchWebHost(
              domain.startsWith('.') ? domain.substring(1) : domain,
            )) {
          // Some stores match the end of the name, and `itch.tv` is one.
          continue;
        }
        found['${domain ?? address.host} ${cookie.path} ${cookie.name}'] = (
          address,
          cookie,
        );
      }
    }
    return found;
  }
}

/// How the sign-in page ended.
enum TwitchWebPageEnd {
  /// The session cookie appeared.
  signedIn(null),

  /// The user left. A page Twitch refuses to show in here also ends like this,
  /// which is why leaving before anything was shown is another code.
  closed('cancelled'),
  closedBeforeLoad('cancelled_before_load'),

  /// The user left a page that had not loaded.
  loadFailed('page_load_failed'),

  /// The browser's process died.
  crashed('page_crashed'),

  /// The page could not be opened, or the cookie store could not be read.
  failed('page_failed');

  const TwitchWebPageEnd(this.code);

  /// Why nobody is signed in, or null when somebody is.
  final String? code;
}

/// The steps of a sign-in, in order.
enum TwitchWebSignInStep {
  /// Fushi's own sign-in and the video source allow it.
  start,

  /// The browser and its cookie store are there.
  browser,

  /// The twitch.tv cookies are removed before the page opens.
  clearBefore,

  /// The mark for a killed process is saved.
  mark,

  /// The page is open.
  page,

  /// The session cookie is read.
  token,

  /// The twitch.tv cookies are removed after the page closed.
  clearAfter,

  /// The core checks the session and keeps it.
  link,
}

/// A step of the sign-in that failed for a reason with its own code.
final class TwitchWebSignInException implements Exception {
  const TwitchWebSignInException(this.code);

  final String code;

  @override
  String toString() => 'TwitchWebSignInException($code)';
}

/// What became of a sign-in: the step it reached and why it stopped there, or a
/// null [code] when the session is linked.
final class TwitchWebSignInResult {
  const TwitchWebSignInResult(this.step, this.code, {this.cookiesLeft = 0});

  final TwitchWebSignInStep step;
  final String? code;

  /// twitch.tv cookies the store would not delete. None of them is the session.
  final int cookiesLeft;

  bool get linked => code == null;

  @override
  String toString() => 'TwitchWebSignInResult(${step.name}, ${code ?? 'ok'})';
}

/// The browser, and the mark that a sign-in page was opened in it.
abstract interface class TwitchWebBrowser {
  /// Throws [TwitchWebSignInException] when there is no browser to use.
  Future<TwitchWebCookieJar> openJar();

  Future<bool> isMarked();
  Future<void> setMarked({required bool marked});
}

/// Everything one sign-in needs. The page and the jar are of one browser.
abstract interface class TwitchWebSignInHost implements TwitchWebBrowser {
  /// Throws when signing in on the web would lead nowhere, before the user is
  /// asked for a password.
  Future<void> checkReady();

  /// Shows Twitch's page until the session cookie is there or the user leaves.
  /// Completes once the page is gone: a page that is still closing can still
  /// set cookies.
  Future<TwitchWebPageEnd> showPage(TwitchWebCookies cookies);

  /// Hands the session cookie to the native core, which checks whose it is.
  Future<void> link(String token);
}

/// Runs the sign-in, one at a time and never next to the clean-up of an earlier
/// one, since both work on the same cookies.
final class TwitchWebSignIn {
  bool _signingIn = false;
  Future<void> _last = Future<void>.value();

  /// The last sign-in since the app started, for the diagnostics.
  TwitchWebSignInResult? lastResult;

  /// Signs in with [host]. Every failure is in the result, none is thrown.
  Future<TwitchWebSignInResult> run(TwitchWebSignInHost host) async {
    if (_signingIn) {
      return const TwitchWebSignInResult(TwitchWebSignInStep.start, 'busy');
    }
    _signingIn = true;
    try {
      final TwitchWebSignInResult result = await _alone(() => _run(host));
      return lastResult = result;
    } finally {
      _signingIn = false;
    }
  }

  /// Removes what the sign-in of a killed process left in [browser]. Nothing is
  /// opened without the mark, and the mark stays when it fails.
  Future<void> cleanUpAfterKill(TwitchWebBrowser browser) => _alone(() async {
    if (!await browser.isMarked()) return;
    await TwitchWebCookies(await browser.openJar()).clear();
    await browser.setMarked(marked: false);
  });

  Future<T> _alone<T>(Future<T> Function() work) {
    final Future<T> result = _last.then((void _) => work());
    _last = result.then<void>((T _) {}, onError: (Object _) {});
    return result;
  }

  Future<TwitchWebSignInResult> _run(TwitchWebSignInHost host) async {
    TwitchWebSignInStep step = TwitchWebSignInStep.start;
    int left = 0;
    try {
      await host.checkReady();
      step = TwitchWebSignInStep.browser;
      final TwitchWebCookies cookies = TwitchWebCookies(await host.openJar());
      step = TwitchWebSignInStep.clearBefore;
      await cookies.clear();
      step = TwitchWebSignInStep.mark;
      await host.setMarked(marked: true);

      step = TwitchWebSignInStep.page;
      final (TwitchWebPageEnd end, String? token) = await _page(host, cookies);

      // However the page ended. The mark goes with the cookies: it stays when
      // the session is still there, and nothing is linked then.
      step = TwitchWebSignInStep.clearAfter;
      left = await cookies.clear();
      await _unmark(host);

      if (end.code case final String code) {
        return TwitchWebSignInResult(
          TwitchWebSignInStep.page,
          code,
          cookiesLeft: left,
        );
      }
      step = TwitchWebSignInStep.token;
      if (token == null) throw const TwitchWebSignInException('token_missing');
      if (!_sessionShape.hasMatch(token)) {
        throw const TwitchWebSignInException('token_unusable');
      }
      step = TwitchWebSignInStep.link;
      await host.link(token);
      return TwitchWebSignInResult(step, null, cookiesLeft: left);
    } on Object catch (error) {
      return TwitchWebSignInResult(step, _codeOf(error), cookiesLeft: left);
    }
  }

  /// A session cookie as Twitch issues it: letters and digits.
  static final RegExp _sessionShape = RegExp(r'^[A-Za-z0-9]{20,128}$');

  /// Never throws: what happened on the page must not skip the clean-up.
  Future<(TwitchWebPageEnd, String?)> _page(
    TwitchWebSignInHost host,
    TwitchWebCookies cookies,
  ) async {
    try {
      final TwitchWebPageEnd end = await host.showPage(cookies);
      return (
        end,
        end == TwitchWebPageEnd.signedIn ? await cookies.readToken() : null,
      );
    } on Object {
      return (TwitchWebPageEnd.failed, null);
    }
  }

  /// A mark that cannot be removed only makes the next start look again.
  Future<void> _unmark(TwitchWebBrowser browser) async {
    try {
      await browser.setMarked(marked: false);
    } on Object {
      return;
    }
  }

  /// The code of [error], never its text.
  static String _codeOf(Object error) => switch (error) {
    TwitchWebSignInException(:final String code) => code,
    TwitchHubFailure(:final String displayCode) => displayCode,
    TwitchException(:final String code) => code,
    _ => 'internal',
  };
}
