/// A [TwitchClient] stand-in for the hub and feed tests: it records what the hub
/// asks of it and never starts a native worker, so a test can hold the start
/// open, make one configuration step fail, or kill the worker on purpose.
library;

import 'dart:async';

import 'package:flutter_test/flutter_test.dart' show Fake;
import 'package:fushi_twitch/fushi_twitch.dart';

/// Records every command the hub sends, in order, as `initialize`,
/// `resolvers:<endpoint count>`, `filter`, `direct:<on|off>`, `provider:<on|off>`,
/// `resolve:<resolver>`, `web_session_link`, `web_session_clear`,
/// `chat_join:<channel>`, `chat_leave` and `dispose`, and what the Following tab
/// asks for: `followed_streams:<first>`, `followed_channels:<first>`,
/// `recent_archives:<ids>` and `videos:<ids>`.
final class FakeHubClient extends Fake implements TwitchClient {
  FakeHubClient({TwitchAuthState restored = const TwitchAuthState()})
    : _restored = restored;

  /// What the start restores from the vault (the stored session).
  final TwitchAuthState _restored;
  TwitchAuthState _auth = const TwitchAuthState();

  /// Every command, in order.
  final List<String> calls = <String>[];

  /// The endpoints and the policy the last `configureResolvers` carried.
  List<ResolverEndpointProfile>? pushedEndpoints;
  ResolverPolicy? pushedPolicy;

  /// The most commands one test may send. A hub that keeps sending more is not
  /// converging, and a loop that only awaits these already-complete futures
  /// never lets the event loop run, so it would hang the whole run, timeout
  /// included, instead of failing the test. Past the limit the command throws.
  int callLimit = 200;

  void _record(String call) {
    calls.add(call);
    if (calls.length > callLimit) {
      throw StateError(
        'more than $callLimit commands were sent to the worker: the hub is '
        'not converging (last: $call)',
      );
    }
  }

  /// While set, `initialize` waits for it: a start held open on purpose.
  Completer<void>? initializeGate;

  /// `initialize` fails with this error code while set (after the gate).
  String? failInitialize;

  /// `initialize` fails with exactly this while set, whatever it is.
  Object? failStart;

  /// While set, `setProviderActive` (the last configuration step) waits for it.
  Completer<void>? providerGate;

  /// A configuration step that answers with this error code while set.
  String? failResolvers;
  String? failFilter;
  String? failProvider;
  String? failDirect;

  bool directPlayback = false;
  bool disposed = false;

  /// The endpoint the next `resolve` reports as the one that answered.
  String? answeringEndpoint;

  final StreamController<TwitchEvent> _events =
      StreamController<TwitchEvent>.broadcast(sync: true);
  final StreamController<EndpointHealthEvent> _health =
      StreamController<EndpointHealthEvent>.broadcast(sync: true);

  int count(String call) => calls.where((String c) => c == call).length;

  /// How many times a command that starts with [prefix] was sent.
  int countPrefix(String prefix) =>
      calls.where((String c) => c.startsWith(prefix)).length;

  /// The worker dies, as the real client reports it.
  void crash() => _events.add(
    const TwitchEvent('worker', loading: false, error: 'worker_crashed'),
  );

  /// The user signs in or out while the worker runs.
  void setAuth(TwitchAuthState next) => _auth = next;

  @override
  Stream<TwitchEvent> get events => _events.stream;

  @override
  Stream<EndpointHealthEvent> get endpointHealth => _health.stream;

  @override
  TwitchAuthState get auth => _auth;

  @override
  bool get authenticated => _auth.authenticated;

  @override
  Future<void> initialize() async {
    _record('initialize');
    final Completer<void>? gate = initializeGate;
    if (gate != null) await gate.future;
    final String? code = failInitialize;
    if (code != null) throw TwitchException(code);
    final Object? failure = failStart;
    if (failure != null) {
      Error.throwWithStackTrace(failure, StackTrace.current);
    }
    _auth = _restored;
  }

  @override
  Future<ResolverSummary> configureResolvers({
    List<ResolverFixture>? fixtures,
    List<ResolverEndpointProfile>? endpoints,
    ResolverPolicy policy = const ResolverPolicy(),
  }) async {
    _record('resolvers:${endpoints?.length ?? 0}');
    pushedEndpoints = endpoints;
    pushedPolicy = policy;
    final String? code = failResolvers;
    if (code != null) throw TwitchException(code);
    return ResolverSummary.fromJson(<String, dynamic>{
      'endpoints': endpoints?.length ?? 0,
    });
  }

