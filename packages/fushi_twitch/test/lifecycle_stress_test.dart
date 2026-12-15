/// Lifecycle, crash-recovery and saturation tests for the native bridge.
///
/// Gated by `FUSHI_TWITCH_LIBRARY` (the library built by the native CI job).
/// Everything talks to a localhost mock; nothing leaves the machine and no
/// credential is real. The random choices come from `FUSHI_TWITCH_SEED`
/// (printed at start, default fixed) so a failing run can be replayed.
/// `FUSHI_TWITCH_STRESS_ITERS` sets the number of reopen cycles (default 100;
/// the scheduled heavy job uses 1000). `FUSHI_TWITCH_AUDIT_BUILD=1` marks a
/// library built with `--features ffi-audit`: the audit counters are then
/// checked for leaks, otherwise the audit commands must be absent.
/// `FUSHI_TWITCH_CRASH_STRESS_ITERS` sets the number of crash and recovery
/// cycles of the crash stress test (default 20, or 50 with an audit build).
@Timeout(Duration(minutes: 10))
library;

import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:math';

import 'package:ffi/ffi.dart';
import 'package:fushi_twitch/fushi_twitch.dart';
import 'package:test/test.dart';

final String? _library = Platform.environment['FUSHI_TWITCH_LIBRARY'];
final Object _skip = _library == null
    ? 'Native integration job supplies the release library'
    : false;
final bool _auditBuild =
    Platform.environment['FUSHI_TWITCH_AUDIT_BUILD'] == '1';
final int _seed =
    int.tryParse(Platform.environment['FUSHI_TWITCH_SEED'] ?? '') ??
    0x5EEDCAFE20260115;

/// `ws://127.0.0.1:<port>/ws` of `twitch event websocket start-server`
/// (twitch-cli), set by the twitch-validation workflow only.
final String? _cliUrl = Platform.environment['FUSHI_TWITCH_CLI_WS_URL'];
final int _iterations =
    int.tryParse(Platform.environment['FUSHI_TWITCH_STRESS_ITERS'] ?? '') ??
    100;
final int _crashIterations =
    int.tryParse(
      Platform.environment['FUSHI_TWITCH_CRASH_STRESS_ITERS'] ?? '',
    ) ??
    (_auditBuild ? 50 : 20);

