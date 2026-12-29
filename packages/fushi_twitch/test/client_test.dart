@Timeout(Duration(minutes: 3))
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' show Random;

import 'package:fushi_twitch/fushi_twitch.dart';
import 'package:test/test.dart';

/// Path of the release `libfushi_twitch` built by the native CI job.
final String? _library = Platform.environment['FUSHI_TWITCH_LIBRARY'];
final Object _skip = _library == null
    ? 'Native integration job supplies the release library'
    : false;

/// The event lane the clients of the running group are built with. Set by the
/// `native chat` groups, which run once per lane.
TwitchEventTransport _eventTransport = TwitchEventTransport.auto;

const _acceptHeader =
    'application/x-mpegURL, application/vnd.apple.mpegurl, '
    'application/json, text/plain';

const _master =
    '#EXTM3U\n'
    '#EXT-X-STREAM-INF:BANDWIDTH=6000000,RESOLUTION=1920x1080,'
    'FRAME-RATE=60.000,CODECS="avc1.64002A,mp4a.40.2"\n'
    'https://video.example/1080p60.m3u8\n'
    '#EXT-X-STREAM-INF:BANDWIDTH=2500000,RESOLUTION=1280x720,'
    'FRAME-RATE=30.000,CODECS="avc1.4D001F,mp4a.40.2"\n'
    'https://video.example/720p.m3u8\n';

const _media =
    '#EXTM3U\n'
    '#EXT-X-VERSION:3\n'
    '#EXT-X-TARGETDURATION:6\n'
    '#EXT-X-MEDIA-SEQUENCE:100\n'
    '#EXTINF:6.000,\n'
    'https://video.example/100.ts\n'
    '#EXTINF:4.500,\n'
    'https://video.example/101.ts\n'
    '#EXT-X-ENDLIST\n';