  @override
  Future<RequestFilterStats> configureFilter(RequestFilterConfig config) async {
    _record('filter');
    final String? code = failFilter;
    if (code != null) throw TwitchException(code);
    return RequestFilterStats.fromJson(const <String, dynamic>{});
  }

  @override
  Future<bool> setDirectPlayback(bool enabled) async {
    _record('direct:${enabled ? 'on' : 'off'}');
    final String? code = failDirect;
    if (code != null) throw TwitchException(code);
    directPlayback = enabled;
    return enabled;
  }

  @override
  Future<ResolverSummary> setProviderActive(bool active) async {
    _record('provider:${active ? 'on' : 'off'}');
    final Completer<void>? gate = providerGate;
    if (gate != null) await gate.future;
    final String? code = failProvider;
    if (code != null) throw TwitchException(code);
    return ResolverSummary.fromJson(<String, dynamic>{'active': active});
  }

  /// The linked web session, as the worker would report it.
  TwitchWebSession? linkedWebSession;

  /// What the last link was given: the session itself, which nothing but the
  /// native core is to see.
  String? receivedWebToken;

  /// `linkWebSession` fails with this while set.
  Object? failWebLink;

  @override
  TwitchWebSession? get webSession => linkedWebSession;

  @override
  Future<TwitchWebSession> linkWebSession(String token) async {
    _record('web_session_link');
    receivedWebToken = token;
    final Object? failure = failWebLink;
    if (failure != null) {
      Error.throwWithStackTrace(failure, StackTrace.current);
    }
    return linkedWebSession = TwitchWebSession(
      userId: _auth.userId,
      login: _auth.login,
    );
  }

  @override
  Future<void> removeWebSession() async {
    _record('web_session_clear');
    linkedWebSession = null;
  }

  /// The worker lets go of the web session, as the real client reports it.
  void dropWebSession(String why) {
    linkedWebSession = null;
    _events.add(TwitchEvent('web_session', loading: false, error: why));
  }

  @override
  Future<ResolvedPlaybackSource> resolve({
    String? channel,
    String? videoId,
    String? clipId,
    String resolver = 'auto',
    String? quality,
    bool audioOnly = false,
  }) async {
    _record('resolve:$resolver');
    return ResolvedPlaybackSource.fromJson(<String, Object?>{
      'sourceUri': 'https://usher.example/live.m3u8',
      'mediaType': 'hls',
      'isLive': true,
      'recoveryMetadata': <String, Object?>{
        'resolver': resolver == 'auto' ? 'custom' : resolver,
        'endpointId': answeringEndpoint,
      },
    });
  }

  // What the diagnostics read: a worker that is up and has nothing to report.

  @override
  BridgeLifecycleState get bridgeState => BridgeLifecycleState.open;
  @override
  TwitchEventTransport get activeEventTransport =>
      TwitchEventTransport.dartPortBinary;
  @override
  bool get usingFallbackTransport => false;
  @override
  int get negotiatedAbi => 2;
  @override
  int get binaryDecodeFailures => 0;
  @override
  int get binaryPolls => 0;
  @override
  int get wakeupsHandled => 0;
  @override
  int get staleWakeupsIgnored => 0;
  @override
  int get staleEventsDropped => 0;
  @override
  bool get closeTimedOut => false;
  @override
  bool get workerCrashed => false;
  @override
  int get crashCount => 0;
  @override
  int get reclaimedCrashCount => 0;
  @override
  int get pendingRetiredBridges => 0;
  @override
  int get overflowedRetiredBridges => 0;
  @override
  bool get crashReclaimed => false;
  @override
  bool get teardownConfirmed => false;

  // What the catalog asks for as it opens: nothing is listed.

  @override
  Future<TwitchPage<TwitchCategory>> topCategories({
    int first = 20,
    String? cursor,
  }) async => const TwitchPage<TwitchCategory>(<TwitchCategory>[], null);

  @override
  Future<List<TwitchFollowedCarouselItem>> followedCarousel({
    int first = 12,
  }) async => const <TwitchFollowedCarouselItem>[];