void main() {
  setUpAll(() {
    print(
      'FUSHI_TWITCH_SEED=0x${_seed.toRadixString(16)} '
      'FUSHI_TWITCH_STRESS_ITERS=$_iterations '
      'FUSHI_TWITCH_CRASH_STRESS_ITERS=$_crashIterations '
      'FUSHI_TWITCH_AUDIT_BUILD=${_auditBuild ? 1 : 0}',
    );
  });

  test('no ftw_* lookup in the bridge is marked isLeaf', () {
    // A leaf call cannot be interrupted at a safepoint and `ftw_call` can run
    // for seconds: the bridge must never opt in.
    final source = File('lib/src/bridge.dart').readAsStringSync();
    expect(RegExp(r'isLeaf\s*:\s*true').hasMatch(source), isFalse);
  });

  group('lifecycle', skip: _skip, () {
    test(
      'dispose is idempotent: concurrent and repeated calls share one teardown',
      () async {
        final env = await _Env.start();
        final client = env.client();
        addTearDown(client.dispose);
        expect(client.bridgeState, BridgeLifecycleState.idle);
        await client.initialize();
        expect(client.bridgeState, BridgeLifecycleState.open);
        expect(client.workerId, greaterThan(0));
        expect(client.teardownConfirmed, isFalse, reason: 'the handle is open');

        final first = client.dispose();
        final calls = [first, for (var i = 0; i < 16; i++) client.dispose()];
        expect(calls.every((call) => identical(call, first)), isTrue);
        await Future.wait(calls);
        for (var i = 0; i < 50; i++) {
          await client.dispose();
        }

        expect(client.bridgeState, BridgeLifecycleState.closed);
        expect(client.teardownConfirmed, isTrue);
        expect(client.closeTimedOut, isFalse);
        expect(client.workerCrashed, isFalse);
        expect(client.workerId, 0);
        await client.whenWorkerTerminated.timeout(const Duration(seconds: 10));
        expect(await client.workerExitedCleanly, isTrue);
        expect((await _fails(client.currentUser())).code, 'closed');
      },
    );

    test('disposing a client that never started closes it cleanly', () async {
      final env = await _Env.start();
      final client = env.client();
      await client.dispose();
      expect(client.bridgeState, BridgeLifecycleState.closed);
      expect(client.teardownConfirmed, isTrue, reason: 'no handle existed');
      expect((await _fails(client.initialize())).code, 'closed');
      await client.whenWorkerTerminated;
    });

    test('dispose racing initialize leaves no open handle behind', () async {
      final env = await _Env.start();
      for (var i = 0; i < 5; i++) {
        final client = env.client();
        addTearDown(client.dispose);
        final init = client.initialize().then<Object?>(
          (_) => null,
          onError: (Object error) => error,
        );
        await client.dispose();
        final outcome = await init;
        if (outcome != null) {
          expect(
            outcome,
            isA<TwitchException>().having(
              (e) => e.code,
              'code',
              anyOf('closed', 'cancelled', 'not_ready'),
            ),
          );
        }
        expect(client.bridgeState, BridgeLifecycleState.closed);
        expect(client.teardownConfirmed, isTrue);
        expect(client.closeTimedOut, isFalse);
      }
    });

    test('closing the bridge underneath initialize never leaves an open handle '
        'and reports closed only after confirmation and exit', () async {
      final env = await _Env.start();
      final before = _auditBuild ? _auditStats() : null;
      for (final phase in const ['starting', 'open']) {
        for (var i = 0; i < 3; i++) {
          final client = env.client();
          addTearDown(client.dispose);
          final init = client.initialize().then<Object?>(
            (_) => null,
            onError: (Object error) => error,
          );
          // Close from outside the command queue while `initialize` is still
          // inside `start`: before the worker said hello, or after it did and
          // before `init` has been answered.
          if (phase == 'starting') {
            while (client.bridgeState == BridgeLifecycleState.idle) {
              await Future<void>.microtask(() {});
            }
          } else {
            await _until(
              () =>
                  client.bridgeState != BridgeLifecycleState.idle &&
                  client.bridgeState != BridgeLifecycleState.starting,
              reason: '$phase #$i bridge left starting',
            );
          }
          final closed = await client.debugCloseBridgeForTest().timeout(
            const Duration(seconds: 30),
          );
          // `teardownConfirmed` only turns on after BOTH the confirmation of
          // `ftw_close` and the exit of the worker isolate.
          expect(closed.closeTimedOut, isFalse, reason: '$phase #$i');
          expect(closed.terminated, isTrue, reason: '$phase #$i');
          expect(closed.teardownConfirmed, isTrue, reason: '$phase #$i');

          final outcome = await init.timeout(const Duration(seconds: 30));
          // Closing before the worker said hello always beats `initialize`; a
          // close that lands later may in principle find it already done.
          if (phase == 'starting' || outcome != null) {
            expect(
              outcome,
              isA<TwitchException>().having((e) => e.code, 'code', 'closed'),
              reason: '$phase #$i: initialize must lose to the close',
            );
          }
          await client.dispose();
          expect(client.teardownConfirmed, isTrue, reason: '$phase #$i');
          expect(client.closeTimedOut, isFalse, reason: '$phase #$i');
          expect(client.workerCrashed, isFalse, reason: '$phase #$i');
          expect(client.crashReclaimed, isFalse, reason: 'nothing crashed');
        }
      }
      if (before != null) {
        final after = _auditStats();
        expect(after['liveWorkers'], before['liveWorkers']);
        expect(after['liveCstrings'], before['liveCstrings']);
        expect(after['uncleanDrops'], before['uncleanDrops']);
      }
    });

    test('a command that ignores cancellation cannot hang dispose and the '
        'report stays honest', () async {
      final env = await _Env.start();
      final gate = Completer<void>();
      addTearDown(() {
        if (!gate.isCompleted) gate.complete();
      });
      final client = env.client(
        options: {'requestTimeoutMs': 60000, 'maxRetries': 0},
        grace: const Duration(milliseconds: 500),
      );
      addTearDown(client.dispose);
      final tap = _Tap(client);
      await client.initialize();

      // `oauth_device_start` is not cancellable (abandoning a credential
      // exchange half way is worse than finishing it), and the mock holds the
      // request, so the worker stays inside the native call.
      env.mock.deviceGate = gate;
      final login = _fails(client.startDeviceLogin());
      await _until(() => env.mock.stalled == 1, reason: 'request in flight');

      final watch = Stopwatch()..start();
      await client.dispose().timeout(const Duration(seconds: 15));
      watch.stop();
      expect(watch.elapsed, lessThan(const Duration(seconds: 8)));
      // Gave up waiting: that is reported, and nothing claims a free.
      expect(client.closeTimedOut, isTrue);
      expect(client.teardownConfirmed, isFalse);
      expect(client.bridgeState, BridgeLifecycleState.closing);
      expect(client.workerCrashed, isFalse);
      expect(
        tap.events.any(
          (e) => e.operation == 'worker' && e.error == 'close_timeout',
        ),
        isTrue,
      );
      expect((await login.timeout(const Duration(seconds: 5))).code, 'closed');

      // Once the core answers, the worker reaches its queued close, the late
      // confirmation settles the state and the isolate exits.
      gate.complete();
      await client.whenWorkerTerminated.timeout(const Duration(seconds: 30));
      expect(await client.workerExitedCleanly, isTrue);
      expect(client.bridgeState, BridgeLifecycleState.closed);
      expect(client.teardownConfirmed, isTrue);
      expect(client.closeTimedOut, isTrue, reason: 'history is not erased');
    });
  });

  group('crash recovery', skip: _skip, () {
    test(
      'a killed worker fails fast, stops polling and recovers on a new handle',
      () async {
        final env = await _Env.start();
        final before = _auditBuild ? _auditStats() : null;
        final client = env.client();
        addTearDown(client.dispose);
        final tap = _Tap(client);
        await client.initialize();
        await _signIn(client);
        final firstWorker = client.workerId;
        final session = await client.joinChat('somechannel');
        await _until(
          () => tap.sessions.any((e) => e.state == 'connected'),
          reason: 'connected',
        );
        final firstSocket = env.mock.sockets.single;
        firstSocket.add(jsonEncode(_chat('before', 'first life')));
        await _until(() => tap.messages.isNotEmpty, reason: 'first message');

        final terminated = client.debugTerminateWorkerForTest();
        // Issued after the kill and before the exit is seen: nobody can ever
        // answer it, so it has to fail with the crash and not hang.
        final pending = _fails(client.currentUser());
        await terminated.timeout(const Duration(seconds: 30));
        expect(
          (await pending.timeout(const Duration(seconds: 10))).code,
          'worker_crashed',
        );

        expect(client.bridgeState, BridgeLifecycleState.crashed);
        expect(client.workerCrashed, isTrue);
        // The crash is never masked: nobody confirmed a close and the worker did
        // not exit cleanly. The dead worker's handle was reclaimed all the same
        // (by token, from a throw-away isolate, once the exit was seen).
        expect(client.teardownConfirmed, isFalse);
        expect(await client.workerExitedCleanly, isFalse);
        expect(client.crashReclaimed, isTrue);
        expect(client.workerId, 0);
        expect(client.chatSession, isNull);
        expect(
          tap.events.any(
            (e) => e.operation == 'worker' && e.error == 'worker_crashed',
          ),
          isTrue,
        );
        final closed = tap.sessions.lastWhere((e) => e.state == 'closed');
        expect(closed.detail, 'worker_crashed');
        expect(closed.sessionId, session.sessionId);
        expect((await _fails(client.currentUser())).code, 'not_ready');

        // The reclaimed core dropped its EventSub connection: the old mock
        // socket really closes, and nothing is delivered from it any more.
        await _until(
          () =>
              firstSocket.closeCode != null ||
              firstSocket.readyState == WebSocket.closed,
          reason: 'the old EventSub socket to be closed by the reclaimed core',
        );
        final delivered = tap.batches.length;
        await Future<void>.delayed(const Duration(milliseconds: 400));
        expect(tap.batches.length, delivered);

        // Recovery: a new worker, a new native handle, no stale state.
        await client.initialize();
        expect(client.bridgeState, BridgeLifecycleState.open);
        expect(client.workerId, isNot(0));
        expect(client.workerId, isNot(firstWorker));
        expect(client.authenticated, isTrue, reason: 'restored from the vault');
        expect(client.workerCrashed, isTrue, reason: 'history is not erased');
        expect(
          client.teardownConfirmed,
          isFalse,
          reason: 'the crashed worker never confirmed its close',
        );
        expect(client.crashReclaimed, isTrue);

        final sockets = env.mock.sockets.length;
        await client.joinChat('otherchan');
        await _until(
          () => env.mock.sockets.length == sockets + 1,
          reason: 'new socket',
        );
        await _until(
          () => tap.sessions.where((e) => e.state == 'connected').length >= 2,
          reason: 'connected again',
        );
        env.mock.sockets.last.add(jsonEncode(_chat('fresh', 'second life')));
        await _until(
          () => tap.messages.any((m) => m.id == 'fresh'),
          reason: 'message from the new worker',
        );
        expect(tap.messages.map((m) => m.id), ['before', 'fresh']);
        expect(client.staleEventsDropped, 0);

        await client.dispose();
        expect(client.bridgeState, BridgeLifecycleState.closed);
        expect(client.closeTimedOut, isFalse);
        expect(
          client.teardownConfirmed,
          isFalse,
          reason: 'the crashed worker never confirmed its close',
        );
        expect(client.workerCrashed, isTrue);
        expect(client.crashReclaimed, isTrue);
        expect(await client.workerExitedCleanly, isTrue, reason: 'the new one');
        if (before != null) {
          // Crash, reclamation, recovery and dispose leave no native worker
          // behind and no unclean drop.
          final after = _auditStats();
          expect(after['liveWorkers'], before['liveWorkers']);
          expect(after['liveCstrings'], before['liveCstrings']);
          expect(after['uncleanDrops'], before['uncleanDrops']);
        }
      },
    );

    test('a crashed worker never blocks dispose', () async {
      final env = await _Env.start();
      final before = _auditBuild ? _auditStats() : null;
      final client = env.client();
      addTearDown(client.dispose);
      await client.initialize();
      await client.debugTerminateWorkerForTest().timeout(
        const Duration(seconds: 30),
      );
      final watch = Stopwatch()..start();
      await client.dispose().timeout(const Duration(seconds: 10));
      expect(watch.elapsed, lessThan(const Duration(seconds: 3)));
      expect(client.bridgeState, BridgeLifecycleState.crashed);
      expect(client.closeTimedOut, isFalse);
      expect(client.workerCrashed, isTrue);
      expect(client.teardownConfirmed, isFalse);
      expect(await client.workerExitedCleanly, isFalse);
      expect(client.crashReclaimed, isTrue);
      if (before != null) {
        final after = _auditStats();
        expect(after['liveWorkers'], before['liveWorkers']);
        expect(after['uncleanDrops'], before['uncleanDrops']);
      }
    });
  });

  group('saturation', skip: _skip, () {
    test('an overflowing retained queue yields a resync that cannot replay and '
        'the closed event still arrives', () async {
      final env = await _Env.start();
      final client = env.client(options: {'retainedCapacity': 16});
      addTearDown(client.dispose);
      final tap = _Tap(client);
      await client.initialize();
      await _signIn(client);
      final session = await client.joinChat('somechannel');
      await _until(
        () => tap.sessions.any((e) => e.state == 'connected'),
        reason: 'connected',
      );

      final socket = env.mock.sockets.single;
      const burst = 5000;
      for (var i = 0; i < burst; i++) {
        socket.add(
          jsonEncode(
            _notification('channel.chat.message_delete', {
              'broadcaster_user_id': '100',
              'target_user_id': '7',
              'target_user_login': 'alice',
              'message_id': 'gone-$i',
            }),
          ),
        );
      }
      // Frames of one socket are processed in order: once the marker is
      // out, the whole burst went through the core.
      socket.add(jsonEncode(_chat('marker', 'after the burst')));
      await _until(
        () => tap.messages.any((m) => m.id == 'marker'),
        timeout: const Duration(seconds: 60),
        reason: 'marker after the burst',
      );
      await _until(() => tap.resyncs.isNotEmpty, reason: 'resync event');

      final first = tap.resyncs.first;
      expect(first.replaySupported, isFalse);
      expect(first.reason, 'retained_overflow');
      expect(first.sessionId, session.sessionId);
      expect(first.generation, session.generation);
      expect(first.droppedRetained, greaterThan(0));
      expect(first.epoch, greaterThanOrEqualTo(1));
      for (var i = 1; i < tap.resyncs.length; i++) {
        expect(tap.resyncs[i].epoch, greaterThan(tap.resyncs[i - 1].epoch));
      }
      final metrics = await client.chatMetrics();
      expect(metrics.droppedRetained, greaterThan(0));
      expect(metrics.resyncEpochs, greaterThanOrEqualTo(tap.resyncs.length));
      expect(client.staleEventsDropped, 0);

      // The terminal event is immune to the saturation that came before.
      await client.leaveChat();
      await _until(
        () => tap.sessions.any((e) => e.state == 'closed'),
        reason: 'closed event after saturation',
      );
    });
  });

  group('reopen stress', skip: _skip, () {
    test(
      'repeated open, switch, call, poll, cancel and close cycles stay clean',
      timeout: Timeout(Duration(minutes: _iterations > 200 ? 45 : 10)),
      () async {
        final env = await _Env.start();
        final rng = Random(_seed);
        {
          // One real login; every cycle below restores it from the vault.
          final seedClient = env.client();
          await seedClient.initialize();
          await _signIn(seedClient);
          await seedClient.dispose();
          expect(seedClient.teardownConfirmed, isTrue);
        }
        final before = _auditBuild ? _auditStats() : null;

        for (var i = 0; i < _iterations; i++) {
          final client = env.client(grace: const Duration(seconds: 10));
          final scenario = rng.nextInt(5);
          try {
            await client.initialize();
            switch (scenario) {
              case 0:
                break;
              case 1:
                await client.joinChat('somechannel');
                await client.joinChat('otherchan');
              case 2:
                await client.joinChat('somechannel');
                await client.injectSyntheticChat(1 + rng.nextInt(200));
                await Future<void>.delayed(
                  Duration(milliseconds: rng.nextInt(60)),
                );
                client.cancel();
              case 3:
                await client.joinChat('somechannel');
                await client.leaveChat();
                await client.joinChat('otherchan');
              default:
                final reads = [
                  for (var n = 0; n < 3; n++)
                    client.currentUser().then<void>(
                      (_) {},
                      onError: (Object error) {
                        expect(error, isA<TwitchException>());
                      },
                    ),
                ];
                client.cancel();
                await Future.wait(reads);
            }
          } finally {
            await client.dispose();
          }
          expect(
            client.bridgeState,
            BridgeLifecycleState.closed,
            reason: 'cycle $i, scenario $scenario',
          );
          expect(client.teardownConfirmed, isTrue, reason: 'cycle $i');
          expect(client.closeTimedOut, isFalse, reason: 'cycle $i');
          expect(client.workerCrashed, isFalse, reason: 'cycle $i');
          if ((i + 1) % 100 == 0) print('lifecycle cycles done: ${i + 1}');
        }

        if (before != null) {
          final after = _auditStats();
          // Both snapshots include their own probe worker, so the difference
          // is exactly what the cycles leaked.
          expect(after['liveWorkers'], before['liveWorkers']);
          expect(after['liveCstrings'], before['liveCstrings']);
          expect(after['uncleanDrops'], before['uncleanDrops']);
        }
      },
    );
  });

  group('handle ownership and bounded retirement', skip: _skip, () {
    test(
      'a worker killed before it ran a single line leaves nothing behind: '
      'the handle was opened by the bridge and is reclaimed from the exit',
      () async {
        final env = await _Env.start();
        final probe = _auditBuild ? _Probe.open() : null;
        addTearDown(() => probe?.close());
        final before = probe?.stats() ?? const <String, dynamic>{};
        final client = env.client();
        addTearDown(client.dispose);

        client.debugPauseNextWorkerBeforeHelloForTest();
        final init = _fails(client.initialize());
        // The isolate exists and is paused at its first instruction: `_worker`
        // has not run, so it has not opened, looked up or said anything.
        await client.debugWaitForWorkerSpawnedForTest();
        expect(client.bridgeState, BridgeLifecycleState.starting);
        await client.debugTerminateWorkerForTest().timeout(
          const Duration(seconds: 30),
        );
        expect(
          (await init.timeout(const Duration(seconds: 30))).code,
          'worker_crashed',
        );

        expect(client.workerCrashed, isTrue);
        expect(client.crashCount, 1);
        expect(
          client.crashReclaimed,
          isTrue,
          reason: 'the handle the bridge opened before the spawn was reclaimed',
        );
        expect(
          client.teardownConfirmed,
          isFalse,
          reason: 'nobody confirmed it',
        );
        expect(client.pendingRetiredBridges, 0);
        expect(client.workerId, 0);
        await client.dispose();
        expect(client.pendingRetiredBridges, 0);
        expect(client.crashReclaimed, isTrue);
        expect(client.teardownConfirmed, isFalse);
        if (probe != null) {
          _expectNothingLeft(
            before,
            probe.stats(),
            handles: 1,
            reason: 'pre-hello crash',
          );
        }
      },
    );

    test('a failed Isolate.spawn reclaims the handle it had opened and the '
        'next initialize succeeds', () async {
      final env = await _Env.start();
      final probe = _auditBuild ? _Probe.open() : null;
      addTearDown(() => probe?.close());
      final before = probe?.stats() ?? const <String, dynamic>{};
      final client = env.client();
      addTearDown(client.dispose);

      client.debugFailNextSpawnForTest();
      expect(
        (await _fails(
          client.initialize(),
        ).timeout(const Duration(seconds: 30))).code,
        'native',
      );
      expect(client.workerCrashed, isFalse, reason: 'no worker ever existed');
      expect(client.closeTimedOut, isFalse);
      expect(client.pendingRetiredBridges, 0);
      if (probe != null) {
        _expectNothingLeft(
          before,
          probe.stats(),
          handles: 1,
          reason: 'spawn failure',
        );
      }

      await client.initialize();
      expect(client.bridgeState, BridgeLifecycleState.open);
      expect(client.workerId, greaterThan(0));
      await client.dispose();
      expect(client.teardownConfirmed, isTrue);
      expect(client.closeTimedOut, isFalse);
      expect(client.workerCrashed, isFalse);
      expect(client.pendingRetiredBridges, 0);
      if (probe != null) {
        _expectNothingLeft(
          before,
          probe.stats(),
          handles: 2,
          reason: 'recovery',
        );
      }
    });

    test('hung teardowns cannot pile up: at the cap initialize fails closed '
        'with busy, and everything drains once the gates release', () async {
      final env = await _Env.start();
      {
        // One real login; every initialize below restores it, which is a
        // native call the mock holds (and that cannot be cancelled).
        final seedClient = env.client();
        await seedClient.initialize();
        await _signIn(seedClient);
        await seedClient.dispose();
        expect(seedClient.teardownConfirmed, isTrue);
      }
      final gate = Completer<void>();
      env.mock.validateGate = gate;
      addTearDown(() {
        if (!gate.isCompleted) gate.complete();
      });
      final probe = _auditBuild ? _Probe.open() : null;
      addTearDown(() => probe?.close());
      final before = probe?.stats() ?? const <String, dynamic>{};
      final client = env.client(
        options: {'requestTimeoutMs': 60000, 'maxRetries': 0},
        grace: const Duration(milliseconds: 300),
      );
      addTearDown(client.dispose);
      const cap = TwitchClient.maxInFlightRetired;

      for (var i = 0; i < cap; i++) {
        final init = _fails(client.initialize());
        await _until(
          () => env.mock.validateStalled == i + 1,
          reason: 'restore #$i held by the mock',
        );
        final closed = await client.debugCloseBridgeForTest().timeout(
          const Duration(seconds: 30),
        );
        expect(closed.closeTimedOut, isTrue, reason: '#$i gave up waiting');
        expect(
          closed.terminated,
          isFalse,
          reason: '#$i is still inside native',
        );
        expect(
          (await init.timeout(const Duration(seconds: 30))).code,
          'closed',
        );
        expect(client.pendingRetiredBridges, i + 1);
        expect(client.pendingRetiredBridges, lessThanOrEqualTo(cap));
      }
      expect(client.closeTimedOut, isTrue);
      expect(client.teardownConfirmed, isFalse);
      if (probe != null) {
        final held = probe.stats();
        expect(_delta(held, before, 'liveWorkers'), cap);
        expect(_delta(held, before, 'registeredHandles'), cap);
        expect(_delta(held, before, 'drainingWorkers'), 0);
      }

      // At the cap nothing new is started: no isolate, no native handle, and a
      // clear error instead of a StateError or unbounded growth.
      final started = env.mock.validateStalled;
      for (var i = 0; i < 3; i++) {
        expect((await _fails(client.initialize())).code, 'busy');
        expect(client.pendingRetiredBridges, cap);
        expect(client.bridgeState, BridgeLifecycleState.idle);
      }
      expect(env.mock.validateStalled, started);
      expect(client.overflowedRetiredBridges, 0);
      if (probe != null) {
        expect(_delta(probe.stats(), before, 'liveWorkers'), cap);
      }

      // Release: every worker finishes its call, reaches its queued close and
      // exits, so the list drains by itself.
      gate.complete();
      await _until(
        () => client.pendingRetiredBridges == 0,
        timeout: const Duration(seconds: 60),
        reason: 'the retired bridges to drain',
      );
      await client.initialize();
      expect(client.bridgeState, BridgeLifecycleState.open);
      await client.dispose();
      expect(client.pendingRetiredBridges, 0);
      expect(client.closeTimedOut, isTrue, reason: 'history is not erased');
      expect(client.workerCrashed, isFalse);
      expect(client.overflowedRetiredBridges, 0);
      expect(
        client.teardownConfirmed,
        isTrue,
        reason: 'every late close was confirmed by its worker',
      );
      if (probe != null) {
        _expectNothingLeft(
          before,
          probe.stats(),
          handles: cap + 1,
          reason: 'cap',
        );
      }
    });
  });

  group('crash stress', skip: _skip, () {
    test(
      'repeated pre-hello and in-session crashes recover, deliver and leak '
      'neither handles, sockets, threads nor memory',
      timeout: const Timeout(Duration(minutes: 30)),
      () async {
        final env = await _Env.start();
        {
          final seedClient = env.client();
          await seedClient.initialize();
          await _signIn(seedClient);
          await seedClient.dispose();
          expect(seedClient.teardownConfirmed, isTrue);
        }
        final probe = _auditBuild ? _Probe.open() : null;
        addTearDown(() => probe?.close());
        final before = probe?.stats() ?? const <String, dynamic>{};
        final client = env.client();
        addTearDown(client.dispose);
        final tap = _Tap(client);
        const warmupCycle = 4;
        int? warmupThreads;
        double? warmupRss;
        var crashes = 0, connected = 0, delivered = 0;

        Future<void> deliverOnSuccessor(String id) async {
          final sockets = env.mock.sockets.length;
          await client.joinChat('somechannel');
          await _until(
            () => env.mock.sockets.length == sockets + 1,
            reason: '$id: EventSub socket of the successor',
          );
          connected++;
          await _until(
            () =>
                tap.sessions.where((e) => e.state == 'connected').length >=
                connected,
            reason: '$id: connected',
          );
          env.mock.sockets.last.add(jsonEncode(_chat(id, 'alive $id')));
          await _until(
            () => tap.messages.any((m) => m.id == id),
            reason: '$id: message through the successor',
          );
          delivered++;
        }

        await client.initialize();
        for (var i = 0; i < _crashIterations; i++) {
          // A live session on the current worker, proven by a delivery.
          await deliverOnSuccessor('c$i-live');
          if (i == warmupCycle) {
            warmupThreads = _osThreads();
            warmupRss = _rssMiB();
          }
          // Crash 1: the worker dies in the middle of the session.
          await client.debugTerminateWorkerForTest().timeout(
            const Duration(seconds: 30),
          );
          crashes++;
          expect(
            client.bridgeState,
            BridgeLifecycleState.crashed,
            reason: '#$i',
          );
          if (i.isEven) {
            // Crash 2: its replacement is killed before it ran a single line.
            client.debugPauseNextWorkerBeforeHelloForTest();
            final init = _fails(client.initialize());
            await client.debugWaitForWorkerSpawnedForTest();
            await client.debugTerminateWorkerForTest().timeout(
              const Duration(seconds: 30),
            );
            crashes++;
            expect(
              (await init.timeout(const Duration(seconds: 30))).code,
              'worker_crashed',
              reason: '#$i pre-hello',
            );
          }
          await client.initialize();
          expect(client.bridgeState, BridgeLifecycleState.open, reason: '#$i');
          expect(
            client.authenticated,
            isTrue,
            reason: 'restored from the vault',
          );
          expect(client.crashCount, crashes, reason: '#$i');
          expect(client.pendingRetiredBridges, 0, reason: '#$i');
        }
        await deliverOnSuccessor('final');
        await client.dispose();

        expect(client.pendingRetiredBridges, 0);
        expect(client.workerCrashed, isTrue);
        expect(client.crashCount, crashes);
        expect(client.reclaimedCrashCount, crashes);
        expect(client.crashReclaimed, isTrue);
        expect(
          client.teardownConfirmed,
          isFalse,
          reason: 'crashed workers never confirmed their close',
        );
        expect(client.closeTimedOut, isFalse);
        expect(client.overflowedRetiredBridges, 0);
        expect(delivered, _crashIterations + 1);
        expect(tap.messages.map((m) => m.id).toSet(), hasLength(delivered));
        expect(client.staleEventsDropped, 0);

        // Every EventSub socket the mock accepted, across all the crashes, was
        // closed by the core that owned it.
        await _until(
          () => env.mock.sockets.every(
            (socket) =>
                socket.closeCode != null ||
                socket.readyState == WebSocket.closed,
          ),
          timeout: const Duration(seconds: 30),
          reason: 'every EventSub socket to be closed',
        );
        final open = env.mock.sockets
            .where(
              (s) => s.closeCode == null && s.readyState != WebSocket.closed,
            )
            .length;
        print(
          'crash stress: iterations=$_crashIterations crashes=$crashes '
          'sockets=${env.mock.sockets.length} stillOpen=$open',
        );
        expect(open, 0);
        expect(env.mock.sockets.length, delivered);

        if (probe != null) {
          // One native handle per start that got as far as `ftw_open`: the
          // initial one, every crash recovery and every pre-hello attempt.
          final after = probe.stats();
          expect(_delta(after, before, 'totalRuntimesBuilt'), greaterThan(0));
          _expectNothingLeft(
            before,
            after,
            handles: _delta(after, before, 'totalRuntimesBuilt'),
            reason: 'crash stress',
          );
        }

        // Resource trend: sampled after warm-up and after everything is torn
        // down, with a bounded settle for threads that are on their way out.
        final startThreads = warmupThreads;
        if (startThreads != null) {
          var endThreads = _osThreads()!;
          final clock = Stopwatch()..start();
          while (endThreads > startThreads + 4 &&
              clock.elapsed < const Duration(seconds: 5)) {
            await Future<void>.delayed(const Duration(milliseconds: 100));
            endThreads = _osThreads()!;
          }
          print(
            'crash stress OS threads: warmup=$startThreads end=$endThreads',
          );
          expect(endThreads, lessThanOrEqualTo(startThreads + 4));
        } else {
          print(
            'crash stress OS threads: not sampled (needs Linux and '
            'more than $warmupCycle iterations)',
          );
        }
        final startRss = warmupRss;
        final endRss = _rssMiB();
        if (startRss != null) {
          print(
            'crash stress RSS MiB: warmup=${startRss.toStringAsFixed(1)} '
            'end=${endRss.toStringAsFixed(1)} '
            'growth=${(endRss - startRss).toStringAsFixed(1)}',
          );
          expect(endRss - startRss, lessThan(64));
        }
      },
    );
  });

  group(
    'twitch-cli EventSub mock',
    skip: _cliUrl == null
        ? 'Set FUSHI_TWITCH_CLI_WS_URL (twitch event websocket start-server)'
        : false,
    () {
      test('serves a session_welcome frame', () async {
        final socket = await WebSocket.connect(
          _cliUrl!,
        ).timeout(const Duration(seconds: 15));
        addTearDown(socket.close);
        final text = await socket.first.timeout(const Duration(seconds: 15));
        print('twitch-cli first frame: $text');
        final frame = jsonDecode(text as String) as Map<String, dynamic>;
        expect((frame['metadata'] as Map)['message_type'], 'session_welcome');
        final session = (frame['payload'] as Map)['session'] as Map;
        expect(session['id'], isA<String>());
        expect(session['id'] as String, isNotEmpty);
      });

      test(
        'the core connects to it and subscribes with the announced session',
        skip: _library == null ? 'needs FUSHI_TWITCH_LIBRARY' : false,
        () async {
          final env = await _Env.start();
          final client = env.client(eventsubUrl: _cliUrl);
          addTearDown(client.dispose);
          final tap = _Tap(client);
          await client.initialize();
          await _signIn(client);
          await client.joinChat('somechannel');
          await _until(
            () => tap.sessions.any((e) => e.state == 'connected'),
            timeout: const Duration(seconds: 30),
            reason: 'connected to the twitch-cli server',
          );
          expect(env.mock.subscriptionSessions, isNotEmpty);
          expect(env.mock.subscriptionSessions.toSet(), hasLength(1));
          expect(env.mock.subscriptionSessions.first, isNotEmpty);
        },
      );
    },
  );

  group('binary surface', skip: _skip, () {
    test(
      'a release build rejects every audit-only command',
      skip: _auditBuild ? 'built with ffi-audit on purpose' : false,
      () {
        for (final op in const [
          '__audit_stats',
          '__audit_panic',
          '__audit_flood',
          '__test_panic',
        ]) {
          expect(_rawCall({'op': op})['error'], 'command', reason: op);
        }
        final text = latin1.decode(File(_library!).readAsBytesSync());
        for (final needle in const [
          '__audit_stats',
          '__audit_panic',
          '__audit_flood',
          '__test_panic',
        ]) {
          expect(text.contains(needle), isFalse, reason: needle);
        }
      },
    );

    test(
      'an audit build exposes the counters',
      skip: _auditBuild ? false : 'release build: audit commands are absent',
      () {
        final stats = _auditStats();
        expect(
          stats.keys,
          containsAll(<String>[
            'liveWorkers',
            'liveCstrings',
            'totalOpens',
            'totalCloses',
            'uncleanDrops',
            'registeredHandles',
            'drainingWorkers',
            'totalInvalidations',
            'totalRuntimesBuilt',
            'totalRuntimeShutdownRequested',
            'totalRuntimeShutdownCompleted',
            'totalRuntimeShutdownUnconfirmed',
            'backgroundRuntimeDrops',
            'liveRuntimeThreads',
          ]),
        );
        expect(stats['liveWorkers'], greaterThanOrEqualTo(1));
        expect(stats['uncleanDrops'], 0);
      },
    );

    test('a bare handle answers init with the expected abi', () {
      final reply = _rawCall({'op': 'init'});
      expect(reply['error'], isNull);
      expect((reply['data'] as Map)['abi'], 1);
    });
  });
}