void main() {
  group('models', () {
    test('chat fragments decode every known type and keep unknown ones', () {
      final fragments = <Map<String, dynamic>>[
        {'type': 'text', 'text': 'hi '},
        {
          'type': 'emote',
          'id': '25',
          'name': 'Kappa',
          'url': 'https://static-cdn.jtvnw.net/emoticons/v2/25/static/dark/2.0',
          'animated': false,
        },
        {
          'type': 'gif',
          'id': 'g',
          'asset': 'https://cdn.example/g.gif',
          'width': 32,
          'height': 16,
        },
        {
          'type': 'cheermote',
          'prefix': 'Cheer',
          'bits': 100,
          'tier': 1,
          'text': 'Cheer100',
        },
        {
          'type': 'mention',
          'userId': '8',
          'login': 'bob',
          'name': 'Bob',
          'text': '@Bob',
        },
        {'type': 'link', 'url': 'https://example.org', 'text': 'example.org'},
        {'type': 'future', 'rawType': 'future', 'fallbackText': '?'},
      ].map(ChatFragment.fromJson).toList();

      expect(fragments[0], isA<TextChatFragment>());
      expect(
        fragments[1],
        isA<EmoteChatFragment>()
            .having((f) => f.id, 'id', '25')
            .having((f) => f.animated, 'animated', false),
      );
      expect(
        fragments[2],
        isA<GifChatFragment>()
            .having((f) => f.asset, 'asset', 'https://cdn.example/g.gif')
            .having((f) => f.width, 'width', 32),
      );
      expect(
        fragments[3],
        isA<CheermoteChatFragment>().having((f) => f.bits, 'bits', 100),
      );
      expect(
        fragments[4],
        isA<MentionChatFragment>().having((f) => f.login, 'login', 'bob'),
      );
      expect(
        fragments[5],
        isA<LinkChatFragment>().having((f) => f.text, 'text', 'example.org'),
      );
      expect(
        fragments[6],
        isA<UnknownChatFragment>()
            .having((f) => f.rawType, 'rawType', 'future')
            .having((f) => f.plainText, 'plainText', '?'),
      );
    });

    test('chat items decode and unknown kinds survive', () {
      expect(
        ChatItem.fromJson({'kind': 'deletion', 'messageId': 'm1'}),
        isA<ChatDeletionItem>().having((i) => i.messageId, 'messageId', 'm1'),
      );
      expect(
        ChatItem.fromJson({'kind': 'clear'}),
        isA<ChatClearItem>().having((i) => i.clearsAll, 'clearsAll', true),
      );
      expect(
        ChatItem.fromJson({'kind': 'clear', 'userId': '7'}),
        isA<ChatClearItem>().having((i) => i.clearsAll, 'clearsAll', false),
      );
      expect(
        ChatItem.fromJson({'kind': 'poll'}),
        isA<ChatUnknownItem>().having((i) => i.kind, 'kind', 'poll'),
      );
      final batch = ChatBatchEvent.fromJson({
        'sessionId': 'chat-1',
        'generation': 1,
        'items': [
          {
            'kind': 'message',
            'id': 'm',
            'channelId': '1',
            'userId': '2',
            'login': 'a',
            'displayName': 'A',
            'text': 'x',
            'fragments': [
              {'type': 'text', 'text': 'x'},
            ],
            'receivedAtMs': 1700000000000,
          },
          {'kind': 'notice', 'noticeType': 'sub', 'systemMessage': 's'},
        ],
      });
      expect(batch.sessionId, 'chat-1');
      expect(batch.items, hasLength(2));
      final message = (batch.items.first as ChatMessageItem).message;
      expect(message.messageType, 'text');
      expect(message.receivedAt!.isUtc, isTrue);
      expect(batch.items.last, isA<ChatNoticeItem>());
    });

    test('channel emotes decode, and the channel wins over the global set', () {
      final emotes = ChannelEmotes.fromJson({
        'global': [
          {
            'id': 'g1',
            'name': 'Clap',
            'url': 'https://cdn.example/g1/2x.webp',
            'width': 96,
            'height': 32,
            'animated': true,
            'zeroWidth': false,
            'provider': '7tv',
          },
          {'id': 'g2', 'name': 'Rain', 'zeroWidth': true},
        ],
        'channel': [
          {'id': 'c1', 'name': 'Clap', 'url': 'https://cdn.example/c1/2x.webp'},
          {'id': 'c2', 'name': 'clap'},
        ],
      });
      final global = emotes.global.first;
      expect(
        [global.id, global.name, global.url, global.width, global.height],
        ['g1', 'Clap', 'https://cdn.example/g1/2x.webp', 96, 32],
      );
      expect([global.animated, global.zeroWidth], [true, false]);
      expect(global.provider, '7tv');
      expect(emotes.global.last.zeroWidth, isTrue);
      expect(emotes.global.last.width, isNull);
      // Names are compared exactly, so "clap" is another emote.
      expect(emotes.byName.map((name, emote) => MapEntry(name, emote.id)), {
        'Clap': 'c1',
        'Rain': 'g2',
        'clap': 'c2',
      });
      expect(() => emotes.byName.clear(), throwsUnsupportedError);

      for (final data in <Map<String, dynamic>>[
        {},
        {'global': null, 'channel': []},
      ]) {
        expect(ChannelEmotes.fromJson(data).byName, isEmpty);
      }
      expect(ChannelEmotes().byName, isEmpty);
    });

    test('a name goes to the channel first, then to 7TV, BTTV and FFZ', () {
      ThirdPartyEmote emote(String scope, String provider) => ThirdPartyEmote(
        id: '$scope-$provider',
        name: 'Clap',
        url: '',
        provider: provider,
      );
      // Strongest first; each step takes away the winner of the one before.
      final order = [
        for (final scope in ['channel', 'global'])
          for (final provider in ['7tv', 'bttv', 'ffz', 'unknown'])
            emote(scope, provider),
      ];
      List<ThirdPartyEmote> of(String scope, List<ThirdPartyEmote> emotes) => [
        for (final emote in emotes)
          if (emote.id.startsWith(scope)) emote,
      ];
      for (var from = 0; from < order.length; from++) {
        final left = order.sublist(from);
        for (final listed in [
          left,
          left.reversed.toList(),
          [...left]..shuffle(Random(from)),
        ]) {
          final emotes = ChannelEmotes(
            global: of('global', listed),
            channel: of('channel', listed),
          );
          expect(emotes.byName.keys, ['Clap']);
          expect(emotes.byName['Clap']!.id, left.first.id, reason: '$from');
        }
      }
    });

    test('playback sources decode capabilities, variants and recovery', () {
      final source = ResolvedPlaybackSource.fromJson({
        'sourceUri': 'https://video.example/master.m3u8',
        'mediaType': 'application/vnd.apple.mpegurl',
        'isLive': true,
        'supportsDvr': false,
        'sessionId': 's-1',
        'expiresAtMs': 1700000000000,
        'headers': {'referer': 'https://app.example/', 'bad': 1},
        'capabilities': {
          'isLive': true,
          'hasLiveEdge': true,
          'supportsAudioOnly': true,
          'latencyProfile': 'low',
        },
        'qualityVariants': [
          {
            'id': '1080p',
            'label': '1080p',
            'uri': 'https://video.example/1080.m3u8',
            'bandwidth': 6000000,
            'height': 1080,
            'isSource': true,
          },
        ],
        'recoveryMetadata': {
          'resolver': 'custom',
          'endpointId': 'a',
          'attempts': 2,
          'failoverFrom': ['x:server_error'],
          'retryable': true,
          'warnings': ['variants_unavailable'],
        },
      });
      expect(source.sourceUri, 'https://video.example/master.m3u8');
      expect(source.headers, {'referer': 'https://app.example/'});
      expect(source.capabilities.latencyProfile, 'low');
      expect(source.qualityVariants.single.isSource, isTrue);
      expect(source.recovery.failoverFrom, ['x:server_error']);
      expect(source.recovery.endpointId, 'a');
      expect(source.expiresAt!.isUtc, isTrue);
    });

    test('a media playlist carries the server clock when it is known', () {
      final HlsPlaylistInfo dated = HlsPlaylistInfo.fromJson({
        'kind': 'media',
        'serverTimeSecs': 1767225606.54,
      });
      expect(dated.serverTime, DateTime.utc(2026, 1, 1, 0, 0, 6, 540));
      expect(dated.serverTime!.isUtc, isTrue);
      for (final Object? absent in <Object?>[null, 0, -5, 'soon']) {
        expect(
          HlsPlaylistInfo.fromJson({
            'kind': 'media',
            'serverTimeSecs': absent,
          }).serverTime,
          isNull,
          reason: '$absent',
        );
      }
      // An older core does not send the field at all.
      expect(HlsPlaylistInfo.fromJson({'kind': 'media'}).serverTime, isNull);
    });

    test('exceptions keep the code, status and retry hint', () {
      final error = TwitchException.fromEnvelope({
        'error': 'rate_limited',
        'message': 'slow down',
        'status': 429,
        'retryAfterMs': 1500,
      });
      expect(error.code, 'rate_limited');
      expect(error.status, 429);
      expect(error.retryAfter, const Duration(milliseconds: 1500));
      expect(error.toString(), isNot(contains('slow down')));
      expect(TwitchException.fromEnvelope(const {}).code, 'bridge');
    });

    test('endpoint profiles and policies serialise with stable keys', () {
      final profile = ResolverEndpointProfile(
        id: 'a',
        url: 'https://edge.example',
        headers: const {'user-agent': 'fushi'},
        healthUrl: 'https://edge.example/health',
      ).toJson();
      expect(profile['connectTimeoutMs'], 6000);
      expect(profile['priority'], 100);
      expect(profile['headers'], {'user-agent': 'fushi'});
      expect(profile.containsKey('authorization'), isFalse);
      final policy = const ResolverPolicy(
        autoFailover: true,
        maxRetries: 0,
      ).toJson();
      expect(policy['autoFailover'], true);
      expect(policy['maxRetries'], 0);
      expect(policy['retryBaseMs'], 300);
      expect(policy['healthIntervalMs'], 0);
    });

    test('thumbnail templates fill the size placeholders', () {
      final stream = TwitchStream.fromJson({
        'thumbnailUrl': 'https://static.example/live-{width}x{height}.jpg',
      });
      expect(
        stream.thumbnail(320, 180),
        'https://static.example/live-320x180.jpg',
      );
    });

    test('device polls map every status', () {
      DeviceAuthStatus status(String text) =>
          DeviceAuthPoll.fromJson({'status': text}).status;
      expect(status('pending'), DeviceAuthStatus.pending);
      expect(status('slow_down'), DeviceAuthStatus.slowDown);
      expect(status('authorized'), DeviceAuthStatus.authorized);
      expect(status('denied'), DeviceAuthStatus.denied);
      expect(status('expired'), DeviceAuthStatus.expired);
      final poll = DeviceAuthPoll.fromJson({
        'status': 'slow_down',
        'intervalMs': 10000,
        'auth': {'authenticated': true, 'login': 'viewer', 'userId': '42'},
      });
      expect(poll.interval, const Duration(seconds: 10));
      expect(poll.auth!.login, 'viewer');
    });

    test(
      'a missing library fails closed and construction does no work',
      () async {
        final vault = _Vault();
        final client = TwitchClient(
          vault: vault,
          clientId: 'testclient',
          libraryPath: '/nonexistent/libfushi_twitch.so',
        );
        expect(vault.reads, 0);
        for (var i = 0; i < 2; i++) {
          expect((await _fails(client.initialize())).code, 'native');
        }
        expect(vault.reads, 0);
        expect((await _fails(client.currentUser())).code, 'not_ready');
        await client.dispose();
        expect((await _fails(client.currentUser())).code, 'closed');
      },
    );
  });

  group('native core', skip: _skip, () {
    test(
      'without a session every authenticated call fails before the network',
      () async {
        final twitch = await _Twitch.start();
        final vault = _Vault();
        final client = await _newClient(twitch, vault);
        expect(client.authenticated, isFalse);
        expect(vault.reads, 1);
        expect(vault.writes, isEmpty);
        expect((await _fails(client.currentUser())).code, 'unauthorized');
        expect(
          (await _fails(client.follow('100'))).code,
          'unsupported_by_helix_api',
        );
        expect(
          (await _fails(client.unfollow('100'))).code,
          'unsupported_by_helix_api',
        );
        expect(
          (await _fails(client.joinChat('bad/channel'))).code,
          'invalid_channel',
        );
        // An empty or blank channel is a malformed channel, not a missing one.
        for (final channel in ['', '   ']) {
          expect(
            (await _fails(client.joinChat(channel))).code,
            'invalid_channel',
            reason: '"$channel"',
          );
        }
        expect(
          (await _fails(client.channelProfile(login: ''))).code,
          'invalid_channel',
        );
        expect(
          (await _fails(client.channelProfile(login: 'bad/login'))).code,
          'invalid_channel',
        );
        expect(
          (await _fails(client.joinChat('somechannel'))).code,
          'unauthorized',
        );
        expect((await _fails(client.users())).code, 'invalid_request');
        expect(twitch.mock.seen, isEmpty);
      },
    );

    test(
      'device login persists one opaque record and never exposes tokens',
      () async {
        final twitch = await _Twitch.start();
        final vault = _Vault();
        final client = await _newClient(twitch, vault);

        final challenge = await client.startDeviceLogin();
        expect(challenge.userCode, 'ABCDEFGH');
        expect(
          challenge.verificationUri,
          startsWith('https://www.twitch.tv/activate'),
        );
        expect(challenge.expiresAt.isAfter(DateTime.now().toUtc()), isTrue);
        final start = twitch.mock.where('POST /oauth2/device').single.form;
        expect(start['client_id'], 'testclient');
        expect(start['scopes'], contains('user:read:chat'));
        expect(start['scopes'], contains('user:read:emotes'));

        expect(
          (await client.pollDeviceLogin()).status,
          DeviceAuthStatus.pending,
        );
        expect(client.authenticated, isFalse);
        expect(vault.value, isNull);

        final done = await client.pollDeviceLogin();
        expect(done.status, DeviceAuthStatus.authorized);
        expect(done.auth!.login, 'viewer');
        expect(client.authenticated, isTrue);
        expect(client.auth.userId, '42');

        final polls = twitch.mock
            .where('POST /oauth2/token')
            .map((s) => s.form)
            .toList();
        expect(polls, hasLength(2));
        expect(
          polls.first['grant_type'],
          'urn:ietf:params:oauth:grant-type:device_code',
        );
        expect(polls.first['device_code'], isNotEmpty);

        final record = _record(vault);
        expect(record['v'], 1);
        expect(record['clientId'], 'testclient');
        expect(record['accessToken'], startsWith('access-1-'));
        expect(record['refreshToken'], startsWith('refresh-1-'));
        expect(record['userId'], '42');
        expect(record['login'], 'viewer');

        // No request ever carries a client secret.
        for (final seen in twitch.mock.seen) {
          expect(seen.body, isNot(contains('client_secret')));
        }
        // The validate call authenticates with the OAuth scheme.
        expect(
          twitch.mock
              .where('GET /oauth2/validate')
              .first
              .headers['authorization'],
          startsWith('OAuth access-1-'),
        );
      },
    );

    test('a failing vault surfaces as a storage error', () async {
      final twitch = await _Twitch.start();
      final vault = _Vault()..failWrites = true;
      final client = await _newClient(twitch, vault);
      await client.startDeviceLogin();
      await client.pollDeviceLogin();
      expect((await _fails(client.pollDeviceLogin())).code, 'storage');
    });

    test(
      'helix calls carry the bearer token and client id and decode',
      () async {
        final twitch = await _Twitch.start();
        final vault = _Vault();
        final client = await _newClient(twitch, vault);
        await _signIn(client);
        final loading = <String>[];
        client
            .watch('current_user')
            .listen((e) => loading.add('${e.loading}:${e.error}'));

        final user = await client.currentUser();
        expect(user.login, 'viewer');
        expect(user.id, '42');
        await Future<void>.delayed(Duration.zero);
        expect(loading, ['true:null', 'false:null']);

        final request = twitch.mock.where('GET /helix/users').single;
        expect(
          request.headers['authorization'],
          startsWith('Bearer access-1-'),
        );
        expect(request.headers['client-id'], 'testclient');

        final page = await client.streams(userLogins: ['somechannel']);
        expect(page.cursor, 'next-page');
        final stream = page.items.single;
        expect(stream.userLogin, 'somechannel');
        expect(stream.viewerCount, 1234);
        expect(stream.thumbnail(320, 180), endsWith('-320x180.jpg'));
        final query = twitch.mock.where('GET /helix/streams').single.uri;
        expect(query.queryParameters['user_login'], 'somechannel');

        final sent = await client.sendChatMessage(
          broadcasterId: '100',
          message: 'hello',
        );
        expect(sent.isSent, isTrue);
        expect(sent.messageId, 'sent-1');
        final body = twitch.mock.where('POST /helix/chat/messages').single.json;
        expect(body['sender_id'], '42');
        expect(body['broadcaster_id'], '100');
        expect(body['message'], 'hello');
      },
    );

    test('the cursor of a page asks Helix for the page after it', () async {
      final twitch = await _Twitch.start();
      final client = await _newClient(twitch, _Vault());
      await _signIn(client);
      const routes = [
        'GET /helix/streams/followed',
        'GET /helix/streams',
        'GET /helix/games/top',
        'GET /helix/search/channels',
        'GET /helix/search/categories',
        'GET /helix/videos',
        'GET /helix/clips',
        'GET /helix/schedule',
        'GET /helix/channels/followed',
      ];
      for (final route in routes) {
        twitch.mock.routes[route] = (seen, response) => _reply(response, 200, {
          'data': route.endsWith('/schedule')
              ? {'segments': <Object>[]}
              : <Object>[],
          'pagination': {'cursor': 'eyJiIjpudWxsfQ=='},
        });
      }
      final calls = <Future<TwitchPage<Object>> Function(String? cursor)>[
        (cursor) => client.followedStreams(cursor: cursor),
        (cursor) => client.streams(cursor: cursor),
        (cursor) => client.topCategories(cursor: cursor),
        (cursor) => client.searchChannels('ab', cursor: cursor),
        (cursor) => client.searchCategories('ab', cursor: cursor),
        (cursor) => client.videos(userId: '100', cursor: cursor),
        (cursor) => client.clips(broadcasterId: '100', cursor: cursor),
        (cursor) => client.schedule('100', cursor: cursor),
        (cursor) => client.followedChannels(cursor: cursor),
      ];

      for (final (index, call) in calls.indexed) {
        final first = await call(null);
        expect(first.cursor, 'eyJiIjpudWxsfQ==', reason: routes[index]);
        await call(first.cursor);
        expect(
          twitch.mock
              .where(routes[index])
              .map((seen) => seen.uri.queryParameters['after']),
          [null, 'eyJiIjpudWxsfQ=='],
          reason: routes[index],
        );
      }
    });

    test(
      'the followed carousel pairs live and offline channels in one call',
      () async {
        final twitch = await _Twitch.start();
        twitch.followedIds = ['100', '200', 'not an id'];
        twitch.liveFollowed.add('100');
        final client = await _newClient(twitch, _Vault());
        await _signIn(client);

        final items = await client.followedCarousel(first: 5);

        expect(items.map((i) => i.user.login), ['somechannel', 'otherchan']);
        final live = items[0];
        expect(live.isLive, isTrue);
        expect(live.stream?.viewerCount, 1234);
        expect(live.channel.title, 'Hello');
        expect(live.lastBroadcastAt, isNull);
        final offline = items[1];
        expect(offline.isLive, isFalse);
        expect(offline.stream, isNull);
        expect(
          offline.lastBroadcastAt,
          DateTime.utc(2024, 1, 2, 5, 14, 10),
          reason: 'the end of the archive: its start plus 2h10m5s',
        );
        // Bounded: one request per kind, and one dating lookup per offline channel.
        for (final route in [
          'GET /helix/channels/followed',
          'GET /helix/streams/followed',
          'GET /helix/channels',
          'GET /helix/videos',
        ]) {
          expect(twitch.mock.count(route), 1, reason: route);
        }
        final profiles = twitch.mock
            .where('GET /helix/users')
            .where((seen) => seen.uri.queryParametersAll.containsKey('id'))
            .single;
        expect(profiles.uri.queryParametersAll['id'], ['100', '200']);
      },
    );

    test(
      'a failed followed request is thrown, never shown as an offline channel',
      () async {
        final twitch = await _Twitch.start();
        twitch.followedIds = ['100', '200'];
        twitch.followedStreamsStatus = 403;
        final client = await _newClient(twitch, _Vault());
        await _signIn(client);

        final error = await _fails(client.followedCarousel());

        expect(error.code, 'forbidden');
        expect(error.status, 403);
        expect(twitch.mock.count('GET /helix/videos'), 0);
      },
    );

    test(
      'followed channels come with their profiles in two requests',
      () async {
        final twitch = await _Twitch.start();
        twitch.followedIds = ['100', '200', '300', 'not an id'];
        final client = await _newClient(twitch, _Vault());
        await _signIn(client);

        final page = await client.followedChannels(first: 40);

        expect(page.cursor, isNull);
        expect(page.items.map((c) => c.broadcasterId), ['100', '200', '300']);
        final channel = page.items.first;
        expect(channel.broadcasterLogin, 'somechannel');
        expect(channel.broadcasterName, 'SomeChannel');
        expect(channel.followedAt, DateTime.utc(2024, 5));
        expect(channel.profile?.id, '100');
        expect(channel.profile?.profileImageUrl, isNotEmpty);
        expect(page.items.last.profile, isNull, reason: 'no such account');
        final follows = twitch.mock
            .where('GET /helix/channels/followed')
            .single;
        expect(follows.uri.queryParameters, {'user_id': '42', 'first': '40'});
        final profiles = twitch.mock
            .where('GET /helix/users')
            .where((seen) => seen.uri.queryParametersAll.containsKey('id'))
            .single;
        expect(profiles.uri.queryParametersAll['id'], ['100', '200', '300']);
        expect(twitch.mock.count('GET /helix/videos'), 0);
      },
    );

    test('a refused followed list is thrown as it is', () async {
      final twitch = await _Twitch.start();
      twitch.mock.routes['GET /helix/channels/followed'] = (seen, response) =>
          _reply(response, 403, {'status': 403, 'message': 'refused'});
      final client = await _newClient(twitch, _Vault());
      await _signIn(client);

      final error = await _fails(client.followedChannels());

      expect(error.code, 'forbidden');
      expect(error.status, 403);
    });

    test(
      'recent archives ask once per channel and outlive one failure',
      () async {
        final twitch = await _Twitch.start();
        twitch.mock.routes['GET /helix/videos'] = (seen, response) {
          final userId = seen.uri.queryParameters['user_id'];
          if (userId == '200') {
            return _reply(response, 403, {'status': 403, 'message': 'refused'});
          }
          return _reply(response, 200, {
            'data': [
              _archive('9$userId', userId!, '2026-01-0${userId[0]}T00:00:00Z'),
            ],
            'pagination': {'cursor': 'more'},
          });
        };
        final client = await _newClient(twitch, _Vault());
        await _signIn(client);

        final archives = await client.recentArchives([
          '100',
          '200',
          '300',
          '100',
        ], perChannel: 2);

        expect(archives.map((vod) => vod.id), ['9300', '9100']);
        final asked = twitch.mock.where('GET /helix/videos');
        expect(
          asked.map((seen) => seen.uri.queryParameters['user_id']).toSet(),
          {'100', '200', '300'},
        );
        expect(asked, hasLength(3));
        for (final seen in asked) {
          expect(seen.uri.queryParameters['type'], 'archive');
          expect(seen.uri.queryParameters['first'], '2');
        }
        expect(
          (await _fails(client.recentArchives(['200']))).code,
          'forbidden',
        );
        expect(
          (await _fails(client.recentArchives([]))).code,
          'invalid_request',
        );
      },
    );

    test(
      'a deleted video does not hide the others asked for with it',
      () async {
        final twitch = await _Twitch.start();
        twitch.mock.routes['GET /helix/videos'] = (seen, response) {
          final ids = seen.uri.queryParametersAll['id']!;
          // The whole batch is refused when one of its videos is gone.
          if (ids.contains('2')) {
            return _reply(response, 404, {
              'status': 404,
              'message': 'not found',
            });
          }
          return _reply(response, 200, {
            'data': [
              for (final id in ids) _archive(id, '100', '2026-01-01T00:00:00Z'),
            ],
            'pagination': {},
          });
        };
        final client = await _newClient(twitch, _Vault());
        await _signIn(client);

        final whole = await client.videos(ids: ['1', '3']);
        expect(whole.items.map((vod) => vod.id), ['1', '3']);
        final batch = twitch.mock.where('GET /helix/videos').single;
        expect(batch.uri.queryParametersAll, {
          'id': ['1', '3'],
        }, reason: 'page size and filters only go with a user or a game');

        final partial = await client.videos(ids: ['1', '2', '3']);
        expect(partial.items.map((vod) => vod.id), ['1', '3']);
        expect(partial.cursor, isNull);
        final none = await client.videos(ids: ['2', '2']);
        expect(none.items, isEmpty);
        expect((await _fails(client.videos(ids: ['2']))).code, 'not_found');
      },
    );

    test(
      'channelPage returns coarse-grained channel data and degrades 404 schedule cleanly',
      () async {
        final twitch = await _Twitch.start();
        final client = await _newClient(twitch, _Vault());
        await _signIn(client);

        final data = await client.channelPage(login: 'somechannel');
        expect(data.user.login, 'somechannel');
        expect(data.channel.broadcasterId, '100');
        expect(data.isLive, isTrue);
        expect(data.stream?.viewerCount, 1234);
        expect(data.followerCount, 2500000);
        expect(data.following?.following, isTrue);
        expect(data.followScopeMissing, isFalse);
        expect(data.recentVideos.single.id, 'v1');
        expect(data.featuredClips.single.isFeatured, isTrue);
        expect(data.categories.single.name, 'Just Chatting');
        expect(data.schedule, isEmpty);

        final emptySchedule = await client.schedule('100');
        expect(emptySchedule.items, isEmpty);
      },
    );

    test('an error message never contains a token-like value', () async {
      final twitch = await _Twitch.start();
      final client = await _newClient(twitch, _Vault());
      await _signIn(client);
      twitch.badRequestMessage = 'bad token access-1-${_Twitch.tail}';
      final error = await _fails(client.currentUser());
      expect(error.status, 400);
      expect(error.message ?? '', isNot(contains(_Twitch.tail)));
      expect(error.toString(), isNot(contains(_Twitch.tail)));
    });

    test('a 401 refreshes once and the rotated token is persisted', () async {
      final twitch = await _Twitch.start();
      final vault = _Vault();
      final client = await _newClient(twitch, vault);
      await _signIn(client);
      twitch.validAccess.clear();

      expect((await client.currentUser()).login, 'viewer');
      expect(twitch.refreshes, 1);
      final refresh = twitch.mock
          .where('POST /oauth2/token')
          .map((s) => s.form)
          .firstWhere((f) => f['grant_type'] == 'refresh_token');
      expect(refresh['refresh_token'], startsWith('refresh-1-'));
      expect(refresh['client_id'], 'testclient');
      expect(refresh.containsKey('client_secret'), isFalse);

      final record = _record(vault);
      expect(record['accessToken'], startsWith('access-2-'));
      expect(record['refreshToken'], startsWith('refresh-2-'));
    });

    test(
      'rotated credentials are persisted even when the call fails',
      () async {
        final twitch = await _Twitch.start();
        final vault = _Vault();
        final client = await _newClient(twitch, vault);
        await _signIn(client);
        twitch.validAccess.clear();
        twitch.rejectAllHelix = true;

        final error = await _fails(client.currentUser());
        expect(error.code, 'unauthorized');
        expect(twitch.refreshes, 1);
        expect(_record(vault)['accessToken'], startsWith('access-2-'));
        expect(error.message ?? '', isNot(contains(_Twitch.tail)));
      },
    );

    test(
      'a refresh the server refuses clears the session and the vault',
      () async {
        final twitch = await _Twitch.start();
        final vault = _Vault();
        final client = await _newClient(twitch, vault);
        await _signIn(client);
        twitch.validAccess.clear();
        twitch.refreshFails = true;

        expect((await _fails(client.currentUser())).code, 'unauthorized');
        expect(client.authenticated, isFalse);
        expect(vault.value, isNull);
        expect((await _fails(client.currentUser())).code, 'unauthorized');
      },
    );

    test(
      'PKCE keeps the verifier in the core and consumes the flow once',
      () async {
        final twitch = await _Twitch.start();
        final vault = _Vault();
        final client = await _newClient(twitch, vault);
        const redirect = 'http://localhost:3000/callback';

        final challenge = await client.beginPkceLogin(redirectUri: redirect);
        final url = Uri.parse(challenge.authorizeUrl);
        expect(url.path, '/oauth2/authorize');
        expect(url.queryParameters['client_id'], 'testclient');
        expect(url.queryParameters['response_type'], 'code');
        expect(url.queryParameters['code_challenge_method'], 'S256');
        expect(url.queryParameters['code_challenge'], hasLength(43));
        expect(url.queryParameters['state'], challenge.state);
        expect(url.queryParameters['redirect_uri'], redirect);
        expect(url.queryParameters['scope'], contains('user:read:chat'));
        expect(url.queryParameters['scope'], contains('user:read:emotes'));
        expect(url.queryParameters.containsKey('client_secret'), isFalse);

        // A wrong state fails and burns the attempt.
        expect(
          (await _fails(
            client.completePkceLogin(code: 'c', state: 'wrong'),
          )).code,
          'state_mismatch',
        );
        expect(
          (await _fails(
            client.completePkceLogin(code: 'c', state: challenge.state),
          )).code,
          'no_pending_flow',
        );
        expect(twitch.mock.count('POST /oauth2/token'), 0);

        final second = await client.beginPkceLogin(redirectUri: redirect);
        final auth = await client.completePkceLogin(
          code: 'auth-code-1',
          state: second.state,
        );
        expect(auth.authenticated, isTrue);
        expect(auth.login, 'viewer');

        final form = twitch.mock.where('POST /oauth2/token').single.form;
        expect(form['grant_type'], 'authorization_code');
        expect(form['code'], 'auth-code-1');
        expect(form['redirect_uri'], redirect);
        expect(form['client_id'], 'testclient');
        expect(form.containsKey('client_secret'), isFalse);
        final verifier = form['code_verifier']!;
        expect(verifier.length, greaterThanOrEqualTo(43));
        expect(second.authorizeUrl, isNot(contains(verifier)));
        expect(vault.value, isNot(contains(verifier)));
      },
    );

    test('logout revokes the token and wipes the vault', () async {
      final twitch = await _Twitch.start();
      final vault = _Vault();
      final client = await _newClient(twitch, vault);
      await _signIn(client);
      expect(vault.value, isNotNull);

      await client.logout();
      expect(client.authenticated, isFalse);
      expect(vault.value, isNull);
      expect(vault.writes.last, isNull);
      final revoke = twitch.mock.where('POST /oauth2/revoke').single.form;
      expect(revoke['token'], startsWith('access-1-'));
      expect(revoke['client_id'], 'testclient');
      expect((await _fails(client.currentUser())).code, 'unauthorized');
    });

    test(
      'a second client restores the session and refreshes a rejected token',
      () async {
        final twitch = await _Twitch.start();
        final vault = _Vault();
        final first = await _newClient(twitch, vault);
        await _signIn(first);
        await first.dispose();
        expect(vault.value, isNotNull);

        final second = await _newClient(twitch, vault);
        expect(second.authenticated, isTrue);
        expect(second.auth.login, 'viewer');
        expect(second.auth.validated, isTrue);
        expect((await second.currentUser()).id, '42');
        await second.dispose();

        twitch.validAccess.clear();
        final third = await _newClient(twitch, vault);
        expect(third.auth.validated, isTrue);
        expect(twitch.refreshes, 1);
        expect(_record(vault)['accessToken'], startsWith('access-2-'));
      },
    );

    test('a record from another client id is discarded', () async {
      final twitch = await _Twitch.start();
      final vault = _Vault(
        jsonEncode({
          'v': 1,
          'clientId': 'someone-else',
          'accessToken': 'access-9-${_Twitch.tail}',
          'refreshToken': 'refresh-9-${_Twitch.tail}',
          'expiresAtMs': DateTime.now().millisecondsSinceEpoch + 3600000,
          'userId': '1',
          'login': 'x',
          'scopes': <String>[],
        }),
      );
      final client = await _newClient(twitch, vault);
      expect(client.authenticated, isFalse);
      expect(vault.value, isNull);
      expect(twitch.mock.where('GET /oauth2/validate'), isEmpty);
    });

    test(
      'cancel interrupts a running read and the client stays usable',
      () async {
        final twitch = await _Twitch.start();
        final client = await _newClient(twitch, _Vault());
        await _signIn(client);
        final gate = Completer<void>();
        addTearDown(() {
          if (!gate.isCompleted) gate.complete();
        });
        twitch.usersGate = gate;

        final pending = _fails(client.currentUser());
        await _until(
          () => twitch.mock.count('GET /helix/users') == 1,
          reason: 'request reaches the server',
        );
        final watch = Stopwatch()..start();
        client.cancel();
        expect((await pending).code, 'cancelled');
        expect(watch.elapsed, lessThan(const Duration(seconds: 5)));

        twitch.usersGate = null;
        gate.complete();
        expect((await client.currentUser()).login, 'viewer');
      },
    );

    test(
      'an optional playlist does not hold up the commands behind it',
      () async {
        final twitch = await _Twitch.start();
        final client = await _newClient(twitch, _Vault());
        final gate = Completer<void>();
        addTearDown(() {
          if (!gate.isCompleted) gate.complete();
        });
        twitch.mock.routes['GET /hls/hanging.m3u8'] = (seen, response) async {
          await gate.future;
          await _playlist(_media)(seen, response);
        };

        final watch = Stopwatch()..start();
        final hanging = _fails(
          client.fetchPlaylist(
            '${twitch.base}/hls/hanging.m3u8',
            timeout: const Duration(milliseconds: 600),
          ),
        );
        final next = client.parsePlaylist(_media);
        expect((await hanging).code, 'timeout');
        expect((await next).kind, 'media');
        expect(watch.elapsed, lessThan(const Duration(seconds: 8)));
        expect(twitch.mock.count('GET /hls/hanging.m3u8'), 1);
      },
    );

    test('playlists parse and fetch through the request filter', () async {
      final twitch = await _Twitch.start();
      final client = await _newClient(twitch, _Vault());
      await _signIn(client);
      twitch.mock.routes['GET /hls/master.m3u8'] = _playlist(_master);
      twitch.mock.routes['GET /hls/bad.m3u8'] = _playlist('not a playlist');
      twitch.mock.routes['GET /blocked/master.m3u8'] = _playlist(_master);

      final master = await client.parsePlaylist(_master);
      expect(master.isMaster, isTrue);
      expect(master.variants.map((v) => v.height), containsAll([1080, 720]));
      final media = await client.parsePlaylist(_media);
      expect(media.kind, 'media');
      expect(media.segments, hasLength(2));
      expect(media.ended, isTrue);
      expect(media.mediaSequence, 100);
      expect(media.totalDuration, const Duration(milliseconds: 10500));
      expect(
        (await _fails(client.parsePlaylist('nope'))).code,
        'playlist_invalid',
      );

      final fetched = await client.fetchPlaylist(
        '${twitch.base}/hls/master.m3u8',
      );
      expect(fetched.variants, hasLength(2));
      expect(
        (await _fails(
          client.fetchPlaylist('${twitch.base}/hls/bad.m3u8'),
        )).code,
        'playlist_invalid',
      );
      expect(
        (await _fails(
          client.fetchPlaylist('${twitch.base}/hls/missing.m3u8'),
        )).code,
        'not_found',
      );
      for (final seen in twitch.mock.where('GET /hls/master.m3u8')) {
        expect(seen.headers.containsKey('authorization'), isFalse);
        expect(seen.headers.containsKey('client-id'), isFalse);
      }

      expect(
        (await client.checkFilter('https://ads.example.net/a.m3u8')).reason,
        'disabled',
      );
      final stats = await client.configureFilter(
        const RequestFilterConfig(
          enabled: true,
          builtin: false,
          block: ['ads.example.net', 'url:/blocked'],
          allow: ['ok.ads.example.net'],
        ),
      );
      expect(stats.enabled, isTrue);
      expect(stats.builtin, isFalse);
      expect(stats.domainRules, 1);
      expect(stats.urlRules, 1);
      expect(stats.builtinRules, 0);

      final blocked = await client.checkFilter(
        'https://ads.example.net/a.m3u8',
      );
      expect(blocked.allowed, isFalse);
      expect(blocked.reason, 'blocked_domain');
      final allowed = await client.checkFilter(
        'https://ok.ads.example.net/a.m3u8',
      );
      expect(allowed.allowed, isTrue);
      expect(allowed.reason, 'allowlist');
      final other = await client.checkFilter('https://video.example/a.m3u8');
      expect(other.allowed, isTrue);
      expect(other.reason, 'no_match');
      final counted = await client.filterStats();
      expect(counted.blockedCount, 1);
      expect(counted.allowedCount, 2);

      expect(
        (await _fails(
          client.fetchPlaylist('${twitch.base}/blocked/master.m3u8'),
        )).code,
        'blocked_by_filter',
      );
      expect(twitch.mock.count('GET /blocked/master.m3u8'), 0);
    });

    test('channel emotes are read once, signed in but unsigned', () async {
      final twitch = await _Twitch.start();
      final client = await _newClient(
        twitch,
        _Vault(),
        options: {
          '7tvBaseUrl': '${twitch.base}/7tv',
          'bttvBaseUrl': '${twitch.base}/bttv',
          'ffzBaseUrl': '${twitch.base}/ffz',
        },
      );
      await _signIn(client);
      Map<String, Object?> emote(String id, String name, String host) => {
        'id': id,
        'name': name,
        'flags': 0,
        'data': {
          'flags': 256,
          'animated': false,
          'host': {
            'url': host,
            'files': [
              {'name': '2x.webp', 'format': 'WEBP', 'width': 64, 'height': 64},
            ],
          },
        },
      };
      twitch.mock.routes['GET /7tv/users/twitch/100'] = (seen, response) =>
          _reply(response, 200, {
            'emote_set': {
              'emotes': [
                emote('c1', 'Hat', '//cdn.7tv.app/emote/c1'),
                emote('c2', 'Elsewhere', '//cdn.example/emote/c2'),
              ],
            },
          });
      Map<String, Object?> bttv(String id, String code) => {
        'id': id,
        'code': code,
        'imageType': 'gif',
        'animated': true,
      };
      twitch.mock.routes['GET /bttv/cached/users/twitch/100'] =
          (seen, response) => _reply(response, 200, {
            'channelEmotes': [bttv('b1', 'Hat')],
            'sharedEmotes': [bttv('b2', 'catJAM')],
          });
      twitch.mock.routes['GET /ffz/room/id/100'] = (seen, response) =>
          _reply(response, 200, {
            'room': {'set': 7},
            'sets': {
              '7': {
                'emoticons': [
                  for (final (id, name) in [(1, 'catJAM'), (2, 'LUL')])
                    {
                      'id': id,
                      'name': name,
                      'urls': {'2': 'https://cdn.frankerfacez.com/emote/$id/2'},
                    },
                ],
              },
            },
          });

      // The global sets are not served: those stay empty and nothing fails.
      for (var i = 0; i < 2; i++) {
        final emotes = await client.channelEmotes('100');
        expect(emotes.global, isEmpty);
        expect(
          emotes.byName.map((name, emote) => MapEntry(name, emote.provider)),
          {'Hat': '7tv', 'catJAM': 'bttv', 'LUL': 'ffz'},
        );
        final hat = emotes.byName['Hat']!;
        expect(hat.url, 'https://cdn.7tv.app/emote/c1/2x.webp');
        expect(hat.zeroWidth, isTrue);
      }
      expect((await client.channelEmotes('200')).byName, isEmpty);
      final asked = [
        for (final seen in twitch.mock.seen)
          if (RegExp('^/(7tv|bttv|ffz)/').hasMatch(seen.uri.path)) seen,
      ];
      expect(
        asked.map((seen) => seen.uri.path),
        unorderedEquals([
          '/7tv/emote-sets/global',
          '/bttv/cached/emotes/global',
          '/ffz/set/global',
          for (final id in ['100', '200']) ...[
            '/7tv/users/twitch/$id',
            '/bttv/cached/users/twitch/$id',
            '/ffz/room/id/$id',
          ],
        ]),
      );
      for (final seen in asked) {
        for (final name in ['authorization', 'client-id', 'cookie']) {
          expect(seen.headers.containsKey(name), isFalse, reason: name);
        }
        expect(seen.uri.query, isEmpty);
      }
      expect(
        (await _fails(client.channelEmotes('somechannel'))).code,
        'invalid_request',
      );
    });

    test('Twitch emotes follow what the sign-in may read', () async {
      Map<String, Object?> row(String id, String name, {String? owner}) => {
        'id': id,
        'name': name,
        'format': ['static', 'animated'],
        'scale': ['1.0', '2.0', '3.0'],
        'theme_mode': ['light', 'dark'],
        if (owner != null) ...{
          'emote_type': 'subscriptions',
          'owner_id': owner,
        },
      };
      for (final reads in [false, true]) {
        final twitch = await _Twitch.start();
        if (reads) twitch.scopes = TwitchClient.defaultScopes;
        void serve(
          String path,
          List<Object?> rows,
        ) => twitch.mock.routes['GET /helix/chat/emotes$path'] =
            (seen, response) => _reply(response, 200, {
              'data': rows,
              'template':
                  'https://static-cdn.jtvnw.net/emoticons/v2/{{id}}/{{format}}/{{theme_mode}}/{{scale}}',
            });
        serve('/global', [row('25', 'Kappa')]);
        serve('', [row('c1', 'chanHi'), row('c2', 'chanBye')]);
        serve('/user', [
          row('25', 'Kappa'),
          row('o1', 'otherHi', owner: '200'),
          row('c1', 'chanHi', owner: '100'),
        ]);
        final client = await _newClient(twitch, _Vault());
        await _signIn(client);

        final emotes = await client.twitchChatEmotes('100');
        List<String> names(List<TwitchEmote> list) => [
          for (final emote in list) emote.name,
        ];
        expect(emotes.hasUserScope, reads);
        expect(emotes.userComplete, reads);
        expect(emotes.partial, isFalse);
        expect(names(emotes.global), ['Kappa']);
        expect(names(emotes.user), reads ? ['chanHi', 'otherHi'] : isEmpty);
        expect(
          names(emotes.channel),
          reads ? ['chanBye'] : ['chanHi', 'chanBye'],
        );
        final kappa = emotes.global.single;
        expect(
          kappa.url,
          'https://static-cdn.jtvnw.net/emoticons/v2/25/animated/dark/2.0',
        );
        expect(kappa.animated, isTrue);
        expect((kappa.emoteType, kappa.ownerId), ('globals', null));
        if (reads) {
          final other = emotes.user.last;
          expect((other.emoteType, other.ownerId), ('subscriptions', '200'));
        }
        final user = twitch.mock.where('GET /helix/chat/emotes/user').toList();
        expect(user, hasLength(reads ? 1 : 0));
        for (final seen in user) {
          expect(seen.uri.queryParameters, {
            'user_id': '42',
            'broadcaster_id': '100',
          });
        }
        expect(client.authenticated, isTrue);
        expect(
          (await _fails(client.twitchChatEmotes('../x'))).code,
          'invalid_request',
        );

        // Twitch refusing the account's own list costs only that list.
        twitch.mock.routes['GET /helix/chat/emotes/user'] = (seen, response) =>
            _reply(response, 403, {'status': 403, 'message': 'refused'});
        final fewer = await client.twitchChatEmotes('100');
        expect(fewer.partial, reads);
        expect(fewer.user, isEmpty);
        expect(names(fewer.channel), ['chanHi', 'chanBye']);
        expect(client.authenticated, isTrue);
        expect(twitch.mock.count('GET /helix/chat/emotes/global'), 1);
      }
    });

    test('fixtures resolve without any network request', () async {
      final twitch = await _Twitch.start();
      final client = await _newClient(twitch, _Vault());
      final summary = await client.configureResolvers(
        fixtures: [
          ResolverFixture(
            key: 'fixturechan',
            sourceUri: '${twitch.base}/fx/master.m3u8',
            playlist: _master,
          ),
        ],
      );
      expect(summary.fixtures, 1);
      final source = await client.resolve(
        channel: 'fixturechan',
        resolver: 'fixture',
      );
      expect(source.recovery.resolver, 'fixture');
      expect(source.qualityVariants, isNotEmpty);
      expect(source.isLive, isTrue);
      expect(twitch.mock.seen, isEmpty);
    });

    test('a bare endpoint base expands and sends no credentials', () async {
      final twitch = await _Twitch.start();
      final client = await _newClient(twitch, _Vault());
      await _signIn(client);
      twitch.mock.routes['GET /live/somechannel'] = _playlist(_master);
      final summary = await client.configureResolvers(
        endpoints: [ResolverEndpointProfile(id: 'a', url: twitch.base)],
      );
      expect(summary.endpoints, 1);

      final source = await client.resolve(
        channel: 'somechannel',
        resolver: 'custom',
      );
      expect(source.recovery.resolver, 'custom');
      expect(source.recovery.endpointId, 'a');
      expect(source.sourceUri, contains('/live/somechannel'));
      expect(source.qualityVariants, isNotEmpty);

      final request = twitch.mock.where('GET /live/somechannel').single;
      expect(request.uri.queryParameters, {
        'allow_source': 'true',
        'allow_audio_only': 'true',
        'fast_bread': 'true',
      });
      expect(request.headers['accept'], _acceptHeader);
      for (final name in [
        'authorization',
        'proxy-authorization',
        'cookie',
        'client-id',
        'x-device-id',
      ]) {
        expect(request.headers.containsKey(name), isFalse, reason: name);
      }
      final sent = request.headers.values.join(' ');
      expect(sent, isNot(contains('access-')));
      expect(sent, isNot(contains(_Twitch.tail)));
    });

    test('a base path is kept and a trailing slash is dropped', () async {
      final twitch = await _Twitch.start();
      final client = await _newClient(twitch, _Vault());
      twitch.mock.routes['GET /proxy/live/somechannel'] = _playlist(_master);
      await client.configureResolvers(
        endpoints: [
          ResolverEndpointProfile(id: 'a', url: '${twitch.base}/proxy/'),
        ],
      );
      final source = await client.resolve(
        channel: 'somechannel',
        resolver: 'custom',
      );
      expect(source.sourceUri, contains('/proxy/live/somechannel'));
      expect(twitch.mock.count('GET /proxy/live/somechannel'), 1);
    });

    test('both channel placeholders are replaced', () async {
      final twitch = await _Twitch.start();
      final client = await _newClient(twitch, _Vault());
      twitch.mock.routes['GET /dollar/somechannel/index.m3u8'] = _playlist(
        _master,
      );
      twitch.mock.routes['GET /brace/somechannel.m3u8'] = _playlist(_master);

      await client.configureResolvers(
        endpoints: [
          ResolverEndpointProfile(
            id: 'dollar',
            url: '${twitch.base}/dollar/\$channelName/index.m3u8',
          ),
        ],
      );
      final first = await client.resolve(
        channel: 'somechannel',
        resolver: 'custom',
      );
      expect(first.sourceUri, endsWith('/dollar/somechannel/index.m3u8'));

      await client.configureResolvers(
        endpoints: [
          ResolverEndpointProfile(
            id: 'brace',
            url: '${twitch.base}/brace/{channelName}.m3u8',
          ),
        ],
      );
      final second = await client.resolve(
        channel: 'somechannel',
        resolver: 'custom',
      );
      expect(second.sourceUri, endsWith('/brace/somechannel.m3u8'));
      // An explicit template is not given the bare-base query.
      expect(
        twitch.mock.where('GET /brace/somechannel.m3u8').single.uri.hasQuery,
        isFalse,
      );
    });

    test('an invalid channel is rejected before any request is sent', () async {
      final twitch = await _Twitch.start();
      final client = await _newClient(twitch, _Vault());
      await client.configureResolvers(
        endpoints: [ResolverEndpointProfile(id: 'a', url: twitch.base)],
      );
      for (final channel in [
        '',
        '   ',
        'bad/channel',
        'bad channel',
        'bad?channel',
        '../etc',
        'café',
        List.filled(65, 'a').join(),
      ]) {
        expect(
          (await _fails(
            client.resolve(channel: channel, resolver: 'custom'),
          )).code,
          'invalid_channel',
          reason: channel,
        );
      }
      expect(twitch.mock.seen, isEmpty);
    });

    test('unsafe endpoint profiles are rejected when configured', () async {
      final twitch = await _Twitch.start();
      final client = await _newClient(twitch, _Vault());
      Future<String> reject(ResolverEndpointProfile profile) async =>
          (await _fails(client.configureResolvers(endpoints: [profile]))).code;

      expect(
        await reject(
          ResolverEndpointProfile(id: 'a', url: 'http://edge.example.org/'),
        ),
        'insecure_url',
      );
      for (final header in ['authorization', 'cookie', 'accept', 'client-id']) {
        expect(
          await reject(
            ResolverEndpointProfile(
              id: 'a',
              url: twitch.base,
              headers: {header: 'x'},
            ),
          ),
          'invalid_profile',
          reason: header,
        );
      }
      expect(
        await reject(
          ResolverEndpointProfile(id: 'a', url: '${twitch.base}/x?token=1'),
        ),
        'invalid_profile',
      );
      expect(
        await reject(
          ResolverEndpointProfile(
            id: 'a',
            url: 'https://\$channelName.example.org/live',
          ),
        ),
        'invalid_profile',
      );
      expect(twitch.mock.seen, isEmpty);
    });

    test('profile headers are limited to the allowlist and are sent', () async {
      final twitch = await _Twitch.start();
      final client = await _newClient(twitch, _Vault());
      twitch.mock.routes['GET /live/somechannel'] = _playlist(_master);
      await client.configureResolvers(
        endpoints: [
          ResolverEndpointProfile(
            id: 'a',
            url: twitch.base,
            headers: const {
              'user-agent': 'fushi-test',
              'referer': 'https://app.example/',
            },
          ),
        ],
      );
      await client.resolve(channel: 'somechannel', resolver: 'custom');
      final request = twitch.mock.where('GET /live/somechannel').single;
      expect(request.headers['user-agent'], 'fushi-test');
      expect(request.headers['referer'], 'https://app.example/');
      expect(request.headers['accept'], _acceptHeader);
    });

    test('failover moves to the next endpoint and records why', () async {
      final twitch = await _Twitch.start();
      final client = await _newClient(twitch, _Vault());
      twitch.mock.routes['GET /a/live/somechannel'] = (s, r) =>
          _reply(r, 500, {'status': 500, 'message': 'boom'});
      twitch.mock.routes['GET /b/live/somechannel'] = _playlist(_master);
      final endpoints = [
        ResolverEndpointProfile(id: 'a', url: '${twitch.base}/a', priority: 1),
        ResolverEndpointProfile(id: 'b', url: '${twitch.base}/b', priority: 2),
      ];

      // Without failover only the preferred endpoint is tried.
      await client.configureResolvers(
        endpoints: endpoints,
        policy: const ResolverPolicy(maxRetries: 0),
      );
      final refused = await _fails(
        client.resolve(channel: 'somechannel', resolver: 'custom'),
      );
      expect(refused.code, 'endpoint_failed');
      // The wire shape is `endpointId:code[:httpStatus]`.
      expect(refused.message, 'a:server_error:500');
      expect(refused.status, 500);
      expect(twitch.mock.count('GET /b/live/somechannel'), 0);

      await client.configureResolvers(
        endpoints: endpoints,
        policy: const ResolverPolicy(autoFailover: true, maxRetries: 0),
      );
      final source = await client.resolve(
        channel: 'somechannel',
        resolver: 'custom',
      );
      expect(source.recovery.endpointId, 'b');
      expect(source.recovery.failoverFrom, ['a:server_error:500']);
      expect(source.recovery.attempts, 2);
      expect(source.sourceUri, contains('/b/live/somechannel'));

      final report = await client.checkEndpoints();
      final a = report.endpoints.firstWhere((e) => e.id == 'a');
      final b = report.endpoints.firstWhere((e) => e.id == 'b');
      expect(a.lastError, 'server_error');
      expect(a.failures, greaterThanOrEqualTo(1));
      expect(b.state, 'closed');
      expect(b.successes, 1);
    });

    test('a manual selection is tried first', () async {
      final twitch = await _Twitch.start();
      final client = await _newClient(twitch, _Vault());
      twitch.mock.routes['GET /a/live/somechannel'] = _playlist(_master);
      twitch.mock.routes['GET /b/live/somechannel'] = _playlist(_master);
      await client.configureResolvers(
        endpoints: [
          ResolverEndpointProfile(
            id: 'a',
            url: '${twitch.base}/a',
            priority: 1,
          ),
          ResolverEndpointProfile(
            id: 'b',
            url: '${twitch.base}/b',
            priority: 2,
          ),
        ],
        policy: const ResolverPolicy(maxRetries: 0),
      );
      await client.selectEndpoint('b');
      final picked = await client.resolve(
        channel: 'somechannel',
        resolver: 'custom',
      );
      expect(picked.recovery.endpointId, 'b');
      expect(twitch.mock.count('GET /a/live/somechannel'), 0);

      await client.selectEndpoint(null);
      final back = await client.resolve(
        channel: 'somechannel',
        resolver: 'custom',
      );
      expect(back.recovery.endpointId, 'a');
    });

    test(
      'the circuit opens after repeated failures and stops the traffic',
      () async {
        final twitch = await _Twitch.start();
        final client = await _newClient(twitch, _Vault());
        twitch.mock.routes['GET /a/live/somechannel'] = (s, r) =>
            _reply(r, 500, {'status': 500});
        await client.configureResolvers(
          endpoints: [
            ResolverEndpointProfile(id: 'a', url: '${twitch.base}/a'),
          ],
          policy: const ResolverPolicy(
            maxRetries: 0,
            failureThreshold: 1,
            cooldown: Duration(minutes: 5),
          ),
        );
        expect(
          (await _fails(
            client.resolve(channel: 'somechannel', resolver: 'custom'),
          )).code,
          'endpoint_failed',
        );
        final report = await client.checkEndpoints();
        expect(report.endpoints.single.state, 'open');
        expect(report.endpoints.single.consecutiveFailures, 1);
        expect(
          report.endpoints.single.cooldownRemaining.inMilliseconds,
          greaterThan(0),
        );

        expect(
          (await _fails(
            client.resolve(channel: 'somechannel', resolver: 'custom'),
          )).code,
          'circuit_open',
        );
        expect(twitch.mock.count('GET /a/live/somechannel'), 1);
      },
    );

    test(
      'endpoint health is only probed while the provider is active',
      () async {
        final twitch = await _Twitch.start();
        final client = await _newClient(twitch, _Vault());
        twitch.mock.routes['GET /health'] = (s, r) =>
            _reply(r, 200, 'ok', type: 'text/plain');
        await client.configureResolvers(
          endpoints: [
            ResolverEndpointProfile(
              id: 'a',
              url: twitch.base,
              healthUrl: '${twitch.base}/health',
            ),
          ],
        );

        final idle = await client.checkEndpoints(probe: true);
        expect(idle.providerActive, isFalse);
        expect(idle.checked, isFalse);
        expect(twitch.mock.count('GET /health'), 0);

        expect((await client.setProviderActive(true)).providerActive, isTrue);
        final active = await client.checkEndpoints(probe: true);
        expect(active.providerActive, isTrue);
        expect(active.checked, isTrue);
        expect(active.endpoints.single.state, 'closed');
        expect(twitch.mock.count('GET /health'), 1);
        final probe = twitch.mock.where('GET /health').single;
        expect(probe.headers.containsKey('authorization'), isFalse);
        expect(probe.headers.containsKey('client-id'), isFalse);

        expect((await client.setProviderActive(false)).providerActive, isFalse);
        expect((await client.checkEndpoints(probe: true)).checked, isFalse);
        expect(twitch.mock.count('GET /health'), 1);
      },
    );

    test(
      'a switch from a proxy to Twitch never asks the old proxy again',
      () async {
        final twitch = await _Twitch.start();
        final options = _stubDirectPlayback(twitch);
        twitch.mock.routes['GET /old/live/somechannel'] = _playlist(_master);
        final client = await _newClient(
          twitch,
          _Vault(),
          direct: true,
          options: options,
        );
        await client.configureResolvers(
          endpoints: [
            ResolverEndpointProfile(id: 'old', url: '${twitch.base}/old'),
          ],
        );
        expect(
          (await client.resolve(channel: 'somechannel')).recovery.resolver,
          'custom',
        );
        final asked = twitch.mock.count('GET /old/live/somechannel');

        await client.configureResolvers(endpoints: const []);
        expect(
          (await client.resolve(channel: 'somechannel')).recovery.resolver,
          'direct',
        );
        expect(twitch.mock.count('GET /old/live/somechannel'), asked);
      },
    );

    test(
      'Twitch is asked for direct playback only while the gate is open',
      () async {
        final twitch = await _Twitch.start();
        final options = _stubDirectPlayback(twitch);
        final client = await _newClient(twitch, _Vault(), options: options);
        await _signIn(client);
        int requests() =>
            twitch.mock.count('POST /gql') +
            twitch.mock.count('GET /usher/api/v2/channel/hls/somechannel.m3u8');

        for (final resolver in ['direct', 'auto']) {
          expect(
            (await _fails(
              client.resolve(channel: 'somechannel', resolver: resolver),
            )).code,
            'authorization_required',
            reason: resolver,
          );
        }
        expect(requests(), 0, reason: 'gate closed: nothing is requested');

        expect(await client.setDirectPlayback(true), isTrue);
        final source = await client.resolve(channel: 'somechannel');
        expect(source.recovery.resolver, 'direct');
        expect(source.mediaType, 'hls');
        expect(source.isLive, isTrue);
        expect(
          requests(),
          2,
          reason: 'one token request, one playlist request',
        );
        for (final seen in [
          ...twitch.mock.where('POST /gql'),
          ...twitch.mock.where(
            'GET /usher/api/v2/channel/hls/somechannel.m3u8',
          ),
        ]) {
          expect(
            seen.headers.containsKey('authorization'),
            isFalse,
            reason: 'the sign-in never goes to the internal API',
          );
          expect(seen.headers.containsKey('cookie'), isFalse);
        }

        expect(await client.setDirectPlayback(false), isFalse);
        expect(
          (await _fails(
            client.resolve(channel: 'somechannel', resolver: 'direct'),
          )).code,
          'authorization_required',
        );
        expect(requests(), 2, reason: 'closing the gate stops the requests');

        // The start-up value of the gate is honoured as well.
        final eager = await _newClient(
          twitch,
          _Vault(),
          direct: true,
          options: options,
        );
        final first = await eager.resolve(
          channel: 'somechannel',
          resolver: 'direct',
        );
        expect(first.recovery.resolver, 'direct');
        expect(requests(), 4);
      },
    );

    test(
      'the virtual-clock load scenarios deliver every message in order',
      () async {
        final twitch = await _Twitch.start();
        final client = await _newClient(twitch, _Vault());
        for (final rate in [10, 50, 100, 250, 500]) {
          final report = await client.runChatLoadTest(
            ratePerSecond: rate,
            duration: const Duration(seconds: 2),
          );
          expect(report.ratePerSec, rate);
          expect(report.produced, closeTo(rate * 2, 2), reason: '$rate/s');
          expect(report.delivered, report.produced, reason: '$rate/s');
          expect(report.droppedMessages, 0, reason: '$rate/s');
          expect(report.ordered, isTrue, reason: '$rate/s');
          expect(report.maxLatency.inMilliseconds, lessThanOrEqualTo(100));
        }
        expect(
          (await _fails(client.runChatLoadTest(ratePerSecond: 0))).code,
          'invalid_request',
        );
      },
    );
  });

  group('web session', skip: _skip, () {
    test(
      'a linked session is kept in its own vault and rides only the token request',
      () async {
        final rig = await _WebRig.start();
        final session = await rig.client.linkWebSession(_webToken);
        expect(session.userId, '42');
        expect(session.login, 'viewer');
        expect(rig.client.webSession?.userId, '42');
        expect(_record(rig.web), {
          'v': 1,
          'token': _webToken,
          'userId': '42',
          'login': 'viewer',
        });

        final (source, carried) = await rig.resolve();
        expect(source.recovery.warnings, isEmpty);
        expect(carried, ['OAuth $_webToken']);
        await rig.client.currentUser();

        // Validation and the token request carry it. Nothing else does.
        expect(
          [
            for (final seen in rig.twitch.mock.seen)
              if (seen.headers.values.any((v) => v.contains(_webToken)))
                seen.route,
          ],
          ['GET /oauth2/validate', 'POST /gql'],
        );
        expect(
          [
            for (final seen in rig.twitch.mock.seen) '${seen.uri} ${seen.body}',
            ...rig.vault.writes,
            for (final event in rig.events) '${event.operation} ${event.error}',
            source.sourceUri,
            '${source.headers} ${source.recovery.warnings}',
          ].join('\n'),
          isNot(contains(_webToken)),
        );
      },
    );

    test('the next start restores it, an offline one included', () async {
      final rig = await _WebRig.start();
      await rig.client.linkWebSession(_webToken);
      await rig.client.dispose();

      // Twitch cannot be asked who is signed in: both are kept.
      rig.twitch.mock.routes['GET /oauth2/validate'] = (seen, response) =>
          _reply(response, 503, null);
      final next = await rig.open();
      expect(next.authenticated, isTrue);
      expect(next.webSession?.login, 'viewer');
      final (_, carried) = await rig.resolve(next);
      expect(carried, ['OAuth $_webToken']);
      expect(rig.web.value, isNotNull);
    });

    test('a session Twitch refuses is deleted and playback goes on', () async {
      final rig = await _WebRig.start();
      await rig.client.linkWebSession(_webToken);
      final answer = rig.twitch.mock.routes['POST /gql']!;
      rig.twitch.mock.routes['POST /gql'] = (seen, response) =>
          seen.headers.containsKey('authorization')
          ? _reply(response, 401, {'message': 'invalid token'})
          : answer(seen, response);

      final (source, carried) = await rig.resolve();
      expect(source.recovery.warnings, ['web_session_rejected']);
      expect(carried, ['OAuth $_webToken', null]);
      expect(rig.client.webSession, isNull);
      expect(rig.web.value, isNull);
      await _until(
        () => rig.events.any(
          (e) => e.operation == 'web_session' && e.error == 'rejected',
        ),
        reason: 'the refusal to be reported',
      );
      final (_, after) = await rig.resolve();
      expect(after, [null]);
    });

    test('a request that fails keeps the session', () async {
      final rig = await _WebRig.start();
      await rig.client.linkWebSession(_webToken);
      final answer = rig.twitch.mock.routes['POST /gql']!;
      rig.twitch.mock.routes['POST /gql'] = (seen, response) =>
          seen.headers.containsKey('authorization')
          ? _reply(response, 403, {'message': 'forbidden'})
          : answer(seen, response);

      final (source, carried) = await rig.resolve();
      expect(
        source.recovery.warnings.single,
        startsWith('web_session_failed:'),
      );
      expect(carried, ['OAuth $_webToken', null]);
      expect(rig.client.webSession?.userId, '42');
      expect(rig.web.value, isNotNull);
    });

    test('signing out deletes it', () async {
      final rig = await _WebRig.start();
      await rig.client.linkWebSession(_webToken);
      await rig.client.logout();
      expect(rig.client.webSession, isNull);
      expect(rig.web.value, isNull);
      final (_, carried) = await rig.resolve();
      expect(carried, [null]);
    });

    test('switching it off deletes it, a refusing vault included', () async {
      final rig = await _WebRig.start();
      await rig.client.linkWebSession(_webToken);
      await rig.client.removeWebSession();
      expect(rig.client.webSession, isNull);
      expect(rig.web.value, isNull);
      expect((await rig.resolve()).$2, [null]);

      await rig.client.linkWebSession(_webToken);
      rig.web.failWrites = true;
      expect((await _fails(rig.client.removeWebSession())).code, 'storage');
      // The core let go of it at once; the delete is retried.
      expect(rig.client.webSession, isNull);
      expect((await rig.resolve()).$2, [null]);
      rig.web.failWrites = false;
      await rig.client.currentUser();
      expect(rig.web.value, isNull);
    });

    test('a session the vault cannot hold is not used', () async {
      final rig = await _WebRig.start();
      rig.web.failWrites = true;
      final error = await _fails(rig.client.linkWebSession(_webToken));
      expect(error.code, 'storage');
      expect('${error.message} $error', isNot(contains(_webToken)));
      expect(rig.client.webSession, isNull);
      expect((await rig.resolve()).$2, [null]);

      rig.web.failWrites = false;
      await rig.client.currentUser();
      expect(rig.web.value, isNull);
      expect(rig.web.writes.whereType<String>(), isEmpty);
    });

    test('a link that does not check out keeps nothing', () async {
      final rig = await _WebRig.start(signedIn: false);
      Future<String> refused() async {
        final error = await _fails(rig.client.linkWebSession(_webToken));
        expect('${error.message} $error', isNot(contains(_webToken)));
        expect(rig.client.webSession, isNull);
        expect(rig.web.writes.whereType<String>(), isEmpty);
        return error.code;
      }

      expect(await refused(), 'authorization_required');
      await _signIn(rig.client);
      await rig.client.setDirectPlayback(false);
      expect(await refused(), 'authorization_required');
      await rig.client.setDirectPlayback(true);
      _answerWebToken(rig.twitch, userId: '7');
      expect(await refused(), 'account_mismatch');
      _answerWebToken(rig.twitch, status: 401);
      expect(await refused(), 'unauthorized');
      expect((await rig.resolve()).$2, [null]);

      final without = await _newClient(rig.twitch, rig.vault);
      expect(
        (await _fails(without.linkWebSession(_webToken))).code,
        'unsupported',
      );
    });

    test('signing out while a link is being stored keeps nothing', () async {
      final rig = await _WebRig.start();
      final mock = rig.twitch.mock;
      mock.onSocket = (mock, conn) =>
          conn.send(_welcome('sess-${mock.sockets.length}'));
      final sessions = <ChatSessionEvent>[];
      rig.client.chatSessions.listen(sessions.add);
      await rig.client.joinChat('somechannel');
      await _until(
        () => sessions.any((e) => e.state == 'connected'),
        reason: 'the chat to connect',
      );

      final gate = rig.web.writeGate = Completer<void>();
      final link = _fails(rig.client.linkWebSession(_webToken));
      await _until(() => rig.web.waiting, reason: 'the write to start');
      // No command can run meanwhile. The chat reconnects by itself, and Twitch
      // refuses the account and its refresh token.
      rig.twitch.validAccess.clear();
      rig.twitch.refreshFails = true;
      unawaited(mock.sockets.single.socket.close());
      await _until(
        () => !rig.client.authenticated,
        reason: 'the background sign-out',
      );
      gate.complete();

      expect((await link).code, 'account_mismatch');
      expect(rig.client.webSession, isNull);
      await _until(() => rig.web.value == null, reason: 'the delete');
      expect((await rig.resolve()).$2, [null]);
    });

    test('a worker that dies while a link is being stored keeps nothing, and '
        'the next start is clean', () async {
      final rig = await _WebRig.start();
      final gate = rig.web.writeGate = Completer<void>();
      final link = _fails(rig.client.linkWebSession(_webToken));
      await _until(() => rig.web.waiting, reason: 'the write to start');
      await rig.client.debugTerminateWorkerForTest();
      gate.complete();

      expect((await link).code, 'worker_crashed');
      expect(rig.client.webSession, isNull);
      await rig.client.initialize();
      expect(rig.web.value, isNull);
      expect(rig.client.authenticated, isTrue);
      expect(rig.client.webSession, isNull);
      expect((await rig.resolve()).$2, [null]);
    });

    test('a worker that dies while the session is read fails the start, and '
        'the next one works', () async {
      final rig = await _WebRig.start();
      await rig.client.linkWebSession(_webToken);
      await rig.client.debugTerminateWorkerForTest();

      final gate = rig.web.readGate = Completer<void>();
      final start = _fails(rig.client.initialize());
      await _until(() => rig.web.waiting, reason: 'the read to start');
      await rig.client.debugTerminateWorkerForTest();
      gate.complete();

      expect((await start).code, 'worker_crashed');
      expect(rig.client.webSession, isNull);
      expect(
        rig.web.value,
        isNotNull,
        reason: 'a crash is no reason to drop it',
      );
      await rig.client.initialize();
      expect(rig.client.webSession?.userId, '42');
      expect((await rig.resolve()).$2, ['OAuth $_webToken']);
    });

    test(
      'a stored session that is not the signed-in account\'s is deleted at start',
      () async {
        String stored(String userId) => jsonEncode({
          'v': 1,
          'token': _webToken,
          'userId': userId,
          'login': 'viewer',
        });
        final rig = await _WebRig.start(signedIn: false);
        await rig.client.dispose();

        for (final (value, reason) in [
          (stored('42'), 'signed out'),
          (stored('7'), 'another account'),
          ('not a record', 'unusable'),
        ]) {
          if (reason != 'signed out' && rig.vault.value == null) {
            final signIn = await rig.open();
            await _signIn(signIn);
            await signIn.dispose();
          }
          rig.web.value = value;
          final next = await rig.open();
          expect(next.webSession, isNull, reason: reason);
          expect(rig.web.value, isNull, reason: reason);
          await next.dispose();
        }
      },
    );
  });

  // The chat flow is the same on every lane: run it on the default (the
  // coalesced DartPort doorbell and binary FTB1 frames with the real library)
  // and on the timer-driven JSON poll.
  for (final transport in const [
    TwitchEventTransport.auto,
    TwitchEventTransport.timerJsonFallback,
  ]) {
    _nativeChat(transport);
  }
}

