/// The one place all emote pictures come from: what is on screen many times is loaded
/// and decoded once, one clock moves everything that moves, and nothing is left behind.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:ui' as ui;

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fushi/src/media/video/video_live_chat_emote_store.dart';

import '../../helpers/fake_live_chat_emotes.dart';

const String _url = 'https://emotes.invalid/a';

String _numbered(int n) => 'https://emotes.invalid/$n';

void _disposeAll(Iterable<LiveChatEmoteMount> mounts) {
  for (final LiveChatEmoteMount mount in mounts) {
    mount.dispose();
  }
}

/// The files of real pictures.
final class _Files implements LiveChatEmoteFiles {
  _Files(this.files);

  final Map<String, Uint8List> files;
  final List<String> discarded = <String>[];

  @override
  Future<Uint8List> read(String url) async => files[url]!;

  @override
  Future<void> discard(String url) async => discarded.add(url);
}

/// Two frames of 64 x 64, 100 ms each, without end.
const String _gif =
    'R0lGODlhQABAAIAAAP8AAAAA/yH/C05FVFNDQVBFMi4wAwEAAAAh+QQECgAAACwAAAAAQABA'
    'AAACRYSPqcvtD6OctNqLs968+w+G4kiW5omm6sq27gvH8kzX9o3n+s73/g8MCofEovGITCqX'
    'zKbzCY1Kp9Sq9YrNarfcrhdQAAAh+QQECgAAACwAAAAAQABAAAACRYyPqcvtD6OctNqLs968'
    '+w+G4kiW5omm6sq27gvH8kzX9o3n+s73/g8MCofEovGITCqXzKbzCY1Kp9Sq9YrNarfcrjdQ'
    'AAA7';