// ------------------------------------------------------------ raw ABI access

/// One command on a throw-away native handle, bypassing the bridge. Used for
/// the checks the public client cannot express.
Map<String, dynamic> _rawCall(Map<String, Object?> request) {
  final lib = DynamicLibrary.open(_library!);
  final open = lib
      .lookupFunction<Pointer<Void> Function(), Pointer<Void> Function()>(
        'ftw_open',
      );
  final call = lib
      .lookupFunction<
        Pointer<Utf8> Function(Pointer<Void>, Pointer<Utf8>),
        Pointer<Utf8> Function(Pointer<Void>, Pointer<Utf8>)
      >('ftw_call');
  final release = lib
      .lookupFunction<
        Void Function(Pointer<Utf8>),
        void Function(Pointer<Utf8>)
      >('ftw_free');
  final close = lib
      .lookupFunction<
        Void Function(Pointer<Void>),
        void Function(Pointer<Void>)
      >('ftw_close');
  final handle = open();
  expect(handle.address, isNot(0));
  final input = jsonEncode(request).toNativeUtf8();
  try {
    final reply = call(handle, input);
    expect(reply.address, isNot(0));
    try {
      return (jsonDecode(reply.toDartString()) as Map).cast<String, dynamic>();
    } finally {
      release(reply);
    }
  } finally {
    malloc.free(input);
    close(handle);
  }
}

