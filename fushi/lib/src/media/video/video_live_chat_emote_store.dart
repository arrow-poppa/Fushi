import 'dart:async';
import 'dart:collection';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart'
    show WidgetsBinding, WidgetsBindingObserver;
import 'package:flutter_cache_manager/flutter_cache_manager.dart';
import 'package:fushi/src/diagnostics/video_chat_load.dart';
import 'package:fushi/src/diagnostics/video_diag_log.dart';
import 'package:fushi/src/utils/net/app_http_image.dart';

/// The heights a still picture is decoded at. Few, so that text of nearly the same
/// size shares one picture, and never above what the services are asked for by much.
const List<int> _kDecodeHeights = <int>[32, 48, 64, 96];

/// The step of [_kDecodeHeights] for a picture [height] physical pixels high.
int liveChatEmoteDecodeHeight(double height) => _kDecodeHeights.firstWhere(
  (int step) => height <= step,
  orElse: () => _kDecodeHeights.last,
);

/// Where the encoded pictures come from.
abstract interface class LiveChatEmoteFiles {
  Future<Uint8List> read(String url);

  /// What was read for [url] is no picture: it must not be read again.
  Future<void> discard(String url);
}

/// The chat emotes' disk cache. What it does not have is loaded with the app's proxy
/// settings and without any header.
class _CachedEmoteFiles implements LiveChatEmoteFiles {
  const _CachedEmoteFiles();

  @override
  Future<Uint8List> read(String url) async {
    final AppImageCacheManager cache = AppImageCacheManager.chatEmotes();
    // The picture at an address never changes, so an old file is as good as a new one.
    final FileInfo file =
        await cache.getFileFromCache(url) ?? await cache.downloadFile(url);
    return file.file.readAsBytes();
  }

  @override
  Future<void> discard(String url) =>
      AppImageCacheManager.chatEmotes().removeFile(url);
}

/// Turns [bytes] into a picture, at most [height] pixels high when it is a still one.
typedef LiveChatEmoteDecoder =
    Future<ui.Codec> Function(Uint8List bytes, int height);

/// More than this many pixels is no emote, and every frame would cost that much.
const int _kMaxPixels = 512 * 512;

/// The engine applies the target size to still pictures only: a moving one is decoded
/// at the size it has, which is why that size is checked first.
Future<ui.Codec> _decodeEmote(Uint8List bytes, int height) async {
  final ui.ImmutableBuffer buffer = await ui.ImmutableBuffer.fromUint8List(
    bytes,
  );
  return ui.instantiateImageCodecWithSize(
    buffer,
    getTargetSize: (int width, int tall) {
      if (width * tall > _kMaxPixels) {
        throw FormatException('Emote of $width x $tall pixels');
      }
      return ui.TargetImageSize(height: tall > height ? height : null);
    },
  );
}

/// The one timer behind every moving emote.
///
/// It wakes on a grid of [step], for the earliest frame that is due and not once more:
/// a display ticker would wake 60 or 120 times a second to find nothing to do.
class LiveChatEmoteClock {
  LiveChatEmoteClock({required this.onTick, required this.now});

  /// No more than 24 times a second.
  static const Duration step = Duration(milliseconds: 42);

  final void Function(Duration now) onTick;
  final Duration Function() now;

  Timer? _timer;

  /// The step it wakes at next, and the one it last woke at.
  int _next = 0;
  int _last = 0;

  /// How often it has woken.
  int get ticks => _ticks;
  int _ticks = 0;

  bool get running => _timer != null;

  /// Wakes at the first step after now at which [due] has passed.
  void wakeFor(Duration due) {
    final int length = step.inMicroseconds;
    final Duration from = now();
    // A timer counts whole milliseconds and may wake a moment early, which must not
    // make it wake twice for one step.
    final int next = math.max(
      math.max(from.inMicroseconds ~/ length, _last) + 1,
      (due.inMicroseconds / length).ceil(),
    );
    if (running && _next == next) return;
    stop();
    _next = next;
    final Duration at = step * next;
    _timer = Timer(at - from, () {
      _timer = null;
      _last = next;
      _ticks++;
      final Duration woken = now();
      onTick(woken > at ? woken : at);
    });
  }

  void stop() {
    _timer?.cancel();
    _timer = null;
  }
}

/// The frames of a moving picture, decoded one at a time.
class _Animation {
  _Animation(this._codec, Duration firstFrame, Duration now)
    : due = now + _shownFor(firstFrame),
      _left = _codec.repetitionCount < 0
          ? null
          : _codec.frameCount * (_codec.repetitionCount + 1) - 1;