void _nativeChat(TwitchEventTransport transport) {
  group('native chat [${transport.name}]', skip: _skip, () {
    setUp(() => _eventTransport = transport);
    tearDown(() => _eventTransport = TwitchEventTransport.auto);

    test('events travel on the lane the transport asks for', () async {
      final rig = await _Rig.start();
      final client = rig.client;
      final binary = transport == TwitchEventTransport.auto;
      expect(
        client.activeEventTransport,
        binary
            ? TwitchEventTransport.dartPortBinary
            : TwitchEventTransport.timerJsonFallback,
      );
      expect(client.usingFallbackTransport, !binary);
      expect(client.negotiatedAbi, 2);
      await client.joinChat('somechannel');
      await _until(
        () => rig.sessions.any((e) => e.state == 'connected'),
        reason: 'connected',
      );
      expect(await client.injectSyntheticChat(5), 5);
      await _until(() => rig.messages.length == 5, reason: 'five messages');
      expect(client.binaryDecodeFailures, 0);
      expect(client.staleEventsDropped, 0);
      if (binary) {
        expect(client.binaryPolls, greaterThan(0));
        expect(client.wakeupsHandled, greaterThan(0));
      } else {
        expect(client.binaryPolls, 0);
        expect(client.wakeupsHandled, 0);
      }
    });

    test(
      'joining subscribes to every chat type and delivers messages in order',
      () async {
        final rig = await _Rig.start();
        final client = rig.client;
        final session = await client.joinChat('SomeChannel');
        expect(session.channel, 'somechannel');
        expect(session.broadcasterId, '100');
        expect(session.displayName, 'SomeChannel');
        expect(session.sessionId, 'chat-${session.generation}');

        await _until(
          () => rig.mock.count('POST /helix/eventsub/subscriptions') == 5,
          reason: 'five subscriptions',
        );
        final bodies = rig.mock
            .where('POST /helix/eventsub/subscriptions')
            .map((s) => s.json)
            .toList();
        expect(
          {for (final b in bodies) b['type']},
          {
            'channel.chat.message',
            'channel.chat.message_delete',
            'channel.chat.clear',
            'channel.chat.clear_user_messages',
            'channel.chat.notification',
          },
        );
        for (final body in bodies) {
          expect(body['version'], '1');
          expect(body['condition'], {
            'broadcaster_user_id': '100',
            'user_id': '42',
          });
          expect(body['transport'], {
            'method': 'websocket',
            'session_id': 'sess-1',
          });
        }
        await _until(
          () => rig.sessions.any((e) => e.state == 'connected'),
          reason: 'connected',
        );

        final socket = rig.mock.sockets.single;
        socket.send(
          _chat(
            'm1',
            'hello Kappa @bob see https://example.org/x ??',
            fragments: [
              {'type': 'text', 'text': 'hello '},
              {
                'type': 'emote',
                'text': 'Kappa',
                'emote': {
                  'id': '25',
                  'emote_set_id': '0',
                  'owner_id': '0',
                  'format': ['static'],
                },
              },
              {'type': 'text', 'text': ' '},
              {
                'type': 'mention',
                'text': '@bob',
                'mention': {
                  'user_id': '8',
                  'user_login': 'bob',
                  'user_name': 'Bob',
                },
              },
              {'type': 'text', 'text': ' see https://example.org/x '},
              {
                'type': 'gif',
                'text': '',
                'gif': {
                  'id': 'g1',
                  'asset': 'https://cdn.example/g1.gif',
                  'width': 64,
                  'height': 48,
                },
              },
              {'type': 'future_thing', 'text': '??'},
            ],
          ),
        );
        await _until(() => rig.messages.length == 1, reason: 'first message');
        final message = rig.messages.single;
        expect(message.id, 'm1');
        expect(message.channelLogin, 'somechannel');
        expect(message.login, 'alice');
        expect(message.displayName, 'Alice');
        expect(message.color, '#FF0000');
        expect(message.badges.single.setId, 'moderator');
        expect(
          message.fragments.whereType<EmoteChatFragment>().single,
          isA<EmoteChatFragment>()
              .having((e) => e.id, 'id', '25')
              .having(
                (e) => e.url,
                'url',
                'https://static-cdn.jtvnw.net/emoticons/v2/25/static/dark/2.0',
              )
              .having((e) => e.animated, 'animated', false),
        );
        expect(
          message.fragments.whereType<MentionChatFragment>().single.login,
          'bob',
        );
        expect(
          message.fragments.whereType<LinkChatFragment>().single.url,
          'https://example.org/x',
        );
        expect(
          message.fragments.whereType<GifChatFragment>().single,
          isA<GifChatFragment>()
              .having((g) => g.asset, 'asset', 'https://cdn.example/g1.gif')
              .having((g) => g.width, 'width', 64),
        );
        expect(
          message.fragments.whereType<UnknownChatFragment>().single,
          isA<UnknownChatFragment>()
              .having((u) => u.rawType, 'rawType', 'future_thing')
              .having((u) => u.fallbackText, 'fallbackText', '??'),
        );

        for (var i = 2; i <= 6; i++) {
          socket.send(_chat('m$i', 'message $i'));
        }
        final duplicate = _chat('dup', 'only once');
        socket.send(duplicate);
        socket.send(duplicate);
        socket.send(_chat('m7', 'last'));
        await _until(() => rig.messages.length == 8, reason: 'eight messages');
        expect(rig.messages.map((m) => m.id), [
          'm1',
          'm2',
          'm3',
          'm4',
          'm5',
          'm6',
          'dup',
          'm7',
        ]);

        socket.send(
          _notification('channel.chat.message_delete', {
            'broadcaster_user_id': '100',
            'target_user_id': '7',
            'target_user_login': 'alice',
            'message_id': 'm2',
          }),
        );
        socket.send(
          _notification('channel.chat.clear_user_messages', {
            'broadcaster_user_id': '100',
            'target_user_id': '7',
            'target_user_login': 'alice',
          }),
        );
        socket.send(
          _notification('channel.chat.clear', {'broadcaster_user_id': '100'}),
        );
        socket.send(
          _notification('channel.chat.notification', {
            'broadcaster_user_id': '100',
            'chatter_user_id': '7',
            'chatter_user_login': 'alice',
            'chatter_user_name': 'Alice',
            'notice_type': 'sub',
            'system_message': 'Alice subscribed',
            'message_id': 'n1',
            'message': {'text': '', 'fragments': <Object>[]},
          }),
        );
        await _until(() => rig.items.length == 12, reason: 'retained events');
        final tail = rig.items.skip(8).toList();
        expect(
          tail[0],
          isA<ChatDeletionItem>().having((i) => i.messageId, 'messageId', 'm2'),
        );
        expect(
          tail[1],
          isA<ChatClearItem>().having((i) => i.userId, 'userId', '7'),
        );
        expect(
          tail[2],
          isA<ChatClearItem>().having((i) => i.clearsAll, 'clearsAll', true),
        );
        expect(
          tail[3],
          isA<ChatNoticeItem>().having(
            (i) => i.noticeType,
            'noticeType',
            'sub',
          ),
        );

        final metrics = await client.chatMetrics();
        expect(metrics.duplicates, 1);
        expect(metrics.droppedMessages, 0);
        expect(client.staleEventsDropped, 0);
      },
    );

    test(
      'a silent socket is replaced and the new one is subscribed again',
      () async {
        final rig = await _Rig.start(
          onSocket: (mock, conn) {
            final n = mock.sockets.length;
            conn.send(_welcome('sess-$n', keepalive: n == 1 ? 1 : 10));
          },
        );
        await rig.client.joinChat('somechannel');
        await _until(
          () => rig.mock.count('POST /helix/eventsub/subscriptions') == 10,
          timeout: const Duration(seconds: 30),
          reason: 'subscriptions after the keepalive timeout',
        );
        final bodies = rig.mock
            .where('POST /helix/eventsub/subscriptions')
            .map((s) => s.json)
            .toList();
        expect(
          bodies.skip(5).map((b) => (b['transport'] as Map)['session_id']),
          everyElement('sess-2'),
        );
        await _until(
          () => rig.sessions.where((e) => e.state == 'connected').length >= 2,
          reason: 'connected again',
        );
        expect(rig.sessions.map((e) => e.state), contains('reconnecting'));
        await _until(
          () => rig.mock.sockets.first.closed,
          reason: 'first closed',
        );
        final metrics = await rig.client.chatMetrics();
        expect(metrics.keepaliveTimeouts, 1);
        expect(metrics.reconnects, greaterThanOrEqualTo(1));

        rig.mock.sockets.last.send(_chat('after', 'back again'));
        await _until(() => rig.messages.length == 1, reason: 'message after');
      },
    );

    test(
      'a reconnect handoff keeps one stream without subscribing again',
      () async {
        final rig = await _Rig.start(
          onSocket: (mock, conn) {
            // The replacement socket is welcomed by the test itself.
            if (mock.sockets.length == 1) conn.send(_welcome('sess-1'));
          },
        );
        await rig.client.joinChat('somechannel');
        await _until(
          () => rig.sessions.any((e) => e.state == 'connected'),
          reason: 'connected',
        );
        final first = rig.mock.sockets.single;
        first.send(_chat('a1', 'before'));
        await _until(() => rig.messages.length == 1, reason: 'before');

        first.send({
          'metadata': {
            'message_id': 'rc-1',
            'message_type': 'session_reconnect',
          },
          'payload': {
            'session': {
              'id': 'sess-1',
              'status': 'reconnecting',
              'keepalive_timeout_seconds': null,
              'reconnect_url': 'ws://127.0.0.1:${rig.mock.port}/ws?handoff=1',
            },
          },
        });
        await _until(
          () => rig.mock.sockets.length == 2,
          reason: 'second socket',
        );
        final second = rig.mock.sockets.last;

        // A notification that is still in flight on the old socket is delivered...
        final inFlight = _chat('x1', 'in flight');
        first.send(inFlight);
        await _until(() => rig.messages.length == 2, reason: 'in flight');
        // ...and the copy on the new socket is recognised as a duplicate.
        second.send(inFlight);
        second.send(_welcome('sess-1'));
        second.send(_chat('b1', 'after'));
        await _until(() => rig.messages.length == 3, reason: 'after');
        await _until(() => first.closed, reason: 'old socket closed');

        expect(rig.messages.map((m) => m.id), ['a1', 'x1', 'b1']);
        expect(rig.mock.count('POST /helix/eventsub/subscriptions'), 5);
        expect(rig.sessions.where((e) => e.state == 'error'), isEmpty);
        expect((await rig.client.chatMetrics()).duplicates, 1);
      },
    );

    test('switching channels closes the old socket first', () async {
      final rig = await _Rig.start();
      final first = await rig.client.joinChat('somechannel');
      await _until(
        () => rig.sessions.any((e) => e.state == 'connected'),
        reason: 'connected',
      );
      final oldSocket = rig.mock.sockets.single;
      oldSocket.send(_chat('old1', 'first channel'));
      await _until(() => rig.messages.length == 1, reason: 'first message');

      final second = await rig.client.joinChat('otherchan');
      expect(second.sessionId, isNot(first.sessionId));
      expect(second.broadcasterId, '200');
      expect(rig.client.chatSession?.channel, 'otherchan');
      await _until(() => oldSocket.closed, reason: 'old socket closed');
      expect(
        rig.sessions.any(
          (e) =>
              e.sessionId == first.sessionId &&
              e.state == 'closed' &&
              e.code == 'switched',
        ),
        isTrue,
      );

      await _until(
        () => rig.mock.count('POST /helix/eventsub/subscriptions') == 10,
        reason: 'second subscriptions',
      );
      final bodies = rig.mock
          .where('POST /helix/eventsub/subscriptions')
          .map((s) => s.json)
          .skip(5);
      for (final body in bodies) {
        expect((body['condition'] as Map)['broadcaster_user_id'], '200');
        expect((body['transport'] as Map)['session_id'], 'sess-2');
      }
      await _until(
        () => rig.sessions.any(
          (e) => e.sessionId == second.sessionId && e.state == 'connected',
        ),
        reason: 'second connected',
      );
      rig.mock.sockets.last.send(_chat('new1', 'second channel'));
      await _until(() => rig.messages.length == 2, reason: 'second message');
      expect(rig.batches.last.sessionId, second.sessionId);

      // A join that cannot start keeps the running session.
      expect(
        (await _fails(rig.client.joinChat('nosuchuser'))).code,
        'not_found',
      );
      expect(rig.client.chatSession?.sessionId, second.sessionId);
      expect(rig.mock.sockets.last.closed, isFalse);
    });

    test(
      'a refused required subscription ends the session without a loop',
      () async {
        final rig = await _Rig.start();
        rig.twitch.subscriptionStatus['channel.chat.message'] = 403;
        await rig.client.joinChat('somechannel');
        await _until(
          () => rig.sessions.any((e) => e.state == 'error'),
          reason: 'error state',
        );
        await _until(
          () => rig.client.chatSession == null,
          reason: 'session ended',
        );
        expect(
          rig.sessions.firstWhere((e) => e.state == 'error').code,
          'forbidden',
        );
        await Future<void>.delayed(const Duration(seconds: 3));
        expect(rig.mock.sockets, hasLength(1));
        expect(rig.sessions.last.state, 'closed');
        // The refusal travels as a code on both events, not as a sentence to search.
        expect(rig.sessions.last.code, 'forbidden');
      },
    );

    test('a revoked chat subscription ends the session', () async {
      final rig = await _Rig.start();
      await rig.client.joinChat('somechannel');
      await _until(
        () => rig.sessions.any((e) => e.state == 'connected'),
        reason: 'connected',
      );
      rig.mock.sockets.single.send({
        'metadata': {
          'message_id': 'rev-1',
          'message_type': 'revocation',
          'subscription_type': 'channel.chat.message',
        },
        'payload': {
          'subscription': {
            'type': 'channel.chat.message',
            'status': 'authorization_revoked',
          },
        },
      });
      await _until(
        () => rig.sessions.any((e) => e.state == 'error'),
        reason: 'revocation error',
      );
      await _until(
        () => rig.client.chatSession == null,
        reason: 'session ended',
      );
      await _until(
        () => rig.sessions.any((e) => e.state == 'closed'),
        reason: 'closed',
      );
      // A revocation is an authorization failure, said as a code on both events.
      expect(
        rig.sessions
            .where((e) => e.state == 'error' || e.state == 'closed')
            .map((e) => e.code),
        everyElement('unauthorized'),
      );
    });

    test('a synthetic burst is delivered completely and in order', () async {
      final rig = await _Rig.start();
      await rig.client.joinChat('somechannel');
      await _until(
        () => rig.sessions.any((e) => e.state == 'connected'),
        reason: 'connected',
      );
      expect(await rig.client.injectSyntheticChat(1000), 1000);
      await _until(
        () => rig.messages.length == 1000,
        timeout: const Duration(seconds: 30),
        reason: 'all synthetic messages',
      );
      final numbers = [
        for (final m in rig.messages) int.parse(m.id.split('-').last),
      ];
      expect(numbers.toSet(), hasLength(1000));
      for (var i = 1; i < numbers.length; i++) {
        expect(numbers[i], greaterThan(numbers[i - 1]));
      }
      expect(
        rig.messages.any((m) => m.text.contains(RegExp(r'[^\x00-\x7F]'))),
        isTrue,
      );
      final metrics = await rig.client.chatMetrics();
      expect(metrics.droppedMessages, 0);
      expect(metrics.maxQueueDepth, greaterThan(0));
    });

    test(
      'dispose during chat polling and an in-flight read tears down cleanly',
      () async {
        final rig = await _Rig.start();
        await rig.client.joinChat('somechannel');
        await _until(
          () => rig.sessions.any((e) => e.state == 'connected'),
          reason: 'connected',
        );
        final closedStreams = Completer<void>();
        rig.client.chatBatches.listen(
          (_) {},
          onDone: () {
            if (!closedStreams.isCompleted) closedStreams.complete();
          },
        );
        // Keep the poll lane busy and hold one read open on the server.
        expect(await rig.client.injectSyntheticChat(2000), 2000);
        final gate = Completer<void>();
        addTearDown(() {
          if (!gate.isCompleted) gate.complete();
        });
        rig.twitch.usersGate = gate;
        final usersBefore = rig.mock.count('GET /helix/users');
        final pending = _fails(rig.client.currentUser());
        await _until(
          () => rig.mock.count('GET /helix/users') == usersBefore + 1,
          reason: 'read in flight',
        );

        final watch = Stopwatch()..start();
        await rig.client.dispose().timeout(const Duration(seconds: 20));
        expect(watch.elapsed, lessThan(const Duration(seconds: 15)));

        // The in-flight read ended with an error instead of hanging.
        final error = await pending.timeout(const Duration(seconds: 5));
        expect(error.code, anyOf('cancelled', 'closed'));
        // Public streams are closed and the core dropped the chat socket.
        await closedStreams.future.timeout(const Duration(seconds: 5));
        await _until(
          () => rig.mock.sockets.single.closed,
          reason: 'chat socket closed by the core',
        );
        expect((await _fails(rig.client.currentUser())).code, 'closed');
        expect(
          (await _fails(rig.client.joinChat('somechannel'))).code,
          'closed',
        );
        expect(rig.client.chatSession, isNull);
        // Disposing again is a no-op, and nothing fires after teardown.
        await rig.client.dispose();
        final batches = rig.batches.length;
        await Future<void>.delayed(const Duration(milliseconds: 400));
        expect(rig.batches.length, batches);
      },
    );

    test('leaving chat closes the socket and reports the end', () async {
      final rig = await _Rig.start();
      await rig.client.joinChat('somechannel');
      await _until(
        () => rig.sessions.any((e) => e.state == 'connected'),
        reason: 'connected',
      );
      await rig.client.leaveChat();
      expect(rig.client.chatSession, isNull);
      await _until(
        () => rig.mock.sockets.single.closed,
        reason: 'socket closed',
      );
      await _until(
        () => rig.sessions.any((e) => e.state == 'closed'),
        reason: 'closed event',
      );
      expect(
        (await _fails(rig.client.injectSyntheticChat(1))).code,
        'not_joined',
      );
    });

    test('leaving a replaced session does not end the new one', () async {
      final rig = await _Rig.start();
      final first = await rig.client.joinChat('somechannel');
      // The page that replaces another joins before the old one leaves: the old
      // session is still the current one when the leave is asked for.
      final next = rig.client.joinChat('somechannel');
      await rig.client.leaveChat(only: first);
      final second = await next;
      expect(rig.client.chatSession, same(second));
      await _until(
        () => rig.sessions.any(
          (e) => e.sessionId == second.sessionId && e.state == 'connected',
        ),
        reason: 'second session connected',
      );
      expect(await rig.client.injectSyntheticChat(1), 1);
    });
  });
}