Map<String, dynamic> _auditStats() {
  final reply = _rawCall({'op': '__audit_stats'});
  expect(reply['error'], isNull, reason: 'audit build expected');
  return (reply['data'] as Map).cast<String, dynamic>();
}

/// One long-lived native handle that only reads the audit counters. Unlike
/// [_auditStats] (a throw-away handle per reading, whose own open and close
/// leak into the difference of two readings) its contribution is the same in
/// every reading, so a difference is exactly what the scenario did.
final class _Probe {
  _Probe._(this._handle, this._call, this._release, this._close);

  final Pointer<Void> _handle;
  final Pointer<Utf8> Function(Pointer<Void>, Pointer<Utf8>) _call;
  final void Function(Pointer<Utf8>) _release;
  final void Function(Pointer<Void>) _close;

  static _Probe open() {
    final lib = DynamicLibrary.open(_library!);
    final open = lib
        .lookupFunction<Pointer<Void> Function(), Pointer<Void> Function()>(
          'ftw_open',
        );
    final call = lib
        .lookupFunction<
          Pointer<Utf8> Function(Pointer<Void>, Pointer<Utf8>),
          Pointer<Utf8> Function(Pointer<Void>, Pointer<Utf8>)
        >('ftw_call');
    final release = lib
        .lookupFunction<
          Void Function(Pointer<Utf8>),
          void Function(Pointer<Utf8>)
        >('ftw_free');
    final close = lib
        .lookupFunction<
          Void Function(Pointer<Void>),
          void Function(Pointer<Void>)
        >('ftw_close');
    final handle = open();
    expect(handle.address, isNot(0));
    return _Probe._(handle, call, release, close);
  }