void main() {
  test('nearly equal text sizes share a decoded height', () {
    expect(
      <double>[
        1,
        32,
        32.5,
        48,
        61.6,
        64.1,
        96,
        500,
      ].map(liveChatEmoteDecodeHeight),
      <int>[32, 32, 48, 48, 64, 96, 96, 96],
    );
  });

  testWidgets('ten places share one download, one codec and every frame', (
    WidgetTester tester,
  ) async {
    final FakeEmoteServer server = FakeEmoteServer();
    final FakeEmote emote = server.emotes[_url] = FakeEmote(
      await fakeEmoteFrames(tester, 3),
    );
    final LiveChatEmoteStore store = server.store(now: fakeEmoteTime(tester));
    int changes = 0;
    final List<LiveChatEmoteMount> mounts = <LiveChatEmoteMount>[
      for (int i = 0; i < 10; i++)
        store.mount(_url, height: 64)..addListener(() => changes++),
    ];
    expect(mounts.first.image, isNull);
    await tester.pump();
    final FakeEmoteCodec codec = server.codecs[_url]!.single;
    expect(server.reads, <String>[_url]);
    expect(codec.decoded, 1);
    expect(changes, 10);

    // A frame lasts 100 ms and the next one shows on the first step after that.
    int step = 0;
    for (final (int frame, int next) in <int>[3, 5, 8, 10, 12].indexed) {
      for (final LiveChatEmoteMount mount in mounts) {
        expect(emote.frameOf(mount.image), frame % 3);
      }
      expect(codec.decoded, frame + 1);
      // Never more than the first frame and the one that is shown.
      expect(emote.held, frame == 0 ? 1 : 2);
      await tester.pump(LiveChatEmoteClock.step * (next - step));
      step = next;
    }
    expect(server.reads, <String>[_url]);
    expect(server.codecs[_url], hasLength(1));
    expect(changes, 60);

    _disposeAll(mounts.skip(1));
    expect(store.clock.running, isTrue);
    expect(codec.disposed, isFalse);
    mounts.first.dispose();
    expect(store.clock.running, isFalse);
    expect(codec.disposed, isTrue);
    final int ticks = store.clock.ticks;
    await tester.pump(const Duration(seconds: 5));
    expect(store.clock.ticks, ticks);
    // Only the first frame is kept, and not when memory is short.
    expect(emote.held, 1);
    expect(store.idlePictures, 1);
    await tester.binding.defaultBinaryMessenger.handlePlatformMessage(
      SystemChannels.system.name,
      SystemChannels.system.codec.encodeMessage(<String, Object>{
        'type': 'memoryPressure',
      }),
      (ByteData? _) {},
    );
    expect(emote.held, 0);
    expect(store.idlePictures, 0);
    expect(store.idleBytes, 0);
  });

  testWidgets(
    'the clock keeps the pace of a file and wakes no more than that',
    (WidgetTester tester) async {
      final FakeEmoteServer server = FakeEmoteServer();
      final List<ui.Image> frames = await fakeEmoteFrames(tester, 7);
      // Frames decoded and wakings after one second, by how long a frame lasts.
      for (final (int ms, int decoded, int ticks) in <(int, int, int)>[
        // More often than the clock wakes: it leaves some out.
        (20, 49, 23),
        (100, 10, 9),
        (600, 2, 1),
        // What a browser makes of a file that names no time.
        (0, 10, 9),
        (10, 10, 9),
      ]) {
        final String url = _numbered(ms);
        final FakeEmote emote = server.emotes[url] = FakeEmote(
          frames,
          every: Duration(milliseconds: ms),
        );
        final LiveChatEmoteStore store = server.store(
          now: fakeEmoteTime(tester),
        );
        int changes = 0;
        final LiveChatEmoteMount mount = store.mount(url, height: 64)
          ..addListener(() => changes++);
        await tester.pump();
        await tester.pump(const Duration(seconds: 1));
        expect(server.codecs[url]!.single.decoded, decoded, reason: '$ms ms');
        expect(emote.frameOf(mount.image), (decoded - 1) % 7, reason: '$ms ms');
        expect(store.clock.ticks, ticks, reason: '$ms ms');
        expect(changes, ticks + 1, reason: '$ms ms');
        mount.dispose();
        store.didHaveMemoryPressure();
      }
    },
  );

  testWidgets('emotes that move together are shown together', (
    WidgetTester tester,
  ) async {
    final FakeEmoteServer server = FakeEmoteServer();
    final List<ui.Image> frames = await fakeEmoteFrames(tester, 2);
    final LiveChatEmoteStore store = server.store(now: fakeEmoteTime(tester));
    final List<LiveChatEmoteMount> mounts = <LiveChatEmoteMount>[];
    for (int i = 0; i < 12; i++) {
      server.emotes[_numbered(i)] = FakeEmote(
        frames,
        // All of them due between two steps.
        every: Duration(milliseconds: 85 + i),
      );
      mounts.add(store.mount(_numbered(i), height: 64));
    }
    await tester.pump();
    await tester.pump(LiveChatEmoteClock.step * 3);
    expect(store.clock.ticks, 1);
    for (final List<FakeEmoteCodec> codecs in server.codecs.values) {
      expect(codecs.single.decoded, 2);
    }
    _disposeAll(mounts);
    store.didHaveMemoryPressure();
  });

  testWidgets('a place that must not move shows the first frame', (
    WidgetTester tester,
  ) async {
    final FakeEmoteServer server = FakeEmoteServer();
    final FakeEmote emote = server.emotes[_url] = FakeEmote(
      await fakeEmoteFrames(tester, 5),
    );
    final LiveChatEmoteStore store = server.store(now: fakeEmoteTime(tester));
    int stillChanges = 0;
    final LiveChatEmoteMount still = store.mount(
      _url,
      height: 64,
      moving: false,
    )..addListener(() => stillChanges++);
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    final FakeEmoteCodec codec = server.codecs[_url]!.single;
    expect(emote.frameOf(still.image), 0);
    expect(store.clock.running, isFalse);
    expect(store.clock.ticks, 0);
    expect(codec.decoded, 1);

    // Another place may move, which is nothing to this one.
    final LiveChatEmoteMount mover = store.mount(_url, height: 64);
    await tester.pump(const Duration(milliseconds: 300));
    expect(server.reads, hasLength(1));
    expect(emote.frameOf(mover.image), (codec.decoded - 1) % 5);
    expect(emote.frameOf(mover.image), isNot(0));
    expect(emote.frameOf(still.image), 0);
    expect(stillChanges, 1);

    int moverChanges = 0;
    mover
      ..addListener(() => moverChanges++)
      ..moving = false;
    expect(moverChanges, 1);
    expect(emote.frameOf(mover.image), 0);
    expect(store.clock.running, isFalse);
    _disposeAll(<LiveChatEmoteMount>[still, mover]);
    store.didHaveMemoryPressure();
    expect(emote.held, 0);
  });

  testWidgets('nothing moves while the app is not in front', (
    WidgetTester tester,
  ) async {
    addTearDown(
      () => tester.binding.handleAppLifecycleStateChanged(
        ui.AppLifecycleState.resumed,
      ),
    );
    final FakeEmoteServer server = FakeEmoteServer();
    server.emotes[_url] = FakeEmote(await fakeEmoteFrames(tester, 5));
    final LiveChatEmoteStore store = server.store(now: fakeEmoteTime(tester));
    final LiveChatEmoteMount mount = store.mount(_url, height: 64);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));
    final FakeEmoteCodec codec = server.codecs[_url]!.single;
    for (final ui.AppLifecycleState state in <ui.AppLifecycleState>[
      ui.AppLifecycleState.inactive,
      ui.AppLifecycleState.hidden,
      ui.AppLifecycleState.paused,
    ]) {
      tester.binding.handleAppLifecycleStateChanged(state);
      expect(store.clock.running, isFalse);
    }
    final int decoded = codec.decoded;
    await tester.pump(const Duration(minutes: 10));
    expect(codec.decoded, decoded);

    // It goes on where it stood instead of running after ten minutes of frames.
    tester.binding.handleAppLifecycleStateChanged(ui.AppLifecycleState.resumed);
    expect(store.clock.running, isTrue);
    await tester.pump(LiveChatEmoteClock.step);
    expect(codec.decoded, inInclusiveRange(decoded + 1, decoded + 4));
    final int caughtUp = codec.decoded;
    await tester.pump(const Duration(seconds: 1));
    expect(codec.decoded, inInclusiveRange(caughtUp + 9, caughtUp + 11));
    mount.dispose();
    store.didHaveMemoryPressure();
  });

  testWidgets('a file that plays once stops at its last frame', (
    WidgetTester tester,
  ) async {
    final FakeEmoteServer server = FakeEmoteServer();
    final FakeEmote emote = server.emotes[_url] = FakeEmote(
      await fakeEmoteFrames(tester, 3),
      repetitionCount: 0,
    );
    final LiveChatEmoteStore store = server.store(now: fakeEmoteTime(tester));
    final LiveChatEmoteMount mount = store.mount(_url, height: 64);
    await tester.pump();
    await tester.pump(const Duration(seconds: 2));
    expect(server.codecs[_url]!.single.decoded, 3);
    expect(emote.frameOf(mount.image), 2);
    expect(store.clock.running, isFalse);
    expect(store.clock.ticks, 2);
    mount.dispose();
    store.didHaveMemoryPressure();
  });

  testWidgets('downloads and decodes take turns, and only for what is shown', (
    WidgetTester tester,
  ) async {
    final FakeEmoteServer server = FakeEmoteServer();
    final List<ui.Image> frames = await fakeEmoteFrames(tester, 1);
    for (int i = 0; i < 20; i++) {
      server.emotes[_numbered(i)] = FakeEmote(frames);
    }
    final LiveChatEmoteStore store = server.store(now: fakeEmoteTime(tester));
    final Completer<void> reads = server.hold = Completer<void>();
    final Completer<void> decodes = server.holdDecode = Completer<void>();
    final List<LiveChatEmoteMount> mounts = <LiveChatEmoteMount>[
      for (int i = 0; i < 20; i++) store.mount(_numbered(i), height: 64),
    ];
    await tester.pump();
    expect(server.reads, hasLength(LiveChatEmoteStore.maxDownloads));
    // Scrolled away: one while it is read, the others before it was their turn.
    mounts[3].dispose();
    _disposeAll(mounts.skip(10));
    reads.complete();
    await tester.pump();
    expect(server.reads, <String>[for (int i = 0; i < 10; i++) _numbered(i)]);
    expect(server.mostReading, LiveChatEmoteStore.maxDownloads);
    expect(server.decoding, LiveChatEmoteStore.maxDecodes);
    decodes.complete();
    await tester.pump();
    expect(server.mostDecoding, LiveChatEmoteStore.maxDecodes);
    expect(server.codecs.keys, isNot(contains(_numbered(3))));
    expect(server.codecs, hasLength(9));
    final Iterable<LiveChatEmoteMount> left = <LiveChatEmoteMount>[
      ...mounts.take(3),
      ...mounts.getRange(4, 10),
    ];
    expect(
      left.map((LiveChatEmoteMount mount) => mount.image),
      everyElement(isNotNull),
    );
    _disposeAll(left);
    store.didHaveMemoryPressure();
  });

  testWidgets('one that comes back while it loads is not loaded twice', (
    WidgetTester tester,
  ) async {
    final FakeEmoteServer server = FakeEmoteServer();
    server.emotes[_url] = FakeEmote(await fakeEmoteFrames(tester, 1));
    final LiveChatEmoteStore store = server.store(now: fakeEmoteTime(tester));
    server.hold = Completer<void>();
    store.mount(_url, height: 64).dispose();
    final LiveChatEmoteMount mount = store.mount(_url, height: 64);
    server.hold!.complete();
    await tester.pump();
    expect(mount.image, isNotNull);
    expect(server.reads, hasLength(1));
    mount.dispose();
    store.didHaveMemoryPressure();
  });

  testWidgets('a codec is let finish its frame before it goes', (
    WidgetTester tester,
  ) async {
    final FakeEmoteServer server = FakeEmoteServer();
    final List<ui.Image> frames = await fakeEmoteFrames(tester, 2);
    final FakeEmote gone = server.emotes[_url] = FakeEmote(frames);
    server.emotes[_numbered(1)] = FakeEmote(await fakeEmoteFrames(tester, 9));
    final LiveChatEmoteStore store = server.store(now: fakeEmoteTime(tester));
    final LiveChatEmoteMount mount = store.mount(_url, height: 64);
    final LiveChatEmoteMount other = store.mount(_numbered(1), height: 64);
    await tester.pump();
    final FakeEmoteCodec codec = server.codecs[_url]!.single;
    codec.hold = Completer<void>();
    await tester.pump(LiveChatEmoteClock.step * 3);
    expect(codec.decoded, 2);
    mount.dispose();
    expect(codec.disposed, isFalse);
    codec.hold!.complete();
    await tester.pump();
    expect(codec.disposed, isTrue);
    expect(gone.held, 1, reason: 'the first frame, kept for later');
    // The clock was waiting for that frame and goes on for the others.
    final FakeEmoteCodec left = server.codecs[_numbered(1)]!.single;
    final int decoded = left.decoded;
    await tester.pump(const Duration(milliseconds: 500));
    expect(left.decoded, greaterThan(decoded + 2));
    other.dispose();
    store.didHaveMemoryPressure();
    expect(gone.held, 0);
  });

  testWidgets('a wrong use of a codec fails the test and is not a lost emote', (
    WidgetTester tester,
  ) async {
    final FakeEmoteServer server = FakeEmoteServer();
    server.emotes[_url] = FakeEmote(await fakeEmoteFrames(tester, 2));
    final LiveChatEmoteStore store = server.store(now: fakeEmoteTime(tester));
    final LiveChatEmoteMount mount = store.mount(_url, height: 64);
    await tester.pump();
    expect(tester.takeException(), isNull);
    // Behind the back of the store, which asks for the next frame and catches what
    // it gets.
    server.codecs[_url]!.single.dispose();
    await tester.pump(LiveChatEmoteClock.step * 3);
    expect(tester.takeException(), isStateError);
    expect(mount.image, isNotNull);
    mount.dispose();
    expect(tester.takeException(), isStateError);
    store.didHaveMemoryPressure();
  });

  testWidgets('an address that fails is told once and left alone a while', (
    WidgetTester tester,
  ) async {
    final FakeEmoteServer server = FakeEmoteServer();
    final LiveChatEmoteStore store = server.store(now: fakeEmoteTime(tester));
    final List<int> failed = <int>[];
    LiveChatEmoteMount mount(int id) =>
        store.mount(_url, height: 64, onFailed: () => failed.add(id));
    final List<LiveChatEmoteMount> mounts = <LiveChatEmoteMount>[
      mount(0),
      mount(1),
    ];
    expect(store.hasFailed(_url), isFalse);
    await tester.pump();
    expect(failed, <int>[0, 1]);
    expect(store.hasFailed(_url), isTrue);
    expect(server.discarded, isEmpty, reason: 'there was no file');

    // Told as well, and never while the place is being built.
    mounts.add(mount(2));
    expect(failed, <int>[0, 1]);
    await tester.pump();
    expect(failed, <int>[0, 1, 2]);
    expect(server.reads, hasLength(1));

    await tester.pump(
      LiveChatEmoteStore.retryAfter - const Duration(seconds: 1),
    );
    expect(store.hasFailed(_url), isTrue);
    await tester.pump(const Duration(seconds: 1));
    expect(store.hasFailed(_url), isFalse);
    server.emotes[_url] = FakeEmote(await fakeEmoteFrames(tester, 1));
    mounts.add(mount(3));
    await tester.pump();
    expect(failed, <int>[0, 1, 2]);
    expect(server.reads, hasLength(2));
    expect(
      mounts.map((LiveChatEmoteMount mount) => mount.image),
      everyElement(isNotNull),
    );
    _disposeAll(mounts);
    store.didHaveMemoryPressure();
  });

  testWidgets('a file that is no picture is not kept on the disk', (
    WidgetTester tester,
  ) async {
    final FakeEmoteServer server = FakeEmoteServer()..broken.add(_url);
    final LiveChatEmoteStore store = server.store(now: fakeEmoteTime(tester));
    int failed = 0;
    final LiveChatEmoteMount mount = store.mount(
      _url,
      height: 64,
      onFailed: () => failed++,
    );
    await tester.pump();
    expect(failed, 1);
    expect(server.discarded, <String>[_url]);
    mount.dispose();
  });

  testWidgets('what left the screen is kept within limits', (
    WidgetTester tester,
  ) async {
    final FakeEmoteServer server = FakeEmoteServer();
    final LiveChatEmoteStore store = server.store(now: fakeEmoteTime(tester));
    Future<void> showOnce(int from, int to, FakeEmote emote) async {
      final List<LiveChatEmoteMount> mounts = <LiveChatEmoteMount>[];
      for (int i = from; i < to; i++) {
        server.emotes[_numbered(i)] = emote;
        mounts.add(store.mount(_numbered(i), height: 64));
      }
      await tester.pump();
      _disposeAll(mounts);
    }

    final FakeEmote small = FakeEmote(await fakeEmoteFrames(tester, 1));
    await showOnce(0, LiveChatEmoteStore.maxIdlePictures + 2, small);
    expect(store.idlePictures, LiveChatEmoteStore.maxIdlePictures);
    expect(store.idleBytes, LiveChatEmoteStore.maxIdlePictures * 64 * 32 * 4);
    expect(small.held, LiveChatEmoteStore.maxIdlePictures);

    // The oldest went first; what is still there needs no file.
    server.reads.clear();
    final LiveChatEmoteMount kept = store.mount(_numbered(2), height: 64);
    expect(small.frameOf(kept.image), 0);
    final LiveChatEmoteMount again = store.mount(_numbered(1), height: 64);
    expect(again.image, isNull);
    await tester.pump();
    expect(server.reads, <String>[_numbered(1)]);
    _disposeAll(<LiveChatEmoteMount>[kept, again]);

    // One megabyte each.
    final FakeEmote large = FakeEmote(
      await fakeEmoteFrames(tester, 1, width: 512, height: 512),
    );
    await showOnce(1000, 1010, large);
    expect(store.idleBytes, lessThanOrEqualTo(LiveChatEmoteStore.maxIdleBytes));
    expect(store.idlePictures, 8);
    expect(large.held, 8);
    expect(small.held, 0);
    store.didHaveMemoryPressure();
    expect(large.held, 0);
  });

  testWidgets('a moving one that comes back shows its first frame at once', (
    WidgetTester tester,
  ) async {
    final FakeEmoteServer server = FakeEmoteServer();
    final FakeEmote emote = server.emotes[_url] = FakeEmote(
      await fakeEmoteFrames(tester, 3),
    );
    final LiveChatEmoteStore store = server.store(now: fakeEmoteTime(tester));
    final LiveChatEmoteMount before = store.mount(_url, height: 64);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));
    before.dispose();
    final LiveChatEmoteMount after = store.mount(_url, height: 64);
    expect(emote.frameOf(after.image), 0);
    await tester.pump();
    expect(server.codecs[_url], hasLength(2));
    expect(emote.held, 1);
    await tester.pump(const Duration(milliseconds: 200));
    expect(emote.frameOf(after.image), isNot(0));
    after.dispose();
    store.didHaveMemoryPressure();
    expect(emote.held, 0);
  });

  testWidgets('the engine makes a still picture smaller, never larger', (
    WidgetTester tester,
  ) async {
    await tester.runAsync(() async {
      Future<Uint8List> png(int width, int height) async {
        final ui.Image image = await createTestImage(
          width: width,
          height: height,
          cache: false,
        );
        final ByteData? data = await image.toByteData(
          format: ui.ImageByteFormat.png,
        );
        image.dispose();
        return data!.buffer.asUint8List();
      }

      final _Files files = _Files(<String, Uint8List>{
        'large': await png(128, 64),
        'small': await png(24, 24),
        'huge': await png(1024, 512),
        'text': utf8.encode('<html>'),
        'moving': base64Decode(_gif),
      });
      final LiveChatEmoteStore store = LiveChatEmoteStore(files: files);

      /// The size of the picture after [changes] of it, null when there is none.
      Future<ui.Size?> shown(String url, {int changes = 1}) async {
        final Completer<ui.Size?> answer = Completer<ui.Size?>();
        late final LiveChatEmoteMount mount;
        int left = changes;
        mount = store.mount(url, height: 32, onFailed: () => answer.complete());
        mount.addListener(() {
          if (--left != 0) return;
          answer.complete(
            ui.Size(
              mount.image!.width.toDouble(),
              mount.image!.height.toDouble(),
            ),
          );
        });
        final ui.Size? size = await answer.future.timeout(
          const Duration(seconds: 20),
        );
        mount.dispose();
        return size;
      }

      expect(await shown('large'), const ui.Size(64, 32));
      expect(await shown('small'), const ui.Size(24, 24));
      expect(await shown('huge'), isNull);
      expect(await shown('text'), isNull);
      expect(files.discarded, <String>['huge', 'text']);
      // The engine does not scale one that moves, and it does move.
      expect(await shown('moving', changes: 3), const ui.Size(64, 64));
      store.didHaveMemoryPressure();
    });
  });
}
