/// FFI performance baseline of the production Twitch bridge (Milestone 1.5b, layer 1b).
///
/// Everything here goes through the shipped `libfushi_twitch` and the real production code
/// path: sign-in (device flow), `chat_join`, the EventSub WebSocket client, normalisation, the
/// event hub and `ftw_poll_events`. Only the Twitch servers are replaced by a loopback mock
/// that runs in its own isolate (so the blocking `ftw_call`s of the main isolate can be
/// served), reached through the `allowLocalOverrides` / `oauthBaseUrl` / `helixBaseUrl` /
/// `eventsubUrl` configuration the library accepts in release builds.
///
/// ```text
/// dart run --enable-vm-service=0 tool/bench_bridge.dart --lib <libfushi_twitch.so> --out out/
/// dart compile exe tool/bench_bridge.dart -o bench_bridge && ./bench_bridge --lib ... --out out/
/// ```
///
/// Options: `--idle-seconds` (60), `--load-seconds` (4), `--soak-seconds` (0), `--cold-runs`
/// (15), `--warm-opens` (200), `--intervals` (16,33,50,100), `--windows` (16,33,50),
/// `--rates` (10,50,100,250,500,1000), `--transports` (`dartPortBinary,timerJsonFallback`),
/// `--quick`, `--skip-client`. The seed comes from `FUSHI_TWITCH_SEED` (default
/// `0x5EEDCAFE20260115`).
///
/// Two kinds of cells (`mode`). `raw` polls `ftw_poll_events` (JSON) on a timer straight through
/// FFI: transport `raw_json_poll`. `client` runs the unmodified `TwitchClient` once per event
/// transport: `dartPortBinary` (Variant B2, the production default since Milestone 1.5c:
/// coalesced `DartPort` wakeup and the `FTB1` binary frame) and `timerJsonFallback` (the former
/// timer-driven JSON lane, kept as the fallback). Every cell records the transport it asked for
/// (`transport`) and the one the client actually ran (`active_event_transport`); a client cell
/// whose two differ counts as a failure. `rates` bounds the client loads too: idle, then
/// 100 / 500 / 1000 msg/s (those that `--rates` contains), sustained and bursty.
///
/// Nothing here is a test: it reports numbers. Latency is measured from the wall-clock time
/// the mock embedded in each message id to the moment the Dart models were complete.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:developer' as developer;
import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';

import 'package:ffi/ffi.dart';
import 'package:fushi_twitch/fushi_twitch.dart';

const int _defaultSeed = 0x5EEDCAFE20260115;

/// The transport of the raw cells: the JSON poll through `ftw_poll_events`, on a Dart timer.
const String _rawTransport = 'raw_json_poll';

// =============================================================================== helpers

Map<String, String> _parseOptions(List<String> args) {
  final options = <String, String>{};
  for (var i = 0; i < args.length; i++) {
    final arg = args[i];
    if (!arg.startsWith('--')) continue;
    final key = arg.substring(2);
    if (i + 1 < args.length && !args[i + 1].startsWith('--')) {
      options[key] = args[++i];
    } else {
      options[key] = 'true';
    }
  }
  return options;
}

int _seed() =>
    int.tryParse(Platform.environment['FUSHI_TWITCH_SEED']?.trim() ?? '') ??
    _defaultSeed;

List<int> _intList(String? text, List<int> fallback) {
  if (text == null || text.trim().isEmpty) return fallback;
  return [for (final part in text.split(',')) int.parse(part.trim())];
}

/// The event transports the client cells run, by their enum names.
List<TwitchEventTransport> _transportList(String? text) {
  if (text == null || text.trim().isEmpty) {
    return const [
      TwitchEventTransport.dartPortBinary,
      TwitchEventTransport.timerJsonFallback,
    ];
  }
  return [
    for (final part in text.split(','))
      TwitchEventTransport.values.byName(part.trim()),
  ];
}

/// Exact nearest-rank percentile summary.
Map<String, Object?> _summarize(List<int> samples) {
  if (samples.isEmpty) {
    return {
      'count': 0,
      'min': 0,
      'p50': 0,
      'p95': 0,
      'p99': 0,
      'max': 0,
      'mean': 0.0,
    };
  }
  final sorted = List<int>.of(samples)..sort();
  final n = sorted.length;
  int rank(int p) => sorted[_clampInt((p * n + 99) ~/ 100, 1, n) - 1];
  var total = 0;
  for (final v in sorted) {
    total += v;
  }
  return {
    'count': n,
    'min': sorted.first,
    'p50': rank(50),
    'p95': rank(95),
    'p99': rank(99),
    'max': sorted.last,
    'mean': total / n,
  };
}

int _wallUs() => DateTime.now().microsecondsSinceEpoch;

int _clampInt(int value, int low, int high) =>
    value < low ? low : (value > high ? high : value);

final class _Proc {
  const _Proc(this.userMs, this.sysMs, this.rssKb, this.pssKb, this.threads);
  final int userMs, sysMs, rssKb, pssKb, threads;
}

int _kb(String text, String key) {
  for (final line in const LineSplitter().convert(text)) {
    if (line.startsWith('$key:')) {
      final m = RegExp(r'\d+').firstMatch(line.substring(key.length + 1));
      return m == null ? 0 : int.parse(m.group(0)!);
    }
  }
  return 0;
}

_Proc _proc() {
  if (!Platform.isLinux) return const _Proc(0, 0, 0, 0, 0);
  var user = 0, sys = 0, rss = 0, pss = 0, threads = 0;
  try {
    final stat = File('/proc/self/stat').readAsStringSync();
    final rest = stat.substring(stat.lastIndexOf(')') + 2).split(' ');
    user = int.parse(rest[11]) * 10;
    sys = int.parse(rest[12]) * 10;
  } on Object {
    // keep zeros
  }
  try {
    final status = File('/proc/self/status').readAsStringSync();
    rss = _kb(status, 'VmRSS');
    threads = _kb(status, 'Threads');
  } on Object {
    // keep zeros
  }
  try {
    pss = _kb(File('/proc/self/smaps_rollup').readAsStringSync(), 'Pss');
  } on Object {
    // old kernel
  }
  return _Proc(user, sys, rss, pss, threads);
}

/// Peak RSS / threads of a run (sampled every 50 ms).
final class _Peak {
  Timer? _timer;
  int rssKb = 0, pssKb = 0, threads = 0;