  Map<String, dynamic> stats() {
    final input = jsonEncode({'op': '__audit_stats'}).toNativeUtf8();
    try {
      final reply = _call(_handle, input);
      expect(reply.address, isNot(0));
      try {
        final envelope = (jsonDecode(reply.toDartString()) as Map)
            .cast<String, dynamic>();
        expect(envelope['error'], isNull, reason: 'audit build expected');
        return (envelope['data'] as Map).cast<String, dynamic>();
      } finally {
        _release(reply);
      }
    } finally {
      malloc.free(input);
    }
  }

  void close() => _close(_handle);
}

int _delta(
  Map<String, dynamic> after,
  Map<String, dynamic> before,
  String key,
) => (after[key] as int) - (before[key] as int);

/// What must hold after native workers were opened and went away again, in any
/// way: nothing registered, nothing draining, no worker, no runtime thread, no
/// string and no unclean drop left, and every runtime shutdown that was asked
/// for completed inside its grace with all its threads stopped (none merely
/// "returned"). `handles` is how many native handles the scenario opened.
void _expectNothingLeft(
  Map<String, dynamic> before,
  Map<String, dynamic> after, {
  required int handles,
  required String reason,
}) {
  for (final key in const [
    'registeredHandles',
    'drainingWorkers',
    'liveWorkers',
    'liveRuntimeThreads',
    'liveCstrings',
    'uncleanDrops',
    'totalRuntimeShutdownUnconfirmed',
    'backgroundRuntimeDrops',
  ]) {
    expect(_delta(after, before, key), 0, reason: '$reason: $key');
  }
  for (final key in const [
    'totalOpens',
    'totalCloses',
    'totalRuntimesBuilt',
    'totalInvalidations',
    'totalRuntimeShutdownRequested',
    'totalRuntimeShutdownCompleted',
  ]) {
    expect(_delta(after, before, key), handles, reason: '$reason: $key');
  }
}