  /// Enough for the shortest frame there is, see [_shownFor]: 42 ms of 11 ms frames.
  static const int _maxSteps = 4;

  final ui.Codec _codec;

  /// Frames still to come, null when it never ends.
  int? _left;

  /// The frame to show, null while that is the first one.
  ui.Image? current;
  ui.Image? _next;

  /// When [current] has been shown long enough.
  Duration due;

  bool _decoding = false;
  bool _dropped = false;

  bool get finished => _left == 0;

  /// Files that ask for less than this mean "as fast as you can" and are shown at ten
  /// frames a second, as in a browser.
  static Duration _shownFor(Duration asked) =>
      asked > const Duration(milliseconds: 10)
      ? asked
      : const Duration(milliseconds: 100);

  /// Decodes up to the frame that belongs at [now]. A codec cannot skip, so what is too
  /// far behind stays behind: after a pause it goes on from where it stood.
  Future<void> advance(Duration now) async {
    _decoding = true;
    try {
      for (int i = 0; i < _maxSteps && due <= now && !finished; i++) {
        final ui.FrameInfo frame = await _codec.getNextFrame();
        if (VideoDiagLog.instance.enabled) VideoChatLoad.emoteFrames++;
        _next?.dispose();
        _next = frame.image;
        if (_dropped) return;
        due += _shownFor(frame.duration);
        if (_left case final int left) _left = left - 1;
      }
      if (due <= now) due = now;
    } on Object {
      // A damaged file: the last good frame stays.
      _left = 0;
    } finally {
      _decoding = false;
      if (_dropped) _release();
    }
  }

  /// Makes the decoded frame the one to show. False when there is none.
  bool present() {
    final ui.Image? next = _next;
    if (next == null) return false;
    _next = null;
    current?.dispose();
    current = next;
    return true;
  }

  /// A codec that is disposed while it decodes never answers, so it is let finish.
  void drop() {
    if (_dropped) return;
    _dropped = true;
    if (!_decoding) _release();
  }

  void _release() {
    _codec.dispose();
    _next?.dispose();
    current?.dispose();
    _next = current = null;
  }
}

typedef _Key = ({String url, int height});

/// One picture, for all places that show it at about the same size.
class _Picture {
  _Picture(this.key);

  final _Key key;
  final List<LiveChatEmoteMount> mounts = <LiveChatEmoteMount>[];

  /// The first frame, kept as long as the picture: it is what an emote that must not
  /// move shows, and what one that comes back shows before its file is read again.
  ui.Image? first;
  _Animation? animation;

  bool loading = false;

  /// Known to be a single frame, so there is nothing to load for it any more.
  bool still = false;

  bool get wanted => mounts.isNotEmpty;

  bool get moves =>
      !(animation?.finished ?? true) &&
      mounts.any((LiveChatEmoteMount mount) => mount.moving);

  int get bytes => first == null ? 0 : first!.width * first!.height * 4;

  void repaint({required bool movingOnly}) {
    for (final LiveChatEmoteMount mount in mounts) {
      if (mount.moving || !movingOnly) mount._changed();
    }
  }

  void dispose() {
    animation?.drop();
    animation = null;
    first?.dispose();
    first = null;
  }
}

/// One place on screen that shows an emote. Tells its listeners when [image] is another
/// one, which is a reason to paint again and never to build or lay out.
class LiveChatEmoteMount extends ChangeNotifier {
  LiveChatEmoteMount._(
    this._store,
    this._picture,
    this._moving,
    this._onFailed,
  );

  final LiveChatEmoteStore _store;
  final _Picture _picture;
  final VoidCallback? _onFailed;
  bool _disposed = false;

  /// Whether this place follows the animation. One that does not shows the first frame
  /// and gives the clock no reason to run.
  bool get moving => _moving;
  bool _moving;
  set moving(bool value) {
    if (_moving == value) return;
    _moving = value;
    if (_picture.animation?.current != null) notifyListeners();
    _store._schedule();
  }

  /// The frame to paint now, null while there is none. Not to be kept.
  ui.Image? get image =>
      (_moving ? _picture.animation?.current : null) ?? _picture.first;

  void _changed() {
    if (!_disposed) notifyListeners();
  }

  void _failed() {
    if (!_disposed) _onFailed?.call();
  }

  @override
  void dispose() {
    _disposed = true;
    _store._unmount(this);
    super.dispose();
  }
}

/// A queue for [_free] jobs at a time, first come first served.
class _Slots {
  _Slots(this._free);

  int _free;
  final Queue<Completer<void>> _line = Queue<Completer<void>>();