  void start() {
    _sample();
    _timer = Timer.periodic(const Duration(milliseconds: 50), (_) => _sample());
  }

  void _sample() {
    final p = _proc();
    if (p.rssKb > rssKb) rssKb = p.rssKb;
    if (p.pssKb > pssKb) pssKb = p.pssKb;
    if (p.threads > threads) threads = p.threads;
  }

  void stop() {
    _sample();
    _timer?.cancel();
  }
}

/// Dart heap through the VM service (only when started with `--enable-vm-service`).
final class _Heap {
  _Heap(this._socket) {
    _socket.listen(_onMessage, onError: (Object _) {});
  }

  final WebSocket _socket;
  String _isolateId = '';
  int _id = 0;
  final Map<String, Completer<Map<String, dynamic>>> _pending = {};
  final Map<String, int> peak = {};

  static Future<_Heap?> connect() async {
    try {
      final info = await developer.Service.getInfo();
      final uri = info.serverUri;
      if (uri == null) return null;
      final ws = uri.replace(
        scheme: 'ws',
        path: uri.path.endsWith('/') ? '${uri.path}ws' : '${uri.path}/ws',
      );
      final heap = _Heap(await WebSocket.connect(ws.toString()));
      final vm = await heap._call('getVM', const {});
      final isolates = (vm['isolates'] as List<dynamic>? ?? const <dynamic>[])
          .cast<Map<String, dynamic>>();
      if (isolates.isEmpty) return null;
      final main = isolates.firstWhere(
        (i) => i['name'] == 'main',
        orElse: () => isolates.first,
      );
      heap._isolateId = main['id'] as String;
      return heap;
    } on Object {
      return null;
    }
  }

  void _onMessage(dynamic raw) {
    if (raw is! String) return;
    final message = jsonDecode(raw) as Map<String, dynamic>;
    final completer = _pending.remove(message['id']);
    final result = message['result'];
    completer?.complete(
      result is Map<String, dynamic> ? result : <String, dynamic>{},
    );
  }

  Future<Map<String, dynamic>> _call(
    String method,
    Map<String, Object?> params,
  ) {
    final id = '${_id++}';
    final completer = Completer<Map<String, dynamic>>();
    _pending[id] = completer;
    _socket.add(
      jsonEncode({
        'jsonrpc': '2.0',
        'id': id,
        'method': method,
        'params': params,
      }),
    );
    return completer.future.timeout(
      const Duration(seconds: 5),
      onTimeout: () => <String, dynamic>{},
    );
  }

  Future<Map<String, int>> sample() async {
    final usage = await _call('getMemoryUsage', {'isolateId': _isolateId});
    final reading = {
      'dart_heap_used_bytes': (usage['heapUsage'] as num?)?.toInt() ?? 0,
      'dart_heap_capacity_bytes': (usage['heapCapacity'] as num?)?.toInt() ?? 0,
      'dart_external_bytes': (usage['externalUsage'] as num?)?.toInt() ?? 0,
    };
    for (final e in reading.entries) {
      if (e.value > (peak[e.key] ?? 0)) peak[e.key] = e.value;
    }
    return reading;
  }
}

// ==================================================================================== FFI

typedef _OpenC = Pointer<Void> Function();
typedef _CallC = Pointer<Utf8> Function(Pointer<Void>, Pointer<Utf8>);
typedef _PollC = Pointer<Utf8> Function(Pointer<Void>, Uint32);
typedef _PollD = Pointer<Utf8> Function(Pointer<Void>, int);
typedef _FreeC = Void Function(Pointer<Utf8>);
typedef _CloseC = Void Function(Pointer<Void>);

final class _Native {
  _Native(this.path) : _lib = DynamicLibrary.open(path);

  final String path;
  final DynamicLibrary _lib;

  late final Pointer<Void> Function() open = _lib
      .lookupFunction<_OpenC, _OpenC>('ftw_open');
  late final Pointer<Utf8> Function(Pointer<Void>, Pointer<Utf8>) call = _lib
      .lookupFunction<_CallC, _CallC>('ftw_call');
  late final Pointer<Utf8> Function(Pointer<Void>, int) poll = _lib
      .lookupFunction<_PollC, _PollD>('ftw_poll_events');
  late final void Function(Pointer<Utf8>) free = _lib
      .lookupFunction<_FreeC, void Function(Pointer<Utf8>)>('ftw_free');
  late final void Function(Pointer<Void>) close = _lib
      .lookupFunction<_CloseC, void Function(Pointer<Void>)>('ftw_close');

  /// One command. Blocks the calling isolate until the core answered.
  Map<String, dynamic> request(
    Pointer<Void> handle,
    Map<String, Object?> body,
  ) {
    final input = jsonEncode({...body, 'generation': 0}).toNativeUtf8();
    try {
      final out = call(handle, input);
      if (out == nullptr)
        throw StateError('ftw_call returned null for ${body['op']}');
      try {
        return jsonDecode(out.toDartString()) as Map<String, dynamic>;
      } finally {
        free(out);
      }
    } finally {
      malloc.free(input);
    }
  }

  Map<String, dynamic> ok(Pointer<Void> handle, Map<String, Object?> body) {
    final envelope = request(handle, body);
    if (envelope['error'] != null) {
      throw StateError('${body['op']} failed: ${envelope['error']}');
    }
    return envelope;
  }
}

// ==================================================================================== mock

const List<String> _corpus = [
  'hello world',
  'こんにちは、世界',
  '👩‍👩‍👧‍👦 family 🇯🇵 flag',
  'LUL KEKW Kappa',
  'a long ascii message that keeps going so the payload is not tiny: lorem ipsum dolor sit amet',
  '日本語のチャットメッセージです。今日もいい天気ですね。',
  'mixed English と 日本語 😀 together',
  '@streamer nice play',
];

int _mix(int x) {
  var z = (x + 0x1E3779B97F4A7C15) & 0x7FFFFFFFFFFFFFFF;
  z = ((z ^ (z >> 30)) * 0x3F58476D1CE4E5B9) & 0x7FFFFFFFFFFFFFFF;
  z = ((z ^ (z >> 27)) * 0x14D049BB133111EB) & 0x7FFFFFFFFFFFFFFF;
  return z ^ (z >> 31);
}