/// OS threads of this process (Linux only), or `null`.
int? _osThreads() {
  if (!Platform.isLinux) return null;
  final status = File('/proc/self/status').readAsStringSync();
  final match = RegExp(
    r'^Threads:\s*(\d+)',
    multiLine: true,
  ).firstMatch(status);
  return match == null ? null : int.parse(match.group(1)!);
}

double _rssMiB() => ProcessInfo.currentRss / (1024 * 1024);

// ----------------------------------------------------------------- test doubles

final class _Vault implements TwitchVault {
  String? value;

  @override
  Future<String?> read() async => value;

  @override
  Future<void> write(String? next) async {
    value = next;
  }
}

/// A signed-in-capable client factory plus the localhost mock behind it.
final class _Env {
  _Env(this.mock);

  final _Mock mock;
  final vault = _Vault();

  static Future<_Env> start() async => _Env(await _Mock.start());

  TwitchClient client({
    Map<String, Object?> options = const {},
    Duration grace = const Duration(seconds: 5),
    String? eventsubUrl,
  }) => TwitchClient(
    vault: vault,
    clientId: 'testclient',
    libraryPath: _library,
    allowLocalOverrides: true,
    oauthBaseUrl: '${mock.base}/oauth2',
    helixBaseUrl: '${mock.base}/helix',
    eventsubUrl: eventsubUrl ?? mock.wsUrl,
    options: options,
    closeGrace: grace,
  );
}

