import 'package:flutter_test/flutter_test.dart';
import 'package:fushi/src/media/video/twitch/twitch_endpoint_config.dart';
import 'package:fushi/src/media/video/twitch/twitch_playback_launcher.dart';
import 'package:fushi/src/media/video/twitch/twitch_prefs.dart';
import 'package:fushi/src/media/video/twitch/twitch_proxy_presets.dart';
import 'package:fushi/src/media/video/twitch/twitch_strings.dart';
import 'package:fushi/src/media/video/twitch/twitch_video_client.dart';
import 'package:fushi_twitch/fushi_twitch.dart';

ResolvedPlaybackSource _validSource({
  String resolver = 'custom',
  String mediaType = 'hls',
  Map<String, String> headers = const <String, String>{},
}) => ResolvedPlaybackSource.fromJson(<String, Object?>{
  'sourceUri': 'https://example.org/master.m3u8',
  'mediaType': mediaType,
  'recoveryMetadata': <String, Object?>{'resolver': resolver},
  'headers': headers,
  'isLive': true,
  'capabilities': <String, Object?>{'isLive': true, 'hasLiveEdge': true},
  'qualityVariants': <Map<String, Object?>>[
    <String, Object?>{
      'label': '1080p',
      'height': 1080,
      'bandwidth': 6000000,
      'uri': 'https://example.org/1080.m3u8',
      'isSource': true,
      'audioOnly': false,
    },
  ],
});