/// Messages due after `elapsedUs` for a sustained (`onMs == 0`) or bursty load.
int _due(int rate, int onMs, int offMs, int elapsedUs) {
  if (onMs == 0) return elapsedUs * rate ~/ 1000000;
  final onUs = onMs * 1000;
  final cycle = onUs + offMs * 1000;
  final full = elapsedUs ~/ cycle;
  final inCycle = _clampInt(elapsedUs % cycle, 0, onUs);
  return full * (onUs * rate ~/ 1000000) + inCycle * rate ~/ 1000000;
}

Map<String, Object?> _notification(
  String type,
  Map<String, Object?> event,
  String id,
) => {
  'metadata': {
    'message_id': id,
    'message_type': 'notification',
    'subscription_type': type,
  },
  'payload': {
    'subscription': {'type': type},
    'event': event,
  },
};

Map<String, Object?> _chat(
  int seq,
  int sendUs,
  String text,
) => _notification('channel.chat.message', {
  'broadcaster_user_id': '100',
  'broadcaster_user_login': 'somechannel',
  'chatter_user_id': '7',
  'chatter_user_name': 'Alice',
  'chatter_user_login': 'alice',
  // The wall-clock send time travels in the id: latency = receive time - this value.
  'message_id': 'm${seq}_$sendUs',
  'message': {
    'text': text,
    'fragments': [
      {'type': 'text', 'text': text},
    ],
  },
  'color': '#FF0000',
  'badges': [
    {'set_id': 'moderator', 'id': '1', 'info': ''},
  ],
  'message_type': 'text',
}, 'env-$seq');

/// Handle to the mock isolate.
final class _Mock {
  _Mock(this.port, this._control);

  final int port;
  final SendPort _control;

  String get base => 'http://127.0.0.1:$port';
  String get wsUrl => 'ws://127.0.0.1:$port/ws';

  static Future<_Mock> start() async {
    final ready = ReceivePort();
    await Isolate.spawn(_mockMain, ready.sendPort);
    final hello = await ready.first as List<Object?>;
    return _Mock(hello[0]! as int, hello[1]! as SendPort);
  }

  /// Starts a deterministic message schedule on the newest socket.
  void load(int rate, int onMs, int offMs, double seconds, int seed) =>
      _control.send(['load', rate, onMs, offMs, (seconds * 1e6).round(), seed]);

  void stop() => _control.send(['stop']);

  Future<int> sent() async {
    final reply = ReceivePort();
    _control.send(['sent', reply.sendPort]);
    return await reply.first as int;
  }

  /// Open sockets right now.
  Future<int> sockets() async {
    final reply = ReceivePort();
    _control.send(['sockets', reply.sendPort]);
    return await reply.first as int;
  }

  /// WebSocket connections accepted so far. Only ever increases, so a new connection can be
  /// told apart from a previous handle's socket that is still open.
  Future<int> connections() async {
    final reply = ReceivePort();
    _control.send(['connections', reply.sendPort]);
    return await reply.first as int;
  }