  Future<void> enter() async {
    if (_free > 0) {
      _free--;
      return;
    }
    final Completer<void> turn = Completer<void>();
    _line.add(turn);
    await turn.future;
  }

  /// Hands the slot to the next in line.
  void leave() {
    if (_line.isEmpty) {
      _free++;
    } else {
      _line.removeFirst().complete();
    }
  }
}

/// The emote pictures of every chat on screen.
///
/// A fast chat shows the same few emotes many times over, next to a video that needs the
/// device more. So an emote is loaded and decoded once however often it is on screen, a
/// moving one holds two frames and not all of them, all of them share one
/// [LiveChatEmoteClock], and what is off screen costs nothing but a small, bounded cache
/// of first frames.
///
/// A picture that cannot be loaded is no error of the chat: whoever asked for it is told
/// and shows the emote's name.
class LiveChatEmoteStore with WidgetsBindingObserver {
  LiveChatEmoteStore({
    LiveChatEmoteFiles files = const _CachedEmoteFiles(),
    LiveChatEmoteDecoder decode = _decodeEmote,
    Duration Function()? now,
  }) : _files = files,
       _decode = decode {
    if (now == null) {
      final Stopwatch watch = Stopwatch()..start();
      _now = () => watch.elapsed;
    } else {
      _now = now;
    }
  }

  /// The one the app uses.
  static final LiveChatEmoteStore shared = LiveChatEmoteStore();

  static const int maxDownloads = 6;
  static const int maxDecodes = 4;

  /// What is kept of pictures that are not on screen.
  static const int maxIdleBytes = 8 * 1024 * 1024;
  static const int maxIdlePictures = 128;

  /// How long an address that failed is not asked again. Long enough not to ask for a
  /// missing picture with every message, short enough that a gap in the connection is
  /// not felt for the rest of the stream.
  static const Duration retryAfter = Duration(minutes: 1);

  final LiveChatEmoteFiles _files;
  final LiveChatEmoteDecoder _decode;
  late final Duration Function() _now;

  late final LiveChatEmoteClock clock = LiveChatEmoteClock(
    onTick: (Duration now) => unawaited(_tick(now)),
    now: _now,
  );

  /// The pictures on screen, and those still loading for a place that has gone.
  final Map<_Key, _Picture> _pictures = <_Key, _Picture>{};

  /// First frames of pictures that are not, the one that left last at the end.
  final Map<_Key, _Picture> _idle = <_Key, _Picture>{};
  int _idleBytes = 0;

  final Map<String, Duration> _failures = <String, Duration>{};
  final _Slots _downloads = _Slots(maxDownloads);
  final _Slots _decodes = _Slots(maxDecodes);

  bool _observing = false;
  bool _awake = true;
  bool _ticking = false;

  @visibleForTesting
  int get idlePictures => _idle.length;

  @visibleForTesting
  int get idleBytes => _idleBytes;

  /// Whether the picture at [url] could not be loaded a moment ago.
  bool hasFailed(String url) {
    final Duration? at = _failures[url];
    return at != null && _now() - at < retryAfter;
  }

  /// Shows the picture at [url] in one more place, for as long as the result is not
  /// disposed. [height] is a [liveChatEmoteDecodeHeight].
  ///
  /// [onFailed] is called when there will be no picture, and never during this call.
  LiveChatEmoteMount mount(
    String url, {
    required int height,
    bool moving = true,
    VoidCallback? onFailed,
  }) {
    final _Key key = (url: url, height: height);
    final _Picture picture = _pictures.putIfAbsent(
      key,
      () => _takeIdle(key) ?? _Picture(key),
    );
    final LiveChatEmoteMount mount = LiveChatEmoteMount._(
      this,
      picture,
      moving,
      onFailed,
    );
    picture.mounts.add(mount);
    _observe();
    if (picture.loading || picture.still || picture.animation != null) {
      _schedule();
    } else if (hasFailed(url)) {
      if (picture.first == null) scheduleMicrotask(mount._failed);
    } else {
      unawaited(_load(picture));
    }
    return mount;
  }

  void _unmount(LiveChatEmoteMount mount) {
    final _Picture picture = mount._picture;
    picture.mounts.remove(mount);
    if (!picture.wanted && !picture.loading) _retire(picture);
    _schedule();
  }

  /// Takes a picture nobody shows off the screen's list, keeping its first frame.
  void _retire(_Picture picture) {
    _pictures.remove(picture.key);
    picture.animation?.drop();
    picture.animation = null;
    if (picture.first != null) {
      _idle[picture.key] = picture;
      _idleBytes += picture.bytes;
      while (_idleBytes > maxIdleBytes || _idle.length > maxIdlePictures) {
        _takeIdle(_idle.keys.first)!.dispose();
      }
    }
    _observe();
  }

