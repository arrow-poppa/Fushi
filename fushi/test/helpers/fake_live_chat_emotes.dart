import 'dart:async';
import 'dart:convert';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fushi/src/media/video/video_live_chat_controller.dart';
import 'package:fushi/src/media/video/video_live_chat_emote_store.dart';

/// The frames of one emote. Every frame is a real image, so that a leak or a use after
/// it was given back shows.
final class FakeEmote {
  FakeEmote(
    this.frames, {
    this.every = const Duration(milliseconds: 100),
    this.repetitionCount = -1,
  });

  final List<ui.Image> frames;

  /// How long each frame is shown.
  final Duration every;
  final int repetitionCount;

  /// Which frame [image] is; null when it is none of them.
  int? frameOf(ui.Image? image) {
    if (image == null) return null;
    final int index = frames.indexWhere(image.isCloneOf);
    return index < 0 ? null : index;
  }

  /// How many images of its frames are still held by someone else.
  int get held => frames.fold(
    0,
    (int sum, ui.Image frame) =>
        sum + frame.debugGetOpenHandleStackTraces()!.length - 1,
  );
}

final class _FakeFrame implements ui.FrameInfo {
  _FakeFrame(this.duration, this.image);

  @override
  final Duration duration;
  @override
  final ui.Image image;
}

/// A codec that never fails by itself: an error in here is a mistake of the store or of
/// the test. The store takes any error for a broken picture and goes on without it, so
/// the test is told as well, and fails.
///
/// This is not done with `expect`. The store asks for frames while the test is inside
/// of `pump`, and there `expect` throws whatever it is given ("Guarded function
/// conflict"), which the store would take for a broken picture, too.
final class FakeEmoteCodec implements ui.Codec {
  FakeEmoteCodec(this.emote);

  final FakeEmote emote;

  /// Frames asked for so far.
  int decoded = 0;
  bool disposed = false;

  /// While set, the next frame waits for it.
  Completer<void>? hold;
  bool _busy = false;

  @override
  int get frameCount => emote.frames.length;

  @override
  int get repetitionCount => emote.repetitionCount;

  @override
  Future<ui.FrameInfo> getNextFrame() async {
    try {
      if (disposed) throw StateError('a frame of a codec that is gone');
      if (_busy) throw StateError('two frames at once');
      _busy = true;
      final ui.Image frame = emote.frames[decoded++ % frameCount];
      await hold?.future;
      _busy = false;
      return _FakeFrame(emote.every, frame.clone());
    } on Object catch (error, stack) {
      _tell(error, stack);
      rethrow;
    }
  }

  /// The engine never answers for a frame when its codec is disposed meanwhile.
  @override
  void dispose() {
    if (_busy) {
      _tell(StateError('disposed while it decodes'), StackTrace.current);
    }
    if (disposed) _tell(StateError('disposed twice'), StackTrace.current);
    disposed = true;
  }

  static void _tell(Object error, StackTrace stack) => FlutterError.reportError(
    FlutterErrorDetails(
      exception: error,
      stack: stack,
      library: 'fake chat emotes',
    ),
  );
}

/// Serves [emotes] to a [LiveChatEmoteStore] without network, disk or engine. An address
/// that is not among them cannot be loaded.
final class FakeEmoteServer implements LiveChatEmoteFiles {
  final Map<String, FakeEmote> emotes = <String, FakeEmote>{};

  /// Addresses that give something that is no picture.
  final Set<String> broken = <String>{};

  /// Every address read, in order.
  final List<String> reads = <String>[];
  final List<String> discarded = <String>[];
  final Map<String, List<FakeEmoteCodec>> codecs =
      <String, List<FakeEmoteCodec>>{};

  /// While set, reads wait for it.
  Completer<void>? hold;

  /// Reads under way, and the most there were at a time.
  int reading = 0;
  int mostReading = 0;

  /// The same for decodes.
  Completer<void>? holdDecode;
  int decoding = 0;
  int mostDecoding = 0;

  LiveChatEmoteStore store({Duration Function()? now}) =>
      LiveChatEmoteStore(files: this, decode: _decode, now: now);

  @override
  Future<Uint8List> read(String url) async {
    reads.add(url);
    reading++;
    if (reading > mostReading) mostReading = reading;
    await hold?.future;
    reading--;
    if (!emotes.containsKey(url) && !broken.contains(url)) {
      throw StateError('no emote at $url');
    }
    return utf8.encode(url);
  }

  @override
  Future<void> discard(String url) async => discarded.add(url);

  Future<ui.Codec> _decode(Uint8List bytes, int height) async {
    decoding++;
    if (decoding > mostDecoding) mostDecoding = decoding;
    await holdDecode?.future;
    decoding--;
    final String url = utf8.decode(bytes);
    final FakeEmote? emote = emotes[url];
    if (emote == null) throw const FormatException('no picture');
    final FakeEmoteCodec codec = FakeEmoteCodec(emote);
    codecs.putIfAbsent(url, () => <FakeEmoteCodec>[]).add(codec);
    return codec;
  }
}

/// Offers the emotes a test gives it.
final class FakeEmotePicker extends ChangeNotifier
    implements LiveChatEmotePickerSource {
  FakeEmotePicker(this._groups);

  /// How often a picker came on screen.
  int opened = 0;
  @override
  void open() => opened++;

  @override
  LiveChatEmotePickerText get text => const (
    tooltip: 'Emotes',
    keyboard: 'Keyboard',
    empty: 'None',
    noMatches: 'None found',
  );

  List<LiveChatEmoteGroup> _groups;
  @override
  List<LiveChatEmoteGroup> get groups => _groups;
  set groups(List<LiveChatEmoteGroup> value) {
    _groups = value;
    notifyListeners();
  }
}

/// [count] different images. The engine makes them outside of the test's fake time.
Future<List<ui.Image>> fakeEmoteFrames(
  WidgetTester tester,
  int count, {
  int width = 64,
  int height = 32,
}) async {
  final List<ui.Image>? frames = await tester.runAsync<List<ui.Image>>(
    () async => <ui.Image>[
      // One after the other: a second call while one is under way is refused.
      for (int i = 0; i < count; i++)
        await createTestImage(width: width, height: height, cache: false),
    ],
  );
  return frames!;
}

/// The test's fake time, for [FakeEmoteServer.store].
Duration Function() fakeEmoteTime(WidgetTester tester) {
  final DateTime start = tester.binding.clock.now();
  return () => tester.binding.clock.now().difference(start);
}