  /// What the Following tab is given; nothing unless a test fills it in.
  List<TwitchStream> followedLive = const <TwitchStream>[];
  List<TwitchFollowedChannel> followed = const <TwitchFollowedChannel>[];
  List<TwitchVod> archives = const <TwitchVod>[];
  List<TwitchVod> recordings = const <TwitchVod>[];

  @override
  Future<TwitchPage<TwitchStream>> followedStreams({
    int first = 20,
    String? cursor,
  }) async {
    _record('followed_streams:$first');
    return TwitchPage<TwitchStream>(followedLive, null);
  }

  @override
  Future<TwitchPage<TwitchFollowedChannel>> followedChannels({
    int first = 20,
    String? cursor,
  }) async {
    _record('followed_channels:$first');
    return TwitchPage<TwitchFollowedChannel>(followed, null);
  }

  @override
  Future<List<TwitchVod>> recentArchives(
    List<String> userIds, {
    int perChannel = 1,
  }) async {
    _record('recent_archives:${userIds.join(',')}');
    return archives;
  }

  @override
  Future<TwitchPage<TwitchVod>> videos({
    List<String> ids = const <String>[],
    String? userId,
    String? gameId,
    int first = 20,
    String? cursor,
    String? type,
    String? sort,
    String? period,
    String? language,
  }) async {
    _record('videos:${ids.join(',')}');
    return TwitchPage<TwitchVod>(<TwitchVod>[
      for (final TwitchVod vod in recordings)
        if (ids.contains(vod.id)) vod,
    ], null);
  }

  @override
  Future<TwitchPage<TwitchStream>> streams({
    int first = 20,
    String? cursor,
    List<String> languages = const <String>[],
    List<String> gameIds = const <String>[],
    List<String> userIds = const <String>[],
    List<String> userLogins = const <String>[],
  }) async => const TwitchPage<TwitchStream>(<TwitchStream>[], null);

  @override
  Future<List<TwitchUser>> users({
    List<String> ids = const <String>[],
    List<String> logins = const <String>[],
  }) async => const <TwitchUser>[];

  @override
  Future<List<TwitchChannel>> channels(List<String> broadcasterIds) async =>
      const <TwitchChannel>[];

  // Chat. A join succeeds at once; a test sends what the channel says.

  final StreamController<ChatBatchEvent> batches =
      StreamController<ChatBatchEvent>.broadcast(sync: true);
  final StreamController<ChatSessionEvent> sessions =
      StreamController<ChatSessionEvent>.broadcast(sync: true);
  final StreamController<ChatResyncEvent> resyncs =
      StreamController<ChatResyncEvent>.broadcast(sync: true);

  /// The joined session, or null.
  ChatSession? joined;
  int _generation = 0;

  @override
  Stream<ChatBatchEvent> get chatBatches => batches.stream;

  @override
  Stream<ChatSessionEvent> get chatSessions => sessions.stream;

  @override
  Stream<ChatResyncEvent> get chatResyncs => resyncs.stream;

  @override
  Future<ChatSession> joinChat(String channel) async {
    _record('chat_join:$channel');
    return joined = ChatSession.fromJson(<String, dynamic>{
      'sessionId': 'fake',
      'generation': ++_generation,
      'channel': channel,
      'broadcasterId': '99',
    });
  }

  /// The third-party emotes of every channel.
  ChannelEmotes emotes = ChannelEmotes();

  @override
  Future<ChannelEmotes> channelEmotes(String broadcasterId) async {
    _record('chat_emotes:$broadcasterId');
    return emotes;
  }

  /// Twitch's own emotes for every channel.
  TwitchEmoteCatalog twitchEmotes = const TwitchEmoteCatalog();

  @override
  Future<TwitchEmoteCatalog> twitchChatEmotes(String broadcasterId) async {
    _record('twitch_chat_emotes:$broadcasterId');
    return twitchEmotes;
  }

  @override
  Future<void> leaveChat({ChatSession? only}) async {
    if (only != null && !identical(joined, only)) return;
    _record('chat_leave');
    joined = null;
  }

  @override
  Future<void> dispose() async {
    _record('dispose');
    disposed = true;
    await _events.close();
    await _health.close();
    await batches.close();
    await sessions.close();
    await resyncs.close();
  }
}