// ----------------------------------------------------------------- test doubles

final class _Vault implements TwitchVault {
  _Vault([this.value]);

  String? value;
  int reads = 0;
  bool failWrites = false;
  final writes = <String?>[];

  /// While set, a read or a write waits for it, and [waiting] says one does.
  Completer<void>? readGate, writeGate;
  bool waiting = false;

  Future<void> _wait(Completer<void>? gate) async {
    if (gate == null) return;
    waiting = true;
    await gate.future;
    waiting = false;
  }

  @override
  Future<String?> read() async {
    reads++;
    await _wait(readGate);
    return value;
  }

  @override
  Future<void> write(String? next) async {
    if (failWrites) throw StateError('vault unavailable');
    await _wait(writeGate);
    writes.add(next);
    value = next;
  }
}

Map<String, dynamic> _record(_Vault vault) =>
    (jsonDecode(vault.value!) as Map).cast<String, dynamic>();

final class _Seen {
  _Seen(this.method, this.uri, this.headers, this.body);

  final String method;
  final Uri uri;
  final Map<String, String> headers;
  final String body;

  String get route => '$method ${uri.path}';
  Map<String, String> get form => Uri.splitQueryString(body);
  Map<String, dynamic> get json =>
      (jsonDecode(body) as Map).cast<String, dynamic>();
}

