import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:fushi/src/media/video/twitch/twitch_prefs.dart';
import 'package:fushi/src/media/video/twitch/twitch_session_hub.dart'
    show TwitchHubException;
import 'package:fushi/src/media/video/twitch/twitch_web_sign_in.dart';
import 'package:fushi/src/models/preference_keys.dart';
import 'package:fushi/src/sync/sync_repository.dart';
import 'package:fushi_twitch/fushi_twitch.dart' show TwitchException;

/// What must never be printed. It has the shape of a session cookie.
const String _token = 'canary0123456789canary01234567';

/// One cookie as a browser keeps it. [domain] has no leading dot.
final class _Stored {
  _Stored(
    this.name,
    this.domain, {
    this.hostOnly = false,
    this.path = '/',
    this.value = 'v',
  });

  final String name;
  final String domain;
  final bool hostOnly;
  final String path;
  final String value;

  bool isSentTo(Uri address) =>
      (address.host == domain ||
          (!hostOnly && address.host.endsWith('.$domain'))) &&
      address.path.startsWith(path);

  @override
  String toString() => '${hostOnly ? '' : '.'}$domain$path $name';
}

void _throw(Object? failure) {
  if (failure != null) Error.throwWithStackTrace(failure, StackTrace.current);
}

/// A cookie store that deletes only what the platform's would: a deletion that
/// names the domain in the wrong form is ignored, without an error.
abstract base class _Store implements TwitchWebCookieJar {
  final List<_Stored> cookies = <_Stored>[];

  /// Cookies no deletion removes.
  final Set<String> stuck = <String>{};

  /// Set, listing fails with it.
  Object? failList;

  List<String> get names => <String>[
    for (final _Stored cookie in cookies) '$cookie',
  ];

  Iterable<_Stored> listed(Uri address) =>
      cookies.where((_Stored cookie) => cookie.isSentTo(address));

  String? reported(_Stored cookie);

  String reportedPath(_Stored cookie) => cookie.path;

  bool deletes(_Stored cookie, Uri address, String? domain);

  @override
  Future<List<TwitchWebCookie>> list(Uri address) async {
    _throw(failList);
    return <TwitchWebCookie>[
      for (final _Stored cookie in listed(address)) _named(cookie),
    ];
  }

  TwitchWebCookie _named(_Stored cookie) =>
      (name: cookie.name, domain: reported(cookie), path: reportedPath(cookie));

  @override
  Future<String?> value(Uri address, TwitchWebCookie cookie) async {
    for (final _Stored stored in listed(address)) {
      if (_named(stored) == cookie) return stored.value;
    }
    return null;
  }

  @override
  Future<void> delete(
    Uri address, {
    required String name,
    required String path,
    required String? domain,
  }) async {
    cookies.removeWhere(
      (_Stored cookie) =>
          cookie.name == name &&
          cookie.path == path &&
          !stuck.contains(name) &&
          deletes(cookie, address, domain),
    );
  }
}

/// Android: a deletion is an expired `Set-Cookie` line from the address, so no
/// domain means the cookie of that host only and a domain means the cookie of
/// that domain. An old WebView reports neither domain nor path. [namesHosts]
/// is one that reports the host for a cookie of that host only, which is then
/// not the way to delete it.
final class _AndroidStore extends _Store {
  _AndroidStore({this.reports = true, this.namesHosts = false});

  final bool reports;
  final bool namesHosts;

  @override
  bool get oneHostHasNoDomain => true;

  @override
  String? reported(_Stored cookie) {
    if (!reports) return null;
    if (cookie.hostOnly) return namesHosts ? cookie.domain : null;
    return '.${cookie.domain}';
  }

  @override
  String reportedPath(_Stored cookie) => reports ? cookie.path : '/';

  @override
  bool deletes(_Stored cookie, Uri address, String? domain) {
    if (domain == null) return cookie.hostOnly && cookie.domain == address.host;
    final String name = domain.startsWith('.') ? domain.substring(1) : domain;
    return !cookie.hostOnly &&
        cookie.domain == name &&
        (address.host == name || address.host.endsWith('.$name'));
  }
}

/// macOS and Windows: a deletion needs the domain exactly as it is stored, with
/// the leading dot of a cookie that covers subdomains. macOS also lists the
/// cookies of any site whose name is the end of the address's.
final class _ExactStore extends _Store {
  @override
  bool get oneHostHasNoDomain => false;

