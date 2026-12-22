/// A [TwitchClient] stand-in for the hub and feed tests: it records what the hub
/// asks of it and never starts a native worker, so a test can hold the start
/// open, make one configuration step fail, or kill the worker on purpose.
library;

import 'dart:async';

import 'package:flutter_test/flutter_test.dart' show Fake;
import 'package:fushi_twitch/fushi_twitch.dart';

/// Records every command the hub sends, in order, as `initialize`,
/// `resolvers:<endpoint count>`, `filter`, `direct:<on|off>`, `provider:<on|off>`
/// and `dispose`.
final class FakeHubClient extends Fake implements TwitchClient {
  FakeHubClient({TwitchAuthState restored = const TwitchAuthState()})
    : _restored = restored;

  /// What the start restores from the vault (the stored session).
  final TwitchAuthState _restored;
  TwitchAuthState _auth = const TwitchAuthState();

  /// Every command, in order.
  final List<String> calls = <String>[];

  /// While set, `initialize` waits for it: a start held open on purpose.
  Completer<void>? initializeGate;

  /// While set, `setProviderActive` (the last configuration step) waits for it.
  Completer<void>? providerGate;

  /// A configuration step that answers with this error code while set.
  String? failResolvers;
  String? failFilter;
  String? failProvider;
  String? failDirect;

  bool directPlayback = false;
  bool disposed = false;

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
    calls.add('initialize');
    final Completer<void>? gate = initializeGate;
    if (gate != null) await gate.future;
    _auth = _restored;
  }

  @override
  Future<ResolverSummary> configureResolvers({
    List<ResolverFixture>? fixtures,
    List<ResolverEndpointProfile>? endpoints,
    ResolverPolicy policy = const ResolverPolicy(),
  }) async {
    calls.add('resolvers:${endpoints?.length ?? 0}');
    final String? code = failResolvers;
    if (code != null) throw TwitchException(code);
    return ResolverSummary.fromJson(<String, dynamic>{
      'endpoints': endpoints?.length ?? 0,
    });
  }

  @override
  Future<RequestFilterStats> configureFilter(RequestFilterConfig config) async {
    calls.add('filter');
    final String? code = failFilter;
    if (code != null) throw TwitchException(code);
    return RequestFilterStats.fromJson(const <String, dynamic>{});
  }

  @override
  Future<bool> setDirectPlayback(bool enabled) async {
    calls.add('direct:${enabled ? 'on' : 'off'}');
    final String? code = failDirect;
    if (code != null) throw TwitchException(code);
    directPlayback = enabled;
    return enabled;
  }

  @override
  Future<ResolverSummary> setProviderActive(bool active) async {
    calls.add('provider:${active ? 'on' : 'off'}');
    final Completer<void>? gate = providerGate;
    if (gate != null) await gate.future;
    final String? code = failProvider;
    if (code != null) throw TwitchException(code);
    return ResolverSummary.fromJson(<String, dynamic>{'active': active});
  }

  @override
  Future<void> dispose() async {
    calls.add('dispose');
    disposed = true;
    await _events.close();
    await _health.close();
  }
}