typedef _Route = FutureOr<void> Function(_Seen seen, HttpResponse response);

Future<void> _reply(
  HttpResponse response,
  int status,
  Object? body, {
  String type = 'application/json',
}) async {
  response.statusCode = status;
  response.headers.contentType = ContentType.parse(type);
  if (body != null) response.write(body is String ? body : jsonEncode(body));
  await response.close();
}

_Route _playlist(String text) =>
    (seen, response) =>
        _reply(response, 200, text, type: 'application/vnd.apple.mpegurl');

final class _Conn {
  _Conn(this.socket, this.uri) {
    socket.listen(
      (message) => received.add('$message'),
      onDone: () => closed = true,
      onError: (Object _) => closed = true,
    );
  }

  final WebSocket socket;
  final Uri uri;
  final received = <String>[];
  bool closed = false;

  void send(Map<String, Object?> frame) {
    if (!closed) socket.add(jsonEncode(frame));
  }
}

/// A localhost server for HTTP routes and one WebSocket endpoint. Nothing
/// leaves the machine.
final class _Mock {
  _Mock._(this.server);

  final HttpServer server;
  final seen = <_Seen>[];
  final routes = <String, _Route>{};
  final sockets = <_Conn>[];
  void Function(_Mock mock, _Conn conn)? onSocket;