  @override
  Iterable<_Stored> listed(Uri address) => cookies.where(
    (_Stored cookie) =>
        cookie.isSentTo(address) ||
        (!cookie.hostOnly && address.host.endsWith(cookie.domain)),
  );

  @override
  String? reported(_Stored cookie) =>
      cookie.hostOnly ? cookie.domain : '.${cookie.domain}';

  @override
  bool deletes(_Stored cookie, Uri address, String? domain) {
    if (domain == null) fail('no domain lets this store pick one itself');
    return reported(cookie) == domain;
  }
}

/// A sign-in in memory. [calls] is what happened, in order, and what the store
/// held when it did.
final class _Host implements TwitchWebSignInHost {
  _Host(this.store, {this.marked = false});

  final _Store store;
  final List<String> calls = <String>[];
  bool marked;

  /// What Twitch's page does before it ends with [end].
  void Function(TwitchWebCookies cookies)? onPage;
  TwitchWebPageEnd end = TwitchWebPageEnd.signedIn;
  Completer<void>? pageGate;

  Object? failReady;
  Object? failJar;
  Object? failMark;
  Object? failUnmark;
  Object? failPage;
  Object? failLink;
  String? linked;

  bool get _signedIn => store.cookies.any(
    (_Stored cookie) =>
        cookie.name == 'auth-token' && isTwitchWebHost(cookie.domain),
  );

  void _call(String name, Object? failure) {
    calls.add('$name${_signedIn ? ' (session in the browser)' : ''}');
    _throw(failure);
  }

  @override
  Future<void> checkReady() async => _call('ready', failReady);

  @override
  Future<TwitchWebCookieJar> openJar() async {
    _call('jar', failJar);
    return store;
  }

  @override
  Future<bool> isMarked() async => marked;

  @override
  Future<void> setMarked({required bool marked}) async {
    _call(marked ? 'mark' : 'unmark', marked ? failMark : failUnmark);
    this.marked = marked;
  }

  @override
  Future<TwitchWebPageEnd> showPage(TwitchWebCookies cookies) async {
    _call('page', null);
    await pageGate?.future;
    onPage?.call(cookies);
    _throw(failPage);
    return end;
  }

  @override
  Future<void> link(String token) async {
    _call('link', failLink);
    linked = token;
  }
}

/// What a browser holds after a sign-in on twitch.tv, next to other sites.
List<_Stored> _twitchCookies() => <_Stored>[
  _Stored('auth-token', 'twitch.tv', value: _token),
  _Stored('login', 'twitch.tv'),
  _Stored('device', 'www.twitch.tv', hostOnly: true),
  _Stored('state', 'id.twitch.tv', hostOnly: true),
  _Stored('region', 'passport.twitch.tv'),
];

List<_Stored> _otherCookies() => <_Stored>[
  _Stored('auth-token', 'nottwitch.tv'),
  _Stored('auth-token', 'itch.tv'),
  _Stored('session', 'example.com'),
  _Stored('twitch.tv', 'www.example.com', hostOnly: true),
];

void _signIn(_Store store) => store.cookies.addAll(_twitchCookies());