  /// Waits until the core opened a connection after `before` was read.
  Future<void> connectionAfter(int before) async {
    final deadline = Stopwatch()..start();
    while (await connections() <= before) {
      if (deadline.elapsed > const Duration(seconds: 15)) {
        throw StateError(
          'the core never connected to the mock EventSub endpoint',
        );
      }
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
  }

  void shutdown() => _control.send(['shutdown']);
}

Future<void> _mockMain(SendPort ready) async {
  final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
  final sockets = <WebSocket>[];
  final control = ReceivePort();
  var sent = 0, issued = 0, devicePolls = 0, welcomes = 0, accepted = 0;
  Timer? sender;

  Map<String, Object?> tokens() {
    issued++;
    return {
      'access_token': 'access-$issued-bench',
      'refresh_token': 'refresh-$issued-bench',
      'expires_in': 14400,
      'scope': const ['user:read:chat', 'user:write:chat', 'user:read:follows'],
      'token_type': 'bearer',
    };
  }

  Future<void> reply(HttpResponse response, int status, Object? body) async {
    response.statusCode = status;
    response.headers.contentType = ContentType.json;
    if (body != null) response.write(jsonEncode(body));
    await response.close();
  }

  Map<String, Object?> user(String id, String login, String name) => {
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

  Future<void> handle(HttpRequest request) async {
    final response = request.response;
    try {
      if (WebSocketTransformer.isUpgradeRequest(request)) {
        final socket = await WebSocketTransformer.upgrade(request);
        sockets.add(socket);
        accepted++;
        socket.listen(
          (_) {},
          onError: (Object _) {},
          onDone: () => sockets.remove(socket),
        );
        socket.add(
          jsonEncode({
            'metadata': {
              'message_id': 'welcome-${welcomes++}',
              'message_type': 'session_welcome',
            },
            'payload': {
              'session': {
                'id': 'sess-${sockets.length}',
                'status': 'connected',
                'keepalive_timeout_seconds': 120,
                'reconnect_url': null,
              },
            },
          }),
        );
        return;
      }
      final body = await utf8.decoder.bind(request).join();
      switch ('${request.method} ${request.uri.path}') {
        case 'POST /oauth2/device':
          // Every sign-in starts from the same state: its first poll is pending, the next one
          // authorizes. The counter belongs to the mock and outlives every session of the run,
          // so without this reset only the first sign-in would ever see a pending poll.
          devicePolls = 0;
          return await reply(response, 200, {
            'device_code': 'device-code-bench',
            'user_code': 'ABCDEFGH',
            'verification_uri':
                'https://www.twitch.tv/activate?device-code=ABCDEFGH',
            'expires_in': 600,
            'interval': 1,
          });
        case 'POST /oauth2/token':
          final grant = Uri.splitQueryString(body)['grant_type'];
          if (grant == 'refresh_token' || grant == 'authorization_code') {
            return await reply(response, 200, tokens());
          }
          devicePolls++;
          if (devicePolls <= 1) {
            return await reply(response, 400, {
              'status': 400,
              'message': 'authorization_pending',
            });
          }
          return await reply(response, 200, tokens());
        case 'GET /oauth2/validate':
          return await reply(response, 200, {
            'client_id': 'benchclient',
            'login': 'viewer',
            'user_id': '42',
            'scopes': const [
              'user:read:chat',
              'user:write:chat',
              'user:read:follows',
            ],
            'expires_in': 3600,
          });
        case 'POST /oauth2/revoke':
          return await reply(response, 200, null);
        case 'GET /helix/users':
          final logins = request.uri.queryParametersAll['login'];
          return await reply(response, 200, {
            'data': [
              if (logins == null)
                user('42', 'viewer', 'Viewer')
              else
                for (final login in logins.map((l) => l.toLowerCase()))
                  if (login == 'somechannel') user('100', login, 'SomeChannel'),
            ],
          });
        case 'POST /helix/eventsub/subscriptions':
          final created = (jsonDecode(body) as Map).cast<String, dynamic>();
          final type = created['type'] as String;
          return await reply(response, 202, {
            'data': [
              {'id': 'sub-$type', 'type': type, 'status': 'enabled'},
            ],
          });
        default:
          return await reply(response, 404, {
            'status': 404,
            'message': 'no route',
          });
      }
    } on Object {
      try {
        await response.close();
      } on Object {
        // connection already gone
      }
    }
  }

  server.listen(handle);

  // A keepalive every 10 s, like Twitch: a run longer than the announced timeout (120 s) must
  // not make the core reconnect in the middle of a measurement.
  Timer.periodic(const Duration(seconds: 10), (_) {
    final frame = jsonEncode({
      'metadata': {
        'message_id': 'keepalive-${welcomes++}',
        'message_type': 'session_keepalive',
      },
      'payload': <String, Object?>{},
    });
    for (final socket in List<WebSocket>.of(sockets)) {
      socket.add(frame);
    }
  });

  void startLoad(int rate, int onMs, int offMs, int totalUs, int seed) {
    sender?.cancel();
    final clock = Stopwatch()..start();
    var sentInLoad = 0;
    sender = Timer.periodic(const Duration(milliseconds: 1), (timer) {
      final elapsed = clock.elapsedMicroseconds;
      if (sockets.isEmpty) return;
      final target = _due(
        rate,
        onMs,
        offMs,
        elapsed > totalUs ? totalUs : elapsed,
      );
      final socket = sockets.last;
      while (sentInLoad < target) {
        final seq = sent++;
        sentInLoad++;
        final text = _corpus[_mix(seed + seq) % _corpus.length];
        socket.add(jsonEncode(_chat(seq, _wallUs(), text)));
      }
      if (elapsed > totalUs) timer.cancel();
    });
  }

  control.listen((Object? message) {
    final command = message! as List<Object?>;
    switch (command[0]) {
      case 'load':
        startLoad(
          command[1]! as int,
          command[2]! as int,
          command[3]! as int,
          command[4]! as int,
          command[5]! as int,
        );
      case 'stop':
        sender?.cancel();
      case 'sent':
        (command[1]! as SendPort).send(sent);
      case 'sockets':
        (command[1]! as SendPort).send(sockets.length);
      case 'connections':
        (command[1]! as SendPort).send(accepted);
      case 'shutdown':
        sender?.cancel();
        unawaited(server.close(force: true));
        control.close();
    }
  });
  ready.send([server.port, control.sendPort]);
}

// ================================================================================ sessions

const Map<String, Object?> _baseConfig = {
  'op': 'configure',
  'clientId': 'benchclient',
  'allowLocalOverrides': true,
  'directPlaybackEnabled': false,
  'deviceMinPollMs': 0,
};

/// Signs in through the mock and joins the channel on a fresh handle.
Future<Pointer<Void>> _openSession(
  _Native native,
  _Mock mock,
  int window,
) async {
  final handle = native.open();
  if (handle == nullptr) throw StateError('ftw_open returned null');
  native.ok(handle, {
    ..._baseConfig,
    'oauthBaseUrl': '${mock.base}/oauth2',
    'helixBaseUrl': '${mock.base}/helix',
    'eventsubUrl': mock.wsUrl,
    'batchWindowMs': window,
  });
  native.ok(handle, {
    'op': 'oauth_device_start',
    'scopes': const ['user:read:chat', 'user:write:chat', 'user:read:follows'],
  });
  native.ok(handle, {'op': 'oauth_device_poll'});
  native.ok(handle, {'op': 'oauth_device_poll'});
  final connectionsBefore = await mock.connections();
  native.ok(handle, {'op': 'chat_join', 'channel': 'somechannel'});
  // The WebSocket connects in the background: wait for a NEW connection at the mock.
  await mock.connectionAfter(connectionsBefore);
  // Give the subscription handshake a moment so the first message is not racing it.
  await Future<void>.delayed(const Duration(milliseconds: 300));
  return handle;
}

// ================================================================================ raw cells

/// The Dart side of the raw path: poll `ftw_poll_events` on a timer, like `TwitchClient`
/// does, with a fixed interval (`intervalMs > 0`) or the core's `nextPollMs` hint (`0`).
final class _RawPoller {
  _RawPoller(this.native, this.handle, this.intervalMs);

  final _Native native;
  final Pointer<Void> handle;
  final int intervalMs;

  bool recording = false;
  bool _stopped = false;
  Timer? _timer;
  final List<int> ffiUs = [],
      copyUs = [],
      decodeUs = [],
      totalUs = [],
      e2eUs = [];
  int polls = 0, emptyPolls = 0, received = 0, receivedInWindow = 0;
  Map<String, dynamic>? firstMetrics, lastMetrics;

  void start() => _schedule(1);

  void _schedule(int ms) {
    if (_stopped) return;
    _timer = Timer(Duration(milliseconds: ms), _tick);
  }

  void _tick() {
    if (_stopped) return;
    polls++;
    final clock = Stopwatch()..start();
    final pointer = native.poll(handle, 64);
    final t1 = clock.elapsedMicroseconds;
    var text = '{}';
    if (pointer != nullptr) {
      text = pointer.toDartString();
      native.free(pointer);
    }
    final t2 = clock.elapsedMicroseconds;
    final poll = jsonDecode(text) as Map<String, dynamic>;
    final t3 = clock.elapsedMicroseconds;
    final nowUs = _wallUs();
    final events = (poll['events'] as List<dynamic>? ?? const <dynamic>[]);
    final metrics = poll['metrics'];
    if (metrics is Map<String, dynamic>) {
      firstMetrics ??= metrics;
      lastMetrics = metrics;
    }
    var delivered = 0;
    for (final event in events) {
      if (event is! Map<String, dynamic> || event['type'] != 'chatBatch')
        continue;
      for (final item
          in (event['items'] as List<dynamic>? ?? const <dynamic>[])) {
        if (item is! Map<String, dynamic> || item['kind'] != 'message')
          continue;
        delivered++;
        if (!recording) continue;
        final id = item['id'];
        if (id is String) {
          final sendUs = int.tryParse(id.substring(id.lastIndexOf('_') + 1));
          if (sendUs != null) e2eUs.add(nowUs - sendUs);
        }
      }
    }
    received += delivered;
    if (events.isEmpty) emptyPolls++;
    if (recording) {
      receivedInWindow += delivered;
      ffiUs.add(t1);
      copyUs.add(t2 - t1);
      decodeUs.add(t3 - t2);
      totalUs.add(t3);
    }
    final hint = (poll['nextPollMs'] as num?)?.toInt() ?? 33;
    _schedule(intervalMs > 0 ? intervalMs : _clampInt(hint, 1, 1000));
  }

  void stop() {
    _stopped = true;
    _timer?.cancel();
  }
}

int _metric(Map<String, dynamic>? metrics, String key) =>
    (metrics?[key] as num?)?.toInt() ?? 0;

Map<String, Object?> _cellResult({
  required String mode,
  required String transport,
  required String activeTransport,
  required String load,
  required int rate,
  required int window,
  required int interval,
  required double seconds,
  required int sent,
  required int received,
  required int receivedInWindow,
  required Map<String, dynamic>? first,
  required Map<String, dynamic>? last,
  required List<int> e2e,
  required List<int> ffi,
  required List<int> copy,
  required List<int> decode,
  required List<int> total,
  required int polls,
  required int emptyPolls,
  required int windowUs,
  required _Proc before,
  required _Proc cpu0,
  required _Proc cpu1,
  required _Proc after,
  required _Peak peak,
  required int threadsAfter,
  required _Heap? heap,
  Map<String, Object?> extra = const {},
}) {
  final user = cpu1.userMs - cpu0.userMs;
  final sys = cpu1.sysMs - cpu0.sysMs;
  final dropped =
      _metric(last, 'droppedMessages') - _metric(first, 'droppedMessages');
  final windowSeconds = windowUs / 1e6;
  return {
    'mode': mode,
    'transport': transport,
    'active_event_transport': activeTransport,
    'load': load,
    'rate': rate,
    'batch_window_ms': window,
    'dart_interval_ms': interval,
    'seconds': seconds,
    'window_seconds': windowSeconds,
    'sent': sent,
    'received': received,
    'received_per_s': windowSeconds > 0
        ? receivedInWindow / windowSeconds
        : 0.0,
    'dropped_messages': dropped,
    'resync_epochs':
        _metric(last, 'resyncEpochs') - _metric(first, 'resyncEpochs'),
    'max_queue_depth': _metric(last, 'maxQueueDepth'),
    'unaccounted': sent - received - dropped,
    'e2e_us': _summarize(e2e),
    'ffi_us': _summarize(ffi),
    'copy_us': _summarize(copy),
    'decode_us': _summarize(decode),
    'dart_poll_us': _summarize(total),
    'polls': polls,
    'empty_polls': emptyPolls,
    'polls_per_s': windowSeconds > 0 ? polls / windowSeconds : 0.0,
    'cpu_user_ms': user,
    'cpu_sys_ms': sys,
    'cpu_pct': windowSeconds > 0
        ? (user + sys) / (windowSeconds * 1000) * 100
        : 0.0,
    'rss_kb_before': before.rssKb,
    'rss_kb_after': after.rssKb,
    'rss_peak_kb': peak.rssKb,
    'pss_kb': after.pssKb,
    'os_threads_baseline': before.threads,
    'os_threads_peak': peak.threads,
    'os_threads_after': threadsAfter,
    if (heap != null) ...heap.peak,
    ...extra,
  };
}

Future<Map<String, Object?>> _rawCell({
  required _Native native,
  required _Mock mock,
  required Pointer<Void> handle,
  required String load,
  required int rate,
  required int window,
  required int interval,
  required double seconds,
  required int seed,
  required _Heap? heap,
}) async {
  native.ok(handle, {'op': 'configure', 'batchWindowMs': window});
  final warmup = load == 'idle' ? 0.3 : 0.5;
  final poller = _RawPoller(native, handle, interval);
  final before = _proc();
  final peak = _Peak()..start();
  Timer? heapTimer;
  if (heap != null) {
    heapTimer = Timer.periodic(const Duration(milliseconds: 250), (_) {
      unawaited(heap.sample().then((_) {}, onError: (Object _) {}));
    });
  }
  final sentBefore = await mock.sent();
  poller.start();
  if (load != 'idle') {
    mock.load(
      rate,
      load == 'burst' ? 100 : 0,
      load == 'burst' ? 400 : 0,
      seconds + warmup,
      seed,
    );
  }
  await Future<void>.delayed(Duration(milliseconds: (warmup * 1000).round()));
  poller.recording = true;
  final cpu0 = _proc();
  final sentAtStart = await mock.sent();
  final startUs = _wallUs();
  await Future<void>.delayed(Duration(milliseconds: (seconds * 1000).round()));
  final windowUs = _wallUs() - startUs;
  final cpu1 = _proc();
  poller.recording = false;
  mock.stop();
  final sentTotal = await mock.sent();
  // Let the pipeline drain: everything sent is either received or counted as dropped.
  final drain = Stopwatch()..start();
  while (drain.elapsed < const Duration(seconds: 4)) {
    final dropped =
        _metric(poller.lastMetrics, 'droppedMessages') -
        _metric(poller.firstMetrics, 'droppedMessages');
    if (poller.received + dropped >= sentTotal - sentBefore) break;
    await Future<void>.delayed(const Duration(milliseconds: 25));
  }
  poller.stop();
  peak.stop();
  heapTimer?.cancel();
  if (heap != null) {
    try {
      await heap.sample();
    } on Object {
      // best effort
    }
  }
  final after = _proc();
  return _cellResult(
    mode: 'raw',
    transport: _rawTransport,
    activeTransport: _rawTransport,
    load: load,
    rate: rate,
    window: window,
    interval: interval,
    seconds: seconds,
    sent: sentTotal - sentBefore,
    received: poller.received,
    receivedInWindow: poller.receivedInWindow,
    first: poller.firstMetrics,
    last: poller.lastMetrics,
    e2e: poller.e2eUs,
    ffi: poller.ffiUs,
    copy: poller.copyUs,
    decode: poller.decodeUs,
    total: poller.totalUs,
    polls: poller.polls,
    emptyPolls: poller.emptyPolls,
    windowUs: windowUs,
    before: before,
    cpu0: cpu0,
    cpu1: cpu1,
    after: after,
    peak: peak,
    threadsAfter: _proc().threads,
    heap: heap,
  )..['sent_in_window'] = sentTotal - sentAtStart;
}

// ============================================================================ client cells

final class _MemoryVault implements TwitchVault {
  String? value;

  @override
  Future<String?> read() async => value;

  @override
  Future<void> write(String? next) async {
    value = next;
  }
}

/// Signs in through the device flow of the mock: polls until the login is authorized. How many
/// polls that takes is the mock's business (it answers the first one with `pending`), so this
/// neither assumes a count nor treats a refusal as progress.
Future<void> _completeDeviceLogin(TwitchClient client) async {
  const maxPolls = 10;
  for (var attempt = 0; attempt < maxPolls; attempt++) {
    final poll = await client.pollDeviceLogin();
    switch (poll.status) {
      case DeviceAuthStatus.authorized:
        return;
      case DeviceAuthStatus.pending:
      case DeviceAuthStatus.slowDown:
        await Future<void>.delayed(const Duration(milliseconds: 25));
      case DeviceAuthStatus.denied:
      case DeviceAuthStatus.expired:
        throw StateError('device login ${poll.status.name}');
    }
  }
  throw StateError('device login not authorized after $maxPolls polls');
}

/// The unmodified production client (`TwitchClient`) on the event [transport] asked for: worker
/// isolate, then either the coalesced `DartPort` wakeup and `FTB1` frames (`dartPortBinary`) or
/// the `nextPollMs` timer and JSON (`timerJsonFallback`), decoding into the production models.
Future<List<Map<String, Object?>>> _clientCells({
  required String libPath,
  required _Mock mock,
  required int window,
  required TwitchEventTransport transport,
  required List<(String, int)> loads,
  required double idleSeconds,
  required double loadSeconds,
  required int seed,
  required _Heap? heap,
}) async {
  final client = TwitchClient(
    vault: _MemoryVault(),
    clientId: 'benchclient',
    libraryPath: libPath,
    allowLocalOverrides: true,
    oauthBaseUrl: '${mock.base}/oauth2',
    helixBaseUrl: '${mock.base}/helix',
    eventsubUrl: mock.wsUrl,
    eventTransport: transport,
    options: {'batchWindowMs': window, 'deviceMinPollMs': 0},
  );
  final out = <Map<String, Object?>>[];
  var recording = false;
  var received = 0, receivedInWindow = 0, batches = 0;
  final e2e = <int>[];
  final subscription = client.chatBatches.listen((batch) {
    final nowUs = _wallUs();
    batches++;
    for (final item in batch.items) {
      if (item is! ChatMessageItem) continue;
      received++;
      if (!recording) continue;
      receivedInWindow++;
      final id = item.message.id;
      final sendUs = int.tryParse(id.substring(id.lastIndexOf('_') + 1));
      if (sendUs != null) e2e.add(nowUs - sendUs);
    }
  });
  try {
    await client.initialize();
    await client.startDeviceLogin();
    await _completeDeviceLogin(client);
    final connectionsBefore = await mock.connections();
    await client.joinChat('somechannel');
    await mock.connectionAfter(connectionsBefore);
    await Future<void>.delayed(const Duration(milliseconds: 300));
    for (final (load, rate) in loads) {
      final seconds = load == 'idle' ? idleSeconds : loadSeconds;
      final warmup = load == 'idle' ? 0.3 : 0.5;
      received = 0;
      receivedInWindow = 0;
      batches = 0;
      e2e.clear();
      final before = _proc();
      final peak = _Peak()..start();
      // The core's counters are cumulative for the session: each cell reports the delta. So are
      // the client's own (they stay at zero on the timer lane).
      final binaryPollsBefore = client.binaryPolls;
      final wakeupsBefore = client.wakeupsHandled;
      final staleBefore = client.staleWakeupsIgnored;
      final decodeFailuresBefore = client.binaryDecodeFailures;
      final metricsBefore = await client.chatMetrics();
      final sentBefore = await mock.sent();
      if (load != 'idle') {
        mock.load(
          rate,
          load == 'burst' ? 100 : 0,
          load == 'burst' ? 400 : 0,
          seconds + warmup,
          seed,
        );
      }
      await Future<void>.delayed(
        Duration(milliseconds: (warmup * 1000).round()),
      );
      recording = true;
      final cpu0 = _proc();
      final startUs = _wallUs();
      await Future<void>.delayed(
        Duration(milliseconds: (seconds * 1000).round()),
      );
      final windowUs = _wallUs() - startUs;
      final cpu1 = _proc();
      recording = false;
      mock.stop();
      final sentTotal = (await mock.sent()) - sentBefore;
      final drain = Stopwatch()..start();
      var metricsAfter = metricsBefore;
      while (drain.elapsed < const Duration(seconds: 4)) {
        metricsAfter = await client.chatMetrics();
        final dropped =
            metricsAfter.droppedMessages - metricsBefore.droppedMessages;
        if (received + dropped >= sentTotal) break;
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
      peak.stop();
      if (heap != null) {
        try {
          await heap.sample();
        } on Object {
          // best effort
        }
      }
      out.add(
        _cellResult(
          mode: 'client',
          transport: transport.name,
          activeTransport: client.activeEventTransport.name,
          load: load,
          rate: rate,
          window: window,
          interval: 0,
          seconds: seconds,
          sent: sentTotal,
          received: received,
          receivedInWindow: receivedInWindow,
          first: {
            'droppedMessages': metricsBefore.droppedMessages,
            'resyncEpochs': metricsBefore.resyncEpochs,
          },
          last: {
            'droppedMessages': metricsAfter.droppedMessages,
            'resyncEpochs': metricsAfter.resyncEpochs,
            'maxQueueDepth': metricsAfter.maxQueueDepth,
          },
          e2e: e2e,
          ffi: const [],
          copy: const [],
          decode: const [],
          total: const [],
          polls: batches,
          emptyPolls: 0,
          windowUs: windowUs,
          before: before,
          cpu0: cpu0,
          cpu1: cpu1,
          after: _proc(),
          peak: peak,
          threadsAfter: _proc().threads,
          heap: heap,
          extra: {
            'batches': batches,
            'negotiated_abi': client.negotiatedAbi,
            'binary_polls': client.binaryPolls - binaryPollsBefore,
            'wakeups_handled': client.wakeupsHandled - wakeupsBefore,
            'stale_wakeups_ignored': client.staleWakeupsIgnored - staleBefore,
            'binary_decode_failures':
                client.binaryDecodeFailures - decodeFailuresBefore,
          },
        ),
      );
    }
  } finally {
    await subscription.cancel();
    await client.dispose();
  }
  return out;
}

// ============================================================================= open / close

/// `ftw_open` on the main isolate: cold = first call of a fresh process (one sample per child
/// process), warm = repeated open/close in this process.
Future<Map<String, Object?>> _openCosts(
  String libPath,
  int coldRuns,
  int warmOpens,
) async {
  final cold = <int>[];
  final dlopen = <int>[];
  final script = Platform.script.path.endsWith('.dart')
      ? [Platform.script.toFilePath()]
      : <String>[];
  for (var i = 0; i < coldRuns; i++) {
    final result = await Process.run(Platform.resolvedExecutable, [
      ...script,
      '--cold-probe',
      'true',
      '--lib',
      libPath,
    ]);
    for (final line in const LineSplitter().convert('${result.stdout}')) {
      if (line.startsWith('COLD ')) {
        final parts = line.split(' ');
        dlopen.add(int.parse(parts[1]));
        cold.add(int.parse(parts[2]));
      }
    }
  }
  final native = _Native(libPath);
  final warm = <int>[];
  final close = <int>[];
  for (var i = 0; i < warmOpens; i++) {
    final clock = Stopwatch()..start();
    final handle = native.open();
    warm.add(clock.elapsedMicroseconds);
    clock.reset();
    native.close(handle);
    close.add(clock.elapsedMicroseconds);
  }
  return {
    'cold_runs': coldRuns,
    'dlopen_us': _summarize(dlopen),
    'ftw_open_cold_us': _summarize(cold),
    'ftw_open_warm_us': _summarize(warm),
    'ftw_close_warm_us': _summarize(close),
  };
}

/// Child process of [_openCosts]: prints `COLD <dlopen_us> <open_us>`.
int _coldProbe(Map<String, String> options) {
  final clock = Stopwatch()..start();
  final native = _Native(options['lib']!);
  final dlopen = clock.elapsedMicroseconds;
  clock.reset();
  final handle = native.open();
  final open = clock.elapsedMicroseconds;
  native.close(handle);
  stdout.writeln('COLD $dlopen $open');
  return 0;
}

// ===================================================================================== CSV

String _csv(List<Map<String, Object?>> rows) {
  final flat = <Map<String, Object?>>[];
  for (final row in rows) {
    final f = <String, Object?>{};
    for (final entry in row.entries) {
      final v = entry.value;
      if (v is Map) {
        for (final sub in v.entries) {
          f['${entry.key}_${sub.key}'] = sub.value;
        }
      } else if (v is! List) {
        f[entry.key] = v;
      }
    }
    flat.add(f);
  }
  final columns = <String>[];
  for (final row in flat) {
    for (final key in row.keys) {
      if (!columns.contains(key)) columns.add(key);
    }
  }
  String cell(Object? v) {
    final text = v == null ? '' : '$v';
    return text.contains(RegExp(r'[",\n]'))
        ? '"${text.replaceAll('"', '""')}"'
        : text;
  }

  final out = StringBuffer()..writeln(columns.map(cell).join(','));
  for (final row in flat) {
    out.writeln(columns.map((k) => cell(row[k])).join(','));
  }
  return out.toString();
}

void _write(Directory out, String name, Object? json) => File(
  '${out.path}/$name',
).writeAsStringSync(const JsonEncoder.withIndent('  ').convert(json));

// ==================================================================================== soak

/// Long sustained run at 100 msg/s: RSS and thread samples every 5 s, to spot a leak.
Future<Map<String, Object?>> _soak({
  required _Native native,
  required _Mock mock,
  required Pointer<Void> handle,
  required double seconds,
  required int seed,
}) async {
  native.ok(handle, {'op': 'configure', 'batchWindowMs': 33});
  final poller = _RawPoller(native, handle, 33)..recording = true;
  poller.start();
  mock.load(100, 0, 0, seconds + 1, seed);
  final series = <Map<String, Object?>>[];
  final clock = Stopwatch()..start();
  while (clock.elapsed.inMilliseconds < seconds * 1000) {
    await Future<void>.delayed(const Duration(seconds: 5));
    final p = _proc();
    series.add({
      't_s': clock.elapsed.inSeconds,
      'rss_kb': p.rssKb,
      'pss_kb': p.pssKb,
      'threads': p.threads,
      'received': poller.received,
    });
  }
  mock.stop();
  poller.stop();
  double meanOf(Iterable<Map<String, Object?>> rows) => rows.isEmpty
      ? 0
      : rows.map((r) => r['rss_kb']! as int).reduce((a, b) => a + b) /
            rows.length;
  final quarter = _clampInt((series.length / 4).ceil(), 1, series.length);
  final head = meanOf(series.take(quarter));
  final tail = meanOf(series.skip(series.length - quarter));
  final minutes = seconds / 60;
  return {
    'seconds': seconds,
    'samples': series,
    'rss_first_quartile_kb': head,
    'rss_last_quartile_kb': tail,
    'rss_slope_kb_per_min': minutes > 0 ? (tail - head) / minutes : 0.0,
    'received': poller.received,
    'e2e_us': _summarize(poller.e2eUs),
  };
}

// =================================================================================== main

Future<void> main(List<String> args) async {
  final options = _parseOptions(args);
  if (options.containsKey('cold-probe')) {
    exit(_coldProbe(options));
  }
  final libPath = options['lib'];
  if (libPath == null || !File(libPath).existsSync()) {
    stderr.writeln(
      'usage: bench_bridge --lib <libfushi_twitch> [--out dir] [options]',
    );
    exitCode = 64;
    return;
  }
  final quick = options.containsKey('quick');
  final out = Directory(options['out'] ?? 'bench_bridge_out')
    ..createSync(recursive: true);
  final idleSeconds = double.tryParse(options['idle-seconds'] ?? '') ?? 60;
  final loadSeconds = double.tryParse(options['load-seconds'] ?? '') ?? 4;
  final soakSeconds = double.tryParse(options['soak-seconds'] ?? '') ?? 0;
  final intervals = _intList(
    options['intervals'],
    quick ? [33] : [16, 33, 50, 100],
  );
  final windows = _intList(options['windows'], quick ? [33] : [16, 33, 50]);
  final rates = _intList(
    options['rates'],
    quick ? [100, 1000] : [10, 50, 100, 250, 500, 1000],
  );
  final transports = _transportList(options['transports']);
  // The client cells: idle, then 100 / 500 / 1000 msg/s (those this run's rates contain),
  // sustained and bursty. A run whose rates share none of them still gets its highest rate.
  final clientRates = [
    for (final rate in const [100, 500, 1000])
      if (rates.contains(rate)) rate,
  ];
  final clientLoads = <(String, int)>[
    ('idle', 0),
    for (final rate in clientRates.isEmpty ? [rates.last] : clientRates) ...[
      ('sustained', rate),
      ('burst', rate),
    ],
  ];
  final seed = _seed();
  stderr.writeln(
    'bench_bridge: seed=0x${seed.toRadixString(16)} lib=$libPath out=${out.path}',
  );

  final heap = await _Heap.connect();
  stderr.writeln(
    heap == null
        ? 'VM service not available: Dart heap columns are omitted'
        : 'VM service connected: Dart heap sampled',
  );
  final meta = <String, Object?>{
    'seed': seed,
    'lib': libPath,
    'lib_bytes': File(libPath).lengthSync(),
    'dart': Platform.version,
    'os': Platform.operatingSystemVersion,
    'cpus': Platform.numberOfProcessors,
    'aot': !Platform.script.path.endsWith('.dart'),
    'vm_service': heap != null,
    'intervals': intervals,
    'windows': windows,
    'rates': rates,
    'raw_transport': _rawTransport,
    'client_transports': [for (final t in transports) t.name],
    'client_loads': [for (final (load, rate) in clientLoads) '$load/$rate'],
    'idle_seconds': idleSeconds,
    'load_seconds': loadSeconds,
  };

  // ---- ftw_open / ftw_close
  final openCosts = await _openCosts(
    libPath,
    int.tryParse(options['cold-runs'] ?? '') ?? (quick ? 5 : 15),
    int.tryParse(options['warm-opens'] ?? '') ?? (quick ? 50 : 200),
  );
  _write(out, 'ftw_open.json', {'meta': meta, ...openCosts});
  stderr.writeln('ftw_open: ${jsonEncode(openCosts['ftw_open_warm_us'])}');

  // ---- raw matrix (one signed-in handle, the batching window is reconfigured per cell)
  final native = _Native(libPath);
  final mock = await _Mock.start();
  final cells = <Map<String, Object?>>[];
  final loads = <(String, int)>[
    ('idle', 0),
    for (final rate in rates) ...[('sustained', rate), ('burst', rate)],
  ];
  var failures = 0;
  Pointer<Void>? handle;
  try {
    handle = await _openSession(native, mock, windows.first);
    for (final window in windows) {
      for (final interval in intervals) {
        for (final (load, rate) in loads) {
          final seconds = load == 'idle' ? idleSeconds : loadSeconds;
          try {
            cells.add(
              await _rawCell(
                native: native,
                mock: mock,
                handle: handle,
                load: load,
                rate: rate,
                window: window,
                interval: interval,
                seconds: seconds,
                seed: seed,
                heap: heap,
              ),
            );
          } on Object catch (error) {
            failures++;
            cells.add({
              'mode': 'raw',
              'transport': _rawTransport,
              'load': load,
              'rate': rate,
              'batch_window_ms': window,
              'dart_interval_ms': interval,
              'error': '$error',
            });
            stderr.writeln(
              'raw cell failed ($load $rate w$window i$interval): $error',
            );
          }
          _write(out, 'bridge_cells.json', {'meta': meta, 'cells': cells});
        }
      }
    }
    if (soakSeconds > 0) {
      _write(out, 'soak.json', {
        'meta': meta,
        ...await _soak(
          native: native,
          mock: mock,
          handle: handle,
          seconds: soakSeconds,
          seed: seed,
        ),
      });
    }
  } on Object catch (error) {
    failures++;
    stderr.writeln('raw matrix aborted: $error');
    cells.add({'mode': 'raw', 'transport': _rawTransport, 'error': '$error'});
  } finally {
    if (handle != null) native.close(handle);
  }

  // ---- unmodified production client, once per event transport
  if (!options.containsKey('skip-client')) {
    for (final window in windows) {
      for (final transport in transports) {
        try {
          final rows = await _clientCells(
            libPath: libPath,
            mock: mock,
            window: window,
            transport: transport,
            loads: clientLoads,
            idleSeconds: idleSeconds,
            loadSeconds: loadSeconds,
            seed: seed,
            heap: heap,
          );
          // A comparison of transports means nothing if a cell quietly ran another one (for
          // example after the binary lane fell back to JSON), or if a required binary lane
          // stopped after a rejected frame (it keeps reporting `dartPortBinary`, and the
          // frames that followed were never read).
          for (final row in rows) {
            if (row['active_event_transport'] != transport.name) {
              failures++;
              stderr.writeln(
                'client cell ${row['load']} ${row['rate']} w$window asked for '
                '${transport.name} but ran ${row['active_event_transport']}',
              );
            }
            final rejected = row['binary_decode_failures'];
            if (rejected is int && rejected != 0) {
              failures++;
              stderr.writeln(
                'client cell ${row['load']} ${row['rate']} w$window '
                '(${transport.name}) rejected $rejected binary frame(s)',
              );
            }
          }
          cells.addAll(rows);
        } on Object catch (error) {
          failures++;
          cells.add({
            'mode': 'client',
            'transport': transport.name,
            'batch_window_ms': window,
            'error': '$error',
          });
          stderr.writeln(
            'client cells failed (window $window, ${transport.name}): $error',
          );
        }
        _write(out, 'bridge_cells.json', {'meta': meta, 'cells': cells});
      }
    }
  }
  mock.shutdown();
  File('${out.path}/bridge_cells.csv').writeAsStringSync(_csv(cells));
  _write(out, 'bridge_cells.json', {
    'meta': meta,
    'failures': failures,
    'cells': cells,
  });
  stderr.writeln('bench_bridge: ${cells.length} cells, $failures failure(s)');
  exit(failures == 0 ? 0 : 1);
}