  static Future<_Mock> start() async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final mock = _Mock._(server);
    server.listen(mock._handle);
    addTearDown(() => server.close(force: true));
    return mock;
  }

  int get port => server.port;
  String get base => 'http://127.0.0.1:$port';
  String get wsUrl => 'ws://127.0.0.1:$port/ws';

  List<_Seen> where(String route) =>
      seen.where((s) => s.route == route).toList();
  int count(String route) => where(route).length;

  Future<void> _handle(HttpRequest request) async {
    try {
      if (WebSocketTransformer.isUpgradeRequest(request)) {
        final socket = await WebSocketTransformer.upgrade(request);
        final conn = _Conn(socket, request.uri);
        sockets.add(conn);
        onSocket?.call(this, conn);
        return;
      }
      final body = await utf8.decoder.bind(request).join();
      final headers = <String, String>{};
      request.headers.forEach(
        (name, values) => headers[name.toLowerCase()] = values.join(', '),
      );
      final record = _Seen(request.method, request.uri, headers, body);
      seen.add(record);
      final route = routes[record.route];
      if (route == null) {
        await _reply(request.response, 404, {
          'status': 404,
          'message': 'no route',
        });
        return;
      }
      await route(record, request.response);
    } catch (_) {
      try {
        await request.response.close();
      } catch (_) {}
    }
  }
}