void main() {
  final Map<String, _Store Function()> stores = <String, _Store Function()>{
    'Android': _AndroidStore.new,
    'an Android that names hosts': () => _AndroidStore(namesHosts: true),
    'an old Android WebView': () => _AndroidStore(reports: false),
    'macOS and Windows': _ExactStore.new,
  };

  group('the twitch.tv cookies', () {
    stores.forEach((String platform, _Store Function() make) {
      test('all go on $platform, and no cookie of another site does', () async {
        final _Store store = make()
          ..cookies.addAll(_twitchCookies())
          ..cookies.addAll(_otherCookies());
        final TwitchWebCookies cookies = TwitchWebCookies(store);
        expect(await cookies.hasToken(), isTrue);

        expect(await cookies.clear(), 0);

        expect(store.names, <String>[
          for (final _Stored cookie in _otherCookies()) '$cookie',
        ]);
        expect(await cookies.hasToken(), isFalse);
      });

      test('a session that stays is an error on $platform', () async {
        final _Store store = make()
          ..cookies.addAll(_twitchCookies())
          ..stuck.add('auth-token');
        await expectLater(
          TwitchWebCookies(store).clear(),
          throwsA(
            isA<TwitchWebSignInException>().having(
              (TwitchWebSignInException e) => e.code,
              'code',
              'cookies_not_cleared',
            ),
          ),
        );
      });

      test('another cookie that stays is only counted on $platform', () async {
        final _Store store = make()
          ..cookies.addAll(_twitchCookies())
          ..stuck.add('state');
        expect(await TwitchWebCookies(store).clear(), 1);
        expect(store.names, <String>['id.twitch.tv/ state']);
      });
    });

    test('for the sign-in address only go too', () async {
      final _Stored cookie = _Stored(
        'flow',
        'www.twitch.tv',
        hostOnly: true,
        path: '/login',
      );
      for (final _Store store in <_Store>[_AndroidStore(), _ExactStore()]) {
        store.cookies.add(cookie);
        expect(await TwitchWebCookies(store).clear(), 0);
        expect(store.cookies, isEmpty);
      }
      // Its path is not known there, so it can only be counted.
      final _Store old = _AndroidStore(reports: false)..cookies.add(cookie);
      expect(await TwitchWebCookies(old).clear(), 1);
    });

    test('the session of a site with a similar name is not taken for '
        'Twitch\'s', () async {
      final _Store store = _ExactStore()..cookies.addAll(_otherCookies());
      expect(await TwitchWebCookies(store).readToken(), isNull);
      _signIn(store);
      expect(await TwitchWebCookies(store).readToken(), _token);
    });

    test('of a host the sign-in went through go too', () async {
      final _Store store = _AndroidStore()
        ..cookies.add(_Stored('step', 'verify.twitch.tv', hostOnly: true));
      final TwitchWebCookies cookies = TwitchWebCookies(store);
      await cookies.clear();
      expect(store.cookies, hasLength(1), reason: 'nobody named that host.');

      cookies
        ..visited('Verify.twitch.tv')
        ..visited('nottwitch.tv');
      expect(await cookies.clear(), 0);
      expect(store.cookies, isEmpty);
    });
  });

  group('the window', () {
    bool allows(String address, {bool main = true}) =>
        twitchWebSignInAllowsNavigation(
          Uri.parse(address),
          isForMainFrame: main,
        );

    test('stays on twitch.tv over HTTPS', () {
      expect(kTwitchWebSignInUri.toString(), 'https://www.twitch.tv/login');
      expect(allows('$kTwitchWebSignInUri'), isTrue);
      expect(allows('https://twitch.tv/'), isTrue);
      expect(allows('https://passport.twitch.tv/x?y=z'), isTrue);
      expect(allows('about:blank'), isTrue);

      expect(allows('http://www.twitch.tv/login'), isFalse);
      expect(allows('https://www.twitch.tv:8443/login'), isFalse);
      expect(allows('https://www.twitch.tv@example.com/'), isFalse);
      expect(allows('https://user@www.twitch.tv/'), isFalse);
      expect(allows('https://nottwitch.tv/'), isFalse);
      expect(allows('https://twitch.tv.example.com/'), isFalse);
      expect(allows('intent://www.twitch.tv/#Intent;end'), isFalse);
      expect(
        twitchWebSignInAllowsNavigation(null, isForMainFrame: true),
        isFalse,
      );
    });

    test('may hold frames of others, as the captcha is one', () {
      expect(allows('https://captcha.example.com/', main: false), isTrue);
    });
  });

  group('a sign-in', () {
    test('cleans the browser before and after and links last', () async {
      final _Store store = _AndroidStore()
        ..cookies.addAll(_twitchCookies())
        ..cookies.addAll(_otherCookies());
      final _Host host = _Host(store)..onPage = (_) => _signIn(store);
      final TwitchWebSignIn signIn = TwitchWebSignIn();

      final TwitchWebSignInResult result = await signIn.run(host);

      expect(result.linked, isTrue);
      expect(result.code, isNull);
      expect(result.cookiesLeft, 0);
      expect(signIn.lastResult, same(result));
      expect(host.linked, _token);
      expect(host.calls, <String>[
        'ready (session in the browser)',
        'jar (session in the browser)',
        'mark',
        'page',
        'unmark',
        'link',
      ], reason: 'the session is in the browser only while the page is open');
      expect(store.names, <String>[
        for (final _Stored cookie in _otherCookies()) '$cookie',
      ]);
      expect(host.marked, isFalse);
    });

    test('that ends without a session cleans up and says how', () async {
      for (final TwitchWebPageEnd end in TwitchWebPageEnd.values) {
        if (end == TwitchWebPageEnd.signedIn) continue;
        final _Store store = _AndroidStore();
        final _Host host = _Host(store)
          ..end = end
          // Signed in, and left before the page saw it.
          ..onPage = (_) => _signIn(store);
        final TwitchWebSignInResult result = await TwitchWebSignIn().run(host);
        expect(result.step, TwitchWebSignInStep.page);
        expect(result.code, end.code);
        expect(result.linked, isFalse);
        expect(host.linked, isNull);
        expect(store.cookies, isEmpty);
        expect(host.marked, isFalse);
      }
      final Set<String?> codes = <String?>{
        for (final TwitchWebPageEnd end in TwitchWebPageEnd.values) end.code,
      };
      expect(codes, hasLength(TwitchWebPageEnd.values.length));
    });

    test('whose page throws cleans up all the same', () async {
      final _Store store = _AndroidStore();
      final _Host host = _Host(store)
        ..onPage = ((_) => _signIn(store))
        ..failPage = StateError(_token);
      final TwitchWebSignInResult result = await TwitchWebSignIn().run(host);
      expect(result.step, TwitchWebSignInStep.page);
      expect(result.code, 'page_failed');
      expect(store.cookies, isEmpty);
      expect(host.marked, isFalse);
    });

    test('names the step that failed', () async {
      Future<TwitchWebSignInResult> run(void Function(_Host host) spoil) {
        final _Store store = _AndroidStore();
        final _Host host = _Host(store)..onPage = (_) => _signIn(store);
        spoil(host);
        return TwitchWebSignIn().run(host);
      }

      TwitchWebSignInResult result = await run(
        (_Host host) =>
            host.failReady = const TwitchWebSignInException('signed_out'),
      );
      expect(
        (result.step, result.code),
        (TwitchWebSignInStep.start, 'signed_out'),
      );
      result = await run(
        (_Host host) => host.failReady = const TwitchHubException(
          'init_failed',
          cause: 'timeout',
        ),
      );
      expect(
        (result.step, result.code),
        (TwitchWebSignInStep.start, 'timeout'),
      );
      result = await run(
        (_Host host) => host.failJar = const TwitchWebSignInException(
          'browser_unavailable',
        ),
      );
      expect(
        (result.step, result.code),
        (TwitchWebSignInStep.browser, 'browser_unavailable'),
      );
      result = await run(
        (_Host host) => host.store.failList = StateError(_token),
      );
      expect(
        (result.step, result.code),
        (TwitchWebSignInStep.clearBefore, 'internal'),
      );
      result = await run((_Host host) => host.failMark = StateError(_token));
      expect(
        (result.step, result.code),
        (TwitchWebSignInStep.mark, 'internal'),
      );
      result = await run((_Host host) => host.onPage = null);
      expect(
        (result.step, result.code),
        (TwitchWebSignInStep.token, 'token_missing'),
      );
      result = await run(
        (_Host host) => host.onPage = (_) => host.store.cookies.add(
          _Stored('auth-token', 'twitch.tv', value: 'a b'),
        ),
      );
      expect(
        (result.step, result.code),
        (TwitchWebSignInStep.token, 'token_unusable'),
      );
      result = await run(
        (_Host host) => host.failLink = const TwitchException('other_account'),
      );
      expect(
        (result.step, result.code),
        (TwitchWebSignInStep.link, 'other_account'),
      );
    });

    test('opens no page when the mark could not be saved', () async {
      final _Host host = _Host(_AndroidStore())..failMark = StateError('disk');
      await TwitchWebSignIn().run(host);
      expect(host.calls, <String>['ready', 'jar', 'mark']);
    });

    test('links nothing and keeps the mark while the session is still in the '
        'browser', () async {
      final _Store store = _AndroidStore();
      final _Host host = _Host(store)
        ..onPage = (_) {
          _signIn(store);
          store.stuck.add('auth-token');
        };
      final TwitchWebSignInResult result = await TwitchWebSignIn().run(host);
      expect(result.step, TwitchWebSignInStep.clearAfter);
      expect(result.code, 'cookies_not_cleared');
      expect(host.linked, isNull);
      expect(host.marked, isTrue);
    });

    test('still links when only the mark could not be removed', () async {
      final _Store store = _AndroidStore();
      final _Host host = _Host(store)
        ..onPage = ((_) => _signIn(store))
        ..failUnmark = StateError('disk');
      expect((await TwitchWebSignIn().run(host)).linked, isTrue);
      expect(host.marked, isTrue, reason: 'the next start looks again');
    });

    test('is one at a time', () async {
      final TwitchWebSignIn signIn = TwitchWebSignIn();
      final _Host first = _Host(_AndroidStore())
        ..pageGate = Completer<void>()
        ..end = TwitchWebPageEnd.closed;
      final Future<TwitchWebSignInResult> running = signIn.run(first);
      await pumpEventQueue();
      expect(first.calls.last, 'page');

      final _Host second = _Host(_AndroidStore());
      final TwitchWebSignInResult refused = await signIn.run(second);
      expect(refused.code, 'busy');
      expect(second.calls, isEmpty);

      first.pageGate!.complete();
      expect((await running).code, 'cancelled');
      expect(signIn.lastResult!.code, 'cancelled');
      expect((await signIn.run(second)).code, 'token_missing');
    });
  });

  group('after a killed process', () {
    test('the marked browser is cleaned and the mark goes', () async {
      final _Store store = _AndroidStore()
        ..cookies.addAll(_twitchCookies())
        ..cookies.addAll(_otherCookies());
      final _Host host = _Host(store, marked: true);
      await TwitchWebSignIn().cleanUpAfterKill(host);
      expect(store.cookies, hasLength(_otherCookies().length));
      expect(host.marked, isFalse);
    });

    test('nothing is opened without a mark', () async {
      final _Store store = _AndroidStore();
      _signIn(store);
      final _Host host = _Host(store);
      await TwitchWebSignIn().cleanUpAfterKill(host);
      expect(host.calls, isEmpty);
      expect(store.cookies, hasLength(_twitchCookies().length));
    });

    test('a clean-up that fails keeps the mark for the next start', () async {
      final _Store store = _AndroidStore()..stuck.add('auth-token');
      _signIn(store);
      final _Host host = _Host(store, marked: true);
      final TwitchWebSignIn signIn = TwitchWebSignIn();
      await expectLater(
        signIn.cleanUpAfterKill(host),
        throwsA(isA<TwitchWebSignInException>()),
      );
      expect(host.marked, isTrue);

      // And it does not stand in the way of a new sign-in.
      store.stuck.clear();
      host.onPage = (_) => _signIn(store);
      expect((await signIn.run(host)).linked, isTrue);
    });

    test('a sign-in started meanwhile waits for it', () async {
      final _Store store = _AndroidStore();
      _signIn(store);
      final _Host host = _Host(store, marked: true)
        ..onPage = (_) => _signIn(store);
      final TwitchWebSignIn signIn = TwitchWebSignIn();
      final Future<void> cleaning = signIn.cleanUpAfterKill(host);
      final Future<TwitchWebSignInResult> signingIn = signIn.run(host);
      await cleaning;
      expect((await signingIn).linked, isTrue);
      expect(host.calls, <String>[
        'jar (session in the browser)',
        'unmark',
        'ready',
        'jar',
        'mark',
        'page',
        'unmark',
        'link',
      ]);
    });
  });

  group('the mark', () {
    test('is saved as a preference of its own', () async {
      final Map<String, String> storage = <String, String>{};
      TwitchPrefsStore open() => TwitchPrefsStore(
        read: (String key) async => storage[key],
        write: (String key, String value) async => storage[key] = value,
      );
      expect(await open().isWebSignInPending(), isFalse);
      await open().setWebSignInPending(pending: true);
      expect(storage.keys, <String>[kTwitchWebSignInPendingPrefKey]);
      expect(await open().isWebSignInPending(), isTrue);
      await open().setWebSignInPending(pending: false);
      expect(await open().isWebSignInPending(), isFalse);
    });

    test('that cannot be saved is an error', () async {
      final TwitchPrefsStore store = TwitchPrefsStore(
        read: (String key) async => null,
        write: (String key, String value) async => throw StateError('disk'),
      );
      await expectLater(
        store.setWebSignInPending(pending: true),
        throwsStateError,
      );
    });

    test('belongs to this device: a profile, a backup or a sync leaves it', () {
      expect(
        SyncRepository.deviceLocalPrefKeys,
        contains(kTwitchWebSignInPendingPrefKey),
      );
    });
  });

  test('nothing that can be printed carries the session', () async {
    final _Store store = _AndroidStore();
    final _Host host = _Host(store)
      ..onPage = ((_) => _signIn(store))
      ..failLink = StateError(_token);
    final TwitchWebSignIn signIn = TwitchWebSignIn();
    final TwitchWebSignInResult result = await signIn.run(host);
    expect(result.code, 'internal');
    for (final Object printed in <Object>[
      result,
      result.code!,
      signIn,
      TwitchWebCookies(store),
      const TwitchWebSignInException('cookies_not_cleared'),
    ]) {
      expect('$printed', isNot(contains(_token)));
    }
  });
}