/// Everything a client publishes, in arrival order.
final class _Tap {
  _Tap(TwitchClient client) {
    client.events.listen(events.add);
    client.chatSessions.listen(sessions.add);
    client.chatBatches.listen(batches.add);
    client.chatResyncs.listen(resyncs.add);
  }

  final events = <TwitchEvent>[];
  final sessions = <ChatSessionEvent>[];
  final batches = <ChatBatchEvent>[];
  final resyncs = <ChatResyncEvent>[];

  List<NormalizedChatMessage> get messages => [
    for (final batch in batches)
      for (final item in batch.items)
        if (item is ChatMessageItem) item.message,
  ];
}

/// OAuth, Helix and one EventSub WebSocket endpoint on the loopback interface.
final class _Mock {
  _Mock._(this.server);

  static const _tail = 'SECRETSECRETSECRETSECRET';

  final HttpServer server;
  final sockets = <WebSocket>[];
  final _channels = const {
    'somechannel': ('100', 'SomeChannel'),
    'otherchan': ('200', 'OtherChan'),
  };
  int _issued = 0, _devicePolls = 0;

  /// `transport.session_id` of every EventSub subscription the core created.
  final subscriptionSessions = <String>[];

  /// While set, `POST /oauth2/device` is held until it completes.
  Completer<void>? deviceGate;
  int stalled = 0;