Map<String, Object?> _archive(String id, String userId, String published) => {
  'id': id,
  'user_id': userId,
  'user_login': 'user$userId',
  'user_name': 'User$userId',
  'title': 'Past stream $id',
  'created_at': published,
  'published_at': published,
  'duration': '1h0m0s',
  'view_count': 1,
  'url': 'https://www.twitch.tv/videos/$id',
  'thumbnail_url': '',
  'type': 'archive',
};

/// Twitch's OAuth and Helix surfaces, reduced to what the core calls.
final class _Twitch {
  _Twitch._(this.mock);

  /// Long enough to look like a token to the core's redaction.
  static const tail = 'SECRETSECRETSECRETSECRET';

  /// What the user agrees to when signing in.
  var scopes = <String>[
    'user:read:chat',
    'user:write:chat',
    'user:read:follows',
  ];

  final _Mock mock;
  final validAccess = <String>{};
  final subscriptionStatus = <String, int>{};
  // login -> (id, display name)
  final channels = <String, (String, String)>{
    'somechannel': ('100', 'SomeChannel'),
    'otherchan': ('200', 'OtherChan'),
  };
  // The ids `channels/followed` lists, and the followed channels that are live.
  var followedIds = <String>['100'];
  final liveFollowed = <String>{};
  int? followedStreamsStatus;
  int issued = 0;
  int refreshes = 0;
  int devicePolls = 0;
  int pendingPolls = 1;
  bool refreshFails = false;
  bool rejectAllHelix = false;
  String? badRequestMessage;
  Completer<void>? usersGate;

  String get base => mock.base;

  static Future<_Twitch> start() async {
    final twitch = _Twitch._(await _Mock.start());
    twitch._install();
    return twitch;
  }

  Map<String, Object?> _tokens() {
    issued++;
    final access = 'access-$issued-$tail';
    validAccess.add(access);
    return {
      'access_token': access,
      'refresh_token': 'refresh-$issued-$tail',
      'expires_in': 14400,
      'scope': scopes,
      'token_type': 'bearer',
    };
  }

  bool _authorized(_Seen seen) {
    if (rejectAllHelix) return false;
    final token = (seen.headers['authorization'] ?? '').replaceFirst(
      'Bearer ',
      '',
    );
    return validAccess.contains(token);
  }

  Future<void> _unauthorized(HttpResponse response) =>
      _reply(response, 401, {'status': 401, 'message': 'Invalid OAuth token'});