void main() {
  group('proxy preset registry', () {
    test(
      'contains the verified Luminous and PerfProd presets without ReYohoho',
      () {
        expect(kTwitchProxyPresets, hasLength(12));
        expect(
          twitchProxyPresetsFor(TwitchProxyProvider.luminous),
          hasLength(4),
        );
        expect(
          twitchProxyPresetsFor(TwitchProxyProvider.perfProd),
          hasLength(8),
        );
        final Set<String> ids = <String>{};
        for (final TwitchProxyPreset preset in kTwitchProxyPresets) {
          expect(ids.add(preset.id), isTrue, reason: 'unique id ${preset.id}');
          final TwitchEndpointProfile profile = preset.toEndpointProfile();
          expect(
            validateTwitchEndpointProfile(profile),
            isEmpty,
            reason: '${preset.id} must satisfy native endpoint rules',
          );
          expect(
            profile.headers,
            isEmpty,
            reason: 'no auth headers or cookies',
          );
          expect(profile.enabled, isTrue);
          expect(preset.baseUrl, startsWith('https://'));
          expect(preset.baseUrl, isNot(contains('rhhhhhhh.live')));
        }
        expect(twitchProxyPresetById(kDefaultTwitchProxyPresetId), isNotNull);
        expect(
          sanitizeTwitchProxyPresetId('unknown.preset'),
          kDefaultTwitchProxyPresetId,
        );
      },
    );

    test(
      'expands bare base URLs identically to Rust CustomEndpointResolver',
      () {
        final TwitchProxyPreset eu = twitchProxyPresetById(
          'preset.luminous_eu',
        )!;
        expect(
          twitchProxyPresetRequestUrl(eu, '  My_Channel99  '),
          'https://eu.luminous.dev/live/my_channel99'
          '?allow_source=true&allow_audio_only=true&fast_bread=true',
        );
        final TwitchProxyPreset na = twitchProxyPresetById('preset.pp_na')!;
        expect(
          twitchProxyPresetRequestUrl(na, 'testchannel'),
          'https://lb-na.cdn-perfprod.com/live/testchannel'
          '?allow_source=true&allow_audio_only=true&fast_bread=true',
        );
        expect(twitchProxyPresetRequestUrl(eu, ''), isNull);
        expect(twitchProxyPresetRequestUrl(eu, '../etc'), isNull);
        expect(twitchProxyPresetRequestUrl(eu, 'bad channel'), isNull);
      },
    );
  });

  group('official embed URI & navigation policy', () {
    test(
      'builds clean player.twitch.tv embed URI with parent and no tokens',
      () {
        final Uri? uri = twitchOfficialEmbedUri('  Some_Channel  ');
        expect(uri, isNotNull);
        expect(uri!.scheme, 'https');
        expect(uri.host, 'player.twitch.tv');
        expect(uri.queryParameters['channel'], 'some_channel');
        expect(uri.queryParameters['muted'], 'false');
        expect(uri.queryParameters['parent'], kTwitchOfficialEmbedParent);
        expect(uri.queryParameters.keys, <String>[
          'channel',
          'muted',
          'parent',
        ]);
        expect(twitchOfficialEmbedUri(''), isNull);
        expect(twitchOfficialEmbedUri('bad/channel'), isNull);

        final Uri? vod = twitchOfficialVodEmbedUri('223456789');
        expect(vod, isNotNull);
        expect(vod!.host, 'player.twitch.tv');
        expect(vod.queryParameters['video'], '223456789');
        expect(vod.queryParameters['parent'], kTwitchOfficialEmbedParent);
        expect(twitchOfficialVodEmbedUri('not-a-number'), isNull);

        final Uri? clip = twitchOfficialClipEmbedUri('BestMomentClip-123_ab');
        expect(clip, isNotNull);
        expect(clip!.host, 'clips.twitch.tv');
        expect(clip.path, '/embed');
        expect(clip.queryParameters['clip'], 'BestMomentClip-123_ab');
        expect(clip.queryParameters['parent'], kTwitchOfficialEmbedParent);
        expect(twitchOfficialClipEmbedUri('bad/clip'), isNull);
      },
    );

    test(
      'confines top-level navigation to player.twitch.tv and clips.twitch.tv and allows subframes',
      () {
        expect(
          twitchOfficialEmbedAllowsNavigation(
            Uri.parse('https://player.twitch.tv/?channel=demo&parent=fushi'),
            isForMainFrame: true,
          ),
          isTrue,
        );
        expect(
          twitchOfficialEmbedAllowsNavigation(
            Uri.parse('https://clips.twitch.tv/embed?clip=Slug&parent=fushi'),
            isForMainFrame: true,
          ),
          isTrue,
        );
        expect(
          twitchOfficialEmbedAllowsNavigation(
            Uri.parse('about:blank'),
            isForMainFrame: true,
          ),
          isTrue,
        );
        expect(
          twitchOfficialEmbedAllowsNavigation(
            Uri.parse('https://www.twitch.tv/demo'),
            isForMainFrame: true,
          ),
          isFalse,
        );
        expect(
          twitchOfficialEmbedAllowsNavigation(
            Uri.parse('http://player.twitch.tv/?channel=demo'),
            isForMainFrame: true,
          ),
          isFalse,
        );
        expect(
          twitchOfficialEmbedAllowsNavigation(
            Uri.parse('https://static.twitchcdn.net/script.js'),
            isForMainFrame: false,
          ),
          isTrue,
        );
      },
    );
  });

  group('playback planning and fallback', () {
    test('official player mode never invokes resolve', () async {
      int resolveCalls = 0;
      final TwitchPlaybackPlan plan = await planTwitchPlayback(
        source: TwitchPlaybackSource.officialPlayer,
        hasEnabledCustomEndpoint: true,
        resolve: () async {
          resolveCalls++;
          return _validSource();
        },
      );
      expect(resolveCalls, 0);
      expect(plan, isA<TwitchOfficialEmbedPlaybackPlan>());
      expect((plan as TwitchOfficialEmbedPlaybackPlan).isFallback, isFalse);
    });

    test(
      'automatic proxy ordering places preferred, then last working, then fast-failover defaults',
      () {
        final List<TwitchEndpointProfile> defaultOrder =
            twitchOrderedProxyProfiles();
        expect(defaultOrder, hasLength(kTwitchProxyPresets.length));
        expect(defaultOrder.first.id, 'preset.luminous_eu');
        expect(defaultOrder.first.connectTimeoutMs, kTwitchAutoProxyTimeoutMs);
        expect(defaultOrder.first.priority, 0);

        final List<TwitchEndpointProfile> remembered =
            twitchOrderedProxyProfiles(lastWorkingPresetId: 'preset.pp_sa');
        expect(remembered.first.id, 'preset.pp_sa');
        expect(remembered[1].id, 'preset.luminous_eu');

        final List<TwitchEndpointProfile> preferredAndRemembered =
            twitchOrderedProxyProfiles(
              preferredPresetId: 'preset.pp_na',
              lastWorkingPresetId: 'preset.pp_sa',
            );
        expect(preferredAndRemembered[0].id, 'preset.pp_na');
        expect(preferredAndRemembered[1].id, 'preset.pp_sa');
        expect(preferredAndRemembered[2].id, 'preset.luminous_eu');
      },
    );

    test('automatic mode uses libmpv when resolve succeeds', () async {
      final ResolvedPlaybackSource resolved = _validSource();
      final TwitchPlaybackPlan plan = await planTwitchPlayback(
        source: TwitchPlaybackSource.automatic,
        hasEnabledCustomEndpoint: false,
        resolve: () async => resolved,
      );
      expect(plan, isA<TwitchLibmpvPlaybackPlan>());
      expect((plan as TwitchLibmpvPlaybackPlan).initialSource, same(resolved));
    });

    test('proxy preset uses libmpv when resolve succeeds', () async {
      final ResolvedPlaybackSource resolved = _validSource();
      final TwitchPlaybackPlan plan = await planTwitchPlayback(
        source: TwitchPlaybackSource.proxyPreset,
        hasEnabledCustomEndpoint: false,
        resolve: () async => resolved,
      );
      expect(plan, isA<TwitchLibmpvPlaybackPlan>());
      expect((plan as TwitchLibmpvPlaybackPlan).initialSource, same(resolved));
    });

    test(
      'proxy preset falls back to official player when resolve fails or returns invalid source',
      () async {
        for (final String code in <String>[
          'endpoint_failed',
          'timeout',
          'circuit_open',
          'network',
          'playlist_invalid',
          'blocked_by_filter',
        ]) {
          final TwitchPlaybackPlan plan = await planTwitchPlayback(
            source: TwitchPlaybackSource.proxyPreset,
            hasEnabledCustomEndpoint: true,
            resolve: () async => throw TwitchException(code),
          );
          expect(plan, isA<TwitchOfficialEmbedPlaybackPlan>());
          final TwitchOfficialEmbedPlaybackPlan embed =
              plan as TwitchOfficialEmbedPlaybackPlan;
          expect(embed.isFallback, isTrue);
          expect(embed.fallbackErrorCode, code);
          expect(
            TwitchText.fallbackNotice(
              customEndpoint: false,
              noEnabledEndpoint: false,
              errorCode: code,
            ),
            contains('official Twitch player'),
          );
        }

        final TwitchPlaybackPlan unsafePlan = await planTwitchPlayback(
          source: TwitchPlaybackSource.proxyPreset,
          hasEnabledCustomEndpoint: true,
          resolve: () async =>
              _validSource(headers: const <String, String>{'cookie': 'secret'}),
        );
        expect(unsafePlan, isA<TwitchOfficialEmbedPlaybackPlan>());
        expect(
          (unsafePlan as TwitchOfficialEmbedPlaybackPlan).fallbackErrorCode,
          'invalid_source',
        );
      },
    );

    test(
      'custom endpoint mode falls back without resolving when no endpoint is enabled',
      () async {
        int resolveCalls = 0;
        final TwitchPlaybackPlan plan = await planTwitchPlayback(
          source: TwitchPlaybackSource.customEndpoint,
          hasEnabledCustomEndpoint: false,
          resolve: () async {
            resolveCalls++;
            return _validSource();
          },
        );
        expect(resolveCalls, 0);
        expect(plan, isA<TwitchOfficialEmbedPlaybackPlan>());
        final TwitchOfficialEmbedPlaybackPlan embed =
            plan as TwitchOfficialEmbedPlaybackPlan;
        expect(embed.noEnabledEndpoint, isTrue);
        expect(embed.isFallback, isTrue);
      },
    );

    test(
      'cancellation and invalid_channel are rethrown instead of opening embed',
      () async {
        for (final String code in <String>[
          'cancelled',
          'closed',
          'invalid_channel',
        ]) {
          await expectLater(
            planTwitchPlayback(
              source: TwitchPlaybackSource.proxyPreset,
              hasEnabledCustomEndpoint: true,
              resolve: () async => throw TwitchException(code),
            ),
            throwsA(
              isA<TwitchException>().having(
                (TwitchException e) => e.code,
                'code',
                code,
              ),
            ),
          );
        }
      },
    );

    test(
      'extracts specific endpoint failure reasons and HTTP status from endpoint_failed',
      () async {
        final TwitchPlaybackPlan blocked = await planTwitchPlayback(
          source: TwitchPlaybackSource.proxyPreset,
          hasEnabledCustomEndpoint: true,
          resolve: () async => throw const TwitchException(
            'endpoint_failed',
            message: 'preset.pp_sa:forbidden:403',
            status: 403,
          ),
        );
        final TwitchOfficialEmbedPlaybackPlan blockedEmbed =
            blocked as TwitchOfficialEmbedPlaybackPlan;
        expect(blockedEmbed.fallbackErrorCode, 'forbidden');
        expect(blockedEmbed.fallbackHttpStatus, 403);
        expect(blockedEmbed.fallbackDetail, 'preset.pp_sa:forbidden:403');
        expect(
          TwitchText.fallbackNotice(
            customEndpoint: false,
            noEnabledEndpoint: false,
            errorCode: blockedEmbed.fallbackErrorCode,
            httpStatus: blockedEmbed.fallbackHttpStatus,
          ),
          contains('HTTP 403'),
        );

        final TwitchPlaybackPlan timedOut = await planTwitchPlayback(
          source: TwitchPlaybackSource.proxyPreset,
          hasEnabledCustomEndpoint: true,
          resolve: () async => throw const TwitchException(
            'endpoint_failed',
            message: 'preset.luminous_eu:timeout',
          ),
        );
        final TwitchOfficialEmbedPlaybackPlan timedOutEmbed =
            timedOut as TwitchOfficialEmbedPlaybackPlan;
        expect(timedOutEmbed.fallbackErrorCode, 'timeout');
        expect(timedOutEmbed.fallbackDetail, 'preset.luminous_eu:timeout');
        expect(
          TwitchText.fallbackNotice(
            customEndpoint: false,
            noEnabledEndpoint: false,
            errorCode: timedOutEmbed.fallbackErrorCode,
          ),
          contains('timed out'),
        );

        final TwitchPlaybackPlan invalidPlaylist = await planTwitchPlayback(
          source: TwitchPlaybackSource.proxyPreset,
          hasEnabledCustomEndpoint: true,
          resolve: () async => throw const TwitchException(
            'endpoint_failed',
            message: 'preset.luminous_eu:playlist_invalid',
          ),
        );
        final TwitchOfficialEmbedPlaybackPlan invalidEmbed =
            invalidPlaylist as TwitchOfficialEmbedPlaybackPlan;
        expect(invalidEmbed.fallbackErrorCode, 'playlist_invalid');
        expect(
          TwitchText.fallbackNotice(
            customEndpoint: false,
            noEnabledEndpoint: false,
            errorCode: invalidEmbed.fallbackErrorCode,
          ),
          contains('invalid playlist'),
        );

        final TwitchPlaybackPlan serverErr = await planTwitchPlayback(
          source: TwitchPlaybackSource.proxyPreset,
          hasEnabledCustomEndpoint: true,
          resolve: () async => throw const TwitchException(
            'endpoint_failed',
            message: 'preset.luminous_eu:server_error:502',
            status: 502,
          ),
        );
        final TwitchOfficialEmbedPlaybackPlan serverEmbed =
            serverErr as TwitchOfficialEmbedPlaybackPlan;
        expect(serverEmbed.fallbackErrorCode, 'server_error');
        expect(serverEmbed.fallbackHttpStatus, 502);
        expect(
          TwitchText.fallbackNotice(
            customEndpoint: false,
            noEnabledEndpoint: false,
            errorCode: serverEmbed.fallbackErrorCode,
            httpStatus: serverEmbed.fallbackHttpStatus,
          ),
          contains('HTTP 502'),
        );
      },
    );
  });

  group("playback with Twitch's internal API", () {
    test('Twitch\'s own streams are playable; the test fixtures are not', () {
      expect(isValidTwitchPlaybackSource(_validSource()), isTrue);
      expect(
        isValidTwitchPlaybackSource(_validSource(resolver: 'direct')),
        isTrue,
      );
      expect(
        isValidTwitchPlaybackSource(_validSource(resolver: 'fixture')),
        isFalse,
        reason: 'only the user\'s endpoints and Twitch itself may answer',
      );
      expect(
        isValidTwitchPlaybackSource(
          _validSource(resolver: 'direct', mediaType: 'mp4'),
        ),
        isFalse,
        reason: 'a stream is HLS',
      );
      expect(
        isValidTwitchPlaybackSource(
          _validSource(resolver: 'direct', mediaType: 'mp4'),
          mediaTypes: const <String>{'mp4'},
        ),
        isTrue,
        reason: 'a clip is a file',
      );
      expect(
        isValidTwitchPlaybackSource(
          _validSource(
            resolver: 'direct',
            headers: const <String, String>{'authorization': 'Bearer x'},
          ),
        ),
        isFalse,
        reason: 'no credential header ever reaches the player',
      );
    });

    test('official mode contacts nothing, even with the switch on', () async {
      int resolveCalls = 0;
      final TwitchPlaybackPlan plan = await planTwitchPlayback(
        source: TwitchPlaybackSource.officialPlayer,
        hasEnabledCustomEndpoint: false,
        useInternalApi: true,
        resolve: () async {
          resolveCalls++;
          return _validSource(resolver: 'direct');
        },
      );
      expect(resolveCalls, 0);
      expect(plan, isA<TwitchOfficialEmbedPlaybackPlan>());
      expect((plan as TwitchOfficialEmbedPlaybackPlan).isFallback, isFalse);
    });

    test(
      'custom mode without a profile resolves only when the switch is on',
      () async {
        int resolveCalls = 0;
        Future<ResolvedPlaybackSource> resolve() async {
          resolveCalls++;
          return _validSource(resolver: 'direct');
        }

        final TwitchPlaybackPlan off = await planTwitchPlayback(
          source: TwitchPlaybackSource.customEndpoint,
          hasEnabledCustomEndpoint: false,
          resolve: resolve,
        );
        expect(
          (off as TwitchOfficialEmbedPlaybackPlan).noEnabledEndpoint,
          isTrue,
        );
        expect(resolveCalls, 0);

        final TwitchPlaybackPlan on = await planTwitchPlayback(
          source: TwitchPlaybackSource.customEndpoint,
          hasEnabledCustomEndpoint: false,
          useInternalApi: true,
          resolve: resolve,
        );
        expect(resolveCalls, 1);
        expect(on, isA<TwitchLibmpvPlaybackPlan>());
        expect(
          (on as TwitchLibmpvPlaybackPlan).initialSource.recovery.resolver,
          'direct',
        );
      },
    );

    test(
      'automatic mode plays what the core resolved, from either source',
      () async {
        for (final String resolver in <String>['custom', 'direct']) {
          final TwitchPlaybackPlan plan = await planTwitchPlayback(
            source: TwitchPlaybackSource.automatic,
            hasEnabledCustomEndpoint: true,
            useInternalApi: true,
            resolve: () async => _validSource(resolver: resolver),
          );
          expect(plan, isA<TwitchLibmpvPlaybackPlan>(), reason: resolver);
        }
      },
    );

    test(
      'a failed internal-API step is what the fallback notice names',
      () async {
        // Both sources failed: the proxies, then Twitch's own streams.
        final TwitchPlaybackPlan both = await planTwitchPlayback(
          source: TwitchPlaybackSource.automatic,
          hasEnabledCustomEndpoint: true,
          useInternalApi: true,
          resolve: () async => throw const TwitchException(
            'endpoint_failed',
            message: 'custom:endpoint_failed direct:integrity_required',
          ),
        );
        final TwitchOfficialEmbedPlaybackPlan bothEmbed =
            both as TwitchOfficialEmbedPlaybackPlan;
        expect(bothEmbed.fallbackErrorCode, 'integrity_required');
        expect(
          bothEmbed.fallbackDetail,
          'direct:integrity_required',
          reason: 'value-free: a source name and a code',
        );

        // Only Twitch's own streams were tried.
        for (final String code in <String>[
          'integrity_required',
          'direct_unavailable',
        ]) {
          final TwitchPlaybackPlan alone = await planTwitchPlayback(
            source: TwitchPlaybackSource.customEndpoint,
            hasEnabledCustomEndpoint: false,
            useInternalApi: true,
            resolve: () async => throw TwitchException(code),
          );
          final TwitchOfficialEmbedPlaybackPlan embed =
              alone as TwitchOfficialEmbedPlaybackPlan;
          expect(embed.fallbackErrorCode, code);
          expect(
            TwitchText.fallbackNotice(
              customEndpoint: true,
              noEnabledEndpoint: false,
              errorCode: code,
            ),
            allOf(contains('internal API'), contains('official Twitch player')),
          );
        }
      },
    );

    test(
      'a failure Twitch reported is worded as Twitch’s, not as a proxy’s',
      () async {
        Future<TwitchOfficialEmbedPlaybackPlan> fail(String message) async =>
            await planTwitchPlayback(
                  source: TwitchPlaybackSource.automatic,
                  hasEnabledCustomEndpoint: true,
                  useInternalApi: true,
                  resolve: () async => throw TwitchException(
                    'endpoint_failed',
                    message: message,
                  ),
                )
                as TwitchOfficialEmbedPlaybackPlan;
        String notice(TwitchOfficialEmbedPlaybackPlan plan) =>
            TwitchText.fallbackNotice(
              customEndpoint: false,
              noEnabledEndpoint: false,
              errorCode: plan.fallbackErrorCode,
              httpStatus: plan.fallbackHttpStatus,
              fromTwitch: plan.fallbackFromTwitch,
            );

        // Twitch refused (a geoblock); the proxy only had a server error.
        final TwitchOfficialEmbedPlaybackPlan twitch = await fail(
          'a:server_error:500 direct:forbidden:403',
        );
        expect(twitch.fallbackErrorCode, 'forbidden');
        expect(twitch.fallbackHttpStatus, 403);
        expect(twitch.fallbackFromTwitch, isTrue);
        expect(notice(twitch), contains('Twitch’s internal API blocked'));
        expect(notice(twitch), isNot(contains('proxy')));

        // The proxy is the one that refused; Twitch only failed less.
        final TwitchOfficialEmbedPlaybackPlan proxy = await fail(
          'a:forbidden:403 direct:server_error:500',
        );
        expect(proxy.fallbackErrorCode, 'forbidden');
        expect(proxy.fallbackFromTwitch, isFalse);
        expect(notice(proxy), contains('The proxy blocked this request'));

        // Only Twitch's streams were asked, so whatever failed was Twitch's.
        final TwitchPlaybackPlan alone = await planTwitchPlayback(
          source: TwitchPlaybackSource.customEndpoint,
          hasEnabledCustomEndpoint: false,
          useInternalApi: true,
          resolve: () async => throw const TwitchException('timeout'),
        );
        final TwitchOfficialEmbedPlaybackPlan aloneEmbed =
            alone as TwitchOfficialEmbedPlaybackPlan;
        expect(aloneEmbed.fallbackFromTwitch, isTrue);
        expect(notice(aloneEmbed), contains('Twitch’s internal API timed out'));

        // With the switch off nothing of Twitch's was asked.
        final TwitchPlaybackPlan proxiesOnly = await planTwitchPlayback(
          source: TwitchPlaybackSource.automatic,
          hasEnabledCustomEndpoint: true,
          resolve: () async => throw const TwitchException('timeout'),
        );
        expect(
          (proxiesOnly as TwitchOfficialEmbedPlaybackPlan).fallbackFromTwitch,
          isFalse,
        );
      },
    );

    test('every failure the core can report has a sentence of its own', () {
      for (final String code in <String>[
        'authorization_required',
        'direct_unavailable',
        'integrity_required',
      ]) {
        final String sentence = TwitchText.errorFor(code);
        expect(
          sentence,
          isNot(TwitchText.errorFor(TwitchText.unexpected)),
          reason: code,
        );
        expect(
          sentence,
          anyOf(contains('internal API'), contains('integrity')),
          reason: code,
        );
      }
    });
  });
}