  /// While set, `GET /oauth2/validate` (what `restore` waits for) is held until
  /// it completes; `validateStalled` counts the requests held so far.
  Completer<void>? validateGate;
  int validateStalled = 0;

  static Future<_Mock> start() async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final mock = _Mock._(server);
    server.listen(mock._handle);
    addTearDown(() => server.close(force: true));
    return mock;
  }

  String get base => 'http://127.0.0.1:${server.port}';
  String get wsUrl => 'ws://127.0.0.1:${server.port}/ws';

  Map<String, Object?> _tokens() {
    _issued++;
    return {
      'access_token': 'access-$_issued-$_tail',
      'refresh_token': 'refresh-$_issued-$_tail',
      'expires_in': 14400,
      'scope': const ['user:read:chat', 'user:write:chat', 'user:read:follows'],
      'token_type': 'bearer',
    };
  }

  Future<void> _handle(HttpRequest request) async {
    final response = request.response;
    try {
      if (WebSocketTransformer.isUpgradeRequest(request)) {
        final socket = await WebSocketTransformer.upgrade(request);
        sockets.add(socket);
        socket.listen((_) {}, onError: (Object _) {});
        // A long keepalive: an abandoned core must not reconnect in the middle
        // of a test.
        socket.add(jsonEncode(_welcome('sess-${sockets.length}')));
        return;
      }
      final body = await utf8.decoder.bind(request).join();
      switch ('${request.method} ${request.uri.path}') {
        case 'POST /oauth2/device':
          final gate = deviceGate;
          if (gate != null) {
            stalled++;
            await gate.future;
            return await _reply(response, 503, {
              'status': 503,
              'message': 'later',
            });
          }
          return await _reply(response, 200, {
            'device_code': 'device-code-$_tail',
            'user_code': 'ABCDEFGH',
            'verification_uri':
                'https://www.twitch.tv/activate?device-code=ABCDEFGH',
            'expires_in': 600,
            'interval': 1,
          });
        case 'POST /oauth2/token':
          final grant = Uri.splitQueryString(body)['grant_type'];
          if (grant == 'refresh_token' || grant == 'authorization_code') {
            return await _reply(response, 200, _tokens());
          }
          _devicePolls++;
          if (_devicePolls <= 1) {
            return await _reply(response, 400, {
              'status': 400,
              'message': 'authorization_pending',
            });
          }
          return await _reply(response, 200, _tokens());
        case 'GET /oauth2/validate':
          final gate = validateGate;
          if (gate != null) {
            validateStalled++;
            await gate.future;
          }
          return await _reply(response, 200, {
            'client_id': 'testclient',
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
          return await _reply(response, 200, null);
        case 'GET /helix/users':
          final logins = request.uri.queryParametersAll['login'];
          return await _reply(response, 200, {
            'data': [
              if (logins == null)
                _user('42', 'viewer', 'Viewer')
              else
                for (final login in logins.map((l) => l.toLowerCase()))
                  if (_channels[login] case (final id, final name))
                    _user(id, login, name),
            ],
          });
        case 'POST /helix/eventsub/subscriptions':
          final created = (jsonDecode(body) as Map).cast<String, dynamic>();
          final type = created['type'] as String;
          subscriptionSessions.add(
            ((created['transport'] as Map?)?['session_id'] as String?) ?? '',
          );
          return await _reply(response, 202, {
            'data': [
              {'id': 'sub-$type', 'type': type, 'status': 'enabled'},
            ],
          });
        default:
          return await _reply(response, 404, {
            'status': 404,
            'message': 'no route',
          });
      }
    } catch (_) {
      try {
        await response.close();
      } catch (_) {}
    }
  }
}

Future<void> _reply(HttpResponse response, int status, Object? body) async {
  response.statusCode = status;
  response.headers.contentType = ContentType.json;
  if (body != null) response.write(jsonEncode(body));
  await response.close();
}

Map<String, Object?> _user(String id, String login, String name) => {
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

// ------------------------------------------------------------------- EventSub

int _frameSeq = 0;

Map<String, Object?> _welcome(String id) => {
  'metadata': {
    'message_id': 'welcome-${_frameSeq++}',
    'message_type': 'session_welcome',
  },
  'payload': {
    'session': {
      'id': id,
      'status': 'connected',
      'keepalive_timeout_seconds': 120,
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

Map<String, Object?> _chat(String id, String text) =>
    _notification('channel.chat.message', {
      'broadcaster_user_id': '100',
      'broadcaster_user_login': 'somechannel',
      'chatter_user_id': '7',
      'chatter_user_login': 'alice',
      'chatter_user_name': 'Alice',
      'message_id': id,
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
    }, id: 'env-$id');

// --------------------------------------------------------------------- helpers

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