  void _install() {
    final routes = mock.routes;
    routes['POST /oauth2/device'] = (seen, response) => _reply(response, 200, {
      'device_code': 'device-code-$tail',
      'user_code': 'ABCDEFGH',
      'verification_uri': 'https://www.twitch.tv/activate?device-code=ABCDEFGH',
      'expires_in': 600,
      'interval': 1,
    });
    routes['POST /oauth2/token'] = (seen, response) {
      switch (seen.form['grant_type']) {
        case 'refresh_token':
          refreshes++;
          if (refreshFails) {
            return _reply(response, 400, {
              'status': 400,
              'message': 'Invalid refresh token',
            });
          }
          return _reply(response, 200, _tokens());
        case 'authorization_code':
          return _reply(response, 200, _tokens());
        default:
          devicePolls++;
          if (devicePolls <= pendingPolls) {
            return _reply(response, 400, {
              'status': 400,
              'message': 'authorization_pending',
            });
          }
          return _reply(response, 200, _tokens());
      }
    };
    routes['GET /oauth2/validate'] = (seen, response) {
      final token = (seen.headers['authorization'] ?? '').replaceFirst(
        'OAuth ',
        '',
      );
      if (!validAccess.contains(token)) return _unauthorized(response);
      return _reply(response, 200, {
        'client_id': 'testclient',
        'login': 'viewer',
        'user_id': '42',
        'scopes': scopes,
        'expires_in': 3600,
      });
    };
    routes['POST /oauth2/revoke'] = (seen, response) =>
        _reply(response, 200, null);

    routes['GET /helix/users'] = (seen, response) async {
      final gate = usersGate;
      if (gate != null) await gate.future;
      if (!_authorized(seen)) return _unauthorized(response);
      final message = badRequestMessage;
      if (message != null) {
        return _reply(response, 400, {
          'error': 'Bad Request',
          'status': 400,
          'message': message,
        });
      }
      final ids = seen.uri.queryParametersAll['id'];
      if (ids != null) {
        return _reply(response, 200, {
          'data': [
            for (final entry in channels.entries)
              if (ids.contains(entry.value.$1))
                _user(entry.value.$1, entry.key, entry.value.$2),
          ],
        });
      }
      final logins = seen.uri.queryParametersAll['login'];
      if (logins != null) {
        return _reply(response, 200, {
          'data': [
            for (final login in logins.map((l) => l.toLowerCase()))
              if (channels[login] case (final id, final name))
                _user(id, login, name),
          ],
        });
      }
      return _reply(response, 200, {
        'data': [_user('42', 'viewer', 'Viewer')],
      });
    };
    routes['GET /helix/streams'] = (seen, response) {
      if (!_authorized(seen)) return _unauthorized(response);
      return _reply(response, 200, {
        'data': [
          {
            'id': 's1',
            'user_id': '100',
            'user_login': 'somechannel',
            'user_name': 'SomeChannel',
            'game_id': '509658',
            'game_name': 'Just Chatting',
            'type': 'live',
            'title': 'Hello',
            'viewer_count': 1234,
            'started_at': '2024-01-02T03:04:05Z',
            'language': 'en',
            'thumbnail_url':
                'https://static-cdn.jtvnw.net/previews-ttv/live_user_somechannel-{width}x{height}.jpg',
            'tags': ['English'],
            'is_mature': false,
          },
        ],
        'pagination': {'cursor': 'next-page'},
      });
    };
    routes['GET /helix/channels'] = (seen, response) {
      if (!_authorized(seen)) return _unauthorized(response);
      return _reply(response, 200, {
        'data': [
          {
            'broadcaster_id': '100',
            'broadcaster_login': 'somechannel',
            'broadcaster_name': 'SomeChannel',
            'broadcaster_language': 'en',
            'game_id': '509658',
            'game_name': 'Just Chatting',
            'title': 'Hello',
            'delay': 0,
            'tags': ['English'],
          },
        ],
      });
    };
    routes['GET /helix/channels/followed'] = (seen, response) {
      if (!_authorized(seen)) return _unauthorized(response);
      return _reply(response, 200, {
        'data': [
          for (final id in followedIds)
            {'broadcaster_id': id, 'followed_at': '2024-05-01T00:00:00Z'},
        ],
      });
    };
    routes['GET /helix/streams/followed'] = (seen, response) {
      if (!_authorized(seen)) return _unauthorized(response);
      final status = followedStreamsStatus;
      if (status != null) {
        return _reply(response, status, {
          'status': status,
          'message': 'refused',
        });
      }
      return _reply(response, 200, {
        'data': [
          for (final entry in channels.entries)
            if (liveFollowed.contains(entry.value.$1))
              {
                'id': 'live-${entry.value.$1}',
                'user_id': entry.value.$1,
                'user_login': entry.key,
                'user_name': entry.value.$2,
                'game_id': '509658',
                'game_name': 'Just Chatting',
                'type': 'live',
                'title': 'Hello',
                'viewer_count': 1234,
                'started_at': '2024-01-02T03:04:05Z',
                'language': 'en',
                'thumbnail_url':
                    'https://static-cdn.jtvnw.net/previews-ttv/live_user_${entry.key}-{width}x{height}.jpg',
                'tags': ['English'],
                'is_mature': false,
              },
        ],
        'pagination': {},
      });
    };
    routes['GET /helix/channels/followers'] = (seen, response) {
      if (!_authorized(seen)) return _unauthorized(response);
      return _reply(response, 200, {'total': 2500000, 'data': []});
    };
    routes['GET /helix/videos'] = (seen, response) {
      if (!_authorized(seen)) return _unauthorized(response);
      return _reply(response, 200, {
        'data': [
          {
            'id': 'v1',
            'user_id': '100',
            'user_login': 'somechannel',
            'user_name': 'SomeChannel',
            'title': 'Past stream',
            'created_at': '2024-01-02T03:04:05Z',
            'duration': '2h10m5s',
            'view_count': 4200,
            'url': 'https://www.twitch.tv/videos/v1',
            'thumbnail_url':
                'https://static-cdn.jtvnw.net/cf_vods/v1-{width}x{height}.jpg',
            'type': 'archive',
          },
        ],
        'pagination': {},
      });
    };
    routes['GET /helix/clips'] = (seen, response) {
      if (!_authorized(seen)) return _unauthorized(response);
      return _reply(response, 200, {
        'data': [
          {
            'id': 'FeaturedClip1',
            'url': 'https://clips.twitch.tv/FeaturedClip1',
            'embed_url': 'https://clips.twitch.tv/embed?clip=FeaturedClip1',
            'broadcaster_id': '100',
            'broadcaster_name': 'SomeChannel',
            'creator_id': '77',
            'creator_name': 'Clipper',
            'game_id': '509658',
            'language': 'en',
            'title': 'Big moment',
            'view_count': 5500,
            'thumbnail_url': 'https://clips-media-assets2.twitch.tv/clip1.jpg',
            'duration': 28.0,
            'is_featured': true,
          },
        ],
        'pagination': {},
      });
    };
    routes['GET /helix/games'] = (seen, response) {
      if (!_authorized(seen)) return _unauthorized(response);
      return _reply(response, 200, {
        'data': [
          {
            'id': '509658',
            'name': 'Just Chatting',
            'box_art_url':
                'https://static-cdn.jtvnw.net/ttv-boxart/509658-{width}x{height}.jpg',
          },
        ],
      });
    };
    routes['GET /helix/schedule'] = (seen, response) {
      if (!_authorized(seen)) return _unauthorized(response);
      return _reply(response, 404, {
        'error': 'Not Found',
        'status': 404,
        'message': 'segments were not found',
      });
    };
    routes['POST /helix/chat/messages'] = (seen, response) {
      if (!_authorized(seen)) return _unauthorized(response);
      return _reply(response, 200, {
        'data': [
          {'message_id': 'sent-1', 'is_sent': true},
        ],
      });
    };
    routes['POST /helix/eventsub/subscriptions'] = (seen, response) {
      if (!_authorized(seen)) return _unauthorized(response);
      final type = seen.json['type'] as String;
      final status = subscriptionStatus[type];
      if (status != null) {
        return _reply(response, status, {
          'status': status,
          'message': 'refused',
        });
      }
      return _reply(response, 202, {
        'data': [
          {'id': 'sub-$type', 'type': type, 'status': 'enabled'},
        ],
      });
    };
  }

  static Map<String, Object?> _user(String id, String login, String name) => {
    'id': id,
    'login': login,
    'display_name': name,
    'type': '',
    'broadcaster_type': '',
    'description': '',
    'profile_image_url': 'https://static-cdn.jtvnw.net/p.png',
    'offline_image_url': '',
    'created_at': '2020-01-02T03:04:05Z',
  };
}

// ------------------------------------------------------------------- EventSub

int _frameSeq = 0;

Map<String, Object?> _welcome(String id, {int keepalive = 10}) => {
  'metadata': {
    'message_id': 'welcome-${_frameSeq++}',
    'message_type': 'session_welcome',
  },
  'payload': {
    'session': {
      'id': id,
      'status': 'connected',
      'keepalive_timeout_seconds': keepalive,
      'reconnect_url': null,
    },
  },
};

Map<String, Object?> _notification(
  String type,
  Map<String, Object?> event, {
  String? id,
}) => {
  'metadata': {
    'message_id': id ?? 'note-${_frameSeq++}',
    'message_type': 'notification',
    'subscription_type': type,
  },
  'payload': {
    'subscription': {'type': type},
    'event': event,
  },
};

/// A `channel.chat.message` frame whose envelope id is `env-<id>`.
Map<String, Object?> _chat(
  String id,
  String text, {
  List<Map<String, Object?>>? fragments,
}) => _notification('channel.chat.message', {
  'broadcaster_user_id': '100',
  'broadcaster_user_login': 'somechannel',
  'chatter_user_id': '7',
  'chatter_user_login': 'alice',
  'chatter_user_name': 'Alice',
  'message_id': id,
  'message': {
    'text': text,
    'fragments':
        fragments ??
        [
          {'type': 'text', 'text': text},
        ],
  },
  'color': '#FF0000',
  'badges': [
    {'set_id': 'moderator', 'id': '1', 'info': ''},
  ],
  'message_type': 'text',
}, id: 'env-$id');

// --------------------------------------------------------------------- helpers

/// Stands in for Twitch's side of direct playback on [twitch]'s mock, and
/// returns the core settings that point at it.
Map<String, Object?> _stubDirectPlayback(_Twitch twitch) {
  const playlist =
      '#EXTM3U\n'
      '#EXT-X-STREAM-INF:BANDWIDTH=8000000,RESOLUTION=1920x1080,'
      'CODECS="avc1.64002A,mp4a.40.2",FRAME-RATE=60.000\n'
      'https://cdn.example/1080.m3u8\n';
  twitch.mock.routes['POST /gql'] = (seen, response) => _reply(response, 200, {
    'data': {
      'streamPlaybackAccessToken': {
        'value': '{"expires":4102444800}',
        'signature': 'sig',
      },
    },
  });
  twitch.mock.routes['GET /usher/api/v2/channel/hls/somechannel.m3u8'] =
      _playlist(playlist);
  return {
    'gqlUrl': '${twitch.base}/gql',
    'usherBaseUrl': '${twitch.base}/usher',
  };
}

/// The web session of the tests: a canary that must never turn up elsewhere.
const _webToken = 'webcanarytoken0123456789abcdef';

/// Teaches the mock's validate endpoint whose web session [_webToken] is.
void _answerWebToken(_Twitch twitch, {String userId = '42', int status = 200}) {
  final account = twitch.mock.routes['GET /oauth2/validate']!;
  twitch.mock.routes['GET /oauth2/validate'] = (seen, response) =>
      seen.headers['authorization'] != 'OAuth $_webToken'
      ? account(seen, response)
      : _reply(response, status, {'user_id': userId, 'login': 'viewer'});
}

/// A mock that plays direct playback and knows [_webToken], and a client over it
/// with direct playback on and a vault for a web session.
final class _WebRig {
  _WebRig._(this.twitch, this.options);

  final _Twitch twitch;
  final Map<String, Object?> options;
  final vault = _Vault();
  final web = _Vault();
  final events = <TwitchEvent>[];
  late final TwitchClient client;

  static Future<_WebRig> start({bool signedIn = true}) async {
    final twitch = await _Twitch.start();
    final rig = _WebRig._(twitch, _stubDirectPlayback(twitch));
    _answerWebToken(twitch);
    rig.client = await rig.open();
    rig.client.events.listen(rig.events.add);
    if (signedIn) await _signIn(rig.client);
    return rig;
  }

  /// Another client over the same vaults: the next start of the app.
  Future<TwitchClient> open() =>
      _newClient(twitch, vault, web: web, direct: true, options: options);

  /// Resolves the channel directly: the source, and the `authorization` header
  /// of each token request that took.
  Future<(ResolvedPlaybackSource, List<String?>)> resolve([
    TwitchClient? on,
  ]) async {
    final before = twitch.mock.count('POST /gql');
    final source = await (on ?? client).resolve(
      channel: 'somechannel',
      resolver: 'direct',
    );
    return (
      source,
      [
        for (final seen in twitch.mock.where('POST /gql').skip(before))
          seen.headers['authorization'],
      ],
    );
  }
}

Future<TwitchClient> _newClient(
  _Twitch twitch,
  _Vault vault, {
  _Vault? web,
  bool direct = false,
  Map<String, Object?> options = const {},
}) async {
  final client = TwitchClient(
    vault: vault,
    webSessionVault: web,
    clientId: 'testclient',
    libraryPath: _library,
    allowLocalOverrides: true,
    directPlaybackEnabled: direct,
    oauthBaseUrl: '${twitch.base}/oauth2',
    helixBaseUrl: '${twitch.base}/helix',
    eventsubUrl: twitch.mock.wsUrl,
    options: options,
    eventTransport: _eventTransport,
  );
  addTearDown(client.dispose);
  await client.initialize();
  return client;
}

Future<void> _signIn(TwitchClient client) async {
  await client.startDeviceLogin();
  expect((await client.pollDeviceLogin()).status, DeviceAuthStatus.pending);
  expect((await client.pollDeviceLogin()).status, DeviceAuthStatus.authorized);
  expect(client.authenticated, isTrue);
}

Future<TwitchException> _fails(Future<Object?> call) async {
  try {
    await call;
  } on TwitchException catch (error) {
    return error;
  }
  fail('expected a TwitchException');
}

Future<void> _until(
  bool Function() condition, {
  Duration timeout = const Duration(seconds: 15),
  required String reason,
}) async {
  final deadline = DateTime.now().add(timeout);
  while (!condition()) {
    if (DateTime.now().isAfter(deadline)) fail('timed out waiting for $reason');
    await Future<void>.delayed(const Duration(milliseconds: 20));
  }
}

/// A signed-in client wired to a mock whose WebSocket endpoint plays EventSub.
final class _Rig {
  _Rig(this.twitch, this.client);

  final _Twitch twitch;
  final TwitchClient client;
  final batches = <ChatBatchEvent>[];
  final sessions = <ChatSessionEvent>[];

  _Mock get mock => twitch.mock;
  List<ChatItem> get items => [for (final b in batches) ...b.items];
  List<NormalizedChatMessage> get messages => [
    for (final item in items)
      if (item is ChatMessageItem) item.message,
  ];

  static Future<_Rig> start({
    void Function(_Mock mock, _Conn conn)? onSocket,
  }) async {
    final twitch = await _Twitch.start();
    twitch.mock.onSocket =
        onSocket ??
        (mock, conn) => conn.send(_welcome('sess-${mock.sockets.length}'));
    final client = await _newClient(twitch, _Vault());
    final rig = _Rig(twitch, client);
    client.chatBatches.listen(rig.batches.add);
    client.chatSessions.listen(rig.sessions.add);
    await _signIn(client);
    return rig;
  }
}