  _Picture? _takeIdle(_Key key) {
    final _Picture? picture = _idle.remove(key);
    if (picture != null) _idleBytes -= picture.bytes;
    return picture;
  }

  Future<void> _load(_Picture picture) async {
    picture.loading = true;
    final String url = picture.key.url;
    bool read = false;
    try {
      Uint8List? bytes;
      await _downloads.enter();
      try {
        if (picture.wanted) bytes = await _files.read(url);
      } finally {
        _downloads.leave();
      }
      if (bytes != null) {
        read = true;
        await _decodes.enter();
        try {
          if (picture.wanted) await _open(picture, bytes);
        } finally {
          _decodes.leave();
        }
      }
      picture.loading = false;
    } on Object {
      picture.loading = false;
      _fail(picture);
      // Something that is no picture, such as the sign-in page of a public network.
      if (read) unawaited(_files.discard(url).catchError((Object _) {}));
    }
    if (!picture.wanted) _retire(picture);
    _schedule();
  }

  Future<void> _open(_Picture picture, Uint8List bytes) async {
    if (bytes.length > kChatEmoteMaxBytes) {
      throw FormatException('Emote of ${bytes.length} bytes');
    }
    final ui.Codec codec = await _decode(bytes, picture.key.height);
    final ui.FrameInfo frame;
    try {
      frame = await codec.getNextFrame();
    } on Object {
      codec.dispose();
      rethrow;
    }
    if (VideoDiagLog.instance.enabled) VideoChatLoad.emoteFrames++;
    picture.still = codec.frameCount <= 1;
    if (picture.still) {
      codec.dispose();
    } else {
      picture.animation = _Animation(codec, frame.duration, _now());
    }
    if (picture.first == null) {
      picture.first = frame.image;
      picture.repaint(movingOnly: false);
    } else {
      // Kept from when it was on screen before.
      frame.image.dispose();
    }
  }

  void _fail(_Picture picture) {
    final Duration now = _now();
    _failures.removeWhere((String _, Duration at) => now - at >= retryAfter);
    _failures[picture.key.url] = now;
    // One that has its first frame still has something to show.
    if (picture.first != null) return;
    for (final LiveChatEmoteMount mount in picture.mounts.toList()) {
      mount._failed();
    }
  }

  /// Every frame that is due is decoded before any is shown, so that a tick is one
  /// repaint and not one for each emote.
  Future<void> _tick(Duration now) async {
    final List<_Picture> due = <_Picture>[
      for (final _Picture picture in _pictures.values)
        if (picture.moves && picture.animation!.due <= now) picture,
    ];
    _ticking = true;
    await Future.wait(<Future<void>>[
      for (final _Picture picture in due) picture.animation!.advance(now),
    ]);
    _ticking = false;
    for (final _Picture picture in due) {
      if (picture.animation?.present() ?? false) {
        picture.repaint(movingOnly: true);
      }
    }
    _schedule();
  }

  /// Sets the clock for the next frame anyone waits for, or stops it.
  void _schedule() {
    // The tick under way does this when it is through.
    if (_ticking) return;
    Duration? next;
    if (_awake) {
      for (final _Picture picture in _pictures.values) {
        if (!picture.moves) continue;
        final Duration due = picture.animation!.due;
        if (next == null || due < next) next = due;
      }
    }
    if (next == null) {
      clock.stop();
    } else {
      clock.wakeFor(next);
    }
  }

  /// Listens to the app only while there is something to stop or to give back.
  void _observe() {
    final bool needed = _pictures.isNotEmpty || _idle.isNotEmpty;
    if (needed == _observing) return;
    _observing = needed;
    final WidgetsBinding binding = WidgetsBinding.instance;
    if (needed) {
      binding.addObserver(this);
      _setAwake(binding.lifecycleState);
    } else {
      binding.removeObserver(this);
    }
  }

  /// Until the first change the platform may not have said anything.
  void _setAwake(ui.AppLifecycleState? state) =>
      _awake = state == null || state == ui.AppLifecycleState.resumed;

  @override
  void didChangeAppLifecycleState(ui.AppLifecycleState state) {
    _setAwake(state);
    _schedule();
  }

  @override
  void didHaveMemoryPressure() {
    for (final _Picture picture in _idle.values) {
      picture.dispose();
    }
    _idle.clear();
    _idleBytes = 0;
    _observe();
  }
}
