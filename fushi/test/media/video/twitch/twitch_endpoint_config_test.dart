import 'package:flutter_test/flutter_test.dart';
import 'package:fushi/src/media/video/twitch/twitch_endpoint_config.dart';
import 'package:fushi/src/media/video/twitch/twitch_strings.dart';
import 'package:fushi_twitch/fushi_twitch.dart'
    show RequestFilterConfig, ResolverEndpointProfile, ResolverPolicy;

const String _base = 'https://resolver.example';
const String _dollarTemplate = r'https://resolver.example/live/$channelName';
const String _braceTemplate =
    'https://resolver.example/live/{channelName}.m3u8';

TwitchEndpointProfile _profile({
  String id = 'main',
  String url = _base,
  String name = '',
  int priority = kTwitchEndpointDefaultPriority,
  int connectTimeoutMs = kTwitchEndpointDefaultTimeoutMs,
  Map<String, String> headers = const <String, String>{},
  String healthUrl = '',
}) => TwitchEndpointProfile(
  id: id,
  url: url,
  name: name,
  priority: priority,
  connectTimeoutMs: connectTimeoutMs,
  headers: headers,
  healthUrl: healthUrl,
);

void main() {
  group('profile address', () {
    test('a bare HTTPS base and the two template spellings are accepted', () {
      expect(checkTwitchEndpointUrl(_base), isNull);
      expect(checkTwitchEndpointUrl('$_base/prefix'), isNull);
      expect(checkTwitchEndpointUrl(_dollarTemplate), isNull);
      expect(checkTwitchEndpointUrl(_braceTemplate), isNull);
      expect(
        checkTwitchEndpointUrl(r'https://resolver.example/live?c=$channelName'),
        isNull,
        reason: 'a template may carry a query',
      );
      expect(checkTwitchEndpointUrl('  $_base  '), isNull, reason: 'trimmed');
    });

    test('each mistake maps to its own issue', () {
      expect(checkTwitchEndpointUrl(''), TwitchEndpointIssue.urlEmpty);
      expect(checkTwitchEndpointUrl('   '), TwitchEndpointIssue.urlEmpty);
      expect(
        checkTwitchEndpointUrl('http://resolver.example'),
        TwitchEndpointIssue.urlNotHttps,
      );
      expect(
        checkTwitchEndpointUrl('ftp://resolver.example'),
        TwitchEndpointIssue.urlNotHttps,
      );
      expect(
        checkTwitchEndpointUrl('resolver.example/live'),
        TwitchEndpointIssue.urlInvalid,
      );
      expect(
        checkTwitchEndpointUrl('https://'),
        TwitchEndpointIssue.urlInvalid,
      );
      expect(
        checkTwitchEndpointUrl('https://resolver.example/a b'),
        TwitchEndpointIssue.urlInvalid,
      );
      expect(
        checkTwitchEndpointUrl('https://user:pass@resolver.example'),
        TwitchEndpointIssue.urlHasCredentials,
      );
      expect(
        checkTwitchEndpointUrl('$_base/#frag'),
        TwitchEndpointIssue.urlHasFragment,
      );
      expect(
        checkTwitchEndpointUrl('$_base/base?token=1'),
        TwitchEndpointIssue.urlQueryWithoutTemplate,
      );
      expect(
        checkTwitchEndpointUrl(r'https://$channelName.example/live'),
        TwitchEndpointIssue.urlTemplateInHost,
      );
      expect(
        checkTwitchEndpointUrl('https://{channelName}.example/live'),
        TwitchEndpointIssue.urlTemplateInHost,
      );
      final String long = 'a' * (kTwitchEndpointUrlMaxLength + 1);
      expect(
        checkTwitchEndpointUrl('$_base/$long'),
        TwitchEndpointIssue.urlTooLong,
      );
    });

    test('the health address is optional and HTTPS without credentials', () {
      expect(checkTwitchHealthUrl(''), isNull);
      expect(checkTwitchHealthUrl('$_base/health'), isNull);
      expect(checkTwitchHealthUrl('$_base/health?x=1'), isNull);
      expect(
        checkTwitchHealthUrl(r'https://resolver.example/h/$channelName'),
        isNull,
        reason: 'a health template is fine',
      );
      for (final String bad in <String>[
        'http://resolver.example/health',
        'https://u:p@resolver.example/health',
        '$_base/health#x',
        'https://resolver.example/he alth',
        'health',
      ]) {
        expect(
          checkTwitchHealthUrl(bad),
          TwitchEndpointIssue.healthUrlInvalid,
          reason: bad,
        );
      }
    });

    test('only the scheme and host (and port) are ever shown', () {
      expect(
        twitchRedactEndpointUrl(
          r'https://resolver.example/live/key123/$channelName?token=abc',
        ),
        'https://resolver.example',
      );
      expect(
        twitchRedactEndpointUrl('https://resolver.example:8443/x/key123'),
        'https://resolver.example:8443',
      );
      expect(
        twitchRedactEndpointUrl('  https://resolver.example/x  '),
        'https://resolver.example',
      );
      expect(twitchRedactEndpointUrl('not a url'), isEmpty);
      expect(twitchRedactEndpointUrl(''), isEmpty);
      final String shown = twitchRedactEndpointUrl(
        'https://resolver.example/live/key123?token=abc',
      );
      expect(shown, isNot(contains('key123')));
      expect(shown, isNot(contains('token')));
    });
  });

  group('profile', () {
    test('the label falls back to the id', () {
      expect(_profile().label, 'main');
      expect(_profile(name: 'My server').label, 'My server');
    });

    test('toResolver maps every field and drops the empty optional ones', () {
      final ResolverEndpointProfile plain = _profile().toResolver();
      expect(plain.id, 'main');
      expect(plain.url, _base);
      expect(plain.name, isNull);
      expect(plain.healthUrl, isNull);
      expect(plain.enabled, isTrue);
      expect(plain.priority, kTwitchEndpointDefaultPriority);
      expect(plain.connectTimeout, const Duration(milliseconds: 6000));

      final ResolverEndpointProfile full = _profile(
        name: 'Main',
        priority: -5,
        connectTimeoutMs: 1500,
        headers: const <String, String>{'user-agent': 'FushiTest'},
        healthUrl: '$_base/health',
      ).copyWith(enabled: false).toResolver();
      expect(full.name, 'Main');
      expect(full.healthUrl, '$_base/health');
      expect(full.enabled, isFalse);
      expect(full.priority, -5);
      expect(full.connectTimeout, const Duration(milliseconds: 1500));
      expect(full.headers, <String, String>{'user-agent': 'FushiTest'});
    });

    test('copyWith keeps what it is not given', () {
      final TwitchEndpointProfile base = _profile(name: 'Main', priority: 7);
      final TwitchEndpointProfile next = base.copyWith(url: _dollarTemplate);
      expect(next.id, 'main');
      expect(next.name, 'Main');
      expect(next.priority, 7);
      expect(next.url, _dollarTemplate);
    });

    test('JSON round-trips and leaves the empty optionals out', () {
      final Map<String, Object?> plain = _profile().toJson();
      expect(plain.containsKey('name'), isFalse);
      expect(plain.containsKey('headers'), isFalse);
      expect(plain.containsKey('healthUrl'), isFalse);

      final TwitchEndpointProfile full = _profile(
        url: _braceTemplate,
        name: 'Main',
        priority: -5,
        connectTimeoutMs: 1500,
        headers: const <String, String>{'referer': 'https://example.org'},
        healthUrl: '$_base/health',
      ).copyWith(enabled: false);
      final TwitchEndpointProfile? back = TwitchEndpointProfile.fromJson(
        full.toJson(),
      );
      expect(back, isNotNull);
      expect(back!.id, 'main');
      expect(back.url, _braceTemplate);
      expect(back.name, 'Main');
      expect(back.priority, -5);
      expect(back.enabled, isFalse);
      expect(back.connectTimeoutMs, 1500);
      expect(back.headers, <String, String>{'referer': 'https://example.org'});
      expect(back.healthUrl, '$_base/health');
    });

    test('a stored profile is decoded tolerantly', () {
      expect(TwitchEndpointProfile.fromJson('nope'), isNull);
      expect(
        TwitchEndpointProfile.fromJson(<String, Object?>{'id': 'a'}),
        isNull,
      );
      expect(
        TwitchEndpointProfile.fromJson(<String, Object?>{
          'id': ' ',
          'url': _base,
        }),
        isNull,
      );
      final TwitchEndpointProfile? clamped = TwitchEndpointProfile.fromJson(
        <String, Object?>{
          'id': ' a ',
          'url': ' $_base ',
          'priority': 99999,
          'connectTimeoutMs': 5,
          'enabled': 'yes',
          'headers': <String, Object?>{
            'Authorization': 'x',
            'Cookie': 'x',
            'User-Agent': 'ua',
            'origin': 3,
          },
        },
      );
      expect(clamped, isNotNull);
      expect(clamped!.id, 'a');
      expect(clamped.url, _base);
      expect(clamped.priority, kTwitchEndpointPriorityLimit);
      expect(clamped.connectTimeoutMs, kTwitchEndpointMinTimeoutMs);
      expect(clamped.enabled, isTrue);
      expect(clamped.headers, <String, String>{'user-agent': 'ua'});
    });
  });

  group('validation', () {
    test('a good profile has no issue', () {
      expect(validateTwitchEndpointProfile(_profile()), isEmpty);
      expect(
        validateTwitchEndpointProfile(
          _profile(
            id: 'My_id-1.2',
            url: _dollarTemplate,
            name: 'Name',
            priority: kTwitchEndpointPriorityLimit,
            connectTimeoutMs: kTwitchEndpointMaxTimeoutMs,
            headers: const <String, String>{'User-Agent': 'FushiTest'},
            healthUrl: '$_base/health',
          ),
          otherIds: const <String>['other'],
        ),
        isEmpty,
      );
    });

    test('the id is required, well formed and unique', () {
      expect(
        validateTwitchEndpointProfile(_profile(id: '')),
        <TwitchEndpointIssue>[TwitchEndpointIssue.idEmpty],
      );
      for (final String bad in <String>['bad id', 'a/b', 'é', 'a' * 65]) {
        expect(
          validateTwitchEndpointProfile(_profile(id: bad)),
          <TwitchEndpointIssue>[TwitchEndpointIssue.idInvalid],
          reason: bad,
        );
      }
      expect(
        validateTwitchEndpointProfile(
          _profile(),
          otherIds: const <String>['main'],
        ),
        <TwitchEndpointIssue>[TwitchEndpointIssue.idDuplicate],
      );
      expect(
        validateTwitchEndpointProfile(_profile(id: 'a' * 64)),
        isEmpty,
        reason: 'the longest id',
      );
    });

    test('the name, timeout and priority have limits', () {
      expect(
        validateTwitchEndpointProfile(_profile(name: 'n' * 65)),
        <TwitchEndpointIssue>[TwitchEndpointIssue.nameTooLong],
      );
      expect(
        validateTwitchEndpointProfile(_profile(name: 'a\nb')),
        <TwitchEndpointIssue>[TwitchEndpointIssue.nameTooLong],
      );
      for (final int bad in <int>[
        kTwitchEndpointMinTimeoutMs - 1,
        kTwitchEndpointMaxTimeoutMs + 1,
      ]) {
        expect(
          validateTwitchEndpointProfile(_profile(connectTimeoutMs: bad)),
          <TwitchEndpointIssue>[TwitchEndpointIssue.timeoutOutOfRange],
          reason: '$bad',
        );
      }
      expect(
        validateTwitchEndpointProfile(
          _profile(connectTimeoutMs: kTwitchEndpointMinTimeoutMs),
        ),
        isEmpty,
      );
      for (final int bad in <int>[
        kTwitchEndpointPriorityLimit + 1,
        -kTwitchEndpointPriorityLimit - 1,
      ]) {
        expect(
          validateTwitchEndpointProfile(_profile(priority: bad)),
          <TwitchEndpointIssue>[TwitchEndpointIssue.priorityOutOfRange],
          reason: '$bad',
        );
      }
    });

    test('only the allowed headers pass, with a sane value', () {
      expect(
        validateTwitchEndpointProfile(
          _profile(headers: const <String, String>{'authorization': 'x'}),
        ),
        <TwitchEndpointIssue>[TwitchEndpointIssue.headerNotAllowed],
      );
      expect(
        validateTwitchEndpointProfile(
          _profile(headers: const <String, String>{'cookie': 'x'}),
        ),
        <TwitchEndpointIssue>[TwitchEndpointIssue.headerNotAllowed],
      );
      for (final String bad in <String>['', 'a\nb', 'x' * 513]) {
        expect(
          validateTwitchEndpointProfile(
            _profile(headers: <String, String>{'origin': bad}),
          ),
          <TwitchEndpointIssue>[TwitchEndpointIssue.headerValueInvalid],
          reason: 'value length ${bad.length}',
        );
      }
      for (final String header in kTwitchEndpointAllowedHeaders) {
        expect(
          validateTwitchEndpointProfile(
            _profile(headers: <String, String>{header: 'x'}),
          ),
          isEmpty,
          reason: header,
        );
      }
    });

    test('the issues come in field order', () {
      expect(
        validateTwitchEndpointProfile(
          _profile(
            id: '',
            url: 'http://resolver.example',
            healthUrl: 'http://resolver.example/health',
            connectTimeoutMs: 1,
            priority: 99999,
            headers: const <String, String>{'cookie': 'x'},
          ),
        ),
        <TwitchEndpointIssue>[
          TwitchEndpointIssue.idEmpty,
          TwitchEndpointIssue.urlNotHttps,
          TwitchEndpointIssue.healthUrlInvalid,
          TwitchEndpointIssue.timeoutOutOfRange,
          TwitchEndpointIssue.priorityOutOfRange,
          TwitchEndpointIssue.headerNotAllowed,
        ],
      );
    });

    test('every issue has its own sentence', () {
      final Set<String> sentences = <String>{};
      for (final TwitchEndpointIssue issue in TwitchEndpointIssue.values) {
        final String text = TwitchText.endpointIssue(issue);
        expect(text, isNotEmpty, reason: issue.name);
        sentences.add(text);
      }
      expect(sentences, hasLength(TwitchEndpointIssue.values.length));
    });

    test('only valid, unique profiles are applied, at most sixteen', () {
      final List<TwitchEndpointProfile> applied =
          twitchApplicableProfiles(<TwitchEndpointProfile>[
            _profile(id: 'a'),
            _profile(id: 'a', url: '$_base/other'),
            _profile(id: 'b', url: 'http://resolver.example'),
            _profile(id: 'c', url: _dollarTemplate),
          ]);
      expect(
        <String>[for (final TwitchEndpointProfile p in applied) p.id],
        <String>['a', 'c'],
      );
      expect(applied.first.url, _base, reason: 'the first duplicate wins');

      final List<TwitchEndpointProfile> many = twitchApplicableProfiles(
        <TwitchEndpointProfile>[
          for (int i = 0; i < 20; i++) _profile(id: 'p$i'),
        ],
      );
      expect(many, hasLength(kTwitchMaxEndpointProfiles));
    });

    test('a generated id is a valid unused id', () {
      expect(
        twitchUniqueProfileId('My Endpoint!', const <String>[]),
        'my-endpoint',
      );
      expect(
        twitchUniqueProfileId('My Endpoint!', const <String>['my-endpoint']),
        'my-endpoint-2',
      );
      expect(
        twitchUniqueProfileId('My Endpoint!', const <String>[
          'my-endpoint',
          'my-endpoint-2',
        ]),
        'my-endpoint-3',
      );
      expect(twitchUniqueProfileId('', const <String>[]), 'endpoint');
      expect(twitchUniqueProfileId('***', const <String>[]), 'endpoint');
      expect(twitchUniqueProfileId('éé', const <String>[]), 'endpoint');
      expect(twitchUniqueProfileId('a' * 100, const <String>[]), hasLength(48));
      for (final String base in <String>[
        'My Endpoint!',
        '',
        'a' * 100,
        '--x--',
      ]) {
        final String id = twitchUniqueProfileId(base, const <String>[]);
        expect(
          validateTwitchEndpointProfile(_profile(id: id)),
          isEmpty,
          reason: base,
        );
      }
    });
  });

  group('storage', () {
    test('the profiles round-trip through the stored entry', () {
      final List<TwitchEndpointProfile> back = decodeTwitchEndpointProfiles(
        encodeTwitchEndpointProfiles(<TwitchEndpointProfile>[
          _profile(name: 'Main', healthUrl: '$_base/health'),
          _profile(id: 'second', url: _dollarTemplate, priority: 5),
        ]),
      );
      expect(
        <String>[for (final TwitchEndpointProfile p in back) p.id],
        <String>['main', 'second'],
      );
      expect(back.first.name, 'Main');
      expect(back.first.healthUrl, '$_base/health');
      expect(back.last.url, _dollarTemplate);
      expect(back.last.priority, 5);
      expect(
        encodeTwitchEndpointProfiles(const <TwitchEndpointProfile>[]),
        contains('"v":1'),
      );
    });

    test(
      'an unreadable entry yields nothing, a partly readable one the rest',
      () {
        expect(decodeTwitchEndpointProfiles(null), isEmpty);
        expect(decodeTwitchEndpointProfiles(''), isEmpty);
        expect(decodeTwitchEndpointProfiles('not json'), isEmpty);
        expect(decodeTwitchEndpointProfiles('[]'), isEmpty);
        expect(decodeTwitchEndpointProfiles('{"profiles":3}'), isEmpty);
        final List<TwitchEndpointProfile> salvaged =
            decodeTwitchEndpointProfiles(
              '{"profiles":['
              '{"id":"a","url":"https://a.example"},'
              '{"id":"a","url":"https://b.example"},'
              '{"id":"","url":"x"},'
              '"nope",'
              '{"id":"c"}'
              ']}',
            );
        expect(salvaged, hasLength(1));
        expect(salvaged.single.id, 'a');
        expect(salvaged.single.url, 'https://a.example');
      },
    );

    test('at most sixteen profiles are read back', () {
      final String json = encodeTwitchEndpointProfiles(<TwitchEndpointProfile>[
        for (int i = 0; i < 20; i++) _profile(id: 'p$i'),
      ]);
      expect(
        decodeTwitchEndpointProfiles(json),
        hasLength(kTwitchMaxEndpointProfiles),
      );
    });
  });

  group('policy', () {
    test('the defaults match the core', () {
      const TwitchEndpointPolicy policy = TwitchEndpointPolicy();
      final ResolverPolicy core = policy.toResolver();
      const ResolverPolicy coreDefault = ResolverPolicy();
      expect(core.selectedProfile, coreDefault.selectedProfile);
      expect(core.autoFailover, coreDefault.autoFailover);
      expect(core.maxRetries, coreDefault.maxRetries);
      expect(core.retryBase, coreDefault.retryBase);
      expect(core.retryCap, coreDefault.retryCap);
      expect(core.failureThreshold, coreDefault.failureThreshold);
      expect(core.cooldown, coreDefault.cooldown);
      expect(core.healthInterval, coreDefault.healthInterval);
    });

    test('clamped brings every number into the core range', () {
      final TwitchEndpointPolicy high = const TwitchEndpointPolicy(
        maxRetries: 99,
        retryBaseMs: 999999,
        retryCapMs: 99999999,
        failureThreshold: 999,
        cooldownMs: 99999999,
        healthIntervalMs: 99999999,
      ).clamped();
      expect(high.maxRetries, TwitchEndpointPolicy.maxRetriesLimit);
      expect(high.retryBaseMs, TwitchEndpointPolicy.retryBaseLimit);
      expect(high.retryCapMs, TwitchEndpointPolicy.retryCapLimit);
      expect(high.failureThreshold, TwitchEndpointPolicy.failureThresholdLimit);
      expect(high.cooldownMs, TwitchEndpointPolicy.cooldownLimit);
      expect(high.healthIntervalMs, TwitchEndpointPolicy.healthIntervalLimit);

      final TwitchEndpointPolicy low = const TwitchEndpointPolicy(
        maxRetries: -3,
        retryBaseMs: 0,
        retryCapMs: 0,
        failureThreshold: 0,
        cooldownMs: -1,
        healthIntervalMs: 100,
      ).clamped();
      expect(low.maxRetries, 0);
      expect(low.retryBaseMs, 1);
      expect(low.retryCapMs, 1);
      expect(low.failureThreshold, 1);
      expect(low.cooldownMs, 0);
      expect(low.healthIntervalMs, TwitchEndpointPolicy.healthIntervalMin);

      expect(
        const TwitchEndpointPolicy(
          healthIntervalMs: 0,
        ).clamped().healthIntervalMs,
        0,
        reason: 'no periodic check stays off',
      );
      final TwitchEndpointPolicy capBelowBase = const TwitchEndpointPolicy(
        retryBaseMs: 1000,
        retryCapMs: 10,
      ).clamped();
      expect(
        capBelowBase.retryCapMs,
        1000,
        reason: 'the cap is never below the base',
      );
    });

    test('a blank selection means none', () {
      expect(
        const TwitchEndpointPolicy(
          selectedProfile: '  ',
        ).clamped().selectedProfile,
        isNull,
      );
      expect(
        const TwitchEndpointPolicy(
          selectedProfile: ' main ',
        ).clamped().selectedProfile,
        'main',
      );
    });

    test('a selection that points at nothing is not handed to the core', () {
      const TwitchEndpointPolicy policy = TwitchEndpointPolicy(
        selectedProfile: 'main',
        autoFailover: true,
        maxRetries: 2,
        retryBaseMs: 500,
        retryCapMs: 4000,
        failureThreshold: 4,
        cooldownMs: 60000,
        healthIntervalMs: 20000,
      );
      expect(policy.toResolver().selectedProfile, 'main');
      expect(
        policy.toResolver(availableIds: const <String>['main']).selectedProfile,
        'main',
      );
      expect(
        policy
            .toResolver(availableIds: const <String>['other'])
            .selectedProfile,
        isNull,
      );
      expect(
        policy.toResolver(availableIds: const <String>[]).selectedProfile,
        isNull,
      );
      final ResolverPolicy core = policy.toResolver();
      expect(core.autoFailover, isTrue);
      expect(core.maxRetries, 2);
      expect(core.retryBase, const Duration(milliseconds: 500));
      expect(core.retryCap, const Duration(milliseconds: 4000));
      expect(core.failureThreshold, 4);
      expect(core.cooldown, const Duration(milliseconds: 60000));
      expect(core.healthInterval, const Duration(milliseconds: 20000));
    });

    test('copyWith can clear the selection', () {
      const TwitchEndpointPolicy policy = TwitchEndpointPolicy(
        selectedProfile: 'main',
      );
      expect(policy.copyWith(maxRetries: 3).selectedProfile, 'main');
      expect(policy.copyWith(maxRetries: 3).maxRetries, 3);
      expect(
        policy.copyWith(clearSelectedProfile: true).selectedProfile,
        isNull,
      );
      expect(policy.copyWith(selectedProfile: 'next').selectedProfile, 'next');
    });

    test('the stored form round-trips and is tolerant', () {
      const TwitchEndpointPolicy policy = TwitchEndpointPolicy(
        selectedProfile: 'main',
        autoFailover: true,
        maxRetries: 4,
        retryBaseMs: 250,
        retryCapMs: 2500,
        failureThreshold: 6,
        cooldownMs: 45000,
        healthIntervalMs: 60000,
      );
      final TwitchEndpointPolicy back = TwitchEndpointPolicy.decode(
        policy.encode(),
      );
      expect(back.selectedProfile, 'main');
      expect(back.autoFailover, isTrue);
      expect(back.maxRetries, 4);
      expect(back.retryBaseMs, 250);
      expect(back.retryCapMs, 2500);
      expect(back.failureThreshold, 6);
      expect(back.cooldownMs, 45000);
      expect(back.healthIntervalMs, 60000);

      for (final String? bad in <String?>[null, '', 'not json', '[1]', '"x"']) {
        final TwitchEndpointPolicy fallback = TwitchEndpointPolicy.decode(bad);
        expect(fallback.maxRetries, 1, reason: '$bad');
        expect(fallback.selectedProfile, isNull, reason: '$bad');
        expect(fallback.autoFailover, isFalse, reason: '$bad');
      }
      final TwitchEndpointPolicy odd = TwitchEndpointPolicy.decode(
        '{"selected":3,"autoFailover":"yes","maxRetries":2.7,"failureThreshold":9999,"healthIntervalMs":10}',
      );
      expect(odd.selectedProfile, isNull);
      expect(odd.autoFailover, isFalse);
      expect(odd.maxRetries, 2);
      expect(odd.failureThreshold, TwitchEndpointPolicy.failureThresholdLimit);
      expect(odd.healthIntervalMs, TwitchEndpointPolicy.healthIntervalMin);
    });
  });

  group('request filter', () {
    test('the defaults are off, with the built-in list on', () {
      const TwitchFilterSettings filter = TwitchFilterSettings();
      expect(filter.enabled, isFalse);
      expect(filter.builtin, isTrue);
      expect(filter.block, isEmpty);
      expect(filter.allow, isEmpty);
    });

    test('toConfig and copyWith carry every field', () {
      const TwitchFilterSettings filter = TwitchFilterSettings(
        enabled: true,
        builtin: false,
        block: <String>['ads.example'],
        allow: <String>['ok.example'],
      );
      final RequestFilterConfig config = filter.toConfig();
      expect(config.enabled, isTrue);
      expect(config.builtin, isFalse);
      expect(config.block, <String>['ads.example']);
      expect(config.allow, <String>['ok.example']);
      final TwitchFilterSettings next = filter.copyWith(enabled: false);
      expect(next.enabled, isFalse);
      expect(next.builtin, isFalse);
      expect(next.block, <String>['ads.example']);
    });

    test('the stored form round-trips and is tolerant', () {
      const TwitchFilterSettings filter = TwitchFilterSettings(
        enabled: true,
        builtin: false,
        block: <String>['ads.example', 'track.example'],
        allow: <String>['ok.example'],
      );
      final TwitchFilterSettings back = TwitchFilterSettings.decode(
        filter.encode(),
      );
      expect(back.enabled, isTrue);
      expect(back.builtin, isFalse);
      expect(back.block, <String>['ads.example', 'track.example']);
      expect(back.allow, <String>['ok.example']);

      for (final String? bad in <String?>[null, '', 'not json', '[1]', '3']) {
        final TwitchFilterSettings fallback = TwitchFilterSettings.decode(bad);
        expect(fallback.enabled, isFalse, reason: '$bad');
        expect(fallback.builtin, isTrue, reason: '$bad');
        expect(fallback.block, isEmpty, reason: '$bad');
      }
      final TwitchFilterSettings odd = TwitchFilterSettings.decode(
        '{"enabled":"yes","builtin":1,"block":["a.example",3,null," a.example "],"allow":"x"}',
      );
      expect(odd.enabled, isFalse);
      expect(odd.builtin, isTrue);
      expect(odd.block, <String>['a.example']);
      expect(odd.allow, isEmpty);
    });

    test('rules are trimmed, deduplicated and bounded', () {
      expect(
        normalizeTwitchFilterRules(<String>[
          ' a.example ',
          '',
          'a.example',
          'b.example',
          '   ',
        ]),
        <String>['a.example', 'b.example'],
      );
      expect(
        normalizeTwitchFilterRules(<String>[
          'ok.example',
          'bad\tvalue',
          'bad\nvalue',
        ]),
        <String>['ok.example'],
        reason: 'control characters are refused',
      );
      expect(
        normalizeTwitchFilterRules(<String>[
          'x' * (kTwitchFilterRuleMaxLength + 1),
          'fine.example',
        ]),
        <String>['fine.example'],
      );
      expect(
        normalizeTwitchFilterRules(<String>[
          for (int i = 0; i < 300; i++) 'r$i.example',
        ]),
        hasLength(kTwitchFilterMaxRules),
      );
    });

    test('the text area is one rule per line', () {
      expect(
        parseTwitchFilterRules('a.example\n\n  b.example  \r\na.example\n'),
        <String>['a.example', 'b.example'],
      );
      expect(parseTwitchFilterRules(''), isEmpty);
    });
  });
}
