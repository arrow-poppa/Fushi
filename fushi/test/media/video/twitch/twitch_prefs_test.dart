import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:fushi/src/media/video/twitch/twitch_endpoint_config.dart';
import 'package:fushi/src/media/video/twitch/twitch_languages.dart';
import 'package:fushi/src/media/video/twitch/twitch_prefs.dart';
import 'package:fushi/src/media/video/twitch/twitch_proxy_presets.dart';
import 'package:fushi_twitch/fushi_twitch.dart' show TwitchEventTransport;

class _Storage {
  final Map<String, String> values = <String, String>{};
  final List<String> writes = <String>[];
  int reads = 0;

  Future<String?> read(String key) async {
    reads++;
    return values[key];
  }

  Future<void> write(String key, String value) async {
    writes.add(key);
    values[key] = value;
  }
}

TwitchPrefsStore _store(_Storage storage) =>
    TwitchPrefsStore(read: storage.read, write: storage.write);

void main() {
  test(
    'a public build ID is a default and clearing it survives restart',
    () async {
      final storage = _Storage();
      TwitchPrefsStore open() => TwitchPrefsStore(
        read: storage.read,
        write: storage.write,
        buildClientId: 'example1234',
      );
      final store = open();
      await store.load();
      expect(store.clientId, 'example1234');
      expect(storage.writes, isEmpty);
      await store.setClientId('');
      final restored = open();
      await restored.load();
      expect(restored.clientId, isEmpty);
      expect(
        decodeTwitchPrefs({}, buildClientId: 'https://invalid').clientId,
        isEmpty,
      );
    },
  );
  group('languages', () {
    test(
      'offers the full Twitch broadcast catalog in alphabetical order with Other last',
      () {
        final List<String> codes = <String>[
          for (final TwitchLanguage l in kTwitchFeedLanguages) l.code,
        ];
        expect(codes.length, 35);
        expect(codes.toSet().length, codes.length, reason: 'no duplicates');
        expect(codes.last, 'other');
        // All 18 previously stored codes plus Twitch's extended Helix codes.
        expect(
          codes,
          containsAll(<String>[
            'en',
            'ar',
            'bg',
            'ca',
            'zh',
            'zh-hk',
            'cs',
            'da',
            'nl',
            'fi',
            'fr',
            'de',
            'el',
            'hi',
            'hu',
            'id',
            'it',
            'ja',
            'ko',
            'ms',
            'no',
            'pl',
            'pt',
            'ro',
            'ru',
            'sk',
            'es',
            'sv',
            'tl',
            'th',
            'tr',
            'uk',
            'vi',
            'asl',
            'other',
          ]),
        );
        // Every code matches Helix validation (1..8 ASCII letters or hyphen).
        for (final String code in codes) {
          expect(RegExp(r'^[a-z]{2,5}(-[a-z]{2})?$').hasMatch(code), isTrue);
        }
        // Everything before `other` is sorted alphabetically by English name.
        final List<String> names = <String>[
          for (final TwitchLanguage l in kTwitchFeedLanguages.take(
            kTwitchFeedLanguages.length - 1,
          ))
            l.name,
        ];
        final List<String> sorted = List<String>.of(names)..sort();
        expect(names, sorted);
      },
    );

    test(
      'normalize migrates old stored values, drops unknowns, and respects the Helix cap',
      () {
        expect(
          normalizeTwitchLanguages(<String>[
            ' JA ',
            'fr',
            'xx',
            'FR',
            'en',
            'ZH_HK',
            'ASL',
            'other',
            'unknown-lang',
            '',
          ]),
          <String>['asl', 'zh-hk', 'en', 'fr', 'ja', 'other'],
        );
        expect(normalizeTwitchLanguages(const <String>[]), isEmpty);
        expect(
          normalizeTwitchLanguages(<String>[
            for (final TwitchLanguage l in kTwitchFeedLanguages) l.code,
          ]).length,
          lessThanOrEqualTo(kTwitchMaxFeedLanguages),
        );
        // First-run default (no stored key) preselects nothing ("All languages").
        expect(
          decodeTwitchPrefs(const <String, String?>{}).feedLanguages,
          isEmpty,
        );
      },
    );

    test(
      'allowed matches empty, exact codes, and base-tag regional variants',
      () {
        expect(twitchLanguageAllowed(const <String>[], 'fr'), isTrue);
        expect(twitchLanguageAllowed(const <String>[], ''), isTrue);
        expect(twitchLanguageAllowed(const <String>['fr', 'de'], 'FR'), isTrue);
        expect(twitchLanguageAllowed(const <String>['fr'], 'en'), isFalse);
        expect(twitchLanguageAllowed(const <String>['zh'], 'zh-hk'), isTrue);
        expect(twitchLanguageAllowed(const <String>['zh-hk'], 'zh-hk'), isTrue);
        expect(twitchLanguageAllowed(const <String>['zh-hk'], 'zh'), isFalse);
        expect(twitchLanguageAllowed(const <String>['asl'], 'ASL'), isTrue);
        expect(twitchLanguageAllowed(const <String>['other'], 'other'), isTrue);
        expect(twitchLanguageAllowed(const <String>['en'], ''), isFalse);
        expect(twitchLanguageName('el'), 'Greek');
        expect(twitchLanguageName('zh-hk'), 'Chinese (Hong Kong)');
        expect(twitchLanguageName('asl'), 'American Sign Language');
        expect(twitchLanguageName('zz'), 'zz');
      },
    );

    test('summary and search query match English, native names, and codes', () {
      expect(twitchLanguageFilterSummary(const <String>[]), 'All languages');
      expect(twitchLanguageFilterSummary(const <String>['en']), 'English');
      expect(
        twitchLanguageFilterSummary(const <String>['en', 'pt']),
        'English, Portuguese',
      );
      expect(
        twitchLanguageFilterSummary(const <String>['en', 'pt', 'ja', 'fr']),
        'English, Portuguese +2',
      );
      final TwitchLanguage pt = twitchLanguageByCode('pt')!;
      final TwitchLanguage ja = twitchLanguageByCode('ja')!;
      final TwitchLanguage zhHk = twitchLanguageByCode('zh-hk')!;
      expect(twitchLanguageMatchesQuery(pt, 'portug'), isTrue);
      expect(twitchLanguageMatchesQuery(pt, 'português'), isTrue);
      expect(twitchLanguageMatchesQuery(pt, 'pt'), isTrue);
      expect(twitchLanguageMatchesQuery(ja, '日本語'), isTrue);
      expect(twitchLanguageMatchesQuery(zhHk, 'hong kong'), isTrue);
      expect(twitchLanguageMatchesQuery(zhHk, 'zh-hk'), isTrue);
      expect(twitchLanguageMatchesQuery(pt, 'japanese'), isFalse);
    });
  });

  group('codec', () {
    test('defaults when nothing is stored', () {
      final TwitchPrefsData data = decodeTwitchPrefs(<String, String?>{});
      expect(data.clientId, isEmpty);
      expect(data.active, isTrue);
      expect(data.feedLanguages, isEmpty);
      expect(
        data.playbackSource,
        TwitchPlaybackSource.twitch,
        reason: 'straight from Twitch until the user picks otherwise',
      );
      expect(data.proxyChoice, kTwitchProxyNone);
      expect(data.lastWorkingProxyPresetId, isEmpty);
      expect(data.latencyProfile, kTwitchLatencyStandard);
      expect(data.eventTransport, kTwitchTransportAuto);
      expect(data.policy.maxRetries, 1);
      expect(data.filter.enabled, isFalse);
    });

    test('the stored source names are frozen', () {
      expect(
        <String>[
          for (final TwitchPlaybackSource s in TwitchPlaybackSource.values)
            s.storageName,
        ],
        <String>['twitch', 'proxyPreset', 'customEndpoint', 'officialPlayer'],
      );
    });

    test('a source stored by any earlier build keeps its meaning', () {
      TwitchPrefsData decode(String? source, [String? proxy]) =>
          decodeTwitchPrefs(<String, String?>{
            if (source != null) kTwitchPlaybackSourceKey: '"$source"',
            if (proxy != null) kTwitchProxyPresetKey: '"$proxy"',
          });
      void means(String? source, String? proxy, TwitchPlaybackSource expected) {
        expect(
          decode(source, proxy).playbackSource,
          expected,
          reason: '$source with $proxy',
        );
      }

      means(null, null, TwitchPlaybackSource.twitch);
      means(null, 'preset.pp_eu', TwitchPlaybackSource.twitch);
      // The automatic order and the proxy source count only with a proxy picked.
      means('automatic', null, TwitchPlaybackSource.twitch);
      means('automatic', 'preset.pp_eu', TwitchPlaybackSource.proxy);
      means('automatic', 'automatic', TwitchPlaybackSource.proxy);
      means('proxyPreset', null, TwitchPlaybackSource.twitch);
      means('proxyPreset', 'nonexistent', TwitchPlaybackSource.twitch);
      means('proxyPreset', 'preset.pp_eu', TwitchPlaybackSource.proxy);
      means('proxyPreset', 'automatic', TwitchPlaybackSource.proxy);
      means('customEndpoint', null, TwitchPlaybackSource.customEndpoint);
      means('officialPlayer', null, TwitchPlaybackSource.officialPlayer);
      means('twitch', 'preset.pp_eu', TwitchPlaybackSource.twitch);
      means('unknown-mode', 'preset.pp_eu', TwitchPlaybackSource.twitch);
      expect(decode('automatic', 'preset.pp_eu').proxyChoice, 'preset.pp_eu');
      expect(
        decode('proxyPreset', 'nonexistent').proxyChoice,
        kTwitchProxyNone,
      );
    });

    test('round-trips every value', () {
      const TwitchPrefsData data = TwitchPrefsData(
        clientId: 'abcdef0123456789',
        active: false,
        feedLanguages: <String>['en', 'ja'],
        playbackSource: TwitchPlaybackSource.proxy,
        proxyChoice: 'preset.pp_na',
        lastWorkingProxyPresetId: 'preset.luminous_eu2',
        latencyProfile: kTwitchLatencyLow,
        eventTransport: kTwitchTransportJson,
        policy: TwitchEndpointPolicy(
          selectedProfile: 'main',
          autoFailover: true,
          maxRetries: 2,
          healthIntervalMs: 15000,
        ),
        filter: TwitchFilterSettings(
          enabled: true,
          builtin: false,
          block: <String>['ads.example'],
          allow: <String>['ok.example'],
        ),
      );
      final TwitchPrefsData back = decodeTwitchPrefs(encodeTwitchPrefs(data));
      expect(back.clientId, data.clientId);
      expect(back.active, isFalse);
      expect(back.feedLanguages, <String>['en', 'ja']);
      expect(back.playbackSource, TwitchPlaybackSource.proxy);
      expect(back.proxyChoice, 'preset.pp_na');
      expect(back.lastWorkingProxyPresetId, 'preset.luminous_eu2');
      expect(back.latencyProfile, kTwitchLatencyLow);
      expect(back.eventTransport, kTwitchTransportJson);
      expect(back.policy.selectedProfile, 'main');
      expect(back.policy.autoFailover, isTrue);
      expect(back.policy.maxRetries, 2);
      expect(back.policy.healthIntervalMs, 15000);
      expect(back.filter.enabled, isTrue);
      expect(back.filter.builtin, isFalse);
      expect(back.filter.block, <String>['ads.example']);
      expect(back.filter.allow, <String>['ok.example']);
    });

    test('garbage and foreign values fall back to the defaults', () {
      final TwitchPrefsData data = decodeTwitchPrefs(<String, String?>{
        kTwitchClientIdKey: '"not a client id"',
        kTwitchActiveKey: '"yes"',
        kTwitchFeedLanguagesKey: '{"a":1}',
        kTwitchPlaybackSourceKey: '"unknown-mode"',
        kTwitchProxyPresetKey: '"nonexistent"',
        kTwitchLatencyProfileKey: '"turbo"',
        kTwitchEventTransportKey: '"carrier-pigeon"',
        kTwitchPolicyKey: 'not json',
        kTwitchFilterKey: '[1,2]',
      });
      expect(data.clientId, isEmpty);
      expect(data.active, isTrue);
      expect(data.feedLanguages, isEmpty);
      expect(data.playbackSource, TwitchPlaybackSource.twitch);
      expect(data.proxyChoice, kTwitchProxyNone);
      expect(data.lastWorkingProxyPresetId, isEmpty);
      expect(data.latencyProfile, kTwitchLatencyStandard);
      expect(data.eventTransport, kTwitchTransportAuto);
      expect(data.policy.maxRetries, 1);
      expect(data.filter.enabled, isFalse);
    });

    test('a Client ID looks like a short alphanumeric token', () {
      expect(isValidTwitchClientId('abcdef0123456789'), isTrue);
      expect(isValidTwitchClientId('  abcdef0123456789 '), isTrue);
      expect(isValidTwitchClientId('short'), isFalse);
      expect(isValidTwitchClientId('has space inside1234'), isFalse);
      expect(isValidTwitchClientId('https://example.org/abcdefgh'), isFalse);
      expect(isValidTwitchClientId(''), isFalse);
    });

    test('the transport maps to the client lanes', () {
      expect(twitchEventTransportOf('auto'), TwitchEventTransport.auto);
      expect(
        twitchEventTransportOf('binary'),
        TwitchEventTransport.dartPortBinary,
      );
      expect(
        twitchEventTransportOf('json'),
        TwitchEventTransport.timerJsonFallback,
      );
      expect(twitchEventTransportOf('other'), TwitchEventTransport.auto);
    });

    test('every preference is stored under a versioned twitch key', () {
      for (final String key in kTwitchPrefKeys) {
        expect(key, startsWith('twitch.'));
        expect(key, endsWith('.v1'));
      }
      expect(kTwitchPrefKeys.toSet().length, kTwitchPrefKeys.length);
    });
  });

  group('store', () {
    test(
      'startup tab survives a reload independently of language filters',
      () async {
        final storage = _Storage()..values[kTwitchStartTabKey] = '"unknown"';
        final store = _store(storage);
        await store.load();
        expect(store.startTab, TwitchFeedTab.live);
        for (final tab in TwitchFeedTab.values) {
          await store.setStartTab(tab);
          await store.toggleFeedLanguage('fr');
          final reopened = _store(storage);
          await reopened.load();
          expect(reopened.startTab, tab);
          expect(reopened.feedLanguages, store.feedLanguages);
          expect(storage.values[kTwitchStartTabKey], '"${tab.name}"');
        }
      },
    );

    test('load reads each key once and shares a concurrent read', () async {
      final _Storage storage = _Storage()
        ..values[kTwitchFeedLanguagesKey] = '["fr","en"]'
        ..values[kTwitchLatencyProfileKey] = '"low_bandwidth"';
      final TwitchPrefsStore store = _store(storage);
      expect(store.loaded, isFalse);
      await Future.wait(<Future<void>>[store.load(), store.load()]);
      expect(storage.reads, kTwitchPrefKeys.length);
      expect(store.loaded, isTrue);
      expect(store.feedLanguages, <String>['en', 'fr']);
      expect(store.latencyProfile, kTwitchLatencyLowBandwidth);
      await store.load();
      expect(storage.reads, kTwitchPrefKeys.length, reason: 'already loaded');
    });

    test('a setter before the first read waits for it', () async {
      final _Storage storage = _Storage()
        ..values[kTwitchFeedLanguagesKey] = '["fr"]'
        ..values[kTwitchActiveKey] = 'false';
      final TwitchPrefsStore store = _store(storage);
      final Future<void> toggled = store.toggleFeedLanguage('en');
      expect(store.loaded, isFalse);
      await toggled;
      expect(store.loaded, isTrue);
      expect(store.feedLanguages, <String>['en', 'fr']);
      expect(storage.values[kTwitchFeedLanguagesKey], '["en","fr"]');
      expect(store.active, isFalse, reason: 'the stored switch is kept');
      expect(storage.reads, kTwitchPrefKeys.length);

      final TwitchPrefsStore other = _store(_Storage());
      expect(await other.setClientId('abcdef0123456789'), isTrue);
      expect(other.loaded, isTrue);
      expect(other.clientId, 'abcdef0123456789');
    });

    test('an unreadable storage keeps the defaults', () async {
      final TwitchPrefsStore store = TwitchPrefsStore(
        read: (String key) async => throw StateError('locked'),
        write: (String key, String value) async {},
      );
      await store.load();
      expect(store.loaded, isTrue);
      expect(store.clientId, isEmpty);
      expect(store.active, isTrue);
    });

    test('feed languages toggle, persist and clear', () async {
      final _Storage storage = _Storage();
      final TwitchPrefsStore store = _store(storage);
      await store.load();
      int notified = 0;
      store.addListener(() => notified++);
      await store.toggleFeedLanguage('ja');
      await store.toggleFeedLanguage('EN');
      await store.toggleFeedLanguage('xx');
      expect(store.feedLanguages, <String>['en', 'ja']);
      expect(storage.values[kTwitchFeedLanguagesKey], '["en","ja"]');
      await store.toggleFeedLanguage('ja');
      expect(store.feedLanguages, <String>['en']);
      final int before = notified;
      await store.setFeedLanguages(<String>['en']);
      expect(notified, before, reason: 'no change, no notification');
      await store.clearFeedLanguages();
      expect(store.feedLanguages, isEmpty);
      expect(storage.values[kTwitchFeedLanguagesKey], '[]');
    });

    test('the Client ID is validated, trimmed and persisted', () async {
      final _Storage storage = _Storage();
      final TwitchPrefsStore store = _store(storage);
      await store.load();
      expect(await store.setClientId('nope'), isFalse);
      expect(store.clientId, isEmpty);
      expect(storage.writes, isEmpty);
      expect(await store.setClientId('  abcdef0123456789  '), isTrue);
      expect(store.clientId, 'abcdef0123456789');
      expect(storage.values[kTwitchClientIdKey], '"abcdef0123456789"');
      expect(await store.setClientId(''), isTrue);
      expect(store.clientId, isEmpty);
    });

    test('picking a proxy stores the server and the source together', () async {
      final _Storage storage = _Storage();
      final TwitchPrefsStore store = _store(storage);
      await store.load();
      await store.selectProxy('nonexistent');
      await store.selectProxy(kTwitchProxyNone);
      // The proxy source is not chosen without a server.
      await store.setPlaybackSource(TwitchPlaybackSource.proxy);
      expect(store.playbackSource, TwitchPlaybackSource.twitch);
      expect(storage.writes, isEmpty, reason: 'nothing was picked');

      int notified = 0;
      store.addListener(() => notified++);
      await store.selectProxy('preset.pp_na');
      expect(store.playbackSource, TwitchPlaybackSource.proxy);
      expect(store.proxyChoice, 'preset.pp_na');
      expect(notified, 1, reason: 'one change');
      expect(storage.writes, <String>[
        kTwitchProxyPresetKey,
        kTwitchPlaybackSourceKey,
      ], reason: 'the server first');
      expect(storage.values[kTwitchPlaybackSourceKey], '"proxyPreset"');
      await store.selectProxy('preset.pp_na');
      expect(notified, 1, reason: 'no change');

      await store.setPlaybackSource(TwitchPlaybackSource.twitch);
      expect(store.proxyChoice, 'preset.pp_na', reason: 'the pick is kept');
      final TwitchPrefsStore later = _store(storage);
      await later.load();
      expect(later.playbackSource, TwitchPlaybackSource.twitch);
      expect(later.proxyChoice, 'preset.pp_na');
      await later.selectProxy(kTwitchProxyAutomatic);
      expect(later.playbackSource, TwitchPlaybackSource.proxy);
      expect(later.selectedProxyPreset, isNull);
      expect(storage.values[kTwitchProxyPresetKey], '"automatic"');
    });

    test('latency profile and transport accept only known values', () async {
      final _Storage storage = _Storage();
      final TwitchPrefsStore store = _store(storage);
      await store.load();
      await store.setLatencyProfile('turbo');
      expect(store.latencyProfile, kTwitchLatencyStandard);
      expect(storage.writes, isEmpty);
      await store.setLatencyProfile(kTwitchLatencyLow);
      expect(store.latencyProfile, kTwitchLatencyLow);
      await store.setEventTransport('binary');
      expect(store.eventTransport, kTwitchTransportBinary);
      expect(store.eventTransportMode, TwitchEventTransport.dartPortBinary);
      await store.setEventTransport('nope');
      expect(store.eventTransport, kTwitchTransportAuto, reason: 'default');
      await store.setActive(false);
      expect(store.active, isFalse);
      expect(storage.values[kTwitchActiveKey], 'false');
    });

    test(
      'writes are serialized: the last value set is the stored one',
      () async {
        final Completer<void> hold = Completer<void>();
        final Map<String, String> stored = <String, String>{};
        final List<String> order = <String>[];
        bool first = true;
        final TwitchPrefsStore store = TwitchPrefsStore(
          read: (String key) async => null,
          write: (String key, String value) async {
            if (first) {
              first = false;
              await hold.future;
            }
            order.add(value);
            stored[key] = value;
          },
        );
        await store.load();
        final Future<void> a = store.setLatencyProfile(kTwitchLatencyLow);
        final Future<void> b = store.setLatencyProfile(
          kTwitchLatencyLowBandwidth,
        );
        expect(
          store.latencyProfile,
          kTwitchLatencyLowBandwidth,
          reason: 'at once',
        );
        await Future<void>.delayed(Duration.zero);
        expect(order, isEmpty, reason: 'the first write is still held');
        hold.complete();
        await Future.wait(<Future<void>>[a, b]);
        expect(order, <String>['"low_latency"', '"low_bandwidth"']);
        expect(stored[kTwitchLatencyProfileKey], '"low_bandwidth"');
      },
    );

    test('a failing write keeps the in-memory value', () async {
      final TwitchPrefsStore store = TwitchPrefsStore(
        read: (String key) async => null,
        write: (String key, String value) async => throw StateError('disk'),
      );
      await store.load();
      await store.setLatencyProfile(kTwitchLatencyLow);
      expect(store.latencyProfile, kTwitchLatencyLow);
    });

    test('the filter rules are normalized when saved', () async {
      final _Storage storage = _Storage();
      final TwitchPrefsStore store = _store(storage);
      await store.load();
      await store.setFilter(
        const TwitchFilterSettings(
          enabled: true,
          block: <String>[' a.example ', '', 'a.example', 'b.example'],
        ),
      );
      expect(store.filter.block, <String>['a.example', 'b.example']);
      expect(store.filter.enabled, isTrue);
    });
  });
}
